import AppKit
import SolaraShell
import ExpoModulesCore
import SolaraModel
import SolaraOmnibox
import SolaraStore
import SolaraUI

final class NativeOmniboxView: ExpoView, FocusHandoffDestination {
  static let events = [
    "onOpen", "onSwitch", "onAction", "onExtension", "onRemoveHistory", "onChosen", "onOpenChip", "onDictate", "onContextMenu", "onJourney",
    "onLatency", "onBarLayout", "onDriverState", "onDone", "onCancel",
  ]

  let onOpen = EventDispatcher()
  let onSwitch = EventDispatcher()
  let onAction = EventDispatcher()
  let onExtension = EventDispatcher()
  let onRemoveHistory = EventDispatcher()
  let onChosen = EventDispatcher()
  let onOpenChip = EventDispatcher()
  let onDictate = EventDispatcher()
  let onContextMenu = EventDispatcher()
  let onJourney = EventDispatcher()
  let onLatency = EventDispatcher()
  let onBarLayout = EventDispatcher()
  let onDriverState = EventDispatcher()
  let onDone = EventDispatcher()
  let onCancel = EventDispatcher()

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

  var variant = BarVariant.panel
  var opensTab = false
  var initialText = ""
  var themeTokens: [String: String] = [:]
  var dark = false
  var driven = false
  var panelJSON = ""
  private var host: OmniboxPanelHostView?
  private var smallWindowPanel = false
  nonisolated(unsafe) static var hosts: [String: WeakOmniboxHost] = [:]

  override var isFlipped: Bool { true }

  required init(appContext: AppContext? = nil) {
    super.init(appContext: appContext)
    Self.live.add(self)
    bar.automaticFocusAllowed = { [weak self] in
      guard let self, NativeStoreHandle.ownsWorkspace else { return false }
      let tabId = self.bar.model?.tabId ?? self.tabId
      guard let state = NativeStoreHandle.store?.state, self.window?.isKeyWindow == true,
        state.activeTabId(self.windowId) == tabId, state.tabs[tabId]?.profileId == self.bar.model?.profileId,
        state.windowUi[self.windowId]?.panelOpen == true,
        (state.windowUi[self.windowId]?.json["panel"]?["initialText"]?.string ?? "") == self.bar.model?.initialText else { return false }
      return NativeCommandBarFocus.allowsAutomaticFocus(windowId: self.windowId, tabId: tabId)
    }
    bar.autoresizingMask = [.width, .height]
    bar.frame = bounds
    bar.settings = { NativeStoreHandle.store?.state.settings ?? SolaraModel.Settings(values: [:]) }
    bar.fetcher = NewTabNetwork.fetcher
    bar.bangStore = NativeBangs.shared
    bar.favicons = NewTabNetwork.favicons
    bar.events = makeEvents()
    bar.onHeight = { [weak self] height in self?.onBarLayout(["height": height]) }
    addSubview(bar)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return host != nil && (hit === self || hit === host) ? nil : hit
  }

  func setPanel(_ json: String) {
    panelJSON = json
    guard !json.isEmpty else { return }
    installPanelHost()
  }

  private func installPanelHost() {
    if host == nil {
      bar.removeFromSuperview()
      let made = OmniboxPanelHostView(bar: bar)
      made.onOutside = { [weak self] event in
        guard let self, let model = self.bar.model else { return }
        let cancel = { [weak self, weak model] in
          guard let self, let model, self.bar.model === model else { return }
          self.cancelBar()
        }
        guard !NativeExtensionActionPopup.preserveOmniboxForToolbarPress(windowId: self.windowId, event: event, cancel: cancel) else { return }
        cancel()
      }
      made.onHeight = { [weak self] h in self?.onBarLayout(["height": h]) }
      host = made
      placeHost()
    }
  }

  private static let live = NSHashTable<NativeOmniboxView>.weakObjects()

  static func prepareCommandFocus(windowId: String, tabId: String, profileId: String, text: String) {
    guard let view = hosts[windowId]?.view else {
      #if DEBUG
      FocusMoves.trace("commandBar prepareCommandFocus guard failed: no live view")
      #endif
      return
    }
    let profile = view.context(tabId: tabId, opensTab: false)?.profileId
    guard view.window?.isKeyWindow == true, profile == profileId else {
      #if DEBUG
      FocusMoves.trace("commandBar prepareCommandFocus guard failed: key=\(view.window?.isKeyWindow == true) tabMatches=\(view.tabId == tabId) profileMatches=\(profile == profileId)")
      #endif
      return
    }
    view.openNativePanel(text: text)
    view.bar.layoutSubtreeIfNeeded()
  }

