import AppKit
import SolaraCore
import SolaraModel
import SolaraOmnibox
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
enum NativeWorkspaceCommands {
  #if DEBUG
  private struct CloseWarningProbe {
    let windowId: String
    var title: String?
    var detail: String?
    var held = false
    var decide: ((NSApplication.ModalResponse) -> Void)?
    var alert: NSAlert?
  }
  private static var closeWarningProbe: CloseWarningProbe?

  static func devCloseWarning(_ windowId: String, action: String) -> String? {
    guard SolaraCoreTestHooksAllowed(), ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" else { return nil }
    if action == "arm" || action == "hold" {
      closeWarningProbe = CloseWarningProbe(windowId: windowId, held: action == "hold")
    }
    guard let probe = closeWarningProbe, probe.windowId == windowId else { return nil }
    if action == "confirm" || action == "clear" {
      closeWarningProbe = nil
      probe.decide?(action == "confirm" ? .alertFirstButtonReturn : .alertSecondButtonReturn)
    }
    return action == "detail" ? probe.detail : probe.title
  }

  static func devSyncedCloseSheet(_ windowId: String, button: Int, suppress: Bool) async -> [String: Any] {
    guard SolaraCoreTestHooksAllowed(), ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1",
      let store = WorkspaceWrites.store, [1, 2, 3].contains(button) else { return ["ok": false] }
    closeWarningProbe = CloseWarningProbe(windowId: windowId, held: true)
    _ = perform("closeWindow", windowId: windowId)
    let deadline = Date().addingTimeInterval(8)
    while closeWarningProbe?.decide == nil, Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
    guard let probe = closeWarningProbe, probe.windowId == windowId, let decide = probe.decide else {
      closeWarningProbe = nil
      return ["ok": false, "error": "no sheet"]
    }
    closeWarningProbe = nil
    probe.alert?.suppressionButton?.state = suppress ? .on : .off
    decide(NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + button - 1))
    let closing = Date().addingTimeInterval(8)
    while store.state.windows[windowId] != nil, Date() < closing { try? await Task.sleep(nanoseconds: 100_000_000) }
    return ["ok": true, "title": probe.title as Any? ?? NSNull(), "buttons": probe.alert?.buttons.map(\.title) ?? [],
      "closed": store.state.windows[windowId] == nil, "setting": store.state.settings.string("syncedWindowClose") as Any? ?? NSNull()]
  }
  #endif

  private static var pending: Set<String> = []
  private struct WindowSheet {
    let alert: NSAlert
    weak var window: NSWindow?
    let observer: NSObjectProtocol?
    let receipt: UUID
  }
  private static var sheets: [String: WindowSheet] = [:]
  private static var reservedCloses: Set<String> = []
  private static var closeWarningScans: [String: UUID] = [:]
  private struct NewTabFocus {
    let tabId: String
    let generation: Int?
    let ownership: Int
    let request: UUID
    let responder: ObjectIdentifier?
    let editorDelegate: ObjectIdentifier?
  }
  private static var newTabFocus: [String: NewTabFocus] = [:]
  private struct PanelFocus {
    let tabId: String?
    let generation: Int
    let ownership: Int
    let request: UUID
  }
  private static var panelFocus: [String: PanelFocus] = [:]
  private struct FindFocus {
    let windowId: String
    let tabId: String
    let generation: Int
    let ownership: Int
  }
  private static var findFocus: [Int: FindFocus] = [:]
  private static var expiredFindRequests: [Int] = []
  private static var lastFindRequest = 0
  private static var batteryToastObserver: NSObjectProtocol?
  private static var menuLifecycle: Int?
  private static var menuListener: Int?
  private static var menuStore: Store?
  private static let menuProduct = Bundle.main.productName

  private static weak var urlStore: Store?
  private static var urlStoreListener: Int?
  private static var urlLifecycle: Int?
  private static var launchLinksObserver: NSObjectProtocol?

  private static func observeApplicationURLs() {
    let store = NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    guard urlStore !== store else { return }
    if let urlStoreListener { urlStore?.unsubscribe(urlStoreListener) }
    urlStore = store
    let generation = NativeStoreHandle.ownershipGeneration
    urlStoreListener = store?.subscribe { [weak store] commit in
      for case .openSettings(let pane) in commit.effects {
        DispatchQueue.main.async {
          guard let store, store === NativeStoreHandle.store, NativeStoreHandle.ownsWorkspace,
            NativeStoreHandle.ownershipGeneration == generation, !NativeStoreHandle.frozen else { return }
          NativeSettingsWindow.openFromURL(pane: pane)
        }
      }
    }
  }

  private static func openExternalLinks(_ urls: [String], pointer: NSPoint, profileId: String?, origin: NSRunningApplication?) -> Bool {
    guard let store = WorkspaceWrites.store else { return false }
    guard let epoch = WindowHost.workspaceActivationEpoch else { return true }
    let generation = NativeStoreHandle.ownershipGeneration
    let route = profileId == nil ? SolaraCoreWebView.routeLinkTabs(urls) : [:]
    let engineProfile = route["profile"] as? String
    let adopt = (route["adoptIds"] as? [Any] ?? []).map { $0 as? String }
    let dismissed = Set(route["dismissed"] as? [Int] ?? [])
    guard WorkspaceWrites.store === store, NativeStoreHandle.ownershipGeneration == generation,
      WindowHost.workspaceActivationEpoch == epoch else { return true }
    var focus: String?
    let before = store.state
    guard (try? store.transact { session in
      let blocked = urls.indices.filter { !ExternalLinkDelivery.permits(urls[$0], settings: session.state.settings) }
      focus = session.openExternalLinks(urls, engineProfile: engineProfile, profileId: profileId, adoptIds: adopt, dismissed: dismissed.union(blocked),
        pointer: [Double(pointer.x), Double(pointer.y)])
    }) != nil else { return true }
    guard WorkspaceWrites.store === store, NativeStoreHandle.ownershipGeneration == generation,
      WindowHost.workspaceActivationEpoch == epoch else { return true }
    materializeChanges(before: before, after: store.state)
    if let id = store.state.windowOrder.first(where: { before.windows[$0] == nil && store.state.windows[$0]?.isSmall == true }) {
      NativeLittleSolara.host(id)?.rememberOrigin(origin)
    }
    if let focus, before.windows[focus] != nil, WorkspaceWrites.store === store,
      NativeStoreHandle.ownershipGeneration == generation, WindowHost.workspaceActivationEpoch == epoch,
      store.state.windows[focus] != nil, !store.memory.closingWindows.contains(focus) {
      ShellScripting.showWindow(focus)
    }
    FrameUpdates.flush()
    return true
  }

  private static let utilityCommands: Set<String> = ["openSettings", "keyboardShortcuts", "importBrowserData"]
  private static let profileCommands: Set<String> = ["switchProfile", "nextProfile", "previousProfile", "newProfile", "openProfileMenu"]

  static func installApplicationURLs() {
    guard urlLifecycle == nil else { return }
    OpenURLInbox.nativeAdmission = {
      guard let store = WorkspaceWrites.store, let epoch = WindowHost.workspaceActivationEpoch else { return { _ in nil } }
      let receipt = ExternalLinkDelivery(ownership: NativeStoreHandle.ownershipGeneration, settings: store.state.settings)
      return { [weak store] urls in
        guard let store, WorkspaceWrites.store === store, WindowHost.workspaceActivationEpoch == epoch else { return nil }
        return receipt.deliver(urls, ownership: NativeStoreHandle.ownershipGeneration, settings: store.state.settings)
      }
    }
    OpenURLInbox.nativeDeliver = { urls, pointer, profileId, origin in
      openExternalLinks(urls, pointer: pointer, profileId: profileId, origin: origin)
    }
    launchLinksObserver = NotificationCenter.default.addObserver(forName: SolaraCoreHost.launchLinksDidBecomeReady, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { OpenURLInbox.flushPending() }
    }
    urlLifecycle = NativeStoreHandle.subscribeLifecycle {
      observeApplicationURLs()
      OpenURLInbox.flushPending()
    }
  }

  static func install() {
    ShortcutsAdapter.install()
    NativeNewTabBar.start()
    NativeCommandPanels.start()
    NativeOmniboxSources.shared.start()
    if menuLifecycle == nil {
      menuLifecycle = NativeStoreHandle.subscribeLifecycle { bindMenus() }
    }
    NativeBookmarkCommands.installMenu()
    NativePinnedPageCommands.start()
    NativeTabReveal.install()
    if batteryToastObserver == nil {
      batteryToastObserver = NotificationCenter.default.addObserver(forName: Notification.Name("SolaraBatterySaverChanged"),
        object: nil, queue: .main) { note in
        let enabled = note.userInfo?["enabled"] as? Bool == true
        MainActor.assumeIsolated {
          guard let store = WorkspaceWrites.store, let windowId = store.state.ui.focusedWindowId,
            store.state.windows[windowId] != nil else { return }
          let toast = SplitToastSpec(id: -1_100_000, title: enabled ? "Battery Saver Mode Activated" : "Battery Saver Mode Deactivated",
            message: enabled ? "Busy background tabs are paused." : nil, icon: enabled ? "battery.25" : "battery.100.bolt",
            action: enabled ? "Settings" : nil)
          NativeSplitChrome.showNativeToast(toast, windowId: windowId,
            action: enabled ? { NativeSettingsWindow.openFromURL(pane: "advanced") } : nil)
        }
      }
    }
    NativeDownloadsPanel.start()
    NativeDownloadReceiver.start()
    ToolbarView.commandURLFocusAllowed = { NativeCommandBarFocus.developerAllowed($0, field: $1) }
    ToolbarView.commandURLDidFocus = { NativeCommandBarFocus.developerDidFocus($0, field: $1) }
    for command in WorkspaceMenuCommand.commands.union(ViewMenuCommand.commands).union(PageMenuCommand.commands).union(FindMenuCommand.commands).union(BookmarkMenuCommand.commands).union(NativeBookmarkCommands.formCommands).union(CopyLinkCommand.commands).union(BrowserServiceCommand.commands).union(TabFocusCommand.commands).union(["togglePageEngine"]).union(PinnedPageCommand.commands).union(NativeSidebarMenus.commands).union(utilityCommands).union(profileCommands).union(["focusCommandBar", "cast", "restoreArcFolders", "showHistory", "manageBookmarks", "clearBrowsingData", "toggleDeveloperMode", "addBookmarkToFolder"]) {
      NativeMenuCommands.argumentHandlers[command] = { arg, windowId in perform(command, arg: arg, windowId: windowId) }
    }
    NativeMenuCommands.keepsMenuDispatch = ViewMenuCommand.commands.union(PageMenuCommand.commands).union(BookmarkMenuCommand.commands).union(NativeBookmarkCommands.formCommands).union(CopyLinkCommand.commands).union(BrowserServiceCommand.commands).union(TabFocusCommand.commands).union(["showHistory", "manageBookmarks"])
    NativeMenuCommands.sidebarPositionInWindow = { NativeWindowShell.nativeLayoutActive($0) }
    NativeMenuCommands.browserRow = { command, arg, windowId in
      browserMenuRow(command, arg: arg, windowId: windowId).map { ($0.enabled, $0.checked, $0.title) }
    }
    NativeMenuCommands.workspaceAvailability = { command, arg, windowId in
      if command == "findInPage", windowId == NativeSettingsWindow.windowId { return true }
      if command == "returnToPinnedUrl" { return NativePinnedPageCommands.available(windowId: windowId) }
      guard WorkspaceMenuCommand.commands.contains(command) else { return nil }
      guard NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store else {
        return command == "reopenClosedTab" || command == "reopenClosedWindow" ? false : nil
      }
      if command == "closeTab", (windowId == nil && WindowHost.hasClosableForeignKeyWindow || windowId.map(CommandRoute.utilityWindowIds.contains) == true) { return true }
      return WorkspaceMenuCommand.available(command, arg: arg, windowId: windowId, state: store.state, closing: store.memory.closingWindows)
    }
    NativeMenuCommands.quitFacts = {
      let state = NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store?.displayState : nil
      return (state?.settings.bool("warnBeforeQuitting") ?? false,
              state?.downloads.filter { $0.state == "downloading" }.count ?? 0)
    }
    NativeMenuCommands.suppressQuitWarning = {
      guard let store = WorkspaceWrites.store else { return }
      _ = try? store.dispatch(Command("updateSettings", [["warnBeforeQuitting": false]]), origin: .native)
    }
    PageIssuer.rendererCloseAllowed = { store, tabId in
      guard WorkspaceWrites.store === store, WindowHost.canSyncWorkspaceWindows,
        let windowId = store.state.tabs[tabId]?.windowId else { return false }
      return !reservedCloses.contains(windowId) && !store.memory.closingWindows.contains(windowId)
    }
    WindowHost.cancelWorkspaceCloseWarnings = { cancelCloseWarnings() }
    WindowHost.retainedSplitResponder = retainedSplitResponder
    WindowHost.closeRequest = { id in perform("closeWindow", windowId: id) }
    WindowHost.workspaceEvent = { id, event in
      guard NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen, let store = NativeStoreHandle.store,
        store.state.windows[id] != nil else { return }
      let window = JSONValue.string(id)
      let command: Command
      switch event {
      case .focused:
        NativeNewTabBar.dismissNewTabPanels(except: id)
        command = Command("setFocusedWindow", [window])
      case .frame(let frame): command = Command("setWindowFrame", [window, .array(frame.map(JSONValue.number))])
      case .fullScreen(let on): command = Command("setWindowFullScreen", [window, .bool(on)])
      case .closed:
        NativeWorkspaceWindows.recordPhysicalClose(id, store: store)
        return
      }
      store.enqueueSequenced(command, origin: .native)
    }
  }

  private static func browserMenuRow(_ command: String, arg: String?, windowId: String?) -> BrowserMenuRow? {
    guard NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store else { return nil }
    if command == "closeTab", windowId == nil, WindowHost.hasClosableForeignKeyWindow { return nil }
    let state = store.state
    let window = windowId.flatMap { state.windows[$0] }
    let peek = window.flatMap { state.peeks[$0.id]?.tabId }
    let tabId = peek ?? window.flatMap { state.activeTabId($0.id) }
    let page = tabId.flatMap { state.tabs[$0] }
    let destination = page.map { $0.navigation?.url ?? $0.url } ?? ""
    let internalPage = SettingsOpening.internalPage(of: destination, isAppScheme: isAppScheme) != nil
    let live = tabId.flatMap { state.live[$0] }
    let holder = page?.pageIn ?? tabId
    var back = false
    var forward = false
    if command == "back" || command == "forward", let page, let holder {
      let history = store.menuHistoryFacts(holder)
      let opener = page.openerId.flatMap { state.tabs[$0] }
      let holderLive = state.live[holder]
      let openerBack = history.historyKnown && holderLive != nil && opener?.windowId == page.windowId && opener?.profileId == page.profileId
        && peek == nil && Splits.splitOf(state, page.id) == nil && !state.inPinnedContainer(page.id)
      back = !history.newTabShown && (holderLive?.canGoBack == true || NativeEngineCommands.hasBack(holder)
        || history.backToNewTab || openerBack)
      forward = store.menuHistoryFacts(page.id).newTabShown || live?.canGoForward == true
    }
    let engine = command == "togglePageEngine" ? tabId.map { store.pageEngine($0, in: state) } ?? "chromium" : "chromium"
    let bookmarked = command == "bookmarkPage" && NativeBookmarkCommands.isBookmarked(page?.url, windowId: window?.id)
    let context = BrowserMenuContext(state: state, windowId: windowId, pageId: tabId, opensPeek: peek != nil, internalPage: internalPage,
      loading: live?.isLoading == true, back: back, forward: forward, engine: engine, bookmarked: bookmarked, product: menuProduct)
    return context.row(command, arg: arg)
  }

  private static func bindMenus() {
    let store = NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    guard store !== menuStore else { return }
    if let menuListener { menuStore?.unsubscribe(menuListener) }
    menuStore = store
    menuListener = store?.subscribe { [weak store] commit in
      let changes = commit.changes
      let history = !changes.lists.isDisjoint(with: ["closedTabs", "closedWindows", "closedGroups"])
      let destinations = !changes.windows.isEmpty || !changes.profiles.isEmpty || !changes.tabs.isEmpty
        || !changes.lists.isDisjoint(with: ["profileOrder", "windowOrder", "ui"])
        || changes.settingsChanged.contains("defaultProfileId") || changes.settingsRemoved.contains("defaultProfileId")
      let undo = changes.settingsChanged.contains("undoReopensClosedTab") || changes.settingsRemoved.contains("undoReopensClosedTab")
      guard history || destinations || undo else { return }
      Task { @MainActor in
        guard let store, menuStore === store else { return }
        if history { refreshHistoryMenu() }
        if destinations { refreshDestinations() }
        if undo { refreshMenuUndo() }
      }
    }
    refreshHistoryMenu()
    refreshDestinations()
    refreshMenuUndo()
  }

  private static func refreshMenuUndo() {
    ShellMenus.setUndoReopensClosedTab(menuStore?.state.settings.bool("undoReopensClosedTab") ?? false)
  }

  private static func refreshDestinations() {
    guard let store = menuStore else {
      ShellMenus.setWorkspaceDestinations(profiles: [], windows: [])
      NativeBookmarkCommands.setMenuProfile(nil, engine: nil)
      return
    }
    let state = store.state
    let menu = WorkspaceMenuDestinations(state: state, windowId: state.ui.focusedWindowId, closing: store.memory.closingWindows)
    ShellMenus.setWorkspaceDestinations(profiles: menu.profiles.map { ($0.id, $0.title, $0.current) },
                                        windows: menu.windows.map { ($0.id, $0.title) })
    NativeBookmarkCommands.setMenuProfile(menu.bookmarkProfile, engine: state.engineProfile(menu.bookmarkProfile))
  }

  static func littleProfileMenu(windowId: String, store: Store) {
    let state = store.state
    guard WorkspaceWrites.store === store, let window = state.windows[windowId],
      window.isSmall, !store.memory.closingWindows.contains(windowId) else { return }
    let profiles = WorkspaceMenuDestinations.profileRows(state: state, window: window)
    guard !profiles.isEmpty else { return }
    let shortcuts = ShortcutsAdapter.hints
    let rows: [[String: Any]] = profiles.map { profile in
      var row: [String: Any] = ["id": profile.id, "title": profile.title, "checked": profile.current,
                                 "swatch": NativeLayoutAppearance.profileSwatch(state.profiles[profile.id])]
      if let hint = shortcuts[JSKey("switchProfile:\(profile.id)")], let key = GroupMenu.menuKey(hint) {
        row["key"] = key.key
        row["modifiers"] = key.modifiers
      }
      return row
    }
    let ownership = NativeStoreHandle.ownershipGeneration
    ShellMenus.choose(rows) { [weak store] choice in
      guard let choice, let store, WorkspaceWrites.store === store,
        NativeStoreHandle.ownershipGeneration == ownership else { return }
      moveLittleSolara(windowId, to: choice, store: store)
    }
  }

  private static func refreshHistoryMenu() {
    let menu = menuStore.map { RecentlyClosedMenu(state: $0.state) }
    ShellMenus.setRecentlyClosed(entries: menu?.entries.map { ($0.id, $0.title) } ?? [],
                                 groups: menu?.groups.map { ($0.id, $0.title) } ?? [])
  }

  private static func performView(_ command: String, arg: String?, windowId: String?) -> Bool {
    guard let store = WorkspaceWrites.store else { return true }
    if command == "setSidebarPosition" {
      guard let target = store.state.resolveWindowId(windowId, excluding: store.memory.closingWindows),
        NativeSidebarPositionCapability.enabled, NativeWindowShell.nativeLayoutActive(target) else { return true }
    }
    if command == "openSplitPane" {
      if let plan = ViewMenuCommand.plan(command, arg: arg, windowId: windowId, state: store.state, closing: store.memory.closingWindows),
        let target = plan.commands.first?.args.first?.string {
        if let focus = plan.focusWindow {
          _ = try? store.dispatch(Command("setFocusedWindow", [.string(focus)]), origin: .native)
          ShellScripting.showWindow(focus)
        }
        NativeSplitChrome.openPane(windowId: target)
      }
      return true
    }
    guard let outcome = ViewMenuCommand.perform(command, arg: arg, windowId: windowId, store: store) else { return true }
    if let target = outcome.focusWindow { ShellScripting.showWindow(target) }
    FrameUpdates.flush()
    return true
  }

  private static func performPage(_ command: String, arg: String?, windowId: String?) -> Bool {
    guard NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store else { return false }
    guard let plan = PageMenuCommand.plan(command, arg: arg, windowId: windowId, state: store.state, closing: store.memory.closingWindows) else { return false }
    if let target = plan.focusWindow {
      do { try store.dispatch(Command("setFocusedWindow", [.string(target)]), origin: .native) } catch { return false }
      ShellScripting.showWindow(target)
    }
    if let history = plan.history, let tabId = plan.tabId {
      if !performHistory(history, tabId: tabId, store: store) {
        presentHistory(history, tabId: tabId, store: store)
      }
      return true
    }
    let live = plan.tabId.flatMap(livePage)
    guard !plan.needsLivePage || live != nil else { return true }
    if !plan.commands.isEmpty {
      do { try store.dispatch(plan.commands, origin: .native) } catch {
        NSLog("[commands] %@ failed: %@", command, String(describing: error))
      }
    }
    if let action = plan.page, let tabId = plan.tabId, live != nil { issuePage(action, tabId: tabId) }
    if let external = plan.external { openExternal(external) }
    FrameUpdates.flush()
    return true
  }

  static func presentHistory(_ direction: PageMenuHistory, tabId: String, store: Store,
    first: (url: String, title: String)? = nil, offset: Int = 0) {
    let holder = store.state.sharedPageHolder(tabId)?.id ?? tabId
    guard let page = store.state.tabs[holder], let issuer = PageIssuer.shared, issuer.store === store else { return }
    issuer.store.sequence {
      guard WorkspaceWrites.store === store, !NativeStoreHandle.frozen,
        !store.memory.closingWindows.contains(page.windowId),
        issuer.presentForwardOverlay(tabId: holder, showing: direction == .back, first: first) else { return }
      if offset != 0, let binding = issuer.binding(tabId: holder) {
        issuer.issueInScope(tabId: holder, identity: binding.identity, command: .goToOffset(offset)) { _ in }
      }
    }
    FrameUpdates.flush()
  }

  static func readHistory(_ tabId: String, completion: @escaping ([JSONValue]) -> Void) {
    guard let store = WorkspaceWrites.store, !NativeStoreHandle.frozen, let issuer = PageIssuer.shared,
      issuer.store === store, let tab = store.state.tabs[tabId],
      !store.memory.closingWindows.contains(tab.windowId) else { completion([]); return }
    let holder = store.state.sharedPageHolder(tabId)?.id ?? tabId
    let owner = NativeStoreHandle.ownershipGeneration
    let selection = store.workspaceActivationStamp(tab.windowId)
    issuer.store.sequence {
      guard let binding = issuer.binding(tabId: holder), issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else {
        completion([])
        return
      }
      let document = issuer.commandReceipt(tabId: holder)
      issuer.issueInScope(tabId: holder, identity: binding.identity, command: .navigationEntries) { result in
        guard WorkspaceWrites.store === store, !NativeStoreHandle.frozen, owner == NativeStoreHandle.ownershipGeneration,
          PageIssuer.shared === issuer, store.state.tabs[tabId] == tab,
          !store.memory.closingWindows.contains(tab.windowId), store.workspaceActivationStamp(tab.windowId) == selection,
          (store.state.sharedPageHolder(tabId)?.id ?? tabId) == holder, issuer.commandReceipt(tabId: holder) == document,
          case .success(let value) = result else { completion([]); return }
        completion(value.json.array ?? [])
      }
    }
  }

  static func selectHistory(tabId: String, offset: Int, newTab: Bool, store: Store) {
    let holder = store.state.sharedPageHolder(tabId)?.id ?? tabId
    let facts = store.menuHistoryFacts(holder)
    if newTab {
      guard facts.backToNewTab, !facts.newTabShown else { return }
      if offset != 0 {
        readHistory(tabId) { entries in
          guard let first = entries.first, let url = first["url"]?.string,
            let index = entries.firstIndex(where: { $0["current"]?.bool == true }), offset == -index else { return }
          presentHistory(.back, tabId: tabId, store: store, first: (url, first["title"]?.string ?? ""), offset: offset)
        }
      } else {
        presentHistory(.back, tabId: tabId, store: store)
      }
    } else if facts.newTabShown {
      presentHistory(.forward, tabId: tabId, store: store, offset: offset)
    } else if offset != 0 {
      NativePinnedPageCommands.request("historyOffset", tabId: tabId, offset: offset)
    }
  }

  private static func historyWithoutClosing(_ direction: PageMenuHistory, pageId: String, store: Store) -> Bool? {
    let facts = store.menuHistoryFacts(pageId)
    if facts.newTabShown { return direction == .back }
    if let tab = store.state.tabs[pageId],
      SettingsOpening.internalPage(of: tab.navigation?.url ?? tab.url, isAppScheme: isAppScheme) != nil {
      return direction == .forward
    }
    if direction == .forward || store.state.live[pageId]?.canGoBack == true {
      issuePage(direction == .back ? .goBack : .goForward, tabId: pageId)
      return true
    }
    if NativeEngineCommands.hasBack(pageId) {
      NativeEngineCommands.request(tabId: pageId, action: "back", options: [:]) { _ in }
      return true
    }
    return facts.backToNewTab ? false : nil
  }

  @discardableResult
  static func performHistory(_ direction: PageMenuHistory, tabId: String, store: Store) -> Bool {
    let state = store.state
    guard let tab = state.tabs[tabId] else { return true }
    let pageId = state.sharedPageHolder(tabId)?.id ?? tabId
    if let handled = historyWithoutClosing(direction, pageId: pageId, store: store) { return handled }
    let facts = store.menuHistoryFacts(pageId)
    let live = state.live[pageId]
    guard facts.historyKnown, live != nil, let openerId = tab.openerId,
      let opener = state.tabs[openerId], opener.windowId == tab.windowId, opener.profileId == tab.profileId,
      !state.inPinnedContainer(tabId), state.peeks[tab.windowId]?.tabId != tabId,
      Splits.splitOf(state, tabId) == nil else { return true }
    guard let issuer = PageIssuer.shared, issuer.store === store,
      let childReceipt = issuer.commandReceipt(tabId: tabId), let openerReceipt = issuer.commandReceipt(tabId: openerId),
      let window = WindowHost.contentView(tab.windowId)?.window,
      let binding = issuer.binding(tabId: tabId), let page = issuer.nativePage(binding) as? NSView,
      page.window === window, let mount = page.superview, let slot = mount.superview else { return true }
    let ownership = NativeStoreHandle.ownershipGeneration
    closeFromControl(tabId, successor: openerId, store: store) { [weak window, weak page, weak mount, weak slot] in
      guard let window, let page, let mount, let slot, page.window === window,
        page.superview === mount, mount.superview === slot else { return false }
      let current = store.state
      guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === store, !NativeStoreHandle.frozen,
        NativeStoreHandle.ownershipGeneration == ownership, PageIssuer.shared === issuer,
        WindowHost.contentView(tab.windowId)?.window === window && current.peeks[tab.windowId] == state.peeks[tab.windowId] &&
        current.activeTabId(tab.windowId) == state.activeTabId(tab.windowId) && current.tabs[tabId]?.openerId == openerId && current.tabs[openerId]?.windowId == tab.windowId &&
        current.tabs[openerId]?.profileId == tab.profileId && current.tabs[tabId]?.profileId == tab.profileId &&
        current.tabs[openerId]?.navigation == opener.navigation && current.tabs[tabId]?.navigation == tab.navigation &&
        issuer.commandReceipt(tabId: tabId) == childReceipt && issuer.commandReceipt(tabId: openerId) == openerReceipt,
        (current.sharedPageHolder(tabId)?.id ?? tabId) == pageId, !current.inPinnedContainer(tabId),
        Splits.splitOf(current, tabId) == nil else { return false }
      if let handled = historyWithoutClosing(.back, pageId: pageId, store: store) {
        if !handled { presentHistory(.back, tabId: tabId, store: store) }
        return false
      }
      return current.live[pageId] != nil && store.menuHistoryFacts(pageId).historyKnown
    }
    return true
  }

  private static func nextFindRequest() -> Int {
    lastFindRequest = FindMenuCommand.nextFocusRequest(after: lastFindRequest, nowMilliseconds: Int(Date().timeIntervalSince1970 * 1000))
    return lastFindRequest
  }

  private static func performFind(_ command: String, windowId: String?) -> Bool {
    guard NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store else {
      if command == "findInPage", windowId == NativeSettingsWindow.windowId { NativeSettingsWindow.focusSearch() }
      return true
    }
    let request = nextFindRequest()
    guard let plan = FindMenuCommand.plan(command, windowId: windowId, state: store.state, closing: store.memory.closingWindows, focusRequest: request) else { return false }
    if plan.opensSettingsSearch { NativeSettingsWindow.focusSearch(); return true }
    if let target = plan.focusWindow {
      do { try store.dispatch(Command("setFocusedWindow", [.string(target)]), origin: .native) } catch { return false }
      ShellScripting.showWindow(target)
    }
    if plan.claimsFocus, let target = plan.windowId, let tabId = plan.tabId {
      requestFindFocus(request, windowId: target, tabId: tabId)
    }
    if !plan.commands.isEmpty {
      do { try store.dispatch(plan.commands, origin: .native) } catch {
        if let pending = findFocus.removeValue(forKey: request) { WindowHost.cancelCommandFocus(pending.generation, restoring: true) }
        NSLog("[commands] %@ failed: %@", command, String(describing: error))
      }
    }
    if let action = plan.page, let tabId = plan.tabId {
      if plan.readsSelection { readSelectionForFind(action, tabId: tabId) } else { issuePage(action, tabId: tabId) }
    }
    FrameUpdates.flush()
    return true
  }

  static func cancelPendingFindFocus(windowId: String) {
    for (request, pending) in findFocus where pending.windowId == windowId {
      findFocus[request] = nil
      expiredFindRequests = Array((expiredFindRequests + [request]).suffix(16))
      #if DEBUG
      findFocusTimes[request] = nil
      FocusMoves.trace("commandBar cancel pending find focus \(request)")
      #endif
      WindowHost.cancelCommandFocus(pending.generation, restoring: true)
    }
  }

  private static func requestFindFocus(_ request: Int, windowId: String, tabId: String) {
    let generation = WindowHost.beginCommandFocus("findInPage", windowId: windowId)
    for (key, previous) in findFocus where previous.windowId == windowId {
      findFocus[key] = nil
      WindowHost.cancelCommandFocus(previous.generation, restoring: true)
    }
    guard let generation else { return }
    findFocus[request] = FindFocus(windowId: windowId, tabId: tabId, generation: generation, ownership: NativeStoreHandle.ownershipGeneration)
    #if DEBUG
    findFocusTimes[request] = CACurrentMediaTime()
    #endif
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
      guard let wanted = findFocus.removeValue(forKey: request) else { return }
      expiredFindRequests = Array((expiredFindRequests + [request]).suffix(16))
      NSLog("[commands] find focus for %@ expired before the find bar took it", wanted.tabId)
      #if DEBUG
      findFocusTimes[request] = nil
      findFocusExpiries += 1
      #endif
      WindowHost.cancelCommandFocus(wanted.generation, restoring: true)
    }
  }

  #if DEBUG
  private static var findFocusTimes: [Int: CFTimeInterval] = [:]
  static private(set) var findFocusDelays: [Double] = []
  static private(set) var findFocusExpiries = 0
  #endif

  static func findFocusAllowed(_ request: Int) -> Bool {
    let pending = findFocus[request]
    let allowed = FindMenuCommand.focusAllowed(expired: expiredFindRequests.contains(request),
      pendingGateLive: pending.map { WindowHost.commandFocusLive($0.generation) })
    if !allowed, let pending {
      findFocus[request] = nil
      expiredFindRequests = Array((expiredFindRequests + [request]).suffix(16))
      NSLog("[commands] find focus for %@ outlived its focus gate", pending.tabId)
      #if DEBUG
      findFocusTimes[request] = nil
      findFocusExpiries += 1
      #endif
      WindowHost.cancelCommandFocus(pending.generation, restoring: true)
    }
    return allowed
  }

  static func findDidFocus(_ view: NativeFindBarView, request: Int) {
    guard let wanted = findFocus.removeValue(forKey: request) else { return }
    #if DEBUG
    if let start = findFocusTimes.removeValue(forKey: request) { findFocusDelays.append((CACurrentMediaTime() - start) * 1000) }
    #endif
    guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.ownershipGeneration == wanted.ownership,
      let state = NativeStoreHandle.store?.state, state.tabs[wanted.tabId]?.windowId == wanted.windowId,
      state.find[wanted.tabId]?.json["open"]?.truthy == true,
      let window = view.window, window === WindowHost.contentView(wanted.windowId)?.window, window.isKeyWindow else {
      WindowHost.cancelCommandFocus(wanted.generation, restoring: true)
      return
    }
    FocusMoves.claim(wanted.generation, destination: view.bar)
  }

  private static func readSelectionForFind(_ action: PageCommand, tabId: String) {
    guard let issuer = PageIssuer.shared else { return }
    issuer.store.sequence {
      guard let binding = issuer.binding(tabId: tabId), issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else { return }
      let identity = binding.identity
      issuer.issueInScope(tabId: tabId, identity: identity, command: action) { result in
        guard case .success(let value) = result, let query = FindMenuCommand.selectionQuery(value) else { return }
        let current = issuer.store.sequence { () -> Bool in
          guard let now = issuer.binding(tabId: tabId), now.identity == identity else { return false }
          return issuer.isCurrent(now)
        }
        guard current, NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store, store.state.tabs[tabId] != nil,
          let command = FindMenuCommand.selectionFind(query, tabId: tabId, focusRequest: nextFindRequest()) else { return }
        do { try store.dispatch(command, origin: .native) } catch {
          NSLog("[commands] useSelectionForFind failed: %@", String(describing: error))
        }
        FrameUpdates.flush()
      }
    }
  }

  private static func livePage(_ tabId: String) -> PageIdentity? {
    guard let issuer = PageIssuer.shared else { return nil }
    return issuer.store.sequence { () -> PageIdentity? in
      guard let binding = issuer.binding(tabId: tabId), issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else { return nil }
      return binding.identity
    }
  }

  private static func issuePage(_ action: PageCommand, tabId: String) {
    guard let issuer = PageIssuer.shared else { return }
    issuer.store.sequence {
      guard let binding = issuer.binding(tabId: tabId), issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else { return }
      issuer.issueInScope(tabId: tabId, identity: binding.identity, command: action) { result in
        if case .failure(let error) = result { NSLog("[commands] %@ on %@ failed: %@", action.method, tabId, String(describing: error)) }
      }
    }
  }

  #if DEBUG
  static private(set) var lastExternal: String?
  #endif

  private static func openExternal(_ address: String) {
    guard let target = URL(string: address), target.scheme != nil else { return }
    #if DEBUG
    lastExternal = target.absoluteString
    #endif
    if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" {
      return NSLog("%@: background instance, not opening %@", Bundle.main.productName, target.absoluteString)
    }
    _ = NSWorkspace.shared.open(target)
  }

  @discardableResult
  static func perform(_ command: String, arg: String? = nil, windowId: String?) -> Bool {
    #if SOLARA_PROBES
    let timing = NewTabMainThreadTiming.begin("command.\(command)", windowId: windowId)
    defer { NewTabMainThreadTiming.end(timing) }
    #endif
    if utilityCommands.contains(command) {
      switch command {
      case "openSettings": NativeSettingsWindow.openFromURL(pane: nil)
      case "keyboardShortcuts": NativeSettingsWindow.openFromURL(pane: "shortcuts")
      case "importBrowserData": NativeImportWindow.open()
      default: break
      }
      return true
    }
    if NativeAppStartup.shared.perform(command, windowId: windowId) { return true }
    if AppIntegrationMenuAction(rawValue: command) != nil {
      return NativeAppIntegration.shared.perform(command, windowId: windowId)
    }
    if command == "addBookmarkToFolder" {
      if let store = WorkspaceWrites.store,
        let filing = BookmarkMenuCommand.filing(arg: arg, windowId: windowId, state: store.state, closing: store.memory.closingWindows) {
        NativeBookmarkCommands.fileTabs([filing.tabId], folder: filing.folder, windowId: filing.windowId, store: store)
      }
      return true
    }
    if command == "openLibraryPage" {
      if let arg, let options = try? JSONValue.parse(arg), let page = options["page"]?.string {
        SettingsDirectWrites.opening?.openInternalPage(page, windowId: windowId, query: options["query"]?.string,
          background: options["background"]?.truthy == true, scheme: appScheme(), isAppScheme: isAppScheme)
      }
      return true
    }
    if command == "showHistory" || command == "manageBookmarks" || command == "clearBrowsingData" {
      if let store = SettingsDirectWrites.store {
        let route = CommandRoute.resolve(command, windowId: windowId, state: store.state, closing: store.memory.closingWindows)
        if let target = route.windowId {
          let page = command == "manageBookmarks" ? "bookmarks" : "history"
          if SettingsDirectWrites.opening?.openInternalPage(page, windowId: target, focusTarget: route.focusWindow == target,
            scheme: appScheme(), isAppScheme: isAppScheme) == true, command == "clearBrowsingData" {
            NativePageView.requestClearData(windowId: target)
          }
        }
      }
      return true
    }
    if command == "addFolderToSidebar" {
      guard let store = SettingsDirectWrites.store, let arg else { return true }
      if let windowId, store.state.windows[windowId] == nil, !CommandRoute.utilityWindowIds.contains(windowId) { return true }
      if let target = CommandRoute.resolve(command, windowId: windowId, state: store.state, closing: store.memory.closingWindows).windowId,
        let editing = NativeBookmarkEditing(windowId: target), let snapshot = editing.snapshot() {
        NativeBookmarkCommands.addFolderToSidebar(arg, editing: editing, snapshot: snapshot)
      }
      return true
    }
    if command == "restoreArcFolders" {
      guard let arg else { return true }
      if let windowId, SettingsDirectWrites.store != nil {
        guard let editing = NativeBookmarkEditing(windowId: windowId) else { return true }
        Task {
          guard editing.live else { return }
          await NativeBookmarkHolderRestoration.restore(id: arg, windowId: windowId)
        }
      } else {
        Task { await NativeBookmarkHolderRestoration.restore(id: arg, windowId: windowId) }
      }
      return true
    }
    if command == "moveLittleSolaraToProfile" {
      if let store = WorkspaceWrites.store, let windowId, let arg { moveLittleSolara(windowId, to: arg, store: store) }
      return true
    }
    if let windowId, let store = WorkspaceWrites.store, let window = store.state.windows[windowId], window.isSmall {
      switch command {
      case "openProfileMenu":
        littleProfileMenu(windowId: windowId, store: store)
        return true
      case "switchProfile":
        if let arg { moveLittleSolara(windowId, to: arg, store: store) }
        return true
      case "nextProfile", "previousProfile":
        let profiles = store.state.profileOrder
        if profiles.count > 1, let current = profiles.firstIndex(of: window.profileId) {
          let next = (current + (command == "nextProfile" ? 1 : -1) + profiles.count) % profiles.count
          moveLittleSolara(windowId, to: profiles[next], store: store)
        }
        return true
      default: break
      }
    }
    if profileCommands.contains(command) {
      if let store = WorkspaceWrites.store {
        let route = CommandRoute.resolve(command, windowId: windowId, state: store.state, closing: store.memory.closingWindows)
        if let target = route.windowId {
          if NativeSidebarDrag.shared.profileCommand(windowId: target, command: command, arg: arg ?? "") { return true }
          if route.focusWindow == target {
            _ = try? store.dispatch(Command("setFocusedWindow", [.string(target)]), origin: .native)
            ShellScripting.showWindow(target)
          }
          NativeSidebarMenus.performProfile(command, arg: arg, windowId: target, store: store)
        }
      }
      return true
    }
    if command == "cast" { return NativeCast.command(windowID: windowId) }
    if command == "togglePageEngine" { return NativeEngineCommands.perform(command, arg: arg, windowId: windowId) }
    if command == "toggleDeveloperMode" { return NativeSiteControls.toggleDeveloperMode(windowId: windowId) }
    if NativeExtensionCommands.perform(command, arg: arg, windowId: windowId) { return true }
    if PinnedPageCommand.commands.contains(command) || command == "historyItem", NativePinnedPageCommands.perform(command, arg: arg, windowId: windowId) { return true }
    if TabFocusCommand.commands.contains(command) { return NativeTabFocusCommands.perform(command, arg: arg, windowId: windowId) }
    if BrowserServiceCommand.commands.contains(command) { return NativeBrowserServiceCommands.perform(command, arg: arg, windowId: windowId) }
    if NativeBookmarkCommands.formCommands.contains(command) { return NativeBookmarkCommands.showForm(command, arg: arg, windowId: windowId) }
    if BookmarkMenuCommand.commands.contains(command) { return NativeBookmarkCommands.perform(command, arg: arg, windowId: windowId) }
    if CopyLinkCommand.commands.contains(command) { return NativeLinkCommands.perform(command, arg: arg, windowId: windowId) }
    if NativeSidebarMenus.commands.contains(command) { return NativeSidebarMenus.perform(command, windowId: windowId) }
    if command == "focusCommandBar" { return NativeCommandBarFocus.perform(windowId: windowId) }
    if ["newTab", "findInPage", "closeTab", "closeWindow"].contains(command) { NativeCommandBarFocus.cancel(windowId: windowId) }
    if ViewMenuCommand.commands.contains(command) { return performView(command, arg: arg, windowId: windowId) }
    if PageMenuCommand.commands.contains(command) { return performPage(command, arg: arg, windowId: windowId) }
    if FindMenuCommand.commands.contains(command) { return performFind(command, windowId: windowId) }
    guard WorkspaceMenuCommand.commands.contains(command) else { return false }
    if command == "closeTab", windowId == nil, WindowHost.closeForeignKeyWindow() { return true }
    if let windowId, CommandRoute.utilityWindowIds.contains(windowId), command == "closeTab" || command == "closeWindow" {
      _ = WindowHost.closeAuxiliaryWindow(windowId)
      return true
    }
    guard let store = WorkspaceWrites.store, let plan = WorkspaceMenuCommand.plan(command, arg: arg, windowId: windowId,
      state: store.state, closing: store.memory.closingWindows) else { return true }
    if let close = plan.close {
      switch close {
      case .window(let id): closeWindow(id, store: store)
      case .tabs(let id, let ids): closeTabs(ids, windowId: id, store: store)
      }
      return true
    }
    guard let action = plan.commands.first else { return true }
    if command == "makePrimaryWindow", let target = action.args.first?.string, let object = store.state.windowObject(target) {
      guard let window = WindowHost.window(id: target) else { return true }
      let alert = NSAlert()
      alert.messageText = "Make this the primary window?"
      alert.informativeText = "Its tabs will join your shared tabs on every Mac."
      alert.addButton(withTitle: "Make Primary")
      alert.addButton(withTitle: "Cancel")
      alert.beginSheetModal(for: window) { [weak store] response in
        guard response == .alertFirstButtonReturn, let store, WorkspaceWrites.store === store,
          store.state.windowObject(target)?.id == object.id, !store.memory.closingWindows.contains(target) else { return }
        let before = store.state
        _ = try? store.dispatch(Command("makePrimaryWindow", [.string(target), true]), origin: .native)
        materializeChanges(before: before, after: store.state)
        FrameUpdates.flush()
      }
      return true
    }
    if command == "renameSyncedWindow", let target = action.args.first?.string {
      NativeSyncedWindows.rename(target, store: store)
      return true
    }
    if let target = action.args.first?.string, action.name == "closeGroup" || action.name == "tidyPins" {
      if let focus = plan.focusWindow {
        _ = try? store.dispatch(Command("setFocusedWindow", [.string(focus)]), origin: .native)
        ShellScripting.showWindow(focus)
      }
      if action.name == "closeGroup" { _ = NativeGroupActions.close(target) }
      else { NativeSidebarUndo.tidy(windowId: target, store: store) }
      return true
    }
    let before = store.state
    let focusWindow = plan.focusWindow ?? before.resolveWindowId(windowId, excluding: store.memory.closingWindows)
    let opensPanel = command == "newTab" && plan.commands.first?.name == "openPanel"
    let closesPanel = plan.commands.first?.name == "closePanel"
    if command == "newTab", let focusWindow {
      if let previous = newTabFocus.removeValue(forKey: focusWindow), let generation = previous.generation {
        WindowHost.cancelCommandFocus(generation, restoring: false)
      }
      if let previous = panelFocus.removeValue(forKey: focusWindow) {
        WindowHost.cancelCommandFocus(previous.generation, restoring: false)
      }
    }
    let focusGeneration = focusWindow.flatMap { WindowHost.beginCommandFocus(closesPanel ? "closePanel" : command, windowId: $0) }
    if opensPanel, let focusWindow, let focusGeneration {
      requestPanelFocus(windowId: focusWindow, tabId: before.activeTabId(focusWindow), generation: focusGeneration)
    }
    do {
      var commands = plan.commands
      if command == "moveTabToProfile", let move = commands.first {
        guard let tabId = move.args.first?.string, let profile = move.args.last?.string else { return true }
        guard let target = profile == "new" ? createProfile(store: store) : profile else { return true }
        guard let tab = store.state.tabs[tabId], store.state.profiles[target] != nil, tab.profileId != target else { return true }
        if store.state.needsProfileMoveWarning(tab.profileId, target) {
          let alert = profileMoveAlert()
          askGuarded(alert, windowId: tab.windowId, setting: "warnBeforeMovingTabsToProfile", store: store) { finishMovingToProfile(tabId, target: target, store: store) }
          return true
        }
        guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === store, store.state.tabs[tabId] != nil else { return true }
        commands = [Command("moveTabToProfile", [.string(tabId), .string(target)])]
      }
      guard !commands.isEmpty else { return true }
      let commit = try store.dispatch(commands, origin: .native)
      #if DEBUG
      if command == "newTab", let id = commit.result?.string,
        let tab = commit.state.tabs[id], tab.url.isEmpty, before.tabs[id] == nil,
        commit.state.activeTabId(tab.windowId) == id {
        NotificationCenter.default.post(name: Notification.Name("ACFieldMarkAtPresent"), object: [id, "newTabStore", "input"])
      }
      #endif
      materializeChanges(before: before, after: store.state)
      if command == "newTab", let id = commit.result?.string, before.windows[windowId ?? ""]?.isSmall == true,
        let target = store.state.tabs[id]?.windowId { ShellScripting.showWindow(target) }
      if command == "newTab", let id = commit.result?.string {
        let targetWindow = store.state.tabs[id]?.windowId ?? id
        let targetTab = store.state.tabs[id] != nil ? id : store.state.activeTabId(targetWindow)
        if let targetTab { requestHeroFocus(targetTab, windowId: targetWindow, generation: focusGeneration) }
        else if let focusGeneration { WindowHost.cancelCommandFocus(focusGeneration, restoring: true) }
      }
      if let target = plan.focusWindow {
        try store.dispatch(Command("setFocusedWindow", [.string(target)]), origin: .native)
        ShellScripting.showWindow(target)
      }
      if command == "moveTabToWindow", let target = commit.result?.string {
        try store.dispatch(Command("setFocusedWindow", [.string(target)]), origin: .native)
        ShellScripting.showWindow(target)
      }
      FrameUpdates.flush()
      if closesPanel, let focusWindow {
        if let focusGeneration {
          claimContentFocus(focusGeneration, windowId: focusWindow, store: store)
        } else if command == "newTab", let active = store.state.activeTabId(focusWindow), store.state.tabs[active]?.url.isEmpty == false {
          restoreContentFocus(windowId: focusWindow, store: store, tabId: active)
        }
      }
      if command == "closeTab", let targetWindow = before.resolveWindowId(windowId) {
        if commands.first?.name == "closePeek", let peek = before.peeks[targetWindow],
          WindowHost.workspaceActivationEpoch != nil, store.state.peeks[targetWindow] == nil,
          store.state.activeTabId(targetWindow) == peek.sourceId {
          restoreContentFocus(windowId: targetWindow, store: store, tabId: peek.sourceId)
        } else if commands.first?.name == "setFind", let peek = before.peeks[targetWindow] {
          restoreContentFocus(windowId: targetWindow, store: store, tabId: peek.tabId, stopFinding: true)
        }
      }
    } catch {
      if let focusGeneration { WindowHost.cancelCommandFocus(focusGeneration, restoring: true) }
      NSLog("[commands] %@ failed: %@", command, String(describing: error))
    }
    return true
  }

  static func cancelNewTabFocus(windowId: String, restoring: Bool = false) {
    if let previous = newTabFocus.removeValue(forKey: windowId), let generation = previous.generation {
      WindowHost.cancelCommandFocus(generation, restoring: restoring)
    }
    if let previous = panelFocus.removeValue(forKey: windowId) { WindowHost.cancelCommandFocus(previous.generation, restoring: restoring) }
  }

  private static func requestPanelFocus(windowId: String, tabId: String?, generation: Int) {
    let request = UUID()
    panelFocus[windowId] = PanelFocus(tabId: tabId, generation: generation,
      ownership: NativeStoreHandle.ownershipGeneration, request: request)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
      guard let wanted = panelFocus[windowId], wanted.request == request else { return }
      panelFocus[windowId] = nil
      WindowHost.cancelCommandFocus(wanted.generation, restoring: false)
    }
  }

  static func panelDidFocus(_ view: NativeOmniboxView) {
    guard let wanted = panelFocus[view.windowId], let state = NativeStoreHandle.store?.state,
      NativeStoreHandle.ownsWorkspace, NativeStoreHandle.ownershipGeneration == wanted.ownership,
      state.activeTabId(view.windowId) == wanted.tabId,
      state.windowUi[view.windowId]?.json["panel"]?["open"]?.truthy == true,
      state.windowUi[view.windowId]?.json["panel"]?["newTab"]?.truthy == true,
      view.tabId == wanted.tabId, view.bar.model?.tabId == wanted.tabId,
      view.bar.model?.windowId == view.windowId,
      view.bar.model?.opensTab == true, view.bar.model?.field?.hasFocus == true,
      view.window?.isKeyWindow == true else { return }
    panelFocus[view.windowId] = nil
    FocusMoves.claim(wanted.generation, destination: view.bar)
  }

  private static func requestHeroFocus(_ tabId: String, windowId: String, generation: Int?) {
    if let previous = newTabFocus.removeValue(forKey: windowId), let generation = previous.generation {
      WindowHost.cancelCommandFocus(generation, restoring: false)
    }
    let responder = WindowHost.contentView(windowId)?.window?.firstResponder
    let request = UUID()
    newTabFocus[windowId] = NewTabFocus(tabId: tabId, generation: generation,
      ownership: NativeStoreHandle.ownershipGeneration, request: request,
      responder: responder.map(ObjectIdentifier.init),
      editorDelegate: (responder as? NSTextView)?.delegate.map { ObjectIdentifier($0) })
    if let root = WindowHost.contentView(windowId) { findNewTab(in: root) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
      guard let wanted = newTabFocus[windowId], wanted.request == request else { return }
      newTabFocus[windowId] = nil
      if let generation = wanted.generation { WindowHost.cancelCommandFocus(generation, restoring: false) }
    }
  }

  static func newTabViewReady(_ view: NativeNewTabHost) {
    let readyTab = view.tabId
    DispatchQueue.main.async { TabPoolHost.shared.allowPlaceholderPage(readyTab) }
    guard let wanted = newTabFocus[view.windowId], wanted.tabId == view.tabId, let window = view.window else { return }
    guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.ownershipGeneration == wanted.ownership,
      NativeStoreHandle.store?.state.activeTabId(view.windowId) == wanted.tabId, window.isKeyWindow else {
      newTabFocus[view.windowId] = nil
      if let generation = wanted.generation { WindowHost.cancelCommandFocus(generation, restoring: false) }
      return
    }
    guard view.canFocusHero else { return }
    let responder = window.firstResponder
    let unchanged = responder == nil || (responder.map(ObjectIdentifier.init) == wanted.responder
      && (responder as? NSTextView)?.delegate.map { ObjectIdentifier($0) } == wanted.editorDelegate)
    newTabFocus[view.windowId] = nil
    guard unchanged || view.hero.model?.field?.hasFocus == true else {
      if let generation = wanted.generation { WindowHost.cancelCommandFocus(generation, restoring: false) }
      return
    }
    view.focusHero()
    if let generation = wanted.generation { FocusMoves.claim(generation, destination: view.hero) }
  }

  private static func focusPage(_ tabId: String, stopFinding: Bool = false) {
    #if SOLARA_PROBES
    let timing = NewTabMainThreadTiming.begin("focus.page", tabId: tabId)
    defer { NewTabMainThreadTiming.end(timing) }
    #endif
    guard let issuer = PageIssuer.shared else { return }
    issuer.store.sequence {
      guard let binding = issuer.binding(tabId: tabId), issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else { return }
      if stopFinding { issuer.issueInScope(tabId: tabId, identity: binding.identity, command: .stopFinding(false)) { _ in } }
      issuer.issueInScope(tabId: tabId, identity: binding.identity, command: .focus) { _ in }
    }
  }

  static func restoreContentFocus(windowId: String, store: Store, tabId: String? = nil, stopFinding: Bool = false) {
    #if SOLARA_PROBES
    let timing = NewTabMainThreadTiming.begin("focus.restore", windowId: windowId, tabId: tabId)
    defer { NewTabMainThreadTiming.end(timing) }
    #endif
    guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === store,
      WindowHost.contentView(windowId)?.window?.isKeyWindow == true,
      let target = tabId ?? store.state.peeks[windowId]?.tabId ?? store.state.activeTabId(windowId),
      let tab = store.state.tabs[target], tab.windowId == windowId else { return }
    newTabFocus[windowId] = nil
    WindowHost.endCommandFocus(windowId)
    TabPoolHost.shared.prepareCommandFocus()
    if tab.url.isEmpty { requestHeroFocus(target, windowId: windowId, generation: nil) }
    else { focusPage(target, stopFinding: stopFinding) }
  }

  private static func claimContentFocus(_ generation: Int, windowId: String, store: Store) {
    guard WindowHost.commandFocusCurrent(generation) else { return }
    guard let target = store.state.peeks[windowId]?.tabId ?? store.state.activeTabId(windowId),
      let tab = store.state.tabs[target], tab.windowId == windowId else {
      return WindowHost.cancelCommandFocus(generation, restoring: false)
    }
    TabPoolHost.shared.prepareCommandFocus()
    if tab.url.isEmpty {
      requestHeroFocus(target, windowId: windowId, generation: generation)
    } else if !TabPoolHost.shared.claimFocusPage(generation, tabId: target), WindowHost.commandFocusCurrent(generation) {
      WindowHost.cancelCommandFocus(generation, restoring: false)
      focusPage(target)
    }
  }

  private static func findNewTab(in view: NSView) {
    if let view = view as? NativeNewTabHost { newTabViewReady(view) }
    for child in view.subviews { findNewTab(in: child) }
  }

  static func materializeChanges(before: BrowserState, after: BrowserState) {
    NativeWorkspaceWindows.materializeChanges(before: before, after: after)
    if let store = WorkspaceWrites.store, before.windowOrder != after.windowOrder,
      after.windowOrder.contains(where: { before.windows[$0] == nil && after.windows[$0]?.isSmall == true }) ||
      before.windowOrder.contains(where: { after.windows[$0] == nil && before.windows[$0]?.isSmall == true }) {
      NativeLittleSolara.syncWindows(store)
    }
  }

  private static func createProfile(store: Store) -> String? {
    let alert = NSAlert()
    alert.messageText = "New Profile"
    alert.addButton(withTitle: "Create Profile")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField.solaraPromptField(placeholder: "Profile name")
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.jsTrim().isEmpty,
      NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === store else { return nil }
    return (try? store.dispatch(Command("createProfile", [["name": .string(field.stringValue.jsTrim())]]), origin: .native))?.result?.string
  }

  static func closeTabs(_ ids: [String], windowId: String, store: Store) {
    guard !store.memory.closingWindows.contains(windowId), !pending.contains(windowId) else { return }
    let before = store.state
    guard before.windows[windowId] != nil else { return }
    let decision = WorkspaceClosePolicy.tabs(ids, windowId: windowId, state: before, lastTabKeepsWindow: store.memory.lastTabKeepsWindow)
    let open = decision.tabIds
    guard !open.isEmpty else { return }
    let closes = decision.closesWindow
    let setting = decision.warningSetting
    guard let setting, before.settings.bool(setting) else { return finishClosingTabs(open, closes: closes, windowId: windowId, store: store) }
    askClose(windowId, setting: setting, store: store, tabIds: open) { confirmation in
      finishClosingTabs(open, closes: closes, windowId: windowId, confirmation: confirmation, store: store)
    }
  }

  private static func finishClosingTabs(_ open: [String], closes: Bool, windowId: String, confirmation: CloseConfirmation? = nil, store: Store) {
    guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === store, !store.memory.closingWindows.contains(windowId) else { return }
    let current = store.state
    let remaining = open.filter { current.tabs[$0]?.windowId == windowId }
    guard !remaining.isEmpty else { return }
    let stillCloses = WorkspaceClosePolicy.tabs(remaining, windowId: windowId, state: current, lastTabKeepsWindow: store.memory.lastTabKeepsWindow).closesWindow
    if closes && stillCloses { return animateClose(windowId, confirmation: confirmation, store: store) }
    _ = try? store.dispatch([
      Command("setSelection", [.string(windowId), []]),
      Command("closeCommandTabs", [JSONValue(remaining)]),
    ], origin: .native)
    let closedPlaceholder = WorkspaceClosePolicy.removedPlaceholder(remaining, before: current, after: store.state)
    if closedPlaceholder {
      newTabFocus[windowId] = nil
      WindowHost.endCommandFocus(windowId)
      if let window = WindowHost.contentView(windowId)?.window, let responder = window.firstResponder as? NSView,
        let hero = sequence(first: responder, next: { $0.superview }).first(where: { $0 is NewTabHeroView }) as? NewTabHeroView,
        let heroTab = hero.model?.tabId, remaining.contains(heroTab) {
        window.makeFirstResponder(nil)
      }
      if let next = store.state.activeTabId(windowId), let page = TabPoolHost.shared.pageView(next) as? SolaraCoreWebView {
        page.activateInChrome()
      }
    }
    materializeChanges(before: current, after: store.state)
    FrameUpdates.flush()
    if closedPlaceholder || current.activeTabId(windowId) != store.state.activeTabId(windowId) {
      restoreContentFocus(windowId: windowId, store: store)
    }
  }

  static func runCloseRoute(_ route: WorkspaceCloseRoute, tabId: String, store: Store) {
    switch route {
    case .unload(let ids):
      _ = try? store.dispatch(Command("closeTabs", [.array(ids.map(JSONValue.string))]), origin: .native)
      FrameUpdates.flush()
    case .close:
      closeFromControl(tabId, store: store)
    case .removePinOrClose:
      let removed = (try? store.dispatch(Command("removeClosedPin", [.string(tabId)]), origin: .native))?.result ?? .null
      if removed.isNull { return closeFromControl(tabId, store: store) }
      FrameUpdates.flush()
      NativeSidebarUndo.show(removed, title: "Removed Pinned Tab", icon: "pin.slash", store: store)
    }
  }

  static func closeWorkspaceTab(_ tabId: String, successor: String?) -> Bool {
    guard let store = WorkspaceWrites.store, WindowHost.canSyncWorkspaceWindows,
      store.state.tabs[tabId] != nil else { return false }
    closeFromControl(tabId, successor: successor, store: store)
    return true
  }

  static func closeFromControl(_ tabId: String, successor: String? = nil, store: Store, current: @escaping @MainActor () -> Bool = { true }) {
    let before = store.state
    guard let close = WorkspaceClosePolicy.control(tabId, state: before, lastTabKeepsWindow: store.memory.lastTabKeepsWindow) else { return }
    let windowId = close.windowId
    guard !store.memory.closingWindows.contains(windowId), !pending.contains(windowId) else { return }
    let finish: @MainActor (CloseConfirmation?) -> Void = { confirmation in
      store.sequence {
        guard current() else { return }
        finishControlClose(tabId, close, successor: successor, confirmation: confirmation, store: store)
      }
    }
    guard let setting = WorkspaceClosePolicy.controlWarning(close, state: before) else { return finish(nil) }
    askClose(windowId, setting: setting, store: store, tabIds: [tabId]) { finish($0) }
  }

  private static func finishControlClose(_ tabId: String, _ close: WorkspaceControlClose, successor: String?, confirmation: CloseConfirmation?, store: Store) {
    let windowId = close.windowId
    guard NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen, NativeStoreHandle.store === store,
      !store.memory.closingWindows.contains(windowId), store.state.tabs[tabId]?.windowId == windowId else { return }
    let current = store.state
    let now = WorkspaceClosePolicy.control(tabId, state: current, lastTabKeepsWindow: store.memory.lastTabKeepsWindow)
    if close.last, now?.windowId == windowId, now?.closesItsWindow == true { return animateClose(windowId, confirmation: confirmation, store: store) }
    _ = try? store.dispatch(Command("closeTab", [.string(tabId), successor.map(JSONValue.string) ?? .null]), origin: .native)
    materializeChanges(before: current, after: store.state)
    FrameUpdates.flush()
  }

  private static func retainedSplitResponder(windowId: String, window: NSWindow) -> NSView? {
    guard let store = WorkspaceWrites.store, let id = store.state.activeTabId(windowId),
      Splits.splitOf(store.state, id) != nil,
      let page = SolaraCoreWebView.liveView(transferKey: id), page.window === window else { return nil }
    func isRenderer(_ view: NSView) -> Bool {
      NSStringFromClass(type(of: view)) == "RenderWidgetHostViewCocoa"
    }
    if let current = window.firstResponder as? NSView, current.window === window, !current.isHiddenOrHasHiddenAncestor,
      !isRenderer(current) || current.isDescendant(of: page) { return current }
    func renderer(in view: NSView) -> NSView? {
      guard !view.isHiddenOrHasHiddenAncestor else { return nil }
      if isRenderer(view), view.acceptsFirstResponder { return view }
      return view.subviews.lazy.compactMap { renderer(in: $0) }.first
    }
    return renderer(in: page)
  }

  private static func closeWindow(_ id: String, store: Store) {
    guard !store.memory.closingWindows.contains(id), !pending.contains(id),
      let window = store.state.windows[id], NativeWorkspaceWindows.Admission(id, store: store) != nil else { return }
    if !window.isSmall, WindowHost.retainLastWindow(id) { return }
    let small = window.isSmall
    let synced = small ? nil : WorkspaceClosePolicy.syncedWindowClose(windowId: id, state: store.state)
    if synced == .ask {
      return askClose(id, setting: "warnBeforeClosingWindow", store: store, synced: true) { confirmation in
        finishClosingWindow(id, small: small, confirmation: confirmation, everywhere: confirmation.everywhere, store: store)
      }
    }
    let everywhere = synced == .everywhere
    guard let setting = WorkspaceClosePolicy.windowWarning(windowId: id, state: store.state), store.state.settings.bool(setting) else {
      return finishClosingWindow(id, small: small, everywhere: everywhere, store: store)
    }
    askClose(id, setting: setting, store: store) { confirmation in
      finishClosingWindow(id, small: small, confirmation: confirmation, everywhere: everywhere, store: store)
    }
  }

  private static func finishClosingWindow(_ id: String, small: Bool, confirmation: CloseConfirmation? = nil, everywhere: Bool = false,
    store: Store
  ) {
    guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === store, store.state.windows[id] != nil,
      !store.memory.closingWindows.contains(id) else { return }
    if !small, WindowHost.retainLastWindow(id, committingClose: true) { return }
    animateClose(id, confirmation: confirmation, everywhere: everywhere, store: store)
  }

  private static func moveLittleSolara(_ id: String, to profileId: String, store: Store) {
    let before = store.state
    guard !pending.contains(id) else { return }
    var replacement: (windowId: String, forgetTab: String?)?
    guard (try? store.transact { session in
      replacement = session.replaceLittleSolara(id, profileId: profileId)
    }) != nil, let replacement else { return }
    prepareLittleClose(id)
    materializeChanges(before: before, after: store.state)
    animateClose(id, after: replacement.windowId, forgetTab: replacement.forgetTab, store: store)
  }

  private static func prepareLittleClose(_ id: String) {
    NativeCommandBarFocus.cancel(windowId: id)
    WindowHost.endCommandFocus(id)
    NativeLittleSolara.host(id)?.dismissOverlays()
  }

  private static func animateClose(_ id: String, after replacement: String? = nil, forgetTab: String? = nil,
    confirmation: CloseConfirmation? = nil, everywhere: Bool = false, store: Store
  ) {
    guard let window = store.state.windows[id], let admission = NativeWorkspaceWindows.Admission(id, store: store) else { return }
    let leaving = Set(window.tabIds)
    if replacement == nil {
      guard (try? store.dispatch(Command("setWindowClosing", [.string(id), true]), origin: .native)) != nil else { return }
      if window.isSmall {
        prepareLittleClose(id)
        NativeLittleSolara.host(id)?.returnToOrigin()
      }
    }
    WindowHost.animateClose(id, after: replacement) { completed in
      @MainActor func cancel() {
        _ = try? store.dispatch(Command("setWindowClosing", [.string(id), false]), origin: .native)
        WindowHost.cancelWindowClose(id, restoreFocus: false)
      }
      guard admission.ownsWindow, completed, admission.isCurrent else { return cancel() }
      guard confirmation?.isCurrent() != false,
        WorkspaceClosePolicy.canFinishClose(windowId: id, leaving: leaving, state: store.state) else {
        cancel()
        if let confirmation {
          DispatchQueue.main.async {
            guard admission.isCurrent else { return }
            confirmation.retry()
          }
        }
        return
      }
      var commands = [Command("closeWindow", everywhere ? [.string(id), "everywhere"] : [.string(id)]),
        Command("setWindowClosing", [.string(id), false])]
      if let forgetTab { commands.append(Command("forgetClosedTab", [.string(forgetTab)])) }
      guard (try? store.dispatch(commands, origin: .native)) != nil, store.state.windows[id] == nil else { return cancel() }
      WindowHost.closeBrowserWindow(id)
      FrameUpdates.flush()
    }
  }

  private static func closingTabs(in state: BrowserState, windowId: String) -> [String] {
    guard let window = state.windows[windowId] else { return [] }
    return window.tabIds
  }

  private struct CloseConfirmation {
    let isCurrent: @MainActor () -> Bool
    let retry: @MainActor () -> Void
    var everywhere = false
  }

  static func scanCloseWork(
    _ targets: [String], store: Store,
    then present: @escaping @MainActor ([String: PageIssuer.DocumentStamp]) -> Void
  ) {
    guard let issuer = PageIssuer.shared, issuer.store === store else { return present([:]) }
    let pages = targets.compactMap { tabId -> (PageIdentity, PageIssuer.DocumentStamp)? in
      guard let binding = issuer.binding(tabId: tabId), let document = issuer.documentStamp(tabId: tabId) else { return nil }
      return (binding.identity, document)
    }
    guard !pages.isEmpty else { return present([:]) }
    var remaining = pages.count
    var dirty: [String: PageIssuer.DocumentStamp] = [:]
    @MainActor func finish() {
      guard remaining > 0 else { return }
      remaining = 0
      present(dirty.filter { issuer.documentStamp(tabId: $0.key) == $0.value })
    }
    store.sequenceIfNeeded {
      for (identity, document) in pages {
        issuer.issueInScope(tabId: identity.tabId, identity: identity, command: .evaluate(EngineCommand.windowCloseWork)) { result in
          guard remaining > 0 else { return }
          if (try? result.get())?.postedJSON?.bool == true { dirty[identity.tabId] = document }
          if remaining == 1 { finish() } else { remaining -= 1 }
        }
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { finish() }
  }

  private static func askClose(
    _ id: String, setting: String, store: Store, tabIds: [String]? = nil, synced: Bool = false,
    then proceed: @escaping @MainActor (CloseConfirmation) -> Void
  ) {
    guard let admission = NativeWorkspaceWindows.Admission(id, store: store),
      let window = store.state.windows[id], !pending.contains(id), !store.memory.closingWindows.contains(id) else { return }
    let targets = (tabIds ?? window.tabIds).filter { store.state.tabs[$0]?.windowId == id }
    guard !targets.isEmpty else { return }
    let retry: @MainActor () -> Void = { askClose(id, setting: setting, store: store, tabIds: tabIds, synced: synced, then: proceed) }
    @MainActor func targetsAreCurrent() -> Bool {
      guard let current = store.state.windows[id], tabIds != nil || Set(current.tabIds) == Set(targets) else { return false }
      return targets.allSatisfy { store.state.tabs[$0]?.windowId == id }
    }
    @MainActor func present(workCount: Int, documentsAreCurrent: @escaping @MainActor () -> Bool) {
      guard admission.isCurrent,
        let alert = synced ? NativeSyncedWindows.closeAlert(id, store: store, workCount: workCount) : closeAlert(id, store: store, workCount: workCount)
      else { return }
      let confirmation = CloseConfirmation(isCurrent: {
        targetsAreCurrent() && documentsAreCurrent()
      }, retry: retry)
      guard synced else {
        askGuarded(alert, windowId: id, setting: setting, store: store, reservesClose: true,
          current: confirmation.isCurrent, onStale: retry, then: { proceed(confirmation) })
        return
      }
      @MainActor func choose(_ choice: SyncedWindowClose) {
        if alert.suppressionButton?.state == .on {
          _ = try? store.dispatch(Command("updateSettings", [["syncedWindowClose": .string(choice.rawValue)]]), origin: .native)
        }
        var chosen = confirmation
        chosen.everywhere = choice == .everywhere
        proceed(chosen)
      }
      askGuarded(alert, windowId: id, setting: nil, store: store, reservesClose: true,
        current: confirmation.isCurrent, onStale: retry, alternate: { choose(.everywhere) }, then: { choose(.here) })
    }
    guard setting == "warnBeforeClosingWindow" else {
      let receipts = targets.map { PageIssuer.shared?.commandReceipt(tabId: $0) }
      return present(workCount: 0, documentsAreCurrent: {
        targets.map { PageIssuer.shared?.commandReceipt(tabId: $0) } == receipts
      })
    }
    let scan = UUID()
    closeWarningScans[id] = scan
    pending.insert(id)
    reservedCloses.insert(id)
    scanCloseWork(targets, store: store) { documents in
      guard closeWarningScans[id] == scan else { return }
      closeWarningScans[id] = nil
      pending.remove(id)
      reservedCloses.remove(id)
      guard admission.isCurrent else { return }
      guard targetsAreCurrent() else { return retry() }
      present(workCount: documents.count) {
        documents.allSatisfy { PageIssuer.shared?.documentStamp(tabId: $0.key) == $0.value }
      }
    }
  }

  @discardableResult
  static func askGuarded(
    _ alert: NSAlert, windowId: String, setting: String?, store: Store, reservesClose: Bool = false,
    current: @escaping @MainActor () -> Bool = { true }, onStale: (@MainActor () -> Void)? = nil,
    alternate: (@MainActor () -> Void)? = nil, then proceed: @escaping @MainActor () -> Void
  ) -> Bool {
    guard let admission = NativeWorkspaceWindows.Admission(windowId, store: store),
      let window = admission.window,
      WorkspaceSheetGuard.claim(&pending, windowId: windowId, closing: store.memory.closingWindows) else { return false }
    let receipt = UUID()
    let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
      MainActor.assumeIsolated { _ = settleSheet(windowId, receipt: receipt) }
    }
    sheets[windowId] = WindowSheet(alert: alert, window: window, observer: observer, receipt: receipt)
    if reservesClose { reservedCloses.insert(windowId) }
    let decide: (NSApplication.ModalResponse) -> Void = { [weak alert] response in
      guard settleSheet(windowId, receipt: receipt), admission.isCurrent else { return }
      guard current() else {
        if response == .alertFirstButtonReturn || alternate != nil && response == .alertSecondButtonReturn, let onStale {
          DispatchQueue.main.async {
            guard admission.isCurrent else { return }
            onStale()
          }
        }
        return
      }
      if let setting, let alert, alert.showsSuppressionButton, alert.suppressionButton?.state == .on {
        _ = try? store.dispatch(Command("updateSettings", [[setting: false]]), origin: .native)
      }
      if response == .alertFirstButtonReturn { proceed() }
      if response == .alertSecondButtonReturn, let alternate { alternate() }
    }
    #if DEBUG
    if closeWarningProbe?.windowId == windowId, closeWarningProbe?.title == nil,
      setting == "warnBeforeClosingWindow" || (setting == "warnBeforeClosingLastTab" && closeWarningProbe?.held == true)
        || (setting == nil && alternate != nil && closeWarningProbe?.held == true) {
      closeWarningProbe?.title = alert.messageText
      closeWarningProbe?.detail = alert.informativeText
      closeWarningProbe?.alert = alert
      if closeWarningProbe?.held == true { closeWarningProbe?.decide = decide }
      else { decide(.alertFirstButtonReturn) }
      return true
    }
    #endif
    if window.isVisible {
      alert.beginSheetModal(for: window, completionHandler: decide)
    } else {
      decide(alert.runModal())
    }
    return true
  }

  private static func settleSheet(_ windowId: String, receipt: UUID) -> Bool {
    guard let sheet = sheets[windowId], sheet.receipt == receipt else { return false }
    sheets[windowId] = nil
    pending.remove(windowId)
    reservedCloses.remove(windowId)
    if let observer = sheet.observer { NotificationCenter.default.removeObserver(observer) }
    return true
  }

  private static func cancelCloseWarnings() {
    #if DEBUG
    closeWarningProbe = nil
    #endif
    for id in closeWarningScans.keys {
      pending.remove(id)
      reservedCloses.remove(id)
    }
    closeWarningScans.removeAll()
    for (id, sheet) in sheets where settleSheet(id, receipt: sheet.receipt) {
      if let parent = sheet.window, parent.attachedSheet === sheet.alert.window {
        parent.endSheet(sheet.alert.window, returnCode: .abort)
      } else if NSApp.modalWindow === sheet.alert.window {
        NSApp.stopModal(withCode: .abort)
      }
    }
  }

  private static func profileMoveAlert() -> NSAlert {
    confirmAlert("Move Tab to Profile?", message: "Moving tabs between profiles could result in some data being lost.", button: "Move Tab", suppression: "Don't warn me again")
  }

  static func dropTabsToProfile(
    windowId: String, ids: [String], snapshot: JSONValue, drop: JSONValue, source: String, target: String,
    completion: @escaping @MainActor (Bool) -> Void
  ) {
    guard let store = WorkspaceWrites.store else { return completion(false) }
    let ownership = NativeStoreHandle.ownershipGeneration
    let warning = store.state.needsProfileMoveWarning(source, target)
    let finish: @MainActor () -> Void = {
      guard WorkspaceWrites.store === store, NativeStoreHandle.ownershipGeneration == ownership,
        store.state.windows[windowId]?.profileId == target else { return completion(false) }
      let before = store.state
      let command = Command("dropTabsToProfile", [
        JSONValue(ids), drop, .string(windowId), .string(source), .string(target), .bool(warning), snapshot,
      ])
      guard (try? store.dispatch(command, origin: .native))?.result == .bool(true) else { return completion(false) }
      materializeChanges(before: before, after: store.state)
      FrameUpdates.flush()
      completion(true)
    }
    guard warning else { return finish() }
    if !askGuarded(profileMoveAlert(), windowId: windowId, setting: "warnBeforeMovingTabsToProfile",
      store: store, alternate: { completion(false) }, then: finish) {
      completion(false)
    }
  }

  static func moveFromSidebar(_ tabId: String, windowId: String, target: String, store: Store) {
    guard let tab = store.state.tabs[tabId], tab.windowId == windowId, !Ids.isIncognitoProfile(tab.profileId) else { return }
    if target == "new" {
      NativeSidebarMenus.createProfile(windowId: windowId, store: store) { [weak store] profile in
        guard let store else { return }
        moveFromSidebar(tabId, windowId: windowId, target: profile, store: store)
      }
      return
    }
    let profile = target
    guard store.state.profiles[profile] != nil else { return }
    let finish: @MainActor @Sendable () -> Void = {
      guard store.state.tabs[tabId]?.windowId == windowId else { return }
      finishMovingToProfile(tabId, target: profile, store: store)
    }
    if store.state.needsProfileMoveWarning(tab.profileId, profile) {
      let alert = profileMoveAlert()
      askGuarded(alert, windowId: windowId, setting: "warnBeforeMovingTabsToProfile", store: store, then: finish)
    } else { finish() }
  }

  static func newTabInGroup(_ groupId: String, windowId: String, store: Store) {
    guard store.state.groups[groupId]?.windowId == windowId else { return }
    let command: Command
    if GroupMenu.newTabOpensBar(store.state, windowId: windowId) {
      if store.state.windowUi[windowId]?.json["panel"]?["newTab"]?.truthy == true {
        _ = try? store.dispatch(Command("closePanel", [.string(windowId)]), origin: .native)
        FrameUpdates.flush()
        restoreContentFocus(windowId: windowId, store: store)
        return
      }
      let generation = WindowHost.beginCommandFocus("newTab", windowId: windowId)
      if let generation { requestPanelFocus(windowId: windowId, tabId: store.state.activeTabId(windowId), generation: generation) }
      command = Command("openPanel", [.string(windowId), "", ["kind": "group", "groupId": .string(groupId)]])
    } else {
      command = Command("newTabInGroup", [.string(groupId)])
    }
    if let id = (try? store.dispatch(command, origin: .native))?.result?.string, !id.isEmpty {
      _ = try? store.dispatch(Command("activate", [.string(id)]), origin: .native)
    }
    FrameUpdates.flush()
  }

  private static func finishMovingToProfile(_ tabId: String, target: String, store: Store) {
    guard NativeStoreHandle.ownsWorkspace, NativeStoreHandle.store === store,
      let tab = store.state.tabs[tabId], store.state.profiles[target] != nil, tab.profileId != target else { return }
    let before = store.state
    _ = try? store.dispatch(Command("moveTabToProfile", [.string(tabId), .string(target)]), origin: .native)
    materializeChanges(before: before, after: store.state)
    FrameUpdates.flush()
  }

  static func confirmAlert(_ title: String, message: String, button: String, suppression: String = "Don’t ask me again") -> NSAlert {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: button)
    alert.addButton(withTitle: "Cancel")
    alert.showsSuppressionButton = true
    alert.suppressionButton?.title = suppression
    return alert
  }

  private static func profileName(_ profileId: String, in state: BrowserState) -> String {
    if Ids.isIncognitoProfile(profileId) { return "Incognito" }
    return (state.profiles[profileId] ?? state.profiles[state.settings.defaultProfileId])?.name ?? "Incognito"
  }

  private static func closeAlert(_ id: String, store: Store, workCount: Int) -> NSAlert? {
    let state = store.state
    guard let window = state.windows[id] else { return nil }
    let ids = closingTabs(in: state, windowId: id)
    let count = ids.count
    let tabs = "\(count) \(count == 1 ? "tab" : "tabs")"
    var profiles: [(String, Int)] = []
    for id in ids {
      let profile = state.tabs[id]?.profileId ?? window.profileId
      if let index = profiles.firstIndex(where: { $0.0 == profile }) { profiles[index].1 += 1 } else { profiles.append((profile, 1)) }
    }
    let message = profiles.count > 1
      ? (["Closing this window closes all tabs open across profiles:"] + profiles.map { profile, count in
          "  • \(count) \(count == 1 ? "tab" : "tabs") in \(profileName(profile, in: state))"
        }).joined(separator: "\n")
      : "This window has \(tabs) open in your \(profileName(window.profileId, in: state)) profile."
    let work = workCount == 0 ? "" : "\n\n\(workCount) \(workCount == 1 ? "tab may have" : "tabs may have") unsaved changes."
    return confirmAlert("Close \(tabs)?", message: message + work, button: count == 1 ? "Close Tab" : "Close All Tabs")
  }
}
