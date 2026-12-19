import AppKit
import Foundation
import SolaraUI
import SolaraModel
import SolaraShell
import SolaraStore
import Synchronization

@MainActor
enum NativePaneOverlays {
  static let topic = "pane.overlays"
  private static var started = false
  private static var hosts: [String: PaneOverlayHost] = [:]
  private static var inline: [UUID: InlineAnchor] = [:]
  private static var promptDemand: [String: Set<String>] = [:]
  private static var shareDemand: [String: Set<String>] = [:]
  private nonisolated static let anchorDemand = Mutex<[String: [String: [String]]]>([:])
  static var anchorDemandChanged: (([String: [String: [String]]]) -> Void)?

  nonisolated static func anchorDemandSnapshot() -> [String: [String: [String]]] { anchorDemand.withLock { $0 } }

  static func updatePromptDemand(_ windowId: String, tabs: Set<String>) {
    guard (promptDemand[windowId] ?? []) != tabs else { return }
    promptDemand[windowId] = tabs.isEmpty ? nil : tabs
    publishAnchorDemand()
  }

  static func updateShareDemand(_ windows: [String: Set<String>]) {
    guard shareDemand != windows else { return }
    shareDemand = windows
    publishAnchorDemand()
  }

  private static func publishAnchorDemand() {
    var next: [String: [String: [String]]] = [:]
    if !promptDemand.isEmpty { next[PanePrompts.kind] = promptDemand.mapValues { $0.sorted() } }
    if !shareDemand.isEmpty { next[NativeMedia.sharePicker] = shareDemand.mapValues { $0.sorted() } }
    let changed = anchorDemand.withLock { current in
      guard current != next else { return false }
      current = next
      return true
    }
    if changed { anchorDemandChanged?(next) }
  }

  private struct InlineAnchor {
    let windowId: String
    let tabId: String
    weak var view: PanePopoverWrap?
  }

  static func registerInline() {
    HostedViews.register(PanePrompts.kind) { windowId in
      let view = PanePopoverWrap()
      let id = UUID()
      func changed() { DispatchQueue.main.async { refresh(windowId) } }
      view.onReturn = changed
      view.onLeave = changed
      view.onResize = changed
      return HostedContent(view: view, onUnmount: {
        inline[id] = nil
        changed()
      }, takesFocus: false) { [weak view] tabId in
        inline[id] = InlineAnchor(windowId: windowId, tabId: tabId, view: view)
        changed()
      }
    }
  }

  static func nativePromptSlot(_ windowId: String, _ tabId: String) -> NSView? {
    guard let window = ShellDrag.window(windowId) else { return nil }
    if NativeStoreHandle.store?.state.peeks[windowId]?.tabId == tabId,
      let peek = TabSlots.shared.container(for: .peek(windowId)), peek.window === window,
      !peek.isHiddenOrHasHiddenAncestor { return peek }
    if let little = NativeLittleSolara.host(windowId)?.paneOverlay(tabId), little.window === window { return little }
    if let pane = PaneOverlays.shared.container(windowId: windowId, tabId: tabId, layer: .native),
      pane.window === window, !pane.isHiddenOrHasHiddenAncestor { return pane }
    return nil
  }

  static func promptSlot(_ windowId: String, _ tabId: String) -> NSView? {
    if let native = nativePromptSlot(windowId, tabId) { return native }
    guard let window = ShellDrag.window(windowId) else { return nil }
    return inline.values.lazy.filter { $0.windowId == windowId && $0.tabId == tabId }
      .compactMap(\.view).first { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }
  }

  static func start() {
    HostedSadTab.register()
    NativePageOverlays.shared.start()
    NativePageStatus.shared.start()
    NativePageSwipes.shared.start()
    HostedSwipeCapsule.register()
    HostedFrozenPage.register()
    PanePrompts.start()
    guard !started else { return }
    started = true
    guard NativeWindowShell.enabled else { return }
    #if !SOLARA_NATIVE_ONLY
    _ = SettingsJS.shared.observe(topic) { value in apply(value) }
    _ = SettingsJS.shared.observe("pane.navigation") { value in
      navigation = (value as? [String: Any])?["windows"] as? [String: [String: Any]] ?? [:]
      navigationChanged()
    }
    _ = SettingsJS.shared.observe("pane.navigationMenu") { value in
      guard let value = value as? [String: Any], let windowId = value["windowId"] as? String,
        let tabId = value["tabId"] as? String,
        (value["generation"] as? NSNumber)?.uint64Value == NativeWindowShell.nativeLayoutGeneration(windowId),
        NativeWindowShell.nativeLayoutActive(windowId) else { return }
      hosts[windowId]?.openNavigationMenu(tabId, direction: (value["direction"] as? Int ?? -1) < 0 ? .back : .forward)
    }
    #endif
    TabPoolHost.shared.stateObservers.append { for host in hosts.values { host.relayout() } }
    TabPoolHost.shared.pageEventObservers.append { _, _, _ in for host in hosts.values { host.relayout() } }
    NotificationCenter.default.addObserver(forName: TabSlots.changed, object: TabSlots.shared, queue: .main) { note in
      guard let windowId = note.userInfo?["windowId"] as? String else { return }
      MainActor.assumeIsolated { hosts[windowId]?.relayout() }
    }
    NotificationCenter.default.addObserver(forName: PaneOverlays.changed, object: nil, queue: .main) { note in
      guard let windowId = note.userInfo?["windowId"] as? String else { return }
      MainActor.assumeIsolated { hosts[windowId]?.relayout() }
    }
    #if !SOLARA_NATIVE_ONLY
    NotificationCenter.default.addObserver(forName: Notification.Name("RCTContentDidAppearNotification"), object: nil, queue: .main) { note in
      guard let windowId = (note.object as? WindowShellView)?.windowId else { return }
      MainActor.assumeIsolated { refresh(windowId) }
    }
    apply(SettingsJS.shared.latestValue(topic))
    #endif
  }

  static func navigationChanged() {
    navigationRevision &+= 1
    for host in hosts.values { host.relayout() }
  }

  static var navigation: [String: [String: Any]] = [:]
  private(set) static var navigationRevision: UInt64 = 0

  static func host(_ windowId: String) -> PaneOverlayHost? { hosts[windowId] }

  static func adopt(_ windowId: String) -> PaneOverlayHost {
    let host = PaneOverlayHost(windowId: windowId)
    hosts[windowId] = host
    return host
  }

  static func end(_ windowId: String, ifHost host: PaneOverlayHost) {
    if hosts[windowId] === host { hosts[windowId] = nil }
    host.stop()
  }

  static func refresh(_ windowId: String) {
    guard started else { return }
    if let host = hosts[windowId] { return host.refresh() }
    guard PanePrompts.draws(windowId), ShellDrag.window(windowId) != nil else { return }
    let host = PaneOverlayHost(windowId: windowId)
    hosts[windowId] = host
    host.refresh()
  }

  static func refreshShowing(_ tabId: String, lastWindow: String?) {
    var windows = Set(hosts.compactMap { $0.value.shows(tabId) ? $0.key : nil })
    if let lastWindow { windows.insert(lastWindow) }
    for windowId in windows { refresh(windowId) }
  }

