import SolaraEngine
import SolaraModel
import Synchronization

public final class NativeBookmarkSyncHost: BookmarkSyncHost, Sendable {
  private final class PendingWrite: Sendable {
    let cancelled = Atomic(false)
  }

  private let owner: NativeBookmarkOwner
  private let admitted: @Sendable () -> Bool

  public init?(admitted: @escaping @Sendable () -> Bool) {
    guard admitted(), let owner = NativeBookmarkOwner.writableCurrent else { return nil }
    self.owner = owner
    self.admitted = admitted
  }

  private var active: Bool { admitted() && NativeBookmarkOwner.writableCurrent === owner }

  public var generation: UInt64? { active ? owner.currentGeneration : nil }

  public func syncLink(for profile: String) -> String? {
    active ? owner.syncLink(profile: profile) : nil
  }

  public func snapshot(for profile: String) throws -> BookmarkSyncSnapshot? {
    try checkAdmission()
    let snapshot = try owner.snapshot(profile: profile)
    try checkAdmission()
    return BookmarkSyncSnapshot(
      binding: .init(engine: snapshot.binding.engine, generation: snapshot.binding.generation, link: snapshot.syncLink),
      revision: snapshot.revision, ready: snapshot.ready, document: snapshot.document, wireDocument: snapshot.wireDocument,
      facts: snapshot.facts.mapValues { .init(seq: $0.seq, at: $0.at, after: $0.after, link: $0.link) },
      wireBaselineKeys: snapshot.wireBaselineKeys)
  }

  public func checkpointLinks(_ links: JSMap<String>, generation: UInt64) async throws -> Bool {
    try checkAdmission()
    let wireLinks = links.mapValues(BookmarkString.encode)
    return try await withWriteAdmission { admit in
      let saved = try await owner.setBookmarkSyncLinksAsync(wireLinks, generation: generation, admit: admit)
      return saved && self.generation == generation
    }
  }

  public func applyDurably(_ write: BookmarkSyncWrite, profile: String, binding: BookmarkSyncBinding) async throws -> Bool {
    try checkAdmission()
    guard let link = binding.link, syncLink(for: profile).map(JSKey.init) == JSKey(link) else { return false }
    return try await withWriteAdmission { admit in
      let engine = binding.engine
      let generation = binding.generation
      let written: Bool
      switch write {
      case .replace(let document, let revision, let observations):
        _ = try await owner.replaceAsync(
          profile: profile, document: document, expectedRevision: revision,
          binding: .init(engine: engine, generation: generation),
          records: observations.map { ($0.key, $0.hlc) }, expectedLink: link, admit: admit)
        written = true
      case .acknowledge(let records):
        written = try await owner.ackBookmarkFactsAsync(
          profileId: profile, expectedEngine: engine, records: records.map { ($0.key, $0.seq, $0.mintedHLC) },
          expectedLink: link, generation: generation, admit: admit)
      case .observe(let records):
        written = try await owner.observeRemoteRecordsAsync(
          profileId: profile, expectedEngine: engine, records: records.map { ($0.key, $0.hlc) },
          expectedLink: link, generation: generation, admit: admit)
      case .clear(let records):
        written = try await owner.clearBookmarkFactsAsync(
          profileId: profile, expectedEngine: engine, records: records.map { ($0.key, $0.seq) },
          expectedLink: link, generation: generation, admit: admit)
      }
      return written && syncLink(for: profile).map(JSKey.init) == JSKey(link)
    }
  }

  private func withWriteAdmission(
    _ write: (@escaping @Sendable () throws -> Void) async throws -> Bool
  ) async throws -> Bool {
    let pending = PendingWrite()
    return try await withTaskCancellationHandler {
      try checkAdmission()
      let written = try await write {
        guard !pending.cancelled.load(ordering: .acquiring) else { throw CancellationError() }
        try self.requireActive()
      }
      try checkAdmission()
      return written
    } onCancel: {
      pending.cancelled.store(true, ordering: .releasing)
    }
  }

  private func checkAdmission() throws {
    try Task.checkCancellation()
    try requireActive()
  }

  private func requireActive() throws {
    guard active else { throw BookmarkWriterError.staleBinding }
  }
}
