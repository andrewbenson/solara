import AppKit
import SolaraShaders
import SolaraShell
import Foundation
import SolaraModel
import SolaraOmnibox
import SolaraStore
import Synchronization
import SolaraUI

@MainActor
enum NativeWindowShell {
  private static var installed = false
  private static let lifetimes: ShellLifetimes<ShellHost> = {
    let lifetimes = ShellLifetimes<ShellHost> { host in
      host.stop()
      if NativeWindowShell.lifetimes.host(host.shell.windowId) == nil { NativeShareBand.windowEnded(host.shell.windowId) }
    }
    lifetimes.onIds = { ids in
      activeIds.withLock { $0 = ids }
      nativeLayoutGenerations.withLock { generations in
        generations = generations.filter { ids.contains($0.key) }
      }
    }
    return lifetimes
  }()
  private static let legacyObservation = OwnedStoreStartup()
  private static var nextGeneration: UInt64 = 0
  private static var latestRevision = -1
  nonisolated private static let activeIds = Mutex<Set<String>>([])
  nonisolated fileprivate static let layoutPreferences = Mutex<[String: (generation: UInt64, json: String)]>([:])
  nonisolated private static let nativeLayoutGenerations = Mutex<[String: UInt64]>([:])

  nonisolated static var enabled: Bool {
    LaunchSwitches.shared.isOn(.nativeShell)
  }

  nonisolated static var mainOnTop: Bool {
    TabPoolHost.available && LaunchSwitches.shared.isOn(.shellMainTop)
  }

  nonisolated static var nativeLayout: Bool {
    LaunchSwitches.shared.isOn(.nativeWindowLayout) && mainOnTop
  }

  nonisolated static var legacyLayoutReason: String? {
    if !enabled { return "native shell disabled" }
    if !NativeStoreHandle.opened { return "native workspace not opened" }
    if !mainOnTop { return "native page pool unavailable" }
    return nil
  }

  nonisolated static func nativeLayoutActive(_ windowId: String) -> Bool {
    nativeLayoutGenerations.withLock { $0[windowId] != nil }
  }

  nonisolated static func nativeLayoutGeneration(_ windowId: String) -> UInt64 {
    nativeLayoutGenerations.withLock { $0[windowId] ?? 0 }
  }

  static func install() {
    guard !installed, let make = WindowHost.makeContentView else { return }
    installed = true
    guard enabled, let makeWithFallback = WindowHost.makeContentView else { return }
    NativeLaunchWork.install()
    let prepare = WindowHost.prepareContent
    WindowHost.prepareContent = { windowId, root, committed in
      guard let host = lifetimes.host(windowId), host.shell === root else {
        return prepare?(windowId, root, committed) ?? false
      }
      host.prepareLaunch(committed)
      return true
    }
    NativeSplitChrome.start()
    if !nativeLayout {
      legacyObservation.install { store, isCurrent in
        #if SOLARA_PROBES
        NativeWorkCounters.shellStoreSubscriptions = 1
        #endif
        let commits = ShellStoreCommits(isCurrent: isCurrent)
        let id = store.subscribe { commit in
          commits.receive(commit.state, revision: commit.rev)
        }
        return {
          store.unsubscribe(id)
          latestRevision = -1
          #if SOLARA_PROBES
          NativeWorkCounters.shellStoreSubscriptions = 0
          #endif
        }
      }
    }
    WindowHost.makeContentView = { windowId in
      guard isBrowserWindow(windowId) else { return makeWithFallback(windowId) }
      activeIds.withLock { _ = $0.insert(windowId) }
      nextGeneration += 1
      let ownsNativeLayout = nativeLayout
      if !ownsNativeLayout { NSLog("[window layout] %@ uses the complete legacy path: %@", windowId, legacyLayoutReason ?? "unavailable") }
      if ownsNativeLayout { nativeLayoutGenerations.withLock { $0[windowId] = nextGeneration } }
      #if DEBUG || SOLARA_PERF_TRACE
      let rootTrace = LayoutTrace.begin("windowRoot", windowId)
      #endif
      let root: NSView? = nil
      #if DEBUG || SOLARA_PERF_TRACE
      LayoutTrace.end(rootTrace)
      let shellTrace = LayoutTrace.begin("windowShell", windowId)
      #endif
      let host = ShellHost(windowId: windowId, generation: nextGeneration, nativeLayout: ownsNativeLayout, root: root)
      #if DEBUG || SOLARA_PERF_TRACE
      LayoutTrace.end(shellTrace)
      #endif
      lifetimes.adopt(windowId, host)
      if !host.ownsNativeLayout, let store = NativeStoreHandle.store {
        store.sequence { windowsChanged(store.state, revision: store.rev) }
      }
      host.onClose = { [weak host] in lifetimes.end(windowId, ifHost: host) }
      return host.shell
    }
  }

  static func publishPreferences(_ projection: WindowGuestProjection, windowId: String, generation: UInt64, revision: Int) {
    let preferences = projection.preferences
    let panel = projection.commandPanel
    let commandPanel: [String: Any] = ["url": panel.url, "open": panel.open, "initialText": panel.initialText,
      "newTabKind": panel.newTabKind as Any? ?? NSNull(), "centred": panel.centred, "developer": panel.developer]
    let values: [String: Any] = ["generation": generation, "revision": revision, "topTabs": preferences.topTabs,
      "sidebarOpen": preferences.sidebarOpen, "sidebarWidth": preferences.sidebarWidth,
      "savedSidebarWidth": preferences.savedSidebarWidth, "sidebarPosition": preferences.sidebarPosition,
      "addressBar": preferences.addressBarInSidebar, "activeTabId": projection.activeTabId as Any? ?? NSNull(),
      "newTabOpensCommandBar": preferences.newTabOpensCommandBar, "commandPanel": commandPanel,
      "profileId": projection.profileId, "profileChrome": JSONValue.object(projection.profileChrome.json).foundation,
      "engineProfile": projection.engineProfile,
      "neighbouringEngineProfiles": projection.neighbouringEngineProfiles, "hasDownloads": projection.hasDownloads,
      "downloadsOpen": projection.downloadsOpen,
      "paneTabIds": projection.paneTabIds, "split": projection.split.map { JSONValue.object($0.json).foundation } ?? NSNull(),
      "peekTabId": projection.peekTabId as Any? ?? NSNull(),
      "pageMounts": projection.pageMounts.map { JSONValue.object($0.json).foundation } ?? NSNull()]
    guard let json = NativeTopStrip.json(values) else { return }
    layoutPreferences.withLock { $0[windowId] = (generation, json) }
    if projection.pageMounts?.needsPreparation == true, let store = NativeStoreHandle.store {
      DispatchQueue.main.async {
        guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === store,
          layoutPreferences.withLock({ $0[windowId]?.generation == generation }) else { return }
        store.sequence {
          let state = store.state
          guard Splits.visiblePaneIds(state, windowId: windowId).contains(where: { state.tabs[$0].map(needsPage) == true }) else { return }
          _ = try? store.dispatch(Command("prepareVisiblePanePages", [JSONValue([windowId])]), origin: .native)
        }
      }
    }
  }

  static func endPreferences(_ windowId: String, generation: UInt64) {
    layoutPreferences.withLock {
      if $0[windowId]?.generation == generation { $0[windowId] = nil }
    }
  }

  static func windowsChanged(_ state: BrowserState, revision: Int) {
    guard revision >= latestRevision else { return }
    latestRevision = revision
    for id in lifetimes.ids { lifetimes.host(id)?.applyLayoutState(state, revision: revision) }
    lifetimes.prune(keeping: Set(state.windows.keys))
  }

  static func isBrowserWindow(_ windowId: String) -> Bool {
    windowKind(windowId) == "browser"
  }

