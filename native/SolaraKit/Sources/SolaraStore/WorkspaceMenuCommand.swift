import SolaraModel

public enum WorkspaceCloseIntent: Equatable, Sendable {
  case tabs(windowId: String, tabIds: [String])
  case window(String)
}

public struct WorkspaceMenuPlan: Equatable, Sendable {
  public let commands: [Command]
  public let close: WorkspaceCloseIntent?
  public let focusWindow: String?

  public init(commands: [Command] = [], close: WorkspaceCloseIntent? = nil, focusWindow: String? = nil) {
    self.commands = commands
    self.close = close
    self.focusWindow = focusWindow
  }
}

public enum WorkspaceMenuCommand {
  public static func privateWindow(profile: String?, background: Bool = false) -> Command {
    var options: JSONObject = ["incognito": true]
    if let profile { options["profileId"] = .string(profile) }
    if background { options["background"] = true }
    return Command("createWindow", [.object(options)])
  }

  public static let commands: Set<String> = [
    "newTab", "closeTab", "reopenClosedTab", "restoreClosed", "duplicateTab", "moveTabUp", "moveTabDown",
    "moveTabToWindow", "moveTabToProfile", "selectTab", "selectLastTab", "nextTab", "previousTab",
    "newWindow", "newIncognitoWindow", "newLittleSolara", "closeWindow", "reopenClosedWindow", "mergeAllWindows", "makePrimaryWindow",
    "togglePin", "togglePinnedRow", "closeTabGroup", "tidyPins",
    "dontSyncWindow", "resumeWindowSync", "renameSyncedWindow", "foldSyncedWindow",
  ]

  public static let unavailableInSmall: Set<String> = [
    "duplicateTab", "moveTabUp", "moveTabDown", "moveTabToWindow", "moveTabToProfile", "selectTab", "selectLastTab", "nextTab", "previousTab", "mergeAllWindows",
    "togglePin", "closeTabGroup", "tidyPins",
  ]

  public static func available(_ command: String, arg: String? = nil, windowId: String?, state: BrowserState, closing: Set<String> = []) -> Bool? {
    guard commands.contains(command), command != "togglePinnedRow" else { return nil }
    guard CommandRoute.acceptsWorkspaceInvoker(windowId, state: state, closing: closing) else { return false }
    if let windowId, state.windows[windowId]?.isSmall == true, unavailableInSmall.contains(command) { return false }
    if command == "reopenClosedWindow" { return !state.closedWindows.isEmpty }
    if command == "reopenClosedTab" { return !state.closedTabs.isEmpty || !state.closedGroups.isEmpty || !state.closedWindows.isEmpty }
    guard let plan = plan(command, arg: arg, windowId: windowId, state: state, closing: closing) else { return false }
    return !plan.commands.isEmpty || plan.close != nil
  }

