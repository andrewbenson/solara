import Foundation
import SolaraModel

public struct CommandError: Error, CustomStringConvertible {
  public let description: String
  public init(_ description: String) { self.description = description }
}

public struct Command: Sendable, Equatable {
  public var name: String
  public var args: [JSONValue]

  public init(_ name: String, _ args: [JSONValue] = []) {
    self.name = name
    self.args = args
  }

  public init(json: JSONValue) throws {
    guard let name = json["name"]?.string else { throw CommandError("command has no name") }
    guard Command.known.contains(name) else { throw CommandError("unknown command \(name)") }
    self.name = name
    args = json["args"]?.array ?? []
  }

  public var json: JSONValue { ["name": .string(name), "args": .array(args)] }

  public static let durable: Set<String> = [
    "updateSettings", "setSidebarPosition", "setWindowSidebar", "setWindowKeptOnClose", "closeWindow", "commitChromeWindowClose", "restoreClosingWindow", "restoreCommandWindow", "deleteProfile", "createProfile", "updateProfile", "reorderProfiles", "setDefaultProfile",
  ]

  public var isDurable: Bool { Command.durable.contains(name) }

  public static let known: Set<String> = [
    "pageReport", "registerKeepAliveRuntime", "importWorkspace", "setWindowLayout", "setSidebarPosition",
    "setWindowSidebar", "newTab", "settleNewTab", "closeTab", "closeTabs", "wakeTab", "activate", "activateNumberedTab", "prepareVisiblePanePages", "activateVisiblePane",
    "switchPageEngine", "handOffPin", "activateIndex", "cycle", "navigate", "updateTab", "navigated", "faviconChanged",
    "closeCommandTabs", "openSidebarLiveItem", "reopenCommandClosed", "restoreCommandWindow", "duplicateTab", "togglePin", "moveTab",
    "moveTabBy", "createWindow", "closeWindow", "setChromeWindowClosePending", "commitChromeWindowClose", "restoreClosingWindow", "forgetClosedWindow", "setWindowKeptOnClose",
    "setWindowFrame", "setWindowFullScreen", "toggleSidebar", "makePrimaryWindow", "syncPrimaryTabs", "primaryTabSyncStopped", "settlePrimaryTabEdits", "publishPrimaryTitles",
    "windowOffers", "openSyncedWindow", "foldSyncedWindow", "setWindowSync", "renameSyncedWindow", "ageWindowObjects",
    "switchProfile", "tabMenuSelection", "tabMenuMoveToWindow", "moveTabsToWindow", "moveTabToProfile", "mergeAllWindows", "reopenClosed", "reopenClosedTab", "reopenClosedWindow",
    "restoreClosed", "createProfile", "updateProfile", "deleteProfile", "reorderProfiles", "setDefaultProfile", "profileDataDeleted",
    "createGroup", "updateGroup", "addTabsToGroup", "removeTabsFromGroup", "ungroup", "newNestedGroup", "closeGroup", "deleteGroup",
    "placeTabs", "dropTabs", "pinTabs", "togglePinnedRows", "returnToPinnedUrl", "setPinnedUrl", "setMuted", "setSiteMuted", "groupTabs", "groupOnto", "moveGroup",
    "duplicateGroup", "newTabInGroup", "cleanUpTabs", "restoreCleaned", "clearUnpinnedTabs", "undoClearTabs", "removeClosedPin",
    "closeAbandonedNewTabs", "createSplit", "openSplitPane", "replaceSplitPane", "removeTabFromSplit", "separateSplit", "updateSplit",
    "flipSplit", "toggleSplitOrientation", "movePane", "focusPane", "toggleTabLayout", "openPeek", "closePeek", "peekToTab", "updateSettings",
    "setFocusedWindow", "upsertDownload", "removeDownload", "clearDownloads", "forgetDownloads", "hydrate", "tidyPins", "untidyPins",
    "renameTileFolder", "newTileFolder", "leaveTileFolder", "dissolveTileFolder", "openDraftGroups", "forgetClosedTab", "setWindowClosing",
    "setLastTabKeepsWindow", "noteRemotePinDeletion", "setHistoryHints", "setPlayingAudio", "setLaunchBackdrop", "setEarlyLaunchTab", "nextId", "nextNavigation",
    "syncPinsApply", "settlePinChoices", "beginFromSync", "endFromSync", "beginTransaction", "endTransaction", "closeTransactions", "stripSnapshot", "stripTransaction", "projectStrips", "stripCommandSent", "applyState", "attachReplicaProfiles",
    "omniboxOpen", "omniboxSwitch", "omniboxCommand", "setAppDark", "setFind", "setSelection", "setSelectionAnchor", "clickTab", "openPanel", "closePanel", "setDownloadsOpen",
  ]
}

