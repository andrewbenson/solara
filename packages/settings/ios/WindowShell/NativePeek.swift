import AppKit
#if !SOLARA_NATIVE_ONLY
import ExpoModulesCore
#endif
import SolaraCore
import SolaraEngine
import SolaraShaders
import Foundation
import SolaraShell
import SolaraUI
import SolaraModel
import SolaraStore
import WebKit

@MainActor
enum NativePeek {
  private static var started = false
  private static var hosts: [String: PeekHost] = [:]
  #if !SOLARA_NATIVE_ONLY
  private static let inlineSlots = NSHashTable<InlinePeekSlotView>.weakObjects()
  #endif
  private static weak var inlineStore: Store?
  #if !SOLARA_NATIVE_ONLY
  private static var inlineSubscription: Int?
  private static var fullscreen: [String: PageIdentity] = [:]
  #endif

  private struct Load {
    let tabId: String
    let identity: PageIdentity
    var insecure: Bool?
    var loading = false
    var loaded = false
  }

  private static var loads: [String: Load] = [:]

  static func progressChanged(tabId: String, store: Store) {
    guard let tab = store.state.tabs[tabId], store.state.peeks[tab.windowId]?.tabId == tabId else { return }
    NativeWindowShell.host(tab.windowId)?.scheduleLayoutProjection()
    #if !SOLARA_NATIVE_ONLY
    refreshInline(windowId: tab.windowId)
    #endif
  }

  static func start() {
    guard !started else { return }
    started = true
    WindowMagnify.install()
    WindowMagnify.nativeTarget = { window, hit in
      hosts.values.first(where: { $0.view.window === window && $0.view.containsPinchTarget(hit) })?.pinch()
    }
    _ = NotificationCenter.default.addObserver(forName: FaviconLibrary.didInvalidate, object: nil, queue: nil) { _ in
      Task { @MainActor in
        for host in hosts.values { host.updateFavicon(refresh: true) }
      }
    }
    _ = NativeStoreHandle.subscribeLifecycle { bindInlineStore() }
    bindInlineStore()
    #if !SOLARA_NATIVE_ONLY
    PageIssuer.lifecycleObservers.append { issuer, binding, name, payload in
      guard name == "onFullscreen" || name == "onPagePhysicalReplaced" || name == "onCrashed" || name == "onDiscarded",
        WorkspaceWrites.store === issuer.store, let id = issuer.store.state.tabs[binding.tabId]?.windowId else { return }
      if name == "onFullscreen", payload["fullscreen"]?.bool == true { fullscreen[id] = binding.identity }
      else if fullscreen[id] == binding.identity { fullscreen[id] = nil }
      issuer.afterIngress { refreshInline(windowId: id) }
    }
    #endif
    PageIssuer.lifecycleObservers.append { issuer, binding, name, payload in
      guard ["onNavigationChange", "onSecurity", "onLoadError"].contains(name),
        NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === issuer.store,
        let tab = issuer.store.state.tabs[binding.tabId],
        issuer.store.state.peeks[tab.windowId]?.tabId == tab.id else { return }
      let windowId = tab.windowId
      var load = loads[windowId].flatMap { $0.identity == binding.identity ? $0 : nil } ?? Load(tabId: tab.id, identity: binding.identity)
      switch name {
      case "onSecurity":
        load.insecure = ["warning", "dangerous"].contains(payload["chromium"]?.string ?? "")
      default:
        if issuer.store.state.live[tab.id]?.isLoading == true {
          load.loading = true
        } else if load.loading, !load.loaded {
          load.loaded = true
          if !issuer.store.memory.isDismissingPeek(windowId) { ShellHaptics.tick() }
        }
      }
      loads[windowId] = load
      issuer.afterIngress {
        NativeWindowShell.host(windowId)?.scheduleLayoutProjection()
        #if !SOLARA_NATIVE_ONLY
        refreshInline(windowId: windowId)
        #endif
      }
    }
    _ = PageRegistry.shared.observe { event in
      guard case .retired(let registration) = event,
        let window = loads.first(where: {
          $0.value.tabId == registration.tabID && $0.value.identity.registrationGeneration == registration.registrationGeneration
        })?.key else { return }
      loads[window] = nil
    }
    PageIssuer.consumePeekEscape = { issuer, binding in
      let state = issuer.store.state
      guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === issuer.store,
        let tab = state.tabs[binding.tabId], let peek = state.peeks[tab.windowId],
        peek.tabId == tab.id || peek.sourceId == tab.id, state.find[tab.id]?.json["open"]?.bool != true,
        state.windowUi[tab.windowId]?.panelOpen != true, NativeSelectionTools.popoverSnapshot()[tab.id] == nil else { return false }
      guard let source = PageOpenSource(state: state, memory: issuer.store.memory, tabId: tab.id),
        let current = NativeSelectionTools.rendererCommandScope(issuer, binding, source: source, escape: true, allowPeek: true) else { return true }
      let host = hosts[tab.windowId]
      let scope = host?.receipt()
      let folder = NativeTileFolders.openRevision(in: tab.windowId)
      issuer.afterIngress {
        guard current() else { return }
        if folder != nil { _ = NativeTileFolders.close(in: tab.windowId) }
        else if let host, let scope, scope.isCurrent(host) { host.dismiss(scope) }
      }
      return true
    }
  }

