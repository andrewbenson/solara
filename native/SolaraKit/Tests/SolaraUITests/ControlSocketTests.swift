import Foundation
import SolaraModel
import SolaraStore
import Testing
@testable import SolaraUI

@MainActor
struct ControlSocketTests {
  private let profile = Profile(id: "default", name: "A", color: "blue", icon: nil, createdAt: 1)
  private var resources: URL {
    URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../apps/cli/solara_cli").standardizedFileURL
  }

  @Test func handlerSchemas() throws {
    let wire = try ControlWire(resources)
    let rows = try JSONValue.parse(Data(contentsOf: resources.appending(path: "commands.json"))).array ?? []
    for row in rows {
      let name = row["name"]!.string!
      if ["bug", "exec"].contains(name) || name.contains("bookmark") || name.contains("download") || name.contains("config") { continue }
      var args: JSONObject = [:]
      for key in row["inputSchema"]!["required"]!.array!.compactMap(\.string) {
        args[key] = .string(key == "operation" ? "tab.pin" : key == "url" ? "https://example.test/" : "a")
      }
      func request(_ args: JSONObject) -> ControlWire.Request? {
        let body: JSONValue = ["version": 1, "id": "a", "command": .string(name), "arguments": .object(args), "key": "fixture"]
        return wire.request(Data(body.text().utf8))
      }
      #expect(request(args)?.refusal == nil, "\(name)")
      args["target_id"] = "legacy"
      #expect(request(args)?.refusal == .invalid_arguments)
    }
  }

  @Test func movesCheckBothProfilesAndPreviewByClient() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let first = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.test/"]])).result?.string)
    let tab = try #require(store.state.activeTabId(first))
    let other = try #require(try store.dispatch(Command("createProfile", [["name": "Other"]])).result?.string)
    let second = try #require(try store.dispatch(Command("createWindow", [["profileId": .string(other)]])).result?.string)
    let before = store.state
    for owner in [false, true] {
      for explicit in [nil, true, false] as [Bool?] {
        var args: JSONObject = ["id": .string(tab), "window": .string(second)]
        args["dry_run"] = explicit.map(JSONValue.bool)
        var plan = ControlPlan(handler: .move_tab, args: args, state: before, available: ["default", other], owner: owner)
        guard case .sidebar(let edit) = try plan.resolve() else { Issue.record("Missing sidebar plan"); return }
        #expect(plan.profiles == ["default", other])
        #expect(edit["dryRun"]?.bool == (explicit ?? !owner))
        #expect(store.state == before)
      }
    }
    var hidden = ControlPlan(handler: .list_sidebar, args: [:], state: before, available: ["default"], owner: false)
    guard case let .listing(allowed, count) = try hidden.resolve() else { Issue.record("Missing listing"); return }
    let result = try hidden.listing(allowed, blocked: count) { _ in [] }
    #expect(count == 1)
    #expect(!result.text().contains(other))
    #expect(!result.text().contains(second))
  }

  @Test func invalidActionsAndImplicitPrivateTargetsAreRefused() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    try store.dispatch(Command("createWindow", [["incognito": true]]))
    let before = store.state
    for url in ["file:///tmp/x", "https://user@example.test/", "https://example.test:99999/"] {
      var open = ControlPlan(handler: .open_tab, args: ["url": .string(url)], state: before, available: ["default"], owner: true)
      #expect(throws: ControlRefusal.invalid_arguments) { try open.resolve() }
    }
    var create = ControlPlan(handler: .new_window, args: [:], state: before, available: ["default"], owner: true)
    #expect(throws: ControlRefusal.not_found) { try create.resolve() }
    #expect(store.state == before)
  }

  @Test func strictWire() throws {
    let wire = try ControlWire(resources)
    let valid = #"{"version":1,"id":"a","command":"current_url","arguments":{},"key":"synthetic-fixture-only"}"#
    #expect(wire.request(Data(valid.utf8))?.id == "a")
    #expect(wire.request(Data(valid.replacingOccurrences(of: "1,", with: "1.0,").utf8))?.refusal == .unsupported)
    for invalid in [valid + ",", "\u{feff}" + valid, valid.replacingOccurrences(of: "{}", with: #"{"x":1,"\u0078":2}"#),
      valid.replacingOccurrences(of: "{}", with: #"{"x":1e999}"#), valid.replacingOccurrences(of: "{}", with: "{,}"),
      valid.replacingOccurrences(of: "a\"", with: #"\ud800""#), valid.replacingOccurrences(of: "1,", with: #"1,"version":1,"#)] {
      #expect(wire.request(Data(invalid.utf8)) == nil)
    }
  }

  @Test func incompleteDescriptor() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: resources.appending(path: "commands.json"), to: root.appending(path: "commands.json"))
    let descriptor = try String(contentsOf: resources.appending(path: "control.json"), encoding: .utf8)
    try Data(descriptor.replacingOccurrences(of: "denied", with: "unknown").utf8).write(to: root.appending(path: "control.json"))
    #expect(throws: (any Error).self) { try ControlWire(root) }
  }

  @Test func missingResourcesAndCorruptPolicy() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(throws: (any Error).self) { try ControlWire(root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    try grants.update { $0.enabled = true }
    try Data("broken".utf8).write(to: grants.file)
    #expect(throws: (any Error).self) { try grants.reconcile([profile], blocked: []) }
    #expect(!grants.read().enabled)
    try grants.reset([profile])
    try grants.update { $0.enabled = true }
    #expect(grants.read().clients.isEmpty)
  }

  @Test func independentRotationAndStop() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "c\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    let server = try ControlSocket(root: root, resources: resources, state: { nil }, text: { _, done in done(nil) })
    defer { server.stop() }
    try server.refresh()
    let path = root.appending(path: "Control/v1.sock")
    #expect(!FileManager.default.fileExists(atPath: path.path))
    try grants.update {
      $0.enabled = true
      $0.clients["terminal"] = AgentClient()
      $0.clients["other"] = AgentClient()
    }
    try server.refresh()
    let owner = try String(contentsOf: root.appending(path: "Control/cli.key"), encoding: .utf8)
    let other = try server.rotate("other")
    #expect(server.client(for: owner) == "terminal")
    #expect(server.client(for: other) == "other")
    _ = try server.rotate("terminal")
    #expect(server.client(for: owner) == nil)
    #expect(server.client(for: other) == "other")
    _ = try server.rotate("other")
    #expect(server.client(for: other) == nil)
    server.stop()
    #expect(!FileManager.default.fileExists(atPath: path.path))
    try server.refresh()
    #expect(FileManager.default.fileExists(atPath: path.path))
    try grants.update { $0.enabled = false }
    try server.refresh()
    #expect(!FileManager.default.fileExists(atPath: path.path))
  }
}