  private static func apply(_ value: Any?) {
    let windows = ((value as? [String: Any])?["windows"] as? [String: Any]) ?? [:]
    for (windowId, host) in hosts where windows[windowId] == nil {
      host.apply([:])
      if !PanePrompts.draws(windowId), !NativeWindowShell.nativeLayoutActive(windowId), !NativeSplitChrome.ownsPaneLayout(windowId),
        NativeLittleSolara.host(windowId) == nil {
        hosts[windowId] = nil
        host.stop()
      }
    }
    for (windowId, tabs) in windows {
      guard let tabs = tabs as? [String: Any] else { continue }
      let host = hosts[windowId] ?? PaneOverlayHost(windowId: windowId)
      hosts[windowId] = host
      host.apply(tabs)
    }
  }

  static func swipe(_ windowId: String, _ tabId: String, _ json: String) {
    guard let data = json.data(using: .utf8), let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
    guard !NativeWindowShell.nativeLayoutActive(windowId) else { return }
    if HostedSwipeCapsule.send(windowId, tabId, message) { return }
    guard NativeWindowShell.enabled else { return }
    guard let host = hosts[windowId] ?? (NativeWindowShell.host(windowId) != nil ? PaneOverlayHost(windowId: windowId) : nil) else { return }
    hosts[windowId] = host
    host.swipe(tabId, message)
  }

  #if DEBUG
    static func snapshot(_ windowId: String) -> [String: Any]? {
      var value = hosts[windowId]?.describe()
      if value == nil, !NativeDisplayCapture.panePickers(windowId).isEmpty || !NativeCast.panePickers(windowId).isEmpty {
        value = PaneOverlayHost(windowId: windowId).describe()
      }
      let hosted = [
        HostedSadTab.describe(windowId),
        ["tabs": NativePageOverlays.shared.snapshot(windowId)],
        ["tabs": NativePageStatus.shared.snapshot(windowId)],
        ["tabs": NativePageSwipes.shared.snapshot(windowId)],
        ["tabs": NativeHistoryMenu.shared.snapshot(windowId)],
        HostedSwipeCapsule.describe(windowId),
        HostedFrozenPage.describe(windowId),
        NativeSplitChrome.frozenSnapshot(windowId),
      ].compactMap { $0 }
      for entry in hosted {
        guard let entries = entry["tabs"] as? [String: [String: Any]], !entries.isEmpty else { continue }
        var tabs = value?["tabs"] as? [String: [String: Any]] ?? [:]
        for (tabId, overlays) in entries {
          tabs[tabId, default: [:]].merge(overlays) { _, inline in inline }
        }
        if value == nil { value = ["top": false, "inCard": false] }
        value?["tabs"] = tabs
      }
      return value
    }

    static func describe(_ windowId: String) -> String {
      guard let value = snapshot(windowId) else { return "null" }
      let data = try? JSONSerialization.data(withJSONObject: value)
      return data.flatMap { String(data: $0, encoding: .utf8) } ?? "null"
    }
  #endif
}

@MainActor
class PanePopoverWrap: NSView {
  var onLeave: (() -> Void)?
  var onReturn: (() -> Void)?
  var onResize: (() -> Void)?

  override func setFrameSize(_ size: NSSize) {
    let changed = frame.size != size
    super.setFrameSize(size)
    if changed { onResize?() }
  }

  override var isFlipped: Bool { true }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil { onLeave?() }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil, !isHiddenOrHasHiddenAncestor { onReturn?() }
  }

  override func viewDidHide() {
    super.viewDidHide()
    onLeave?()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    if window != nil { onReturn?() }
  }

  #if DEBUG
  static func inWindow(_ view: NSView, _ rect: CGRect) -> [Double] {
    let frame = view.convert(rect, to: nil)
    let height = view.window?.contentView?.bounds.height ?? 0
    return [frame.minX, height - frame.maxY, frame.width, frame.height]
  }

  static func describe(_ popover: PopoverView, body: NSView) -> [String: Any] {
    var controls: [String: [Double]] = [:]
    func walk(_ view: NSView) {
      if view.accessibilityRole() == .button, let label = view.accessibilityLabel() {
        controls[label] = inWindow(view, view.bounds)
      }
      view.subviews.forEach(walk)
    }
    walk(body)
    return ["hidden": popover.isHiddenOrHasHiddenAncestor, "frame": inWindow(popover, popover.bounds),
      "card": inWindow(popover, popover.cardFrame), "opacity": popover.presentedOpacity, "controls": controls]
  }
  #endif

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }
}

@MainActor
final class PanePopover<Body: NSView> {
  let wrap = PanePopoverWrap()
  let popover: PopoverView
  let body: Body
  var mark: String?

  init(_ body: Body) {
    self.body = body
    popover = PopoverView(body: body)
    popover.autoresizingMask = [.width, .height]
    wrap.addSubview(popover)
  }

  func setHeight(_ h: CGFloat) { DispatchQueue.main.async { [weak self] in self?.popover.set(bodyHeight: h) } }

  func place(in container: NSView?) {
    PaneOverlayHost.place(wrap, in: container, bottom: false)
    popover.frame = wrap.bounds
  }

  #if DEBUG
    func describe(_ inWindow: (NSView, CGRect) -> [Double], controls allowed: Set<String>? = nil) -> [String: Any] {
      var controls: [String: [Double]] = [:]
      func walk(_ view: NSView) {
        if view.accessibilityRole() == .button, let name = view.accessibilityLabel() { controls[name] = inWindow(view, view.bounds) }
        view.subviews.forEach(walk)
      }
      if let allowed, let prompt = body as? PromptBodyView {
        controls = prompt.diagnosticActionFrames(allowed).mapValues { inWindow(prompt, $0) }
      } else if allowed == nil {
        walk(body)
      }
      return ["hidden": wrap.isHiddenOrHasHiddenAncestor, "frame": inWindow(wrap, wrap.bounds), "card": inWindow(popover, popover.cardFrame), "opacity": popover.presentedOpacity, "progress": popover.progress, "controls": controls]
    }
  #endif
}

@MainActor
final class PanePromptEntry {
  let key: String
  let receipt: String
  let tabId: String
  let kind: PanePromptKind
  let popover: PanePopover<PromptBodyView>
  var placement: PopoverPlacement?
  var dark = false
  private var input = PromptInputGuard()
  private var fitWidth: CGFloat = -1
  private weak var container: NSView?
  private weak var boundSlot: NSView?
  private var bound = false
  private(set) var revoked = false
  var onPlacementLost: (() -> Void)?

  static func id(_ tabId: String, _ kind: PanePromptKind) -> String { tabId + "\u{1}" + kind.rawValue }

  init(key: String, receipt: String, tabId: String, kind: PanePromptKind, popover: PanePopover<PromptBodyView>) {
    self.key = key
    self.receipt = receipt
    self.tabId = tabId
    self.kind = kind
    self.popover = popover
    input.shown(at: ProcessInfo.processInfo.systemUptime)
  }

  func allowInput() -> Bool { !revoked && input.allow(at: ProcessInfo.processInfo.systemUptime, activatedAt: PanePrompts.activatedAt) }

  func revoke() {
    guard kind.isCredential, !revoked else { return }
    revoked = true
    onPlacementLost?()
  }

