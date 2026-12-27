import AppKit
#if DEBUG || SOLARA_PERF_TRACE
import SolaraModel
#endif

@MainActor
public final class TabFrameFill: NSView {
  public override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
public protocol TabPoolPage: AnyObject {
  var view: NSView { get }
  func setShown(_ shown: Bool)
  func prepareToShow()
  func focus()
  func retire()
  var holdsUntilDrawn: Bool { get }
  func hold(_ held: Bool)
  func setWaitingForFrame(_ waiting: Bool)
  func whenDrawn(returningFromNewTabIn windowId: String?, _ done: @escaping @MainActor (_ drawn: Bool) -> Void)
}

public extension TabPoolPage {
  func prepareToShow() { setShown(true) }
  var holdsUntilDrawn: Bool { false }
  func hold(_ held: Bool) {}
  func setWaitingForFrame(_ waiting: Bool) {}
  func whenDrawn(returningFromNewTabIn windowId: String?, _ done: @escaping @MainActor (_ drawn: Bool) -> Void) { done(true) }
}

@MainActor
public final class TabViewPool {
  public typealias Make = @MainActor (_ tabId: String, _ windowId: String) -> TabPoolPage?
  public typealias Schedule = @MainActor (@escaping @MainActor () -> Void) -> Void
  public typealias After = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
  public static let holdLimit: TimeInterval = 0.25

  public let slots: TabSlots
  public let keeper: NSView
  public var nativePlacement: @MainActor (String) -> Bool = { _ in false }
  public var hiddenContainer: @MainActor (String) -> NSView? = { _ in nil }
  public var onPlaced: (@MainActor ([String: String]) -> Void)?
  public var preparePlacement: @MainActor () -> Void = {}
  private var preparingPlacement = false
  public var onReplace: (@MainActor (String) -> Void)?

  private let make: Make
  private let schedule: Schedule
  private var wanted: [TabViewWanted] = []
  private var pages: [String: TabPoolPage] = [:]
  private var places: [String: TabViewPlace] = [:]
  private var shown: [String: Bool] = [:]
  private var identities: [String: String] = [:]
  private var refocus: Set<String> = []
  private var held: [String: (page: TabPoolPage, over: String, key: TabSlotKey)] = [:]
  private var newTabHolds: [String: (target: String, token: UUID, release: @MainActor () -> Void)] = [:]
  private var previouslyShown: Set<String> = []
  private var drawnSinceShown: Set<String> = []
  @MainActor private final class FrameWait {
    let deadline: TimeInterval
    let allowsFill: Bool
    var coverAt: TimeInterval?
    var retryAt: TimeInterval?
    var timer: Timer?

