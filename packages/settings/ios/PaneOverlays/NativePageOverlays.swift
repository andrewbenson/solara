import AppKit
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
final class NativePageOverlays {
  static let shared = NativePageOverlays()

  private struct PageFacts {
    var identity: PageIdentity
    var blocked = 0
  #if DEBUG && SOLARA_PROBES
    var screen = false
    var crash: String?
  #endif
    var camera = false
    var microphone = false
  }

  struct Appearance {
    let dark: Bool
    var tokens: [String: String] { NewTabTheme.standardTokens(dark: dark) }
    var panel: String { dark ? "#2A2A2A" : "#FFFFFF" }
    var panelBorder: String { dark ? "#FFFFFF1A" : "#0000001A" }
  }

  private struct Zoom {
    let view: PanePopover<ZoomPanelView>
    let revision: UInt64
  }

  private var lifecycle: Int?
  private weak var store: Store?
  private var observer: Int?
  private var finds: [String: NativeFindBarView] = [:]
  private let selections = NativeSelectionOverlays()
  private var zooms: [String: Zoom] = [:]
  private var sites: [String: NativeSiteMenu] = [:]
  private var facts: [String: PageFacts] = [:]

  var activeCaptureCount: Int {
    facts.values.filter { $0.camera || $0.microphone }.count
  }