  func place(in container: NSView?) {
    if kind.isCredential, bound, container !== boundSlot { revoke() }
    if self.container !== container {
      self.container = container
      if container != nil { input.shown(at: ProcessInfo.processInfo.systemUptime) }
    }
    if kind.isCredential, !bound, !revoked, let container {
      bound = true
      boundSlot = container
    }
    popover.place(in: container)
    refit()
  }

  private func refit() {
    let width = popover.wrap.bounds.width
    guard let leftWidth = kind.leftWidth, width != fitWidth, var placement, placement.left != nil else { return }
    fitWidth = width
    placement.left = PanePromptSpecs.promptLeft(urlLeft: PanePrompts.urlLeft(tabId) ?? 0, paneWidth: Double(width), width: leftWidth)
    self.placement = placement
    popover.popover.set(placement: placement, dark: dark)
  }
}

@MainActor
final class PaneChooserEntry {
  let id: Int
  let tabId: String
  let popover: PanePopover<DeviceChooserView>
  var placement: PopoverPlacement?
  var dark = false
  private var input = PromptInputGuard()
  private var fitWidth: CGFloat = -1

  init(id: Int, tabId: String, popover: PanePopover<DeviceChooserView>) {
    self.id = id
    self.tabId = tabId
    self.popover = popover
    input.shown(at: ProcessInfo.processInfo.systemUptime)
  }

  func allowInput() -> Bool { input.allow(at: ProcessInfo.processInfo.systemUptime, activatedAt: PanePrompts.activatedAt) }

  func refit() {
    let width = popover.wrap.bounds.width
    guard width != fitWidth, var placement else { return }
    fitWidth = width
    placement.left = PanePromptSpecs.promptLeft(urlLeft: PanePrompts.urlLeft(tabId) ?? 0, paneWidth: Double(width), width: PanePromptSpecs.deviceChooserWidth)
    self.placement = placement
    popover.popover.set(placement: placement, dark: dark)
  }
}

@MainActor
final class PaneOverlayHost {
  let windowId: String
  private var stopped = false
  private var sadTabs: [String: SadTabView] = [:]
  private var histories: [String: PanePopover<HistoryPanelView>] = [:]
  private var historyInstances: [String: Int] = [:]
  private var cliPills: [String: CliControlPillView] = [:]
  private var swipes: [String: (wrap: PanePopoverWrap, capsule: SwipeCapsuleView)] = [:]
  private var navigationSwipes: [String: NativeNavigationSwipe] = [:]
  private var fromJS: [String: Any] = [:]
  private var prompts: [String: PanePromptEntry] = [:]
  private var choosers: [String: PaneChooserEntry] = [:]
  private static let swipeFavicons: SidebarFavicons = {
    let made = SidebarFavicons()
    made.loader = { request in try await NativeSidebar.favicon(request) }
    return made
  }()

  init(windowId: String) {
    self.windowId = windowId
  }

  private func promptSlot(_ tabId: String) -> NSView? { NativePaneOverlays.promptSlot(windowId, tabId) }

  private func paneSlot(_ tabId: String) -> NSView? { PaneOverlays.shared.container(windowId: windowId, tabId: tabId, layer: .native) }

  private func slot(_ tabId: String) -> NSView? { paneSlot(tabId) ?? NativePageStatus.slot(windowId, tabId) }

  private func entry(_ value: Any?, kind: String, tabId: String) -> Data? {
    guard let object = (value as? [String: Any])?[kind] as? [String: Any] else { return nil }
    return try? JSONSerialization.data(withJSONObject: object)
  }

  func refresh() { apply(fromJS) }

  func shows(_ tabId: String) -> Bool {
    sadTabs[tabId] != nil || cliPills[tabId] != nil || prompts.values.contains { $0.tabId == tabId } || choosers.values.contains { $0.tabId == tabId }
  }

  func apply(_ tabs: [String: Any]) {
    guard !stopped else { return }
    fromJS = tabs
    var sad = Set<String>()
    var listed = Set<String>()
    var piloted = Set<String>()
    for (tabId, value) in tabs {
      if !PanePrompts.owns(tabId), let data = entry(value, kind: "sadTab", tabId: tabId), let json = String(data: data, encoding: .utf8), let state = SadTabState.decode(json), state.mode != nil {
        sad.insert(tabId)
        (sadTabs[tabId] ?? makeSadTab(tabId)).update(state)
      }
      if let data = entry(value, kind: "history", tabId: tabId), let state = try? JSONDecoder().decode(HistoryPanelState.self, from: data), let placement = PanelPopover.placement(data) {
        listed.insert(tabId)
        let panel = (value as? [String: Any])?["history"] as? [String: Any]
        guard let instance = panel?["instance"] as? Int else { continue }
        if historyInstances[tabId] != instance {
          histories[tabId]?.wrap.removeFromSuperview()
          let history = makeHistory(tabId)
          historyInstances[tabId] = instance
          #if !SOLARA_NATIVE_ONLY
          wireHistory(history, tabId: tabId, instance: instance, document: panel?["document"] as? String)
          #endif
        }
        guard let history = histories[tabId] else { continue }
        if let mark = panel?["newTabMark"] as? String, mark != history.mark {
          history.mark = mark
          HistoryPanelMark.load(mark, into: history.body)
        }
        history.body.update(state)
        history.popover.set(placement: placement, dark: state.dark)
      }
      if let data = entry(value, kind: "cliPill", tabId: tabId), let json = String(data: data, encoding: .utf8), let state = CliPillState.decode(json) {
        piloted.insert(tabId)
        (cliPills[tabId] ?? makeCliPill(tabId)).update(state)
      }
    }
    for found in PanePrompts.cliPills(in: windowId) {
      piloted.insert(found.tabId)
      (cliPills[found.tabId] ?? makeCliPill(found.tabId)).update(found.state)
    }
    for tabId in PanePrompts.sadTabs(in: windowId) {
      guard let state = PanePrompts.sadTab(windowId, tabId) else { continue }
      sad.insert(tabId)
      (sadTabs[tabId] ?? makeSadTab(tabId)).update(state)
    }
    var asking = Set<String>()
    for found in PanePrompts.prompts(in: windowId, paneWidth: { [weak self] in self?.promptSlot($0).map { Double($0.bounds.width) } }) {
      guard let state = PromptState.decode(found.json), let placement = found.json.data(using: .utf8).flatMap(PanelPopover.placement) else { continue }
      let id = PanePromptEntry.id(found.tabId, found.kind)
      asking.insert(id)
      if prompts[id]?.receipt != found.receipt {
        prompts[id]?.popover.wrap.removeFromSuperview()
        let made = PanePromptEntry(key: found.key, receipt: found.receipt, tabId: found.tabId, kind: found.kind, popover: makePrompt(found, id))
        let (tabId, kind, key) = (found.tabId, found.kind, found.key)
        made.onPlacementLost = { PanePrompts.placementLost(tabId, kind, key) }
        #if DEBUG
        if kind.isCredential { PanePrompts.devNoteDraw() }
        #endif
        prompts[id] = made
      }
      let entry = prompts[id]!
      entry.placement = placement
      entry.dark = state.dark
      entry.popover.popover.set(placement: placement, dark: state.dark)
      entry.popover.body.update(state)
    }
    for (id, entry) in prompts where !asking.contains(id) {
      entry.popover.wrap.removeFromSuperview()
      prompts[id] = nil
    }
    var choosing = Set<String>()
    for found in PanePrompts.choosers(in: windowId, paneWidth: { [weak self] in self?.promptSlot($0).map { Double($0.bounds.width) } }) {
      guard let state = DeviceChooserState.decode(found.json), let placement = found.json.data(using: .utf8).flatMap(PanelPopover.placement) else { continue }
      choosing.insert(found.tabId)
      if choosers[found.tabId]?.id != found.id {
        choosers[found.tabId]?.popover.wrap.removeFromSuperview()
        choosers[found.tabId] = PaneChooserEntry(id: found.id, tabId: found.tabId, popover: makeChooser(found.tabId, found.id))
      }
      let entry = choosers[found.tabId]!
      entry.placement = placement
      entry.dark = state.dark
      entry.popover.popover.set(placement: placement, dark: state.dark)
      entry.popover.body.update(state)
    }
    for (tabId, entry) in choosers where !choosing.contains(tabId) {
      entry.popover.wrap.removeFromSuperview()
      choosers[tabId] = nil
    }
    for (tabId, view) in sadTabs where !sad.contains(tabId) {
      view.removeFromSuperview()
      sadTabs[tabId] = nil
    }
    for (tabId, history) in histories where !listed.contains(tabId) {
      history.wrap.removeFromSuperview()
      histories[tabId] = nil
      historyInstances[tabId] = nil
    }
    for (tabId, pill) in cliPills where !piloted.contains(tabId) {
      pill.removeFromSuperview()
      cliPills[tabId] = nil
    }
    relayout()
  }

