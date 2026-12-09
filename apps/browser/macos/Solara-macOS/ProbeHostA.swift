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

@MainActor
enum ProbeHostA {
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
      "downloads": [], "downloadHover": [], "seedDownloads": [], "downloadsOpen": ["open"],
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
      "realization": [], "motion": [], "bulk": ["operation"], "pointer": ["x", "y"],
      "group": ["name"], "card": ["groupId"], "select": ["active", "selection"],
      "pinTile": ["tabId"], "pins": [], "pinPalette": [], "edge": ["x", "y"], "edgeActive": ["active"],
      "createWindow": [], "closeWindow": [], "closeSidebar": [], "edgeStats": ["reset"],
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
    default: try checkAction(window)
    }
    switch action {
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
