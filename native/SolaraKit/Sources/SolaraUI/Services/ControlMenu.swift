import Foundation
import SolaraModel
import SolaraStore

enum ControlMenuPolicy: Equatable {
  enum Requirement: Equatable {
    case normal, settings, layout, mute, profile(Int), query, split, allProfiles, collection, reopen, commandBar
  }

  case allow(AgentAccess, Requirement = .normal, choices: [String] = [])
  case exclude(String)

  static func rule(_ name: String) -> Self? {
    let parts = name.components(separatedBy: ":")
    guard let rule = rules[parts[0]] else { return nil }
    if parts.count == 1 { return rule }
    guard case .allow(_, let requirement, let choices) = rule, parts.count == 2,
      !parts[1].isEmpty, requirement == .profile(0) || choices.contains(parts[1]) else { return nil }
    return rule
  }

  static let rules: [String: Self] = {
    var result = [String: Self]()
    func classify(_ names: String, _ rule: Self) {
      for name in names.split(separator: " ") {
        precondition(result.updateValue(rule, forKey: String(name)) == nil)
      }
    }
    classify("newTab newWindow duplicateTab nextTab previousTab selectLastTab moveTabUp moveTabDown", .allow(.act))
    classify("back forward reload forceReload stop zoomIn zoomOut zoomReset viewSource copyUrl copyUrlAsMarkdown copyTabId", .allow(.act))
    classify("togglePinnedRow returnToPinnedUrl focusNextPane focusPreviousPane", .allow(.act))
    classify("togglePin", .allow(.act, choices: ["", "tile"]))
    classify("selectTab", .allow(.act, choices: (1...8).map(String.init)))
    classify("reopenClosedTab", .allow(.act, .reopen))
    classify("toggleSidebar keyboardShortcuts", .allow(.act))
    classify("focusCommandBar", .allow(.act, .commandBar))
    classify("downloads showHistory manageBookmarks", .allow(.act, .collection))
    classify("openSplitPane", .allow(.act, .split))
    classify("findNext findPrevious", .allow(.act, .query))
    classify("taskManager", .allow(.act, .allProfiles))
    classify("devTools toggleDevTools inspectElements javaScriptConsole", .allow(.developer))
    classify("toggleAddressBar toggleBookmarksBar toggleFullUrl", .allow(.act, .settings))
    classify("toggleMute", .allow(.act, .mute))
    classify("toggleSidebarIconsOnly toggleTabLayout", .allow(.act, .layout))
    classify("setAppearance", .allow(.act, .settings, choices: ["auto", "light", "dark"]))
    classify("setSidebarPosition", .allow(.act, .layout, choices: ["left", "right"]))
    classify("setBookmarksBar", .allow(.act, .settings, choices: ["always", "newTab", "never"]))
    classify("nextProfile", .allow(.act, .profile(1)))
    classify("previousProfile", .allow(.act, .profile(-1)))
    classify("switchProfile", .allow(.act, .profile(0)))
    classify("quit restart restartToUpdate updates", .exclude("Quits, restarts or updates the app"))
    classify("openSettings toggleDeveloperMode toggleJavaScriptFromAppleEvents toggleOpenLinksInLittleSolara", .exclude("Access or settings"))
    classify("togglePageEngine caretBrowsing", .exclude("Changes preferences or layout settings"))
    classify("clearBrowsingData cleanUpTabs", .exclude("Clears data or removes tabs in bulk"))
    classify("autofill", .exclude("Personal details, passwords or payment cards"))
    classify("dontSyncWindow resumeWindowSync renameSyncedWindow foldSyncedWindow makePrimaryWindow", .exclude("Sync or primary window settings"))
    classify("closeTab closeTabGroup closeAllTabs", .exclude("May require confirmation for unsaved work"))
    classify("openFile print printWithSystemDialog savePage share emailPageLocation cast importBrowserData", .exclude("Dialog or external application"))
    classify("renameTab changeTabIcon newProfile newGroupWithTabs bookmarkAllTabs bookmarkPage addBookmarkToFolder", .exclude("Needs a name, location or confirmation"))
    classify("findInPage findAndReplace newLittleSolara newTabInGroup searchTabs tabSwitcher openProfileMenu", .exclude("Needs a query, selection or destination"))
    classify("useSelectionForFind jumpToSelection", .exclude("Uses the person's find session or selection"))
    classify("newIncognitoWindow", .exclude("Private window"))
    classify("mergeAllWindows reopenClosedWindow restoreClosed moveTabToProfile moveTabToWindow", .exclude("May target a different or hidden window or profile"))
    classify("openBookmark addFolderToSidebar restoreArcFolders copyDiagnostics", .exclude("Global inventory or dynamic data outside the window"))
    classify("addExtension openExtension manageExtensions pinExtensions", .exclude("Extension settings or interactive extension UI"))
    classify("recordPerformanceIssue reportBug sendFeedback releaseNotes showOnboarding toolTour videoTour", .exclude("Interactive app or feedback window"))
    return result
  }()
}

