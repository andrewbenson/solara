import Foundation
import SolaraModel
import SolaraStore
import SolaraSync
import Testing

@Suite struct AgentGrantsTests {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let personal = Profile(id: "default", name: "Personal", color: "blue", icon: nil, createdAt: 0)
  let work = Profile(id: "p-work-1", name: "Work", color: "green", icon: nil, createdAt: 1)

  @Test func lowerLevelWinsAndDenialsOverrideBoth() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([personal, work], blocked: [])
    let levels: [AgentAccess] = [.off, .read, .act, .developer]
    #expect(levels.sorted() == levels)
    for profile in levels {
      for cap in levels {
        try grants.update { policy in
          policy.enabled = true
          policy.setLevel(profile, for: personal)
          policy.clients["editor"] = AgentClient(cap: cap, scope: .only([personal.id]))
        }
        let policy = grants.read()
        #expect(policy.level(client: "editor", profile: personal, incognito: false) == min(profile, cap))
        #expect(policy.level(client: "editor", profile: personal, incognito: true) == .off)
        #expect(policy.level(client: "editor", profile: work, incognito: false) == .off)
        #expect(policy.level(client: "other", profile: personal, incognito: false) == .off)
      }
    }
    try grants.update { $0.enabled = false }
    #expect(grants.read().level(client: "editor", profile: personal, incognito: false) == .off)
  }

  @Test func restartAndMigrationPreserveBlocksAndOwnerChoice() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([personal, work], blocked: [work.id])
    #expect(!grants.read().enabled)
    try grants.update {
      $0.enabled = true
      $0.setLevel(.developer, for: personal)
      $0.clients["reader"] = AgentClient()
    }
    let restarted = AgentGrants(root: root)
    try restarted.reconcile([personal, work], blocked: [])
    let policy = restarted.read()
    #expect(policy.level(client: "reader", profile: personal, incognito: false) == .read)
    #expect(policy.level(client: "reader", profile: work, incognito: false) == .off)
    #expect(AgentAccess(rawValue: "exec") == nil)
  }

  @Test func newDeletedAndRecreatedProfiles() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([personal], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["all"] = AgentClient(cap: .developer)
      $0.clients["limited"] = AgentClient(cap: .act, scope: .only([work.id]))
    }
    #expect(grants.read().level(client: "all", profile: work, incognito: false) == .off)
    try grants.reconcile([personal, work], blocked: [])
    #expect(grants.read().level(client: "all", profile: work, incognito: false) == .read)
    #expect(grants.read().level(client: "limited", profile: work, incognito: false) == .off)
    try grants.update {
      $0.setLevel(.developer, for: work)
      $0.clients["limited"] = AgentClient(cap: .act, scope: .only([work.id]))
    }
    var replacement = work
    replacement.createdAt = 2
    #expect(grants.read().level(client: "all", profile: replacement, incognito: false) == .off)
    try grants.reconcile([personal, replacement], blocked: [])
    #expect(grants.read().level(client: "limited", profile: replacement, incognito: false) == .off)
    #expect(grants.read().level(client: "all", profile: replacement, incognito: false) == .read)
    try grants.reconcile([personal], blocked: [])
    #expect(grants.read().level(client: "all", profile: replacement, incognito: false) == .off)
  }

  @Test func insecureOrIncompletePolicyCannotRestoreAccess() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([personal], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["reader"] = AgentClient(scope: .only([]))
    }
    #expect(grants.read().level(client: "reader", profile: personal, incognito: false) == .off)
    let original = try Data(contentsOf: grants.file)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: grants.file.path)
    #expect(!grants.read().enabled)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: grants.file.path)
    var json = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
    json["clients"] = ["reader": ["cap": "developer"]]
    try JSONSerialization.data(withJSONObject: json).write(to: grants.file)
    #expect(!grants.read().enabled)
  }

  @Test func damagedGrantsStayClosed() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([personal], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["reader"] = AgentClient()
    }
    try Data("{".utf8).write(to: grants.file)
    #expect(throws: (any Error).self) { try grants.reconcile([personal], blocked: []) }
    #expect(grants.read().level(client: "reader", profile: personal, incognito: false) == .off)
  }

  @Test func settingsRoundTripLeavesLocalGrantsAlone() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([personal], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["local-only"] = AgentClient(cap: .act)
    }
    let before = try Data(contentsOf: grants.file)
    let store = try ConfigSyncTests.store()
    let adapter = SettingsAdapter(store: store)
    let values = ConfigSyncTests.values(try await adapter.extract(ConfigSyncTests.context()))
    #expect(values["set:appearance"]?["v"] == "light")
    #expect(values["set:agentGrants"] == nil)
    #expect(!syncedSettings.contains("cliControl"))
    #expect(values["set:cliControl"] == nil)
    let records = ApplyRecords(known: { _ in true }, now: 1, horizon: 0, joined: true)
    _ = try await adapter.apply([("set:appearance", ["v": "dark"]), ("set:agentGrants", ["v": false]), ("set:cliControl", ["v": true])],
      ["set:appearance", "set:agentGrants", "set:cliControl"], { _ in nil }, records)
    #expect(store.state.settings["appearance"] == "dark")
    #expect(store.state.settings["agentGrants"] == nil)
    #expect(store.state.settings["cliControl"] == nil)
    let after = ConfigSyncTests.values(try await adapter.extract(ConfigSyncTests.context()))
    #expect(after["set:cliControl"] == nil)
    #expect(try Data(contentsOf: grants.file) == before)
  }
}