  private func makeSadTab(_ tabId: String) -> SadTabView {
    let view = SadTabView(frame: .zero)
    let windowId = windowId
    view.onAction = { action in
      if PanePrompts.owns(tabId) { return PanePrompts.sadTabAction(windowId, tabId, action) }
      #if !SOLARA_NATIVE_ONLY
      Task { @MainActor in _ = await SettingsAdapters.js("pane.sadTab", windowId, tabId, action.rawValue) }
      #endif
    }
    view.autoresizingMask = [.width, .height]
    sadTabs[tabId] = view
    return view
  }

  private func makePrompt(_ found: PanePrompts.Shown, _ id: String) -> PanePopover<PromptBodyView> {
    let prompt = PanePopover(PromptBodyView(frame: .zero))
    let windowId = windowId
    let tabId = found.tabId
    let kind = found.kind
    let receipt = found.receipt
    prompt.body.onHeight = { [weak prompt] h in prompt?.setHeight(h) }
    if kind.isCredential {
      prompt.wrap.onLeave = { [weak self] in
        guard let entry = self?.prompts[id], entry.receipt == receipt else { return }
        entry.revoke()
      }
    }
    prompt.body.onEvent = { [weak self] event in
      guard let entry = self?.prompts[id], entry.receipt == receipt, !entry.revoked,
        entry.popover.wrap.window != nil, !entry.popover.wrap.isHiddenOrHasHiddenAncestor else {
        #if DEBUG
        if kind.isCredential { PanePrompts.devNoteRefused() }
        #endif
        return
      }
      if case .choice = event {} else if !entry.allowInput() {
        #if DEBUG
        if kind.isCredential { PanePrompts.devNoteRefused() }
        #endif
        return
      }
      PanePrompts.promptEvent(windowId, tabId, kind, receipt, event)
    }
    if kind == .popups {
      prompt.popover.onDismiss = { [weak self] in
        guard self?.prompts[id]?.receipt == receipt else { return }
        PanePrompts.promptEvent(windowId, tabId, kind, receipt, .close)
      }
    }
    return prompt
  }

  private func makeChooser(_ tabId: String, _ chooserId: Int) -> PanePopover<DeviceChooserView> {
    let chooser = PanePopover(DeviceChooserView(frame: .zero))
    chooser.body.onHeight = { [weak chooser] h in chooser?.setHeight(h) }
    chooser.body.onEvent = { [weak self] event in
      guard let self, let entry = self.choosers[tabId], entry.id == chooserId,
        entry.popover.wrap.window != nil, !entry.popover.wrap.isHiddenOrHasHiddenAncestor else { return }
      if case .choose = event, !entry.allowInput() { return }
      PanePrompts.chooserAction(self.windowId, tabId, chooserId, event)
    }
    return chooser
  }

  private func makeHistory(_ tabId: String) -> PanePopover<HistoryPanelView> {
    let history = PanePopover(HistoryPanelView(frame: .zero))
    history.body.favicons.loader = { request in try await NativeSidebar.favicon(request) }
    history.body.onHeight = { [weak history] h in history?.setHeight(h) }
    history.wrap.autoresizingMask = [.width, .height]
    histories[tabId] = history
    return history
  }

  #if !SOLARA_NATIVE_ONLY
  private func wireHistory(_ history: PanePopover<HistoryPanelView>, tabId: String, instance: Int, document: String?) {
    let windowId = windowId
    func send(_ event: [String: Any]) {
      let payload = event.merging(["instance": instance, "document": document as Any? ?? NSNull()]) { value, _ in value }
      Task { @MainActor in _ = await SettingsAdapters.js("pane.history", windowId, tabId, payload) }
    }
    history.popover.onDismiss = { send(["kind": "dismiss"]) }
    history.body.onEvent = { event in
      switch event {
      case .open(let index, let click): send(["kind": "open", "index": index, "metaKey": click.meta, "shiftKey": click.shift, "altKey": click.alt, "middle": click.middle])
      case .fullHistory: send(["kind": "fullHistory"])
      }
    }
  }
  #endif

  private func makeCliPill(_ tabId: String) -> CliControlPillView {
    let pill = CliControlPillView(frame: .zero)
    pill.onStop = { NativeCliControl.shared.stop() }
    pill.autoresizingMask = [.width, .height]
    cliPills[tabId] = pill
    return pill
  }

  func mediaViews(_ kind: String) -> [NSView] {
    switch kind {
    case NativeMedia.cliPill: return Array(cliPills.values)
    default: return []
    }
  }

  func swipe(_ tabId: String, _ message: [String: Any]) {
    let op = message["op"] as? String
    if op == "show" {
      let entry = swipes[tabId] ?? makeSwipe(tabId)
      Self.place(entry.wrap, in: slot(tabId), bottom: false)
      entry.capsule.frame = entry.wrap.bounds
      let theme = message["theme"] as? [String: Any] ?? [:]
      let direction = SwipeCapsuleDirection(rawValue: message["direction"] as? String ?? "") ?? .back
      HostedSwipeCapsule.loadMark(message["newTabMark"] as? String, into: entry.capsule)
      entry.capsule.show(direction, theme: SwipeCapsuleTheme(dark: theme["dark"] as? Bool ?? false, textPrimary: theme["textPrimary"] as? String ?? "#000000D9", textSecondary: theme["textSecondary"] as? String ?? "#00000080"), profileId: message["profileId"] as? String ?? "")
      return relayout()
    }
    guard let capsule = swipes[tabId]?.capsule else { return }
    let number = { (key: String) -> CGFloat? in (message[key] as? NSNumber).map { CGFloat($0.doubleValue) } }
    switch op {
    case "move": capsule.move(x: number("x"), nudge: number("nudge"))
    case "confirm": capsule.setConfirmed(message["confirmed"] as? Bool ?? false)
    case "list":
      let items = (message["items"] as? [[String: Any]] ?? []).map { SwipeCapsuleItem(title: $0["title"] as? String ?? "", url: $0["url"] as? String ?? "", favicon: $0["favicon"] as? String, newTab: $0["newTab"] as? Bool ?? false) }
      capsule.presentList(items)
    case "select":
      capsule.move(nudge: number("nudge"))
      capsule.select(message["index"] as? Int ?? 0)
    case "dismiss": capsule.dismiss(delay: (message["delay"] as? NSNumber)?.doubleValue ?? 0)
    default: break
    }
  }

