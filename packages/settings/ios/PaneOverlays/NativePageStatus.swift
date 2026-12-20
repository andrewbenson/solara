import AppKit
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
final class NativePageStatus {
  static let shared = NativePageStatus()

  private struct Text {
    let identity: PageIdentity
    var text: String
    var page: String?
  }

  private var lifecycle: Int?
  private weak var store: Store?
  private var observer: Int?
  private var texts: [String: Text] = [:]
  private var bubbles: [String: StatusBubbleHost] = [:]

  #if DEBUG && SOLARA_PROBES
  func probeText(_ id: String) -> String { texts[id]?.text ?? "" }
  #endif
  func start() {
    guard lifecycle == nil else { return }
    for name in [PaneOverlays.changed, TabSlots.changed] {
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.schedule() }
      }
    }
    TabPoolHost.shared.stateObservers.append { [weak self] in self?.schedule() }
    _ = PageRegistry.shared.observe { [weak self] event in
      guard let self else { return }
      if case .retired(let registration) = event,
        self.texts[registration.tabID]?.identity.registrationGeneration == registration.registrationGeneration {
        self.texts[registration.tabID] = nil
      }
      self.schedule()
    }
    PageIssuer.lifecycleObservers.append { [weak self] _, binding, event, value in
      self?.pageEvent(binding, event, value)
    }
    lifecycle = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.bind() }
    bind()
  }

  private func pageEvent(_ binding: PageHostBinding, _ event: String, _ value: JSONValue) {
    let id = binding.tabId
    var entry = texts[id].flatMap { $0.identity == binding.identity ? $0 : nil } ?? Text(identity: binding.identity, text: "")
    switch event {
    case "onStatus":
      entry.text = value["text"]?.string ?? ""
    case "onNavigationChange":
      guard let url = value["url"]?.string else { return }
      let page = Self.pageKey(url)
      if entry.page != nil && entry.page != page { entry.text = "" }
      entry.page = page
    case "onCrashed", "onDiscarded":
      entry.text = ""
      if event == "onDiscarded" { entry.page = nil }
    case "onPagePhysicalReplaced":
      entry = Text(identity: binding.identity, text: "")
    default:
      return
    }
    texts[id] = entry
    schedule()
  }

  static func pageKey(_ url: String) -> String {
    url.range(of: "#").map { String(url[..<$0.lowerBound]) } ?? url
  }

  private func schedule() {
    FrameUpdates.schedule(self) { [weak self] in self?.render() }
  }

  private func bind() {
    let current = NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen ? NativeStoreHandle.store : nil
    if current !== store {
      if let observer { store?.unsubscribe(observer) }
      bubbles.values.forEach { $0.removeFromSuperview() }
      bubbles.removeAll()
      texts.removeAll()
      store = current
      observer = current?.subscribe { [weak self] commit in
        let changes = commit.changes
        guard !changes.tabs.isEmpty || !changes.windows.isEmpty || !changes.profiles.isEmpty || !changes.splits.isEmpty ||
          !changes.peeks.isEmpty || changes.lists.contains("ui") || changes.settings else { return }
        Task { @MainActor in self?.schedule() }
      }
    }
    schedule()
  }

  private func render() {
    guard let store, NativeStoreHandle.store === store, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen else { return }
    let state = store.state
    var shown: Set<String> = []
    for window in state.windows.values where !store.memory.closingWindows.contains(window.id) && window.keptOnClose != true {
      let dark = ThemeScopeProjection.project(state, windowId: window.id).dark
      let peek = state.peeks[window.id]?.tabId
      for tabId in Splits.visiblePaneIds(state, windowId: window.id) where tabId != peek {
        guard let tab = state.tabs[tabId], tab.profileId == window.profileId, TabPoolHost.shared.pageView(tabId) != nil,
          let slot = Self.slot(window.id, tabId) else { continue }
        shown.insert(tabId)
        let bubble = bubbles[tabId] ?? StatusBubbleHost()
        if bubbles[tabId] == nil {
          bubble.autoresizingMask = [.width, .height]
          bubbles[tabId] = bubble
        }
        PaneOverlayHost.place(bubble, in: slot, bottom: false)
        bubble.setDark(dark)
        let identity = PageIssuer.shared?.binding(tabId: tabId)?.identity
        let text = texts[tabId].flatMap { $0.identity == identity && !tab.url.isEmpty ? $0.text : nil } ?? ""
        bubble.model.setStatus(text)
      }
    }
    for id in bubbles.keys where !shown.contains(id) {
      bubbles.removeValue(forKey: id)?.removeFromSuperview()
    }
    texts = texts.filter { state.tabs[$0.key] != nil }
  }

  static func slot(_ windowId: String, _ tabId: String) -> NSView? {
    guard let window = WindowHost.window(id: windowId) else { return nil }
    func visible(_ view: NSView?) -> NSView? {
      guard let view, view.window === window, !view.isHiddenOrHasHiddenAncestor, !view.bounds.isEmpty else { return nil }
      return view
    }
    if let slot = visible(NativePaneOverlays.nativePromptSlot(windowId, tabId)) { return slot }
    if let slot = visible(NativePageView.inlinePane(tabId: tabId, window: window)) { return slot }
    return visible(TabPoolHost.shared.pageView(tabId)?.superview)
  }

  #if DEBUG
  func snapshot(_ windowId: String) -> [String: [String: Any]] {
    var tabs: [String: [String: Any]] = [:]
    guard let window = WindowHost.window(id: windowId) else { return tabs }
    for (id, bubble) in bubbles where bubble.window === window {
      let model = bubble.model
      tabs[id] = ["statusBubble": ["text": model.text, "mounted": model.mounted, "pinnedTrailing": model.pinnedTrailing, "expanded": model.expanded,
        "hidden": bubble.isHiddenOrHasHiddenAncestor, "area": PanePopoverWrap.inWindow(bubble, bubble.bounds),
        "bubble": PanePopoverWrap.inWindow(bubble, bubble.bubbleFrame)]]
    }
    return tabs
  }
  #endif
}