struct ControlMenuError: Error {
  let code: ControlRefusal
  let names: [String]
  var reason: String? = nil

  static func excluded(_ command: String, _ reason: String) -> Self {
    Self(code: .unsupported, names: [], reason: "\(command) is excluded. \(reason)")
  }
}

struct ControlMenuItem {
  let name: String
  let title: String
  let shortcut: String
  var available: Bool
  var level: AgentAccess = .act
  var requirement: ControlMenuPolicy.Requirement = .normal
  var affected = Set<String>()
  var destination: String?
  var refusal: ControlMenuError?

  mutating func deny(_ reason: String) {
    available = false
    refusal = ControlMenuError(code: .denied, names: [], reason: "\(safeName) requires \(reason)")
  }

  var safeName: String { name.hasPrefix("switchProfile:") ? "switchProfile" : name }

  var json: JSONValue {
    ["name": .string(name), "title": .string(title), "shortcut": .string(shortcut), "available": .bool(available)]
  }

  static func match(_ input: String, in rows: [Self]) throws -> Self {
    let exact = rows.filter { $0.name == input || $0.title == input }
    if exact.count == 1 { return exact[0] }
    if !exact.isEmpty { throw ControlMenuError(code: .ambiguous, names: exact.map(\.safeName)) }
    let query = Array(input.lowercased())
    func distance(_ text: String) -> Int {
      var costs = Array(0...query.count)
      for char in text.lowercased() {
        var previous = costs[0]
        costs[0] += 1
        for i in query.indices {
          let old = costs[i + 1]
          costs[i + 1] = min(old + 1, costs[i] + 1, previous + (char == query[i] ? 0 : 1))
          previous = old
        }
      }
      return costs[query.count]
    }
    let ranked = rows.filter { $0.name == $0.safeName }.map { (min(distance($0.name), distance($0.title)), $0.name) }.sorted { $0 < $1 }
    throw ControlMenuError(code: .no_match, names: ranked.prefix(5).map { $0.1 })
  }
}

extension ControlPlan {
  func allowedWindow(_ id: String?) throws -> BrowserWindow {
    let w = try window(id)
    guard !CommandRoute.utilityWindowIds.contains(w.id), available.contains(w.profileId) else { throw ControlRefusal.not_found }
    return w
  }

  func allowedTab(_ id: String) throws -> Tab {
    let t = try tab(id)
    guard available.contains(t.profileId) else { throw ControlRefusal.not_found }
    _ = try allowedWindow(t.windowId)
    return t
  }

  func restorable(_ target: BrowserWindow?) -> [(ClosedTab, BrowserWindow)] {
    state.closedTabs.reversed().compactMap { entry in
      let profile = entry.tab.profileId
      guard !Ids.isIncognitoProfile(profile), available.contains(profile), state.profiles[profile] != nil,
        entry.small != true, entry.pinnedTile != true else { return nil }
      let original = state.windows[entry.windowId]
      let destination = original ?? target ?? state.ui.focusedWindowId.flatMap { state.windows[$0] }
      guard let w = destination, !w.incognito, !w.isSmall, available.contains(w.profileId),
        target == nil || (target?.id == w.id && target?.profileId == profile) else { return nil }
      return (entry, w)
    }
  }

