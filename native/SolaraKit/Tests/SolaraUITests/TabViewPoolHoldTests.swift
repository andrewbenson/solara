import AppKit
import Testing
@testable import SolaraUI

@MainActor
final class HoldFocusView: NSView {
  override var acceptsFirstResponder: Bool { true }
}

@MainActor
final class HoldingPage: TabPoolPage {
  let view: NSView = HoldFocusView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
  var waiting = false
  let fill = TabFrameFill()
  func setWaitingForFrame(_ waiting: Bool) {
    self.waiting = waiting
    if waiting {
      fill.frame = view.bounds
      view.addSubview(fill)
    } else {
      fill.removeFromSuperview()
    }
  }
  var focused = 0
  var shownLog: [Bool] = []
  var holdLog: [Bool] = []
  var newTabWindows: [String?] = []
  var drawn: [@MainActor (Bool) -> Void] = []
  var retired = false
  func setShown(_ shown: Bool) { shownLog.append(shown) }
  func focus() { focused += 1 }
  func retire() {
    retired = true
    view.removeFromSuperview()
  }
  var holdsUntilDrawn: Bool { true }
  func hold(_ held: Bool) { holdLog.append(held) }
  func whenDrawn(returningFromNewTabIn windowId: String?, _ done: @escaping @MainActor (Bool) -> Void) {
    newTabWindows.append(windowId)
    drawn.append(done)
  }
  func draw(_ result: Bool = true) {
    let callbacks = drawn
    drawn = []
    callbacks.forEach { $0(result) }
  }
}

