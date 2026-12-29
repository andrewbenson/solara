import AppKit
import SolaraCore
import SolaraModel
import SolaraOmnibox
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
final class TabPoolHost {
  static let shared = TabPoolHost()

  nonisolated static var available: Bool { NativeSplitChrome.panesEnabled && hostsPanes && NativeStoreHandle.opened && NativeStoreHandle.ownedWorkspaceAtLaunch }

  nonisolated private static var hostsPanes: Bool {
    NativePaneRoots.enabled
  }

  var emit: (@MainActor (String, [String: Any]) -> UUID?)?
  var pageEventObservers: [@MainActor (String, String, [String: Any]) -> Void] = []
  var stateObservers: [@MainActor () -> Void] = []
  private var placementCallbacks: [UUID: () -> Void] = [:]

  func afterPlacement(_ callback: @escaping () -> Void) {
    let id = UUID()
    placementCallbacks[id] = callback
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.placementCallbacks[id] = nil }
  }

  #if DEBUG && SOLARA_PROBES
  var probeWatch: String? { didSet { probeCreated = 0; probeGone = 0 } }
  var probeCreated = 0
  var probeGone = 0
  var holdNewLittlePages = false { didSet { refresh() } }
  var replaceNextPeekURL = false
  private var mounting: Set<String>?
  func delayNewMounts(_ ms: Int) {
    mounting = ms == 0 ? nil : activePageWindows
    if ms == 0 { refresh(); return }
    Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(ms))
      mounting = nil
      refresh()
    }
  }
  #endif
  private var pool: TabViewPool?
  private var preparingPlacement = false
  private var listener: Int?
  private var slotObserver: NSObjectProtocol?
  private var overlaysObserver: NSObjectProtocol?
  private var profileObserver: NSObjectProtocol?
  private var cardPageFollows: [String: (slot: NSView, observer: NSObjectProtocol)] = [:]
  private let commits = TabPoolCommits()
  private var state: BrowserState?
  private var props: [String: [String: Any]] = [:]
  private var pages: [String: PoolPage] = [:]
  private var warm: Set<String> = []
  private var shellWindows: Set<String> = []
  private var wanted: [TabViewWanted] = []
  private var closing: [String: ClosingWindow] = [:]
  private var park = TabViewPark()
  private var making: PoolPageToken?
  private var parkCheckDue: Date?
  private var following: Set<String> = []
  private var placeholderPagesDue: Set<String> = []
  private var placeholderPagesAllowed: Set<String> = []
  private var scheduledFollows: Set<PageIdentity> = []
  private let shellNSWindows = NSMapTable<NSString, NSWindow>.strongToWeakObjects()

  var started: Bool { pool != nil }
  func startAtLaunch() { start() }

  func start() {
    guard pool == nil else { return }
    guard Self.available || !NativeLittleSolara.windowIds.isEmpty, let store = WorkspaceWrites.store else { return startWhenSlotsChange() }
    if let slotObserver { NotificationCenter.default.removeObserver(slotObserver) }
    let pool = TabViewPool(make: { [weak self] tabId, windowId in self?.makePage(tabId, windowId) })
    pool.preparePlacement = { [weak self] in self?.preparePlacement() }
    pool.nativePlacement = { NativeWindowShell.nativeLayoutActive($0) || NativeWindowShell.host($0)?.shell.ownsPaneSlots == true }
    pool.hiddenContainer = { NativeWindowShell.hiddenPages($0) }
    pool.onPlaced = { [weak self] places in
      #if DEBUG
      for id in places.keys.sorted() {
        guard let self, let page = self.pages[id], let windowId = self.windowOf(id) else { continue }
        FocusMoves.trace("pinHandoff pool placed tab=\(id) target=\(windowId) place=\(places[id] ?? "nil") physical=\(ObjectIdentifier(page.view)) window=\(page.view.window?.windowNumber ?? -1)")
      }
      #endif
      self?.placementCallbacks.values.forEach { $0() }
      PageIssuer.shared?.afterIngress { [weak self] in _ = self?.emit?("onPlaced", ["places": places]) }
    }
    pool.onReplace = { [weak self] tabId in
      guard let entry = self?.pages[tabId] else { return }
      if let binding = entry.token.binding {
        PageIssuer.shared?.retire(binding)
      }
      entry.page.discard()
    }
    self.pool = pool
    commits.host = self
    let sink = commits
    listener = store.subscribe { commit in sink.receive(commit.state) }
    slotObserver = NotificationCenter.default.addObserver(forName: TabSlots.changed, object: TabSlots.shared, queue: nil) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
    overlaysObserver = NotificationCenter.default.addObserver(forName: PaneOverlays.changed, object: PaneOverlays.shared, queue: nil) { [weak self] _ in
      MainActor.assumeIsolated { self?.followCardPages() }
    }
    profileObserver = NotificationCenter.default.addObserver(forName: SolaraCoreHost.profileDidLoad, object: nil, queue: .main) { [weak self] _ in
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
    }
    SolaraCoreWebView.setOwnedTabStillWanted { view in MainActor.assumeIsolated { TabPoolHost.shared.stillWants(view) } }
    receive(store.state)
  }

  private func startWhenSlotsChange() {
    guard slotObserver == nil, NativeSplitChrome.panesEnabled else { return }
    slotObserver = NotificationCenter.default.addObserver(forName: TabSlots.changed, object: TabSlots.shared, queue: nil) { [weak self] _ in
      MainActor.assumeIsolated { self?.start() }
    }
  }

  func placedWindow(for binding: PageHostBinding, allowKeeper: Bool = false) -> String? {
    guard pages[binding.tabId]?.token.binding === binding else { return nil }
    return pool?.placedWindow(binding.tabId, allowKeeper: allowKeeper, window: { WindowHost.window(id: $0) })
  }

  #if SOLARA_PROBES
  func probePageIdentities(_ windowId: String) -> [[String: String]] {
    guard let state else { return [] }
    return pages.keys.sorted().compactMap { tabId in
      guard state.tabs[tabId]?.windowId == windowId, let entry = pages[tabId] else { return nil }
      return ["tabId": tabId, "identity": String(describing: ObjectIdentifier(entry.view))]
    }
  }
  #endif

  func pageView(_ tabId: String) -> NSView? {
    guard let issuer = PageIssuer.shared else { return nil }
    return issuer.store.sequence {
      guard let entry = pages[tabId], let binding = entry.token.binding,
        issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else { return nil }
      return entry.page.view
    }
  }

  func pageCall(_ tabId: String, _ method: String, _ args: [Any], registrationGeneration: Double?, resolve: @escaping PageCalls.Resolve, reject: @escaping PageCalls.Reject) {
    guard let issuer = PageIssuer.shared else { return reject("ERR_NO_PAGE", "No native page issuer") }
    issuer.store.sequence {
      guard let binding = pages[tabId]?.token.binding else { return issuer.afterIngress { reject("ERR_NO_PAGE", "No pooled page for \(tabId)") } }
      guard let registrationGeneration, registrationGeneration.isFinite, registrationGeneration > 0,
        registrationGeneration <= 9_007_199_254_740_991, registrationGeneration.rounded(.towardZero) == registrationGeneration,
        binding.registrationGeneration == UInt64(registrationGeneration), let registration = binding.registration else {
        return issuer.afterIngress { reject("ERR_NO_PAGE", "The pooled page registration is no longer current") }
      }
      do {
        let command = try PageCommand.decode(method: method, args: args.map { try PageValue(any: $0) })
        issuer.registry.call(registration, command: command) { result in
          switch result {
          case .success(let value): resolve(value == .null ? nil : value.foundation)
          case .failure(let error): reject(error.code, error.message)
          }
        }
      } catch let error as PageRegistryError {
        issuer.afterIngress { reject(error.code, error.message) }
      } catch { issuer.afterIngress { reject("ERR_PAGE_VALUE", "Invalid page arguments") } }
    }
  }

  func presentationRegistration(_ tabId: String) -> PageRegistration? {
    guard let issuer = PageIssuer.shared, let binding = pages[tabId]?.token.binding,
      issuer.isCurrent(binding) else { return nil }
    return binding.registration
  }

  func windowOf(_ tabId: String) -> String? { NativeStoreHandle.store?.state.tabs[tabId]?.windowId }

  func claimFocusPage(_ generation: Int, tabId: String) -> Bool {
    guard let issuer = PageIssuer.shared else { return false }
    return issuer.store.sequence {
      guard let page = pageView(tabId) else { return false }
      FocusMoves.claim(generation, destination: page)
      return true
    }
  }

  func holdNewTab(in windowId: String, until tabId: String, release: @escaping @MainActor () -> Void) {
    guard let pool else { return release() }
    pool.holdNewTab(in: windowId, until: tabId, release: release)
  }

  func releaseNewTab(in windowId: String) {
    pool?.releaseNewTab(in: windowId)
  }

  func prepareCommandFocus() {
    pool?.reconcile()
  }

  func placeTransferredPages() {
    pool?.reconcile()
    SolaraCoreWebView.drainPainting()
  }

  func schedulePagePlacement() {
    FrameUpdates.schedule(self) { [weak self] in self?.pool?.reconcileIfNeeded() }
  }

  func devPageEvent(_ tabId: String, _ name: String, _ payload: [String: Any]) -> Bool {
    #if DEBUG
      guard let entry = pages[tabId] else { return false }
      return reportEvent(tabId, token: entry.token, name: name, payload: payload)
    #else
      return false
    #endif
  }

  func setPageProps(_ tabId: String, _ changed: [String: Any]) {
    props[tabId, default: [:]].merge(changed) { _, new in new }
    guard let issuer = PageIssuer.shared else { return }
    issuer.store.sequence {
      guard let entry = pages[tabId], let binding = entry.token.binding,
        issuer.ensurePageEstablished(binding) else { return }
      guard issuer.isCurrent(binding) else { return }
      entry.page.apply(changed)
      follow(entry)
    }
  }

  private func newTabShown(_ tabId: String) -> Bool {
    NativeStoreHandle.store?.forwardOverlay(tabId) != nil
  }

  func receive(_ next: BrowserState) {
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("poolReceive")
    defer { LayoutTrace.end(trace) }
    #endif
    let selection = switchedPooledPage(in: next)
    state = next
    for tabId in props.keys where next.tabs[tabId] == nil { props[tabId] = nil }
    if selection != nil, let pool {
      pool.reconcile()
    } else {
      refresh()
    }
    stateObservers.forEach { $0() }
    if let selection, case .slot(.card)? = pool?.place(selection),
      let page = pages[selection]?.view as? SolaraCoreWebView, page.visible {
      SolaraCoreWebView.drainPainting()
    }
  }

  private func switchedPooledPage(in next: BrowserState) -> String? {
    guard let state, let windowId = next.ui.focusedWindowId,
      state.ui.focusedWindowId == windowId,
      let host = NativeWindowShell.host(windowId), host.canPlaceTabSelectionEarly, let window = host.shell.window,
      state.windows[windowId]?.profileId == next.windows[windowId]?.profileId,
      let previous = state.activeTabId(windowId), let selection = next.activeTabId(windowId), previous != selection,
      state.peeks[windowId] == nil, next.peeks[windowId] == nil,
      Splits.splitOf(state, previous) == nil, Splits.splitOf(next, selection) == nil,
      next.tabs[selection]?.unloaded != true, pages[selection]?.view.window === window else { return nil }
    return selection
  }

  private func preparePlacement() {
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("poolPrepare")
    defer { LayoutTrace.end(trace) }
    #endif
    guard !preparingPlacement, let store = NativeStoreHandle.store else { return }
    preparingPlacement = true
    defer { preparingPlacement = false }
    store.sequence {
      prepareVisiblePages(store)
      let snapshot = store.snapshot
      #if DEBUG || SOLARA_PERF_TRACE
      let layoutTrace = LayoutTrace.begin("poolPrepareLayouts", String(snapshot.rev))
      #endif
      _ = NativeWindowShell.preparePagePlacement(snapshot.state, revision: snapshot.rev)
      #if DEBUG || SOLARA_PERF_TRACE
      LayoutTrace.end(layoutTrace)
      #endif
      refreshInScope(snapshot.state, revision: snapshot.rev)
    }
  }

  private func refresh() {
    guard !preparingPlacement else { return }
    guard let store = NativeStoreHandle.store else { return }
    store.sequence {
      prepareVisiblePages(store)
      let snapshot = store.snapshot
      refreshInScope(snapshot.state, revision: snapshot.rev)
    }
  }

  private func prepareVisiblePages(_ store: Store) {
    let state = store.state
    let windows = activePageWindows.filter { windowId in
      Splits.visiblePaneIds(state, windowId: windowId).contains { id in state.tabs[id].map(needsPage) == true }
    }
    guard !windows.isEmpty else { return }
    _ = try? store.dispatch(Command("prepareVisiblePanePages", [JSONValue(windows.sorted())]), origin: .native)
  }

  private var activePageWindows: Set<String> {
    let browserWindows = Self.available ? NativeWindowShell.activeWindowIds : []
    return browserWindows.union(NativeLittleSolara.windowIds)
  }

  private func refreshInScope(_ state: BrowserState, revision: Int) {
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("poolRefresh")
    defer { LayoutTrace.end(trace) }
    #endif
    guard let pool else { return }
    self.state = state
    shellWindows.formUnion(activePageWindows)
    for windowId in shellWindows {
      if let window = NativeLittleSolara.host(windowId)?.shell.window ?? NativeWindowShell.host(windowId)?.shell.window {
        shellNSWindows.setObject(window, forKey: windowId as NSString)
      }
    }
    for windowId in shellWindows where state.windows[windowId] == nil { holdUntilClosed(windowId, in: state) }
    shellWindows = shellWindows.filter { state.windows[$0] != nil }
    for key in shellNSWindows.keyEnumerator().allObjects.compactMap({ $0 as? String }) where !shellWindows.contains(key) {
      shellNSWindows.removeObject(forKey: key as NSString)
    }
    let preparedWindows = Set(shellWindows.filter { NativeWindowShell.pagePlacementReady($0, revision: revision) })
    let fresh = TabViewWanted.from(state, windows: shellWindows, isInternal: Self.isInternal, frozen: { _ in false }, newTabShown: newTabShown)
      .map { entry in
        var entry = entry
        #if DEBUG && SOLARA_PROBES
        if let mounting, !mounting.contains(entry.windowId) { entry.shown = .none }
        #endif
        if entry.shown != .none, NativeWindowShell.nativeLayoutActive(entry.windowId), !preparedWindows.contains(entry.windowId) {
          pool.setNeedsReconcile()
          entry.shown = .none
        }
        return entry
      }
      .filter { entry in
        guard let tab = state.tabs[entry.tabId] else { return false }
        #if DEBUG && SOLARA_PROBES
        if holdNewLittlePages, state.windows[entry.windowId]?.isSmall == true, pages[entry.tabId] == nil { return false }
        #endif
        if tab.newTabPlaceholder == true, pages[entry.tabId] == nil, !placeholderPagesAllowed.contains(entry.tabId),
          state.settings.string("newTabOpens") != "commandBar" {
          deferPlaceholderPage(entry.tabId)
          return false
        }
        return entry.shown != .none || pages[entry.tabId] != nil || NativeProfileLoading.isLoaded(state.engineProfile(tab.profileId))
      }
    let freshIds = Set(fresh.map(\.tabId))
    let absentIds = Set(closing.values.flatMap { $0.restoration.absentTabIds })
    let presentIds = Set(absentIds.filter { state.tabs[$0] != nil })
    let unloadedIds = Set(presentIds.filter { state.tabs[$0]?.unloaded == true })
    for (windowId, hold) in closing {
      let restored = hold.restoration.restored(presentTabIds: presentIds, freshTabIds: freshIds, unloadedTabIds: unloadedIds)
      if state.windows[windowId] != nil || hold.window == nil || restored { end(windowId, hold) }
    }
    let held = Set(closing.values.flatMap { $0.tabs.map(\.tabId) })
    let parked = parkAwaitingShell(state, freshIds: freshIds, held: held)
    wanted = fresh + parked + closing.sorted { $0.key < $1.key }.flatMap { $0.value.tabs.filter { !freshIds.contains($0.tabId) } }
    warm = Set(fresh.filter(\.warm).map(\.tabId))
    for page in pages.values { page.setWarm(warm.contains(page.tabId), neighbour: Self.neighbour(state, page.tabId)) }
    for entry in pages.values { follow(entry) }
    pool.update(wanted.map { identified($0, in: state) })
    followCardPages()
  }

  func allowPlaceholderPage(_ tabId: String) {
    guard placeholderPagesDue.contains(tabId), placeholderPagesAllowed.insert(tabId).inserted else { return }
    refresh()
  }

  private func deferPlaceholderPage(_ tabId: String) {
    guard placeholderPagesDue.insert(tabId).inserted else { return }
    placeholderPagesDue = placeholderPagesDue.filter { state?.tabs[$0] != nil }
    placeholderPagesAllowed = placeholderPagesAllowed.filter { state?.tabs[$0] != nil }
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.placeholderPageDelay) { [weak self] in
      MainActor.assumeIsolated { self?.allowPlaceholderPage(tabId) }
    }
  }

  static let placeholderPageDelay: TimeInterval = 0.5

  private func parkAwaitingShell(_ state: BrowserState, freshIds: Set<String>, held: Set<String>) -> [TabViewWanted] {
    guard Self.available else { return [] }
    let awaiting = Set(state.windows.keys).subtracting(shellWindows).filter { NativeWindowShell.enabled && NativeWindowShell.isBrowserWindow($0) }
    let moving = TabViewWanted.from(state, windows: awaiting, isInternal: Self.isInternal, frozen: { _ in false })
      .filter { pages[$0.tabId] != nil && !freshIds.contains($0.tabId) && !held.contains($0.tabId) }
    let now = Date()
    let parked = park.park(moving, now: now)
    if let due = park.nextExpiry(after: now), parkCheckDue.map({ due < $0 }) ?? true {
      parkCheckDue = due
      DispatchQueue.main.asyncAfter(deadline: .now() + due.timeIntervalSince(now) + 0.05) { [weak self] in
        MainActor.assumeIsolated {
          guard let self else { return }
          if self.parkCheckDue == due { self.parkCheckDue = nil }
          self.refresh()
        }
      }
    }
    return parked
  }

  private func holdUntilClosed(_ windowId: String, in state: BrowserState) {
    guard closing[windowId] == nil else { return }
    let tabs = wanted.filter { $0.windowId == windowId }
    let window = shellNSWindows.object(forKey: windowId as NSString) ?? tabs.lazy.compactMap({ self.pages[$0.tabId]?.page.view.window }).first
    guard let window else { return }
    let hold = ClosingWindow(tabs: tabs.map { TabViewWanted(tabId: $0.tabId, windowId: $0.windowId, shown: $0.shown, profileId: $0.profileId) },
      restoration: TabViewCloseHold(tabIds: Set(tabs.map(\.tabId)), presentTabIds: Set(state.tabs.keys)), window: window)
    hold.observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) {
      [weak self, weak hold] _ in
      MainActor.assumeIsolated {
        guard let self, let hold else { return }
        self.release(windowId, hold)
      }
    }
    closing[windowId] = hold
  }

  private func release(_ windowId: String, _ hold: ClosingWindow) {
    guard closing[windowId] === hold else { return }
    end(windowId, hold)
    refresh()
  }

  private func end(_ windowId: String, _ hold: ClosingWindow) {
    closing[windowId] = nil
    if let observer = hold.observer { NotificationCenter.default.removeObserver(observer) }
    hold.observer = nil
  }

  func stillWants(_ view: NSView) -> Bool {
    guard let tabId = pages.first(where: { $0.value.page.view === view })?.key, let store = NativeStoreHandle.store else { return true }
    let state = store.state
    guard let tab = state.tabs[tabId] else { return false }
    return state.windows[tab.windowId] != nil
  }

  #if DEBUG
  func devPageIds() -> [String] { pages.keys.sorted() }
  #endif

  func livePages(runtimeID: UUID? = nil) -> [[String: Any]] {
    guard let issuer = PageIssuer.shared else { return [] }
    return issuer.store.sequence {
      pages.keys.sorted().compactMap { tabId in
        guard let entry = pages[tabId], let binding = entry.token.binding,
          issuer.ensurePageEstablished(binding), issuer.isCurrent(binding),
          let facts = issuer.store.pageFacts(tabId) else { return nil }
        if let runtimeID { issuer.noteDelivery(binding, runtimeID: runtimeID) }
        let ready: Any
        if let value = facts.ready {
          var result: [String: Any] = ["browserId": value.browserId]
          if let tabId = value.tabId { result["tabId"] = tabId }
          ready = result
        } else { ready = NSNull() }
        let navigation = binding.navigation?.object.map { report in
          var report = report
          if let crashed = issuer.runtimeState(tabId: tabId)?.crashed { report["rendererCrashed"] = .bool(crashed) }
          return JSONValue.object(report)
        }
        return ["tabId": tabId, "engine": entry.page.spec.engine, "ready": ready,
          "navigation": PageValue(json: navigation ?? .null).foundation, "generation": binding.sessionGeneration,
          "sessionGeneration": binding.sessionGeneration, "registrationGeneration": binding.registrationGeneration,
          "contextRevision": binding.context.contextRevision]
      }
    }
  }

  func devClosingWindows() -> [String: Int] {
    closing.mapValues { $0.window?.windowNumber ?? -1 }
  }

  func followCardPages() {
    guard let state else { return }
    var seen: Set<String> = []
    for windowId in NativeWindowShell.activeWindowIds {
      guard !NativeWindowShell.nativeLayoutActive(windowId), let shell = NativeWindowShell.host(windowId)?.shell,
        !shell.ownsPaneSlots, let window = state.windows[windowId] else { continue }
      seen.insert(windowId)
      let active = window.activeTabIds[window.profileId]
      let slot = active.flatMap { PaneOverlays.shared.container(windowId: windowId, tabId: $0, layer: .native)?.superview }
      if cardPageFollows[windowId]?.slot !== slot {
        if let old = cardPageFollows.removeValue(forKey: windowId) { NotificationCenter.default.removeObserver(old.observer) }
        if let slot {
          slot.postsFrameChangedNotifications = true
          let observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: slot, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.followCardPages() }
          }
          cardPageFollows[windowId] = (slot, observer)
        }
      }
      shell.cardPageFrame = slot.flatMap {
        guard $0.superview != nil else { return nil }
        var frame = $0.convert($0.bounds, to: shell.card)
        if let active {
          frame.size.height += AutoHideHost.viewportExtra(windowId: windowId, tabId: active) * (1 - shell.railFraction)
        }
        return frame
      }
    }
    for (windowId, follow) in cardPageFollows where !seen.contains(windowId) {
      NotificationCenter.default.removeObserver(follow.observer)
      cardPageFollows[windowId] = nil
    }
  }

  private func identified(_ entry: TabViewWanted, in state: BrowserState) -> TabViewWanted {
    guard let store = NativeStoreHandle.store, let tab = state.tabs[entry.tabId] else { return entry }
    var entry = entry
    entry.identity = "\(store.pageEngine(tab.id, in: state))|\(state.engineProfile(tab.profileId))"
    return entry
  }

  private func makePage(_ tabId: String, _ windowId: String) -> TabPoolPage? {
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("makePage", "\(windowId) \(tabId)")
    defer { LayoutTrace.end(trace) }
    #endif
    guard let issuer = PageIssuer.shared else { return nil }
    return issuer.store.sequence {
      let state = issuer.store.state
      guard let tab = state.tabs[tabId], tab.unloaded != true, (tab.pageIn ?? "").isEmpty,
        state.windows[tab.windowId] != nil else { return nil }
      let profile = state.engineProfile(tab.profileId)
      guard NativeProfileLoading.isLoaded(profile) || wanted.contains(where: { $0.tabId == tabId && $0.shown != .none }) else { return nil }
      let peek = state.peeks[windowId]
      let opensNewTabPage: Bool = tab.url.isEmpty && (tab.adoptId ?? "").isEmpty
      let blankNavigation: Bool = tab.navigation?.url == "about:blank" && tab.navigation?.userInitiated != true
      let startsBlank: Bool = opensNewTabPage && blankNavigation
      let blankSeq: Int? = startsBlank ? tab.navigation.flatMap { Int(exactly: $0.seq) } : nil
      let kept = issuer.store.forwardOverlay(tabId)
      let url: String? = startsBlank ? nil : kept?.url ?? tab.navigation?.url ?? (tab.adoptId != nil ? tab.url : nil)
      let spec = PooledPageSpec(
        engine: issuer.store.pageEngine(tabId, in: state), profile: state.engineProfile(tab.profileId), url: url.map(toEngineUrl),
        adoptId: tab.adoptId, temporarySource: peek?.tabId == tabId ? peek?.sourceId : nil, startsHidden: opensNewTabPage)
      let token = PoolPageToken()
      var initialNavigation = Self.navigation(tab.navigation)
      if let kept { initialNavigation?.url = kept.url }
      token.execution = PageExecutionMemory(initial: initialNavigation, revision: issuer.store.pageNavigationRevision(tabId))
      let context = issuer.initialContext(for: tab)
      guard let engine = PageEngine(rawValue: spec.engine),
        let binding = issuer.attach(tabId: tabId, engine: engine, host: .pooled, owner: token,
          nativeProtection: true, context: context, executedNavigationSeq: blankSeq,
          onCreated: { [weak self] binding, reestablished in
            guard let self else { return }
            var payload: [String: Any] = ["engine": binding.engine.rawValue, "generation": binding.sessionGeneration,
              "reestablished": reestablished, "seq": binding.executedNavigationSeq ?? -1, "url": spec.url ?? ""]
            payload["tabId"] = tabId
            self.emitEvent(binding, name: "onPageCreated", payload: payload)
          }, onNeedsFollow: { [weak self] binding in self?.scheduleFollow(binding) },
          onTransfer: { [weak token] in
            guard let page = token?.page else { return }
            PageCalls.prepareHostTransfer(page.view, tabId: tabId, engine: spec.engine, profile: profile)
          }, perform: { [weak token] command, finish in
            guard let token, let page = token.page else { return finish(.failure(.noPage(tabId))) }
            if case .loadUrl(let url, let userInitiated) = command {
              let current = token.binding.flatMap { binding in
                (try? issuer.store.pageHostSnapshotInScope(tabId, generation: binding.sessionGeneration))?.state.tabs[tabId]?.navigation
              }
              token.execution.stage(navigation: Self.navigation(current), url: toAppUrl(url), userInitiated: userInitiated,
                revision: issuer.store.pageNavigationRevision(tabId))
            }
            var engineArguments = command.arguments.map(\.foundation)
            if case .loadUrl(let url, _) = command { engineArguments[0] = toEngineUrl(url) }
            defer { token.execution.finishStaging() }
            PageCalls.run(page.view, command.method, engineArguments, resolve: { value in
              do { finish(.success(try PageValue(any: value))) }
              catch { finish(.failure(.invalidValue)) }
            }, reject: { code, message in finish(.failure(.failed("\(code): \(message)"))) })
          }) else { return nil }
      PageCalls.admitHostTransfer(tabId, engine: spec.engine, profile: profile)
      token.binding = binding
      making = token
      defer { if making === token { making = nil } }
      let page = PooledPage(tabId: tabId, spec: spec) { [weak self, weak token] name, payload in
        guard let self, let token else { return }
        token.page?.notePresentationEvent(name, payload: payload)
        _ = self.reportEvent(tabId, token: token, name: name, payload: payload)
      }
      let storage = NativePageOpens.storageProvider(for: binding, issuer: issuer)
      (page.view as? SolaraCoreWebView)?.takePinnedLinkStorage = storage
      token.page = page
      if let given = props[tabId] { page.apply(given) }
      let entry = PoolPage(page: page, token: token) { [weak self, weak token] in
        guard let token else { return }
        if let binding = token.binding {
          issuer.retire(binding)
        }
        guard let self, self.pages[tabId]?.token === token else { return }
  #if DEBUG && SOLARA_PROBES
        if self.probeWatch == tabId { self.probeGone += 1 }
  #endif
        self.pages[tabId] = nil
        issuer.afterIngress { [weak self] in
          self?.emitEvent(binding, name: "onPageGone", payload: [:])
        }
      }
      entry.setWarm(warm.contains(tabId), neighbour: Self.neighbour(state, tabId))
  #if DEBUG && SOLARA_PROBES
      if probeWatch == tabId { probeCreated += 1 }
  #endif
      pages[tabId] = entry
      follow(entry)
      #if DEBUG && SOLARA_PROBES
      if replaceNextPeekURL, peek?.tabId == tabId, let url = spec.url, let web = page.view as? SolaraCoreWebView {
        replaceNextPeekURL = false
        web.loadURL(url + "?replacement", userInitiated: true)
      }
      #endif
      return entry
    }
  }

  @discardableResult
  private func reportEvent(_ tabId: String, token: PoolPageToken, name: String, payload: [String: Any]) -> Bool {
    guard let issuer = PageIssuer.shared, let binding = token.binding else { return false }
    return issuer.store.sequence {
      guard pages[tabId]?.token === token || making === token else { issuer.lostEvent(binding, name: name); return false }
      if issuer.store.state.tabs[tabId] == nil {
        issuer.lostEvent(binding, name: name)
        guard PageNativeReport.names.contains(name),
          let data = try? JSONSerialization.data(withJSONObject: payload), let value = try? JSONValue.parse(data),
          var report = PageNativeReport.report(name: name, payload: value)?.object else { return false }
        report["generation"] = .string(binding.sessionGeneration)
        issuer.store.enqueuePageReport(id: tabId, report: .object(report))
        issuer.store.sequence {}
        return true
      }
      guard issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else {
        issuer.lostEvent(binding, name: name)
        return false
      }
      if name == "onPagePhysical" {
        guard let page = payload["page"] as? NSView else { issuer.lostEvent(binding, name: name); return false }
        issuer.associateNativePage(binding, page: page, loadId: (payload["loadId"] as? String).flatMap(UUID.init(uuidString:)),
          replayComplete: payload["replayComplete"] as? Bool == true)
        return true
      }
      if name == "onPageConstructorCaptured" {
        guard let rawURL = payload["url"] as? String else { return false }
        token.execution.constructorCaptured(url: toAppUrl(rawURL))
        return true
      }
      if name == "onPageRequestAccepted" {
        guard let rawURL = payload["url"] as? String else { return false }
        token.execution.accepted(url: toAppUrl(rawURL))
        return true
      }
      if name == "onPageExecution" {
        guard let rawURL = payload["url"] as? String else { return false }
        let execution = token.execution.execution(url: toAppUrl(rawURL), constructor: payload["constructor"] as? Bool == true)
        issuer.noteExecuted(binding, execution: execution, loadId: (payload["loadId"] as? String).flatMap(UUID.init(uuidString:)), retry: payload["retry"] as? Bool == true)
        return true
      }
      let sequence: Int
      switch issuer.pooledEvent(binding, name: name, payload: payload) {
      case .consumed: return true
      case .failed: return false
      case .reserved(let eventSeq): sequence = eventSeq
      }
      if name == "onFavicon", let source = payload["url"] as? String, let page = token.page,
        let tab = issuer.store.state.tabs[tabId], !tab.url.isEmpty, tab.favicon == source {
        let state = issuer.store.state
        let profile = state.engineProfile(tab.profileId)
        let dark = NativeLayoutAppearance(state: state, profileId: tab.profileId, incognito: Ids.isIncognitoProfile(tab.profileId)).dark
        issuer.afterIngress { [weak page] in
          Task { @MainActor [weak page] in
            guard page != nil, issuer.isCurrent(binding),
              let current = issuer.store.displayState.tabs[tabId], current.profileId == tab.profileId,
              current.url == tab.url, current.favicon == source else { return }
            await NativeHistoryCatalog.catalog.favicons?.notePageIcon(page: tab.url, source: source, engineProfile: profile, dark: dark, profileId: tab.profileId) { [weak page] in
              await withCheckedContinuation { continuation in
                guard let page else { return continuation.resume(returning: nil) }
                PageCalls.run(page.view, "downloadFavicon", [source], resolve: { result in
                  let uri = (result as? [String: Any])?["uri"] as? String
                  let png = uri?.split(separator: ",", maxSplits: 1).last
                  continuation.resume(returning: png.flatMap { Data(base64Encoded: String($0)) })
                }, reject: { _, _ in continuation.resume(returning: nil) })
              }
            }
          }
        }
      }
      issuer.afterIngress { [weak self] in self?.emitEvent(binding, name: name, payload: payload, eventSeq: sequence) }
      return true
    }
  }

  private func emitEvent(_ binding: PageHostBinding, name: String, payload: [String: Any], eventSeq: Int? = nil) {
    guard name == "onPageGone" || PageIssuer.shared?.isCurrent(binding) == true else { return }
    var payload = payload
    if name == "onNavigationChange", let eventSeq {
      guard let crashed = PageIssuer.shared?.navigationPresentationCrashed(binding, eventSeq: eventSeq) else { return }
      payload["rendererCrashed"] = crashed
    }
    if PageIssuer.pooledGuestNeedsEvent(name) {
      var envelope: [String: Any] = ["tabId": binding.tabId, "payload": payload,
        "sessionGeneration": binding.sessionGeneration, "registrationGeneration": binding.registrationGeneration,
        "contextRevision": binding.context.contextRevision]
      if let eventSeq { envelope["eventSeq"] = eventSeq }
      if let emit {
        PageIssuer.shared?.noteDelivery(binding, runtimeID: emit(name, envelope), eventName: name)
      }
    }
    pageEventObservers.forEach { $0(binding.tabId, name, payload) }
  }

  private func follow(_ entry: PoolPage) {
    guard let issuer = PageIssuer.shared, let binding = entry.token.binding,
      !following.contains(entry.tabId), !closing.values.contains(where: { $0.tabs.contains { $0.tabId == entry.tabId } }) else { return }
    following.insert(entry.tabId)
    defer { following.remove(entry.tabId) }
    _ = issuer.follow(binding)
  }

  private func scheduleFollow(_ binding: PageHostBinding) {
    let identity = binding.identity
    guard scheduledFollows.insert(identity).inserted else { return }
    DispatchQueue.main.async { [weak self, weak binding] in
      guard let self else { return }
      self.scheduledFollows.remove(identity)
      guard let binding, let entry = self.pages[binding.tabId], entry.token.binding === binding else { return }
      self.follow(entry)
    }
  }

  private static func navigation(_ value: SolaraModel.Navigation?) -> TabNavigationRequest? {
    guard let value, let sequence = Int(exactly: value.seq) else { return nil }
    return TabNavigationRequest(seq: sequence, url: toAppUrl(value.url), userInitiated: value.userInitiated ?? false)
  }

  static func neighbour(_ state: BrowserState, _ tabId: String) -> Bool {
    guard let tab = state.tabs[tabId], let window = state.windows[tab.windowId] else { return false }
    return window.profileId != tab.profileId
  }

  static func isInternal(_ tab: Tab) -> Bool { InternalPageDestination(tab: tab) != nil }
}

