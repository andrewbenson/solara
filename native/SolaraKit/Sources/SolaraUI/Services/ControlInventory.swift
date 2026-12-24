import Foundation
import SolaraModel
import SolaraStore

extension ControlPlan {
  func listing(_ allowed: Set<String>, blocked: Int, history: (String) -> [JSONObject]) throws -> JSONValue {
    let inventory = try state.controlInventory(allowed)
    var result: JSONObject = ["blockedProfiles": JSONValue(blocked)]
    func rows(_ key: String) -> [JSONValue] { inventory[key]?.array ?? [] }
    func collection(_ key: String, _ items: [JSONValue]) -> JSONValue {
      result[key] = .array(items)
      return .object(result)
    }
    if handler == .list_profiles { return collection("profiles", rows("profiles")) }
    if handler == .list_windows { return collection("windows", rows("windows")) }
    let tabs: [JSONValue] = rows("tabs").compactMap { item in
      guard var row = item.object, let id = row["id"]?.string, let tab = state.tabs[id] else { return nil }
      let asleep = tab.unloaded == true || state.live[id]?.discarded == true
      if let window = args["window"], window != row["windowId"] { return nil }
      if let group = args["group"], group != row["groupId"] { return nil }
      if args["awake"] == true && asleep || args["asleep"] == true && !asleep { return nil }
      row["discarded"] = .bool(asleep)
      row["asleep"] = .bool(asleep)
      row["active"] = .bool(state.activeTabId(tab.windowId) == id)
      row["muted"] = .bool(tab.muted)
      row["profile"] = JSONValue(state.profiles[tab.profileId]?.name)
      row["bytes"] = .null
      return .object(row)
    }
    if handler == .list_tabs { return collection("tabs", tabs) }
    if handler == .list_sidebar {
      for key in ["windows", "profiles", "groups", "folders", "parkedPins"] { result[key] = .array(rows(key)) }
      return collection("tabs", tabs)
    }
    if handler == .list_pins {
      return collection("pins", tabs.filter { $0["parked"] == false } + rows("parkedPins"))
    }
    let pins = tabs.filter { $0["pinned"] == true }
    let query = args["query"]?.string ?? ""
    let limit = args["limit"]?.int ?? 200
    let all = !["tabs", "pins", "history"].contains { args[$0] == true }
    var matches = [JSONValue]()
    func add(_ items: [JSONValue], source: String) {
      for item in items {
        if matches.count == limit { break }
        guard var row = item.object, query.isEmpty || ["title", "url", "domain"].contains(where: {
          row[$0]?.string?.localizedCaseInsensitiveContains(query) == true
        }) else { continue }
        if handler == .find { row["source"] = .string(source) }
        matches.append(.object(row))
      }
    }
    if handler == .find {
      if all || args["tabs"] == true { add(tabs, source: "tab") }
      if all || args["pins"] == true { add(pins, source: "pin") }
    }
    if matches.count < limit && (all || args["history"] == true) {
      let cutoff = Date().timeIntervalSince1970 * 1000 - (args["days"]?.number ?? (handler == .find ? 7 : 1)) * 86400000
      var entries = [JSONValue]()
      let closed = Set(state.profiles.keys.filter { !available.contains($0) }.map(state.engineProfile))
      for profile in state.profileOrder where allowed.contains(profile) && !closed.contains(state.engineProfile(profile)) {
        var domains = [String: Int]()
        for var row in history(state.engineProfile(profile)) where (row["lastVisit"]?.number ?? 0) >= cutoff {
          guard let url = row["url"]?.string, let parts = URLComponents(string: url),
            ["https", "http"].contains(parts.scheme?.lowercased() ?? ""), let host = parts.host, parts.user == nil, parts.password == nil else { continue }
          if args["domains"] == true {
            domains[host, default: 0] += row["visits"]?.int ?? 1
          } else {
            row["profileId"] = .string(profile)
            entries.append(.object(row))
          }
        }
        for (domain, count) in domains {
          entries.append(["profileId": .string(profile), "domain": .string(domain), "visits": JSONValue(count)])
        }
      }
      let sort = args["domains"] == true ? "visits" : "lastVisit"
      entries.sort { ($0[sort]?.number ?? 0) > ($1[sort]?.number ?? 0) }
      add(entries, source: "history")
    }
    return collection(handler == .find ? "matches" : "history", matches)
  }
}
