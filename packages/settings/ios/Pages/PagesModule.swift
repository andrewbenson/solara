import AppKit
#if !SOLARA_NATIVE_ONLY
import ExpoModulesCore
#endif
import SolaraCore
import SolaraEngine
import SolaraModel
import SolaraOmnibox
import SolaraShell
import SolaraStore
import SolaraUI
import SwiftUI
import Synchronization

#if !SOLARA_NATIVE_ONLY
public class PagesModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraPages")

    Function("available") { () -> Bool in
      NativeSettingsHandle.active
    }

    AsyncFunction("bookmarkScale") { (operation: String, value: String?) -> String in
      MainActor.assumeIsolated { NativePageView.bookmarkScale(operation, value) }
    }.runOnQueue(.main)

    AsyncFunction("devPages") { () -> String in
      MainActor.assumeIsolated { NativePageView.devState() }
    }.runOnQueue(.main)

    #if DEBUG
    AsyncFunction("devHistoryPage") { (profile: String, query: String, cursor: String?, limit: Int, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      Task { @MainActor in
        guard ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1",
          ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"]?.isEmpty == false else {
          reply.reject("ERR_HISTORY_PAGE", "Scratch instance required")
          return
        }
        guard NativeHistoryCatalog.catalog.supportsHistoryPages else {
          reply.resolve(nil)
          return
        }
        do {
          let page = try await NativeHistoryCatalog.catalog.queryHistoryPage(engineProfile: profile, query: query, cursor: cursor, limit: limit)
          reply.resolve(String(decoding: try JSONEncoder().encode(page), as: UTF8.self))
        } catch {
          reply.reject("ERR_HISTORY_PAGE", String(describing: error))
        }
      }
    }.runOnQueue(.main)

    AsyncFunction("devHistorySelect") { (tabId: String, url: String) -> Bool in
      MainActor.assumeIsolated {
        guard ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1",
          ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"]?.isEmpty == false else { return false }
        return NativePageView.devHistorySelect(tabId: tabId, url: url)
      }
    }.runOnQueue(.main)

    AsyncFunction("devHistoryMutation") { (windowId: String, action: String, url: String?) -> Bool in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed(), ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" else { return false }
        return NativePageView.devHistoryMutation(windowId: windowId, action: action, url: url)
      }
    }.runOnQueue(.main)

    AsyncFunction("devBookmarkForm") { (windowId: String, id: String, popover: Bool) -> String in
      MainActor.assumeIsolated {
        guard ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1",
          ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"]?.isEmpty == false else { return "environment" }
        return popover ? NativeBookmarkForms.showExisting(windowId: windowId, id: id) : NativeBookmarkForms.showEditor(windowId: windowId, id: id)
      }
    }.runOnQueue(.main)
    #endif

    AsyncFunction("devDropTarget") { (windowNumber: Int, x: Double, y: Double, type: String) -> String in
      MainActor.assumeIsolated { DropProbe.json(DropProbe.target(windowNumber: windowNumber, x: x, y: y, type: type)) }
    }.runOnQueue(.main)

    AsyncFunction("devViewFrame") { (windowNumber: Int, needle: String) -> String in
      MainActor.assumeIsolated { DropProbe.json(DropProbe.frame(windowNumber: windowNumber, classContains: needle)) }
    }.runOnQueue(.main)

    AsyncFunction("devPageHover") { (key: String?) in
      MainActor.assumeIsolated { NativePageView.devHover(key) }
    }.runOnQueue(.main)

    View(NativePageExpoView.self) {
      Events("onPageEvent")

      Prop("kind") { (view: NativePageExpoView, v: String) in MainActor.assumeIsolated { view.page.setKind(v) } }
      Prop("internalTabId") { (view: NativePageExpoView, v: String?) in MainActor.assumeIsolated { view.page.setInlineTab(v) } }
      Prop("state") { (view: NativePageExpoView, v: String) in MainActor.assumeIsolated { view.page.setState(v) } }

      AsyncFunction("focusSearch") { (view: NativePageExpoView) in MainActor.assumeIsolated { view.page.focusSearch() } }.runOnQueue(.main)
    }
  }
}
#endif

@MainActor
enum PageNetwork {
  static let favicons = PageFavicons(
    load: { url, favicon, profile, dark in
      await NativeHistoryCatalog.favicon(page: url, source: favicon, profileId: profile, dark: dark)
    },
    bundled: { name in NativeSettingsWindow.bundledSiteIcon(name) })
}

#if !SOLARA_NATIVE_ONLY
final class NativePageExpoView: ExpoView {
  let onPageEvent = EventDispatcher()
  let page = NativePageView(frame: .zero)

