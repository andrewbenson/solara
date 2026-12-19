#if DEBUG && SOLARA_PROBES
import AppKit
import Foundation
import SolaraModel
import SolaraStore
import SolaraUI

@MainActor
public enum SidebarDriverProbe {
  public static func dragState(_ windowId: String) throws -> Any {
    try JSONSerialization.jsonObject(with: Data(NativeSidebarDrag.startProbe(windowId).utf8), options: .fragmentsAllowed)
  }

  public static var menuCount: Int { NativeTabMenu.handled }
  public static func linkTexts(_ action: String) -> [String] { NativeLinkCommands.probe(action) }

  public static func hoverId() -> String? { NativeSidebarHoverCard.probeId }

  public static func hoverCard() throws -> Any {
    try JSONSerialization.jsonObject(with: Data(NativeSidebarHoverCard.describe("w1").utf8), options: .fragmentsAllowed)
  }

  public static func memory(_ spec: String) { NativeTabMemory.devSet(spec) }

  public static func playing() throws -> Any {
    try JSONSerialization.jsonObject(with: Data(NativeMedia.probe(kind: "media.nowPlaying", windowId: "w1").utf8))
  }

  public static func hoverTrace(_ sample: [Double], entering: Bool, done: @escaping ([[Any]]) -> Void) {
    let start = ProcessInfo.processInfo.systemUptime
    var change: Double?
    var rows = [[Any]]()
    Task { @MainActor in
      while true {
        try? await Task.sleep(for: .milliseconds(4))
        let now = ProcessInfo.processInfo.systemUptime
        if change == nil && entering == (hoverId() != nil) { change = now }
        let raw = NativeSidebarHoverCard.presented("w1", at: CGPoint(x: sample[0], y: sample[1]),
          width: sample[2]...sample[3], height: sample[4]...sample[5])
        if let p = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] {
          rows.append([now, p["opacity"] ?? NSNull(), p["scale"] ?? NSNull(), p["probeSequence"] ?? NSNull(), p["rect"] ?? NSNull()])
        }
        if now - start > 3 || change.map({ now - $0 > 0.4 }) == true {
          done(rows.map { row in [((row[0] as? Double ?? start) - (change ?? start)) * 1000] + Array(row.dropFirst()) })
          return
        }
      }
    }
  }

  public static func undoToast(_ id: String) -> Bool { NativeSplitChrome.performToastProbe(id) }

  public static func folderPrompt(_ id: String?) {
    NativeWorkspaceRename.folderPromptWindow = id
  }

  public static func tabPickers(_ id: String) throws -> [String: Any] {
    var state = try JSONSerialization.jsonObject(with: Data(NativeTabPickers.describe(id).utf8)) as? [String: Any] ?? [:]
    state["command"] = NativeTabFocusCommands.switcherProbe(id)
    return state
  }

  public static func scroll(_ id: String, y: Double) -> Bool {
    guard let page = NativeSidebarDrag.page(id) else { return false }
    SidebarDragController.of(page).scroll(to: y)
    NativeSidebarDrag.refresh(id)
    return true
  }

  public static func escapeDrag() { SidebarDragHub.escape() }

  public static func rename(_ id: String, tabId: String, group: Bool = false) -> Bool {
    NativeWorkspaceRename.begin(windowId: id, kind: group ? .group : .tab, id: tabId)
  }

  public static func pressRow(_ id: String, tabId: String) -> Bool {
    NativeSidebar.hosts[id]?.view.current?.probeAccessibility(key: "t:" + tabId, action: "press") ?? false
  }

  public static func revealHeld(_ id: String) -> Bool? { NativeLayoutChrome.devRevealHeld(id) }

  public static func pickerState(_ id: String) throws -> [String: Any] {
    let data = Data(NativeSidebarIconPicker.describe(id).utf8)
    return ["picker": try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed),
      "open": NativeSidebarIconPicker.isOpen(id)]
  }

  public static func pickerOpen(_ windowId: String, kind: String, id: String) {
    NativeSidebarIconPicker.open(windowId: windowId, kind: kind, id: id)
  }

  public static func pickerInput(_ windowId: String, input: String) {
    NativeSidebarIconPicker.devInput(windowId, input)
  }

  public static func realization(_ id: String) -> [String: Any]? {
    NativeSidebar.hosts[id]?.view.probeRealization()
  }

  public static func motion(_ id: String) throws -> [String: Any]? {
    guard let value = NativeSidebar.motion(windowId: id) else { return nil }
    return try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any]
  }

  public static var groupActions: Int { NativeGroupActions.handled }
  public static var groupMenus: Int { NativeGroupMenu.handled }

  public static func groupCard(_ id: String, group: String?) {
    if let group {
      NativeSidebarHoverCard.row(windowId: id, kind: "group", id: group)
    } else {
      NativeSidebarHoverCard.dismiss(id)
    }
  }

  public static func pointer(_ window: NSWindow, x: Double, y: Double) -> Bool {
    guard let content = window.contentView else { return false }
    let local = NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y)
    let point = NSValue(point: window.convertPoint(toScreen: content.convert(local, to: nil)))
    NotificationCenter.default.post(name: Notification.Name("SolaraDevPointerChanged"), object: point)
    return true
  }

  public static func pinFromPalette(_ windowId: String) -> Bool {
    NativeWorkspaceCommands.perform("togglePinnedRow", windowId: windowId)
  }

  public static func startDragProbe(_ windowId: String) -> Bool {
    NativeSidebarDrag.startProbe(windowId) != "null"
  }

  public static func materialize(before: BrowserState, after: BrowserState) {
    NativeWorkspaceCommands.materializeChanges(before: before, after: after)
  }
}
#endif
