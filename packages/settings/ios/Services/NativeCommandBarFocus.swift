import AppKit
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
enum NativeNewTabBar {
  private static var lifecycle: Int?
  private static var observations: [NSObjectProtocol] = []
  private static weak var store: Store?
  private static var subscription: Int?
  private static var shown: Set<String> = []

  static func start() {
    guard lifecycle == nil else { return }
    lifecycle = NativeStoreHandle.subscribeLifecycle { bind() }
    observations = [
      NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { dismissOnDeactivation() }
      },
      DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { dismissOnDeactivation() }
      },
    ]
  }

  private static func bind() {
    let next = NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    guard next !== store else { return }
    if let subscription { store?.unsubscribe(subscription) }
    store = next
    shown = Set(next?.state.tabs.keys ?? [])
    subscription = next?.subscribe { [weak next] commit in
      let changes = commit.changes
      guard !changes.windows.isEmpty || !changes.tabs.isEmpty || !changes.splits.isEmpty || !changes.peeks.isEmpty ||
        changes.settingsChanged.contains("newTabOpens") || changes.settingsRemoved.contains("newTabOpens") else { return }
      Task { @MainActor in
        guard let next, store === next, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen else { return }
        presentEmptyCards(in: next)
      }
    }
  }

  private static func presentEmptyCards(in store: Store) {
    let state = store.state
    shown.formIntersection(state.tabs.keys)
    guard state.settings.string("newTabOpens") == "commandBar" else { return }
    for id in state.windowOrder where !store.memory.closingWindows.contains(id) {
      guard let open = CommandBarFocusCommand.emptyCardPanel(windowId: id, state: state, shown: &shown) else { continue }
      _ = try? store.dispatch(open, origin: .native)
    }
  }

  static func dismissPanel(windowId: String, tabId: String) {
    guard let store, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen,
      store.state.activeTabId(windowId) == tabId, store.state.windowUi[windowId]?.panelOpen == true else { return }
    _ = try? store.dispatch(Command("closePanel", [.string(windowId)]), origin: .native)
  }

  private static func dismissOnDeactivation() {
    guard NSApp.modalWindow == nil, !NSApp.windows.contains(where: { $0.attachedSheet != nil || $0.isSheet && $0.isVisible }) else { return }
    dismissNewTabPanels()
  }

  static func dismissNewTabPanels(except windowId: String? = nil) {
    guard let store, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen else { return }
    let commands = store.state.windowUi.keys.compactMap { id -> Command? in
      guard id != windowId, store.state.windowUi[id]?.json["panel"]?["newTab"]?.object != nil else { return nil }
      return Command("closePanel", [.string(id)])
    }
    if !commands.isEmpty { _ = try? store.dispatch(commands, origin: .native) }
  }
}

@MainActor
final class NativeCommandBarFocus {
  #if DEBUG
  static var presentationDelays: [String: TimeInterval] = [:]
  #endif
  private static var nextEditorRequest = 0
  private static var lifecycle: Int?
  private let editorRequest: Int
  private static var requests: [String: NativeCommandBarFocus] = [:]
  private let plan: CommandBarFocusPlan
  private let store: Store
  private let ownership = NativeStoreHandle.ownershipGeneration
  private let workspaceEpoch: Int
  private weak var window: NSWindow?
  private let generation: Int?
  private let receipt: CommandBarFocusReceipt
  private let source: ObjectIdentifier?
  private let delegate: ObjectIdentifier?
  private let sourceWasDeveloperEditor: Bool
  private var restorePageFocus: FocusMoves.PageFocus?
  private var finished = false
  private weak var developerSource: NSView?
  private weak var preferredDeveloperSource: NSView?
  private var usesPreferredDeveloperSource = false
  private var listener: Int?
  private let page: PageActionScope?
  private let placement: Int
  private let peek: Peek?
  private weak var issuer: PageIssuer?

