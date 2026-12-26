import Foundation
import Observation
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraSync
import Synchronization

final class NativeExtensionIntents: Sendable {
  private struct State: Sendable {
    var document: JSONObject?
    var dirty = false
  }

  private static let name = "sync-extensions.json"
  private let state = Mutex(State())

  private func load(_ state: inout State) throws -> JSONObject {
    if let document = state.document { return document }
    _ = try DocumentStore.directoryURL()
    let read = DocumentStore.readResult(Self.name)
    let document: JSONObject
    if let text = read["contents"] {
      guard let wire = try? JSONValue.parseBookmark(text, strictSyntax: true), let fields = NativeWireKeys.decodeValue(wire)?.object,
        let generation = fields["generation"]?.number, generation.isFinite, generation >= 0, generation <= 9_007_199_254_740_991,
        generation.rounded() == generation, let profiles = fields["profiles"]?.object,
        profiles.values.allSatisfy({ profile in
          guard let records = profile.object else { return false }
          return records.values.allSatisfy { value in
            guard let stamp = Self.intent(value) else { return false }
            return stamp.g <= generation
          }
        })
      else { throw SyncSession.Failure.interrupted }
      document = fields
    } else {
      guard read["failure"] == nil else { throw SyncSession.Failure.interrupted }
      document = ["generation": 0, "profiles": .object(JSONObject())]
    }
    state.document = document
    return document
  }

  private static func intent(_ value: JSONValue) -> ExtensionIntent? {
    guard let kind = value["kind"]?.string.flatMap(ExtensionIntent.Kind.init(rawValue:)),
      let stamp = value["g"]?.number, stamp.isFinite, stamp > 0, stamp.rounded() == stamp else { return nil }
    return ExtensionIntent(kind: kind, g: stamp)
  }

  private func persist(_ state: inout State, admitted: @Sendable () -> Bool) throws {
    guard state.dirty, let document = state.document else { return }
    try requireNativeSync(admitted)
    let directory = try PairingDurableStore.canonical(DocumentStore.directoryURL())
    try PairingPOSIXDurableIO().replace(Data(JSONValue.object(document).text().utf8), at: directory.appendingPathComponent(Self.name))
    state.dirty = false
  }

  func prepare(admitted: @Sendable () -> Bool) throws {
    try requireNativeSync(admitted)
    try state.withLock { state in
      _ = try load(&state)
      try persist(&state, admitted: admitted)
    }
  }

  func record(_ changes: [(String, ExtensionIntent.Kind)], engine: String, admitted: @Sendable () -> Bool) throws {
    try state.withLock { state in
      var document = try load(&state)
      if !changes.isEmpty {
        var generation = document["generation"]?.number ?? 0
        guard generation + Double(changes.count) <= 9_007_199_254_740_991 else { throw SyncSession.Failure.interrupted }
        var profiles = document["profiles"]?.object ?? [:]
        var pending = profiles[engine]?.object ?? [:]
        for (id, kind) in changes {
          generation += 1
          pending[id] = ["g": .number(generation), "kind": .string(kind.rawValue)]
        }
        profiles[engine] = .object(pending)
        document["generation"] = .number(generation)
        document["profiles"] = .object(profiles)
        state.document = document
        state.dirty = true
      }
      try persist(&state, admitted: admitted)
    }
  }

  func read(_ engine: String) -> JSMap<ExtensionIntent> {
    state.withLock { state in
      let pending = state.document?["profiles"]?[engine]?.object ?? [:]
      return JSMap(pending.compactMap { key, value in Self.intent(value).map { (key, $0) } })
    }
  }

  func settle(_ published: JSMap<Double>, engine: String, admitted: @Sendable () -> Bool) {
    try? state.withLock { state in
      try requireNativeSync(admitted)
      guard var document = state.document, var profiles = document["profiles"]?.object, var pending = profiles[engine]?.object else { return }
      let checked = JSONObject(pending.filter { published[$0.key] != $0.value["g"]?.number })
      guard checked.count != pending.count else { return }
      pending = checked
      profiles[engine] = .object(pending)
      document["profiles"] = .object(profiles)
      try persistSettlement(document, state: &state, admitted: admitted)
    }
  }

  private func persistSettlement(_ document: JSONObject, state: inout State, admitted: @Sendable () -> Bool) throws {
    var settled = State(document: document, dirty: true)
    try persist(&settled, admitted: admitted)
    state = settled
  }
}

final class NativeSyncExtensions: ExtensionsHost, Sendable {
  private let binding: NativeSyncProfile
  private let store: Store
  private let services: NativeSyncServices
  private let saved: NativeExtensionIntents
  private let admitted: @Sendable () -> Bool

  init(binding: NativeSyncProfile, store: Store, services: NativeSyncServices, saved: NativeExtensionIntents, admitted: @escaping @Sendable () -> Bool) {
    self.binding = binding
    self.store = store
    self.services = services
    self.saved = saved
    self.admitted = admitted
  }

  private var active: Bool { admitted() && binding.matches(store.state) }

  private static func isID(_ id: String) -> Bool {
    id.utf8.count == 32 && id.utf8.allSatisfy { (97...112).contains($0) }
  }

