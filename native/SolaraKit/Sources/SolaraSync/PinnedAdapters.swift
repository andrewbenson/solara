import SolaraModel
import SolaraStore

public protocol PinnedSyncStore: SyncStore {
  func runPinned(_ body: (Session) throws -> Void) throws
  func runPinnedWhenFree(_ body: @escaping @Sendable (Session) throws -> Void) throws
}

extension Store: PinnedSyncStore {
  public func runPinned(_ body: (Session) throws -> Void) throws { try transact(origin: .sync, body) }
  public func runPinnedWhenFree(_ body: @escaping @Sendable (Session) throws -> Void) throws { try transactWhenFree(body) }
}

public func fromLegacy(_ value: JSONValue) -> JSONValue {
  LegacyNames.syncRecord(value)
}

public final class LegacyNamesAdapter: SyncAdapter {
  let inner: SyncAdapter

  public init(_ inner: SyncAdapter) { self.inner = inner }

  public var prefix: String { inner.prefix }
  public var requiresNativeWireKeys: Bool { inner.requiresNativeWireKeys }
  public var adoptRemoteOnJoin: Bool { inner.adoptRemoteOnJoin }
  public var publishAfterPull: Bool { inner.publishAfterPull }
  public var publishOnlyAfterPull: Bool { inner.publishOnlyAfterPull }
  public var ownsItsChanges: Bool { inner.ownsItsChanges }
  public var originalEditTime: Bool { inner.originalEditTime }
  public func editedAt(_ value: JSONValue) -> Double? { inner.editedAt(value) }

  public func extract(_ context: ExtractContext) async throws -> Extraction? { try await inner.extract(context) }

  public func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    let renamed = visible.map { ($0.key, fromLegacy($0.value)) }
    return try await withoutActuallyEscaping(base) { base in
      try await inner.apply(renamed, changed, { base($0).map(fromLegacy) }, records)
    }
  }

  public func applyKeys(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> ApplyOutcome {
    let renamed = visible.map { ($0.key, fromLegacy($0.value)) }
    return try await withoutActuallyEscaping(base) { base in
      try await inner.applyKeys(renamed, changed, { base($0).map(fromLegacy) }, records)
    }
  }
}

func pinnedLookups(_ c: ExtractContext) -> PinnedLookups {
  PinnedLookups(positions: assignPositions, base: c.base, queued: c.queued, now: c.now, known: c.known, remote: c.remote, stamp: c.stamp)
}

public class PinnedAreaAdapter {
  let store: PinnedSyncStore
  let profileId: String

  init(store: PinnedSyncStore, profileId: String) {
    self.store = store
    self.profileId = profileId
  }

  func extraction(_ e: PinnedExtraction) -> Extraction {
    let store = store
    let profileId = profileId
    return Extraction(
      values: e.values.map { ($0.key, Optional($0.value)) }, ignore: e.ignore, republish: e.republish,
      published: e.settled.map { settled in
        { keys, _ in
          let published = settled(keys)
          try? store.runPinnedWhenFree { $0.settlePinChoices(profileId, published) }
        }
      })
  }

  func write<Result>(_ body: (Session) -> Result?) async throws -> Result? {
    while true {
      do {
        var result: Result? = nil
        try store.runPinned { result = body($0) }
        return result
      } catch is StoreBusy {
        try await Task.sleep(for: .milliseconds(50))
      }
    }
  }
}

public final class PinnedAdapter: PinnedAreaAdapter, SyncAdapter {
  public let prefix = "pin"

  public override init(store: PinnedSyncStore, profileId: String) { super.init(store: store, profileId: profileId) }

  public func extract(_ context: ExtractContext) async throws -> Extraction? {
    let state = store.state
    var result = extraction(try PinnedSync.pinnedValues(state, profileId, pinnedLookups(context)))
    guard let choices = state.pinChoices[profileId] else { return result }
    var settled = JSMap<Double>()
    for (choice, generation) in choices where choice.jsStartsWith("remove:") {
      let key = "pin:t:" + choice.jsSlice(7)
      result.departures[key] = generation
      let absent = context.completePinPull && !context.known(key) && context.base(key) == nil
      if context.deliveredDepartures[key] == generation || (absent || context.remote(key) == .null) && !context.queued(key) {
        settled[choice] = generation
      } else {
        result.remove.append(key)
      }
    }
    if !settled.isEmpty {
      let captured = settled
      result.committed = { [store, profileId] in
        try? store.runPinnedWhenFree { $0.settlePinChoices(profileId, captured) }
      }
    }
    return result
  }