  private static func windowKind(_ windowId: String) -> String? {
    WindowHost.openingKinds[windowId] ?? NativeStoreHandle.store?.state.windows[windowId].map { $0.kind ?? "browser" }
  }

  static func host(_ windowId: String) -> ShellHost? { lifetimes.host(windowId) }
  static var windowIds: Set<String> { lifetimes.ids }

  nonisolated static func active(_ windowId: String) -> Bool { activeIds.withLock { $0.contains(windowId) } }

  nonisolated static var activeWindowIds: Set<String> { activeIds.withLock { $0 } }

  static func preparePagePlacement(_ state: BrowserState, revision: Int) -> Set<String> {
    let hosts = lifetimes.ids.compactMap { id -> ShellHost? in
      guard let host = lifetimes.host(id), host.admitsPagePlacement(state, revision: revision) else { return nil }
      if !host.pagePlacementReady(revision: revision) { host.queuePagePlacement(state, revision: revision) }
      return host
    }
    guard !hosts.isEmpty else { return [] }
    FrameUpdates.flush()
    return Set(hosts.compactMap { host in
      guard lifetimes.host(host.shell.windowId) === host,
        host.finishPagePlacement(state, revision: revision) else { return nil }
      return host.shell.windowId
    })
  }

  static func pagePlacementReady(_ windowId: String, revision: Int) -> Bool {
    host(windowId)?.pagePlacementReady(revision: revision) == true
  }

  static func overlay(_ windowId: String) -> NSView? { host(windowId)?.shell.overlay }

  static func hiddenPages(_ windowId: String) -> NSView? { host(windowId)?.shell.hiddenPages }

  static func setBackdrop(_ windowId: String, _ json: String) {
    host(windowId)?.setBackdrop(json)
  }

  static func describe(_ windowId: String) -> [String: Any]? {
    host(windowId)?.describe()
  }
}

@MainActor
final class ShellHost {
  let shell: WindowShellView
  private weak var root: NSView?
  private var backdropJSON: String?
  private var observers: [NSObjectProtocol] = []
  private var contentSizer: NSObjectProtocol?
  private var closing: NSObjectProtocol?
  private var profilePager: ProfilePagerHost?
  private var sidePanel: SidePanelHost?
  let ownsNativeLayout: Bool
  private var layoutController: WindowLayoutController?
  private var layoutChrome: NativeLayoutChrome?
  private var paneLayout: NativePaneLayoutHost?
  private var toolbarPresentation: ToolbarAutoHideController { AutoHideHost.controller(shell.windowId) }
  private var fullscreenObservers: [NSObjectProtocol] = []
  private var spacesFullscreen = false
  private var spacesTurn = 0
  private var spacesTransitioning = false
  private var commandHold: String?
  private var commandHoldGeneration: UInt64 = 0
  private let legacyLayoutAnchors: WindowAnchors
  private var layoutAnchors: WindowAnchors { layoutController?.anchors ?? legacyLayoutAnchors }
  var commandPanelAnchors: WindowAnchorBatch? { layoutAnchors.current }
  private let windowGeneration: UInt64
  private var layoutState: BrowserState?
  private var guestProjection: WindowGuestProjection?
  private let usesNativeGuests: Bool
  private var guestTheme: ThemeScopeProjection?
  private var guestPageProps: [String: [String: String]] = [:]

  private func publishPreferences(_ state: BrowserState) {
    guard let next = WindowGuestProjection(state: state, windowId: shell.windowId,
      nativeRail: ownsNativeLayout || usesNativeGuests || profilePager != nil, legacyGuest: !ownsNativeLayout && !usesNativeGuests, includePageMounts: true),
      guestProjection != next else { return }
    guestProjection = next
    NativeWindowShell.publishPreferences(next, windowId: shell.windowId, generation: windowGeneration, revision: layoutRevision)
  }

  func projectSplitToolbars(_ input: WindowLayoutInput? = nil) {
    guard !layoutStopped, let guestProjection else { return }
    NativeSplitChrome.projectToolbars(windowId: shell.windowId, projection: guestProjection,
      windowToolbar: ownsNativeLayout || usesNativeGuests,
      toolbarHidden: !ownsNativeLayout && shell.input.addressBarInSidebar,
      nativeInput: usesNativeGuests ? input ?? lastLayoutInput : nil)
  }

  private var layoutRevision = -1
  private var layoutGeneration: UInt64 = 0
  private var lastLayoutInput: WindowLayoutInput?
  private var lastChildAnchors: [String: CGRect] = [:]
  private var layoutStopped = false
  private var layoutProjectionPending = false
  private var layoutCollectingAnchors = false
  private var layoutReader: String?
  private var lastSentLayoutAnchors: WindowAnchorBatch?
  private var layoutToolbarReady = false
  private var launchReadiness: NativeLaunchReadiness?
  #if DEBUG
  var devSidePanelResizeLinkActive: Bool { sidePanel?.devResizeLinkActive ?? false }
  #endif
  #if SOLARA_PROBES
  private var probeStopped = false
  #endif
  var onClose: (() -> Void)?

  init(windowId: String, generation: UInt64, nativeLayout: Bool, root: NSView?) {
    ownsNativeLayout = nativeLayout
    usesNativeGuests = root == nil && TabPoolHost.available
    windowGeneration = generation
    legacyLayoutAnchors = WindowAnchors(windowId: windowId, windowGeneration: generation)
    shell = WindowShellView(windowId: windowId, reactOnTop: NativeWindowShell.mainOnTop)
    self.root = root
    launchReadiness = NativeLaunchReadiness(windowId: windowId, generation: generation, shell: shell, root: root)
    launchReadiness?.coherent = { [weak self] in
      guard let self, let last = self.lastLayoutInput, let input = self.makeLayoutInput() else { return false }
      return last.hasSameLayout(as: input) && NativeStoreHandle.store?.rev == self.layoutRevision
        && !self.shell.frames.card.isEmpty && !self.shell.frames.page.isEmpty
    }
    launchReadiness?.revision = { [weak self] in self?.layoutRevision ?? -1 }
    launchReadiness?.guestsReady = { [weak self] in
      return self?.lastLayoutInput != nil
    }
    #if SOLARA_PROBES
    NativeWorkCounters.host(self, windowId: windowId, kind: "ShellHost") { (host: ShellHost) -> (Bool, Int) in
      let contentSubscriptions = host.contentSizer == nil ? 0 : 1
      let closeSubscriptions = host.closing == nil ? 0 : 1
      let subscriptions = host.observers.count + contentSubscriptions + closeSubscriptions
      return (!host.probeStopped, subscriptions)
    }
    #endif
    shell.onWindow = { [weak self] window in
      self?.watchClose(of: window)
      self?.profilePager?.windowChanged()
      if let self, window == nil {
        NativeExtensionSidePanel.close(windowId)
        self.sidePanel?.stop()
      }
      self?.scheduleLayoutProjection()
      if let self, window != nil {
        NativeTabPickers.prepare(windowId, in: self.shell.overlay)
        NativeSidebarHoverCard.prepare(windowId)
      }
    }
    shell.onCaptionLayout = { [weak self] in
      guard let self, !self.layoutStopped, let window = self.shell.window else { return }
      WindowCaptionLayout.refresh(in: window)
    }
    shell.onMarginMouseDown = { event in SidebarShellColumn.blankMouseDown(event) }
    profilePager = NativeProfilePager.start(shell)
    shell.queueResize = { [weak self] in
      guard let self, self.ownsNativeLayout, self.lastLayoutInput != nil, !self.layoutStopped,
        !self.layoutCollectingAnchors, !self.spacesTransitioning, self.shell.window != nil else { return false }
      self.scheduleLayoutProjection()
      return true
    }
    shell.onFrames = { [weak self] _ in
      guard let self else { return }
      NativeExtensionSidePanel.fullscreenChanged(windowId, fullscreen: self.shell.input.fullscreen)
      self.profilePager?.place()
      self.sidePanel?.place()
      self.layoutGeometryChanged()
    }
    if ownsNativeLayout || usesNativeGuests {
      layoutChrome = NativeLayoutChrome(windowId: windowId, shell: shell, generation: generation)
      NativeSidebarShell.column(windowId)?.host.view.onLayoutAnchorsChange = { [weak self] in self?.layoutGeometryChanged() }
      paneLayout = NativeSplitChrome.adopt(shell: shell, generation: generation)
    }
    if ownsNativeLayout, let store = NativeStoreHandle.store {
      let controller = WindowLayoutController(shell: shell, generation: generation, store: store)
      layoutController = controller
      controller.onState = { [weak self] state, revision in
        guard let self, !self.layoutStopped else { return }
        self.applyLayoutState(state, revision: revision)
        if !self.usesNativeGuests { self.layoutChrome?.apply(state: state, revision: revision) }
      }
      controller.onRemoved = { [weak self] in self?.onClose?() }
      controller.start()
    }
  }