  private static func ids(_ value: JSONValue?) throws -> [String] {
    guard let items = value?.array else { throw SyncSession.Failure.interrupted }
    let ids = items.compactMap(\.string)
    guard ids.count == items.count, ids.allSatisfy(isID) else { throw SyncSession.Failure.interrupted }
    return ids
  }

  @MainActor func read() async throws -> LocalExtensions? {
    let active: @Sendable () -> Bool = { self.active }
    try requireNativeSync(active)
    let engine = binding.engine
    guard services.engineLoaded(engine) else { return nil }
    try saved.prepare(admitted: active)
    let reply: JSONValue
    do { reply = try await nativeSyncEngineCall("ac_extensions_sync_state", engine: engine, admitted: active) }
    catch NativeSyncEngineFailure.refused { return nil }
    guard reply["offersOnly"] == true else { return nil }
    guard let ready = reply["ready"]?.bool, let items = reply["extensions"]?.array, let intents = reply["intents"]?.array else {
      throw SyncSession.Failure.interrupted
    }
    var revisions = JSONObject()
    let changes: [(String, ExtensionIntent.Kind)] = try intents.map { item in
      guard let id = item["id"]?.string, Self.isID(id), let revision = item["revision"]?.string,
        let kind = item["kind"]?.string.flatMap(ExtensionIntent.Kind.init(rawValue:)) else { throw SyncSession.Failure.interrupted }
      revisions[id] = .string(revision)
      return (id, kind)
    }
    try saved.record(changes, engine: engine, admitted: active)
    if !revisions.isEmpty {
      let receipt = try await nativeSyncEngineCall("ac_extensions_sync_state", engine: engine,
        arguments: ["saved": .object(revisions)], admitted: active)
      guard receipt["intents"]?.array?.isEmpty == true else { throw SyncSession.Failure.interrupted }
    }
    let extensions = try items.map { value in
      guard let id = value["id"]?.string, Self.isID(id), let syncable = value["syncable"]?.bool else {
        throw SyncSession.Failure.interrupted
      }
      guard !syncable || (value["userDisabled"]?.bool != nil && value["pinned"]?.bool != nil) else {
        throw SyncSession.Failure.interrupted
      }
      return LocalExtension(id: id, syncable: syncable, version: value["version"]?.string,
        userDisabled: value["userDisabled"]?.bool, pinned: value["pinned"]?.bool)
    }
    return try LocalExtensions(
      ready: ready, extensions: extensions, pending: Self.ids(reply["pending"]),
      settling: reply["settling"].map { try Self.ids($0) }, queued: reply["queued"].map { try Self.ids($0) })
  }

  @MainActor func change(_ change: ExtensionChange) async throws -> Bool {
    let active: @Sendable () -> Bool = { self.active }
    try requireNativeSync(active)
    let engine = binding.engine
    guard Self.isID(change.id), services.engineLoaded(engine) else { return false }
    var arguments: JSONObject = ["id": .string(change.id)]
    switch change {
    case .cancel:
      arguments["record"] = ["removed": true]
    case .reconcile(_, let on, let pin):
      var record = JSONObject()
      record["on"] = on.map(JSONValue.bool)
      record["pin"] = pin.map(JSONValue.bool)
      arguments["record"] = .object(record)
    }
    defer { if active(), !Task.isCancelled { services.refreshExtensions(engine) } }
    do {
      let reply = try await nativeSyncEngineCall("ac_extensions_sync_apply", engine: engine, arguments: .object(arguments), admitted: active)
      guard let state = reply["state"]?.string else { throw NativeSyncEngineFailure.malformedReply }
      return ["kept", "absent", "cancelled", "blocked", "pending", "updating", "installed"].contains(state)
    } catch NativeSyncEngineFailure.refused {
      return false
    }
  }

  func intents() -> JSMap<ExtensionIntent> { active ? saved.read(binding.engine) : [:] }

  func settleIntents(_ published: JSMap<Double>) {
    saved.settle(published, engine: binding.engine, admitted: { self.active })
  }

  @MainActor func offers(_ ids: [String]) async {
    guard active, !Task.isCancelled else { return }
    NativeExtensionOffers.shared.update(ids.filter(Self.isID), engine: binding.engine, store: store)
  }
}

@MainActor @Observable
public final class NativeExtensionOffers {
  public static let shared = NativeExtensionOffers()
  private weak var owner: Store?
  private var lists = [String: [String]]()

  private func key(_ engine: String) -> String? {
    guard let root = try? DocumentStore.directoryURL() else { return nil }
    return "dismissedExtensions.\(root.path).\(engine)"
  }

  func update(_ ids: [String], engine: String, store: Store) {
    if owner !== store {
      owner = store
      lists.removeAll()
    }
    guard let key = key(engine) else { return }
    let dismissed = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    let visible = ids.filter { !dismissed.contains($0) }.sorted()
    if lists[engine] != visible { lists[engine] = visible }
  }

  public func list(_ engine: String, store: Store?) -> [String] {
    guard let store, owner === store else { return [] }
    return lists[engine] ?? []
  }

  public func dismiss(_ id: String, engine: String, store: Store?) {
    guard list(engine, store: store).contains(id), let key = key(engine) else { return }
    let defaults = UserDefaults.standard
    defaults.set((defaults.stringArray(forKey: key) ?? []) + [id], forKey: key)
    lists[engine]?.removeAll { $0 == id }
  }
}