  mutating func reopen(_ target: BrowserWindow?) throws -> Work {
    let count = args["count"]?.int ?? 1
    guard (1...100).contains(count) else { throw ControlRefusal.invalid_arguments }
    let entries = restorable(target).prefix(count)
    guard let last = entries.last else { throw ControlRefusal.not_found }
    if args["focus"] == true { focus = last.1.id }
    receipt["count"] = .number(Double(entries.count))
    let commands = entries.map { entry, w in
      profiles.formUnion([entry.tab.profileId, w.profileId])
      return Command("restoreClosed", [.string(entry.id), .string(w.id)])
    }
    return .commands(commands, nil)
  }

  mutating func split() throws -> Work {
    let ids = args["tabs"]?.array?.compactMap(\.string) ?? []
    let separate = args["separate"] == true
    guard Set(ids).count == ids.count, separate ? ids.count == 1 : (2...Splits.maxPanes).contains(ids.count) else {
      throw ControlRefusal.invalid_arguments
    }
    let tabs = try ids.map(allowedTab)
    for tab in tabs {
      if let split = Splits.splitOf(state, tab.id) {
        for member in split.tabIds {
          let pane = try allowedTab(member)
          guard pane.windowId == tab.windowId, pane.profileId == tab.profileId else { throw ControlRefusal.not_found }
        }
      }
    }
    let first = tabs[0]
    let w = try allowedWindow(first.windowId)
    guard tabs.allSatisfy({ $0.windowId == w.id && $0.profileId == first.profileId }) else { throw ControlRefusal.invalid_arguments }
    profiles = [w.profileId, first.profileId]
    if args["focus"] == true { focus = w.id }
    if separate {
      guard let split = Splits.splitOf(state, first.id) else { throw ControlRefusal.not_found }
      return .commands([Command("separateSplit", [.string(split.id)])], split.id)
    }
    return .commands([Command("createSplit", [JSONValue(ids)])], nil)
  }

  func menuItem(_ row: ControlMenuItem, in w: BrowserWindow) -> ControlMenuItem? {
    let parts = row.name.components(separatedBy: ":")
    guard case .allow(let level, let requirement, let choices) = ControlMenuPolicy.rule(row.name) else { return nil }
    if parts.count == 1 && !choices.isEmpty && !choices.contains("") { return nil }
    var item = row
    item.level = level
    item.requirement = requirement
    if level == .developer && !profiles.isSubset(of: developerProfiles) { item.deny("Developer access") }
    switch requirement {
    case .normal: break
    case .commandBar:
      item.available = item.available && (menuWindowIsKey(w.id) || args["focus"] == true)
    case .settings, .layout, .mute:
      guard let profile = configurationProfile else {
        item.deny("permission to change settings with config set")
        return item
      }
      item.affected.insert(profile)
      if requirement == .mute {
        let route = CommandRoute.resolve(row.name, windowId: w.id, state: state, closing: [])
        guard let id = route.tabId, let tab = state.tabs[id] else {
          item.available = false
          return item
        }
        for target in state.siteMuteTargets(tab, env: menuAddressing) {
          guard let window = state.windows[target.windowId], !window.incognito, available.contains(window.profileId) else {
            item.available = false
            return item
          }
          item.affected.insert(window.profileId)
        }
      }
      if requirement == .layout {
        for window in state.windows.values where !window.isSmall {
          guard !window.incognito, available.contains(window.profileId) else {
            item.available = false
            return item
          }
          item.affected.insert(window.profileId)
        }
      }
    case .collection:
      let engine = state.engineProfile(w.profileId)
      item.affected = Set(state.profiles.keys.filter { state.engineProfile($0) == engine })
      item.available = item.available && item.affected.isSubset(of: available)
    case .reopen:
      item.available = !restorable(w).isEmpty
    case .query:
      let tab = CommandRoute.resolve(row.name, windowId: w.id, state: state, closing: []).tabId
      if tab.flatMap({ state.find[$0]?.json["query"]?.string })?.isEmpty != false {
        item.available = false
        item.refusal = .excluded(row.name, "Needs an existing find query")
      }
    case .split:
      let active = state.activeTabId(w.id)
      item.available = item.available && active != nil && (Splits.splitOf(state, active)?.tabIds.count ?? 0) < Splits.maxPanes
    case .allProfiles:
      item.affected = Set(state.profiles.keys)
      item.available = item.available && state.windows.values.allSatisfy { !$0.incognito && available.contains($0.profileId) }
        && item.affected.allSatisfy { !Ids.isIncognitoProfile($0) && available.contains($0) }
    case .profile(let step):
      let order = state.profileOrder
      let destination: String
      if step == 0 {
        guard parts.count == 2 else { return nil }
        destination = parts[1]
      } else if let index = order.firstIndex(of: w.profileId), order.count > 1 {
        destination = order[(index + step + order.count) % order.count]
      } else {
        destination = w.profileId
      }
      if !available.contains(destination) || Ids.isIncognitoProfile(destination) || state.profiles[destination] == nil {
        if step == 0 { return nil }
        item.available = false
      }
      item.destination = destination
      item.affected.insert(destination)
      item.available = item.available && destination != w.profileId
    }
    return item
  }

