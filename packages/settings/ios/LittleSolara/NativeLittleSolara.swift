import AppKit
import SolaraCore
import SolaraShaders
import SolaraShell
import Foundation
import SolaraModel
import SolaraOmnibox
import SolaraStore
import SolaraUI
import Synchronization

@MainActor
enum NativeLittleSolara {
  private static var installed = false
  nonisolated private static let activeIds = Mutex<Set<String>>([])
  private static weak var windowStore: Store?
  private static var windowSubscription: Int?
  private static var windowLifecycle: Int?
  nonisolated private static let smallWindows = Mutex<Set<String>>([])
  private static let lifetimes: ShellLifetimes<LittleSolaraHost> = {
    let lifetimes = ShellLifetimes<LittleSolaraHost> { $0.stop() }
    lifetimes.onIds = { ids in
      activeIds.withLock { $0 = ids }
    }
    return lifetimes
  }()

  static func install() {
    guard !installed, let make = WindowHost.makeContentView else { return }
    installed = true
    PageIssuer.lifecycleObservers.append { issuer, binding, name, payload in
      guard (SmallBarPageFacts.events.contains(name) || name == "onFullscreen"), NativeStoreHandle.store === issuer.store,
        let windowId = issuer.store.state.tabs[binding.tabId]?.windowId,
        let host = host(windowId), issuer.isCurrent(binding) else { return }
      host.receive(binding, name: name, payload: payload)
    }
    WindowHost.makeContentView = { windowId in
      guard isSmallWindow(windowId) || WindowHost.openingKinds[windowId] == "small" else { return make(windowId) }
      let host = LittleSolaraHost(windowId: windowId)
      lifetimes.adopt(windowId, host)
      host.shell.onWindowChange = { [weak host] in
        guard let host, lifetimes.host(windowId) === host else { return }
        if host.shell.window != nil {
          host.attach()
        } else {
          DispatchQueue.main.async { [weak host] in
            guard let host, host.shell.window == nil else { return }
            remove(host)
          }
        }
      }
      return host.shell
    }
  }

  static func startWindowLifecycle() {
    guard windowLifecycle == nil else { return }
    install()
    WindowHost.littleWindowEvent = receiveWindowEvent
    windowLifecycle = NativeStoreHandle.subscribeLifecycle { bindWindows() }
    SolaraCoreHost.finishNativeLaunchLinks()
  }

  private static func bindWindows() {
    let store = WorkspaceWrites.store
    guard windowStore !== store else { return }
    if let windowSubscription { windowStore?.unsubscribe(windowSubscription) }
    let previous = smallWindows.withLock { ids in
      let previous = ids
      ids.removeAll()
      return previous
    }
    for id in previous { WindowHost.closeBrowserWindow(id) }
    windowStore = store
    let generation = NativeStoreHandle.ownershipGeneration
    windowSubscription = store?.subscribe { [weak store] commit in
      let changes = commit.changes
      let tracked = smallWindows.withLock { $0 }
      let state = commit.state
      let littleChanged = changes.windows.upserted.contains { state.windows[$0]?.isSmall == true }
        || changes.windows.removed.contains { tracked.contains($0) }
        || changes.tabs.upserted.contains { state.tabs[$0].map { tracked.contains($0.windowId) } == true }
      guard littleChanged else { return }
      Task { @MainActor in
        guard let store, windowStore === store, WorkspaceWrites.store === store,
          NativeStoreHandle.ownershipGeneration == generation else { return }
        syncWindows(store)
      }
    }
    if let store, !NativeStoreHandle.frozen { syncWindows(store) }
  }