  required init(appContext: AppContext? = nil) {
    super.init(appContext: appContext)
    page.onPageEvent = { [weak self] body in self?.onPageEvent(body) }
    page.frame = bounds
    page.autoresizingMask = [.width, .height]
    addSubview(page)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    page.isDisplaying ? super.hitTest(point) : nil
  }
}
#endif

final class NativePageView: NSView {
  var onPageEvent: ([String: Any]) -> Void = { _ in }
  var isDisplaying: Bool { !kind.isEmpty }
  private var kind = ""
  private var json = ""
  private var host: NSView?
  private lazy var downloads = DownloadsPageModel()
  private var displayedDownloads: DownloadScope?

  private struct DownloadScope: Equatable {
    let windowId: String
    let profileId: String
  }
  private var downloadsLifecycle: Int?
  private weak var observedDownloadStore: Store?
  private var downloadsListener: Int?
  private lazy var history = HistoryPageModel(catalog: NativeHistoryCatalog.catalog)
  private let bookmarks = BookmarksPageModel(catalog: NativeHistoryCatalog.catalog)
  private var bookmarkEditing: NativeBookmarkEditing?
  private var bookmarkLifecycle: Int?
  private weak var observedBookmarkStore: Store?
  private var bookmarkStoreListener: Int?
  private var observedBookmarkTab: String?
  private var observedBookmarkWindow: String?

  private var inlineTabId: String?
  private var inline = false
  private var internalTabId: String?
  private var internalScope: InternalScope?
  private var historyToken = UUID().uuidString
  private weak var scopeStore: Store?
  private var scopeOwnership = 0
  private var inlineLifecycle: Int?
  private weak var inlineStore: Store?
  private var inlineListener: Int?

  private struct InternalScope: Equatable {
    let tabId: String
    let windowId: String
    let profileId: String
    let engineProfile: String
    let destination: InternalPageDestination

    func hasSamePage(as other: InternalScope) -> Bool {
      tabId == other.tabId && windowId == other.windowId && profileId == other.profileId
        && engineProfile == other.engineProfile && destination.page == other.destination.page
    }

    @MainActor init?(state: BrowserState, tabId: String, window: NSWindow) {
      guard let tab = state.tabs[tabId], !((tab.unloaded ?? false) || (tab.pageIn?.isEmpty == false)),
        ShellDrag.window(tab.windowId) === window,
        state.windows[tab.windowId]?.profileId == tab.profileId,
        let destination = InternalPageDestination(tab: tab) else { return nil }
      self.tabId = tab.id
      windowId = tab.windowId
      profileId = tab.profileId
      engineProfile = state.engineProfile(tab.profileId)
      self.destination = destination
    }
  }
  private let createProfile = CreateProfileFormModel()

  override var isFlipped: Bool { true }

  static let live = NSHashTable<NativePageView>.weakObjects()

  static func inlinePane(tabId: String, window: NSWindow) -> NSView? {
    live.allObjects.first {
      $0.inlineTabId == tabId && $0.window === window && !$0.isHiddenOrHasHiddenAncestor
    }?.superview?.superview
  }

  private var historyMutation: UUID?
  private var clearAdmission: NativeLibraryWindowAdmission?
  private var clearTarget: NativeLibraryTarget?
  #if DEBUG
  private static var historyConfirmations: [String: NSAlert] = [:]
  #endif

  private struct PendingClearData {
    let store: Store
    let generation: Int
    let profileId: String
    let tabId: String
    let admission: NativeLibraryWindowAdmission
    let target: NativeLibraryTarget
  }
  private static var pendingClearData: [String: PendingClearData] = [:]

  static func requestClearData(windowId: String) {
    guard NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store,
      let profileId = store.state.windows[windowId]?.profileId, let tabId = store.state.activeTabId(windowId),
      let window = ShellDrag.window(windowId), let target = NativeLibraryTarget(profile: profileId) else { return }
    let admission = NativeLibraryWindowAdmission(window: window, store: store, workspaceWindow: windowId)
    pendingClearData[windowId] = PendingClearData(store: store, generation: NativeStoreHandle.ownershipGeneration,
      profileId: profileId, tabId: tabId, admission: admission, target: target)
    for view in live.allObjects { view.consumeClearDataRequest() }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    bindInlinePage()
    bindBookmarkScope()
    bindDownloadsScope()
    consumeClearDataRequest()
    if inline { NativePageOverlays.shared.schedule() }
  }

  override func setFrameSize(_ newSize: NSSize) {
    let changed = newSize != frame.size
    super.setFrameSize(newSize)
    if inline, changed { NativePageOverlays.shared.schedule() }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    kind.isEmpty ? nil : super.hitTest(point)
  }

