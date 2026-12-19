import AppKit
#if !SOLARA_NATIVE_ONLY
import ExpoModulesCore
#endif
import Foundation
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
enum NativeSplitChrome {
  #if !SOLARA_NATIVE_ONLY
  static let themeTopic = "split.theme"
  static let toastTopic = "split.toast"
  static let noticeTopic = "split.notice"
  static let toolbarFactsTopic = "split.toolbarPageFacts"
  #endif
  nonisolated static var panesEnabled: Bool { NativeWindowShell.enabled && LaunchSwitches.shared.isOn(.nativePagesPool) }

  private static var started = false
  #if !SOLARA_NATIVE_ONLY
  private static let emptyGuests = NSHashTable<SplitFallbackHost>.weakObjects()
  #endif
  private static var owners: [String: NativePaneLayoutHost] = [:]
  private static var views: [String: SplitChromeView] = [:]
  private static var panes: [String: SplitPanesView] = [:]
  private static var overlays: [String: PaneOverlaysView] = [:]
  private static var dropZones: [String: SplitDropZone] = [:]
  private static var shownToasts: [String: Int] = [:]
  #if !SOLARA_NATIVE_ONLY
  private static var jsToasts: [String: SplitToastSpec] = [:]
  #endif
  private static var toolbarStyles: [String: ToolbarPresenter.Style] = [:]
  private static var toolbarPageFacts: [String: ToolbarPresenter.PageFacts] = [:]
  #if !SOLARA_NATIVE_ONLY
  private static var lastToolbarPageFacts: [String: String] = [:]
  #endif
  private struct PageFeedback: Equatable {
    var insecure: String?
    var capture: ToolbarPresenter.Input.Capture?
  }
  private static var pageFeedback: [PageRegistration: PageFeedback] = [:]
  private static var toolbars: [String: [String: ToolbarState]] = [:]
  private static var toolbarPresenters: [String: [String: NativeToolbarPresenter]] = [:]
  private static var sidebarAddressPresenters: [String: NativeToolbarPresenter] = [:]
  private static let favicons: SidebarFavicons = {
    let made = SidebarFavicons()
    made.loader = { request in try await NativeSidebar.favicon(request) }
    return made
  }()
  private static weak var boundStore: Store?
  private static var listener: Int?
  private static let commits = SplitChromeCommits()

  private static var paneLimitToast = -2_000_000

  @discardableResult
  static func openPane(windowId: String, options: JSONObject = [:]) -> String? {
    guard let store = WorkspaceWrites.store, !store.memory.closingWindows.contains(windowId) else { return nil }
    let before = store.state
    guard let result = try? store.dispatch(Command("openSplitPane", [.string(windowId), .object(options)]), origin: .native).result else { return nil }
    if result["reason"]?.string == "max" {
      paneLimitToast -= 1
      showNativeToast(SplitToastSpec(id: paneLimitToast, title: "Cannot Add New Pane", message: "Split View can show up to \(Splits.maxPanes) tabs at once."), windowId: windowId)
    }
    guard result["ok"]?.bool == true else { return nil }
    NativeWorkspaceCommands.materializeChanges(before: before, after: store.state)
    FrameUpdates.flush()
    return result["tabId"]?.string
  }

  static func openLink(sourceTabId: String, url: String, adoptId: String?) {
    guard let state = WorkspaceWrites.store?.state, let source = state.tabs[sourceTabId] else { return }
    var options: JSONObject = ["anchorTabId": .string(sourceTabId), "url": .string(url), "side": "right", "background": true]
    if let adoptId { options["adoptId"] = .string(adoptId) }
    if let split = Splits.splitOf(state, sourceTabId), let index = split.tabIds.firstIndex(of: sourceTabId) {
      let replacement = split.tabIds.dropFirst(index + 1).first ?? (split.tabIds.count >= Splits.maxPanes ? split.tabIds.last : nil)
      if let replacement, replacement != sourceTabId { options["inPlaceOf"] = .string(replacement) }
    }
    openPane(windowId: source.windowId, options: options)
  }

  static func start() {
    guard !started else { return }
    started = true
    #if !SOLARA_NATIVE_ONLY
    _ = SettingsJS.shared.observe(themeTopic) { value in applyTheme(value) }
    _ = SettingsJS.shared.observe(toastTopic) { value in applyToast(value) }
    _ = SettingsJS.shared.observe(noticeTopic) { value in applyNotice(value) }

    if panesEnabled { _ = SettingsJS.shared.observe(toolbarFactsTopic) { value in applyToolbarPageFacts(value) } }
    #endif
    if !ReactNativeLaunch.startsThisLaunch {
      PageRegistry.shared.observe { event in
        if case .retired(let registration) = event { pageFeedback[registration] = nil }
      }
      PageIssuer.lifecycleObservers.append { issuer, binding, event, payload in
        guard issuer.store === NativeStoreHandle.store, let registration = binding.registration else { return }
        let previous = pageFeedback[registration] ?? PageFeedback()
        var feedback = previous
        switch event {
        case "onSecurity":
          feedback.insecure = payload["chromium"]?.string
        case "onMediaAccess":
          let camera = payload["camera"]?.bool == true
          let microphone = payload["microphone"]?.bool == true
          let screen = payload["screen"]?.bool == true
          feedback.capture = camera || microphone || screen ? .init(camera: camera, microphone: microphone, screen: screen) : nil
        case "onDiscarded", "onCrashed", "onPagePhysicalReplaced":
          feedback = PageFeedback()
        default: return
        }
        guard previous != feedback else { return }
        pageFeedback[registration] = feedback
        issuer.afterIngress {
          guard let id = issuer.store.state.tabs[binding.tabId]?.windowId else { return }
          NativeWindowShell.host(id)?.projectSplitToolbars()
        }
      }
    }
    #if !SOLARA_NATIVE_ONLY
    #if DEBUG
    _ = SettingsJS.shared.observe("split.dev") { value in SplitChromeDevRun.start(value, views) }
    #endif
    #endif
    if !NativeWindowShell.nativeLayout {
      _ = NativeStoreHandle.subscribeLifecycle { bindStore() }
    }
    #if !SOLARA_NATIVE_ONLY
    applyToolbarPageFacts(SettingsJS.shared.latestValue(toolbarFactsTopic))
    applyTheme(SettingsJS.shared.latestValue(themeTopic))
    #endif
  }

  private static func bindStore() {
    let next = NativeStoreHandle.store
    guard boundStore !== next else { return }
    if let listener { boundStore?.unsubscribe(listener) }
    boundStore = next
    let sink = commits
    listener = next?.subscribe { _ in sink.receive() }
    commit()
  }

  private static let renderToken = NSObject()

  fileprivate static func commit() {
    FrameUpdates.schedule(renderToken) {
      if let state = NativeStoreHandle.store?.state { render(state) }
    }
  }