  static func syncWindows(_ store: Store) {
    guard windowStore === store else { return }
    let state = store.state
    let ids = state.windowOrder.filter { state.windows[$0]?.isSmall == true }
    let live = Set(ids)
    let existing = smallWindows.withLock { ids in
      let existing = ids
      ids = live
      return existing
    }
    let removed = existing.subtracting(live)
    if !removed.isEmpty { TabPoolHost.shared.prepareCommandFocus() }
    for id in removed { WindowHost.closeBrowserWindow(id) }
    for id in ids {
      guard let window = state.windows[id], !store.memory.closingWindows.contains(id) else { continue }
      let tab = state.activeTab(id)
      let title = tab.map { $0.customTitle ?? $0.title } ?? "New Tab"
      if WindowHost.contentView(id) != nil {
        WindowHost.setBrowserWindowTitle(id, title: title)
        continue
      }
      guard !existing.contains(id) else { continue }
      let claim = tab?.adoptId.flatMap { $0.hasPrefix("link:") ? $0 : nil }
      let pointer = window.linkPointer.flatMap { value in
        value.count == 2 ? NSPoint(x: value[0], y: value[1]) : nil
      }
      WindowHost.openBrowserWindow(id, frame: window.frame, incognito: false, profile: state.engineProfile(window.profileId),
        title: title, focus: state.ui.focusedWindowId == id, chromeWindow: window.chromeWindow, small: true,
        size: state.settings["littleSolaraSize"]?.array?.compactMap(\.number), claim: claim, pointer: pointer)
    }
  }

  private static func receiveWindowEvent(_ id: String, _ event: LittleWindowEvent) {
    guard let store = windowStore, WorkspaceWrites.store === store, !NativeStoreHandle.frozen else { return }
    let ownership = NativeStoreHandle.ownershipGeneration
    if case .closed = event, WindowHost.publishesWindowTeardown, store.state.windows[id]?.isSmall == true {
      _ = try? store.dispatch(Command("setWindowClosing", [.string(id), true]), origin: .native)
    }
    DispatchQueue.main.async {
      guard WorkspaceWrites.store === store, NativeStoreHandle.ownershipGeneration == ownership,
        !NativeStoreHandle.frozen, WindowHost.publishesWindowTeardown,
        store.state.windows[id]?.isSmall == true else { return }
      let command: Command
      switch event {
      case .closed:
        guard WindowHost.contentView(id) == nil else { return }
        _ = try? store.dispatch([
          Command("closeWindow", [.string(id)]), Command("setWindowClosing", [.string(id), false]),
        ], origin: .native)
        return
      case .focused:
        guard !store.memory.closingWindows.contains(id), WindowHost.contentView(id)?.window?.isKeyWindow == true ||
          ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" else { return }
        command = Command("setFocusedWindow", [.string(id)])
      case .frame(let frame):
        guard !store.memory.closingWindows.contains(id), WindowHost.contentView(id) != nil else { return }
        command = Command("setWindowFrame", [.string(id), .array(frame.map(JSONValue.number))])
      }
      _ = try? store.dispatch(command, origin: .native)
    }
  }

  static func remove(_ host: LittleSolaraHost) {
    lifetimes.end(host.shell.windowId, ifHost: host)
  }

  static func overlay(_ windowId: String) -> NSView? {
    guard let host = host(windowId), host.acceptsOverlay else { return nil }
    return host.shell.overlay
  }

  static func isSmallWindow(_ windowId: String) -> Bool {
    NativeStoreHandle.store?.state.windows[windowId]?.kind == "small"
  }

  static var windowIds: Set<String> { lifetimes.ids }

  static func host(_ windowId: String) -> LittleSolaraHost? { lifetimes.host(windowId) }

  nonisolated static func active(_ windowId: String) -> Bool { activeIds.withLock { $0.contains(windowId) } }

  static func describe(_ windowId: String) -> [String: Any]? { host(windowId)?.describe() }

