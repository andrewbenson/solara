import AppKit
import SolaraModel
import SolaraStore

public struct WindowLayoutPageFacts: Equatable, Sendable {
  public let registration: String
  public let fullscreen: Bool
  public let top: CGFloat?
  public let band: CGFloat
  public let scrolledDown: Bool
  public let peek: Bool

  public init(registration: String = "", fullscreen: Bool = false, top: CGFloat? = nil, band: CGFloat = 0, scrolledDown: Bool = false, peek: Bool = false) {
    self.registration = registration
    self.fullscreen = fullscreen
    self.top = top
    self.band = band
    self.scrolledDown = scrolledDown
    self.peek = peek
  }
}

public struct WindowLayoutPreferences: Equatable, Sendable {
  public let topTabs: Bool
  public let sidebarOpen: Bool
  public let sidebarWidth: Double
  public let savedSidebarWidth: Double
  public let sidebarRail: Bool
  public let sidebarPosition: String
  public let addressBarInSidebar: Bool
  public let newTabOpensCommandBar: Bool

  public init(window: BrowserWindow, settings: Settings, nativeRail: Bool = true, legacyGuest: Bool = false) {
    newTabOpensCommandBar = settings.string("newTabOpens") == "commandBar"
    topTabs = (window.tabLayout ?? settings.string("tabLayout")) == "top"
    sidebarOpen = window.sidebarOpen
    sidebarPosition = window.effectiveSidebarPosition(settings)
    savedSidebarWidth = window.effectiveSidebarWidth(settings)
    let iconsOnly = nativeRail && window.effectiveSidebarIconsOnly(settings)
    sidebarRail = !topTabs && nativeRail && (iconsOnly || SidebarRail.contains(width: savedSidebarWidth))
    sidebarWidth = legacyGuest ? (iconsOnly ? 84 : savedSidebarWidth) : (sidebarRail ? SidebarRail.width : savedSidebarWidth)
    addressBarInSidebar = !topTabs && (!sidebarRail || !sidebarOpen) && settings.string("addressBar") == "sidebar"
  }
}

public struct PageMountProjection: Equatable, Sendable {
  public struct Entry: Equatable, Sendable {
    public let profileId: String
    public let pageColor: String
    public let blank: Bool
    public let retained: Bool
    public let neighbour: Bool

    public var json: JSONObject {
      ["profileId": .string(profileId), "pageColor": .string(pageColor), "blank": .bool(blank), "retained": .bool(retained), "neighbour": .bool(neighbour)]
    }
  }

  public let visibleTabIds: [String]
  public let orderedTabIds: [String]
  public let entries: [String: Entry]
  public let warmTabIds: [String]
  public let warmSplits: [SplitView]
  public let small: Bool
  public let showSidebarButton: Bool
  public let needsPreparation: Bool
  public let peekPageColor: String?

  public init?(state: BrowserState, windowId: String) {
    guard let window = state.windows[windowId] else { return nil }
    let tabs = window.tabIds.compactMap { state.tabs[$0] }.filter { $0.windowId == windowId }
    let visible = Splits.visiblePaneIds(state, windowId: windowId)
    visibleTabIds = visible
    orderedTabIds = tabs.sorted { $0.createdAt < $1.createdAt }.map(\.id)
    func pageColor(_ tab: Tab) -> String {
      Ids.isIncognitoProfile(tab.profileId) ? "incognito" : (state.profiles[tab.profileId]?.color ?? "plum")
    }
    entries = Dictionary(tabs.map { tab in
      (tab.id, Entry(profileId: tab.profileId, pageColor: pageColor(tab), blank: tab.url.isEmpty, retained: Self.retains(tab),
        neighbour: tab.profileId != window.profileId))
    }, uniquingKeysWith: { first, _ in first })
    let warm: [String]
    if !window.incognito, let index = state.profileOrder.firstIndex(of: window.profileId) {
      warm = [index - 1, index + 1].compactMap { offset in
        guard state.profileOrder.indices.contains(offset), let id = window.activeTabIds[state.profileOrder[offset]],
          state.tabs[id]?.windowId == windowId else { return nil }
        return id
      }
    } else {
      warm = []
    }
    peekPageColor = state.peeks[windowId].flatMap { state.tabs[$0.tabId] }
      .flatMap { $0.windowId == windowId ? pageColor($0) : nil }
    warmTabIds = warm
    warmSplits = warm.compactMap { Splits.splitOf(state, $0) }.filter { $0.windowId == windowId }
    small = window.isSmall
    showSidebarButton = state.settings["showSidebarButton"]?.bool ?? true
    needsPreparation = visible.contains { state.tabs[$0].map(needsPage) == true }
  }

