import Foundation
import SolaraModel
import SolaraStore

enum ControlHandler: String, CaseIterable {
  case current_url, current_text, list_tabs, list_windows, list_profiles, list_sidebar, list_pins, search_history, find
  case read_tab, screenshot_tab, open_tab, navigate_tab, activate_tab, close_tab, reload_tab, duplicate_tab, mute_tab, sleep_tab
  case pin_tab, unpin_tab, close_duplicates, sleep_idle, new_window, close_window, move_tab, switch_profile, sidebar_edit, delete_group

  var minimum: AgentAccess {
    switch self {
    case .current_url, .current_text, .list_tabs, .list_windows, .list_profiles, .list_sidebar, .list_pins, .search_history, .find,
      .read_tab, .screenshot_tab: .read
    default: .act
    }
  }
}

struct ControlPlan {
  enum Work {
    case page(ControlPage)
    case listing(Set<String>, Int)
    case commands([Command], String?)
    case sidebar(JSONValue)
    case reload(String)
    case sleep([String])
    case preview
  }

  let handler: ControlHandler
  let args: JSONObject
  let state: BrowserState
  let available: Set<String>
  let owner: Bool
  var profiles = Set<String>()
  var receipt: JSONObject = ["success": true]
  var focus: String? = nil

  func selector() throws -> String? {
    guard let value = args["profile"]?.string else { return nil }
    if available.contains(value) { return value }
    let matches = available.filter { state.profiles[$0]?.name == value }
    guard matches.count == 1 else { throw ControlRefusal.not_found }
    return matches.first
  }

  func window(_ id: String?) throws -> BrowserWindow {
    guard let id, let window = state.windows[id], !window.incognito, !window.isSmall,
      !Ids.isIncognitoProfile(window.profileId) else { throw ControlRefusal.not_found }
    return window
  }

  func tab(_ id: String) throws -> Tab {
    guard let tab = state.tabs[id], !Ids.isIncognitoProfile(tab.profileId),
      try window(tab.windowId).tabIds.contains(id) else { throw ControlRefusal.not_found }
    return tab
  }

