import Foundation
import SolaraEngine
import SolaraModel
import SolaraStore

extension ControlPlan {
  func listing(_ allowed: Set<String>, blocked: Int, history: (String) -> [HistoryEntry]) throws -> JSONValue {
    let inventory: JSONValue = handler == .search_history ? [:] : try state.controlInventory(allowed, groupsOnly: handler == .list_sidebar && args["groups_only"] == true, owner: owner)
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
    if handler == .list_tabs || handler == .power { return collection("tabs", tabs) }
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
      var skip = args["offset"]?.int ?? 0
      let closed = Set(state.profiles.keys.filter { !available.contains($0) }.map(state.engineProfile))
      var seen = Set<String>()
      var sources = [(profile: String, rows: ArraySlice<HistoryEntry>)]()
      for profile in state.profileOrder where allowed.contains(profile) {
        let engine = state.engineProfile(profile)
        guard !closed.contains(engine), seen.insert(engine).inserted else { continue }
        sources.append((profile, history(engine)[...]))
      }
      func host(_ url: String) -> String? {
        guard let parts = URLComponents(string: url), ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
          parts.user == nil, parts.password == nil else { return nil }
        return parts.host
      }
      if args["domains"] == true {
        for source in sources {
          var domains = [String: Int]()
          for entry in source.rows.prefix(while: { $0.lastVisit >= cutoff }) {
            if let domain = host(entry.url), query.isEmpty || domain.localizedCaseInsensitiveContains(query) {
              domains[domain, default: 0] += entry.visits
            }
          }
          for domain in domains.keys.sorted() {
            entries.append(["profileId": .string(source.profile), "domain": .string(domain), "visits": JSONValue(domains[domain, default: 0])])
          }
        }
        entries.sort { ($0["visits"]?.int ?? 0) > ($1["visits"]?.int ?? 0) }
        entries = Array(entries.dropFirst(skip).prefix(limit))
      } else {
        while matches.count + entries.count < limit {
          guard let index = sources.indices.max(by: {
            (sources[$0].rows.first?.lastVisit ?? -.infinity) < (sources[$1].rows.first?.lastVisit ?? -.infinity)
          }), let entry = sources[index].rows.popFirst(), entry.lastVisit >= cutoff else { break }
          let title = String(entry.title.prefix(4096))
          guard query.isEmpty || title.localizedCaseInsensitiveContains(query) || entry.url.localizedCaseInsensitiveContains(query),
            host(entry.url) != nil else { continue }
          if skip > 0 { skip -= 1; continue }
          entries.append(["profileId": .string(sources[index].profile), "title": .string(title), "url": .string(entry.url),
            "visits": JSONValue(entry.visits), "lastVisit": .number(entry.lastVisit)])
        }
      }
      add(entries, source: "history")
    }
    return collection(handler == .find ? "matches" : "history", matches)
  }
}
