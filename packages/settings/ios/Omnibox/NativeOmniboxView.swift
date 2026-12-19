import AppKit
import SolaraShell
import SolaraModel
import SolaraOmnibox
import SolaraStore
import SolaraUI

final class NativeOmniboxView: NSView, FocusHandoffDestination {
  let bar = OmniboxBarView(frame: .zero)
  private lazy var actions = NativeOmniboxActions.controller(view: { [weak self] in self?.bar })
  var windowId = ""
  var tabId = ""
  private var observedStore: Store?
  private var storeListener: Int?
  private var lifecycleListener: Int?
  private var ownershipGeneration = -1

  private var workspaceStore: Store? {
    NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
  }

  private func context(tabId: String, opensTab: Bool) -> OmniboxBarContext? {
    workspaceStore.flatMap { OmniboxBarContext.resolve($0.state, windowId: windowId, tabId: tabId, opensTab: opensTab) }
  }

  private var host: OmniboxPanelHostView?
  private var projection: NativeOmniboxPanel?
  private(set) var isWindowPanel = false
  var panelShown: Bool { host?.shown == true }
  var panelReady: Bool { projection?.ready == true }
  nonisolated(unsafe) static var hosts: [String: WeakOmniboxHost] = [:]

  #if !SOLARA_NATIVE_ONLY
  private var driver: NativeOmniboxDriverView? {
    NativeOmniboxDriverView.find(windowId: windowId, window: window)
  }
  #endif

  override var isFlipped: Bool { true }

