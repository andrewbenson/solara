import AppKit
import QuartzCore
import Testing
@testable import SolaraUI

@MainActor
struct PeekSlice9InterruptionTests {
  @Test func enteringFullscreenDuringGrowthRemovesTheCardTransform() throws {
    let view = PeekOverlayView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
    let layer = try #require(view.subviews.last?.layer)
    var state = PeekOverlayViewTests.state()
    state.reduceMotion = false
    view.apply(state)
    try #require(layer.animation(forKey: "peek") != nil)

    state.fullscreen = true
    view.apply(state)

    #expect(view.pageSlot.convert(view.pageSlot.bounds, to: view) == view.bounds)
    #expect(CATransform3DIsIdentity(layer.transform))
    #expect(layer.animation(forKey: "peek") == nil)
    #expect(layer.animation(forKey: "peekOpacity") == nil)
  }

  @Test func aHiddenClosingPeekDoesNotTakeClicksFromFullscreenContent() {
    let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
    let view = PeekOverlayView(frame: frame)
    let parent = NSView(frame: frame)
    parent.addSubview(view)
    view.apply(PeekOverlayViewTests.state())
    view.close()
    let outside = CGPoint(x: 8, y: 8)
    #expect(view.hitTest(outside) is PeekDimView)

    view.isHidden = true

    #expect(view.hitTest(outside) == nil)
  }
}