  private static func bindInlineStore() {
    let next = WorkspaceWrites.store
    guard inlineStore !== next else { return }
    #if !SOLARA_NATIVE_ONLY
    if let inlineSubscription { inlineStore?.unsubscribe(inlineSubscription) }
    #endif
    inlineStore = next
    for host in Array(hosts.values) where host.store !== next || host.ownership != NativeStoreHandle.ownershipGeneration {
      end(host)
    }
    #if !SOLARA_NATIVE_ONLY
    inlineSubscription = next?.subscribe { commit in
      let changes = commit.changes
      guard !changes.tabs.isEmpty || !changes.windows.isEmpty || !changes.peeks.isEmpty
        || ThemeScopeProjection.mayChange(changes) else { return }
      Task { @MainActor in refreshInlineSlots() }
    }
    refreshInlineSlots()
    #endif
  }

  #if !SOLARA_NATIVE_ONLY
  private static func refreshInlineSlots() {
    for id in Set(inlineSlots.allObjects.compactMap(\.windowId)) { refreshInline(windowId: id) }
  }

  static func attachInline(_ slot: InlinePeekSlotView) {
    guard slot.windowId != nil, slot.window != nil else { return }
    inlineSlots.add(slot)
    slot.refresh()
  }

  static func detachInline(_ slot: InlinePeekSlotView, windowId: String?) {
    inlineSlots.remove(slot)
    guard let windowId, let host = hosts[windowId], host.inline === slot else { return }
    if !host.completeDismissalForRemount() { end(host) }
    refreshInline(windowId: windowId)
  }

  static func refreshInline(windowId: String) {
    guard let window = WindowHost.window(id: windowId), let content = window.contentView else { return }
    let candidates = inlineSlots.allObjects.filter {
      $0.windowId == windowId && $0.isReady && $0.window === window && $0.isDescendant(of: content)
        && !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty
    }
    let slot = hosts[windowId]?.inline.flatMap { current in candidates.first { $0 === current } }
      ?? candidates.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    guard let slot else { return }
    guard let store = WorkspaceWrites.store else {
      if hosts[windowId]?.inline === slot { hosts.removeValue(forKey: windowId)?.end() }
      return
    }
    let state = store.state
    let full = fullscreen[windowId].flatMap { identity in
      PageIssuer.shared?.binding(identity: identity).map { _ in identity.tabId }
    }
    let frame = slot.convert(slot.bounds, to: window.contentView)
    let y = window.contentView?.isFlipped == true ? frame.minY : (window.contentView?.bounds.height ?? 0) - frame.maxY
    let card = CGRect(x: frame.minX, y: y, width: frame.width, height: frame.height)
    present(state, store: store, windowId: windowId, shell: nil, inline: slot, card: card, fullscreenTabId: full)
    if let full, let host = hosts[windowId], host.inline === slot, let scope = host.receipt(), scope.peek.tabId != full {
      host.dismiss(scope)
    }
  }
  #endif