  private func watchClose(of window: NSWindow?) {
    if let closing { NotificationCenter.default.removeObserver(closing) }
    closing = nil
    for observer in fullscreenObservers { NotificationCenter.default.removeObserver(observer) }
    fullscreenObservers = []
    spacesTurn += 1
    spacesTransitioning = false
    spacesFullscreen = false
    guard let window else { return }
    spacesFullscreen = window.styleMask.contains(.fullScreen) && !rendererOwnsFullscreen(window)
    for name in [NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification, NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification] {
      fullscreenObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] notification in
        let entered = notification.name == NSWindow.didEnterFullScreenNotification
        let transitioning = notification.name == NSWindow.willEnterFullScreenNotification || notification.name == NSWindow.willExitFullScreenNotification
        MainActor.assumeIsolated {
          guard let self, let window, !self.layoutStopped else { return }
          self.spacesTurn += 1
          self.spacesTransitioning = transitioning
          if transitioning {
            let turn = self.spacesTurn
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak window] in
              guard let self, let window, self.spacesTurn == turn, self.shell.window === window, !self.layoutStopped else { return }
              self.spacesTransitioning = false
              self.spacesFullscreen = window.styleMask.contains(.fullScreen) && !self.rendererOwnsFullscreen(window)
              self.scheduleLayoutProjection()
            }
          } else {
            self.spacesFullscreen = entered && !self.rendererOwnsFullscreen(window)
          }
          self.scheduleLayoutProjection()
        }
      })
    }
    fullscreenObservers.append(NotificationCenter.default.addObserver(forName: Notification.Name("SolaraCommandWillDispatch"), object: window, queue: .main) { [weak self] notification in
      let command = notification.userInfo?["command"] as? String
      MainActor.assumeIsolated {
        guard let self, let command,
          command == "focusCommandBar" || command == "findInPage",
          let state = NativeStoreHandle.store?.state, let id = state.peeks[self.shell.windowId]?.tabId ?? state.activeTabId(self.shell.windowId) else { return }
        self.commandHold = id
        self.commandHoldGeneration += 1
        let generation = self.commandHoldGeneration
        if let store = NativeStoreHandle.store { self.applyLayoutState(store.state, revision: store.rev) }
        self.refreshLayoutProjection()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
          guard let self, self.commandHoldGeneration == generation, !self.layoutStopped else { return }
          self.commandHold = nil
          self.scheduleLayoutProjection()
        }
      }
    })
    closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.onClose?() }
    }
  }

  func stop() {
    guard !layoutStopped else { return }
    layoutStopped = true
    layoutProjectionPending = false
    let windowId = shell.windowId
    let generation = windowGeneration
    NativeWindowShell.endPreferences(windowId, generation: generation)
    NativeSplitChrome.endToolbars(windowId)
    if usesNativeGuests { PanePrompts.endNativeWindow(windowId) }
    MeetingAlertHost.windowEnded(windowId, in: shell.overlay)
    NativeTabPickers.windowEnded(shell.windowId, in: shell.overlay)
    NativeSidebarHoverCard.windowEnded(shell.windowId)
    NativeSidebarIconPicker.close(shell.windowId)
    SidebarAddressBars.shared.removeNavigationView(shell.windowId)
    AutoHideHost.windowEnded(shell.windowId)
    for observer in fullscreenObservers { NotificationCenter.default.removeObserver(observer) }
    fullscreenObservers = []
    launchReadiness?.stop()
    launchReadiness = nil
    layoutController?.stop()
    layoutChrome?.stop()
    layoutChrome = nil
    paneLayout?.stop()
    paneLayout = nil
    layoutAnchors.stop()
    shell.onFrames = nil
    shell.onCaptionLayout = nil
    #if SOLARA_PROBES
    probeStopped = true
    #endif
    NativeExtensionSidePanel.close(shell.windowId)
    sidePanel?.stop()
    sidePanel = nil
    NativePeek.windowEnded(shell.windowId, shell: shell)
    profilePager?.stop()
    profilePager = nil
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
    if let closing { NotificationCenter.default.removeObserver(closing) }
    closing = nil
    onClose = nil
    shell.onWindow = nil
    if let contentSizer { NotificationCenter.default.removeObserver(contentSizer) }
    contentSizer = nil
  }

  func prepareLaunch(_ committed: @escaping () -> Void) {
    #if DEBUG || SOLARA_PERF_TRACE
    let windowId = shell.windowId
    LayoutTrace.event("windowAwaitReady", windowId)
    launchReadiness?.attach {
      LayoutTrace.event("windowReady", windowId)
      committed()
    }
    #else
    launchReadiness?.attach(committed)
    #endif
  }

  func setSidePanel(_ state: SidePanelState?) {
    if sidePanel == nil {
      guard state != nil else { return }
      sidePanel = SidePanelHost(windowId: shell.windowId, shell: shell)
    }
    sidePanel?.apply(state)
  }

  func setBackdrop(_ json: String) {
    guard json != backdropJSON else { return }
    backdropJSON = json
    defer { NativePeek.backdropChanged(shell.windowId) }
    guard let view = makeBackdrop() else { return shell.mount(.backdrop, nil) }
    shell.mount(.backdrop, view)
  }

  func makeBackdrop() -> NSView? {
    guard let data = backdropJSON?.data(using: .utf8), let props = (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary else { return nil }
    return EarlyBackdrop.make(props)
  }

  func describe() -> [String: Any] {
    func rect(_ r: CGRect?) -> Any { r.map { [$0.minX, $0.minY, $0.width, $0.height] } ?? NSNull() }
    let f = shell.frames
    let paneRoots = NSNull()
    return [
      "bounds": rect(shell.bounds),
      "trafficLights": [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { kind -> [String: Any]? in
        guard let button = shell.window?.standardWindowButton(kind) else { return nil }
        return ["rect": rect(button.convert(button.bounds, to: shell)), "hidden": button.isHiddenOrHasHiddenAncestor]
      },
      "nativeLayout": ownsNativeLayout,
      "legacyLayoutReason": ownsNativeLayout ? NSNull() : NativeWindowShell.legacyLayoutReason as Any,
      "nativeLayoutChrome": layoutChrome?.describe() ?? NSNull(),
      "layoutControllerSubscriptions": layoutController?.subscriptionCount ?? 0,
      "layout": describeLayout() ?? NSNull(),
      "card": rect(f.card),
      "sidebar": rect(f.sidebar),
      "sidebarShift": f.sidebarShift,
      "topStrip": rect(f.topStrip),
      "slots": WindowShellView.Slot.allCases.compactMap { slot in shell.view(in: slot).map { [slot.rawValue, NSStringFromClass(type(of: $0))] } },
      "order": shell.subviews.map { NSStringFromClass(type(of: $0)) },
      "backdrop": backdropJSON ?? NSNull(),
      "fill": shell.backgroundColor.map { String(describing: $0) } ?? NSNull(),
      "windowFill": shell.window?.backgroundColor.map { String(describing: $0) } ?? NSNull(),
      "appearance": shell.window?.effectiveAppearance.name.rawValue ?? NSNull(),
      "split": NativeSplitChrome.sample(shell.windowId) ?? NSNull(),
      "shareBand": NativeShareBand.describe(shell.windowId) ?? NSNull(),
      "shareBandWindows": NativeShareBand.windowIds,
      "paneRoots": paneRoots,
      "reactOnTop": shell.reactOnTop,
      "peek": NativePeek.sample(shell.windowId) ?? NSNull(),
      "sidebarDock": NativeSidebarDock.describe(shell.windowId) ?? NSNull(),
    ]
  }
}

extension ShellHost {
  var canPlaceTabSelectionEarly: Bool {
    ownsNativeLayout && !layoutStopped && !spacesTransitioning && !spacesFullscreen
      && lastLayoutInput != nil && lastLayoutInput?.fullscreenTabId == nil
      && NativeLaunchWork.scheduler.chromeCommittedAt != nil
  }

  private func rendererOwnsFullscreen(_ window: NSWindow) -> Bool {
    let selector = NSSelectorFromString("windowFullScreenIsForPage:")
    guard let host = NSClassFromString("ACChromeWindowHost") as? NSObject.Type,
      (host as AnyObject).responds(to: selector), let call = (host as AnyObject).method(for: selector) else { return false }
    typealias Call = @convention(c) (AnyObject, Selector, NSWindow) -> ObjCBool
    return unsafeBitCast(call, to: Call.self)(host, selector, window).boolValue
  }

  func admitsPagePlacement(_ state: BrowserState, revision: Int) -> Bool {
    ownsNativeLayout && !layoutStopped && revision >= layoutRevision && state.windows[shell.windowId] != nil
      && NativeWindowShell.nativeLayoutGeneration(shell.windowId) == windowGeneration
  }

  func queuePagePlacement(_ state: BrowserState, revision: Int) {
    guard admitsPagePlacement(state, revision: revision) else { return }
    layoutController?.receive(state, revision: revision, generation: windowGeneration)
    applyLayoutState(state, revision: revision)
    if !layoutProjectionPending { scheduleLayoutProjection() }
  }

  func finishPagePlacement(_ state: BrowserState, revision: Int) -> Bool {
    guard admitsPagePlacement(state, revision: revision) else { return false }
    if pagePlacementReady(revision: revision) { return true }
    applyLayoutState(state, revision: revision)
    refreshLayoutProjection()
    return pagePlacementReady(revision: revision)
  }

  func pagePlacementReady(revision: Int) -> Bool {
    guard ownsNativeLayout, !layoutStopped, !layoutProjectionPending, !shell.needsLayout,
      layoutRevision == revision, let input = lastLayoutInput, let window = shell.window,
      input.storeRevision == revision, input.windowGeneration == windowGeneration,
      NativeWindowShell.nativeLayoutGeneration(shell.windowId) == windowGeneration,
      input.bounds == shell.bounds, input.backingScale == window.backingScaleFactor,
      input.presentation == shell.input else { return false }
    return paneLayout?.placementIsCurrent(revision: revision) == true
      && NativePeek.pagePlacementReady(shell.windowId, tabId: input.peekTabId, shell: shell)
  }

  func applyLayoutState(_ state: BrowserState, revision: Int) {
    guard !layoutStopped, revision >= layoutRevision, state.windows[shell.windowId] != nil else { return }
    if (ownsNativeLayout || usesNativeGuests), revision == layoutRevision { return }
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("layoutState", "\(shell.windowId) \(revision)")
    defer { LayoutTrace.end(trace) }
    #endif
    if let previous = layoutState?.windows[shell.windowId]?.profileId, previous != state.windows[shell.windowId]?.profileId {
      NativeSidebarHoverCard.dismiss(shell.windowId)
    }
    layoutState = state
    layoutRevision = revision
    shell.setCommandPanelModal(shown: state.windowUi[shell.windowId]?.panelOpen == true)
    NativeSidebarDock.dock(shell.windowId)?.peek.recheck()
    publishPreferences(state)
    if usesNativeGuests {
      updateNativeGuests(state)
      layoutChrome?.apply(state: state, revision: revision)
    }
    scheduleLayoutProjection()
  }

  private func updateNativeGuests(_ state: BrowserState) {
    let id = shell.windowId
    let next = ThemeScopeProjection.project(state, windowId: id)
    if next != guestTheme, let data = try? JSONEncoder().encode(next.backdrop),
      var backdrop = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
      guestTheme = next
      backdrop["vibrancy"] = true
      backdrop["colors"] = next.windowTint
      backdrop["angle"] = 180
      backdrop["grainScale"] = 1
      backdrop["grainOpacity"] = next.dark ? 0.006 : 0.05
      if let json = NativeTopStrip.json(backdrop) { setBackdrop(json) }
      let look = state.windows[id].map {
        NativeLayoutAppearance(state: state, profileId: $0.profileId, incognito: $0.incognito)
      }
      var tokens = look?.tokens ?? [:]
      tokens["goButton"] = next.dark ? "#DCCBD8" : "#0F182C"
      tokens["goButtonText"] = next.dark ? "#1A1418" : "#FFFFFF"
      NativeSplitChrome.setNativeTheme(id, dark: next.dark, tokens: tokens)
      PanePrompts.setNativeTheme(id, dark: next.dark, tokens: tokens)
    }
    guard let mounts = guestProjection?.pageMounts else { return }
    let card = next.dark ? 18.0 / 255 : 1.0
    let opacity = next.dark ? 0.5 : 0.7
    guard let top = next.windowTint.first.map(ThemeMath.hexColor),
      let bottom = next.windowTint.last.map(ThemeMath.hexColor) else { return }
    let backdrop = ThemeMath.colorHex(.init(
      r: opacity * card + (1 - opacity) * (top.r + bottom.r) / 2,
      g: opacity * card + (1 - opacity) * (top.g + bottom.g) / 2,
      b: opacity * card + (1 - opacity) * (top.b + bottom.b) / 2))
    let ids = guestProjection?.paneTabIds ?? []
    var props: [String: [String: String]] = [:]
    for tabId in ids + (guestProjection?.peekTabId.map { [$0] } ?? []) {
      guard let tab = state.tabs[tabId] else { continue }
      let color = mounts.entries[tabId]?.pageColor ?? mounts.peekPageColor ?? "plum"
      let page = ["pageColor": color, "contentsBackgroundColor": backdrop, "shownUrl": toEngineUrl(tab.url)]
      props[tabId] = page
      if guestPageProps[tabId] != page { TabPoolHost.shared.setPageProps(tabId, page) }
    }
    guestPageProps = props
  }

  func layoutGeometryChanged(_ origin: StaticString = #function, line: Int = #line) {
    guard !layoutCollectingAnchors else { return }
    scheduleLayoutProjection(origin, line: line)
  }

  func scheduleLayoutProjection(_ origin: StaticString = #function, line: Int = #line) {
    guard !layoutStopped else { return }
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.event("layoutScheduled", "\(shell.windowId) \(layoutRevision) \(origin):\(line)")
    if LayoutTrace.enabled, ProcessInfo.processInfo.environment["SOLARA_LAYOUT_STACKS"] == "1" {
      LayoutTrace.event("layoutRequester", "\(shell.windowId) \(layoutRevision) \(Thread.callStackSymbols.joined(separator: " | "))")
    }
    #endif
    layoutProjectionPending = true
    FrameUpdates.schedule(self) { [weak self, weak shell] in
      guard let self else {
        if let shell, shell.resizePending { shell.layout() }
        return
      }
      if self.layoutProjectionPending { self.refreshLayoutProjection() }
    }
  }

  func makeLayoutInput() -> WindowLayoutInput? {
    guard !layoutStopped, var state = layoutState, let window = shell.window, !shell.bounds.isEmpty else { return nil }
    let captionFullscreen = WindowCaptionLayout.fullscreen(in: window, entered: spacesFullscreen)
    if !NativeBookmarksBar.enabled { state.settings["bookmarksBar"] = "never" }
    let update = NativeSidebarShell.column(shell.windowId)?.chrome.state?.update
    let updateHeight: CGFloat = update == nil ? 0 : shell.railFraction > 0 ? SidebarUpdatePillMetrics.railBand : SidebarUpdatePillMetrics.band
    guard let base = WindowLayoutInput(state: state, windowId: shell.windowId, windowGeneration: windowGeneration,
      storeRevision: layoutRevision, bounds: shell.bounds, backingScale: window.backingScaleFactor, presentation: shell.input,
      sidebarUpdateHeight: updateHeight, sidebarPositionAllowed: ownsNativeLayout,
      addressBarInSidebar: ownsNativeLayout || usesNativeGuests ? nil : shell.input.addressBarInSidebar, windowFullscreen: captionFullscreen) else { return nil }
    var ids = base.split?.tabIds ?? base.selectedTabId.map { [$0] } ?? []
    if let peek = state.peeks[shell.windowId]?.tabId { ids.append(peek) }
    if let held = commandHold {
      let current = state.peeks[shell.windowId]?.tabId ?? state.activeTabId(shell.windowId)
      if current != held || state.windowUi[shell.windowId]?.panelOpen == true || state.find[held]?.json["open"]?.truthy == true { commandHold = nil }
    }
    let alive = Set(state.tabs.values.filter { $0.windowId == shell.windowId }.map(\.id))
    toolbarPresentation.retain(tabIds: alive)
    AutoHideHost.present(windowId: shell.windowId, tabIds: Set(ids))
    var facts: [String: WindowLayoutPageFacts] = [:]
    for id in ids {
      if let registration = PageIssuer.shared?.binding(tabId: id)?.registration { toolbarPresentation.register(registration) }
      let fact = toolbarPresentation.facts[id]
      facts[id] = WindowLayoutPageFacts(registration: fact?.registration ?? "", fullscreen: fact?.fullscreen ?? false,
        top: base.hideToolbarWhileScrolling && !base.layout.addressBarInSidebar
          ? AutoHideHost.layoutTop(windowId: shell.windowId, tabId: id) : nil,
        band: NativeShareBand.height(windowId: shell.windowId, tabId: id),
        scrolledDown: fact?.scrolledDown ?? false, peek: fact?.peek ?? false)
    }
    return WindowLayoutInput(state: state, windowId: shell.windowId, windowGeneration: windowGeneration,
      storeRevision: layoutRevision, bounds: shell.bounds, backingScale: window.backingScaleFactor, presentation: shell.input,
      sidebarUpdateHeight: updateHeight, sidebarPositionAllowed: ownsNativeLayout,
      addressBarInSidebar: ownsNativeLayout || usesNativeGuests ? nil : shell.input.addressBarInSidebar, pageFacts: facts, windowFullscreen: captionFullscreen, windowTransitioning: spacesTransitioning,
      toolbarHolds: AutoHideHost.holds(windowId: shell.windowId, tabIds: ids).union(commandHold.map { [$0] } ?? []))
  }

  private func refreshLayoutProjection() {
    #if DEBUG || SOLARA_PERF_TRACE
    if LayoutTrace.enabled, ProcessInfo.processInfo.environment["SOLARA_LAYOUT_STACKS"] == "1" {
      LayoutTrace.event("layoutExecution", "\(shell.windowId) \(layoutRevision) \(Thread.callStackSymbols.joined(separator: " | "))")
    }
    #endif
    let resizing = shell.resizePending
    if resizing {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
    }
    defer { if resizing { CATransaction.commit() } }
    TabSlots.shared.performBatch { refreshLayoutProjectionInBatch() }
  }

  private func refreshLayoutProjectionInBatch() {
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("layout", "\(shell.windowId) \(layoutRevision)")
    defer { LayoutTrace.end(trace) }
    #endif
    guard !layoutStopped else { return }
    layoutProjectionPending = false
    layoutCollectingAnchors = ownsNativeLayout || shell.ownsPaneSlots
    defer {
      layoutCollectingAnchors = false
      launchReadiness?.refresh()
      MeetingAlertHost.layoutChanged(shell.windowId)
      NativeCommandPanels.layoutChanged(shell.windowId)
    }
    #if DEBUG || SOLARA_PERF_TRACE
    let chromeTrace = LayoutTrace.begin("layoutChrome", shell.windowId)
    #endif
    if shell.resizePending { shell.layout() }
    layoutChrome?.refresh()
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.end(chromeTrace)
    let subtreeTrace = LayoutTrace.begin("layoutShellSubtree", shell.windowId)
    #endif
    if ownsNativeLayout || shell.ownsPaneSlots { shell.layoutFrameIfNeeded() } else { shell.layoutSubtreeIfNeeded() }
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.end(subtreeTrace)
    let inputTrace = LayoutTrace.begin("layoutMakeInput", shell.windowId)
    #endif
    let madeInput = makeLayoutInput()
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.end(inputTrace)
    #endif
    guard let input = madeInput else { return }
    if !ownsNativeLayout { NativeSplitChrome.applyLegacyPresentation(input) }
    projectSplitToolbars(input)
    if input.presentation.chromeNavigationRow {
      SidebarAddressBridge.install()
      let navigation = SidebarAddressBars.shared.navigationView(shell.windowId)
      navigation.navigationLeadingInset = shell.trafficLightsLeadingInset(at: 0)
      if shell.view(in: .navigation) !== navigation { shell.mount(.navigation, navigation) }
    } else if shell.view(in: .navigation) != nil {
      shell.mount(.navigation, nil)
      SidebarAddressBars.shared.removeNavigationView(shell.windowId)
    }
    let snapshot = WindowLayoutSnapshot.of(input, generation: layoutGeneration + 1)
    if let state = layoutState {
      paneLayout?.install(snapshot, state: state)
      if usesNativeGuests { PanePrompts.projectNativePanes(snapshot, state: state) }
    }
    NativeToolbarPresenter.refreshLayout(windowId: shell.windowId, fullscreen: snapshot.fullscreenTabId != nil)
    AutoHideHost.install(snapshot)
    if let state = layoutState { NativePeek.install(state, shell: shell, fullscreenTabId: snapshot.fullscreenTabId) }
    let toolbar = input.selectedTabId.flatMap { ToolbarLookup.toolbar(windowId: shell.windowId, tabId: $0) }
    let toolbarReady = input.presentation.chromeNavigationRow
      || toolbar?.state?.tabId == input.selectedTabId && toolbar?.window != nil && toolbar?.window === shell.window
    let toolbarBecameReady = toolbarReady && !layoutToolbarReady
    layoutToolbarReady = toolbarReady
    #if DEBUG || SOLARA_PERF_TRACE
    let anchorsTrace = LayoutTrace.begin("layoutChildAnchors", shell.windowId)
    #endif
    let children = childLayoutAnchors(snapshot)
    layoutCollectingAnchors = false
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.end(anchorsTrace)
    #endif
    if let layoutController {
      #if DEBUG || SOLARA_PERF_TRACE
      if LayoutTrace.enabled, ProcessInfo.processInfo.environment["SOLARA_LAYOUT_STACKS"] == "1" {
        LayoutTrace.event("layoutInputs", "\(shell.windowId) \(layoutRevision) sameInput:\(lastLayoutInput?.hasSameLayout(as: input) ?? false) sameAnchors:\(children == lastChildAnchors) \(String(reflecting: input)) anchors:\(children)")
      }
      #endif
      let changed = layoutController.apply(input: input, anchors: children)
      #if DEBUG || SOLARA_PERF_TRACE
      LayoutTrace.event("layoutPublished", "\(shell.windowId) \(layoutRevision) changed:\(changed)")
      #endif
      layoutGeneration = layoutController.layoutGeneration
      if lastLayoutInput == nil, NativeLaunchWork.scheduler.chromeCommittedAt != nil {
        TabPoolHost.shared.schedulePagePlacement()
      }
      lastLayoutInput = input
      lastChildAnchors = children
      if changed { NativePageOverlays.shared.schedule() }
      if changed || toolbarBecameReady, layoutReader != nil { sendLayoutAnchors(toolbarReady: toolbarReady) }
      return
    }
    if let lastLayoutInput, lastLayoutInput.hasSameLayout(as: input), children == lastChildAnchors {
      _ = layoutAnchors.restamp(input)
      if toolbarBecameReady, layoutReader != nil { sendLayoutAnchors(toolbarReady: toolbarReady) }
      return
    }
    layoutGeneration += 1
    guard layoutAnchors.publish(WindowAnchorBatch(snapshot: snapshot, anchors: children)) else { return }
    NativePageOverlays.shared.schedule()
    lastLayoutInput = input
    lastChildAnchors = children
    if layoutReader != nil { sendLayoutAnchors(toolbarReady: toolbarReady) }
  }

  private func childLayoutAnchors(_ snapshot: WindowLayoutSnapshot) -> [String: CGRect] {
    let input = snapshot.input
    var guests = NativePeek.anchors(shell.windowId)
    if let id = input.selectedTabId {
      guests["tour:page"] = snapshot.pages[id]
      if let column = NativeSidebarShell.column(shell.windowId), !column.isHiddenOrHasHiddenAncestor {
        column.layoutSubtreeIfNeeded()
        if let page = column.host.view.current, let row = page.frameOf(id) {
          guests["tour:tabs"] = page.convert(row, to: shell)
        }
      }
    }
    if input.presentation.chromeNavigationRow, let navigation = shell.view(in: .navigation) as? SidebarAddressBarView {
      navigation.layoutSubtreeIfNeeded()
      guests.merge(navigation.navigationFrames.mapValues { navigation.fullScreenRect($0, to: shell) }) { _, new in new }
      return guests
    }
    if input.layout.addressBarInSidebar {
      guard let bar = SidebarAddressBars.shared.existing(shell.windowId), bar.window === shell.window else { return guests }
      let field = bar.fullScreenRect(bar.fieldFrame, to: shell)
      guests.merge(["url": field, "urlField": field, "tour:commandBar": field]) { _, new in new }
      return guests
    }
    guard let id = input.selectedTabId else { return guests }
    let split = shell.card.subviews.compactMap { $0 as? SplitPanesView }.first
    guard let toolbar = split?.toolbar(id) ?? ToolbarLookup.fallback(windowId: shell.windowId, tabId: id),
      toolbar.window === shell.window else { return guests }
    var anchors = toolbar.layoutAnchors.mapValues { toolbar.fullScreenRect($0, to: shell) }
    anchors["nativeURLBand"] = anchors["url"]
    anchors["url"] = snapshot.residualURLBand(tabId: id, trailingReservation: CGFloat(toolbar.state?.geometry.urlRight ?? 12), trafficLightsInset: shell.trafficLightsLeadingInset(for: toolbar))?.offsetBy(dx: 0, dy: shell.fullScreenPresentationOffset(for: toolbar))
    anchors["tour:commandBar"] = anchors["urlField"]
    if input.split == nil, !input.layout.topTabs { anchors["tour:sidebarButton"] = anchors["button:sidebar"] }
    return guests.merging(anchors) { _, new in new }
  }

  private func actualLayoutEndpoints(_ snapshot: WindowLayoutSnapshot) -> [String: CGRect] {
    var endpoints = childLayoutAnchors(snapshot)
    endpoints["card"] = shell.card.convert(shell.card.bounds, to: shell)
    if let panes = shell.card.subviews.first(where: { $0 is SplitPanesView }) {
      endpoints["paneHost"] = panes.convert(panes.bounds, to: shell)
    }
    if let overlays = PaneOverlays.shared.layer(windowId: shell.windowId) {
      endpoints["overlayHost"] = overlays.convert(overlays.bounds, to: shell)
    }
    if let sidebar = shell.view(in: .sidebar) { endpoints["sidebar"] = sidebar.convert(sidebar.bounds, to: shell) }
    if let chrome = NativeSidebarShell.column(shell.windowId)?.chrome, !chrome.isHidden {
      endpoints["sidebarHeader"] = chrome.convert(CGRect(x: 0, y: 0, width: chrome.bounds.width, height: chrome.headerHeight), to: shell)
      endpoints["sidebarFooter"] = chrome.convert(CGRect(x: 0, y: chrome.bounds.height - chrome.footerHeight,
        width: chrome.bounds.width, height: chrome.footerHeight), to: shell)
    }
    if let strip = shell.view(in: .topStrip) {
      endpoints["topStrip"] = strip.convert(strip.bounds, to: shell)
    } else if let strip = NativeTopStrip.hosts[shell.windowId]?.view {
      var ancestor: NSView? = strip
      while let view = ancestor, view !== shell {
        let frame = view.convert(view.bounds, to: shell)
        if abs(frame.width - shell.bounds.width) <= 0.5, abs(frame.height - ShellMetrics.topStripHeight) <= 0.5 {
          endpoints["topStrip"] = frame
          break
        }
        ancestor = view.superview
      }
    }
    for id in snapshot.panes.keys {
      if let layer = PaneOverlays.shared.layer(windowId: shell.windowId) as? PaneOverlaysView, layer.window === shell.window,
        let frame = layer.paneFrames[id] {
        endpoints["pane:\(id)"] = layer.convert(frame, to: shell)
      }
      if id == snapshot.input.peekTabId, let frame = NativePeek.paneFrame(shell.windowId, in: shell) {
        endpoints["pane:\(id)"] = frame
      }
      let slot: TabSlotKey = id == snapshot.input.peekTabId ? .peek(shell.windowId) : snapshot.input.split == nil ? .card(shell.windowId) : .pane(shell.windowId, id)
      if let page = TabSlots.shared.container(for: slot), page.window === shell.window {
        let viewport = page.convert(page.bounds, to: shell)
        endpoints["viewport:\(id)"] = viewport
        if let pane = endpoints["pane:\(id)"] { endpoints["page:\(id)"] = viewport.intersection(pane) }
      }
    }
    return endpoints
  }

  func tourAnchors(in root: NSView) -> [String: CGRect] {
    guard !layoutStopped, let batch = layoutAnchors.current, shell.window === root.window else { return [:] }
    let names = ["commandBar": "commandBar", "tabs": "tabs", "sidebar": "sidebarButton", "split": "page"]
    return names.reduce(into: [:]) { result, entry in
      guard let anchor = batch.anchors["tour:" + entry.value] else { return }
      result[entry.key] = shell.convert(anchor, to: root)
    }
  }

  func panePopoverAnchor(_ kind: String) -> CGPoint? {
    layoutAnchors.current?.anchors["peekPopover:\(kind)"]?.origin
  }

  func anchorPayload() -> [String: Any]? {
    guard !layoutStopped, let batch = layoutAnchors.current else { return nil }
    let input = batch.snapshot.input
    return ["windowId": shell.windowId, "windowGeneration": windowGeneration, "generation": batch.snapshot.generation,
      "storeRevision": input.storeRevision, "anchors": batch.anchors.mapValues(Self.layoutRect),
      "sidebar": input.layout.addressBarInSidebar, "profileTitle": input.profileTitle, "profileNameWidth": input.profileNameWidth,
      "stripAvailableWidth": batch.snapshot.stripAvailableWidth]
  }

  func observationPayload() -> [String: Any] {
    ["windowGeneration": windowGeneration, "batch": anchorPayload() ?? NSNull()]
  }

  func observeLayoutAnchors(_ enabled: Bool, generation: UInt64?, reader: String) {
    guard !layoutStopped, enabled || generation != nil, generation == nil || generation == windowGeneration else { return }
    if enabled {
      if layoutReader != reader { lastSentLayoutAnchors = nil }
      layoutReader = reader
    } else if layoutReader == reader {
      layoutReader = nil
      lastSentLayoutAnchors = nil
    }
  }

  private func sendLayoutAnchors(toolbarReady: Bool) {
  }

  private static func layoutRect(_ rect: CGRect) -> [CGFloat] { [rect.minX, rect.minY, rect.width, rect.height] }

  func describeLayout() -> [String: Any]? {
    guard !layoutStopped, let batch = layoutAnchors.current else { return nil }
    let snapshot = batch.snapshot
    let input = snapshot.input
    let actual = actualLayoutEndpoints(snapshot)
    var expected = ["card": snapshot.frames.card]
    if let sidebar = snapshot.frames.sidebar { expected["sidebar"] = sidebar.offsetBy(dx: snapshot.frames.sidebarShift, dy: 0) }
    if let strip = snapshot.frames.topStrip { expected["topStrip"] = strip }
    if let header = snapshot.sidebarHeader { expected["sidebarHeader"] = header }
    if let footer = snapshot.sidebarFooter { expected["sidebarFooter"] = footer }
    for (id, rect) in snapshot.panes { expected["pane:\(id)"] = rect }
    for (id, rect) in snapshot.pages { expected["page:\(id)"] = rect }
    for (id, rect) in snapshot.pageViewports { expected["viewport:\(id)"] = rect }
    var errors: [String: CGFloat] = [:]
    var missing: [String] = []
    for (name, wanted) in expected {
      guard let found = actual[name] else { missing.append(name); continue }
      errors[name] = max(abs(wanted.minX - found.minX), abs(wanted.minY - found.minY), abs(wanted.maxX - found.maxX), abs(wanted.maxY - found.maxY))
    }
    func optional(_ rect: CGRect?) -> Any { rect.map(Self.layoutRect) ?? NSNull() }
    return ["windowGeneration": windowGeneration, "generation": snapshot.generation, "storeRevision": input.storeRevision,
      "latestStoreRevision": layoutRevision, "sidebarPosition": input.layout.sidebarSide.rawValue, "backingScale": input.backingScale, "bounds": Self.layoutRect(input.bounds),
      "sidebarWidth": input.layout.sidebarWidth,
      "presentation": ["sidebarWidth": shell.input.sidebarWidth, "railProgress": shell.input.railProgress.map { $0 as Any } ?? NSNull()],
      "card": Self.layoutRect(snapshot.frames.card), "content": Self.layoutRect(snapshot.content), "sidebar": optional(expected["sidebar"]), "topStrip": optional(snapshot.frames.topStrip),
      "sidebarHeader": optional(snapshot.sidebarHeader), "sidebarFooter": optional(snapshot.sidebarFooter),
      "stripAvailableWidth": snapshot.stripAvailableWidth, "panes": snapshot.panes.mapValues(Self.layoutRect),
      "pages": snapshot.pages.mapValues(Self.layoutRect), "pageViewports": snapshot.pageViewports.mapValues(Self.layoutRect),
      "toolbars": snapshot.toolbars.mapValues(Self.layoutRect),
      "anchors": batch.anchors.mapValues(Self.layoutRect), "actual": actual.mapValues(Self.layoutRect), "errors": errors,
      "missing": missing.sorted(), "maxError": errors.values.max() ?? 0,
      "current": makeLayoutInput().map { $0.storeRevision == input.storeRevision && $0.hasSameLayout(as: input) && childLayoutAnchors(WindowLayoutSnapshot.of($0, generation: snapshot.generation)) == lastChildAnchors } ?? false,
      "profileId": input.profileId, "selectedTabId": input.selectedTabId ?? NSNull(),
      "toolbarModes": snapshot.toolbarModes.mapValues { $0.rawValue }, "shownTops": snapshot.shownTops,
      "fullscreenTabId": snapshot.fullscreenTabId ?? NSNull(), "windowFullscreen": input.windowFullscreen, "windowTransitioning": input.windowFullscreenTransition,
      "presentationFacts": input.pageFacts.mapValues { fact -> [String: Any] in
        ["registration": fact.registration, "fullscreen": fact.fullscreen, "scrolledDown": fact.scrolledDown, "peek": fact.peek, "top": fact.top.map { $0 as Any } ?? NSNull()]
      },
      "topTabs": input.layout.topTabs, "addressBarInSidebar": input.layout.addressBarInSidebar]
  }
}