  private init(_ plan: CommandBarFocusPlan, store: Store, window: NSWindow, generation: Int?, workspaceEpoch: Int, sourceWasDeveloperEditor: Bool) {
    let issuer = PageIssuer.shared
    self.issuer = issuer
    page = NativeEngineCommands.pageScope(plan.tabId)
    placement = store.pagePlacementRevision(plan.tabId)
    peek = store.state.peeks[plan.windowId]
    Self.nextEditorRequest -= 1
    editorRequest = Self.nextEditorRequest
    receipt = CommandBarFocusReceipt(plan: plan, request: Self.nextEditorRequest, ownership: NativeStoreHandle.ownershipGeneration, deadline: ProcessInfo.processInfo.systemUptime + 0.35)
    self.plan = plan
    self.store = store
    self.window = window
    self.generation = generation
    self.workspaceEpoch = workspaceEpoch
    self.sourceWasDeveloperEditor = sourceWasDeveloperEditor
    if let view = Self.pageView(plan.tabId) { restorePageFocus = FocusMoves.preparePageFocus?(view) }
    source = window.firstResponder.map(ObjectIdentifier.init)
    delegate = (window.firstResponder as? NSTextView)?.delegate.map { ObjectIdentifier($0) }
  }

  static func cancel(windowId: String?) {
    let id = NativeStoreHandle.store?.state.resolveWindowId(windowId)
    if let id, let previous = requests.removeValue(forKey: id) { DispatchQueue.main.async { previous.retire() } }
  }