  static func install(_ state: BrowserState, shell: WindowShellView, fullscreenTabId: String?) {
    guard TabPoolHost.available, let store = WorkspaceWrites.store, shell.window != nil else { return }
    present(state, store: store, windowId: shell.windowId, shell: shell, inline: nil,
      card: shell.railFraction > 0 ? shell.frames.page : shell.frames.card, fullscreenTabId: fullscreenTabId)
  }

  private static func present(_ state: BrowserState, store: Store, windowId: String, shell: WindowShellView?,
    inline: (any InlinePeekSlot)?, card: CGRect, fullscreenTabId: String?) {
    let peek = state.peeks[windowId]
    guard store.state.peeks[windowId]?.tabId == peek?.tabId else { return }
    if loads[windowId]?.tabId != peek?.tabId { loads[windowId] = nil }
    let existing = hosts[windowId]
    let sameMount = existing?.shell === shell && existing?.inline === inline && existing?.store === store
      && existing?.ownership == NativeStoreHandle.ownershipGeneration
    guard let peek, let window = state.windows[windowId], !card.isEmpty else {
      if let existing, sameMount, existing.promotion != nil { return }
      if let existing, sameMount || existing.store !== store {
        hosts[windowId] = nil
        existing.end(restoringSourceFocus: sameMount)
      }
      return
    }
    let look = NativeLayoutAppearance(state: state, profileId: window.profileId, incognito: window.incognito)
    let load = loads[windowId]
    guard let next = PeekState.native(state: state, windowId: windowId, card: card, tokens: look.tokens, dark: look.dark,
      fullscreen: peek.tabId == fullscreenTabId, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
      progress: PageIssuer.shared?.runtimeState(tabId: peek.tabId)?.loadProgress, insecure: load?.insecure) else { return }
    let host: PeekHost
    if let existing, sameMount, existing.peek.tabId == peek.tabId, existing.peek.sourceId == peek.sourceId {
      host = existing
    } else {
      if let existing, existing.inline != nil, existing.completeDismissalForRemount() { return }
      existing?.end()
      host = PeekHost(store: store, windowId: windowId, peek: peek, shell: shell, inline: inline)
      hosts[windowId] = host
    }
    host.apply(next, covered: fullscreenTabId != nil && peek.tabId != fullscreenTabId)
  }

  static func windowEnded(_ windowId: String, shell: WindowShellView) {
    if let host = hosts[windowId] {
      guard host.shell === shell else { return }
      end(host)
    }
    loads[windowId] = nil
    #if !SOLARA_NATIVE_ONLY
    fullscreen[windowId] = nil
    #endif
  }

  static func backdropChanged(_ windowId: String) { hosts[windowId]?.refreshBackdrop() }

  @discardableResult
  static func action(_ windowId: String, tabId: String, action: String) -> Bool {
    guard let store = WorkspaceWrites.store, WindowHost.workspaceActivationEpoch != nil,
      !store.memory.closingWindows.contains(windowId),
      let peek = store.state.peeks[windowId], peek.tabId == tabId else { return false }
    if action == "closeFind" {
      guard store.state.find[tabId]?.json["open"]?.bool == true else { return false }
      _ = try? store.dispatch(Command("setFind", [.string(tabId), ["open": false, "count": .null, "active": 0]]), origin: .native)
      NativeWorkspaceCommands.restoreContentFocus(windowId: windowId, store: store, tabId: tabId, stopFinding: true)
      return true
    }
    guard let host = hosts[windowId], let scope = host.receipt(), scope.peek.tabId == tabId else { return false }
    switch action {
    case "dismiss": return host.dismiss(scope)
    case "expand": return host.expand(scope)
    case "split": return host.promote(scope, split: true)
    default: return false
    }
  }

  fileprivate static func current(_ host: PeekHost) -> Bool { hosts[host.windowId] === host }

  fileprivate static func end(_ host: PeekHost) {
    guard current(host) else { return }
    hosts[host.windowId] = nil
    host.end()
  }

  static func anchors(_ windowId: String) -> [String: CGRect] {
    guard let host = hosts[windowId], let shell = host.shell ?? NativeWindowShell.host(windowId)?.shell,
      host.view.state != nil, let window = host.view.window, shell.window === window else { return [:] }
    host.view.layoutNativeContentIfNeeded()
    return ["peekPage": host.view.pageSlot.convert(host.view.pageSlot.bounds, to: shell)]
  }