  private static func render(_ state: BrowserState) {
    for windowId in Array(pendingNativeToasts.keys) { showPendingToast(windowId) }
    #if !SOLARA_NATIVE_ONLY
    for guest in emptyGuests.allObjects { guest.updateEmpty(state) }
    #endif
    for (id, view) in views where owners[id] == nil {
      if view.superview == nil {
        views[id] = nil
        if let toast = shownToasts.removeValue(forKey: id) { nativeToastActions[toast] = nil }
        if let zone = dropZones.removeValue(forKey: id) { TabDragSession.unregister(zone) }
      } else {
        view.update(state: state)
      }
    }
    for (id, view) in overlays where owners[id] == nil {
      if view.superview == nil { overlays[id] = nil } else { view.update(state: state) }
    }
    for (id, view) in panes where owners[id] == nil {
      if view.superview == nil { panes[id] = nil } else { view.update(state: state) }
    }
  }

  private static func cardContainer(for window: String) -> NSView? { NativeWindowShell.host(window)?.shell.card }

  static func setShareBands(_ heights: [String: CGFloat], windowId: String) {
    if owners[windowId] != nil { NativeWindowShell.host(windowId)?.scheduleLayoutProjection() }
    if let overlay = overlays[windowId], overlay.superview != nil { overlay.bandHeights = heights }
    if let view = panes[windowId], view.superview != nil { view.bandHeights = heights }
  }

  static func setShareBandClip(_ clip: NSView?, windowId: String, tabId: String) {
    guard let overlay = overlays[windowId], overlay.superview != nil else { return }
    overlay.setBand(clip, tabId: tabId)
  }

  static func setLiveTop(_ top: CGFloat?, viewport: CGFloat?, windowId: String, tabId: String) {
    if owners[windowId] != nil { NativeWindowShell.host(windowId)?.scheduleLayoutProjection(); return }
    guard let view = panes[windowId], view.superview != nil else { return }
    view.setLiveTop(top, viewport: viewport, tabId: tabId)
  }

  private static func panesView(_ windowId: String, shell supplied: WindowShellView? = nil) -> SplitPanesView? {
    if supplied == nil, NativeWindowShell.nativeLayoutActive(windowId) { return owners[windowId]?.panes }
    guard panesEnabled else { return nil }
    if supplied == nil, let view = panes[windowId], view.superview != nil { return view }
    panes[windowId] = nil
    guard let card = supplied?.card ?? cardContainer(for: windowId) else { return nil }
    let view = SplitPanesView(windowId: windowId)
    view.favicons = favicons
    view.frame = card.bounds
    view.autoresizingMask = [.width, .height]
    view.onToolbarClick = { [weak view] tabId, click in
      let source = view?.toolbar(tabId)
      if NativeToolbarActions.perform(click, source: source, windowId: windowId,
        target: source?.state?.tabId == tabId ? .pane(tabId) : nil) { return }
      if let toolbar = view?.toolbar(tabId),
        click.id == "urlEdit" || click.kind == .menu || toolbar.state?.url?.developer == nil,
        NativeOmniboxActions.addressClick(click, windowId: windowId, tabId: tabId, view: toolbar) {
        #if !SOLARA_NATIVE_ONLY
        if click.id == "urlEdit", click.kind == .submit {
          Task { @MainActor in _ = await SettingsAdapters.js("split.toolbarClick", windowId, tabId, ["id": "urlEdit", "kind": "cancel", "nativeActions": true]) }
        }
        #endif
        return
      }
      guard NativeToolbarActions.allowsFallback(click) else { return }
      #if !SOLARA_NATIVE_ONLY
      let payload: [String: Any] = ["id": click.id, "kind": click.kind.rawValue, "meta": click.meta, "alt": click.alt, "shift": click.shift, "text": click.text ?? NSNull()]
      #endif
      let send: () -> Void = {
        #if DEBUG
        didSendToolbarClick?(windowId, tabId, click)
        #endif
        #if !SOLARA_NATIVE_ONLY
        Task { @MainActor in _ = await SettingsAdapters.js("split.toolbarClick", windowId, tabId, payload) }
        #endif
      }
      if let toolbar = view?.toolbar(tabId), click.id == "urlEdit" {
        if click.kind == .focus { NativeExtensionActionPopup.dropHeldFieldBlur(from: toolbar) }
        if click.kind == .blur {
          toolbar.onHiddenOrDetached = { [weak toolbar] in
            guard let toolbar else { return }
            NativeExtensionActionPopup.flushHeldFieldBlur(from: toolbar)
          }
          if NativeExtensionActionPopup.holdFieldBlur(from: toolbar, fieldContainer: toolbar, flush: send) { return }
        }
      }
      send()
    }
    view.onToolbarGeometryChange = { _ in NativeWindowShell.host(windowId)?.layoutGeometryChanged() }
    view.onToolbarAnchors = { tabId, anchors in
      NativeExtensionActionPopup.anchorsChanged(window: ShellDrag.window(windowId), tabId: tabId, anchors: anchors)
      #if !SOLARA_NATIVE_ONLY
      guard !TabPoolHost.available, let width = anchors["toolbarExtensionsWidth"]?.width,
        NativeStoreHandle.store?.state.activeTabId(windowId) == tabId else { return }
      Task { @MainActor in
        guard NativeStoreHandle.store?.state.activeTabId(windowId) == tabId else { return }
        _ = await SettingsAdapters.js("split.toolbarExtensionWidth", windowId, width)
      }
      #endif
    }
    view.onNavigate = { tabId, text in performEmpty("navigate", windowId: windowId, tabId: tabId, argument: text) }
    view.onReplace = { tabId, other in performEmpty("replaceSplitPane", windowId: windowId, tabId: tabId, argument: other) }
    if let overlay = overlays[windowId], overlay.superview === card { card.addSubview(view, positioned: .below, relativeTo: overlay) } else { card.addSubview(view) }
    view.setToolbarStates(toolbars[windowId] ?? [:])
    if supplied == nil, let state = NativeStoreHandle.store?.state { view.update(state: state) }
    panes[windowId] = view
    return view
  }

  private static func view(_ windowId: String, shell supplied: WindowShellView? = nil) -> SplitChromeView? {
    if supplied == nil, NativeWindowShell.nativeLayoutActive(windowId) { return owners[windowId]?.chrome }
    if supplied == nil, let view = views[windowId], view.superview != nil { return view }
    views[windowId] = nil
    guard let shell = supplied ?? NativeWindowShell.host(windowId)?.shell else { return nil }
    let view = makeChrome(windowId: windowId)
    shell.mount(.splitChrome, view)
    let overlay = PaneOverlaysView(windowId: windowId)
    overlay.frame = shell.card.bounds
    overlay.autoresizingMask = [.width, .height]
    overlay.onCoverChanged = { [weak shell] in shell?.coverChanged() }
    shell.card.addSubview(overlay)
    overlays[windowId]?.removeFromSuperview()
    overlays[windowId] = overlay
    if supplied == nil, let state = NativeStoreHandle.store?.state { overlay.update(state: state) }
    if supplied == nil, let state = NativeStoreHandle.store?.state { view.update(state: state) }
    #if !SOLARA_NATIVE_ONLY
    if let notice = windows(SettingsJS.shared.latestValue(noticeTopic))?[windowId] { view.setNotice(SplitToastSpec(notice)) }
    #endif
    views[windowId] = view
    if pendingNativeToasts[windowId] != nil { DispatchQueue.main.async { showPendingToast(windowId) } }
    return view
  }

