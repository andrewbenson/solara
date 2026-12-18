#if DEBUG
import AppKit
import CoreFoundation
import Foundation
import SolaraCore
import SolaraModel
import SolaraProbes
import SolaraSettingsAdapter
import SolaraShell
import SolaraStore
import SolaraStoreAdapter
import SolaraUI

@MainActor
enum ProbeHostA {
  private static var simulatedUpdateMode: String?
  private static var dragObservation: (store: Store, listener: Int)?
  private static var dragObservationID: UUID?
  private static var dragSwitches: [[String: Any]] = []
  private static var panelExtensionIds: Set<String> = []

  static func dispatch(
    _ request: ProbeRequest,
    dataPath: String,
    checkGate: @escaping () throws -> Void,
    checkAction: (NSWindow) throws -> Void,
    begin: () -> Void,
    finish: @escaping ([String: Any]) -> Void,
    reply: ([String: Any]) -> Void
  ) throws -> Bool {
    func response(_ result: Any) -> [String: Any] {
      ["id": request.id, "protocol": 1, "result": result]
    }
    switch request.command {
    case "page.inspect":
      try checkGate()
      reply(response(try pageInspection(request, dataPath: dataPath, checkAction: checkAction)))
    case "sidebar.driver":
      try checkGate()
      reply(response(try sidebarDriver(request, checkAction: checkAction)))
    case "update.fixture":
      try checkGate()
      reply(response(try updateFixture(request, checkGate: checkGate, checkAction: checkAction)))
    case "workspace.commands":
      try checkGate()
      reply(response(try workspaceCommands(request, checkAction: checkAction)))
    case "quit.fixture":
      try checkGate()
      reply(response(try quitFixture(request, checkGate: checkGate)))
    case "layout.fixture":
      try checkGate()
      reply(response(try layoutFixture(request, checkAction: checkAction)))
    case "settings.fixtureClick":
      let args = request.args
      guard Set(args.keys) == ["x", "y"], let x = number(args["x"]), let y = number(args["y"]),
        SettingsRead.snapshot() != nil, let window = WindowHost.window(id: "settings"),
        let bounds = window.contentView?.bounds, x >= 0, y >= 0, x < bounds.width, y < bounds.height
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      begin()
      ShortcutRead.click(windowId: "settings", x: x, y: y, queued: true) { finish(response($0)) }
    case "dragCarry.fixture":
      try checkGate()
      reply(response(try dragCarryFixture(request)))
    case "sidePanel.fixture":
      try checkGate()
      reply(response(try sidePanelFixture(request, checkAction: checkAction)))
    case "sidePanel.extension":
      try checkGate()
      begin()
      Task { @MainActor in
        do {
          try checkGate()
          let result = try await sidePanelExtension(request, dataPath: dataPath)
          finish(response(result))
        } catch {
          finish(["id": request.id, "protocol": 1,
            "error": ["code": (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code]])
        }
      }
    case "extension.searchFixture":
      guard Set(request.args.keys) == ["action"], let action = request.args["action"] as? String,
        ["state", "install", "list", "enable", "disable", "uninstall"].contains(action)
      else { throw ProbeFailure.invalidArgument }
      try checkGate()
      let directory = dataPath + "/extension"
      if action == "install" {
        guard ProbeFiles.realPath(directory) == directory,
          isPageFixtureFile(directory + "/manifest.json", inside: dataPath)
        else { throw ProbeFailure.invalidArgument }
      }
      begin()
      Task { @MainActor in
        do {
          try checkGate()
          let result = try await PageInspectionProbe.extensionSearch(action, directory: directory)
          finish(response(result))
        } catch {
          let code = (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code
          finish(["id": request.id, "protocol": 1, "error": ["code": code]])
        }
      }
    default:
      return false
    }
    return true
  }

  private static func updateFixture(
    _ request: ProbeRequest,
    checkGate: @escaping () throws -> Void,
    checkAction: (NSWindow) throws -> Void
  ) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String, let window = WindowHost.window(id: "w1") else {
      throw ProbeFailure.notReady
    }
    let fields = Set(args.keys)
    let updater = AppUpdater.shared
    switch action {
    case "state":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      return ["menu": value(WindowDriver.restartToUpdateShown), "count": updater.simulatedInstallRequests]
    case "frame":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      return PagesRead.viewFrame(windowNumber: window.windowNumber, needle: "SidebarUpdatePill")
    case "simulate":
      guard fields == ["action", "mode"], let mode = args["mode"] as? String,
        ["count", "quit", "clear"].contains(mode) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      simulatedUpdateMode = mode == "clear" ? nil : mode
      updater.devSimulatePendingUpdate(version: simulatedUpdateMode == nil ? nil : "9.9.9", onInstall: mode)
      return ["applied": true]
    case "quitForUpdate":
      guard fields == ["action"], simulatedUpdateMode == "quit", updater.pendingUpdate?.version == "9.9.9"
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      Task { @MainActor in
        try await Task.sleep(for: .milliseconds(200))
        try checkGate()
        guard simulatedUpdateMode == "quit", updater.pendingUpdate?.version == "9.9.9" else { return }
        updater.installPendingUpdate(nil)
      }
      return ["queued": true]
    default:
      throw ProbeFailure.unsupported
    }
  }

  private static func dragCarryFixture(_ request: ProbeRequest) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String, args["windowId"] as? String == "w1",
      let store = NativeStoreHandle.store, let window = WindowHost.window(id: "w1")
    else { throw ProbeFailure.notReady }
    let keys = Set(args.keys)
    let command: String
    if action == "native" {
      guard keys == ["action", "windowId", "body"], let body = args["body"] as? String, body.utf8.count <= 1024
      else { throw ProbeFailure.invalidArgument }
      command = "dragCarry:native:" + body
    } else {
      guard keys == ["action", "windowId"], ["start", "read", "stop"].contains(action)
      else { throw ProbeFailure.invalidArgument }
      command = "dragCarry:" + action
    }
    if action == "start" || action == "stop" {
      if let observation = dragObservation { observation.store.unsubscribe(observation.listener) }
      dragObservation = nil
      dragObservationID = nil
    }
    if action == "start" {
      dragSwitches = []
      let observationID = UUID()
      dragObservationID = observationID
      let listener = store.subscribe { commit in
        guard let profile = commit.state.windows["w1"]?.profileId, let active = commit.state.activeTabId("w1") else { return }
        let time = Date().timeIntervalSince1970 * 1000
        Task { @MainActor in
          guard dragObservationID == observationID, dragSwitches.count < 256,
            dragSwitches.last?["profile"] as? String != profile || dragSwitches.last?["active"] as? String != active
          else { return }
          dragSwitches.append(["time": time, "profile": profile, "active": active])
        }
      }
      dragObservation = (store, listener)
    }
    let result = ACChromeWindowHost.devAction(command, window: window) ?? ""
    return ["result": result, "switches": action == "read" ? dragSwitches : []]
  }