  static func paneFrame(_ windowId: String, in shell: WindowShellView) -> CGRect? {
    guard let host = hosts[windowId], host.view.window === shell.window, host.view.superview != nil else { return nil }
    return host.view.convert(host.view.bounds, to: shell)
  }

  static func pagePlacementReady(_ windowId: String, tabId: String?, shell: WindowShellView) -> Bool {
    guard let tabId else { return hosts[windowId]?.view.state == nil || hosts[windowId]?.promotion != nil }
    guard let host = hosts[windowId], host.shell === shell, host.view.state?.tabId == tabId,
      shell.view(in: .peek) === host.view, !host.view.needsLayout else { return false }
    return TabSlots.shared.container(for: .peek(windowId)) === host.view.pageSlot
  }

  #if !SOLARA_NATIVE_ONLY
  #if DEBUG
  static func devRemountDismissingInline(_ windowId: String) -> Bool {
    guard let host = hosts[windowId], let slot = host.inline, let parent = slot.superview,
      let scope = host.receipt(), host.dismiss(scope) else { return false }
    slot.removeFromSuperview()
    parent.addSubview(slot)
    return true
  }
  #endif
  #endif

  static func sample(_ windowId: String) -> [String: Any]? {
    guard let host = hosts[windowId], let content = host.view.window?.contentView else { return nil }
    let page = host.view.pageSlot.convert(host.view.pageSlot.bounds, to: content)
    let y = content.isFlipped ? page.minY : content.bounds.height - page.maxY
    return [
      "mounted": host.view.superview != nil,
      "tabId": host.view.state?.tabId ?? NSNull(),
      "slot": TabSlots.shared.container(for: .peek(windowId)) === host.view.pageSlot,
      "backdrop": !host.view.backdropSlot.subviews.isEmpty,
      "page": [page.minX, y, page.width, page.height],
      "fullscreen": host.view.state?.fullscreen ?? false,
      "inline": host.inline != nil,
      "closing": host.isClosing,
      "favicon": host.view.hasResolvedFavicon,
    ]
  }
}

@MainActor
private struct PeekReceipt {
  let peek: Peek
  let epoch: Int
  let sourceIsCurrent: () -> Bool
  let rendererIsCurrent: () -> Bool

  func ownsPeek(_ host: PeekHost, detachingInline: Bool = false) -> Bool {
    let state = host.store.state
    guard host.isCurrent(epoch, detachingInline: detachingInline), sourceIsCurrent(),
      let current = state.peeks[host.windowId] else { return false }
    return current.tabId == peek.tabId && current.sourceId == peek.sourceId && current.sourcePage == peek.sourcePage
      && state.activeTabId(host.windowId) == peek.sourceId
  }

  func isCurrent(_ host: PeekHost) -> Bool { ownsPeek(host) && rendererIsCurrent() }
}

@MainActor
private protocol InlinePeekSlot: NSView {
  func placeGuests(in slot: NSView, peek: Peek, fullscreen: Bool)
  func removeGuests()
  func makeBackdrop() -> NSView?
}

@MainActor
private final class PeekHost {
  let store: Store
  let windowId: String
  let peek: Peek
  let ownership = NativeStoreHandle.ownershipGeneration
  let view = PeekOverlayView(frame: .zero)
  weak var shell: WindowShellView?
  weak var inline: (any InlinePeekSlot)?
  private weak var window: NSWindow?
  private let epoch: Int?
  private let source: PageIdentity?
  private let sourcePlacement: Int
  private let profileId: String?
  private var closing: PeekReceipt?
  private var expanding: PeekReceipt?
  private var faviconRequest: FaviconRequest?
  private var faviconTask: Task<Void, Never>?

  private struct FaviconRequest: Equatable {
    let url: String
    let source: String?
    let profileId: String
    let dark: Bool
  }
  var isClosing: Bool { closing != nil }
  fileprivate var promotion: UUID?

