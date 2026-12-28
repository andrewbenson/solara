import SolaraModel
import SolaraStore

public enum SyncDataType: String, CaseIterable, Sendable {
  case settings, pinned, bookmarks, history, tabs, passwords, extensions
}

public struct SyncScopeRuntime: Sendable {
  public let waitingAfterPull: Bool?
  public let downloadingRecently: Bool?

  public init(waitingAfterPull: Bool? = nil, downloadingRecently: Bool? = nil) {
    self.waitingAfterPull = waitingAfterPull
    self.downloadingRecently = downloadingRecently
  }
}

public struct SyncProfileRemoval: Sendable {
  public let root: String
  public let ids: [String]
  public let stamps: JSMap<HLC>

  public init(root: String, ids: [String], stamps: JSMap<HLC>) {
    self.root = root
    self.ids = ids
    self.stamps = stamps
  }

  public var token: String {
    ([root] + ids.jsSortedStrings().map { "\($0)@\(stamps[$0] ?? "")" }).joined(separator: ",")
  }

  public static func offer(root: String, app: ScopeState, links: JSONObject) -> SyncProfileRemoval? {
    var descendants = OrderedSet([root])
    var children = JSMap<[String]>()
    for (key, record) in app.records where key.jsStartsWith("share:") {
      if let id = NativeWireKeys.decode(key.jsSlice(6)), let parent = record.v["o"]?.string.flatMap(NativeWireKeys.decode),
        !parent.jsEquals(id), app.records[BookmarkString.encode("prof:\(id)")]?.v.isNull == false
      {
        children[parent] = (children[parent] ?? []) + [id]
      }
    }
    var index = 0
    while index < descendants.count {
      for child in children[descendants.elements[index]] ?? [] { descendants.insert(child) }
      index += 1
    }
    let linked = Set<JSKey>(links.values.map { JSKey(syncIdOf($0)) })
    let ids = [root] + descendants.elements.filter { !$0.jsEquals(root) }.jsSortedStrings()
    var stamps = JSMap<HLC>()
    for id in ids {
      guard let record = app.records[BookmarkString.encode("prof:\(id)")], !record.v.isNull,
        record.v["d"]?.truthy != true, !linked.contains(JSKey(id)) else { return nil }
      stamps[id] = record.h
    }
    return SyncProfileRemoval(root: root, ids: ids, stamps: stamps)
  }

}

let nativePinPrefixes = Set<JSKey>(["pin", "pinrow:", "pord:g:", "pgc:", "pgh:", "tilefold:"].map(JSKey.init))

public struct BookmarkLinkCheckpoint: Sendable {
  public let generation: UInt64
  public let links: JSMap<String>

  public init(generation: UInt64, links: JSMap<String>) {
    self.generation = generation
    self.links = links
  }
}

public struct SyncCycleSnapshot: Sendable {
  public var device: String
  public var deviceName: String
  public var deviceVersion: String?
  private var time: Double
  public var now: Double {
    get { time }
    set { time = newValue.rounded(.down) }
  }
  public var clock: HLC?
  public var joining: Bool
  public var retiring: Bool
  public var redesign: Bool
  public var nativeWorkspace: Bool
  public var types: Set<SyncDataType>
  public var links: JSMap<JSONValue>
  public var scopes: JSMap<JSONValue>
  public var retired: JSMap<Double>
  public var loadedEngines: Set<JSKey>
  public var waitingForEngines: [String]
  public var newProfileIDs: JSMap<String>
  public var listings: JSMap<Listing>
  public var scopeRuntime: JSMap<SyncScopeRuntime>
  public var tileFolders: JSMap<[String]>
  public var profileRemovals: [SyncProfileRemoval]
  public var bookmarkLinkPrefix: String?
  public var bookmarkLinkCheckpoint: BookmarkLinkCheckpoint?
  public var lastFrozenFileID: Int
  public var pending: Double