  static func barAction(_ action: SmallBarAction, windowId: String, bar: SmallBarView) {
    guard let host = host(windowId), host.shell.bar === bar, host.acceptsOverlay,
      let store = NativeStoreHandle.store,
      let tabId = bar.tabId,
      let command = SmallBarCommand.resolve(action, windowId: windowId, tabId: tabId, state: store.state, closing: store.memory.closingWindows)
    else { return }
    switch command {
    case .edit(let url):
      guard (try? store.dispatch(Command("openPanel", [.string(windowId), .string(url)]), origin: .native)) != nil else { return }
      host.refresh()
    case .menu:
      NativeOmniboxActions.urlMenu(tabId: tabId, windowId: windowId, in: bar)
    case .pin:
      if let window = bar.window { WindowHost.toggleKeepOnTop(window) }
    case .navigate(let id, let menu):
      if menu {
        guard let slot = NativePageStatus.slot(windowId, tabId), let rect = bar.controlFrames[id] else { return }
        let anchor = slot.convert(CGPoint(x: rect.midX, y: rect.midY), from: bar).x
        _ = NativeHistoryMenu.shared.open(windowId: windowId, tabId: tabId, back: id == "back", anchor: anchor)
      } else {
        NativeHistoryMenu.shared.dismiss()
        _ = NativePinnedPageCommands.perform(id, arg: JSONValue.object(["tabId": .string(tabId)]).text(), windowId: windowId)
      }
    case .copy:
      guard let data = try? JSONEncoder().encode(["tabId": tabId]),
        NativeLinkCommands.perform("copyUrl", arg: String(decoding: data, as: UTF8.self), windowId: windowId) else { return }
      bar.showCopyConfirmation()
    case .expand:
      _ = NativeBrowserServiceCommands.perform("openFile", arg: nil, windowId: windowId)
    case .profile:
      NativeWorkspaceCommands.littleProfileMenu(windowId: windowId, store: store)
    }
  }
}

@MainActor
final class LittleSolaraHost {
  let shell: LittleSolaraShellView
  private let pageHost = SmallWindowPageHost(frame: .zero)
  private var pageProps: [String: String] = [:]
  private var propsTabId: String?
  private var paneOverlays: PaneOverlayHost?
  private let panel = NativeOmniboxView()
  private var placement: NativeOmniboxPanel?
  private var backdropJSON: String?
  private var appearance: ThemeScopeProjection?
  private(set) var projectedBar: SmallBarState?
  private weak var store: Store?
  private var generation = -1
  private var subscription: Int?
  private var lifecycle: Int?
  private var pending = false
  private var stopped = false
  private var pageRegistration: PageRegistration?
  private var facts = SmallBarPageFacts()
  private weak var attachedWindow: NSWindow?
  private(set) var origin: NSRunningApplication?
  private var focusObservers: [NSObjectProtocol] = []
  #if DEBUG
  static var simulatedReturns = 0
  #endif