  public func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    try await write { $0.applySyncedPins(profileId, visible, changed, base, known: records.known, now: records.now, horizon: records.horizon) }
  }
}

public final class PinnedOrderAdapter: PinnedAreaAdapter, SyncAdapter {
  public let prefix = PinnedSync.order

  public override init(store: PinnedSyncStore, profileId: String) { super.init(store: store, profileId: profileId) }

  public func extract(_ context: ExtractContext) async throws -> Extraction? {
    extraction(PinnedSync.orderValues(store.state, profileId, pinnedLookups(context)))
  }

  public func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    try await write { $0.applySyncedPinOrder(profileId, visible) }
  }
}

public final class PinnedRowsAdapter: PinnedAreaAdapter, SyncAdapter {
  public let prefix = PinnedSync.row

  public override init(store: PinnedSyncStore, profileId: String) { super.init(store: store, profileId: profileId) }

  public func extract(_ context: ExtractContext) async throws -> Extraction? {
    extraction(PinnedSync.rowValues(store.state, profileId, pinnedLookups(context)))
  }

  public func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    try await write { $0.applySyncedPinRows(profileId, visible, changed, base) }
  }
}

public final class GroupLooksAdapter: PinnedAreaAdapter, SyncAdapter {
  public let prefix = PinnedSync.groupLook

  public override init(store: PinnedSyncStore, profileId: String) { super.init(store: store, profileId: profileId) }

  public func extract(_ context: ExtractContext) async throws -> Extraction? {
    extraction(PinnedSync.groupLookValues(store.state, profileId, pinnedLookups(context)))
  }

  public func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    try await write { $0.applySyncedGroupLooks(profileId, visible, changed) }
  }
}

public final class PinnedHomesAdapter: PinnedAreaAdapter, SyncAdapter {
  public let prefix = PinnedSync.home
  public var publishAfterPull: Bool { true }

  public override init(store: PinnedSyncStore, profileId: String) { super.init(store: store, profileId: profileId) }

  public func extract(_ context: ExtractContext) async throws -> Extraction? {
    extraction(PinnedSync.homeValues(store.state, profileId, pinnedLookups(context)))
  }

  public func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    try await applyKeys(visible, changed, base, records) != .failed
  }

  public func applyKeys(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> ApplyOutcome {
    let written = try await write { $0.applySyncedPinHomes(profileId, visible, changed, base) }
    return written.map(ApplyOutcome.written) ?? .applied
  }
}

public final class TileFoldersAdapter: PinnedAreaAdapter, SyncAdapter {
  public let prefix = PinnedSync.tileFolder
  let folders: TileFolderMemory

  public init(store: PinnedSyncStore, profileId: String, folders: TileFolderMemory = .shared) {
    self.folders = folders
    super.init(store: store, profileId: profileId)
  }

  public func extract(_ context: ExtractContext) async throws -> Extraction? {
    let state = store.state
    if let scope = context.pinUpgrade {
      let local = try PinnedSync.pinnedValues(state, profileId, pinnedLookups(context)).values
      let keys = OrderedSet(local.map(\.key))
      let homes = local.compactMap { $0.key.jsStartsWith("pin:t:") ? $0.value["u"]?.string : nil }
      for wire in scope.base.keys where wire.jsStartsWith("pin:t:") {
        guard let key = NativeWireKeys.decode(wire), !keys.contains(key), !context.queued(key),
          state.pinChoices[profileId]?["remove:" + key.jsSlice(6)] == nil,
          let remote = context.remote(key), !remote.isNull, let url = context.base(key)?["u"]?.string,
          !url.isEmpty, homes.contains(where: { samePage($0, url) }) else { continue }
        scope.base[wire] = nil
        if !scope.unapplied.contains(where: { $0.jsEquals(wire) }) { scope.unapplied.append(wire) }
      }
      scope.unknown["pinKeysChecked"] = true
    }
    return extraction(PinnedSync.tileFolderValues(state, profileId, pinnedLookups(context), folders))
  }

  public func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    try await write { $0.applySyncedTileFolders(profileId, visible, changed) }
  }
}

