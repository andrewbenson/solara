import Foundation
import SolaraCore
import SolaraEngine
import SolaraModel
import SolaraStore
import SolaraSync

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
  fileprivate var sealed = JSMap<LedgerPasswordsMemory>()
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
  private let memory: NativeSyncAdapterMemory
  private let forced: Bool
  private let ledgerPrefix: String
  private var legacyAdapters = JSMap<PasswordsAdapter>()
  private var sealedAdapters = JSMap<LedgerPasswordsAdapter>()
  private var extensionAdapters = JSMap<ExtensionsAdapter>()

  init?(
    store: Store, services: NativeSyncServices, directory: URL, keys: SyncKeys, sealedPasswords: Bool, forced: Bool,
    ledgerPrefix: String, memory: NativeSyncAdapterMemory, intents: NativeExtensionIntents,
    admitted: @escaping @Sendable () -> Bool, durableApply: any SyncDurableApply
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
    if passwordsHost.sealed {
      let adapter = LedgerPasswordsAdapter(
        host: host, profileId: profile, forced: { forced }, ledgerScope: { ledgerScope }, now: now,
        memory: memory.sealed[identity] ?? LedgerPasswordsMemory())
      sealedAdapters[identity] = adapter
      return adapter
    }
    let adapter = PasswordsAdapter(host: host, profileId: profile, forced: { forced }, now: now, memory: memory.legacy[identity] ?? PasswordsMemory())
    legacyAdapters[identity] = adapter
    return adapter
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
    memory.sealed = sealedAdapters.mapValues(\.memory)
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
