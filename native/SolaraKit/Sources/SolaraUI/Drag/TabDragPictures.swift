import AppKit
import SolaraModel
import SolaraStore

public enum TabDragPageFallback: Equatable, Sendable {
  case none
  case picture(tabId: String)
  case placeholder(title: String, favicon: String?)
}

public struct TabDragPagePlan: Equatable, Sendable {
  public let liveTabId: String?
  public let fallback: TabDragPageFallback

  public static func make(_ state: BrowserState, windowId: String, draggedTabId: String?, hasPicture: (String) -> Bool) -> Self {
    guard let window = state.windows[windowId] else { return Self(liveTabId: nil, fallback: .none) }
    let active = window.activeTabIds[window.profileId]
    guard let shown = draggedTabId ?? active, let tab = state.tabs[shown],
      tab.windowId == windowId, tab.profileId == window.profileId else { return Self(liveTabId: nil, fallback: .none) }
    let onScreen = shown == active || (active.flatMap { Splits.splitOf(state, $0) }?.tabIds.contains(shown) ?? false)
    let fallback: TabDragPageFallback
    if onScreen && tab.url.isEmpty {
      fallback = .none
    } else if hasPicture(shown) {
      fallback = .picture(tabId: shown)
    } else {
      let title = [tab.customTitle ?? "", tab.title, tab.url].first { !$0.isEmpty } ?? "New Tab"
      fallback = .placeholder(title: title, favicon: tab.favicon)
    }
    return Self(liveTabId: onScreen ? shown : nil, fallback: fallback)
  }
}

public struct TabDragPictureIdentity: Equatable, Sendable {
  let windowId: String
  let profileId: String
  let createdAt: Double
  let url: String
  let navigation: Navigation?

  public init(_ tab: Tab) {
    windowId = tab.windowId
    profileId = tab.profileId
    createdAt = tab.createdAt
    url = tab.url
    navigation = tab.navigation
  }
}

@MainActor
public final class TabDragPictures {
  public static let settle: TimeInterval = 1.5
  public static let keep = 40

  public var capture: (_ tabId: String, _ done: @escaping @MainActor (PagePicture?) -> Void) -> Void = { _, done in done(nil) }
  public var after: (_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> Void = { delay, work in
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
  }
  public var current: () -> BrowserState? = { nil }

  private var pictures: [String: (identity: TabDragPictureIdentity, picture: PagePicture)] = [:]
  private var order: [String] = []
  private var pending: [String: Int] = [:]
  private var generation = 0

  public init() {}

  public func picture(_ tabId: String) -> PagePicture? {
    guard let entry = pictures[tabId], let state = current(), let tab = state.tabs[tabId],
      state.windows[tab.windowId]?.incognito == false, entry.identity == TabDragPictureIdentity(tab) else { return nil }
    return entry.picture
  }

  public func reset() {
    pictures = [:]
    order = []
    pending = [:]
    generation += 1
  }

  #if DEBUG
  public var remembered: [String] { order }
  #endif

  public func changed(from previous: BrowserState, to state: BrowserState, windows windowsChanged: Bool, tabs tabsChanged: Bool) {
    guard windowsChanged || tabsChanged else { return }
    for id in pending.keys where state.windows[id] == nil { pending[id] = nil }
    if tabsChanged {
      for id in order where state.tabs[id].map(TabDragPictureIdentity.init) != pictures[id]?.identity { forget(id) }
    }
    for window in state.windows.values {
      guard let id = window.activeTabIds[window.profileId], !window.incognito else { continue }
      guard let tab = state.tabs[id], !Ids.isIncognitoProfile(tab.profileId) else { continue }
      let identity = TabDragPictureIdentity(tab)
      if let was = previous.windows[window.id], was.activeTabIds[was.profileId] == id,
        previous.tabs[id].map(TabDragPictureIdentity.init) == identity { continue }
      schedule(windowId: window.id, tabId: id, identity: identity)
    }
  }

  private func schedule(windowId: String, tabId: String, identity: TabDragPictureIdentity) {
    generation += 1
    let mine = generation
    pending[windowId] = mine
    let isCurrent: @MainActor (TabDragPictures) -> Bool = { cache in
      guard cache.pending[windowId] == mine, let state = cache.current(),
        let window = state.windows[windowId], !window.incognito,
        window.activeTabIds[window.profileId] == tabId else { return false }
      return state.tabs[tabId].map(TabDragPictureIdentity.init) == identity
    }
    after(Self.settle) { [weak self] in
      guard let self, isCurrent(self) else { return }
      self.capture(tabId) { [weak self] picture in
        guard let self, isCurrent(self) else { return }
        self.pending[windowId] = nil
        guard let picture else { return }
        self.forget(tabId)
        self.pictures[tabId] = (identity, picture)
        self.order.append(tabId)
        while self.order.count > Self.keep { self.forget(self.order[0]) }
      }
    }
  }

  private func forget(_ tabId: String) {
    pictures[tabId] = nil
    order.removeAll { $0 == tabId }
  }
}
