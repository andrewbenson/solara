import AppKit
import SolaraShell
import Foundation
import SolaraModel
import SolaraStore
import SolaraUI

@MainActor
enum NativeToolTour {
  private static weak var host: ToolTourHost?
  private static weak var container: FlippedContainerView?
  private static var refreshTask: Task<Void, Never>?
  private static let stops: [ToolTourStop] = [
    .init(id: "commandBar", title: "Search or go anywhere",
      body: "Type a question, an address or the name of an open tab. ⌘L brings the command bar up from any page, and ⌘T opens a new tab.",
      anchored: true, radius: 20, pad: 6),
    .init(id: "tabs", title: "Your tabs live in the sidebar",
      body: "New tabs land here. Drag them to reorder or group them; right-click one to pin it, so it's always a click away.",
      anchored: true, placement: .right, radius: 10, pad: 4),
    .init(id: "sidebar", title: "Room to focus",
      body: "⌘S hides the sidebar. Move the pointer to the window's left edge to peek at your tabs while it's hidden.",
      anchored: true, radius: 9, pad: 3),
    .init(id: "split", title: "Two pages, side by side",
      body: "Drag a tab onto the page to split the window, or press ⌃⇧=. ⌃⇧] and ⌃⇧[ move between the panes.",
      anchored: true, placement: .inside, radius: 10, pad: -10),
    .init(id: "done", title: "You're all set",
      body: "Everything else is in the menu bar and in Settings (⌘,). You can take this tour again from the Help menu.",
      anchored: false),
  ]

  static func start(windowId: String) {
    end()
    guard let store = WorkspaceWrites.store, let root = WindowHost.contentView(windowId), let window = root.window else { return }
    NativeNewTabNotices.shared.closePage()
    let ownership = NativeStoreHandle.ownershipGeneration
    refreshTask = Task { [weak store, weak window, weak root] in
      guard let store, let window, let root else { return }
      @MainActor func current() -> Bool {
        !Task.isCancelled && WorkspaceWrites.store === store && NativeStoreHandle.ownershipGeneration == ownership &&
          WindowHost.window(id: windowId) === window && window.contentView === root &&
          !store.memory.closingWindows.contains(windowId)
      }
      guard current(), let browser = store.state.windows[windowId] else { return }
      let parent = NativeWindowShell.overlay(windowId) ?? WindowHost.embeddedContent(of: window) ?? root
      let surface = FlippedContainerView(frame: parent.bounds)
      surface.autoresizingMask = [.width, .height]
      let overlay = ToolTourHost()
      overlay.frame = surface.bounds
      overlay.autoresizingMask = [.width, .height]
      surface.addSubview(overlay)
      parent.addSubview(surface, positioned: .above, relativeTo: nil)
      let video = AppStartupPolicy.videoURL(page: AppEnvironment.systemInfo["videoTourURL"] as? String) != nil
      overlay.model.start(stops: stops, video: video, theme: theme(store.state, browser), anchors: anchors(windowId, state: store.state, root: surface))
      overlay.model.send = { [weak overlay, weak root, weak store, weak surface] action in
        guard let overlay, host === overlay, let root, let store, let surface, WorkspaceWrites.store === store,
          NativeStoreHandle.ownershipGeneration == ownership,
          WindowHost.contentView(windowId) === root, !store.memory.closingWindows.contains(windowId) else { return }
        switch action {
        case "next", "back":
          overlay.model.step(action == "next" ? 1 : -1, anchors: anchors(windowId, state: store.state, root: surface))
          if !overlay.model.active { end() }
        case "skip": end()
        case "video":
          end()
          _ = NativeAppStartup.shared.perform("videoTour", windowId: windowId)
        default: break
        }
      }
      container = surface
      host = overlay
      while current() {
        do { try await Task.sleep(for: .milliseconds(400)) } catch { break }
        guard current(), let browser = store.state.windows[windowId] else { break }
        overlay.model.refresh(anchors: anchors(windowId, state: store.state, root: surface), theme: theme(store.state, browser))
      }
      if host === overlay {
        host = nil
        container = nil
      }
      surface.removeFromSuperview()
    }
  }