  private func consumeClearDataRequest() {
    Self.pendingClearData = Self.pendingClearData.filter { windowId, request in
      request.admission.current && request.target.current && NativeStoreHandle.store === request.store
        && NativeStoreHandle.ownershipGeneration == request.generation && request.store.state.windows[windowId]?.profileId == request.profileId
        && request.store.state.activeTabId(windowId) == request.tabId
        && request.store.state.tabs[request.tabId].flatMap(InternalPageDestination.init(tab:))?.page == .history
    }
    guard let scope = currentHistoryScope, let pending = Self.pendingClearData[scope.windowId],
      pending.tabId == scope.tabId else { return }
    Self.pendingClearData.removeValue(forKey: scope.windowId)
    openClearData(admission: pending.admission, target: pending.target)
  }

  override init(frame: NSRect) {
    super.init(frame: frame)
    downloads.onEvent = { [weak self] event in
      guard let self, let window = self.window, !self.isHiddenOrHasHiddenAncestor,
        let scope = self.displayedDownloads, scope == self.downloadScope else { return }
      NativeDownloadActions.perform(event, windowId: scope.windowId, profileId: scope.profileId, in: window)
    }
    bookmarks.onEvent = { [weak self] event in self?.send(event) }
    createProfile.onEvent = { [weak self] event in self?.send(event) }
    Self.live.add(self)
    PageProbe.enabled = ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1"
  }

  required init?(coder: NSCoder) { fatalError() }

  static func bookmarkScale(_ operation: String, _ value: String?) -> String {
    let environment = ProcessInfo.processInfo.environment
    guard !LaunchSwitches.shared.distribution, environment["AC_BENCH_BOOKMARKS"] == "1",
      environment["SOLARA_BACKGROUND"] == "1", environment["SOLARA_DATA_DIR"]?.isEmpty == false,
      let view = live.allObjects.first(where: { $0.window != nil && $0.kind == "bookmarks" }) else { return "null" }
    let model = view.bookmarks
    switch operation {
    case "folder": if let value { model.query = ""; model.folderId = value }
    case "query": model.query = value ?? ""
    case "selectAll": model.selected = model.ids
    case "delete":
      let selected = model.selected
      model.selected = []
      if !selected.isEmpty { model.emit(.delete(selected)) }
    case "scroll":
      func scrollViews(_ root: NSView) -> [NSScrollView] {
        (root as? NSScrollView).map { [$0] } ?? root.subviews.flatMap(scrollViews)
      }
      if let scroll = view.host.flatMap({ scrollViews($0).max(by: { $0.bounds.width < $1.bounds.width }) }), let document = scroll.documentView {
        let y = min(max(CGFloat(Double(value ?? "0") ?? 0), 0), max(0, document.bounds.height - scroll.contentView.bounds.height))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
      }
    default: break
    }
    let ids = model.ids
    func scrollViews(_ root: NSView) -> [NSScrollView] {
      (root as? NSScrollView).map { [$0] } ?? root.subviews.flatMap(scrollViews)
    }
    let listScroll = view.host.flatMap { scrollViews($0).max(by: { $0.bounds.width < $1.bounds.width }) }
    let frameItems = PageProbe.items.values.filter { $0.label.hasPrefix("bookmark:") || $0.label.hasPrefix("folder:") || $0.label == "Search bookmarks" }
    let wanted = Set(ids.prefix(6).map { "bookmark:\($0)" })
    let visible = frameItems.filter { $0.frame.maxY > 0 && $0.frame.minY < (view.window?.frame.height ?? 0) }
    let frames: [[String: Any]] = visible.filter { wanted.contains($0.label) || !$0.label.hasPrefix("bookmark:") }.prefix(12).map { ["label": $0.label, "x": $0.frame.minX, "y": $0.frame.minY, "width": $0.frame.width, "height": $0.frame.height] }
    let node = value.flatMap { model.nodes[$0] }
    let output: [String: Any] = ["count": ids.count, "first": ids.first as Any? ?? NSNull(), "folder": model.folderId as Any? ?? NSNull(),
      "query": model.query, "selected": model.selected.count, "frames": frames, "materialized": frameItems.count,
      "scrollY": listScroll?.contentView.bounds.minY as Any? ?? NSNull(),
      "visibleIds": visible.filter { $0.label.hasPrefix("bookmark:") }.map { String($0.label.dropFirst(9)) },
      "firstMaterialized": ids.first.map { id in visible.contains { $0.label == "bookmark:\(id)" } } ?? false,
      "item": node.map { ["id": $0.id, "title": $0.title, "parentId": $0.parentId as Any? ?? NSNull()] } as Any? ?? NSNull()]
    guard let data = try? JSONSerialization.data(withJSONObject: output) else { return "null" }
    return String(decoding: data, as: UTF8.self)
  }