  private static func commandViews(windowId: String, tabId: String, profileId: String, newTab: Bool, text: String) -> [NativeOmniboxView] {
    live.allObjects.filter {
      $0.windowId == windowId && $0.bar.window?.isKeyWindow == true && !$0.bar.isHiddenOrHasHiddenAncestor
        && $0.bar.model?.tabId == tabId && $0.bar.model?.profileId == profileId && $0.bar.model?.opensTab == newTab
        && $0.bar.model?.initialText == (newTab ? "" : text)
        && ($0.host == nil || $0.host?.shown == true)
    }
  }

  static func commandHasFocus(windowId: String, tabId: String, profileId: String, newTab: Bool, text: String) -> Bool {
    commandViews(windowId: windowId, tabId: tabId, profileId: profileId, newTab: newTab, text: text)
      .contains { $0.bar.model?.field?.hasFocus == true }
  }

  static func commandFocus(windowId: String, tabId: String, profileId: String, newTab: Bool, text: String) -> NSView? {
    guard NativeStoreHandle.store?.state.windowUi[windowId]?.panelOpen == true else {
      #if DEBUG
      FocusMoves.trace("commandBar commandFocus returned nil: panel closed")
      #endif
      return nil
    }
    if !newTab { hosts[windowId]?.view?.openNativePanel(text: text) }
    guard let view = commandViews(windowId: windowId, tabId: tabId, profileId: profileId, newTab: newTab, text: text).first else {
      #if DEBUG
      let candidates = live.allObjects.filter { $0.windowId == windowId }
      if candidates.isEmpty { FocusMoves.trace("commandBar commandFocus returned nil: no live view") }
      for view in candidates {
        let modelMatches = view.bar.model?.tabId == tabId && view.bar.model?.profileId == profileId
          && view.bar.model?.opensTab == newTab && view.bar.model?.initialText == (newTab ? "" : text)
        FocusMoves.trace("commandBar commandFocus returned nil: notKey=\(view.bar.window?.isKeyWindow != true) hidden=\(view.bar.isHiddenOrHasHiddenAncestor) modelMismatch=\(!modelMatches) hostNotShown=\(view.host != nil && view.host?.shown != true)")
      }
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

  private func placeHost() {
    guard let host else { return }
    let overlay = window == nil ? nil : NativeWindowShell.overlay(windowId).flatMap { $0.window === window ? $0 : nil }
    let parent = overlay ?? self
    if host.superview !== parent {
      host.hide()
      host.removeFromSuperview()
      parent.addSubview(host)
    }
    host.autoresizingMask = parent === self ? [.width, .height] : []
    let frame = parent === self ? bounds : parent.convert(bounds, from: self)
    if host.frame != frame { host.frame = frame }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    placeHost()
    if window != nil {
      if lifecycleListener == nil {
        lifecycleListener = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.bindInputs() }
      }
    } else {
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
        if let host { host.clearContext() }
        else { bar.clearContext() }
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
    if host == nil {
      configureInlineBar()
    } else if let host, host.shown, let identity = host.identity {
      guard let inputs = context(tabId: identity.tabId, opensTab: identity.opensTab),
        inputs.profileId == identity.profileId else {
        host.clearContext()
        return
      }
      bar.updateInputs(inputs, tabId: identity.tabId)
    }
  }

  override func layout() {
    super.layout()
    placeHost()
  }

  func showPanel(_ json: String) {
    guard let host, let panel = NativeOmniboxPanel.decode(json) else { return }
    host.style = panel.style
    if panel.open { return open(panel, in: host) }
    guard let inputs = context(tabId: panel.tabId, opensTab: false) else { return host.clearContext() }
    host.hide()
    bar.updateInputs(inputs, tabId: panel.tabId)
    host.prepare(panel.placement, identity: identity(of: panel, profileId: inputs.profileId))
  }

  @MainActor
  func mountSmallPanel(windowId: String, in container: NSView) {
    smallWindowPanel = true
    self.windowId = windowId
    frame = container.bounds
    autoresizingMask = [.width, .height]
    container.addSubview(self)
    installPanelHost()
    Self.hosts[windowId] = WeakOmniboxHost(view: self)
  }

  @MainActor
  func projectSmallPanel(_ panel: NativeOmniboxPanel?, theme: NewTabTheme) {
    guard let host else { return }
    if bar.theme != theme { bar.theme = theme }
    tabId = panel?.tabId ?? ""
    isHidden = panel?.open != true
    guard let panel, panel.open else { return host.hide() }
    placeHost()
    host.style = panel.style
    open(panel, in: host)
  }

  @MainActor
  func unmountSmallPanel() {
    projectSmallPanel(nil, theme: bar.theme)
    if Self.hosts[windowId]?.view === self { Self.hosts[windowId] = nil }
    removeFromSuperview()
  }

  func openNativePanel(text: String) {
    if smallWindowPanel {
      if let current = NativeLittleSolara.host(windowId), current.ownsPanel(self) { current.refresh() }
      return
    }
    guard NativeOmniboxActions.ownsActions, let store = NativeStoreHandle.store,
      store.state.windows[windowId] != nil, store.state.settings.string("commandBarPlacement") != "centred",
      store.state.windowUi[windowId]?.json["panel"]?["newTab"]?.truthy != true,
      let tabId = store.state.activeTabId(windowId), let data = panelJSON.data(using: .utf8),
      var panel = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], panel["ready"] as? Bool == true else {
      #if DEBUG
      FocusMoves.trace("commandBar openNativePanel guard failed: ownsActions=\(NativeOmniboxActions.ownsActions) windowPresent=\(NativeStoreHandle.store?.state.windows[windowId] != nil) centred=\(NativeStoreHandle.store?.state.settings.string("commandBarPlacement") == "centred") newTab=\(NativeStoreHandle.store?.state.windowUi[windowId]?.json["panel"]?["newTab"]?.truthy == true) activeTab=\(NativeStoreHandle.store?.state.activeTabId(windowId) != nil) ready=\(NativeOmniboxPanel.decode(panelJSON)?.ready == true)")
      #endif
      return
    }
    panel["open"] = true
    panel["tabId"] = tabId
    panel["text"] = text
    guard let encoded = try? JSONSerialization.data(withJSONObject: panel) else {
      #if DEBUG
      FocusMoves.trace("commandBar openNativePanel guard failed: encoding")
      #endif
      return
    }
    panelJSON = String(decoding: encoded, as: UTF8.self)
    showPanel(panelJSON)
  }

  private var smallPanelCanAct: Bool {
    guard smallWindowPanel else { return true }
    guard let current = NativeLittleSolara.host(windowId) else { return false }
    return current.ownsPanel(self) && current.acceptsOverlay
  }

  private func cancelBar() {
    guard smallPanelCanAct else { return }
    if let model = bar.model, actions.cancel(model) { host?.hide(); return }
    onCancel(["nativeActions": false])
  }

  private func identity(of panel: NativeOmniboxPanel, profileId: String) -> OmniboxBarIdentity {
    OmniboxBarIdentity(windowId: windowId, tabId: panel.tabId, profileId: profileId, variant: panel.variant, opensTab: false, initialText: panel.text)
  }

  private func open(_ panel: NativeOmniboxPanel, in host: OmniboxPanelHostView) {
    guard let inputs = context(tabId: panel.tabId, opensTab: false) else { return host.clearContext() }
    bar.updateInputs(inputs, tabId: panel.tabId)
    let next = identity(of: panel, profileId: inputs.profileId)
    let fresh = !host.shown || host.identity != next
    host.show(panel.placement, identity: next)
    guard fresh else { return }
    if driven { DispatchQueue.main.async { [weak self] in if let self, self.driven { self.onDriverState(["json": self.driverStateJSON()]) } } }
    FieldTimingMarks.now("panel", "configured")
    FieldTimingMarks.atPresent("panel", "content")
  }

  func propsDidUpdate() {
    bar.theme = NewTabTheme(dark: dark, tokens: themeTokens)
    if host != nil {
      placeHost()
      if !windowId.isEmpty { NativeOmniboxView.hosts[windowId] = WeakOmniboxHost(view: self) }
      return showPanel(panelJSON)
    }
    configureInlineBar()
  }

  private func configureInlineBar() {
    guard let inputs = context(tabId: tabId, opensTab: opensTab) else {
      bar.isHidden = true
      bar.clearContext()
      return
    }
    bar.updateInputs(inputs, tabId: tabId)
    bar.isHidden = false
    let before = bar.model
    bar.configure(OmniboxBarIdentity(windowId: windowId, tabId: tabId, profileId: inputs.profileId, variant: variant, opensTab: opensTab, initialText: initialText))
    guard bar.model !== before else { return }
    if variant == .panel {
      FieldTimingMarks.now("panel", "configured")
      FieldTimingMarks.atPresent("panel", "content")
    }
    if driven { DispatchQueue.main.async { [weak self] in if let self, self.driven { self.onDriverState(["json": self.driverStateJSON()]) } } }
  }

  private func makeEvents() -> HeroBarEvents {
    var e = HeroBarEvents()
    e.edited = { [weak self] text in
      guard let self, !text.isEmpty, let tabId = self.bar.model?.tabId,
        NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store,
        store.state.tabs[tabId]?.newTabPlaceholder == true, store.state.settings.string("newTabOpens") != "commandBar" else { return }
      _ = try? store.dispatch(Command("settleNewTab", [.string(tabId)]), origin: .native)
    }
    e.open = { [weak self] url, disposition in self?.onOpen(["url": url, "disposition": disposition.rawValue, "nativeActions": false]) }
    e.switchTo = { [weak self] tab, url, disposition in self?.onSwitch(["tabId": tab, "url": url, "disposition": disposition.rawValue, "nativeActions": false]) }
    e.runAction = { [weak self] id in self?.onAction(["id": id, "nativeActions": false]) }
    e.runExtension = { [weak self] s in self?.onExtension(["suggestion": NewTabJSON.suggestion(s)]) }
    e.removeHistory = { [weak self] url in self?.onRemoveHistory(["url": url]) }
    e.chosen = { [weak self] s in self?.onChosen(["suggestion": s.map(NewTabJSON.suggestion) ?? NSNull()]) }
    e.openChip = { [weak self] in
      guard let self else { return }
      if self.actions.ownsActions, let model = self.bar.model { NativeOmniboxActions.openChip(model, in: self.bar) }
      else { self.onOpenChip(["nativeActions": false]) }
    }
    e.dictate = { [weak self] in self?.onDictate([:]) }
    e.contextMenu = { [weak self] hasSelection, hasValue in self?.onContextMenu(["hasSelection": hasSelection, "hasValue": hasValue]) }
    e.journey = { [weak self] mark in
      guard let self else { return }
      if mark == .focused {
        if let model = self.bar.model, model.field?.hasFocus == true {
          NativeCommandBarFocus.didFocus(windowId: model.windowId, tabId: model.tabId, profileId: model.profileId, destination: self.bar, hero: false)
        }
        NativeWorkspaceCommands.panelDidFocus(self)
      }
      self.onJourney(["mark": mark.rawValue])
    }
    e.latency = { [weak self] ms in self?.onLatency(["ms": ms]) }
    if FieldTimingMarks.queryProbeEnabled {
      let journey = e.journey
      e.journey = { mark in if mark != .keystroke && mark != .suggestions { journey(mark) } }
      e.latency = { _ in }
      e.queryJourney = { [weak self] mark, tabId, query, generation, ms in
        guard let self else { return }
        if mark == .keystroke { FieldTimingMarks.atPresent("omnibox:\(tabId):\(generation)", "suggest") }
        self.onJourney(["mark": mark.rawValue, "tabId": tabId, "query": query, "generation": generation, "at": Date().timeIntervalSince1970 * 1000])
        if let ms { self.onLatency(["ms": ms, "query": query, "generation": generation]) }
      }
    }
    e.keyShown = { [weak self] in
      guard let self else { return }
      FieldTimingMarks.atPresent("bar:\(self.windowId)", "keyShown")
    }
    e.done = { [weak self] reason in
      guard let self else { return }
      NativeExtensionActionPopup.omniboxSessionEnded(windowId: self.windowId)
      self.onDone(["reason": reason?.rawValue ?? NSNull(), "nativeActions": false])
    }
    e.cancel = { [weak self] session in
      guard let self, self.smallPanelCanAct, self.bar.model?.editingSession == session else { return }
      let preserved = NativeExtensionActionPopup.preservesOmnibox(windowId: self.windowId)
      NativeExtensionActionPopup.omniboxSessionEnded(windowId: self.windowId)
      if !preserved { self.onCancel(["nativeActions": false]) }
    }
    e.siteControls = { [weak self] in
      guard let self, let model = self.bar.model, self.actions.ownsActions,
        NativeStoreHandle.store?.state.activeTabId(model.windowId) == model.tabId else { return }
      self.actions.dismiss(model)
      _ = NativeSelectionTools.setPopover(model.tabId, value: "siteControls")
    }
    e.changed = { [weak self] in
      guard let self, self.driven else { return }
      self.onDriverState(["json": self.driverStateJSON()])
    }
    let dismiss = actions.didDismiss
    actions.didDismiss = { [weak self] model, reason in
      self?.host?.hide()
      dismiss(model, reason)
    }
    var decorated = actions.decorate(e, model: { [weak self] in self?.bar.model })
    let cancel = decorated.cancel
    decorated.cancel = { [weak self] session in
      guard let self, self.smallPanelCanAct, self.bar.model?.editingSession == session else { return }
      if !NativeExtensionActionPopup.preservesOmnibox(windowId: self.windowId) { cancel(session) }
    }
    return decorated
  }

  func driverStateJSON() -> String {
    guard let m = bar.model else { return "{}" }
    func sel(_ s: TextSelection) -> [String: Int] { ["start": s.start, "end": s.end] }
    let focused = m.field?.hasFocus ?? false
    let editor = focused ? bar.window?.firstResponder as? NSTextView : nil
    let range = editor?.isFieldEditor == true ? editor?.selectedRange() : nil
    let state: [String: Any] = [
      "observationVersion": 2, "nativeActions": actions.ownsActions, "mounted": bar.window != nil, "fieldAttached": m.field != nil, "listAway": m.listAway,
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
    guard let window else { return [:] }
    let frame = convert(bounds, to: nil)
    let height = window.contentView?.bounds.height ?? 0
    return ["x": frame.minX, "y": height - frame.maxY, "width": frame.width, "height": frame.height]
  }
}

#if SOLARA_PROBES
public enum OmniboxRead {
  @MainActor public static func focusedURL(windowId: String) -> [String: Any]? {
    guard let view = NativeOmniboxView.hosts[windowId]?.view,
      view.bar.model?.field?.hasFocus == true,
      let editor = view.window?.firstResponder as? NSTextView, editor.isFieldEditor else { return nil }
    let selection = editor.selectedRange()
    return ["field": "url", "value": editor.string,
      "selection": ["start": selection.location, "end": selection.location + selection.length]]
  }

  @MainActor public static func bar(windowId: String) -> [String: Any]? {
    let anchor = NativeOmniboxView.hosts[windowId]?.view
    let views = NSApp.windows.flatMap { window in window.contentView.map(omniboxViews) ?? [] }
      .filter { $0.windowId == windowId && $0.bar.model != nil }
    let presented = views.filter { $0 !== anchor && $0.window?.isVisible == true && !$0.isHiddenOrHasHiddenAncestor }
    let chosen = presented.first { $0.bar.model?.field?.hasFocus == true } ?? presented.first
    let source = chosen != nil ? "panel" : "anchor"
    guard let view = chosen ?? anchor.flatMap({ $0.bar.model != nil ? $0 : nil }),
      var state = (try? JSONSerialization.jsonObject(with: Data(view.driverStateJSON().utf8))) as? [String: Any]
    else { return nil }
    state["source"] = source
    return state
  }

  @MainActor private static func omniboxViews(_ root: NSView) -> [NativeOmniboxView] {
    var found: [NativeOmniboxView] = []
    var stack = [root]
    while let view = stack.popLast() {
      if let omnibox = view as? NativeOmniboxView { found.append(omnibox) }
      stack.append(contentsOf: view.subviews)
    }
    return found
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

struct NativeOmniboxPanel {
  var open: Bool
  var ready: Bool
  var tabId: String
  var text: String
  var placement: OmniboxPanelPlacement
  var style: OmniboxPanelStyle
  var variant: BarVariant

  static func decode(_ json: String) -> NativeOmniboxPanel? {
    guard let data = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    func num(_ v: Any?) -> CGFloat { CGFloat((v as? NSNumber)?.doubleValue ?? 0) }
    let from = (o["from"] as? [String: Any]).map { CGRect(x: num($0["left"]), y: num($0["top"]), width: num($0["width"]), height: num($0["height"])) }
    let style = OmniboxPanelStyle(
      fill: CSSColor(o["fill"] as? String ?? "#FFFFFF") ?? CSSColor("#FFFFFF")!, border: CSSColor(o["border"] as? String ?? "") ?? CSSColor("rgba(0,0,0,0.1)")!,
      shadowOpacity: (o["shadowOpacity"] as? NSNumber)?.doubleValue ?? 0.2, radius: num(o["radius"] ?? 17))
    return NativeOmniboxPanel(
      open: o["open"] as? Bool ?? false, ready: o["ready"] as? Bool ?? false, tabId: o["tabId"] as? String ?? "", text: o["text"] as? String ?? "",
      placement: OmniboxPanelPlacement(left: num(o["left"]), top: num(o["top"]), width: num(o["width"]), from: from), style: style,
      variant: (o["variant"] as? String).flatMap(BarVariant.init(rawValue:)) ?? .panel)
  }
}
