import AppKit
import Testing
@testable import SolaraUI

@MainActor
struct ToolbarFrameTests {
  static func state(windowToolbar: Bool = false, bare: Bool = false, inSplit: Bool = false) -> ToolbarState {
    var state = ToolbarWebKitPillTests.state(extensions: "")
    state.windowToolbar = windowToolbar
    state.bare = bare
    state.inSplit = inSplit
    state.palette.background = "#202030"
    state.hairline = true
    state.url?.pinned = true
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    state.stripes = root.appendingPathComponent("apps/browser/assets/developer-stripes-light.png").path
    return state
  }

  static func surfaceLayers(_ toolbar: ToolbarView) -> [CALayer] {
    let surface = toolbar.layer!.sublayers!.first!
    return [toolbar.layer!, surface] + (surface.sublayers ?? [])
  }

  static func effectViews(_ view: NSView) -> [NSVisualEffectView] {
    view.subviews.flatMap { ($0 as? NSVisualEffectView).map { [$0] } ?? effectViews($0) }
  }

  static func expectFrameIsClear(_ toolbar: ToolbarView) throws {
    for layer in surfaceLayers(toolbar) {
      #expect(layer.backgroundColor == nil || layer.backgroundColor!.alpha == 0)
      #expect(layer.contents == nil)
      #expect(layer.animationKeys()?.isEmpty != false)
    }
    #expect(effectViews(toolbar).isEmpty)
    let hairline = try #require(toolbar.layer?.sublayers?[1])
    #expect(hairline.isHidden)
    let field = try #require(ToolbarWebKitPillTests.fieldIn(toolbar))
    #expect(field.layer?.sublayers?.first?.backgroundColor?.alpha ?? 0 > 0)
  }

  @Test func layoutAnchorChangesPublishOnceAndDoNotLoopOnUnchangedLayout() {
    let f = ToolbarResizeTests.Fixture(bare: false)
    f.toolbar.update(Self.state(windowToolbar: true))
    f.toolbar.layoutSubtreeIfNeeded()
    var changes = 0
    f.toolbar.onLayoutAnchorsChange = { changes += 1 }
    f.toolbar.needsLayout = true
    f.toolbar.layoutSubtreeIfNeeded()
    #expect(changes == 0)
    f.toolbar.frame.size.width += 40
    f.toolbar.layoutSubtreeIfNeeded()
    #expect(changes == 1)
    f.toolbar.needsLayout = true
    f.toolbar.layoutSubtreeIfNeeded()
    #expect(changes == 1)
  }

  @Test func layoutAnchorsFollowTheNativeFieldAfterRailReparenting() throws {
    let f = ToolbarResizeTests.Fixture(bare: false)
    f.toolbar.update(Self.state(windowToolbar: true))
    f.shell.registerToolbar(f.toolbar, owner: f.owner)
    for width: CGFloat in [190, 42, 190] {
      f.shell.setSidebarWidth(width, animated: false)
      f.toolbar.layoutSubtreeIfNeeded()
      let field = try #require(ToolbarWebKitPillTests.fieldIn(f.toolbar))
      let anchors = f.toolbar.layoutAnchors
      #expect(anchors["urlField"] == field.convert(field.bounds, to: f.toolbar))
      let band = try #require(anchors["url"])
      #expect(band.minY == 0)
      #expect(band.minX == anchors["urlField"]?.minX)
      #expect(band.width == anchors["urlField"]?.width)
      #expect(anchors == f.toolbar.layoutAnchors)
    }
  }