  static func devState() -> String {
    let pages: [[String: Any]] = live.allObjects.filter { $0.window != nil && !$0.kind.isEmpty }.map { view in
      var page: [String: Any] = ["kind": view.kind]
      if let id = view.internalTabId { page["tabId"] = id }
      switch view.kind {
      case "downloads":
        page["query"] = view.downloads.query
        page["shown"] = view.downloads.shown.map(\.id)
      case "history":
        page["query"] = view.history.query
        page["shown"] = view.history.shown
        page["selected"] = view.history.selected.sorted()
        page["clearOpen"] = view.history.clearOpen
      case "bookmarks":
        page["query"] = view.bookmarks.query
        page["shown"] = view.bookmarks.ids
        page["selected"] = view.bookmarks.selected
        page["folder"] = view.bookmarks.folderId ?? NSNull()
        page["undo"] = view.bookmarks.undoCount ?? NSNull()
      default: break
      }
      page["ax"] = axLines(view.host, depth: 0)
      page["frames"] = probeFrames()
      return page
    }
    guard let data = try? JSONSerialization.data(withJSONObject: ["pages": pages + NativeBookmarkForms.probeRows()]), let text = String(data: data, encoding: .utf8) else { return "{}" }
    return text
  }

  #if DEBUG
  static func devHistoryMutation(windowId: String, action: String, url: String?) -> Bool {
    guard let window = ShellDrag.window(windowId) else { return false }
    if ["confirm", "confirmOnQuit", "confirmationOpen"].contains(action) {
      guard let sheet = window.attachedSheet, historyConfirmations[windowId]?.window === sheet else { return false }
      if action == "confirmOnQuit" {
        guard ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" else { return false }
        NSApp.terminate(nil)
      }
      if action != "confirmationOpen" { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
      return action != "confirmOnQuit" || WindowHost.workspaceActivationEpoch == nil
    }
    guard let view = live.allObjects.first(where: { $0.currentHistoryScope?.windowId == windowId }) else { return false }
    switch action {
    case "deleteSelected":
      guard !view.history.selected.isEmpty else { return false }
      view.send(.deleteSelected(view.history.selected.sorted()))
    case "remove":
      guard let url, view.history.shown.contains(url) else { return false }
      view.send(.remove([url]))
    case "openClear":
      view.send(.openClearData)
      return view.history.clearOpen
    case "clearHistory":
      guard view.history.clearOpen, !view.history.clearBusy else { return false }
      view.history.clearBusy = true
      view.send(.clearData(ClearDataRequest(range: .hour, history: true, siteData: false)))
      return view.history.clearOpen && view.history.clearBusy && view.historyMutation != nil
    default:
      return false
    }
    return true
  }

  static func devHistorySelect(tabId: String, url: String) -> Bool {
    guard let view = live.allObjects.first(where: { $0.internalTabId == tabId && $0.currentHistoryScope != nil }),
      view.history.shown.contains(url) else { return false }
    view.history.selected = [url]
    return true
  }
  #endif

  static func devHover(_ key: String?) {
    for view in live.allObjects where view.window != nil {
      view.history.devHover = key
      view.bookmarks.devHover = key
    }
  }

  static func probeFrames() -> [[String: Any]] {
    PageProbe.items.values.map { item in
      ["label": item.label, "x": item.frame.minX, "y": item.frame.minY, "width": item.frame.width, "height": item.frame.height]
    }
  }

  static func axLines(_ element: Any?, depth: Int) -> [String] {
    guard let element = element as? NSAccessibilityElementProtocol & NSObject, depth < 30 else { return [] }
    let role = (element as? NSAccessibilityProtocol)?.accessibilityRole()?.rawValue ?? "?"
    let label = (element as? NSAccessibilityProtocol)?.accessibilityLabel() ?? ""
    var lines = ["\(String(repeating: " ", count: depth))\(role)\(label.isEmpty ? "" : ": \(label)")"]
    for child in (element as? NSAccessibilityProtocol)?.accessibilityChildren() ?? [] { lines += axLines(child, depth: depth + 1) }
    return lines
  }

  func setKind(_ next: String) {
    guard next != kind else { return }
    if kind == "history" { history.leaveScope() }
    kind = next
    bindBookmarkScope()
    bindDownloadsScope()
    host?.removeFromSuperview()
    host = nil
    if next == "history" {
      history = HistoryPageModel(catalog: NativeHistoryCatalog.catalog)
      history.onEvent = { [weak self] event in self?.send(event) }
    }
    let made: NSView? =
      switch next {
      case "downloads": NSHostingView(rootView: DownloadsPageView(model: downloads))
      case "history": NSHostingView(rootView: HistoryPageView(model: history, favicons: PageNetwork.favicons))
      case "bookmarks": NSHostingView(rootView: BookmarksPageView(model: bookmarks, favicons: PageNetwork.favicons))
      case "createProfile": NSHostingView(rootView: CreateProfileFormView(model: createProfile))
      default: nil
      }
    guard let made else { return }
    made.frame = bounds
    made.autoresizingMask = [.width, .height]
    addSubview(made)
    host = made
    if !json.isEmpty { apply() }
  }

  func setState(_ next: String) {
    guard next != json else { return }
    json = next
    apply()
  }

  func setInlineTab(_ tabId: String?) {
    guard inlineTabId != tabId else { return }
    inline = true
    if let inlineListener { inlineStore?.unsubscribe(inlineListener) }
    inlineListener = nil
    inlineStore = nil
    inlineTabId = tabId
    bindInlinePage()
    NativePageOverlays.shared.schedule()
  }

  private func bindInlinePage() {
    guard inline else { return }
    if window != nil && inlineTabId != nil {
      if inlineLifecycle == nil {
        inlineLifecycle = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.refreshInlinePage() }
      }
    } else {
      if let inlineLifecycle { NativeStoreHandle.unsubscribeLifecycle(inlineLifecycle) }
      inlineLifecycle = nil
    }
    refreshInlinePage()
  }

