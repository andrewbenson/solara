import AppKit
import SolaraCore
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
final class CompatibilityProfileChrome {
  static func register() {
    HostedViews.register("compatibilityProfileDots") { mount(windowId: $0, control: .dots) }
    HostedViews.register("compatibilityProfileIndicator") { mount(windowId: $0, control: .indicator) }
  }

  private static func mount(windowId: String, control: CompatibilityProfileChromeView.Control) -> HostedContent {
    let owner = CompatibilityProfileChrome(windowId: windowId, control: control)
    return HostedContent(view: owner.view, onUnmount: { owner.end() }, takesFocus: false)
  }

  private let windowId: String
  private let view: CompatibilityProfileChromeView
  private weak var store: Store?
  private var subscription: Int?
  private var lifecycle: Int?

  private init(windowId: String, control: CompatibilityProfileChromeView.Control) {
    self.windowId = windowId
    view = CompatibilityProfileChromeView(control: control)
    view.onProfile = { [weak self] id in
      guard let self, let state = self.current?.state, state.windows[windowId]?.incognito == false,
        state.profileOrder.contains(id) else { return }
      NativeProfilePager.select(windowId: windowId, profileId: id)
    }
    view.onMenu = { [weak self] in
      guard self?.current?.state.windows[windowId]?.incognito == false else { return }
      _ = NativeWorkspaceCommands.perform("openProfileMenu", windowId: windowId)
    }
    lifecycle = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.bind() }
  }

  private var current: Store? {
    guard let store, WorkspaceWrites.store === store, view.window === WindowHost.window(id: windowId),
      view.window != nil, !view.isHiddenOrHasHiddenAncestor, !store.memory.closingWindows.contains(windowId) else { return nil }
    return store
  }

  private func bind() {
    if let subscription { store?.unsubscribe(subscription) }
    store = WorkspaceWrites.store
    let windowId = windowId
    subscription = store?.subscribe { [weak self] commit in
      let changes = commit.changes
      guard ThemeScopeProjection.mayChange(changes) || changes.windows.upserted.contains(windowId)
        || changes.windows.removed.contains(windowId) else { return }
      DispatchQueue.main.async {
        guard let self else { return }
        FrameUpdates.schedule(self) { [weak self] in self?.refresh() }
      }
    }
    refresh()
  }

  private func refresh() {
    guard let store, WorkspaceWrites.store === store else { view.update(nil); return }
    let state = store.state
    guard let window = state.windows[windowId], var chrome = NativeLayoutAppearance.chrome(state: state, windowId: windowId,
      addressBar: false, dropOver: false, windowFullscreen: false) else { view.update(nil); return }
    let profile = state.profiles[window.profileId]
    let theme = ThemeScopeProjection.project(state, windowId: windowId)
    let tint = theme.custom.map { ThemeMath.accent(ThemeMath.resolve($0, dark: theme.dark)) }
      ?? ((profile?.color ?? "plum") == "plum" ? "#DD899B" : NativeLayoutAppearance.profileSwatch(profile))
    let ink = ThemeMath.hexColor(tint)
    let fraction = theme.dark ? 0.6 : 0.4
    let toward = theme.dark ? 1.0 : 0
    chrome.controls.nameColor = window.incognito ? "#FFFFFF" : ThemeMath.colorHex(.init(r: ink.r + (toward - ink.r) * fraction,
      g: ink.g + (toward - ink.g) * fraction, b: ink.b + (toward - ink.b) * fraction))
    chrome.theme["panelBorder"] = theme.dark ? "#FFFFFF1A" : "#0000001A"
    view.update(chrome)
  }

  private func end() {
    if let subscription { store?.unsubscribe(subscription) }
    if let lifecycle { NativeStoreHandle.unsubscribeLifecycle(lifecycle) }
    store = nil
  }

  #if DEBUG
  static func describe(windowId: String) -> [[String: Any]] {
    guard SolaraCoreTestHooksAllowed(), let root = WindowHost.contentView(windowId) else { return [] }
    func controls(_ view: NSView) -> [[String: Any]] {
      if let chrome = view as? CompatibilityProfileChromeView { return chrome.describe() }
      return view.subviews.flatMap(controls)
    }
    return controls(root)
  }
  #endif
}
