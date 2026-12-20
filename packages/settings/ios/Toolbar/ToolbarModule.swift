import AppKit
import Foundation
import SolaraCore
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
enum ToolbarLaunch {

  static func install() {
    NativeExtensionCommands.install()
    NativeTranslation.shared.start()
    NativeExtensionCatalog.emit = { toolbar, menus in
      if toolbar { NativeToolbarPresenter.refreshContributions() }
      if menus {
        NativeSiteControls.shared.refresh()
        ShellMenus.refreshExtensions()
      }
    }
    NativeExtensionActionPopup.install()
    NativeExtensionCatalog.publish(force: true)
  }
}



@MainActor
enum ToolbarLookup {
  static func toolbar(windowId: String, tabId: String) -> ToolbarView? {
    NativeSplitChrome.toolbar(windowId: windowId, tabId: tabId) ?? fallback(windowId: windowId, tabId: tabId)
  }

  static func fallback(windowId: String, tabId: String) -> ToolbarView? {
    nil
  }

  static func extensionButton(_ event: NSEvent) -> ExtensionPopupButton? {
    guard let window = event.window, let root = window.contentView,
      let hit = root.superview?.hitTest(event.locationInWindow) else { return nil }
    let native = root.convert(event.locationInWindow, from: nil)
    let point = root.isFlipped ? native : CGPoint(x: native.x, y: root.bounds.height - native.y)
    for toolbar in toolbars(in: root) where hit.isDescendant(of: toolbar) {
      for item in toolbar.describeExtensions() {
        guard let id = item["id"] as? String, id.hasPrefix("ext:"), let frame = item["frame"] as? [CGFloat], frame.count == 4,
          CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3]).contains(point) else { continue }
        return ExtensionPopupButton(owner: ObjectIdentifier(hit), id: id, tabId: toolbar.state?.tabId)
      }
    }
    return nil
  }

  static func extensionAnchor(window: NSWindow, tabId: String?, extensionId: String, fallback: Bool = false) -> CGRect? {
    guard let root = window.contentView else { return nil }
    for toolbar in toolbars(in: root) where toolbar.state?.tabId == tabId {
      if let anchor = toolbar.extensionAnchor(extensionId, fallback: fallback) { return anchor }
    }
    return nil
  }

  private static func toolbars(in view: NSView) -> [ToolbarView] {
    guard !view.isHiddenOrHasHiddenAncestor, view.alphaValue > 0 else { return [] }
    if let toolbar = view as? ToolbarView { return [toolbar] }
    return view.subviews.flatMap { toolbars(in: $0) }
  }

  #if DEBUG
  static func devStates(_ windowId: String) -> String {
    guard SolaraCoreTestHooksAllowed(), let model = NativeStoreHandle.store?.state.windows[windowId] else { return "[]" }
    let states = model.tabIds.compactMap { toolbar(windowId: windowId, tabId: $0)?.state }
    guard let data = try? JSONEncoder().encode(states) else { return "[]" }
    return String(decoding: data, as: UTF8.self)
  }
  #endif
}

@MainActor
enum SidebarAddressBridge {
  private static var installed = false

  static func install() {
    guard !installed else { return }
    installed = true
    SidebarAddressBars.shared.onClick = { windowId, source, click in
      guard let presented = source.state else { return }
      let target = NativeStoreHandle.store?.state.activeTabId(windowId)
      if NativeStoreHandle.ownsWorkspace, presented.tabId != (target ?? "") { return }
      if click.id == "url", click.kind == .press,
        let store = WorkspaceWrites.store, !store.memory.closingWindows.contains(windowId),
        !source.isHiddenOrHasHiddenAncestor, let window = source.window, WindowHost.window(id: windowId) === window,
        store.state.windows[windowId] != nil,
        (target.flatMap { store.state.tabs[$0]?.url.isEmpty } ?? true) {
        if (try? store.dispatch(Command("openPanel", [.string(windowId), ""]), origin: .native)) != nil {
          NativeCommandPanels.refresh(windowId)
        }
        return
      }
      if NativeToolbarActions.perform(click, source: source, windowId: windowId, target: .window) { return }
      let bar = SidebarAddressBars.shared.existing(windowId)
      if let tabId = target, click.id == "urlEdit" || click.kind == .menu || bar?.state?.url?.developer == nil,
        NativeOmniboxActions.addressClick(click, windowId: windowId, tabId: tabId, view: bar) { return }
    }
    SidebarAddressBars.shared.onAnchors = { windowId, anchors in
      NativeWindowShell.host(windowId)?.scheduleLayoutProjection()
      let state = NativeStoreHandle.store?.state
      let tabId = state?.peeks[windowId]?.tabId ?? state?.activeTabId(windowId)
      NativeExtensionActionPopup.anchorsChanged(window: ShellDrag.window(windowId), tabId: tabId, anchors: anchors)
      NativeCommandPanels.layoutChanged(windowId)
    }
  }