  func rememberOrigin(_ application: NSRunningApplication?) {
    guard let application, !application.isTerminated else { return }
    origin = application
    for name in [NSWindow.didBecomeKeyNotification, NSApplication.didResignActiveNotification] {
      focusObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        let key = note.object as? NSWindow
        MainActor.assumeIsolated {
          guard let self else { return }
          if let window = key, window === self.attachedWindow || window.parent === self.attachedWindow { return }
          self.forgetOrigin()
        }
      })
    }
  }

  private func forgetOrigin() {
    origin = nil
    for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
    focusObservers.removeAll()
  }

  func returnToOrigin() {
    defer { forgetOrigin() }
    guard attachedWindow?.isKeyWindow == true, NSApp.isActive, let origin, !origin.isTerminated else { return }
    if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" {
      #if DEBUG
      Self.simulatedReturns += 1
      #endif
      return
    }
    guard NSRunningApplication.current.isActive else { return }
    NSApp.yieldActivation(to: origin)
    origin.activate(options: [])
  }

  private var levelObserver: NSObjectProtocol?
  private var closeObserver: NSObjectProtocol?
  private var untrack: (() -> Void)?

  init(windowId: String) {
    shell = LittleSolaraShellView(windowId: windowId)
    shell.mount(.page, pageHost)
    shell.bar.isHidden = true
    shell.onResize = { [weak self] in
      self?.queueRefresh()
      NativeDownloadsPanel.smallGeometryChanged(windowId)
    }
    shell.bar.onAction = { [weak bar = shell.bar] action in
      if let bar { NativeLittleSolara.barAction(action, windowId: windowId, bar: bar) }
    }
    untrack = NativeMedia.track(NativeMedia.smallBar, windowId, shell.bar)
  }

  var acceptsOverlay: Bool {
    guard !stopped, let attachedWindow, shell.window === attachedWindow, let store,
      NativeStoreHandle.store === store, NativeStoreHandle.ownsWorkspace,
      NativeStoreHandle.ownershipGeneration == generation else { return false }
    return store.state.windows[shell.windowId]?.isSmall == true
      && !store.memory.closingWindows.contains(shell.windowId)
  }

  func paneOverlay(_ tabId: String) -> NSView? {
    guard acceptsOverlay, store?.state.activeTabId(shell.windowId) == tabId else { return nil }
    return pageHost.overlay
  }

  func setShareBand(_ clip: ShareBandClip?, height: CGFloat) {
    pageHost.setShareBand(clip, height: height)
  }

  func spreadTarget(_ hit: NSView) -> WindowMagnify.Target? {
    guard acceptsOverlay, let strip = shell.view(in: .bar), hit === strip || hit.isDescendant(of: strip),
      let tabId = shell.bar.tabId, allowsSpread(tabId) else { return nil }
    let document = PageIssuer.shared?.commandReceipt(tabId: tabId)
    var cancelled = false
    return { [weak self] phase, total in
      guard let self, !cancelled else { return }
      let valid = self.allowsSpread(tabId) && PageIssuer.shared?.commandReceipt(tabId: tabId) == document
      let end = phase.contains(.ended) || phase.contains(.cancelled) || !valid
      let commit = valid && phase.contains(.ended) && PeekPinch.outcome(total) == .open
      cancelled = end
      self.shell.followSpread(total, finished: end, commit: commit)
      if commit { NativeLittleSolara.barAction(.button("open"), windowId: self.shell.windowId, bar: self.shell.bar) }
    }
  }

  private func allowsSpread(_ tabId: String) -> Bool {
    guard acceptsOverlay, let state = store?.state, state.settings.littleSolaraGestures,
      state.activeTabId(shell.windowId) == tabId, state.windowUi[shell.windowId]?.panelOpen != true,
      PageIssuer.shared?.runtimeState(tabId: tabId)?.fullscreen != true else { return false }
    return true
  }

  func ownsPanel(_ view: NativeOmniboxView) -> Bool { panel === view }

  func attach() {
    guard !stopped, let window = shell.window, attachedWindow !== window else { return }
    if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    if let levelObserver { NotificationCenter.default.removeObserver(levelObserver) }
    levelObserver = NotificationCenter.default.addObserver(forName: WindowHost.levelChanged, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
    attachedWindow = window
    let id = shell.windowId
    closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) {
      [weak self, weak window] _ in
      MainActor.assumeIsolated {
        guard let self, let window, self.shell.window === window else { return }
        NativeLittleSolara.remove(self)
      }
    }
    ShellWindowEdge.setLightsCenter(id, LittleSolaraMetrics.lightsCenter)
    if lifecycle == nil {
      panel.mountSmallPanel(windowId: id, in: shell.overlay)
      lifecycle = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.followStore() }
    } else {
      dismissOverlays()
      refresh()
    }
    if paneOverlays == nil { paneOverlays = NativePaneOverlays.adopt(id) }
    pageHost.track(id)
    TabSlots.shared.set(.card(id), container: pageHost.viewport)
    TabPoolHost.shared.start()
    DispatchQueue.main.async { [weak self, weak window] in
      guard let self, let window, !self.stopped, self.shell.window === window else { return }
      self.refresh()
      NotificationCenter.default.post(name: WindowHost.littleContentReady, object: self.shell)
    }
    NativeDownloadsPanel.queueRefresh()
  }

  private func followStore() {
    let current = NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    let nextGeneration = NativeStoreHandle.ownershipGeneration
    guard store !== current || generation != nextGeneration else { return }
    if let subscription { store?.unsubscribe(subscription) }
    store = current
    generation = nextGeneration
    pageRegistration = nil
    facts = SmallBarPageFacts()
    let id = shell.windowId
    let appDark = Mutex(current?.state.ui.appDark ?? false)
    subscription = current?.subscribe { [weak self] commit in
      let changes = commit.changes
      let window = commit.state.windows[id]
      let tabId = commit.state.activeTabId(id)
      let appearanceChanged = appDark.withLock { dark in
        let next = commit.state.ui.appDark
        defer { dark = next }
        return dark != next
      }
      func affects(_ table: TableChange, _ key: String?) -> Bool {
        key.map { table.upserted.contains($0) || table.removed.contains($0) } ?? false
      }
      guard affects(changes.windows, id) || affects(changes.windowUi, id) || affects(changes.tabs, tabId)
        || affects(changes.live, tabId) || affects(changes.profiles, window?.profileId)
        || changes.lists.contains("profileOrder") || appearanceChanged
        || changes.settingsChanged.contains(where: ["spacesFollowAppearance", "lightColorsKeepWhiteText"].contains)
        || changes.settingsRemoved.contains(where: ["spacesFollowAppearance", "lightColorsKeepWhiteText"].contains)
        || commit.commands.contains(where: { $0.name == "setWindowClosing" && $0.args.first?.string == id }) else { return }
      DispatchQueue.main.async { self?.queueRefresh() }
    }
    refresh()
  }

  func receive(_ binding: PageHostBinding, name: String, payload: JSONValue) {
    guard acceptsOverlay, store?.state.activeTabId(shell.windowId) == binding.tabId else { return }
    if pageRegistration != binding.registration {
      pageRegistration = binding.registration
      facts = SmallBarPageFacts()
    }
    let previous = facts
    facts.receive(name, payload)
    if previous != facts || name == "onFullscreen" { queueRefresh() }
  }

  private func queueRefresh() {
    guard !stopped, !pending else { return }
    pending = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.pending = false
      self.refresh()
    }
  }

  func stop() {
    guard !stopped else { return }
    stopped = true
    forgetOrigin()
    if let subscription { store?.unsubscribe(subscription) }
    subscription = nil
    if let lifecycle { NativeStoreHandle.unsubscribeLifecycle(lifecycle) }
    lifecycle = nil
    if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    closeObserver = nil
    if let levelObserver { NotificationCenter.default.removeObserver(levelObserver) }
    levelObserver = nil
    attachedWindow = nil
    pageHost.untrack()
    if let paneOverlays { NativePaneOverlays.end(shell.windowId, ifHost: paneOverlays) }
    paneOverlays = nil
    TabSlots.shared.remove(.card(shell.windowId), container: pageHost.viewport)
    NativeShareBand.windowEnded(shell.windowId)
    pageHost.setShareBand(nil, height: 0)
    untrack?()
    untrack = nil
    dismissOverlays()
    panel.unmountSmallPanel()
  }

  func dismissOverlays() {
    NativeExtensionActionPopup.close(windowId: shell.windowId, restoreFocus: false)
    NativeDownloadsPanel.removeSmall(shell.windowId)
    shell.setCommandPanelModal(shown: false)
    panel.projectSmallPanel(nil, theme: panel.bar.theme)
    placement = nil
  }

  func refresh() {
    guard !stopped else { return }
    guard acceptsOverlay, let store else { return dismissOverlays() }
    let id = shell.windowId
    let state = store.state
    guard let window = state.windows[id] else { return }
    let page = SmallBarPage.resolve(windowId: id, state: state, closing: store.memory.closingWindows)
    let binding = page.flatMap { PageIssuer.shared?.binding(tabId: $0.id) }
    if pageRegistration != binding?.registration {
      pageRegistration = binding?.registration
      facts = SmallBarPageFacts()
    }
    let look = NativeLayoutAppearance(state: state, profileId: window.profileId, incognito: window.incognito)
    let scope = ThemeScopeProjection.project(state, windowId: id)
    updateBackdrop(scope)
    let fullscreen = page.flatMap { PageIssuer.shared?.runtimeState(tabId: $0.id)?.fullscreen } == true
    pageHost.project(tabId: page?.id, dark: look.dark, fullscreen: fullscreen)
    if let page {
      let color = state.profiles[page.tab.profileId]?.color ?? "plum"
      let props = ["pageColor": color, "shownUrl": toEngineUrl(page.tab.url),
        "contentsBackgroundColor": pageHost.opaqueFill(dark: look.dark, tint: scope.windowTint)]
      if propsTabId != page.id || pageProps != props {
        propsTabId = page.id
        pageProps = props
        TabPoolHost.shared.setPageProps(page.id, props)
      }
    } else {
      propsTabId = nil
      pageProps = [:]
    }
    let ui = state.windowUi[id]
    let panelOpen = ui?.panelOpen == true
    let profile = SmallBarProfile.resolve(in: state, profileId: window.profileId) { NativeLayoutAppearance.profileSwatch($0) }
    var barTheme = NativeMediaStack.theme(look)
    barTheme.colors["iconDisabled"] = (scope.adjustInk ? scope.sidebarInk?["iconDisabled"] : nil)
      ?? (look.dark ? "#F7F5FF4D" : "#0000004D")
    let pageId = page?.tab.pageIn ?? page?.id ?? ""
    let history = store.menuHistoryFacts(pageId)
    let live = state.live[pageId]
    let back = !history.newTabShown && (live?.canGoBack == true || history.backToNewTab || NativeEngineCommands.hasBack(pageId))
    let bar = SmallBarState(page: page, facts: facts, profileId: window.profileId, profile: profile,
      hidden: panelOpen, theme: barTheme, product: Bundle.main.productName, back: back,
      forward: history.newTabShown || live?.canGoForward == true, pinned: attachedWindow?.level == .floating)
    if projectedBar != bar {
      projectedBar = bar
      shell.bar.update(bar)
      shell.bar.isHidden = false
    }
    placement = nil
    if let page, panelOpen,
      let geometry = SmallBarMetrics.panelPlacement(width: shell.bounds.width, buttons: shell.bar.buttonCount) {
      let style = OmniboxPanelStyle(fill: CSSColor(look.tokens["panel"] ?? "") ?? CSSColor("#FFFFFF")!,
        border: CSSColor(look.tokens["panelBorder"] ?? "") ?? CSSColor("#0000001A")!, shadowOpacity: look.panel.shadowOpacity, radius: 12)
      placement = NativeOmniboxPanel(open: true, ready: false, tabId: page.id, text: ui?.json["panel"]?["initialText"]?.string ?? "",
        placement: geometry, style: style, variant: .sidebar)
    }
    shell.setCommandPanelModal(shown: placement != nil)
    panel.projectSmallPanel(placement, theme: .searchSurface(dark: look.dark))
    paneOverlays?.relayout()
  }

  private func updateBackdrop(_ next: ThemeScopeProjection) {
    guard appearance != next, let data = try? JSONEncoder().encode(next.backdrop),
      var props = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
    appearance = next
    props["vibrancy"] = true
    props["colors"] = next.windowTint
    props["grainOpacity"] = next.dark ? 0.006 : 0.05
    backdropJSON = (try? JSONSerialization.data(withJSONObject: props, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) }
    shell.mount(.backdrop, EarlyBackdrop.make(props as NSDictionary))
  }

  private func blankBarHit() -> Any {
    guard let superview = shell.superview else { return NSNull() }
    let point = superview.convert(NSPoint(x: 60, y: SmallBarMetrics.height / 2), from: shell)
    return shell.hitTest(point).map { NSStringFromClass(type(of: $0)) } ?? NSNull()
  }

  func describe() -> [String: Any] {
    func rect(_ r: CGRect) -> [Double] { [r.minX, r.minY, r.width, r.height] }
    return [
      "bounds": rect(shell.bounds),
      "bar": rect(shell.barFrame),
      "card": rect(shell.cardFrame),
      "barShown": !shell.bar.isHidden,
      "blankBarHit": blankBarHit(),
      "slots": LittleSolaraShellView.Slot.allCases.compactMap { slot in shell.view(in: slot).map { [slot.rawValue, NSStringFromClass(type(of: $0))] } },
      "order": shell.subviews.map { NSStringFromClass(type(of: $0)) },
      "backdrop": backdropJSON ?? NSNull(),
      "panel": placement.map {
        ["from": $0.placement.from.map(rect) as Any? ?? NSNull(), "frame": [$0.placement.left, $0.placement.top, $0.placement.width],
          "radius": $0.style.radius, "variant": $0.variant.rawValue] as [String: Any]
      } as Any? ?? NSNull(),
    ]
  }
}