  private static func makeChrome(windowId: String, peekCovers: @escaping (CGPoint) -> Bool = { _ in false }) -> SplitChromeView {
    let view = SplitChromeView(windowId: windowId)
    view.onResize = { splitId, sizes, stack in
      var options: JSONObject = [:]
      if let sizes { options["sizes"] = .array(sizes.map { .number($0) }) }
      if let stack { options["stackSizes"] = .array(stack.map { .number($0) }) }
      _ = try? WorkspaceWrites.store?.dispatch(Command("updateSplit", [.string(splitId), .object(options)]), origin: .native)
      FrameUpdates.flush()
    }
    view.onToastHidden = { id in
      NativeWindowShell.host(windowId)?.shell.coverChanged()
      toastHidden(id, windowId: windowId)
    }
    view.onToastAction = { id in
      if id < 0 { nativeToastActions.removeValue(forKey: id)?() }
      #if !SOLARA_NATIVE_ONLY
      if id >= 0 { Task { @MainActor in _ = await SettingsAdapters.js("split.toast", windowId, id, "action") } }
      #endif
    }
    let zone = SplitDropZone(windowId: windowId, chrome: view)
    zone.state = { NativeStoreHandle.store?.state }
    zone.covered = { peekCovers($0) || NativeSidebarDock.peekCovers(windowId, point: $0) }
    zone.onDrop = { tabId, target, side in
      let options: JSONObject = ["tabId": .string(tabId), "anchorTabId": .string(target), "side": .string(side.rawValue)]
      return openPane(windowId: windowId, options: options) != nil
    }
    if let old = dropZones[windowId] { TabDragSession.unregister(old) }
    dropZones[windowId] = zone
    TabDragSession.register(zone, windowId: windowId, priority: .split)
    return view
  }

  #if !SOLARA_NATIVE_ONLY
  fileprivate static func mountFallback(_ guest: SplitFallbackHost, windowId: String, tabId: String?) -> NSView? {
    start()
    if tabId != nil {
      emptyGuests.add(guest)
      if let state = NativeStoreHandle.store?.state { guest.updateEmpty(state) }
      return nil
    }
    let view = makeChrome(windowId: windowId) { [weak guest] point in
      point.x < (guest?.peekRight ?? 0)
    }
    views[windowId] = view
    guest.addSubview(view)
    applyTheme(SettingsJS.shared.latestValue(themeTopic))
    if let state = NativeStoreHandle.store?.state { view.update(state: state) }
    if let toast = jsToasts[windowId] { setToast(toast, windowId: windowId) }
    if let notice = windows(SettingsJS.shared.latestValue(noticeTopic))?[windowId] { view.setNotice(SplitToastSpec(notice)) }
    if pendingNativeToasts[windowId] != nil { DispatchQueue.main.async { showPendingToast(windowId) } }
    return view
  }

  fileprivate static func unmountFallback(_ guest: SplitFallbackHost, view: NSView?, windowId: String) {
    emptyGuests.remove(guest)
    guard let chrome = view as? SplitChromeView else { return }
    if views[windowId] === chrome {
      views[windowId] = nil
      if let zone = dropZones.removeValue(forKey: windowId) { TabDragSession.unregister(zone) }
      if let toast = shownToasts.removeValue(forKey: windowId) { nativeToastActions[toast] = nil }
    }
    chrome.stop()
  }

  fileprivate static func emptyView(windowId: String, tabId: String, focused: Bool) -> SplitEmptyStateView {
    let view = SplitEmptyStateView(focused: focused)
    view.favicons = favicons
    view.theme = fallbackTheme(windowId)
    view.onNavigate = { text in
      performEmpty("navigate", windowId: windowId, tabId: tabId, argument: text)
    }
    view.onReplace = { other in
      performEmpty("replaceSplitPane", windowId: windowId, tabId: tabId, argument: other)
    }
    return view
  }
  #endif

  private static func performEmpty(_ command: String, windowId: String, tabId: String, argument: String) {
    guard let store = WorkspaceWrites.store, !store.memory.closingWindows.contains(windowId),
      let tab = store.state.tabs[tabId], tab.windowId == windowId, tab.url.isEmpty,
      store.state.windows[windowId]?.profileId == tab.profileId, Splits.splitOf(store.state, tabId) != nil else { return }
    _ = try? store.dispatch(Command(command, [.string(tabId), .string(argument)]), origin: .native)
  }

  #if !SOLARA_NATIVE_ONLY
  fileprivate static func fallbackTheme(_ windowId: String) -> SplitChromeTheme {
    let entry = windows(SettingsJS.shared.latestValue(themeTopic))?[windowId]
    return SplitChromeTheme(entry?["theme"] as? [String: Any] ?? [:])
  }

  private static func windows(_ value: Any?) -> [String: [String: Any]]? {
    guard let o = value as? [String: Any], o["v"] as? Int == 1 else { return nil }
    return o["windows"] as? [String: [String: Any]]
  }

  private static func applyTheme(_ value: Any?) {
    guard let all = windows(value) else { return }
    toolbarStyles = all.compactMapValues { decode($0["style"], as: ToolbarPresenter.Style.self) }
    for guest in emptyGuests.allObjects { guest.updateTheme() }
    for (windowId, entry) in all {
      defer { NativeWindowShell.host(windowId)?.projectSplitToolbars() }
      guard let view = view(windowId) else { continue }
      let theme = SplitChromeTheme(entry["theme"] as? [String: Any] ?? [:])
      if let owner = owners[windowId] {
        owner.setTheme(theme, covered: false)
        continue
      }
      let fullscreenTab = entry["fullscreenTab"] as? String
      if TabPoolHost.available, let host = NativeWindowShell.host(windowId), let input = host.makeLayoutInput() {
        view.setChrome(theme: theme, fullscreenTab: input.fullscreenTabId, covered: input.peekTabId != nil)
        if let panes = panesView(windowId) {
          panes.theme = theme
          panes.cardColor = theme.color("card", dark: "rgba(18,18,18,0.5)", light: "rgba(255,255,255,0.7)")
          panes.pagesPooled = true
          panes.onCardStyle = { [weak shell = host.shell] in shell?.cardStyle = $0 }
        }
        applyLegacyPresentation(input)
        continue
      }
      view.setChrome(theme: theme, fullscreenTab: fullscreenTab, covered: entry["covered"] as? Bool ?? false)
      if let overlay = overlays[windowId] {
        overlay.toolbarHeight = entry["toolbar"] as? Bool ?? true ? ShellMetrics.toolbarHeight : 0
        overlay.setFullscreenTab(fullscreenTab)
      }
      guard let panes = panesView(windowId) else { continue }
      panes.theme = theme
      panes.cardColor = theme.color("card", dark: "rgba(18,18,18,0.5)", light: "rgba(255,255,255,0.7)")
      panes.toolbarHeight = entry["toolbar"] as? Bool ?? true ? ShellMetrics.toolbarHeight : 0
      panes.small = entry["small"] as? Bool ?? false
      panes.setFullscreenTab(fullscreenTab)
      panes.pagesPooled = TabPoolHost.available
      if let shell = NativeWindowShell.host(windowId)?.shell { panes.onCardStyle = { [weak shell] in shell?.cardStyle = $0 } }
    }
  }
  #endif