  init(store: Store, windowId: String, peek: Peek, shell: WindowShellView?, inline: (any InlinePeekSlot)?) {
    self.store = store
    self.windowId = windowId
    self.peek = peek
    self.shell = shell
    self.inline = inline
    window = shell?.window ?? inline?.window
    epoch = WindowHost.workspaceActivationEpoch
    source = PageIssuer.shared?.binding(tabId: peek.sourceId)?.identity
    sourcePlacement = store.pagePlacementRevision(peek.sourceId)
    profileId = store.state.windows[windowId]?.profileId
    view.onEvent = { [weak self] event in
      guard let self else { return }
      if case .closed = event {
        guard let closing = self.closing else { return }
        if closing.ownsPeek(self) { self.finishClose() }
        else { self.recoverExit(epoch: closing.epoch) }
        return
      }
      guard let scope = self.receipt() else { return }
      switch event {
      case .dismiss: self.dismiss(scope)
      case .openAsTab: self.expand(scope)
      case .openInSplit: self.promote(scope, split: true)
      case .closed: break
      }
    }
  }

  func isCurrent(_ epoch: Int, detachingInline: Bool = false) -> Bool {
    guard NativePeek.current(self), WorkspaceWrites.store === store, NativeStoreHandle.ownershipGeneration == ownership,
      WindowHost.workspaceActivationEpoch == epoch, let window, WindowHost.window(id: windowId) === window,
      view.window === window || (detachingInline && inline != nil && view.window == nil),
      store.state.windows[windowId]?.profileId == profileId,
      !store.memory.closingWindows.contains(windowId),
      TabSlots.shared.container(for: .peek(windowId)) === view.pageSlot else { return false }
    if let shell { return shell.view(in: .peek) === view }
    return view.superview === inline
  }

  func receipt() -> PeekReceipt? {
    guard let epoch = WindowHost.workspaceActivationEpoch, isCurrent(epoch), let issuer = PageIssuer.shared,
      issuer.store === store, let source = issuer.binding(tabId: peek.sourceId), issuer.isCurrent(source) else { return nil }
    let binding = issuer.binding(tabId: peek.tabId)
    let sourceDocument = source.documentRevision
    let peekEstablishment = binding?.establishmentSerial
    let peekRenderer = binding.flatMap { page(for: $0) }.flatMap(rendererIdentity)
    let identity = binding?.identity
    let peekPlacement = store.pagePlacementRevision(peek.tabId)
    let sourcePlacement = store.pagePlacementRevision(peek.sourceId)
    let receipt = PeekReceipt(peek: peek, epoch: epoch, sourceIsCurrent: { [weak issuer, weak source, weak self] in
      guard let issuer, let source, let self, PageIssuer.shared === issuer,
        issuer.isCurrent(source), source.documentRevision == sourceDocument else { return false }
      return self.store.pagePlacementRevision(self.peek.sourceId) == sourcePlacement
    }, rendererIsCurrent: { [weak issuer, weak self] in
      guard let issuer, let self,
        self.store.pagePlacementRevision(self.peek.tabId) == peekPlacement else { return false }
      let current = issuer.binding(tabId: self.peek.tabId)
      guard current?.identity == identity else { return false }
      guard let current else { return true }
      guard issuer.isCurrent(current), current.establishmentSerial == peekEstablishment,
        let page = self.page(for: current), page.isDescendant(of: self.view.pageSlot) else { return false }
      return peekRenderer == nil || self.rendererIdentity(page) == peekRenderer
    })
    return receipt.isCurrent(self) ? receipt : nil
  }

  private func page(for binding: PageHostBinding) -> NSView? {
    if binding.host == .pooled { return TabPoolHost.shared.pageView(binding.tabId) }
    return binding.owner as? NSView
  }

