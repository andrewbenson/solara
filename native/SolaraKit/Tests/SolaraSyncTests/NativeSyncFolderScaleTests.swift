import Darwin
import Foundation
import SolaraModel
import SolaraStore
import SolaraSyncCore
import Testing
@testable import SolaraSync

@Suite(.serialized) struct NativeSyncFolderScaleTests {
  private let keys = SyncKeys(entropy: Data(repeating: 42, count: 32))
  private let scope = "p:fixture"
  private let start = 1_800_000_000_000.0

  @Test(.enabled(if: ProcessInfo.processInfo.environment["SOLARA_SYNC_SCALE"] == "1"))
  func replayReceiptUsesBoundedMemory() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    let tag = keys.scopeTag(scope)
    let directory = vault.chainURL.appendingPathComponent(tag)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let state = ScopeState()
    let journal = try makeJournal("local")
    let padding = Data(repeating: 0x78, count: 1_500_000)
    let batch = LogFile(device: "local", seq: 1, at: start, ops: [])
    let count = 3_000
    for i in 1...count {
      try autoreleasepool {
        let prefix = #"{"v":1,"kind":"log","device":"peer","seq":\#(i),"at":\#(start),"ops":[{"k":"wtab:fixture:title","h":"000000001.0000.peer","v":""#
        var body = Data(prefix.utf8)
        body.append(padding)
        body.append(contentsOf: #""}]}"#.utf8)
        let id = SyncKeys.newFileId()
        let encrypted = try keys.seal(body, scopeTag: tag, fileId: id)
        try encrypted.write(to: directory.appendingPathComponent("\(id).nns"))
        state.files[id] = FileMeta(d: "peer", k: .log, s: Double(i), at: start)
      }
    }
    state.vv["peer"] = Double(count)
    _ = try vault.writeToExistingChain(scope: scope, payload: Data(batch.json.bookmarkText().utf8))
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let began = ContinuousClock.now
    let before = footprint().current
    let receipts = try await journal.receipts(for: [batch], scope: scope, state: state, transport: transport, now: start, giveUp: 86_400_000)
    let measured = footprint()
    print("sync receipt: files=\(count + 1) elapsed=\(began.duration(to: .now)) baseline=\(before) peak=\(measured.peak) bytes")
    #expect(receipts[1] != nil)
    #expect(measured.peak < 300_000_000)

    let clock = Clock(device: "local", now: { start })
    var options = ScopeOptions()
    journal.configure(&options)
    let coldPull = ContinuousClock.now
    _ = try await pull(state, transport, scope, clock, start, options)
    let pulled = footprint()
    let warm = ContinuousClock.now
    let retry = try await journal.receipts(for: [batch], scope: scope, state: ScopeState(json: state.json),
      transport: transport, now: start, giveUp: 86_400_000)
    let warmTime = warm.duration(to: .now)
    print("sync pull: elapsed=\(coldPull.duration(to: warm)) peak=\(pulled.peak) bytes; warm receipt=\(warmTime)")
    #expect(pulled.peak < 300_000_000)
    #expect(retry[1] != nil)
    #expect(warmTime < .seconds(10))
  }