  static func applyLegacyPresentation(_ input: WindowLayoutInput) {
    guard TabPoolHost.available, owners[input.windowId] == nil else { return }
    let windowId = input.windowId
    let height: CGFloat = input.layout.addressBarInSidebar ? 0 : ShellMetrics.toolbarHeight
    views[windowId]?.setPresentation(fullscreenTab: input.fullscreenTabId, covered: input.peekTabId != nil)
    overlays[windowId]?.toolbarHeight = height
    overlays[windowId]?.setFullscreenTab(input.fullscreenTabId)
    panes[windowId]?.toolbarHeight = height
    panes[windowId]?.setFullscreenTab(input.fullscreenTabId)
  }

  static func refreshPinnedPages() {
    for (id, owner) in owners { owner.setFrozen(NativePinnedPageCommands.presentations(windowId: id)) }
  }

  static func adopt(shell: WindowShellView, generation: UInt64) -> NativePaneLayoutHost? {
    let id = shell.windowId
    guard let chrome = view(id, shell: shell), let panes = panesView(id, shell: shell),
      let overlays = overlays[id], let zone = dropZones[id] else { return nil }
    let owner = NativePaneLayoutHost(shell: shell, generation: generation, chrome: chrome, panes: panes, overlays: overlays, zone: zone)
    owners[id] = owner
    return owner
  }

  static func end(_ owner: NativePaneLayoutHost) {
    let id = owner.shell.windowId
    if owners[id] === owner { owners[id] = nil }
    if views[id] === owner.chrome {
      views[id] = nil
      if let toast = shownToasts.removeValue(forKey: id) { nativeToastActions[toast] = nil }
    }
    if panes[id] === owner.panes { panes[id] = nil }
    if overlays[id] === owner.overlays { overlays[id] = nil }
    if dropZones[id] === owner.zone { dropZones[id] = nil }
  }

  static func toolbar(windowId: String, tabId: String) -> ToolbarView? { owners[windowId]?.panes.toolbar(tabId) }

  #if DEBUG
  static func devLegacyToolbar(windowId: String, tabId: String) -> ToolbarView? {
    guard let view = panes[windowId], view.window != nil else { return nil }
    return view.toolbar(tabId)
  }

  private static var didSendToolbarClick: ((String, String, ToolbarClick) -> Void)?

  static func devRetireDeveloperURL(windowId: String, from tabId: String, to nextId: String, text: String) -> String {
    var result: [String: Any] = ["accepted": false]
    func encoded() -> String {
      guard let data = try? JSONSerialization.data(withJSONObject: result), let json = String(data: data, encoding: .utf8) else { return "{}" }
      return json
    }
    func refused(_ reason: String) -> String {
      result["reason"] = reason
      return encoded()
    }
    let environment = ProcessInfo.processInfo.environment
    guard environment["SOLARA_BACKGROUND"] == "1" else { return refused("background-required") }
    guard environment["SOLARA_DATA_DIR"]?.isEmpty == false else { return refused("data-directory-required") }
    guard NativeOmniboxActions.ownsActions else { return refused("native-actions-unavailable") }
    guard let store = NativeStoreHandle.store else { return refused("store-unavailable") }
    guard store.state.activeTabId(windowId) == tabId else { return refused("source-not-active") }
    guard tabId != nextId else { return refused("destination-is-source") }
    guard store.state.tabs[nextId]?.windowId == windowId else { return refused("destination-window-mismatch") }
    guard !store.state.splits.values.contains(where: { $0.tabIds.contains(tabId) || $0.tabIds.contains(nextId) }) else { return refused("split-tab") }
    guard let host = NativeWindowShell.host(windowId) else { return refused("window-host-unavailable") }
    guard let owner = owners[windowId] else { return refused("pane-owner-unavailable") }
    guard let toolbar = owner.panes.toolbar(tabId) else { return refused("toolbar-unavailable") }
    guard let field = toolbar.urlEditView as? NSTextField else { return refused("url-field-unavailable") }
    guard let window = field.window else { return refused("url-field-detached") }
    if field.currentEditor() == nil || window.firstResponder !== field.currentEditor() {
      guard window.makeFirstResponder(field) else { return refused("url-field-focus-refused") }
    }
    guard let editor = field.currentEditor() as? NSTextView else { return refused("field-editor-unavailable") }
    editor.string = text
    var sent: [[String: Any]] = []
    didSendToolbarClick = { id, tab, click in
      sent.append(["windowId": id, "tabId": tab, "id": click.id, "kind": click.kind.rawValue,
        "text": click.text ?? "", "activeTabId": store.state.activeTabId(windowId) ?? ""])
    }
    defer { didSendToolbarClick = nil }
    do { _ = try store.dispatch(Command("activate", [.string(nextId)]), origin: .native) }
    catch { result["error"] = String(describing: error); return encoded() }
    let snapshot = store.snapshot
    result["activeBeforeProjection"] = snapshot.state.activeTabId(windowId)
    host.queuePagePlacement(snapshot.state, revision: snapshot.rev)
    FrameUpdates.flush()
    let incoming = owner.panes.toolbar(nextId)
    result["retired"] = field.window == nil && field.currentEditor() == nil && owner.panes.toolbar(tabId) == nil
      && incoming?.state?.tabId == nextId && incoming?.window === window
    toolbar.onHiddenOrDetached()
    NativeExtensionActionPopup.flushHeldFieldBlur(from: toolbar)
    NativeExtensionActionPopup.flushHeldFieldBlur(from: toolbar)
    result["accepted"] = true
    result["sent"] = sent
    result["activeAfterProjection"] = store.state.activeTabId(windowId)
    return encoded()
  }

  static func bookmarksView(_ windowId: String) -> BookmarksBarView? { owners[windowId]?.bookmarksView }

  static func frozenSnapshot(_ windowId: String) -> [String: Any]? { owners[windowId]?.describeFrozenPages() }

  static func performToastProbe(_ windowId: String) -> Bool {
    guard let id = shownToasts[windowId], let action = nativeToastActions.removeValue(forKey: id) else { return false }
    action()
    return true
  }

