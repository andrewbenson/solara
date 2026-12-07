import AppKit
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
final class NativePageSwipes {
  static let shared = NativePageSwipes()

  private var lifecycle: Int?
  private weak var store: Store?
  private var observer: Int?
  private var swipes: [String: NativeNavigationSwipe] = [:]
  private var presentationRevision: UInt64 = 0
  private var presentedDark: [String: Bool] = [:]
  private var engineHistory: [String: (identity: PageIdentity, back: Bool, forward: Bool)] = [:]

  func start() {
    guard lifecycle == nil else { return }
    for name in [PaneOverlays.changed, TabSlots.changed] {
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.schedule() }
      }
    }
    TabPoolHost.shared.stateObservers.append { [weak self] in self?.schedule() }
    TabPoolHost.shared.pageEventObservers.append { [weak self] _, _, _ in self?.schedule() }
    _ = PageRegistry.shared.observe { [weak self] _ in self?.schedule() }
    PageIssuer.lifecycleObservers.append { [weak self] _, binding, event, value in
      guard let self, event == "onNavigationChange", let back = value["canGoBack"]?.bool, let forward = value["canGoForward"]?.bool else { return }
      self.engineHistory[binding.tabId] = (binding.identity, back, forward)
      self.presentationRevision &+= 1
      self.schedule()
    }
    lifecycle = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.bind() }
    bind()
  }

  private func schedule() {
    FrameUpdates.schedule(self) { [weak self] in self?.render() }
  }

  private func bind() {
    let current = NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen ? NativeStoreHandle.store : nil
    if current !== store {
      if let observer { store?.unsubscribe(observer) }
      swipes.values.forEach { $0.stop() }
      swipes.removeAll()
      engineHistory.removeAll()
      store = current
      observer = current?.subscribe { [weak self] commit in
        let changes = commit.changes
        guard !changes.tabs.isEmpty || !changes.windows.isEmpty || !changes.profiles.isEmpty || !changes.splits.isEmpty ||
          !changes.peeks.isEmpty || !changes.live.isEmpty || changes.lists.contains("ui") || changes.settings else { return }
        Task { @MainActor in self?.schedule() }
      }
    }
    schedule()
  }

  private func render() {
    guard let store, NativeStoreHandle.store === store, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen,
      PageIssuer.shared != nil else { return }
    let snapshot = store.snapshot
    let state = snapshot.state
    var shown: Set<String> = []
    var dark: [String: Bool] = [:]
    for window in state.windows.values where !store.memory.closingWindows.contains(window.id) && window.keptOnClose != true
      && !NativeWindowShell.nativeLayoutActive(window.id) {
      dark[window.id] = ThemeScopeProjection.project(state, windowId: window.id).dark
    }
    if dark != presentedDark {
      presentedDark = dark
      presentationRevision &+= 1
    }
    for (windowId, isDark) in dark {
      let peek = state.peeks[windowId]?.tabId
      let theme = PaneOverlayLook.theme(dark: isDark)
      let presentation: [String: Any] = ["theme": ["dark": isDark, "textPrimary": theme["textPrimary"] ?? "", "textSecondary": theme["textSecondary"] ?? ""]]
      for tabId in Splits.visiblePaneIds(state, windowId: windowId) where tabId != peek {
        guard let tab = state.tabs[tabId], tab.profileId == state.windows[windowId]?.profileId, PanePrompts.owns(tabId),
          let slot = NativePageStatus.slot(windowId, tabId) else { continue }
        shown.insert(tabId)
        let registration = TabPoolHost.shared.presentationRegistration(tabId) ?? PageRegistration(tabID: tabId, registrationGeneration: 0)
        if swipes[tabId]?.matches(registration, url: tab.url) != true || swipes[tabId]?.windowId != windowId {
          swipes[tabId]?.stop()
          swipes[tabId] = NativeNavigationSwipe(windowId: windowId, generation: 0, registration: registration, compatibilityURL: tab.url)
        }
        let identity = PageIssuer.shared?.binding(tabId: tabId)?.identity
        let engine = engineHistory[tabId].flatMap { $0.identity == identity ? (back: $0.back, forward: $0.forward) : nil }
        swipes[tabId]?.place(input: slot, drawing: slot, presentation: presentation, state: state, revision: snapshot.rev,
          presentationRevision: presentationRevision, engineHistory: engine)
      }
    }
    for id in swipes.keys where !shown.contains(id) {
      swipes.removeValue(forKey: id)?.stop()
    }
    engineHistory = engineHistory.filter { state.tabs[$0.key] != nil }
  }

  #if DEBUG
  func snapshot(_ windowId: String) -> [String: [String: Any]] {
    var tabs: [String: [String: Any]] = [:]
    guard let window = WindowHost.window(id: windowId) else { return tabs }
    for (id, swipe) in swipes where swipe.windowId == windowId && swipe.capsule.window === window {
      tabs[id] = ["swipe": swipe.describeCapsule(PanePopoverWrap.inWindow)]
    }
    return tabs
  }
  #endif
}