@MainActor
final class SmallWindowPageHost: NSView {
  private let card = SmallWindowCardView(frame: .zero)
  private let innerPage = NativePageView(frame: .zero)
  let viewport = LittleSolaraOverlayView()
  let overlay = LittleSolaraOverlayView()
  private var shareBand: ShareBandClip?
  private var bandHeight: CGFloat = 0
  private var fullscreen = false
  #if DEBUG
    private var tracking: UUID?
  #endif

  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    addSubview(card)
    addSubview(viewport)
    viewport.addSubview(innerPage)
    viewport.addSubview(overlay)
    innerPage.autoresizingMask = [.width, .height]
    overlay.autoresizingMask = [.width, .height]
    setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { fatalError() }

  func track(_ windowId: String) {
    #if DEBUG
      untrack()
      tracking = HostedSmallWindowCard.track(card, windowId: windowId, pageHost: self)
    #endif
  }

  func untrack() {
    #if DEBUG
      if let tracking { HostedSmallWindowCard.untrack(tracking) }
      tracking = nil
    #endif
  }

  func project(tabId: String?, dark: Bool, fullscreen: Bool) {
    self.fullscreen = fullscreen
    innerPage.setInlineTab(tabId)
    let next = tabId.map { SmallWindowCardState(tabId: $0, fill: fullscreen ? nil : fill(dark), radius: fullscreen ? 0 : 10) }
    guard card.state != next else { return }
    card.update(next)
    card.hostContent(in: self)
    resizeContent()
  }