  public init(
    device: String, deviceName: String, now: Double, deviceVersion: String? = nil, clock: HLC? = nil, joining: Bool = false, retiring: Bool = false,
    redesign: Bool = false, nativeWorkspace: Bool = false, types: Set<SyncDataType> = Set<SyncDataType>(SyncDataType.allCases),
    links: JSMap<JSONValue> = [:], scopes: JSMap<JSONValue> = [:], retired: JSMap<Double> = [:],
    loadedEngines: Set<JSKey>, newProfileIDs: JSMap<String> = [:], listings: JSMap<Listing>,
    scopeRuntime: JSMap<SyncScopeRuntime> = [:], tileFolders: JSMap<[String]> = [:],
    profileRemovals: [SyncProfileRemoval] = [], bookmarkLinkPrefix: String? = nil,
    bookmarkLinkCheckpoint: BookmarkLinkCheckpoint? = nil, lastFrozenFileID: Int = 0, pending: Double = 0, waitingForEngines: [String] = []
  ) {
    self.device = device
    self.deviceName = deviceName
    self.deviceVersion = deviceVersion
    time = now.rounded(.down)
    self.clock = clock
    self.joining = joining
    self.retiring = retiring
    self.redesign = redesign
    self.nativeWorkspace = nativeWorkspace
    self.types = types
    self.links = links
    self.scopes = scopes
    self.retired = retired
    self.loadedEngines = loadedEngines
    self.waitingForEngines = waitingForEngines
    self.newProfileIDs = newProfileIDs
    self.listings = listings
    self.scopeRuntime = scopeRuntime
    self.tileFolders = tileFolders
    self.profileRemovals = profileRemovals
    self.bookmarkLinkPrefix = bookmarkLinkPrefix
    self.bookmarkLinkCheckpoint = bookmarkLinkCheckpoint
    self.lastFrozenFileID = lastFrozenFileID
    self.pending = pending
  }
}

public struct SyncApplyIntent: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  public let scope: String
  public let prefix: String
  public let changed: [String]
  public let visible: JSMap<JSONValue>
  public let base: JSMap<String>
  public let stamps: JSMap<HLC>
  public let now: Double
  public let horizon: Double
  public let joined: Bool

  public var description: String { "Sync apply with \(changed.count) changed keys" }
  public var debugDescription: String { description }
}

public protocol SyncDurableApply: AnyObject {
  func applyDurably(_ intent: SyncApplyIntent, apply: () async throws -> ApplyOutcome) async throws -> ApplyOutcome
}

public protocol SyncCycleHost: SyncDurableApply {
  var store: Store { get }
  var bookmarks: BookmarkSyncHost { get }
  var history: HistoryHost { get }
  var historyCommands: HistoryCommandQueue { get }
  func passwords(profile: String, engine: String, syncID: String) -> SyncAdapter?
  func extensions(profile: String, engine: String) -> ExtensionsAdapter?
  var bookmarkWriterGeneration: UInt64? { get }
  func checkpointBookmarkLinks(_ links: JSMap<String>, generation: UInt64) async throws -> Bool
  func applyPairedTheme(profile: String, patch: JSONObject) throws
  func applyNativePins(_ command: Command) throws -> JSONValue?
  func applyNativePrimaryTabs(_ command: Command) throws -> JSONValue?
  func checkpointPrimaryTabs() async throws
}

public extension SyncCycleHost {
  func checkpointPrimaryTabs() async throws {}
  func applyNativePrimaryTabs(_ command: Command) throws -> JSONValue? {
    do { return try store.dispatch(command, origin: .sync, fromSync: true).result }
    catch is StoreBusy { return .bool(false) }
  }

  func applyPairedTheme(profile: String, patch: JSONObject) throws { try applySyncedProfilePatch(store, profile, patch) }
  func applyNativePins(_ command: Command) throws -> JSONValue? {
    do { return try store.dispatch(command, origin: .sync, fromSync: true).result }
    catch is StoreBusy { return .bool(false) }
  }
}

public enum SyncCycleEffect: Sendable, Equatable {
  case read(scope: String, known: [String])
  case journal(scope: String, batches: [String])
  case write(scope: String, id: String, payload: String)
  case remove(scope: String, ids: [String])
}

public struct SyncCycleReplay: Sendable {
  public let clock: HLC
  public let joining: Bool
  public let links: JSMap<JSONValue>
  public let scopes: JSMap<JSONValue>
  public let retired: JSMap<Double>
  public let waitingForEngines: [String]
  public let pending: Double
  public let effects: [SyncCycleEffect]
  public let scopeRuntime: JSMap<SyncScopeRuntime>
  public let tileFolders: JSMap<[String]>
  public let profileRemovals: [SyncProfileRemoval]
  public let bookmarkLinkCheckpoint: BookmarkLinkCheckpoint?
  public let completed: Bool
  public let recoveryMemory: NativeSyncRecoveryMemory?
}