  static func toastSnapshot(_ windowId: String) -> [String: Any]? {
    let chrome = NativeWindowShell.nativeLayoutActive(windowId) ? owners[windowId]?.chrome : views[windowId]
    guard let chrome, chrome.window != nil, var toast = chrome.sample()["toast"] as? [String: Any],
      let frame = toast["frame"] as? [Double], frame.count == 4 else { return nil }
    toast["frame"] = PanePopoverWrap.inWindow(chrome, CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3]))
    return toast
  }
  #endif

  private static var nativeToastActions: [Int: () -> Void] = [:]

  private static func toastHidden(_ id: Int, windowId: String) {
    nativeToastActions[id] = nil
    if shownToasts[windowId] == id { shownToasts[windowId] = nil }
    #if !SOLARA_NATIVE_ONLY
    if id >= 0 { Task { @MainActor in _ = await SettingsAdapters.js("split.toast", windowId, id, "hidden") } }
    #endif
  }

  static func showNativeToast(_ toast: SplitToastSpec, windowId: String, action: (() -> Void)? = nil) {
    if let prior = shownToasts[windowId], prior >= 0 { toastHidden(prior, windowId: windowId) }
    setToast(toast, windowId: windowId)
    if shownToasts[windowId] == toast.id { nativeToastActions[toast.id] = action }
  }

  static let safeModeToast = -1_000_000

  static func showSafeModeToast(windowId: String) {
    pendingNativeToasts[windowId] = SplitToastSpec(id: safeModeToast, title: "Solara started in safe mode",
      message: "Your tabs are kept and come back the next time it opens normally.", icon: "shield", action: "OK", sticky: true)
    showPendingToast(windowId)
  }

  private static var pendingNativeToasts: [String: SplitToastSpec] = [:]

  private static func showPendingToast(_ windowId: String) {
    guard let toast = pendingNativeToasts[windowId] else { return }
    guard NativeStoreHandle.store?.state.windows[windowId] != nil else { pendingNativeToasts[windowId] = nil; return }
    guard view(windowId) != nil else { return }
    pendingNativeToasts[windowId] = nil
    showNativeToast(toast, windowId: windowId, action: {})
  }

  static func hideNativeToast(_ id: Int, windowId: String) {
    guard shownToasts[windowId] == id else { return }
    setToast(nil, windowId: windowId)
  }

  private static func setToast(_ toast: SplitToastSpec?, windowId: String) {
    guard let view = view(windowId) else { return }
    if let previous = shownToasts[windowId], previous != toast?.id { nativeToastActions[previous] = nil }
    shownToasts[windowId] = toast?.id
    view.setToast(toast)
    NativeWindowShell.host(windowId)?.shell.coverChanged()
  }

  #if !SOLARA_NATIVE_ONLY
  private static func applyToast(_ value: Any?) {
    guard let all = windows(value) else { return }
    let next = all.compactMapValues(SplitToastSpec.init)
    defer { jsToasts = next }
    for windowId in Set(next.keys).union(jsToasts.keys) where next[windowId] != jsToasts[windowId] {
      if let toast = next[windowId] {
        setToast(toast, windowId: windowId)
      } else if shownToasts[windowId] == jsToasts[windowId]?.id {
        setToast(nil, windowId: windowId)
      }
    }
  }

  private static func applyNotice(_ value: Any?) {
    guard let all = windows(value) else { return }
    for (windowId, entry) in all { view(windowId)?.setNotice(SplitToastSpec(entry)) }
    for (id, view) in views where all[id] == nil { view.setNotice(nil) }
  }

  private static func decode<T: Decodable>(_ value: Any?, as type: T.Type) -> T? {
    guard let value, JSONSerialization.isValidJSONObject(value),
      let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  private static func applyToolbarPageFacts(_ value: Any?) {
    guard let next = value as? [String: String] else { return }
    let changed = Set(next.keys).union(lastToolbarPageFacts.keys).filter { lastToolbarPageFacts[$0] != next[$0] }
    lastToolbarPageFacts = next
    for tabId in changed {
      toolbarPageFacts[tabId] = next[tabId].flatMap {
        try? JSONDecoder().decode(ToolbarPresenter.PageFacts.self, from: Data($0.utf8))
      }
    }
    for (id, presenters) in toolbarPresenters where presenters.keys.contains(where: { changed.contains($0) }) {
      NativeWindowShell.host(id)?.projectSplitToolbars()
    }
  }
  #endif

  static func ownsPaneLayout(_ windowId: String) -> Bool { owners[windowId] != nil }

  static func setNativeTheme(_ windowId: String, dark: Bool, tokens: [String: String]) {
    toolbarStyles[windowId] = ToolbarPresenter.Style(dark: dark, tokens: tokens)
    var theme: [String: Any] = tokens
    theme["dark"] = dark
    owners[windowId]?.setTheme(SplitChromeTheme(theme), covered: false)
  }

  static func projectToolbars(windowId: String, projection: WindowGuestProjection, windowToolbar: Bool, toolbarHidden: Bool,
    nativeInput: WindowLayoutInput? = nil) {
    guard panesEnabled, let style = toolbarStyles[windowId] else { return }
    if !ReactNativeLaunch.startsThisLaunch {
      projectSidebarAddress(windowId: windowId, layout: nativeInput, style: style)
    }
    let tabIds = projection.toolbarTabIds(windowToolbar: windowToolbar)
    for (tabId, presenter) in toolbarPresenters[windowId] ?? [:] where !tabIds.contains(tabId) {
      toolbarPresenters[windowId]?[tabId] = nil
      presenter.end()
    }
    if tabIds.isEmpty { toolbarPresenters[windowId] = nil }
    for tabId in tabIds {
      let presenter: NativeToolbarPresenter
      if let existing = toolbarPresenters[windowId]?[tabId] {
        presenter = existing
      } else {
        presenter = NativeToolbarPresenter { state, _ in
          toolbars[windowId, default: [:]][tabId] = state
          if toolbars[windowId]?.isEmpty == true { toolbars[windowId] = nil }
          if let view = panes[windowId] {
            view.setToolbarStates(toolbars[windowId] ?? [:])
            if state != nil { AutoHideHost.toolbarReady(windowId: windowId, tabId: tabId, toolbar: view.toolbar(tabId)) }
          }
        }
        toolbarPresenters[windowId, default: [:]][tabId] = presenter
      }
      let facts = nativeInput.map { nativeToolbarFacts(tabId: tabId, layout: $0) } ?? toolbarPageFacts[tabId]
      presenter.update(ToolbarPresenter.windowInput(windowId: windowId, tabId: tabId,
        windowToolbar: projection.split == nil, toolbarHidden: toolbarHidden, style: style, facts: facts))
    }
  }

  private static func projectSidebarAddress(windowId: String, layout: WindowLayoutInput?, style: ToolbarPresenter.Style) {
    guard let layout, layout.layout.addressBarInSidebar else {
      sidebarAddressPresenters.removeValue(forKey: windowId)?.end()
      return
    }
    let tabId = layout.selectedTabId ?? ""
    guard let input = ToolbarPresenter.sidebarInput(windowId: windowId, tabId: tabId,
      width: layout.presentation.sidebarWidth, style: style, facts: nativeToolbarFacts(tabId: tabId, layout: layout)) else { return }
    if sidebarAddressPresenters[windowId] == nil {
      SidebarAddressBridge.install()
      sidebarAddressPresenters[windowId] = NativeToolbarPresenter { _, state in SidebarAddressBars.shared.set(windowId, state: state) }
    }
    sidebarAddressPresenters[windowId]?.update(input)
  }

  private static func nativeToolbarFacts(tabId: String, layout: WindowLayoutInput) -> ToolbarPresenter.PageFacts {
    let pageId = NativeStoreHandle.store?.state.tabs[tabId]?.pageIn ?? tabId
    let feedback = PageIssuer.shared?.binding(tabId: pageId)?.registration.flatMap { pageFeedback[$0] }
    return ToolbarPresenter.PageFacts(fullscreenTabs: layout.fullscreenTabId.map { [$0] } ?? [],
      insecure: feedback?.insecure, capture: feedback?.capture, popups: PanePrompts.popupCounts()[tabId] ?? 0,
      popover: NativeSelectionTools.popoverSnapshot()[tabId])
  }

  static func endToolbars(_ windowId: String) {
    sidebarAddressPresenters.removeValue(forKey: windowId)?.end()
    if !ReactNativeLaunch.startsThisLaunch { toolbarStyles[windowId] = nil }
    guard let presenters = toolbarPresenters.removeValue(forKey: windowId) else { return }
    for presenter in presenters.values { presenter.end() }
  }

  static func sample(_ windowId: String) -> [String: Any]? {
    guard var out = views[windowId]?.sample() else { return nil }
    if let view = panes[windowId], view.window != nil { out["leaves"] = view.sample() }
    if let view = overlays[windowId], view.window != nil { out["overlays"] = view.sample() }
    if let owner = owners[windowId] { out["owner"] = owner.describe() }
    return out
  }
}