  private func fill(_ dark: Bool) -> String {
    dark ? "rgba(18,18,18,0.5)" : "rgba(255,255,255,0.7)"
  }

  func opaqueFill(dark: Bool, tint: [String]) -> String {
    guard let card = CSSColor(fill(dark)), let a = tint.first.flatMap(CSSColor.init),
      let b = tint.last.flatMap(CSSColor.init) else { return dark ? "#121212" : "#FFFFFF" }
    let alpha = (card.alpha * 255).rounded() / 255
    return "#" + zip([card.red, card.green, card.blue], zip([a.red, a.green, a.blue], [b.red, b.green, b.blue]))
      .map { color, under in String(format: "%02X", Int((255 * (alpha * color + (1 - alpha) * (under.0 + under.1) / 2)).rounded())) }
      .joined()
  }

  func setShareBand(_ clip: ShareBandClip?, height: CGFloat) {
    if shareBand !== clip {
      shareBand?.removeFromSuperview()
      shareBand = clip
      if let clip { addSubview(clip) }
    }
    bandHeight = height
    resizeContent()
  }

  override func setFrameSize(_ size: NSSize) {
    super.setFrameSize(size)
    resizeContent()
  }

  override func layout() {
    super.layout()
    resizeContent()
  }

  private func resizeContent() {
    if card.frame != bounds { card.frame = bounds }
    let height = fullscreen ? 0 : min(bounds.height, bandHeight)
    let pageFrame = NSRect(x: 0, y: height, width: bounds.width, height: bounds.height - height)
    let bandFrame = NSRect(x: 0, y: 0, width: bounds.width, height: height)
    if viewport.frame != pageFrame { viewport.frame = pageFrame }
    if let shareBand {
      if shareBand.frame != bandFrame { shareBand.frame = bandFrame }
      shareBand.isHidden = height == 0
    }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let hit = super.hitTest(point), hit !== self else { return nil }
    return hit
  }
}