private actor FrozenCycleTransport: SyncTransport {
  private let listings: JSMap<Listing>
  private var files = JSMap<JSMap<String>>()
  private var removed = JSMap<OrderedSet<String>>()
  private var nextID: Int
  private(set) var effects: [SyncCycleEffect] = []

  init(_ listings: JSMap<Listing>, nextID: Int) {
    self.listings = listings
    self.nextID = nextID
  }

  func read(_ scope: String, _ known: [String]) throws -> Listing {
    guard var listing = listings[scope] else { throw SyncError(description: "Missing frozen sync listing") }
    effects.append(.read(scope: scope, known: known))
    let known = OrderedSet(known)
    let removed = removed[scope] ?? OrderedSet()
    listing.files = listing.files.filter { !known.contains($0.id) && !removed.contains($0.id) }
    listing.present = listing.present.filter { !removed.contains($0) }
    listing.pending = listing.pending.filter { !removed.contains($0) }
    listing.damaged = listing.damaged.filter { !removed.contains($0.id) }
    if let local = files[scope] {
      listing.present += local.keys
      listing.files += local.filter { id, _ in !known.contains(id) }.map { ($0.key, $0.value) }
    }
    return listing
  }

  func write(_ scope: String, _ payload: String) -> String {
    let recorded = listings[scope]
    var id: String
    repeat {
      nextID += 1
      id = "f\(nextID)"
    } while recorded?.present.contains(id) == true
    var local = files[scope] ?? [:]
    local[id] = payload
    files[scope] = local
    effects.append(.write(scope: scope, id: id, payload: payload))
    return id
  }

  func remove(_ scope: String, _ ids: [String]) {
    var removedIDs = removed[scope] ?? OrderedSet()
    for id in ids {
      removedIDs.insert(id)
      files[scope]?.removeValue(forKey: id)
    }
    removed[scope] = removedIDs
    effects.append(.remove(scope: scope, ids: ids))
  }

  func persist(_ scope: String, _ batches: [LogFile]) {
    effects.append(.journal(scope: scope, batches: batches.map { BookmarkWire.encode($0.json, enabled: true) }))
  }
}

public func replaySyncCycle(_ snapshot: SyncCycleSnapshot, host: SyncCycleHost) async throws -> SyncCycleReplay {
  let transport = FrozenCycleTransport(snapshot.listings, nextID: snapshot.lastFrozenFileID)
  return try await NativeCycle(snapshot, host: host, transport: transport, persistence: .replay(transport)).run()
}

public func runDurableSyncCycle(
  _ snapshot: SyncCycleSnapshot, host: SyncCycleHost, transport: any SyncTransport, journal: NativeSyncJournal,
  recoveryMemory: NativeSyncRecoveryMemory? = nil
) async throws -> SyncCycleReplay {
  try Task.checkCancellation()
  let wireDevice = BookmarkString.encode(snapshot.device)
  guard journal.belongs(to: wireDevice), recoveryMemory.map({ $0.device == JSKey(wireDevice) }) != false,
    !journal.requiresGuardedRecovery || recoveryMemory != nil else {
    throw SyncError(description: "Sync cycle device was not admitted")
  }
  var input = snapshot
  input.scopes = try admitCycleScopes(snapshot.scopes, guarded: recoveryMemory != nil)
  let cycle = NativeCycle(input, host: host, transport: transport, persistence: .journal(journal), recoveryMemory: recoveryMemory)
  let result = try await cycle.run()
  try Task.checkCancellation()
  guard result.completed else { throw SyncError(description: "Sync cycle did not complete") }
  return result
}

private func admitCycleScopes(_ saved: JSONObject, guarded: Bool) throws -> JSONObject {
  var scopes: JSONObject = [:]
  for (wire, state) in saved {
    guard let scope = NativeWireKeys.decode(wire), scope == "app" || scope.jsStartsWith("p:"),
      readableScope(state), var fields = state.object,
      guarded || (fields["rebuild"] == nil && fields["heldOutbox"] == nil),
      let base = fields["base"]?.object
    else { throw SyncError(description: "Sync cycle scope was not admitted") }
    fields["base"] = .object(try base.mapValues { value in
      guard let text = value.string.flatMap(NativeWireKeys.decode),
        (try? JSONValue.parseBookmark(text, strictSyntax: true)) != nil
      else { throw SyncError(description: "Sync cycle base was not admitted") }
      return .string(text)
    })
    scopes[scope] = .object(fields)
  }
  return scopes
}

private struct ThemePairingRefusal: Error {}

private final class NativeCycle {
  let snapshot: SyncCycleSnapshot
  let host: SyncCycleHost
  enum Persistence {
    case replay(FrozenCycleTransport)
    case journal(NativeSyncJournal)
  }

