import Foundation
import os
import SolaraModel
import SolaraSyncCore
import Testing
@testable import SolaraSync

struct NativeSyncSelectionTests {
  @Test func everyBuildSelectsSwiftSyncUnlessTheFallbackIsSet() {
    #expect(NativeSyncSelection.resolve(override: nil))
    #expect(NativeSyncSelection.resolve(override: "1"))
    #expect(NativeSyncSelection.resolve(override: ""))
    #expect(NativeSyncSelection.resolve(override: "true"))
    #expect(NativeSyncSelection.resolve(override: "off"))
    #expect(!NativeSyncSelection.resolve(override: "0"))
  }

  @Test func pairingCanReadTheEnginePreferenceWithoutFixingTheLaunchChoice() {
    let candidate = NativeSyncLatch(override: nil)
    #expect(!candidate.usesJavaScript)
    #expect(candidate.decided == nil)
    #expect(candidate.repairWithJavaScript())
    #expect(candidate.usesJavaScript)

    let fallback = NativeSyncLatch(override: "0")
    #expect(fallback.usesJavaScript)
    #expect(fallback.decided == nil)
    #expect(fallback.engine == .fallback)
  }

  @Test func theFirstReadFixesTheEngineForTheLaunch() {
    let latch = NativeSyncLatch(override: nil)
    #expect(latch.decided == nil)
    #expect(latch.undecidedSwift)
    #expect(latch.engine == .swift)
    #expect(!latch.repairWithJavaScript())
    #expect(latch.engine == .swift)
    #expect(!latch.undecidedSwift)
  }

  @Test func aRepairDecidedFirstHoldsForTheLaunch() {
    let latch = NativeSyncLatch(override: nil)
    #expect(latch.repairWithJavaScript())
    #expect(latch.engine == .repair)
    #expect(!latch.repairWithJavaScript())
    #expect(latch.decided == .repair)
  }

  @Test func migratedInstallationsKeepSwiftWithTheFallbackOverride() {
    let latch = NativeSyncLatch(override: "0")
    latch.requireSwift()
    #expect(latch.engine == .swift)
    #expect(!latch.usesJavaScript)
    #expect(!latch.repairWithJavaScript())
  }

  @Test func theFallbackNeverBecomesARepair() {
    let latch = NativeSyncLatch(override: "0")
    #expect(!latch.undecidedSwift)
    #expect(!latch.repairWithJavaScript())
    #expect(latch.engine == .fallback)
  }
}

struct NativeSyncTakeoverVerdictTests {
  private let keys = SyncKeys(entropy: Data(repeating: 42, count: 32))

  private func installation(enabled: Bool = true) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    let metadata: JSONObject = ["v": 1, "enabled": .bool(enabled), "deviceId": "fixture", "folder": "/fixture", "profiles": [:], "seqs": ["app": 0]]
    try files.insert(Data(JSONValue.object(metadata).text().utf8), at: "sync.json")
    let state = try LocalDocuments.seal(JSONValue.object(["app": ScopeState().json]).bookmarkText(), .state, keys: keys)
    try Data(state.base64EncodedString().utf8).write(to: directory.appending(path: LegacySyncRecovery.stateName))
    return directory
  }

  private func verdict(_ directory: URL) async throws -> NativeSyncCheckpointStorage.TakeoverVerdict {
    try await NativeSyncCheckpointStorage(directory: directory, keys: keys).takeoverVerdict(now: 100)
  }

  @Test func aHealthyInstallationIsAdmissible() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(try await verdict(directory) == .admissible)
  }

  @Test(arguments: ["garbage", ""])
  func anUnreadableBatchIsDamaged(_ contents: String) async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data(contents.utf8).write(to: directory.appending(path: "\(LegacySyncRecovery.batchPrefix)0061-7.nns"))
    #expect(try await verdict(directory) == .damaged)
  }

  @Test func anUnreadableStateIsDamaged() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data("not sealed".utf8).write(to: directory.appending(path: LegacySyncRecovery.stateName))
    #expect(try await verdict(directory) == .damaged)
  }

  @Test func aPendingCheckpointOrSyncOffDecidesNothing() async throws {
    let pending = try installation()
    defer { try? FileManager.default.removeItem(at: pending) }
    try Data("pending".utf8).write(to: pending.appending(path: "sync-checkpoint.nns"))
    try Data("garbage".utf8).write(to: pending.appending(path: "\(LegacySyncRecovery.batchPrefix)0061-7.nns"))
    #expect(try await verdict(pending) == .indeterminate)

    let off = try installation(enabled: false)
    defer { try? FileManager.default.removeItem(at: off) }
    try Data("garbage".utf8).write(to: off.appending(path: "\(LegacySyncRecovery.batchPrefix)0061-7.nns"))
    #expect(try await verdict(off) == .indeterminate)
  }

  @Test func aRevokedAdmissionDecidesNothing() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data("garbage".utf8).write(to: directory.appending(path: "\(LegacySyncRecovery.batchPrefix)0061-7.nns"))
    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys, admitted: { false })
    #expect(await storage.takeoverVerdict(now: 100) == .indeterminate)
  }
}