private final class NativePinnedAdapter: SyncAdapter {
  private static let prefixes = ["pin:t:", "pin:g:", "pinn:g:", "pinn:t:", "pinrow:", "pord:g:", "pgc:", "pgh:", "tilefold:"]
  let inner: SyncAdapter
  let store: PinnedSyncStore
  let profile: String
  let kind: String
  let dispatch: (Command) throws -> JSONValue?

  init(_ inner: SyncAdapter, store: PinnedSyncStore, profile: String, kind: String, dispatch: @escaping (Command) throws -> JSONValue?) {
    self.inner = inner
    self.store = store
    self.profile = profile
    self.kind = kind
    self.dispatch = dispatch
  }

  var prefix: String { inner.prefix }
  var publishAfterPull: Bool { inner.publishAfterPull }

  func extract(_ context: ExtractContext) async throws -> Extraction? { try await inner.extract(context) }

  func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    try await applyKeys(visible, changed, base, records) != .failed
  }

  func applyKeys(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> ApplyOutcome {
    var ids = OrderedSet<String>()
    for key in visible.map(\.key) + changed {
      if let prefix = Self.prefixes.first(where: { key.jsStartsWith($0) }) {
        ids.insert(key.jsSlice(prefix.utf16.count))
      }
    }
    for (_, value) in visible {
      for field in ["g", "p"] {
        if let id = value[field], id.truthy { ids.insert(jsText(id)) }
      }
    }
    let state = store.state
    for (_, tab) in state.tabs {
      ids.insert(tab.id)
      if let key = tab.pinKey { ids.insert(key) }
    }
    for (_, group) in state.groups {
      ids.insert(group.id)
      if let key = group.pinKey { ids.insert(key) }
    }
    for (_, park) in state.parkedPins {
      for tab in park.tabs { ids.insert(tab.id) }
      for group in park.groups { ids.insert(group.id) }
    }
    var bases = JSONObject()
    for id in ids {
      for prefix in Self.prefixes {
        let key = prefix + id
        bases[key] = base(key)
      }
      if let folder = bases["tilefold:" + id]?["f"]?.string, !folder.isEmpty {
        let key = "tilefold:n:" + folder
        bases[key] = base(key)
      }
    }
    let known = ids.map { "pin:g:" + $0 }.filter(records.known)
    let payload: JSONValue = [
      "kind": .string(kind), "visible": .array(visible.map { [.string($0.key), $0.value] }),
      "changed": JSONValue(changed), "base": .object(bases), "known": JSONValue(known),
      "now": .number(records.now), "horizon": .number(records.horizon),
    ]
    let result = try dispatch(Command("syncPinsApply", [.string(profile), payload]))
    if let refused = result?["refused"]?.array { throw ApplyRefusal(refused.compactMap(\.string)) }
    if kind == "homes", let keys = result?.array, keys.allSatisfy({ $0.string != nil }) {
      return .written(keys.compactMap(\.string))
    }
    return result == .bool(true) ? .applied : .failed
  }
}

public func pinnedAreaAdapters(store: PinnedSyncStore, profileId: String, folders: TileFolderMemory = .shared) -> [SyncAdapter] {
  pinnedAreaAdapters(store: store, profileId: profileId, folders: folders, nativeApply: nil)
}

func pinnedAreaAdapters(store: PinnedSyncStore, profileId: String, folders: TileFolderMemory, nativeApply: ((Command) throws -> JSONValue?)?, wireStrings: Bool = false) -> [SyncAdapter] {
  func adapter(_ kind: String, _ inner: SyncAdapter) -> SyncAdapter {
    let pins: SyncAdapter = nativeApply.map { NativePinnedAdapter(inner, store: store, profile: profileId, kind: kind, dispatch: $0) as SyncAdapter } ?? inner
    return wireStrings ? NativeStringAdapter(pins) : pins
  }
  return [
    adapter("tileFolders", TileFoldersAdapter(store: store, profileId: profileId, folders: folders)),
    adapter("rows", PinnedRowsAdapter(store: store, profileId: profileId)),
    adapter("order", PinnedOrderAdapter(store: store, profileId: profileId)),
    adapter("looks", GroupLooksAdapter(store: store, profileId: profileId)),
    LegacyNamesAdapter(adapter("homes", PinnedHomesAdapter(store: store, profileId: profileId))),
    LegacyNamesAdapter(adapter("pins", PinnedAdapter(store: store, profileId: profileId))),
  ]
}
