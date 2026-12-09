import SolaraModel
import SolaraStore

final class PrimaryTabsAdapter: SyncAdapter {
  let prefix = PrimaryTabRecords.prefix
  let adoptRemoteOnJoin = true
  let publishAfterPull = true
  let publishOnlyAfterPull = true
  let ownsItsChanges = true
  private let store: Store
  private let profile: String
  private let scope: String
  private let dispatch: (Command) throws -> JSONValue?
  private let checkpoint: () async throws -> Void
  private var publishedTitles = false

  init(store: Store, profile: String, scope: String, dispatch: @escaping (Command) throws -> JSONValue?,
    checkpoint: @escaping () async throws -> Void)
  {
    self.store = store
    self.profile = profile
    self.scope = scope
    self.dispatch = dispatch
    self.checkpoint = checkpoint
  }

  func extract(_ context: ExtractContext) async throws -> Extraction? {
    guard !store.state.settings.bool("shareTabsAcrossWindows") else { return nil }
    if store.state.primaryTabs[profile]?.scope != scope {
      guard try update() != .bool(false) else { return nil }
    }
    if !publishedTitles, let list = store.state.primaryTabs[profile] {
      var pulledPages = JSONObject()
      for id in list.bindings.keys {
        pulledPages[id] = context.remote(PrimaryTabRecords.key(id, "page"))?["u"]
      }
      _ = try dispatch(Command("publishPrimaryTitles", [.string(profile), .string(scope), .object(pulledPages)]))
      publishedTitles = true
    }
    guard let list = store.state.primaryTabs[profile], list.scope == scope else { return nil }
    var offered = JSONObject()
    var agreed = JSONObject()
    var remove = OrderedSet<String>()
    var reapply = OrderedSet<String>()
    for (key, value) in list.records {
      guard let id = PrimaryTabRecords.identity(key) else { continue }
      let closed = PrimaryTabRecords.key(id, "closed")
      let remote = context.remote(key)
      if key != closed, context.remote(closed) == .bool(true) {
        reapply.insert(closed)
        continue
      }
      if key == closed {
        for field in ["page", "title", "place"] { remove.insert(PrimaryTabRecords.key(id, field)) }
      }
      if list.authored.contains(key) {
        if PrimaryTabRecords.same(context.base(key), value) { agreed[key] = value }
        else { offered[key] = value }
      } else if let remote, !remote.isNull, !PrimaryTabRecords.same(remote, value) {
        reapply.insert(key)
      }
    }
    if !offered.isEmpty || remove.elements.contains(where: { context.remote($0)?.isNull == false }) {
      try await checkpoint()
    }
    var extraction = Extraction(values: offered.map { ($0.key, $0.value) }, ignore: { _ in true })
    extraction.remove = remove.elements
    extraction.reapply = reapply.elements
    if !offered.isEmpty {
      extraction.published = { keys, _ in self.settle(JSONObject(keys.compactMap { key in offered[key].map { (key, $0) } })) }
    }
    if !agreed.isEmpty {
      extraction.committed = { self.settle(agreed) }
    }
    return extraction
  }

  private func settle(_ values: JSONObject) {
    guard !values.isEmpty else { return }
    _ = try? dispatch(Command("settlePrimaryTabEdits", [.string(profile), .string(scope), .object(values)]))
  }

  func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    guard !store.state.settings.bool("shareTabsAcrossWindows") else { return false }
    let current = shown(visible)
    let changes = JSONObject(changed.compactMap { key in current[key].map { (key, $0) } })
    let baseline = JSONObject(changed.compactMap { key in base(key).map { (key, $0) } })
    guard let accepted = try update(changes, baseline)?.array?.compactMap(\.string) else { return false }
    let acceptedKeys = OrderedSet(accepted)
    let refused = changed.filter { changes[$0] != nil && !acceptedKeys.contains($0) }
    if !refused.isEmpty { throw ApplyRefusal(refused) }
    return true
  }

  private func update(_ changes: JSONObject = [:], _ base: JSONObject = [:]) throws -> JSONValue? {
    try dispatch(Command("syncPrimaryTabs", [.string(profile), .string(scope), .object(changes), .object(base)]))
  }
}
