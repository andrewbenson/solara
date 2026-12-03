import SolaraEngine
import SolaraModel
import SolaraStore
import SolaraSync
import Synchronization

public struct NativeSyncHistoryServices: Sendable {
  let snapshot: @MainActor @Sendable (String) -> HistorySnapshot
  let add: @MainActor @Sendable (String, [HistoryVisitPage], Double) async throws -> Int
  let delete: @MainActor @Sendable (String, [String]) async throws -> Void

  public init(
    snapshot: @escaping @MainActor @Sendable (String) -> HistorySnapshot,
    add: @escaping @MainActor @Sendable (String, [HistoryVisitPage], Double) async throws -> Int,
    delete: @escaping @MainActor @Sendable (String, [String]) async throws -> Void
  ) {
    self.snapshot = snapshot
    self.add = add
    self.delete = delete
  }
}

final class NativeSyncHistory: HistoryHost, Sendable {
  private struct View: Sendable {
    var binding: NativeSyncProfile
    let revision: Int
    var entries: [JSONValue]
    var floor: Double
  }

  private let store: Store
  private let services: NativeSyncHistoryServices
  private let admitted: @Sendable () -> Bool
  private let views = Mutex(JSMap<View>())

  init(store: Store, services: NativeSyncHistoryServices, admitted: @escaping @Sendable () -> Bool) {
    self.store = store
    self.services = services
    self.admitted = admitted
  }

  func refreshHistory(_ profileId: String) async throws {
    try requireNativeSync(admitted)
    let binding = NativeSyncProfile(store: store, id: profileId)
    let snapshot = if let binding { await services.snapshot(binding.engine) } else { HistorySnapshot() }
    try requireNativeSync(admitted)
    let view = binding.flatMap { binding -> View? in
      guard snapshot.ready, binding.matches(store.state) else { return nil }
      let entries: [JSONValue] = snapshot.entries.map { item in
        ["url": .string(item.url), "title": .string(item.title), "visits": .number(Double(item.visits)),
          "lastVisit": .number(item.lastVisit), "visitTimes": .array(item.visitTimes.map(JSONValue.number))]
      }
      return View(binding: binding, revision: snapshot.revision, entries: entries, floor: snapshot.floor)
    }
    views.withLock { views in
      if let view, let existing = views[profileId],
        existing.revision == view.revision, existing.binding.createdAt == view.binding.createdAt,
        existing.binding.engine.jsEquals(view.binding.engine) { return }
      views[profileId] = view
    }
  }

  func historyReady(_ profileId: String) -> Bool {
    guard admitted(), let binding = views.withLock({ $0[profileId]?.binding }) else { return false }
    return binding.matches(store.state)
  }

  func history(_ profileId: String) -> [JSONValue]? { views.withLock { $0[profileId]?.entries } }
  func historyFloor(_ profileId: String) -> Double? { views.withLock { $0[profileId]?.floor } }
  func engineProfile(_ profileId: String) -> String { store.state.engineProfile(profileId) }

  func setHistoryFloor(_ profileId: String, _ floor: Double) {
    views.withLock { $0[profileId]?.floor = floor }
  }

  func setHistory(_ profileId: String, _ entries: [JSONValue]) {
    views.withLock { $0[profileId]?.entries = entries }
  }

  private func check(_ engine: String) throws {
    try requireNativeSync(admitted)
    let bindings = views.withLock { $0.values.map(\.binding) }
    let state = store.state
    guard bindings.contains(where: { $0.engine.jsEquals(engine) && $0.matches(state) }) else {
      throw SyncSession.Failure.interrupted
    }
  }

  @MainActor
  func addHistoryVisits(_ engine: String, _ visits: [JSONValue], _ sameVisitMs: Double) async throws -> JSONValue? {
    try check(engine)
    let pages = try visits.map { visit in
      guard let url = visit["url"]?.string, let times = visit["visitTimes"]?.array else {
        throw SyncSession.Failure.interrupted
      }
      let dates = times.compactMap(\.number)
      guard dates.count == times.count, dates.allSatisfy(\.isFinite) else { throw SyncSession.Failure.interrupted }
      return HistoryVisitPage(url: url, title: visit["title"]?.string ?? "", visitTimes: dates)
    }
    let added = try await services.add(engine, pages, sameVisitMs)
    try check(engine)
    return .number(Double(added))
  }

  @MainActor
  func deleteHistoryUrls(_ engine: String, _ urls: [String]) async throws -> JSONValue? {
    try check(engine)
    try await services.delete(engine, urls)
    try check(engine)
    return .bool(true)
  }

  func submit(_ engine: String, _ command: HistoryCommand) -> Task<Void, any Error> {
    Task { @MainActor in
      switch command {
      case .add(let visits, let sameVisitMs):
        _ = try await addHistoryVisits(engine, visits, sameVisitMs)
      case .delete(let urls):
        _ = try await deleteHistoryUrls(engine, urls)
      }
    }
  }
}
