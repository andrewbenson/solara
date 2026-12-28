import Foundation
import SolaraModel
import SolaraSyncCore
import Testing
@testable import SolaraSync

@Suite(.serialized) struct FolderReplacementReproTests {
  enum Replacement: CaseIterable { case empty, unrelated, recreated, restored, chainOnly }

  @Test(arguments: Replacement.allCases)
  func changedFolderCannotReceivePendingEditsOrSupplyPairing(_ replacement: Replacement) async throws {
    let fm = FileManager.default
    let temp = try #require(ProcessInfo.processInfo.environment["TMPDIR"])
    let root = URL(fileURLWithPath: temp).appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("sync")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let keys = SyncKeys(entropy: Data(repeating: 43, count: 32))
    let vault = SyncVault(folder: folder, keys: keys)
    try vault.createChain()
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let now = 1_800_000_000_000.0
    let peer = LogFile(device: "peer", seq: 1, at: now, ops: [
      Op(k: "set:fixture", h: "000000001.0000.peer", v: ["v": true])
    ])
    let original = try await transport.write("app", peer.json.bookmarkText())
    let snapshot = SnapshotFile(device: "peer", at: now, vv: ["peer": 1], seen: [:], records: [:])
    let covering = try await transport.write("history", snapshot.json.bookmarkText())
    let covered = try await transport.write("history", LogFile(device: "peer", seq: 1, at: now, ops: []).json.bookmarkText())
    let files = try await transport.inventory("history")
    let proof = try #require(files.first { $0.id == covering }?.fingerprint)
    let target = try #require(files.first { $0.id == covered }?.fingerprint)
    let old = try await transport.inventory("app")
    let entry = try #require(old.first)
    let verified = try await transport.chainStatus()
    try #require(verified == "ok")
    let identity = try #require(try vault.deleteTarget()?.identity)
    let parked = root.appendingPathComponent("verified")
    let replaced = replacement == .chainOnly ? vault.chainURL : folder
    try fm.moveItem(at: replaced, to: parked)
    if replacement == .restored || replacement == .chainOnly {
      try fm.copyItem(at: parked, to: replaced)
    } else {
      try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      if replacement == .unrelated {
        try SyncVault(folder: folder, keys: SyncKeys(entropy: Data(repeating: 44, count: 32))).createChain()
      } else if replacement == .recreated {
        let recreated = SyncVault(folder: folder, keys: keys)
        try recreated.createChain()
        _ = try recreated.writeToExistingChain(scope: "app", payload: Data(peer.json.bookmarkText().utf8))
      }
    }
    if replacement == .recreated {
      #expect(try vault.deleteTarget()?.identity != identity)
    }
    let status = try? await transport.chainStatus()
    #expect(status != "ok")
    let listing = try? await transport.read("app", [])
    #expect(listing?.files.isEmpty != false)
    let inventory = try? await transport.inventory("app")
    #expect(inventory?.isEmpty != false)
    let available = try? await transport.receiptAvailable("app", entry)
    #expect(available != true)
    if case .file? = try? await transport.readReplica("app", entry, requestDownload: false) {
      Issue.record("Accepted an entry from the previous inventory")
    }
    let witness = try? await transport.firstPruneWitness("history", candidates: [(covering, proof)])
    #expect(witness == nil)
    let pruned = try? await transport.prune("history", snapshot: covering, version: proof,
      targets: [(covered, target)], before: Date.distantFuture.timeIntervalSince1970 * 1000, budget: nil)
    #expect(pruned?.isEmpty != false)
    if let fresh = try? await transport.inventory("history"),
      let version = fresh.first(where: { $0.id == covering })?.fingerprint,
      let log = fresh.first(where: { $0.id == covered })?.fingerprint {
      let removed = try? await transport.prune("history", snapshot: covering, version: version,
        targets: [(covered, log)], before: Date.distantFuture.timeIntervalSince1970 * 1000, budget: nil)
      #expect(removed?.isEmpty != false)
    }
    let app = ScopeState()
    try? await PairingBindingPlan.read(app, transport: transport, clock: Clock(device: "joiner", now: { now }), now: now)
    #expect(app.records["set:fixture"] == nil)
    let state = ScopeState()
    state.outbox = [Op(k: "set:local", h: "000000002.0000.local", v: ["v": true])]
    let recovery = try LegacySyncRecovery.load(document: ["v": 1, "enabled": true, "deviceId": "local"],
      deltas: [], batches: [], sealedPasswords: false, now: now) { name, _, _ in
      name == LegacySyncRecovery.stateName ? .opened(["app": ScopeState().json]) : .missing
    }
    var options = ScopeOptions()
    let local = root.appendingPathComponent("local")
    try fm.createDirectory(at: local, withIntermediateDirectories: false)
    let journal = try #require(try NativeSyncJournal(recovery: recovery, keys: keys, directory: local, enabled: true))
    journal.configure(&options)
    let before = try? vault.entriesFromExistingChain("app").map(\.id).sorted()
    try? await flush(state, transport, "app", "local", now, options)
    #expect(state.journal?.count == 1)
    let after = try? vault.entriesFromExistingChain("app").map(\.id).sorted()
    #expect(after == before)
    try? await transport.remove("app", [original])
    let remaining = try? vault.entriesFromExistingChain("app").map(\.id).sorted()
    #expect(remaining == after)
    let retirement = LogFile(device: "retiring", seq: 1, at: now, ops: [
      Op(k: "dev:local", h: "000000003.0000.retiring", v: .null)
    ])
    let receipt = try? vault.writeToExistingChain(scope: "app", payload: Data(retirement.json.bookmarkText().utf8))
    #expect(receipt == nil)
    try fm.moveItem(at: replaced, to: root.appendingPathComponent("replacement"))
    try fm.moveItem(at: parked, to: replaced)
    let retry = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    try await flush(state, retry, "app", "local", now + 1, options)
    let published = try await retry.inventory("app")
    #expect(published.count == 2)
  }

