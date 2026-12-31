#if DEBUG && SOLARA_PROBES
import AppKit
import os
@testable import SolaraCore
import SolaraModel
import SolaraEngine
@testable import SolaraSync
import SolaraProbes
@testable import SolaraShell
import SolaraStore
@testable import SolaraStoreAdapter
@testable import SolaraUI
@testable import SolaraSettingsAdapter

@MainActor
enum ProbeHostB {
  private static var changeWatch: (store: Store, token: Int, history: OSAllocatedUnfairLock<[Patch]>)?
  private static weak var shortcutSheet: NSWindow?
  private static var crxResult: [String: Any]?
  private static var faviconResult: [String: Any]?
  private static var capturedEvents: [[Any]]?
  private static var eventsInstalled = false
  private static var notificationSurvivor: [String: Any]?
  private static var profileResult: [String: Any] = [:]
  private static var savedPasteboard: [NSPasteboardItem]?
  private static let heroIds = NSMapTable<NSView, NSString>.weakToStrongObjects()

  static func dispatch(_ request: ProbeRequest, checkGate: @escaping () throws -> Void,
    checkAction: @escaping (NSWindow) throws -> Void, reply: @escaping ([String: Any]) -> Void) {
    Task { @MainActor in
      do {
        try checkGate()
        let result = try await run(request, checkAction: checkAction)
        try checkGate()
        if request.args["largeResult"] as? Bool == true {
          let data = try JSONSerialization.data(withJSONObject: result)
          if data.count > 60_000 {
            guard data.count <= 32 * 1024 * 1024, let root = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"],
              UUID(uuidString: request.id) != nil else { throw ProbeFailure.oversized }
            let file = URL(fileURLWithPath: root).appendingPathComponent("probe-result-" + request.id + ".json")
            try data.write(to: file, options: .withoutOverwriting)
            reply(["id": request.id, "protocol": 1, "result": ["resultFile": request.id]])
            return
          }
        }
        reply(["id": request.id, "protocol": 1, "result": result])
      } catch {
        reply(["id": request.id, "protocol": 1, "error": ["code": (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code]])
      }
    }
  }

  private static func run(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) async throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String else { throw ProbeFailure.invalidArgument }
    guard let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    if action == "poolStatus" {
      let pool = TabPoolHost.shared
      return ["available": TabPoolHost.available, "ids": pool.devPageIds(), "closing": pool.devClosingWindows(),
        "live": pool.livePages(), "created": pool.probeCreated, "gone": pool.probeGone]
    }
    if action == "dismissFilterLists" {
      guard let model = NativeSettingsWindow.makeContext()?.panes[.privacy] as? PrivacyPaneModel,
        case .filterLists? = model.sheet else { throw ProbeFailure.notReady }
      model.sheet = nil
      return ["dismissed": true]
    }
    if action == "backgroundInstance" { return ["hidden": ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1"] }
    if action == "fixtureNotification" {
      switch args["operation"] as? String {
      case "authorization":
        guard let body = args["payload"] as? [String: Any] else { throw ProbeFailure.invalidArgument }
        return ["value": NotificationHub.shared.debugAuthorization(body)]
      case "request":
        notificationSurvivor = nil
        NotificationHub.shared.requestPermission { granted in notificationSurvivor = ["settled": true, "granted": granted] }
        return ["value": true]
      case "survivor": return ["value": notificationSurvivor as Any? ?? NSNull()]
      case "reset":
        notificationSurvivor = nil
        return ["value": true]
      case "post":
        return await withCheckedContinuation { reply in
          NotificationHub.shared.post(["id": "notification-quit-live", "title": "App quit removal", "body": "native app namespace", "silent": true]) {
            reply.resume(returning: ["value": $0 as Any? ?? NSNull()])
          }
        }
      case "restore":
        guard let value = args["envelope"] as? [String: Any] else { throw ProbeFailure.invalidArgument }
        return ["value": NotificationHub.shared.debugRestorePrior(value)]
      case "respond":
        guard let id = args["id"] as? String, let identifier = args["identifier"] as? String else { throw ProbeFailure.invalidArgument }
        return await withCheckedContinuation { reply in
          NotificationHub.shared.debugRespond(id, identifier: identifier) { reply.resume(returning: ["value": $0]) }
        }
      default: throw ProbeFailure.invalidArgument
      }
    }
    if action == "engineFixture" {
      guard let method = args["method"] as? String, let input = args["arguments"] as? [Any] else { throw ProbeFailure.invalidArgument }
      switch method {
      case "tabStrips":
        var snapshot = SolaraCoreTabStrip.allStrips
        guard let strips = snapshot["strips"] as? [[String: Any]] else { throw ProbeFailure.notReady }
        snapshot["strips"] = strips.map { strip in
          var result = strip
          if let number = strip["window"] as? Int {
            result["appWindow"] = store.state.windows.keys.first { WindowHost.window(id: $0)?.windowNumber == number }
          }
          return result
        }
        return ["value": snapshot]
      case "engineInfo": return ["value": SolaraCoreHost.engineInfo]
      case "chromeWindows": return ["value": SolaraCoreHost.chromeWindows]
      case "devWindow":
        guard let number = input.first as? Int, let window = NSApp.window(withWindowNumber: number), input.count == 2,
          let command = input.last as? String,
          command.range(of: #"^(fakeAppActive:[01]|fakeSpace:(here|away|otherDisplay|overview|locked|asleep|off)|fakeOcclusion:(visible|occluded|off)|fakeFullScreen(Ms|OcclusionMs)?:-?[0-9]+|fullScreen|fullScreenProbe(:[0-9]{1,5})?|pageCover:[01]|winfo|responder|fakeActiveClicks|cover|uncover|children|lights|close-button|alertSheets:[01]|mouse:(down|up|dragged):-?[0-9.]+,-?[0-9.]+(,1)?|(click|hit):-?[0-9.]+,-?[0-9.]+|keys:0:(\x1b:53|\r:36| :49)|postNotification:window:NSWindowDid(Move|Resize|ChangeOcclusionState)Notification)$"#, options: .regularExpression) != nil
        else { throw ProbeFailure.invalidArgument }
        let popups = SolaraCoreHost.engineInfo["popupOrigins"] as? [[String: Any]] ?? []
        let permissionInput = popups.contains { popup in
          guard let request = popup["permission"] as? [String: Any],
            let sheet = request["sheetWindow"] as? Int, let parent = popup["window"] as? Int,
            NSApp.window(withWindowNumber: parent)?.attachedSheet?.windowNumber == sheet else { return false }
          return (number == sheet && (command.hasPrefix("keys:") || command.hasPrefix("click:") || command == "responder"))
            || (number == parent && command.hasPrefix("postNotification:window:"))
        }
        if !permissionInput { try checkAction(window) }
        return ["value": ACChromeWindowHost.devAction(command, window: window) ?? ""]
      case "devFocusPage", "devEvents", "devWindowNumber":
        guard let id = input.first as? Int, let browser = Int32(exactly: id), browser != 0 else { throw ProbeFailure.invalidArgument }
        if method == "devEvents" { return ["value": SolaraCoreWebView.devEvents(browserId: browser)] }
        if method == "devWindowNumber" { return ["value": SolaraCoreWebView.devWindowNumber(browserId: browser)] }
        _ = SolaraCoreWebView.devFocusPage(browserId: browser)
        return ["value": true]
      default: return ["value": try await AcceptanceEngine.call(method, input)]
      }
    }
    if action == "browserServices" {
      guard let operation = args["operation"] as? String, let urls = args["urls"] as? [String],
        urls.allSatisfy({ $0.hasPrefix("file:///solara-") && !$0.contains("..") }) else { throw ProbeFailure.invalidArgument }
      return ["events": NativeBrowserServiceCommands.probe(operation, urls: urls)]
    }
    if action == "openFileWithoutWindow" {
      guard store.state.windows.isEmpty else { throw ProbeFailure.invalidArgument }
      return ["ok": NativeWorkspaceCommands.perform("openFile", windowId: nil)]
    }
    if action == "shellWindowIds" { return ["ids": Array(WindowManager.shared.windows.keys)] }
    if action == "workspaceSnapshot" {
      guard NativeStore.shared != nil && !NativeStoreHandle.frozen else { throw ProbeFailure.notReady }
      if args["trackChanges"] as? Bool == true {
        if let old = changeWatch { old.store.unsubscribe(old.token) }
        let history = OSAllocatedUnfairLock(initialState: [Patch]())
        let token = store.subscribe { commit in
          guard !commit.changes.isEmpty else { return }
          history.withLock { if $0.count < 2048 { $0.append(commit.patch) } }
        }
        changeWatch = (store, token, history)
      }
      let (rev, state) = store.snapshot
      return ["rev": rev, "data": try JSONSerialization.jsonObject(with: Data(JSONValue.object(state.stateJSON).text().utf8))]
    }
    guard let windowId = args["windowId"] as? String, store.state.windows[windowId] != nil,
      let window = WindowHost.window(id: windowId) else { throw ProbeFailure.windowGone }
    switch action {
    case "extensionInstall", "extensionUninstall", "extensionRefresh", "extensionCatalog", "extensionPopup",
      "extensionOpen", "extensionPin", "extensionClose", "extensionSidePanel", "extensionDismiss",
      "extensionMenu", "extensionToolbar", "extensionSidebar", "extensionSidebarLayout",
      "fakeActiveClicks", "windowMouse", "pageEngine", "togglePageEngine", "castToggle",
      "infoPopoverPress", "dismissPopupNavigation", "syncMenu":
      return try await extensions(action, args: args, windowId: windowId, window: window, store: store, checkAction: checkAction)
    case "pointer", "hit":
      return try pointerControl(action, args: args, windowId: windowId, window: window, checkAction: checkAction)
    case "sidebarColumn", "sidebarLayout", "sidebarChromeState", "sidebarWidth", "sidebarAddress",
      "sidebarAppearance", "sidebarIcons", "sidebarProfileIcon", "sidebarOverflowProfiles", "sidebarDownload", "sidebarScrollGesture",
      "sidebarDragWindow", "sidebarDragToWindow", "sidebarLinkDrop":
      return try await sidebarChrome(action, args: args, windowId: windowId, window: window, store: store, checkAction: checkAction)
    case "privateFixtureWindow":
      guard Set(args.keys) == ["action", "windowId", "url"], let url = args["url"] as? String,
        let parts = URLComponents(string: url), parts.scheme == "http", parts.host == "127.0.0.1",
        parts.port != nil, ["/private", "/article"].contains(parts.path), parts.user == nil, parts.password == nil
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let before = store.state
      let options: JSONValue = ["incognito": true, "profileId": "default", "url": .string(url)]
      guard let id = try store.dispatch(Command("createWindow", [options]), origin: .native).result?.string,
        let model = store.state.windows[id], model.incognito, let tab = model.tabIds.first else { throw ProbeFailure.notReady }
      SettingsDriverProbe.materialize(before: before, after: store.state)
      return ["windowId": id, "profileId": model.profileId, "tabId": tab]
    case "historyPage", "historyImport", "historyAdd", "historyQuery", "historyEnsure", "historyMigration",
      "historyOpen", "historyNavigate", "historySelect", "historyMutation", "historyFocus", "historyWindow", "historyCanonical":
      if ["historyOpen", "historyNavigate", "historySelect", "historyWindow"].contains(action) { try checkAction(window) }
      return try await history(action, args: args, windowId: windowId, store: store)
    case "hooks":
      guard let operation = args["operation"] as? String, ["status", "approve", "openURLs"].contains(operation),
        Set(args.keys).isSubset(of: ["windowId", "action", "operation", "argument"]) else { throw ProbeFailure.invalidArgument }
      if operation != "status" { try checkAction(window) }
      return NativeHooks.shared.dev(operation, args["argument"] as? String)
    case "hookNavigate":
      guard let url = args["url"] as? String, let components = URLComponents(string: url),
        components.scheme == "http", components.port != nil, let host = components.host,
        host == "127.0.0.1" || host.hasSuffix(".localhost"), store.state.tabs["t1"]?.windowId == windowId
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = try store.dispatch(Command("navigate", ["t1", .string(url)]), origin: .native)
      return ["ok": true]
    case "promptState":
      guard let id = args["tabId"] as? String, (store.state.tabs[id]?.windowId ?? windowId) == windowId else { throw ProbeFailure.tabGone }
      let state = PanePrompts.devState(id)
      return try JSONSerialization.jsonObject(with: Data(state.utf8)) as? [String: Any] ?? [:]
    case "bugReport":
      guard let operation = args["operation"] as? String,
        ["state", "url", "snapshot", "click", "minimize", "deminiaturize", "recheck"].contains(operation)
      else { throw ProbeFailure.invalidArgument }
      var argument = args["argument"] as? String
      if operation == "snapshot" {
        guard let root = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"] else { throw ProbeFailure.notReady }
        let output = URL(fileURLWithPath: root).appendingPathComponent(UUID().uuidString + ".png")
        let result = NativeBugReport.shared.drive(operation, output.path)
        var value = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any] ?? [:]
        value["artifact"] = output.lastPathComponent
        return value
      }
      if ["minimize", "deminiaturize", "url"].contains(operation) { argument = windowId }
      let result = NativeBugReport.shared.drive(operation, argument)
      return try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any] ?? [:]
    case "reportMenu", "reportMenuPress":
      guard let menu = NSApp.mainMenu?.item(withTitle: "Help")?.submenu else { throw ProbeFailure.notReady }
      menu.update()
      guard let item = menu.item(withTitle: "Report a Bug…") else { throw ProbeFailure.notReady }
      if action == "reportMenuPress" {
        try checkAction(window)
        menu.performActionForItem(at: menu.index(of: item))
      }
      return ["title": item.title, "enabled": item.isEnabled, "hidden": item.isHidden, "key": item.keyEquivalent]
    case "reportWindow":
      guard let small = args["small"] as? Bool else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let before = store.state
      let options: JSONValue = ["small": .bool(small), "url": .string(small ? "about:blank#small" : "about:blank#other")]
      guard let id = try store.dispatch(Command("createWindow", [options]), origin: .native).result?.string else { throw ProbeFailure.notReady }
      SettingsDriverProbe.materialize(before: before, after: store.state)
      return ["id": id]
    case "reportBug", "closeWindow":
      try checkAction(window)
      return ["ok": NativeWorkspaceCommands.perform(action, windowId: windowId)]
    case "tabLayout":
      guard let layout = args["layout"] as? String, ["top", "sidebar"].contains(layout) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = try store.dispatch(Command("updateSettings", [["tabLayout": .string(layout)]]), origin: .native)
      return ["ok": true]
    case "openPanel":
      try checkAction(window)
      _ = try store.dispatch(Command("openPanel", [.string(windowId), .string(args["text"] as? String ?? "")]), origin: .native)
      return ["ok": true]
    case "bar":
      guard let operation = args["operation"] as? String else { throw ProbeFailure.invalidArgument }
      if operation != "state" { try checkAction(window) }
      let hero = (args["tabId"] as? String).flatMap { NativeNewTabHost.tourView(windowId: windowId, tabId: $0) }
      let panel = NativeOmniboxView.hosts[windowId]?.view
      if args["tabId"] != nil && hero == nil { return [:] }
      guard let model = hero?.hero.model ?? panel?.bar.model else { return [:] }
      switch operation {
      case "state": break
      case "focus":
        if let hero { hero.focusHero() } else { panel?.bar.focusBar() }
      case "type":
        guard let text = args["text"] as? String else { throw ProbeFailure.invalidArgument }
        model.driverType(text)
      case "clear": model.reset()
      case "menu":
        guard let raw = args["choice"] as? String, let choice = HeroMenuChoice(rawValue: raw) else { throw ProbeFailure.invalidArgument }
        model.apply(choice)
      case "selectAll": model.apply(.selectAll)
      case "key":
        guard let key = args["key"] as? String else { throw ProbeFailure.invalidArgument }
        _ = model.driverKey(key, args["mods"] as? [String: Bool] ?? [:])
      default: throw ProbeFailure.invalidArgument
      }
      if let hero {
        let id = heroIds.object(forKey: hero) ?? (UUID().uuidString as NSString)
        heroIds.setObject(id, forKey: hero)
        var state = hero.driverState()
        state["viewId"] = id
        return state
      }
      return try JSONSerialization.jsonObject(with: Data((panel?.driverStateJSON() ?? "{}").utf8)) as? [String: Any] ?? [:]
    case "keyPress":
      guard let press = args["press"] as? [String: Any], let key = press["key"] as? String, key.utf8.count <= 8,
        let code = press["keyCode"] as? Int, (0..<128).contains(code),
        Set(press.keys).isSubset(of: ["key", "keyCode", "modifiers", "send", "asKey", "wait", "dry", "focus", "repeat", "settle"])
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return await withCheckedContinuation { reply in
        KeyEquivalents.press(windowId: windowId, press) { reply.resume(returning: $0) }
      }
    case "typeKeys":
      guard let text = args["text"] as? String, text.count <= 256 else { throw ProbeFailure.invalidArgument }
      for character in text {
        try checkAction(window)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
          guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: String(character), charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: 0)
          else { throw ProbeFailure.invalidArgument }
          if type == .keyDown { window.firstResponder?.keyDown(with: event) } else { window.firstResponder?.keyUp(with: event) }
        }
        try await Task.sleep(for: .milliseconds(5))
      }
      return ["ok": true]
    case "tabStrips":
      return SolaraCoreTabStrip.allStrips
    case "newTabPlacement":
      guard let position = args["newTabPosition"] as? String, ["top", "bottom", "nextToCurrent"].contains(position),
        let button = args["newTabButtonPosition"] as? String, ["top", "bottom"].contains(button)
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = try store.dispatch(Command("updateSettings", [["newTabPosition": .string(position), "newTabButtonPosition": .string(button)]]), origin: .native)
      return ["ok": true]
    case "placeholder":
      try checkAction(window)
      let id = try store.dispatch(Command("newTab", [.string(windowId), ["newTabCommand": true]]), origin: .native).result?.string
      return ["id": id as Any? ?? NSNull()]
    case "forwardState", "rendererLoad", "forwardNavigate", "moveRenderer", "forward", "historyBackMenu":
      guard let id = args["tabId"] as? String, let tab = store.state.tabs[id] else { throw ProbeFailure.tabGone }
      let page = NativeExtensionCatalog.page(id)
      if action == "forwardState" {
        let runtime = PageIssuer.shared?.runtimeState(tabId: id)
        var result: [String: Any] = ["browser": page?.browserId ?? 0, "mounted": page != nil,
          "progress": runtime?.loadProgress as Any? ?? NSNull(), "kept": store.forwardOverlay(id)?.url as Any? ?? NSNull()]
        if let page, args["entries"] as? Bool == true {
          let entries: [[String: Any]] = await withCheckedContinuation { reply in
            page.navigationEntries { reply.resume(returning: $0) }
          }
          result["entries"] = entries
        }
        return result
      }
      guard let target = WindowHost.window(id: tab.windowId) else { throw ProbeFailure.windowGone }
      try checkAction(target)
      if action == "moveRenderer" {
        let before = store.state
        let destination = try store.dispatch(Command("moveTabsToWindow", [.array([.string(id)]), .null]), origin: .native).result?.string
        SettingsDriverProbe.materialize(before: before, after: store.state)
        return ["id": destination as Any? ?? NSNull()]
      }
      if action == "forward" {
        return ["ok": NativeWorkspaceCommands.perform("forward", arg: JSONValue.object(["tabId": .string(id)]).text(), windowId: tab.windowId)]
      }
      if action == "historyBackMenu" {
        return ["ok": PaneOverlayRead.openHistory(windowId: tab.windowId, tabId: id, back: true)]
      }
      guard let url = args["url"] as? String, let parts = URLComponents(string: url),
        url == "chrome://version/" || (parts.scheme == "http" && parts.host == "127.0.0.1" && parts.port != nil)
      else { throw ProbeFailure.invalidArgument }
      if action == "rendererLoad" {
        guard let page else { throw ProbeFailure.notReady }
        page.loadURL(url, userInitiated: false, freshNavigationAfterTransfer: false)
      } else {
        _ = try store.dispatch(Command("navigate", [.string(id), .string(url), ["userInitiated": true]]), origin: .native)
      }
      return ["ok": true]
    case "blankTab":
      try checkAction(window)
      return ["id": try store.dispatch(Command("newTab", [.string(windowId)]), origin: .native).result?.string as Any? ?? NSNull()]
    case "prewarm":
      let output: String = await withCheckedContinuation { reply in
        SolaraCoreEngineBridge.call("ac_omnibox_opened", profile: "", args: "{}") { reply.resume(returning: $0) }
      }
      return try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] ?? [:]
    case "poolPages":
      return ["pages": TabPoolHost.shared.livePages()]
    case "blockerStatus":
      return SolaraCoreSiteControlsBridge.webKitBlockerStatus(host: "127.0.0.1")
    case "blockerChange":
      guard let enabled = args["enabled"] as? Bool else { throw ProbeFailure.invalidArgument }
      let host = args["host"] as? String
      if let host, !["localhost", "127.0.0.1"].contains(host) {
        guard let url = URLComponents(string: host), url.scheme == "http", url.host == "localhost", url.port != nil,
          url.path == "/page", url.query == "tag=wildcard-*" else { throw ProbeFailure.invalidArgument }
      }
      try checkAction(window)
      let error: String? = await withCheckedContinuation { reply in
        if let host { SolaraCoreContentBlocker.setAllowed(enabled, host: host) { reply.resume(returning: $0) } }
        else { SolaraCoreContentBlocker.setEnabled(enabled) { reply.resume(returning: $0) } }
      }
      guard error == nil else { throw ProbeFailure.notReady }
      return ["ok": true]
    case "fixturePage":
      guard let id = args["tabId"] as? String, let tab = store.state.tabs[id], tab.windowId == windowId,
        let method = args["method"] as? String, let arguments = args["arguments"] as? [Any],
        ["loadUrl", "reload", "goBack", "goForward", "evaluate", "focus", "navigationEntries", "setFrozen", "mediaCaptureSourceId", "resolveUnresponsive", "discard", "reasonsNotToSleep",
          "sleepIfEligible", "executeJavaScript", "setMuted", "exitPictureInPicture", "requestPictureInPicture", "mediaCommand",
          "getSecurityInfo", "clearSiteData", "downloadFavicon", "downloadImage", "print", "capturePicture", "runPageCommand", "showDevTools", "zoomStep", "find", "stopFinding"].contains(method),
        let page = TabPoolHost.shared.pageView(id) ?? NativeExtensionCatalog.page(id) ?? WebKitHub.shared.liveTab(id) else { throw ProbeFailure.notReady }
      func local(_ raw: String) -> Bool {
        guard let url = URLComponents(string: raw), ["http", "https"].contains(url.scheme ?? ""), url.port != nil else { return false }
        return url.host == "127.0.0.1" || url.host == "localhost" || url.host == "nnfav.localhost"
      }
      if ["evaluate", "executeJavaScript"].contains(method) && !local(tab.url) && !tab.url.hasPrefix("about:blank#") { throw ProbeFailure.invalidArgument }
      if method == "loadUrl" && !local(arguments.first as? String ?? "") { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      if method == "loadUrl", let url = arguments.first as? String, let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: id) {
        return try await withCheckedThrowingContinuation { reply in
          issuer.issue(tabId: id, identity: binding.identity, command: .loadUrl(url, arguments.dropFirst().first as? Bool ?? false)) { result in
            switch result {
            case .success: reply.resume(returning: ["value": NSNull()])
            case .failure: reply.resume(throwing: ProbeFailure.notReady)
            }
          }
        }
      }
      return try await withCheckedThrowingContinuation { reply in
        PageCalls.run(page, method, arguments, resolve: { value in
          reply.resume(returning: ["value": value ?? NSNull()])
        }, reject: { _, _ in reply.resume(throwing: ProbeFailure.notReady) })
      }
    case "translationFixture":
      guard let delay = args["delay"] as? Int, (0...10000).contains(delay), let fail = args["fail"] as? Bool
      else { throw ProbeFailure.invalidArgument }
      NativeTranslation.shared.fixture(prefix: "TR: ", delay: delay, fail: fail)
      return ["safeMode": NativeStore.safeMode && !NativeStore.safeModeAfterFailedLaunches && !NativeStore.safeModeRequestedAfterFailedOpen]
    case "translationState", "translationAction":
      guard let id = args["tabId"] as? String else { throw ProbeFailure.invalidArgument }
      if action == "translationAction" {
        guard let operation = args["operation"] as? String, store.state.tabs[id] != nil else { throw ProbeFailure.invalidArgument }
        try checkAction(window)
        NativeTranslation.shared.testAction(id, action: operation, target: "en")
      }
      return NativeTranslation.shared.probe(id)
    case "openPeek":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId,
        let url = args["url"] as? String, let parts = URLComponents(string: url),
        parts.scheme == "http", ["127.0.0.1", "localhost"].contains(parts.host ?? ""), parts.port != nil else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return ["id": try store.dispatch(Command("openPeek", [.string(id), .string(url)]), origin: .native).result?.string as Any? ?? NSNull()]
    case "peekAction":
      guard let id = args["tabId"] as? String, let operation = args["operation"] as? String,
        ["expand", "split", "dismiss"].contains(operation) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return ["ok": NativePeek.action(windowId, tabId: id, action: operation)]
    case "moveToProfile":
      guard let id = args["tabId"] as? String, store.state.tabs[id] != nil,
        let profile = args["profileId"] as? String, store.state.profiles[profile] != nil else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = try store.dispatch(Command("moveTabToProfile", [.string(id), .string(profile)]), origin: .native)
      return ["ok": true]
    case "newLittleSolara":
      try checkAction(window)
      return ["ok": NativeWorkspaceCommands.perform("newLittleSolara", windowId: windowId)]
    case "workspaceStatus":
      return ["active": NativeStore.shared != nil, "frozen": NativeStoreHandle.frozen, "safeMode": NativeStore.safeMode,
        "bundleId": Bundle.main.bundleIdentifier ?? "", "pool": TabPoolRead.available,
        "loaded": SolaraCoreHost.loadedProfileNames]
    case "webKitStore":
      guard let engine = args["engine"] as? String, engine.utf8.count < 128 else { throw ProbeFailure.invalidArgument }
      let exists: Bool = await withCheckedContinuation { reply in
        WebKitHub.shared.storeExists(engine) { reply.resume(returning: $0) }
      }
      return ["exists": exists]
    case "bookmarkBinding":
      guard let id = args["profileId"] as? String else { throw ProbeFailure.invalidArgument }
      return try NativeBookmarkWriter.binding(profile: id)
    case "bookmarkProjection":
      return ["projection": try NativeBookmarkWriter.projection()]
    case "bookmarkConfirmation":
      try checkAction(window)
      NativeBookmarkCommands.cancelConfirmation = true
      return ["prompts": NativeBookmarkCommands.confirmations]
    case "bookmarkScaleImport":
      guard let root = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"],
        ProcessInfo.processInfo.environment["AC_BENCH_BOOKMARKS"] == "1" else { throw ProbeFailure.invalidArgument }
      let url = URL(fileURLWithPath: root).appendingPathComponent("Bookmarks.html")
      guard url.resolvingSymlinksInPath().path == url.path else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return ["count": await NativeImportWindow.benchmarkImportBookmarks(url.path)]
    case "bookmarkScale":
      guard let operation = args["operation"] as? String, let surface = args["surface"] as? String,
        ProcessInfo.processInfo.environment["AC_BENCH_BOOKMARKS"] == "1" else { throw ProbeFailure.invalidArgument }
      let value = args["value"] as? String
      try checkAction(window)
      if surface == "bar", ["state", "resize", "menu"].contains(operation) {
        if operation == "resize" && !["1000", "1280"].contains(value ?? "") { throw ProbeFailure.invalidArgument }
        return ["json": NativeBookmarksBar.scaleJSON(windowId: windowId, operation: operation, value: value)]
      }
      guard surface == "page", ["state", "folder", "query", "selectAll", "delete", "scroll"].contains(operation)
      else { throw ProbeFailure.invalidArgument }
      return ["json": NativePageView.bookmarkScale(operation, value)]
    case "bookmarkBar":
      let id = args["id"] as? String
      let trigger = args["trigger"] as? String ?? ""
      let modifiers = args["modifiers"] as? Int ?? 0
      let x = args["x"] as? Double
      try checkAction(window)
      switch args["operation"] as? String {
      case "layout": return ["json": NativeBookmarksBar.devLayoutJSON(windowId: windowId)]
      case "menu": return ["json": NativeBookmarksBar.devMenuJSON(windowId: windowId, trigger: trigger, id: id)]
      case "choose":
        guard let choice = args["choice"] as? String else { throw ProbeFailure.invalidArgument }
        return ["json": NativeBookmarksBar.devChooseJSON(windowId: windowId, trigger: trigger, id: id, choiceId: choice)]
      case "key":
        guard let key = args["key"] as? String else { throw ProbeFailure.invalidArgument }
        return ["json": NativeBookmarksBar.devKeyJSON(windowId: windowId, key: key, id: id, modifiers: modifiers,
          fullKeyboardAccess: args["fullKeyboardAccess"] as? Bool ?? false)]
      case "accessibility": return ["json": NativeBookmarksBar.devAccessibilityJSON(windowId: windowId)]
      case "drop":
        guard let x, let payload = args["payload"] as? String else { throw ProbeFailure.invalidArgument }
        return ["json": NativeBookmarksBar.devDropJSON(windowId: windowId, x: x, folderId: id, payload: payload)]
      case "input":
        guard let input = args["input"] as? String else { throw ProbeFailure.invalidArgument }
        return ["ok": NativeBookmarksBar.devInput(windowId: windowId, action: input, id: id, modifiers: modifiers, x: x)]
      default: throw ProbeFailure.invalidArgument
      }
    case "windowDrag":
      guard let points = args["points"] as? [[Double]], (2...32).contains(points.count),
        points.allSatisfy({ $0.count == 2 && $0.allSatisfy({ $0.isFinite && abs($0) <= 10000 }) })
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let path = points.map { "\($0[0]),\($0[1])" }.joined(separator: ";")
      return ["result": ACChromeWindowHost.devAction("drag:" + path, window: window) as Any? ?? NSNull()]
    case "bookmarkWindow":
      guard let url = args["url"] as? String, URLComponents(string: url)?.host == "127.0.0.1",
        let frame = store.state.windows[windowId]?.frame, frame.count == 4 else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let before = store.state
      let position = [frame[0] + frame[2] + 20, frame[1], 560, 600]
      guard let id = try store.dispatch(Command("createWindow", [["profileId": "default",
        "frame": .array(position.map(JSONValue.number)), "url": .string(url)]]), origin: .native).result?.string
      else { throw ProbeFailure.notReady }
      WindowFixtureProbe.materialize(before: before, after: store.state)
      return ["id": id]
    case "omniboxPasteboard":
      try checkAction(window)
      let board = NSPasteboard.general
      switch args["operation"] as? String {
      case "seed":
        guard let text = args["text"] as? String, text.count < 2048 else { throw ProbeFailure.invalidArgument }
        if savedPasteboard == nil {
          savedPasteboard = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
              if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
          }
        }
        board.clearContents()
        return ["ok": board.setString(text, forType: .string)]
      case "matches":
        guard savedPasteboard != nil, let text = args["text"] as? String else { throw ProbeFailure.invalidArgument }
        return ["matches": board.string(forType: .string) == text]
      case "restore":
        if let saved = savedPasteboard {
          board.clearContents()
          if !saved.isEmpty { board.writeObjects(saved) }
          savedPasteboard = nil
        }
        return ["ok": true]
      default: throw ProbeFailure.invalidArgument
      }
    case "addressPress", "retireDeveloperURL":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId else { throw ProbeFailure.tabGone }
      try checkAction(window)
      if action == "addressPress" {
        let view: NSView? = store.state.settings.string("addressBar") == "sidebar"
          ? SidebarAddressBars.shared.existing(windowId) : ToolbarLookup.toolbar(windowId: windowId, tabId: id)
        return ["accepted": NativeOmniboxActions.addressClick(ToolbarClick(id: "url", kind: .press), windowId: windowId, tabId: id, view: view)]
      }
      guard let next = args["next"] as? String, store.state.tabs[next]?.windowId == windowId,
        let text = args["text"] as? String else { throw ProbeFailure.invalidArgument }
      return ["json": NativeSplitChrome.devRetireDeveloperURL(windowId: windowId, from: id, to: next, text: text)]
    case "commandFixture":
      guard let name = args["name"] as? String, let input = args["arguments"] as? [Any],
        ["closeWindow", "duplicateTab", "setDownloadsOpen", "createProfile", "updateProfile", "switchProfile", "newTab", "openPanel", "setSelection", "setFind", "pinTabs", "updateTab", "createWindow", "closePeek", "closeTabs", "moveTabsToWindow", "reopenClosedTab", "reopenClosedWindow", "restoreClosed", "updateSettings", "deleteProfile", "openSplitPane", "upsertDownload", "navigate", "closePanel", "setFocusedWindow", "toggleSidebar", "groupTabs", "updateGroup", "ungroup", "setSelection"].contains(name)
      else { throw ProbeFailure.invalidArgument }
      let values = try JSONValue.parse(String(decoding: JSONSerialization.data(withJSONObject: input), as: UTF8.self))
      guard let arguments = values.array else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let before = store.state
      let result = try store.dispatch(Command(name, arguments), origin: .native)
      if name == "createWindow" || name == "closeWindow" { WindowFixtureProbe.materialize(before: before, after: store.state) }
      return ["json": result.result?.text() ?? "null"]
    case "bookmarkSettings", "barSettings":
      guard let raw = args["values"] as? [String: Any],
        Set(raw.keys).isSubset(of: ["bookmarksBar", "hideBookmarksBarImport", "addressBar", "commandBarPlacement", "developerMode", "newTabOpens", "searchSuggestions", "hideToolbarWhileScrolling", "tabLayout", "warnBeforeClosingLastTab", "warnBeforeClosingWindow", "websiteEngines", "batterySaverWhen", "shortcuts", "shortcutPrecedence", "warnBeforeQuitting"]) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let settings = try JSONValue.parse(String(decoding: JSONSerialization.data(withJSONObject: raw), as: UTF8.self))
      _ = try store.dispatch(Command("updateSettings", [settings]), origin: .native)
      return ["ok": true]
    case "bookmarkSurfaces":
      return ["kinds": HostedViews.kinds, "pages": NativePageView.devState(), "sidebar": NativeSidebarDrag.startProbe(windowId)]
    case "bookmarkSheet":
      guard let sheet = window.attachedSheet, sheet.windowNumber == args["number"] as? Int,
        let command = args["command"] as? String, command == "keys:0:\r:36" || command.hasPrefix("type:")
      else { throw ProbeFailure.notReady }
      return ["result": ACChromeWindowHost.devAction(command, window: sheet) as Any? ?? NSNull()]
    case "startPageDrag":
      guard let x = args["x"] as? Int, let y = args["y"] as? Int, let view = window.contentView,
        x >= 0, y >= 0, Double(x + 250) < view.bounds.width, Double(y + 125) < view.bounds.height,
        ACChromeWindowHost.devAction("hit:\(x),\(y)", window: window)?.hasPrefix("RenderWidgetHostViewCocoa") == true
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = ACChromeWindowHost.devAction("mouse:down:\(x),\(y)", window: window)
      for step in 1...12 {
        try await Task.sleep(for: .milliseconds(30))
        _ = ACChromeWindowHost.devAction("mouse:dragged:\(x + step * 20),\(y + step * 10)", window: window)
      }
      return ["ok": true]
    case "meetingPress":
      guard let x = args["x"] as? Double, let y = args["y"] as? Double,
        let view = window.contentView, view.bounds.contains(NSPoint(x: x, y: y)) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = ACChromeWindowHost.devAction("mouse:down:\(x),\(y)", window: window)
      try await Task.sleep(for: .milliseconds(60))
      _ = ACChromeWindowHost.devAction("mouse:up:\(x),\(y)", window: window)
      return ["ok": true]
    case "pageMouseBoundary":
      try checkAction(window)
      guard let frame = window.contentView?.superview else { throw ProbeFailure.notReady }
      let center = NSPoint(x: frame.bounds.midX, y: frame.bounds.midY)
      guard let page = frame.hitTest(center), NSStringFromClass(type(of: page)) == "RenderWidgetHostViewCocoa",
        page.window === window, !page.isHiddenOrHasHiddenAncestor else { throw ProbeFailure.notReady }
      let point: NSPoint
      let entering = args["kind"] as? String == "enter"
      switch args["kind"] as? String {
      case "enter": point = center
      case "finite": point = NSPoint(x: -10, y: center.y)
      case "nan": point = NSPoint(x: CGFloat.nan, y: center.y)
      case "infinite": point = NSPoint(x: center.x, y: CGFloat.infinity)
      default: throw ProbeFailure.invalidArgument
      }
      guard let event = NSEvent.enterExitEvent(with: entering ? .mouseEntered : .mouseExited, location: point,
        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) else { throw ProbeFailure.notReady }
      let actual = event.locationInWindow
      guard (point.x.isNaN ? actual.x.isNaN : actual.x == point.x), actual.y == point.y else {
        return ["delivered": false]
      }
      if entering { page.mouseEntered(with: event) } else { page.mouseExited(with: event) }
      return ["delivered": true]
    case "fixtureWindow":
      guard let command = args["command"] as? String else { throw ProbeFailure.invalidArgument }
      if command != "winfo" { try checkAction(window) }
      guard command.range(of: #"^(hit|postClick|click|drag):[-0-9.,;]+$"#, options: .regularExpression) != nil
        || (command.hasPrefix("type:") && command.count <= 256)
        || ["keys:1048576:a:0", "keys:0:\r:36", "winfo", "responder", "type:x", "hit:550,400", "ax", "responderChanges", "responderChanges:off", "alertSheets:1", "keys:0:\u{1b}:53"].contains(command)
        || command.range(of: #"^mouse:(down|dragged|up):-?[0-9.]+,-?[0-9.]+$"#, options: .regularExpression) != nil
      else { throw ProbeFailure.invalidArgument }
      return ["result": ACChromeWindowHost.devAction(command, window: window) as Any? ?? NSNull()]
    case "separateFixtureWindows":
      guard let id = args["target"] as? String, id != windowId, let target = WindowHost.window(id: id),
        store.state.windows[id]?.incognito == false else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      try checkAction(target)
      if window.frame.intersects(target.frame) {
        let origin = NSPoint(x: target.frame.minX - window.frame.width - 20, y: window.frame.minY)
        window.setFrameOrigin(origin)
      }
      return ["separate": !window.frame.intersects(target.frame)]
    case "fixtureFrame":
      let f = window.frame
      guard let screen = window.screen ?? NSScreen.main else { throw ProbeFailure.notReady }
      let usable = screen.visibleFrame
      return ["frame": [f.origin.x, f.origin.y, f.width, f.height], "visibleSize": [usable.width, usable.height],
        "number": window.windowNumber, "visible": window.isVisible]
    case "pageOwner":
      guard let id = args["tabId"] as? String, let tab = store.state.tabs[id],
        let issuer = PageIssuer.shared else { throw ProbeFailure.tabGone }
      let binding = issuer.binding(tabId: id)
      let facts = store.menuHistoryFacts(id)
      let browser = store.pageFacts(id)?.ready?.browserId ?? 0
      var placed = false
      if let binding, issuer.isCurrent(binding), issuer.transferReceipt(tabId: id) != nil,
        let view = issuer.nativePage(binding) as? NSView, view.window === window, tab.windowId == windowId,
        store.state.activeTabId(windowId) == id, store.pageFacts(id)?.ready != nil {
        placed = issuer.isPlaced(binding, in: windowId, pooledWindow: TabPoolHost.shared.placedWindow(for: binding))
      }
      return ["placed": placed, "browser": browser, "number": SolaraCoreWebView.devWindowNumber(browserId: Int32(browser)),
        "wasNewTab": binding?.context.wasNewTab == true, "backToNewTab": facts.backToNewTab,
        "receipt": issuer.commandReceipt(tabId: id).map { "\(NativeStoreHandle.ownershipGeneration):\($0)" } as Any? ?? NSNull()]
    case "pageReveal":
      guard let operation = args["operation"] as? String, let id = args["tabId"] as? String,
        let value = args["value"] as? String else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      if operation.hasPrefix("prepare"), !value.isEmpty {
        guard let url = URLComponents(string: value), ["127.0.0.1", "localhost"].contains(url.host ?? "") else { throw ProbeFailure.invalidArgument }
      }
      return SolaraCoreWebView.devRevealProbe(operation, tabId: id, value: value)
    case "pagePaint":
      try checkAction(window)
      if let paused = args["paused"] as? Bool, let id = args["tabId"] as? String {
        NativePinnedPageCommands.pauseArrival(id, paused: paused)
      } else if args["focus"] as? Bool == true {
        NativeCommandBarFocus.presentationDelays[windowId] = 0.125
      } else { NativePinnedPageCommands.paintDelays[windowId] = 0.7 }
      return ["ok": true]
    case "closeWarning":
      guard let operation = args["operation"] as? String else { throw ProbeFailure.invalidArgument }
      return ["result": NativeWorkspaceCommands.devCloseWarning(windowId, action: operation) as Any? ?? NSNull()]
    case "linkCommand":
      guard let operation = args["operation"] as? String else { throw ProbeFailure.invalidArgument }
      return ["events": NativeLinkCommands.probe(operation)]
    case "copyHighlight":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId else { throw ProbeFailure.tabGone }
      try checkAction(window)
      return ["ok": TabPoolHost.shared.devPageEvent(id, "onCommand", ["command": "copyLinkToHighlight"])]
    case "engineConsent":
      guard let operation = args["operation"] as? String else { throw ProbeFailure.invalidArgument }
      NativeEngineCommands.consent = operation == "cancel" ? false : operation == "confirm" ? true : nil
      return ["count": NativeEngineCommands.confirmations]
    case "engineBack":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId else { throw ProbeFailure.tabGone }
      if args["perform"] as? Bool == true {
        try checkAction(window)
        return await withCheckedContinuation { reply in
          NativeEngineCommands.request(tabId: id, action: "back", options: [:]) { reply.resume(returning: ["ok": $0]) }
        }
      }
      return ["ok": NativeEngineCommands.mayHaveBack(id) && NativeEngineCommands.hasBack(id)]
    case "pageExternal":
      return ["lastExternal": NativeWorkspaceCommands.lastExternal as Any? ?? NSNull(), "debug": true]
    case "blockToolbarFallbacks":
      NativeToolbarActions.blockedFallbacks = ["reload", "back", "forward", "splitMenu"]
      return ["ok": true]
    case "armFlip":
      return ShellContextMenuTest.input("arm", choice: "flip", delayMs: 0)
    case "bookmarkMenu":
      func items(_ menu: NSMenu) -> [[String: Any]] {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        return menu.items.map { item in ["title": item.title, "items": item.submenu.map(items) ?? []] }
      }
      guard let menu = NSApp.mainMenu?.item(withTitle: "Bookmarks")?.submenu else { throw ProbeFailure.notReady }
      return ["items": items(menu)]
    case "batteryStatus":
      guard let sleep = NativeStore.shared?.tabSleep else { throw ProbeFailure.notReady }
      let simulated = try (args["simulation"] as? String).map { try JSONValue.parse($0).object } ?? nil
      return ["json": JSONValue.object(sleep.batterySaverStatus(simulated: simulated)).text()]
    case "systemStatus":
      return SystemState.shared.snapshot
    case "batteryEngine":
      let output: String = await withCheckedContinuation { reply in
        SolaraCoreEngineBridge.call("ac_battery_saver", profile: "", args: "{}") { reply.resume(returning: $0) }
      }
      return ["json": output]
    case "workspaceChanges":
      guard let since = args["since"] as? Int, since >= 0, let watch = changeWatch, watch.store === store else {
        throw ProbeFailure.invalidArgument
      }
      changeWatch = nil
      store.unsubscribe(watch.token)
      let rev = store.rev
      let patches = watch.history.withLock { $0.filter { $0.rev > since } }
      guard rev - since == patches.count, patches.enumerated().allSatisfy({ $0.element.rev == since + $0.offset + 1 })
      else { throw ProbeFailure.notReady }
      return ["json": JSONValue.object(["rev": JSONValue(rev), "patches": .array(patches.map(\.json))]).text()]
    case "windowInventory":
      return WindowDriver.lifecycle("inventory")
    case "layoutActive":
      return ["active": NativeWindowShell.nativeLayoutActive(windowId)]
    case "focusWindow":
      try checkAction(window)
      WindowManager.shared.focus(id: windowId, cancellingClose: false)
      return ["ok": true]
    case "pickerState":
      return ["json": NativeTabPickers.describe(windowId)]
    case "releasePicker":
      try checkAction(window)
      _ = NativeMenuCommands.switcherRelease?()
      return ["ok": true]
    case "postModifiers":
      try checkAction(window)
      guard let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 59) else { throw ProbeFailure.notReady }
      NSApp.postEvent(event, atStart: false)
      return ["ok": true]
    case "toolbarPoints":
      guard let id = args["tabId"] as? String, let toolbar = ToolbarLookup.toolbar(windowId: windowId, tabId: id),
        !toolbar.isHiddenOrHasHiddenAncestor, let root = toolbar.window?.contentView?.superview else { return [:] }
      let points = toolbar.layoutAnchors.compactMapValues { rect -> [CGFloat]? in
        guard !rect.isEmpty else { return nil }
        let point = toolbar.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
        return [point.x, root.bounds.height - point.y]
      }
      return ["points": points]
    case "shellGeometry":
      return NativeWindowShell.describe(windowId) ?? [:]
    case "pageMapping":
      guard let id = args["tabId"] as? String, let tab = store.state.tabs[id], tab.windowId == windowId else { throw ProbeFailure.tabGone }
      let view = TabPoolHost.shared.pageView(id) ?? NativeExtensionCatalog.page(id) ?? WebKitHub.shared.liveTab(id)
      return ["renderer": (view as? WebKitTab)?.browserId ?? (view as? SolaraCoreWebView)?.browserId ?? 0, "browserId": store.pageFacts(id)?.ready?.browserId ?? 0,
        "mounted": view != nil, "engine": tab.engine ?? "chromium"]
    case "pageProgressStart", "pageProgressEnd":
      guard let issuer = PageIssuer.shared else { throw ProbeFailure.notReady }
      if action == "pageProgressEnd" { return ["seen": issuer.endProgressTrace()] }
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId else { throw ProbeFailure.tabGone }
      issuer.startProgressTrace(tabId: id)
      return ["ok": true]
    case "drawnPages":
      return ["views": ["WKWebView", "SolaraCoreWebView"].flatMap { kind in
        (0..<4).map { DropProbe.frame(windowNumber: window.windowNumber, classContains: "\(kind)#\($0)") }
      }]
    case "allowNotifications":
      guard let origin = args["origin"] as? String, let parts = URLComponents(string: origin),
        parts.scheme == "http", parts.host == "127.0.0.1", parts.port != nil else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      SolaraCoreServices.setSiteSetting("allow", profile: "", origin: origin, type: "notifications")
      return ["ok": true]
    case "notificationSnapshot":
      return await withCheckedContinuation { reply in
        SolaraCoreNotifications.debugSnapshot { reply.resume(returning: $0) }
      }
    case "notificationResponse":
      guard let id = args["nativeID"] as? String else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return await withCheckedContinuation { reply in
        NotificationHub.shared.debugRespond(id, identifier: "com.apple.UNNotificationDefaultActionIdentifier") { reply.resume(returning: $0) }
      }
    case "poolNavigate":
      guard let id = args["tabId"] as? String, let tab = store.state.tabs[id], tab.windowId == windowId,
        let url = args["url"] as? String, let parts = URLComponents(string: url),
        parts.scheme == "http", parts.host == "127.0.0.1", parts.port != nil else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let seq = (store.state.stateJSON["tabs"]?[id]?["navigation"]?["seq"]?.number ?? 0) + 1
      var patch: JSONObject = ["navigation": ["url": .string(url), "seq": .number(seq), "fresh": true]]
      if let engine = args["engine"] as? String {
        guard ["webkit", "chromium"].contains(engine) else { throw ProbeFailure.invalidArgument }
        patch["engine"] = .string(engine)
      }
      if args["transfer"] as? Bool == true { PageCalls.prepareTransfer(id) }
      _ = try store.dispatch(Command("updateTab", [.string(id), .object(patch)]), origin: .native)
      return ["ok": true]
    case "pageIds":
      return ["ids": TabPoolHost.shared.devPageIds()]
    case "sidebarRows":
      guard let view = NativeSidebar.hosts[windowId]?.view else { throw ProbeFailure.notReady }
      return view.probeRealization()
    case "watchPlaceholder":
      guard let mode = args["mode"] as? String, ["close", "window", "create", "type", "sleep"].contains(mode),
        let known = store.state.windows[windowId]?.tabIds else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let start = ProcessInfo.processInfo.systemUptime
      let initial = TabPoolHost.shared.devPageIds()
      var first = Dictionary(uniqueKeysWithValues: initial.map { ($0, 0) })
      var tabId: String?
      var madeAt: Int?
      var goneAt: Int?
      var settledAt: Int?
      var dismissed = false
      if mode == "window" || mode == "create" {
        _ = WindowDriver.dispatchMenu("newTab", argument: mode == "create" ? "create" : nil, windowId: windowId)
        if mode == "window" { _ = WindowDriver.dispatchMenu("closeWindow", argument: nil, windowId: windowId) }
      } else {
        let presses: [(String, UInt16, NSEvent.ModifierFlags, Int)] = [("t", 17, .command, 0)]
          + (mode == "type" ? [("h", 4, [], 20), ("i", 34, [], 30)] : mode == "close" ? [("w", 13, .command, 5)] : [])
        for (key, code, modifiers, delay) in presses {
          DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
              if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) {
                NSApp.postEvent(event, atStart: false)
              }
            }
          }
        }
      }
      while true {
        let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        let pages = TabPoolHost.shared.devPageIds()
        for id in pages where first[id] == nil { first[id] = ms }
        let state = store.state
        if tabId == nil { tabId = state.windows[windowId]?.tabIds.first { !known.contains($0) } }
        if let id = tabId {
          if let tab = state.tabs[id] {
            if madeAt == nil { madeAt = ms }
            if tab.newTabPlaceholder != true && settledAt == nil { settledAt = ms }
            if mode == "sleep", tab.newTabPlaceholder == true, let sleep = NativeStore.shared?.tabSleep {
              let slept = await sleep.sweepNow()
              return ["tabId": id, "hadPage": pages.contains(id), "nativeSweep": ["running": sleep.isRunning, "slept": slept],
                "pageAfterSweep": TabPoolHost.shared.devPageIds().contains(id)]
            }
          } else if goneAt == nil { goneAt = ms }
        }
        if !dismissed && args["dismiss"] as? Bool == true && ms >= 50 {
          try checkAction(window)
          _ = try store.dispatch(Command("closePanel", [.string(windowId)]), origin: .native)
          dismissed = true
        }
        let pageAt = tabId.flatMap { first[$0] }
        if ms >= (mode == "close" || mode == "window" ? 1500 : 4000)
          || (pageAt != nil && (mode == "create" || (mode == "type" && settledAt != nil))) {
          return ["seen": Array(first.keys), "firstSeen": first, "tabId": tabId as Any? ?? NSNull(),
            "madeAt": madeAt as Any? ?? NSNull(), "settledAt": settledAt as Any? ?? NSNull(), "goneAt": goneAt as Any? ?? NSNull(),
            "pageAt": pageAt as Any? ?? NSNull(), "extra": pages.filter { !initial.contains($0) }]
        }
        try await Task.sleep(for: .milliseconds(mode == "sleep" ? 2 : 10))
      }
    case "omniboxCatalogs":
      return ["history": NativeHistoryCatalog.snapshot(engineProfile: ""),
        "bookmarks": NativeHistoryCatalog.bookmarksSnapshot(engineProfile: "")]
    case "mediaRows", "mediaSurfaces", "mediaHoverEnd", "mediaPiP", "mediaCapture", "mediaCast",
      "mediaScroll", "mediaWindow", "mediaSample", "mediaSwipe":
      try checkAction(window)
      return try await media(action, args, windowId, window, store)
    case "libraryViews":
      return ["pages": NativePageView.devState(), "overlays": NativePaneOverlays.describe(windowId),
        "hover": NativeSidebarHoverCard.describe(windowId), "kinds": HostedViews.kinds,
        "meetingControls": NativePageView.probeFrames().filter { ["Join", "Ignore"].contains($0["label"] as? String ?? "") },
        "number": window.windowNumber, "meeting": DropProbe.json(DropProbe.frame(windowNumber: window.windowNumber, classContains: "MeetingAlertFrameView"))]
    case "libraryClick":
      guard let x = args["x"] as? Double, let y = args["y"] as? Double,
        let modifier = args["modifier"] as? String, ["command", "shift"].contains(modifier),
        let frame = window.contentView?.superview, frame.bounds.contains(NSPoint(x: x, y: y)) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let point = NSPoint(x: x, y: frame.bounds.height - y)
      let flags: NSEvent.ModifierFlags = modifier == "command" ? .command : .shift
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
          eventNumber: 0, clickCount: 1, pressure: 1) else { throw ProbeFailure.notReady }
        NSApp.postEvent(event, atStart: true)
        guard let current = NSApp.nextEvent(matching: type == .leftMouseDown ? .leftMouseDown : .leftMouseUp,
          until: .distantPast, inMode: .default, dequeue: true), current.window === window else { throw ProbeFailure.notReady }
        window.sendEvent(current)
      }
      return ["ok": true]
    case "libraryHover":
      NativePageView.devHover(args["url"] as? String)
      return ["ok": true]
    case "bookmarkForm":
      guard let id = args["id"] as? String else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let result = args["popover"] as? Bool == true
        ? NativeBookmarkForms.showExisting(windowId: windowId, id: id)
        : NativeBookmarkForms.showEditor(windowId: windowId, id: id)
      return ["result": result]
    case "profileForm":
      if args["open"] as? Bool == true {
        try checkAction(window)
        profileResult = [:]
        NativeSidebarMenus.requestProfileCreation(windowId: windowId, store: store, presetName: args["name"] as? String,
          presetShareWith: args["shareWith"] as? String) { id in profileResult = ["id": id as Any? ?? NSNull()] }
      }
      return profileResult
    case "sidebarFrame":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId else { throw ProbeFailure.tabGone }
      return ["frame": NativeSidebar.rowFrame(windowId: windowId, key: id) as Any? ?? NSNull()]
    case "sidebarPointer":
      try checkAction(window)
      var pointer: NSValue?
      if let x = args["x"] as? Double, let y = args["y"] as? Double, let content = window.contentView {
        let local = NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y)
        pointer = NSValue(point: window.convertPoint(toScreen: content.convert(local, to: nil)))
      }
      NotificationCenter.default.post(name: Notification.Name("SolaraDevPointerChanged"), object: pointer)
      return ["ok": true]
    case "promptFixture":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId,
        let name = args["name"] as? String, let payload = args["payload"] as? [String: Any] else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      if name == "showPopups" { return ["ok": NativeSelectionTools.setPopover(id, value: "popups")[id] == "popups"] }
      if ["onPasswordPrompt", "onAutofillPrompt"].contains(name) {
        return ["ok": TabPoolHost.shared.devPageEvent(id, name, payload)]
      }
      return ["ok": PanePrompts.devFixture(id, name: name, payload: payload)]
    case "promptPopover":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId else { throw ProbeFailure.tabGone }
      return ["popups": NativeSelectionTools.popoverSnapshot()[id] == "popups"]
    case "librarySettings":
      return ["json": SettingsDev.drive(args["close"] as? Bool == true ? "close" : "search", nil)]
    case "shortcutHints":
      return ["rows": ShellMenus.shortcutHints]
    case "lateBounces":
      return ["values": KeyEquivalents.drainLateBounces()]
    case "markText":
      try checkAction(window)
      guard let client = window.firstResponder as? NSTextInputClient, let text = args["text"] as? String, text.count <= 8 else { return ["marked": false] }
      if text.isEmpty { client.unmarkText() }
      else { client.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0)) }
      return ["marked": client.hasMarkedText()]
    case "shortcutSheet":
      if args["open"] as? Bool == true {
        try checkAction(window)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        shortcutSheet = sheet
        window.beginSheet(sheet, completionHandler: nil)
        return ["ok": window.attachedSheet === sheet]
      }
      guard let sheet = shortcutSheet, window.attachedSheet === sheet else { throw ProbeFailure.notReady }
      window.endSheet(sheet, returnCode: .cancel)
      shortcutSheet = nil
      return ["ok": true]
    case "focusDelay":
      guard let ms = args["ms"] as? Int, (0...900).contains(ms) else { throw ProbeFailure.invalidArgument }
      NativeCommandBarFocus.presentationDelays[windowId] = Double(ms) / 1000
      NativeFindBarView.probeDelays[windowId] = ms
      return ["ok": true]
    case "newTabTiming":
      let dropped = NewTabMainThreadTiming.dropped
      let spans = NewTabMainThreadTiming.read(reset: true).map { span -> [String: Any] in
        ["phase": span.phase, "windowId": span.windowId as Any? ?? NSNull(), "tabId": span.tabId as Any? ?? NSNull(),
          "startedMs": span.startedMs, "finishedMs": span.finishedMs, "durationMs": span.finishedMs - span.startedMs]
      }
      return ["spans": spans, "dropped": dropped, "available": true]
    case "bookmarkFault":
      guard let input = args["input"] as? String, let op = try JSONValue.parse(input)["operation"]?.string,
        ["documents", "status", "tree", "apply", "arm", "releaseAll", "releasePush"].contains(op) else { throw ProbeFailure.invalidArgument }
      return ["json": try await NativeBookmarkFaults.command(input)]
    case "bookmarkOwner":
      return NativeBookmarkWriter.state()
    case "bookmarkStale":
      guard let profile = args["profileId"] as? String, let engine = args["engine"] as? String,
        let generation = args["generation"] as? String else { throw ProbeFailure.invalidArgument }
      do {
        _ = try await NativeBookmarkWriter.submit(profile: profile, mutationsJSON: "[]", engine: engine, generation: generation,
          requestID: "old-remap-binding", includeDocument: false)
        return ["refused": false]
      } catch { return ["refused": true] }
    case "promptAnswer":
      guard let tabId = args["tabId"] as? String, (store.state.tabs[tabId]?.windowId ?? windowId) == windowId,
        let kind = args["kind"] as? String, let id = args["id"] as? String, let answer = args["answer"] as? String
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return ["ok": PanePrompts.devAnswer(tabId, kind: kind, id: id, action: answer, option: args["option"] as? String ?? "")]
    case "bookmarkRefusals":
      var refused = false
      do { _ = try await NativeHistoryCatalog.command(kind: "applyBookmarks", engineProfile: "", payload: ["ops": []]) }
      catch { refused = true }
      return ["library": refused]
    case "pageDetails":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId else { throw ProbeFailure.tabGone }
      return NativePageOverlays.shared.probeDetails(id)
    case "fixtureClick":
      guard let click = args["click"] as? [String: Any] else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return await withCheckedContinuation { reply in
        KeyEquivalents.click(windowId: windowId, click) { reply.resume(returning: $0) }
      }
    case "paneRoots":
      return ["ready": NativeWindowShell.enabled && NativeWindowShell.active(windowId) && NativeWindowShell.nativeLayoutActive(windowId) && TabPoolHost.available]
    case "switchHeldPin":
      guard let source = args["source"] as? String, let id = args["tabId"] as? String,
        store.state.windows[source] == nil, TabPoolHost.shared.devClosingWindows()[source] != nil,
        let tab = store.state.tabs[id], tab.pinned, tab.windowId == windowId,
        TabPoolHost.shared.probeWatch == id else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("activate", [.string(id)]), origin: .native)
      return ["ok": NativeWorkspaceCommands.perform("togglePageEngine", windowId: windowId)]
    case "identityWatch":
      TabPoolHost.shared.probeWatch = args["tabId"] as? String
      return ["ok": true]
    case "mountDelay":
      guard let ms = args["ms"] as? Int, (0...5000).contains(ms) else { throw ProbeFailure.invalidArgument }
      TabPoolHost.shared.delayNewMounts(ms)
      return ["ok": true]
    case "showSiteControls":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId else { throw ProbeFailure.tabGone }
      try checkAction(window)
      return ["ok": NativeSelectionTools.setPopover(id, value: "siteControls")[id] == "siteControls"]
    case "safeModeReason":
      return ["reason": NativeStore.safeModeRequestedAfterFailedOpen ? "requested" : NativeStore.safeModeAfterFailedLaunches ? "crashes" : NativeStore.safeMode ? "option" : ""]
    case "credentialEdit":
      guard let text = args["text"] as? String, text.count <= 256 else { throw ProbeFailure.invalidArgument }
      PanePrompts.devCredentialEdit(text)
      return ["ok": true]
    case "credentialReplay":
      guard let operation = args["operation"] as? String else { throw ProbeFailure.invalidArgument }
      return await withCheckedContinuation { reply in
        PanePrompts.devCredentialReplay(operation) { reply.resume(returning: ["ok": $0]) }
      }
    case "credentialOutcomes":
      let seen = PanePrompts.devCredentialOutcomes()
      return ["count": seen.count, "last": seen.last, "draws": seen.draws, "refused": seen.refused]
    case "promptMatches":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId,
        let text = args["text"] as? String else { throw ProbeFailure.invalidArgument }
      return ["matches": PanePrompts.devPromptMatches(id, kind: "autofill", needle: text)]
    case "castFixture":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId else { throw ProbeFailure.tabGone }
      try checkAction(window)
      if let dialog = args["dialogId"] as? Int32, let name = args["operation"] as? String, let value = args["value"] as? String {
        return ["ok": NativeCast.devAction(windowID: windowId, tabID: id, dialogID: dialog, name: name, value: value)]
      }
      return ["ok": NativeCast.toggle(windowID: windowId, tabID: id)]
    case "sleepFixture":
      guard let op = args["operation"] as? String, let sleep = NativeStore.shared?.tabSleep else { throw ProbeFailure.invalidArgument }
      if op == "facts", let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId,
        let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: id) {
        return ["value": ["revision": binding.documentRevision, "known": issuer.protectionKnown(binding),
          "registration": String(describing: binding.registration?.registrationGeneration), "playing": issuer.runtimeState(tabId: id)?.anyPlaying == true,
          "discarded": store.state.live[id]?.discarded == true, "selected": store.state.activeTabId(windowId) == id,
          "workScript": EngineCommand.tabSleepWork] as [String: Any]]
      }
      if op == "battery" {
        sleep.configureBatterySaver(chrome: false)
        return ["value": JSONValue.object(sleep.batterySaverStatus(simulated: ["lowPowerMode": true, "onBattery": true, "batteryLevel": 0.1])).text()]
      }
      if op == "sleep", let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId {
        TabSleepRunner.probeRefusal = nil
        let slept = await sleep.sleepOnRequest(id)
        if !slept, let refusal = TabSleepRunner.probeRefusal, refusal.id == id {
          return ["value": false, "reason": refusal.reason]
        }
        return ["value": slept]
      }
      var value: JSONObject = ["running": .bool(sleep.isRunning), "launchGraceMs": .number(sleep.launchGraceRemaining)]
      if op == "sweep" { value["slept"] = JSONValue(await sleep.sweepNow()) }
      if op.hasPrefix("pressure:"), let pressure = TabSleepPolicy.Pressure(rawValue: String(op.dropFirst(9))) {
        sleep.setPressure(pressure)
        value["pressure"] = .string(pressure.rawValue)
      }
      return ["value": JSONValue.object(value).text()]
    case "resourceRace":
      guard let name = args["name"] as? String, ["ac_tabs_memory", "ac_tabs_cpu"].contains(name), let id = args["id"] as? Int else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return await withCheckedContinuation { reply in
        SolaraCoreEngineBridge.call(name, profile: "", args: "{\"tabIds\":[\(id)]}") { reply.resume(returning: ["json": $0]) }
        if let target = args["targetWindow"] as? String {
          _ = NativeWorkspaceCommands.perform("closeWindow", windowId: target)
        } else if let id = args["tab"] as? String, let url = args["url"] as? String, URLComponents(string: url)?.host == "127.0.0.1" {
          _ = try? store.dispatch(Command("navigate", [.string(id), .string(url), ["userInitiated": true]]), origin: .native)
        }
      }
    case "fixtureAppearance":
      if let mode = args["mode"] as? String, ["auto", "light", "dark"].contains(mode) { ShellScripting.setAppearance(mode) }
      return ["dark": NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua]
    case "fixtureFullscreen":
      try checkAction(window)
      WindowManager.shared.restoreFullScreen(ids: [windowId], focus: windowId)
      return ["ok": true]
    case "beginFavicon":
      guard let url = args["url"] as? String, ["127.0.0.1", "localhost", "nnfav.localhost"].contains(URLComponents(string: url)?.host ?? "") else { throw ProbeFailure.invalidArgument }
      faviconResult = nil
      let start = ProcessInfo.processInfo.systemUptime
      SolaraCoreFavicons.fetch(url, page: url, profile: "", name: nil) { result in
        let uri = (result as? [String: Any])?["uri"] as? String
        Task { @MainActor in
          faviconResult = ["uri": uri.map { String($0.prefix(22)) } as Any? ?? NSNull(), "ms": (ProcessInfo.processInfo.systemUptime - start) * 1000]
        }
      }
      return ["ok": true]
    case "faviconResult":
      return ["value": faviconResult as Any? ?? NSNull()]
    case "extensionEvents":
      if !eventsInstalled {
        eventsInstalled = true
        SolaraCoreEventTaps.observers.append { name, payload in
          guard capturedEvents != nil, ["extensionChanged", "contentBlocker"].contains(name) else { return }
          capturedEvents?.append([name == "extensionChanged" ? "extensions" : "blocker", payload])
        }
      }
      if args["operation"] as? String == "start" { capturedEvents = [] }
      if args["operation"] as? String == "end" { capturedEvents = nil }
      return ["values": capturedEvents ?? []]
    case "extensionSheet":
      guard let op = args["operation"] as? String else { throw ProbeFailure.invalidArgument }
      return ["sheet": NativeExtensionSheets.dev(op, args["id"] as? String, args["target"] as? String) as Any? ?? NSNull()]
    case "extensionState":
      guard let id = args["tabId"] as? String, let ext = args["id"] as? String else { throw ProbeFailure.invalidArgument }
      let state = NativeExtensionCatalog.actionState(tab: id)?[ext]
      return ["state": state.map { PageValue(json: $0).foundation } as Any? ?? NSNull()]
    case "extensionLists":
      return ["lists": NativeExtensionCatalog.catalog.lists.mapValues { rows in rows.map { PageValue(json: .object($0)).foundation } }]
    case "panelFixture":
      switch args["operation"] as? String {
      case "open": if let id = args["id"] as? String { NativeExtensionSidePanel.open(windowId, id) }
      case "close": NativeExtensionSidePanel.close(windowId)
      default: break
      }
      return ["value": NativeExtensionSidePanel.extensionId(windowId: windowId).map { ["extensionId": $0] } as Any? ?? NSNull()]
    case "extensionFixture":
      guard let payload = args["payload"] as? [String: Any], let command = payload["command"] as? String,
        ["openExtension", "pinExtensions", "setPinned"].contains(command) else { throw ProbeFailure.invalidArgument }
      let json = try JSONValue.parse(JSONSerialization.data(withJSONObject: payload))
      try checkAction(window)
      return await withCheckedContinuation { reply in
        NativeExtensionCommands.run(json) { reply.resume(returning: ["error": $0 as Any? ?? NSNull()]) }
      }
    case "beginCrx":
      guard let path = args["path"] as? String, let profile = args["profile"] as? String,
        let root = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"], ProbeFiles.realPath(path) == path,
        path.hasPrefix(root + "/"), path.hasSuffix(".crx") else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      crxResult = nil
      SolaraCoreServices.installCrx(path: path, profile: profile) { result in
        nonisolated(unsafe) let payload = result as? [String: Any]
        Task { @MainActor in crxResult = payload }
      }
      return ["ok": true]
    case "crxResult":
      return ["value": crxResult as Any? ?? NSNull()]
    case "windowSnapshot":
      guard let path = args["path"] as? String, let root = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"],
        URL(fileURLWithPath: path).resolvingSymlinksInPath().deletingLastPathComponent().path == root,
        path.hasSuffix(".png"), !FileManager.default.fileExists(atPath: path) else { throw ProbeFailure.invalidArgument }
      return ["value": WindowCapture.snapshot(windowId: windowId, path: path)]
    case "toolbarStates":
      return ["json": ToolbarLookup.devStates(windowId)]
    case "toolbarRead":
      guard let tabId = args["tabId"] as? String else { throw ProbeFailure.invalidArgument }
      let toolbar = ToolbarLookup.toolbar(windowId: windowId, tabId: tabId)
        ?? NativeSplitChrome.devLegacyToolbar(windowId: windowId, tabId: tabId)
      func hasEditor(_ view: NSView) -> Bool {
        String(describing: type(of: view)).contains("DeveloperUrlField") || view.subviews.contains(where: hasEditor)
      }
      var out: [String: Any] = ["extensions": toolbar?.describeExtensions() ?? [], "urlEditor": toolbar.map(hasEditor) ?? false,
        "urlRight": toolbar?.state.map { $0.geometry.urlRight as Any } ?? NSNull(), "infoPopover": ToolbarInfoPopover.describe() ?? NSNull()]
      if let toolbar, !toolbar.isHiddenOrHasHiddenAncestor, let frame = toolbar.window?.contentView?.superview {
        let points = toolbar.layoutAnchors.compactMapValues { rect -> [CGFloat]? in
          guard !rect.isEmpty else { return nil }
          let point = toolbar.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
          return [point.x, frame.bounds.height - point.y]
        }
        out["buttonPoints"] = points
        out["sidebarButtonPoint"] = points["button:sidebar"]
      }
      return ["json": String(decoding: try JSONSerialization.data(withJSONObject: out), as: UTF8.self)]
    case "bookmarkSyncFixture":
      guard let profile = args["profileId"] as? String, profile != "default", let scenario = args["scenario"] as? String,
        ["start", "end", "sameMillisecondFailedAck", "zeroPublicationAndAtomicReplacement", "linkLifetime"].contains(scenario)
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let fixture = try BookmarkSyncFixture(profile)
      if scenario == "start" || scenario == "end" {
        try await fixture.links(scenario == "start" ? fixture.link : nil)
        return ["ok": true]
      }
      guard let id = args["id"] as? String, fixture.syncLink(for: profile) == fixture.link else { throw ProbeFailure.invalidArgument }
      do { return try await fixture.run(id, scenario: scenario) }
      catch { return ["failure": String(describing: error), "scenario": scenario] }
    case "bookmarkWriter":
      guard let id = args["profileId"] as? String else { throw ProbeFailure.invalidArgument }
      return ["state": NativeBookmarkWriter.state(), "snapshot": try NativeBookmarkWriter.snapshot(profile: id)]
    case "bookmarkTree":
      guard let engine = args["engine"] as? String else { throw ProbeFailure.invalidArgument }
      let input = JSONValue.object(["operation": "tree", "engine": .string(engine)]).text()
      do { return ["tree": try await NativeBookmarkFaults.command(input)] }
      catch { return ["error": String(describing: error)] }
    case "bookmarkMutations":
      guard let id = args["profileId"] as? String, let token = args["requestId"] as? String, UUID(uuidString: token) != nil,
        let engine = args["engine"] as? String, let generation = args["generation"] as? String,
        let root = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"] else { throw ProbeFailure.invalidArgument }
      let url = URL(fileURLWithPath: root).appendingPathComponent("mutations-" + token + ".json")
      guard url.resolvingSymlinksInPath().path == url.path, let data = try? Data(contentsOf: url), data.count <= 4_194_304,
        let text = String(data: data, encoding: .utf8) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return try await NativeBookmarkWriter.submit(profile: id, mutationsJSON: text, engine: engine,
        generation: generation, requestID: token, includeDocument: false)
    case "profilePage":
      guard let id = args["profileId"] as? String, store.state.profiles[id] != nil,
        let engine = args["engine"] as? String, ["chromium", "webkit"].contains(engine),
        let url = args["url"] as? String, let parts = URLComponents(string: url),
        parts.scheme == "http", ["127.0.0.1", "localhost"].contains(parts.host ?? ""), parts.port != nil else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let options: JSONValue = ["profileId": .string(id), "url": "solara://newtab"]
      guard let tab = try store.dispatch(Command("newTab", [.string(windowId), options]), origin: .native).result?.string
      else { throw ProbeFailure.notReady }
      let patch: JSONValue = ["engine": .string(engine), "navigation": ["url": .string(url), "seq": 1, "fresh": true]]
      _ = try store.dispatch([Command("updateTab", [.string(tab), patch]), Command("switchProfile", [.string(windowId), .string(id)]),
        Command("activate", [.string(tab)])], origin: .native)
      return ["id": tab]
    case "retireProfile", "unloadProfile":
      guard let id = args["profileId"] as? String, store.state.profiles[id] != nil else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      if action == "retireProfile" {
        _ = try store.dispatch(Command("deleteProfile", [.string(id)]), origin: .native)
      } else {
        guard let fallback = args["fallback"] as? String, store.state.profiles[fallback] != nil else { throw ProbeFailure.invalidArgument }
        let order = [id] + store.state.profileOrder.filter { $0 != id }
        let tabs = store.state.tabs.values.filter { $0.profileId == id }.map(\.id)
        _ = try store.dispatch([Command("reorderProfiles", [JSONValue(order)]), Command("switchProfile", [.string(windowId), .string(fallback)]),
          Command("closeTabs", [JSONValue(tabs), ["lastClosesWindow": false]])], origin: .native)
      }
      return ["ok": true]
    case "menuCommand", "workspaceCommand":
      guard let command = args["command"] as? String,
        ["autofill", "copyQuoteLink", "copyUrl", "copyTabId", "copyUrlAsMarkdown", "emailPageLocation", "forceReload", "historyOffset",
         "openBookmark", "openFile", "returnToPinnedUrl", "toggleMute", "togglePageEngine", "viewSource", "zoomIn", "zoomOut", "zoomReset",
         "toggleSidebarIconsOnly", "cast", "devTools", "toggleDevTools", "switchProfile", "openLibraryPage", "bookmarkPage", "bookmarkAllTabs", "showHistory", "manageBookmarks", "findInPage", "findNext", "findPrevious", "findAndReplace", "jumpToSelection", "noSuchCommand",
         "focusCommandBar", "searchTabs", "tabSwitcher", "newTab", "newWindow", "newLittleSolara",
         "newIncognitoWindow", "mergeAllWindows", "reopenClosedWindow", "restoreClosed", "duplicateTab", "moveTabDown", "moveTabUp", "moveTabToWindow", "moveTabToProfile", "back", "forward", "reload", "reportBug", "stop", "closeTab", "closeWindow"].contains(command)
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let argument = args["argument"] as? String
      if action == "menuCommand" {
        _ = WindowDriver.dispatchMenu(command, argument: argument, windowId: windowId)
        return ["debug": true, "appearance": NSApp.appearance?.name.rawValue ?? "auto"]
      }
      return ["ok": NativeWorkspaceCommands.perform(command, arg: argument, windowId: windowId)]
    case "findBar":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId,
        let root = window.contentView else { throw ProbeFailure.tabGone }
      return ["bar": NativeFindBarView.inspect(root, tabId: id) as Any? ?? NSNull()]
    case "testClick":
      guard let x = args["x"] as? Double, let y = args["y"] as? Double,
        x.isFinite, y.isFinite else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      var click: [String: Any] = ["x": x, "y": y, "asKey": true, "queued": true, "wait": 100]
      if args["page"] as? Bool == true { click["in"] = "page" }
      return await withCheckedContinuation { reply in
        KeyEquivalents.click(windowId: windowId, click) { reply.resume(returning: $0) }
      }
    case "splitTabs":
      guard let ids = args["ids"] as? [String], (2...4).contains(ids.count),
        ids.allSatisfy({ store.state.tabs[$0]?.windowId == windowId }) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      let orientation = args["orientation"] as? String ?? "horizontal"
      guard ["horizontal", "vertical"].contains(orientation) else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("createSplit", [JSONValue(ids), .string(orientation)]), origin: .native)
      return ["id": result.result?.string as Any? ?? NSNull()]
    case "separateSplit":
      guard let id = args["id"] as? String else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = try store.dispatch(Command("separateSplit", [.string(id)]), origin: .native)
      return ["ok": true]
    case "littleFrame":
      try checkAction(window)
      _ = try store.dispatch(Command("setWindowFrame", [.string(windowId), [80, 80, 900, 640]]), origin: .native)
      return ["ok": true]
    case "findTiming":
      return ["trace": FocusHandoff.shared.trace, "delaysMs": NativeWorkspaceCommands.findFocusDelays,
        "expiries": NativeWorkspaceCommands.findFocusExpiries]
    case "closeFind":
      guard let tabId = args["tabId"] as? String, store.state.tabs[tabId]?.windowId == windowId else { throw ProbeFailure.tabGone }
      try checkAction(window)
      _ = try store.dispatch(Command("setFind", [.string(tabId), ["open": false, "count": .null, "active": 0]]), origin: .native)
      return ["ok": true]
    case "postKeys":
      guard let presses = args["presses"] as? [[String: Any]], (1...128).contains(presses.count) else { throw ProbeFailure.invalidArgument }
      if args["shortcut"] as? Bool == true {
        if shortcutSheet == nil || shortcutSheet !== window.attachedSheet { try checkAction(window) }
        for press in presses {
          guard let key = press["key"] as? String, key.utf8.count <= 8, let code = press["keyCode"] as? Int,
            (0..<128).contains(code), (0...5000).contains(press["after"] as? Int ?? 0) else { throw ProbeFailure.invalidArgument }
        }
        return await withCheckedContinuation { reply in
          KeyEquivalents.postFixtureKeys(windowId: windowId, window: window, presses: presses) { reply.resume(returning: ["times": $0]) }
        }
      }
      let flags: [String: NSEvent.ModifierFlags] = ["command": .command, "shift": .shift, "option": .option, "control": .control, "function": .function]
      var times: [Double] = []
      try checkAction(window)
      if let delay = args["findDelay"] as? Int, [280, 900].contains(delay) {
        NativeFindBarView.probeDelays[windowId] = delay
      }
      for press in presses {
        guard let key = press["key"] as? String, key.utf8.count <= 8,
          let code = press["keyCode"] as? Int, (0..<128).contains(code) else { throw ProbeFailure.invalidArgument }
        if let after = press["after"] as? Int, after > 0 {
          guard after <= 2000 else { throw ProbeFailure.invalidArgument }
          try await Task.sleep(for: .milliseconds(after))
          try checkAction(window)
        }
        let modifiers = NSEvent.ModifierFlags((press["modifiers"] as? [String] ?? []).compactMap { flags[$0] })
        let phase = press["phase"] as? String
        let types: [NSEvent.EventType] = phase == "down" ? [.keyDown] : phase == "up" ? [.keyUp] : [.keyDown, .keyUp]
        for type in types {
          guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: UInt16(code)) else { throw ProbeFailure.invalidArgument }
          NSApp.postEvent(event, atStart: false)
        }
        times.append(ProcessInfo.processInfo.systemUptime * 1000)
      }
      if let id = args["switchTo"] as? String {
        try await Task.sleep(for: .milliseconds(30))
        try checkAction(window)
        guard store.state.tabs[id]?.windowId == windowId else { throw ProbeFailure.tabGone }
        _ = try store.dispatch(Command("activate", [.string(id)]), origin: .native)
      }
      if args["clickPage"] as? Bool == true {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while NativeFindBarView.probeDelays[windowId] != nil {
          guard ProcessInfo.processInfo.systemUptime < deadline else { throw ProbeFailure.notReady }
          try await Task.sleep(for: .milliseconds(5))
          try checkAction(window)
        }
        return await withCheckedContinuation { reply in
          KeyEquivalents.click(windowId: windowId, ["in": "page", "x": 200, "y": 200, "queued": true, "asKey": true, "wait": 600]) { reply.resume(returning: $0) }
        }
      }
      return ["times": times]
    case "pageMute", "clearPageMute", "togglePageMute":
      guard Set(args.keys) == ["action", "windowId", "tabId"], let id = args["tabId"] as? String,
        let tab = store.state.tabs[id], tab.windowId == windowId else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      if action == "togglePageMute" {
        return ["applied": NativeTabMenu.sidebarAction("toggleMute", tabId: id, windowId: windowId)]
      }
      var result = await PageMuteRead.snapshot(id, webKit: tab.engine == "webkit", clear: action == "clearPageMute")
      result["stored"] = tab.muted
      result["ready"] = store.pageFacts(id)?.ready != nil
      result["reactNative"] = false
      return result
    case "closeCommandPanel":
      guard Set(args.keys) == ["action", "windowId"] else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = try store.dispatch(Command("closePanel", [.string(windowId)]), origin: .native)
      return ["applied": true]
    case "windowClick":
      guard Set(args.keys) == ["action", "windowId", "x", "y"], windowPoint(args, window: window) != nil,
        let x = args["x"] as? Double, let y = args["y"] as? Double else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return await withCheckedContinuation { reply in
        KeyEquivalents.click(windowId: windowId, ["x": x, "y": y, "asKey": true, "wait": 250]) { reply.resume(returning: $0) }
      }
    default:
      throw ProbeFailure.unsupported
    }
  }

  private static func media(_ action: String, _ args: [String: Any], _ windowId: String, _ window: NSWindow,
    _ store: Store) async throws -> [String: Any] {
    let tabId = args["tabId"] as? String ?? ""
    switch action {
    case "mediaRows":
      guard let kind = args["kind"] as? String, kind.hasPrefix("media.") || kind == "littleSolara.bar" else { throw ProbeFailure.invalidArgument }
      return ["json": NativeMedia.probe(kind: kind, windowId: windowId)]
    case "mediaSurfaces":
      return ["panes": NativePaneOverlays.describe(windowId), "sidebar": NativeSidebar.pages(windowId: windowId) ?? "null",
        "hover": NativeSidebarHoverCard.describe(windowId), "kinds": HostedViews.kinds]
    case "mediaHoverEnd":
      NotificationCenter.default.post(name: DevPointer.changed, object: nil)
      NativeSidebarHoverCard.dismiss(windowId)
      return ["ok": true]
    case "mediaPiP":
      if args["minimize"] as? Bool == true { PictureInPictureCenter.shared.minimize() }
      return ["holder": PictureInPictureCenter.shared.tabID ?? ""]
    case "mediaCapture":
      guard let operation = args["operation"] as? String else { throw ProbeFailure.invalidArgument }
      if operation == "state" { return NativeDisplayCapture.debugState() }
      guard store.state.tabs[tabId]?.windowId == windowId else { throw ProbeFailure.tabGone }
      switch operation {
      case "tab", "retarget", "stop":
        return ["ok": NativeDisplayCapture.debugAction(tabId, operation, args["target"] as? String ?? "", args["audio"] as? Bool ?? false)]
      case "cancel": return ["ok": NativeDisplayCapture.debugAction(tabId, "cancel", "", false)]
      case "request":
        guard let json = args["json"] as? String else { throw ProbeFailure.invalidArgument }
        return ["ok": NativeDisplayCapture.fixture(tabId, json)]
      case "bar":
        guard let target = args["target"] as? String else { throw ProbeFailure.invalidArgument }
        return ["ok": NativeDisplayCapture.fixtureBar(tabId, target)]
      default: throw ProbeFailure.invalidArgument
      }
    case "mediaCast":
      if let json = args["json"] as? String {
        guard store.state.tabs[tabId] != nil else { throw ProbeFailure.tabGone }
        return ["ok": NativeCast.fixture(tabID: tabId, json: json)]
      }
      return ["json": NativeCast.probe()]
    case "mediaScroll":
      guard let direction = args["direction"] as? String, ["down", "up"].contains(direction),
        let binding = PageIssuer.shared?.binding(tabId: tabId), let registration = binding.registration,
        store.state.tabs[tabId]?.windowId == windowId else { throw ProbeFailure.invalidArgument }
      AutoHideHost.scroll(windowId: windowId, registration: registration, direction: direction)
      return ["ok": true]
    case "mediaWindow":
      guard let url = args["url"] as? String, let parts = URLComponents(string: url), parts.scheme == "http",
        parts.host == "127.0.0.1", parts.port != nil else { throw ProbeFailure.invalidArgument }
      var options: JSONObject = ["incognito": true, "url": .string(url)]
      if let frame = args["frame"] as? [Double], frame.count == 4 { options["frame"] = .array(frame.map(JSONValue.number)) }
      let before = store.state
      guard let id = try store.dispatch(Command("createWindow", [.object(options)]), origin: .native).result?.string else { throw ProbeFailure.notReady }
      WindowFixtureProbe.materialize(before: before, after: store.state)
      return ["id": id]
    case "mediaSample", "mediaSwipe":
      return try await sampleCards(args, windowId, window)
    default: throw ProbeFailure.unsupported
    }
  }

  private static func sampleCards(_ args: [String: Any], _ windowId: String, _ window: NSWindow) async throws -> [String: Any] {
    guard let mode = args["mode"] as? String, ["hover", "leave", "press", "swipe", "restingClick"].contains(mode) else { throw ProbeFailure.invalidArgument }
    let duration = mode == "hover" ? 900 : mode == "leave" ? 1100 : mode == "press" ? 500 : 1100
    let start = ProcessInfo.processInfo.systemUptime
    var marks: [String: Double] = [:]
    var samples: [Any] = []
    var moved = false
    var down = false
    var up = false
    if mode == "swipe" {
      guard let sign = args["sign"] as? Int, (-1...1).contains(sign), let phase = args["phase"] as? String,
        ["ended", "cancelled"].contains(phase) else { throw ProbeFailure.invalidArgument }
      let steps: [[String: Any]] = [0, 18, 22, 22, 22, 0].enumerated().map { i, x in
        ["phase": i == 0 ? "began" : i == 5 ? phase : "changed", "dx": x * sign, "dy": 0, "atMs": i * 16, "timestampMs": i * 16]
      }
      ACSwipe.simulate(in: window, point: NSPoint(x: 120, y: 400), steps: steps, ignoreSystemPreference: true) { _ in }
    }
    while true {
      let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
      let json = NativeMedia.probe(kind: "media.sidebarPlayer", windowId: windowId)
      guard let rows = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]] else { throw ProbeFailure.notReady }
      if mode == "swipe" {
        let pages = NativeSidebar.pages(windowId: windowId) ?? "[]"
        let visible = rows.filter { $0["leaving"] as? Bool != true }
        let cards = visible.map { [$0["tabId"], $0["px"], $0["py"]].compactMap { $0 } }
        let sidebar = try JSONSerialization.jsonObject(with: Data(pages.utf8)) as? [[String: Any]] ?? []
        let placed = sidebar.filter { $0["id"] != nil && $0["made"] as? Bool == true }
        samples.append(["pages": placed.map { [$0["id"], $0["x"], $0["hidden"]].compactMap { $0 } },
          "player": sidebar.compactMap { $0["player"] }.first ?? NSNull(), "cards": cards] as [String: Any])
      } else {
        guard let point = args["point"] as? [Double], point.count == 2 else { throw ProbeFailure.invalidArgument }
        let x = point[0], y = point[1]
        let t = rows.first?["t"] as? Double
        samples.append(rows.map { row in
          ["id": row["tabId"], "t": row["t"], "py": row["py"], "px": row["px"], "o": row["opacity"], "peeking": row["peeking"]].compactMapValues { $0 }
        })
        if !moved && ms >= (mode == "hover" ? 80 : mode == "leave" ? 60 : 0) {
          moved = true
          marks[mode] = t
          _ = try pointerControl("pointer", args: ["windowId": windowId, "action": "pointer", "x": x, "y": y],
            windowId: windowId, window: window, checkAction: { _ in })
          _ = ACChromeWindowHost.devAction("mouse:moved:\(x),\(y)", window: window)
        }
        if mode == "restingClick" {
          _ = ACChromeWindowHost.devAction("mouse:down:\(x),\(y)", window: window)
          try await Task.sleep(for: .milliseconds(20))
          _ = ACChromeWindowHost.devAction("mouse:up:\(x),\(y)", window: window)
          return ["json": NativeMedia.probe(kind: "media.sidebarPlayer", windowId: windowId)]
        }
        if mode == "press", !down, ms >= 60 {
          down = true
          _ = ACChromeWindowHost.devAction("mouse:down:\(x),\(y)", window: window)
        }
        if mode == "press", !up, ms >= 120 {
          up = true
          _ = ACChromeWindowHost.devAction("mouse:up:\(x),\(y)", window: window)
          marks["up"] = t
        }
      }
      if ms >= Double(duration) { return ["out": samples, "marks": marks] }
      try await Task.sleep(for: .milliseconds(mode == "swipe" ? 8 : 3))
    }
  }

  private static func history(_ action: String, args: [String: Any], windowId: String, store: Store) async throws -> [String: Any] {
    let engine = args["engine"] as? String ?? ""
    guard engine.isEmpty || store.state.profiles.map.values.contains(where: { ($0.dataId ?? $0.id) == engine })
    else { throw ProbeFailure.invalidArgument }
    switch action {
    case "historyPage":
      let catalog = NativeHistoryCatalog.catalog
      guard catalog.supportsHistoryPages else { return ["page": NSNull()] }
      guard let query = args["query"] as? String, let limit = args["limit"] as? Int else { throw ProbeFailure.invalidArgument }
      let page = try await catalog.queryHistoryPage(engineProfile: engine, query: query, cursor: args["cursor"] as? String, limit: limit)
      return ["page": try JSONSerialization.jsonObject(with: JSONEncoder().encode(page))]
    case "historyImport", "historyAdd", "historyQuery":
      guard let payload = args["payload"] as? [String: Any] else { throw ProbeFailure.invalidArgument }
      let name = action == "historyImport" ? "ac_history_import" : action == "historyAdd" ? "ac_history_add" : "ac_history_query"
      let input = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
      let output: String = await withCheckedContinuation { reply in
        SolaraCoreEngineBridge.call(name, profile: engine, args: input) { reply.resume(returning: $0) }
      }
      guard let result = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else { throw ProbeFailure.notReady }
      if let prefix = args["countPrefix"] as? String, let rows = result["entries"] as? [[String: Any]] {
        let matches = rows.filter { ($0["u"] as? String)?.hasPrefix(prefix) == true }
        return ["count": matches.count, "duplicates": matches.filter { ($0["n"] as? Int) != 1 || ($0["v"] as? [Any])?.count != 1 }.count]
      }
      return result
    case "historyEnsure":
      let loaded: Bool = await withCheckedContinuation { reply in
        SolaraCoreHost.ensureProfile(engine) { reply.resume(returning: $0) }
      }
      return ["loaded": loaded]
    case "historyMigration":
      return NativeLegacyHistoryMigration.status
    case "historyCanonical":
      guard let url = args["url"] as? String else { throw ProbeFailure.invalidArgument }
      return ["url": try SolaraCoreEngineBridge.canonicalBookmarkURL(url) as Any? ?? NSNull()]
    case "historyFocus", "historyOpen":
      _ = try store.dispatch(Command("setFocusedWindow", [.string(windowId)]), origin: .native)
      return ["ok": action == "historyFocus" || NativeWorkspaceCommands.perform("showHistory", windowId: windowId)]
    case "historyWindow":
      return ["ok": NativeWorkspaceCommands.perform("newWindow", windowId: windowId)]
    case "historyNavigate", "historySelect":
      guard let id = args["tabId"] as? String, store.state.tabs[id]?.windowId == windowId,
        let url = args["url"] as? String else { throw ProbeFailure.invalidArgument }
      if action == "historySelect" { return ["ok": NativePageView.devHistorySelect(tabId: id, url: url)] }
      guard url == "solara://history" || url.hasPrefix("solara://history?q=") else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("navigate", [.string(id), .string(url)]), origin: .native)
      return ["ok": true]
    case "historyMutation":
      guard let operation = args["operation"] as? String else { throw ProbeFailure.invalidArgument }
      return ["ok": NativePageView.devHistoryMutation(windowId: windowId, action: operation, url: args["url"] as? String)]
    default: throw ProbeFailure.unsupported
    }
  }

  private static func extensions(_ action: String, args: [String: Any], windowId: String, window: NSWindow,
    store: Store, checkAction: (NSWindow) throws -> Void) async throws -> [String: Any] {
    let keys: Set<String> = ["action", "windowId"]
    func extensionId() throws -> String {
      guard let id = args["id"] as? String, id.utf8.count == 32, id.utf8.allSatisfy({ (97...112).contains($0) })
      else { throw ProbeFailure.invalidArgument }
      return id
    }
    switch action {
    case "extensionInstall":
      guard Set(args.keys) == keys.union(["path"]), let path = args["path"] as? String,
        let data = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"], ProbeFiles.realPath(path) == path,
        path.hasPrefix(data + "/"), FileManager.default.fileExists(atPath: path + "/manifest.json")
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.installExtension(path: path, profile: "") { reply.resume(returning: $0 as? [String: Any] ?? [:]) }
      }
    case "extensionUninstall":
      guard Set(args.keys) == keys.union(["id"]) else { throw ProbeFailure.invalidArgument }
      let id = try extensionId()
      try checkAction(window)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.uninstallExtension(id, profile: "") { reply.resume(returning: $0 as? [String: Any] ?? [:]) }
      }
    case "extensionRefresh":
      guard Set(args.keys) == keys else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = await NativeExtensionCatalog.refreshAndWait("", afterChange: false)
      return ["applied": true]
    case "extensionCatalog":
      guard Set(args.keys) == keys else { throw ProbeFailure.invalidArgument }
      let fields = Set(["id", "name", "pinned", "enabled"])
      let items = (NativeExtensionCatalog.catalog.lists[""] ?? []).map { row in
        PageValue(json: .object(JSONObject(row.filter { fields.contains($0.key) }))).foundation
      }
      return ["native": NativeExtensionCatalog.current, "polling": NativeExtensionCatalog.polling, "items": items]
    case "extensionPopup":
      guard Set(args.keys) == keys.union(["target"]), let target = args["target"] as? String,
        (1...128).contains(target.utf8.count) else { throw ProbeFailure.invalidArgument }
      guard var snapshot = ExtensionActionPopupRead.snapshot(windowId: target) else { return [:] }
      snapshot["windowKey"] = WindowHost.window(id: target)?.isKeyWindow == true
      return snapshot
    case "extensionOpen", "extensionPin":
      let id = try extensionId()
      var payload: JSONObject = ["id": .string(id), "windowId": .string(windowId)]
      if action == "extensionOpen" {
        guard Set(args.keys) == keys.union(["id", "tabId", "requiresActive"]),
          let tabId = args["tabId"] as? String, store.state.tabs[tabId]?.windowId == windowId,
          let requiresActive = args["requiresActive"] as? Bool else { throw ProbeFailure.invalidArgument }
        payload["command"] = "openExtension"
        payload["tabId"] = .string(tabId)
        payload["requiresActive"] = .bool(requiresActive)
      } else {
        guard Set(args.keys) == keys.union(["id"]) else { throw ProbeFailure.invalidArgument }
        payload["command"] = "setPinned"
        payload["profile"] = ""
        payload["pinned"] = true
      }
      try checkAction(window)
      let error: String? = await withCheckedContinuation { reply in
        NativeExtensionCommands.run(.object(payload)) { reply.resume(returning: $0) }
      }
      return ["applied": error == nil, "error": error as Any? ?? NSNull()]
    case "extensionClose", "extensionSidePanel", "extensionDismiss", "extensionSidebar", "extensionSidebarLayout":
      guard Set(args.keys) == keys else { throw ProbeFailure.invalidArgument }
      switch action {
      case "extensionClose":
        try checkAction(window)
        NativeExtensionActionPopup.close(windowId: windowId)
      case "extensionSidePanel":
        return ["extensionId": NativeExtensionSidePanel.extensionId(windowId: windowId) as Any? ?? NSNull()]
      case "extensionDismiss":
        NativeExtensionSidePanel.close(windowId)
        _ = NativeExtensionSheets.dev("dismissPins", nil, windowId)
      case "extensionSidebar":
        return SidebarAddressBars.shared.existing(windowId)?.sample() ?? [:]
      default:
        try checkAction(window)
        _ = try store.dispatch(Command("updateSettings", [["tabLayout": "sidebar", "addressBar": "sidebar"]]), origin: .native)
      }
      return ["applied": true]
    case "dismissPopupNavigation":
      guard Set(args.keys) == keys, let tabId = store.state.activeTabId(windowId) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = try store.dispatch(Command("navigate", [.string(tabId), "data:text/html,<title>Popup dismissed</title>"]), origin: .native)
      return ["applied": true]
    case "syncMenu":
      guard Set(args.keys) == keys.union(["choice"]), args["choice"] is NSNull ||
        ["renameSyncedWindow", "dontSyncWindow", "foldSyncedWindow"].contains(args["choice"] as? String ?? ""),
        let column = NativeSidebarShell.column(windowId) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      guard ShellContextMenuTest.input("arm", choice: args["choice"] as? String)["error"] == nil else { throw ProbeFailure.notReady }
      defer { _ = ShellContextMenuTest.input("clear", choice: nil) }
      column.showSyncMenu()
      for _ in 0..<40 {
        let model = ShellContextMenuTest.input("read", choice: nil)
        if model["items"] != nil { return model }
        try await Task.sleep(for: .milliseconds(25))
      }
      throw ProbeFailure.notReady
    case "extensionMenu":
      guard let source = args["source"] as? String, args["choice"] is NSNull ||
        ["name", "sidePanel", "options", "pin", "enable"].contains(args["choice"] as? String ?? "")
      else { throw ProbeFailure.invalidArgument }
      let choice = args["choice"] as? String
      try checkAction(window)
      let open: () -> Void
      if source == "command" {
        guard Set(args.keys) == keys.union(["id", "source", "choice"]) else { throw ProbeFailure.invalidArgument }
        let id = try extensionId()
        open = {
          NativeExtensionCommands.run(["command": "menu", "windowId": .string(windowId), "id": .string(id)])
        }
      } else {
        guard ["right", "left"].contains(source), Set(args.keys) == keys.union(["source", "choice", "x", "y"]),
          let position = windowPoint(args, window: window) else { throw ProbeFailure.invalidArgument }
        let button = source == "right" ? ",right" : ""
        open = {
          _ = ACChromeWindowHost.devAction("click:\(position)\(button)", window: window)
        }
      }
      guard ShellContextMenuTest.input("arm", choice: choice)["error"] == nil else { throw ProbeFailure.notReady }
      defer { _ = ShellContextMenuTest.input("clear", choice: nil) }
      open()
      for _ in 0..<40 {
        let model = ShellContextMenuTest.input("read", choice: nil)
        if model["items"] != nil { return model }
        try await Task.sleep(for: .milliseconds(25))
      }
      throw ProbeFailure.notReady
    case "extensionToolbar", "pageEngine", "togglePageEngine", "castToggle", "infoPopoverPress":
      guard Set(args.keys) == keys.union(["tabId"]), let tabId = args["tabId"] as? String,
        store.state.tabs[tabId]?.windowId == windowId else { throw ProbeFailure.tabGone }
      if action == "extensionToolbar" {
        let toolbar = ToolbarLookup.toolbar(windowId: windowId, tabId: tabId)
          ?? NativeSplitChrome.devLegacyToolbar(windowId: windowId, tabId: tabId)
        return ["extensions": toolbar?.describeExtensions() ?? [], "infoPopover": ToolbarInfoPopover.describe() as Any? ?? NSNull()]
      }
      if action == "pageEngine" {
        return ["engine": store.state.tabs[tabId]?.engine ?? "chromium", "browserId": store.pageFacts(tabId)?.ready?.browserId ?? 0]
      }
      try checkAction(window)
      if action == "togglePageEngine" {
        return ["applied": NativeWorkspaceCommands.perform("togglePageEngine", windowId: windowId)]
      }
      if action == "castToggle" { return ["applied": NativeCast.toggle(windowID: windowId, tabID: tabId)] }
      return ["applied": ToolbarInfoPopover.pressAction()]
    case "fakeActiveClicks", "windowMouse":
      try checkAction(window)
      let command: String
      switch action {
      case "fakeActiveClicks":
        guard Set(args.keys) == keys else { throw ProbeFailure.invalidArgument }
        command = "fakeActiveClicks"
      default:
        let required = keys.union(["x", "y", "phase"])
        guard required.isSubset(of: Set(args.keys)), Set(args.keys).isSubset(of: required.union(["count"])),
          let position = windowPoint(args, window: window),
          let phase = args["phase"] as? String,
          ["moved", "down", "up", "dragged", "otherdown", "otherup", "click", "rightClick"].contains(phase)
        else { throw ProbeFailure.invalidArgument }
        if let raw = args["count"] {
          guard let count = raw as? Int, (1...2).contains(count), ["down", "up"].contains(phase)
          else { throw ProbeFailure.invalidArgument }
          command = "mouse:\(phase):\(position),\(count)"
        } else if phase == "click" || phase == "rightClick" {
          command = "click:\(position)" + (phase == "rightClick" ? ",right" : "")
        } else {
          command = "mouse:\(phase):\(position)"
        }
      }
      return ["result": ACChromeWindowHost.devAction(command, window: window) as Any? ?? NSNull()]
    default:
      throw ProbeFailure.unsupported
    }
  }

  private static func windowPoint(_ args: [String: Any], window: NSWindow) -> String? {
    guard let content = window.contentView, let x = args["x"] as? Double, let y = args["y"] as? Double,
      x >= 0, y >= 0, x < content.bounds.width, y < content.bounds.height else { return nil }
    return "\(x),\(y)"
  }

  private static func sidebarChrome(_ action: String, args: [String: Any], windowId: String, window: NSWindow,
    store: Store, checkAction: (NSWindow) throws -> Void) async throws -> [String: Any] {
    let keys: Set<String> = ["action", "windowId"]
    switch action {
    case "sidebarColumn":
      guard Set(args.keys) == keys else { throw ProbeFailure.invalidArgument }
      let sidebar = NativeSidebarShell.column(windowId)?.describe()
      return ["value": sidebar as Any? ?? NSNull()]
    case "sidebarLayout":
      guard Set(args.keys) == keys else { throw ProbeFailure.invalidArgument }
      return ["value": NativeWindowShell.describe(windowId) as Any? ?? NSNull()]
    case "sidebarChromeState":
      guard Set(args.keys) == keys, let model = store.state.windows[windowId] else { throw ProbeFailure.invalidArgument }
      let state = store.state
      let ui = state.windowUi[windowId]
      return ["width": model.sidebarWidth ?? state.settings["sidebarWidth"]?.number ?? 190,
        "profileId": model.profileId, "panel": ui?.panelOpen == true, "downloadsOpen": ui?.downloadsOpen == true]
    default:
      break
    }
    try checkAction(window)
    let command: Command
    switch action {
    case "sidebarWidth":
      guard Set(args.keys) == keys.union(["width"]), let width = args["width"] as? Double,
        (160...600).contains(width) else { throw ProbeFailure.invalidArgument }
      command = Command("setWindowSidebar", [.string(windowId), ["sidebarWidth": .number(width), "sidebarIconsOnly": false]])
    case "sidebarAddress":
      guard Set(args.keys) == keys.union(["position"]), let position = args["position"] as? String,
        ["sidebar", "toolbar"].contains(position) else { throw ProbeFailure.invalidArgument }
      command = Command("updateSettings", [["addressBar": .string(position)]])
    case "sidebarAppearance":
      guard Set(args.keys) == keys.union(["appearance"]), let appearance = args["appearance"] as? String,
        ["auto", "light", "dark"].contains(appearance) else { throw ProbeFailure.invalidArgument }
      command = Command("updateSettings", [["appearance": .string(appearance)]])
    case "sidebarIcons":
      guard Set(args.keys) == keys else { throw ProbeFailure.invalidArgument }
      return ["applied": NativeWorkspaceCommands.perform("toggleSidebarIconsOnly", windowId: windowId)]
    case "sidebarProfileIcon":
      guard Set(args.keys) == keys.union(["profileId", "icon"]), let id = args["profileId"] as? String,
        ["default", "work"].contains(id), store.state.profiles[id] != nil else { throw ProbeFailure.invalidArgument }
      let icon: JSONValue
      if args["icon"] is NSNull {
        icon = .null
      } else {
        guard let value = args["icon"] as? String, (1...128).contains(value.utf8.count)
        else { throw ProbeFailure.invalidArgument }
        icon = .string(value)
      }
      command = Command("updateProfile", [.string(id), ["icon": icon]])
    case "sidebarOverflowProfiles":
      guard Set(args.keys) == keys.union(["add"]), let add = args["add"] as? Bool else { throw ProbeFailure.invalidArgument }
      if add {
        guard store.state.profileOrder.count == 2, store.state.profiles["default"] != nil else { throw ProbeFailure.invalidArgument }
        for index in 0..<6 {
          _ = try store.dispatch(Command("createProfile", [["name": .string("Overflow \(index)"),
            "icon": .string(index.isMultiple(of: 2) ? "symbol:briefcase.fill" : "🧭"), "shareWith": "default"]]), origin: .native)
        }
      } else {
        for id in store.state.profileOrder where store.state.profiles[id]?.name.hasPrefix("Overflow ") == true {
          _ = try store.dispatch(Command("deleteProfile", [.string(id)]), origin: .native)
        }
      }
      return ["applied": true]
    case "sidebarDownload":
      guard Set(args.keys) == keys.union(["operation"]), let operation = args["operation"] as? String
      else { throw ProbeFailure.invalidArgument }
      switch operation {
      case "add", "addReport":
        guard let data = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"], !data.isEmpty else { throw ProbeFailure.invalidArgument }
        let file = operation == "add" ? "a.pdf" : "report.pdf"
        command = Command("upsertDownload", [["id": "d1", "url": .string("https://example.com/\(file)"), "filename": .string(file),
          "path": .string(URL(fileURLWithPath: data).appendingPathComponent(file).path), "state": "finished",
          "paused": false, "received": 1, "total": 1, "speed": 0, "mimeType": "application/pdf"]])
      case "remove":
        command = Command("removeDownload", ["d1"])
      case "open", "close":
        command = Command("setDownloadsOpen", [.string(windowId), .bool(operation == "open")])
      default:
        throw ProbeFailure.invalidArgument
      }
    case "sidebarScrollGesture":
      guard Set(args.keys) == keys.union(["x", "y", "dx", "trackpad"]), windowPoint(args, window: window) != nil,
        let x = args["x"] as? Double, let y = args["y"] as? Double, let dx = args["dx"] as? Double,
        [-1000.0, 1000.0].contains(dx), let trackpad = args["trackpad"] as? Bool else { throw ProbeFailure.invalidArgument }
      let phases = trackpad ? ["began", "changed", "ended"] : ["wheel"]
      let steps = phases.map { ["phase": $0, "dx": ["wheel", "changed"].contains($0) ? dx : 0, "dy": 0, "dispatch": "app"] as [String: Any] }
      return await withCheckedContinuation { reply in
        _ = SwipeInput.perform(windowNumber: window.windowNumber, x: x, y: y, steps: steps, ignorePreference: true,
          shouldContinue: { WindowHost.window(id: windowId) === window }) { reply.resume(returning: $0) }
      }
    case "sidebarDragWindow":
      guard Set(args.keys) == keys.union(["opposite"]), let opposite = args["opposite"] as? Bool,
        let frame = store.state.windows[windowId]?.frame, frame.count == 4, frame[2] >= 560
      else { throw ProbeFailure.invalidArgument }
      let before = store.state
      let position: [Double] = [opposite ? frame[0] + frame[2] - 560 : frame[0], frame[1] + 80, 560, 420]
      guard let id = try store.dispatch(Command("createWindow", [["frame": .array(position.map(JSONValue.number)), "url": "about:blank"]]),
        origin: .native).result?.string,
        let tabId = try store.dispatch(Command("newTab", [.string(id), ["url": "about:blank", "background": true]]),
          origin: .native).result?.string else { throw ProbeFailure.notReady }
      WindowFixtureProbe.materialize(before: before, after: store.state)
      return ["windowId": id, "tabId": tabId]
    case "sidebarDragToWindow":
      guard Set(args.keys) == keys.union(["targetWindowId", "tabId", "x", "y", "opposite"]),
        let targetId = args["targetWindowId"] as? String, targetId != windowId, let target = WindowHost.window(id: targetId),
        let x = args["x"] as? Double, let y = args["y"] as? Double, windowPoint(args, window: target) != nil,
        let tabId = args["tabId"] as? String, store.state.tabs[tabId]?.windowId == windowId,
        let row = SidebarRefusalProbe.row(windowId: windowId, id: tabId), let rowX = row["x"], let rowY = row["y"],
        let rowWidth = row["width"], let rowHeight = row["height"], let opposite = args["opposite"] as? Bool
      else { throw ProbeFailure.invalidArgument }
      try checkAction(target)
      let sx = (rowX + rowWidth / 2).rounded()
      let sy = (rowY + rowHeight / 2).rounded()
      let tx = (target.frame.minX + x - window.frame.minX).rounded()
      let ty = (window.frame.maxY - target.frame.maxY + y).rounded()
      let points: [[Double]] = [[sx, sy], [sx + 10, sy + 6], [opposite ? -60 : window.frame.width + 60, sy],
        [tx, ty], [tx + 2, ty + 2], [tx, ty]]
      let path = points.map { "\($0[0]),\($0[1])" }.joined(separator: ";")
      return ["result": ACChromeWindowHost.devAction("drag:\(path)", window: window) as Any? ?? NSNull()]
    case "sidebarLinkDrop":
      guard Set(args.keys) == keys.union(["x", "y", "phase", "slot"]), windowPoint(args, window: window) != nil,
        let x = args["x"] as? Double, let y = args["y"] as? Double,
        let phase = args["phase"] as? String, ["move", "drop", "cancel"].contains(phase),
        let slot = args["slot"] as? String, ["header", "footer"].contains(slot) else { throw ProbeFailure.invalidArgument }
      let payload: [String: Any] = phase == "move" ? ["urls": ["https://example.com/\(slot)"]] : [:]
      return ["result": DevDragSession.act(windowId: windowId, action: phase, x: x, y: y, payload: payload)]
    default:
      throw ProbeFailure.unsupported
    }
    _ = try store.dispatch(command, origin: .native)
    return ["applied": true]
  }

  private static func pointerControl(_ action: String, args: [String: Any], windowId: String,
    window: NSWindow, checkAction: (NSWindow) throws -> Void) throws -> [String: Any] {
    guard Set(args.keys) == ["action", "windowId", "x", "y"], let content = window.contentView,
      let x = args["x"] as? Double, let y = args["y"] as? Double,
      x >= 0, y >= 0, x < content.bounds.width, y < content.bounds.height else { throw ProbeFailure.invalidArgument }
    try checkAction(window)
    switch action {
    case "pointer":
      let point = NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y)
      let screen = window.convertPoint(toScreen: content.convert(point, to: nil))
      NotificationCenter.default.post(name: DevPointer.changed, object: NSValue(point: screen))
      return ["applied": true]
    case "hit":
      return ["hit": ACChromeWindowHost.devAction("hit:\(x),\(y)", window: window) ?? ""]
    default:
      throw ProbeFailure.unsupported
    }
  }
}