  override init(frame: NSRect = .zero) {
    super.init(frame: frame)
    bar.automaticFocusAllowed = { [weak self] in
      guard let self, NativeStoreHandle.ownsWorkspace else { return false }
      let tabId = self.bar.model?.tabId ?? self.tabId
      guard let state = NativeStoreHandle.store?.state, self.window?.isKeyWindow == true,
        state.activeTabId(self.windowId) == tabId, state.tabs[tabId]?.profileId == self.bar.model?.profileId,
        state.windowUi[self.windowId]?.panelOpen == true,
        (state.windowUi[self.windowId]?.json["panel"]?["initialText"]?.string ?? "") == self.bar.model?.initialText else { return false }
      return NativeCommandBarFocus.allowsAutomaticFocus(windowId: self.windowId, tabId: tabId)
    }
    bar.settings = { NativeStoreHandle.store?.state.settings ?? SolaraModel.Settings(values: [:]) }
    bar.fetcher = NewTabNetwork.fetcher
    bar.bangStore = NativeBangs.shared
    bar.favicons = NewTabNetwork.favicons
    bar.events = makeEvents()
  }

  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return host != nil && (hit === self || hit === host) ? nil : hit
  }

  private func installPanelHost() {
    let made = OmniboxPanelHostView(bar: bar)
    made.frame = bounds
    made.autoresizingMask = [.width, .height]
    made.onOutside = { [weak self] event in
      guard let self, let model = self.bar.model else { return }
      let cancel = { [weak self, weak model] in
        guard let self, let model, self.bar.model === model else { return }
        self.cancelBar()
      }
      guard !NativeExtensionActionPopup.preserveOmniboxForToolbarPress(windowId: self.windowId, event: event, cancel: cancel) else { return }
      cancel()
    }
    host = made
    addSubview(made)
  }

  private static func commandView(windowId: String, tabId: String, profileId: String, newTab: Bool, text: String) -> NativeOmniboxView? {
    guard let view = hosts[windowId]?.view, view.panelShown, view.bar.window?.isKeyWindow == true,
      !view.bar.isHiddenOrHasHiddenAncestor, let model = view.bar.model,
      model.tabId == tabId, model.profileId == profileId, model.opensTab == newTab,
      model.initialText == (newTab ? "" : text) else { return nil }
    return view
  }

  static func commandHasFocus(windowId: String, tabId: String, profileId: String, newTab: Bool, text: String) -> Bool {
    commandView(windowId: windowId, tabId: tabId, profileId: profileId, newTab: newTab, text: text)?.bar.model?.field?.hasFocus == true
  }

  static func commandFocus(windowId: String, tabId: String, profileId: String, newTab: Bool, text: String) -> NSView? {
    guard NativeStoreHandle.store?.state.windowUi[windowId]?.panelOpen == true else {
      #if DEBUG
      FocusMoves.trace("commandBar commandFocus returned nil: panel closed")
      #endif
      return nil
    }
    NativeCommandPanels.refresh(windowId)
    guard let view = commandView(windowId: windowId, tabId: tabId, profileId: profileId, newTab: newTab, text: text) else {
      #if DEBUG
      FocusMoves.trace("commandBar commandFocus returned nil: no matching visible field")
      #endif
      return nil
    }
    view.bar.layoutSubtreeIfNeeded()
    guard view.bar.model?.field != nil else {
      #if DEBUG
      FocusMoves.trace("commandBar commandFocus returned nil: no field")
      #endif
      return nil
    }
    view.bar.focusBar()
    guard view.bar.model?.field?.hasFocus == true else {
      #if DEBUG
      FocusMoves.trace("commandBar commandFocus returned nil: field refused focus")
      #endif
      return nil
    }
    return view.bar
  }

  var focusDestination: NSView { host ?? self }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      if lifecycleListener == nil {
        lifecycleListener = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.bindInputs() }
      }
    } else {
      if Self.hosts[windowId]?.view === self { Self.hosts[windowId] = nil }
      if let lifecycleListener { NativeStoreHandle.unsubscribeLifecycle(lifecycleListener) }
      lifecycleListener = nil
      bindInputs()
    }
  }

  private func bindInputs() {
    let next = window == nil ? nil : workspaceStore
    let generation = NativeStoreHandle.ownershipGeneration
    if observedStore !== next || ownershipGeneration != generation {
      if let observedStore {
        if let storeListener { observedStore.unsubscribe(storeListener) }
        host?.clearContext()
      }
      observedStore = next
      ownershipGeneration = generation
      storeListener = next?.subscribe { [weak self, weak next, generation] commit in
        guard !commit.changes.windows.isEmpty || !commit.changes.tabs.isEmpty else { return }
        Task { @MainActor [weak self, weak next] in
          guard let self, let next, self.observedStore === next, self.ownershipGeneration == generation else { return }
          self.refreshInputs()
        }
      }
    }
    if window != nil { refreshInputs() }
  }

  private func refreshInputs() {
    guard let host, host.shown, let identity = host.identity else { return }
    guard let inputs = context(tabId: identity.tabId, opensTab: identity.opensTab), inputs.profileId == identity.profileId else {
      host.clearContext()
      publishDriverState()
      return
    }
    bar.updateInputs(inputs, tabId: identity.tabId)
  }

  override func setFrameSize(_ newSize: NSSize) {
    let changed = frame.size != newSize
    super.setFrameSize(newSize)
    if changed, isWindowPanel, panelShown { NativeCommandPanels.layoutChanged(windowId) }
  }

  func mountWindowPanel(windowId: String, in container: NSView) {
    isWindowPanel = true
    mount(windowId: windowId, in: container)
  }

  func mountSmallPanel(windowId: String, in container: NSView) {
    mount(windowId: windowId, in: container)
  }

  private func mount(windowId: String, in container: NSView) {
    self.windowId = windowId
    frame = container.bounds
    autoresizingMask = [.width, .height]
    installPanelHost()
    isHidden = true
    container.addSubview(self)
    Self.hosts[windowId] = WeakOmniboxHost(view: self)
    updateDriver()
  }

  func projectSmallPanel(_ panel: NativeOmniboxPanel?, theme: NewTabTheme) {
    projectPanel(panel, theme: theme)
  }

  func projectPanel(_ panel: NativeOmniboxPanel?, theme: NewTabTheme) {
    guard let host else { return }
    let previous = projection
    if previous == panel, bar.theme == theme, (panel?.open == true) == host.shown { return }
    projection = panel
    tabId = panel?.tabId ?? ""
    if bar.theme != theme { bar.theme = theme }
    guard let panel, let inputs = context(tabId: panel.tabId, opensTab: panel.opensTab) else {
      host.clearContext()
      isHidden = true
      if previous != nil { publishDriverState() }
      return
    }
    bar.floating = panel.floating
    host.style = panel.style
    bar.updateInputs(inputs, tabId: panel.tabId)
    let identity = OmniboxBarIdentity(windowId: windowId, tabId: panel.tabId, profileId: inputs.profileId,
      variant: panel.variant, opensTab: panel.opensTab, initialText: panel.text)
    if panel.open {
      let fresh = !host.shown || host.identity != identity
      isHidden = false
      host.show(panel.placement, identity: identity)
      if fresh {
        publishDriverState()
        if panel.floating { FieldTimingMarks.atPresent("panel", "mount") }
        FieldTimingMarks.now("panel", "configured")
        FieldTimingMarks.atPresent("panel", "content")
      }
    } else {
      host.hide()
      isHidden = true
      if panel.ready { host.prepare(panel.placement, identity: identity) }
      if previous != panel { publishDriverState() }
    }
  }

  func unmountSmallPanel() {
    unmountPanel()
  }

  func unmountPanel() {
    projectPanel(nil, theme: bar.theme)
    if Self.hosts[windowId]?.view === self { Self.hosts[windowId] = nil }
    removeFromSuperview()
  }

  func updateDriver() {
    #if !SOLARA_NATIVE_ONLY
    bar.fetcher = driver?.offline == true ? nil : NewTabNetwork.fetcher
    #else
    bar.fetcher = NewTabNetwork.fetcher
    #endif
    publishDriverState()
  }

  private func publishDriverState() {
    #if !SOLARA_NATIVE_ONLY
    guard let driver, driver.driven else { return }
    driver.onDriverState(["json": driverStateJSON()])
    #endif
  }

  private var panelCanAct: Bool {
    if isWindowPanel { return Self.hosts[windowId]?.view === self }
    guard let current = NativeLittleSolara.host(windowId) else { return false }
    return current.ownsPanel(self) && current.acceptsOverlay
  }

  private func cancelBar() {
    guard panelCanAct else { return }
    if let model = bar.model, actions.cancel(model) { return }
    #if !SOLARA_NATIVE_ONLY
    driver?.onCancel(["nativeActions": false])
    #endif
  }

  private func makeEvents() -> HeroBarEvents {
    var e = HeroBarEvents()
    e.edited = { [weak self] text in
      guard let self, !text.isEmpty, let tabId = self.bar.model?.tabId,
        NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store,
        store.state.tabs[tabId]?.newTabPlaceholder == true, store.state.settings.string("newTabOpens") != "commandBar" else { return }
      _ = try? store.dispatch(Command("settleNewTab", [.string(tabId)]), origin: .native)
    }
    #if !SOLARA_NATIVE_ONLY
    e.open = { [weak self] url, disposition in self?.driver?.onOpen(["url": url, "disposition": disposition.rawValue, "nativeActions": false]) }
    e.switchTo = { [weak self] tab, url, disposition in self?.driver?.onSwitch(["tabId": tab, "url": url, "disposition": disposition.rawValue, "nativeActions": false]) }
    e.runAction = { [weak self] id in self?.driver?.onAction(["id": id, "nativeActions": false]) }
    e.runExtension = { [weak self] s in self?.driver?.onExtension(["suggestion": NewTabJSON.suggestion(s)]) }
    e.removeHistory = { [weak self] url in self?.driver?.onRemoveHistory(["url": url]) }
    #endif
    e.openChip = { [weak self] in
      guard let self else { return }
      if self.actions.ownsActions, let model = self.bar.model {
        NativeOmniboxActions.openChip(model, in: self.bar)
        return
      }
      #if !SOLARA_NATIVE_ONLY
      self.driver?.onOpenChip(["nativeActions": false])
      #endif
    }
    #if !SOLARA_NATIVE_ONLY
    e.dictate = { [weak self] in self?.driver?.onDictate([:]) }
    e.contextMenu = { [weak self] hasSelection, hasValue in self?.driver?.onContextMenu(["hasSelection": hasSelection, "hasValue": hasValue]) }
    #endif
    e.journey = { [weak self] mark in
      guard let self else { return }
      if mark == .focused {
        if let model = self.bar.model, model.field?.hasFocus == true {
          NativeCommandBarFocus.didFocus(windowId: model.windowId, tabId: model.tabId, profileId: model.profileId, destination: self.bar, hero: false)
        }
        NativeWorkspaceCommands.panelDidFocus(self)
      }
      #if !SOLARA_NATIVE_ONLY
      self.driver?.onJourney(["mark": mark.rawValue, "tabId": self.tabId])
      #endif
    }
    #if !SOLARA_NATIVE_ONLY
    e.latency = { [weak self] ms in self?.driver?.onLatency(["ms": ms]) }
    #endif
    if FieldTimingMarks.queryProbeEnabled {
      let journey = e.journey
      e.journey = { mark in if mark != .keystroke && mark != .suggestions { journey(mark) } }
      e.latency = { _ in }
      e.queryJourney = { [weak self] mark, tabId, query, generation, ms in
        guard let self else { return }
        if mark == .keystroke { FieldTimingMarks.atPresent("omnibox:\(tabId):\(generation)", "suggest") }
        #if !SOLARA_NATIVE_ONLY
        self.driver?.onJourney(["mark": mark.rawValue, "tabId": tabId, "query": query, "generation": generation, "at": Date().timeIntervalSince1970 * 1000])
        if let ms { self.driver?.onLatency(["ms": ms, "query": query, "generation": generation]) }
        #endif
      }
    }
    e.keyShown = { [weak self] in
      guard let self else { return }
      FieldTimingMarks.atPresent("bar:\(self.windowId)", "keyShown")
    }
    e.done = { [weak self] reason in
      guard let self else { return }
      NativeExtensionActionPopup.omniboxSessionEnded(windowId: self.windowId)
      #if !SOLARA_NATIVE_ONLY
      self.driver?.onDone(["reason": reason?.rawValue ?? NSNull(), "nativeActions": false])
      #endif
    }
    e.cancel = { [weak self] session in
      guard let self, self.panelCanAct, self.bar.model?.editingSession == session else { return }
      #if !SOLARA_NATIVE_ONLY
      let preserved = NativeExtensionActionPopup.preservesOmnibox(windowId: self.windowId)
      #endif
      NativeExtensionActionPopup.omniboxSessionEnded(windowId: self.windowId)
      #if !SOLARA_NATIVE_ONLY
      if !preserved { self.driver?.onCancel(["nativeActions": false]) }
      #endif
    }
    e.siteControls = { [weak self] in
      guard let self, let model = self.bar.model, self.actions.ownsActions,
        NativeStoreHandle.store?.state.activeTabId(model.windowId) == model.tabId else { return }
      self.actions.dismiss(model)
      _ = NativeSelectionTools.setPopover(model.tabId, value: "siteControls")
    }
    e.changed = { [weak self] in self?.publishDriverState() }
    let dismiss = actions.didDismiss
    actions.didDismiss = { [weak self] model, reason in
      self?.host?.hide()
      self?.publishDriverState()
      dismiss(model, reason)
    }
    var decorated = actions.decorate(e, model: { [weak self] in
      guard let self, self.panelCanAct else { return nil }
      return self.bar.model
    })
    let cancel = decorated.cancel
    decorated.cancel = { [weak self] session in
      guard let self, self.panelCanAct, self.bar.model?.editingSession == session else { return }
      if !NativeExtensionActionPopup.preservesOmnibox(windowId: self.windowId) { cancel(session) }
    }
    return decorated
  }

  func driverStateJSON() -> String {
    guard panelShown, let m = bar.model else {
      let state: [String: Any] = ["open": false, "ready": panelReady, "tabId": tabId,
        "variant": projection?.variant.rawValue ?? ""]
      let data = (try? JSONSerialization.data(withJSONObject: state)) ?? Data("{}".utf8)
      return String(decoding: data, as: UTF8.self)
    }
    func sel(_ s: TextSelection) -> [String: Int] { ["start": s.start, "end": s.end] }
    let focused = m.field?.hasFocus ?? false
    let editor = focused ? bar.window?.firstResponder as? NSTextView : nil
    let range = editor?.isFieldEditor == true ? editor?.selectedRange() : nil
    let state: [String: Any] = [
      "observationVersion": 2, "open": true, "nativeActions": actions.ownsActions, "mounted": bar.window != nil, "fieldAttached": m.field != nil, "listAway": m.listAway,
      "windowId": m.windowId, "tabId": m.tabId, "profileId": m.profileId, "variant": m.variant.rawValue, "opensTab": m.opensTab,
      "focused": focused, "fieldValue": range != nil ? (editor?.string ?? "") as Any : NSNull(),
      "fieldSelection": range.map { ["start": $0.location, "end": $0.location + $0.length] } as Any? ?? NSNull(),
      "typed": m.typed, "value": m.value, "selection": sel(m.selection), "completion": m.shown, "suggested": m.result.completion,
      "preventInline": m.suppressCompletion, "selected": m.selectedIndex, "scope": m.scope.map(NewTabJSON.scope) ?? NSNull(),
      "scopeFrom": m.scopeFrom, "tabScope": m.tabScope.map(NewTabJSON.scope) ?? NSNull(), "items": m.items.map(NewTabJSON.suggestion),
    ]
    let data = (try? JSONSerialization.data(withJSONObject: state)) ?? Data("{}".utf8)
    return String(decoding: data, as: UTF8.self)
  }

  func measure() -> [String: Double] {
    guard let root = window?.contentView, panelShown else { return [:] }
    let frame = root.convert(bar.bounds, from: bar)
    return ["x": frame.minX, "y": root.isFlipped ? frame.minY : root.bounds.height - frame.maxY,
      "width": frame.width, "height": frame.height]
  }
}