  public static func plan(_ command: String, arg: String? = nil, windowId requested: String?, state: BrowserState, closing: Set<String> = []) -> WorkspaceMenuPlan? {
    guard commands.contains(command) else { return nil }
    guard CommandRoute.acceptsWorkspaceInvoker(requested, state: state, closing: closing) else { return WorkspaceMenuPlan() }
    if command == "togglePinnedRow" {
      let route = CommandRoute.resolve(command, windowId: requested, state: state, closing: closing)
      guard route.kind == .main, let windowId = route.windowId else { return WorkspaceMenuPlan() }
      return WorkspaceMenuPlan(commands: [Command("togglePinnedRows", [.string(windowId)])], focusWindow: route.focusWindow)
    }
    if let requested, state.windows[requested]?.isSmall == true, unavailableInSmall.contains(command) {
      var memory = StoreMemory()
      memory.closingWindows = closing
      let session = Session(state: state, memory: memory, env: PlainWebAddressing(), config: StoreConfig(), now: 0)
      guard let target = session.mainWindowFor(state, state.windows[requested]?.profileId),
        let redirected = plan(command, arg: arg, windowId: target, state: state, closing: closing) else { return WorkspaceMenuPlan() }
      return WorkspaceMenuPlan(commands: redirected.commands, close: redirected.close, focusWindow: target)
    }
    func run(_ name: String, _ args: [JSONValue] = []) -> WorkspaceMenuPlan { WorkspaceMenuPlan(commands: [Command(name, args)]) }
    if command == "newLittleSolara" {
      var options: JSONObject = ["small": true, "openPanel": true]
      if let arg { options["profileId"] = .string(arg) }
      return run("createWindow", [.object(options)])
    }
    if command == "newWindow" || command == "newIncognitoWindow" {
      let source = requested.flatMap { state.windows[$0] != nil ? $0 : nil }
        ?? state.ui.focusOrder.first { state.windows[$0] != nil && !closing.contains($0) }
        ?? state.windowOrder.first { state.windows[$0] != nil && !closing.contains($0) }
      let window = source.flatMap { state.windows[$0] }
      let profile = window.flatMap { $0.incognito ? $0.originalProfileId : $0.profileId }.flatMap { state.profiles[$0] != nil ? $0 : nil }
      if command == "newIncognitoWindow" { return WorkspaceMenuPlan(commands: [privateWindow(profile: profile)]) }
      var options: JSONObject = [:]
      if let profile = arg ?? profile { options["profileId"] = .string(profile) }
      return run("createWindow", [.object(options)])
    }
    if command == "reopenClosedWindow" { return run("reopenClosedWindow") }
    guard let windowId = state.resolveWindowId(requested, excluding: closing), let window = state.windows[windowId] else {
      if command == "newTab" { return run("createWindow", [["newTabCommand": true]]) }
      if command == "reopenClosedTab" { return run("reopenCommandClosed", [.null]) }
      if command == "restoreClosed", let arg { return run("restoreClosed", [.string(arg), .null]) }
      return WorkspaceMenuPlan()
    }
    let active = state.activeTabId(windowId)
    let tab = active.flatMap { state.tabs[$0] }
    let panel = state.windowUi[windowId]?.json["panel"]
    let targetWindow = JSONValue.string(windowId)
    switch command {
    case "newTab":
      if arg != "create", state.settings.string("newTabOpens") == "commandBar", !window.isSmall {
        if panel?["newTab"]?.truthy == true { return run("closePanel", [targetWindow]) }
        let target: JSONValue
        if let tab, !tab.pinned, tab.url.isEmpty, tab.navigation == nil || (tab.navigation?.url == "about:blank" && tab.navigation?.userInitiated != true),
          !truthy(tab.adoptId), Splits.splitOf(state, tab.id) == nil {
          target = ["kind": "into", "tabId": .string(tab.id)]
        } else { target = ["kind": "list"] }
        return run("openPanel", [targetWindow, "", target])
      }
      return run("newTab", [targetWindow, ["newTabCommand": true]])
    case "closeWindow": return WorkspaceMenuPlan(close: .window(windowId))
    case "closeTab":
      let barOverPlaceholder = tab?.newTabPlaceholder == true && state.settings.string("newTabOpens") != "commandBar"
      if panel?["open"]?.truthy == true, !barOverPlaceholder, !window.isSmall || tab?.url.isEmpty == false { return run("closePanel", [targetWindow]) }
      if let peek = state.peeks[windowId] {
        if state.find[peek.tabId]?.json["open"]?.truthy == true {
          return run("setFind", [.string(peek.tabId), ["open": false, "count": .null, "active": 0]])
        }
        return run("closePeek", [targetWindow])
      }
      if window.isSmall { return WorkspaceMenuPlan(close: .window(windowId)) }
      let selected = Set(state.selection[windowId]?.ids ?? [])
      let picked = state.viewTabIds(windowId).filter { selected.contains($0) }
      let ids = picked.count > 1 ? picked : active.map { [$0] } ?? []
      return ids.isEmpty ? WorkspaceMenuPlan() : WorkspaceMenuPlan(close: .tabs(windowId: windowId, tabIds: ids))
    case "reopenClosedTab": return run("reopenCommandClosed", [targetWindow])
    case "restoreClosed": return arg.map { run("restoreClosed", [.string($0), targetWindow]) } ?? WorkspaceMenuPlan()
    case "togglePin":
      guard let tab else { return WorkspaceMenuPlan() }
      let id = JSONValue.string(tab.id)
      if arg == "row" { return run("pinTabs", [[id], true, .bool(!tab.isPinnedRow)]) }
      if arg == "tile" { return tab.isPinnedRow ? run("pinTabs", [[id], true, false]) : WorkspaceMenuPlan() }
      return run("togglePin", [id])
    case "closeTabGroup":
      guard let tab, let group = Groups.innermostGroupOf(state.groups, tab.id) else { return WorkspaceMenuPlan() }
      return run("closeGroup", [.string(group.id)])
    case "tidyPins": return run("tidyPins", [targetWindow])
    case "duplicateTab": return tab.map { run("duplicateTab", [.string($0.id)]) } ?? WorkspaceMenuPlan()
    case "moveTabUp", "moveTabDown":
      return tab.map { run("moveTabBy", [.string($0.id), .number(command == "moveTabDown" ? 1 : -1)]) } ?? WorkspaceMenuPlan()
    case "moveTabToWindow":
      guard let tab, let arg else { return WorkspaceMenuPlan() }
      return run("moveTabsToWindow", [[.string(tab.id)], arg == "new" ? .null : .string(arg)])
    case "moveTabToProfile":
      guard let tab, let arg, !window.incognito else { return WorkspaceMenuPlan() }
      return run("moveTabToProfile", [.string(tab.id), .string(arg)])
    case "selectTab", "selectLastTab":
      guard let number = command == "selectLastTab" ? 9 : arg.flatMap(Int.init), (1...9).contains(number) else { return WorkspaceMenuPlan() }
      return run("activateNumberedTab", [targetWindow, .number(Double(number))])
    case "nextTab", "previousTab": return run("cycle", [targetWindow, .number(command == "nextTab" ? 1 : -1)])
    case "dontSyncWindow", "resumeWindowSync":
      guard !window.incognito, !window.isSmall, !state.settings.bool("shareTabsAcrossWindows"),
        let list = state.primaryTabs[window.profileId], list.objectDevice != nil, list.windowId != windowId,
        state.isWindowSyncDisabled(windowId) == (command == "resumeWindowSync") else { return WorkspaceMenuPlan() }
      return run("setWindowSync", [targetWindow, .bool(command == "resumeWindowSync")])
    case "renameSyncedWindow", "foldSyncedWindow":
      guard state.windowObject(windowId) != nil else { return WorkspaceMenuPlan() }
      return run(command, [targetWindow])
    case "makePrimaryWindow":
      guard !window.incognito, !window.isSmall, !state.settings.bool("shareTabsAcrossWindows"),
        !state.isWindowSyncDisabled(windowId),
        !state.hasSeparateWindowObject(windowId, outside: window.profileId),
        let primary = state.primaryTabs[window.profileId], primary.windowId != windowId else { return WorkspaceMenuPlan() }
      return run(command, [targetWindow])
    case "mergeAllWindows": return run("mergeAllWindows", [targetWindow])
    default: return WorkspaceMenuPlan()
    }
  }
}