public enum Effect: Sendable, Hashable {
  case swapTabs(a: String, b: String)
  case startNavigation(tabId: String, navigation: Navigation)
  case openSettings(pane: String?)
  case profileCreated(profileId: String, sharedWith: String?)
  case profileDeleted(profileId: String, shared: Bool, engineProfile: String)
  case cancelDownload(id: String)
  case presentDownload(id: String)
  case endPrivateSession(session: String)
  case pinHandoff(tabId: String)
  case stripCommand(strip: Int, id: Int, command: JSONValue)

  public var json: JSONValue {
    switch self {
    case .swapTabs(let a, let b): ["type": "swapTabs", "a": .string(a), "b": .string(b)]
    case .startNavigation(let tabId, let navigation): ["type": "startNavigation", "tabId": .string(tabId), "navigation": navigation.jsonValue]
    case .openSettings(let pane): ["type": "openSettings", "pane": JSONValue(pane)]
    case .profileCreated(let profileId, let sharedWith): ["type": "profileCreated", "profileId": .string(profileId), "sharedWith": JSONValue(sharedWith)]
    case .profileDeleted(let profileId, let shared, _): ["type": "profileDeleted", "profileId": .string(profileId), "shared": .bool(shared)]
    case .cancelDownload(let id): ["type": "cancelDownload", "id": .string(id)]
    case .presentDownload(let id): ["type": "presentDownload", "id": .string(id)]
    case .endPrivateSession(let session): ["type": "endPrivateSession", "session": .string(session)]
    case .pinHandoff(let tabId): ["type": "pinHandoff", "tabId": .string(tabId)]
    case .stripCommand(let strip, let id, let command): ["type": "stripCommand", "strip": JSONValue(strip), "id": JSONValue(id), "command": command]
    }
  }
}

struct Args {
  let name: String
  let values: [JSONValue]

  subscript(_ i: Int) -> JSONValue? {
    guard i < values.count else { return nil }
    let v = values[i]
    return v.isNull ? nil : v
  }

  func raw(_ i: Int) -> JSONValue? { i < values.count ? values[i] : nil }
  func string(_ i: Int) -> String? { self[i]?.string }
  func requireString(_ i: Int) throws -> String {
    guard let s = string(i) else { throw CommandError("\(name): argument \(i) is not a string") }
    return s
  }
  func strings(_ i: Int) -> [String] { self[i]?.array?.compactMap(\.string) ?? [] }
  func bool(_ i: Int) -> Bool { self[i]?.truthy ?? false }
  func optionalBool(_ i: Int) -> Bool? { self[i].map(\.truthy) }
  func int(_ i: Int) -> Int { Int(self[i]?.number ?? 0) }
  func number(_ i: Int) -> Double? { self[i]?.number }
  func object(_ i: Int) -> JSONObject { self[i]?.object ?? [:] }
  func update(_ i: Int) -> TabUpdate {
    var set = object(i)
    let unset = set["$unset"]?.array?.compactMap(\.string) ?? []
    set.removeValue(forKey: "$unset")
    return TabUpdate(set: set, unset: unset)
  }
}

func optionalString(_ o: JSONObject, _ key: String) -> String? {
  guard let v = o[key], !v.isNull else { return nil }
  return v.string
}