#if SOLARA_PROBES
public enum OmniboxRead {
  @MainActor public static func focusedURL(windowId: String) -> [String: Any]? {
    guard let view = NativeOmniboxView.hosts[windowId]?.view,
      view.panelShown, view.bar.model?.field?.hasFocus == true,
      let editor = view.window?.firstResponder as? NSTextView, editor.isFieldEditor else { return nil }
    let selection = editor.selectedRange()
    return ["field": "url", "value": editor.string,
      "selection": ["start": selection.location, "end": selection.location + selection.length]]
  }

  @MainActor public static func bar(windowId: String) -> [String: Any]? {
    guard let view = NativeOmniboxView.hosts[windowId]?.view, view.panelShown,
      var state = (try? JSONSerialization.jsonObject(with: Data(view.driverStateJSON().utf8))) as? [String: Any]
    else { return nil }
    state["source"] = view.bar.floating ? "panel" : "anchor"
    state["frame"] = view.measure()
    return state
  }
}
#endif

enum FieldTimingMarks {
  static let queryProbeEnabled: Bool = {
    let env = ProcessInfo.processInfo.environment
    return env["SOLARA_BACKGROUND"] == "1" && env["SOLARA_DATA_DIR"]?.isEmpty == false && env["AC_BENCH_OMNIBOX"] == "1"
  }()

  static func now(_ key: String, _ kind: String) {
    NotificationCenter.default.post(name: Notification.Name("ACFieldMarkAtPresent"), object: [key, kind, "now"] as NSArray)
  }

  static func atPresent(_ key: String, _ kind: String) {
    NotificationCenter.default.post(name: Notification.Name("ACFieldMarkAtPresent"), object: [key, kind] as NSArray)
  }
}

final class WeakOmniboxHost {
  weak var view: NativeOmniboxView?
  init(view: NativeOmniboxView) { self.view = view }
}

struct NativeOmniboxPanel: Equatable {
  var open: Bool
  var ready: Bool
  var tabId: String
  var text: String
  var placement: OmniboxPanelPlacement
  var style: OmniboxPanelStyle
  var variant: BarVariant
  var opensTab = false
  var floating = false
}
