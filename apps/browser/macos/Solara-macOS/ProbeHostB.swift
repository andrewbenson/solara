#if DEBUG && SOLARA_PROBES
import AppKit
import SolaraCore
import SolaraModel
import SolaraProbes
@testable import SolaraShell
import SolaraStore
import SolaraStoreAdapter
@testable import SolaraUI
@testable import SolaraSettingsAdapter

@MainActor
enum ProbeHostB {
  static func dispatch(_ request: ProbeRequest, checkGate: @escaping () throws -> Void,
    checkAction: @escaping (NSWindow) throws -> Void, reply: @escaping ([String: Any]) -> Void) {
    Task { @MainActor in
      do {
        try checkGate()
        let result = try await run(request, checkAction: checkAction)
        try checkGate()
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
      result["reactNative"] = ReactNativeLaunch.startsThisLaunch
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
      return ExtensionActionPopupRead.snapshot(windowId: target) ?? [:]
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
        let toolbar = NativeToolbarHostView.toolbar(windowId: windowId, tabId: tabId)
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
#endif