func newTabOptions(_ o: JSONObject?) -> NewTabOptions? {
  guard let o else { return nil }
  var out = NewTabOptions()
  out.url = optionalString(o, "url")
  out.background = o["background"].flatMap { $0.isNull ? nil : $0.truthy }
  out.adoptId = optionalString(o, "adoptId")
  out.openerId = optionalString(o, "openerId")
  out.profileId = optionalString(o, "profileId")
  out.pinned = o["pinned"].flatMap { $0.isNull ? nil : $0.truthy }
  if let snap = o["snapshot"]?.object { out.snapshot = tabPatch(snap) }
  out.index = o["index"]?.number.map { Int($0) }
  out.wakeAdoptId = optionalString(o, "wakeAdoptId")
  out.newTabCommand = o["newTabCommand"].flatMap { $0.isNull ? nil : $0.truthy }
  return out
}

func tabPatch(_ o: JSONObject) -> TabPatch {
  var p = TabPatch()
  if let v = o["url"]?.string { p.url = v }
  if let v = o["title"]?.string { p.title = v }
  if let v = o["favicon"] { p.favicon = .some(v.string) }
  if let v = o["pinned"]?.bool { p.pinned = v }
  if let v = o["muted"]?.bool { p.muted = v }
  if let v = o["zoom"]?.number { p.zoom = v }
  if let v = o["customTitle"] { p.customTitle = .some(v.string) }
  if let v = o["customIcon"] { p.customIcon = .some(v.string) }
  if let v = o["profileId"]?.string { p.profileId = v }
  if let v = o["pinnedUrl"] { p.pinnedUrl = .some(v.string) }
  if let v = o["pinnedAsRow"] { p.pinnedAsRow = .some(v.bool) }
  if let v = o["tileFolder"] { p.tileFolder = .some(try? TileFolder(value: v)) }
  if let v = o["engine"] { p.engine = .some(v.string) }
  let known: Set<String> = [
    "url", "title", "favicon", "pinned", "muted", "zoom", "customTitle", "customIcon", "profileId", "pinnedUrl", "pinnedAsRow", "tileFolder", "engine",
  ]
  for (key, value) in o where !known.contains(key) && key != "$unset" { p.extra[key] = value }
  return p
}

