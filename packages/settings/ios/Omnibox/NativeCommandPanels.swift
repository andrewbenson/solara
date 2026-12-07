import AppKit
import SolaraModel
import SolaraOmnibox
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
enum NativeCommandPanels {
  private static var lifecycle: Int?
  private static weak var store: Store?
  private static var subscription: Int?
  private static var ownership = -1

  static func start() {
    guard lifecycle == nil else { return }
    lifecycle = NativeStoreHandle.subscribeLifecycle { bind() }
    _ = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { event in
      guard let window = event.object as? NSWindow else { return }
      let key = ObjectIdentifier(window)
      MainActor.assumeIsolated {
        guard let id = WindowHost.browserWindowIDs.first(where: { WindowHost.window(id: $0).map(ObjectIdentifier.init) == key }) else { return }
        refresh(id)
      }
    }
  }

  private static func bind() {
    let next = NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    let generation = NativeStoreHandle.ownershipGeneration
    guard next !== store || generation != ownership else { return }
    if let subscription { store?.unsubscribe(subscription) }
    for view in NativeOmniboxView.hosts.values.compactMap(\.view) where view.isWindowPanel { view.unmountPanel() }
    store = next
    ownership = generation
    subscription = next?.subscribe { [weak next] commit in
      let changes = commit.changes
      let all = ThemeScopeProjection.mayChange(changes) || !changes.settingsChanged.isEmpty || !changes.settingsRemoved.isEmpty
      let tabWindows = changes.tabs.upserted.compactMap { commit.state.tabs[$0]?.windowId }
      let affected = Set(changes.windowUi.upserted + changes.windowUi.removed + changes.windows.upserted +
        changes.windows.removed + changes.peeks.upserted + changes.peeks.removed + tabWindows)
      guard all || !affected.isEmpty else { return }
      Task { @MainActor in
        guard let next, store === next, ownership == generation else { return }
        let ids = all ? affected.union(WindowHost.browserWindowIDs) : affected
        for id in ids { refresh(id) }
      }
    }
    if next != nil {
      for id in WindowHost.browserWindowIDs { refresh(id) }
    }
  }

  static func layoutChanged(_ windowId: String) {
    guard let view = NativeOmniboxView.hosts[windowId]?.view, view.isWindowPanel else { return }
    FrameUpdates.schedule(view) { refresh(windowId) }
  }

  static func refresh(_ windowId: String) {
    let current = NativeOmniboxView.hosts[windowId]?.view
    if let current, !current.isWindowPanel {
      if let little = NativeLittleSolara.host(windowId), little.ownsPanel(current) { little.refresh() }
      return
    }
    guard NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen,
      let store = NativeStoreHandle.store, !store.memory.closingWindows.contains(windowId),
      let model = store.state.windows[windowId], !model.isSmall,
      let root = WindowHost.contentView(windowId), let window = root.window,
      let tabId = store.state.activeTabId(windowId), let tab = store.state.tabs[tabId] else {
      current?.unmountPanel()
      return
    }
    let state = store.state
    let shell = NativeWindowShell.host(windowId)
    let overlay: NSView? = shell?.shell.overlay
    let parent = overlay.flatMap { $0.window === window ? $0 : nil } ?? root
    let view: NativeOmniboxView
    if let current, current.superview === parent { view = current }
    else {
      current?.unmountPanel()
      view = NativeOmniboxView()
      view.mountWindowPanel(windowId: windowId, in: parent)
    }

    guard !view.bounds.isEmpty else { return }
    let projection = CommandPanelProjection(window: model, tab: tab, settings: state.settings, ui: state.windowUi[windowId])
    let opensTab = projection.newTabKind != nil
    let floating = projection.centred || opensTab
    let text = opensTab ? "" : projection.open ? projection.initialText : projection.url
    let batch = shell?.commandPanelAnchors
    let address = addressAnchor(in: view, windowId: windowId, tabId: tabId, model: model, settings: state.settings,
      shell: shell, batch: batch)
    let card = batch.flatMap { $0.anchors["content"] }.flatMap { frame in shell.map { view.convert(frame, from: $0.shell) } }
      ?? view.bounds.insetBy(dx: 6, dy: 6)
    let placement: OmniboxPanelPlacement
    let sidebar = !floating && address?.sidebar == true
    if !floating, let address {
      let insecure = NativeToolbarHostView.toolbar(windowId: windowId, tabId: tabId)?.state?.url?.insecure != nil
      placement = sidebar ? sidebarPlacement(address.frame, width: view.bounds.width)
        : toolbarPlacement(address.frame, width: view.bounds.width, text: text, insecure: insecure, hasField: !projection.url.isEmpty)
    } else {
      placement = centredPlacement(card)
    }
    let dark = ThemeScopeProjection.project(state, windowId: windowId).dark
    let attached = address != nil && (sidebar || !projection.url.isEmpty)
    let style = OmniboxPanelStyle(fill: CSSColor(dark ? "#2A2A2A" : "#FFFFFF")!,
      border: CSSColor(dark ? "rgba(255,255,255,0.1)" : "rgba(0,0,0,0.1)")!,
      shadowOpacity: dark ? 0.5 : 0.18, radius: sidebar ? 12 : 17, glass: !floating && (sidebar || !projection.url.isEmpty))
    let panel = NativeOmniboxPanel(open: projection.open, ready: !projection.open && !floating && !projection.developer && state.peeks[windowId] == nil && attached,
      tabId: tabId, text: text, placement: placement, style: style, variant: sidebar ? .sidebar : .panel, opensTab: opensTab, floating: floating)
    if panel.open, !view.panelShown { NativeSidebarHoverCard.dismiss() }
    view.projectPanel(panel, theme: NewTabTheme(dark: dark, tokens: [:]))
  }

