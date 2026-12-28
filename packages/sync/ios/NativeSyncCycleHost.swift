import Foundation
import SolaraCore
import SolaraEngine
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraSync
import SolaraSyncCore
import Synchronization

enum NativeSyncEngineFailure: Error {
  case malformedReply
  case refused
}

func requireNativeSync(_ admitted: @Sendable () -> Bool) throws {
  try Task.checkCancellation()
  guard admitted() else { throw SyncSession.Failure.interrupted }
}

struct NativeSyncProfile: Sendable {
  let id: String
  let engine: String
  let createdAt: Double

  init?(store: Store, id: String) {
    let state = store.state
    guard let profile = state.profiles[id], profile.id.jsEquals(id), !Ids.isIncognitoProfile(id) else { return nil }
    self.id = id
    self.engine = state.engineProfile(id)
    self.createdAt = profile.createdAt
    guard matches(state) else { return nil }
  }

  func matches(_ state: BrowserState) -> Bool {
    guard let profile = state.profiles[id] else { return false }
    return profile.id.jsEquals(id) && profile.createdAt == createdAt && state.engineProfile(id).jsEquals(engine)
      && !state.orphanedProfileData.contains { $0.jsEquals(engine) }
  }
}

struct NativeSyncServices: Sendable {
  let history: NativeSyncHistoryServices
  let engineLoaded: @MainActor @Sendable (String) -> Bool
  let refreshExtensions: @MainActor @Sendable (String) -> Void
}

@MainActor
func nativeSyncReply<Value: Sendable>(
  _ start: (@escaping @Sendable (Value) -> Void) -> Void
) async throws -> Value {
  try Task.checkCancellation()
  let (replies, reply) = AsyncThrowingStream<Value, any Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
  let timeout = Task {
    try await Task.sleep(for: .seconds(20))
    reply.finish(throwing: SyncSession.Failure.interrupted)
  }
  defer {
    timeout.cancel()
    reply.finish()
  }
  start {
    reply.yield($0)
    reply.finish()
  }
  var iterator = replies.makeAsyncIterator()
  guard let value = try await iterator.next() else { throw SyncSession.Failure.interrupted }
  try Task.checkCancellation()
  return value
}

@MainActor
func nativeSyncEngineCall(
  _ name: String, engine: String, arguments: JSONValue? = nil, admitted: @Sendable () -> Bool
) async throws -> JSONValue {
  try requireNativeSync(admitted)
  let text: String = try await nativeSyncReply { receive in
    SolaraCoreEngineBridge.call(name, profile: engine, args: arguments?.text(), completion: receive)
  }
  try requireNativeSync(admitted)
  guard let value = try? JSONValue.parse(Data(text.utf8), strictSyntax: true), value.object != nil else {
    throw NativeSyncEngineFailure.malformedReply
  }
  guard value["error"] == nil else { throw NativeSyncEngineFailure.refused }
  return value
}

final class NativeSyncAdapterMemory {
  fileprivate var legacy = JSMap<PasswordsMemory>()
  fileprivate var ledgerAdmission = LegacyLedgerAdmission()
  fileprivate struct SealedState {
    var adapters = JSMap<LedgerPasswordsMemory>()
    var profiles = JSMap<String>()
    var decisions = JSMap<(identity: String, presented: LedgerPasswordsMemory, choice: HeldChoice)>()
  }

  fileprivate let sealed = Mutex(SealedState())

  var heldPasswords: JSONObject {
    sealed.withLock { state in
      JSONObject(state.profiles.compactMap { profile, identity in
        let count = state.adapters[identity]?.held.count ?? 0
        return count > 0 ? (BookmarkString.encode(profile), .number(Double(count))) : nil
      })
    }
  }

  func resolveHeld(_ profile: String, choice: HeldChoice) -> Bool {
    sealed.withLock { state in
      guard let identity = state.profiles[profile], let presented = state.adapters[identity], !presented.held.isEmpty,
        state.decisions[profile] == nil else { return false }
      state.decisions[profile] = (identity, presented, choice)
      return true
    }
  }

  fileprivate var extensions = JSMap<ExtensionSyncMemory>()
}

final class NativeSyncCycleHost: SyncCycleHost {
  let store: Store
  let historyCommands: HistoryCommandQueue
  private let bookmarkHost: NativeBookmarkSyncHost
  private let historyHost: NativeSyncHistory
  private let services: NativeSyncServices
  private let intents: NativeExtensionIntents
  private let passwordsHost: NativeSyncPasswords.Context
  private let admitted: @Sendable () -> Bool
  private let durableApply: any SyncDurableApply
  private let checkpointWorkspace: @MainActor @Sendable () -> Bool
  private let memory: NativeSyncAdapterMemory
  private let forced: Bool
  private let ledgerPrefix: String
  private var passwordProfiles = JSMap<NativeSyncProfile>()

