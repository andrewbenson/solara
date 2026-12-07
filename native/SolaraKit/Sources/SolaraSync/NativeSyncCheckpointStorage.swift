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
    case prepared, stateWritten, metadataWritten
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

  private struct Transaction: Codable {
    let state: Replacement
    let metadata: Replacement
  }

  private static let marker = "sync-checkpoint.nns"
  private static let metadataName = "sync.json"
  private let directory: URL
  private let files: LocalDocuments.CheckpointFiles
  private let journals: LocalDocuments.JournalFiles
  private let keys: SyncKeys
  private let admitted: @Sendable () -> Bool
  private let pruningIsAnchored: @Sendable () -> Bool
  private let boundary: @Sendable (String) -> Void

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
    try recover()
    return try files.withExclusiveAccess {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      do {
        return try admission(sealedPasswords: sealedPasswords, now: now, allowMissingState: true)
      } catch Failure.refused {
        return try admission(sealedPasswords: sealedPasswords, now: now, allowMissingState: true, repair: .perform)
      }
    }
  }

  public func repairable(sealedPasswords: Bool, now: Double) -> Bool {
    let planned = try? files.withExclusiveAccess { () throws -> Bool in
      guard admitted(), try files.read(Self.marker) == nil else { return false }
      _ = try admission(sealedPasswords: sealedPasswords, now: now, allowMissingState: true, repair: .plan)
      return true
    }
    return planned == true && admitted()
  }

  public func removeSupersededDeltas(sealedPasswords: Bool, generation: Double) throws {
    try files.withExclusiveAccess {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      let metadata = try documentRead(files.read(Self.metadataName))
      guard case .admitted(let document) = LegacySyncMetadata(metadata), let device = document["deviceId"]?.string,
        let text = metadata.contentsForCheckpoint, let stateName = Self.stateName(for: text)
      else { throw Failure.refused }
      let saved = LegacySyncLocalRead(try documentRead(files.read(stateName)), kind: .state, sealedPasswords: sealedPasswords, keys: keys)
      guard saved.value?["~n"] == .number(generation), saved.value?["~device"] == .string(device) else { throw Failure.refused }
      let namespace = stateName.jsSlice(0, -LegacySyncRecovery.stateName.jsLength)
      let listing = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      for name in listing where name.jsStartsWith(namespace + LegacySyncRecovery.deltaPrefix) {
        if let id = LegacySyncDeltaName.parse(name.jsSlice(namespace.jsLength)), id.device.jsEquals(device),
          id.generation >= generation - 1 { continue }
        try checkAdmission()
        try files.removeEvidence(name)
        boundary("repairDeltaRemoved")
      }
    }
  }

  public enum TakeoverVerdict: Sendable, Equatable {
    case admissible
    case damaged
    case indeterminate
  }

  public func takeoverVerdict(now: Double) -> TakeoverVerdict {
    let verdict = try? files.withExclusiveAccess { () throws -> TakeoverVerdict in
      guard admitted(), try files.read(Self.marker) == nil,
        let text = try? documentRead(files.read(Self.metadataName)).contentsForCheckpoint,
        Self.stateName(for: text) != nil
      else { return .indeterminate }
      var damaged = true
      for sealedPasswords in [false, true] {
        do {
          _ = try admission(sealedPasswords: sealedPasswords, now: now, allowMissingState: true)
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
    return try files.withExclusiveAccess {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      return try admission(sealedPasswords: sealedPasswords, now: now, allowMissingState: allowMissingState)
    }
  }

  private enum Repair {
    case plan, perform
  }

  private func admission(
    sealedPasswords: Bool, now: Double, allowMissingState: Bool, repair: Repair? = nil
  ) throws -> NativeSyncRecoveryAdmission {
    let metadata = try documentRead(files.read(Self.metadataName))
    guard case .admitted(let before) = LegacySyncMetadata(metadata),
      let metadataText = metadata.contentsForCheckpoint, let stateName = Self.stateName(for: metadataText)
    else { throw Failure.refused }
    let namespace = stateName.jsSlice(0, -LegacySyncRecovery.stateName.jsLength)
    let savedState = try documentRead(files.read(stateName))
    let listing = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    let deltas = listing.filter { $0.jsStartsWith(namespace + LegacySyncRecovery.deltaPrefix) }
    let batches = listing.filter { $0.jsStartsWith(namespace + LegacySyncRecovery.batchPrefix) }
    var reads = JSMap<DocumentRead>([(LegacySyncRecovery.stateName, savedState)])
    for name in deltas + batches + [namespace + LegacySyncRecovery.journalName] {
      try checkAdmission()
      let journal = name.jsEquals(namespace + LegacySyncRecovery.journalName)
      let bytes = try files.readEvidence(name)
      let read = try journal ? documentRead(bytes) : evidenceRead(bytes)
      if allowMissingState, repair == nil, name.jsStartsWith(namespace + LegacySyncRecovery.batchPrefix) {
        if read == .missing || read == .contents("") { throw Failure.refused }
      }
      reads[name.jsSlice(namespace.jsLength)] = read
    }
    let recovery = try LegacySyncRecovery.load(
      document: before, deltas: deltas.map { $0.jsSlice(namespace.jsLength) },
      batches: batches.map { $0.jsSlice(namespace.jsLength) }, sealedPasswords: sealedPasswords, now: now,
      repairing: repair != nil
    ) { name, kind, part in
      try checkAdmission()
      let read = reads[name] ?? .missing
      let opened = LegacySyncLocalRead(read, kind: kind, part: part, sealedPasswords: sealedPasswords, keys: keys)
      if allowMissingState, repair == nil, kind == .journal, part != nil, opened.value == nil { throw Failure.refused }
      return opened
    }
    let clearedInstallation = savedState == .contents("") && batches.isEmpty && before["profiles"]?.object?.isEmpty == true
      && (before["seqs"] == nil || before["seqs"]?.object?.isEmpty == true)
    var rebuildingMissing = allowMissingState && (savedState == .missing || clearedInstallation) && deltas.isEmpty
    if repair != nil {
      guard recovery.repairing, !recovery.journalRefused, !recovery.legacyJournalRead.holdsJournal,
        recovery.recordsKnown || recovery.rebuildsUnknownState,
        try opensInNeitherFormat(savedState, kind: .state, part: nil, sealedPasswords: sealedPasswords) || recovery.stateRead.value != nil,
        try recovery.removals.allSatisfy({ name in
          guard let id = LegacySyncBatchName.parse(name) else { return true }
          let read = reads[name] ?? .missing
          if LegacySyncLocalRead(read, kind: .journal, part: id.part, sealedPasswords: sealedPasswords, keys: keys).value != nil { return true }
          return try opensInNeitherFormat(read, kind: .journal, part: id.part, sealedPasswords: sealedPasswords)
        })
      else { throw Failure.refused }
      rebuildingMissing = !recovery.recordsKnown
    } else if allowMissingState {
      guard (recovery.recordsKnown || rebuildingMissing), recovery.removals.allSatisfy({
        $0.jsStartsWith(LegacySyncRecovery.deltaPrefix)
      }) else { throw Failure.refused }
    }
    guard let checkpoint = try NativeSyncCheckpoint(
      recovery: recovery, keys: keys, metadata: metadata, state: savedState, storage: self,
      enabled: true, rebuildingMissingState: rebuildingMissing, usesRecoveryCoverage: allowMissingState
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
    try files.withExclusiveAccess {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      try journals.insert(name, contents: contents)
      boundary("journalStaged")
      return true
    }
  }

  public func recover() throws {
    try files.withExclusiveAccess {
      try checkAdmission()
      guard let marker = try files.read(Self.marker) else { return }
      let bytes = try keys.open(marker, scopeTag: "local", fileId: Self.marker)
      let transaction = try PropertyListDecoder().decode(Transaction.self, from: bytes)
      try checkAdmission()
      try finish(transaction, after: { _ in })
    }
  }

  public func read(_ name: String) throws -> DocumentRead {
    try files.withExclusiveAccess {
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

  func compareAndCommit(_ edits: [NativeSyncCheckpoint.Edit], after: (Step) throws -> Void) throws -> Bool {
    try files.withExclusiveAccess {
      try checkAdmission()
      guard try files.read(Self.marker) == nil else { throw Failure.pendingRecovery }
      guard let metadata = edits.first(where: { $0.name == Self.metadataName }),
        let state = edits.first(where: { $0.name.jsEndsWith(LegacySyncRecovery.stateName) }),
        let metadataText = metadata.contents, let stateText = state.contents,
        let stateName = Self.stateName(for: metadataText), stateName == state.name,
        Set<JSKey>(edits.map { JSKey($0.name) }).count == edits.count
      else { throw Failure.refused }
      let beforeMetadata = try expectedBytes(metadata.expected)
      let beforeState = try expectedBytes(state.expected)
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
        boundary("beforeJournalPrune")
        for edit in prune {
          try checkAdmission()
          guard pruningIsAnchored() else { throw Failure.refused }
          try journals.remove(edit.name)
          boundary("journalPruned")
        }
        return true
      }

      let transaction = Transaction(
        state: Replacement(name: state.name, before: beforeState, after: afterState),
        metadata: Replacement(name: metadata.name, before: beforeMetadata, after: afterMetadata))
      let encoded = try PropertyListEncoder().encode(transaction)
      guard encoded.count < UInt32.max else { throw Failure.refused }
      let marker = try keys.seal(encoded, scopeTag: "local", fileId: Self.marker)
      try checkAdmission()
      try files.insert(marker, at: Self.marker)
      try after(.prepared)
      try finish(transaction, after: after)
      return true
    }
  }

  private func checkAdmission() throws {
    try Task.checkCancellation()
    guard admitted() else { throw Failure.refused }
  }

  private func finish(_ transaction: Transaction, after: (Step) throws -> Void) throws {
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
    try after(.stateWritten)
    if !metadataWritten { try files.replace(metadata.after, at: metadata.name) }
    try after(.metadataWritten)
    try files.remove(Self.marker)
    boundary("checkpointFinished")
  }

  private static func stateName(for metadata: String) -> String? {
    guard case .admitted(let doc) = LegacySyncMetadata(.contents(metadata)), doc["enabled"] == true else { return nil }
    if doc["v"] == 2 {
      guard let transaction = doc["joinTransaction"]?.string, let decoded = NativeWireKeys.decode(transaction),
        decoded.utf8.count == 64, decoded.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
        doc["bootstrap"]?["phase"] == "ready" || doc["bootstrap"]?["phase"] == "onboarding-completed"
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