  private struct AddressAnchor {
    let frame: CGRect
    let sidebar: Bool
  }

  private static func addressAnchor(in view: NSView, windowId: String, tabId: String, model: BrowserWindow, settings: Settings,
                                    shell: ShellHost?, batch: WindowAnchorBatch?) -> AddressAnchor? {
    if let shell, let batch, let frame = batch.anchors["url"], frame.width > 0,
      batch.snapshot.input.selectedTabId == tabId {
      return AddressAnchor(frame: view.convert(frame, from: shell.shell), sidebar: batch.snapshot.input.layout.addressBarInSidebar)
    }
    let preferences = WindowLayoutPreferences(window: model, settings: settings, nativeRail: shell != nil, legacyGuest: shell?.ownsNativeLayout != true)
    if preferences.addressBarInSidebar, let bar = SidebarAddressBars.shared.existing(windowId), bar.window === view.window,
      bar.fieldFrame.width > 0 {
      return AddressAnchor(frame: bar.fullScreenRect(bar.fieldFrame, to: view), sidebar: true)
    }
    guard let toolbar = NativeToolbarHostView.toolbar(windowId: windowId, tabId: tabId), toolbar.window === view.window,
      let band = toolbar.layoutAnchors["url"], band.width > 0 else { return nil }
    return AddressAnchor(frame: toolbar.fullScreenRect(band, to: view), sidebar: false)
  }

  private static func sidebarPlacement(_ anchor: CGRect, width: CGFloat) -> OmniboxPanelPlacement {
    let shown = anchor.minX >= 0 && anchor.maxX <= width
    let left = shown ? anchor.minX : 12
    let available = max(0, width - left - 12)
    return OmniboxPanelPlacement(left: left, top: anchor.minY, width: min(max(350, anchor.width + 137), available),
      from: shown ? anchor : nil)
  }

  private static func toolbarPlacement(_ anchor: CGRect, width: CGFloat, text: String,
                                       insecure: Bool, hasField: Bool) -> OmniboxPanelPlacement {
    let aligned = max(12, anchor.minX + (insecure ? 34.5 : 8) - OmniboxBarMetrics.panelTextLeft + 1.5)
    let lead = insecure ? 0 : schemeLead(text)
    let left = aligned - lead >= 12 ? aligned - lead : aligned
    let top = max(0.5, anchor.minY - 5.5) + 0.5
    let covering = anchor.maxX + 40 - left
    let available = max(0, width - left - 12)
    let from = hasField ? CGRect(x: anchor.minX, y: anchor.minY + 6.2, width: anchor.width, height: 30) : nil
    return OmniboxPanelPlacement(left: left, top: top, width: min(max(420, covering), available), from: from)
  }

  private static func centredPlacement(_ card: CGRect) -> OmniboxPanelPlacement {
    let width = max(0, NewTabLayout.barWidth(card.width))
    return OmniboxPanelPlacement(left: card.midX - width / 2, top: card.minY + max(12, (card.height * 0.22).rounded()),
      width: width, from: nil)
  }

  private static func schemeLead(_ text: String) -> CGFloat {
    guard let scheme = text.range(of: "^[a-z][a-z0-9+.-]*://", options: [.regularExpression, .caseInsensitive]),
      scheme.upperBound < text.endIndex else { return 0 }
    let host = breadcrumb(text).host
    guard !host.isEmpty, let at = text.range(of: host, range: scheme.upperBound..<text.endIndex)?.lowerBound else { return 0 }
    return CGFloat(URLPrefixWidths.width(prefix: String(text[..<at]), in: text, size: Double(OmniboxBarMetrics.panelTextSize)))
  }
}