#if SOLARA_PROBES
@MainActor
enum WindowShellProbeSamples {
  static var hitCosts: [String: [String: String]] = [:]
  static var pointerStreams: [String: [String: Double]] = [:]
  static var pointerLatencies: [String: [String: Any]] = [:]
}

@MainActor
public enum WindowShellRead {
  #if DEBUG
  public static func caption(windowId: String) -> [String: Any]? {
    guard let source = NativeWindowShell.describe(windowId) else { return nil }
    return ["layout": source["layout"] ?? NSNull(), "trafficLights": source["trafficLights"] ?? [],
      "profileName": NativeWindowShell.host(windowId)?.shell.devProfileName as Any? ?? NSNull(),
      "savedFullscreen": (NativeStoreHandle.store?.state.windows[windowId]?.fullScreen ?? 0) > 0]
  }

  public static func driverLayout(windowId: String) -> [String: Any]? {
    NativeWindowShell.describe(windowId)?.filter { ["layout", "nativeLayout", "legacyLayoutReason", "layoutControllerSubscriptions"].contains($0.key) }
  }

  public static func sidebarPlacement(windowId: String) -> [String: Any]? {
    guard let source = NativeWindowShell.describe(windowId) else { return nil }
    var result = source.filter { ["layout", "sidebar", "sidebarDock", "trafficLights", "bounds", "nativeLayout"].contains($0.key) }
    result["sidebarPositionCapability"] = NativeSidebarPositionCapability.enabled
    return result
  }

