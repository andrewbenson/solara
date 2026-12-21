import Foundation
import SolaraModel
import SolaraSyncCore
import Testing

@testable import SolaraSync

private final class RecoverySettings: SyncAdapter {
  let prefix = "set:"
  var appearance: String
  private(set) var applications = 0
  var refuses = false

  init(_ appearance: String) { self.appearance = appearance }

  func extract(_ context: ExtractContext) async throws -> Extraction? {
    Extraction(values: appearance.isEmpty ? [] : [("set:appearance", ["v": .string(appearance)])])
  }

  func apply(
    _ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords
  ) async throws -> Bool? {
    guard !refuses else { throw ApplyRefusal(changed) }
    guard let choice = visible.first(where: { $0.key == "set:appearance" })?.value["v"]?.string else { return false }
    applications += 1
    appearance = choice
    return true
  }
}

private actor RecoveryFolder: SyncTransport {
  var pending = true
  var writes: [LogFile] = []
  let peer: LogFile

  init(now: Double, seq: Double = 1, device: String = "peer", appearance: String = "light") {
    peer = LogFile(device: device, seq: seq, at: now, ops: [
      Op(k: "set:appearance", h: formatHLC(now, 0, device), v: ["v": .string(appearance)])
    ])
  }

  func read(_ scope: String, _ known: [String]) -> Listing {
    let files = [("peer", peer)] + writes.enumerated().map { ("local-\($0.offset)", $0.element) }
    return Listing(
      files: files.filter { !known.contains($0.0) }.map { ($0.0, $0.1.json.bookmarkText()) },
      pending: pending ? ["stuck"] : [], damaged: [], present: files.map(\.0) + (pending ? ["stuck"] : []))
  }

  func write(_ scope: String, _ payload: String) throws -> String {
    let id = "local-\(writes.count)"
    let value = try JSONValue.parseBookmark(payload, strictSyntax: true)
    writes.append(LogFile(json: value))
    return id
  }

  func remove(_ scope: String, _ ids: [String]) {}
  func finishDownload() { pending = false }
}

struct NativeSyncRecoveryGuardTests {
  private let now = 1_800_000_000_000.0

  private func recover(_ saved: JSONValue?) throws -> LegacySyncRecovery {
    try LegacySyncRecovery.load(
      document: ["v": 1, "deviceId": "local", "enabled": true], deltas: [], batches: [], sealedPasswords: true, now: now
    ) { name, _, _ in
      if name == LegacySyncRecovery.stateName, let saved { return .opened(["app": saved]) }
      return .missing
    }
  }

  private func run(
    _ recovery: NativeSyncRecoveryGuard, state: ScopeState, adapter: RecoverySettings, folder: RecoveryFolder, at: Double,
    journal: NativeSyncJournal? = nil
  ) async throws {
    let adapters = try await recovery.prepare([adapter], retiring: false)
    var options = ScopeOptions()
    options.bookmarkWire = true
    options.writtenKeysOnly = true
    journal?.configure(&options)
    options.willPull = recovery.beginPull
    options.willIngest = recovery.observe
    options.didClassify = recovery.classify
    options.didPull = { try recovery.afterPull(device: "local") }
    options.canCompact = { recovery.verified }
    options.canApply = recovery.permitsApply
    options.recoveryBase = recovery.applyBase
    _ = try await syncScope(
      scope: "app", state: state, transport: folder, adapters: adapters, clock: Clock(device: "local", now: { at }),
      device: "local", now: { at }, options: options)
    recovery.settle(adapters, allTypes: true)
  }

  @Test func rollbackHoldsTheOutboxUntilTheOwnSequenceIsKnown() throws {
    let state = ScopeState()
    let edit = Op(k: "set:appearance", h: formatHLC(now, 0, "local"), v: ["v": "dark"])
    state.outbox = [edit]
    state.records[edit.k] = SyncRecord(h: edit.h, v: edit.v, o: Origin("local", 1))
    let memory = try NativeSyncRecoveryMemory(recover(state.json), now: now)
    let first = NativeSyncRecoveryGuard(memory, scope: "app", state: state, now: now)
    first.classify(true)
    try first.afterPull(device: "local")
    #expect(state.outbox.isEmpty)
    #expect(!first.verified)
    let restored = ScopeState(json: state.json)
    restored.vv["local"] = 2
    restored.extra["local"] = [4]
    let next = NativeSyncRecoveryGuard(memory, scope: "app", state: restored, now: now + 1)
    next.classify(false)
    try next.afterPull(device: "local")
    #expect(restored.seq == 4)
    #expect(restored.outbox == [edit])
    #expect(restored.records[edit.k]?.o == Origin("local", 5))
    #expect(restored.unknown["rebuild"] != nil)
  }