  private func refreshInlinePage() {
    let store = window != nil && inlineTabId != nil && NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    if inlineStore !== store {
      if let inlineListener { inlineStore?.unsubscribe(inlineListener) }
      inlineStore = store
      if let store, let tabId = inlineTabId {
        inlineListener = store.subscribe { [weak self, weak store] commit in
          guard commit.changes.tabs.upserted.contains(tabId) || commit.changes.tabs.removed.contains(tabId)
            || ThemeScopeProjection.mayChange(commit.changes) else { return }
          DispatchQueue.main.async {
            guard let self, let store, self.inlineStore === store else { return }
            self.refreshInlinePage()
          }
        }
      } else {
        inlineListener = nil
      }
    }
    if let inlineTabId, let state = store?.state {
      updateInternalPage(tabId: inlineTabId, state: state)
    } else {
      internalScope = nil
      internalTabId = nil
      scopeStore = nil
      historyToken = UUID().uuidString
      historyMutation = nil
      clearAdmission = nil
      clearTarget = nil
      setKind("")
    }
  }

  func updateInternalPage(tabId: String, state: BrowserState) {
    let scope = window.flatMap { InternalScope(state: state, tabId: tabId, window: $0) }
    let store = NativeStoreHandle.store
    let ownership = NativeStoreHandle.ownershipGeneration
    if internalScope != scope || scopeStore !== store || scopeOwnership != ownership {
      let old = internalScope
      let samePage = scopeStore === store && scopeOwnership == ownership
        && scope.map { old?.hasSamePage(as: $0) == true } == true
      scopeStore = store
      scopeOwnership = ownership
      internalScope = scope
      if !samePage {
        historyToken = UUID().uuidString
        historyMutation = nil
        clearAdmission = nil
        clearTarget = nil
        if kind == "history" {
          history.clearBusy = false
          history.clearError = nil
          history.clearOpen = false
        }
      }
      if old?.profileId != scope?.profileId || old?.engineProfile != scope?.engineProfile { setKind("") }
    }
    internalTabId = tabId
    let next = scope?.destination.page.rawValue ?? ""
    setKind(next)
    guard let scope, let window = state.windows[scope.windowId] else { return }
    let dark = ThemeScopeProjection.project(state, windowId: window.id, pageProfileId: scope.profileId).dark
    let theme = PageTheme(dark: dark, tokens: [:])
    switch scope.destination.page {
    case .bookmarks:
      if bookmarks.theme != theme { bookmarks.theme = theme }
    case .downloads:
      if downloads.theme != theme { downloads.theme = theme }
    case .history:
      let profileName = state.profileOrder.count > 1
        ? (window.incognito ? "Incognito" : state.profiles[scope.profileId]?.name ?? state.profiles[state.settings.defaultProfileId]?.name)
        : nil
      history.setScope(profileId: scope.profileId, engineProfile: scope.engineProfile, profileName: profileName,
        query: scope.destination.query, theme: theme, pageID: historyToken)
    }
    consumeClearDataRequest()
  }

  func focusSearch() {
    switch kind {
    case "downloads": downloads.focusRequest += 1
    case "history": history.focusRequest += 1
    case "bookmarks": bookmarks.focusRequest += 1
    default: break
    }
  }

  private func apply() {
    switch kind {
    case "createProfile": createProfile.apply(json: json)
    default: break
    }
    consumeClearDataRequest()
  }

  private var downloadScope: DownloadScope? {
    guard kind == "downloads", NativeStoreHandle.ownsWorkspace, let state = NativeStoreHandle.store?.state,
      let window, let tab = internalTabId.flatMap({ state.tabs[$0] }), ShellDrag.window(tab.windowId) === window,
      state.windows[tab.windowId]?.profileId == tab.profileId,
      InternalPageDestination(tab: tab)?.page == .downloads else { return nil }
    return DownloadScope(windowId: tab.windowId, profileId: tab.profileId)
  }