  let transport: any SyncTransport
  let persistence: Persistence
  let clock: Clock
  let wireDevice: String
  let folders: TileFolderMemory
  var links: JSMap<JSONValue>
  var scopes: JSMap<ScopeState>
  var retired: JSMap<Double>
  var profileRemovals: [SyncProfileRemoval]
  var bookmarkLinkCheckpoint: BookmarkLinkCheckpoint?
  var appRead = false
  var recoveryMemory: NativeSyncRecoveryMemory?

  init(
    _ snapshot: SyncCycleSnapshot, host: SyncCycleHost, transport: any SyncTransport, persistence: Persistence,
    recoveryMemory: NativeSyncRecoveryMemory? = nil
  ) {
    self.snapshot = snapshot
    self.host = host
    self.transport = transport
    self.persistence = persistence
    self.recoveryMemory = recoveryMemory
    wireDevice = BookmarkString.encode(snapshot.device)
    clock = Clock(device: wireDevice, last: snapshot.clock, now: { snapshot.now })
    links = snapshot.links
    scopes = snapshot.scopes.mapValues(ScopeState.init(json:))
    retired = snapshot.retired
    profileRemovals = snapshot.profileRemovals
    bookmarkLinkCheckpoint = snapshot.bookmarkLinkCheckpoint
    var folderSeed: Dictionary<String, [String]> = [:]
    for (profile, ids) in snapshot.tileFolders { folderSeed[profile] = ids }
    folders = TileFolderMemory(folderSeed)
    for (scope, runtime) in snapshot.scopeRuntime {
      scopes[scope]?.waitingAfterPull = runtime.waitingAfterPull
      scopes[scope]?.downloadingRecently = runtime.downloadingRecently
    }
  }

  func run() async throws -> SyncCycleReplay {
    let folder = transport as? NativeSyncFolderTransport
    try folder?.operation.verify()
    var waiting = OrderedSet(snapshot.waitingForEngines.filter { !snapshot.loadedEngines.contains(JSKey($0)) })
    let app = scopes["app"] ?? ScopeState()
    if scopes["app"] == nil {
      app.joined = !snapshot.joining
      app.awaitRemote = snapshot.joining ? true : nil
      scopes["app"] = app
    }
    if app.unknown["folderPullScan"] == nil { settleThemes(app) }
    if !snapshot.retiring, snapshot.types.contains(.settings) {
      let settings = host.store.state.settings.own
      var keys = OrderedSet(app.unapplied)
      for name in syncedSettings where !(settings.chosen ?? []).contains(name) {
        let key = "set:\(name)"
        guard let value = app.records[key].map({ BookmarkWire.toNative(fromLegacy($0.v)) })?["v"], !skipsNull(value, name) else { continue }
        if settings.values[name].map(syncCanonical) != syncCanonical(value) { keys.insert(key) }
      }
      app.unapplied = keys.elements
    }
    if !snapshot.retiring, !snapshot.joining, app.unknown["folderPullScan"] == nil { try linkProfiles(app) }
    let appProgress = try await runScope("app", state: app, adapters: appAdapters(app), retiring: snapshot.retiring)
    try Task.checkCancellation()
    try folder?.operation.verify()
    if appProgress != .deferred, app.joined {
      do {
        try linkProfiles(app)
      } catch is ThemePairingRefusal {
        _ = await checkpointBookmarkLinks()
        return await result(joining: snapshot.joining, pending: snapshot.pending, waiting: waiting.elements, completed: false)
      }
    }
    if appProgress != .deferred { confirmThemes(app) }

    var pending = app.pending
    let ordered = folder?.scanMemory.orderedProfiles(links.keys) ?? links.keys
    for id in ordered {
      guard let link = links[id] else { continue }
      if folder?.cycleBudgetExhausted == true {
        pending += scopes["p:\(syncIdOf(link))"]?.pending ?? 0
        continue
      }
      let profile = host.store.state.profiles[id]
      let retire = snapshot.retiring || link["retire"]?.truthy == true || profile == nil
      if !retire, link["enabled"]?.truthy != true { continue }
      let engine = profile.map(syncEngineProfile) ?? ""
      if !retire, !snapshot.loadedEngines.contains(JSKey(engine)) {
        waiting.insert(engine)
        continue
      }

      let scope = "p:\(syncIdOf(link))"
      let state: ScopeState
      if link["awaitRemote"] == true {
        state = freshScope(scope, awaitRemote: true)
        var next = link.object ?? [:]
        next["awaitRemote"] = nil
        links[id] = .object(next)
      } else {
        state = scopes[scope] ?? freshScope(scope)
      }
      scopes[scope] = state
      let linksSaved = await checkpointBookmarkLinks()
      try Task.checkCancellation()
      if !linksSaved {
        if case .replay = persistence { _ = await checkpointBookmarkLinks() }
        return await result(joining: snapshot.joining, pending: snapshot.pending, waiting: waiting.elements, completed: false)
      }
      let (adapters, extensions) = try profileAdapters(id, engine: engine, syncID: syncIdOf(link), profile: profile, retiring: retire)
      let progress = try await runScope(scope, state: state, adapters: adapters, retiring: retire)
      folder?.scanMemory.visitedProfile(id)
      try Task.checkCancellation()
      pending += state.pending
      guard progress != .deferred else { continue }
      if progress == .applied, let extensions {
        try await extensions.reconcile(BookmarkWire.nativeEntries(visible(state, "ext:"), value: { $0 }), snapshot.now) { state.records[BookmarkString.encode($0)]?.h }
        try Task.checkCancellation()
      }
      if retire {
        var next = link.object ?? [:]
        next.removeValue(forKey: "retire")
        links[id] = .object(next)
        if profile == nil {
          retired[scope] = state.seq
          scopes.removeValue(forKey: scope)
          recoveryMemory?.unverified.remove(JSKey(scope))
          recoveryMemory?.looked[scope] = nil
          recoveryMemory?.delivered[scope] = nil
          recoveryMemory?.baselines[scope] = nil
          recoveryMemory?.revival[scope] = nil
          links.removeValue(forKey: id)
        }
      }
    }
    let linksSaved = await checkpointBookmarkLinks()
    let completed: Bool
    switch persistence {
    case .replay: completed = true
    case .journal: completed = linksSaved
    }
    return await result(joining: snapshot.joining && !app.joined, pending: pending, waiting: waiting.elements, completed: completed)
  }

