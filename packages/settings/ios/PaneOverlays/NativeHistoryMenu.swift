import AppKit
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
final class NativeHistoryMenu {
  static let shared = NativeHistoryMenu()

  static let width = 300.0
  static let margin = 8.0
  static let faviconX = 18.0

  private struct Open {
    let windowId: String
    let tabId: String
    let pageId: String
    let document: String?
    let navigation: Double?
    let url: String
    let items: [NavigationSwipeItem]
    let menu: PanePopover<HistoryPanelView>
  }

  private var open: Open?
  private var sequence = 0
  private weak var store: Store?
  private var observer: Int?
  private var lifecycle: Int?

  func start() {
    guard lifecycle == nil else { return }
    lifecycle = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.bind() }
    bind()
  }

  private func bind() {
    let current = NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen ? NativeStoreHandle.store : nil
    guard current !== store else { return }
    if let observer { store?.unsubscribe(observer) }
    dismiss()
    store = current
    observer = current?.subscribe { [weak self] commit in
      let changes = commit.changes
      guard !changes.tabs.isEmpty || !changes.windows.isEmpty || !changes.splits.isEmpty || !changes.peeks.isEmpty else { return }
      Task { @MainActor in self?.validate() }
    }
  }

  func open(windowId: String, tabId: String, back: Bool, anchor: CGFloat?) -> Bool {
    guard let store = NativeStoreHandle.store, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen,
      TabPoolHost.shared.pageView(tabId) != nil, NativePageStatus.slot(windowId, tabId) != nil else { return false }
    start()
    dismiss()
    sequence += 1
    let request = sequence
    let pageId = store.state.tabs[tabId]?.pageIn.flatMap { $0.isEmpty ? nil : $0 } ?? tabId
    let document = PageIssuer.shared?.commandReceipt(tabId: pageId).map { "\(NativeStoreHandle.ownershipGeneration):\($0)" }
    let navigation = store.state.tabs[pageId]?.navigation?.seq
    let url = store.state.tabs[pageId]?.url ?? ""
    Self.items(tabId: tabId, pageId: pageId, back: back) { [weak self] items in
      guard let self, self.sequence == request, !items.isEmpty, let store = NativeStoreHandle.store,
        store.state.tabs[pageId]?.navigation?.seq == navigation, store.state.tabs[pageId]?.url == url,
        store.state.tabs[tabId]?.windowId == windowId, let slot = NativePageStatus.slot(windowId, tabId) else { return }
      self.present(Open(windowId: windowId, tabId: tabId, pageId: pageId, document: document, navigation: navigation, url: url,
        items: items, menu: PanePopover(HistoryPanelView(frame: .zero))), slot: slot, anchor: anchor)
    }
    return true
  }

  private func present(_ entry: Open, slot: NSView, anchor: CGFloat?) {
    guard let state = NativeStoreHandle.store?.state else { return }
    let dark = PaneOverlayLook.dark(entry.windowId) ?? false
    let look = PaneOverlayLook.theme(dark: dark)
    let panel: [String: Any] = ["items": entry.items.map { ["title": $0.title, "url": $0.url, "newTab": $0.newTab] },
      "profileId": state.tabs[entry.tabId]?.profileId ?? state.windows[entry.windowId]?.profileId ?? "", "dark": dark,
      "theme": ["textPrimary": look["textPrimary"] ?? "", "textSecondary": look["textSecondary"] ?? "", "icon": look["icon"] ?? ""]]
    guard let data = try? JSONSerialization.data(withJSONObject: panel),
      let decoded = try? JSONDecoder().decode(HistoryPanelState.self, from: data) else { return }
    open = entry
    let menu = entry.menu
    menu.wrap.autoresizingMask = [.width, .height]
    menu.body.favicons.loader = { request in try await NativeSidebar.favicon(request) }
    menu.body.onHeight = { [weak menu] in menu?.setHeight($0) }
    menu.popover.onDismiss = { [weak self, weak menu] in
      guard let self, let menu, self.open?.menu === menu else { return }
      self.dismiss()
    }
    menu.body.onEvent = { [weak self, weak menu] event in
      guard let self, let menu, let open = self.open, open.menu === menu, self.current(open) else { return }
      self.handle(event, open)
    }
    menu.place(in: slot)
    menu.body.update(decoded)
    let left = max(Self.margin, (anchor ?? 21) - Self.faviconX - 2)
    menu.popover.set(placement: PopoverPlacement(width: Self.width, top: Self.margin, left: left), dark: dark)
    AutoHideHost.holdsChanged(entry.windowId)
  }

  private func handle(_ event: HistoryPanelEvent, _ open: Open) {
    switch event {
    case .fullHistory:
      dismiss()
      _ = NativeWorkspaceCommands.perform("openLibraryPage", arg: #"{"page":"history"}"#, windowId: open.windowId)
    case .open(let index, let click):
      guard open.items.indices.contains(index) else { return }
      let item = open.items[index]
      let mode = click.meta || click.middle ? (click.shift ? "foreground" : "background")
        : click.alt ? "split" : click.shift ? "window" : "current"
      if mode == "current" || mode == "split" || item.url.isEmpty {
        dismiss()
        var arg: JSONObject = ["tabId": .string(open.tabId), "offset": .number(Double(item.offset)), "newTab": .bool(item.newTab)]
        arg["document"] = open.document.map(JSONValue.string) ?? .null
        _ = NativeWorkspaceCommands.perform("historyItem", arg: JSONValue.object(arg).text(), windowId: nil)
        return
      }
      if mode != "background" { dismiss() }
      NativeBookmarkCommands.openURL(item.url, mode: mode, windowId: open.windowId)
    }
  }

  private func current(_ open: Open) -> Bool {
    guard let state = NativeStoreHandle.store?.state, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen,
      let tab = state.tabs[open.tabId], tab.windowId == open.windowId,
      (state.tabs[open.tabId]?.pageIn.flatMap { $0.isEmpty ? nil : $0 } ?? open.tabId) == open.pageId,
      state.tabs[open.pageId]?.navigation?.seq == open.navigation, state.tabs[open.pageId]?.url == open.url,
      Splits.visiblePaneIds(state, windowId: open.windowId).contains(open.tabId), state.peeks[open.windowId]?.tabId != open.tabId,
      open.menu.wrap.window != nil else { return false }
    return PageIssuer.shared?.commandReceipt(tabId: open.pageId).map { "\(NativeStoreHandle.ownershipGeneration):\($0)" } == open.document
  }

  private func validate() {
    guard let open else { return }
    guard let state = NativeStoreHandle.store?.state, let tab = state.tabs[open.tabId], tab.windowId == open.windowId,
      Splits.visiblePaneIds(state, windowId: open.windowId).contains(open.tabId), state.peeks[open.windowId]?.tabId != open.tabId
    else { return dismiss() }
  }

  func dismiss() {
    sequence += 1
    guard let entry = open else { return }
    open = nil
    entry.menu.wrap.removeFromSuperview()
    AutoHideHost.holdsChanged(entry.windowId)
  }

  static func items(tabId: String, pageId: String, back: Bool, _ completion: @escaping ([NavigationSwipeItem]) -> Void) {
    guard let issuer = PageIssuer.shared, let store = NativeStoreHandle.store else { return }
    let facts = store.menuHistoryFacts(pageId)
    let kept = store.forwardOverlay(pageId)
    if kept != nil && back { return completion([]) }
    let issued: Bool = issuer.store.sequence {
      guard let binding = issuer.binding(tabId: tabId), issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else { return false }
      issuer.issueInScope(tabId: tabId, identity: binding.identity, command: .navigationEntries) { result in
        guard case .success(let value) = result, let entries = value.foundation as? [[String: Any]] else { return }
        let current = entries.firstIndex { $0["current"] as? Bool == true } ?? -1
        var items: [NavigationSwipeItem] = []
        func add(_ index: Int) {
          let entry = entries[index]
          let url = entry["url"] as? String ?? ""
          let title = entry["title"] as? String ?? ""
          items.append(.init(title: title.isEmpty ? url : title, url: url, offset: index - current))
        }
        if let kept {
          var index = max(current, 0)
          while entries.indices.contains(index), items.count < 15 { add(index); index += 1 }
          if items.isEmpty { items.append(.init(title: kept.title.isEmpty ? kept.url : kept.title, url: kept.url, offset: 0)) }
          return completion(items)
        }
        if current >= 0 {
          let step = back ? -1 : 1
          var index = current + step
          while entries.indices.contains(index), items.count < 15 { add(index); index += step }
        }
        if back, facts.backToNewTab, items.count < 15 { items.append(.init(title: "New Tab", url: "", offset: -max(0, current), newTab: true)) }
        completion(items)
      }
      return true
    }
    if !issued { completion([]) }
  }

  #if DEBUG
  func snapshot(_ windowId: String) -> [String: [String: Any]] {
    guard let open, open.windowId == windowId, open.menu.wrap.window != nil else { return [:] }
    return [open.tabId: ["history": open.menu.describe(PanePopoverWrap.inWindow)]]
  }
  #endif
}
