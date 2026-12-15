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
    Extraction(values: [("set:appearance", ["v": .string(appearance)])])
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