  private func result(joining: Bool, pending: Double, waiting: [String], completed: Bool) async -> SyncCycleReplay {
    let saved: JSONObject
    let effects: [SyncCycleEffect]
    switch persistence {
    case .replay(let frozen):
      saved = scopes.mapValues(\.json)
      effects = await frozen.effects
    case .journal:
      saved = JSMap(scopes.map { name, scope in
        var fields = scope.json.object!
        fields["base"] = .object(scope.base.mapValues { .string(BookmarkString.encode($0)) })
        fields[ScopeState.historyBaselineExpiryField] = scope.historyBaselineExpiry.map(JSONValue.number)
        return (BookmarkString.encode(name), .object(fields))
      })
      effects = []
    }
    return SyncCycleReplay(
      clock: clock.last, joining: joining, links: links, scopes: saved,
      retired: retired, waitingForEngines: waiting, pending: pending, effects: effects,
      scopeRuntime: scopes.mapValues { .init(waitingAfterPull: $0.waitingAfterPull, downloadingRecently: $0.downloadingRecently) },
      tileFolders: JSMap(folders.snapshot.map { ($0.key, $0.value) }), profileRemovals: profileRemovals,
      bookmarkLinkCheckpoint: bookmarkLinkCheckpoint, completed: completed, recoveryMemory: recoveryMemory)
  }

  private func checkpointBookmarkLinks() async -> Bool {
    guard let prefix = snapshot.bookmarkLinkPrefix, let generation = host.bookmarkWriterGeneration else { return true }
    let wanted = links.filter { _, link in link["enabled"]?.truthy == true && link["retire"]?.truthy != true }
      .mapValues { prefix + syncIdOf($0) }
    if let checkpoint = bookmarkLinkCheckpoint, checkpoint.generation == generation,
      wanted.mapValues(JSONValue.string) == checkpoint.links.mapValues(JSONValue.string)
    {
      return true
    }
    guard (try? await host.checkpointBookmarkLinks(wanted, generation: generation)) == true else { return false }
    bookmarkLinkCheckpoint = BookmarkLinkCheckpoint(generation: generation, links: wanted)
    return true
  }

  private enum ScopeProgress { case applied, held, deferred }

