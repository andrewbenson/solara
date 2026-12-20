import AppKit
import SolaraShell
import Foundation
import SolaraModel
import SolaraStore
import SolaraUI

@MainActor
enum NativeSidebarDock {
  static let topic = "sidebar.dock"
  private static var docks: [String: SidebarDock] = [:]

  nonisolated static var enabled: Bool { NativeSidebarShell.enabled }

  static func register() {
  }

  static func adopt(_ dock: SidebarDock, windowId: String) { docks[windowId] = dock }

  static func release(_ dock: SidebarDock, windowId: String) {
    if docks[windowId] === dock { docks[windowId] = nil }
  }

  static func dock(_ windowId: String) -> SidebarDock? { docks[windowId] }

  static func legacyPeekEdge(_ windowId: String) -> CGFloat? {
    nil
  }

  static func peekCovers(_ windowId: String, point: CGPoint) -> Bool {
    if !NativeWindowShell.nativeLayoutActive(windowId), let right = legacyPeekEdge(windowId), point.x < right { return true }
    return docks[windowId]?.shell.sidebarPeekCoverage?.contains(point) == true
  }

  static func describe(_ windowId: String) -> [String: Any]? {
    guard let dock = docks[windowId] else { return nil }
    return [
      "dock": dock.dockValue, "moving": dock.moving, "live": dock.peek.live, "slide": dock.slideValue,
      "watching": dock.watchingHold.map { Double($0) } ?? NSNull(),
      "coverage": dock.shell.sidebarPeekCoverage.map { [$0.minX, $0.minY, $0.width, $0.height] } ?? NSNull(),
      "side": dock.shell.input.sidebarSide.rawValue,
      "column": dock.panel.content != nil ? "panel" : dock.shell.view(in: .sidebar) == nil ? "none" : "slot",
    ]
  }

  static func panePopoverHeld(_ windowId: String, addressInSidebar: Bool, state: BrowserState?) -> Bool {
    guard addressInSidebar, let tabId = state?.activeTabId(windowId) else { return false }
    return NativeSelectionTools.popoverSnapshot()[tabId] != nil
  }

  static func railShown(_ windowId: String) -> Bool {
    guard let state = NativeStoreHandle.store?.state, let window = state.windows[windowId] else { return false }
    return window.effectiveSidebarIconsOnly(state.settings)
  }

}