  private func makeSwipe(_ tabId: String) -> (wrap: PanePopoverWrap, capsule: SwipeCapsuleView) {
    let wrap = PanePopoverWrap()
    let capsule = SwipeCapsuleView(frame: .zero)
    capsule.favicons = Self.swipeFavicons
    capsule.autoresizingMask = [.width, .height]
    wrap.addSubview(capsule)
    capsule.onDismissed = { [weak self, weak capsule] in
      guard let self, let capsule, self.swipes[tabId]?.capsule === capsule else { return }
      self.swipes[tabId]?.wrap.removeFromSuperview()
      self.swipes[tabId] = nil
      self.relayout()
    }
    wrap.autoresizingMask = [.width, .height]
    swipes[tabId] = (wrap, capsule)
    return (wrap, capsule)
  }

  func stop() {
    guard !stopped else { return }
    stopped = true
    navigationSwipes.values.forEach { $0.stop() }
    navigationSwipes = [:]
    sadTabs.values.forEach { $0.removeFromSuperview() }
    histories.values.forEach { $0.wrap.removeFromSuperview() }
    cliPills.values.forEach { $0.removeFromSuperview() }
    swipes.values.forEach { $0.wrap.removeFromSuperview() }
    prompts.values.forEach { $0.popover.wrap.removeFromSuperview() }
    choosers.values.forEach { $0.popover.wrap.removeFromSuperview() }
    sadTabs = [:]
    histories = [:]
    historyInstances = [:]
    cliPills = [:]
    swipes = [:]
    prompts = [:]
    choosers = [:]
    fromJS = [:]
    NativePaneOverlays.updatePromptDemand(windowId, tabs: [])
  }

  func relayout() {
    guard !stopped else { return }
    reconcileNavigationSwipes()
    for (tabId, view) in sadTabs {
      let pane = paneSlot(tabId)
      Self.place(view, in: pane ?? slot(tabId), bottom: pane != nil)
      view.isHidden = view.superview == nil || view.showing == nil
    }
    let prompting = Set(prompts.values.map(\.tabId)).union(choosers.keys)
    NativePaneOverlays.updatePromptDemand(windowId, tabs: prompting.filter { NativePaneOverlays.nativePromptSlot(windowId, $0) == nil })
    for entry in prompts.values {
      entry.place(in: promptSlot(entry.tabId))
    }
    for entry in choosers.values {
      entry.popover.place(in: promptSlot(entry.tabId))
      entry.refit()
    }
    for (tabId, history) in histories { history.place(in: slot(tabId)) }
    for (tabId, pill) in cliPills { Self.place(pill, in: slot(tabId), bottom: false) }
    for (tabId, entry) in swipes {
      Self.place(entry.wrap, in: slot(tabId), bottom: false)
      entry.capsule.frame = entry.wrap.bounds
    }
  }

  func holdsToolbar(_ tabId: String) -> Bool { navigationSwipes[tabId]?.hasMenu == true }

  func openNavigationMenu(_ tabId: String, direction: SwipeCapsuleDirection) {
    relayout()
    navigationSwipes[tabId]?.openMenu(direction)
  }

  func closeNavigationMenu(_ tabId: String) {
    navigationSwipes[tabId]?.dismissMenu()
  }

  private func reconcileNavigationSwipes() {
    let little = NativeLittleSolara.host(windowId)
    guard little != nil || NativeWindowShell.nativeLayoutActive(windowId), PageIssuer.shared != nil,
      let snapshot = NativeStoreHandle.store?.snapshot else { return }
    let state = snapshot.state
    let generation = NativeWindowShell.nativeLayoutGeneration(windowId)
    let feed = NativePaneOverlays.navigation[windowId]
    let presentations = (feed?["generation"] as? NSNumber)?.uint64Value == generation ? feed?["presentations"] as? [String: [String: Any]] ?? [:] : [:]
    let peekId = state.peeks[windowId]?.tabId
    func containers(_ tabId: String) -> (input: NSView?, drawing: NSView?) {
      if let little {
        let slot = little.paneOverlay(tabId)
        return (slot, slot)
      }
      if tabId == peekId {
        let peek = TabSlots.shared.container(for: .peek(windowId))
        return (peek, peek)
      }
      return (PaneOverlays.shared.container(windowId: windowId, tabId: tabId, layer: .rn), slot(tabId))
    }
    var candidates = PaneOverlays.shared.tabIds(in: windowId)
    if let peekId { candidates.insert(peekId) }
    if little != nil, let id = state.activeTabId(windowId) { candidates.insert(id) }
    let attached = candidates.compactMap { id -> (id: String, input: NSView, drawing: NSView?)? in
      guard state.tabs[id]?.windowId == windowId else { return nil }
      let slots = containers(id)
      guard let input = slots.input, input.window != nil else { return nil }
      return (id, input, slots.drawing)
    }
    let ids = Set(attached.map { $0.id })
    let visible = attached.filter { !$0.input.isHiddenOrHasHiddenAncestor }
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.event("navigationCandidates", "\(windowId) \(ids.count) \(visible.count)")
    #endif
    for (id, entry) in navigationSwipes where !ids.contains(id) {
      entry.stop()
      navigationSwipes[id] = nil
    }
    for slots in visible {
      let id = slots.id
      let registration = TabPoolHost.shared.presentationRegistration(id) ?? PageRegistration(tabID: id, registrationGeneration: 0)
      if navigationSwipes[id]?.matches(registration, url: state.tabs[id]?.url) != true {
        navigationSwipes[id]?.stop()
        navigationSwipes[id] = NativeNavigationSwipe(windowId: windowId, generation: generation, registration: registration, compatibilityURL: state.tabs[id]?.url ?? "")
      }
      var presentation = presentations[id] ?? [:]
      if little != nil, let window = state.windows[windowId] {
        let look = NativeLayoutAppearance(state: state, profileId: window.profileId, incognito: window.incognito)
        var theme: [String: Any] = look.tokens
        theme["dark"] = look.dark
        presentation["theme"] = theme
      }
      navigationSwipes[id]?.place(input: slots.input, drawing: slots.drawing, presentation: presentation, state: state,
        revision: snapshot.rev, presentationRevision: NativePaneOverlays.navigationRevision)
    }
  }

  static func place(_ view: NSView, in container: NSView?, bottom: Bool) {
    guard let container else { return view.removeFromSuperview() }
    if view.superview !== container {
      if bottom { container.addSubview(view, positioned: .below, relativeTo: nil) } else { container.addSubview(view) }
    }
    if view.frame != container.bounds { view.frame = container.bounds }
  }