@MainActor
final class ClosingWindow {
  let tabs: [TabViewWanted]
  let restoration: TabViewCloseHold
  weak var window: NSWindow?
  var observer: NSObjectProtocol?

  init(tabs: [TabViewWanted], restoration: TabViewCloseHold, window: NSWindow) {
    self.tabs = tabs
    self.restoration = restoration
    self.window = window
  }
}

@MainActor
final class PoolPageToken {
  var binding: PageHostBinding?
  var execution = PageExecutionMemory(initial: nil)
  weak var page: PooledPage?
}

@MainActor
final class PoolPage: TabPoolPage {
  let page: PooledPage
  let token: PoolPageToken
  var tabId: String { page.tabId }
  private var shown = false
  private var warm = false
  private var neighbour = false
  private let onRetire: () -> Void

  init(page: PooledPage, token: PoolPageToken, onRetire: @escaping () -> Void) {
    self.page = page
    self.token = token
    self.onRetire = onRetire
  }

  var view: NSView { page.view }

  func setShown(_ shown: Bool) {
    self.shown = shown
    apply()
  }

  func setWarm(_ warm: Bool, neighbour: Bool) {
    self.warm = warm
    self.neighbour = warm && neighbour
    apply()
  }

  func focus() {
    guard let issuer = PageIssuer.shared, let binding = token.binding else { return }
    issuer.issue(tabId: tabId, identity: binding.identity, command: .focus) { _ in }
  }