  @Test(arguments: [false, true])
  func offlineRebuildKeepsDeletionOrRenameAcrossRelaunch(deleted: Bool) async throws {
    let state = ScopeState()
    state.unknown["rebuild"] = ["since": .number(now)]
    let memory = try NativeSyncRecoveryMemory(recover(nil), now: now)
    let first = NativeSyncRecoveryGuard(memory, scope: "app", state: state, now: now)
    _ = try await first.prepare([RecoverySettings("auto")], retiring: false)
    let restored = ScopeState(json: state.json)
    let key = "set:appearance"
    restored.records[key] = SyncRecord(h: formatHLC(now, 0, "peer"), v: ["v": "light"], o: Origin("peer", 1))
    let next = NativeSyncRecoveryGuard(memory, scope: "app", state: restored, now: now + 1)
    let adapters = try await next.prepare([RecoverySettings(deleted ? "" : "dark")], retiring: false)
    try next.afterPull(device: "local")
    let context = ExtractContext(base: { _ in nil }, queued: { _ in false }, now: now + 1,
      known: { _ in true }, remote: { restored.records[$0]?.v }, stamp: { restored.records[$0]?.h }, downloading: { false })
    let result = try await adapters[0].extract(context)
    let extraction = try #require(result)
    #expect(extraction.ignore?(key) == false)
    if deleted {
      #expect(extraction.values.isEmpty)
      #expect(restored.base[key] != nil)
    } else {
      #expect(extraction.values.first?.value == ["v": "dark"])
    }
  }

  @Test func rebuildWaitsForIncompleteFilesOnlyUntilGiveUp() throws {
    let memory = try NativeSyncRecoveryMemory(recover(nil), now: now)
    let state = ScopeState()
    state.unknown["rebuild"] = ["since": .number(now)]
    state.damaged["partial"] = now
    let waiting = NativeSyncRecoveryGuard(memory, scope: "app", state: state, now: now + 600_001)
    #expect(!waiting.permitsApply("bm:"))
    state.damaged = [:]
    state.pendingSince = ["partial": now]
    #expect(!waiting.permitsApply("bm:"))
    let later = NativeSyncRecoveryGuard(memory, scope: "app", state: state, now: now + ScopeOptions().damagedGiveUp + 1)
    #expect(later.permitsApply("bm:"))
  }

  @Test func firstLookDoesNotResendAnOlderDeliveredChoice() async throws {
    let state = ScopeState()
    state.joined = true
    let memory = try NativeSyncRecoveryMemory(recover(state.json), now: now)
    let guardState = NativeSyncRecoveryGuard(memory, scope: "app", state: state, now: now)
    let folder = RecoveryFolder(now: now)
    await folder.finishDownload()
    let adapter = RecoverySettings("dark")
    guardState.observe(.log(LogFile(device: "other", seq: 1, at: now - 1, ops: [
      Op(k: "set:appearance", h: formatHLC(now - 1, 0, "other"), v: ["v": "dark"])
    ])))
    try await run(guardState, state: state, adapter: adapter, folder: folder, at: now)
    #expect(adapter.appearance == "light")
    #expect(await folder.writes.isEmpty)
  }

  @Test func removalRequiresEveryMemberOfTheSharingCycleToRemainEligible() throws {
    let app = ScopeState()
    func record(_ value: JSONValue, _ seq: Double = 1) -> SyncRecord {
      SyncRecord(h: formatHLC(now, seq, "peer"), v: value, o: Origin("peer", seq))
    }
    app.records["prof:a"] = record(["name": "A"])
    app.records["prof:b"] = record(["name": "B"])
    app.records["share:b"] = record(["o": "a"])
    app.records["share:a"] = record(["o": "b"])
    let offer = try #require(SyncProfileRemoval.offer(root: "a", app: app, links: [:]))
    #expect(offer.ids == ["a", "b"])
    #expect(SyncProfileRemoval.offer(root: "a", app: app, links: ["local": ["syncId": "b"]]) == nil)
    app.records["prof:b"] = record(["name": "C"], 2)
    let changed = try #require(SyncProfileRemoval.offer(root: "a", app: app, links: [:]))
    #expect(changed.token != offer.token)
    app.records["prof:b"] = record(["d": true])
    #expect(SyncProfileRemoval.offer(root: "a", app: app, links: [:]) == nil)
  }

