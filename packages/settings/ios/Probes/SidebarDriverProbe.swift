#if DEBUG && SOLARA_PROBES
import AppKit
import Foundation
import SolaraModel
import SolaraStore

@MainActor
public enum SidebarDriverProbe {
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