  func retire() {
    onRetire()
    page.retire()
  }

  var holdsUntilDrawn: Bool { page.holdsUntilDrawn }

  func hold(_ held: Bool) { page.setHeld(held) }

  func setWaitingForFrame(_ waiting: Bool) { page.setFrameFill(waiting ? TabFrameFill() : nil) }

  func prepareToShow() {
    setShown(true)
    page.flushPainting()
  }

  func whenDrawn(returningFromNewTabIn windowId: String?, _ done: @escaping @MainActor (_ drawn: Bool) -> Void) {
    guard let issuer = PageIssuer.shared, let document = issuer.documentStamp(tabId: tabId) else { done(false); return }
    let tabId = tabId
    page.whenDrawn(returningFromNewTab: windowId != nil) { drawn in
      if let windowId, issuer.store.state.activeTabId(windowId) != tabId { return done(false) }
      done(drawn && !NativeStoreHandle.frozen && PageIssuer.shared === issuer && issuer.documentStamp(tabId: tabId) == document)
    }
  }

  private func apply() {
    guard let issuer = PageIssuer.shared, let binding = token.binding else { return }
    issuer.store.sequence {
      guard issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else { return }
      page.setShown(shown, warm: warm && !shown, neighbour: neighbour && !shown)
    }
  }
}

final class TabPoolCommits: @unchecked Sendable {
  weak var host: TabPoolHost?
  private let lock = NSLock()
  private var latest: BrowserState?
  private var scheduled = false

  func receive(_ state: BrowserState) {
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.event("poolEnqueue")
    #endif
    let schedule = lock.withLock { () -> Bool in
      latest = state
      if scheduled { return false }
      scheduled = true
      return true
    }
    guard schedule else { return }
    DispatchQueue.main.async { [self] in
      let next = lock.withLock { () -> BrowserState? in
        scheduled = false
        defer { latest = nil }
        return latest
      }
      guard let next else { return }
      MainActor.assumeIsolated { host?.receive(next) }
    }
  }
}

#if SOLARA_PROBES
@MainActor
public enum TabPoolRead {
  public static var available: Bool { TabPoolHost.available }

  public static var started: Bool { TabPoolHost.shared.started }

  public static func live(_ tabId: String) -> Bool? {
    guard TabPoolHost.available else { return nil }
    return TabPoolHost.shared.pageView(tabId) != nil
  }
}
#endif