  @Test func repairsAChangedFilePreviouslyClassifiedAsBad() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    try vault.createChain()
    let tag = keys.scopeTag(scope)
    let id = try vault.writeToExistingChain(scope: scope, payload: Data())
    let file = vault.chainURL.appendingPathComponent(tag).appendingPathComponent("\(id).nns")
    let state = ScopeState()
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: true)
    let clock = Clock(device: "local", now: { start })
    var options = ScopeOptions()
    try makeJournal("local").configure(&options)
    options.damagedGiveUp = 0
    _ = try await pull(state, transport, scope, clock, start, options)
    _ = try await pull(state, transport, scope, clock, start + 1, options)
    #expect(state.files[id]?.k == .bad)

    let batch = LogFile(device: "peer", seq: 1, at: start, ops: [
      Op(k: "wtab:fixture:title", h: "000000001.0000.peer", v: "repaired"),
    ])
    try keys.seal(Data(batch.json.bookmarkText().utf8), scopeTag: tag, fileId: id).write(to: file, options: .atomic)
    var ingested = 0
    options.willIngest = { _ in ingested += 1 }
    let restored = ScopeState(json: state.json)
    _ = try await pull(restored, transport, scope, clock, start + 2, options)
    _ = try await pull(restored, transport, scope, clock, start + 3, options)
    #expect(ingested == 1)
    #expect(restored.files[id]?.k == .log)
    #expect(restored.records["wtab:fixture:title"]?.v == "repaired")
  }

  @Test func oldCheckpointKeepsBadFileGivenUpAcrossUpgradeAndMetadataChanges() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    try vault.createChain()
    let id = try vault.writeToExistingChain(scope: scope, payload: Data())
    let file = vault.chainURL.appendingPathComponent(keys.scopeTag(scope)).appendingPathComponent("\(id).nns")
    try Data().write(to: file)
    let old = ScopeState()
    let givenUp = start - ScopeOptions().damagedGiveUp - 1
    old.files[id] = FileMeta(d: "", k: .bad, at: givenUp)
    let state = ScopeState(json: old.json)
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let clock = Clock(device: "local", now: { start })
    var options = ScopeOptions()
    try makeJournal("local").configure(&options)
    var incomplete: [Bool] = []
    options.didClassify = { incomplete.append($0) }

    _ = try await pull(state, transport, scope, clock, start, options)
    #expect(state.files[id]?.k == .bad)
    #expect(state.files[id]?.at == givenUp)
    #expect(state.waitingAfterPull == false)
    #expect(state.damaged.isEmpty)
    let before = try await transport.inventory(scope).first?.fingerprint

    try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
    let after = try await transport.inventory(scope).first?.fingerprint
    #expect(before != after)
    _ = try await pull(state, transport, scope, clock, start + 1, options)
    #expect(state.files[id]?.at == givenUp)
    #expect(state.files[id]?.fingerprint == after)
    #expect(state.waitingAfterPull == false)
    #expect(incomplete == [false, false])
  }

  @Test func oldCheckpointSkipsAppliedPlaceholderWhileGivingUpOnKnownBadFile() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    let batch = LogFile(device: "peer", seq: 1, at: start - ScopeOptions().pruneGrace - 1, ops: [])
    let id = try vault.write(scope: scope, payload: Data(batch.json.bookmarkText().utf8))
    let bad = try vault.write(scope: scope, payload: Data())
    let directory = vault.chainURL.appendingPathComponent(keys.scopeTag(scope))
    let file = directory.appendingPathComponent("\(id).nns")
    let stub = directory.appendingPathComponent(".\(id).nns.icloud")
    try FileManager.default.moveItem(at: file, to: stub)

    let old = ScopeState()
    old.files[id] = FileMeta(d: "peer", k: .log, s: 1, at: batch.at)
    old.files[bad] = FileMeta(d: "", k: .bad, at: batch.at - ScopeOptions().damagedGiveUp)
    old.vv["peer"] = 1
    let state = ScopeState(json: old.json)
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let clock = Clock(device: "local", now: { start })
    let journal = try makeJournal("local")
    var options = ScopeOptions()
    journal.configure(&options)
    var incomplete = true
    options.didClassify = { incomplete = $0 }
    _ = try await pull(state, transport, scope, clock, start, options)
    #expect(state.files[id]?.s == 1)
    #expect(state.files[bad]?.k == .bad)
    #expect(state.pending == 0)
    #expect(state.pendingSince == nil)
    #expect(state.waitingAfterPull == false)
    #expect(!incomplete)

    let local = LogFile(device: "local", seq: 1, at: start, ops: [])
    let localID = try vault.writeToExistingChain(scope: scope, payload: Data(local.json.bookmarkText().utf8))
    let receipts = try await journal.receipts(for: [local], scope: scope, state: state, transport: transport,
      now: start, giveUp: options.damagedGiveUp)
    if case .log(let receipt) = receipts[1] { #expect(receipt == localID) }
    else { Issue.record("The present local batch must supply the receipt") }

    try FileManager.default.moveItem(at: stub, to: file)
    _ = try await pull(state, transport, scope, clock, start + 1, options)
    #expect(state.files[id]?.fingerprint != nil)

    let snapshot = SnapshotFile(device: "local", at: start, vv: ["peer": 1], seen: [:], records: [:])
    _ = try vault.writeToExistingChain(scope: scope, payload: Data(snapshot.json.bookmarkText().utf8))
    _ = try await pull(state, transport, scope, clock, start + 2, options)
    try FileManager.default.moveItem(at: file, to: stub)
    _ = try await pull(state, transport, scope, clock, start + 3, options)
    _ = try await compact(state, transport, scope, "local", start + 3, options)
    #expect(FileManager.default.fileExists(atPath: stub.path))
    #expect(state.files[id]?.fingerprint != nil)
    #expect(state.waitingAfterPull == false)
  }

  @Test(arguments: [false, true])
  func pruningUsesGreaterCoverageEvenWithALaterLaggingSnapshot(removeNewest: Bool) async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    var options = ScopeOptions()
    try makeJournal("local").configure(&options)
    let old = start - options.pruneGrace - 2
    let log = LogFile(device: "peer", seq: 2, at: old, ops: [])
    let covering = SnapshotFile(device: "local", at: old, vv: ["peer": 2], seen: [:], records: [:])
    let lagging = SnapshotFile(device: "other", at: old + 1, vv: ["peer": 1], seen: [:], records: [:])
    let newest = SnapshotFile(device: "other", at: old + 2, vv: ["peer": 3], seen: [:], records: [:])
    let files = [log.json, covering.json, lagging.json] + (removeNewest ? [newest.json] : [])
    let ids = try files.map { try vault.write(scope: scope, payload: Data($0.bookmarkText().utf8)) }
    let directory = vault.chainURL.appendingPathComponent(keys.scopeTag(scope))
    let state = ScopeState()
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let clock = Clock(device: "local", now: { start })
    _ = try await pull(state, transport, scope, clock, start, options)
    if removeNewest {
      try FileManager.default.removeItem(at: directory.appendingPathComponent("\(ids[3]).nns"))
    }
    _ = try await compact(state, transport, scope, "local", start, options)
    let remaining = Set(try await transport.inventory(scope).map(\.id))
    #expect(remaining == Set([ids[1], ids[2]]))
  }

  @Test func recoveryObservesOnlyLogsThatAreIngested() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    let coveredLog = LogFile(device: "peer", seq: 1, at: start, ops: [
      Op(k: "covered", h: "000000001.0000.peer", v: "covered"),
    ])
    let uncoveredLog = LogFile(device: "peer", seq: 2, at: start, ops: [
      Op(k: "uncovered", h: "000000002.0000.peer", v: "uncovered"),
    ])
    let snapshot = SnapshotFile(device: "other", at: start, vv: ["peer": 1], seen: [:], records: [:])
    for payload in [coveredLog.json, uncoveredLog.json, snapshot.json] {
      _ = try vault.write(scope: scope, payload: Data(payload.bookmarkText().utf8))
    }
    let state = ScopeState()
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let clock = Clock(device: "local", now: { start })
    var options = ScopeOptions()
    try makeJournal("local").configure(&options)
    var observed: [Double] = []
    options.willIngest = { if case .log(let log) = $0 { observed.append(log.seq) } }

    _ = try await pull(state, transport, scope, clock, start, options)
    #expect(observed == [2])
    #expect(state.records["covered"] == nil)
    #expect(state.records["uncovered"]?.v == "uncovered")
  }

  @Test func pruningKeepsRecentFilesAndRecordsBeyondSnapshotCoverage() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    let options = ScopeOptions()
    let old = start - options.pruneGrace - 1
    let oldLog = LogFile(device: "peer", seq: 1, at: old, ops: [])
    let young = LogFile(device: "peer", seq: 2, at: start, ops: [])
    let gap = LogFile(device: "peer", seq: 4, at: old, ops: [
      Op(k: "gap:log", h: "000000004.0000.peer", v: "keep"),
    ])
    let beyond = SyncRecord(h: "000000005.0000.peer", v: "keep", o: Origin("peer", 5))
    let split = SnapshotFile(device: "legacy", at: old, vv: ["peer": 1], seen: [:], records: ["gap:snapshot": beyond])
    let covering = SnapshotFile(device: "local", at: start, vv: ["peer": 2], seen: [:], records: [:])
    let ids = try [oldLog.json, young.json, gap.json, split.json, covering.json].map {
      try vault.write(scope: scope, payload: Data($0.bookmarkText().utf8))
    }
    let tag = keys.scopeTag(scope)
    let directory = vault.chainURL.appendingPathComponent(tag)
    let freshArrival = try vault.write(scope: scope, payload: Data(oldLog.json.bookmarkText().utf8))
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: start / 1_000)],
      ofItemAtPath: directory.appendingPathComponent("\(freshArrival).nns").path)
    let pending = SyncKeys.newFileId()
    try Data().write(to: directory.appendingPathComponent(".\(pending).nns.icloud"))
    let bad = try vault.write(scope: scope, payload: Data())
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let state = ScopeState()
    var native = options
    try makeJournal("local").configure(&native)
    let clock = Clock(device: "local", now: { start })
    _ = try await syncScope(scope: scope, state: state, transport: transport, adapters: [], clock: clock,
      device: "local", now: { start }, options: native)
    let remaining = Set(try await transport.inventory(scope).map(\.id))
    #expect(remaining == Set(ids.dropFirst() + [pending, bad, freshArrival]))

    let legacy = ScopeState()
    _ = try await pull(legacy, transport, scope, clock, start + 1)
    #expect(legacy.vv["peer"] == 2)
    #expect(legacy.records["gap:snapshot"]?.v == "keep")
    #expect(legacy.records["gap:log"]?.v == "keep")
  }

  @Test func twoDevicesPruneCoveredWindowEditsAfterGrace() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    try vault.createChain()
    let first = try ScalePeer("first", scope: scope, journal: makeJournal("first"))
    let second = try ScalePeer("second", scope: scope, journal: makeJournal("second"))
    let a = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let b = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let tab = try first.open()
    try await first.sync(a, at: start)
    try await second.sync(b, at: start)
    let remote = try #require(second.store.state.primaryTabs["default"]?.bindings.values.first)
    var largest = 0
    for round in 1...120 {
      let now = start + Double(round) * 60_000
      let changed = round.isMultiple(of: 2) ? first : second
      try changed.store.dispatch(Command("updateTab", [.string(changed === first ? tab : remote), ["title": .string("Edit \(round)")]]))
      if changed === first {
        try await first.sync(a, at: now)
        try await second.sync(b, at: now)
      } else {
        try await second.sync(b, at: now)
        try await first.sync(a, at: now)
      }
      largest = max(largest, first.state.files.count)
    }
    let directory = vault.chainURL.appendingPathComponent(keys.scopeTag(scope))
    let before = try FileManager.default.contentsOfDirectory(atPath: directory.path).count
    let later = start + 2 * 60 * 60_000 + ScopeOptions().pruneGrace + ScopeOptions().compactInterval
    try await first.sync(a, at: later)
    try await second.sync(b, at: later)
    let after = try FileManager.default.contentsOfDirectory(atPath: directory.path).count
    print("sync growth: max=\(largest) before idle=\(before) after grace=\(after)")
    #expect(largest <= 80)
    #expect(after <= 40)
    let newcomer = try ScalePeer("offline", scope: scope, journal: makeJournal("offline"))
    try await newcomer.sync(b, at: later)
    let records = newcomer.store.state.primaryTabs["default"]?.records ?? [:]
    #expect(PrimaryTabRecords.primary(records.map { ($0.key, $0.value) }).first?.title == "Edit 120")
  }

  private func makeJournal(_ device: String) throws -> NativeSyncJournal {
    let document: JSONObject = ["v": 1, "enabled": true, "deviceId": .string(device)]
    let recovery = try LegacySyncRecovery.load(document: document, deltas: [], batches: [], sealedPasswords: false, now: start) { name, _, _ in
      name == LegacySyncRecovery.stateName ? .opened(["app": ScopeState().json]) : .missing
    }
    return try #require(try NativeSyncJournal(recovery: recovery, keys: keys, enabled: true,
      read: { _ in .missing }, insertDurablyIfAbsent: { _, _ in true }))
  }

  private func scratch() -> URL {
    let temp = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
      ?? FileManager.default.temporaryDirectory
    return temp.appendingPathComponent(UUID().uuidString, isDirectory: true)
  }

  private func footprint() -> (current: UInt64, peak: UInt64) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    precondition(status == KERN_SUCCESS)
    return (info.phys_footprint, UInt64(info.ledger_phys_footprint_peak))
  }
}

private final class ScalePeer {
  let store = Store()
  let state = ScopeState()
  let device: String
  let clock: Clock
  let scope: String
  let options: ScopeOptions

  init(_ device: String, scope: String, journal: NativeSyncJournal) throws {
    self.device = device
    self.scope = scope
    clock = Clock(device: device, now: { 1_800_000_000_000 })
    var options = ScopeOptions()
    journal.configure(&options)
    self.options = options
    state.joined = true
    try store.dispatch(Command("createWindow"))
  }

  func open() throws -> String {
    try #require(store.dispatch(Command("newTab", [.string(store.state.windowOrder.first!), ["url": "https://fixture.invalid"]])).result?.string)
  }

  func sync(_ folder: NativeSyncFolderTransport, at now: Double) async throws {
    let adapter = LegacyNamesAdapter(PrimaryTabsAdapter(store: store, profile: "default", scope: scope, dispatch: { command in
      try self.store.dispatch(command, origin: .sync, fromSync: true).result
    }, checkpoint: {}))
    _ = try await syncScope(scope: scope, state: state, transport: folder, adapters: [adapter], clock: clock,
      device: device, now: { now }, options: options)
  }
}