  public static func openFind(_ state: BrowserState, windowId: String, tabId: String, paneTabIds: [String]) -> FindState? {
    guard let tab = state.tabs[tabId], tab.windowId == windowId,
      state.peeks[windowId]?.tabId == tabId || (!tab.url.isEmpty && paneTabIds.contains(tabId)),
      let find = state.find[tabId], find.json["open"]?.bool == true else { return nil }
    return find
  }

  public static func retains(_ tab: Tab) -> Bool {
    hasPage(tab) && InternalPageDestination(tab: tab) == nil
  }

  public var json: JSONObject {
    let entries = JSONObject(orderedTabIds.compactMap { id in self.entries[id].map { (id, .object($0.json)) } })
    return ["orderedTabIds": JSONValue(orderedTabIds), "entries": .object(entries),
      "warmTabIds": JSONValue(warmTabIds), "warmSplits": .array(warmSplits.map { .object($0.json) }),
      "small": .bool(small), "showSidebarButton": .bool(showSidebarButton), "peekPageColor": JSONValue(peekPageColor)]
  }
}

public struct CommandPanelProjection: Equatable, Sendable {
  public let url: String
  public let open: Bool
  public let initialText: String
  public let newTabKind: String?
  public let centred: Bool
  public let developer: Bool

  init(window: BrowserWindow, tab: Tab?, settings: Settings, ui: WindowUi?) {
    let panel = ui?.json["panel"]
    let target = panel?["newTab"]
    url = tab?.url ?? ""
    open = ui?.panelOpen == true
    initialText = panel?["initialText"]?.string ?? ""
    newTabKind = target?.object == nil ? nil : target?["kind"]?.string ?? ""
    centred = !window.isSmall && settings.string("commandBarPlacement") == "centred"
    developer = tab.map { OmniboxCommandSources.isDeveloperURL($0.url, settings: settings, profileId: $0.profileId) } ?? false
  }
}

public struct WindowProfileChrome: Equatable, Sendable {
  public struct Dot: Equatable, Sendable {
    public let id: String
    public let name: String
  }

  public let title: String
  public let privateWindow: Bool
  public let color: String
  public let theme: JSONValue?
  public let count: Int
  public let dots: [Dot]

  init(window: BrowserWindow, state: BrowserState) {
    let profile = state.profiles[window.profileId] ?? BrowserState.defaultProfile
    privateWindow = window.incognito
    title = privateWindow ? "Incognito" : profile.name
    color = privateWindow ? BrowserState.defaultProfile.color : profile.color
    theme = privateWindow ? nil : profile.theme
    count = state.profileOrder.count
    dots = privateWindow || count < 2 ? [] : state.profileOrder.compactMap { id in
      state.profiles[id].map { Dot(id: id, name: $0.name) }
    }
  }

  public var json: JSONObject {
    ["title": .string(title), "privateWindow": .bool(privateWindow), "color": .string(color),
      "theme": theme ?? .null, "count": .number(Double(count)),
      "dots": .array(dots.map { .object(["id": .string($0.id), "name": .string($0.name)]) })]
  }
}