  @Test func rebindingAnIdlePaneToolbarKeepsItsFieldAndRetiresTheOldAction() throws {
    let toolbar = ToolbarView(frame: CGRect(x: 0, y: 0, width: 600, height: 42))
    toolbar.update(ToolbarWebKitPillTests.state(extensions: ToolbarWebKitPillTests.pill))
    toolbar.layoutSubtreeIfNeeded()
    let oldField = try #require(ToolbarWebKitPillTests.fieldIn(toolbar))
    let pill = try #require(ToolbarWebKitPillTests.buttons(in: toolbar).first { $0.state.id == "webkit" })
    let oldAction = pill.onClick

    #expect(toolbar.resetForTabRebind())
    var next = ToolbarWebKitPillTests.state(extensions: "")
    next.tabId = "t2"
    next.url?.host = "next.example"
    toolbar.update(next)
    toolbar.layoutSubtreeIfNeeded()
    let rebound = try #require(ToolbarWebKitPillTests.fieldIn(toolbar))
    #expect(rebound === oldField)
    #expect(rebound.state?.host == "next.example")
    #expect(pill.superview == nil)
    oldAction(ToolbarClick(id: "webkit", kind: .press))
    #expect(ToolbarInfoPopover.describe() == nil)
  }

  @Test func clearingPaneToolbarBeforeRebindingKeepsIdleControls() throws {
    let pane = SplitLeafView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
    var previous = ToolbarWebKitPillTests.state(extensions: ToolbarWebKitPillTests.pill)
    let back = #"{"id":"back","icon":"chevron.left","size":12,"box":24}"#
    previous.left = [try JSONDecoder().decode(ToolbarButtonState.self, from: Data(back.utf8))]
    pane.setToolbar(previous)
    let field = try #require(ToolbarWebKitPillTests.fieldIn(pane.toolbar))
    let button = try #require(ToolbarWebKitPillTests.buttons(in: pane.toolbar).first { $0.state.id == "back" })
    let extensionButton = try #require(ToolbarWebKitPillTests.buttons(in: pane.toolbar).first { $0.state.id == "webkit" })
    let retiredAction = button.onClick

    pane.setToolbar(nil)
    #expect(pane.toolbar.state == nil)
    #expect(pane.toolbar.isHidden)
    #expect(extensionButton.superview == nil)
    pane.rebindForNextTab()
    var next = previous
    next.tabId = "t2"
    next.url?.host = "next.example"
    next.extensions = []
    pane.setToolbar(next)

    var clicks: [String] = []
    pane.toolbar.onClick = { clicks.append($0.id) }
    retiredAction(ToolbarClick(id: "back", kind: .press))
    #expect(clicks.isEmpty)
    let rebound = try #require(ToolbarWebKitPillTests.buttons(in: pane.toolbar).first { $0.state.id == "back" })
    #expect(rebound === button)
    #expect(ToolbarWebKitPillTests.fieldIn(pane.toolbar) === field)
    #expect(field.state?.host == "next.example")
    rebound.onClick(ToolbarClick(id: "back", kind: .press))
    #expect(clicks == ["back"])
  }

  @Test func anIconsOnlyToolbarHasNoSurfaceButKeepsTheAddressPill() throws {
    let f = ToolbarResizeTests.Fixture(bare: false)
    f.toolbar.update(Self.state(windowToolbar: true))
    f.shell.registerToolbar(f.toolbar, owner: f.owner)
    f.shell.cardStyle.fill = NSColor.black
    f.shell.setSidebarWidth(42, animated: false)
    try Self.expectFrameIsClear(f.toolbar)
    #expect(f.toolbar.superview !== f.owner)
    #expect(f.toolbarRect.minX == 0)
    #expect(f.toolbarRect.maxX == f.shell.bounds.maxX)
  }

  static func expectBand(_ toolbar: ToolbarView) throws {
    let surface = try #require(toolbar.layer?.sublayers?.first)
    let band = try #require(surface.sublayers?[1])
    #expect(band.backgroundColor == CSSColor("#202030")!.cg)
    #expect(toolbar.layer?.sublayers?[1].isHidden == false)
    #expect(toolbar.layer?.sublayers?[1].backgroundColor == toolbarColor(toolbar.state!.palette.divider)?.cgColor)
    #expect(surface.sublayers?[2].contents != nil)
  }

