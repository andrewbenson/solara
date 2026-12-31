import AppKit
import SolaraModel
import SolaraStore
import Testing

@testable import SolaraUI

private func pagedState() throws -> BrowserState {
  let text = #"""
    {"profileOrder": ["p", "q", "r"],
     "windows": {"w1": {"id": "w1", "profileId": "p", "tabIds": ["a", "b", "c"], "activeTabIds": {"p": "a", "q": "b", "r": "c"}}},
     "windowOrder": ["w1"],
     "tabs": {"a": {"id": "a", "windowId": "w1", "profileId": "p", "url": "https://a.example/"},
              "b": {"id": "b", "windowId": "w1", "profileId": "q", "url": "https://b.example/"},
              "c": {"id": "c", "windowId": "w1", "profileId": "r", "url": "https://c.example/"}}}
    """#
  return try BrowserState(stateJSON: try JSONValue.parse(text).object ?? [:])
}

private func host(_ profileId: String) -> SidebarHostState {
  var out = SidebarHostState(profileId: profileId)
  out.pages = ["p", "q", "r"].map {
    SidebarPageLook(profileId: $0, dark: true, theme: [:], border: [], glow: out.glow, tidy: false, incognito: false)
  }
  return out
}

@MainActor
private func shown(_ pager: SidebarPagerView) -> [String] {
  pager.describePages().compactMap { page in
    guard let id = page["id"] as? String, page["hidden"] as? Bool == false, let x = page["x"] as? CGFloat else { return nil }
    return "\(id)@\(Int(x))"
  }
}

@MainActor
@Suite struct ProfileSwipeReviewTests {
  private func deliver(_ position: Double, tracking: Bool = false, path: [Double] = [],
    sidebar: SidebarPagerView? = nil, strip: TopStripView? = nil, chrome: SidebarChromeView? = nil) throws {
    #if PROFILE_SWIPE_BASELINE
    let sample = path.first ?? position
    sidebar?.setPagerPosition(sample)
    strip?.setPagerPosition(sample)
    chrome?.setPagerPosition(sample)
    #else
    let info: [String: Any] = ["key": "w1", "position": position, "tracking": tracking,
      "path": path, "start": CACurrentMediaTime(), "duration": 10.0]
    let note = Notification(name: Notification.Name("SolaraPagerPosition"), userInfo: info)
    let motion = try #require(ProfileMotion(note, windowId: "w1"))
    sidebar?.move(motion)
    strip?.move(motion)
    chrome?.move(motion)
    #endif
  }

  private func stripHost(_ id: String) -> StripHostState {
    var look = StripHostState(profileId: id)
    look.pages = host(id).pages
    return look
  }

  @Test(arguments: [true, false]) func hitsFollowTheVisibleHalfOfEachPage(tracking: Bool) throws {
    let root = FlippedContainerView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
    let sidebar = SidebarPagerView(windowId: "w1", virtualizesRows: true)
    let strip = TopStripView(windowId: "w1")
    defer { sidebar.stop(); strip.stop() }
    sidebar.frame = root.bounds
    strip.frame = CGRect(x: 0, y: 0, width: 400, height: 42)
    root.addSubview(sidebar)
    root.addSubview(strip)
    let state = try pagedState()
    sidebar.update(state: state, host: host("p"))
    strip.update(state: state, host: stripHost("p"))
    try deliver(tracking ? 0.5 : 1, tracking: tracking, path: tracking ? [] : [0.5, 0.5, 1], sidebar: sidebar, strip: strip)
    for pager in [sidebar as NSView, strip] {
      let pages = pager.subviews.filter { !$0.isHidden && ($0 is SidebarView || $0 is StripPageView) }
      try #require(pages.count == 2)
      let left = NSView(frame: pages[0].bounds)
      let right = NSView(frame: pages[1].bounds)
      pages[0].addSubview(left)
      pages[1].addSubview(right)
      #expect(pager.hitTest(CGPoint(x: 80, y: 20)) === left)
      #expect(pager.hitTest(CGPoint(x: 320, y: 20)) === right)
      #expect(left.convert(CGPoint(x: 80, y: 20), from: pager).x == 280)
      #expect(right.convert(CGPoint(x: 320, y: 20), from: pager).x == 120)
    }
  }

  @Test func singleProfileStretchesAndReturnsOnBothSurfaces() throws {
    let sidebar = SidebarPagerView(windowId: "w1")
    let strip = TopStripView(windowId: "w1")
    defer { sidebar.stop(); strip.stop() }
    sidebar.frame = CGRect(x: 0, y: 0, width: 240, height: 400)
    strip.frame = CGRect(x: 0, y: 0, width: 720, height: 42)
    var state = try pagedState()
    state.profileOrder = ["p"]
    sidebar.update(state: state, host: host("p"))
    strip.update(state: state, host: stripHost("p"))
    try deliver(0.1, tracking: true, sidebar: sidebar, strip: strip)
    let shift = try #require(sidebar.current?.layer?.affineTransform().tx)
    #expect(abs(Double(shift) + 24 * ProfileMotion.axis) < 0.001)
    #expect((strip.current?.layer?.affineTransform().tx ?? 0) * ProfileMotion.axis < 0)
    try deliver(0, sidebar: sidebar, strip: strip)
    #expect(sidebar.current?.layer?.affineTransform().tx == 0)
    #expect(strip.current?.layer?.affineTransform().tx == 0)
  }

  @Test func aCollapsedPagerStillReceivesTheEndOfTracking() throws {
    let sidebar = SidebarPagerView(windowId: "w1")
    let strip = TopStripView(windowId: "w1")
    defer { sidebar.stop(); strip.stop() }
    sidebar.frame = CGRect(x: 0, y: 0, width: 240, height: 400)
    strip.frame = CGRect(x: 0, y: 0, width: 720, height: 42)
    var state = try pagedState()
    sidebar.update(state: state, host: host("p"))
    strip.update(state: state, host: stripHost("p"))
    try deliver(0.3, tracking: true, sidebar: sidebar, strip: strip)
    sidebar.frame.size.width = 0
    strip.frame.size.width = 0
    state.windows["w1"]?.profileId = "q"
    sidebar.update(state: state, host: host("q"))
    strip.update(state: state, host: stripHost("q"))
    try deliver(1, sidebar: sidebar, strip: strip)
    sidebar.frame.size.width = 240
    strip.frame.size.width = 720
    sidebar.layoutSubtreeIfNeeded()
    #expect(shown(sidebar) == ["q@0"])
    #expect(strip.subviews.compactMap { $0 as? StripPageView }.filter { !$0.isHidden }.map(\.profileId) == ["q"])
    #expect(strip.current?.frame.minX == 0)
    #expect(strip.current?.layer?.affineTransform().tx == 0)
  }

  @Test func onlyTheSelectedPageCanSendWindowCommands() throws {
    let sidebar = SidebarPagerView(windowId: "w1")
    let strip = TopStripView(windowId: "w1")
    defer { sidebar.stop(); strip.stop() }
    sidebar.frame = CGRect(x: 0, y: 0, width: 240, height: 400)
    strip.frame = CGRect(x: 0, y: 0, width: 720, height: 42)
    var state = try pagedState()
    sidebar.update(state: state, host: host("p"))
    strip.update(state: state, host: stripHost("p"))
    let oldList = try #require(sidebar.current)
    let oldStrip = try #require(strip.current)
    try deliver(1, path: [0.3, 0.5, 1], sidebar: sidebar, strip: strip)
    state.windows["w1"]?.profileId = "q"
    sidebar.update(state: state, host: host("q"))
    strip.update(state: state, host: stripHost("q"))
    var commands = [String]()
    sidebar.onAction = { action in
      if case .newTab = action { commands.append("sidebar") }
      if case .clear = action { commands.append("clear") }
    }
    strip.onAction = { if case .newTab = $0 { commands.append("strip") } }
    oldList.onAction(.newTab(split: false))
    oldList.onAction(.clear)
    oldStrip.onAction(.newTab(split: false))
    #expect(commands.isEmpty)
    sidebar.current?.onAction(.newTab(split: false))
    sidebar.current?.onAction(.clear)
    strip.current?.onAction(.newTab(split: false))
    #expect(commands == ["sidebar", "clear", "strip"])
  }

  @Test func aCachedNeighbourRefreshesBeforeRevealAndLeavesWhenTheWindowIsPrivate() throws {
    let sidebar = SidebarPagerView(windowId: "w1", virtualizesRows: true)
    let strip = TopStripView(windowId: "w1")
    defer { sidebar.stop(); strip.stop() }
    sidebar.frame = CGRect(x: 0, y: 0, width: 240, height: 400)
    strip.frame = CGRect(x: 0, y: 0, width: 720, height: 42)
    var state = try pagedState()
    var look = host("p")
    sidebar.update(state: state, host: look)
    strip.update(state: state, host: stripHost("p"))
    try deliver(0.5, tracking: true, sidebar: sidebar, strip: strip)
    let list = try #require(sidebar.subviews.compactMap { $0 as? SidebarView }.first { $0 !== sidebar.current })
    let tabs = try #require(strip.subviews.compactMap { $0 as? StripPageView }.first { $0.profileId == "q" })
    try deliver(0, sidebar: sidebar, strip: strip)
    try #require(list.isHidden && tabs.isHidden)
    state.tabs["b"]?.title = "Changed while hidden"
    look.pages?[1].dark = false
    var top = stripHost("p")
    top.pages = look.pages
    sidebar.update(state: state, host: look)
    strip.update(state: state, host: top)
    try deliver(0.5, tracking: true, sidebar: sidebar, strip: strip)
    #expect(!list.isHidden && !tabs.isHidden)
    #expect(list.context?.host.dark == false)
    #expect(list.context?.state.tabs["b"]?.title == "Changed while hidden")
    #expect(tabs.dragState?.tabs["b"]?.title == "Changed while hidden")
    state.windows["w1"]?.incognito = true
    sidebar.update(state: state, host: look)
    strip.update(state: state, host: top)
    try deliver(0.6, tracking: true, sidebar: sidebar, strip: strip)
    #expect(list.superview == nil && tabs.superview == nil)
    #expect(shown(sidebar) == ["p@0"])
    #expect(strip.current?.frame.minX == 0)
  }

  @Test func cachedRowsCannotAnswerOldAccessibilityRequests() throws {
    let sidebar = SidebarPagerView(windowId: "w1", virtualizesRows: true)
    let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 240, height: 400),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.contentView = sidebar
    defer { sidebar.stop(); panel.contentView = nil; panel.close() }
    sidebar.update(state: try pagedState(), host: host("p"))
    let home = try #require(sidebar.current)
    let frame = home.logicalAccessibilityFrame("t:a")
    try #require(!frame.isEmpty)
    try deliver(0.5, tracking: true, sidebar: sidebar)
    #expect(home.logicalAccessibilityFrame("t:a").minX == frame.minX - 120)
    let next = try #require(sidebar.subviews.compactMap { $0 as? SidebarView }.first { $0 !== home })
    #expect(next.performLogicalAction("t:b", action: "reveal"))
    try deliver(0, sidebar: sidebar)
    #expect(next.isHidden)
    #expect(next.logicalAccessibilityFrame("t:b").isEmpty)
    #expect(!next.performLogicalAction("t:b", action: "press"))
  }

  @Test func returningToTheFirstPageFinishesEditingTheWarmNeighbourOnce() throws {
    let sidebar = SidebarPagerView(windowId: "w1", virtualizesRows: true)
    let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 240, height: 400),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.contentView = sidebar
    defer { sidebar.stop(); panel.contentView = nil; panel.close() }
    var state = try pagedState()
    state.windows["w1"]?.profileId = "q"
    var look = host("q")
    look.renaming = "tab:b"
    var names = [String]()
    sidebar.onAction = { if case .renamed(_, "b", let text) = $0, let text { names.append(text) } }
    sidebar.update(state: state, host: look)
    sidebar.layoutSubtreeIfNeeded()
    let row = try #require(sidebar.current?.views["t:b"] as? SidebarRowView)
    let field = try #require(row.body.subviews.compactMap { $0 as? SidebarRenameField }.first)
    field.stringValue = "Draft"
    try deliver(0.5, tracking: true, sidebar: sidebar)
    state.windows["w1"]?.profileId = "p"
    look.profileId = "p"
    sidebar.update(state: state, host: look)
    try deliver(0, sidebar: sidebar)
    #expect(field.superview == nil)
    field.finish("late")
    #expect(names == ["Draft"])
  }

  @Test func trackingUpdatesTheSelectedDotAndItsOpacity() throws {
    let chrome = SidebarChromeView(frame: CGRect(x: 0, y: 0, width: 240, height: 400))
    chrome.update(SidebarChromeTests().restoredState("p0"))
    try deliver(0.75, tracking: true, chrome: chrome)
    let dots = try #require(chrome.describe()["dots"] as? [[String: Any]])
    #expect(dots.compactMap { $0["selected"] as? Bool } == [false, true, false, false])
    #expect(dots[1]["opacity"] as? Double == 0.9125)
  }

  @Test func hidingAPageStopsAndShowingItRestartsTheLiveSpinner() throws {
    let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 240, height: 400),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    defer { panel.contentView = nil; panel.close() }
    let page = NSView(frame: panel.frame)
    panel.contentView = page
    let spinner = LiveSpinGlyph(frame: CGRect(x: 0, y: 0, width: 14, height: 14))
    page.addSubview(spinner)
    spinner.spinning = true
    let glyph = try #require(spinner.layer?.sublayers?.first { $0.animation(forKey: "spin") != nil })
    page.isHidden = true
    #expect(glyph.animation(forKey: "spin") == nil)
    page.isHidden = false
    #expect(glyph.animation(forKey: "spin") != nil)
  }
}

@MainActor
@Suite struct SidebarPagerTests {
  private func pager() throws -> SidebarPagerView {
    let pager = SidebarPagerView(windowId: "w1")
    pager.frame = NSRect(x: 0, y: 0, width: 200, height: 400)
    pager.update(state: try pagedState(), host: host("p"))
    return pager
  }

  private func stacks(_ view: NSView) -> [SidebarPlayerStack] {
    view.subviews.flatMap { ($0 as? SidebarPlayerStack).map { [$0] } ?? stacks($0) }
  }

  private func playerFrame(_ pager: SidebarPagerView) -> [CGFloat] {
    ["x", "y", "width", "height"].compactMap { pager.playerDescription[$0] as? CGFloat }
  }

  @Test func footerProfilesFollowWorkspaceOrderAndHideInPrivateWindows() throws {
    var state = try pagedState()
    #expect(SidebarPagerView.profileIDs(state: state, windowId: "w1") == ["p", "q", "r"])
    state.windows["w1"]?.incognito = true
    #expect(SidebarPagerView.profileIDs(state: state, windowId: "w1").isEmpty)
  }

  @Test func selectionAndWarmNeighboursFollowEachWindow() throws {
    var state = try pagedState()
    state.windows["w2"] = try BrowserWindow(json: ["id": "w2", "profileId": "q", "incognito": true])
    let normal = try #require(ProfilePagerSelection(state: state, windowId: "w1"))
    let privateWindow = try #require(ProfilePagerSelection(state: state, windowId: "w2"))
    #expect(normal.index == 0)
    #expect(normal.neighbours == [state.engineProfile("q")])
    #expect(privateWindow.profileId == "q")
    #expect(privateWindow.index == nil)
    #expect(privateWindow.order.isEmpty)
    #expect(privateWindow.neighbours.isEmpty)
  }

  @Test func theMiniPlayerStaysPutWhileProfilePagesSlide() throws {
    let pager = SidebarPagerView(windowId: "w1")
    pager.frame = NSRect(x: 0, y: 0, width: 200, height: 400)
    var home = host("p")
    home.player = SidebarPlayerCoverageTests.playerState()
    pager.update(state: try pagedState(), host: home)
    let resting = playerFrame(pager)
    #expect(resting.count == 4)
    #expect((resting.first ?? -1) >= 0 && (resting.first ?? 0) + resting[2] <= 200)
    for position in [0.5, 0.9, 0.3, 0.0] {
      pager.setPagerPosition(position)
      #expect(playerFrame(pager) == resting)
      #expect(pager.playerDescription["driver"] as? String == "p")
      #expect(stacks(pager).count == 1)
    }
    var next = host("q")
    next.player = SidebarPlayerCoverageTests.playerState()
    pager.setPagerPosition(0.7)
    pager.update(state: try pagedState(), host: next)
    #expect(playerFrame(pager) == resting)
    #expect(pager.playerDescription["driver"] as? String == "q")
    pager.setPagerPosition(1)
    #expect(playerFrame(pager) == resting)
    #expect(pager.playerDescription["hidden"] as? Bool == false)
    #expect(stacks(pager).count == 1)
    #expect(pager.subviews.last is SidebarPlayerStack)
    pager.frame = NSRect(x: 0, y: 0, width: 260, height: 480)
    pager.layoutSubtreeIfNeeded()
    let wider = playerFrame(pager)
    #expect(wider.count == 4 && wider != resting)
    #expect(wider.count == 4 && wider[0] + wider[2] <= 260 && wider[2] > resting[2])
    #expect(wider.count == 4 && wider[1] + wider[3] > resting[1] + resting[3])
  }

  @Test(arguments: [42.0, 240.0]) func profileDragKeepsTheGhostAndCancelsBothLists(width: Double) throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 600), styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    let pager = SidebarPagerView(windowId: "w1")
    window.contentView = pager
    defer { pager.stop(); window.contentView = nil; window.close() }
    var state = try pagedState()
    state.tabs["c"]?.profileId = "q"
    state.windows["w1"]?.activeTabIds.removeValue(forKey: "r")
    pager.update(state: state, host: host("p"))
    pager.layoutSubtreeIfNeeded()
    let source = SidebarDragController.of(try #require(pager.current))
    source.collect()
    let row = try #require(source.items["t:a"]?.frame)
    source.begin("t:a", CGPoint(x: row.midX, y: row.midY))
    source.prepareForProfileSwitch()
    state.windows["w1"]?.profileId = "q"
    pager.update(state: state, host: host("q"))
    pager.layoutSubtreeIfNeeded()
    let receiver = SidebarDragController.of(try #require(pager.current))
    receiver.collect()
    let target = try #require(receiver.items["t:c"]?.frame)
    receiver.beginExternal(count: 1, at: CGPoint(x: target.midX, y: target.minY + 2), profileDrag: true)
    #expect(source.active)
    #expect(receiver.gapKey == "t:c")
    #expect(pager.subviews.contains { $0 is SidebarDragGhostView })
    #expect(receiver.finishProfileDrop(commit: false) == nil)
    source.cancelForModeChange()
    #expect(!receiver.active && !source.active)
    #expect(receiver.gapKey == nil)
    #expect(!pager.subviews.contains { $0 is SidebarDragGhostView })
  }

  @Test func atRestOnlyTheCurrentProfileShows() throws {
    let pager = try pager()
    #expect(shown(pager) == ["p@0"])
  }

  @Test func reorderingProfilesKeepsTheSelectedProfileAtRest() throws {
    let pager = try pager()
    pager.setPagerPosition(0)
    var state = try pagedState()
    state.profileOrder = ["q", "p", "r"]
    pager.update(state: state, host: host("p"))
    #expect(shown(pager) == ["p@0"])
  }

  @Test func neighbouringPagesSlideWithThePager() throws {
    let pager = try pager()
    pager.setPagerPosition(0.5)
    #expect(shown(pager) == ["p@-100", "q@100"])
    pager.setPagerPosition(1.75)
    #expect(shown(pager) == ["q@-150", "r@50"])
  }

  @Test func theEdgesRubberBandPastTheFirstAndLastProfile() throws {
    let pager = try pager()
    pager.setPagerPosition(-0.2)
    #expect(shown(pager) == ["p@40"])
  }

  @Test func aCommitMidSpringKeepsThePagerPosition() throws {
    let pager = try pager()
    pager.setPagerPosition(0.6)
    pager.update(state: try pagedState(), host: host("q"))
    #expect(shown(pager) == ["p@-120", "q@80"])
    pager.setPagerPosition(1)
    #expect(shown(pager) == ["q@0"])
  }

  @Test func aSwitchThatBypassesThePagerShowsTheNewProfile() throws {
    let pager = try pager()
    pager.setPagerPosition(0)
    pager.update(state: try pagedState(), host: host("r"))
    #expect(shown(pager) == ["r@0"])
  }

  @Test func withoutPagesOnlyTheCurrentProfileIsLaidOut() throws {
    let pager = SidebarPagerView(windowId: "w1")
    pager.frame = NSRect(x: 0, y: 0, width: 200, height: 400)
    pager.update(state: try pagedState(), host: SidebarHostState(profileId: "q"))
    pager.setPagerPosition(0.5)
    #expect(shown(pager) == ["q@0"])
  }
}

extension SidebarPagerTests {
  private func move(_ pager: SidebarPagerView, to position: Double, path: [Double] = []) throws {
    let info: [String: Any] = ["key": "w1", "position": position, "tracking": path.isEmpty,
      "path": path, "start": CACurrentMediaTime(), "duration": 0.35]
    let note = Notification(name: Notification.Name("SolaraPagerPosition"), userInfo: info)
    pager.move(try #require(ProfileMotion(note, windowId: "w1")))
  }

  @Test func trackingReusesRowsAndInterruptionRetiresTheOldAnimation() throws {
    let pager = SidebarPagerView(windowId: "w1", virtualizesRows: true)
    defer { pager.stop() }
    pager.frame = CGRect(x: 0, y: 0, width: 200, height: 450)
    var state = try pagedState()
    pager.update(state: state, host: host("p"))
    try move(pager, to: 0.2)
    let pages = pager.subviews.compactMap { $0 as? SidebarView }
    #expect(pages.count == 2)
    let rows = pages.map { $0.views.mapValues(ObjectIdentifier.init) }
    #expect(rows.allSatisfy { !$0.isEmpty })
    let initial = pages.map(\.frame)
    for x in [0.3, 0.5, 0.98, 0.4] {
      try move(pager, to: x)
      #expect(pages.map(\.frame) == initial)
      #expect(pages.map { $0.views.mapValues(ObjectIdentifier.init) } == rows)
    }
    #expect(shown(pager) == ["p@-80", "q@120"])
    try move(pager, to: 1, path: [0.4, 0.8, 1])
    state.windows["w1"]?.profileId = "q"
    pager.update(state: state, host: host("q"))
    let outgoing = try #require(pages.first { $0.context?.host.profileId == "p" })
    #expect(!outgoing.views.isEmpty)
    try move(pager, to: 0.68)
    #expect(shown(pager) == ["p@-136", "q@64"])
    #expect(pages.allSatisfy { $0.layer?.animation(forKey: "profile.transform.translation.x") == nil })
    let before = outgoing.views.mapValues(ObjectIdentifier.init)
    try move(pager, to: 1.1)
    #expect(outgoing.isHidden)
    #expect(outgoing.views.mapValues(ObjectIdentifier.init) == before)
    try move(pager, to: 0.68)
    #expect(shown(pager) == ["p@-136", "q@64"])
    #expect(outgoing.views.mapValues(ObjectIdentifier.init) == before)
    state.profileOrder = ["r", "q"]
    pager.update(state: state, host: host("q"))
    #expect(shown(pager) == ["q@0"])
    #expect(outgoing.superview == nil)
  }

  @Test func aResizeAndALateUpdateKeepTheDestinationCurrent() throws {
    let pager = try pager()
    defer { pager.stop() }
    try move(pager, to: 1, path: [0.2, 0.7, 1])
    pager.frame.size.width = 320
    pager.layoutSubtreeIfNeeded()
    var state = try pagedState()
    state.windows["w1"]?.profileId = "q"
    state.tabs["b"]?.title = "Loaded"
    pager.update(state: state, host: host("q"))
    pager.setPagerPosition(1)
    #expect(shown(pager) == ["q@0"])
    #expect(pager.current?.frame.width == 320)
    #expect(pager.current?.context?.state.tabs["b"]?.title == "Loaded")
  }

  @Test func warmingTheNextStripKeepsVisitedPages() async throws {
    let strip = TopStripView(windowId: "w1")
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 750, height: 42), styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = strip
    defer { strip.stop(); window.contentView = nil; window.close() }
    var state = try pagedState()
    func select(_ id: String) {
      state.windows["w1"]?.profileId = id
      var look = StripHostState(profileId: id)
      look.pages = host(id).pages
      strip.update(state: state, host: look)
    }
    select("p")
    let first = try #require(strip.current)
    try await Task.sleep(for: .milliseconds(420))
    let second = try #require(strip.subviews.compactMap { $0 as? StripPageView }.first { $0.profileId == "q" })
    #expect(second.isHidden)
    select("q")
    #expect(strip.current === second)
    try await Task.sleep(for: .milliseconds(420))
    #expect(first.superview === strip)
    #expect(strip.subviews.compactMap { $0 as? StripPageView }.contains { $0.profileId == "r" && $0.isHidden })
    select("p")
    #expect(strip.current === first)
  }
}