struct NativeSyncDamagedStateRepairTests {
  private let keys = SyncKeys(entropy: Data(repeating: 42, count: 32))
  private let now = 1_800_000_000_000.0
  private let epoch = "e0c4"

  private func sealed(_ value: JSONValue, part: String? = nil) throws -> Data {
    let body = Data(value.bookmarkText().utf8)
    return Data(try keys.seal(body, scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: part)).base64EncodedString().utf8)
  }

  private func batch(_ seq: Double, value: String = "a") -> JSONValue {
    LogFile(device: "fixture", seq: seq, at: now, ops: [Op(k: "set:fixture", h: formatHLC(now, seq, "fixture"), v: ["v": .string(value)])]).json
  }

  private func batchName(_ seq: Double) -> String { LegacySyncBatchName(scope: "app", sequence: seq).name }

  private func deltaName(_ index: Int, generation: Int = 3, epoch: String? = nil) -> String {
    "\(LegacySyncRecovery.deltaPrefix)fixture-\(generation)-\(epoch ?? self.epoch)-\(index).nns"
  }

  private func installation() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    let metadata: JSONObject = ["v": 1, "enabled": true, "deviceId": "fixture", "folder": "/fixture", "profiles": [:], "seqs": ["app": 0]]
    try files.insert(Data(JSONValue.object(metadata).text().utf8), at: "sync.json")
    try write(directory, LegacySyncRecovery.stateName, sealed(["app": ScopeState().json, "~n": 3, "~epoch": .string(epoch), "~device": "fixture"]))
    return directory
  }

  private func write(_ directory: URL, _ name: String, _ data: Data) throws {
    try data.write(to: directory.appending(path: name))
  }

  private func writeBatch(_ directory: URL, _ seq: Double) throws {
    let id = LegacySyncBatchName(scope: "app", sequence: seq)
    try write(directory, id.name, sealed(["journal": ["app": [batch(seq)]]], part: id.part))
  }

  private func writeDelta(_ directory: URL, _ index: Int, generation: Int = 3) throws {
    let id = try #require(LegacySyncDeltaName.parse(deltaName(index, generation: generation)))
    let change: JSONValue = ["app": ["records": [:], "base": [:], "files": [:], "lastSyncedFixture": .number(Double(index))]]
    try write(directory, deltaName(index, generation: generation), sealed(change, part: id.part))
  }

  private func names(_ directory: URL) throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
  }

  private func storage(_ directory: URL, admitted: @escaping @Sendable () -> Bool = { true },
                       boundary: @escaping @Sendable (String) -> Void = { _ in }) throws -> NativeSyncCheckpointStorage {
    try NativeSyncCheckpointStorage(directory: directory, keys: keys, admitted: admitted, boundary: boundary)
  }

  private func repairAndSave(_ directory: URL) async throws -> NativeSyncRecoveryAdmission {
    let store = try storage(directory)
    #expect(await store.takeoverVerdict(now: now) == .damaged)
    #expect(await store.repairable(sealedPasswords: false, now: now))
    let admission = try await store.admitLive(sealedPasswords: false, now: now, repairing: true)
    #expect(admission.recovery.repairing)
    let saved = try await admission.checkpoint.save(document: admission.recovery.document)
    try await store.removeSupersededDeltas(sealedPasswords: false, generation: saved.number)
    let settled = try await store.admitLive(sealedPasswords: false, now: now + 1)
    #expect(!settled.recovery.repairing)
    #expect(await store.takeoverVerdict(now: now + 1) == .admissible)
    return admission
  }

  @Test(arguments: [false, true])
  func aDamagedSealedPartKeepsTheJournalAndLedger(missing: Bool) async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try storage(directory)
    let initial = try await store.admitLive(sealedPasswords: true, now: now)
    var doc = initial.recovery.document
    let scope = ScopeState()
    scope.records["set:fixture"] = SyncRecord(h: formatHLC(now, 0, "fixture"), v: ["v": true], o: Origin("fixture", 1))
    doc["scopes"] = ["app": scope.json]
    let saved = try await initial.checkpoint.save(document: doc)
    let part = try #require(try names(directory).first(where: { NativeSyncCheckpointParts.isPart($0, stateName: LegacySyncRecovery.stateName) }))
    if missing {
      try FileManager.default.removeItem(at: directory.appending(path: part))
    } else {
      try write(directory, part, Data("corrupt synthetic part".utf8))
    }
    try writeBatch(directory, 1)
    let ledger = "sync-pw-ledger.json"
    let unreadable = Data("unreadable synthetic ledger".utf8)
    try write(directory, ledger, unreadable)
    #expect(await store.checkpointUsesSealedPasswords())
    #expect(await store.takeoverVerdict(now: now) == .damaged)
    #expect(await store.repairable(sealedPasswords: true, now: now))
    #expect(!(await store.repairable(sealedPasswords: false, now: now)))
    let repaired = try await store.admitLive(sealedPasswords: true, now: now, repairing: true)
    #expect(repaired.recovery.document["deviceId"] == "fixture")
    #expect(repaired.recovery.journal["app"]?.array == [batch(1)])
    #expect(repaired.recovery.document["scopes"]?["app"]?["rebuild"] != nil)
    let rebuilt = try await repaired.checkpoint.save(document: repaired.recovery.document)
    #expect(rebuilt.number > saved.number)
    #expect(await store.takeoverVerdict(now: now) == .admissible)
    #expect(try Data(contentsOf: directory.appending(path: ledger)) == unreadable)
    #expect(try names(directory).contains(batchName(1)))
  }

  @Test(arguments: ["garbage", ""])
  func aDamagedBatchIsRemovedAndTheReadableJournalIsKept(_ contents: String) async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try writeBatch(directory, 1)
    try write(directory, batchName(2), Data(contents.utf8))
    let admission = try await repairAndSave(directory)
    #expect(admission.recovery.removals == [batchName(2)])
    #expect(admission.recovery.recordsKnown)
    #expect(admission.recovery.journal["app"]?.array == [batch(1)])
    let left = try names(directory)
    #expect(!left.contains(batchName(2)))
    #expect(left.contains(batchName(1)))
    #expect(admission.recovery.document["scopes"]?["app"]?["rebuild"] == nil)
  }

  @Test func aReadableBatchUnderAnotherSeqOrDeviceIsRemovedLikeJavaScriptDoes() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    let misnamed = LegacySyncBatchName(scope: "app", sequence: 5)
    try write(directory, misnamed.name, sealed(["journal": ["app": [batch(4)]]], part: misnamed.part))
    let foreign = LegacySyncBatchName(scope: "app", sequence: 6)
    let other = LogFile(device: "other", seq: 6, at: now, ops: []).json
    try write(directory, foreign.name, sealed(["journal": ["app": [other]]], part: foreign.part))
    let admission = try await repairAndSave(directory)
    #expect(Set(admission.recovery.removals) == [misnamed.name, foreign.name])
    #expect(admission.recovery.journal.isEmpty)
    #expect(try names(directory) == ["sync.json", LegacySyncRecovery.stateName])
  }

  @Test func aBatchOrStateThatDecryptsToJSONSwiftCannotParseIsLeftForJavaScript() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    let id = LegacySyncBatchName(scope: "app", sequence: 1)
    let payload = try keys.seal(Data("{\"journal\":01}".utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: id.part))
    try write(directory, id.name, Data(payload.base64EncodedString().utf8))
    try write(directory, batchName(2), Data("garbage".utf8))
    let before = try names(directory)
    let store = try storage(directory)
    #expect(await store.takeoverVerdict(now: now) == .damaged)
    #expect(!(await store.repairable(sealedPasswords: false, now: now)))
    #expect(try names(directory) == before)

    let state = try installation()
    defer { try? FileManager.default.removeItem(at: state) }
    let malformed = try keys.seal(Data("{\"app\":01}".utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: nil))
    try write(state, LegacySyncRecovery.stateName, Data(malformed.base64EncodedString().utf8))
    try writeDelta(state, 1)
    let stateStore = try storage(state)
    #expect(await stateStore.takeoverVerdict(now: now) == .damaged)
    #expect(!(await stateStore.repairable(sealedPasswords: false, now: now)))
    #expect(try names(state).contains(deltaName(1)))
  }

  @Test(arguments: ["garbage", ""])
  func anUnreadableDeltaRebuildsAndTheRepairSettles(_ contents: String) async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try writeDelta(directory, 1)
    try write(directory, deltaName(2), Data(contents.utf8))
    try writeDelta(directory, 3)
    let admission = try await repairAndSave(directory)
    #expect(!admission.recovery.recordsKnown)
    #expect(admission.recovery.removals.isEmpty)
    #expect(admission.recovery.document["scopes"]?["app"]?["rebuild"]?["since"] == .number(now))
    #expect(admission.recovery.document["scopes"]?["app"]?["lastSyncedFixture"] == 1)
    let reopened = try await storage(directory).admitLive(sealedPasswords: false, now: now + 2)
    #expect(reopened.recovery.document["scopes"]?["app"]?["rebuild"]?["since"] == .number(now))
    #expect(reopened.recovery.deltaGeneration?.generation == 4)
  }

  @Test func aDeltaGapALaterGenerationAndAnUnparsableNameRebuildAndAreClearedAfterTheSave() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try writeDelta(directory, 2)
    try writeDelta(directory, 1, generation: 9)
    let unparsable = "\(LegacySyncRecovery.deltaPrefix)fixture-newer.nns"
    try write(directory, unparsable, Data("from a newer build".utf8))
    let admission = try await repairAndSave(directory)
    #expect(!admission.recovery.recordsKnown)
    #expect(admission.recovery.highestGeneration == 9)
    let left = try names(directory)
    #expect(!left.contains(unparsable))
    #expect(!left.contains(deltaName(2)))
    #expect(left.contains(deltaName(1, generation: 9)))
  }

  @Test func anUnreadableStateRebuildsEveryScopeKeepsTheJournalAndDropsItsDeltas() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try writeDelta(directory, 1)
    try writeDelta(directory, 2)
    try writeBatch(directory, 1)
    try write(directory, LegacySyncRecovery.stateName, Data("not sealed".utf8))
    let admission = try await repairAndSave(directory)
    #expect(Set(admission.recovery.removals) == [deltaName(1), deltaName(2)])
    #expect(admission.recovery.journal["app"]?.array == [batch(1)])
    let app = try #require(admission.recovery.document["scopes"]?["app"])
    #expect(app["rebuild"]?["since"] == .number(now))
    #expect(app["seq"] == 1)
    #expect(app["journal"]?.array == [batch(1)])
    let left = try names(directory)
    #expect(!left.contains(deltaName(1)) && !left.contains(deltaName(2)))
    #expect(left.contains(batchName(1)))
  }

  @Test func aStateOrBatchThatOpensInTheOtherFormatIsLeftForJavaScript() async throws {
    let state = try installation()
    defer { try? FileManager.default.removeItem(at: state) }
    let other = try LocalDocuments.seal(JSONValue.object(["app": ScopeState().json]).bookmarkText(), .state, keys: keys)
    try write(state, LegacySyncRecovery.stateName, Data(other.base64EncodedString().utf8))
    try write(state, batchName(2), Data("garbage".utf8))
    let before = try names(state)
    let store = try storage(state)
    #expect(await store.takeoverVerdict(now: now) == .damaged)
    #expect(!(await store.repairable(sealedPasswords: false, now: now)))
    await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
      try await store.admitLive(sealedPasswords: false, now: now, repairing: true)
    }
    #expect(try names(state) == before)

    let batch = try installation()
    defer { try? FileManager.default.removeItem(at: batch) }
    let id = LegacySyncBatchName(scope: "app", sequence: 1)
    let sealedBatch = try LocalDocuments.seal(JSONValue.object(["journal": ["app": [self.batch(1)]]]).bookmarkText(), .journal, part: id.part, keys: keys)
    try write(batch, id.name, Data(sealedBatch.base64EncodedString().utf8))
    try write(batch, batchName(2), Data("garbage".utf8))
    let batchStore = try storage(batch)
    #expect(!(await batchStore.repairable(sealedPasswords: false, now: now)))
    #expect(try names(batch).contains(id.name))
  }

  @Test func aRepairCutShortResumesToTheSameResult() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try writeBatch(directory, 1)
    try write(directory, batchName(2), Data("garbage".utf8))
    try write(directory, batchName(3), Data("".utf8))
    try write(directory, LegacySyncRecovery.stateName, Data("not sealed".utf8))
    try writeDelta(directory, 1)
    let killed = OSAllocatedUnfairLock(initialState: false)
    let interrupted = try storage(directory, admitted: { !killed.withLock { $0 } }, boundary: { step in
      if step == "repairRemoved" { killed.withLock { $0 = true } }
    })
    await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
      try await interrupted.admitLive(sealedPasswords: false, now: now, repairing: true)
    }
    #expect(try names(directory).count == 5)
    let admission = try await repairAndSave(directory)
    #expect(admission.recovery.journal["app"]?.array == [batch(1)])
    let name = LegacySyncRecovery.stateName
    let bytes = try Data(contentsOf: directory.appendingPathComponent(name))
    let manifest = try #require(NativeSyncCheckpointParts.Manifest.open(bytes, keys: keys, stateName: name))
    let parts = manifest.ids.map { NativeSyncCheckpointParts.name($0.text, stateName: name) }
    #expect(try names(directory) == Set(["sync.json", name, batchName(1)] + parts))
    let again = try await storage(directory).admitLive(sealedPasswords: false, now: now + 3, repairing: true)
    #expect(!again.recovery.repairing)
    #expect(again.recovery.document["scopes"]?["app"]?["journal"]?.array == [batch(1)])
  }

  @Test func theStrictAdmissionIgnoresAnUnreadableDeltaNeitherEngineReplays() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(directory, deltaName(1, generation: 2), Data("garbage".utf8))
    try write(directory, deltaName(1, generation: 1), Data("".utf8))
    let store = try storage(directory)
    #expect(await store.takeoverVerdict(now: now) == .admissible)
    let admission = try await store.admitLive(sealedPasswords: false, now: now)
    #expect(admission.recovery.recordsKnown)
  }
}