#if !SOLARA_NATIVE_ONLY
final class SplitFallbackHost: ExpoView {
  var peekRight: CGFloat = 0
  private var windowId = ""
  private var tabId: String?
  private var mountedWindow: String?
  private var content: NSView?

  override var isFlipped: Bool { true }

  func setInput(_ input: String) {
    guard let data = input.data(using: .utf8), let ids = try? JSONDecoder().decode([String?].self, from: data),
      ids.count == 2, let windowId = ids[0], windowId != self.windowId || ids[1] != tabId else { return }
    self.windowId = windowId
    tabId = ids[1]
    refresh()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    refresh()
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, frame.contains(point) else { return nil }
    return content?.hitTest(convert(point, from: superview))
  }

  private func refresh() {
    if let mountedWindow {
      NativeSplitChrome.unmountFallback(self, view: content, windowId: mountedWindow)
      self.mountedWindow = nil
    }
    content?.removeFromSuperview()
    content = nil
    guard window != nil, !windowId.isEmpty else { return }
    mountedWindow = windowId
    if let chrome = NativeSplitChrome.mountFallback(self, windowId: windowId, tabId: tabId) {
      install(chrome)
    }
  }

  fileprivate func updateEmpty(_ state: BrowserState) {
    guard let tabId, let tab = state.tabs[tabId], tab.windowId == windowId, tab.url.isEmpty,
      Splits.splitOf(state, tabId) != nil else {
      content?.removeFromSuperview()
      content = nil
      return
    }
    let view = (content as? SplitEmptyStateView) ?? NativeSplitChrome.emptyView(
      windowId: windowId, tabId: tabId, focused: state.activeTabId(windowId) == tabId)
    view.update(SplitEmptyState.suggestions(state, tabId: tabId))
    if content !== view { install(view) }
  }

  fileprivate func updateTheme() {
    (content as? SplitEmptyStateView)?.theme = NativeSplitChrome.fallbackTheme(windowId)
  }

  private func install(_ view: NSView) {
    content = view
    view.frame = bounds
    view.autoresizingMask = [.width, .height]
    if view.superview !== self { addSubview(view) }
  }
}
#endif

@MainActor
final class NativePaneLayoutHost {
  let shell: WindowShellView
  let generation: UInt64
  let chrome: SplitChromeView
  let panes: SplitPanesView
  let overlays: PaneOverlaysView
  let zone: SplitDropZone
  private var stopped = false
  private var snapshot: WindowLayoutSnapshot?
  private var state: BrowserState?
  private var theme = SplitChromeTheme.fallback
  private var covered = false
  private var frozen: [String: FrozenPageView] = [:]
  private var frozenStates: [String: [String: Any]] = [:]
  private var frozenURIs: [String: String] = [:]
  private var paintedTokens: [String: Int] = [:]
  private var bookmarks: BookmarksBarHost?
  private var libraryPages: [String: NativePageView] = [:]
  private var newTabPage: NativeNewTabPage?
  private var features: PaneOverlayHost?
  private var featuresInstalled = false
  #if DEBUG
  var bookmarksView: BookmarksBarView? { stopped ? nil : bookmarks?.view }
  #endif

  init(shell: WindowShellView, generation: UInt64, chrome: SplitChromeView, panes: SplitPanesView, overlays: PaneOverlaysView, zone: SplitDropZone) {
    self.shell = shell
    self.generation = generation
    self.chrome = chrome
    self.panes = panes
    self.overlays = overlays
    self.zone = zone
    shell.ownsPaneSlots = true
    features = NativePaneOverlays.adopt(shell.windowId)
    panes.pagesPooled = true
    panes.onCardStyle = { [weak shell] in shell?.cardStyle = $0 }
  }

  func placementIsCurrent(revision: Int) -> Bool {
    !stopped && snapshot?.input.storeRevision == revision && snapshot?.input.windowGeneration == generation
      && panes.placementIsCurrent(revision: revision, generation: generation)
  }

  func install(_ snapshot: WindowLayoutSnapshot, state: BrowserState) {
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("paneInstall", "\(shell.windowId) \(snapshot.input.storeRevision)")
    defer { LayoutTrace.end(trace) }
    #endif
    guard !stopped, snapshot.input.windowGeneration == generation else { return }
    self.snapshot = snapshot
    self.state = state
    TabSlots.shared.performBatch {
      PaneOverlays.shared.performBatch {
        let fullscreen = snapshot.fullscreenTabId
        chrome.setChrome(theme: theme, fullscreenTab: fullscreen, covered: state.peeks[shell.windowId] != nil && fullscreen == nil)
        panes.theme = theme
        panes.cardColor = theme.color("card", dark: "rgba(18,18,18,0.5)", light: "rgba(255,255,255,0.7)")
        panes.small = false
        #if DEBUG || SOLARA_PERF_TRACE
        let paneChromeTrace = LayoutTrace.begin("paneChrome", shell.windowId)
        #endif
        chrome.install(snapshot, state: state)
        #if DEBUG || SOLARA_PERF_TRACE
        LayoutTrace.end(paneChromeTrace)
        #endif
        #if DEBUG || SOLARA_PERF_TRACE
        let paneGeometryTrace = LayoutTrace.begin("paneGeometry", shell.windowId)
        #endif
        panes.install(snapshot, state: state)
        placeLibraryPages(snapshot, state: state)
        #if DEBUG || SOLARA_PERF_TRACE
        LayoutTrace.end(paneGeometryTrace)
        #endif
        #if DEBUG || SOLARA_PERF_TRACE
        let paneOverlaysTrace = LayoutTrace.begin("paneOverlays", shell.windowId)
        #endif
        overlays.install(snapshot, state: state)
        if !ReactNativeLaunch.startsThisLaunch { placeNewTab(snapshot, state: state) }
        #if DEBUG || SOLARA_PERF_TRACE
        LayoutTrace.end(paneOverlaysTrace)
        #endif
        #if DEBUG || SOLARA_PERF_TRACE
        let paneBookmarksTrace = LayoutTrace.begin("paneBookmarks", shell.windowId)
        #endif
        placeBookmarks(snapshot, state: state)
        #if DEBUG || SOLARA_PERF_TRACE
        LayoutTrace.end(paneBookmarksTrace)
        #endif
        #if DEBUG || SOLARA_PERF_TRACE
        let paneFrozenTrace = LayoutTrace.begin("paneFrozen", shell.windowId)
        #endif
        frozenStates = NativePinnedPageCommands.presentations(windowId: shell.windowId)
        placeFrozen()
        #if DEBUG || SOLARA_PERF_TRACE
        LayoutTrace.end(paneFrozenTrace)
        #endif
      }
    }
    for id in snapshot.panes.keys { AutoHideHost.toolbarReady(windowId: shell.windowId, tabId: id, toolbar: panes.toolbar(id)) }
    #if DEBUG || SOLARA_PERF_TRACE
    let featuresTrace = LayoutTrace.begin("paneFeatures", shell.windowId)
    #endif
    if featuresInstalled {
      features?.relayout()
    } else {
      featuresInstalled = true
      features?.refresh()
    }
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.end(featuresTrace)
    #endif
  }

