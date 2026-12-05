import SolaraModel
import SolaraPersistence
import SolaraStore

public enum PairingBindingPlan {
  public enum Failure: Error {
    case invalidProfile, conflictingDefault, conflictingShare, invalidCheckpoint
  }

  public static func digest(_ text: String) -> String {
    String(text.utf16.reduce(UInt32(0x811c9dc5)) { ($0 ^ UInt32($1)) &* 0x01000193 }, radix: 36)
  }

  public static func read(_ app: ScopeState, transport: any SyncTransport, clock: Clock, now: Double) async throws {
    var options = ScopeOptions()
    options.bookmarkWire = true
    let changed = try await pull(app, transport, "app", clock, now, options)
    app.unapplied = OrderedSet(app.unapplied + changed.elements).elements
  }

  public static func localValue(_ key: String, desired: JSONValue, links: JSONValue, store: Store) throws -> JSONValue {
    let state = store.state
    return try PairingProjection.value(key: key, desired: desired, settings: state.settings.ownValues,
                                       profiles: store.sessionDocument(of: state).profiles, links: links)
  }

  private static func validProfile(_ value: JSONValue) -> Bool {
    guard let name = value["n"]?.string, !name.isEmpty,
      let color = value["c"]?.string, ["plum", "blue", "purple", "pink", "red", "orange", "yellow", "green", "neutral"].contains(color),
      let icon = value["i"], icon.isNull || icon.string != nil,
      value["d"] == nil || value["d"] == true else { return false }
    return value["th"] == nil || value["th"] == .null || legacyThemeOf(value) != nil
  }

  public static func link(for key: String, in links: JSONObject) -> (String, JSONValue)? {
    links.first { _, link in
      guard let id = link["syncId"]?.string else { return false }
      return ["prof:\(id)", "pth:\(id)", "pth:\(id):angle", "share:\(id)"].contains { $0.jsEquals(key) }
    }.map { ($0.key, $0.value) }
  }

  public static func build(
    app: ScopeState, transaction: String, generation: Double, links existing: JSONObject, settingsEnabled: Bool, store: Store
  ) throws -> JSONObject? {
    let state = store.state
    func remote(_ key: String) -> JSONValue? {
      guard let record = app.records[BookmarkString.encode(key)], !record.v.isNull else { return nil }
      return NativeWireKeys.decodeValue(record.v)
    }
    let profiles = try app.records.compactMap { wireKey, record -> (String, JSONValue)? in
      guard wireKey.jsStartsWith("prof:"), !record.v.isNull else { return nil }
      guard let key = NativeWireKeys.decode(wireKey), let value = NativeWireKeys.decodeValue(record.v), validProfile(value)
      else { throw Failure.invalidProfile }
      return (key, value)
    }
    let defaults = profiles.filter { $0.1["d"] == true }
    guard defaults.count <= 1 else { throw Failure.conflictingDefault }
    let defaultID = Settings.defaultProfileID
    guard let defaultKey = defaults.first?.0, state.profiles[defaultID] != nil else { return nil }
    let defaultSyncID = defaultKey.jsSlice(5)

    var links = existing
    if let current = links[defaultID], current["syncId"] != .string(defaultSyncID) { throw Failure.conflictingDefault }
    links[defaultID] = links[defaultID] ?? newLink(defaultSyncID)
    var taken = Set<JSKey>(links.values.compactMap { $0["syncId"]?.string }.map(JSKey.init))
    for id in state.profileOrder where links[id] == nil && !Ids.isIncognitoProfile(id) {
      let matches = profiles.filter { key, value in
        !taken.contains(JSKey(key.jsSlice(5))) && value["n"]?.string?.jsEquals(state.profiles[id]?.name ?? "") == true
      }
      if matches.count == 1 {
        let syncID = matches[0].0.jsSlice(5)
        links[id] = newLink(syncID)
        taken.insert(JSKey(syncID))
      }
    }

    var desired: JSONObject = [:]
    for (id, link) in links {
      guard let syncID = link["syncId"]?.string else { throw Failure.invalidCheckpoint }
      let profileKey = "prof:\(syncID)"
      guard let profile = remote(profileKey) else { continue }
      let themeKey = "pth:\(syncID)"
      let angleKey = ProfileThemesAdapter.angleKey(syncID)
      let themeRecord = remote(themeKey)
      let angles = remote(angleKey)
      if angles != nil && themeRecord == nil { return nil }
      var target: JSONObject = ["n": profile["n"]!, "c": profile["c"]!, "i": profile["i"]!]
      if themeRecord == nil { target["theme"] = legacyThemeOf(profile) }
      desired[profileKey] = .object(target)
      if let themeRecord {
        guard let decoded = themeFromRecord(themeRecord, angles) else { return nil }
        let theme = decoded ?? .null
        desired[themeKey] = ["theme": theme]
        if angles != nil {
          desired[angleKey] = ["a": theme["angle"] ?? .null, "d": theme["dark"]?["angle"] ?? .null]
        }
      }
      let shareKey = "share:\(syncID)"
      if let share = remote(shareKey) {
        guard let owner = share["o"]?.string, let ownerID = links.first(where: { $0.value["syncId"] == .string(owner) })?.key,
          remote("prof:\(owner)") != nil else { return nil }
        let dataID = state.profiles[id]?.dataId ?? id
        let ownerDataID = state.profiles[ownerID]?.dataId ?? ownerID
        guard dataID.jsEquals(ownerDataID) else { throw Failure.conflictingShare }
        desired[shareKey] = ["owner": .string(ownerDataID)]
      }
    }

    for name in syncedSettings {
      let key = "set:\(name)"
      guard let value = remote(key) else { continue }
      let record = fromLegacy(value)
      guard let incoming = record["v"], let sample = Settings.defaults.values[name], compatible(incoming, sample) else { return nil }
      desired[key] = record
    }

    var evidence: JSONObject = [:]
    var operations: [JSONValue] = []
    for (key, target) in desired {
      guard let record = app.records[BookmarkString.encode(key)], let proof = evidenceFor(record, app: app) else { return nil }
      evidence[key] = proof
      let before = try localValue(key, desired: target, links: .object(links), store: store)
      let optedOut = key.jsStartsWith("set:") ? !settingsEnabled : link(for: key, in: links)?.1["enabled"] == false
      let id = "\(transaction):\(JSONValue.number(generation).text()):\(key):\(record.h):\(proof["digest"]!.string!)"
      operations.append(["operationId": .string(id), "transaction": .string(transaction), "generation": .number(generation),
                         "key": .string(key), "desired": target, "before": before, "localValue": optedOut ? before : target,
                         "disposition": optedOut ? "opt-out" : "applied"])
    }
    guard desired[defaultKey] != nil, operations.count <= 512 else { throw Failure.invalidCheckpoint }
    return ["defaultKey": .string(defaultKey), "links": .object(links), "evidence": .object(evidence),
            "operations": .array(operations), "outcomes": [:]]
  }