  public static func revealCaption(windowId: String, progress: Double) -> [String: Any]? {
    guard let window = NativeWindowShell.host(windowId)?.shell.window,
      let frame = window.contentView?.superview,
      let island = frame.subviews.compactMap({ $0 as? FullScreenIslandView }).first else { return nil }
    return island.devReveal(CGFloat(progress), menuBottom: 0, fullscreen: true)
  }
  #endif

  public static func hoverMeasurements(windowId: String) -> [String: Any]? {
    guard NativeWindowShell.host(windowId) != nil else { return nil }
    return ["hitCost": WindowShellProbeSamples.hitCosts[windowId] ?? [:],
      "pointerStream": WindowShellProbeSamples.pointerStreams[windowId] ?? [:],
      "pointerLatency": WindowShellProbeSamples.pointerLatencies[windowId] ?? [:],
      "sidebarDockLive": NativeSidebarDock.describe(windowId)?["live"] ?? NSNull()]
  }

  public static func accessibilityReach(windowId: String) -> [String: Int]? {
    NativeWindowShell.host(windowId)?.shell.accessibilityReach()
  }

  public static func snapshot(windowId: String) -> [String: Any]? {
    guard let source = NativeWindowShell.describe(windowId) else { return nil }
    let work = NativeWorkCounters.snapshot()
    let hosts = (work["hosts"] as? [[String: Any]] ?? []).filter { $0["windowId"] as? String == windowId }
    let counts = Dictionary(uniqueKeysWithValues: hosts.compactMap { host -> (String, Int)? in
      guard let kind = host["kind"] as? String, let count = host["count"] as? Int else { return nil }
      return (kind, count)
    })
    let chrome = source["nativeLayoutChrome"] as? [String: Any]
    return ["card": source["card"] ?? NSNull(), "order": source["order"] ?? [],
      "reactOnTop": source["reactOnTop"] ?? false, "nativeWork": work,
      "contract": ["bounds": source["bounds"] ?? NSNull(), "sidebar": source["sidebar"] ?? NSNull(),
        "topStrip": source["topStrip"] ?? NSNull(), "slots": source["slots"] ?? [],
        "nativeLayout": source["nativeLayout"] ?? false,
        "controllerStoreSubscriptions": source["layoutControllerSubscriptions"] ?? 0,
        "legacyLayoutStoreSubscriptions": NativeWorkCounters.shellStoreSubscriptions,
        "childStoreSubscriptions": chrome?["childStoreSubscriptions"] ?? 0,
        "ownerCount": counts["ShellHost"] ?? 0,
        "hostCounts": ["ShellHost": counts["ShellHost"] ?? 0, "WindowLayoutController": counts["WindowLayoutController"] ?? 0,
          "sidebar": counts["sidebar"] ?? 0, "topStrip": counts["topStrip"] ?? 0],
        "pageIdentities": TabPoolHost.shared.probePageIdentities(windowId)]]
  }