  mutating func resolve() throws -> Work {
    let id = args["id"]?.string ?? ""
    let wantsFocus = args["focus"]?.bool == true
    let destination = args["window"]?.string
    if let raw = args["url"]?.string {
      guard let url = URLComponents(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
        url.host?.isEmpty == false, url.port.map({ (0...65535).contains($0) }) != false, url.user == nil, url.password == nil, !raw.contains("\\"),
        raw.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { throw ControlRefusal.invalid_arguments }
    }
    switch handler {
    case .current_url, .current_text, .read_tab, .screenshot_tab:
      if !id.isEmpty {
        let target = try tab(id)
        guard available.contains(target.profileId) else { throw ControlRefusal.not_found }
      }
      let page = try ControlPage(state, tabID: id.isEmpty ? nil : id)
      profiles.insert(page.profile.id)
      return .page(page)
    case .list_tabs, .list_windows, .list_profiles, .list_sidebar, .list_pins, .search_history, .find:
      guard args["awake"] != true || args["asleep"] != true else { throw ControlRefusal.invalid_arguments }
      profiles = try selector().map { [$0] } ?? available
      let hidden = Set(state.profiles.keys).union(state.windows.values.filter(\.incognito).map(\.profileId)).subtracting(available)
      return .listing(profiles, hidden.count)
    case .close_duplicates, .sleep_idle:
      return try bulk()
    case .sidebar_edit, .delete_group, .move_tab, .pin_tab, .unpin_tab:
      var values = args
      values["dry_run"] = nil
      switch handler {
      case .delete_group: values["operation"] = "group.delete"
      case .move_tab:
        values["operation"] = "tab.move"
        values["toWindow"] = values["window"]
        values["window"] = nil
      case .pin_tab: values["operation"] = "tab.pin"
      case .unpin_tab: values["operation"] = "tab.unpin"
      default: break
      }
      guard values["operation"] != "group.delete" || handler == .delete_group else { throw ControlRefusal.invalid_arguments }
      let direct = handler == .pin_tab || handler == .unpin_tab
      values["dryRun"] = .bool(args["dry_run"]?.bool ?? (!owner && !direct))
      let request = JSONValue.object(values)
      profiles = try state.cliSidebarProfiles(request)
      return .sidebar(request)
    case .new_window:
      let profile: String
      if let selected = try selector() { profile = selected }
      else if let focused = state.ui.focusedWindowId { profile = try window(focused).profileId }
      else { profile = state.settings.defaultProfileId }
      profiles.insert(profile)
      return .commands([Command("createWindow", [["profileId": .string(profile), "background": .bool(!wantsFocus)]])], nil)
    case .open_tab, .switch_profile, .close_window:
      let profile = try selector()
      var target = handler == .close_window ? id : destination ?? state.ui.focusedWindowId
      if handler == .open_tab, destination == nil, let profile, state.windows[target ?? ""]?.profileId != profile {
        target = state.windowOrder.first { state.windows[$0]?.profileId == profile && state.windows[$0]?.isSmall == false }
      }
      let w = try window(target)
      profiles.insert(w.profileId)
      if let profile { profiles.insert(profile) }
      if wantsFocus { focus = w.id }
      if handler == .close_window {
        profiles.formUnion(w.tabIds.compactMap { state.tabs[$0]?.profileId })
        return .commands([Command("closeWindow", [.string(id)])], id)
      }
      if handler == .switch_profile {
        return .commands([Command("switchProfile", [.string(w.id), .string(profile!)])], w.id)
      }
      guard profile == nil || profile == w.profileId, args["background"] != .bool(wantsFocus) else { throw ControlRefusal.invalid_arguments }
      return .commands([Command("newTab", [.string(w.id), ["url": args["url"]!, "background": .bool(!wantsFocus)]])], nil)
    default:
      let target = try tab(id)
      profiles = [target.profileId, try window(target.windowId).profileId]
      let key = JSONValue.string(id)
      let command: Command
      switch handler {
      case .activate_tab:
        if wantsFocus { focus = target.windowId }
        command = Command("activate", [key])
      case .navigate_tab: command = Command("navigate", [key, args["url"]!])
      case .close_tab: command = Command("closeTab", [key])
      case .duplicate_tab: return .commands([Command("duplicateTab", [key, ["background": true]])], nil)
      case .mute_tab: command = Command("setMuted", [JSONValue([id]), .bool(args["unmute"] != true)])
      case .sleep_tab: return .sleep([id])
      case .reload_tab: return .reload(id)
      default: throw ControlRefusal.unsupported
      }
      return .commands([command], id)
    }
  }

  mutating func bulk() throws -> Work {
    let selected = try selector()
    let requested = args["window"]?.string
    if let requested {
      let w = try window(requested)
      guard available.contains(w.profileId) else { throw ControlRefusal.not_found }
      if let selected, selected != w.profileId { throw ControlRefusal.invalid_arguments }
    }
    let cutoff = Date().timeIntervalSince1970 * 1000 - (args["minutes"]?.number ?? 30) * 60000
    var ids = [String]()
    for wid in state.windowOrder where requested == nil || requested == wid {
      guard let w = try? window(wid), available.contains(w.profileId) else { continue }
      var seen = Set<[String]>()
      let active = Set(w.tabIds.filter { id in state.tabs[id].map { w.activeTabIds[$0.profileId] == id } ?? false })
      let tabs = w.tabIds.compactMap { state.tabs[$0] }.filter { available.contains($0.profileId) && (selected == nil || selected == $0.profileId) }
      for t in tabs where active.contains(t.id) || state.inPinnedContainer(t.id) { seen.insert([t.profileId, t.url]) }
      for t in tabs where !active.contains(t.id) && !state.inPinnedContainer(t.id) && !t.url.isEmpty {
        if handler == .sleep_idle {
          guard t.lastActiveAt < cutoff, t.unloaded != true, state.live[t.id]?.discarded == false else { continue }
        } else if seen.insert([t.profileId, t.url]).inserted { continue }
        profiles.formUnion([w.profileId, t.profileId])
        ids.append(t.id)
      }
    }
    let dry = args["dry_run"] != false
    receipt["dryRun"] = .bool(dry)
    receipt["ids"] = JSONValue(ids)
    if dry || ids.isEmpty { return .preview }
    return handler == .sleep_idle ? .sleep(ids) : .commands(ids.map { Command("closeTab", [.string($0)]) }, nil)
  }
}