extension Session {
  public func closeCommandTabs(_ ids: [String]) {
    let before = Set(state.closedTabs.map(\.id))
    closeTabs(ids, lastClosesWindow: true)
    let closed = state.closedTabs.filter { !before.contains($0.id) }.map(\.id)
    memory.commandClosedTogether = closed.count > 1 ? closed : []
  }

  public func reopenCommandClosed(_ windowId: String?) {
    let ids = memory.commandClosedTogether
    memory.commandClosedTogether = []
    let entries = state.closedTabs.filter { ids.contains($0.id) }
    let newest = (state.closedTabs.map(\.closedAt) + state.closedWindows.map(\.closedAt) + state.closedGroups.map(\.closedAt)).max() ?? 0
    let recent = state.closedTabs.suffix(entries.count).allSatisfy { ids.contains($0.id) }
    if entries.count > 1, recent, entries.allSatisfy({ $0.closedAt >= newest }) {
      for entry in entries.sorted(by: { $0.index < $1.index }) { restoreClosed(entry.id, windowId) }
    } else { reopenClosed(windowId) }
  }
}

public struct WorkspaceCloseDecision: Equatable, Sendable {
  public let tabIds: [String]
  public let closesWindow: Bool
  public let warningSetting: String?
}

public enum SyncedWindowClose: String, Sendable {
  case ask, here, everywhere
}