  #if DEBUG
    private func mountedHost(_ entry: PanePromptEntry) -> String {
      guard let mount = entry.popover.wrap.superview else { return "none" }
      if entry.revoked { return "revoked" }
      return mount === NativePaneOverlays.nativePromptSlot(windowId, entry.tabId) ? "native" : "inline"
    }

    func devFire(_ tabId: String, _ kind: PanePromptKind, action: String, option: String) -> Bool {
      guard let entry = prompts[PanePromptEntry.id(tabId, kind)], !entry.revoked, entry.popover.wrap.window != nil,
        !entry.popover.wrap.isHiddenOrHasHiddenAncestor else { return false }
      if kind == .password, !option.isEmpty { PanePrompts.promptEvent(windowId, tabId, kind, entry.receipt, .choice(option)) }
      PanePrompts.promptEvent(windowId, tabId, kind, entry.receipt, action == "close" ? .close : .button(action))
      return true
    }

    func describe() -> [String: Any] {
      var tabs: [String: [String: Any]] = [:]
      func inWindow(_ view: NSView, _ r: CGRect) -> [Double] {
        let w = view.convert(r, to: nil)
        let h = view.window?.contentView?.bounds.height ?? 0
        return [w.minX, h - w.maxY, w.width, w.height]
      }
      for (tabId, view) in sadTabs {
        tabs[tabId, default: [:]]["sadTab"] = ["mode": (view.showing?.rawValue).map { $0 as Any } ?? NSNull(), "hidden": view.isHiddenOrHasHiddenAncestor, "frame": inWindow(view, view.bounds), "controls": view.controlFrames.mapValues { inWindow(view, $0) }]
      }
      for entry in prompts.values {
        let info: [String: Any]
        switch entry.kind {
        case .password:
          info = entry.popover.describe(inWindow, controls: ["save", "update", "never", "nope", "dismiss", "close"]).merging(["host": mountedHost(entry)]) { _, host in host }
        case .autofill:
          info = entry.popover.describe(inWindow, controls: ["accept", "decline", "close"]).merging(["host": mountedHost(entry)]) { _, host in host }
        default:
          info = entry.popover.describe(inWindow).merging(["key": entry.key]) { _, key in key }
        }
        tabs[entry.tabId, default: [:]][entry.kind.rawValue] = info
      }
      for entry in choosers.values { tabs[entry.tabId, default: [:]]["deviceChooser"] = entry.popover.describe(inWindow).merging(["id": entry.id]) { _, id in id } }
      for (tabId, history) in histories { tabs[tabId, default: [:]]["history"] = history.describe(inWindow) }
      let casts = NativeCast.panePickers(windowId)
      for (tabId, cast) in casts { tabs[tabId, default: [:]]["castPicker"] = cast.describe(inWindow) }
      for (tabId, pill) in cliPills { tabs[tabId, default: [:]]["cliPill"] = ["frame": inWindow(pill, pill.bounds), "pill": inWindow(pill, pill.pillFrame), "shown": pill.shown, "progress": pill.progress] }
      let shares = NativeDisplayCapture.panePickers(windowId)
      for (tabId, share) in shares {
        var info = share.describe(inWindow)
        info["focused"] = share.wrap.window.map { window in (window.firstResponder as? NSView).map { $0 === share.popover || $0.isDescendant(of: share.popover) } ?? false } ?? false
        tabs[tabId, default: [:]]["sharePicker"] = info
      }
      for (tabId, entry) in swipes {
        let c = entry.capsule
        let s = c.sample()
        tabs[tabId, default: [:]]["swipe"] = ["shown": c.shown, "active": c.active, "direction": c.direction.rawValue, "confirmed": c.confirmed, "items": c.items?.map(\.title) ?? NSNull(), "selected": c.selected,
          "frame": inWindow(c, s.frame), "area": inWindow(entry.wrap, entry.wrap.bounds), "radius": s.radius, "opacity": s.opacity, "scale": s.scale, "iconScale": s.iconScale, "list": s.list, "pill": s.pill]
      }
      for (tabId, entry) in navigationSwipes {
        if let history = entry.describeMenu(inWindow) { tabs[tabId, default: [:]]["history"] = history }
        tabs[tabId, default: [:]]["swipe"] = entry.describeCapsule(inWindow)
      }
      let card = NativeWindowShell.host(windowId)?.shell.card
      let layer = PaneOverlays.shared.layer(windowId: windowId)
      return ["top": layer != nil && card?.subviews.last === layer, "inCard": !(sadTabs.isEmpty && histories.isEmpty && swipes.isEmpty && cliPills.isEmpty && casts.isEmpty && shares.isEmpty) && layer != nil && layer?.superview === card, "tabs": tabs]
    }
  #endif
}

#if DEBUG && SOLARA_PROBES
private extension PaneOverlayHost {
  func navigationSwipe(_ id: String) -> NativeNavigationSwipe? { navigationSwipes[id] }
}

private extension NativeNavigationSwipe {
  func backTitles(_ completion: @escaping ([String]) -> Void) {
    history(.back) { completion($0.map(\.title)) }
  }
}

@MainActor
public enum PaneOverlayRead {
  public static func swipeHosts(windowId: String, tabId: String) -> [[String: Any]] {
    let pane = NativePaneOverlays.host(windowId)?.navigationSwipe(tabId)?.describeCapsule(PanePopoverWrap.inWindow)
    let page = NativePageSwipes.shared.snapshot(windowId)[tabId]?["swipe"] as? [String: Any]
    return [pane, page].compactMap { $0 }
  }

  public static func backTitles(windowId: String, tabId: String, completion: @escaping ([String]) -> Void) -> Bool {
    guard let swipe = NativePaneOverlays.host(windowId)?.navigationSwipe(tabId) else { return false }
    swipe.backTitles(completion)
    return true
  }

  public static func openControls(tabId: String, kind: String) -> Bool {
    NativeSelectionTools.setPopover(tabId, value: kind)[tabId] == kind
  }

  public static func find(windowId: String, tabId: String) -> [String: Any]? {
    guard let root = WindowHost.contentView(windowId) else { return nil }
    return NativeFindBarView.inspect(root, tabId: tabId)
  }

  public static func site(windowId: String, tabId: String) -> [String: Any]? {
    NativeSiteControls.shared.overlayDescription(windowId: windowId, tabId: tabId)
  }

  public static func snapshot(windowId: String) -> [String: Any]? { NativePaneOverlays.snapshot(windowId) }

  public static func selection(windowId: String, tabId: String) -> [String: Any]? {
    (NativePaneOverlays.snapshot(windowId)?["tabs"] as? [String: [String: Any]])?[tabId]?["selection"] as? [String: Any]
  }

  public static func zoom(windowId: String, tabId: String) -> [String: Any]? {
    (NativePaneOverlays.snapshot(windowId)?["tabs"] as? [String: [String: Any]])?[tabId]?["zoom"] as? [String: Any]
  }

  public static func history(windowId: String, tabId: String) -> [String: Any]? {
    (NativePaneOverlays.snapshot(windowId)?["tabs"] as? [String: [String: Any]])?[tabId]?["history"] as? [String: Any]
  }

  public static func sadTab(windowId: String, tabId: String) -> [String: Any]? {
    (NativePaneOverlays.snapshot(windowId)?["tabs"] as? [String: [String: Any]])?[tabId]?["sadTab"] as? [String: Any]
  }