  #if DEBUG && SOLARA_PROBES
  func probeDetails(_ id: String) -> [String: Any] {
    let state = PageIssuer.shared?.runtimeState(tabId: id)
    let page = facts[id]
    return ["blocked": page?.blocked ?? 0, "mediaAccess": ["screen": page?.screen == true], "fullscreen": state?.fullscreen == true,
      "crashed": state?.crashed == true ? ["reason": page?.crash ?? ""] as Any : NSNull(),
      "status": NativePageStatus.shared.probeText(id)]
  }
  #endif
  func start() {
    guard lifecycle == nil else { return }
    for name in [PaneOverlays.changed, TabSlots.changed, Notification.Name("SolaraMenuShortcutsChanged")] {
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.schedule() }
      }
    }
    _ = NativeSelectionTools.observe { [weak self] in self?.schedule() }
    _ = PageRegistry.shared.observe { [weak self] event in
      guard let self else { return }
      if case .retired(let registration) = event,
        self.facts[registration.tabID]?.identity.registrationGeneration == registration.registrationGeneration {
        self.facts[registration.tabID] = nil
      }
      self.schedule()
    }
    PageIssuer.lifecycleObservers.append { [weak self] _, binding, event, value in
      guard let self else { return }
      let id = binding.tabId
      var page = self.facts[id].flatMap { $0.identity == binding.identity ? $0 : nil } ?? PageFacts(identity: binding.identity)
      switch event {
      case "onMediaAccess":
  #if DEBUG && SOLARA_PROBES
        page.screen = value["screen"]?.bool == true
  #endif
        page.camera = value["camera"]?.bool == true
        page.microphone = value["microphone"]?.bool == true
      case "onContentBlocked":
        page.blocked = value["count"]?.int ?? 0
      case "onDocumentCommitted", "onPagePhysicalReplaced", "onDiscarded", "onCrashed":
        page = PageFacts(identity: binding.identity)
        #if DEBUG && SOLARA_PROBES
        if event == "onCrashed" { page.crash = value["reason"]?.string }
        #endif
      case "onFullscreen", "onReady":
        break
      default:
        return
      }
      self.facts[id] = page
      self.schedule()
    }
    lifecycle = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.bind() }
    bind()
  }

  func schedule() {
    FrameUpdates.schedule(self) { [weak self] in self?.render() }
  }

  private func bind() {
    let current = NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen ? NativeStoreHandle.store : nil
    if current !== store {
      if let observer { store?.unsubscribe(observer) }
      clear()
      store = current
      observer = current?.subscribe { [weak self] commit in
        let changes = commit.changes
        guard !changes.tabs.isEmpty || !changes.windows.isEmpty || !changes.profiles.isEmpty ||
          !changes.find.isEmpty || !changes.splits.isEmpty || !changes.peeks.isEmpty || changes.lists.contains("ui") || changes.settings else { return }
        Task { @MainActor in self?.schedule() }
      }
    }
    schedule()
  }

  private func clear() {
    finds.values.forEach { $0.removeFromSuperview() }
    selections.retainOnly([])
    zooms.values.forEach { $0.view.wrap.removeFromSuperview() }
    sites.values.forEach { $0.close(); $0.popover.removeFromSuperview() }
    finds.removeAll()
    zooms.removeAll()
    sites.removeAll()
    facts.removeAll()
  }

  private func render() {
    guard let store, NativeStoreHandle.store === store, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen else { return }
    let state = store.state
    let shown = Set(NativeSelectionTools.shownSelectionTabIds)
    let popovers = NativeSelectionTools.popoverSnapshot()
    let demanded = Set(state.find.compactMap { $0.value.json["open"]?.bool == true ? $0.key : nil })
      .union(shown).union(popovers.compactMap { ["zoom", "siteControls"].contains($0.value) ? $0.key : nil }).union(sites.keys)
    var visible: Set<String> = []
    for tabId in demanded {
      guard let tab = state.tabs[tabId], let window = state.windows[tab.windowId],
        !store.memory.closingWindows.contains(window.id), window.keptOnClose != true, window.profileId == tab.profileId
      else { continue }
      let paneIds = Splits.visiblePaneIds(state, windowId: window.id)
      let peek = state.peeks[window.id]?.tabId == tabId
      guard peek || paneIds.contains(tabId),
        let slot = slot(window.id, tabId, peek: peek) else { continue }
      visible.insert(tabId)
      let look = Appearance(dark: ThemeScopeProjection.project(state, windowId: window.id, pageProfileId: tab.profileId).dark)
      let addressInSidebar = NativeWindowShell.host(window.id)?.shell.input.addressBarInSidebar
        ?? WindowLayoutPreferences(window: window, settings: state.settings, nativeRail: false, legacyGuest: true).addressBarInSidebar
      let leading = peek || window.isSmall || addressInSidebar
      updateFind(tabId, windowId: window.id, state: PageMountProjection.openFind(state, windowId: window.id, tabId: tabId, paneTabIds: paneIds),
        look: look, slot: slot)
      updateSelection(tabId, shown: shown.contains(tabId), look: look, slot: slot)
      updateZoom(tabId, shown: popovers[tabId] == "zoom", zoom: tab.zoom, look: look, slot: slot,
        placement: placement(window.id, tabId, kind: "zoom", width: 236, leading: leading, slot: slot))
      updateSite(tabId, shown: popovers[tabId] == "siteControls", look: look, slot: slot,
        placement: placement(window.id, tabId, kind: "siteControls", width: 288, leading: leading, slot: slot))
    }
    for id in finds.keys where !visible.contains(id) { finds.removeValue(forKey: id)?.removeFromSuperview() }
    selections.retainOnly(visible)
    for id in zooms.keys where !visible.contains(id) { zooms.removeValue(forKey: id)?.view.wrap.removeFromSuperview() }
    for id in sites.keys where !visible.contains(id) {
      guard let site = sites.removeValue(forKey: id) else { continue }
      site.dismiss()
      site.popover.removeFromSuperview()
    }
    facts = facts.filter { state.tabs[$0.key] != nil }
  }

  private func slot(_ windowId: String, _ tabId: String, peek: Bool) -> NSView? {
    guard let window = WindowHost.window(id: windowId) else { return nil }
    func visible(_ view: NSView?) -> NSView? {
      guard let view, view.window === window, !view.isHiddenOrHasHiddenAncestor, !view.bounds.isEmpty else { return nil }
      return view
    }
    if let slot = visible(NativePaneOverlays.nativePromptSlot(windowId, tabId)) { return slot }
    if !peek, let slot = visible(NativePageView.inlinePane(tabId: tabId, window: window)) { return slot }
    let page = peek ? PageIssuer.shared?.binding(tabId: tabId)?.owner as? NSView : TabPoolHost.shared.pageView(tabId)
    return visible(page?.superview)
  }

  private func placement(_ windowId: String, _ tabId: String, kind: String, width: Double, leading: Bool, slot: NSView) -> PopoverPlacement {
    let pane = PopoverPlacement(width: width, top: 8, right: leading ? nil : 8, left: leading ? 8 : nil)
    guard leading, store?.state.activeTabId(windowId) == tabId else { return pane }
    if let host = NativeWindowShell.host(windowId), let anchor = host.panePopoverAnchor(kind) {
      let point = slot.convert(anchor, from: host.shell)
      return PopoverPlacement(width: width, top: slot.isFlipped ? point.y : slot.bounds.height - point.y, left: point.x)
    }
    if let edge = NativeSidebarDock.legacyPeekEdge(windowId) {
      let left = slot.convert(CGPoint(x: edge, y: 0), from: nil).x + 8
      return PopoverPlacement(width: width, top: 8, left: max(8, min(left, slot.bounds.width - width - 8)))
    }
    return pane
  }

  private func updateFind(_ tabId: String, windowId: String, state: FindState?, look: Appearance, slot: NSView) {
    guard let state else {
      finds.removeValue(forKey: tabId)?.removeFromSuperview()
      return
    }
    if finds[tabId]?.windowId != windowId { finds.removeValue(forKey: tabId)?.removeFromSuperview() }
    let view = finds[tabId] ?? NativeFindBarView(windowId: windowId, tabId: tabId)
    finds[tabId] = view
    PaneOverlayHost.place(view, in: slot, bottom: false)
    view.update(state.json, look: look)
  }

  private func updateSelection(_ tabId: String, shown: Bool, look: Appearance, slot: NSView) {
    let theme: [String: Any] = ["dark": look.dark, "icon": look.tokens["icon"] ?? "", "textPrimary": look.tokens["textPrimary"] ?? ""]
    selections.update(tabId, shown: shown, theme: theme, slot: slot)
  }

  private func updateZoom(_ tabId: String, shown: Bool, zoom: Double, look: Appearance, slot: NSView, placement: PopoverPlacement) {
    let revision = NativeSelectionTools.zoomRevision(tabId)
    if !shown || zooms[tabId]?.revision != revision {
      zooms.removeValue(forKey: tabId)?.view.wrap.removeFromSuperview()
    }
    guard shown else { return }
    let view: PanePopover<ZoomPanelView>
    if let existing = zooms[tabId] {
      view = existing.view
    } else {
      view = PanePopover(ZoomPanelView(frame: .zero))
      view.wrap.autoresizingMask = [.width, .height]
      view.body.onHeight = { [weak view] in view?.setHeight($0) }
      view.popover.onDismiss = { NativeSelectionTools.dismissZoom(tabId, revision: revision) }
      zooms[tabId] = Zoom(view: view, revision: revision)
    }
    let identity = PageIssuer.shared?.binding(tabId: tabId)?.identity
    view.body.onEvent = { event in
      if case .step(let step) = event { NativeSelectionTools.zoom(tabId, identity: identity, step: Double(step)) }
    }
    view.place(in: slot)
    view.body.update(ZoomPanelState(zoom: zoom, dark: look.dark, theme: look.tokens))
    view.popover.set(placement: placement, dark: look.dark)
  }

  private func updateSite(_ tabId: String, shown: Bool, look: Appearance, slot: NSView, placement: PopoverPlacement) {
    guard shown else {
      sites[tabId]?.close()
      return
    }
    var input: JSONObject = ["tabId": .string(tabId), "top": .number(placement.top),
      "dark": .bool(look.dark), "theme": .object(JSONObject(look.tokens.map { ($0.key, .string($0.value)) }))]
    input["left"] = placement.left.map(JSONValue.number)
    input["right"] = placement.right.map(JSONValue.number)
    if let page = facts[tabId], page.identity == PageIssuer.shared?.binding(tabId: tabId)?.identity {
      input["blocked"] = .number(Double(page.blocked))
      input["camera"] = .bool(page.camera)
      input["microphone"] = .bool(page.microphone)
    }
    let revision = NativeSelectionTools.zoomRevision(tabId)
    let site: NativeSiteMenu
    if let existing = sites[tabId], existing.revision == revision, !existing.popover.isClosing {
      site = existing
    } else {
      if let old = sites[tabId] { old.close(); old.popover.removeFromSuperview() }
      site = NativeSiteMenu(input: .object(input))
      sites[tabId] = site
      site.onClosed = { [weak self, weak site] in
        guard let self, let site, self.sites[tabId] === site else { return }
        site.popover.removeFromSuperview()
        self.sites[tabId] = nil
      }
      NativeSiteControls.shared.register(site)
    }
    PaneOverlayHost.place(site.popover, in: slot, bottom: false)
    site.update(.object(input))
  }

  #if DEBUG
  func snapshot(_ windowId: String) -> [String: [String: Any]] {
    var tabs: [String: [String: Any]] = [:]
    guard let window = WindowHost.window(id: windowId) else { return tabs }
    for (id, zoom) in zooms where zoom.view.wrap.window === window {
      tabs[id, default: [:]]["zoom"] = zoom.view.describe(PanePopoverWrap.inWindow)
    }
    for (id, bar) in selections.bars where bar.window === window {
      func frame(_ rect: CGRect) -> [Double] { PanePopoverWrap.inWindow(bar, rect) }
      tabs[id, default: [:]]["selection"] = ["hidden": bar.isHiddenOrHasHiddenAncestor, "area": frame(bar.bounds),
        "bar": bar.barFrame.map(frame) ?? NSNull(), "button": bar.buttonFrame.map(frame) ?? NSNull(),
        "above": bar.above, "opacity": bar.presentedOpacity]
    }
    return tabs
  }
  #endif
}