  private func runScope(_ scope: String, state: ScopeState, adapters: [SyncAdapter], retiring: Bool) async throws -> ScopeProgress {
    var options = ScopeOptions()
    switch persistence {
    case .replay(let frozen):
      options.persist = { await frozen.persist(scope, $0) }
    case .journal(let journal):
      journal.configure(&options)
    }
    let nativeProfile = scope != "app" && snapshot.nativeWorkspace
    options.writtenKeysOnly = snapshot.redesign || nativeProfile
    options.legacyNativeWorkspaceOutcomes = nativeProfile && !snapshot.redesign
    if scope == "app" { options.didPull = { self.appRead = true } }
    options.bookmarkWire = true
    options.durableApply = host
    if scope != "app" { options.expired = historyExpired }
    var guarded = adapters
    var recovery: NativeSyncRecoveryGuard?
    if let memory = recoveryMemory, memory.unverified.contains(JSKey(scope)) || state.unknown["rebuild"] != nil
      || state.unknown["heldOutbox"] != nil || memory.revival[scope] != nil
      || memory.looked[scope].map({ seen in adapters.contains { !seen.contains(JSKey($0.prefix)) } }) == true
    {
      let guardForScope = NativeSyncRecoveryGuard(memory, scope: scope, state: state, now: snapshot.now)
      recovery = guardForScope
      guarded = try await guardForScope.prepare(adapters, retiring: retiring)
      options.willPull = guardForScope.beginPull
      options.willIngest = guardForScope.observe
      options.saveScanObservation = guardForScope.saveScanObservation
      options.restoreScanObservation = guardForScope.restoreScanObservation
      options.didClassify = guardForScope.classify
      let didPull = options.didPull
      options.didPull = {
        let recovered: JSMap<[Op]>
        if case .journal(let journal) = self.persistence {
          recovered = journal.recoveredEdits(in: scope, appliedTo: state)
        } else {
          recovered = [:]
        }
        try guardForScope.afterPull(device: self.wireDevice, recovered: recovered)
        try didPull?()
      }
      options.canCompact = { guardForScope.verified }
      options.canApply = guardForScope.permitsApply
      options.recoveryBase = guardForScope.applyBase
    } else {
      recoveryMemory?.looked[scope] = nil
      recoveryMemory?.delivered[scope] = nil
    }
    let cycle = try await syncScope(
      scope: scope, state: state, transport: transport, adapters: guarded, clock: clock,
      device: wireDevice, now: { snapshot.now }, options: options)
    if let recovery {
      if !cycle.scanDeferred { recovery.settle(adapters, allTypes: snapshot.types.count == SyncDataType.allCases.count) }
      if recovery.verified { recoveryMemory?.unverified.remove(JSKey(scope)) }
      recoveryMemory?.looked[scope] = recovery.looked
      recoveryMemory?.delivered[scope] = recovery.looked.map { _ in recovery.delivered }
      recoveryMemory?.baselines[scope] = recovery.baselines
      if recovery.verified, recovery.revival?.isEmpty == true, state.outbox.isEmpty, state.journal?.isEmpty != false {
        retired[scope] = nil
        recoveryMemory?.revival[scope] = nil
      } else {
        recoveryMemory?.revival[scope] = recovery.revival.map { .array($0.map(\.json)) }
      }
    }
    if cycle.scanDeferred { return .deferred }
    if recovery?.permitsApply("ext:") == false { return .held }
    if scope != "app" { removeExpiredHistoryBaselines(state, now: snapshot.now) }
    return .applied
  }

  private func appAdapters(_ app: ScopeState) -> [SyncAdapter] {
    let name = snapshot.deviceName
    let device = DeviceAdapter(deviceId: snapshot.device, name: { name }, retired: snapshot.retiring, version: snapshot.deviceVersion)
    if snapshot.retiring { return [device] }
    let enabled: SyncLinks = { self.links.filter { _, link in link["enabled"]?.truthy == true } }
    var adapters: [SyncAdapter] = []
    if snapshot.types.contains(.settings) { adapters.append(LegacyNamesAdapter(NativeStringAdapter(SettingsAdapter(store: host.store)))) }
    adapters += [
      NativeStringAdapter(SharedDataAdapter(store: host.store, links: { self.links })),
      ProfilesAdapter(store: host.store, links: enabled, profileRemovals: { self.dueProfileRemovals(app) }),
      NativeStringAdapter(ProfileThemesAdapter(store: host.store, links: enabled, records: {
        JSMap(BookmarkWire.nativeEntries(app.records.filter { key, _ in key.jsStartsWith("pth:") }.map { ($0.key, $0.value) }, value: { $0.json }))
      }, adopted: { self.adoptTheme($0) })),
      device,
    ]
    return adapters
  }