  func apply(_ next: PeekState, covered: Bool) {
    view.isHidden = covered
    if let epoch = WindowHost.workspaceActivationEpoch {
      if let closing, !closing.ownsPeek(self) { recoverExit(epoch: epoch) }
      if let expanding, !expanding.isCurrent(self) { recoverExit(epoch: epoch) }
    }
    if view.superview == nil {
      if let shell { shell.mount(.peek, view) }
      if let inline { inline.addSubview(view) }
      refreshBackdrop()
    }
    let resized = inline.map { view.frame != $0.bounds } ?? false
    if let inline, resized {
      view.frame = inline.bounds
      view.setBoundsSize(inline.bounds.size)
    }
    let changed = view.state != next
    if changed { view.apply(next) }
    view.layoutNativeContentIfNeeded()
    TabSlots.shared.set(.peek(windowId), container: view.pageSlot)
    inline?.placeGuests(in: view.pageSlot, peek: peek, fullscreen: next.fullscreen)
    updateFavicon()
    if changed { shell?.coverChanged() }
    if inline != nil, changed || resized { NativeWindowShell.host(windowId)?.scheduleLayoutProjection() }
  }

  private func currentFaviconRequest() -> FaviconRequest? {
    guard let epoch, isCurrent(epoch), let next = view.state, !next.insecure,
      store.state.peeks[windowId]?.tabId == peek.tabId, let tab = store.state.tabs[peek.tabId], !tab.url.isEmpty else { return nil }
    return FaviconRequest(url: tab.url, source: tab.favicon, profileId: tab.profileId, dark: next.dark)
  }

  func updateFavicon(refresh: Bool = false) {
    let request = currentFaviconRequest()
    guard request != faviconRequest || (refresh && request != nil) else { return }
    faviconTask?.cancel()
    if request != faviconRequest { view.setFavicon(nil) }
    faviconRequest = request
    guard let request else { return }
    faviconTask = Task { @MainActor [weak self] in
      guard !Task.isCancelled, self?.currentFaviconRequest() == request else { return }
      let image = await NativeHistoryCatalog.favicon(page: request.url, source: request.source,
        profileId: request.profileId, dark: request.dark)
      guard !Task.isCancelled, let self, self.currentFaviconRequest() == request else { return }
      self.view.setFavicon(image)
    }
  }

  func pinch() -> ((NSEvent.Phase, CGFloat) -> Void)? {
    guard let scope = receipt() else { return nil }
    return { [weak self] phase, magnification in
      guard let self, scope.isCurrent(self) else { return }
      self.view.magnify(phase, magnification: magnification)
    }
  }

  @discardableResult
  func dismiss(_ scope: PeekReceipt) -> Bool {
    guard scope.isCurrent(self) else { return false }
    if expanding != nil { return finishClose() }
    guard view.canDismiss,
      (try? store.transact { session in
        session.result = .bool(session.beginPeekDismissal(windowId, tabId: peek.tabId))
      })?.result?.bool == true else { return false }
    closing = scope
    view.close(expectedTabId: peek.tabId)
    return true
  }

  func completeDismissalForRemount() -> Bool {
    guard let closing, closing.ownsPeek(self, detachingInline: true) else { return false }
    return finishClose()
  }

  @discardableResult
  private func finishClose() -> Bool {
    let restore = ownsFocus
    guard (try? store.dispatch(Command("closePeek", [.string(windowId), .string(peek.tabId)]), origin: .native)) != nil,
      store.state.peeks[windowId]?.tabId != peek.tabId else {
      if let closing { recoverExit(epoch: closing.epoch) }
      return false
    }
    if restore { restoreSourceFocus() }
    NativePeek.end(self)
    return true
  }

  @discardableResult
  func expand(_ scope: PeekReceipt) -> Bool {
    guard scope.isCurrent(self), view.canDismiss else { return false }
    expanding = scope
    view.expandToTab(expectedTabId: peek.tabId) { [weak self] accepted in
      guard accepted, let self else { return }
      if !self.promote(scope, split: false) { self.recoverExit(epoch: scope.epoch) }
      self.expanding = nil
    }
    return true
  }