  @Test func swapAfterPublicationKeepsBatchUntilOriginalReturns() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("sync")
    let keys = SyncKeys(entropy: Data(repeating: 9, count: 32))
    let vault = SyncVault(folder: folder, keys: keys)
    try vault.createChain()
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let now = 1_800_000_000_000.0
    let recovery = try LegacySyncRecovery.load(document: ["v": 1, "enabled": true, "deviceId": "local"],
      deltas: [], batches: [], sealedPasswords: false, now: now) { name, _, _ in
      name == LegacySyncRecovery.stateName ? .opened(["app": ScopeState().json]) : .missing
    }
    let parked = root.appendingPathComponent("original")
    let saved = root.appendingPathComponent("batch")
    let journal = try #require(try NativeSyncJournal(recovery: recovery, keys: keys, enabled: true,
      read: { _ in
        guard FileManager.default.fileExists(atPath: saved.path) else { return .missing }
        return .contents(try String(contentsOf: saved, encoding: .utf8))
      }, insertDurablyIfAbsent: { _, text in
        try Data(text.utf8).write(to: saved, options: .withoutOverwriting)
        return true
      }, published: {
        try? FileManager.default.moveItem(at: folder, to: parked)
        try? FileManager.default.copyItem(at: parked, to: folder)
      }))
    var options = ScopeOptions()
    journal.configure(&options)
    let state = ScopeState()
    state.outbox = [Op(k: "set:local", h: "000000002.0000.local", v: ["v": true])]
    try? await flush(state, transport, "app", "local", now, options)
    try #require(fm.fileExists(atPath: parked.path))
    #expect(state.journal?.count == 1)
    #expect(!isApplied(state, Origin("local", 1)))
    try fm.removeItem(at: folder)
    try fm.moveItem(at: parked, to: folder)
    let retry = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    try await flush(state, retry, "app", "local", now + 7 * 86_400_000, options)
    #expect(try await retry.inventory("app").count == 1)
    #expect(state.seq == 1)
    #expect(state.journal == nil)
  }
}

extension FolderReplacementReproTests {
  private final class Settings: SyncAdapter {
    var prefix = "set:"
    var applied: [String] = []

    func extract(_ context: ExtractContext) async throws -> Extraction? { nil }

