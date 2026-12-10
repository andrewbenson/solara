import Foundation

public enum WindowObjectRecords {
  public static let prefix = "wobj:"
  public static let expiry: Double = 2_592_000_000
  public static let refresh: Double = 86_400_000

  public static func key(_ id: String, _ field: String) -> String { "\(prefix)\(id):\(field)" }
  public static func container(_ id: String) -> String { "window-\(id)" }

  public static func identity(_ container: String?) -> String? {
    guard let container, container.hasPrefix("window-") else { return nil }
    let id = String(container.dropFirst("window-".count))
    return UUID(uuidString: id) == nil ? nil : id
  }

  public static func recordIdentity(_ key: String) -> String? {
    let parts = key.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0] == "wobj", UUID(uuidString: String(parts[1])) != nil else { return nil }
    return String(parts[1])
  }

  public static func valid(_ value: JSONValue, for key: String) -> Bool {
    let parts = key.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0] == "wobj", UUID(uuidString: String(parts[1])) != nil else { return false }
    switch parts[2] {
    case "info":
      guard let name = value["n"]?.string, name.count <= 256,
        let origin = value["d"]?.string, !origin.isEmpty, origin.count <= 128,
        let date = value["at"]?.number, date.isFinite, date >= 0 else { return false }
      return value["a"] == nil || value["a"] == .null || value["a"]?.string != nil
    case "name", "freeze", "fold":
      return value.string.map { !$0.isEmpty && $0.count <= 256 } == true
    case "paused": return value.bool != nil
    case "number":
      guard let name = value["n"]?.string, !name.isEmpty, name.count <= 256,
        let number = value["i"]?.number, let ordinal = Int(exactly: number) else { return false }
      return ordinal > 0
    case "withdrawn", "closed": return value == true
    default: return false
    }
  }

  public static func validRecord(_ value: JSONValue, for key: String) -> Bool {
    PrimaryTabRecords.valid(value, for: key) || valid(value, for: key)
  }

  public struct Offer: Identifiable, Sendable {
    public let id: String
    public let origin: String
    public var name: String
    public let lastUsed: Double
    public let active: String?
    public let tabs: [PrimaryTabRecords.Entry]

    public var json: JSONValue {
      ["id": .string(id), "origin": .string(origin), "name": .string(name), "lastUsed": .number(lastUsed),
       "active": JSONValue(active), "tabs": .array(tabs.map(\.offerJSON))]
    }
  }

  private static func naming(_ records: JSONObject, includeReservations: Bool = false) -> [(id: String, info: JSONValue, name: String)] {
    records.keys.sorted(by: jsKeyPrecedes).compactMap { key in
      guard key.hasPrefix(prefix), key.hasSuffix(":info"), let info = records[key], valid(info, for: key) else { return nil }
      let id = String(key.dropFirst(prefix.count).dropLast(":info".count))
      let current = records[Self.key(id, "name")]?.string ?? records[Self.key(id, "freeze")]?.string ?? info["n"]?.string ?? ""
      let name = current.isEmpty && includeReservations ? records[Self.key(id, "number")]?["n"]?.string ?? "" : current
      guard !name.isEmpty else { return nil }
      return (id, info, name)
    }
  }

  public static func numbers(_ records: JSONObject) -> [String: JSONValue] {
    let names = naming(records, includeReservations: true)
    var assigned: [String: JSONValue] = [:]
    var used: [String: Set<Int>] = [:]
    for row in names {
      let name = row.name.lowercased()
      guard let existing = records[key(row.id, "number")], existing["n"]?.string?.lowercased() == name,
        let number = existing["i"]?.number.flatMap(Int.init(exactly:)), number > 0,
        used[name, default: []].insert(number).inserted else { continue }
      assigned[row.id] = existing
    }
    for row in names where assigned[row.id] == nil {
      let name = row.name.lowercased()
      var number = 1
      while !used[name, default: []].insert(number).inserted { number += 1 }
      assigned[row.id] = ["n": .string(row.name), "i": .number(Double(number))]
    }
    return assigned
  }

  public static func ended(_ records: JSONObject, _ id: String) -> Bool {
    records[key(id, "fold")] != nil || records[key(id, "withdrawn")] == true || records[key(id, "closed")] == true
  }

  public static func offers(_ records: JSONObject, includePaused: Bool = false, expired: (String) -> Bool = { _ in false }) -> [Offer] {
    let entries = PrimaryTabRecords.containers(records)
    let assigned = numbers(records)
    return naming(records).compactMap { id, info, name -> Offer? in
      guard !ended(records, id), includePaused || records[key(id, "paused")] != true,
        let tabs = entries[container(id)], !tabs.isEmpty, let origin = info["d"]?.string,
        let date = info["at"]?.number, !expired(id) else { return nil }
      if let number = assigned[id]?["i"]?.number.flatMap(Int.init(exactly:)), number > 1 {
        return Offer(id: id, origin: origin, name: "\(name) (\(number))", lastUsed: date, active: info["a"]?.string, tabs: tabs)
      }
      return Offer(id: id, origin: origin, name: name, lastUsed: date, active: info["a"]?.string, tabs: tabs)
    }.sorted { $0.lastUsed == $1.lastUsed ? jsKeyPrecedes($0.id, $1.id) : $0.lastUsed > $1.lastUsed }
  }
}