  @Test func firstLookReplaysTheRecordedCoordinatorWhileTheFolderIsPending() async throws {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Cases/guarded-recovery.json")
    let recorded = try JSONValue.parseBookmark(Data(contentsOf: file), strictSyntax: true)
    let at = try #require(recorded["now"]?.number)
    let state = ScopeState()
    state.joined = true
    var memory = try NativeSyncRecoveryMemory(recover(state.json), now: at)
    let adapter = RecoverySettings("auto")
    let folder = RecoveryFolder(now: at, appearance: try #require(recorded["peerValue"]?.string))

    func evidence() async -> JSONValue {
      let writes = await folder.writes.flatMap { $0.ops.compactMap { $0.v["v"] } }
      return ["appearance": .string(adapter.appearance), "published": .array(writes),
        "unapplied": .bool(state.unapplied.contains("set:appearance"))]
    }
    let first = NativeSyncRecoveryGuard(memory, scope: "app", state: state, now: at)
    try await run(first, state: state, adapter: adapter, folder: folder, at: at)
    #expect(!first.verified)
    #expect(adapter.applications == 0)
    #expect(await evidence() == recorded["waiting"])
    memory.baselines["app"] = first.baselines
    memory.delivered["app"] = first.delivered

    adapter.appearance = "dark"
    let later = try #require(recorded["resumeAt"]?.number)
    let second = NativeSyncRecoveryGuard(memory, scope: "app", state: state, now: later)
    try await run(second, state: state, adapter: adapter, folder: folder, at: later)
    #expect(second.verified)
    #expect(adapter.applications == 0)
    #expect(await evidence() == recorded["released"])
  }

  @Test func rebuildKeepsRefusedWorkAndAcceptsTheFolderChoiceOnce() async throws {
    let state = ScopeState()
    state.joined = true
    let recovery = try recover(nil)
    state.unknown["rebuild"] = recovery.document["scopes"]?["app"]?["rebuild"]
    var memory = try NativeSyncRecoveryMemory(recovery, now: now)
    let adapter = RecoverySettings("dark")
    adapter.refuses = true
    let folder = RecoveryFolder(now: now)
    await folder.finishDownload()
    let first = NativeSyncRecoveryGuard(memory, scope: "app", state: state, now: now)
    try await run(first, state: state, adapter: adapter, folder: folder, at: now)
    #expect(state.unapplied == ["set:appearance"])
    #expect(state.unknown["rebuild"] != nil)
    #expect(adapter.appearance == "dark")
    #expect(await folder.writes.isEmpty)

    memory.unverified.remove(JSKey("app"))
    memory.baselines["app"] = first.baselines
    memory.delivered["app"] = first.delivered
    memory.looked["app"] = first.looked
    adapter.refuses = false
    let second = NativeSyncRecoveryGuard(memory, scope: "app", state: state, now: now + 1)
    try await run(second, state: state, adapter: adapter, folder: folder, at: now + 1)
    #expect(state.unapplied.isEmpty)
    #expect(state.unknown["rebuild"] == nil)
    #expect(adapter.appearance == "light")
    #expect(adapter.applications == 1)
    #expect(await folder.writes.isEmpty)
  }

  @Test(arguments: [1.0, 3.0])
  func absentStateAdmitsAGuardedCheckpointButMalformedStateDoesNot(_ ownSequence: Double) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let keys = SyncKeys(entropy: Data(repeating: 51, count: 32))
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    let metadata: JSONValue = ["v": 1, "deviceId": "local", "enabled": true]
    try files.insert(Data(metadata.bookmarkText().utf8), at: "sync.json")
    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys)
    let admission = try await storage.admitLive(sealedPasswords: false, now: now)
    let memory = try NativeSyncRecoveryMemory(admission.recovery, now: now)
    let state = ScopeState(json: try #require(admission.recovery.document["scopes"]?["app"]))
    let recovery = NativeSyncRecoveryGuard(memory, scope: "app", state: state, now: now)
    let folder = RecoveryFolder(now: now, seq: ownSequence, device: "local")
    await folder.finishDownload()
    let adapter = RecoverySettings("dark")
    try await run(recovery, state: state, adapter: adapter, folder: folder, at: now, journal: admission.journal)
    #expect(state.seq == ownSequence)
    #expect(adapter.appearance == "light")
    var document = admission.recovery.document
    document["scopes"] = ["app": state.json]
    let saved = try await admission.checkpoint.save(document: document)
    #expect(saved.number == 1)
    let reopened = try await storage.admitLive(sealedPasswords: false, now: now + 1)
    #expect(reopened.recovery.document["seqs"]?["app"] == .number(ownSequence))
    #expect(reopened.recovery.recordsKnown)

    let payload = try keys.seal(Data("{\"app\":01}".utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: nil))
    try files.replace(Data(payload.base64EncodedString().utf8), at: LegacySyncRecovery.stateName)
    await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
      try await storage.admitLive(sealedPasswords: false, now: now + 2)
    }
    #expect(try files.read(LegacySyncRecovery.stateName) == Data(payload.base64EncodedString().utf8))
  }
}