  public static func hitSlot(windowId: String, x: Double, y: Double) -> String? {
    guard let shell = NativeWindowShell.host(windowId)?.shell, shell.window != nil else { return nil }
    let point = shell.convert(NSPoint(x: x, y: y), to: nil)
    return shell.slotUnderPointer(at: point)?.rawValue
  }

  public static func hitView(windowId: String, x: Double, y: Double) -> String? {
    guard let window = NativeWindowShell.host(windowId)?.shell.window, let content = window.contentView else { return nil }
    let point = content.convert(NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y), to: nil)
    return content.superview?.hitTest(point).map { String(describing: type(of: $0)) }
  }

  public static func reactBlockers(windowId: String, step: Double) -> [[String: Any]]? {
    NativeWindowShell.host(windowId).map { _ in [] }
  }
}
#endif

final class ShellStoreCommits: @unchecked Sendable {
  private let lock = NSLock()
  private var latest: (BrowserState, Int)?
  private var acceptedRevision = -1
  private var scheduled = false
  private let isCurrent: OwnedStoreStartup.IsCurrent

  init(isCurrent: @escaping OwnedStoreStartup.IsCurrent) {
    self.isCurrent = isCurrent
  }

  @MainActor private func apply(_ pending: (BrowserState, Int)) {
    guard isCurrent() else { return }
    NativeWindowShell.windowsChanged(pending.0, revision: pending.1)
  }