public enum WorkspaceClosePolicy {
  public static func syncedWindowClose(windowId: String, state: BrowserState) -> SyncedWindowClose? {
    guard let object = state.windowObject(windowId), let list = state.primaryTabs[object.profile],
      list.objectDevice != nil, !list.syncStopped, !WindowObjectRecords.ended(list.records, object.id),
      PrimaryTabRecords.containers(list.records)[WindowObjectRecords.container(object.id)]?.isEmpty == false else { return nil }
    return state.settings.string("syncedWindowClose").flatMap(SyncedWindowClose.init(rawValue:)) ?? .ask
  }

  public static func removedPlaceholder(_ ids: [String], before: BrowserState, after: BrowserState) -> Bool {
    ids.contains { before.tabs[$0]?.newTabPlaceholder == true && after.tabs[$0] == nil }
  }

  public static func tabs(_ ids: [String], windowId: String, state: BrowserState, lastTabKeepsWindow: Bool = false) -> WorkspaceCloseDecision {
    var seen: Set<String> = []
    let open = ids.filter { state.tabs[$0]?.windowId == windowId && seen.insert($0).inserted }
    guard let window = state.windows[windowId], let last = open.last else {
      return WorkspaceCloseDecision(tabIds: [], closesWindow: false, warningSetting: nil)
    }
    var memory = StoreMemory()
    memory.lastTabKeepsWindow = lastTabKeepsWindow
    let session = Session(state: state, memory: memory, env: PlainWebAddressing(), config: StoreConfig(), now: 0)
    let closes = session.closingTabs(state, open, lastClosesWindow: true).1.contains(windowId)
    let rest = session.removeTabs(state, Array(open.dropLast()), record: false)
    let otherProfiles = rest.closesWindow(last) && (rest.windows[windowId]?.tabIds.contains { $0 != last } ?? false)
    let warning = otherProfiles && closes ? "warnBeforeClosingWindow" : closes && !window.incognito ? "warnBeforeClosingLastTab" : nil
    return WorkspaceCloseDecision(tabIds: open, closesWindow: closes, warningSetting: warning)
  }

  public static func windowWarning(windowId: String, state: BrowserState) -> String? {
    guard let window = state.windows[windowId], !window.isSmall, window.tabIds.count >= 2 else { return nil }
    return "warnBeforeClosingWindow"
  }

  public static func canFinishClose(windowId: String, leaving: Set<String>, state: BrowserState) -> Bool {
    guard let window = state.windows[windowId] else { return false }
    return window.tabIds.allSatisfy { leaving.contains($0) }
  }
}