  mutating func runMenu() throws -> Work {
    let input = args["name"]?.string
    let base = input?.components(separatedBy: ":").first
    if let base, case .exclude(let reason) = ControlMenuPolicy.rules[base] {
      throw ControlMenuError.excluded(base, reason)
    }
    let w = try allowedWindow(args["window"]?.string ?? state.ui.focusedWindowId)
    profiles.insert(w.profileId)
    for id in [state.activeTabId(w.id), state.peeks[w.id]?.tabId].compactMap({ $0 }) {
      let t = try allowedTab(id)
      guard t.windowId == w.id, t.profileId == w.profileId else { throw ControlRefusal.not_found }
      if let holder = state.sharedPageHolder(id) {
        profiles.insert(try allowedWindow(holder.windowId).profileId)
        profiles.insert(try allowedTab(holder.id).profileId)
      }
    }
    let catalog = menu(w.id)
    let rows = catalog.compactMap { menuItem($0, in: w) }
    if args["list"] == true {
      guard args["name"] == nil, args["focus"] != true else { throw ControlRefusal.invalid_arguments }
      receipt["commands"] = .array(rows.map(\.json))
      return .preview
    }
    guard let name = args["name"]?.string else { throw ControlRefusal.invalid_arguments }
    if let base, name == base, case .allow(_, let requirement, let choices) = ControlMenuPolicy.rules[base],
      requirement == .profile(0) || (!choices.isEmpty && !rows.contains(where: { $0.name == name })) {
      throw ControlMenuError.excluded(base, "Needs a destination or value from --list")
    }
    if name.hasPrefix("switchProfile:"), !rows.contains(where: { $0.name == name }) { throw ControlRefusal.not_found }
    if !rows.contains(where: { $0.name == name || $0.title == name }),
      let excluded = catalog.first(where: { $0.title == name }), case .exclude(let reason) = ControlMenuPolicy.rules[excluded.name] {
      throw ControlMenuError.excluded(excluded.name, reason)
    }
    if let base, ControlMenuPolicy.rule(name) != nil, !rows.contains(where: { $0.name == name }) {
      throw ControlMenuError.excluded(base, "No corresponding action in the current menu")
    }
    let item = try ControlMenuItem.match(name, in: rows)
    if let refusal = item.refusal { throw refusal }
    guard item.available else { throw ControlRefusal.not_found }
    menuAccess = item.level
    profiles.formUnion(item.affected)
    receipt["name"] = .string(item.name)
    focusBeforeMenu = item.requirement == .commandBar
    if let destination = item.destination {
      if args["focus"] == true { focus = w.id }
      return .commands([Command("switchProfile", [.string(w.id), .string(destination)])], nil)
    }
    if item.requirement == .reopen { return try reopen(w) }
    if item.name == "newWindow" {
      focusCreatedWindow = args["focus"] == true
      return .commands([Command("createWindow", [["profileId": .string(w.profileId), "background": .bool(args["focus"] != true)]])], nil)
    }
    if args["focus"] == true { focus = w.id }
    if item.name == "newTab" {
      return .commands([Command("newTab", [.string(w.id), ["newTabCommand": true]])], nil)
    }
    return .menu(item.name, w.id)
  }
}