  func receive(_ state: BrowserState, revision: Int) {
    let admitted = lock.withLock { () -> Bool in
      guard revision > acceptedRevision else { return false }
      acceptedRevision = revision
      latest = (state, revision)
      return true
    }
    guard admitted else { return }
    if Thread.isMainThread {
      let pending = lock.withLock { () -> (BrowserState, Int)? in
        defer { latest = nil }
        return latest
      }
      if let pending { MainActor.assumeIsolated { apply(pending) } }
      return
    }
    let schedule = lock.withLock { () -> Bool in
      if scheduled { return false }
      scheduled = true
      return true
    }
    guard schedule else { return }
    DispatchQueue.main.async { [self] in
      let pending = lock.withLock { () -> (BrowserState, Int)? in
        scheduled = false
        defer { latest = nil }
        return latest
      }
      if let pending { MainActor.assumeIsolated { apply(pending) } }
    }
  }
}

#if DEBUG
@MainActor
public enum ShellHoverDriver {
  public static func devCover(_ windowId: String, rect: [Double]?, hidden: Bool?) -> Bool {
    guard let host = NativeWindowShell.host(windowId) else { return false }
    let id = NSUserInterfaceItemIdentifier("devCover")
    if let hidden, let cover = host.shell.overlay.subviews.first(where: { $0.identifier == id }) {
      cover.isHidden = hidden
      return true
    }
    host.shell.overlay.subviews.filter { $0.identifier == id }.forEach { $0.removeFromSuperview() }
    if let rect, rect.count == 4 {
      let cover = NSView(frame: CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3]))
      cover.identifier = id
      cover.wantsLayer = true
      cover.layer?.backgroundColor = NSColor.systemPink.cgColor
      host.shell.overlay.addSubview(cover)
    }
    return true
  }

  public static func devHitCost(_ windowId: String, x: Double, y: Double) -> [String: String] {
    guard let host = NativeWindowShell.host(windowId), host.shell.window != nil else { return [:] }
    let point = host.shell.convert(NSPoint(x: x, y: y), to: nil)
    let start = DispatchTime.now().uptimeNanoseconds
    var slot: WindowShellView.Slot?
    for _ in 0..<1000 { slot = host.shell.slotUnderPointer(at: point) }
    let micros = Double(DispatchTime.now().uptimeNanoseconds - start) / 1000 / 1000
    let result = ["micros": String(micros), "slot": slot?.rawValue ?? ""]
    #if SOLARA_PROBES
    WindowShellProbeSamples.hitCosts[windowId] = result
    #endif
    return result
  }

  public static func devPointerStream(_ windowId: String, points: [[Double]], hz: Double, complete: @escaping ([String: Double]) -> Void) {
    guard let host = NativeWindowShell.host(windowId), let window = host.shell.window else { return complete([String: Double]()) }
    let shell = host.shell
    let inWindow = points.map { shell.convert(NSPoint(x: $0[0], y: $0[1]), to: nil) }
    shell.devResetPointerStats()
    let start = DispatchTime.now().uptimeNanoseconds
    Task { @MainActor in
      for point in inWindow {
        shell.devNotePointer(point)
        try? await Task.sleep(nanoseconds: UInt64(1e9 / hz))
      }
      try? await Task.sleep(nanoseconds: 50_000_000)
      let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
      let result = [
        "moves": Double(inWindow.count), "lookups": Double(shell.devPointerLookups), "seconds": seconds,
        "frame": 1 / Double(window.screen?.maximumFramesPerSecond ?? 60),
        "lookupMicros": Double(shell.devPointerLookupNanos) / 1000, "coreShare": Double(shell.devPointerLookupNanos) / 1e9 / seconds,
      ]
      #if SOLARA_PROBES
      WindowShellProbeSamples.pointerStreams[windowId] = result
      #endif
      complete(result)
    }
  }

  public static func devPointerLatency(_ windowId: String, x: Double, y: Double, complete: @escaping ([String: Any]) -> Void) {
    guard let host = NativeWindowShell.host(windowId), let window = host.shell.window else { return complete([String: Any]()) }
    let shell = host.shell
    let start = DispatchTime.now().uptimeNanoseconds
    var answered = false
    let finish: (Bool) -> Void = { changed in
      guard !answered else { return }
      answered = true
      shell.devPointerResolved = nil
      let result: [String: Any] = [
        "changed": changed, "slot": x < 0 ? "" : shell.slotUnderPointer(at: shell.convert(NSPoint(x: x, y: y), to: nil))?.rawValue ?? "",
        "ms": Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6, "frameMs": 1000 / Double(window.screen?.maximumFramesPerSecond ?? 60),
      ]
      #if SOLARA_PROBES
      WindowShellProbeSamples.pointerLatencies[windowId] = result
      #endif
      complete(result)
    }
    shell.devPointerResolved = { changed in finish(changed) }
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      finish(false)
    }
    shell.devNotePointer(x < 0 ? nil : shell.convert(NSPoint(x: x, y: y), to: nil))
  }
}
#endif