extension Session {
  public func restoreCommandWindow(_ appWindow: String, chromeWindow: String, live: [JSONValue]) -> String? {
    pruneClosingWindows()
    guard !chromeWindow.isEmpty else { return nil }
    func recordedBrowser(_ tabId: String, in undo: ClosingWindowUndo) -> Int? {
      undo.heldPages[tabId]?.page.ready?.browserId ?? undo.retiredChromiumBrowsers[tabId]
    }
    let windowId: String
    if memory.closingWindowUndos[appWindow] != nil { windowId = appWindow }
    else {
      let tabIds = Set(live.compactMap { $0["storeTabId"]?.string })
      let browserIds = Set(live.compactMap { $0["browserId"]?.number }.compactMap { Int(exactly: $0) }.filter { $0 > 0 })
      let candidates = memory.closingWindowUndos.filter { id, undo in
        undo.before.windows[id]?.tabIds.contains { tabId in
          tabIds.contains(tabId) || recordedBrowser(tabId, in: undo).map { browserIds.contains($0) } == true
        } == true
      }
      guard candidates.count == 1, let candidate = candidates.keys.first else { return nil }
      windowId = candidate
    }
    guard let undo = memory.closingWindowUndos[windowId], let window = undo.before.windows[windowId] else { return nil }
    var matched: [(id: String, offer: String?)] = []
    for request in live {
      guard request["incognito"]?.bool.map({ $0 == window.incognito }) != false else { continue }
      let named = request["storeTabId"]?.string.flatMap { window.tabIds.contains($0) ? $0 : nil }
      let browser = request["browserId"]?.number.flatMap { number -> String? in
        guard let browserId = Int(exactly: number), browserId > 0 else { return nil }
        return window.tabIds.first { recordedBrowser($0, in: undo) == browserId }
      }
      let previous = Set(matched.map(\.id))
      let fallback: String? = request["url"]?.string.flatMap { url in
        guard !url.isEmpty, request["adoptId"]?.truthy == true else { return nil }
        let matches = window.tabIds.filter { id in
          guard !previous.contains(id), undo.heldPages[id] == nil, let tab = undo.before.tabs[id], tab.url == url else { return false }
          return request["profile"]?.string.map { undo.before.engineProfile(tab.profileId) == $0 } != false
        }
        return matches.count == 1 ? matches.first : nil
      }
      guard let id = browser ?? named ?? fallback, !previous.contains(id) else { continue }
      let offer = request["adoptId"]?.string.flatMap { $0.isEmpty ? nil : $0 }
      guard !undo.endedHeldPages.contains(id) || (browser == id && offer != nil) else { continue }
      matched.append((id, offer))
    }
    guard !matched.isEmpty else { return nil }
    let tabs = window.tabIds.compactMap { undo.before.tabs[$0] }
    let groups = undo.before.groups.values.filter { $0.windowId == windowId }
    let splits = undo.before.splits.values.filter { $0.windowId == windowId }
    guard let restored = restoreClosingWindow(window, tabs, groups, splits, chromeWindow: chromeWindow,
      liveTabIds: matched.map(\.id), recoveringChromeClose: true,
      reofferedTabIds: Set(matched.map(\.id)).intersection(undo.endedHeldPages)) else { return nil }
    for match in matched where undo.heldPages[match.id] == nil {
      guard let offer = match.offer, !offer.isEmpty, var tab = state.tabs[match.id] else { continue }
      tab.adoptId = offer
      tab.navigation = nil
      update { $0.tabs[match.id] = tab }
    }
    return restored
  }
}

public struct WorkspaceControlClose: Equatable, Sendable {
  public let windowId: String
  public let last: Bool
  public let peeked: Bool
  public let closesWindowWithOthers: Bool

  public var closesItsWindow: Bool { last && !peeked }
}

extension WorkspaceClosePolicy {
  public static func control(_ tabId: String, state: BrowserState, lastTabKeepsWindow: Bool = false) -> WorkspaceControlClose? {
    guard let tab = state.tabs[tabId], let window = state.windows[tab.windowId] else { return nil }
    var memory = StoreMemory()
    memory.lastTabKeepsWindow = lastTabKeepsWindow
    let session = Session(state: state, memory: memory, env: PlainWebAddressing(), config: StoreConfig(), now: 0)
    let closes = state.closesWindow(tabId)
    let leaves = session.leavesEmptyWindow(state, tabId)
    let peeked = state.peeks[window.id]?.tabId == tabId
    let withOthers = !peeked && !state.inPinnedContainer(tabId) && !leaves && closes && window.tabIds.contains { $0 != tabId }
    return WorkspaceControlClose(windowId: window.id, last: closes && !leaves, peeked: peeked, closesWindowWithOthers: withOthers)
  }

  public static func controlWarning(_ close: WorkspaceControlClose, state: BrowserState) -> String? {
    if close.closesWindowWithOthers, state.settings.bool("warnBeforeClosingWindow") { return "warnBeforeClosingWindow" }
    if close.last, state.settings.bool("warnBeforeClosingLastTab"), state.windows[close.windowId]?.incognito != true { return "warnBeforeClosingLastTab" }
    return nil
  }
}