  static func extensionAnchor(windowId: String, extensionId: String) -> CGRect? {
    let bars = SidebarAddressBars.shared
    guard let bar = bars.existing(windowId), !bar.isHiddenOrHasHiddenAncestor, let anchors = bars.anchors[windowId] else { return nil }
    return anchors[extensionId] ?? anchors["*"]
  }

  static func extensionButton(windowId: String, event: NSEvent) -> ExtensionPopupButton? {
    guard let bar = SidebarAddressBars.shared.existing(windowId), !bar.isHiddenOrHasHiddenAncestor,
      let root = event.window?.contentView, bar.window === event.window,
      let hit = root.superview?.hitTest(event.locationInWindow), hit.isDescendant(of: bar) else { return nil }
    let native = root.convert(event.locationInWindow, from: nil)
    let point = root.isFlipped ? native : CGPoint(x: native.x, y: root.bounds.height - native.y)
    guard let anchors = SidebarAddressBars.shared.anchors[windowId],
      let id = anchors.first(where: { key, rect in key != "*" && key != "field" && rect.contains(point) })?.key else { return nil }
    return ExtensionPopupButton(owner: ObjectIdentifier(hit), id: "ext:\(id)", tabId: nil)
  }
}

#if SOLARA_PROBES
@MainActor
public enum SidebarAddressBarRead {
  public static func snapshot(windowId: String) -> [String: Any]? {
    guard let view = SidebarAddressBars.shared.existing(windowId) else { return nil }
    let source = view.sample()
    return ["frame": source["frame"] ?? NSNull(), "field": source["field"] ?? NSNull(),
      "buttons": source["buttons"] ?? [], "claimed": SidebarAddressBars.shared.claimed(windowId),
      "inWindow": view.window != nil]
  }
}
#endif

#if SOLARA_PROBES
@MainActor
public enum ToolbarStateRead {
  public static func snapshot(windowId: String, tabId: String) -> [String: Any]? {
    guard let toolbar = ToolbarLookup.toolbar(windowId: windowId, tabId: tabId), let state = toolbar.state else { return nil }
    return ["tabId": state.tabId, "hidden": toolbar.isHiddenOrHasHiddenAncestor,
      "url": state.url.map { $0.host + $0.hoverTrail } ?? NSNull(),
      "identity": String(describing: ObjectIdentifier(toolbar)), "background": state.palette.background ?? NSNull(),
      "hairline": state.hairline, "stripes": state.stripes ?? NSNull(), "windowToolbar": state.windowToolbar ?? false,
      "reloadIcon": state.left.first(where: { $0.id == "reload" }).map { $0.icon as Any } ?? NSNull(),
      "zoomLabel": (state.url?.trailing.first(where: { $0.id == "zoom" })?.tooltip).map { $0 as Any } ?? NSNull()]
  }
}
#endif

#if SOLARA_PROBES
@MainActor
public enum ToolbarRead {
  public static func snapshot(windowId: String) -> [[String: Any]] {
    guard let model = NativeStoreHandle.store?.state.windows[windowId] else { return [] }
    var rows: [[String: Any]] = []
    for tabId in model.tabIds {
      guard let toolbar = ToolbarLookup.toolbar(windowId: windowId, tabId: tabId), let state = toolbar.state else { continue }
      rows.append(["tabId": state.tabId, "bare": state.bare, "urlHost": state.url.map { $0.host as Any } ?? NSNull(),
        "identity": String(describing: ObjectIdentifier(toolbar)), "background": state.palette.background ?? NSNull(),
        "hairline": state.hairline, "stripes": state.stripes ?? NSNull(), "windowToolbar": state.windowToolbar ?? false])
    }
    return rows
  }
}
#endif