public struct WindowGuestProjection: Equatable, Sendable {
  public let preferences: WindowLayoutPreferences
  public let commandPanel: CommandPanelProjection
  public let activeTabId: String?
  public let paneTabIds: [String]
  public let split: SplitView?
  public let peekTabId: String?
  public let pageMounts: PageMountProjection?
  public let profileId: String
  public let profileChrome: WindowProfileChrome
  public let engineProfile: String
  public let neighbouringEngineProfiles: [String]
  public let hasDownloads: Bool
  public let downloadsOpen: Bool
  public let findByTab: [String: FindState]

  public init?(state: BrowserState, windowId: String, nativeRail: Bool, legacyGuest: Bool, includePageMounts: Bool = false) {
    guard let window = state.windows[windowId] else { return nil }
    preferences = WindowLayoutPreferences(window: window, settings: state.settings, nativeRail: nativeRail, legacyGuest: legacyGuest)
    let selected = state.activeTabId(windowId)
    activeTabId = selected
    profileId = window.profileId
    profileChrome = WindowProfileChrome(window: window, state: state)
    engineProfile = state.engineProfile(window.profileId)
    if !window.incognito, let index = state.profileOrder.firstIndex(of: window.profileId) {
      neighbouringEngineProfiles = [index - 1, index + 1].compactMap { offset in
        guard state.profileOrder.indices.contains(offset) else { return nil }
        return state.engineProfile(state.profileOrder[offset])
      }
    } else {
      neighbouringEngineProfiles = []
    }
    hasDownloads = state.hasSidebarDownloads(windowId)
    downloadsOpen = state.windowUi[windowId]?.downloadsOpen == true
    commandPanel = CommandPanelProjection(window: window, tab: selected.flatMap { state.tabs[$0] },
      settings: state.settings, ui: state.windowUi[windowId])
    split = Splits.splitOf(state, selected).flatMap { $0.windowId == windowId ? $0 : nil }
    pageMounts = includePageMounts ? PageMountProjection(state: state, windowId: windowId) : nil
    let panes = pageMounts?.visibleTabIds ?? Splits.visiblePaneIds(state, windowId: windowId)
    let peek = state.peeks[windowId].flatMap { state.tabs[$0.tabId]?.windowId == windowId ? $0.tabId : nil }
    paneTabIds = panes
    peekTabId = peek
    var visibleFind: [String: FindState] = [:]
    if includePageMounts {
      for id in panes + (peek.map { [$0] } ?? []) {
        visibleFind[id] = PageMountProjection.openFind(state, windowId: windowId, tabId: id, paneTabIds: panes)
      }
    }
    findByTab = visibleFind
  }

  public func toolbarTabIds(windowToolbar: Bool) -> [String] {
    split != nil || windowToolbar ? paneTabIds : []
  }

  public static func needsFallbackPreferences(windowKind: String?, shellEnabled: Bool) -> Bool {
    windowKind == "small" || (windowKind == "browser" && !shellEnabled)
  }
}

public struct WindowLayoutInput: Equatable, Sendable {
  public let windowId: String
  public let windowGeneration: UInt64
  public let storeRevision: Int
  public let bounds: CGRect
  public let backingScale: CGFloat
  public let profileId: String
  public let profileTitle: String
  public let profileNameWidth: CGFloat
  public let profileCount: Int
  public let selectedTabId: String?
  public let split: SplitView?
  public let windowFullscreen: Bool
  public let windowFullscreenTransition: Bool
  public let peekTabId: String?
  public let fullscreenTabId: String?
  public let toolbarHolds: Set<String>
  public let toolbarModes: [String: ToolbarAutoHideMode]
  public let shownTops: [String: CGFloat]
  public let showSidebarButton: Bool
  public let hideToolbarWhileScrolling: Bool
  public let bookmarksBarHeights: [String: CGFloat]
  public let layout: DockedLayoutInput
  public let presentation: DockedLayoutInput
  public let pageFacts: [String: WindowLayoutPageFacts]
  public let sidebarHeaderHeight: CGFloat
  public let sidebarFooterHeight: CGFloat
  public let stripControlsWidth: CGFloat
  public let stripProfileSlotWidth: CGFloat