  var passwordConflicts: [(NativeSyncProfile, [String])] {
    passwordProfiles.compactMap { identity, binding in
      let sites = legacyAdapters[identity]?.conflictSites ?? sealedAdapters[identity]?.conflictSites ?? []
      return sites.isEmpty ? nil : (binding, sites.sorted())
    }
  }

  private var legacyAdapters = JSMap<PasswordsAdapter>()
  private var sealedAdapters = JSMap<LedgerPasswordsAdapter>()
  private var sealedProfiles = JSMap<String>()
  private var handledDecisions = Set<JSKey>()
  private var extensionAdapters = JSMap<ExtensionsAdapter>()

  init?(
    store: Store, services: NativeSyncServices, directory: URL, keys: SyncKeys, sealedPasswords: Bool, forced: Bool,
    ledgerPrefix: String, memory: NativeSyncAdapterMemory, intents: NativeExtensionIntents,
    admitted: @escaping @Sendable () -> Bool, durableApply: any SyncDurableApply, checkpointWorkspace: @escaping @MainActor @Sendable () -> Bool
  ) {
    guard let bookmarkHost = NativeBookmarkSyncHost(admitted: admitted) else { return nil }
    let historyHost = NativeSyncHistory(store: store, services: services.history, admitted: admitted)
    self.store = store
    self.bookmarkHost = bookmarkHost
    self.historyHost = historyHost
    self.historyCommands = HistoryCommandQueue(submit: historyHost.submit)
    self.services = services
    self.intents = intents
    self.admitted = admitted
    self.durableApply = durableApply
    self.checkpointWorkspace = checkpointWorkspace
    self.memory = memory
    self.forced = forced
    self.ledgerPrefix = ledgerPrefix
    self.passwordsHost = .init(
      store: store, ledgerURL: directory.appendingPathComponent("sync-pw-ledger.json"),
      keys: keys, sealed: sealedPasswords, admitted: admitted)
  }

  var bookmarks: any BookmarkSyncHost { bookmarkHost }
  var history: any HistoryHost { historyHost }
  var bookmarkWriterGeneration: UInt64? { bookmarkHost.generation }

  func checkpointBookmarkLinks(_ links: JSMap<String>, generation: UInt64) async throws -> Bool {
    try await bookmarkHost.checkpointLinks(links, generation: generation)
  }