  func setTheme(_ theme: SplitChromeTheme, covered: Bool) {
    guard !stopped else { return }
    self.theme = theme
    self.covered = covered
    NativeWindowShell.host(shell.windowId)?.scheduleLayoutProjection()
  }

  private func placeNewTab(_ snapshot: WindowLayoutSnapshot, state: BrowserState) {
    let windowId = shell.windowId
    guard snapshot.input.split == nil, state.settings.string("newTabOpens") != "commandBar",
      let tabId = snapshot.input.selectedTabId,
      NewTabContext.resolve(state, windowId: windowId, tabId: tabId)?.active == true,
      let slot = PaneOverlays.shared.container(windowId: windowId, tabId: tabId, layer: .native),
      slot.window != nil, !slot.isHiddenOrHasHiddenAncestor else {
      newTabPage?.stop()
      newTabPage = nil
      return
    }
    if newTabPage?.host.tabId != tabId {
      newTabPage?.stop()
      newTabPage = NativeNewTabPage(windowId: windowId, tabId: tabId)
    }
    let under = snapshot.input.layout.addressBarInSidebar ? ShellMetrics.toolbarHeight : 0
    newTabPage?.project(state, under: under, in: slot)
  }

  private func placeLibraryPages(_ snapshot: WindowLayoutSnapshot, state: BrowserState) {
    let wanted = snapshot.pages.keys.filter { id in
      guard let tab = state.tabs[id], let window = state.windows[shell.windowId] else { return false }
      return tab.windowId == window.id && tab.profileId == window.profileId && InternalPageDestination(tab: tab) != nil
    }
    for id in Array(libraryPages.keys) where !wanted.contains(id) {
      libraryPages.removeValue(forKey: id)?.removeFromSuperview()
    }
    for id in wanted {
      guard let slot = panes.container(id), let size = snapshot.pages[id]?.size else { continue }
      let view = libraryPages[id] ?? NativePageView(frame: .zero)
      let frame = CGRect(origin: .zero, size: size)
      if view.frame != frame { view.frame = frame }
      if view.superview !== slot { slot.addSubview(view) }
      libraryPages[id] = view
      view.updateInternalPage(tabId: id, state: state)
    }
  }

  private func placeBookmarks(_ snapshot: WindowLayoutSnapshot, state: BrowserState) {
    guard snapshot.input.split == nil, let id = snapshot.input.selectedTabId,
      let pane = snapshot.panes[id], let page = snapshot.pages[id], let bar = snapshot.toolbars[id],
      let height = snapshot.input.bookmarksBarHeights[id], height > 0 else {
      bookmarks?.view.removeFromSuperview()
      bookmarks = nil
      return
    }
    let host = bookmarks ?? BookmarksBarHost(windowId: shell.windowId)
    bookmarks = host
    if host.view.superview !== shell.card { shell.card.addSubview(host.view, positioned: .below, relativeTo: overlays) }
    let band = snapshot.input.pageFacts[id]?.band ?? 0
    let top = min(max(bar.maxY, page.minY - band - height), pane.maxY)
    host.view.frame = CGRect(x: pane.minX - snapshot.frames.card.minX, y: top - snapshot.frames.card.minY,
      width: pane.width, height: min(height, max(0, page.minY - band - top)))
    host.updateNative(state, theme: theme)
  }

  func setFrozen(_ next: [String: [String: Any]]) {
    guard !stopped else { return }
    frozenStates = next
    placeFrozen()
  }

  private func placeFrozen() {
    guard !stopped, let snapshot, let state else { return }
    let wanted = frozenStates.filter { id, entry in
      guard snapshot.fullscreenTabId == nil, snapshot.pages[id] != nil,
        let copyId = entry["copyId"] as? String, state.tabs[copyId] != nil else { return false }
      return state.tabs[id]?.windowId == shell.windowId
        && FrozenPageIdentity.admits(tabId: id, copyId: copyId, holder: state.sharedPageHolder(id)?.id, copyHolder: state.sharedPageHolder(copyId)?.id)
    }
    for (id, view) in frozen where wanted[id] == nil { view.removeFromSuperview(); frozen[id] = nil; frozenURIs[id] = nil; paintedTokens[id] = nil }
    for (id, entry) in wanted {
      guard let rect = snapshot.pages[id], let token = PinnedPageCommand.token(in: entry),
        let copyId = entry["copyId"] as? String else { continue }
      let view = frozen[id] ?? FrozenPageView(frame: .zero)
      frozen[id] = view
      if view.superview !== shell.card { shell.card.addSubview(view, positioned: .below, relativeTo: overlays) }
      view.frame = rect.offsetBy(dx: -snapshot.frames.card.minX, dy: -snapshot.frames.card.minY)
      view.dark = entry["dark"] as? Bool ?? theme.dark
      let send: (String) -> Void = { [weak self, weak view] name in
        guard let self, !self.stopped, self.frozen[id] === view,
          self.frozenStates[id].flatMap { PinnedPageCommand.token(in: $0) } == token,
          self.frozenStates[id]?["copyId"] as? String == copyId,
          let state = NativeStoreHandle.store?.state, state.tabs[id]?.windowId == self.shell.windowId,
          FrozenPageIdentity.admits(tabId: id, copyId: copyId, holder: state.sharedPageHolder(id)?.id, copyHolder: state.sharedPageHolder(copyId)?.id) else { return }
        if name == "painted" {
          guard self.paintedTokens[id] != token else { return }
          self.paintedTokens[id] = token
        }
        if name == "painted" { NativePinnedPageCommands.didPaint(windowId: self.shell.windowId, tabId: id, copyId: copyId, token: token) }
        if name == "press", id == copyId { NativePinnedPageCommands.request("handOffPin", tabId: copyId) }
      }
      view.onPress = { send("press") }
      view.onPainted = { send("painted") }
      let uri = entry["uri"] as? String
      if frozenURIs[id] == uri, view.image != nil { send("painted"); continue }
      frozenURIs[id] = uri
      let image = uri.flatMap { uri -> NSImage? in
        guard uri.hasPrefix("data:image/"), let comma = uri.firstIndex(of: ","), uri[..<comma].hasSuffix(";base64"),
          let data = Data(base64Encoded: String(uri[uri.index(after: comma)...])) else { return nil }
        return NSImage(data: data)
      }
      view.show(image)
      if image != nil { send("painted") }
    }
  }

