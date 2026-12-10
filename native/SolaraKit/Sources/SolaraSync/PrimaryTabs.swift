import SolaraModel
import SolaraStore

final class PrimaryTabsAdapter: SyncAdapter {
  let prefix: String
  private let device: String?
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
    checkpoint: @escaping () async throws -> Void, device: String? = nil, prefix: String = PrimaryTabRecords.prefix)
  {
    self.prefix = prefix
    self.device = device
    self.store = store
    self.profile = profile
    self.scope = scope
    self.dispatch = dispatch
    self.checkpoint = checkpoint
  }

  func extract(_ context: ExtractContext) async throws -> Extraction? {
    guard !store.state.settings.bool("shareTabsAcrossWindows") else { return nil }
    if store.state.primaryTabs[profile]?.scope != scope || store.state.primaryTabs[profile]?.syncStopped == true
      || (device != nil && store.state.primaryTabs[profile]?.objectDevice != device) {
      guard try update() != .bool(false) else { return nil }
    }
    if prefix == PrimaryTabRecords.prefix, !publishedTitles, let list = store.state.primaryTabs[profile] {
      var pulledPages = JSONObject()
      for id in list.bindings.keys {
        pulledPages[id] = context.remote(PrimaryTabRecords.key(id, "page"))?["u"]
      }
      _ = try dispatch(Command("publishPrimaryTitles", [.string(profile), .string(scope), .object(pulledPages)]))
      publishedTitles = true
    }
    if prefix == PrimaryTabRecords.prefix { try age(context) }
    guard let list = store.state.primaryTabs[profile], list.scope == scope else { return nil }
    var offered = JSONObject()
    var agreed = JSONObject()
    var remove = OrderedSet<String>()
    var reapply = OrderedSet<String>()
    for (key, value) in list.records where key.jsStartsWith(prefix) {
      if let object = WindowObjectRecords.recordIdentity(key), let presentation = list.objects[object],
        store.state.windows[presentation.window]?.profileId != profile,
        !key.jsEndsWith(":paused"), !key.jsEndsWith(":withdrawn") { continue }
      if let id = PrimaryTabRecords.identity(key) {
        let closed = PrimaryTabRecords.key(id, "closed")
        let withdrawn = PrimaryTabRecords.key(id, "withdrawn")
        if key == closed || key == withdrawn {
          for field in ["page", "title", "place"] { remove.insert(PrimaryTabRecords.key(id, field)) }
        } else {
          if let terminal = [withdrawn, closed].first(where: { context.remote($0) == .bool(true) }) {
            reapply.insert(terminal)
            continue
          }
          if let container = list.records[PrimaryTabRecords.key(id, "place")]?["c"]?.string,
            let object = WindowObjectRecords.identity(container), let presentation = list.objects[object],
            let window = store.state.windows[presentation.window], window.profileId != profile { continue }
        }
      }
      let remote = context.remote(key)
      if list.provisional.contains(key), let remote, !remote.isNull, !PrimaryTabRecords.same(remote, value) {
        reapply.insert(key)
      } else if list.authored.contains(key) {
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

  private func age(_ context: ExtractContext) throws {
    guard let list = store.state.primaryTabs[profile], list.scope == scope, list.objectDevice != nil else { return }
    var peers = JSONObject()
    var due = list.aging["caughtUp"] != .bool(context.caughtUp())
    for (peer, at) in context.peers() where peer != device {
      peers[peer] = .number(at)
      if at > (list.aging["p:\(peer)"]?.number ?? -Double.infinity) { due = true }
    }
    var remote = JSONObject()
    var live = 0
    for (key, value) in list.records where key.jsStartsWith(WindowObjectRecords.prefix) && key.jsEndsWith(":info") {
      guard let id = WindowObjectRecords.recordIdentity(key), !WindowObjectRecords.ended(list.records, id) else { continue }
      let ended = ["fold", "withdrawn", "closed"].contains { context.remote(WindowObjectRecords.key(id, $0)).map { !$0.isNull } == true }
      var row: JSONObject = ["ended": .bool(ended)]
      let newer = context.remote(key)
      if let newer, !newer.isNull { row["info"] = newer }
      remote[id] = .object(row)
      guard !ended else { continue }
      live += 1
      let at = (list.authored.contains(key) ? nil : newer?["at"]?.number) ?? value["at"]?.number
      let slot = list.aging[PrimaryTabState.agingSlot(id)]
      guard let seen = slot?["seen"]?.number, slot?["at"]?.number == at else {
        due = true
        continue
      }
      if let place = list.objects[id] {
        if context.now - seen >= WindowObjectRecords.refresh, store.state.windows[place.window] != nil { due = true }
      } else if list.objectExpired(id, now: context.now) {
        due = true
      }
    }
    if list.aging.keys.filter({ $0.jsStartsWith("o:") }).count != live { due = true }
    if due {
      _ = try dispatch(Command("ageWindowObjects", [.string(profile), .string(scope), .object(remote), .object(peers),
        .bool(context.caughtUp())]))
    }
  }

  private func settle(_ values: JSONObject) {
    guard !values.isEmpty else { return }
    _ = try? dispatch(Command("settlePrimaryTabEdits", [.string(profile), .string(scope), .object(values)]))
  }

  func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    guard !store.state.settings.bool("shareTabsAcrossWindows") else { return false }
    let current = shown(visible)
    let changes = JSONObject(changed.compactMap { key in current[key].map { (key, $0) } })
    var baseline = JSONObject(changed.compactMap { key in base(key).map { (key, $0) } })
    let places = store.state.primaryTabs[profile]?.records ?? [:]
    var withdrawing = OrderedSet<String>()
    var closing = OrderedSet<String>()
    for key in changes.keys where key.jsEndsWith(":closed") {
      guard let id = PrimaryTabRecords.identity(key) else { continue }
      let placeKey = PrimaryTabRecords.key(id, "place")
      guard baseline[placeKey] == nil, let published = base(placeKey) else { continue }
      baseline[placeKey] = published
      if let object = WindowObjectRecords.identity(published["c"]?.string), records.known(WindowObjectRecords.key(object, "closed")) {
        closing.insert(object)
      }
    }
    for key in changes.keys where key.jsEndsWith(":withdrawn") || key.jsEndsWith(":closed") {
      guard let id = PrimaryTabRecords.identity(key),
        let object = WindowObjectRecords.identity(places[PrimaryTabRecords.key(id, "place")]?["c"]?.string) else { continue }
      if key.jsEndsWith(":withdrawn"), records.known(WindowObjectRecords.key(object, "withdrawn")) { withdrawing.insert(object) }
      if key.jsEndsWith(":closed"), records.known(WindowObjectRecords.key(object, "closed")) { closing.insert(object) }
    }
    if changes.keys.contains(where: { $0.jsEndsWith(":closed") }) {
      for object in store.state.primaryTabs[profile]?.objects.keys.sorted(by: jsKeyPrecedes) ?? []
        where records.known(WindowObjectRecords.key(object, "closed")) {
        closing.insert(object)
      }
    }
    guard let accepted = try update(changes, baseline, withdrawnObjects: withdrawing.elements,
      closedObjects: closing.elements)?.array?.compactMap(\.string) else { return false }
    let acceptedKeys = OrderedSet(accepted)
    let refused = changed.filter { changes[$0] != nil && !acceptedKeys.contains($0) }
    if !refused.isEmpty { throw ApplyRefusal(refused) }
    return true
  }

  private func update(_ changes: JSONObject = [:], _ base: JSONObject = [:], withdrawnObjects: [String] = [],
    closedObjects: [String] = []) throws -> JSONValue?
  {
    try dispatch(Command("syncPrimaryTabs", [.string(profile), .string(scope), .object(changes), .object(base), JSONValue(device),
      JSONValue(withdrawnObjects), JSONValue(closedObjects)]))
  }
}