  func passwords(profile: String, engine: String, syncID: String) -> (any SyncAdapter)? {
    guard let binding = NativeSyncProfile(store: store, id: profile), binding.engine.jsEquals(engine), admitted() else { return nil }
    let host = NativeSyncPasswords(context: passwordsHost, binding: binding)
    let now: @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 }
    let forced = self.forced
    let ledgerScope = ledgerPrefix + syncID
    let identity = JSONValue.array([.string(profile), .string(engine), .number(binding.createdAt), .string(ledgerScope)]).text()
    passwordProfiles[identity] = binding
    if passwordsHost.sealed {
      let adapter = LedgerPasswordsAdapter(
        host: host, profileId: profile, forced: { forced }, ledgerScope: { ledgerScope }, now: now,
        memory: memory.sealed.withLock { $0.adapters[identity] } ?? LedgerPasswordsMemory())
      sealedProfiles[profile] = identity
      let decision = memory.sealed.withLock { $0.decisions[profile] }
      if let decision {
        if !decision.identity.jsEquals(identity) ||
          decision.presented.held != adapter.memory.held || decision.presented.heldDigests != adapter.memory.heldDigests ||
          adapter.resolveHeld(decision.choice, matching: decision.presented) {
          handledDecisions.insert(JSKey(profile))
        }
      }
      sealedAdapters[identity] = adapter
      return adapter
    }
    let adapter = PasswordsAdapter(host: host, profileId: profile, forced: { forced }, now: now, memory: memory.legacy[identity] ?? PasswordsMemory())
    legacyAdapters[identity] = adapter
    return adapter
  }

  @MainActor
  func migrateLedger(_ recovery: LegacySyncRecovery, metadata: String, keys: SolaraSyncCore.SyncKeys) async throws -> String? {
    guard passwordsHost.sealed else { return nil }
    let url = passwordsHost.ledgerURL
    let source = NativeSyncPasswords.readLedgerDocument(url)
    if let generation = UInt64(exactly: recovery.highestGeneration),
      let migration = memory.ledgerAdmission.prepare(source, recovery: recovery, generation: generation, keys: keys) {
      let profiles = store.state.profiles.values.compactMap { NativeSyncProfile(store: store, id: $0.id) }
      let activeFence = {
        self.admitted() && DocumentStore.readDurable("sync.json")?.utf8.elementsEqual(metadata.utf8) == true
          && profiles.allSatisfy { $0.matches(self.store.state) } ? recovery.ledgerFence(generation: generation) : nil
      }
      let saved = try await migration.commit(
        engineProfile: { self.store.state.engineProfile($0) },
        readLogins: { engine in
          guard let binding = profiles.first(where: { $0.engine.jsEquals(engine) }) else { return nil }
          return try await NativeSyncPasswords(context: self.passwordsHost, binding: binding).readForMigration()
        },
        activeFence: activeFence,
        compareAndWrite: { replacement in
          guard case .contents(let bytes) = source, replacement.canReplace(source, at: activeFence()) else { return false }
          return (try? DocumentStore.compareAndWrite(url.lastPathComponent, expected: Data(bytes.utf8), contents: replacement.text) {
            self.admitted() && !Task.isCancelled && profiles.allSatisfy { $0.matches(self.store.state) }
          }) == true
        })
      if saved { return nil }
    }
    return switch memory.ledgerAdmission.pause(for: NativeSyncPasswords.readLedgerDocument(url)) {
    case .older: "older"
    case .newer: "newer"
    case .unreadable: "unreadable"
    case .unwritable: "unwritable"
    case nil: nil
    }
  }

  func run(
    _ snapshot: SyncCycleSnapshot, transport: any SyncTransport, journal: NativeSyncJournal,
    recoveryMemory: NativeSyncRecoveryMemory? = nil
  ) async throws -> SyncCycleReplay {
    try requireNativeSync(admitted)
    let result: Result<SyncCycleReplay, any Error>
    do {
      result = .success(try await runDurableSyncCycle(
        snapshot, host: self, transport: transport, journal: journal, recoveryMemory: recoveryMemory))
    }
    catch { result = .failure(error) }
    var ledgerSaved = true
    for adapter in sealedAdapters.values {
      let saved = await adapter.finishWrites()
      ledgerSaved = ledgerSaved && saved
    }
    try requireNativeSync(admitted)
    guard ledgerSaved else { throw NativeSyncScheduler.Failure.retry }
    memory.legacy = legacyAdapters.mapValues(\.memory)
    let sealedMemory = sealedAdapters.mapValues(\.memory)
    memory.sealed.withLock {
      $0.adapters = sealedMemory
      $0.profiles = sealedProfiles
      for profile in handledDecisions { $0.decisions[profile.text] = nil }
    }
    memory.extensions = extensionAdapters.mapValues(\.memory)
    return try result.get()
  }

  func extensions(profile: String, engine: String) -> ExtensionsAdapter? {
    guard admitted(), SolaraCoreEngineBridge.exports("ac_extensions_sync_state"), SolaraCoreEngineBridge.exports("ac_extensions_sync_apply"),
      let binding = NativeSyncProfile(store: store, id: profile), binding.engine.jsEquals(engine) else { return nil }
    let identity = JSONValue.array([.string(profile), .string(engine), .number(binding.createdAt)]).text()
    let adapter = ExtensionsAdapter(
      host: NativeSyncExtensions(binding: binding, store: store, services: services, saved: intents, admitted: admitted),
      memory: memory.extensions[identity] ?? ExtensionSyncMemory())
    extensionAdapters[identity] = adapter
    return adapter
  }

  func applyDurably(_ intent: SyncApplyIntent, apply: () async throws -> ApplyOutcome) async throws -> ApplyOutcome {
    try requireNativeSync(admitted)
    let outcome = try await durableApply.applyDurably(intent) {
      try requireNativeSync(admitted)
      let result = try await apply()
      try requireNativeSync(admitted)
      return result
    }
    try requireNativeSync(admitted)
    return outcome
  }

  func checkpointPrimaryTabs() async throws {
    try requireNativeSync(admitted)
    guard await checkpointWorkspace() else { throw SyncSession.Failure.interrupted }
    try requireNativeSync(admitted)
  }

  func applyNativePrimaryTabs(_ command: Command) throws -> JSONValue? {
    try applyNativePins(command)
  }

  func applyNativePins(_ command: Command) throws -> JSONValue? {
    try store.sequence {
      try requireNativeSync(admitted)
      do { return try store.dispatch(command, origin: .sync, fromSync: true).result }
      catch is StoreBusy { return .bool(false) }
    }
  }

  func applyPairedTheme(profile: String, patch: JSONObject) throws {
    try store.sequence {
      try requireNativeSync(admitted)
      try applySyncedProfilePatch(store, profile, patch)
    }
  }
}

final class NativeSyncApplyFence: SyncDurableApply {
  private let admitted: @Sendable () -> Bool