  func stop() {
    guard !stopped else { return }
    stopped = true
    newTabPage?.stop()
    newTabPage = nil
    for view in libraryPages.values { view.removeFromSuperview() }
    libraryPages.removeAll()
    TabDragSession.unregister(zone)
    zone.clear()
    TabSlots.shared.performBatch {
      PaneOverlays.shared.performBatch {
        panes.stop()
        overlays.stop()
        chrome.stop()
      }
    }
    for view in frozen.values { view.onPress = nil; view.onPainted = nil; view.removeFromSuperview() }
    frozen = [:]
    frozenStates = [:]
    frozenURIs = [:]
    paintedTokens = [:]
    bookmarks?.view.removeFromSuperview()
    bookmarks = nil
    if let features { NativePaneOverlays.end(shell.windowId, ifHost: features) }
    features = nil
    snapshot = nil
    state = nil
    NativeSplitChrome.end(self)
  }

  #if DEBUG
  func describeFrozenPages() -> [String: Any]? {
    guard !stopped else { return nil }
    var tabs: [String: [String: Any]] = [:]
    for (id, view) in frozen {
      guard let entry = frozenStates[id], let token = PinnedPageCommand.token(in: entry),
        let copyId = entry["copyId"] as? String else { continue }
      let frame = view.convert(view.bounds, to: nil)
      let height = view.window?.contentView?.bounds.height ?? 0
      tabs[id] = ["frozenPage": [
        "token": token, "copyId": copyId, "hasImage": view.image != nil, "dark": view.dark,
        "frame": [frame.minX, height - frame.maxY, frame.width, frame.height],
      ]]
    }
    return ["tabs": tabs]
  }
  #endif

  func describe() -> [String: Any] {
    ["generation": generation, "stopped": stopped, "identity": String(describing: ObjectIdentifier(self)),
      "panes": String(describing: ObjectIdentifier(panes)), "overlays": String(describing: ObjectIdentifier(overlays)),
      "frozen": frozen.mapValues { ["image": $0.image != nil] }]
  }
}

#if SOLARA_PROBES
@MainActor
public enum SplitChromeRead {
  public static func snapshot(windowId: String) -> [String: Any]? {
    guard let source = NativeSplitChrome.sample(windowId) else { return nil }
    func entries(_ key: String) -> [String: [String: Any]] {
      let source = source[key] as? [String: [String: Any]] ?? [:]
      return source.mapValues { entry in
        var result: [String: Any] = ["window": entry["window"] ?? NSNull(), "hidden": entry["hidden"] ?? NSNull()]
        if key == "leaves" { result["covered"] = entry["covered"] ?? NSNull() }
        return result
      }
    }
    return ["overlays": entries("overlays"), "leaves": entries("leaves")]
  }
}
#endif

private final class SplitChromeCommits: @unchecked Sendable {
  private let lock = NSLock()
  private var scheduled = false

  func receive() {
    if Thread.isMainThread {
      MainActor.assumeIsolated { NativeSplitChrome.commit() }
      return
    }
    let schedule = lock.withLock { () -> Bool in
      guard !scheduled else { return false }
      scheduled = true
      return true
    }
    guard schedule else { return }
    DispatchQueue.main.async { [self] in
      lock.withLock { scheduled = false }
      MainActor.assumeIsolated { NativeSplitChrome.commit() }
    }
  }
}

#if DEBUG && !SOLARA_NATIVE_ONLY
@MainActor
final class SplitChromeDevRun {
  private static var current: SplitChromeDevRun?
  private let run: Int
  private let view: SplitChromeView?
  private let steps: Int
  private let step: CGFloat
  private var frame = 0
  private var timer: Timer?
  private var observer: CFRunLoopObserver?
  private var woke: CFAbsoluteTime?
  private var busy: Double = 0
  private var longest: Double = 0
  private var iterations = 0
  private let dispatchesBefore: Int
  private let began = CFAbsoluteTimeGetCurrent()

  static func start(_ value: Any?, _ views: [String: SplitChromeView]) {
    guard let o = value as? [String: Any], o["v"] as? Int == 1, let run = o["run"] as? Int, let windowId = o["windowId"] as? String else { return }
    let native = o["mode"] as? String == "native"
    let view = native ? views[windowId] : nil
    if native, view?.devDragBegin(o["key"] as? String ?? "r0") != true {
      Task { @MainActor in _ = await SettingsAdapters.js("split.devResult", run, "{\"error\": \"no divider\"}") }
      return
    }
    current = SplitChromeDevRun(run: run, view: view, steps: o["steps"] as? Int ?? 60, step: CGFloat((o["step"] as? NSNumber)?.doubleValue ?? 4))
  }

  private init(run: Int, view: SplitChromeView?, steps: Int, step: CGFloat) {
    self.run = run
    self.view = view
    self.steps = steps
    self.step = step
    dispatchesBefore = view?.dispatches ?? 0
    let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
    observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 2_000_001) { [weak self] _, activity in
      MainActor.assumeIsolated { self?.observe(activity) }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    let made = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    made.tolerance = 0
    RunLoop.main.add(made, forMode: .common)
    timer = made
  }

  private func observe(_ activity: CFRunLoopActivity) {
    let now = CFAbsoluteTimeGetCurrent()
    if activity == .afterWaiting {
      woke = now
    } else if let woke {
      let spent = (now - woke) * 1000
      busy += spent
      longest = max(longest, spent)
      iterations += 1
      self.woke = nil
    }
  }

  private func tick() {
    frame += 1
    if frame <= steps {
      view?.devDragMove(step * CGFloat(frame))
      if frame == steps { view?.devDragEnd() }
      return
    }
    guard frame >= steps + 6 else { return }
    timer?.invalidate()
    if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
    let result: [String: Any] = [
      "busy": busy, "longest": longest, "iterations": iterations, "ms": (CFAbsoluteTimeGetCurrent() - began) * 1000,
      "dispatches": (view?.dispatches ?? 0) - dispatchesBefore, "frames": steps,
    ]
    let run = run
    let json = (try? JSONSerialization.data(withJSONObject: result)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    Task { @MainActor in _ = await SettingsAdapters.js("split.devResult", run, json) }
    if Self.current === self { Self.current = nil }
  }
}
#endif
