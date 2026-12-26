import CryptoKit
import Foundation
import SolaraModel
import SolaraOmnibox
import SolaraStore

enum ControlHandler: String, CaseIterable {
  case run_command, reopen_tabs, wake_tab, split_tabs, little_window
  case current_url, current_text, power, list_tabs, list_windows, list_profiles, list_sidebar, list_pins, search_history, find
  case read_tab, screenshot_tab, open_tab, navigate_tab, activate_tab, close_tab, reload_tab, duplicate_tab, mute_tab, sleep_tab
  case pin_tab, unpin_tab, close_duplicates, sleep_idle, new_window, close_window, move_tab, switch_profile, sidebar_edit, delete_group, delete_folder
  case list_bookmarks, add_bookmark, move_bookmark, rename_bookmark, remove_bookmark
  case list_downloads, open_download, reveal_download, pause_download, resume_download, cancel_download
  case list_elements, back_tab, forward_tab, select_option, check_box, uncheck_box, scroll_page
  case wait_tab, click, type_text, fill_form, console, network, evaluate, emulate, performance, page_memory, heap_snapshot, cpu_profile, audit_page, capture_page, capture_element, print_pdf, send_keys, send_mouse
  case scripts_test, scripts_install, scripts_uninstall, scripts_list
  case config_get, config_list, config_set, bug

  var pageTool: Bool {
    switch self {
    case .list_elements, .back_tab, .forward_tab, .select_option, .check_box, .uncheck_box, .scroll_page,
      .wait_tab, .click, .type_text, .fill_form, .console, .network, .evaluate, .emulate, .performance, .page_memory, .heap_snapshot, .cpu_profile, .audit_page, .capture_page, .capture_element, .print_pdf, .send_keys, .send_mouse: true
    default: false
    }
  }

  var localOnly: Bool { self == .open_download }

  var ownerOnly: Bool { [.config_get, .config_list, .config_set, .bug, .scripts_test, .scripts_install, .scripts_uninstall, .scripts_list].contains(self) }

