import AppKit
import SolaraModel

@MainActor
public final class TopStripView: NSView {
  public let windowId: String
  public let favicons = SidebarFavicons()
  public var onAction: (StripAction) -> Void = { _ in }
  public weak var dragBridge: StripDragBridge? {
    didSet { for page in pages.values { page.dragBridge = dragBridge } }
  }

  private var stopped = false
  private var pages: [String: StripPageView] = [:]
  private var state: BrowserState?
  private var host: StripHostState?
  private var order: [String] = []
  private var pagerPosition: Double?
  private var motion: ProfileMotion?
  private var warm: DispatchWorkItem?
  private var prefetched: String?
  private var stale = Set<String>()
  private var movingPages: [(slot: Int, view: StripPageView)] = []
  public var pendingScrollOffsets: [String: CGFloat] = [:]

  public var scrollOffsets: [String: CGFloat] {
    pendingScrollOffsets.merging(pages.mapValues(\.scrolledX)) { _, live in live }
  }
  private lazy var dropZone = StripDropZone(strip: self)
  public var takesDrops = true

  public override var isFlipped: Bool { true }

  public init(windowId: String) {
    self.windowId = windowId
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    NotificationCenter.default.addObserver(self, selector: #selector(heavyChanged), name: HeavyTabs.changed, object: nil)
  }

  required init?(coder: NSCoder) { fatalError() }

  @objc private func heavyChanged() {
    guard let state, let host else { return }
    update(state: state, host: host)
  }

  public override func hitTest(_ point: NSPoint) -> NSView? {
    alignForInput()
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { scheduleWarm() }
    if stopped || window == nil || !takesDrops {
      TabDragSession.unregister(dropZone)
    } else {
      TabDragSession.register(dropZone, windowId: windowId, priority: .insert)
    }
  }

  public func stop() {
    guard !stopped else { return }
    stopped = true
    warm?.cancel()
    endMotion()
    NotificationCenter.default.removeObserver(self)
    TabDragSession.unregister(dropZone)
    takesDrops = false
    onAction = { _ in }
    dragBridge = nil
    state = nil
    host = nil
    order = []
    for page in pages.values {
      page.stop()
      page.removeFromSuperview()
    }
    pages.removeAll()
    pendingScrollOffsets.removeAll()
  }

  public var current: StripPageView? { host.flatMap { pages[$0.profileId] } }

  public static let shown = Notification.Name("SolaraTopStripShown")
  private var shownKey: String?

  public func update(state: BrowserState, host: StripHostState) {
    guard !stopped else { return }
    let previous = order
    let selectionChanged = self.host?.profileId != host.profileId
    self.state = state
    self.host = host
    order = ProfilePagerSelection.pageOrder(profileId: host.profileId, profiles: SidebarPagerView.profileIDs(state: state, windowId: windowId), looks: host.pages)
    pagerPosition = ProfilePagerSelection.retainedPosition(pagerPosition, previous: previous, next: order, selectionChanged: selectionChanged)
    if order != previous { endMotion() }
    stale = Set(pages.keys)
    pendingScrollOffsets = pendingScrollOffsets.filter { order.contains($0.key) }
    for id in pages.keys where !order.contains(id) {
      pages[id]?.stop()
      pages[id]?.removeFromSuperview()
      pages[id] = nil
    }
    place(refresh: true)
    scheduleWarm()
    let key = current?.shownKey
    defer { shownKey = key }
    if shownKey != nil, key != shownKey, !isHiddenOrHasHiddenAncestor { NotificationCenter.default.post(name: Self.shown, object: self) }
  }

  public var presentedPosition: Double? { ProfileMotion.presented(order, pages) }

  public func move(_ next: ProfileMotion) {
    guard !stopped, order.count > 1 || (state?.profileOrder.count == 1 && state?.windows[windowId]?.incognito == false) else { return }
    guard next.moving else { return setPagerPosition(next.position) }
    pagerPosition = next.position
    motion = next
    if next.tracking, let warm { warm.cancel(); self.warm = nil }
    guard bounds.width > 0 else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    if next.tracking && !movingPages.isEmpty && movingPages.allSatisfy({ next.covers($0.slot) }) &&
      (movingPages.count == 2 || next.position <= 0 || next.position >= Double(order.count - 1)) {
      for (slot, page) in movingPages { next.move(page, slot: slot, width: page.frame.width) }
    } else {
      place(refresh: false)
    }
  }

  private(set) var aligning = false

  func alignForInput() {
    guard let motion, !aligning else { return }
    aligning = true
    defer { aligning = false }
    motion.align(movingPages)
  }

  private func endMotion() {
    for (_, page) in movingPages { ProfileMotion.reset(page) }
    movingPages = []
    motion = nil
  }

  public func setPagerPosition(_ position: Double) {
    guard !stopped else { return }
    let wasMoving = motion != nil
    endMotion()
    pagerPosition = position
    place(refresh: false)
    if wasMoving { current?.syncHover() }
    scheduleWarm()
  }

  public override func setFrameSize(_ newSize: NSSize) {
    let changed = newSize != frame.size
    super.setFrameSize(newSize)
    if changed { place(refresh: true) }
  }

  private var position: Double {
    let ids = order
    let home = Double(ids.firstIndex(of: host?.profileId ?? "") ?? 0)
    guard ids.count > 1 || motion != nil, let pagerPosition else { return home }
    return pagerPosition
  }

  private var flare: CGFloat { host?.floating == true ? 0 : StripMetrics.flare }

  private var neighbour: String? {
    guard order.count > 1, let host, let home = order.firstIndex(of: host.profileId) else { return nil }
    return order[home + 1 < order.count ? home + 1 : home - 1]
  }

  private func scheduleWarm() {
    guard motion?.tracking != true, warm == nil, let neighbour, window != nil, !isHiddenOrHasHiddenAncestor else { return }
    if let id = prefetched, id != neighbour {
      prefetched = nil
      if let page = pages[id], page.isHidden {
        pendingScrollOffsets[id] = page.scrolledX
        page.stop()
        page.removeFromSuperview()
        pages[id] = nil
        stale.remove(id)
      }
    }
    guard pages[neighbour] == nil else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      warm = nil
      guard motion?.tracking != true, !stopped, window != nil, !isHiddenOrHasHiddenAncestor,
        let neighbour = self.neighbour, pages[neighbour] == nil else { return }
      prefetched = neighbour
      place(refresh: false, warmId: neighbour)
    }
    warm = work
    DispatchQueue.main.asyncAfter(deadline: .now() + (motion == nil ? SidebarPagerView.warmDelay : 0.05), execute: work)
  }