  private func profileAdapters(
    _ id: String, engine: String, syncID: String, profile: Profile?, retiring: Bool
  ) throws -> ([SyncAdapter], ExtensionsAdapter?) {
    let types = snapshot.types
    let ownsData = profile?.dataId?.isEmpty ?? true
    let name = snapshot.deviceName
    let tabs = LegacyNamesAdapter(DeviceTabsAdapter(
      store: host.store, profileId: id, deviceId: snapshot.device, name: { name }, retired: retiring || !types.contains(.tabs)))
    if retiring { return ([tabs], nil) }
    if snapshot.nativeWorkspace, types.contains(.pinned), host.store.state.pinSync[id]?["pinScope"] != .string(syncID) {
      try host.store.runPinned { session in
        session.update { state in
          var sync = state.pinSync[id] ?? [:]
          if sync["pinScope"] != nil, let choices = state.pinChoices[id] {
            state.pinChoices[id] = choices.filter { key, _ in !key.jsStartsWith("remove:") }
          }
          sync["pinScope"] = .string(syncID)
          state.pinSync[id] = sync
        }
      }
    }
    let applyPins: ((Command) throws -> JSONValue?)? = snapshot.nativeWorkspace ? host.applyNativePins : nil
    var adapters = types.contains(.pinned) ? pinnedAreaAdapters(store: host.store, profileId: id, folders: folders, nativeApply: applyPins, wireStrings: true) : []
    if ownsData, types.contains(.bookmarks) {
      adapters.append(LegacyNamesAdapter(try HostedBookmarksAdapter(host: host.bookmarks, profile: id, device: wireDevice)))
    }
    if ownsData, types.contains(.history) {
      let now = snapshot.now
      adapters.append(LegacyNamesAdapter(HistoryAdapter(store: host.store, host: host.history, profileId: id, now: { now }, commands: host.historyCommands)))
    }
    adapters.append(tabs)
    if snapshot.nativeWorkspace, types.contains(.tabs) {
      for prefix in [PrimaryTabRecords.prefix, WindowObjectRecords.prefix] {
        adapters.append(NativeStringAdapter(PrimaryTabsAdapter(
          store: host.store, profile: id, scope: syncID, dispatch: host.applyNativePrimaryTabs,
          checkpoint: host.checkpointPrimaryTabs, device: snapshot.device, prefix: prefix)))
      }
    }
    if ownsData, types.contains(.passwords), let passwords = host.passwords(profile: id, engine: engine, syncID: syncID) {
      adapters.append(NativeStringAdapter(passwords, passwordField: passwords is LedgerPasswordsAdapter ? "s" : "p"))
    }
    if types.contains(.settings) { adapters.append(NativeStringAdapter(DeveloperModeAdapter(store: host.store, profileId: id))) }
    let extensions = ownsData && types.contains(.extensions) ? host.extensions(profile: id, engine: engine) : nil
    if let extensions { adapters.append(NativeStringAdapter(extensions)) }
    return (adapters, extensions)
  }

  private func freshScope(_ name: String, awaitRemote: Bool = false) -> ScopeState {
    let state = ScopeState()
    state.seq = retired.removeValue(forKey: name) ?? 0
    state.awaitRemote = awaitRemote ? true : nil
    return state
  }

  private func linkProfiles(_ app: ScopeState) throws {
    let local = host.store.state
    let remote = visible(app, "prof:")
    var taken = OrderedSet(links.values.map(syncIdOf))
    var refused = false
    for id in local.profileOrder {
      guard let profile = local.profiles[id], !Ids.isIncognitoProfile(id), links[id] == nil else { continue }
      let match = snapshot.joining ? remote.lazy.compactMap { key, value -> String? in
        guard let syncID = NativeWireKeys.decode(key.jsSlice(5)), !taken.contains(syncID) else { return nil }
        let matches = id == Settings.defaultProfileID
          ? value["d"]?.truthy == true : value["n"]?.string?.jsEquals(BookmarkString.encode(profile.name)) == true
        return matches ? syncID : nil
      }.first : nil
      guard let syncID = match ?? snapshot.newProfileIDs[id], !taken.contains(syncID) else {
        throw SyncError(description: "Missing unique frozen sync identity")
      }
      links[id] = ["syncId": .string(syncID), "enabled": true]
      taken.insert(syncID)
      if match != nil {
        let scope = "p:\(syncID)"
        scopes[scope] = freshScope(scope, awaitRemote: true)
        do { try pairTheme(app, id: id, syncID: syncID) } catch { refused = true }
      }
    }
    for (id, link) in links where local.profiles[id] == nil && link["retire"]?.truthy != true {
      var next = link.object ?? [:]
      next["retire"] = true
      links[id] = .object(next)
    }
    if refused { throw ThemePairingRefusal() }
  }