  private func bindDownloadsScope() {
    if kind == "downloads", window != nil {
      if downloadsLifecycle == nil {
        downloadsLifecycle = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.refreshDownloads() }
      }
    } else if let downloadsLifecycle {
      NativeStoreHandle.unsubscribeLifecycle(downloadsLifecycle)
      self.downloadsLifecycle = nil
    }
    refreshDownloads()
  }

  private func refreshDownloads() {
    let store = kind == "downloads" && window != nil && NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    if observedDownloadStore !== store {
      if let downloadsListener { observedDownloadStore?.unsubscribe(downloadsListener) }
      observedDownloadStore = store
      downloadsListener = store?.subscribe { [weak self, weak store] commit in
        let changes = commit.changes
        guard changes.downloads || !changes.windows.isEmpty || !changes.tabs.isEmpty || !changes.profiles.isEmpty else { return }
        DispatchQueue.main.async {
          guard let self, let store, self.observedDownloadStore === store else { return }
          self.refreshDownloads()
        }
      }
    }
    let scope = downloadScope
    if displayedDownloads != scope {
      displayedDownloads = scope
      downloads.downloads = []
    }
    let next = scope.flatMap { store?.state.visibleDownloads(in: $0.windowId) }?.map(DownloadRowState.init) ?? []
    if downloads.downloads != next { downloads.downloads = next }
  }

  private var currentHistoryScope: InternalScope? {
    guard kind == "history", !isHiddenOrHasHiddenAncestor, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen,
      scopeOwnership == NativeStoreHandle.ownershipGeneration, let scopeStore, scopeStore === NativeStoreHandle.store,
      let window, let tabId = internalTabId,
      let scope = InternalScope(state: scopeStore.state, tabId: tabId, window: window), scope == internalScope,
      !scopeStore.memory.closingWindows.contains(scope.windowId), scopeStore.state.windows[scope.windowId]?.keptOnClose != true else { return nil }
    return scope
  }

  private func openClearData(admission: NativeLibraryWindowAdmission, target: NativeLibraryTarget) {
    clearAdmission = admission
    clearTarget = target
    history.clearOpen = true
  }

  private func send(_ event: HistoryPageEvent) {
    guard let scope = currentHistoryScope else {
      if case .clearData = event { history.clearBusy = false }
      return
    }
    if case .open(let url, let mode) = event {
      guard let data = try? JSONSerialization.data(withJSONObject: ["url": url, "mode": mode.rawValue]) else { return }
      _ = NativeWorkspaceCommands.perform("openBookmarkItems", arg: String(decoding: data, as: UTF8.self), windowId: scope.windowId)
      return
    }
    guard historyMutation == nil else {
      if case .clearData = event { history.clearBusy = false }
      return
    }
    let target: NativeLibraryTarget?
    if case .clearData = event { target = clearTarget }
    else { target = NativeLibraryTarget(profile: scope.profileId) }
    guard let window, let target, target.current, target.profile.utf16.elementsEqual(scope.profileId.utf16),
      target.engine.utf16.elementsEqual(scope.engineProfile.utf16),
      target.store.state.ui.focusedWindowId == scope.windowId,
      target.store.state.activeTabId(scope.windowId) == scope.tabId else {
      if case .clearData = event {
        history.clearBusy = false
        history.clearError = BrowsingDataResult.stale.message
      }
      return
    }
    let admission: NativeLibraryWindowAdmission
    switch event {
    case .openClearData:
      openClearData(admission: NativeLibraryWindowAdmission(window: window, store: target.store, workspaceWindow: scope.windowId), target: target)
      return
    case .clearData:
      guard let captured = clearAdmission, captured.current else {
        history.clearBusy = false
        history.clearError = BrowsingDataResult.stale.message
        return
      }
      admission = captured
    default:
      admission = NativeLibraryWindowAdmission(window: window, store: target.store, workspaceWindow: scope.windowId)
    }
    let token = historyToken
    let request = UUID()
    let now = Date()
    let retired = Mutex(false)
    let listener = target.store.subscribe { commit in
      let state = commit.state
      guard let window = state.windows[scope.windowId], window.profileId == scope.profileId,
        let tab = state.tabs[scope.tabId], tab.windowId == scope.windowId, tab.profileId == scope.profileId,
        state.profiles[scope.profileId] != nil, state.engineProfile(scope.profileId).utf16.elementsEqual(scope.engineProfile.utf16),
        InternalPageDestination(tab: tab)?.page == .history else {
        retired.withLock { $0 = true }
        return
      }
    }
    historyMutation = request
    let isCurrent = { [weak self, weak window] in
      guard let self, let window else { return false }
      return target.current && admission.current && !retired.withLock { $0 }
        && self.historyToken == token && self.historyMutation == request
        && self.currentHistoryScope?.hasSamePage(as: scope) == true && self.window === window
    }
    Task { @MainActor [weak self, weak window] in
      defer {
        target.store.unsubscribe(listener)
        if self?.historyMutation == request {
          self?.historyMutation = nil
          self?.history.clearBusy = false
        }
      }
      guard isCurrent(), let window else { return }
      switch event {
      case .open, .openClearData:
        break
      case .remove(let urls), .deleteSelected(let urls):
        if case .deleteSelected = event {
          guard window.attachedSheet == nil else { return }
          let alert = NSAlert()
          alert.messageText = "Remove selected items?"
          alert.informativeText = "Are you sure you want to delete these pages from your history?"
          alert.addButton(withTitle: "Remove").hasDestructiveAction = true
          alert.addButton(withTitle: "Cancel")
          #if DEBUG
          Self.historyConfirmations[scope.windowId] = alert
          #endif
          let response = await alert.beginSheetModal(for: window)
          #if DEBUG
          if Self.historyConfirmations[scope.windowId] === alert { Self.historyConfirmations[scope.windowId] = nil }
          #endif
          guard response == .alertFirstButtonReturn, isCurrent() else { return }
        }
        let result = await target.remove(urls: urls, isCurrent: isCurrent)
        guard isCurrent() else { return }
        if result == .completed {
          self?.history.selected.subtract(urls)
        } else if let message = result.message, window.attachedSheet == nil {
          let alert = NSAlert()
          alert.messageText = result == .legacyHistory ? "Safe Mode" : "Couldn't Remove History"
          alert.informativeText = message
          alert.addButton(withTitle: "OK")
          alert.beginSheetModal(for: window, completionHandler: nil)
        }
      case .clearData(let input):
        let result = await target.clear(kinds: input.kinds, since: input.range.since(now), isCurrent: isCurrent)
        guard self?.historyMutation == request else { return }
        if result == .completed { self?.history.clearOpen = false }
        else { self?.history.clearError = result.message }
      }
    }
  }

  private func bindBookmarkScope() {
    if kind == "bookmarks", window != nil {
      if bookmarkLifecycle == nil {
        bookmarkLifecycle = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.refreshBookmarkScope() }
      }
    } else if let bookmarkLifecycle {
      NativeStoreHandle.unsubscribeLifecycle(bookmarkLifecycle)
      self.bookmarkLifecycle = nil
    }
    refreshBookmarkScope()
  }

  private func observeBookmarkScope(_ store: Store?, tabId: String?, windowId: String?) {
    guard observedBookmarkStore !== store || observedBookmarkTab != tabId || observedBookmarkWindow != windowId else { return }
    if let bookmarkStoreListener { observedBookmarkStore?.unsubscribe(bookmarkStoreListener) }
    observedBookmarkStore = store
    observedBookmarkTab = tabId
    observedBookmarkWindow = windowId
    bookmarkStoreListener = store?.subscribe { [weak self, weak store] commit in
      let changes = commit.changes
      let tabChanged = tabId.map { changes.tabs.upserted.contains($0) || changes.tabs.removed.contains($0) } ?? false
      let windowChanged = windowId.map { changes.windows.upserted.contains($0) || changes.windows.removed.contains($0) } ?? false
      guard tabChanged || windowChanged || !changes.profiles.isEmpty || changes.settingsChanged.contains("defaultProfileId") else { return }
      DispatchQueue.main.async {
        guard let self, let store, self.observedBookmarkStore === store else { return }
        self.refreshBookmarkScope()
      }
    }
  }

  private func refreshBookmarkScope() {
    let store = kind == "bookmarks" && window != nil && NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    let tab = internalTabId.flatMap { store?.state.tabs[$0] }
    observeBookmarkScope(store, tabId: store == nil ? nil : internalTabId, windowId: tab?.windowId)
    if kind == "bookmarks", window == nil { return }
    guard let window, let tab, ShellDrag.window(tab.windowId) === window,
      let editing = NativeBookmarkEditing(windowId: tab.windowId),
      editing.store.state.windows[tab.windowId]?.profileId == tab.profileId,
      InternalPageDestination(tab: tab)?.page == .bookmarks else {
      if bookmarkEditing != nil { bookmarks.clearScope() }
      bookmarkEditing = nil
      return
    }
    if bookmarkEditing?.live != true || bookmarkEditing?.target != editing.target {
      bookmarks.setScope(profileId: editing.profile, engineProfile: editing.target.engine)
    }
    bookmarkEditing = editing
  }

  private func send(_ event: BookmarksPageEvent) {
    let scope = bookmarks.scopeGeneration
    refreshBookmarkScope()
    guard bookmarks.scopeGeneration == scope, window != nil, !isHiddenOrHasHiddenAncestor, let editing = bookmarkEditing else { return }
    let windowId = editing.windowId
    switch event {
    case .open(let id, let mode): NativeBookmarkCommands.openItem(id, mode: mode.rawValue, windowId: windowId)
    case .openAll(let id, let newWindow): NativeBookmarkCommands.openItem(id, mode: newWindow ? "window" : "tabs", folder: true, windowId: windowId)
    case .edit(let id): NativeBookmarkForms.edit(windowId: windowId, id: id)
    case .addGroup(let id):
      if let snapshot = editing.snapshot() { NativeBookmarkCommands.addFolderToSidebar(id, editing: editing, snapshot: snapshot) }
    case .restoreArc(let id): _ = NativeWorkspaceCommands.perform("restoreArcFolders", arg: id, windowId: windowId)
    case .delete(let ids):
      writeBookmarks([.init(method: "removeBookmarks", args: [JSONValue(ids)])], editing: editing, onSuccess: { model, receipt in
        if let removed = receipt.results.first { model.recordRemoval(removed) }
      })
    case .undo:
      guard let undo = bookmarks.beginUndo() else { return }
      writeBookmarks([.init(method: "restoreBookmarks", args: [undo.removed])], editing: editing,
        onError: { $0.finishUndo(undo, restored: false) }) { model, _ in model.finishUndo(undo, restored: true) }
    case .move(let ids, let drop, let listed):
      guard let snapshot = editing.snapshot(),
        let mutations = BookmarkPageEdits.moves(ids, to: drop, listed: listed), !mutations.isEmpty else { return }
      let nodes = snapshot.document["nodes"]?.object ?? [:]
      let parent: String
      var conditions: [BookmarkMutation] = []
      switch drop {
      case .into(let id): parent = id
      case .at(let id, _):
        parent = id
        conditions = [.init(method: "expectChildren", args: [.string(editing.profile), .string(id), JSONValue(listed)])]
      }
      guard nodes[parent]?["kind"] == "folder" else { return }
      let moving = Set(ids)
      var ancestors: Set<String> = []
      var cursor: String? = parent
      while let id = cursor {
        guard !moving.contains(id), ancestors.insert(id).inserted else { return }
        cursor = nodes[id]?["parentId"]?.string
      }
      var expected: JSONObject = [:]
      for id in ancestors.union(moving) {
        guard let node = nodes[id], !moving.contains(id) || node["parentId"]?.string != nil else { return }
        expected[id] = node
      }
      conditions.append(.init(method: "expectBookmarkNodes", args: [.object(expected)]))
      writeBookmarks(conditions + mutations, editing: editing, binding: snapshot.binding)
    case .addBookmark(let parent): NativeBookmarkForms.edit(windowId: windowId, id: nil, parent: parent)
    case .addFolder(let parent): NativeBookmarkForms.edit(windowId: windowId, id: nil, folder: true, parent: parent)
    case .importBookmarks: NativeImportWindow.open()
    }
  }

  private func writeBookmarks(_ mutations: [BookmarkMutation], editing: NativeBookmarkEditing, binding: BookmarkWriterBinding? = nil,
    onError: @escaping (BookmarksPageModel) -> Void = { _ in }, onSuccess: @escaping (BookmarksPageModel, BookmarkReceipt) -> Void = { _, _ in }
  ) {
    let tabId = internalTabId
    let pageScope = bookmarks.scopeGeneration
    let currentBinding = binding ?? (try? NativeBookmarkOwner.displayCurrent?.binding(profile: editing.profile))
    Task { [weak self] in
      @MainActor func model() -> BookmarksPageModel? {
        guard let self, internalTabId == tabId, bookmarks.scopeGeneration == pageScope, editing.live else { return nil }
        return bookmarks
      }
      do {
        let receipt = try await editing.write(mutations, binding: currentBinding)
        if let model = model() { onSuccess(model, receipt) }
      } catch {
        if let model = model() { onError(model) }
        editing.report(error)
      }
    }
  }

  private func send(_ event: CreateProfileEvent) {
    switch event {
    case .create(let name, let color, let shareWith): onPageEvent(["kind": "create", "name": name, "color": color, "shareWith": shareWith ?? NSNull()])
    case .cancel: onPageEvent(["kind": "cancel"])
    }
  }
}

#if SOLARA_PROBES
@MainActor
public extension PagesRead {
  static func snapshot() -> [[String: Any]] {
    guard let data = NativePageView.devState().data(using: .utf8),
      let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let pages = state["pages"] as? [[String: Any]] else { return [] }
    var result: [[String: Any]] = []
    for page in pages.prefix(16) {
      var row: [String: Any] = [:]
      for key in ["kind", "query", "shown", "selected", "clearOpen", "folder", "undo", "name", "url", "valid", "frames"] {
        if let value = page[key] { row[key] = value }
      }
      result.append(row)
    }
    return result
  }
}
#endif
