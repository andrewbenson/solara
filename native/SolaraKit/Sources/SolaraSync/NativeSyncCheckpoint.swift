import Foundation
import SolaraModel
import SolaraSyncCore

public actor NativeSyncCheckpoint {
  public struct Edit: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let name: String
    public let expected: DocumentRead
    public let contents: String?

    public var description: String { "Sync document edit" }
    public var debugDescription: String { description }
  }

  public enum Failure: Error, Equatable {
    case busy
    case refusedRecovery
    case invalidCheckpoint
    case refusedCheckpoint
    case refusedPrune
  }

  private let recovery: LegacySyncRecovery
  private let keys: SyncKeys
  private let stateName: String
  private let namespace: String
  private let device: String
  private let usesRecoveryCoverage: Bool
  private let read: @Sendable (String) async throws -> DocumentRead
  private let commit: @Sendable ([Edit]) async throws -> Bool
  private let recoverStorage: @Sendable () async throws -> Void
  private let segmentStorage: NativeSyncCheckpointStorage?
  private let unreadableManifest: Data?
  private var manifest: NativeSyncCheckpointParts.Manifest?
  private struct Attempt {
    let metadata: DocumentRead
    let state: DocumentRead
    let generation: Double
    let written: JSONObject
    let snapshot: JSONObject
    let manifest: NativeSyncCheckpointParts.Manifest?
  }

  private var metadata: DocumentRead
  private var state: DocumentRead
  private var generation: Double
  private var written: JSONObject
  private var savedSnapshot: JSONObject
  private var busy = false
  private var uncertain: Attempt?

  public init?(
    recovery: LegacySyncRecovery,
    keys: SyncKeys,
    metadata: DocumentRead,
    state: DocumentRead,
    enabled: Bool = NativeSyncSelection.enabled,
    rebuildingMissingState: Bool = false, usesRecoveryCoverage: Bool = false,
    read: @escaping @Sendable (String) async throws -> DocumentRead,
    recoverStorage: @escaping @Sendable () async throws -> Void = {},
    compareAndCommitDurably: @escaping @Sendable ([Edit]) async throws -> Bool
  ) throws {
    try self.init(recovery: recovery, keys: keys, metadata: metadata, state: state, enabled: enabled,
      rebuildingMissingState: rebuildingMissingState, usesRecoveryCoverage: usesRecoveryCoverage,
      read: read, recoverStorage: recoverStorage, compareAndCommitDurably: compareAndCommitDurably,
      openedState: LegacySyncLocalRead(state, kind: .state, sealedPasswords: recovery.sealedPasswords, keys: keys),
      segmentStorage: nil, manifest: nil)
  }

  private init?(
    recovery: LegacySyncRecovery, keys: SyncKeys, metadata: DocumentRead, state: DocumentRead, enabled: Bool,
    rebuildingMissingState: Bool, usesRecoveryCoverage: Bool,
    read: @escaping @Sendable (String) async throws -> DocumentRead,
    recoverStorage: @escaping @Sendable () async throws -> Void,
    compareAndCommitDurably: @escaping @Sendable ([Edit]) async throws -> Bool,
    openedState: LegacySyncLocalRead, segmentStorage: NativeSyncCheckpointStorage?, manifest: NativeSyncCheckpointParts.Manifest?,
    unreadableManifest: Data? = nil
  ) throws {
    guard enabled else { return nil }
    guard recovery.recordsKnown || (rebuildingMissingState && recovery.rebuildsUnknownState),
      !recovery.journalRefused, !recovery.legacyJournalRead.holdsJournal,
      case .admitted(let doc) = LegacySyncMetadata(metadata),
      doc["enabled"] == true, let device = doc["deviceId"]?.string, !device.isEmpty, NativeWireKeys.decode(device) != nil,
      ["v", "enabled", "deviceId", "folder", "installation", "joinTransaction", "stopGeneration", "bootstrap", "profiles", "types", "retired"]
        .allSatisfy({ doc[$0] == recovery.document[$0] }),
      openedState == recovery.stateRead
    else { throw Failure.refusedRecovery }

    if doc["v"] == 2 {
      guard let phase = doc["bootstrap"]?["phase"], phase == "ready" || phase == "onboarding-completed",
        let transaction = doc["joinTransaction"]?.string
      else { throw Failure.refusedRecovery }
      namespace = "sync-pairing-\(transaction)-"
    } else {
      namespace = ""
    }
    stateName = namespace + LegacySyncRecovery.stateName
    self.recovery = recovery
    self.keys = keys
    self.device = device
    self.usesRecoveryCoverage = usesRecoveryCoverage
    self.read = read
    self.recoverStorage = recoverStorage
    commit = compareAndCommitDurably
    self.metadata = metadata
    self.segmentStorage = segmentStorage
    self.unreadableManifest = unreadableManifest
    self.manifest = manifest
    self.state = state
    generation = recovery.highestGeneration
    written = doc["seqs"]?.object ?? [:]
    savedSnapshot = recovery.stateRead.value?.object ?? [:]
  }

  public init?(
    recovery: LegacySyncRecovery,
    keys: SyncKeys,
    metadata: DocumentRead,
    state: DocumentRead,
    storage: NativeSyncCheckpointStorage,
    enabled: Bool = NativeSyncSelection.enabled,
    rebuildingMissingState: Bool = false, usesRecoveryCoverage: Bool = false
  ) throws {
    try self.init(
      recovery: recovery, keys: keys, metadata: metadata, state: state, enabled: enabled, rebuildingMissingState: rebuildingMissingState,
      usesRecoveryCoverage: usesRecoveryCoverage,
      read: { try await storage.read($0) },
      recoverStorage: { try await storage.recover() },
      compareAndCommitDurably: { try await storage.compareAndCommit($0) })
  }

  init?(
    recovery: LegacySyncRecovery, keys: SyncKeys, metadata: DocumentRead, state: DocumentRead,
    storage: NativeSyncCheckpointStorage, rebuildingMissingState: Bool, usesRecoveryCoverage: Bool,
    openedState: LegacySyncLocalRead, manifest: NativeSyncCheckpointParts.Manifest?, unreadableManifest: Data?
  ) throws {
    try self.init(recovery: recovery, keys: keys, metadata: metadata, state: state, enabled: true,
      rebuildingMissingState: rebuildingMissingState, usesRecoveryCoverage: usesRecoveryCoverage,
      read: { try await storage.read($0) }, recoverStorage: { try await storage.recover() },
      compareAndCommitDurably: { try await storage.compareAndCommit($0) },
      openedState: openedState, segmentStorage: storage, manifest: manifest, unreadableManifest: unreadableManifest)
  }

  public struct Generation: Sendable {
    public let number: Double
    public let epoch: String
  }

  @discardableResult
  public func save(document: JSONObject, pruning: JSONObject = [:]) async throws -> Generation {
    guard !busy else { throw Failure.busy }
    busy = true
    defer { busy = false }
    try Task.checkCancellation()
    try await reloadAfterRefusal()

    guard document["enabled"] == true, document["deviceId"] == .string(device),
      ["v", "folder", "installation", "joinTransaction", "stopGeneration", "bootstrap"].allSatisfy({ document[$0] == recovery.document[$0] }),
      let scopes = document["scopes"]?.object,
      generation >= 0, generation.rounded() == generation, generation < 9_007_199_254_740_991
    else { throw Failure.invalidCheckpoint }

    var cursors: JSONObject = [:]
    for (scope, value) in scopes {
      guard !scope.jsStartsWith("~"), NativeWireKeys.decode(scope) != nil, readableScope(value),
        let seq = value["seq"]?.number, validSequence(seq)
      else { throw Failure.invalidCheckpoint }
      let pending = value["journal"]?.array ?? []
      let cursor = seq - Double(pending.count)
      let prior = written[scope]?.number ?? 0
      var covered = value["vv"]?[device]?.number ?? 0
      if usesRecoveryCoverage {
        let sparse = value["extra"]?[device]?.array?.compactMap(\.number) ?? []
        let revivalFloor = recovery.revivalBatches[scope] == nil ? 0 : recovery.document["retired"]?[scope]?.number ?? 0
        guard sparse.allSatisfy(validSequence), validSequence(revivalFloor) else { throw Failure.invalidCheckpoint }
        covered = max(covered, sparse.max() ?? 0, revivalFloor)
      }
      guard cursor >= prior, cursor >= 0, cursor <= max(prior, covered),
        pending.enumerated().allSatisfy({ index, batch in
          batch["seq"] == .number(cursor + Double(index) + 1) && batch["device"] == .string(device)
        })
      else { throw Failure.invalidCheckpoint }
      cursors[scope] = .number(cursor)
    }
    for (scope, cursor) in written where scopes[scope] == nil {
      guard let retired = document["retired"]?[scope]?.number, let seq = cursor.number,
        validSequence(retired), retired >= seq
      else { throw Failure.invalidCheckpoint }
    }

    var meta = document
    meta["scopes"] = nil
    meta["seqs"] = .object(cursors)
    var snapshot = scopes
    if savedSnapshot["~n"] == .number(generation), savedSnapshot["~device"] == .string(device),
      let savedEpoch = savedSnapshot["~epoch"]?.string, let epoch = NativeWireKeys.decode(savedEpoch),
      case .admitted(var prior) = LegacySyncMetadata(metadata) {
      snapshot["~n"] = .number(generation)
      snapshot["~epoch"] = .string(savedEpoch)
      snapshot["~device"] = .string(device)
      prior["scopes"] = nil
      let priorSyncTime = prior["lastSyncedAt"]
      prior["lastSyncedAt"] = meta["lastSyncedAt"]
      if snapshot == savedSnapshot, meta == prior, checkpointMatchesPasswordFormat() {
        let priorText = metadata.contents
        let text = meta["lastSyncedAt"] == priorSyncTime
          ? priorText : try strictText(LegacySyncMetadata.diskDocument(meta))
        try await apply([
          Edit(name: "sync.json", expected: metadata, contents: text),
          Edit(name: stateName, expected: state, contents: state.contents),
        ], failure: .refusedCheckpoint)
        if let text { metadata = .contents(text) }
        try await prune(pruning, scopes: scopes, cursors: cursors)
        return Generation(number: generation, epoch: epoch)
      }
    }
    let next = generation + 1
    let epoch = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    snapshot["~n"] = .number(next)
    snapshot["~epoch"] = .string(BookmarkString.encode(epoch))
    snapshot["~device"] = .string(device)
    let ciphertext: String
    let parts: NativeSyncCheckpointParts?
    if segmentStorage != nil {
      let prepared = try NativeSyncCheckpointParts.prepare(snapshot, previous: savedSnapshot, manifest: manifest,
        sealedPasswords: recovery.sealedPasswords, keys: keys, stateName: stateName)
      parts = prepared
      ciphertext = try prepared.manifest.seal(keys: keys, stateName: stateName)
      meta["checkpointFormat"] = 1
    } else {
      parts = nil
      meta["checkpointFormat"] = nil
      let body = try strictText(snapshot)
      do {
        if recovery.sealedPasswords {
          ciphertext = try LocalDocuments.seal(body, .state, keys: keys).base64EncodedString()
        } else {
          ciphertext = try keys.seal(Data(body.utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: nil)).base64EncodedString()
        }
      } catch { throw Failure.invalidCheckpoint }
    }
    let metaText = try strictText(LegacySyncMetadata.diskDocument(meta))
    let edits = [
      Edit(name: "sync.json", expected: metadata, contents: metaText),
      Edit(name: stateName, expected: state, contents: ciphertext),
    ]
    let attempt = Attempt(metadata: .contents(metaText), state: .contents(ciphertext), generation: next, written: cursors,
      snapshot: snapshot, manifest: parts?.manifest)
    do {
      if let segmentStorage, let parts {
        let committed: Bool
        do {
          committed = try await segmentStorage.compareAndCommit(edits, parts: parts,
            unreadableManifest: state.contents == nil ? unreadableManifest : nil)
        }
        catch is CancellationError { throw CancellationError() }
        catch { throw Failure.refusedCheckpoint }
        guard committed else { throw Failure.refusedCheckpoint }
      } else {
        try await apply(edits, failure: .refusedCheckpoint)
      }
    } catch {
      uncertain = attempt
      throw error
    }
    accept(attempt)
    try Task.checkCancellation()
    try await prune(pruning, scopes: scopes, cursors: cursors)
    return Generation(number: next, epoch: epoch)
  }

  private func checkpointMatchesPasswordFormat() -> Bool {
    if segmentStorage != nil { return manifest?.sealedPasswords == recovery.sealedPasswords }
    guard recovery.sealedPasswords else { return true }
    guard let text = state.contents, let bytes = Data(base64Encoded: text) else { return false }
    return (try? keys.open(bytes, scopeTag: "local", fileId: LocalDocuments.Kind.state.fileId)) != nil
  }

  private func reloadAfterRefusal() async throws {
    guard let uncertain else { return }
    let currentMetadata: DocumentRead
    let currentState: DocumentRead
    do {
      try await recoverStorage()
      try Task.checkCancellation()
      currentMetadata = try await read("sync.json")
      try Task.checkCancellation()
      currentState = try await read(stateName)
      try Task.checkCancellation()
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw Failure.refusedRecovery
    }
    if exactRead(currentMetadata, metadata), exactRead(currentState, state) {
      self.uncertain = nil
    } else if exactRead(currentMetadata, uncertain.metadata), exactRead(currentState, uncertain.state) {
      accept(uncertain)
    } else {
      throw Failure.refusedRecovery
    }
  }

  private func accept(_ attempt: Attempt) {
    metadata = attempt.metadata
    state = attempt.state
    generation = attempt.generation
    written = attempt.written
    savedSnapshot = attempt.snapshot
    manifest = attempt.manifest
    uncertain = nil
  }

  private func exactRead(_ a: DocumentRead, _ b: DocumentRead) -> Bool {
    switch (a, b) {
    case (.contents(let a), .contents(let b)): a.utf8.elementsEqual(b.utf8)
    case (.missing, .missing): true
    default: false
    }
  }

  private func prune(_ candidates: JSONObject, scopes: JSONObject, cursors: JSONObject) async throws {
    var edits: [Edit] = []
    for (scope, list) in candidates {
      guard let batches = list.array, let value = scopes[scope], let cursor = cursors[scope]?.number,
        recovery.revivalBatches[scope] == nil, value["rebuild"] == nil
      else { continue }
      let replica = ScopeState(json: value)
      var seen = Set<Double>()
      for batch in batches {
        try Task.checkCancellation()
        guard readableBatch(batch), batch["device"] == .string(device), let seq = batch["seq"]?.number,
          validSequence(seq), seq > 0, seq <= cursor,
          isApplied(replica, Origin(device, seq)), seen.insert(seq).inserted,
          preserves(batch, device: device, seq: seq, in: replica)
        else { continue }

        let id = LegacySyncBatchName(scope: scope, sequence: seq)
        let name = namespace + id.name
        let saved: DocumentRead
        do { saved = try await read(name) } catch is CancellationError { throw CancellationError() }
        catch { throw Failure.refusedPrune }
        try Task.checkCancellation()
        let opened = LegacySyncLocalRead(saved, kind: .journal, part: id.part, sealedPasswords: recovery.sealedPasswords, keys: keys)
        if opened == .missing { continue }
        guard opened == .opened(["journal": [scope: [batch]]]) else { throw Failure.refusedPrune }
        edits.append(Edit(name: name, expected: saved, contents: nil))
      }
    }
    guard !edits.isEmpty else { return }
    edits.append(Edit(name: "sync.json", expected: metadata, contents: metadata.contents))
    edits.append(Edit(name: stateName, expected: state, contents: state.contents))
    do {
      try await apply(edits, failure: .refusedPrune)
    } catch {
      uncertain = Attempt(metadata: metadata, state: state, generation: generation, written: written, snapshot: savedSnapshot, manifest: manifest)
      throw error
    }
    try Task.checkCancellation()
  }

  private func apply(_ edits: [Edit], failure: Failure) async throws {
    try Task.checkCancellation()
    do { guard try await commit(edits) else { throw failure } }
    catch is CancellationError { throw CancellationError() }
    catch { throw failure }
  }

  private func preserves(_ batch: JSONValue, device: String, seq: Double, in scope: ScopeState) -> Bool {
    LogFile(json: batch).ops.allSatisfy { op in
      guard let record = scope.records[op.k] else { return false }
      return jsKeyPrecedes(op.h, record.h) ||
        (op.h.jsEquals(record.h) && op.v == record.v && record.o.seq == seq && record.o.device.jsEquals(device))
    }
  }

  private func strictText(_ value: JSONObject) throws -> String {
    let text = JSONValue.object(value).bookmarkText()
    guard (try? JSONValue.parseBookmark(text, strictSyntax: true)) == .object(value) else { throw Failure.invalidCheckpoint }
    return text
  }

  private func validSequence(_ value: Double) -> Bool {
    value >= 0 && value <= 9_007_199_254_740_991 && value.rounded() == value
  }
}

private extension DocumentRead {
  var contents: String? {
    if case .contents(let text) = self { return text }
    return nil
  }
}