  private static func sidePanelFixture(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> Any {
    let args = request.args
    guard Set(args.keys) == ["action", "windowId", "extensionId"], let action = args["action"] as? String,
      ["open", "close", "toggle", "read"].contains(action), let windowId = args["windowId"] as? String,
      let window = WindowHost.window(id: windowId) else { throw ProbeFailure.invalidArgument }
    let id = args["extensionId"] as? String
    if let id {
      guard panelExtensionIds.contains(id) || NativeStore.safeMode && id.range(of: "^[a-p]{32}$", options: .regularExpression) != nil
      else { throw ProbeFailure.invalidArgument }
    } else if ["open", "toggle"].contains(action) || !(args["extensionId"] is NSNull) {
      throw ProbeFailure.invalidArgument
    }
    if action != "read" { try checkAction(window) }
    return value(SidePanelRead.driverAction(action, windowId: windowId, extensionId: id))
  }

  private static func sidePanelExtension(_ request: ProbeRequest, dataPath: String) async throws -> Any {
    let args = request.args
    let keys = Set(args.keys)
    switch args["action"] as? String {
    case "install":
      guard keys == ["action", "fixture"], let fixture = args["fixture"] as? String,
        ["ext-a", "ext-b", "ext-c"].contains(fixture) else { throw ProbeFailure.invalidArgument }
      let directory = dataPath + "/" + fixture
      guard ProbeFiles.realPath(directory) == directory,
        isPageFixtureFile(directory + "/manifest.json", inside: dataPath) else { throw ProbeFailure.invalidArgument }
      let result = await SidePanelRead.installFixture(directory)
      if let id = result["id"] as? String { panelExtensionIds.insert(id) }
      return result
    case "refresh":
      guard keys == ["action"] else { throw ProbeFailure.invalidArgument }
      return ["ok": await SidePanelRead.refreshFixtures()]
    case "enable":
      guard keys == ["action", "id", "enabled"], let id = args["id"] as? String, panelExtensionIds.contains(id),
        let enabled = args["enabled"] as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID()
      else { throw ProbeFailure.invalidArgument }
      return ["ok": await SidePanelRead.enableFixture(id, enabled: enabled.boolValue)]
    default:
      throw ProbeFailure.unsupported
    }
  }

  private static func workspaceCommands(
    _ request: ProbeRequest,
    checkAction: (NSWindow) throws -> Void
  ) throws -> Any {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let fields = Set(args.keys)
    switch action {
    case "state":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      let state = store.state.stateJSON
      let names = ["windows", "tabs", "groups", "profiles", "profileOrder", "splits", "ui", "windowUi"]
      var view = JSONObject(names.compactMap { name in state[name].map { (name, $0) } })
      let settings = store.state.settings.values
      let keys = ["showFullUrl", "openLinksInLittleSolara", "allowJavaScriptFromAppleEvents", "appearance",
        "addressBar", "bookmarksBar", "tabLayout", "showSelectionSearch", "warnBeforeClosingTabGroup", "extensionSidePanelWidth"]
      view["settings"] = .object(JSONObject(keys.compactMap { name in settings[name].map { (name, $0) } }))
      view["safeMode"] = .bool(NativeStore.safeMode)
      return try JSONSerialization.jsonObject(with: Data(JSONValue.object(view).text().utf8))
    case "menuRows":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      guard let menu = NSApp.mainMenu?.items.first(where: { $0.title == "View" })?.submenu else { throw ProbeFailure.notReady }
      func rows(_ menu: NSMenu) -> [[String: Any]] {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        return menu.items.map { item in
          var row: [String: Any] = ["title": item.title, "checked": item.state == .on]
          if let submenu = item.submenu { row["items"] = rows(submenu) }
          return row
        }
      }
      return rows(menu)
    case "menu":
      let commands = ["toggleFullUrl", "toggleOpenLinksInLittleSolara", "toggleJavaScriptFromAppleEvents", "setAppearance",
        "toggleAddressBar", "toggleBookmarksBar", "setBookmarksBar", "downloads", "toggleTabLayout", "toggleSidebar",
        "focusNextPane", "focusPreviousPane", "closeWindow", "bookmarkAllTabs", "showOnboarding"]
      let argument = args["argument"] as? String
      guard fields == ["action", "command", "windowId", "argument"], let command = args["command"] as? String,
        commands.contains(command), let id = args["windowId"] as? String,
        args["argument"] is NSNull || argument.map({ $0.utf8.count <= 32 }) == true
      else { throw ProbeFailure.invalidArgument }
      if !id.isEmpty && id != "settings" {
        guard store.state.windows[id] != nil, let window = WindowHost.window(id: id) else { throw ProbeFailure.windowGone }
        try checkAction(window)
      } else if let id = store.state.ui.focusedWindowId, let window = WindowHost.window(id: id) {
        try checkAction(window)
      }
      return WindowDriver.dispatchMenu(command, argument: argument, windowId: id)
    default:
      throw ProbeFailure.unsupported
    }
  }

  private static func quitFixture(_ request: ProbeRequest, checkGate: @escaping () throws -> Void) throws -> Any {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let fields = Set(args.keys)
    switch action {
    case "state":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      let state = store.state.stateJSON
      let view: JSONObject = ["downloads": state["downloads"] ?? [], "tabs": state["tabs"] ?? [:],
        "live": state["live"] ?? [:], "settings": ["searchEngine": store.state.settings["searchEngine"] ?? .null]]
      return try JSONSerialization.jsonObject(with: Data(JSONValue.object(view).text().utf8))
    case "cancelDownloadQuit", "approveDownloadQuit", "holdQuitSaveRecovery", "quitState":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      return WindowDriver.lifecycle(action)
    case "holdReports":
      guard fields == ["action"], store.state.tabs["a"] != nil else { throw ProbeFailure.invalidArgument }
      return ["requested": QuitDriver.holdPageReports(tabId: "a", milliseconds: 1500)]
    case "request":
      guard fields == ["action", "source"], let source = args["source"] as? String, ["menu", "key"].contains(source),
        let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { menu in
          menu.items.contains { $0.action.map(NSStringFromSelector) == "quit:" }
        }),
        let index = menu.items.firstIndex(where: { $0.action.map(NSStringFromSelector) == "quit:" }),
        let window = WindowHost.window(id: "w1") else { throw ProbeFailure.invalidArgument }
      let item = menu.items[index]
      let key = item.keyEquivalent
      guard key == "q" else { throw ProbeFailure.notReady }
      if source == "menu" {
        menu.performActionForItem(at: index)
        return ["requested": true, "key": key]
      }
      guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 12)
      else { throw ProbeFailure.notReady }
      return ["requested": NSApp.mainMenu?.performKeyEquivalent(with: event) == true]
    case "blockSaveFixture":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("updateSettings", [["searchEngine": "duckduckgo"]]), origin: .native)
      return ["applied": true]
    case "writeDocuments":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      try DocumentStore.write("sync.json", #"{"quitTest":"sync"}"#)
      try DocumentStore.write("history.json", #"{"quitTest":"history"}"#)
      return ["applied": true]
    case "waitForQuitSave", "discardQuitSave":
      let download: JSONValue?
      if action == "discardQuitSave" {
        guard fields == ["action", "id", "url", "startTime"], let id = args["id"] as? String,
          UUID(uuidString: id) != nil, let url = args["url"] as? String, let address = URLComponents(string: url),
          address.scheme == "http", address.host == "127.0.0.1", address.port != nil, address.path == "/",
          address.user == nil, address.password == nil, let start = number(args["startTime"])
        else { throw ProbeFailure.invalidArgument }
        download = ["id": .string(id), "state": "finished", "url": .string(url), "profile": "", "startTime": .number(start)]
      } else {
        guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
        download = nil
      }
      Task { @MainActor in
        try await Task.sleep(for: .milliseconds(100))
        try checkGate()
        if let download {
          _ = try store.dispatch([Command("updateSettings", [["searchEngine": "brave"]]),
            Command("upsertDownload", [download])], origin: .native)
        }
        _ = WindowDriver.lifecycle(action == "waitForQuitSave" ? action : "quitWithoutSaving")
      }
      return ["queued": true]
    default:
      throw ProbeFailure.unsupported
    }
  }