  @discardableResult
  func promote(_ scope: PeekReceipt, split: Bool) -> Bool {
    guard scope.isCurrent(self), promotion == nil, !store.memory.isDismissingPeek(windowId),
      let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: peek.tabId),
      let page = page(for: binding) else { return false }
    if split, (Splits.splitOf(store.state, peek.sourceId)?.tabIds.count ?? 0) >= Splits.maxPanes { return false }
    let focused = ownsFocus
    let renderer = rendererIdentity(page)
    let promotionSource = issuer.binding(tabId: peek.sourceId)?.identity
    let promotionSourcePlacement = store.pagePlacementRevision(peek.sourceId)
    let token = UUID()
    promotion = token
    let commit = try? store.transact { session in
      guard let id = session.peekToTab(windowId, activate: !split, tabId: peek.tabId) else { return }
      if split {
        var options = Session.OpenPaneOptions()
        options.tabId = id
        options.anchorTabId = peek.sourceId
        options.side = "right"
        if session.openSplitPane(windowId, options)["ok"]?.bool != true { session.activate(id) }
      }
      session.result = .string(id)
    }
    guard commit?.result?.string == peek.tabId else {
      promotion = nil
      return false
    }
    if !split { ShellHaptics.tick() }
    let selection = store.workspaceActivationStamp(windowId)
    let placement = store.pagePlacementRevision(peek.tabId)
    let end = ProcessInfo.processInfo.systemUptime + 2
    func accept() {
      guard promotion == token, NativePeek.current(self) else { return }
      let state = store.state
      guard isCurrent(scope.epoch), PageIssuer.shared === issuer, state.peeks[windowId] == nil,
        state.windows[windowId]?.tabIds.contains(peek.tabId) == true, state.tabs[peek.sourceId]?.windowId == windowId,
        store.pagePlacementRevision(peek.tabId) == placement,
        store.pagePlacementRevision(peek.sourceId) == promotionSourcePlacement,
        issuer.binding(tabId: peek.sourceId)?.identity == promotionSource else { return NativePeek.end(self) }
      if let current = issuer.binding(tabId: peek.tabId), issuer.isCurrent(current),
        let destination = self.page(for: current), destination.window === window,
        !destination.isDescendant(of: view.pageSlot), !destination.isHiddenOrHasHiddenAncestor {
        let samePage = binding.host == .pooled ? destination === page
          : renderer != nil && rendererIdentity(destination) == renderer
        let responder = window?.firstResponder
        let canFocus = ownsFocus || responder === window || responder === window?.contentView
        if focused, canFocus, samePage, store.workspaceActivationStamp(windowId) == selection,
          state.activeTabId(windowId) == peek.tabId, state.windowUi[windowId]?.panelOpen != true, shell?.modalShown != true {
          NativeWorkspaceCommands.restoreContentFocus(windowId: windowId, store: store, tabId: peek.tabId)
        }
        NativePeek.end(self)
      } else if ProcessInfo.processInfo.systemUptime < end {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { accept() }
      } else {
        NativePeek.end(self)
      }
    }
    FrameUpdates.flush()
    accept()
    return true
  }

  private enum RendererIdentity: Equatable {
    case chromium(Int32)
    case webKit(ObjectIdentifier)
  }

  private func rendererIdentity(_ view: NSView) -> RendererIdentity? {
    if let web = view as? SolaraCoreWebView, web.browserId > 0 { return .chromium(web.browserId) }
    if let web = view as? WKWebView { return .webKit(ObjectIdentifier(web)) }
    return view.subviews.lazy.compactMap { self.rendererIdentity($0) }.first
  }

  private func recoverExit(epoch: Int) {
    guard isCurrent(epoch), store.state.peeks[windowId]?.tabId == peek.tabId else { return }
    if closing != nil { _ = try? store.transact { $0.cancelPeekDismissal(windowId, tabId: peek.tabId) } }
    closing = nil
    expanding = nil
    view.cancelExit()
  }

  private var ownsFocus: Bool {
    guard let responder = window?.firstResponder as? NSView else { return false }
    return responder === view || responder.isDescendant(of: view)
  }

  private func restoreSourceFocus() {
    guard let epoch, WindowHost.workspaceActivationEpoch == epoch, WorkspaceWrites.store === store,
      NativeStoreHandle.ownershipGeneration == ownership, WindowHost.window(id: windowId) === window,
      store.state.peeks[windowId] == nil, store.state.activeTabId(windowId) == peek.sourceId,
      store.state.windows[windowId]?.profileId == profileId, store.state.windowUi[windowId]?.panelOpen != true,
      !store.memory.closingWindows.contains(windowId), shell?.modalShown != true,
      let source, let issuer = PageIssuer.shared, issuer.store === store, let binding = issuer.binding(identity: source),
      issuer.isCurrent(binding), store.pagePlacementRevision(peek.sourceId) == sourcePlacement,
      page(for: binding)?.window === window else { return }
    NativeWorkspaceCommands.restoreContentFocus(windowId: windowId, store: store, tabId: peek.sourceId)
  }

  func refreshBackdrop() {
    view.backdropSlot.subviews.forEach { $0.removeFromSuperview() }
    guard let backdrop = inline?.makeBackdrop() ?? NativeWindowShell.host(windowId)?.makeBackdrop() else { return }
    backdrop.frame = view.backdropSlot.bounds
    backdrop.autoresizingMask = [.width, .height]
    view.backdropSlot.addSubview(backdrop)
  }

  func end(restoringSourceFocus: Bool = false) {
    if restoringSourceFocus, ownsFocus { restoreSourceFocus() }
    promotion = nil
    if closing != nil, TabSlots.shared.container(for: .peek(windowId)) === view.pageSlot {
      _ = try? store.transact { $0.cancelPeekDismissal(windowId, tabId: peek.tabId) }
    }
    closing = nil
    expanding = nil
    faviconTask?.cancel()
    faviconTask = nil
    faviconRequest = nil
    inline?.removeGuests()
    view.clear()
    TabSlots.shared.remove(.peek(windowId), container: view.pageSlot)
    if let shell, shell.view(in: .peek) === view { shell.mount(.peek, nil) }
    else { view.removeFromSuperview() }
  }
}