  @MainActor
  public init?(
    state: BrowserState, windowId: String, windowGeneration: UInt64 = 1, storeRevision: Int = 0,
    bounds: CGRect, backingScale: CGFloat = 1, presentation: DockedLayoutInput? = nil,
    sidebarUpdateHeight: CGFloat = 0, stripProfileWidth: CGFloat? = nil, sidebarPositionAllowed: Bool = true, addressBarInSidebar: Bool? = nil,
    pageFacts: [String: WindowLayoutPageFacts] = [:], windowFullscreen: Bool? = nil, windowTransitioning: Bool = false,
    toolbarHolds: Set<String> = []
  ) {
    guard let window = state.windows[windowId],
      let guest = WindowGuestProjection(state: state, windowId: windowId, nativeRail: true, legacyGuest: false) else { return nil }
    self.windowId = windowId
    self.windowGeneration = windowGeneration
    self.storeRevision = storeRevision
    self.bounds = CGRect(origin: .zero, size: CGSize(width: max(0, bounds.width), height: max(0, bounds.height)))
    self.backingScale = backingScale.isFinite && backingScale > 0 ? backingScale : 1
    profileId = window.profileId
    profileTitle = window.incognito ? "Incognito" : state.profiles[window.profileId]?.name ?? BrowserState.defaultProfile.name
    profileNameWidth = max(0, stripProfileWidth ?? StripControlsLayout.nameWidth(profileTitle))
    profileCount = state.profileOrder.count
    selectedTabId = guest.activeTabId
    split = guest.split
    peekTabId = guest.peekTabId
    let ordered = (peekTabId.map { [$0] } ?? []) + guest.paneTabIds
    let visible = Set(ordered.filter { state.tabs[$0]?.windowId == windowId })
    self.pageFacts = pageFacts.filter { visible.contains($0.key) }
    fullscreenTabId = ordered.first { visible.contains($0) && pageFacts[$0]?.fullscreen == true }
    self.windowFullscreen = windowFullscreen ?? window.fullScreen.map { $0 != 0 } ?? false
    windowFullscreenTransition = windowTransitioning
    self.toolbarHolds = toolbarHolds.intersection(visible)
    showSidebarButton = state.settings["showSidebarButton"]?.bool ?? true
    hideToolbarWhileScrolling = state.settings.bool("hideToolbarWhileScrolling")
    let bookmarksBar = state.settings.string("bookmarksBar") ?? "newTab"
    let preferences = guest.preferences
    let topTabs = preferences.topTabs
    let rail = preferences.sidebarRail
    let address = addressBarInSidebar ?? preferences.addressBarInSidebar
    let fullscreen = fullscreenTabId != nil
    var modes: [String: ToolbarAutoHideMode] = [:]
    var tops: [String: CGFloat] = [:]
    var bookmarkHeights: [String: CGFloat] = [:]
    for id in visible {
      let hidden = address || id == fullscreenTabId
      let hasPage = state.tabs[id]?.url.isEmpty == false
      let needsBar = state.windowUi[windowId]?.panelOpen == true || state.find[id]?.json["open"]?.truthy == true || self.toolbarHolds.contains(id)
      modes[id] = ToolbarAutoHideInput(enabled: hideToolbarWhileScrolling && !hidden, hasPage: hasPage,
        scrolledDown: self.pageFacts[id]?.scrolledDown == true, peek: self.pageFacts[id]?.peek == true, needsBar: needsBar).mode
      let bookmarks = id != fullscreenTabId && split == nil && !window.incognito && !window.isSmall
        && (bookmarksBar == "always" || bookmarksBar == "newTab" && !hasPage)
      let height: CGFloat = bookmarks ? 30 : 0
      bookmarkHeights[id] = height
      tops[id] = (hidden ? 0 : ShellMetrics.toolbarHeight) + height
    }
    toolbarModes = modes
    shownTops = tops
    bookmarksBarHeights = bookmarkHeights
    layout = DockedLayoutInput(
      size: self.bounds.size, dock: window.sidebarOpen ? 1 : 0,
      sidebarWidth: CGFloat(preferences.sidebarWidth),
      topTabs: topTabs, fullscreen: fullscreen, addressBarInSidebar: address,
      sidebarSide: !topTabs && sidebarPositionAllowed ? SidebarSide(position: preferences.sidebarPosition) : .left,
      windowFullscreen: self.windowFullscreen)
    var sample = presentation ?? layout
    sample.size = self.bounds.size
    sample.topTabs = topTabs
    if topTabs {
      sample.peeking = false
      sample.peekSlide = 0
      sample.railProgress = nil
    }
    sample.sidebarSide = layout.sidebarSide
    sample.addressBarInSidebar = address
    sample.fullscreen = fullscreen
    sample.windowFullscreen = self.windowFullscreen
    self.presentation = sample
    let dots = !window.incognito && profileCount > 0
    let downloads = state.downloads.contains { download in
      let session = download.offTheRecord ? download.profile ?? "" : download.profile.flatMap { Ids.isIncognitoProfile($0) ? state.privateSession($0) : nil }
      return window.incognito ? session != nil && session == state.privateSession(window.profileId) : session == nil && (download.profile ?? "") == state.engineProfile(window.profileId)
    }
    sidebarHeaderHeight = rail ? (window.incognito ? SidebarChromeMetrics.railHeader : 0) : SidebarChromeMetrics.headerHeight(addressBar: address)
    sidebarFooterHeight = (rail ? (dots ? SidebarChromeMetrics.footer : 0) + (downloads ? SidebarChromeMetrics.footer : 0) : (dots || (address && downloads) ? SidebarChromeMetrics.footer : 0)) + max(0, sidebarUpdateHeight)
    let leading = self.windowFullscreen ? 8 : ShellMetrics.topStripLeadingReservation
    let room = StripControlsLayout.profileRoom(width: self.bounds.width, leading: leading)
    let indicator = StripControlsLayout.indicator(textWidth: profileNameWidth, room: room, incognito: window.incognito, profiles: profileCount)
    stripControlsWidth = StripControlsLayout.downloadsBox
    stripProfileSlotWidth = StripControlsLayout.profileSlot(indicator: indicator.width, coveredByIsland: self.windowFullscreen)
  }

  public func hasSameLayout(as other: Self) -> Bool {
    windowId == other.windowId && bounds == other.bounds && backingScale == other.backingScale
      && profileId == other.profileId && profileTitle == other.profileTitle && profileNameWidth == other.profileNameWidth
      && profileCount == other.profileCount && selectedTabId == other.selectedTabId && split == other.split
      && windowFullscreen == other.windowFullscreen && windowFullscreenTransition == other.windowFullscreenTransition
      && peekTabId == other.peekTabId && fullscreenTabId == other.fullscreenTabId
      && toolbarHolds == other.toolbarHolds && toolbarModes == other.toolbarModes && shownTops == other.shownTops
      && showSidebarButton == other.showSidebarButton
      && hideToolbarWhileScrolling == other.hideToolbarWhileScrolling && bookmarksBarHeights == other.bookmarksBarHeights
      && layout == other.layout && presentation == other.presentation && pageFacts == other.pageFacts
      && sidebarHeaderHeight == other.sidebarHeaderHeight && sidebarFooterHeight == other.sidebarFooterHeight
      && stripControlsWidth == other.stripControlsWidth && stripProfileSlotWidth == other.stripProfileSlotWidth
  }
}
