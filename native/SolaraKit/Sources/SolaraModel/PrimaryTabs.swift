import Foundation

public enum PrimaryTabRecords {
  public static let prefix = "wtab:"
  public static let container = "primary"

  public struct Entry: Equatable, Sendable {
    public let id: String
    public let url: String
    public let title: String
    public let customTitle: String?
    public let position: String
    public let groups: [JSONValue]
    public let fold: String?

    public var offerJSON: JSONValue {
      ["id": .string(id), "url": .string(url), "title": .string(customTitle ?? title), "groups": .array(groups)]
    }
  }

  public static func key(_ id: String, _ field: String) -> String { "\(prefix)\(id):\(field)" }

  public static func identity(_ key: String) -> String? {
    guard key.hasPrefix(prefix) else { return nil }
    let parts = key.dropFirst(prefix.count).split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, parts[0].utf8.count <= 64,
      ["page", "title", "place", "closed", "withdrawn"].contains(parts[1]) else { return nil }
    guard parts[0].utf8.allSatisfy({ $0 == 45 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
    return String(parts[0])
  }

  public static func eligibleURL(_ value: String) -> Bool {
    guard let url = URLComponents(string: value), let scheme = url.scheme?.lowercased(),
      scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty,
      url.user == nil, url.password == nil else { return false }
    return true
  }

  public static func same(_ a: JSONValue?, _ b: JSONValue?) -> Bool {
    guard let left = a?.object, let right = b?.object else { return a == b }
    return left.count == right.count && left.allSatisfy { right[$0.key] == $0.value }
  }

  public static func valid(_ value: JSONValue, for key: String) -> Bool {
    guard identity(key) != nil else { return false }
    if key.hasSuffix(":closed") || key.hasSuffix(":withdrawn") { return value == .bool(true) }
    if key.hasSuffix(":page") { return value["u"]?.string.map(eligibleURL) == true }
    if key.hasSuffix(":title") {
      return value["u"]?.string.map(eligibleURL) == true && value["t"]?.string != nil
    }
    guard let container = value["c"]?.string, !container.isEmpty,
      let pos = value["pos"]?.string, !pos.isEmpty, pos.utf8.count <= 1024 else { return false }
    return pos.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
  }

  public static func page(_ id: String, records: JSONObject) -> JSONValue? {
    guard var page = records[key(id, "page")]?.object else { return nil }
    if let title = records[key(id, "title")], title["u"] == page["u"], let text = title["t"]?.string {
      page["t"] = .string(text)
    }
    return .object(page)
  }

  public static func primary(_ records: [(String, JSONValue)]) -> [Entry] {
    containers(JSMap(records.filter { Self.valid($0.1, for: $0.0) }))[container] ?? []
  }

  public static func containers(_ records: JSONObject) -> [String: [Entry]] {
    let rows = records.compactMap { record -> (String, Entry)? in
      guard record.key.hasSuffix(":place"), let id = identity(record.key),
        records[key(id, "closed")] != true, records[key(id, "withdrawn")] != true,
        let container = record.value["c"]?.string, let position = record.value["pos"]?.string,
        let page = Self.page(id, records: records), let url = page["u"]?.string else { return nil }
      return (container, Entry(id: id, url: url, title: page["t"]?.string ?? "", customTitle: page["label"]?.string,
        position: position, groups: record.value["g"]?.array ?? [], fold: record.value["f"]?.string))
    }
    return Dictionary(grouping: rows, by: { $0.0 }).mapValues {
      $0.map(\.1).sorted {
        if $0.position != $1.position { return jsKeyPrecedes($0.position, $1.position) }
        return jsKeyPrecedes($0.id, $1.id)
      }
    }
  }
}

public struct PrimaryTabState: JSONConvertible {
  public private(set) var scope: String
  public var windowId: String?
  public var objectDevice: String?
  public var objects = JSMap<WindowObjectPlacement>()
  public var scratchWindows = Set<String>()
  public var withdrawnLocalTabs = Set<String>()
  public var syncStopped = false
  public var provisional = Set<String>()
  public var aging = JSONObject()
  public var movedOut = JSMap<String>()
  public var records = JSONObject()
  public var authored = Set<String>()
  public var deferredPages = Set<String>()
  public var unbound = Set<String>()
  public var bindings = JSMap<String>()
  public var local = Set<String>()
  public var parked = JSMap<TabSnapshot>()
  public var groups: [TabGroup] = []

  public init(scope: String) { self.scope = scope }

  public init(json value: JSONObject) throws {
    guard let scope = value["scope"]?.string, !scope.isEmpty else { throw ModelDecodeError("primary tabs scope") }
    self.scope = scope
    windowId = value["windowId"]?.string
    objectDevice = value["windowObjectDevice"]?.string
    objects = JSMap((value["windowObjects"]?.object ?? [:]).compactMap { entry in
      guard UUID(uuidString: entry.key) != nil, let placement = try? WindowObjectPlacement(value: entry.value) else { return nil }
      return (entry.key, placement)
    })
    scratchWindows = Set(value["scratchWindows"]?.array?.compactMap(\.string) ?? [])
    withdrawnLocalTabs = Set(value["withdrawnLocalTabs"]?.array?.compactMap(\.string) ?? [])
    syncStopped = value["syncStopped"] == true
    provisional = Set(value["provisional"]?.array?.compactMap(\.string) ?? [])
    aging = value["aging"]?.object ?? [:]
    movedOut = JSMap((value["movedOut"]?.object ?? [:]).compactMap { key, value in value.string.map { (key, $0) } })
    records = (value["records"]?.object ?? [:]).filter { WindowObjectRecords.validRecord($1, for: $0) }
    authored = Set(value["authored"]?.array?.compactMap(\.string) ?? [])
    deferredPages = Set(value["deferredPages"]?.array?.compactMap(\.string) ?? [])
    unbound = Set(value["unbound"]?.array?.compactMap(\.string) ?? [])
    bindings = JSMap((value["bindings"]?.object ?? [:]).compactMap { entry in entry.value.string.map { (entry.key, $0) } })
    local = Set(value["local"]?.array?.compactMap(\.string) ?? [])
    parked = JSMap((value["parked"]?.object ?? [:]).compactMap { entry in
      (try? TabSnapshot(value: entry.value)).map { (entry.key, $0) }
    })
    groups = (value["groups"]?.array ?? []).compactMap { try? TabGroup(value: $0) }
  }

  public mutating func relink(to scope: String) {
    self.scope = scope
    authored = Set(records.keys)
  }

  public mutating func recordEdit(_ key: String, _ value: JSONValue) {
    guard !PrimaryTabRecords.same(records[key], value) else { return }
    if key.hasSuffix(":place"), let identity = PrimaryTabRecords.identity(key) {
      let from = WindowObjectRecords.identity(records[key]?["c"]?.string)
      let to = WindowObjectRecords.identity(value["c"]?.string)
      if let from, from != to { movedOut[identity] = from } else if let to, movedOut[identity] == to { movedOut[identity] = nil }
    }
    records[key] = value
    authored.insert(key)
    provisional.remove(key)
  }

  public var json: JSONObject {
    var out: JSONObject = [
      "scope": .string(scope), "windowId": JSONValue(windowId), "records": .object(records), "authored": JSONValue(authored.sorted()),
      "unbound": JSONValue(unbound.sorted()), "deferredPages": JSONValue(deferredPages.sorted()), "bindings": .object(bindings.mapValues(JSONValue.string)), "local": JSONValue(local.sorted()),
      "windowObjectDevice": JSONValue(objectDevice), "windowObjects": .object(objects.mapValues(\.jsonValue)),
      "scratchWindows": JSONValue(scratchWindows.sorted()), "withdrawnLocalTabs": JSONValue(withdrawnLocalTabs.sorted()),
      "parked": .object(parked.mapValues(\.jsonValue)), "groups": .array(groups.map(\.jsonValue)),
    ]
    if syncStopped { out["syncStopped"] = true }
    if !provisional.isEmpty { out["provisional"] = JSONValue(provisional.sorted()) }
    if !aging.isEmpty { out["aging"] = .object(aging) }
    if !movedOut.isEmpty { out["movedOut"] = .object(movedOut.mapValues(JSONValue.string)) }
    return out
  }
}

extension BrowserState {
  public func primaryTabIDs() -> Set<String> {
    Set(primaryTabs.values.flatMap { list in
      list.bindings.compactMap { id, tab in
        list.records[PrimaryTabRecords.key(id, "place")]?["c"] == .string(PrimaryTabRecords.container) ? tab : nil
      }
    })
  }

  public func sharedPlacementTabIDs() -> Set<String> {
    Set(primaryTabs.values.filter { !$0.syncStopped }.flatMap { list in
      list.bindings.compactMap { id, tab in
        let container = list.records[PrimaryTabRecords.key(id, "place")]?["c"]?.string
        return container == PrimaryTabRecords.container || WindowObjectRecords.identity(container) != nil ? tab : nil
      }
    })
  }

  public func primaryWindow(_ profileId: String) -> String? {
    guard !settings.bool("shareTabsAcrossWindows"),
      let id = primaryTabs[profileId]?.windowId, let window = windows[id], !window.incognito, !window.isSmall else { return nil }
    return id
  }

  public func isPrimaryWindow(_ windowId: String) -> Bool {
    guard let window = windows[windowId] else { return false }
    return primaryWindow(window.profileId) == windowId
  }

  public func primaryWindowSyncTooltip(_ windowId: String, syncedProfiles: Set<String>, otherDeviceNames: [String]) -> String? {
    guard let window = windows[windowId], syncedProfiles.contains(window.profileId),
      isPrimaryWindow(windowId), windows.values.contains(where: {
        $0.id != windowId && $0.profileId == window.profileId && !$0.incognito && !$0.isSmall
      }) else { return nil }

    return "These tabs sync with \(Self.syncDestination(otherDeviceNames))"
  }

  public func linkedWindowSyncTooltip(_ windowId: String, otherDeviceNames: [String]) -> String? {
    guard let name = syncedWindowTitle(windowId) else { return nil }
    return "Synced as \u{201C}\(name)\u{201D} with \(Self.syncDestination(otherDeviceNames))"
  }

  public static func syncDestination(_ names: [String]) -> String {
    switch names.count {
    case 0: "your other Macs"
    case 1: names[0]
    case 2: "\(names[0]) and \(names[1])"
    default: "\(names[0]) and \(names.count - 1) others"
    }
  }

  public func isUnboundPrimaryTab(_ id: String) -> Bool {
    guard let tab = tabs[id], primaryWindow(tab.profileId) == tab.windowId else { return false }
    return primaryTabs[tab.profileId]?.unbound.contains(id) == true && !tab.pinned
  }

  public func receivedPrimaryTabIDs(_ profileId: String) -> Set<String> {
    guard !settings.bool("shareTabsAcrossWindows"), let list = primaryTabs[profileId] else { return [] }
    return Set(list.bindings.compactMap { id, tabId in
      guard let tab = tabs[tabId], !list.local.contains(id) else { return nil }
      let container = list.records[PrimaryTabRecords.key(id, "place")]?["c"]?.string
      if container == PrimaryTabRecords.container { return list.windowId == tab.windowId ? tabId : nil }
      if let object = WindowObjectRecords.identity(container), list.objects[object]?.window == tab.windowId { return tabId }
      return nil
    })
  }
}