#if !SOLARA_NATIVE_ONLY
@MainActor
final class InlinePeekSlotView: ExpoView, InlinePeekSlot {
  let onPlacement = EventDispatcher()
  var windowId: String? {
    didSet {
      guard oldValue != windowId else { return }
      NativePeek.detachInline(self, windowId: oldValue)
      NativePeek.attachInline(self)
    }
  }
  var backdrop = "" {
    didSet { if oldValue != backdrop, let windowId { NativePeek.backdropChanged(windowId) } }
  }
  private weak var pageSlot: NSView?
  private var placement: Placement?
  private(set) var isReady = false

  private struct Placement: Equatable {
    let tabId: String
    let sourceId: String
    let size: NSSize
    let fullscreen: Bool
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { NativePeek.detachInline(self, windowId: windowId) }
    else { NativePeek.attachInline(self) }
  }

  override func setFrameSize(_ size: NSSize) {
    super.setFrameSize(size)
    if bounds.size != size { setBoundsSize(size) }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    refresh()
  }

  override func didUpdateReactSubviews() {
    mountGuests()
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard bounds.contains(local), !isHiddenOrHasHiddenAncestor else { return nil }
    return subviews.reversed().lazy.compactMap { $0.hitTest(local) }.first
  }

  func propsDidUpdate() {
    isReady = true
    refresh()
  }

  func refresh() {
    guard isReady, let windowId else { return }
    if bounds.size != frame.size { setBoundsSize(frame.size) }
    NativePeek.refreshInline(windowId: windowId)
  }

  func placeGuests(in slot: NSView, peek: Peek, fullscreen: Bool) {
    pageSlot = slot
    let next = Placement(tabId: peek.tabId, sourceId: peek.sourceId, size: slot.bounds.size, fullscreen: fullscreen)
    guard next != placement else { return }
    placement = next
    onPlacement(["tabId": next.tabId, "sourceId": next.sourceId, "width": next.size.width, "height": next.size.height, "fullscreen": fullscreen])
  }

  func removeGuests() {
    pageSlot = nil
    guard placement != nil else { return }
    placement = nil
    onPlacement(["tabId": NSNull()])
  }

  private func mountGuests() {
    guard let pageSlot, let placement, let guests = value(forKey: "reactSubviews") as? [NSView] else { return }
    for guest in guests where guest.superview !== pageSlot && guest.value(forKey: "nativeID") as? String == placement.tabId {
      pageSlot.addSubview(guest)
    }
  }

  func makeBackdrop() -> NSView? {
    guard let data = backdrop.data(using: .utf8),
      let props = (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary else { return nil }
    return EarlyBackdrop.make(props)
  }
}
#endif