    init(start: TimeInterval, grace: Bool, allowsFill: Bool) {
      self.allowsFill = allowsFill
      deadline = start + 3
      coverAt = grace ? start + TabViewPool.holdLimit : nil
    }
  }
  private var waits: [String: FrameWait] = [:]
  private var inFlight: [String: FrameWait] = [:]
  var now: () -> TimeInterval = { CACurrentMediaTime() }
  var scheduleTimer: (Timer, TimeInterval) -> Void = { timer, _ in RunLoop.main.add(timer, forMode: .common) }
  private var inputMonitor: Any?
  static let heldInputEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown, .magnify, .rotate, .swipe,
    .leftMouseDragged, .leftMouseUp, .rightMouseDragged, .rightMouseUp, .otherMouseDragged, .otherMouseUp]
  static let gestureEnds: Set<NSEvent.EventType> = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
  static let gestureMoves: Set<NSEvent.EventType> = [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
  static let gestureStarts: Set<NSEvent.EventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
  enum DroppedGesture { case mouse, scroll }
  static let droppingLimit: TimeInterval = 1
  private var dropping: DroppedGesture?
  private weak var droppingWindow: NSWindow?
  private var droppingWindowNumber = 0
  private var droppingGeneration = 0
  private var droppingObserver: NSObjectProtocol?
  private let after: After
  private var scheduled = false
  private var slotObserver: NSObjectProtocol?

  public init(slots: TabSlots = .shared, make: @escaping Make, schedule: @escaping Schedule = { work in DispatchQueue.main.async { MainActor.assumeIsolated(work) } },
    after: @escaping After = { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) } }) {
    self.slots = slots
    self.make = make
    self.schedule = schedule
    self.after = after
    keeper = NSView(frame: .zero)
    keeper.isHidden = true
    slotObserver = NotificationCenter.default.addObserver(forName: TabSlots.changed, object: slots, queue: nil) { [weak self] _ in
      MainActor.assumeIsolated { self?.setNeedsReconcile() }
    }
  }

  isolated deinit {
    for hold in newTabHolds.values { hold.release() }
    for (id, wait) in waits {
      wait.timer?.invalidate()
      pages[id]?.setWaitingForFrame(false)
    }
    if let slotObserver { NotificationCenter.default.removeObserver(slotObserver) }
    if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
    if let droppingObserver { NotificationCenter.default.removeObserver(droppingObserver) }
  }

  public func holdNewTab(in windowId: String, until tabId: String, release: @escaping @MainActor () -> Void) {
    releaseNewTab(in: windowId)
    let token = UUID()
    newTabHolds[windowId] = (tabId, token, release)
    after(Self.holdLimit) { [weak self] in
      guard let self, self.newTabHolds[windowId]?.token == token else { return }
      self.coverIfPending(tabId)
      self.releaseNewTab(in: windowId)
    }
    setNeedsReconcile()
  }

  public func releaseNewTab(in windowId: String) {
    newTabHolds.removeValue(forKey: windowId)?.release()
  }

  private func checkNewTabHolds() {
    for (windowId, hold) in newTabHolds {
      let key = TabSlotKey.card(windowId)
      guard waits[hold.target] != nil, places[hold.target] == .slot(key),
        let container = slots.container(for: key), container.window != nil,
        pages[hold.target]?.view.superview === container else {
        releaseNewTab(in: windowId)
        continue
      }
    }
  }

  public func page(_ tabId: String) -> TabPoolPage? { pages[tabId] }
  public var heldTabIds: Set<String> { Set(held.keys) }
  var isDroppingAGesture: Bool { dropping != nil }
  public func place(_ tabId: String) -> TabViewPlace? { places[tabId] }

  public func placedWindow(_ tabId: String, allowKeeper: Bool = false, window: (String) -> NSWindow?) -> String? {
    guard let place = places[tabId], let view = pages[tabId]?.view else { return nil }
    let planned = TabViewPlan.windowOf(place)
    if let physical = view.window { return physical === window(planned) ? planned : nil }
    if allowKeeper, case .hidden = place, view.superview === keeper { return planned }
    return nil
  }

  public func update(_ wanted: [TabViewWanted]) {
    guard wanted != self.wanted else { return }
    self.wanted = wanted
    setNeedsReconcile()
  }

  public func setNeedsReconcile() {
    guard !scheduled else { return }
    scheduled = true
    schedule { [weak self] in self?.reconcileIfNeeded() }
  }

  public func reconcileIfNeeded() {
    if scheduled { reconcile() }
  }

  public func reconcile() {
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("reconcile")
    defer { LayoutTrace.end(trace) }
    #endif
    guard !preparingPlacement else { return }
    #if SOLARA_PROBES
    let timing = NewTabMainThreadTiming.begin("pool.reconcile")
    defer { NewTabMainThreadTiming.end(timing) }
    #endif
    preparingPlacement = true
    preparePlacement()
    preparingPlacement = false
    scheduled = false
    defer { checkNewTabHolds() }
    let replaced = retireChangedIdentities()
    let ops = TabViewPlan.plan(wanted: wanted, slots: slots.keys, current: places, visible: shown)
    endStaleHolds()
    guard !ops.isEmpty else {
      let rehosted = rehost()
      focusReplaced()
      if rehosted || replaced { onPlaced?(places.mapValues(Self.describe)) }
      return
    }
    var made: Set<String> = []
    let initialKeys = ops.reduce(into: [String: TabSlotKey]()) { keys, op in
      if case .attach(let id, let key, _) = op { keys[id] = key }
    }
    for op in ops {
      guard case .create(let id, let windowId) = op else { continue }
      #if SOLARA_PROBES
      let timing = NewTabMainThreadTiming.begin("pool.make", windowId: windowId, tabId: id)
      #endif
      let madePage = make(id, windowId)
      #if SOLARA_PROBES
      NewTabMainThreadTiming.end(timing)
      #endif
      guard let page = madePage else { continue }
      pages[id] = page
      identities[id] = identity(of: id)
      made.insert(id)
      let frame = initialContainer(initialKeys[id], windowId: windowId)?.bounds
      park(page.view, in: windowId, initial: true, initialFrame: frame)
    }
    let prepared = prepareTransferSuccessors(ops)
    _ = rehost(excluding: prepared)
    let holding = holds(ops).filter { !prepared.contains($0.value.id) }
    for op in ops {
      switch op {
      case .attach(let id, _, let adopt):
        if adopt { notShown(id) }
        endHold(id, settle: false)
      case .drop(let id): endHold(id, settle: false)
      default: break
      }
    }
    for op in ops {
      if case .visible(let id, false) = op {
        pages[id]?.setShown(false)
        notShown(id)
      }
    }
    for op in ops {
      switch op {
      case .drop(let id):
        inFlight[id] = nil
        previouslyShown.remove(id)
        identities[id] = nil
        notShown(id)
        guard let page = pages.removeValue(forKey: id) else { continue }
        page.retire()
      case .create: break
      case .attach(let id, let key, _):
        guard !prepared.contains(id), let view = pages[id]?.view, let container = slots.container(for: key) else { continue }
        attach(view, to: container, tabId: id)
      case .behind(let id, let key, _):
        guard holding[id] == nil, let view = pages[id]?.view, let container = slots.container(for: key) else { continue }
        move(view, into: container, below: true)
      case .hide(let id, let windowId, _):
        guard holding[id] == nil, let view = pages[id]?.view else { continue }
        park(view, in: windowId)
      case .visible(let id, let on):
        if on, !prepared.contains(id), let page = pages[id] {
          page.setShown(true)
          let key = initialKeys[id]
          let transfer = key.map { ops.contains(.attach(id, $0, adopt: true)) } ?? false
          let covered = key.map { newTabHolds[$0.windowId]?.target == id } == true || holding.values.contains { $0.id == id } || held.values.contains { $0.over == id }
          watchFirstFrame(id, replacing: key, heldOver: covered, transfer: transfer)
        }
      }
    }
    var applied = TabViewPlan.apply(ops, to: places, visible: shown)
    for op in ops {
      if case .create(let id, _) = op, !made.contains(id) {
        applied.current[id] = nil
        applied.visible[id] = nil
      }
    }
    places = applied.current
    shown = applied.visible
    endStaleHolds()
    for (id, entry) in held where waits[entry.over] == nil { endHold(id, settle: true) }
    for (id, next) in holding.sorted(by: { $0.key < $1.key }) {
      guard let page = pages[id], let key = next.key else { continue }
      if shown[next.id] == true && !ops.contains(.visible(next.id, true)) {
        watchFirstFrame(next.id, heldOver: true, transfer: true)
      }
      startHold(id, page: page, over: next.id, key: key)
    }
    focusReplaced()
    onPlaced?(places.mapValues(Self.describe))
  }

  private func prepareTransferSuccessors(_ ops: [TabViewOp]) -> Set<String> {
    var incoming: [TabSlotKey: String] = [:]
    for op in ops {
      if case .attach(let id, let key, _) = op { incoming[key] = id }
    }
    var prepared: Set<String> = []
    for op in ops {
      let outgoing: String
      switch op {
      case .attach(let id, _, true), .hide(let id, _, true), .behind(let id, _, true): outgoing = id
      default: continue
      }
      guard case .slot(let key)? = places[outgoing], case .card = key, nativePlacement(key.windowId),
        let next = incoming[key], next != outgoing, sameProfile(outgoing, next),
        shown[next] == true || ops.contains(.visible(next, true)),
        places[next].map({ TabViewPlan.windowOf($0) == key.windowId }) ?? true,
        let page = pages[next], let leaving = pages[outgoing], let container = slots.container(for: key),
        container.window != nil, leaving.view.superview === container else { continue }
      move(page.view, into: container, below: true)
      page.prepareToShow()
      watchFirstFrame(next)
      prepared.insert(next)
    }
    return prepared
  }

  private func holds(_ ops: [TabViewOp]) -> [String: (id: String, key: TabSlotKey?)] {
    var incoming: [TabSlotKey: String] = [:]
    for op in ops {
      if case .attach(let id, let key, _) = op, case .card = key { incoming[key] = id }
    }
    guard !incoming.isEmpty else { return [:] }
    var out: [String: (id: String, key: TabSlotKey?)] = [:]
    for op in ops {
      let id: String
      switch op {
      case .hide(let leaving, _, _), .behind(let leaving, _, _): id = leaving
      default: continue
      }
      guard case .slot(let key)? = places[id], let next = incoming[key], next != id, drawnSinceShown.contains(id), sameProfile(id, next),
        let page = pages[id], page.holdsUntilDrawn, let container = slots.container(for: key), page.view.superview === container,
        page.view.window != nil else { continue }
      out[id] = (next, key)
    }
    return out
  }

  private func sameProfile(_ a: String, _ b: String) -> Bool {
    let profiles = Dictionary(wanted.map { ($0.tabId, $0.profileId) }, uniquingKeysWith: { first, _ in first })
    return profiles[a] == profiles[b]
  }

  private func watchFirstFrame(_ id: String, replacing key: TabSlotKey? = nil, heldOver: Bool = false, transfer: Bool = false) {
    notShown(id)
    guard let page = pages[id], page.holdsUntilDrawn else { return }
    let returning = !previouslyShown.insert(id).inserted && !transfer && shown[id] != true
    let immediate = returning && !heldOver && key.map { places.values.contains(.slot($0)) } == true
    let wait = FrameWait(start: now(), grace: heldOver || (returning && !immediate), allowsFill: !transfer)
    waits[id] = wait
    if immediate { page.setWaitingForFrame(true) }
    arm(id, wait)
    askForFrame(id, wait)
  }

  private func arm(_ id: String, _ wait: FrameWait) {
    wait.timer?.invalidate()
    let next = min(wait.deadline, wait.coverAt ?? .infinity, wait.retryAt ?? .infinity)
    let delay = max(0, next - now())
    let timer = Timer(fire: Date(timeIntervalSinceNow: delay), interval: 0, repeats: false) { [weak self, weak wait] _ in
      MainActor.assumeIsolated {
        guard let self, let wait, self.waits[id] === wait else { return }
        let time = self.now()
        if time >= wait.deadline {
          self.notShown(id)
          self.releaseHolds(over: id)
          return
        }
        if let cover = wait.coverAt, time >= cover {
          self.coverIfPending(id)
          self.releaseHolds(over: id)
        }
        let retry = wait.retryAt.map { time >= $0 } ?? false
        if retry { wait.retryAt = nil }
        self.arm(id, wait)
        if retry { self.askForFrame(id, wait) }
      }
    }
    wait.timer = timer
    scheduleTimer(timer, delay)
  }

  private func askForFrame(_ id: String, _ wait: FrameWait) {
    guard let page = pages[id], inFlight[id] == nil else { return }
    inFlight[id] = wait
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("firstDraw", id)
    #endif
    let container = page.view.superview
    let window = page.view.window
    let newTabWindow = newTabHolds.first { $0.value.target == id }?.key
    page.whenDrawn(returningFromNewTabIn: newTabWindow) { [weak self, weak wait, weak container, weak window] drawn in
      #if DEBUG || SOLARA_PERF_TRACE
      LayoutTrace.end(trace)
      #endif
      guard let self, let wait, self.inFlight[id] === wait else { return }
      self.inFlight[id] = nil
      guard let pending = self.waits[id] else { return }
      guard pending === wait else { return self.askForFrame(id, pending) }
      let view = self.pages[id]?.view
      let current = drawn && view?.superview === container && view?.window === window
      if !current && self.now() < wait.deadline {
        wait.retryAt = self.now() + 0.1
        self.arm(id, wait)
        return
      }
      self.notShown(id)
      if let windowId = newTabWindow,
        !self.wanted.contains(where: { $0.tabId == id && $0.windowId == windowId && $0.shown == .card }) {
        self.setNeedsReconcile()
        return
      }
      if current { self.drawnSinceShown.insert(id) }
      self.releaseHolds(over: id)
    }
  }

  private func releaseHolds(over next: String) {
    for (windowId, hold) in newTabHolds where hold.target == next { releaseNewTab(in: windowId) }
    for (id, entry) in held where entry.over == next { endHold(id, settle: true) }
  }

  private func coverIfPending(_ id: String) {
    guard let wait = waits[id], wait.coverAt != nil, now() < wait.deadline else { return }
    wait.coverAt = nil
    if wait.allowsFill { pages[id]?.setWaitingForFrame(true) }
  }

  private func notShown(_ id: String) {
    if let wait = waits.removeValue(forKey: id) {
      wait.timer?.invalidate()
      wait.timer = nil
    }
    pages[id]?.setWaitingForFrame(false)
    drawnSinceShown.remove(id)
  }

  private func endStaleHolds() {
    for (id, entry) in held.sorted(by: { $0.key < $1.key }) {
      let target = wanted.first { $0.tabId == entry.over }
      if let target, TabViewPlan.slot(for: target, in: slots.keys) == entry.key,
        places[entry.over].map({ $0 == .slot(entry.key) }) ?? true,
        sameProfile(id, entry.over), let slot = slots.container(for: entry.key),
        entry.page.view.superview === slot, slot.window != nil { continue }
      endHold(id, settle: true)
    }
  }

  private func startHold(_ id: String, page: TabPoolPage, over next: String, key: TabSlotKey) {
    guard waits[next] != nil, let incoming = pages[next], let container = incoming.view.superview, incoming.view.window != nil else { return settle(id) }
    for (other, entry) in held.sorted(by: { $0.key < $1.key }) where entry.page.view.superview === container { endHold(other, settle: true) }
    held[id] = (page, next, key)
    let window = page.view.window
    let responder = window?.firstResponder as? NSView
    let hadFocus = responder.map { $0 === page.view || $0.isDescendant(of: page.view) } ?? false
    container.addSubview(page.view, positioned: .above, relativeTo: incoming.view)
    page.view.frame = container.bounds
    page.hold(true)
    if hadFocus, let window {
      window.makeFirstResponder(nil)
      schedule { [weak self, weak window] in
        guard let self, let window, window.firstResponder === window else { return }
        self.focusShownPage(in: key, window: window)
      }
    }
    watchInput()
  }

  private func watchInput() {
    if held.isEmpty && dropping == nil {
      if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
      inputMonitor = nil
      return
    }
    guard inputMonitor == nil else { return }
    inputMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.heldInputEvents) { [weak self] event in
      let type = event.type, windowNumber = event.windowNumber, point = event.locationInWindow
      let phase = type == .scrollWheel ? event.phase : [], momentum = type == .scrollWheel ? event.momentumPhase : []
      let swallow = MainActor.assumeIsolated {
        self?.inputArrived(type, window: NSApp.window(withWindowNumber: windowNumber), at: point, phase: phase, momentum: momentum) ?? false
      }
      return swallow ? nil : event
    }
  }

  func inputArrived(_ type: NSEvent.EventType, window: NSWindow?, at point: NSPoint, phase: NSEvent.Phase = [], momentum: NSEvent.Phase = []) -> Bool {
    if dropping != nil, droppingWindow == nil || droppingWindow !== window || window?.windowNumber != droppingWindowNumber { stopDropping() }
    guard let window else { return false }
    if let dropping {
      switch dropping {
      case .mouse where Self.gestureMoves.contains(type):
        return true
      case .mouse where Self.gestureEnds.contains(type):
        stopDropping()
        return true
      case .scroll where type == .scrollWheel && !phase.contains(.began) && !phase.contains(.mayBegin) && !(phase.isEmpty && momentum.isEmpty):
        if momentum.contains(.ended) || momentum.contains(.cancelled) || (momentum.isEmpty && phase.contains(.cancelled)) { stopDropping() }
        return true
      default:
        stopDropping()
      }
    }
    let starts = Self.gestureStarts.contains(type) || (type == .scrollWheel && (phase.contains(.began) || phase.contains(.mayBegin) || (phase.isEmpty && momentum.isEmpty)))
    let ends = !Self.gestureMoves.contains(type) && !Self.gestureEnds.contains(type)
    var swallow = false
    for (id, entry) in held.sorted(by: { $0.key < $1.key }) where entry.page.view.window === window {
      guard ends else { continue }
      if starts, let container = entry.page.view.superview, let content = window.contentView,
        let hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point), hit.isDescendant(of: container) {
        swallow = true
      }
      coverIfPending(entry.over)
      endHold(id, settle: true)
    }
    if swallow, type == .scrollWheel, !phase.isEmpty {
      startDropping(.scroll, in: window)
    } else if swallow, Self.gestureStarts.contains(type) {
      startDropping(.mouse, in: window)
    }
    watchInput()
    return swallow
  }

  private func focusShownPage(in key: TabSlotKey, window: NSWindow) {
    guard let id = places.filter({ $0.value == .slot(key) }).keys.sorted().first, let page = pages[id], page.view.window === window,
      !page.view.isHiddenOrHasHiddenAncestor else { return }
    page.focus()
  }

  private func startDropping(_ gesture: DroppedGesture, in window: NSWindow) {
    stopDropping()
    dropping = gesture
    droppingWindow = window
    droppingWindowNumber = window.windowNumber
    droppingGeneration += 1
    let generation = droppingGeneration
    after(Self.droppingLimit) { [weak self] in
      guard let self, self.dropping != nil, self.droppingGeneration == generation else { return }
      self.stopDropping()
    }
    droppingObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { [weak self] _ in
      MainActor.assumeIsolated { self?.stopDropping() }
    }
  }

  private func stopDropping() {
    if let droppingObserver { NotificationCenter.default.removeObserver(droppingObserver) }
    droppingObserver = nil
    dropping = nil
    droppingWindow = nil
    watchInput()
  }

  private func endHold(_ id: String, settle shouldSettle: Bool) {
    guard let entry = held.removeValue(forKey: id) else { return }
    entry.page.hold(false)
    if shouldSettle { settle(id) }
    watchInput()
  }

  private func settle(_ id: String) {
    guard let view = pages[id]?.view, let place = places[id] else { return }
    switch place {
    case .hidden(let windowId): park(view, in: windowId)
    case .behind(let key): if let container = slots.container(for: key) { move(view, into: container, below: true) }
    case .slot(let key): if let container = slots.container(for: key) { move(view, into: container, below: false) }
    }
  }

  private func focusReplaced() {
    let ids = refocus
    refocus = []
    for id in ids.sorted() {
      guard let page = pages[id], page.view.window != nil, !page.view.isHiddenOrHasHiddenAncestor else { continue }
      page.focus()
    }
  }

  private func retireChangedIdentities() -> Bool {
    var replaced = false
    for entry in wanted where !entry.identity.isEmpty {
      guard pages[entry.tabId] != nil else { continue }
      guard let had = identities[entry.tabId], !had.isEmpty else {
        identities[entry.tabId] = entry.identity
        continue
      }
      guard had != entry.identity, let page = pages[entry.tabId] else { continue }
      endHold(entry.tabId, settle: false)
      notShown(entry.tabId)
      pages[entry.tabId] = nil
      let responder = page.view.window?.firstResponder as? NSView
      if let responder, responder === page.view || responder.isDescendant(of: page.view) { refocus.insert(entry.tabId) }
      inFlight[entry.tabId] = nil
      previouslyShown.remove(entry.tabId)
      identities[entry.tabId] = nil
      places[entry.tabId] = nil
      shown[entry.tabId] = nil
      page.setShown(false)
      onReplace?(entry.tabId)
      page.retire()
      replaced = true
    }
    return replaced
  }

  private func identity(of tabId: String) -> String {
    wanted.first { $0.tabId == tabId }?.identity ?? ""
  }

  private func rehost(excluding prepared: Set<String> = []) -> Bool {
    var moved = false
    for (id, place) in places.sorted(by: { $0.key < $1.key }) where held[id] == nil && !prepared.contains(id) {
      guard let view = pages[id]?.view else { continue }
      let container: NSView?
      switch place {
      case .slot(let key), .behind(let key): container = slots.container(for: key)
      case .hidden(let windowId):
        guard view.superview !== hidden(windowId) else { continue }
        park(view, in: windowId)
        moved = true
        continue
      }
      guard let container, view.superview !== container else { continue }
      if case .behind = place { move(view, into: container, below: true) } else { move(view, into: container, below: false) }
      moved = true
    }
    return moved
  }

  private func hidden(_ windowId: String) -> NSView {
    hiddenContainer(windowId) ?? keeper
  }

  private func initialContainer(_ key: TabSlotKey?, windowId: String) -> NSView? {
    guard nativePlacement(windowId), let key, let container = slots.container(for: key), container.window != nil,
      !container.bounds.isEmpty else { return nil }
    return container
  }

  private func attach(_ view: NSView, to container: NSView, tabId: String) {
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("paneAttach", tabId)
    defer { LayoutTrace.end(trace) }
    #endif
    let covered = held.values.contains { $0.over == tabId && $0.page.view.superview === container }
    move(view, into: container, below: covered)
  }

  private func park(_ view: NSView, in windowId: String, initial: Bool = false, initialFrame: NSRect? = nil) {
    let native = nativePlacement(windowId)
    move(view, into: hidden(windowId), below: false, preserveFrame: native && !initial,
      autoresizing: native ? [] : [.width, .height], initialFrame: native ? initialFrame : nil)
  }

  private func move(_ view: NSView, into container: NSView, below: Bool, preserveFrame: Bool = false,
    autoresizing: NSView.AutoresizingMask = [.width, .height], initialFrame: NSRect? = nil) {
    #if SOLARA_PROBES
    let timing = NewTabMainThreadTiming.begin("pool.move")
    defer { NewTabMainThreadTiming.end(timing) }
    #endif
    let window = view.window
    let responder = window?.firstResponder as? NSView
    let hadFocus = responder.map { $0 === view || $0.isDescendant(of: view) } ?? false
    let frame = initialFrame ?? (preserveFrame && !view.frame.isEmpty ? view.frame : container.bounds)
    view.autoresizingMask = autoresizing
    if view.frame != frame { view.frame = frame }
    let poolViews = Set(pages.values.map { ObjectIdentifier($0.view) })
    let topPage = below ? nil : container.subviews.last { $0 !== view && poolViews.contains(ObjectIdentifier($0)) }
    if let topPage {
      container.addSubview(view, positioned: .above, relativeTo: topPage)
    } else {
      container.addSubview(view, positioned: .below, relativeTo: nil)
    }
    if hadFocus, let responder, let now = view.window, now === window, now.firstResponder !== responder {
      now.makeFirstResponder(responder)
    }
  }

  static func describe(_ place: TabViewPlace) -> String {
    switch place {
    case .slot(.card): return "card"
    case .slot(.pane): return "pane"
    case .slot(.peek): return "peek"
    case .slot(.popup): return "popup"
    case .slot(.sidePanel): return "sidePanel"
    case .behind: return "behind"
    case .hidden: return "hidden"
    }
  }
}