  private func dueProfileRemovals(_ app: ScopeState) -> [String] {
    guard !snapshot.joining, !profileRemovals.isEmpty, app.unknown["folderPullScan"] == nil else { return [] }
    func removedHere(_ removal: SyncProfileRemoval) -> Bool {
      removal.ids.allSatisfy { id in
        let record = app.records[BookmarkString.encode("prof:\(id)")]
        return record?.v.isNull == true && record?.o.device.jsEquals(wireDevice) == true
      }
    }
    let sentAll = app.outbox.isEmpty && (app.journal?.isEmpty ?? true)
    profileRemovals = profileRemovals.filter { removal in
      if removedHere(removal) { return !sentAll }
      return stillMatches(removal, app)
    }
    let young: (Double) -> Bool = { self.snapshot.now - $0 <= ScopeOptions().damagedGiveUp }
    guard appRead, !(app.pendingSince?.values.contains(where: young) ?? false),
      !app.damaged.contains(where: { id, at in app.files[id] == nil && young(at) }) else { return [] }
    return profileRemovals.filter { !removedHere($0) }.flatMap { $0.ids.map { "prof:\($0)" } }
  }

  private func stillMatches(_ removal: SyncProfileRemoval, _ app: ScopeState) -> Bool {
    guard let current = SyncProfileRemoval.offer(root: removal.root, app: app, links: links),
      current.ids.count == removal.ids.count, Set<JSKey>(current.ids.map(JSKey.init)) == Set<JSKey>(removal.ids.map(JSKey.init)) else { return false }
    return removal.ids.allSatisfy { current.stamps[$0]?.jsEquals(removal.stamps[$0] ?? "") == true }
  }

  private func adoptTheme(_ id: String) {
    guard var link = links[id]?.object, link.removeValue(forKey: "themeAdopting") != nil else { return }
    links[id] = .object(link)
  }

  private func pairTheme(_ app: ScopeState, id: String, syncID: String) throws {
    let key = BookmarkString.encode("pth:\(syncID)")
    let angle = BookmarkString.encode(ProfileThemesAdapter.angleKey(syncID))
    let profileKey = BookmarkString.encode("prof:\(syncID)")
    let themeRecord = app.records[key]?.v
    let hasTheme = themeRecord?.truthy == true
    let theme: JSONValue?? = hasTheme ? themeFromRecord(themeRecord, app.records[angle]?.v) : app.records[profileKey].flatMap { legacyThemeOf($0.v) }.map(Optional.some)
    var link = links[id]?.object ?? [:]
    link["themeAdopting"] = true
    links[id] = .object(link)
    if let theme {
      do {
        try host.applyPairedTheme(profile: id, patch: ["theme": theme ?? .null])
      } catch {
        var unapplied = OrderedSet(app.unapplied)
        for affected in hasTheme ? [key, angle] : [profileKey] {
          guard let record = app.records[affected] else { continue }
          unapplied.insert(affected)
          guard app.base[affected]?.jsEquals(BookmarkWire.canonicalBookmark(record.v)) == true else { continue }
          if affected == profileKey, let profile = host.store.state.profiles[id] {
            var local: JSONObject = ["n": .string(profile.name), "c": .string(profile.color)]
            local["i"] = profile.json["icon"]
            if id == Settings.defaultProfileID { local["d"] = true }
            app.base[affected] = BookmarkWire.canonicalBookmark(BookmarkWire.fromNative(.object(local)))
          } else {
            app.base.removeValue(forKey: affected)
          }
        }
        app.unapplied = unapplied.elements
        throw error
      }
    }
    if themeFromRecord(themeRecord, nil) != nil { adoptTheme(id) }
  }

  private func settleThemes(_ app: ScopeState) {
    for (id, link) in links where link["themeAdopting"]?.truthy == true {
      let key = BookmarkString.encode("pth:\(syncIdOf(link))")
      if let value = app.records[key]?.v, themeFromRecord(value, nil) != nil, app.base[key]?.jsEquals(BookmarkWire.canonicalBookmark(value)) == true { adoptTheme(id) }
    }
  }

  private func confirmThemes(_ app: ScopeState) {
    settleThemes(app)
    guard app.pending == 0, app.damaged.isEmpty, !app.files.values.contains(where: { $0.k == .bad }) else { return }
    for (id, link) in links where link["themeAdopting"]?.truthy == true {
      let syncID = syncIdOf(link)
      let key = BookmarkString.encode("pth:\(syncID)")
      let keys = OrderedSet([BookmarkString.encode("prof:\(syncID)"), key, BookmarkString.encode(ProfileThemesAdapter.angleKey(syncID))].map(JSKey.init))
      if app.unapplied.contains(where: { keys.contains(JSKey($0)) }) { continue }
      if nullish(app.records[key]?.v) { adoptTheme(id) }
    }
  }
}