  @Test func aWindowToolbarKeepsTheBandAcrossNonRailLayoutsAndTogglesLive() throws {
    let f = ToolbarResizeTests.Fixture(bare: false)
    f.toolbar.update(Self.state(windowToolbar: true))
    f.shell.registerToolbar(f.toolbar, owner: f.owner)
    try Self.expectBand(f.toolbar)
    f.shell.setSidebarWidth(42, animated: false)
    try Self.expectFrameIsClear(f.toolbar)
    f.shell.setSidebarWidth(190, animated: false)
    try Self.expectBand(f.toolbar)
    f.shell.setSidebarWidth(42, animated: false)
    f.shell.update { $0.topTabs = true }
    try Self.expectBand(f.toolbar)
    f.shell.update { $0.fullscreen = true }
    try Self.expectBand(f.toolbar)
    f.shell.update { $0.fullscreen = false; $0.topTabs = false; $0.dock = 0 }
    try Self.expectBand(f.toolbar)
    #expect(f.toolbarRect.minX == f.shell.frames.card.minX)
  }

  @Test func thePaneBandReturnsAfterLeavingTheWindowFrame() throws {
    let f = ToolbarResizeTests.Fixture(bare: false)
    f.toolbar.update(Self.state(inSplit: true))
    f.shell.registerToolbar(f.toolbar, owner: f.owner)
    f.shell.setSidebarWidth(42, animated: false)
    try Self.expectFrameIsClear(f.toolbar)
    f.shell.setSidebarWidth(190, animated: false)
    #expect(f.toolbar.superview === f.owner)
    #expect(Self.surfaceLayers(f.toolbar).contains { $0.backgroundColor?.alpha ?? 0 > 0 })
    #expect(f.toolbar.layer?.sublayers?[1].isHidden == false)
  }

  @Test func aPaneThatRemainsInsideTheCardKeepsItsSurfaceInRail() {
    let f = ToolbarResizeTests.Fixture(bare: false)
    var state = Self.state(inSplit: true)
    state.focused = false
    f.toolbar.update(state)
    f.shell.registerToolbar(f.toolbar, owner: f.owner)
    f.shell.setSidebarWidth(42, animated: false)
    #expect(f.toolbar.superview === f.owner)
    #expect(Self.surfaceLayers(f.toolbar).contains { $0.backgroundColor?.alpha ?? 0 > 0 })
    #expect(f.toolbar.layer?.sublayers?[1].isHidden == false)
  }

  @Test(arguments: [false, true]) func aRailPaneRestoresItsSurfaceAndStripWhenReleased(unregister: Bool) throws {
    let f = ToolbarResizeTests.Fixture(bare: false)
    var state = Self.state(inSplit: true)
    f.toolbar.update(state)
    f.shell.registerToolbar(f.toolbar, owner: f.owner)
    f.shell.setSidebarWidth(CGFloat(SidebarRail.width), animated: false)
    let strip = AutoHideStripView(frame: .zero)
    strip.reduceMotion = true
    strip.set(style: AutoHideStripStyle(card: CSSColor("#222222")!, band: CSSColor("#336699"), divider: CSSColor("#FFFFFF")!,
      secondary: CSSColor("#FFFFFF80")!, host: "example.com", hasPage: true), mode: .shown, shownTop: 41)
    f.toolbar.onGeometryChange = { [weak toolbar = f.toolbar, weak strip] in
      if let toolbar, let strip { toolbar.placeBackdrop(strip) }
    }
    f.toolbar.placeBackdrop(strip)
    #expect(strip.frameSurface)
    if unregister {
      f.shell.unregisterToolbar(f.toolbar)
    } else {
      state.focused = false
      f.toolbar.update(state)
      f.shell.registerToolbar(f.toolbar, owner: f.owner)
    }
    #expect(f.toolbar.superview === f.owner)
    #expect(!f.toolbar.sitsOnWindowFrame)
    #expect(Self.surfaceLayers(f.toolbar).contains { $0.backgroundColor?.alpha ?? 0 > 0 })
    #expect(f.toolbar.layer?.sublayers?[1].isHidden == false)
    #expect(!strip.frameSurface)
    #expect(strip.bandShown == CSSColor("#336699")!.cg)
  }
}
