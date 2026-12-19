import CryptoKit
import Foundation
import SolaraModel
import SolaraSyncCore

public struct NativeSyncRecoveryAdmission: Sendable {
  public let recovery: LegacySyncRecovery
  public let checkpoint: NativeSyncCheckpoint
  public let journal: NativeSyncJournal
}

public actor NativeSyncCheckpointStorage {
  public enum Failure: Error, Equatable {
    case refused
    case pendingRecovery
  }

  enum Step: String, CaseIterable {
    case stateStaged, prepared, stateWritten, metadataWritten
  }

  private struct Replacement: Codable {
    let name: String
    let before: Data?
    let after: Data

    init(name: String, before: Data?, after: Data) {
      self.name = name
      self.before = before.map { Data(SHA256.hash(data: $0)) }
      self.after = after
    }

    func matchesBefore(_ bytes: Data?) -> Bool {
      before == bytes.map { Data(SHA256.hash(data: $0)) }
    }
  }

  private struct LegacyTransaction: Codable {
    let state: Replacement
    let metadata: Replacement
  }

  private struct StagedTransaction: Codable {
    let stateName: String
    let beforeState: Data?
    let afterState: Data
    let metadata: Replacement
  }

  private static let stagedState = "sync-checkpoint-state.nns"
  private static let marker = "sync-checkpoint.nns"
  private static let metadataName = "sync.json"
  private let directory: URL
  private let files: LocalDocuments.CheckpointFiles
  private let journals: LocalDocuments.JournalFiles
  private let keys: SyncKeys
  private let admitted: @Sendable () -> Bool
  private let pruningIsAnchored: @Sendable () -> Bool
  private let boundary: @Sendable (String) -> Void
  private var verifiedParts: [JSKey: LocalDocuments.CheckpointFiles.PartStamp] = [:]

  public init(
    directory: URL, keys: SyncKeys, admitted: @escaping @Sendable () -> Bool = { true },
    pruningIsAnchored: @escaping @Sendable () -> Bool = { false },
    boundary: @escaping @Sendable (String) -> Void = { _ in }
  ) throws {
    self.directory = directory
    files = try LocalDocuments.CheckpointFiles(directory: directory)
    journals = try LocalDocuments.JournalFiles(directory: directory)
    self.keys = keys
    self.admitted = admitted
    self.pruningIsAnchored = pruningIsAnchored
    self.boundary = boundary
  }

  public init(directory: URL, entropy: Data, admitted: @escaping @Sendable () -> Bool = { true }) throws {
    try self.init(directory: directory, keys: SyncKeys(entropy: entropy), admitted: admitted)
  }

  public static func savePreferences(
    directory: URL, expected: String?, contents: String, admitted: @Sendable () -> Bool
  ) throws -> Bool {
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    return try files.withExclusiveAccess(wait: true) {
      guard admitted(), try files.readCurrent(Self.marker) == nil,
        try files.readCurrent(Self.metadataName) == expected.map({ Data($0.utf8) }),
        case .admitted(let next) = LegacySyncMetadata(.contents(contents)) else { return false }
      switch LegacySyncMetadata(expected.map(DocumentRead.contents) ?? .missing) {
      case .admitted(let prior):
        guard ["checkpointFormat", "v", "enabled", "deviceId", "joinTransaction", "setupAt",
          "stopGeneration", "bootstrap", "installation"].allSatisfy({ next[$0] == prior[$0] }),
          prior["enabled"] != true || next["folder"] == prior["folder"]
        else { return false }
      case .missing:
        guard next["enabled"] == false else { return false }
      case .refused: return false
      }
      guard admitted() else { return false }
      try files.replace(Data(contents.utf8), at: Self.metadataName)
      return true
    }
  }

  public static func clearInactiveCheckpoint(
    directory: URL, expected: String, stopped: Bool, discardRetiredMarker: Bool = false, admitted: @Sendable () -> Bool
  ) throws -> Bool {
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    return try files.withExclusiveAccess(wait: true) {
      guard admitted(), try files.readCurrent(metadataName) == Data(expected.utf8),
        case .admitted(let doc) = LegacySyncMetadata(.contents(expected)), doc["checkpointFormat"] != 1,
        doc["enabled"] == .bool(!stopped)
      else { return false }
      if stopped, discardRetiredMarker {
        guard admitted() else { return false }
        try files.remove(marker)
        try files.remove(stagedState)
      } else if try files.readCurrent(marker) != nil {
        return false
      }
      if stopped, doc["v"] == 2, doc["joinTransaction"] == nil { return true }
      guard let state = stateName(for: doc), admitted() else { return false }
      if stopped { try files.remove(state) }
      for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
        where NativeSyncCheckpointParts.isPart(name, stateName: state) {
        guard admitted() else { return false }
        try files.remove(name)
      }
      return true
    }
  }

  public static func saveLiveCheckpoint(
    directory: URL, entropy: Data, document: JSONObject, pruning: JSONObject,
    admitted: @escaping @Sendable () -> Bool = { true },
    pruningIsAnchored: @escaping @Sendable () -> Bool, sealedPasswords: Bool
  ) async throws -> NativeSyncCheckpoint.Generation {
    let keys = SyncKeys(entropy: entropy)
    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys, admitted: admitted, pruningIsAnchored: pruningIsAnchored)
    let admission = try await storage.admitLive(
      sealedPasswords: sealedPasswords, now: Date().timeIntervalSince1970 * 1000,
      allowMissingState: false)
    return try await admission.checkpoint.save(document: document, pruning: pruningIsAnchored() ? pruning : [:])
  }

  public func admitLive(sealedPasswords: Bool, now: Double) throws -> NativeSyncRecoveryAdmission {
    try admitLive(sealedPasswords: sealedPasswords, now: now, allowMissingState: true)
  }

  public func admitLive(sealedPasswords: Bool, now: Double, repairing: Bool) throws -> NativeSyncRecoveryAdmission {
    guard repairing else { return try admitLive(sealedPasswords: sealedPasswords, now: now) }
    return try admitReplica(sealedPasswords: sealedPasswords, now: now, repairing: true, expectedMetadata: nil)
  }

  public func admitReplica(
    sealedPasswords: Bool, now: Double, repairing: Bool, expectedMetadata: String?,
    requireAuthenticatedManifest: Bool = false
  ) throws -> NativeSyncRecoveryAdmission {
    try recover()
    return try files.withExclusiveAccess(wait: true) {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      do {
        return try admission(sealedPasswords: sealedPasswords, now: now, allowMissingState: true)
      } catch Failure.refused {
        if let expectedMetadata {
          guard try files.read(Self.metadataName) == Data(expectedMetadata.utf8) else { throw Failure.refused }
        }
        if !repairing {
          guard let expectedMetadata, case .admitted(let metadata) = LegacySyncMetadata(.contents(expectedMetadata)),
            metadata["checkpointFormat"] == 1 else { throw Failure.refused }
        }
        return try admission(sealedPasswords: sealedPasswords, now: now, allowMissingState: true,
          repair: .perform, requireAuthenticatedManifest: requireAuthenticatedManifest)
      }
    }
  }

  public func repairable(sealedPasswords: Bool, now: Double) -> Bool {
    let planned = try? files.withExclusiveAccess(wait: true) { () throws -> Bool in
      guard admitted(), try files.read(Self.marker) == nil else { return false }
      _ = try admission(sealedPasswords: sealedPasswords, now: now, allowMissingState: true, repair: .plan)
      return true
    }
    return planned == true && admitted()
  }

  public func hasSealedLocalEvidence() throws -> Bool {
    try files.withExclusiveAccess {
      try checkAdmission()
      let metadata = try documentRead(files.read(Self.metadataName))
      guard let text = metadata.contentsForCheckpoint, let state = Self.stateName(for: text) else { throw Failure.refused }
      let namespace = state.jsSlice(0, -LegacySyncRecovery.stateName.jsLength)
      if authenticatesSealed(try files.read(state), kind: .state) { return true }
      if authenticatesSealed(try files.readEvidence(namespace + LegacySyncRecovery.journalName), kind: .journal) { return true }
      for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
        try checkAdmission()
        guard name.jsStartsWith(namespace) else { continue }
        let local = name.jsSlice(namespace.jsLength)
        if let batch = LegacySyncBatchName.parse(local),
          authenticatesSealed(try files.readEvidence(name), kind: .journal, part: batch.part) { return true }
        if let delta = LegacySyncDeltaName.parse(local),
          authenticatesSealed(try files.readEvidence(name), kind: .state, part: delta.part) { return true }
      }
      return false
    }
  }

  private func authenticatesSealed(_ bytes: Data?, kind: LocalDocuments.Kind, part: String? = nil) -> Bool {
    guard let bytes, let text = String(data: bytes, encoding: .utf8), let envelope = Data(base64Encoded: text),
      part == nil || part.flatMap(NativeWireKeys.decode) != nil
    else { return false }
    return (try? keys.open(envelope, scopeTag: "local", fileId: kind.fileId(part: part.flatMap(NativeWireKeys.decode)))) != nil
  }

  public func removeSupersededDeltas(sealedPasswords: Bool, generation: Double) throws {
    try removeDeltas(sealedPasswords: sealedPasswords, generation: generation, epoch: nil, candidates: nil)
  }

  public func removeObsoleteDeltas(
    recovery: LegacySyncRecovery, checkpoint: NativeSyncCheckpoint.Generation
  ) throws {
    guard recovery.recordsKnown, let device = recovery.document["deviceId"]?.string else { return }
    let candidates = recovery.removals.filter { name in
      guard let id = LegacySyncDeltaName.parse(name) else { return false }
      return id.device.jsEquals(device) && id.generation < checkpoint.number - 1
    }
    guard !candidates.isEmpty else { return }
    try removeDeltas(sealedPasswords: recovery.sealedPasswords, generation: checkpoint.number,
      epoch: checkpoint.epoch, candidates: candidates)
  }

  private func removeDeltas(
    sealedPasswords: Bool, generation: Double, epoch: String?, candidates: [String]?
  ) throws {
    try files.withExclusiveAccess(wait: true) {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      let metadata = try documentRead(files.read(Self.metadataName))
      guard case .admitted(let document) = LegacySyncMetadata(metadata), let device = document["deviceId"]?.string,
        let text = metadata.contentsForCheckpoint, let stateName = Self.stateName(for: text)
      else { throw Failure.refused }
      let rawState = try files.read(stateName)
      let header: JSONValue?
      if document["checkpointFormat"] == 1 {
        guard let manifest = NativeSyncCheckpointParts.Manifest.open(rawState, keys: keys, stateName: stateName),
          sealedPasswords || !manifest.sealedPasswords else { throw Failure.refused }
        try requireParts(manifest.ids, stateName: stateName, verifyUnseen: true)
        header = .object(manifest.header)
      } else {
        header = LegacySyncLocalRead(try documentRead(rawState), kind: .state, sealedPasswords: sealedPasswords, keys: keys).value
      }
      guard header?["~n"] == .number(generation), header?["~device"] == .string(device),
        epoch == nil || header?["~epoch"] == epoch.map({ .string(BookmarkString.encode($0)) })
      else { throw Failure.refused }
      let namespace = stateName.jsSlice(0, -LegacySyncRecovery.stateName.jsLength)
      let listing = try candidates ?? FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter { $0.jsStartsWith(namespace + LegacySyncRecovery.deltaPrefix) }
        .map { $0.jsSlice(namespace.jsLength) }
      for name in listing {
        let id = LegacySyncDeltaName.parse(name)
        if let id, id.device.jsEquals(device), id.generation >= generation - 1 { continue }
        try checkAdmission()
        if candidates != nil {
          guard let id, id.device.jsEquals(device), pruningIsAnchored() else { throw Failure.refused }
        }
        try files.removeEvidence(namespace + name)
        boundary(candidates == nil ? "repairDeltaRemoved" : "obsoleteDeltaRemoved")
      }
    }
  }

  public enum TakeoverVerdict: Sendable, Equatable {
    case admissible
    case damaged
    case indeterminate
  }

  public func checkpointUsesSealedPasswords() -> Bool {
    guard let metadata = try? documentRead(files.readCurrent(Self.metadataName)),
      case .admitted(let document) = LegacySyncMetadata(metadata),
      document["enabled"] == true, document["checkpointFormat"] == 1
    else { return false }
    guard let name = Self.stateName(for: document), let state = try? files.readCurrent(name) else { return true }
    return NativeSyncCheckpointParts.Manifest.open(state, keys: keys, stateName: name)?.sealedPasswords ?? true
  }

  public func recoverReplicaSealing(latched: Bool, latch: @Sendable () -> Void) throws {
    guard !latched else { return }
    try recover()
    try checkAdmission()
    if checkpointUsesSealedPasswords() { latch() }
  }

  public func takeoverVerdict(now: Double) -> TakeoverVerdict {
    let verdict = try? files.withExclusiveAccess(wait: true) { () throws -> TakeoverVerdict in
      guard admitted(), try files.read(Self.marker) == nil,
        let text = try? documentRead(files.read(Self.metadataName)).contentsForCheckpoint,
        let name = Self.stateName(for: text)
      else { return .indeterminate }
      let segmented: OpenedCheckpoint?
      if case .admitted(let document) = LegacySyncMetadata(.contents(text)), document["checkpointFormat"] == 1 {
        if let manifest = NativeSyncCheckpointParts.Manifest.open(try files.read(name), keys: keys, stateName: name) {
          segmented = try openSegmentedState(manifest, name: name, sealedPasswords: manifest.sealedPasswords)
        } else {
          segmented = (.refused, nil)
        }
      } else {
        segmented = nil
      }
      let formats = segmented?.manifest?.sealedPasswords == true ? [true] : [false, true]
      var damaged = true
      for sealedPasswords in formats {
        do {
          var opened = segmented
          if sealedPasswords, let segmented, let manifest = segmented.manifest, !manifest.sealedPasswords,
            let snapshot = segmented.read.value?.object {
            let converted = try NativeSyncCheckpointParts.sealingPasswords(in: snapshot, keys: keys)
            opened = (.opened(.object(converted)), manifest)
          }
          _ = try admission(sealedPasswords: sealedPasswords, now: now, allowMissingState: true, opened: opened)
          return .admissible
        } catch Failure.refused {
        } catch {
          damaged = false
        }
      }
      return damaged ? .damaged : .indeterminate
    }
    return admitted() ? verdict ?? .indeterminate : .indeterminate
  }

  private func admitLive(
    sealedPasswords: Bool, now: Double, allowMissingState: Bool
  ) throws -> NativeSyncRecoveryAdmission {
    try recover()
    return try files.withExclusiveAccess(wait: true) {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      return try admission(sealedPasswords: sealedPasswords, now: now, allowMissingState: allowMissingState)
    }
  }

  private enum Repair {
    case plan, perform
  }

  private typealias OpenedCheckpoint = (read: LegacySyncLocalRead, manifest: NativeSyncCheckpointParts.Manifest?)

  private func admission(
    sealedPasswords: Bool, now: Double, allowMissingState: Bool, repair: Repair? = nil,
    requireAuthenticatedManifest: Bool = false, opened: OpenedCheckpoint? = nil
  ) throws -> NativeSyncRecoveryAdmission {
    let metadata = try documentRead(files.read(Self.metadataName))
    guard case .admitted(let before) = LegacySyncMetadata(metadata),
      let metadataText = metadata.contentsForCheckpoint, let stateName = Self.stateName(for: metadataText)
    else { throw Failure.refused }
    let namespace = stateName.jsSlice(0, -LegacySyncRecovery.stateName.jsLength)
    let rawState = try files.read(stateName)
    let segmented = before["checkpointFormat"] == 1
    let unreadableManifest = segmented && repair != nil && (try? documentRead(rawState)) == nil ? rawState : nil
    let savedState = try unreadableManifest == nil ? documentRead(rawState) : .failure("Invalid manifest encoding")
    let openedState = try opened ?? openState(rawState, name: stateName, segmented: segmented, sealedPasswords: sealedPasswords)
    if requireAuthenticatedManifest, segmented, rawState != nil, openedState.manifest == nil { throw Failure.refused }
    guard !segmented || sealedPasswords || openedState.manifest?.sealedPasswords == false else { throw Failure.refused }
    let listing = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    let deltas = listing.filter { $0.jsStartsWith(namespace + LegacySyncRecovery.deltaPrefix) }
    let batches = listing.filter { $0.jsStartsWith(namespace + LegacySyncRecovery.batchPrefix) }
    var reads = JSMap<DocumentRead>([(LegacySyncRecovery.stateName, savedState)])
    for name in deltas + batches + [namespace + LegacySyncRecovery.journalName] {
      try checkAdmission()
      let journal = name.jsEquals(namespace + LegacySyncRecovery.journalName)
      let local = name.jsSlice(namespace.jsLength)
      if !journal, LegacySyncBatchName.parse(local) == nil, LegacySyncDeltaName.parse(local) == nil { throw Failure.refused }
      let bytes = try files.readEvidence(name)
      let read = try journal ? documentRead(bytes) : evidenceRead(bytes)
      reads[local] = read
    }
    let header = openedState.manifest?.header
    let generationFloor = header?["~device"] == before["deviceId"] ? header?["~n"]?.number ?? 0 : 0
    let baseGeneration = openedState.read.value?["~n"]?.number ?? header?["~n"]?.number
    var firstBatches: [JSKey: [Double: JSONValue]] = [:]
    let recovery = try LegacySyncRecovery.load(
      document: before, deltas: deltas.map { $0.jsSlice(namespace.jsLength) },
      batches: batches.map { $0.jsSlice(namespace.jsLength) }, sealedPasswords: sealedPasswords, now: now,
      repairing: repair != nil, generationFloor: generationFloor
    ) { name, kind, part in
      try checkAdmission()
      if name == LegacySyncRecovery.stateName { return openedState.read }
      let read = reads[name] ?? .missing
      let opened = LegacySyncLocalRead(read, kind: kind, part: part, sealedPasswords: sealedPasswords, keys: keys)
      if kind == .journal {
        guard !opened.holdsJournal else { throw Failure.refused }
        if let value = opened.value {
          guard let lists = value["journal"]?.object,
            lists.values.allSatisfy({ $0.array?.allSatisfy { readableBatch($0) } == true })
          else { throw Failure.refused }
          if savedState == .contents("") && !segmented {
            if let id = LegacySyncBatchName.parse(name), lists.count != 1 || lists[id.scope] == nil { throw Failure.refused }
            for (scope, list) in lists {
              for batch in list.array ?? [] {
                guard let sequence = batch["seq"]?.number, batch["device"] == before["deviceId"],
                  batch["ops"]?.array?.isEmpty == false else { throw Failure.refused }
                if let previous = firstBatches[JSKey(scope), default: [:]].updateValue(batch, forKey: sequence),
                  previous != batch { throw Failure.refused }
              }
            }
          }
        } else if part != nil {
          throw Failure.refused
        }
      }
      if let delta = LegacySyncDeltaName.parse(name), delta.generation >= (baseGeneration ?? 0), opened.value == nil {
        throw Failure.refused
      }
      return opened
    }
    let explicitClear = batches.isEmpty && reads[LegacySyncRecovery.journalName] == .contents("")
      && before["profiles"]?.object?.isEmpty == true
      && (before["seqs"] == nil || before["seqs"]?.object?.values.allSatisfy { $0 == .number(0) } == true)
    let blankAllowed = savedState == .contents("") && !segmented && deltas.isEmpty
      && recovery.removals.isEmpty && (explicitClear || Self.firstJournalCovers(before, journal: recovery.journal))
    var rebuildingMissing = allowMissingState && !segmented && (savedState == .missing || blankAllowed) && deltas.isEmpty
    if repair != nil {
      guard recovery.repairing, (segmented || !openedState.read.holdsJournal),
        recovery.recordsKnown || recovery.rebuildsUnknownState,
        segmented || savedState != .contents("") || blankAllowed
      else { throw Failure.refused }
      rebuildingMissing = !recovery.recordsKnown
    } else if allowMissingState {
      guard (recovery.recordsKnown || rebuildingMissing), recovery.removals.allSatisfy({
        $0.jsStartsWith(LegacySyncRecovery.deltaPrefix)
      }) else { throw Failure.refused }
    }
    guard let checkpoint = try NativeSyncCheckpoint(
      recovery: recovery, keys: keys, metadata: metadata, state: savedState, storage: self,
      rebuildingMissingState: rebuildingMissing, usesRecoveryCoverage: allowMissingState,
      openedState: openedState.read, manifest: openedState.read.value == nil ? nil : openedState.manifest,
      unreadableManifest: unreadableManifest
    ), let journal = try NativeSyncJournal(
      recovery: recovery, keys: keys, enabled: true, rebuildingMissingState: rebuildingMissing,
      read: { try await self.read($0) },
      insertDurablyIfAbsent: { try await self.insertBatch($0, contents: $1) },
      published: { [boundary] in boundary("journalPublished") }
    ) else { throw Failure.refused }
    try checkAdmission()
    if repair == .perform {
      for name in recovery.removals {
        try checkAdmission()
        try files.removeEvidence(namespace + name)
        boundary("repairRemoved")
      }
    }
    return NativeSyncRecoveryAdmission(recovery: recovery, checkpoint: checkpoint, journal: journal)
  }

  private static func firstJournalCovers(_ document: JSONObject, journal: JSONObject) -> Bool {
    guard document["v"] == 1, let sequences = (document["seqs"] ?? [:]).object,
      let profiles = document["profiles"]?.object, !journal.isEmpty else { return false }
    var scopes: Set<JSKey> = [JSKey("app")]
    for link in profiles.values {
      guard let id = link["syncId"]?.string, !id.isEmpty else { return false }
      scopes.insert(JSKey("p:" + id))
    }
    guard sequences.keys.allSatisfy({ scopes.contains(JSKey($0)) }), journal.keys.allSatisfy({ scopes.contains(JSKey($0)) }) else { return false }
    for scope in scopes.map(\.text) {
      guard let written = (sequences[scope] ?? 0).number, written >= 0,
        let batches = journal[scope]?.array, !batches.isEmpty, written <= Double(batches.count),
        written.rounded() == written else { return false }
      for (index, batch) in batches.enumerated() {
        guard batch["seq"] == .number(Double(index + 1)), batch["device"] == document["deviceId"] else { return false }
      }
    }
    return true
  }

  private func openState(
    _ bytes: Data?, name: String, segmented: Bool, sealedPasswords: Bool
  ) throws -> OpenedCheckpoint {
    guard segmented else {
      return (LegacySyncLocalRead(try documentRead(bytes), kind: .state, sealedPasswords: sealedPasswords, keys: keys), nil)
    }
    guard let manifest = NativeSyncCheckpointParts.Manifest.open(bytes, keys: keys, stateName: name) else {
      return (.refused, nil)
    }
    return try openSegmentedState(manifest, name: name, sealedPasswords: sealedPasswords)
  }

  private func openSegmentedState(
    _ manifest: NativeSyncCheckpointParts.Manifest, name: String, sealedPasswords: Bool
  ) throws -> OpenedCheckpoint {
    do {
      let snapshot = try authenticateParts { read in
        try NativeSyncCheckpointParts.load(manifest, sealedPasswords: sealedPasswords, keys: keys, stateName: name, read: read)
      }
      return (.opened(.object(snapshot)), manifest)
    } catch Failure.refused {
      return (.refused, manifest)
    }
  }

  private func opensInNeitherFormat(_ read: DocumentRead, kind: LocalDocuments.Kind, part: String?, sealedPasswords: Bool) throws -> Bool {
    for sealed in [sealedPasswords, !sealedPasswords] {
      try checkAdmission()
      if LegacySyncLocalRead(read, kind: kind, part: part, sealedPasswords: sealed, keys: keys).value != nil { return false }
    }
    return true
  }

  private func evidenceRead(_ bytes: Data?) -> DocumentRead {
    guard let bytes else { return .missing }
    return .contents(String(data: bytes, encoding: .utf8) ?? "!")
  }

  private func documentRead(_ bytes: Data?) throws -> DocumentRead {
    guard let bytes else { return .missing }
    guard let text = String(data: bytes, encoding: .utf8) else { throw Failure.refused }
    return .contents(text)
  }

  private func insertBatch(_ name: String, contents: String) throws -> Bool {
    try files.withExclusiveAccess(wait: true) {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      try journals.insert(name, contents: contents)
      boundary("journalStaged")
      return true
    }
  }

  public func recover() throws {
    try files.withExclusiveAccess(wait: true) {
      try checkAdmission()
      guard let marker = try files.read(Self.marker) else {
        try removeUnpreparedState()
        return
      }
      let bytes = try keys.open(marker, scopeTag: "local", fileId: Self.marker)
      let decoder = PropertyListDecoder()
      try checkAdmission()
      if let staged = try? decoder.decode(StagedTransaction.self, from: bytes) {
        try finish(staged, verifyParts: true, after: { _ in })
      } else {
        try finish(decoder.decode(LegacyTransaction.self, from: bytes), after: { _ in })
      }
    }
  }

  public func read(_ name: String) throws -> DocumentRead {
    try files.withExclusiveAccess(wait: true) {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      let text: String?
      if isJournal(name) {
        text = try journals.read(name)
      } else if let bytes = try files.read(name) {
        guard let decoded = String(data: bytes, encoding: .utf8) else { throw Failure.refused }
        text = decoded
      } else {
        text = nil
      }
      return text.map(DocumentRead.contents) ?? .missing
    }
  }

  public func compareAndCommit(_ edits: [NativeSyncCheckpoint.Edit]) throws -> Bool {
    try compareAndCommit(edits, after: { boundary($0.rawValue) })
  }

  func compareAndCommit(
    _ edits: [NativeSyncCheckpoint.Edit], parts: NativeSyncCheckpointParts, unreadableManifest: Data? = nil
  ) throws -> Bool {
    try compareAndCommit(edits, parts: parts, unreadableManifest: unreadableManifest, after: { boundary($0.rawValue) })
  }

  func compareAndCommit(
    _ edits: [NativeSyncCheckpoint.Edit], parts: NativeSyncCheckpointParts? = nil,
    unreadableManifest: Data? = nil, after: (Step) throws -> Void
  ) throws -> Bool {
    try files.withExclusiveAccess(wait: true) {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      guard let metadata = edits.first(where: { $0.name == Self.metadataName }),
        let state = edits.first(where: { $0.name.jsEndsWith(LegacySyncRecovery.stateName) }),
        let metadataText = metadata.contents, let stateText = state.contents,
        let stateName = Self.stateName(for: metadataText), stateName == state.name,
        Set<JSKey>(edits.map { JSKey($0.name) }).count == edits.count
      else { throw Failure.refused }
      let beforeMetadata = try expectedBytes(metadata.expected)
      let beforeState = try unreadableManifest ?? expectedBytes(state.expected)
      guard try files.read(metadata.name) == beforeMetadata, try files.read(state.name) == beforeState else { return false }
      let afterMetadata = Data(metadataText.utf8)
      let afterState = Data(stateText.utf8)
      let prune = edits.filter { $0.name != metadata.name && $0.name != state.name }
      if !prune.isEmpty {
        guard beforeState == afterState, beforeMetadata == afterMetadata, pruningIsAnchored() else { throw Failure.refused }
        let namespace = stateName.jsSlice(0, -LegacySyncRecovery.stateName.jsLength)
        for edit in prune {
          guard edit.name.jsStartsWith(namespace + LegacySyncRecovery.batchPrefix), edit.contents == nil,
            let expected = try expectedBytes(edit.expected)
          else { throw Failure.refused }
          guard try journals.read(edit.name).map({ Data($0.utf8) }) == expected else { return false }
        }
        if case .admitted(let document) = LegacySyncMetadata(.contents(metadataText)), document["checkpointFormat"] == 1 {
          guard let manifest = NativeSyncCheckpointParts.Manifest.open(beforeState, keys: keys, stateName: stateName) else {
            throw Failure.refused
          }
          try requireParts(manifest.ids, stateName: stateName, verifyUnseen: true)
        }
        boundary("beforeJournalPrune")
        for edit in prune {
          try checkAdmission()
          guard pruningIsAnchored() else { throw Failure.refused }
          try journals.remove(edit.name)
          boundary("journalPruned")
        }
        return true
      }

      if beforeState == afterState {
        if beforeMetadata != afterMetadata {
          try checkAdmission()
          try files.replace(afterMetadata, at: metadata.name)
          try after(.metadataWritten)
        }
        return true
      }
      let beforeStateHash = beforeState.map(Self.digest)
      let afterStateHash = Self.digest(afterState)
      let transaction = StagedTransaction(
        stateName: state.name, beforeState: beforeStateHash, afterState: afterStateHash,
        metadata: Replacement(name: metadata.name, before: beforeMetadata, after: afterMetadata))
      let encoded = try PropertyListEncoder().encode(transaction)
      guard encoded.count < UInt32.max else { throw Failure.refused }
      let marker = try keys.seal(encoded, scopeTag: "local", fileId: Self.marker)
      try checkAdmission()
      try removeUnpreparedState()
      if let parts {
        var batchAnchor: String?
        for (id, bytes) in parts.parts {
          try checkAdmission()
          let name = NativeSyncCheckpointParts.name(id, stateName: stateName)
          if try files.checkpointPartStamp(name) != nil {
            do {
              try verifyParts([JSKey(id)], stateName: stateName)
              try files.syncCheckpointPart(at: name)
              batchAnchor = name
              boundary("checkpointPartReused")
              continue
            } catch Failure.refused {}
          }
          try files.stageCheckpointPart(bytes, at: name)
          try verifyParts([JSKey(id)], stateName: stateName)
          batchAnchor = name
          boundary(name)
        }
        try checkAdmission()
        if let batchAnchor { try files.syncCheckpointPart(at: batchAnchor, finishing: true) }
        try requireParts(parts.manifest.ids, stateName: stateName, verifyUnseen: true)
      }
      try checkAdmission()
      try files.stageCheckpointState(afterState)
      try after(.stateStaged)
      try checkAdmission()
      try files.insert(marker, at: Self.marker)
      try after(.prepared)
      try finish(transaction, verifyParts: false, after: after)
      if let parts { try? collectParts(stateName: stateName, retaining: parts.manifest.ids) }
      return true
    }
  }

  private func authenticateParts<T>(_ authenticate: ((String) throws -> Data?) throws -> T) throws -> T {
    var verified: [JSKey: LocalDocuments.CheckpointFiles.PartStamp] = [:]
    let value = try authenticate { name in
      guard let part = try files.readCheckpointPart(name) else { return nil }
      boundary("checkpointPartRead:\(part.bytes.count)")
      verified[JSKey(name)] = part.stamp
      return part.bytes
    }
    verifiedParts.merge(verified) { _, latest in latest }
    return value
  }

  private func verifyParts(_ ids: Set<JSKey>, stateName: String) throws {
    try authenticateParts { read in
      try NativeSyncCheckpointParts.verify(ids, stateName: stateName, keys: keys, read: read)
    }
  }

  private func requireParts(_ ids: Set<JSKey>, stateName: String, verifyUnseen: Bool) throws {
    var unseen = Set<JSKey>()
    for id in ids {
      try checkAdmission()
      let name = NativeSyncCheckpointParts.name(id.text, stateName: stateName)
      guard let stamp = try files.checkpointPartStamp(name) else { throw Failure.refused }
      if let verified = verifiedParts[JSKey(name)] {
        if verified != stamp { unseen.insert(id) }
      } else if verifyUnseen {
        unseen.insert(id)
      }
    }
    try verifyParts(unseen, stateName: stateName)
  }

  private static func digest(_ bytes: Data) -> Data {
    Data(SHA256.hash(data: bytes))
  }

  private func removeUnpreparedState() throws {
    if try files.read(Self.stagedState) != nil {
      try checkAdmission()
      try files.remove(Self.stagedState)
    }
  }

  private func collectPartsIfNeeded(stateName: String, metadata: String) throws {
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      .filter(LocalDocuments.CheckpointFiles.isCheckpointPart)
    guard !names.isEmpty, case .admitted(let document) = LegacySyncMetadata(.contents(metadata)) else { return }
    let state = try files.read(stateName)
    if let manifest = NativeSyncCheckpointParts.Manifest.open(state, keys: keys, stateName: stateName) {
      try collectParts(stateName: stateName, retaining: manifest.ids, listing: names)
    } else if document["checkpointFormat"] != 1 {
      let read = try documentRead(state)
      let legacy = LegacySyncLocalRead(read, kind: .state, sealedPasswords: false, keys: keys)
      if legacy == .missing || legacy.value != nil
        || LegacySyncLocalRead(read, kind: .state, sealedPasswords: true, keys: keys).value != nil
      {
        try collectParts(stateName: stateName, retaining: [], listing: names.filter {
          NativeSyncCheckpointParts.isPart($0, stateName: stateName)
        })
      }
    }
  }

  private func collectParts(stateName: String, retaining ids: Set<JSKey>, listing: [String]? = nil) throws {
    let retained = Set<JSKey>(ids.map { JSKey(NativeSyncCheckpointParts.name($0.text, stateName: stateName)) })
    let names = try listing ?? FileManager.default.contentsOfDirectory(atPath: directory.path)
    for name in names where !retained.contains(JSKey(name)) && NativeSyncCheckpointParts.isPart(name, stateName: stateName) {
      try checkAdmission()
      try files.remove(name)
      verifiedParts[JSKey(name)] = nil
      boundary("checkpointPartRemoved")
    }
  }

  private func finish(_ transaction: StagedTransaction, verifyParts: Bool, after: (Step) throws -> Void) throws {
    let metadata = transaction.metadata
    let state = transaction.stateName
    guard metadata.name == Self.metadataName,
      let text = String(data: metadata.after, encoding: .utf8), Self.stateName(for: text) == state
    else { throw Failure.refused }
    let currentMetadata = try files.read(metadata.name)
    let currentState = try files.read(state)
    let currentHash = currentState.map(Self.digest)
    let stateWritten = currentHash == transaction.afterState
    let metadataWritten = currentMetadata == metadata.after
    guard metadataWritten || metadata.matchesBefore(currentMetadata),
      stateWritten || (metadata.matchesBefore(currentMetadata) && currentHash == transaction.beforeState)
    else { throw Failure.refused }
    let nextState = try stateWritten ? currentState : files.read(Self.stagedState)
    if !stateWritten, nextState.map(Self.digest) != transaction.afterState { throw Failure.refused }
    let manifest: NativeSyncCheckpointParts.Manifest?
    if verifyParts, case .admitted(let document) = LegacySyncMetadata(.contents(text)), document["checkpointFormat"] == 1 {
      guard let opened = NativeSyncCheckpointParts.Manifest.open(nextState, keys: keys, stateName: state) else { throw Failure.refused }
      do {
        try self.verifyParts(opened.ids, stateName: state)
      } catch Failure.refused {
        guard !stateWritten, metadata.matchesBefore(currentMetadata) else { throw Failure.refused }
        if let oldMetadata = currentMetadata, let oldText = String(data: oldMetadata, encoding: .utf8),
          let oldName = Self.stateName(for: oldText), oldName == state,
          case .admitted(let prior) = LegacySyncMetadata(.contents(oldText)) {
          if prior["checkpointFormat"] == 1 {
            guard let old = NativeSyncCheckpointParts.Manifest.open(currentState, keys: keys, stateName: state) else { throw Failure.refused }
            try self.verifyParts(old.ids, stateName: state)
          } else if currentState != nil {
            let old = try documentRead(currentState)
            guard try !opensInNeitherFormat(old, kind: .state, part: nil, sealedPasswords: opened.sealedPasswords) else {
              throw Failure.refused
            }
          }
        } else {
          throw Failure.refused
        }
        try checkAdmission()
        try files.remove(Self.marker)
        try removeUnpreparedState()
        if let currentMetadata, let text = String(data: currentMetadata, encoding: .utf8) {
          try collectPartsIfNeeded(stateName: state, metadata: text)
        }
        return
      }
      manifest = opened
    } else {
      manifest = nil
    }
    if !stateWritten { try files.promoteStagedState(to: state) }
    try finishMetadata(metadata, written: metadataWritten, after: after)
    if let manifest { try? collectParts(stateName: state, retaining: manifest.ids) }
  }

  private func checkAdmission() throws {
    try Task.checkCancellation()
    guard admitted() else { throw Failure.refused }
  }

  private func finish(_ transaction: LegacyTransaction, after: (Step) throws -> Void) throws {
    let metadata = transaction.metadata
    let state = transaction.state
    guard metadata.name == Self.metadataName,
      let text = String(data: metadata.after, encoding: .utf8), Self.stateName(for: text) == state.name
    else { throw Failure.refused }
    let currentMetadata = try files.read(metadata.name)
    let currentState = try files.read(state.name)
    let stateWritten = currentState == state.after
    let metadataWritten = currentMetadata == metadata.after
    guard metadataWritten || metadata.matchesBefore(currentMetadata),
      stateWritten || (metadata.matchesBefore(currentMetadata) && state.matchesBefore(currentState))
    else { throw Failure.refused }
    if !stateWritten { try files.replace(state.after, at: state.name) }
    try finishMetadata(metadata, written: metadataWritten, after: after)
  }

  private func finishMetadata(_ metadata: Replacement, written metadataWritten: Bool, after: (Step) throws -> Void) throws {
    try after(.stateWritten)
    if !metadataWritten { try files.replace(metadata.after, at: metadata.name) }
    try after(.metadataWritten)
    try files.remove(Self.marker)
    boundary("checkpointFinished")
  }

  private static func stateName(for metadata: String) -> String? {
    guard case .admitted(let doc) = LegacySyncMetadata(.contents(metadata)), doc["enabled"] == true,
      doc["v"] != 2 || doc["bootstrap"]?["phase"] == "ready" || doc["bootstrap"]?["phase"] == "onboarding-completed"
    else { return nil }
    return stateName(for: doc)
  }

  private static func stateName(for doc: JSONObject) -> String? {
    if doc["v"] == 2 {
      guard let transaction = doc["joinTransaction"]?.string, let decoded = NativeWireKeys.decode(transaction),
        decoded.utf8.count == 64, decoded.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { return nil }
      return "sync-pairing-\(decoded)-\(LegacySyncRecovery.stateName)"
    }
    return LegacySyncRecovery.stateName
  }

  private func expectedBytes(_ read: DocumentRead) throws -> Data? {
    switch read {
    case .contents(let text): Data(text.utf8)
    case .missing: nil
    case .failure: throw Failure.refused
    }
  }

  private func isJournal(_ name: String) -> Bool {
    let pairedPrefix = "sync-pairing-"
    return name.jsStartsWith(LegacySyncRecovery.batchPrefix)
      || (name.jsStartsWith(pairedPrefix) && name.jsSlice(pairedPrefix.jsLength + 65).jsStartsWith(LegacySyncRecovery.batchPrefix))
  }
}


private extension DocumentRead {
  var contentsForCheckpoint: String? {
    if case .contents(let text) = self { return text }
    return nil
  }
}