  static func perform(windowId: String?, developerTabId: String? = nil, developerSource: NSView? = nil) -> Bool {
    guard NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store, let workspaceEpoch = WindowHost.workspaceActivationEpoch else {
      #if DEBUG
      FocusMoves.trace("commandBar perform: workspace unavailable")
      #endif
      return true
    }
    if lifecycle == nil {
      lifecycle = NativeStoreHandle.subscribeLifecycle {
        for request in Array(requests.values) where request.ownership != NativeStoreHandle.ownershipGeneration { request.retire() }
      }
    }
    let plan = if let developerTabId, let windowId {
      CommandBarFocusCommand.developerPlan(windowId: windowId, tabId: developerTabId, state: store.state, closing: store.memory.closingWindows)
    } else {
      CommandBarFocusCommand.plan(windowId: windowId, state: store.state, closing: store.memory.closingWindows)
    }
    guard let plan else {
      #if DEBUG
      FocusMoves.trace("commandBar perform: plan nil")
      #endif
      return true
    }
    guard let window = WindowHost.contentView(plan.windowId)?.window, window.isKeyWindow else {
      #if DEBUG
      FocusMoves.trace("commandBar perform: no key window")
      #endif
      return true
    }
    let previous = requests.removeValue(forKey: plan.windowId)
    let sourceWasDeveloperEditor = plan.destination == .developer && ToolbarView.hasFocusedDeveloperURLEditor(in: window)
    let generation = WindowHost.beginCommandFocus("focusCommandBar", windowId: plan.windowId, allowTextField: sourceWasDeveloperEditor)
    previous?.retire()
    NativeWorkspaceCommands.cancelPendingFindFocus(windowId: plan.windowId)
    NativeWorkspaceCommands.cancelNewTabFocus(windowId: plan.windowId, restoring: true)
    let request = NativeCommandBarFocus(plan, store: store, window: window, generation: generation, workspaceEpoch: workspaceEpoch,
      sourceWasDeveloperEditor: sourceWasDeveloperEditor)
    request.preferredDeveloperSource = developerSource
    request.usesPreferredDeveloperSource = developerSource != nil
    requests[plan.windowId] = request
    request.listener = store.subscribe { [weak request] commit in
      let valid = plan.isCurrent(state: commit.state, closing: [], gateLive: true)
      if !valid {
        Task { @MainActor in
          #if DEBUG
          request?.trace("store changed: plan not current")
          #endif
          request?.retire()
        }
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak request] in
      guard let request, !request.finished else { return }
      #if DEBUG
      request.trace("timeout")
      #endif
      request.finish(restoring: true)
    }
    let present = {
      guard request.current else {
        #if DEBUG
        request.trace("present: request not current")
        #endif
        return request.finish(restoring: true)
      }
      guard request.sourceUnchanged || request.developerPageHandoff else {
        #if DEBUG
        request.trace("present: source changed")
        #endif
        return request.finish(restoring: true)
      }
      do {
        if [.panel, .sidebar].contains(plan.destination) {
          NativeOmniboxView.prepareCommandFocus(windowId: plan.windowId, tabId: plan.tabId, profileId: plan.profileId, text: plan.text)
        }
        if !plan.commands.isEmpty { try store.dispatch(plan.commands, origin: .native) }
        FrameUpdates.flush()
        request.attempt()
      } catch {
        #if DEBUG
        request.trace("present: dispatch failed")
        #endif
        request.finish(restoring: true)
      }
    }
    #if DEBUG
    if let delay = presentationDelays.removeValue(forKey: plan.windowId) {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: present)
      request.trace("presentation delayed")
      return true
    }
    #endif
    present()
    return true
  }

  private var sourceUnchanged: Bool {
    (window?.firstResponder.map(ObjectIdentifier.init) == source
      && (window?.firstResponder as? NSTextView)?.delegate.map({ ObjectIdentifier($0) }) == delegate)
      || destinationHasFocus
  }

  private var destinationHasFocus: Bool {
    switch plan.destination {
    case .hero:
      return NativeNewTabView.commandHasFocus(windowId: plan.windowId, tabId: plan.tabId, profileId: plan.profileId)
    case .panel, .sidebar, .newTab:
      return NativeOmniboxView.commandHasFocus(windowId: plan.windowId, tabId: plan.tabId, profileId: plan.profileId,
        newTab: plan.destination == .newTab, text: plan.text)
    case .developer: return false
    }
  }

  #if DEBUG
  private func trace(_ event: String) {
    FocusMoves.trace("commandBar \(editorRequest) \(event) gate=\(generation.map(String.init) ?? "nil") finished=\(finished) pageCurrent=\(pageCurrent) ownership=\(ownership == NativeStoreHandle.ownershipGeneration) latest=\(Self.requests[plan.windowId] === self) planCurrent=\(plan.isCurrent(state: store.state, closing: store.memory.closingWindows, gateLive: true)) gateLive=\(generation.map(WindowHost.commandFocusLive) ?? true) beforeDeadline=\(ProcessInfo.processInfo.systemUptime < receipt.deadline) ownsWorkspace=\(NativeStoreHandle.ownsWorkspace) storeMatches=\(NativeStoreHandle.store === store) windowMatches=\(window != nil && window === WindowHost.contentView(plan.windowId)?.window) key=\(window?.isKeyWindow == true)")
  }
  #endif

  private var pageCurrent: Bool {
    guard let page else { return true }
    guard let issuer, PageIssuer.shared === issuer else { return false }
    return issuer.store.sequence {
      guard let binding = issuer.binding(identity: page.identity) else { return false }
      return issuer.isCurrent(binding) && binding.documentRevision == page.documentRevision
    }
  }

  private var current: Bool {
    NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen && NativeStoreHandle.store === store
      && WindowHost.workspaceActivationEpoch == workspaceEpoch
      && store.pagePlacementRevision(plan.tabId) == placement && store.state.peeks[plan.windowId] == peek
      && window != nil && window === WindowHost.contentView(plan.windowId)?.window && window?.isKeyWindow == true
      && pageCurrent
      && !finished && receipt.allows(request: Self.requests[plan.windowId]?.editorRequest ?? 0,
        ownership: NativeStoreHandle.ownershipGeneration, now: ProcessInfo.processInfo.systemUptime,
        gateLive: generation.map(WindowHost.commandFocusCurrent) ?? true, state: store.state, closing: store.memory.closingWindows)
  }

  static func allowsAutomaticFocus(windowId: String, tabId: String) -> Bool {
    guard let request = requests[windowId], request.plan.tabId == tabId, !request.finished else { return true }
    let allowed = request.current && request.sourceUnchanged
    #if DEBUG
    if !allowed { request.trace("automatic focus refused current=\(request.current) sourceUnchanged=\(request.sourceUnchanged)") }
    #endif
    return allowed
  }

  private func attempt() {
    guard !finished else {
      #if DEBUG
      trace("attempt: already finished")
      #endif
      return
    }
    guard current, window != nil else {
      #if DEBUG
      trace("attempt: request not current")
      #endif
      return finish(restoring: true)
    }
    guard sourceUnchanged || developerPageHandoff else {
      #if DEBUG
      trace("attempt: source changed")
      #endif
      return finish(restoring: true)
    }
    var destination: NSView?
    switch plan.destination {
    case .developer:
      if developerSource == nil, let window {
        let view = usesPreferredDeveloperSource
          ? preferredDeveloperSource : Self.visibleDeveloperSource(tabId: plan.tabId, in: window.contentView)
        if let view, view.window === window { beginDeveloper(in: view) }
      }
      if developerSource == nil {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in self?.attempt() }
      }
      return
    case .hero:
      destination = NativeNewTabView.commandFocus(windowId: plan.windowId, tabId: plan.tabId, profileId: plan.profileId)
    case .panel, .sidebar, .newTab:
      destination = NativeOmniboxView.commandFocus(windowId: plan.windowId, tabId: plan.tabId, profileId: plan.profileId, newTab: plan.destination == .newTab, text: plan.text)
    }
    if let destination { return claim(destination) }
    #if DEBUG
    trace("attempt: commandFocus returned nil destination=\(plan.destination)")
    #endif
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in self?.attempt() }
  }

  private static func pageView(_ tabId: String) -> NSView? {
    if let pooled = TabPoolHost.shared.pageView(tabId) { return pooled }
    return PageIssuer.shared?.binding(tabId: tabId)?.owner as? NSView
  }

  private static func visibleDeveloperSource(tabId: String, in root: NSView?) -> NSView? {
    guard let root, !root.isHiddenOrHasHiddenAncestor, !root.bounds.isEmpty else { return nil }
    if let bar = root as? SidebarAddressBarView, !bar.navigationOnly,
      bar.state?.tabId == tabId, bar.state?.url?.developer != nil { return bar }
    if let toolbar = root as? ToolbarView, toolbar.state?.tabId == tabId, toolbar.state?.url?.developer != nil { return toolbar }
    for child in root.subviews.reversed() {
      if let result = visibleDeveloperSource(tabId: tabId, in: child) { return result }
    }
    return nil
  }

  private func beginDeveloper(in view: NSView) {
    let toolbar = view as? ToolbarView
    let sidebar = view as? SidebarAddressBarView
    let binding = toolbar?.bindingGeneration ?? sidebar?.bindingGeneration
    let window = self.window
    let store = self.store
    let ownership = self.ownership
    let workspaceEpoch = self.workspaceEpoch
    let plan = self.plan
    let placement = self.placement
    let peek = self.peek
    let scope = page
    let token = editorRequest
    developerSource = view
    let finish: (ToolbarClick.Kind, String) -> Void = { [weak view, weak window] kind, text in
      guard let view, let window else { return }
      let toolbar = view as? ToolbarView
      let sidebar = view as? SidebarAddressBarView
      let end = {
        guard (toolbar?.endDeveloperEdit(token) ?? sidebar?.endDeveloperEdit(token)) == true else { return }
        AutoHideHost.holdsChanged(plan.windowId)
        guard kind == .submit || kind == .cancel,
          NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen, NativeStoreHandle.store === store,
          NativeStoreHandle.ownershipGeneration == ownership, WindowHost.workspaceActivationEpoch == workspaceEpoch,
          view.window === window,
          WindowHost.contentView(plan.windowId)?.window === window,
          binding == (toolbar?.bindingGeneration ?? sidebar?.bindingGeneration),
          store.pagePlacementRevision(plan.tabId) == placement, store.state.peeks[plan.windowId] == peek,
          plan.isCurrent(state: store.state, closing: store.memory.closingWindows, gateLive: true) else { return }
        if let scope {
          guard let current = NativeEngineCommands.pageScope(plan.tabId), current.identity == scope.identity,
            current.documentRevision == scope.documentRevision else { return }
        }
        if kind == .submit {
          _ = NativeOmniboxActions.addressClick(ToolbarClick(id: "urlEdit", kind: .submit, text: text),
            windowId: plan.windowId, tabId: plan.tabId, view: view)
        }
        if window.firstResponder == nil || window.firstResponder === window {
          NativeWorkspaceCommands.restoreContentFocus(windowId: plan.windowId, store: store, tabId: plan.tabId)
        }
      }
      if kind == .blur, NativeExtensionActionPopup.holdFieldBlur(from: view, fieldContainer: view, flush: end) { return }
      end()
    }
    if (toolbar?.beginDeveloperEdit(token, finish: finish) ?? sidebar?.beginDeveloperEdit(token, finish: finish)) == true {
      AutoHideHost.holdsChanged(plan.windowId)
    } else {
      developerSource = nil
    }
  }

  static func developerAllowed(_ token: Int, field: NSView) -> Bool {
    let allowed = requests.values.contains {
      $0.editorRequest == token && $0.plan.destination == .developer && $0.current
        && field.window === $0.window && $0.developerSource.map({ field.isDescendant(of: $0) }) == true && !field.isHiddenOrHasHiddenAncestor
        && ($0.sourceUnchanged || $0.developerPageHandoff)
    }
    #if DEBUG
    if !allowed { FocusMoves.trace("commandBar developerAllowed: refused token=\(token)") }
    #endif
    return allowed
  }

  private var developerPageHandoff: Bool {
    guard generation != nil, let window else { return false }
    return plan.allowsPageHandoff(from: source, to: window.firstResponder, page: Self.pageView(plan.tabId), in: window,
      fromDeveloperEditor: sourceWasDeveloperEditor)
  }

  static func developerDidFocus(_ token: Int, field: NSView) {
    guard let request = requests.values.first(where: { $0.editorRequest == token }), request.current, field.window === request.window,
      let editor = (field as? NSTextField)?.currentEditor(), request.window?.firstResponder === editor else {
      #if DEBUG
      FocusMoves.trace("commandBar developerDidFocus: request not current or field mismatch")
      #endif
      return
    }
    if let source = request.developerSource { NativeExtensionActionPopup.dropHeldFieldBlur(from: source) }
    request.claim(field)
  }

  static func didFocus(windowId: String, tabId: String, profileId: String, destination: NSView, hero: Bool) {
    guard let request = requests[windowId], request.plan.tabId == tabId, request.plan.profileId == profileId,
      hero ? request.plan.destination == .hero : [.panel, .sidebar, .newTab].contains(request.plan.destination) else {
      #if DEBUG
      FocusMoves.trace("commandBar didFocus: no matching request")
      #endif
      return
    }
    request.claim(destination)
  }

  private func claim(_ destination: NSView) {
    guard current, destination.window === window, !destination.isHiddenOrHasHiddenAncestor else {
      #if DEBUG
      trace("claim refused current=\(current) windowMatches=\(destination.window === window) hidden=\(destination.isHiddenOrHasHiddenAncestor)")
      #endif
      return finish(restoring: true)
    }
    #if DEBUG
    trace("claim \(type(of: destination))")
    #endif
    if let generation { FocusMoves.claim(generation, destination: destination) }
    finished = true
    retire()
  }

  private func retire() {
    finish(restoring: true)
    if let listener { store.unsubscribe(listener); self.listener = nil }
    if Self.requests[plan.windowId] === self { Self.requests[plan.windowId] = nil }
  }

  private func finish(restoring: Bool) {
    #if DEBUG
    trace("finish(restoring: \(restoring))")
    #endif
    guard !finished else { return }
    let restore = restoring && sourceCanRestore
    finished = true
    (developerSource as? ToolbarView)?.endDeveloperEdit(editorRequest)
    (developerSource as? SidebarAddressBarView)?.endDeveloperEdit(editorRequest)
    if let listener { store.unsubscribe(listener); self.listener = nil }
    if let generation { WindowHost.cancelCommandFocus(generation, restoring: restore) }
    if restore, canRestoreSource, let restorePageFocus { _ = restorePageFocus { self.canRestoreSource } }
  }

  private var canRestoreSource: Bool {
    Self.requests[plan.windowId] === self && sourceCanRestore
  }

  private var sourceCanRestore: Bool {
    guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === store,
      ownership == NativeStoreHandle.ownershipGeneration, WindowHost.workspaceActivationEpoch == workspaceEpoch, let window, window.isKeyWindow,
      window === WindowHost.contentView(plan.windowId)?.window,
      window.firstResponder == nil || window.firstResponder === window,
      store.state.activeTabId(plan.windowId) == plan.tabId || store.state.peeks[plan.windowId]?.tabId == plan.tabId,
      store.state.tabs[plan.tabId]?.profileId == plan.profileId,
      !store.memory.closingWindows.contains(plan.windowId), pageCurrent else { return false }
    return true
  }
}
