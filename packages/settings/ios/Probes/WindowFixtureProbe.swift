#if DEBUG
import AppKit
import Foundation
import SolaraCore
import SolaraShell
import SolaraModel
import SolaraStore
import SolaraUI

@MainActor
public enum WindowFixtureProbe {
  #if SOLARA_PROBES
  public static func strip(_ id: String, action: String, item: String, x: Double, y: Double) -> Any? {
    let page = NativeTopStrip.hosts[id]?.view.current
    let peek = TopStripPeekHost.hosts[id]?.view
    switch action {
    case "read": return TopStripRead.snapshot(windowId: id, trace: nil)
    case "hoverShifts": return NativeTopStrip.hoverShifts(windowId: id)
    case "screen":
      guard let f = WindowHost.window(id: id)?.screen?.visibleFrame else { return nil }
      return [f.minX, f.minY, f.width, f.height]
    case "resize":
      guard x >= 280, y >= 200, x <= 4096, y <= 4096, let host = WindowHost.window(id: id) else { return nil }
      host.setContentSize(NSSize(width: x, height: y))
    case "traceGroup": page?.traceGroup(item)
    case "traceSlot": page?.traceSlot(item)
    case "glowOver": TopStripGlowHost.hosts[id]?.applyDropOver(x == 1)
    case "traceGlow": TopStripGlowHost.hosts[id]?.view.startTrace()
    case "tracePeek": peek?.traceSlide()
    case "traceDock":
      guard let dock = NativeSidebarDock.dock(id) else { return nil }
      dock.devDockPeekEnabled = { TopStripPeekHost.hosts[id]?.view.peek.enabled ?? false }
      dock.devTraceDock()
    case "group": return page?.groupTrace ?? []
    case "slot": return page?.slotTrace ?? []
    case "glow": return TopStripGlowHost.hosts[id]?.view.trace ?? []
    case "peek": return peek?.slideTrace ?? []
    case "dock": return NativeSidebarDock.dock(id)?.devDockTrace ?? []
    case "show": peek?.peek.show()
    case "hide": peek?.peek.hide()
    case "pin" where (0...1).contains(x): peek?.pin(x)
    case "incoming":
      guard let host = NativeTopStrip.incomingPage(id), case .some(let before) = host.incoming(at: CGPoint(x: x, y: y)) else { return NSNull() }
      return ["beforeId": before as Any? ?? NSNull()]
    case "external": return NativeLayoutChrome.dockedDropActive(id) || NativeTopStrip.hosts[id]?.externalDropActive == true
    case "clearLanded": SidebarDragHub.controller(windowId: id)?.clearLanded()
    case "traceRows" where (1...10000).contains(x):
      SidebarDragTrace.shared.startRows(milliseconds: x) { SidebarDragHub.controller(windowId: id)?.shownRows() ?? [] }
    case "rowSamples":
      let samples = SidebarDragTrace.shared.rowSamples
      guard let offset = Int(exactly: x), (0...samples.count).contains(offset) else { return nil }
      return ["count": samples.count, "frames": Array(samples.dropFirst(offset).prefix(6))] as [String: Any]
    case "media":
      guard ["t1", "g1a", "p1"].contains(item), let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: item) else { return nil }
      _ = issuer.reserveEvent(binding, name: "onMediaAccess", payload: [
        "screen": .bool(x == 1 && item == "t1"), "camera": .bool(x == 1 && item != "t1"), "microphone": .bool(x == 1 && item == "p1")])
    case "theme":
      guard let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: item),
        let tab = issuer.store.state.tabs[item], let color = ["t1": "#2b6cb0", "g1a": "#f6e05e", "t2": "#1a202c"][item] else { return nil }
      var report = issuer.store.state.stateJSON["live"]?.object?[item]?.object ?? [:]
      report["type"] = "navigation"
      report["url"] = .string(tab.url)
      report["title"] = .string(tab.title)
      report["themeColor"] = x == 1 ? .string(color) : .null
      return issuer.report(binding, report: .object(report))
    default: return nil
    }
    return true
  }

  public static func promptAction(_ action: String, tabId: String, args: [String], payload: [String: Any]) -> Any? {
    guard SolaraCoreTestHooksAllowed() else { return nil }
    switch action {
    case "popover": return NativeSelectionTools.popoverSnapshot()[tabId] as Any? ?? NSNull()
    case "state": return PanePrompts.devState(tabId)
    case "overlays": return PaneOverlayRead.snapshot(windowId: args[0]) as Any? ?? NSNull()
    case "answer": return PanePrompts.devAnswer(tabId, kind: args[0], id: args[1], action: args[2], option: args[3])
    case "matches": return PanePrompts.devPromptMatches(tabId, kind: args[0], needle: args[1])
    case "hold": return PanePrompts.devCredentialHold(tabId, kind: args[0])
    case "capture": return PanePrompts.devCredentialCapture(tabId, kind: args[0], action: args[1])
    case "held": return PanePrompts.devCredentialHeld()
    case "outcomes":
      let v = PanePrompts.devCredentialOutcomes()
      return ["count": v.count, "last": v.last, "draws": v.draws, "refused": v.refused]
    case "fixture":
      if args[0] == "onAutofillPrompt" { return TabPoolHost.shared.devPageEvent(tabId, args[0], payload) }
      if args[0] == "onPopupBlocked" || args[0] == "onPageMessage" && payload["kind"] as? String == "drm" {
        return PanePrompts.devFixture(tabId, name: args[0], payload: payload)
      }
      return nil
    case "consent":
      NativeEngineCommands.consent = true
      return NativeEngineCommands.confirmations
    default: return nil
    }
  }

  public static func resolvePrompt(_ replay: String?, done: @escaping (String) -> Void) {
    if let replay { PanePrompts.devCredentialReplay(replay, done) }
    else { PanePrompts.devCredentialRelease(done) }
  }

  public static func peek(_ id: String, action: String, tabId: String, number: Int) -> [String: Any] {
    switch action {
    case "sample": return ["slot": NativePeek.sample(id) as Any? ?? NSNull()]
    case "frames": return ["frames": ["PeekOverlayView", "InlinePeekSlotView", "SolaraCoreWebView#1"].map { DropProbe.frame(windowNumber: number, classContains: $0) }]
    case "holdLittle", "releaseLittle":
      TabPoolHost.shared.holdNewLittlePages = action == "holdLittle"
      return ["accepted": true]
    case "reuseLittleID":
      guard TabPoolHost.shared.holdNewLittlePages, let store = WorkspaceWrites.store,
        let little = store.state.windows.values.first(where: { $0.isSmall }),
        let tab = store.state.activeTabId(little.id), TabPoolHost.shared.pageView(tab) == nil else { return ["accepted": false] }
      let revision = store.pageNavigationRevision(tab)
      let commit = try? store.transact { session in
        let original = session.state
        session.set(session.removeTabs(original, [tab], record: false))
        session.set(original)
      }
      return ["accepted": commit != nil && store.pageNavigationRevision(tab) > revision, "tab": tab]
    case "replacePeekURL":
      TabPoolHost.shared.replaceNextPeekURL = true
      return ["accepted": true]
    case "remount": return ["accepted": false]
    case "closeTab": return ["consumed": NativeWorkspaceCommands.perform("closeTab", arg: nil, windowId: id)]
    default: return ["accepted": NativePeek.action(id, tabId: tabId, action: action)]
    }
  }
  #endif

  public static func retentionWarning(_ arm: Bool) -> String? {
    NativeWorkspaceCommands.devCloseWarning("w1", action: arm ? "arm" : "read")
  }

  public static func closeWarning(_ choice: String) -> String? {
    NativeWorkspaceCommands.devCloseWarning("closing", action: choice)
  }

  public static func closeReceipt(_ tabId: String) -> String? {
    guard !NativeStoreHandle.frozen, let issuer = PageIssuer.shared, issuer.store === NativeStoreHandle.store else { return nil }
    return issuer.commandReceipt(tabId: tabId).map { "\(NativeStoreHandle.ownershipGeneration):\($0)" }
  }

  public static func closeEcho() -> Bool {
    guard SolaraCoreTestHooksAllowed(), let issuer = PageIssuer.shared,
      let binding = issuer.binding(tabId: "a"), issuer.isCurrent(binding) else { return false }
    _ = issuer.reserveEvent(binding, name: "onWindowClose", payload: ["withWindow": false])
    return true
  }

  #if SOLARA_PROBES
  public static func movingPage(_ id: String) -> CALayer? {
    NativeSidebar.hosts[id]?.view.current?.layer ?? NativeTopStrip.hosts[id]?.view.current?.layer
  }

  public static func pager(_ id: String) throws -> [String: Any] {
    func json(_ text: String) throws -> Any {
      try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
    }
    return ["description": try json(NativeProfilePager.describe(id)), "pages": try json(NativeSidebar.pages(windowId: id) ?? "null"),
      "state": SwipeRead.pager(windowId: id) as Any? ?? NSNull(), "peek": TopStripPeekHost.hosts[id]?.describe() as Any? ?? NSNull()]
  }

  public static func pagerTrace(_ id: String, enabled: Bool) throws -> Any {
    let raw = PagerTrace.toggle(id, enabled)
    if enabled { return ["started": true] }
    return try JSONSerialization.jsonObject(with: Data(raw.utf8))
  }

  public static func selectProfile(_ id: String, profile: String) {
    NativeProfilePager.select(windowId: id, profileId: profile)
  }
  #endif

  public static func littleAction(_ action: String, id: String) {
    if action == "littleHotKey" { LittleShortcut.shared.simulatePress() }
    if action == "littleMenuPin", WindowHost.window(id: id)?.isKeyWindow == true { WindowDriver.toggleLittlePin() }
  }

  public static func little(_ id: String) throws -> [String: Any] {
    let raw = NativeMedia.probe(kind: "littleSolara.bar", windowId: id)
    let bars = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]]
    let host = NativeLittleSolara.host(id)
    let buttons = host?.projectedBar?.buttons ?? []
    return ["hotKey": LittleShortcut.shared.binding, "message": LittleShortcut.shared.message ?? "",
      "returnArmed": host?.origin != nil, "returns": LittleSolaraHost.simulatedReturns,
      "icons": Dictionary(uniqueKeysWithValues: buttons.map { ($0.id, $0.icon) }),
      "disabled": buttons.filter { $0.disabled == true }.map(\.id),
      "history": NativeHistoryMenu.shared.snapshot(id),
      "active": NativeLittleSolara.active(id), "shell": NativeLittleSolara.describe(id) as Any? ?? NSNull(),
      "cards": HostedSmallWindowCard.describe(id), "bar": bars?.first as Any? ?? NSNull()]
  }

  #if SOLARA_PROBES
  public static func statusPlacement() -> [Double] {
    guard let snapshot = NativeWindowShell.host("w1")?.commandPanelAnchors?.snapshot,
      let viewport = snapshot.pageViewports["a"], let page = snapshot.pages["a"],
      let bubble = PaneOverlayRead.statusBubble(windowId: "w1", tabId: "a"),
      let frame = bubble["bubble"] as? [Double], frame.count == 4, bubble["hidden"] as? Bool == false else { return [] }
    return [frame[1] + frame[3], Double(viewport.maxY), Double(page.maxY)]
  }
  #endif

  public static func placementEvent(_ action: String) -> Bool {
    if action == "down" || action == "up" {
      guard let issuer = PageIssuer.shared, let registration = issuer.binding(tabId: "a")?.registration,
        let id = issuer.store.state.tabs["a"]?.windowId else { return false }
      AutoHideHost.scroll(windowId: id, registration: registration, direction: action)
      return true
    }
    return TabPoolHost.shared.devPageEvent("a", "onStatus", ["text": action == "status" ? "https://example.com/a-link" : ""])
  }

  public static func siteCards() -> [[Double]] {
    let raw = NativeSiteControls.shared.describe(windowId: "w1")
    let menus = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]]
    return (menus ?? []).compactMap { menu in
      guard menu["tabId"] as? String == "a", let card = menu["card"] as? [Double], card.count == 4, abs(card[2] - 288) < 0.5 else { return nil }
      return card
    }
  }

  public static func toolbarEvent(_ tabId: String, scroll: Bool, url: String, title: String) -> Bool {
    if scroll {
      return TabPoolHost.shared.devPageEvent(tabId, "onPageMessage", ["kind": "scroll", "data": ["state": "down"]])
    }
    if tabId == "c" {
      guard let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: tabId),
        let facts = issuer.store.pageFacts(tabId) else { return false }
      return issuer.report(binding, report: [
        "type": "navigation", "eventSeq": JSONValue(facts.newestEventSeq + 1), "url": .string(url), "title": .string(title),
        "themeColor": issuer.store.state.stateJSON["live"]?.object?[tabId]?.object?["themeColor"] ?? .null,
        "isLoading": false, "canGoBack": false, "canGoForward": false])
    }
    let payload: [String: Any] = ["url": url, "title": title, "isLoading": false, "canGoBack": false, "canGoForward": false,
      "themeColor": tabId == "a" ? "#C0392B" : "#2471A3"]
    return TabPoolHost.shared.devPageEvent(tabId, "onNavigationChange", payload)
  }

  public static func stripHost(_ windowId: String, tabId: String) -> String? {
    AutoHideHost.devStripHost(windowId: windowId, tabId: tabId)
  }

  public static func presentation(_ windowId: String) -> [String: Any]? {
    NativeWindowShell.describe(windowId)
  }

  public static func pageRegistrations() -> [[String: Any]] {
    TabPoolHost.shared.livePages().map { page in
      page.filter { ["tabId", "engine", "sessionGeneration", "registrationGeneration", "ready"].contains($0.key) }
    }
  }

  public static func generation(_ windowId: String) -> UInt64 {
    NativeWindowShell.nativeLayoutGeneration(windowId)
  }

  public static func stripPeek(_ windowId: String, visible: Bool) {
    guard let peek = TopStripPeekHost.hosts[windowId]?.view.peek else { return }
    if visible { peek.show() } else { peek.hide() }
  }

  public static func focusPage(_ tabId: String) -> Bool {
    guard let issuer = PageIssuer.shared else { return false }
    return issuer.store.sequence {
      guard let binding = issuer.binding(tabId: tabId), issuer.ensurePageEstablished(binding),
        issuer.isCurrent(binding) else { return false }
      issuer.issueInScope(tabId: tabId, identity: binding.identity, command: .focus) { _ in }
      return true
    }
  }

  public static func openProfileForm(_ windowId: String, store: Store, name: String = "B3 Work", shareWith: String = "default") {
    NativeSidebarMenus.requestProfileCreation(windowId: windowId, store: store, presetName: name,
      presetShareWith: shareWith, finished: { _ in })
  }

  public static func chromiumSecurity(_ tabId: String) async -> String? {
    guard let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: tabId) else { return nil }
    return await withCheckedContinuation { reply in
      issuer.issue(tabId: tabId, identity: binding.identity, command: .getSecurityInfo) { result in
        let value = (try? result.get())?.foundation as? [String: Any]
        reply.resume(returning: value?["chromium"] as? String)
      }
    }
  }

  public static func scheduler(_ task: String, options: [String: Any]) throws -> [String: Any] {
    let result = NativeLaunchWork.dev(task, NativeLaunchWorkOptions(options))
    return (try JSONSerialization.jsonObject(with: Data(result.utf8))) as? [String: Any] ?? [:]
  }

  public static func materialize(before: BrowserState, after: BrowserState) {
    NativeWorkspaceCommands.materializeChanges(before: before, after: after)
  }

  public static func favicon(_ url: String) async -> String? {
    await NativeHistoryCatalog.faviconURI(page: url, source: nil, profileId: Settings.defaultProfileID, dark: false)
  }

  public static func mountToolbarBackdrop(windowId: String, tabId: String, dark: Bool, window: NSWindow) -> Bool {
    HostedToolbarBackdrop.mountDriverFixture(windowId: windowId, tabId: tabId, dark: dark, window: window)
  }

  public static func backdrops(_ windowId: String) -> [[String: Any]] {
    HostedToolbarBackdrop.describe(windowId)
  }
}
#endif