private actor BookmarkFixtureFolder: SyncTransport {
  var files: [(id: String, payload: String)] = []
  private(set) var writes = 0
  func write(_ scope: String, _ payload: String) -> String {
    writes += 1
    let id = "fixture-\(writes)"
    files.append((id, payload))
    return id
  }
  func read(_ scope: String, _ known: [String]) -> Listing {
    Listing(files: files.filter { !known.contains($0.id) }, pending: [], damaged: [], present: files.map(\.id))
  }
  func remove(_ scope: String, _ ids: [String]) { files.removeAll { ids.contains($0.id) } }
}

private final class BookmarkSyncFixture: BookmarkSyncHost {
  let owner: NativeBookmarkSyncHost
  let profile: String
  let generation: UInt64
  let device = "native-acceptance"
  let folder = BookmarkFixtureFolder()
  let state = ScopeState()
  var link: String { "acceptance-\(profile)" }
  var revokeReplacement = false
  var refusals = 0

  init(_ profile: String) throws {
    guard let host = NativeBookmarkSyncHost(admitted: { true }), let generation = host.generation else { throw ProbeFailure.invalidArgument }
    self.profile = profile
    self.generation = generation
    owner = host
  }

  func snapshot(for profile: String) throws -> BookmarkSyncSnapshot? { try owner.snapshot(for: profile) }
  func syncLink(for profile: String) -> String? { owner.syncLink(for: profile) }
  func links(_ next: String?) async throws {
    guard try await owner.checkpointLinks(next.map { JSMap([(profile, $0)]) } ?? [:], generation: generation) else {
      throw ProbeFailure.invalidArgument
    }
  }
  func applyDurably(_ write: BookmarkSyncWrite, profile: String, binding: BookmarkSyncBinding) async throws -> Bool {
    if case .replace(let document, let revision, let observations) = write, revokeReplacement {
      guard let writer = NativeBookmarkOwner.writableCurrent else { throw ProbeFailure.notReady }
      try await links(link + "-revoked")
      do {
        _ = try await writer.replaceAsync(profile: profile, document: document, expectedRevision: revision,
          binding: .init(engine: binding.engine, generation: binding.generation),
          records: observations.map { ($0.key, $0.hlc) }, expectedLink: binding.link)
      } catch BookmarkWriterError.staleBinding {
        refusals += 1
      }
      try await links(link)
      return false
    }
    return try await owner.applyDurably(write, profile: profile, binding: binding)
  }