  public static func matches(_ plan: JSONObject, expected: JSONObject) -> Bool {
    guard plan["defaultKey"] == expected["defaultKey"], let operations = plan["operations"]?.array,
      let targets = expected["operations"]?.array, operations.count == targets.count,
      let evidence = plan["evidence"]?.object, let current = expected["evidence"]?.object,
      evidence.count == current.count else { return false }
    return operations.enumerated().allSatisfy { index, operation in
      guard let key = operation["key"]?.string, let target = targets.first(where: { $0["key"] == operation["key"] }),
        !operations[..<index].contains(where: { $0["key"] == operation["key"] }),
        evidence[key]?["record"] == current[key]?["record"], evidence[key]?["digest"] == current[key]?["digest"]
      else { return false }
      return operation["desired"] == target["desired"]
        && operation["generation"] == target["generation"] && operation["transaction"] == target["transaction"]
    }
  }

  private static func evidenceFor(_ record: SyncRecord, app: ScopeState) -> JSONValue? {
    guard !record.h.isEmpty, let value = NativeWireKeys.decodeValue(record.json) else { return nil }
    let files = app.files.compactMap { id, meta -> JSONValue? in
      let covers = meta.k == .log ? meta.d.jsEquals(record.o.device) && meta.s == record.o.seq
        : meta.k == .snapshot && (meta.vv?[record.o.device] ?? 0) >= record.o.seq
      guard covers, let name = NativeWireKeys.decode(id), let data = NativeWireKeys.decodeValue(meta.json) else { return nil }
      return ["id": .string(name), "meta": data]
    }
    guard !files.isEmpty else { return nil }
    return ["record": value, "digest": .string(digest(syncCanonical(value))), "files": .array(files)]
  }

  private static func compatible(_ incoming: JSONValue, _ sample: JSONValue) -> Bool {
    if sample.isNull { return incoming.array == nil }
    if sample.array != nil { return incoming.array != nil }
    if sample.object != nil { return incoming.object != nil || incoming.isNull }
    if sample.string != nil { return incoming.string != nil }
    if sample.number != nil { return incoming.number != nil }
    return incoming.bool != nil
  }

  private static func newLink(_ syncID: String) -> JSONValue {
    ["syncId": .string(syncID), "enabled": true, "themeAdopting": true]
  }
}