  private static func layoutFixture(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> Any {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let fields = Set(args.keys).subtracting(["action"])
    switch action {
    case "registrations":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return WindowFixtureProbe.pageRegistrations()
    case "nativeWork":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return NativeWorkCounters.snapshot()
    case "inventory":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return WindowDriver.lifecycle("inventory")
    default:
      break
    }
    guard let id = args["windowId"] as? String, !id.isEmpty, id.utf8.count <= 128 else { throw ProbeFailure.invalidArgument }
    let keys = fields.subtracting(["windowId"])
    if action == "generation" {
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      return ["generation": WindowFixtureProbe.generation(id), "present": store.state.windows[id] != nil]
    }
    guard let model = store.state.windows[id], let window = WindowHost.window(id: id) else { throw ProbeFailure.windowGone }
    if action == "describe" {
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      guard let layout = WindowFixtureProbe.presentation(id) else { throw ProbeFailure.notReady }
      return layout
    }
    if action == "confirmSheet" {
      guard keys == ["sheetWindow"], let sheet = window.attachedSheet,
        args["sheetWindow"] as? Int == sheet.windowNumber else { throw ProbeFailure.notReady }
      _ = ACChromeWindowHost.devAction("keys:0:\u{d}:36", window: sheet)
      return ["delivered": true]
    }
    try checkAction(window)
    switch action {
    case "profileForm":
      if keys.isEmpty {
        WindowFixtureProbe.openProfileForm(id, store: store)
      } else {
        guard keys == ["staleShare"], args["staleShare"] as? Bool == true,
          store.state.profiles["p-retired"] != nil else { throw ProbeFailure.invalidArgument }
        WindowFixtureProbe.openProfileForm(id, store: store, name: "Shared After Delete", shareWith: "p-retired")
      }
    case "splitGeometry":
      guard keys == ["splitId", "sizes"], let splitId = args["splitId"] as? String,
        let split = store.state.splits[splitId], split.tabIds.allSatisfy(model.tabIds.contains),
        let raw = args["sizes"] as? [Any], raw.count == 2,
        let first = number(raw[0]), let second = number(raw[1]), first > 0, second > 0, abs(first + second - 1) < 0.0001
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch([Command("updateSplit", [.string(splitId), ["sizes": .array([.number(first), .number(second)])]]),
        Command("toggleSplitOrientation", [.string(splitId)])], origin: .native)
    case "settings":
      guard keys == ["settings"], let raw = args["settings"] as? [String: Any], !raw.isEmpty,
        Set(raw.keys).isSubset(of: ["sidebarIconsOnly", "tabLayout", "addressBar", "hideToolbarWhileScrolling", "bookmarksBar", "extensionSidePanelWidth"])
      else { throw ProbeFailure.invalidArgument }
      let settings = try JSONValue.parse(String(decoding: JSONSerialization.data(withJSONObject: raw), as: UTF8.self))
      for key in ["sidebarIconsOnly", "hideToolbarWhileScrolling"] where raw[key] != nil {
        guard settings[key]?.bool != nil else { throw ProbeFailure.invalidArgument }
      }
      if raw["tabLayout"] != nil, !["sidebar", "top"].contains(settings["tabLayout"]?.string ?? "") { throw ProbeFailure.invalidArgument }
      if raw["addressBar"] != nil, !["sidebar", "toolbar"].contains(settings["addressBar"]?.string ?? "") { throw ProbeFailure.invalidArgument }
      if raw["bookmarksBar"] != nil, settings["bookmarksBar"]?.string != "always" { throw ProbeFailure.invalidArgument }
      if raw["extensionSidePanelWidth"] != nil, settings["extensionSidePanelWidth"]?.number != 360 { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("updateSettings", [settings]), origin: .native)
    case "toggleSidebar":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("toggleSidebar", [.string(id)]), origin: .native)
    case "stripPeek":
      guard keys == ["visible"], let visible = args["visible"] as? NSNumber,
        CFGetTypeID(visible) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      WindowFixtureProbe.stripPeek(id, visible: visible.boolValue)
    case "focusPage":
      guard keys == ["tabId"], let tabId = args["tabId"] as? String,
        store.state.activeTabId(id) == tabId || store.state.peeks[id]?.tabId == tabId
      else { throw ProbeFailure.invalidArgument }
      return ["focused": WindowFixtureProbe.focusPage(tabId)]
    case "fullscreenState":
      guard keys.isEmpty, let state = ACChromeWindowHost.devAction("fullScreen", window: window)
      else { throw ProbeFailure.notReady }
      return try JSONSerialization.jsonObject(with: Data(state.utf8))
    case "simulateSpaces":
      guard keys == ["entered"], let entered = args["entered"] as? NSNumber,
        CFGetTypeID(entered) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      _ = ACChromeWindowHost.devAction("fakeFullScreen:\(entered.boolValue ? 1 : 0):1200", window: window)
    case "resize":
      guard keys == ["wide"], let wide = args["wide"] as? NSNumber,
        CFGetTypeID(wide) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      let width = wide.boolValue ? 1280 : 1140
      _ = try store.dispatch(Command("setWindowFrame", [.string(id), [80, 80, .number(Double(width)), 780]]), origin: .native)
    case "openPeek":
      guard keys == ["tabId", "url"], let tabId = args["tabId"] as? String, model.tabIds.contains(tabId),
        let url = args["url"] as? String, let address = URLComponents(string: url), address.scheme == "http",
        address.host == "127.0.0.1", address.port != nil, address.path == "/peek", address.user == nil, address.password == nil
      else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("openPeek", [.string(tabId), .string(url)]), origin: .native)
      return ["id": value(result.result?.string)]
    case "closePeek":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("closePeek", [.string(id)]), origin: .native)
    case "openPanel", "closePanel":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command(action, [.string(id)]), origin: .native)
    case "closeFields":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      let find = model.tabIds.map { Command("setFind", [.string($0), ["open": false]]) }
      _ = try store.dispatch([Command("closePanel", [.string(id)])] + find, origin: .native)
    case "closeButton":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      _ = ACChromeWindowHost.devAction("close-button", window: window)
    case "reopen":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      return WindowDriver.lifecycle("dock", foregroundPolicy: true)
    case "create":
      guard keys.isEmpty, store.state.windows.count == 1 else { throw ProbeFailure.invalidArgument }
      let previous = store.state
      let created = try store.dispatch(Command("createWindow", [["background": true, "url": "about:blank"]]), origin: .native)
      WindowFixtureProbe.materialize(before: previous, after: store.state)
      return ["id": value(created.result?.string)]
    case "createPanelRefusalWindow":
      guard keys == ["kind", "url"], let kind = args["kind"] as? String, ["private", "little"].contains(kind),
        let url = args["url"] as? String, let address = URLComponents(string: url),
        address.scheme == "http", address.host == "127.0.0.1", address.port != nil, address.path == "/" + kind,
        address.user == nil, address.password == nil else { throw ProbeFailure.invalidArgument }
      let previous = store.state
      let options: JSONValue = ["incognito": .bool(kind == "private"), "small": .bool(kind == "little"), "url": .string(url)]
      let created = try store.dispatch(Command("createWindow", [options]), origin: .native)
      WindowFixtureProbe.materialize(before: previous, after: store.state)
      return ["id": value(created.result?.string)]
    default:
      throw ProbeFailure.unsupported
    }
    return ["applied": true]
  }

  private static func pageInspection(_ request: ProbeRequest, dataPath: String, checkAction: (NSWindow) throws -> Void) throws -> Any {
    let args = request.args
    guard let action = args["action"] as? String else { throw ProbeFailure.invalidArgument }
    let keys = Set(args.keys).subtracting(["action"])
    if action == "popups" || action == "popup" {
      if action == "popups" {
        guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
        let native = NSApp.windows.compactMap { window -> Int? in
          guard window.windowNumber > 0,
            ACChromeWindowHost.devAction("popupPage", window: window)?.hasPrefix("{") == true
          else { return nil }
          return window.windowNumber
        }
        return ["windows": native]
      }
      guard keys == ["number"], let number = args["number"] as? Int, number > 0,
        let window = NSApp.window(withWindowNumber: number),
        let page = ACChromeWindowHost.devAction("popupPage", window: window), page.hasPrefix("{")
      else { throw ProbeFailure.windowGone }
      try checkAction(window)
      let pixels = ACChromeWindowHost.devAction("popupPixels", window: window) ?? "{}"
      return ["page": try JSONSerialization.jsonObject(with: Data(page.utf8)),
        "pixels": try JSONSerialization.jsonObject(with: Data(pixels.utf8))]
    }
    let required: [String: Set<String>] = [
      "anchors": [], "split": ["tabs"], "separate": [], "fullscreen": ["tabId", "entered"],
      "downloads": [], "downloadHover": [], "hoverSweep": ["area"], "seedDownloads": [], "downloadsOpen": ["open"],
      "addressBar": ["placement"], "rightClick": ["x", "y"], "tour": [],
    ]
    guard required[action] == keys.subtracting(["windowId"]),
      let id = args["windowId"] as? String, let store = NativeStoreHandle.store,
      let model = store.state.windows[id], let window = WindowHost.window(id: id)
    else { throw ProbeFailure.invalidArgument }
    switch action {
    case "anchors": return PageInspectionProbe.anchors(id)
    case "downloads": return Self.value(PageInspectionProbe.downloads(id))
    default: try checkAction(window)
    }
    switch action {
    case "split":
      guard let tabs = args["tabs"] as? [String], tabs.count == 2, Set(tabs).count == 2,
        tabs.allSatisfy(model.tabIds.contains) else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("createSplit", [JSONValue(tabs)]), origin: .native)
      _ = try store.dispatch(Command("activate", [.string(tabs[0])]), origin: .native)
      return ["id": Self.value(result.result?.string)]
    case "separate":
      guard let split = Splits.splitOf(store.state, store.state.activeTabId(id)) else { throw ProbeFailure.notReady }
      _ = try store.dispatch(Command("separateSplit", [.string(split.id)]), origin: .native)
      return ["separated": true]
    case "fullscreen":
      guard let tabId = args["tabId"] as? String, model.tabIds.contains(tabId), let entered = args["entered"] as? NSNumber,
        CFGetTypeID(entered) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      return ["accepted": PageInspectionProbe.fullscreen(tabId, entered.boolValue)]
    case "downloadHover": return try PageInspectionProbe.downloadHoverShifts()
    case "hoverSweep":
      guard let area = args["area"] as? String, ["sidebar", "topStrip"].contains(area)
      else { throw ProbeFailure.invalidArgument }
      guard let result = try PageInspectionProbe.hoverSweep(id, area: area) else { throw ProbeFailure.notReady }
      return result
    case "seedDownloads":
      for (index, name) in ["one.zip", "two.pdf"].enumerated() {
        let path = dataPath + "/" + name
        guard Self.isPageFixtureFile(path, inside: dataPath) else { throw ProbeFailure.invalidArgument }
        let record: JSONValue = ["id": .string("dl-\(index)"), "url": .string("https://example.com/\(index)"),
          "filename": .string(name), "path": .string(path), "state": "finished", "paused": false,
          "received": 10, "total": 10, "speed": 0, "mimeType": "application/zip"]
        _ = try store.dispatch(Command("upsertDownload", [record]), origin: .native)
      }
      return ["seeded": true]
    case "downloadsOpen":
      guard let open = args["open"] as? NSNumber, CFGetTypeID(open) == CFBooleanGetTypeID()
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("setDownloadsOpen", [.string(id), .bool(open.boolValue)]), origin: .native)
      return ["applied": true]
    case "addressBar":
      guard let placement = args["placement"] as? String, ["toolbar", "sidebar"].contains(placement)
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("updateSettings", [["addressBar": .string(placement)]]), origin: .native)
      return ["applied": true]
    case "rightClick":
      guard let x = Self.number(args["x"]), let y = Self.number(args["y"]), let bounds = window.contentView?.superview?.bounds,
        x >= 0, y >= 0, x < bounds.width, y < bounds.height else { throw ProbeFailure.invalidArgument }
      let response = ACChromeWindowHost.devAction("click:\(x),\(y),right", window: window) ?? ""
      return ["delivered": !response.isEmpty]
    case "tour": return ["started": PageInspectionProbe.tour(id)]
    default: throw ProbeFailure.unsupported
    }
  }

  private static func isPageFixtureFile(_ path: String, inside root: String) -> Bool {
    ProbeFiles.realPath(path) == path && path.hasPrefix(root + "/") &&
      (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeRegular
  }


  private static func sidebarDriver(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String else { throw ProbeFailure.invalidArgument }
    let fields: [String: Set<String>] = [
      "realization": [], "motion": [], "startDragProbe": [], "bulk": ["operation"], "pointer": ["x", "y"],
      "group": ["name"], "card": ["groupId"], "select": ["active", "selection"],
      "pinTile": ["tabId"], "pins": [], "pinPalette": [], "edge": ["x", "y"], "edgeActive": ["active"],
      "createWindow": [], "closeWindow": [], "closeSidebar": [], "edgeStats": ["reset"],
      "simulateActiveClicks": [], "hit": ["x", "y"], "firstMouse": ["x", "y"], "accessibility": ["x", "y"], "mouse": ["x", "y", "event", "count"],
      "fileDrag": ["x", "y", "phase", "url"], "contextMenu": ["x", "y", "choice"],
      "groupCounters": [], "createGroup": ["name", "tabIds"], "folderFixture": ["batch"], "openFixtureTab": ["name"],
    ]
    let keys = Set(args.keys).subtracting(["action", "windowId"])
    guard fields[action] == keys, let id = args["windowId"] as? String,
      let store = NativeStoreHandle.store else { throw ProbeFailure.invalidArgument }
    let before = store.state
    if action == "edgeStats" {
      guard let flag = args["reset"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      return SidebarEdgeDriverRead.stats(reset: flag.boolValue)
    }
    guard let model = before.windows[id], let window = WindowHost.window(id: id) else { throw ProbeFailure.windowGone }
    func tab(_ candidate: Any?) throws -> String {
      guard let tabId = candidate as? String, model.tabIds.contains(tabId) else { throw ProbeFailure.tabGone }
      return tabId
    }
    switch action {
    case "realization":
      guard let data = SidebarDriverProbe.realization(id) else { throw ProbeFailure.notReady }
      return data
    case "motion":
      guard let data = try SidebarDriverProbe.motion(id) else { throw ProbeFailure.notReady }
      let list = model.tabIds
      let rows = list.map { ["id": $0, "f": Self.value(SidebarRefusalProbe.row(windowId: id, id: $0))] }
      return ["list": list, "rows": rows, "motion": data]
    case "pins":
      return ["rows": model.tabIds.filter { before.tabs[$0]?.pinned == true && before.tabs[$0]?.pinnedAsRow == true },
        "pinned": model.tabIds.filter { before.tabs[$0]?.pinned == true },
        "list": model.tabIds.filter { before.tabs[$0]?.pinned == false },
        "group": Self.value(before.groups["g"]?.tabIds), "active": Self.value(before.activeTabId(id)),
        "selection": before.selection[id]?.ids ?? []]
    case "groupCounters":
      return ["actions": SidebarDriverProbe.groupActions, "menus": SidebarDriverProbe.groupMenus]
    default: try checkAction(window)
    }
    switch action {
    case "simulateActiveClicks":
      _ = ACChromeWindowHost.devAction("fakeActiveClicks", window: window)
    case "startDragProbe":
      guard SidebarDriverProbe.startDragProbe(id) else { throw ProbeFailure.notReady }
    case "hit", "firstMouse", "accessibility", "mouse", "fileDrag", "contextMenu":
      guard let x = Self.number(args["x"]), let y = Self.number(args["y"]), let bounds = window.contentView?.superview?.bounds,
        x >= 0, y >= 0, x < bounds.width, y < bounds.height else { throw ProbeFailure.invalidArgument }
      switch action {
      case "hit":
        return ["hit": ACChromeWindowHost.devAction("hit:\(x),\(y)", window: window) ?? ""]
      case "firstMouse":
        guard Set(args.keys) == ["action", "windowId", "x", "y"] else { throw ProbeFailure.invalidArgument }
        return ["result": ACChromeWindowHost.devAction("firstMouse:\(x),\(y)", window: window) ?? ""]
      case "accessibility":
        return ["label": ACChromeWindowHost.devAction("ax:\(x),\(y)", window: window) ?? ""]
      case "mouse":
        guard let event = args["event"] as? String, ["moved", "down", "dragged", "up"].contains(event),
          let count = args["count"] as? Int, (1...2).contains(count) else { throw ProbeFailure.invalidArgument }
        return ["result": ACChromeWindowHost.devAction("mouse:\(event):\(x),\(y),\(count)", window: window) ?? ""]
      case "fileDrag":
        guard let phase = args["phase"] as? String, ["move", "drop"].contains(phase),
          args["url"] is NSNull || ["https://example.com/refused-drop", "https://example.com/safe-mode-drop"].contains(args["url"] as? String ?? "")
        else { throw ProbeFailure.invalidArgument }
        let payload = (args["url"] as? String).map { ["urls": [$0]] } ?? [:]
        return ["result": FileDragRead.perform(windowId: id, action: phase, x: x, y: y, payload: payload)]
      default:
        let choice = args["choice"] as? String
        guard args["choice"] is NSNull || choice.map(["collapse", "ungroup"].contains) == true
        else { throw ProbeFailure.invalidArgument }
        let result = ContextMenuProbe.capture(choice: choice) {
          let point = NSPoint(x: x, y: bounds.height - y)
          for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
              context: nil, eventNumber: 0, clickCount: 1, pressure: type == .rightMouseDown ? 1 : 0)
            else { return false }
            window.sendEvent(event)
          }
          return true
        }
        return result ?? [:]
      }
    case "folderFixture":
      guard Set(args.keys) == ["action", "windowId", "batch"],
        let batch = args["batch"] as? String, ["first", "second"].contains(batch),
        NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen else { throw ProbeFailure.invalidArgument }
      var ids: [String] = []
      for name in (batch == "first" ? ["one", "two", "three"] : ["four", "five", "six"]) {
        let url = "data:text/html,<title>\(name)</title>\(name)"
        let tab = try store.dispatch(Command("newTab", [.string(id), ["url": .string(url), "background": true]]), origin: .native)
        guard let tabId = tab.result?.string else { throw ProbeFailure.notReady }
        ids.append(tabId)
      }
      _ = try store.dispatch(Command("pinTabs", [JSONValue(ids), true]), origin: .native)
      let result = try store.dispatch(Command("newTileFolder", [JSONValue(ids)]), origin: .native)
      guard let folderId = result.result?.string else { throw ProbeFailure.notReady }
      return ["ids": ids, "folderId": folderId]
    case "openFixtureTab":
      guard let name = args["name"] as? String, ["a", "b", "c", "d"].contains(name),
        NativeStore.safeMode else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("newTab", [.string(id),
        ["url": .string("data:text/html,<title>\(name)</title>\(name)"), "background": true]]), origin: .native)
      return ["id": value(result.result?.string)]
    case "createGroup":
      guard let name = args["name"] as? String, ["Work", "Menu"].contains(name),
        let ids = args["tabIds"] as? [String], ids.count == 2, Set(ids).count == 2,
        ids.allSatisfy(model.tabIds.contains) else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("createGroup", [JSONValue(ids), ["name": .string(name)]]), origin: .native)
      return ["id": value(result.result?.string)]
    case "bulk":
      let commands: [Command]
      switch args["operation"] as? String {
      case "duplicate":
        commands = model.tabIds.dropFirst(2).prefix(8).map { Command("duplicateTab", [.string($0)]) }
      case "open":
        commands = (0..<8).map { index in
          Command("newTab", [.string(id), ["url": .string("https://example.com/?new\(index)"), "background": true]])
        }
      case "close":
        commands = model.tabIds.dropFirst(3).prefix(12).enumerated().compactMap { index, tab in
          index % 2 == 0 ? Command("closeTab", [.string(tab)]) : nil
        }
      default: throw ProbeFailure.invalidArgument
      }
      _ = try store.dispatch(commands, origin: .native)
    case "pointer", "edge":
      if action == "edge", args["x"] is NSNull, args["y"] is NSNull {
        SidebarEdgeDriverRead.pointer(window: window, point: nil)
        break
      }
      guard let x = Self.number(args["x"]), let y = Self.number(args["y"]),
        x >= -24, x <= window.frame.width + 24, y >= 0, y < window.frame.height else { throw ProbeFailure.invalidArgument }
      if action == "edge" {
        SidebarEdgeDriverRead.pointer(window: window, point: NSPoint(x: x, y: y))
      } else if !SidebarDriverProbe.pointer(window, x: x, y: y) {
        throw ProbeFailure.notReady
      }
    case "edgeActive":
      if args["active"] is NSNull {
        SidebarEdgeDriverRead.active(nil)
      } else {
        guard let flag = args["active"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID()
        else { throw ProbeFailure.invalidArgument }
        SidebarEdgeDriverRead.active(flag.boolValue)
      }
    case "group":
      guard let name = args["name"] as? String, ["Group", "Another group"].contains(name),
        ["a", "b", "c"].allSatisfy(model.tabIds.contains) else { throw ProbeFailure.invalidArgument }
      SidebarDriverProbe.groupCard(id, group: nil)
      let result = try store.dispatch(Command("createGroup", [["a", "b", "c"], ["name": .string(name)]]), origin: .native)
      guard let group = result.result?.string, !group.isEmpty else { throw ProbeFailure.notReady }
      _ = try store.dispatch(Command("updateGroup", [.string(group), ["collapsed": true]]), origin: .native)
      return ["id": group]
    case "card":
      guard let group = args["groupId"] as? String, before.groups[group]?.windowId == id else { throw ProbeFailure.invalidArgument }
      SidebarDriverProbe.groupCard(id, group: group)
    case "select":
      let active = try tab(args["active"])
      guard let members = args["selection"] as? [String], members.allSatisfy(model.tabIds.contains)
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch([Command("activate", [.string(active)]), Command("setSelection", [.string(id), JSONValue(members)])], origin: .native)
    case "pinTile":
      let member = try tab(args["tabId"])
      _ = try store.dispatch(Command("pinTabs", [[.string(member)], true]), origin: .native)
    case "pinPalette": return ["handled": SidebarDriverProbe.pinFromPalette(id)]
    case "closeSidebar":
      if model.sidebarOpen { _ = try store.dispatch(Command("toggleSidebar", [.string(id)]), origin: .native) }
    case "createWindow":
      guard before.windows.count == 1 else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("createWindow", [["frame": [160, 120, 1000, 700], "background": true]]), origin: .native)
      SidebarDriverProbe.materialize(before: before, after: store.state)
      return ["id": Self.value(result.result?.string)]
    case "closeWindow":
      guard before.windows.count >= 2 else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("closeWindow", [.string(id)]), origin: .native)
      SidebarDriverProbe.materialize(before: before, after: store.state)
    default: throw ProbeFailure.unsupported
    }
    return ["applied": true]
  }


  private static func value(_ optional: Any?) -> Any { optional ?? NSNull() }

  private static func number(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
    return number.doubleValue
  }
}
#endif