  static func end() {
    refreshTask?.cancel()
    refreshTask = nil
    host?.model.end()
    container?.removeFromSuperview()
    host = nil
    container = nil
  }

  private static func theme(_ state: BrowserState, _ window: BrowserWindow) -> PageTheme {
    let look = NativeLayoutAppearance(state: state, profileId: window.profileId, incognito: window.incognito)
    return PageTheme(dark: look.dark, tokens: [:], panelShadowOpacity: look.panel.shadowOpacity)
  }

  private static func anchors(_ windowId: String, state: BrowserState, root: NSView) -> [String: CGRect] {
    guard let browser = state.windows[windowId], let tabId = state.activeTabId(windowId) else { return [:] }
    let nativeLayout = NativeWindowShell.nativeLayoutActive(windowId)
    var result = nativeLayout ? NativeWindowShell.host(windowId)?.tourAnchors(in: root) ?? [:] : [:]
    func topLeft(_ rect: CGRect) -> CGRect {
      root.isFlipped ? rect : CGRect(x: rect.minX, y: root.bounds.height - rect.maxY, width: rect.width, height: rect.height)
    }
    if let ntp = NativeNewTabHost.tourView(windowId: windowId, tabId: tabId), ntp.window === root.window {
      result["commandBar"] = ntp.hero.convert(ntp.hero.barFrame, to: root)
      result["split"] = ntp.convert(ntp.bounds, to: root)
    }
    if !nativeLayout {
      let topTabs = (browser.tabLayout ?? state.settings.string("tabLayout")) == "top"
      if browser.sidebarOpen, !topTabs {
        let page = NativeSidebarShell.column(windowId)?.host.view.current ?? NativeSidebar.hosts[windowId]?.view.current
        if let page, page.window === root.window, !page.isHiddenOrHasHiddenAncestor, let row = page.frameOf(tabId) {
          result["tabs"] = page.convert(row, to: root)
        }
      }
      if !topTabs, Splits.splitOf(state, tabId) == nil,
        let toolbar = NativeToolbarHostView.host(windowId: windowId, tabId: tabId)?.toolbar,
        toolbar.window === root.window, !toolbar.isHiddenOrHasHiddenAncestor, let button = toolbar.layoutAnchors["button:sidebar"] {
        result["sidebar"] = toolbar.convert(button, to: root)
      }
    }
    return result.filter { !$0.value.isEmpty }.mapValues(topLeft)
  }
}

#if DEBUG && SOLARA_PROBES
@MainActor
public enum ToolTourRead {
  public static func snapshot(windowId: String) -> [String: Any]? {
    guard let root = WindowHost.window(id: windowId)?.contentView else { return nil }
    func find(_ view: NSView) -> ToolTourHost? {
      if let host = view as? ToolTourHost { return host }
      for child in view.subviews {
        if let host = find(child) { return host }
      }
      return nil
    }
    guard let host = find(root) else { return nil }
    let model = host.model
    func rect(_ frame: CGRect) -> [CGFloat] { [frame.minX, frame.minY, frame.width, frame.height] }
    let card = model.cardHeight.map { CGRect(origin: model.cardOrigin, size: CGSize(width: ToolTourLayout.cardWidth, height: $0)) }
    return ["active": model.active, "visible": model.visible && !host.isHiddenOrHasHiddenAncestor,
      "index": model.index, "stops": model.stops.map(\.id),
      "card": card.map(rect) ?? NSNull(), "hole": rect(model.hole.rect),
      "target": model.target.map(rect) ?? NSNull(), "controls": model.controlFrames.mapValues(rect)]
  }

}
#endif