  private func place(refresh: Bool, warmId: String? = nil) {
    guard let host, let state, bounds.width > 0 else { return }
    let ids = order
    let at = position
    let pageWidth = host.pageWidth > 0 ? CGFloat(host.pageWidth) : max(0, bounds.width - flare * 2)
    let width = pageWidth + flare * 2
    movingPages = []
    let adjacent = refresh ? neighbour : nil
    for (slot, id) in ids.enumerated() {
      let offset = (Double(slot) - at) * ProfileMotion.axis
      let shown = motion?.covers(slot) ?? (abs(offset) < 1 || ids.count == 1)
      if shown && id == prefetched { prefetched = nil }
      if !shown {
        if let page = pages[id], !page.isHidden {
          page.isHidden = true
          ProfileMotion.reset(page)
        }
        if id != warmId && !(id == adjacent && pages[id] != nil) { continue }
      }
      let page = page(id)
      let frame = NSRect(x: motion?.tracking == true ? page.frame.minX : (offset * width).rounded(), y: 0, width: width, height: bounds.height)
      let resized = page.frame.size != frame.size || page.pageWidth != pageWidth
      if page.frame != frame { page.frame = frame }
      page.pageWidth = pageWidth
      page.isHidden = !shown
      if refresh || resized || stale.contains(id) {
        stale.remove(id)
        let look = id == host.profileId ? host : host.pages?.first { $0.profileId == id }.map(host.page) ?? host
        page.update(state: state, host: look, current: id == host.profileId)
        if let offset = pendingScrollOffsets.removeValue(forKey: id) { page.restoreScrollOffset(offset) }
      }
      if let motion, shown {
        motion.move(page, slot: slot, width: width)
        movingPages.append((slot, page))
      }
    }
  }

  private func page(_ id: String) -> StripPageView {
    if let page = pages[id] { return page }
    let page = StripPageView(windowId: windowId, profileId: id, favicons: favicons)
    page.onAction = { [weak self] action in
      guard let self else { return }
      if case .newTab = action, id != host?.profileId { return }
      onAction(action)
    }
    page.dragBridge = dragBridge
    page.isHidden = true
    pages[id] = page
    addSubview(page)
    return page
  }
}