@MainActor
struct TabViewPoolHoldTests {
  @MainActor final class Rig {
    let slots = TabSlots()
    var made: [String: HoldingPage] = [:]
    var pending: [@MainActor () -> Void] = []
    var time: TimeInterval = 0
    var scheduled: [(TimeInterval, Timer)] = []
    var timers: [(TimeInterval, Timer)] { scheduled.filter { $0.1.isValid } }
    var pool: TabViewPool!
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
    let card = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    let pane = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
    let hiddenBox = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))

    init(refusing: String? = nil) {
      window.isReleasedWhenClosed = false
      hiddenBox.isHidden = true
      for view in [card, pane, hiddenBox] { window.contentView!.addSubview(view) }
      pool = TabViewPool(slots: slots, make: { [unowned self] id, _ in
        guard id != refusing else { return nil }
        let page = HoldingPage()
        self.made[id] = page
        return page
      }, schedule: { [unowned self] work in self.pending.append(work) }, after: { [unowned self] delay, work in
        let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated(work) }
        self.scheduled.append((self.time + delay, timer))
      })
      pool.now = { [unowned self] in self.time }
      pool.scheduleTimer = { [unowned self] timer, delay in self.scheduled.append((self.time + delay, timer)) }
      pool.hiddenContainer = { [unowned self] w in w == "w1" ? self.hiddenBox : nil }
      slots.set(.card("w1"), container: card)
    }

    func turn() {
      let work = pending
      pending = []
      work.forEach { $0() }
    }

    func fireTimers() {
      advance(TabViewPool.holdLimit)
    }

    func advance(_ interval: TimeInterval) {
      let end = time + interval
      while let (date, timer) = timers.min(by: { $0.0 < $1.0 }), date <= end {
        time = date
        timer.fire()
        timer.invalidate()
      }
      time = end
    }

    var profiles: [String: String] = [:]

    func wanted(_ id: String, _ how: TabViewWanted.Shown) -> TabViewWanted {
      TabViewWanted(tabId: id, windowId: "w1", shown: how, profileId: profiles[id] ?? "p1")
    }

    func show(_ shown: String, others: [String], _ how: TabViewWanted.Shown = .card) {
      pool.update([wanted(shown, how)] + others.map { wanted($0, .none) })
      turn()
    }

    func showDrawn(_ shown: String, others: [String]) throws -> HoldingPage {
      show(shown, others: others)
      let page = try #require(made[shown])
      page.draw()
      return page
    }

    func top(_ container: NSView) -> NSView? { container.subviews.last }
  }

  @Test func newTabWaitsForTheMatchingCardDraw() throws {
    let r = Rig()
    let page = try r.showDrawn("a", others: ["b"])
    r.show("n", others: ["a", "b"], .none)
    var released = 0
    r.pool.holdNewTab(in: "w1", until: "a") { released += 1 }
    r.show("a", others: ["b"])
    #expect(page.newTabWindows == [nil, "w1"])
    #expect(released == 0)
    page.draw()
    #expect(released == 1)
    r.fireTimers()
    #expect(released == 1)
  }

  @Test func returningDrawCannotExposeAPageAfterNewTabWasSelected() throws {
    let r = Rig()
    let page = try r.showDrawn("a", others: ["n"])
    r.show("n", others: ["a"], .none)
    var releasedOver: [Bool] = []
    r.pool.holdNewTab(in: "w1", until: "a") {
      releasedOver.append(page.view.superview === r.card)
    }
    r.show("a", others: ["n"])
    r.pool.update([r.wanted("n", .none), r.wanted("a", .none)])
    page.draw()
    #expect(releasedOver.isEmpty)
    r.turn()
    #expect(releasedOver == [false])
    r.fireTimers()
    #expect(releasedOver == [false])
  }

  @Test func failedNewTabReturnHasAHardLimit() throws {
    let r = Rig()
    var released = false
    r.pool.holdNewTab(in: "w1", until: "a") { released = true }
    r.show("a", others: [])
    let page = try #require(r.made["a"])
    page.draw(false)
    r.advance(TabViewPool.holdLimit - 0.001)
    #expect(!released)
    r.advance(0.002)
    #expect(released)
    #expect(page.waiting)
  }

  @Test func failedCreationAndInterruptedReturnReleaseNewTab() {
    let r = Rig(refusing: "missing")
    var releases: [String] = []
    r.pool.holdNewTab(in: "w1", until: "missing") { releases.append("missing") }
    r.show("missing", others: [])
    #expect(r.pool.page("missing") == nil)
    #expect(releases == ["missing"])
    r.pool.holdNewTab(in: "w1", until: "a") { releases.append("a") }
    r.show("a", others: ["b"])
    r.show("b", others: ["a"])
    #expect(releases == ["missing", "a"])
    r.pool.holdNewTab(in: "w1", until: "b") { releases.append("b") }
    r.made["a"]?.draw()
    #expect(releases == ["missing", "a"])
    r.made["b"]?.draw()
    #expect(releases == ["missing", "a", "b"])
  }

  @Test func replacingANewTabHoldIgnoresTheFirstDeadline() throws {
    let r = Rig()
    var releases = 0
    r.pool.holdNewTab(in: "w1", until: "a") { releases += 1 }
    r.show("a", others: [])
    r.advance(TabViewPool.holdLimit / 2)
    r.pool.holdNewTab(in: "w1", until: "b") { releases += 1 }
    r.show("b", others: ["a"])
    r.advance(TabViewPool.holdLimit / 2)
    #expect(releases == 1)
    let page = try #require(r.made["b"])
    #expect(!page.waiting)
    page.draw()
    #expect(releases == 2)
  }

  @Test func immediateReconciliationConsumesQueuedPlacement() {
    let rig = Rig()
    var preparations = 0
    rig.pool.preparePlacement = { preparations += 1 }
    rig.pool.update([rig.wanted("a", .card)])
    rig.pool.reconcile()
    rig.turn()
    #expect(preparations == 1)
    #expect(rig.pool.place("a") == .slot(.card("w1")))

    rig.pool.update([rig.wanted("b", .card)])
    rig.turn()
    #expect(preparations == 2)
    #expect(rig.pool.place("b") == .slot(.card("w1")))
  }

  @Test func theLeavingPageStaysAboveUntilTheNextOneHasDrawn() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b"])
    let b = try #require(rig.made["b"])
    #expect(a.view.superview === rig.card)
    rig.show("b", others: ["a"])
    #expect(a.view.superview === rig.card)
    #expect(b.view.superview === rig.card)
    #expect(rig.top(rig.card) === a.view)
    #expect(a.holdLog == [true])
    #expect(a.shownLog.last == false && b.shownLog.last == true)
    #expect(rig.pool.heldTabIds == ["a"])
    #expect(rig.timers.map(\.0) == [TabViewPool.holdLimit])
    b.draw()
    #expect(a.holdLog == [true, false])
    #expect(a.view.superview === rig.hiddenBox)
    #expect(rig.top(rig.card) === b.view)
    #expect(rig.pool.heldTabIds.isEmpty)
    rig.fireTimers()
    #expect(a.holdLog == [true, false])
    #expect(a.view.superview === rig.hiddenBox)
  }

  @Test func aNegativeFrameReplyDoesNotReleaseTheOutgoingPageBeforeTheBackstop() throws {
    let rig = Rig()
    let outgoing = try rig.showDrawn("a", others: ["b"])
    let incoming = try #require(rig.made["b"])
    rig.show("b", others: ["a"])
    try #require(rig.top(rig.card) === outgoing.view)

    incoming.draw(false)

    #expect(rig.top(rig.card) === outgoing.view)
    rig.fireTimers()
    #expect(rig.top(rig.card) === incoming.view)
    #expect(incoming.waiting)
    incoming.draw()
    #expect(!incoming.waiting)
  }

  @Test(arguments: [true, false])
  func aReplyFromTheRetiredIncomingViewDoesNotReleaseTheHold(replacementDraws: Bool) throws {
    let rig = Rig()
    let outgoing = try rig.showDrawn("a", others: [])
    let leaving = rig.wanted("a", .none)
    func showing(_ identity: String) -> TabViewWanted {
      TabViewWanted(tabId: "b", windowId: "w1", shown: .card, identity: identity, profileId: "p1")
    }
    rig.pool.update([showing("first"), leaving])
    rig.turn()
    let retired = try #require(rig.made["b"])
    try #require(rig.top(rig.card) === outgoing.view)

    rig.pool.update([showing("replacement"), leaving])
    rig.turn()
    let replacement = try #require(rig.made["b"])
    try #require(replacement !== retired && retired.retired)

    #expect(rig.pool.heldTabIds == ["a"])
    #expect(rig.top(rig.card) === outgoing.view)
    let afterReplacement = outgoing.holdLog
    retired.draw()
    #expect(outgoing.holdLog == afterReplacement)
    replacement.draw(replacementDraws)
    if !replacementDraws {
      #expect(rig.pool.heldTabIds == ["a"])
      #expect(rig.top(rig.card) === outgoing.view)
      rig.fireTimers()
    }
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(outgoing.holdLog == [true, false])
    #expect(outgoing.view.superview === rig.hiddenBox)
    #expect(rig.top(rig.card) === replacement.view)
  }

  @Test func crossWindowHoldDoesNotAcknowledgeTheDestinationBeforeThePhysicalMove() throws {
    let rig = Rig()
    let outgoing = try rig.showDrawn("a", others: ["b"])
    let target = NSWindow(contentRect: rig.card.bounds, styleMask: [.titled], backing: .buffered, defer: true)
    target.isReleasedWhenClosed = false
    let hidden = NSView(frame: rig.card.bounds)
    target.contentView?.addSubview(hidden)
    rig.pool.hiddenContainer = { $0 == "w2" ? hidden : rig.hiddenBox }
    let windows = ["w1": rig.window, "w2": target]
    #expect(rig.pool.placedWindow("a", window: { windows[$0] }) == "w1")

    rig.pool.update([rig.wanted("b", .card), TabViewWanted(tabId: "a", windowId: "w2", shown: .none, profileId: "p1")])
    rig.turn()
    #expect(rig.pool.place("a") == .hidden("w2"))
    #expect(rig.pool.heldTabIds == ["a"])
    #expect(outgoing.view.window === rig.window)
    #expect(rig.pool.placedWindow("a", window: { windows[$0] }) == nil)
    #expect(rig.pool.placedWindow("a", allowKeeper: true, window: { windows[$0] }) == nil)

    rig.made["b"]?.draw()
    #expect(outgoing.view.window === target)
    #expect(rig.pool.placedWindow("a", window: { windows[$0] }) == "w2")
  }

  @Test func activationCanTargetTheModelWindowWhileThePageIsParkedOnTheKeeper() throws {
    let rig = Rig()
    let page = try rig.showDrawn("a", others: ["b"])
    rig.pool.update([rig.wanted("b", .card), TabViewWanted(tabId: "a", windowId: "w2", shown: .none, profileId: "p1")])
    rig.turn()
    rig.made["b"]?.draw()
    #expect(page.view.superview === rig.pool.keeper)
    let window: (String) -> NSWindow? = { $0 == "w1" ? rig.window : nil }
    #expect(rig.pool.placedWindow("a", window: window) == nil)
    #expect(rig.pool.placedWindow("a", allowKeeper: true, window: window) == "w2")

    let target = NSWindow(contentRect: rig.card.bounds, styleMask: [.titled], backing: .buffered, defer: true)
    target.isReleasedWhenClosed = false
    let hidden = NSView(frame: rig.card.bounds)
    target.contentView?.addSubview(hidden)
    rig.pool.hiddenContainer = { $0 == "w2" ? hidden : rig.hiddenBox }
    rig.pool.reconcile()
    #expect(page.view.window === target)
    #expect(rig.pool.placedWindow("a", allowKeeper: true, window: { $0 == "w2" ? target : nil }) == "w2")
  }

  @Test func theLimitEndsAHoldWhenNothingDraws() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    #expect(rig.pool.heldTabIds == ["a"])
    rig.fireTimers()
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(a.view.superview === rig.hiddenBox)
    #expect(a.holdLog == [true, false])
  }

  @Test(arguments: [false, true])
  func aStalledReturnHidesThePreviousVisitUntilThisShowDraws(split: Bool) throws {
    let rig = Rig()
    rig.slots.set(.pane("w1", "b"), container: rig.pane)
    let b = try rig.showDrawn("b", others: ["a"])
    _ = try rig.showDrawn("a", others: ["b"])
    rig.fireTimers()
    rig.show("b", others: ["a"], split ? .pane : .card)
    let stale = b.drawn
    #expect(!b.waiting)
    rig.fireTimers()
    #expect(b.waiting)
    #expect(rig.pool.heldTabIds.isEmpty)
    _ = try rig.showDrawn("a", others: ["b"])
    #expect(!b.waiting)
    rig.show("b", others: ["a"], split ? .pane : .card)
    rig.fireTimers()
    stale.forEach { $0(true) }
    #expect(b.waiting)
    b.draw()
    #expect(!b.waiting)
  }

  @Test func returningBeforeTheOldReplyKeepsOneQuestion() throws {
    let rig = Rig()
    rig.show("b", others: ["a"])
    let b = try #require(rig.made["b"])
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    rig.fireTimers()
    #expect(b.drawn.count == 1)
    b.draw()
    #expect(b.waiting)
    #expect(b.drawn.count == 1)
    b.draw()
    #expect(!b.waiting)
  }

  @Test(arguments: [false, true])
  func destinationHoldsUntilTransferDrawsButNeverFills(draws: Bool) throws {
    let rig = Rig()
    let window = NSWindow(contentRect: rig.card.bounds, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    rig.slots.set(.card("w2"), container: try #require(window.contentView))
    rig.pool.update([rig.wanted("a", .card), TabViewWanted(tabId: "b", windowId: "w2", shown: .card, profileId: "p1")])
    rig.turn()
    let a = try #require(rig.made["a"])
    let b = try #require(rig.made["b"])
    a.draw()
    b.draw()
    rig.show("b", others: ["a"])
    #expect(rig.top(rig.card) === a.view)
    #expect(!b.waiting)
    if draws { b.draw() } else { rig.fireTimers() }
    #expect(rig.top(rig.card) === b.view)
    #expect(!b.waiting)
  }

  @Test func aWindowTransferClearsTheFillAndCancelsItsTimer() throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    let b = try #require(rig.made["b"])
    rig.fireTimers()
    try #require(b.waiting)
    let window = NSWindow(contentRect: rig.card.bounds, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    rig.slots.set(.card("w2"), container: try #require(window.contentView))
    rig.pool.update([rig.wanted("a", .none), TabViewWanted(tabId: "b", windowId: "w2", shown: .card, profileId: "p1")])
    rig.turn()
    #expect(b.view.window === window)
    #expect(!b.waiting)
    #expect(rig.timers.isEmpty)
    b.draw(false)
    rig.fireTimers()
    #expect(b.drawn.isEmpty)
  }

  @Test func failedDrawsRetryUntilSuccess() throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    let b = try #require(rig.made["b"])
    #expect(b.drawn.count == 1)
    rig.fireTimers()
    for _ in 0..<3 {
      #expect(b.waiting)
      b.draw(false)
      #expect(b.drawn.isEmpty)
      rig.fireTimers()
      #expect(b.drawn.count == 1)
    }
    b.draw()
    #expect(!b.waiting)
  }

  @Test(arguments: [false, true])
  func silenceAndRepeatedFailuresBothUncoverAtThreeSeconds(fails: Bool) throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    let b = try #require(rig.made["b"])
    rig.fireTimers()
    #expect(b.waiting)
    for _ in 0..<27 {
      if fails { b.draw(false) }
      rig.advance(0.1)
      #expect(b.waiting)
      #expect(rig.timers.count == 1)
    }
    rig.advance(3 - rig.time)
    #expect(!b.waiting)
    #expect(rig.timers.isEmpty)
  }

  @Test(arguments: [false, true])
  func hidingOrClosingCancelsRetry(close: Bool) throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    let b = try #require(rig.made["b"])
    rig.fireTimers()
    b.draw(false)
    rig.show("a", others: close ? [] : ["b"])
    rig.fireTimers()
    #expect(!b.waiting)
    #expect(b.drawn.isEmpty)
  }

  @Test func inputHitsThePageThroughTheFill() throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    let b = try #require(rig.made["b"])
    #expect(rig.window.makeFirstResponder(b.view))
    rig.fireTimers()
    try #require(b.fill.superview === b.view)
    let point = NSPoint(x: 250, y: 50)
    #expect(rig.card.hitTest(point) === b.view)
    for event in [NSEvent.EventType.leftMouseDown, .scrollWheel, .keyDown] {
      #expect(!rig.pool.inputArrived(event, window: rig.window, at: point))
    }
    #expect(rig.window.firstResponder === b.view)
  }

  @Test func returningFromAnEmptyCardGivesAReadyPageTimeToDraw() throws {
    let rig = Rig()
    let b = try rig.showDrawn("b", others: [])
    rig.pool.update([rig.wanted("b", .none)])
    rig.turn()
    rig.show("b", others: [])
    #expect(!b.waiting)
    b.draw()
    rig.fireTimers()
    #expect(!b.waiting)
  }

  @Test func replacingAnUndrawnCardDoesNotRevealAnOlderVisit() throws {
    let rig = Rig()
    let b = try rig.showDrawn("b", others: ["a"])
    rig.show("a", others: ["b"])
    rig.show("b", others: ["a"])
    #expect(b.waiting)
    b.draw()
    #expect(!b.waiting)
  }

  @Test func aPageThatHasNotDrawnSinceItWasShownIsNeverHeld() throws {
    let rig = Rig()
    rig.show("a", others: ["b"])
    let a = try #require(rig.made["a"])
    rig.show("b", others: ["a"])
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(a.view.superview === rig.hiddenBox)
    #expect(a.holdLog.isEmpty)
  }

  @Test func aClosedPageRetiresAtOnce() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b"])
    rig.pool.update([rig.wanted("b", .card)])
    rig.turn()
    #expect(a.retired)
    #expect(a.view.superview == nil)
    #expect(rig.pool.heldTabIds.isEmpty)
  }

  @Test func closingTheHeldTabEndsItsHoldAndRetiresIt() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    #expect(rig.pool.heldTabIds == ["a"])
    rig.pool.update([rig.wanted("b", .card)])
    rig.turn()
    #expect(a.retired)
    #expect(a.holdLog == [true, false])
    #expect(rig.pool.heldTabIds.isEmpty)
  }

  @Test func switchingBackToTheHeldPageShowsItAndHoldsNothingThatHasNotDrawn() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b"])
    let b = try #require(rig.made["b"])
    rig.show("b", others: ["a"])
    rig.show("a", others: ["b"])
    #expect(a.holdLog == [true, false])
    #expect(a.shownLog.last == true)
    #expect(a.view.superview === rig.card)
    #expect(rig.top(rig.card) === a.view)
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(b.view.superview === rig.hiddenBox)
    b.draw()
    rig.fireTimers()
    #expect(rig.top(rig.card) === a.view)
  }

  @Test func switchingBackAfterTheNextPageDrewHoldsIt() throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    let b = try #require(rig.made["b"])
    rig.show("b", others: ["a"])
    b.draw()
    rig.show("a", others: ["b"])
    #expect(rig.pool.heldTabIds == ["b"])
    #expect(rig.top(rig.card) === b.view)
  }

  @Test func aLaterHoldStacksOnlyTheNewLeavingPage() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b", "c"])
    let b = try #require(rig.made["b"])
    rig.show("b", others: ["a", "c"])
    #expect(rig.pool.heldTabIds == ["a"])
    b.draw()
    rig.fireTimers()
    rig.show("c", others: ["a", "b"])
    #expect(rig.pool.heldTabIds == ["b"])
    #expect(a.view.superview === rig.hiddenBox)
    let c = try #require(rig.made["c"])
    #expect(rig.card.subviews.filter { $0 === a.view || $0 === b.view || $0 === c.view }.map { ObjectIdentifier($0) } == [ObjectIdentifier(c.view), ObjectIdentifier(b.view)])
  }

  @Test func aSwitchAwayFromTheIncomingPageEndsTheHold() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b", "c"])
    rig.show("b", others: ["a", "c"])
    #expect(rig.pool.heldTabIds == ["a"])
    rig.show("c", others: ["a", "b"])
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(a.view.superview === rig.hiddenBox)
    let c = try #require(rig.made["c"])
    #expect(rig.top(rig.card) === c.view)
  }

  @Test func aProfileSwitchNeverHoldsAndEndsARunningHold() throws {
    let rig = Rig()
    rig.profiles = ["a": "p1", "b": "p1", "x": "p2"]
    let a = try rig.showDrawn("a", others: ["b", "x"])
    rig.show("x", others: ["a", "b"])
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(a.view.superview === rig.hiddenBox)
    let x = try #require(rig.made["x"])
    x.draw()
    rig.show("a", others: ["b", "x"])
    a.draw()
    rig.show("b", others: ["a", "x"])
    #expect(rig.pool.heldTabIds == ["a"])
    rig.profiles["b"] = "p2"
    rig.pool.update([rig.wanted("b", .card), rig.wanted("a", .none), rig.wanted("x", .none)])
    rig.turn()
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(a.view.superview === rig.hiddenBox)
    rig.profiles["b"] = "p1"
    rig.show("a", others: ["b", "x"])
    a.draw()
    rig.show("b", others: ["a", "x"])
    #expect(rig.pool.heldTabIds == ["a"])
    rig.pool.update([rig.wanted("a", .none), rig.wanted("b", .none), rig.wanted("x", .none)])
    rig.turn()
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(a.view.superview === rig.hiddenBox)
  }

  @Test func aClickOnTheHeldPageEndsTheHoldAndIsDropped() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    #expect(rig.pool.heldTabIds == ["a"])
    #expect(rig.pool.inputArrived(.leftMouseDown, window: rig.window, at: NSPoint(x: 250, y: 50)))
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(a.view.superview === rig.hiddenBox)
    let b = try #require(rig.made["b"])
    #expect(b.waiting)
    b.draw()
    #expect(!b.waiting)
    #expect(!rig.pool.inputArrived(.leftMouseDown, window: rig.window, at: NSPoint(x: 250, y: 50)))
  }

  @Test func aKeyEndsTheHoldAndGoesThrough() throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
    other.isReleasedWhenClosed = false
    #expect(!rig.pool.inputArrived(.keyDown, window: other, at: .zero))
    #expect(rig.pool.heldTabIds == ["a"])
    #expect(!rig.pool.inputArrived(.keyDown, window: rig.window, at: .zero))
    #expect(rig.pool.heldTabIds.isEmpty)
  }

  @Test func theHeldPageGivesUpKeyFocusToTheIncomingPage() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b"])
    let b = try #require(rig.made["b"])
    #expect(rig.window.makeFirstResponder(a.view))
    rig.show("b", others: ["a"])
    #expect(rig.pool.heldTabIds == ["a"])
    #expect(rig.window.firstResponder !== a.view)
    rig.turn()
    #expect(b.focused == 1)
  }

  @Test func focusTheAppMovesDuringAHoldStaysWhereTheAppPutIt() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b"])
    let b = try #require(rig.made["b"])
    let field = HoldFocusView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    rig.window.contentView!.addSubview(field)
    #expect(rig.window.makeFirstResponder(a.view))
    rig.show("b", others: ["a"])
    #expect(rig.window.makeFirstResponder(field))
    rig.turn()
    #expect(b.focused == 0)
    #expect(rig.window.firstResponder === field)
  }

  @Test func anEngineNoDoesNotCountAsDrawn() throws {
    let rig = Rig()
    rig.show("a", others: ["b"])
    let a = try #require(rig.made["a"])
    a.draw(false)
    rig.show("b", others: ["a"])
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(a.view.superview === rig.hiddenBox)
  }

  @Test func aClickOnChromeOverTheCardKeepsItsClick() throws {
    let rig = Rig()
    let chrome = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 300))
    rig.window.contentView!.addSubview(chrome)
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    #expect(!rig.pool.inputArrived(.leftMouseDown, window: rig.window, at: NSPoint(x: 50, y: 50)))
    #expect(rig.pool.heldTabIds.isEmpty)
    #expect(!rig.pool.inputArrived(.leftMouseUp, window: rig.window, at: NSPoint(x: 50, y: 50)))
  }

  @Test func theRestOfADroppedGestureIsDroppedToo() throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    let at = NSPoint(x: 250, y: 50)
    #expect(rig.pool.inputArrived(.leftMouseDown, window: rig.window, at: at))
    #expect(rig.pool.inputArrived(.leftMouseDragged, window: rig.window, at: at))
    #expect(rig.pool.inputArrived(.leftMouseUp, window: rig.window, at: at))
    #expect(!rig.pool.inputArrived(.leftMouseDown, window: rig.window, at: at))
    rig.made["b"]?.draw()
    rig.made["a"]?.draw()
    rig.show("a", others: ["b"])
    #expect(rig.pool.heldTabIds == ["b"])
    #expect(rig.pool.inputArrived(.scrollWheel, window: rig.window, at: at, phase: .began))
    #expect(rig.pool.inputArrived(.scrollWheel, window: rig.window, at: at, phase: .changed))
    #expect(rig.pool.inputArrived(.scrollWheel, window: rig.window, at: at, phase: .ended))
    #expect(rig.pool.inputArrived(.scrollWheel, window: rig.window, at: at, momentum: .began))
    #expect(rig.pool.inputArrived(.scrollWheel, window: rig.window, at: at, momentum: .ended))
    #expect(!rig.pool.inputArrived(.scrollWheel, window: rig.window, at: at, phase: .began))
  }

  @Test func aDroppedPressWhoseWindowClosesStopsDropping() throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    let at = NSPoint(x: 250, y: 50)
    #expect(rig.pool.inputArrived(.leftMouseDown, window: rig.window, at: at))
    #expect(rig.pool.isDroppingAGesture)
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: rig.window)
    #expect(!rig.pool.isDroppingAGesture)
    #expect(!rig.pool.inputArrived(.leftMouseUp, window: rig.window, at: at))
  }

  @Test func aDroppedPressStopsWhenInputArrivesInAnotherWindow() throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    let at = NSPoint(x: 250, y: 50)
    #expect(rig.pool.inputArrived(.leftMouseDown, window: rig.window, at: at))
    let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
    other.isReleasedWhenClosed = false
    #expect(!rig.pool.inputArrived(.leftMouseDragged, window: other, at: .zero))
    #expect(!rig.pool.isDroppingAGesture)
  }

  @Test func aDroppedPressStopsAfterItsDeadline() throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    #expect(rig.pool.inputArrived(.leftMouseDown, window: rig.window, at: NSPoint(x: 250, y: 50)))
    #expect(rig.pool.isDroppingAGesture)
    #expect(rig.timers.contains { $0.0 == TabViewPool.droppingLimit })
    rig.advance(TabViewPool.droppingLimit)
    #expect(!rig.pool.isDroppingAGesture)
    #expect(!rig.pool.inputArrived(.leftMouseUp, window: rig.window, at: NSPoint(x: 250, y: 50)))
  }

  @Test func theDeferredFocusGoesToThePageShownNowWhenTheIncomingTabClosed() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b", "c"])
    let b = try #require(rig.made["b"]), c = try #require(rig.made["c"])
    #expect(rig.window.makeFirstResponder(a.view))
    rig.pool.update([rig.wanted("b", .card), rig.wanted("a", .none), rig.wanted("c", .none)])
    let pending = rig.pending
    rig.pending = []
    pending.forEach { $0() }
    rig.pool.update([rig.wanted("c", .card), rig.wanted("a", .none)])
    rig.pool.reconcile()
    rig.turn()
    rig.turn()
    #expect(b.retired)
    #expect(b.focused == 0)
    #expect(c.focused == 1)
  }

  @Test func theDeferredFocusSkipsAPageThatIsNoLongerShown() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b", "c"])
    let b = try #require(rig.made["b"])
    #expect(rig.window.makeFirstResponder(a.view))
    rig.pool.update([rig.wanted("b", .card), rig.wanted("a", .none), rig.wanted("c", .none)])
    let pending = rig.pending
    rig.pending = []
    pending.forEach { $0() }
    #expect(rig.pool.heldTabIds == ["a"])
    rig.pool.update([rig.wanted("c", .card), rig.wanted("a", .none), rig.wanted("b", .none)])
    rig.pool.reconcile()
    rig.turn()
    rig.turn()
    #expect(b.focused == 0)
    #expect(rig.made["c"]?.focused == 1)
  }

  @Test func aPressThatStartedBeforeTheHoldNeitherEndsItNorIsDropped() throws {
    let rig = Rig()
    _ = try rig.showDrawn("a", others: ["b"])
    rig.show("b", others: ["a"])
    #expect(!rig.pool.inputArrived(.leftMouseUp, window: rig.window, at: NSPoint(x: 250, y: 50)))
    #expect(rig.pool.heldTabIds == ["a"])
  }

  @Test func aReconcileDuringAHoldKeepsTheHeldPageInPlace() throws {
    let rig = Rig()
    let a = try rig.showDrawn("a", others: ["b", "c"])
    rig.show("b", others: ["a", "c"])
    rig.pool.setNeedsReconcile()
    rig.turn()
    #expect(a.view.superview === rig.card)
    #expect(rig.pool.heldTabIds == ["a"])
  }

  @Test func noHoldOutsideTheCardOrWithoutAnIncomingPage() throws {
    let rig = Rig()
    rig.slots.set(.pane("w1", "a"), container: rig.pane)
    rig.slots.set(.pane("w1", "b"), container: rig.pane)
    rig.show("a", others: ["b"], .pane)
    rig.made["a"]?.draw()
    rig.show("b", others: ["a"], .pane)
    #expect(rig.pool.heldTabIds.isEmpty)
    let other = Rig()
    _ = try other.showDrawn("a", others: ["b"])
    other.pool.update([other.wanted("a", .none), other.wanted("b", .none)])
    other.turn()
    #expect(other.pool.heldTabIds.isEmpty)
    #expect(other.made["a"]?.view.superview === other.hiddenBox)
  }
}