  func run(_ id: String, scenario: String) async throws -> [String: Any] {
    let key = "bm:" + id
    let now = { floor(Date().timeIntervalSince1970 * 1000) }
    let clock = Clock(device: device, now: now)
    func adapter() throws -> HostedBookmarksAdapter { try HostedBookmarksAdapter(host: self, profile: profile, device: device) }
    func cycle() async throws -> Int {
      let published = try await syncScope(scope: "bookmark-acceptance", state: state, transport: folder,
        adapters: [adapter()], clock: clock, device: device, now: now).published
      try await waitForWriter()
      return published
    }
    func read() throws -> BookmarkSyncSnapshot {
      guard let snapshot = try snapshot(for: profile), snapshot.ready else { throw ProbeFailure.notReady }
      return snapshot
    }
    func waitForWriter() async throws {
      for _ in 0..<300 {
        if try snapshot(for: profile)?.ready == true { return }
        try await Task.sleep(for: .milliseconds(25))
      }
      throw ProbeFailure.notReady
    }
    func edit(_ title: String) async throws -> BookmarkSyncFact {
      let mutation: JSONValue = [["method": "updateBookmark", "args": [.string(id), ["title": .string(title)]]]]
      _ = try await NativeBookmarkWriter.submit(profile: profile, mutationsJSON: mutation.bookmarkText(),
        engine: read().binding.engine, generation: String(read().binding.generation), requestID: nil)
      try await waitForWriter()
      guard let fact = try read().facts[key] else { throw ProbeFailure.invalidArgument }
      return fact
    }
    try await waitForWriter()
    _ = try await cycle()
    guard try read().facts[key] == nil, let base = state.records[key]?.v, var row = base.object else {
      return ["failure": "baseline did not publish and acknowledge the native fact"]
    }
    if scenario == "zeroPublicationAndAtomicReplacement" {
      let fact = try await edit("Older local")
      let before = state.base
      let at = fact.at + 1000
      let remote = editHLC(.init(at: at), "foreign-acceptance")
      let second = UUID().uuidString.lowercased()
      let other = "bm:" + second
      row["t"] = "Foreign newer"
      let first: JSONValue = ["k": .string(key), "h": .string(remote), "v": .object(row)]
      row["t"] = "Foreign second"
      row["u"] = "https://bookmark-sync-acceptance.example/second"
      row["pos"] = "z"
      let log: JSONValue = ["v": 1, "kind": "log", "device": "foreign-acceptance", "seq": 1, "at": .number(at),
        "ops": [first, ["k": .string(other), "h": .string(remote), "v": .object(row)]]]
      _ = await folder.write("bookmark-acceptance", log.bookmarkText())
      let writes = await folder.writes
      revokeReplacement = true
      var acceptedBoth = false
      for _ in 0..<100 {
        let published = try await cycle()
        guard published == 0, await folder.writes == writes else { return ["failure": "losing edit was published"] }
        let held = try read()
        let pending = [key, other].filter { state.unapplied.contains($0) }
        if !revokeReplacement && pending.isEmpty {
          acceptedBoth = true
          break
        }
        guard state.base == before, pending.count == 2, refusals <= 1,
          held.document["nodes"]?[id]?["title"] == "Older local", held.document["nodes"]?[second] == nil,
          held.facts[key]?.seq == fact.seq else {
          return ["failure": "non-atomic refusal", "baseUnchanged": state.base == before, "refusals": refusals,
            "held": pending.count, "retained": held.facts[key]?.seq == fact.seq]
        }
        if refusals == 1 { revokeReplacement = false }
        try await Task.sleep(for: .milliseconds(25))
      }
      guard acceptedBoth, refusals == 1 else { return ["failure": "replacement did not settle", "refusals": refusals] }
      let accepted = try read()
      guard accepted.document["nodes"]?[id]?["title"] == "Foreign newer", accepted.document["nodes"]?[second]?["title"] == "Foreign second",
        accepted.facts[key] == nil, [key, other].allSatisfy({ !state.unapplied.contains($0) }),
        try await edit("After atomic remote acceptance").after == remote else {
          return ["failure": "acceptance", "newer": accepted.document["nodes"]?[id]?["title"] == "Foreign newer",
            "second": accepted.document["nodes"]?[second]?["title"] == "Foreign second", "settled": accepted.facts[key] == nil,
            "held": [key, other].map { state.unapplied.contains($0) }]
        }
      return ["zeroPublication": await folder.writes == writes, "refusedNativeTransactions": refusals, "foreignWinner": true, "atomicRecordPredecessor": remote]
    }
    let lifetime = scenario == "linkLifetime"
    let title = lifetime ? "Current local" : "Pending after rejected ack"
    let fact = try await edit(title)
    let active = try adapter()
    let known = editHLC(.init(at: fact.at), device)
    let context = ExtractContext(base: { _ in base }, queued: { _ in false }, now: now(), known: { _ in true },
      remote: { _ in base }, stamp: { _ in known }, downloading: { false })
    guard let extraction = try await active.extract(context), extraction.stamp?(key) != nil,
      let durable = extraction.durable else { throw ProbeFailure.invalidArgument }
    let binding = try read().binding
    try await links(link + "-changed")
    let minted = lifetime ? editHLC(.init(at: fact.at + 10000), device) : known
    let rejected = try await !owner.applyDurably(.acknowledge([.init(key: key, seq: fact.seq, mintedHLC: minted)]), profile: profile, binding: binding)
    await durable([key], JSMap([(key, minted)]))
    guard rejected, try read().facts[key]?.seq == fact.seq else { throw ProbeFailure.invalidArgument }
    if lifetime {
      row["t"] = "Old link remote"
      let applied = try await active.apply([(key, .object(row))], [key], { _ in base },
        .init(known: { _ in true }, stamp: { _ in minted }, now: now(), horizon: 0, joined: true))
      guard applied == false, try await active.extract(context) == nil, try read().document["nodes"]?[id]?["title"]?.string == title,
        try read().facts[key]?.seq == fact.seq else { throw ProbeFailure.invalidArgument }
      return ["staleApplyRefused": applied == false, "factSequenceRetained": String(fact.seq)]
    }
    try await links(link)
    state.records[key] = SyncRecord(h: known, v: base, o: .init(device, 1))
    let count = try await cycle()
    guard let record = state.records[key], record.h > known, record.h == editHLC(.init(at: fact.at, after: known), device),
      record.v["t"]?.string == title, try read().facts[key] == nil else { throw ProbeFailure.invalidArgument }
    return ["rejectedAck": rejected, "previousHLC": known, "publishedHLC": record.h, "published": count]
  }
}
#endif
