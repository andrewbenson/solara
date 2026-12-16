import Darwin
import Foundation
import SolaraModel
import SolaraStore
import SolaraSyncCore
import Synchronization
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
    let padding = Data(repeating: 0x78, count: 1_500_000)
    let old = start - ScopeOptions().pruneGrace - 2
    let batch = LogFile(device: "local", seq: 1, at: start, ops: [])
    let clock = Clock(device: "local", now: { start })
    restoreJournal(state, [batch], clock)
    let count = 3_000
    for i in 1...count {
      try autoreleasepool {
        let prefix = #"{"v":1,"kind":"log","device":"peer","seq":\#(i),"at":\#(old),"ops":[{"k":"wtab:fixture:title","h":"000000001.0000.peer","v":""#
        var body = Data(prefix.utf8)
        body.append(padding)
        body.append(contentsOf: #""}]}"#.utf8)
        let id = SyncKeys.newFileId()
        let encrypted = try keys.seal(body, scopeTag: tag, fileId: id)
        try encrypted.write(to: directory.appendingPathComponent("\(id).nns"))
        state.files[id] = FileMeta(d: "peer", k: .log, s: Double(i), at: old)
      }
    }
    state.vv["peer"] = Double(count)
    let witness = SnapshotFile(device: "peer", at: old, vv: ["peer": Double(count)], seen: [:], records: [:])
    let witnessID = try vault.writeToExistingChain(scope: scope, payload: Data(witness.json.bookmarkText().utf8))
    let localID = try vault.writeToExistingChain(scope: scope, payload: Data(batch.json.bookmarkText().utf8))
    let journal = try makeJournal("local", replaying: [batch])
    var options = ScopeOptions()
    journal.configure(&options)
    let began = ContinuousClock.now
    let before = footprint().current
    let checkpoint = folder.appendingPathComponent("checkpoint.json")
    try Data(state.json.bookmarkText().utf8).write(to: checkpoint)
    var converged: ScopeState?
    for cycle in 1...80 {
      let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false, scanBudget: .seconds(3))
      let cycleBegan = ContinuousClock.now
      let restored = try ScopeState(json: JSONValue.parseBookmark(Data(contentsOf: checkpoint), strictSyntax: true))
      let result = try await syncScope(scope: scope, state: restored, transport: transport, adapters: [], clock: clock,
        device: "local", now: { start }, options: options)
      try Data(restored.json.bookmarkText().utf8).write(to: checkpoint, options: .atomic)
      let elapsed = cycleBegan.duration(to: .now)
      print("sync scale cycle \(cycle): elapsed=\(elapsed) files=\(restored.files.count) deferred=\(result.scanDeferred)")
      #expect(elapsed < .seconds(15))
      if !result.scanDeferred && restored.files.count <= 2 {
        converged = restored
        break
      }
    }
    let restored = try #require(converged)
    let measured = footprint()
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
    let entries = try await transport.inventory(scope)
    print("sync scale fixtures=\(count + 2) elapsed=\(began.duration(to: .now)) baseline=\(before) peak=\(measured.peak) bytes")
    #expect(writtenSeq(restored) == 1)
    #expect(Set(entries.map(\.id)) == Set([witnessID, localID]))
    #expect(measured.peak < 300_000_000)

    let warm = ContinuousClock.now
    let retry = try await journal.receipts(for: [batch], scope: scope, state: restored,
      transport: transport, now: start, giveUp: options.damagedGiveUp)
    let warmTime = warm.duration(to: .now)
    print("sync scale warm receipt=\(warmTime)")
    if case .log(let id) = retry[1] { #expect(id == localID) }
    else { Issue.record("The local batch must supply its own receipt") }
    #expect(warmTime < .seconds(10))
  }

  @Test func aColdReplayScanConvergesWithinRepeatedWatchdogBudgets() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    let count = 180
    let old = start - ScopeOptions().pruneGrace - 2
    let state = ScopeState()
    state.joined = true
    let batch = LogFile(device: "local", seq: 1, at: old, ops: [
      Op(k: "fixture:local", h: "000000002.0000.local", v: "published"),
    ])
    let clock = Clock(device: "local", now: { start })
    restoreJournal(state, [batch], clock)
    for i in 1...count {
      let snapshot = SnapshotFile(device: "peer", at: old - Double(count - i),
        vv: ["peer": Double(i)], seen: [:], records: [:])
      let id = try vault.write(scope: scope, payload: Data(snapshot.json.bookmarkText().utf8))
      state.files[id] = FileMeta(d: "peer", k: .snapshot, vv: snapshot.vv, at: snapshot.at)
    }
    let localID = try vault.write(scope: scope, payload: Data(batch.json.bookmarkText().utf8))
    let budget = ScanWatchdog()
    let journal = try makeJournal("local", replaying: [batch])
    var options = ScopeOptions()
    journal.configure(&options)
    options.canCompact = { false }
    let checkpoint = folder.appendingPathComponent("checkpoint.json")
    try Data(state.json.bookmarkText().utf8).write(to: checkpoint)
    var counts: [Int] = []
    var checkpointChanges = 0
    var timeouts = 0
    var converged = false
    for cycle in 1...24 {
      budget.reset()
      let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false,
        admitted: budget.admit, scanShouldYield: { _ in budget.shouldYield })
      let saved = try JSONValue.parseBookmark(Data(contentsOf: checkpoint), strictSyntax: true)
      let reloaded = ScopeState(json: saved)
      do {
        _ = try await syncScope(scope: scope, state: reloaded, transport: transport, adapters: [], clock: clock,
          device: "local", now: { start }, options: options)
        if reloaded.json != saved { checkpointChanges += 1 }
        try Data(reloaded.json.bookmarkText().utf8).write(to: checkpoint, options: .atomic)
      } catch is CancellationError {
        timeouts += 1
      }
      let persisted = try ScopeState(json: JSONValue.parseBookmark(Data(contentsOf: checkpoint), strictSyntax: true))
      counts.append(persisted.files.values.filter { $0.fingerprint != nil }.count)
      if writtenSeq(persisted) == 0 {
        #expect(persisted.vv["local"] == nil)
      } else {
        #expect(persisted.records["fixture:local"]?.v == "published")
      }
      if writtenSeq(persisted) == 1, persisted.vv["peer"] == Double(count), counts.last == count + 1 {
        let inspector = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false)
        let entries = try await inspector.inventory(scope)
        #expect(Set(entries.map(\.id)).contains(localID))
        #expect(entries.count == count + 1)
        print("slow replay scan converged in \(cycle) cycles")
        converged = true
        break
      }
    }
    print("slow replay scan: virtual watchdog trips=\(timeouts), checkpoint changes=\(checkpointChanges), checkpointed fingerprints per cycle=\(counts)")
    #expect(timeouts == 0)
    #expect(converged)
    #expect(checkpointChanges == counts.count)
  }

  @Test func revokedColdScanReusesVerifiedFilesWithThePreviousCheckpoint() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    let count = 80
    for seq in 1...count {
      let snapshot = SnapshotFile(device: "peer", at: start, vv: ["peer": Double(seq)], seen: [:], records: [:])
      _ = try vault.write(scope: scope, payload: Data(snapshot.json.bookmarkText().utf8))
    }
    let previous = ScopeState().json
    let clock = Clock(device: "local", now: { start })
    let scanMemory = NativeSyncScanMemory()
    var options = ScopeOptions()
    try makeJournal("local").configure(&options)
    options.canCompact = { false }
    let interrupted = ScopeState(json: previous)
    let first = ScanWatchdog(limit: 64)
    let revoked = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false,
      admitted: first.admit, scanBudget: .seconds(15), scanMemory: scanMemory)
    await #expect(throws: CancellationError.self) {
      try await syncScope(scope: scope, state: interrupted, transport: revoked, adapters: [], clock: clock,
        device: "local", now: { start }, options: options)
    }
    let resumed = ScopeState(json: previous)
    let second = ScanWatchdog(limit: 130)
    let retry = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false,
      admitted: second.admit, scanBudget: .seconds(15), scanMemory: scanMemory)
    let store = Store()
    try store.dispatch(Command("createWindow"))
    let window = try #require(store.state.windowOrder.first)
    try store.dispatch(Command("newTab", [.string(window), ["url": "https://fixture.invalid/"]]))
    let tabs = DeviceTabsAdapter(store: store, profileId: Settings.defaultProfileID, deviceId: "local", name: { "Fixture" })
    let result = try await syncScope(scope: scope, state: resumed, transport: retry, adapters: [tabs],
      clock: Clock(device: "local", now: { start }), device: "local", now: { start }, options: options)
    #expect(!result.scanDeferred)
    #expect(resumed.vv["peer"] == Double(count))
    #expect(resumed.files.values.filter { $0.fingerprint != nil }.count == count)
    #expect(writtenSeq(resumed) == 1)
    #expect(resumed.records["tabs:local"]?.v["tabs"]?.array?.first?["u"] == "https://fixture.invalid/")
  }

  @Test func revokedReceiptScanResumesWithoutMarkingReplicaFilesApplied() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    let batch = LogFile(device: "local", seq: 1, at: start, ops: [])
    let localID = try vault.write(scope: scope, payload: Data(batch.json.bookmarkText().utf8))
    for seq in 1...80 {
      let peer = LogFile(device: "peer", seq: Double(seq), at: start, ops: [])
      _ = try vault.write(scope: scope, payload: Data(peer.json.bookmarkText().utf8))
    }
    let previous = ScopeState().json
    let journal = try makeJournal("local", replaying: [batch])
    let scanMemory = NativeSyncScanMemory()
    let first = ScanWatchdog(limit: 64)
    let revoked = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false,
      admitted: first.admit, scanBudget: .seconds(15), scanMemory: scanMemory)
    let state = ScopeState(json: previous)
    await #expect(throws: CancellationError.self) {
      try await journal.receipts(for: [batch], scope: scope, state: state, transport: revoked, now: start,
        giveUp: ScopeOptions().damagedGiveUp, budget: revoked.beginScan(scope))
    }
    let resumed = ScopeState(json: previous)
    let second = ScanWatchdog(limit: 130)
    let retry = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false,
      admitted: second.admit, scanBudget: .seconds(15), scanMemory: scanMemory)
    let receipts = try await journal.receipts(for: [batch], scope: scope, state: resumed, transport: retry, now: start,
      giveUp: ScopeOptions().damagedGiveUp, budget: retry.beginScan(scope))
    if case .log(let id) = receipts[1] { #expect(id == localID) }
    else { Issue.record("The existing local batch must supply the receipt") }
    #expect(resumed.files.isEmpty)
    #expect(resumed.vv.isEmpty)
    #expect(writtenSeq(resumed) == 0)
  }

  @Test func receiptScanRevalidatesAReplacedFileBeforeAcknowledgingReplay() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = SyncVault(folder: folder, keys: keys)
    for seq in 1...50 {
      let batch = LogFile(device: "peer", seq: Double(seq), at: start, ops: [])
      _ = try vault.write(scope: scope, payload: Data(batch.json.bookmarkText().utf8))
    }
    let batch = LogFile(device: "local", seq: 1, at: start, ops: [])
    let id = String(repeating: "2", count: 26)
    let tag = keys.scopeTag(scope)
    let file = vault.chainURL.appendingPathComponent(tag).appendingPathComponent("\(id).nns")
    func write(_ value: JSONValue) throws {
      try keys.seal(Data(value.bookmarkText().utf8), scopeTag: tag, fileId: id).write(to: file, options: .atomic)
    }
    try write(batch.json)
    let state = ScopeState()
    restoreJournal(state, [batch], Clock(device: "local", now: { start }))
    let journal = try makeJournal("local", replaying: [batch])
    let watchdog = ScanWatchdog()
    let first = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false,
      admitted: watchdog.admit, scanShouldYield: { _ in watchdog.shouldYield })
    await #expect(throws: NativeSyncScanBudget.Deferred.self) {
      try await journal.receipts(for: [batch], scope: scope, state: state, transport: first, now: start,
        giveUp: ScopeOptions().damagedGiveUp, budget: first.beginScan(scope))
    }
    #expect(writtenSeq(state) == 0)
    #expect(state.files[id] == nil)
    #expect(state.unknown["folderReceiptScan"]?[id]?["version"]?.string != nil)
    let fields = try #require(batch.json.object)
    let reordered = JSONValue.object(JSONObject(fields.reversed().map { ($0.key, $0.value) }))
    #expect(reordered.bookmarkText(sortedKeys: true) == batch.json.bookmarkText(sortedKeys: true))
    #expect(reordered.bookmarkText() != batch.json.bookmarkText())
    try write(reordered)
    let resumed = ScopeState(json: state.json)
    let retry = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false, scanBudget: .seconds(15))
    await #expect(throws: NativeSyncJournal.Failure.conflictingBatch) {
      try await journal.receipts(for: [batch], scope: scope, state: resumed, transport: retry, now: start,
        giveUp: ScopeOptions().damagedGiveUp, budget: retry.beginScan(scope))
    }
    #expect(writtenSeq(resumed) == 0)
    #expect(resumed.files[id] == nil)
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

  private func makeJournal(_ device: String, replaying: [LogFile] = []) throws -> NativeSyncJournal {
    let document: JSONObject = ["v": 1, "enabled": true, "deviceId": .string(device)]
    let recovery = try LegacySyncRecovery.load(document: document, deltas: [], batches: [], sealedPasswords: false, now: start) { name, _, _ in
      if name == LegacySyncRecovery.stateName { return .opened(["app": ScopeState().json]) }
      if name == LegacySyncRecovery.journalName, !replaying.isEmpty {
        return .opened(["journal": [scope: .array(replaying.map(\.json))]])
      }
      return .missing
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

private final class ScanWatchdog: Sendable {
  private let spent = Mutex(0)
  private let limit: Int

  init(limit: Int = 120) { self.limit = limit }

  var shouldYield: Bool { spent.withLock { $0 >= 80 } }

  func reset() { spent.withLock { $0 = 0 } }

  func admit() -> Bool {
    spent.withLock {
      $0 += 2
      return $0 < limit
    }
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