  var minimum: AgentAccess {
    switch self {
    case .scripts_uninstall: .off
    case .scripts_list: .read
    case .scripts_test, .scripts_install, .evaluate, .emulate, .performance, .page_memory, .heap_snapshot, .cpu_profile, .audit_page, .capture_page, .capture_element, .print_pdf, .send_keys, .send_mouse: .developer
    case .list_elements, .wait_tab, .console, .network, .current_url, .current_text, .power, .list_tabs, .list_windows, .list_profiles, .list_sidebar, .list_pins, .search_history, .find,
      .read_tab, .screenshot_tab, .list_bookmarks, .list_downloads, .config_get, .config_list, .bug: .read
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
    case menu(String, String)
    case bug(String)
    case bookmarks
    case downloads
    case download(DownloadAction, Download)
    case preview
  }

  let handler: ControlHandler
  let args: JSONObject
  let state: BrowserState
  let available: Set<String>
  let owner: Bool
  var readable = Set<String>()
  var profiles = Set<String>()
  var receipt: JSONObject = ["success": true]
  var focus: String? = nil
  var opensWindowForTab = false
  var focusCreatedWindow = false
  var developerProfiles = Set<String>()
  var menuAccess: AgentAccess = .act
  var menuWindowIsKey: (String) -> Bool = { _ in true }
  var menuAddressing: WebAddressing = PlainWebAddressing()
  var focusBeforeMenu = false
  var configurationProfile: String? {
    guard owner || !ControlHandler.config_set.ownerOnly, let id = try? implicitProfile(), available.contains(id) else { return nil }
    return id
  }
  var menu: (String) -> [ControlMenuItem] = { _ in [] }

  func selector() throws -> String? {
    guard let value = args["profile"]?.string else { return nil }
    if available.contains(value) { return value }
    if state.profiles[value] != nil {
      throw readable.contains(value) ? ControlRefusal.denied : .not_found
    }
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

  func validateURL(_ raw: String) throws {
    guard let url = URLComponents(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
        url.host?.isEmpty == false, url.port.map({ (0...65535).contains($0) }) != false, url.user == nil, url.password == nil, !raw.contains("\\"),
        raw.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { throw ControlRefusal.invalid_arguments }
  }

  mutating func resolve() throws -> Work {
    guard owner || !handler.ownerOnly else { throw ControlRefusal.denied }
    let id = args[handler.pageTool ? "target_id" : "id"]?.string ?? ""
    let wantsFocus = args["focus"]?.bool == true
    let destination = args["window"]?.string
    if let raw = args["url"]?.string { try validateURL(raw) }
    switch handler {
    case .run_command: return try runMenu()
    case .reopen_tabs: return try reopen(nil)
    case .split_tabs: return try split()
    case .wake_tab:
      let t = try allowedTab(id)
      profiles = [t.profileId, try allowedWindow(t.windowId).profileId]
      if t.unloaded == true {
        return .commands([Command("wakeTab", [.string(id)])], id)
      }
      guard state.live[id]?.discarded == true else { throw ControlRefusal.invalid_arguments }
      return .reload(id)
    case .little_window:
      focusCreatedWindow = wantsFocus
      let profile = try selector() ?? allowedWindow(state.ui.focusedWindowId).profileId
      guard let url = args["url"] else { throw ControlRefusal.invalid_arguments }
      profiles = [profile]
      return .commands([Command("createWindow", [["small": true, "url": url, "profileId": .string(profile), "background": .bool(!wantsFocus)]])], nil)
    case .current_url, .current_text, .read_tab, .screenshot_tab, .list_elements, .back_tab, .forward_tab, .select_option, .check_box, .uncheck_box, .scroll_page,
      .wait_tab, .click, .type_text, .fill_form, .console, .network, .evaluate, .emulate, .performance, .page_memory, .heap_snapshot, .cpu_profile, .audit_page, .capture_page, .capture_element, .print_pdf, .send_keys, .send_mouse:
      if handler.pageTool && id.isEmpty { throw ControlRefusal.invalid_arguments }
      if !id.isEmpty {
        let target = try tab(id)
        guard available.contains(target.profileId) else {
          throw readable.contains(target.profileId) ? ControlRefusal.denied : .not_found
        }
      }
      let page = try ControlPage(state, tabID: id.isEmpty ? nil : id)
      profiles.insert(page.profile.id)
      return .page(page)
    case .power, .list_tabs, .list_windows, .list_profiles, .list_sidebar, .list_pins, .search_history, .find:
      guard args["memory"] != true || args["cpu"] != true else { throw ControlRefusal.invalid_arguments }
      guard args["awake"] != true || args["asleep"] != true else { throw ControlRefusal.invalid_arguments }
      profiles = try selector().map { [$0] } ?? available
      return .listing(profiles, blockedCount)
    case .scripts_install:
      profiles = Set(state.profileOrder.filter { !Ids.isIncognitoProfile($0) })
      guard !profiles.isEmpty, profiles.isSubset(of: available) else { throw ControlRefusal.denied }
      return .preview
    case .scripts_uninstall, .scripts_list:
      return .preview
    case .scripts_test:
      let target = try window(state.ui.focusedWindowId)
      guard let url = args["url"], available.contains(target.profileId) else { throw ControlRefusal.denied }
      profiles = [target.profileId]
      return .commands([Command("newTab", [.string(target.id), ["background": true, "url": url]])], nil)
    case .bug:
      let target = try window(state.ui.focusedWindowId)
      profiles = [target.profileId]
      return .bug(target.id)
    case .config_get, .config_list, .config_set:
      let profile = try implicitProfile()
      guard available.contains(profile) else { throw ControlRefusal.denied }
      profiles = [profile]
      return try config()
    case .list_bookmarks, .add_bookmark, .rename_bookmark, .move_bookmark, .remove_bookmark, .list_downloads:
      let selected = try selector()
      let targets: Set<String>
      if handler == .add_bookmark { targets = [try selected ?? implicitProfile()] }
      else { targets = selected.map { [$0] } ?? available }
      profiles = targets.filter { accessibleEngine(state.engineProfile($0)) }
      guard targets == profiles || (selected == nil && handler != .add_bookmark) else { throw ControlRefusal.not_found }
      return handler == .list_downloads ? .downloads : .bookmarks
    case .open_download, .reveal_download, .pause_download, .resume_download, .cancel_download:
      guard !id.isEmpty, !id.contains("/"), !id.contains("\\") else { throw ControlRefusal.invalid_arguments }
      let matches = state.downloads.filter { $0.id == id }
      guard matches.count == 1, let item = matches.first, !item.isPrivate, let engine = item.profile,
        accessibleEngine(engine) else { throw ControlRefusal.not_found }
      profiles = available.filter { state.engineProfile($0) == engine }
      let action: DownloadAction = switch handler {
      case .open_download: .open
      case .reveal_download: .reveal
      case .pause_download: .pause
      case .resume_download: .resume
      default: .cancel
      }
      guard item.allowsControl(action) else { throw ControlRefusal.denied }
      return .download(action, item)
    case .close_duplicates, .sleep_idle:
      return try bulk()
    case .sidebar_edit, .delete_group, .delete_folder, .move_tab, .pin_tab, .unpin_tab:
      var values = args
      values["dry_run"] = nil
      switch handler {
      case .delete_folder: values["operation"] = "folder.delete"
      case .delete_group:
        values["operation"] = "group.delete"
        values["preview"] = nil
      case .move_tab:
        values["operation"] = "tab.move"
        values["toWindow"] = values["window"]
        values["window"] = nil
      case .pin_tab: values["operation"] = "tab.pin"
      case .unpin_tab: values["operation"] = "tab.unpin"
      default: break
      }
      guard values["operation"] != "group.delete" || handler == .delete_group,
        values["operation"] != "folder.delete" || handler == .delete_folder else { throw ControlRefusal.invalid_arguments }
      let direct = handler == .pin_tab || handler == .unpin_tab
      values["dryRun"] = .bool(args["dry_run"]?.bool ?? (!owner && !direct))
      if handler == .delete_group, let group = state.groups[id] {
        receipt["tabCount"] = JSONValue(group.tabIds.count)
        receipt["name"] = .string(group.name)
        if try changedPreview(group.tabIds, context: [id, group.name]) { values["dryRun"] = true }
      }
      let request = JSONValue.object(values)
      profiles = try state.cliSidebarProfiles(request)
      return .sidebar(request)
    case .new_window:
      focusCreatedWindow = wantsFocus
      if args["private"] == true {
        guard args.keys.allSatisfy({ $0 == "private" || $0 == "focus" }) else { throw ControlRefusal.invalid_arguments }
        let profile = state.settings.defaultProfileId
        guard !Ids.isIncognitoProfile(profile), available.contains(profile), state.profiles[profile] != nil else {
          throw ControlRefusal.denied
        }
        profiles = [profile]
        return .commands([WorkspaceMenuCommand.privateWindow(profile: profile, background: !wantsFocus)], nil)
      }
      let profile: String
      if let selected = try selector() { profile = selected }
      else if let focused = state.ui.focusedWindowId { profile = try window(focused).profileId }
      else { profile = state.settings.defaultProfileId }
      profiles.insert(profile)
      return .commands([Command("createWindow", [["profileId": .string(profile), "background": .bool(!wantsFocus)]])], nil)
    case .open_tab, .switch_profile, .close_window:
      let profile = try selector()
      var target = handler == .close_window ? id : destination ?? state.ui.focusedWindowId
      if handler == .open_tab, destination == nil, let profile,
        state.windows[target ?? ""]?.profileId != profile || state.windows[target ?? ""]?.isSmall == true {
        target = state.windowOrder.first { state.windows[$0]?.profileId == profile && state.windows[$0]?.isSmall == false }
        if target == nil, let url = args["url"], args["search"] == nil, wantsFocus, args["background"] != true {
          profiles = [profile]
          opensWindowForTab = true
          return .commands([Command("createWindow", [["profileId": .string(profile), "url": url]])], nil)
        }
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
      var options: JSONObject = ["background": .bool(!wantsFocus)]
      options["url"] = args["url"]
      if let query = args["search"]?.string {
        guard args["url"] == nil, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ControlRefusal.invalid_arguments }
        var settings = state.settings
        let engine = state.engineProfile(w.profileId)
        let extensions = settings["extensionSearchEngines"]?.array ?? []
        settings["extensionSearchEngines"] = .array(extensions.filter { $0["profile"]?.string == engine })
        let url = searchUrl(defaultSearchEngine(settings), query)
        try validateURL(url)
        options["url"] = .string(url)
      }
      return .commands([Command("newTab", [.string(w.id), .object(options)])], nil)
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

  mutating func changedPreview(_ ids: [String], context: [String] = []) throws -> Bool {
    var identity = [[handler.rawValue] + context]
    var rows = [JSONValue]()
    for id in ids {
      let item = try tab(id)
      guard available.contains(item.profileId), available.contains(try window(item.windowId).profileId) else {
        throw ControlRefusal.not_found
      }
      let title = item.customTitle ?? item.title
      let profile = state.profiles[item.profileId]?.name ?? ""
      identity.append([id, String(item.createdAt), item.windowId, item.profileId, profile, title, item.url])
      rows.append(["id": .string(id), "windowId": .string(item.windowId), "profileId": .string(item.profileId),
        "profile": .string(profile), "title": .string(title), "url": .string(controlAddress(item.url, owner: owner))])
    }
    let token = SHA256.hash(data: try JSONEncoder().encode(identity)).map { String(format: "%02x", $0) }.joined()
    receipt["preview"] = .string(token)
    receipt["blockedProfiles"] = JSONValue(blockedCount)
    if handler != .delete_group { receipt["tabs"] = .array(rows) }
    return args["preview"].map { $0.string != token } ?? false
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
    let changed = try changedPreview(ids)
    let dry = changed || args["dry_run"] != false
    if !dry { receipt["tabs"] = nil }
    receipt["dryRun"] = .bool(dry)
    receipt["ids"] = JSONValue(ids)
    if dry || ids.isEmpty { return .preview }
    return handler == .sleep_idle ? .sleep(ids) : .commands(ids.map { Command("closeTab", [.string($0)]) }, nil)
  }
}
