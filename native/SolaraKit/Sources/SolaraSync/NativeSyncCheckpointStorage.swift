import CryptoKit
import Foundation
import SolaraModel
import SolaraSyncCore

public actor NativeSyncCheckpointStorage {
  public enum Failure: Error, Equatable {
    case refused
    case pendingRecovery
  }

  enum Step: CaseIterable {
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
  private let files: LocalDocuments.CheckpointFiles
  private let journals: LocalDocuments.JournalFiles
  private let keys: SyncKeys
  private let pruningIsAnchored: @Sendable () -> Bool

  public init(directory: URL, keys: SyncKeys, pruningIsAnchored: @escaping @Sendable () -> Bool = { false }) throws {
    files = try LocalDocuments.CheckpointFiles(directory: directory)
    journals = try LocalDocuments.JournalFiles(directory: directory)
    self.keys = keys
    self.pruningIsAnchored = pruningIsAnchored
  }

  public init(directory: URL, entropy: Data) throws {
    try self.init(directory: directory, keys: SyncKeys(entropy: entropy))
  }

  public static func saveLiveCheckpoint(
    directory: URL, entropy: Data, document: JSONObject, pruning: JSONObject,
    pruningIsAnchored: @escaping @Sendable () -> Bool, sealedPasswords: Bool
  ) async throws -> NativeSyncCheckpoint.Generation {
    let keys = SyncKeys(entropy: entropy)
    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys, pruningIsAnchored: pruningIsAnchored)
    try await storage.recover()
    let metadata = try await storage.read(Self.metadataName)
    guard case .admitted(let before) = LegacySyncMetadata(metadata),
      let metadataText = metadata.contentsForCheckpoint,
      let stateName = Self.stateName(for: metadataText)
    else { throw Failure.refused }
    let namespace = stateName.jsSlice(0, -LegacySyncRecovery.stateName.jsLength)
    let savedState = try await storage.read(stateName)
    let listing = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    let deltas = listing.filter { $0.jsStartsWith(namespace + LegacySyncRecovery.deltaPrefix) }
    let batches = listing.filter { $0.jsStartsWith(namespace + LegacySyncRecovery.batchPrefix) }
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    var reads = [LegacySyncRecovery.stateName: savedState]
    for name in deltas + batches + [namespace + LegacySyncRecovery.journalName] {
      try Task.checkCancellation()
      let read: DocumentRead
      if let bytes = try files.readEvidence(name) {
        guard let text = String(data: bytes, encoding: .utf8) else { throw Failure.refused }
        read = .contents(text)
      } else {
        read = .missing
      }
      reads[name.jsSlice(namespace.jsLength)] = read
    }
    let recovery = try LegacySyncRecovery.load(
      document: before, deltas: deltas.map { $0.jsSlice(namespace.jsLength) },
      batches: batches.map { $0.jsSlice(namespace.jsLength) },
      sealedPasswords: sealedPasswords, now: Date().timeIntervalSince1970 * 1000
    ) { name, kind, part in
      LegacySyncLocalRead(reads[name] ?? .missing, kind: kind, part: part, sealedPasswords: sealedPasswords, keys: keys)
    }
    guard let checkpoint = try NativeSyncCheckpoint(
      recovery: recovery, keys: keys, metadata: metadata, state: savedState, storage: storage, enabled: true
    ) else { throw Failure.refused }
    return try await checkpoint.save(document: document, pruning: pruningIsAnchored() ? pruning : [:])
  }

  public func recover() throws {
    try files.withExclusiveAccess {
      try Task.checkCancellation()
      guard let marker = try files.read(Self.marker) else { return }
      let bytes = try keys.open(marker, scopeTag: "local", fileId: Self.marker)
      let transaction = try PropertyListDecoder().decode(Transaction.self, from: bytes)
      try finish(transaction, after: { _ in })
    }
  }

  public func read(_ name: String) throws -> DocumentRead {
    try files.withExclusiveAccess {
      try Task.checkCancellation()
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
    try compareAndCommit(edits, after: { _ in })
  }

  func compareAndCommit(_ edits: [NativeSyncCheckpoint.Edit], after: (Step) throws -> Void) throws -> Bool {
    try files.withExclusiveAccess {
      try Task.checkCancellation()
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
        for edit in prune {
          try Task.checkCancellation()
          guard pruningIsAnchored() else { throw Failure.refused }
          try journals.remove(edit.name)
        }
        return true
      }

      let transaction = Transaction(
        state: Replacement(name: state.name, before: beforeState, after: afterState),
        metadata: Replacement(name: metadata.name, before: beforeMetadata, after: afterMetadata))
      let encoded = try PropertyListEncoder().encode(transaction)
      guard encoded.count < UInt32.max else { throw Failure.refused }
      let marker = try keys.seal(encoded, scopeTag: "local", fileId: Self.marker)
      try Task.checkCancellation()
      try files.insert(marker, at: Self.marker)
      try after(.prepared)
      try finish(transaction, after: after)
      return true
    }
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