  public static func openHistory(windowId: String, tabId: String, back: Bool) -> Bool {
    guard NativeWindowShell.nativeLayoutActive(windowId) else {
      return NativeHistoryMenu.shared.open(windowId: windowId, tabId: tabId, back: back, anchor: nil)
    }
    guard let host = NativePaneOverlays.host(windowId) else { return false }
    host.openNavigationMenu(tabId, direction: back ? .back : .forward)
    return true
  }

  public static func statusBubble(windowId: String, tabId: String) -> [String: Any]? {
    NativePageStatus.shared.snapshot(windowId)[tabId]?["statusBubble"] as? [String: Any]
  }

  public static func swipe(windowId: String, tabId: String) -> [String: Any]? {
    (NativePaneOverlays.snapshot(windowId)?["tabs"] as? [String: [String: Any]])?[tabId]?["swipe"] as? [String: Any]
  }

  public static func cliPill(windowId: String, tabId: String) -> [String: Any]? {
    (NativePaneOverlays.snapshot(windowId)?["tabs"] as? [String: [String: Any]])?[tabId]?["cliPill"] as? [String: Any]
  }

  public static func toast(windowId: String) -> [String: Any]? {
    NativeSplitChrome.toastSnapshot(windowId)
  }

  public static func setCliIndicator(shown: Bool) {
    CliPillIndicator.shared.set(shown: shown, product: Bundle.main.productName, command: Bundle.main.productName.lowercased())
  }
}
#endif

@MainActor
final class NativeNavigationSwipe {
  let registration: PageRegistration
  let windowId: String
  private let generation: UInt64
  private let compatibilityURL: String
  private let target = NativeSwipeTarget(frame: .zero)
  private let controller = NavigationSwipeController()
  var capsule: SwipeCapsuleView { controller.capsule }
  private var configurationRevision: Int?
  private var configurationPresentationRevision: UInt64?
  private var stopped = false
  private var menu: PanePopover<HistoryPanelView>?
  var hasMenu: Bool { menu != nil }
  private var menuSequence = 0

  init(windowId: String, generation: UInt64, registration: PageRegistration, compatibilityURL: String) {
    self.windowId = windowId
    self.generation = generation
    self.registration = registration
    self.compatibilityURL = compatibilityURL
    target.coversPage = true
    target.autoresizingMask = [.width, .height]
    controller.capsule.autoresizingMask = [.width, .height]
    controller.isCurrent = { [weak self] in self?.current == true }
    controller.onVerticalMotion = { [weak self] in self?.target.allowsVerticalMotion = $0 }
    controller.loadHistory = { [weak self] direction, completion in self?.history(direction, completion) }
    controller.navigate = { [weak self] action in self?.navigate(action) }
    target.onSwipe = { [weak self] event in
      guard let self else { return }
      self.controller.input(phase: event["phase"] as? String ?? "", direction: SwipeCapsuleDirection(rawValue: event["direction"] as? String ?? "") ?? .back,
        distance: (event["distance"] as? NSNumber)?.doubleValue ?? 0, dy: (event["dy"] as? NSNumber)?.doubleValue ?? 0)
    }
  }

  func matches(_ next: PageRegistration, url: String?) -> Bool {
    registration == next && (registration.registrationGeneration != 0 || url == compatibilityURL)
  }

  private var pageCurrent: Bool {
    guard let registry = PageIssuer.shared?.registry else { return false }
    if registration.registrationGeneration != 0 { return registry.descriptor(registration) != nil }
    return matches(registration, url: NativeStoreHandle.store?.state.tabs[registration.tabID]?.url) && !registry.descriptors.contains { $0.tabID == registration.tabID }
  }

  private var current: Bool {
    !stopped && target.window != nil && !target.isHiddenOrHasHiddenAncestor && NativeWindowShell.nativeLayoutGeneration(windowId) == generation
      && TabPoolHost.shared.windowOf(registration.tabID) == windowId && pageCurrent
  }

  func place(input: NSView?, drawing: NSView?, presentation: [String: Any], state: BrowserState, revision: Int, presentationRevision: UInt64,
    engineHistory: (back: Bool, forward: Bool)? = nil) {
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.event("navigationPlace", "\(windowId) \(registration.tabID)")
    #endif
    menu?.place(in: drawing)
    PaneOverlayHost.place(target, in: input, bottom: false)
    PaneOverlayHost.place(controller.capsule, in: drawing, bottom: false)
    guard configurationRevision != revision || configurationPresentationRevision != presentationRevision else { return }
    configurationRevision = revision
    configurationPresentationRevision = presentationRevision
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.event("navigationConfigure", "\(windowId) \(registration.tabID) \(revision) \(presentationRevision)")
    #endif
    let pageID = self.pageID(in: state)
    let live = state.live[pageID]
    let history = historyFacts(pageID)
    let tab = state.tabs[registration.tabID]
    let opener = tab?.openerId.flatMap { state.tabs[$0] }
    let openerBack = history.historyKnown && (live != nil || engineHistory != nil) && opener?.windowId == windowId && opener?.profileId == tab?.profileId
      && state.peeks[windowId]?.tabId != registration.tabID && Splits.splitOf(state, registration.tabID) == nil
      && !state.inPinnedContainer(registration.tabID)
    let canGoBack = live?.canGoBack == true || engineHistory?.back == true
    let canGoForward = live?.canGoForward == true || engineHistory?.forward == true
    target.canSwipeBack = !history.newTabShown && (canGoBack || history.backToNewTab || NativeEngineCommands.hasBack(pageID) || openerBack)
    target.canSwipeForward = history.newTabShown || canGoForward
    controller.profileId = tab?.profileId ?? ""
    if let theme = presentation["theme"] as? [String: Any] {
      controller.theme = SwipeCapsuleTheme(dark: theme["dark"] as? Bool ?? false, textPrimary: theme["textPrimary"] as? String ?? "#000000D9", textSecondary: theme["textSecondary"] as? String ?? "#00000080")
    }
  }

  private func pageID(in state: BrowserState) -> String {
    state.tabs[registration.tabID]?.pageIn.flatMap { $0.isEmpty ? nil : $0 } ?? registration.tabID
  }

  private func historyFacts(_ pageID: String) -> (newTabShown: Bool, backToNewTab: Bool, historyKnown: Bool) {
    NativeStoreHandle.store?.menuHistoryFacts(pageID) ?? (false, false, false)
  }

