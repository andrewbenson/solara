import SolaraModel

public struct BookmarkSyncBinding: Equatable, Sendable {
  public let engine: String
  public let generation: UInt64
  public let link: String?

  public static func == (a: Self, b: Self) -> Bool {
    a.engine.jsEquals(b.engine) && a.generation == b.generation && a.link.map(JSKey.init) == b.link.map(JSKey.init)
  }

  public init(engine: String, generation: UInt64, link: String?) {
    self.engine = engine
    self.generation = generation
    self.link = link
  }
}

public struct BookmarkSyncFact: Sendable {
  public let seq: UInt64
  public let at: Double
  public let after: HLC?
  public let link: String

  public init(seq: UInt64, at: Double, after: HLC?, link: String) {
    self.seq = seq
    self.at = at
    self.after = after
    self.link = link
  }
}

public struct BookmarkSyncSnapshot: Sendable {
  public let binding: BookmarkSyncBinding
  public let revision: UInt64
  public let ready: Bool
  public let document: JSONValue
  public let wireDocument: JSONValue
  public let facts: JSMap<BookmarkSyncFact>
  public let wireBaselineKeys: [String]

  public init(
    binding: BookmarkSyncBinding, revision: UInt64, ready: Bool, document: JSONValue, wireDocument: JSONValue? = nil,
    facts: JSMap<BookmarkSyncFact> = [:], wireBaselineKeys: [String] = []
  ) {
    self.binding = binding
    self.revision = revision
    self.ready = ready
    self.document = document
    self.wireDocument = wireDocument ?? BookmarkWire.fromNative(document)
    self.facts = facts
    self.wireBaselineKeys = wireBaselineKeys
  }
}

public enum BookmarkSyncWrite: Sendable {
  public struct Observation: Sendable {
    public let key: String
    public let hlc: HLC
  }

  public struct Clear: Sendable {
    public let key: String
    public let seq: UInt64
  }

  public struct Acknowledgement: Sendable {
    public let key: String
    public let seq: UInt64
    public let mintedHLC: HLC
  }

  case replace(document: JSONValue, revision: UInt64, observations: [Observation])
  case acknowledge([Acknowledgement])
  case observe([Observation])
  case clear([Clear])
}

public protocol BookmarkSyncHost: AnyObject {
  func snapshot(for profile: String) throws -> BookmarkSyncSnapshot?
  func syncLink(for profile: String) -> String?
  func applyDurably(_ write: BookmarkSyncWrite, profile: String, binding: BookmarkSyncBinding) async throws -> Bool
}

public final class HostedBookmarksAdapter: SyncAdapter {
  public let prefix = "bm:"
  public var publishOnlyAfterPull: Bool { true }
  public var originalEditTime: Bool { true }

  private let host: BookmarkSyncHost
  private let profile: String
  private let device: String
  private let binding: BookmarkSyncBinding?
  private var revision: UInt64?
  private var replacementClears: [BookmarkSyncWrite.Clear] = []

  public init(host: BookmarkSyncHost, profile: String, device: String) throws {
    self.host = host
    self.profile = profile
    self.device = device
    binding = try host.snapshot(for: profile)?.binding
  }

  private func current() throws -> BookmarkSyncSnapshot? {
    guard let binding else { return nil }
    guard let current = try host.snapshot(for: profile), current.binding.engine.jsEquals(binding.engine),
          current.binding.generation == binding.generation else {
      throw SyncError(description: "The bookmark sync owner changed during the cycle")
    }
    return current
  }

  private func roots(_ snapshot: BookmarkSyncSnapshot) -> (String, String)? {
    let bar: String
    let other: String
    if let roots = snapshot.document["roots"]?[profile], !roots.isNull {
      guard let barID = roots["bar"]?.string, let otherID = roots["other"]?.string else { return nil }
      (bar, other) = (barID, otherID)
    } else {
      (bar, other) = bookmarkRoots(snapshot.binding.engine)
    }
    guard snapshot.document["nodes"]?[bar]?["kind"] == "folder", snapshot.document["nodes"]?[other]?["kind"] == "folder" else { return nil }
    return (bar, other)
  }