extension Session {
  public func apply(_ command: Command) throws {
    let a = Args(name: command.name, values: command.args)
    switch command.name {
    case "pageReport": try pageReport(try a.requireString(0), a[1] ?? .null)
    case "registerKeepAliveRuntime": result = JSONValue(try registerKeepAliveRuntime())
    case "importWorkspace": result = try importWorkspace(a[0] ?? .null)
    case "setSidebarPosition":
      if let window = a.raw(0), !window.isNull, window.string == nil { throw CommandError("setSidebarPosition: invalid window") }
      try setSidebarPosition(a.string(0), a.requireString(1))
    case "setWindowSidebar": try setWindowSidebar(try a.requireString(0), a.object(1))
    case "setWindowLayout":
      let id = try a.requireString(0)
      let layout: String? = try a.raw(1)?.isNull == true ? nil : a.requireString(1)
      guard layout == nil || layout == "sidebar" || layout == "top", var window = state.windows[id] else { throw CommandError("setWindowLayout: invalid window or layout") }
      window.tabLayout = layout
      update { $0.windows[id] = window }
    case "omniboxCommand": result = omniboxCommand(try a.requireString(0), try a.requireString(1))
    case "omniboxOpen":
      guard let disposition = OmniboxOpenDisposition(rawValue: try a.requireString(3)) else { throw CommandError("omniboxOpen: invalid disposition") }
      result = omniboxOpen(try a.requireString(0), try a.requireString(1), try a.requireString(2), disposition, a[4])
    case "omniboxSwitch":
      guard let disposition = OmniboxOpenDisposition(rawValue: try a.requireString(4)) else { throw CommandError("omniboxSwitch: invalid disposition") }
      result = omniboxSwitch(try a.requireString(0), try a.requireString(1), try a.requireString(2), try a.requireString(3), disposition)
    case "newTab":
      result = .string(newTab(try a.requireString(0), newTabOptions(a[1]?.object)))
    case "settleNewTab": settleNewTab(try a.requireString(0))
    case "closeTab": closeTab(try a.requireString(0), successor: a.string(1).flatMap { $0.isEmpty ? nil : $0 })
    case "closeCommandTabs": closeCommandTabs(a.strings(0))
    case "openSidebarLiveItem":
      let windowId = try a.requireString(0)
      guard state.windows[windowId]?.incognito == false, !memory.closingWindows.contains(windowId) else { break }
      let folderId = try a.requireString(1)
      let itemId = try a.requireString(2)
      guard let url = LiveDestination.checked(try a.requireString(3))?.absoluteString else { break }
      let background = a.bool(4)
      if let existing = state.sidebarLiveTab(windowId: windowId, folderId: folderId, itemId: itemId) {
        if !background { activate(existing) }
        result = .string(existing)
      } else {
        var options = NewTabOptions()
        options.url = url
        options.background = background
        let id = newTab(windowId, options)
        guard !id.isEmpty else { break }
        updateTab(id, TabUpdate(set: ["liveItem": ["folderId": .string(folderId), "itemId": .string(itemId)]]))
        result = .string(id)
      }
    case "reopenCommandClosed": reopenCommandClosed(a.string(0))
    case "restoreCommandWindow": result = JSONValue(restoreCommandWindow(try a.requireString(0), chromeWindow: try a.requireString(1), live: a[2]?.array ?? []))
    case "closeTabs":
      closeTabs(a.strings(0), lastClosesWindow: a[1]?["lastClosesWindow"]?.truthy ?? false,
                windowClosedByChrome: a[1]?["windowClosedByChrome"]?.truthy ?? false,
                successor: a[1]?["successor"]?.string.flatMap { $0.isEmpty ? nil : $0 })
    case "wakeTab":
      let id = try a.requireString(0)
      var next = state
      if var tab = next.tabs[id], tab.unloaded == true {
        takeDeferredPrimaryPage(&tab, in: &next)
        wake(&tab)
        next.tabs[id] = tab
        set(next)
      }
    case "activate": activate(try a.requireString(0))
    case "prepareVisiblePanePages": prepareVisiblePanePages(a.strings(0))
    case "activateVisiblePane": activateVisiblePane(try a.requireString(0), tabId: try a.requireString(1))
    case "activateNumberedTab":
      if let tabId = SidebarQuery(state).numberedTab(windowId: try a.requireString(0), number: a.int(1)) { activate(tabId) }
    case "switchPageEngine": switchPageEngine(try a.requireString(0), engine: try a.requireString(1), url: a.string(2))
    case "handOffPin": handOffPin(try a.requireString(0))
    case "activateIndex": activateIndex(try a.requireString(0), a.int(1))
    case "cycle": cycle(try a.requireString(0), a.int(1))
    case "navigate": navigate(try a.requireString(0), try a.requireString(1), userInitiated: a[2]?["userInitiated"].map(\.truthy) ?? true)
    case "updateTab", "navigated":
      let id = try a.requireString(0)
      let patch = a.update(1)
      if !config.reportsDocumentCommits, let url = patch.value("url")?.string { recordPrimaryCommit(id, url: url) }
      updateTab(id, patch)
      if !config.reportsDocumentCommits, let title = patch.value("title")?.string, let url = state.tabs[id]?.url {
        notePrimaryTitle(id, url: url, title: title)
      }
    case "faviconChanged": updateTab(try a.requireString(0), TabUpdate(set: ["favicon": a.raw(1) ?? .null]))
    case "duplicateTab": result = JSONValue(duplicateTab(try a.requireString(0), background: a[1]?["background"]?.bool == true))
    case "togglePin": togglePin(try a.requireString(0))
    case "moveTab": moveTab(try a.requireString(0), a.int(1))
    case "moveTabBy": moveTabBy(try a.requireString(0), a.int(1))
    case "createWindow":
      let o = a.object(0)
      var options = CreateWindowOptions()
      options.profileId = optionalString(o, "profileId")
      options.incognito = o["incognito"]?.truthy
      options.url = optionalString(o, "url")
      options.adoptId = optionalString(o, "adoptId")
      options.tabIds = o["tabIds"]?.array?.compactMap(\.string)
      options.frame = o["frame"]?.array?.compactMap(\.number)
      options.small = o["small"]?.truthy
      options.linkPointer = o["linkPointer"]?.array?.compactMap(\.number)
      options.background = o["background"]?.truthy
      options.chromeWindow = optionalString(o, "chromeWindow")
      options.newTabCommand = o["newTabCommand"]?.truthy
      options.openPanel = o["openPanel"]?.truthy
      result = .string(createWindow(options))
    case "setChromeWindowClosePending":
      memory.closingWindowUndos[try a.requireString(0)]?.chromeClosePending = a.bool(1)
    case "commitChromeWindowClose":
      let id = try a.requireString(0)
      closeWindow(id)
      memory.closingWindowUndos.removeValue(forKey: id)
    case "closeWindow": closeWindow(try a.requireString(0), everywhere: a.string(1) == "everywhere")
    case "restoreClosingWindow":
      let snapshot = a.object(0)
      let window = try BrowserWindow(value: snapshot["window"] ?? .null)
      let tabs = try (snapshot["tabs"]?.array ?? []).map { try Tab(value: $0) }
      let groups = try (snapshot["groups"]?.array ?? []).map { try TabGroup(value: $0) }
      let splits = try (snapshot["splits"]?.array ?? []).map { try SplitView(value: $0) }
      result = JSONValue(restoreClosingWindow(window, tabs, groups, splits, chromeWindow: try a.requireString(1), liveTabIds: a.strings(2)))
    case "forgetClosedWindow": forgetClosedWindow(try a.requireString(0))
    case "setWindowKeptOnClose": setWindowKeptOnClose(try a.requireString(0), a.bool(1))
    case "setWindowFrame": setWindowFrame(try a.requireString(0), a[1]?.array?.compactMap(\.number) ?? [])
    case "setWindowFullScreen": setWindowFullScreen(try a.requireString(0), a.bool(1))
    case "windowOffers":
      result = .array(state.windowOffers(try a.requireString(0), now: now).map(\.json))
    case "openSyncedWindow":
      windowOfferCommand(try a.requireString(0), object: a.string(1), asWindow: a.bool(2) == true, tab: a.string(3))
    case "foldSyncedWindow":
      foldSyncedWindow(try a.requireString(0), object: a.string(1))
    case "setWindowSync":
      setWindowSync(try a.requireString(0), enabled: a.bool(1) == true)
    case "renameSyncedWindow":
      renameSyncedWindow(try a.requireString(0), name: try a.requireString(1))
    case "makePrimaryWindow": makePrimaryWindow(try a.requireString(0), confirmedObject: a.bool(1))
    case "syncPrimaryTabs":
      guard fromSyncOrigin else { throw CommandError("syncPrimaryTabs requires the Swift sync owner") }
      result = syncPrimaryTabs(try a.requireString(0), scope: try a.requireString(1), changes: a.object(2), base: a.object(3), device: a.string(4),
        withdrawnObjects: Set(a[5]?.array?.compactMap(\.string) ?? []), closedObjects: Set(a[6]?.array?.compactMap(\.string) ?? []))
    case "ageWindowObjects":
      guard fromSyncOrigin else { throw CommandError("ageWindowObjects requires the Swift sync owner") }
      ageWindowObjects(try a.requireString(0), scope: try a.requireString(1), remote: a.object(2), peers: a.object(3), caughtUp: a.bool(4) == true)
    case "primaryTabSyncStopped":
      guard fromSyncOrigin else { throw CommandError("primaryTabSyncStopped requires the Swift sync owner") }
      markPrimaryTabSyncStopped()
    case "publishPrimaryTitles":
      guard fromSyncOrigin else { throw CommandError("publishPrimaryTitles requires the Swift sync owner") }
      publishPrimaryTitles(try a.requireString(0), scope: try a.requireString(1), pulledPages: a.object(2))
    case "settlePrimaryTabEdits":
      guard fromSyncOrigin else { throw CommandError("settlePrimaryTabEdits requires the Swift sync owner") }
      settlePrimaryTabEdits(try a.requireString(0), scope: try a.requireString(1), values: a.object(2))
    case "toggleSidebar": toggleSidebar(try a.requireString(0))
    case "switchProfile": switchProfile(try a.requireString(0), try a.requireString(1))
    case "tabMenuSelection": result = JSONValue(tabMenuSelection(try a.requireString(0), a.strings(1), try a.requireString(2)))
    case "tabMenuMoveToWindow": result = JSONValue(tabMenuMoveToWindow(try a.requireString(0), a.string(1)))
    case "moveTabsToWindow": result = JSONValue(moveTabsToWindow(a.strings(0), a.string(1)))
    case "moveTabToProfile": moveTabToProfile(try a.requireString(0), try a.requireString(1))
    case "mergeAllWindows": mergeAllWindows(try a.requireString(0))
    case "reopenClosed": reopenClosed(a.string(0))
    case "reopenClosedTab": reopenClosedTab(a.string(0))
    case "reopenClosedWindow": reopenClosedWindow()
    case "restoreClosed": restoreClosed(try a.requireString(0), a.string(1))
    case "createProfile":
      let o = a.object(0)
      result = .string(
        try createProfile(
          name: o["name"]?.string ?? "", color: optionalString(o, "color"), icon: optionalString(o, "icon"), shareWith: optionalString(o, "shareWith")))
    case "updateProfile": try updateProfile(try a.requireString(0), a.update(1))
    case "deleteProfile": try deleteProfile(try a.requireString(0))
    case "reorderProfiles": try reorderProfiles(a.strings(0))
    case "setDefaultProfile": setDefaultProfile(try a.requireString(0))
    case "profileDataDeleted": profileDataDeleted(try a.requireString(0))
    case "createGroup":
      let o = a.object(1)
      result = .string(
        createGroup(
          a.strings(0), name: optionalString(o, "name"), icon: o["icon"].map { .some($0.string) } ?? nil,
          color: o["color"].map { .some($0.string) } ?? nil))
    case "updateGroup": updateGroup(try a.requireString(0), a.update(1))
    case "addTabsToGroup": addTabsToGroup(try a.requireString(0), a.strings(1))
    case "removeTabsFromGroup": removeTabsFromGroup(a.strings(0))
    case "ungroup": ungroup(try a.requireString(0))
    case "newNestedGroup": result = .string(newNestedGroup(try a.requireString(0)))
    case "closeGroup": closeGroup(try a.requireString(0))
    case "deleteGroup": deleteGroup(try a.requireString(0))
    case "placeTabs": placeTabs(a.strings(0), TabPlacement(json: a[1]))
    case "dropTabsToProfile":
      result = .bool(try dropTabsToProfile(a.strings(0), Drop(json: a[1]), windowId: a.requireString(2),
        source: a.requireString(3), target: a.requireString(4), confirmed: a[5]?.bool == true, snapshot: a[6]))
    case "dropTabs": result = .bool(dropTabs(a.strings(0), Drop(json: a[1])))
    case "pinTabs": pinTabs(a.strings(0), pinned: a.bool(1), row: a.optionalBool(2))
    case "togglePinnedRows": togglePinnedRows(try a.requireString(0))
    case "returnToPinnedUrl": returnToPinnedUrl(try a.requireString(0))
    case "setPinnedUrl": setPinnedUrl(try a.requireString(0), a.string(1))
    case "setMuted": setMuted(a.strings(0), a.bool(1))
    case "setSiteMuted": setSiteMuted(try a.requireString(0), a.bool(1))
    case "groupTabs":
      let o = a.object(1)
      result = .string(groupTabs(a.strings(0), pinned: o["pinned"].map(\.truthy) ?? true, name: optionalString(o, "name")))
    case "groupOnto": result = .string(groupOnto(a.strings(0), try a.requireString(1)))
    case "moveGroup":
      let p = a.object(1)
      moveGroup(
        try a.requireString(0),
        GroupPlacement(pinned: p["pinned"]?.truthy ?? false, beforeId: optionalString(p, "beforeId"), parentId: optionalString(p, "parentId")))
    case "duplicateGroup": result = .string(duplicateGroup(try a.requireString(0)))
    case "newTabInGroup": result = .string(newTabInGroup(try a.requireString(0)))
    case "cleanUpTabs": result = JSONValue(cleanUpTabs(try a.requireString(0), inactiveForMs: a[1]?["inactiveForMs"]?.number))
    case "restoreCleaned": restoreCleaned(a.string(0), a.string(1))
    case "clearUnpinnedTabs": result = clearUnpinnedTabs(try a.requireString(0))
    case "undoClearTabs": undoClearTabs(a[0] ?? .null)
    case "removeClosedPin": result = removeClosedPin(try a.requireString(0))
    case "closeAbandonedNewTabs": closeAbandonedNewTabs()
    case "createSplit": result = .string(createSplit(a.strings(0), orientation: a.string(1) ?? "horizontal"))
    case "openSplitPane":
      let o = a.object(1)
      var options = OpenPaneOptions()
      options.tabId = optionalString(o, "tabId")
      options.url = optionalString(o, "url")
      options.anchorTabId = optionalString(o, "anchorTabId")
      options.side = optionalString(o, "side")
      options.background = o["background"]?.truthy
      options.adoptId = optionalString(o, "adoptId")
      options.inPlaceOf = optionalString(o, "inPlaceOf")
      result = openSplitPane(try a.requireString(0), options)
    case "replaceSplitPane": replaceSplitPane(try a.requireString(0), try a.requireString(1))
    case "removeTabFromSplit": removeTabFromSplit(try a.requireString(0))
    case "separateSplit": separateSplit(try a.requireString(0))
    case "updateSplit":
      let o = a.object(1)
      updateSplit(try a.requireString(0), sizes: o["sizes"]?.array?.compactMap(\.number), stackSizes: o["stackSizes"]?.array?.compactMap(\.number))
    case "flipSplit": flipSplit(try a.requireString(0))
    case "toggleSplitOrientation": toggleSplitOrientation(try a.requireString(0))
    case "movePane": movePane(try a.requireString(0), a.int(1))
    case "focusPane": focusPane(try a.requireString(0), a.int(1))
    case "toggleTabLayout": toggleTabLayout(try a.requireString(0))
    case "openPeek": result = .string(openPeek(try a.requireString(0), try a.requireString(1), from: a[2].flatMap { try? PeekPoint(value: $0) }))
    case "closePeek": closePeek(try a.requireString(0), tabId: a[1]?.string)
    case "peekToTab": result = JSONValue(peekToTab(try a.requireString(0), activate: a[1]?["activate"].map(\.truthy) ?? true, tabId: a[1]?["tabId"]?.string))
    case "updateSettings":
      var patch = a.object(0)
      if let position = patch["sidebarPosition"] {
        guard let value = position.string else { throw CommandError("setSidebarPosition: invalid position") }
        try setSidebarPosition(nil, value)
        patch.removeValue(forKey: "sidebarPosition")
      }
      updateSettings(patch, fromSync: a[1]?["fromSync"]?.truthy ?? false)
    case "setFocusedWindow": setFocusedWindow(try a.requireString(0))
    case "upsertDownload":
      let download = Download(json: a.object(0))
      let retired = state.orphanedProfileData.contains { $0.jsEquals(download.profile ?? "") }
      if download.isPrivate || !retired { upsertDownload(download) }
    case "removeDownload": removeDownload(try a.requireString(0))
    case "clearDownloads": clearDownloads(a.string(0))
    case "forgetDownloads": forgetDownloads(try a.requireString(0))
    case "hydrate":
      let data = try HydrateData(json: a.object(0))
      try requireGeneratedProfileIdentities(data.profiles)
      try refuseInFlightProfileData(data)
      memory.closingWindowUndos.removeAll()
      hydrate(data)
    case "tidyPins": result = tidyPins(try a.requireString(0), a.string(1))
    case "untidyPins": untidyPins(try TidiedPins(json: a[0] ?? .null))
    case "renameTileFolder": set(renameTileFolder(state, try a.requireString(0), try a.requireString(1), a.string(2) ?? ""))
    case "newTileFolder": result = JSONValue(makeTileFolder(a.strings(0), a.string(1) ?? ""))
    case "leaveTileFolder": set(leaveTileFolder(state, a.strings(0)))
    case "dissolveTileFolder": set(dissolveTileFolder(state, try a.requireString(0), try a.requireString(1)))
    case "openDraftGroups":
      result = openDraftGroups(try a.requireString(0), try a.requireString(1), (a[2]?.array ?? []).map(GroupDraft.init(json:)))
    case "forgetClosedTab": forgetClosedTab(try a.requireString(0))
    case "setWindowClosing":
      let id = try a.requireString(0)
      if a.bool(1) { memory.closingWindows.insert(id) } else { memory.closingWindows.remove(id) }
    case "setLastTabKeepsWindow": break
    case "noteRemotePinDeletion":
      let profileId = try a.requireString(0)
      memory.remotePinDeletions[profileId] = (memory.remotePinDeletions[profileId] ?? 0) + 1
    case "setHistoryHints": break
    case "setPlayingAudio":
      state.caches.playingAudio = Set(a.strings(0))
    case "setEarlyLaunchTab", "setLaunchBackdrop": break
    case "nextId": result = .string(newId(try a.requireString(0)))
    case "nextNavigation": result = navigationTo(try a.requireString(0), userInitiated: a.bool(1)).jsonValue
    case "stripSnapshot": stripSnapshot(a[0] ?? .null)
    case "stripTransaction": stripTransaction(StripTransaction(json: a[0] ?? .null))
    case "projectStrips": projectStrips()
    case "stripCommandSent": stripCommandSent(a.int(0), a.int(1))
    case "syncPinsApply": result = try SyncPinsApplyRequest(command.args).apply(self)
    case "settlePinChoices": try SettledPinChoices(command.args).apply(self)
    case "attachReplicaProfiles":
      guard config.replicaProfilesFromDisk && !fromSyncOrigin && memory.fromSyncDepth == 0 && !(a[1]?["fromSync"]?.truthy ?? false) else {
        throw CommandError("disk replica profiles can only attach outside sync in fallback scope")
      }
      let data = a.object(0)
      guard let profiles = data["profiles"], let order = data["profileOrder"] else { throw CommandError("disk replica profiles require profiles and profileOrder") }
      var next = state
      try next.applySlice("profiles", profiles)
      try next.applySlice("profileOrder", order)
      if memory.replicaProfilesAttached {
        for (id, profile) in next.profiles {
          let generated = ProfileDataCleanup.validProfileId(id) && ProfileDataCleanup.validProfileId(profile.id) && ProfileDataCleanup.validProfileId(dataIdOf(profile))
          let existing = state.profiles[id].map { previous in
            guard previous.id.jsEquals(profile.id) else { return false }
            if let dataId = previous.dataId { return profile.dataId.map { dataId.jsEquals($0) } ?? false }
            return profile.dataId == nil
          } ?? false
          if !generated && !existing {
            next.profiles[id] = nil
            next.profileOrder.removeAll { $0.jsEquals(id) }
            FileHandle.standardError.write(Data("SolaraStore: REFUSED disk replica reload profile \(id) with data id \(dataIdOf(profile)); its identity was not previously attached.\n".utf8))
          }
        }
      }
      try refusePendingProfileData(next, allowRecordedAliases: true)
      memory.replicaProfilesAttached = true
      set(next)
    case "applyState":
      guard !a.object(0).contains("live") else { throw CommandError("live facts require pageReport") }
      var next = state
      for (key, value) in a.object(0) where !Session.commandOnlySlices.contains(key) { try next.applySlice(key, value) }
      if a.object(0).contains("profiles") { try requireGeneratedProfileIdentities(next.profiles.map) }
      try refusePendingProfileData(next)
      next.ui.appDark = state.ui.appDark
      let remote = a[1]?["fromSync"]?.truthy ?? false
      if remote { memory.fromSyncDepth += 1 }
      defer { if remote { memory.fromSyncDepth -= 1 } }
      set(next)
    case "beginTransaction": beginTransaction()
    case "endTransaction": endTransaction()
    case "closeTransactions": closeTransactions()
    case "beginFromSync": memory.fromSyncDepth += 1
    case "endFromSync": memory.fromSyncDepth = max(0, memory.fromSyncDepth - 1)
    case "setAppDark": setAppDark(a.bool(0))
    case "setFind": setFind(try a.requireString(0), a.update(1))
    case "setSelection": setSelection(try a.requireString(0), a.strings(1))
    case "setSelectionAnchor": setSelectionAnchor(try a.requireString(0), try a.requireString(1))
    case "clickTab": clickTab(try a.requireString(0), try a.requireString(1), a.object(2))
    case "openPanel": openPanel(try a.requireString(0), a.string(1) ?? "", a[2])
    case "closePanel": closePanel(try a.requireString(0))
    case "setDownloadsOpen": setDownloadsOpen(try a.requireString(0), a.bool(1))
    default:
      throw CommandError("unknown command \(command.name)")
    }
  }
}