  private func history(_ direction: SwipeCapsuleDirection, _ completion: @escaping ([NavigationSwipeItem]) -> Void) {
    guard current, let registry = PageIssuer.shared?.registry, let state = NativeStoreHandle.store?.state else { return }
    let pageID = self.pageID(in: state)
    let history = historyFacts(pageID)
    if registration.registrationGeneration == 0 {
      completion(direction == .back && history.backToNewTab && !history.newTabShown ? [.init(title: "New Tab", url: "", offset: 0, newTab: true)] : [])
      return
    }
    let scope = NativeEngineCommands.pageScope(registration.tabID)
    let shown = history.newTabShown
    if shown && direction == .back { completion([]); return }
    registry.call(registration, command: .navigationEntries) { [weak self] result in
      guard let self, self.current, let scope, let currentScope = NativeEngineCommands.pageScope(self.registration.tabID),
        currentScope.identity == scope.identity, currentScope.documentRevision == scope.documentRevision,
        currentScope.tab.navigation == scope.tab.navigation, currentScope.tab.url == scope.tab.url,
        self.historyFacts(pageID).newTabShown == shown,
        case .success(let value) = result, let entries = value.foundation as? [[String: Any]] else { return }
      let current = entries.firstIndex { $0["current"] as? Bool == true } ?? -1
      let step = direction == .back ? -1 : 1
      var items: [NavigationSwipeItem] = []
      if shown || current >= 0 {
        var index = shown ? max(current, 0) : current + step
        while entries.indices.contains(index), items.count < 15 {
          let entry = entries[index]
          let url = entry["url"] as? String ?? ""
          let title = entry["title"] as? String ?? ""
          items.append(.init(title: title.isEmpty ? url : title, url: url, offset: index - current))
          index += step
        }
      }
      if shown, items.isEmpty, let kept = NativeStoreHandle.store?.forwardOverlay(pageID) {
        items.append(.init(title: kept.title.isEmpty ? kept.url : kept.title, url: kept.url, offset: 0))
      }
      if step < 0, self.historyFacts(pageID).backToNewTab, items.count < 15 {
        items.append(.init(title: "New Tab", url: "", offset: -max(0, current), newTab: true))
      }
      completion(items)
    }
  }

  func openMenu(_ direction: SwipeCapsuleDirection) {
    guard current, let store = NativeStoreHandle.store,
      let target = ToolbarActionCommand.resolve(windowId: windowId, tabId: registration.tabID, state: store.state,
        closing: store.memory.closingWindows) else { return }
    let windowID = windowId
    guard let window = WindowHost.contentView(windowID)?.window,
      let workspaceEpoch = WindowHost.workspaceActivationEpoch else { return }
    let owner = NativeStoreHandle.ownershipGeneration
    let focus = WindowHost.commandFocusEpoch(window)
    let selection = store.workspaceActivationStamp(windowID)
    let pageID = pageID(in: store.state)
    let scope = NativeEngineCommands.pageScope(pageID)
    let peek = store.state.peeks[windowID]
    func targetCurrent() -> Bool {
      let current = NativeEngineCommands.pageScope(pageID)
      return NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen &&
        NativeStoreHandle.store === store && NativeStoreHandle.ownershipGeneration == owner &&
        WindowHost.workspaceActivationEpoch == workspaceEpoch && WindowHost.contentView(windowID)?.window === window &&
        WindowHost.commandFocusEpoch(window) == focus && store.workspaceActivationStamp(windowID) == selection &&
        store.state.peeks[windowID] == peek && target.isCurrent(in: store.state, closing: store.memory.closingWindows) &&
        current?.identity == scope?.identity && current?.documentRevision == scope?.documentRevision
    }
    controller.stop()
    menuSequence += 1
    let sequence = menuSequence
    history(direction) { [weak self] items in
      guard let self, self.current, self.menuSequence == sequence, targetCurrent(), !items.isEmpty else { return }
      self.dismissMenu()
      let menu = PanePopover(HistoryPanelView(frame: .zero))
      let theme = self.controller.theme
      let state: [String: Any] = ["items": items.map { ["title": $0.title, "url": $0.url, "newTab": $0.newTab] }, "profileId": self.controller.profileId,
        "dark": theme.dark, "theme": ["textPrimary": theme.textPrimary, "textSecondary": theme.textSecondary, "icon": theme.textSecondary]]
      guard let data = try? JSONSerialization.data(withJSONObject: state), let decoded = try? JSONDecoder().decode(HistoryPanelState.self, from: data) else { return }
      self.menu = menu
      AutoHideHost.holdsChanged(self.windowId)
      menu.body.favicons.loader = { request in try await NativeSidebar.favicon(request) }
      menu.body.onHeight = { [weak menu] in menu?.setHeight($0) }
      menu.popover.onDismiss = { [weak self] in self?.dismissMenu() }
      menu.body.onEvent = { [weak self] event in
        guard let self, self.current, targetCurrent() else { return }
        switch event {
        case .open(let index, let click):
          guard items.indices.contains(index) else { return }
          let item = items[index]
          if !click.meta && !click.shift && !click.alt && !click.middle || item.url.isEmpty {
            self.dismissMenu()
            self.navigate(.item(item))
          } else {
            if click.shift || click.alt { self.dismissMenu() }
            let mode = click.meta || click.middle ? (click.shift ? "foreground" : "background") : click.alt ? "split" : "window"
            NativeBookmarkCommands.openURL(item.url, mode: mode, windowId: self.windowId)
          }
        case .fullHistory:
          self.dismissMenu()
          _ = try? store.dispatch(Command("omniboxCommand", [.string(self.windowId), "showHistory"]), origin: .native)
        }
      }
      menu.place(in: self.controller.capsule.superview)
      var left = 12.0
      if let host = NativeWindowShell.host(self.windowId), let anchors = host.anchorPayload()?["anchors"] as? [String: [CGFloat]],
        let rect = anchors[direction == .back ? "button:back" : "button:forward"], rect.count == 4 {
        let point = self.target.convert(NSPoint(x: rect[0], y: rect[1]), from: host.shell)
        left = max(12, point.x - 18)
      }
      menu.body.update(decoded)
      menu.popover.set(placement: PopoverPlacement(width: 300, top: 12, left: left), dark: theme.dark)
    }
  }

  func dismissMenu() {
    menuSequence += 1
    guard let menu else { return }
    self.menu = nil
    menu.wrap.removeFromSuperview()
    AutoHideHost.holdsChanged(windowId)
  }

  #if DEBUG
    func describeCapsule(_ inWindow: (NSView, CGRect) -> [Double]) -> [String: Any] {
      let c = capsule
      let s = c.sample()
      return ["shown": c.shown, "active": c.active, "direction": c.direction.rawValue, "confirmed": c.confirmed,
        "newTabMark": c.items?.contains(where: { $0.newTab }) == true && (c.favicons ?? SidebarFavicons()).newTabMark != nil,
        "items": c.items?.map(\.title) ?? NSNull(), "selected": c.selected, "frame": inWindow(c, s.frame), "area": inWindow(c, c.bounds),
        "radius": s.radius, "opacity": s.opacity, "scale": s.scale, "iconScale": s.iconScale, "list": s.list, "pill": s.pill,
        "current": current, "canSwipeBack": target.canSwipeBack, "canSwipeForward": target.canSwipeForward,
        "registration": registration.registrationGeneration]
    }

    func describeMenu(_ inWindow: (NSView, CGRect) -> [Double]) -> [String: Any]? {
      menu?.describe(inWindow)
    }
  #endif

  private func navigate(_ action: NavigationSwipeAction) {
    guard current, let store = WorkspaceWrites.store else { return }
    switch action {
    case .step(let direction):
      let command = direction == .back ? "back" : "forward"
      _ = NativePinnedPageCommands.perform(command,
        arg: JSONValue.object(["tabId": .string(registration.tabID)]).text(), windowId: windowId)
    case .item(let item):
      NativeWorkspaceCommands.selectHistory(tabId: registration.tabID, offset: item.offset, newTab: item.newTab, store: store)
    }
  }

  func stop() {
    stopped = true
    dismissMenu()
    controller.stop()
    target.removeFromSuperview()
    controller.capsule.removeFromSuperview()
  }
}