  init(admitted: @escaping @Sendable () -> Bool) { self.admitted = admitted }

  func applyDurably(_ intent: SyncApplyIntent, apply: () async throws -> ApplyOutcome) async throws -> ApplyOutcome {
    try requireNativeSync(admitted)
    let outcome = try await apply()
    try requireNativeSync(admitted)
    return outcome
  }
}

final class NativeSyncReplica {
  private var identity: String?
  private(set) var transportLocation: SyncVault.Operation.Location?
  private(set) var adapters = NativeSyncAdapterMemory()
  private(set) var intents = NativeExtensionIntents()
  private(set) var recovery: NativeSyncRecoveryMemory?
  private(set) var scans = NativeSyncScanMemory()
  private(set) var scopeRuntime = JSMap<SyncScopeRuntime>()
  private(set) var tileFolders = JSMap<[String]>()
  private(set) var bookmarkLinks: BookmarkLinkCheckpoint?
  private(set) var removalScope: JSONValue?

  func bind(_ identity: String) {
    guard self.identity?.jsEquals(identity) != true else { return }
    self.identity = identity
    transportLocation = nil
    adapters = NativeSyncAdapterMemory()
    intents = NativeExtensionIntents()
    recovery = nil
    scans = NativeSyncScanMemory()
    scopeRuntime = [:]
    tileFolders = [:]
    bookmarkLinks = nil
    removalScope = nil
  }

  func update(_ result: SyncCycleReplay) {
    recovery = result.recoveryMemory
    scopeRuntime = result.scopeRuntime
    tileFolders = result.tileFolders
    bookmarkLinks = result.bookmarkLinkCheckpoint
    let app = result.scopes["app"]
    if app?["folderPullScan"] == nil { removalScope = app }
  }

  func discardTransport() {
    scans = NativeSyncScanMemory()
    scopeRuntime = [:]
    recovery = nil
  }

  func bindTransport(_ location: SyncVault.Operation.Location?) {
    if transportLocation != location { discardTransport() }
    transportLocation = location
  }

  static func readRemoval(_ value: JSONValue) throws -> SyncProfileRemoval {
    guard let root = value["root"]?.string.flatMap(NativeWireKeys.decode), let ids = value["ids"]?.array, let stamps = value["h"]?.object
    else { throw SyncSession.Failure.interrupted }
    let admittedIDs = try ids.map { id in
      guard let decoded = id.string.flatMap(NativeWireKeys.decode) else { throw SyncSession.Failure.interrupted }
      return decoded
    }
    let admittedStamps = try JSMap<HLC>(stamps.map { id, stamp in
      guard let decoded = NativeWireKeys.decode(id), let h = stamp.string else { throw SyncSession.Failure.interrupted }
      return (decoded, h)
    })
    return SyncProfileRemoval(root: root, ids: admittedIDs, stamps: admittedStamps)
  }

  static func writeRemoval(_ removal: SyncProfileRemoval) -> JSONValue {
    [
      "root": .string(BookmarkString.encode(removal.root)),
      "ids": .array(removal.ids.map { .string(BookmarkString.encode($0)) }),
      "h": .object(JSONObject(removal.stamps.map { (BookmarkString.encode($0.key), .string($0.value)) })),
    ]
  }

  static func projection(
    saved: JSONValue, lastSyncedAt: Double, result: SyncCycleReplay, heldPasswords: JSONObject, ledgerPause: String?
  ) -> String {
    let scopes = JSONObject(result.scopes.map { name, scope in
      var prefixes = name == "app" ? ["dev:", "prof:", "share:", "pth:"] : ["tabs:"]
      #if DEBUG
      prefixes.append("ext:")
      #endif
      let records = (scope["records"]?.object ?? [:]).filter { key, _ in prefixes.contains { key.jsStartsWith($0) } }
      return (name, .object([
        "seq": scope["seq"] ?? 0,
        "records": .object(records),
        "seen": scope["seen"] ?? [:],
        "unapplied": [],
      ]))
    })
    var document = saved.object ?? [:]
    document["lastSyncedAt"] = .number(lastSyncedAt)
    document["scopes"] = .object(scopes)
    return JSONValue.object([
      "status": "updated",
      "document": .object(document),
      "pending": .number(result.pending),
      "heldPasswords": .object(heldPasswords),
      "ledgerPause": ledgerPause.map(JSONValue.string) ?? .null,
      "wireRefused": .bool(result.scopes.values.contains { $0["wireRefusals"]?.array?.isEmpty == false }),
      "waiting": .array(result.waitingForEngines.map { .string(BookmarkString.encode($0)) }),
    ]).bookmarkText()
  }
}