    func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String],
      _ base: (String) -> JSONValue?, _ records: ApplyRecords
    ) async throws -> Bool? {
      applied += changed
      return true
    }
  }

  @Test func swapBeforeApplyLeavesBootstrapPending() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("sync")
    let parked = root.appendingPathComponent("original")
    let keys = SyncKeys(entropy: Data(repeating: 7, count: 32))
    let vault = SyncVault(folder: folder, keys: keys)
    try vault.createChain()
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let now = 1_800_000_000_000.0
    let peer = LogFile(device: "peer", seq: 1, at: now, ops: [
      Op(k: "set:fixture", h: "000000001.0000.peer", v: ["v": true])
    ])
    _ = try await transport.write("app", peer.json.bookmarkText())
    let adapter = Settings()
    let state = ScopeState()
    state.joined = false
    state.awaitRemote = true
    var options = ScopeOptions()
    options.didPull = {
      try fm.moveItem(at: vault.chainURL, to: parked)
      try fm.copyItem(at: parked, to: vault.chainURL)
    }
    let clock = Clock(device: "local", now: { now })
    await #expect(throws: (any Error).self) {
      try await syncScope(scope: "app", state: state, transport: transport, adapters: [adapter],
        clock: clock, device: "local", now: { now }, options: options)
    }
    try #require(fm.fileExists(atPath: parked.path))
    #expect(adapter.applied.isEmpty)
    #expect(!state.joined)
    #expect(state.awaitRemote == true)
    try fm.removeItem(at: vault.chainURL)
    try fm.moveItem(at: parked, to: vault.chainURL)
    let retry = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let fresh = ScopeState()
    _ = try await syncScope(scope: "app", state: fresh, transport: retry, adapters: [adapter],
      clock: clock, device: "local", now: { now })
    #expect(adapter.applied == ["set:fixture"])
    #expect(fresh.joined)
  }
}

extension FolderReplacementReproTests {
  @Test func markerChangesBetweenTwoLocalApplies() async throws {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["TMPDIR"]), isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let keys = SyncKeys(entropy: Data(repeating: 31, count: 32))
    let vault = SyncVault(folder: root, keys: keys)
    try vault.createChain()
    let target = try #require(try vault.deleteTarget())
    try vault.verifyChain(previous: target, folder: root.path, requireApp: false, admitted: { true })
    let binding = vault.operation
    let transport = NativeSyncFolderTransport(folder: root, keys: keys, sealedPasswords: false, verifyFolder: { try binding.verify() })
    let now = 1_800_000_000_000.0
    let peer = LogFile(device: "peer", seq: 1, at: now, ops: [
      Op(k: "set:first", h: "000000001.0000.peer", v: ["v": true]),
      Op(k: "other:second", h: "000000002.0000.peer", v: ["v": true])
    ])
    _ = try await transport.write("app", peer.json.bookmarkText())
    let first = Settings()
    let second = Settings()
    second.prefix = "other:"
    let state = ScopeState()
    state.awaitRemote = true
    let marker = vault.chainURL.appendingPathComponent(".chain-id")
    let original = try Data(contentsOf: marker)
    var options = ScopeOptions()
    options.beforeApply = { keys in
      if keys == ["other:second"] { try? Data(SyncKeys.newFileId().utf8).write(to: marker, options: .atomic) }
    }
    let clock = Clock(device: "local", now: { now })
    await #expect(throws: (any Error).self) {
      try await syncScope(scope: "app", state: state, transport: transport, adapters: [first, second],
        clock: clock, device: "local", now: { now }, options: options)
    }
    #expect(first.applied == ["set:first"])
    #expect(second.applied.isEmpty)
    #expect(!state.joined)
    #expect(state.awaitRemote == true)
    try original.write(to: marker, options: .atomic)
    let next = SyncVault(folder: root, keys: keys)
    try next.verifyChain(previous: target, folder: root.path, requireApp: true, admitted: { true })
    let refreshed = next.operation
    let retry = NativeSyncFolderTransport(folder: root, keys: keys, sealedPasswords: false, verifyFolder: { try refreshed.verify() })
    let reloaded = ScopeState()
    reloaded.awaitRemote = true
    _ = try await syncScope(scope: "app", state: reloaded, transport: retry, adapters: [first, second],
      clock: clock, device: "local", now: { now })
    #expect(first.applied == ["set:first", "set:first"])
    #expect(second.applied == ["other:second"])
    #expect(reloaded.joined)
  }
}