extension PrimaryTabState {
  public static func agingSlot(_ object: String) -> String { "o:\(object)" }

  public func objectExpired(_ object: String, now: Double) -> Bool {
    guard aging["caughtUp"] == true, let seen = aging[Self.agingSlot(object)]?["seen"]?.number,
      now - seen > WindowObjectRecords.expiry else { return false }
    return aging.contains { key, value in
      key.hasPrefix("h:") && (value.number.map { $0 - seen > WindowObjectRecords.expiry } ?? false)
    }
  }
}

public struct WindowObjectPlacement: JSONConvertible {
  public var window: String
  public var group: String?
  public var localCopies: Set<String>

  public init(window: String, group: String? = nil, localCopies: Set<String> = []) {
    self.window = window
    self.group = group
    self.localCopies = localCopies
  }

  public init(json: JSONObject) throws {
    guard let window = json["window"]?.string, !window.isEmpty else { throw ModelDecodeError("window object placement") }
    self.init(window: window, group: json["group"]?.string, localCopies: Set(json["localCopies"]?.array?.compactMap(\.string) ?? []))
  }

  public var json: JSONObject { ["window": .string(window), "group": JSONValue(group), "localCopies": JSONValue(localCopies.sorted())] }
}

public struct ArchivedWindowObject: Equatable, Sendable {
  public var object: String
  public var identities: [String]
  public var localCopies: Set<String>

  public init(object: String, identities: [String], localCopies: Set<String>) {
    self.object = object
    self.identities = identities
    self.localCopies = localCopies
  }
}

extension ClosedGroup {
  public var syncedWindow: ArchivedWindowObject? {
    get {
      guard let value = extra["syncedWindow"], let object = value["object"]?.string, UUID(uuidString: object) != nil else { return nil }
      return ArchivedWindowObject(object: object, identities: value["identities"]?.array?.map { $0.string ?? "" } ?? [],
        localCopies: Set(value["localCopies"]?.array?.compactMap(\.string) ?? []))
    }
    set {
      extra["syncedWindow"] = newValue.map { value -> JSONValue in
        ["object": .string(value.object), "identities": JSONValue(value.identities), "localCopies": JSONValue(value.localCopies.sorted())]
      }
    }
  }
}

extension BrowserWindow {
  public var disablesWindowSync: Bool {
    get { extra["windowSyncDisabled"] == true }
    set { extra["windowSyncDisabled"] = newValue ? true : nil }
  }
}

extension BrowserState {
  public func windowOffers(_ profile: String, now: Double? = nil) -> [WindowObjectRecords.Offer] {
    guard !settings.bool("shareTabsAcrossWindows"), !Ids.isIncognitoProfile(profile),
      let list = primaryTabs[profile], list.objectDevice != nil else { return [] }
    return WindowObjectRecords.offers(list.records, expired: { id in now.map { list.objectExpired(id, now: $0) } ?? false })
  }

  public func isWindowSyncDisabled(_ window: String) -> Bool {
    windows[window]?.disablesWindowSync == true || primaryTabs.values.contains { $0.scratchWindows.contains(window) }
  }

  public func isWindowObjectHidden(_ window: String, profile: String) -> Bool {
    guard let shown = windows[window]?.profileId else { return false }
    return primaryTabs.contains { owner, list in
      owner != shown && list.objects.values.contains { $0.window == window && ($0.group == nil || owner == profile) }
    }
  }

  public func hasSeparateWindowObject(_ window: String, outside profile: String) -> Bool {
    primaryTabs.contains { owner, list in
      owner != profile && list.objects.values.contains { $0.window == window && $0.group == nil }
    }
  }

  public func windowObject(_ window: String) -> (id: String, profile: String)? {
    guard let row = windows[window], !row.incognito, !row.isSmall, !settings.bool("shareTabsAcrossWindows"),
      let list = primaryTabs[row.profileId], let id = list.objects.first(where: { $0.value.window == window && $0.value.group == nil })?.key else { return nil }
    return (id, row.profileId)
  }

  public func syncedWindowTitle(_ window: String) -> String? {
    guard let object = windowObject(window) else { return nil }
    return windowOffers(object.profile).first { $0.id == object.id }?.name
  }
}