  public func extract(_ context: ExtractContext) async throws -> Extraction? {
    replacementClears = []
    guard let binding, sameLink(binding), let snapshot = try current(), snapshot.ready, let (bar, other) = roots(snapshot) else { return nil }
    revision = snapshot.revision
    guard let link = binding.link else { return Extraction(values: [], ignore: { _ in true }) }

    var values = try BookmarksAdapter.values(snapshot.wireDocument, BookmarkString.encode(bar), BookmarkString.encode(other), context, wireEncoded: true)
    var ignored = OrderedSet<String>()
    var reapply = OrderedSet<String>()
    var claims = JSMap<Stamped>()
    var remove: [String] = []
    var cleared: [BookmarkSyncWrite.Clear] = []
    var observed: [BookmarkSyncWrite.Observation] = []
    let baselines = OrderedSet(snapshot.wireBaselineKeys)
    for key in OrderedSet(values.keys + context.agreedKeys()) where snapshot.facts[key] == nil {
      let local = BookmarkWire.canonicalBookmark(values[key] ?? .null)
      let needsRemote = baselines.contains(key) && context.known(key) &&
        (!local.jsEquals(BookmarkWire.canonicalBookmark(context.base(key) ?? .null)) || !local.jsEquals(BookmarkWire.canonicalBookmark(context.remote(key) ?? .null)))
      guard needsRemote || context.unapplied(key) else { continue }
      values[key] = nil
      ignored.insert(key)
      if needsRemote { reapply.insert(key) }
    }
    for (key, fact) in snapshot.facts where key.jsStartsWith(prefix) {
      let value = values[key]
      let previous = context.base(key)
      let remote = context.remote(key)
      let local = BookmarkWire.canonicalBookmark(value ?? .null)
      let same = local.jsEquals(BookmarkWire.canonicalBookmark(previous ?? .null)) &&
        (value != nil || previous != nil || !context.known(key) || nullish(remote))
      let known = context.stamp(key)
      let linked = fact.link.jsEquals(link)
      var after = linked ? fact.after : nil
      if linked, let known, hlcDevice(known).jsEquals(device), after.map({ $0.isEmpty || jsKeyPrecedes($0, known) }) ?? true { after = known }
      let stamped = Stamped(at: fact.at, after: after)
      let lost = !same && (known.map { !jsKeyPrecedes($0, editHLC(stamped, device)) } ?? false)
      if same || lost {
        values[key] = nil
        ignored.insert(key)
        let clear = BookmarkSyncWrite.Clear(key: key, seq: fact.seq)
        if lost || !local.jsEquals(BookmarkWire.canonicalBookmark(remote ?? .null)) {
          replacementClears.append(clear)
          reapply.insert(key)
        } else {
          cleared.append(clear)
          if let known { observed.append(.init(key: key, hlc: known)) }
        }
      } else {
        claims[key] = stamped
        if value == nil { remove.append(key) }
      }
    }
    let facts = snapshot.facts
    var extraction = Extraction(
      values: values.map { ($0.key, $0.value) },
      ignore: { ignored.contains($0) || (facts[$0] == nil && context.unapplied($0)) },
      republish: { claims.contains($0) }, stamp: { claims[$0] }, remove: remove, reapply: reapply.elements)
    if !claims.isEmpty || !cleared.isEmpty {
      extraction.durableWhenEmpty = !cleared.isEmpty
      extraction.durable = { [self] keys, stamps in
        let acknowledgements = keys.compactMap { key -> BookmarkSyncWrite.Acknowledgement? in
          guard let fact = facts[key], let hlc = stamps[key] else { return nil }
          return .init(key: key, seq: fact.seq, mintedHLC: hlc)
        }
        if !acknowledgements.isEmpty { _ = try? await write(.acknowledge(acknowledgements), binding) }
        if !cleared.isEmpty {
          if !observed.isEmpty, (try? await write(.observe(observed), binding)) != true { return }
          _ = try? await write(.clear(cleared), binding)
        }
      }
    }
    return extraction
  }

  public func apply(
    _ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords
  ) async throws -> Bool? {
    guard let binding, let snapshot = try current(), sameLink(binding), binding.link != nil, snapshot.ready,
          revision == nil || revision == snapshot.revision else { return false }
    guard let (bar, other) = roots(snapshot) else { throw SyncError(description: "The bookmark sync document has no roots") }
    let document = BookmarksAdapter.document(snapshot.wireDocument, BookmarkString.encode(bar), BookmarkString.encode(other), visible, wireEncoded: true)
    let observations = OrderedSet(visible.map(\.key) + changed).compactMap { key in
      records.stamp(key).map { BookmarkSyncWrite.Observation(key: key, hlc: $0) }
    }
    guard try await write(.replace(document: document, revision: snapshot.revision, observations: observations), binding), sameLink(binding) else { return false }
    if !replacementClears.isEmpty { _ = try? await write(.clear(replacementClears), binding) }
    return true
  }

  private func sameLink(_ binding: BookmarkSyncBinding) -> Bool {
    host.syncLink(for: profile).map(JSKey.init) == binding.link.map(JSKey.init)
  }

  private func write(_ write: BookmarkSyncWrite, _ binding: BookmarkSyncBinding) async throws -> Bool {
    guard sameLink(binding) else { return false }
    return try await host.applyDurably(write, profile: profile, binding: binding)
  }
}
