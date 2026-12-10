import AppKit
import SolaraModel
import SolaraStore

@MainActor
public final class SidebarView: NSView {
  public let virtualizesRows: Bool
  public let windowId: String
  public let favicons: SidebarFavicons
  public var onAction: (SidebarAction) -> Void = { _ in }
  public private(set) var pageLayout = SidebarPageLayout()
  public var bottomBarHeight: CGFloat = 0 {
    didSet {
      if bottomBarHeight != oldValue { reconcile() }
    }
  }

  private var stopped = false
  var context: SidebarContext?
  private let fixed = SidebarLayer()
  private let edgeLine = CALayer()
  let clip = SidebarLayer()
  let scroll = NSScrollView()
  let bottomFade = CAGradientLayer()
  private var scrimForPlayer = false
  private let document = SidebarDocumentView()
  private var primarySyncMark: NSImageView?
  private let boxes = SidebarLayer()
  let rows = SidebarLayer()
  private let dock = SidebarLayer()
  private let pill = SidebarActivePill()
  private let panels = SidebarLayer()
  private var pillShown = false
  var views: [String: NSView] = [:]
  private var hoveredKey: String?
  private var hoveredGroup: String?
  private var tracking: NSTrackingArea?
  private var edgeShown = false
  private var clipShift: CGFloat = 0
  private var lastSize = NSSize.zero
  private var ownPlayer: SidebarPlayerStack?
  var sharedPlayer: SidebarSharedPlayer?
  private var player: SidebarPlayerStack? {
    guard let sharedPlayer else { return ownPlayer }
    return sharedPlayer.driver === self ? sharedPlayer.stack : nil
  }
  private var railShown = false
  private let reuse = SidebarRowReuse()
  private let viewportWatch = SidebarAuxiliaryViewportWatch()
  private var detachedFromWindow = false
  private var windowWasVisible = false
  private var windowSuppressed = false
  private var bindingKinds: [String: String] = [:]
  private var viewportSize = CGSize.zero
  private var placing = false
  private var pendingPlacement = false
  private var openingTabs = Set<String>()
  private var logicalElements: [String: SidebarLogicalElement] = [:]
  private var logicalItems: [String: SidebarItem] = [:]
  private var retirementPictures: [UUID: SidebarRetirementPicture] = [:]
  private var viewportLink: CADisplayLink?
  private var animationEnd: CFTimeInterval = 0
  private var displayOptionsObserver: NSObjectProtocol?


  public override var isFlipped: Bool { true }

  public init(windowId: String, favicons: SidebarFavicons = SidebarFavicons(), virtualizesRows: Bool = false) {
    self.virtualizesRows = virtualizesRows
    self.windowId = windowId
    self.favicons = favicons
    super.init(frame: .zero)
    wantsLayer = true
    edgeLine.actions = SurfaceLayer.noActions
    edgeLine.opacity = 0
    fixed.wantsLayer = true
    fixed.layer?.addSublayer(edgeLine)
    clip.wantsLayer = true
    clip.layer?.masksToBounds = true
    bottomFade.actions = SurfaceLayer.noActions
    bottomFade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor, NSColor.clear.cgColor]
    bottomFade.startPoint = CGPoint(x: 0.5, y: 0)
    bottomFade.endPoint = CGPoint(x: 0.5, y: 1)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.hasHorizontalScroller = false
    scroll.verticalScrollElasticity = .allowed
    scroll.horizontalScrollElasticity = .none
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentView.drawsBackground = false
    scroll.contentView.postsBoundsChangedNotifications = true
    scroll.documentView = document
    document.owner = self
    document.addSubview(boxes)
    document.addSubview(rows)
    clip.addSubview(scroll)
    addSubview(clip)
    addSubview(fixed)
    addSubview(dock)
    dock.wantsLayer = true
    pill.alphaValue = 0
    pill.onPress = { [weak self] in self?.revealActive() }
    addSubview(pill)
    addSubview(panels)
    NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    if virtualizesRows {
      for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification] {
        NotificationCenter.default.addObserver(self, selector: #selector(windowVisibilityChanged(_:)), name: name, object: nil)
      }
    }
    UnreadBadges.start()
    NotificationCenter.default.addObserver(self, selector: #selector(heavyChanged), name: UnreadBadges.changed, object: nil)
    DevPointer.observe(self, #selector(devPointer(_:)))
    NotificationCenter.default.addObserver(self, selector: #selector(coverChanged(_:)), name: WindowShellView.hoverCoverChanged, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(liveChanged), name: SidebarLiveFeed.changed, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(heavyChanged), name: HeavyTabs.changed, object: nil)
    displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.accessibilityDisplayChanged() }
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  public func stop() {
    guard !stopped else { return }
    stopped = true
    NotificationCenter.default.removeObserver(self)
    if let displayOptionsObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayOptionsObserver) }
    displayOptionsObserver = nil
    viewportWatch.stop()
    SidebarFolderPanelHost.hide(on: self)
    SidebarDragController.existing(self)?.stop()
    SidebarDragHub.controllers.removeObject(forKey: self)
    clearRealization()
    onAction = { _ in }
    onLayoutAnchorsChange = nil
    logicalElements.removeAll()
    logicalItems.removeAll()
    stopViewportLink()
    context = nil
    func stopAnimations(_ view: NSView) {
      view.layer?.removeAllAnimations()
      view.subviews.forEach(stopAnimations)
    }
    stopAnimations(self)
  }

  public var onLayoutAnchorsChange: (() -> Void)?

  public func update(state: BrowserState, host: SidebarHostState) {
    guard !stopped else { return }
    UnreadBadges.retain(tabIds: Set(state.tabs.keys))
    UnreadBadges.setEnabled(state.settings["showUnreadBadges"]?.bool != false)
    let next = SidebarContext(state: state, host: host, windowId: windowId, favicons: favicons, previous: context)
    next.virtualizesRows = virtualizesRows
    next.send = { [weak self] action in self?.onAction(action) }
    let previous = context
    openingTabs = NewTabOpening.settled(previous?.state, state)
    let moved = previous != nil && previous?.activeId != next.activeId
    if moved, let window { TabNumberHintFeed.shared.cancelOnSelection(in: window) }
    context = next
    SidebarFolderPanelHost.refreshHints(on: self)
    let rowsBefore = pageLayout.items
    let resting = motion
    if let previous, SidebarMotion.folding(previous.state, next.state, windowId: windowId) { motion = .fold }
    reconcile(animated: previous != nil && canAnimate && SidebarDragController.existing(self)?.suppressesMotion != true)
    motion = resting
    if let previous { revealChanges(from: previous, to: next) }
    if moved && !isHiddenOrHasHiddenAncestor { NotificationCenter.default.post(name: Self.selectionShown, object: self) }
    if previous != nil && !isHiddenOrHasHiddenAncestor && Self.rowsDiffer(rowsBefore, pageLayout.items) {
      NotificationCenter.default.post(name: Self.rowsShown, object: self)
    }
  }

  static func rowsDiffer(_ a: [SidebarItem], _ b: [SidebarItem]) -> Bool {
    guard a.count == b.count else { return true }
    for (x, y) in zip(a, b) where x.kind != y.kind || x.section != y.section || x.region != y.region { return true }
    return false
  }

  private func revealChanges(from previous: SidebarContext, to next: SidebarContext) {
    let active = next.activeId
    let before = previous.activeId
    var target: String?
    if let active, active != before, !closedAway(before, previous.state, next.state) { target = active }
    if target == nil, let window = next.state.windows[windowId], let was = previous.state.windows[windowId], window.tabIds != was.tabIds {
      let had = Set(was.tabIds)
      target = window.tabIds.last { !had.contains($0) && next.state.tabs[$0]?.openerId != nil && $0 != active }
    }
    if target == nil, let active, NewTabOpening.settled(previous.state, next.state).contains(active) { target = active }
    if let target { reveal(target, next) }
  }

  private func closedAway(_ tabId: String?, _ before: BrowserState, _ after: BrowserState) -> Bool {
    guard let tabId else { return false }
    guard let tab = after.tabs[tabId] else { return true }
    return tab.unloaded == true && before.tabs[tabId]?.unloaded != true
  }

  private func scrollItem(_ tabId: String, _ context: SidebarContext) -> SidebarItem? {
    let shown = pageLayout.items.filter { $0.region == .scroll }
    if context.state.tabs[tabId]?.newTabPlaceholder == true { return shown.first { $0.kind == .newTab } }
    return shown.first { $0.kind == .tab(tabId) }
      ?? shown.first { if case .split(let id) = $0.kind { context.query.holdsTab("s:\(id)", tabId) } else { false } }
      ?? shown.last { if case .groupHeader(let id) = $0.kind { context.query.holdsTab("g:\(id)", tabId) } else { false } }
  }

  private func revealActive() {
    guard let context, let active = context.activeId else { return }
    reveal(active, context)
  }

  private func reveal(_ tabId: String, _ context: SidebarContext) {
    guard let item = scrollItem(tabId, context) else { return }
    let viewport = max(0, pageLayout.scrollBottom - pageLayout.scrollTop)
    let top = scroll.contentView.bounds.minY
    let y = item.frame.minY
    let pad = SidebarMetrics.glowRoom + SidebarMetrics.edgeInset
    var to: CGFloat
    if y - top < SidebarMetrics.glowRoom {
      to = max(0, y - pad)
    } else if item.frame.maxY - top > viewport - 8 {
      to = item.frame.maxY - viewport + 8
    } else {
      return
    }
    to = min(to, max(0, document.frame.height - scroll.frame.height))
    guard abs(to - top) > 0.5 else { return }
    scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: to))
    scroll.reflectScrolledClipView(scroll.contentView)
  }

  public static let selectionShown = Notification.Name("SolaraSidebarSelectionShown")
  public static let rowsShown = Notification.Name("SolaraSidebarRowsShown")

  public func updateHost(_ host: SidebarHostState) {
    guard let context else { return }
    update(state: context.state, host: host)
  }

  public func frameOf(_ key: String) -> NSRect? {
    guard let view = [key, "t:\(key)", "tile:\(key)", "gh:\(key)", "folder:\(key)"].lazy.compactMap({ self.views[$0] }).first else { return nil }
    if view.superview == nil || view.isHidden { return nil }
    return view.convert(view.bounds, to: self)
  }

  public override func isAccessibilityElement() -> Bool { false }

  public override func accessibilityChildren() -> [Any]? {
    guard virtualizesRows else { return super.accessibilityChildren() }
    let keys = pageLayout.items.flatMap { item -> [String] in
      switch item.kind {
      case .divider:
        return (context?.host.tidy == true ? ["divider|tidy"] : []) + (context?.host.clear == true ? ["divider|clear"] : [])
      case .upsell: return ["upsell|once", "upsell|daily", "upsell|dismiss", "upsell|dontAskAgain"]
      default: return logicalLabel(item.key) != nil ? [item.key] : []
      }
    }
    let children = keys.map { key -> SidebarLogicalElement in
      if let element = logicalElements[key] { return element }
      let element = SidebarLogicalElement(owner: self, key: key)
      logicalElements[key] = element
      return element
    }
    var chrome: [NSView] = [panels]
    if let primarySyncMark, !primarySyncMark.isHidden { chrome.append(primarySyncMark) }
    if pillShown && !pill.isHidden { chrome.append(pill) }
    if let ownPlayer, !ownPlayer.isHidden { chrome.append(ownPlayer) }
    return children + chrome
  }

  private func logicalBase(_ key: String) -> String {
    if key.hasPrefix("divider|") { return "divider" }
    if key.hasPrefix("upsell|") { return "upsell" }
    return key
  }

  func logicalValue(_ key: String) -> Bool? {
    guard let context, key == "newTab" else { return nil }
    return context.newTabSelected
  }

  func logicalLabel(_ key: String) -> String? {
    guard let context, let item = logicalItems[logicalBase(key)] else { return nil }
    switch key {
    case "divider|tidy": return context.host.tidy ? "Tidy pinned tabs" : nil
    case "divider|clear": return context.host.clear ? "Clear unpinned tabs" : nil
    case "upsell|once": return "Clean Up Once"
    case "upsell|daily": return "Clean Up Daily"
    case "upsell|dismiss": return "Not Now"
    case "upsell|dontAskAgain": return "Don't Ask Again"
    default: break
    }
    switch item.kind {
    case .tab(let id), .tile(let id):
      guard let tab = context.state.tabs[id] else { return nil }
      let title = context.unreadLabel(tab)
      return TabIconSpec.engineName(context.host.engines[id]).map { "\(title), Opens in \($0)" } ?? title
    case .folder(let id):
      return context.query.folderMembers(windowId: windowId, id).lazy.compactMap { context.state.tabs[$0]?.tileFolder?.name }.first ?? "Folder"
    case .split(let id): return context.query.splitPanes(id).compactMap { context.state.tabs[$0].map(context.title) }.joined(separator: ", ")
    case .groupHeader(let id): return context.query.groupLabel(id)
    case .newTab: return "New Tab"
    case .live(let key):
      if let header = context.live?.header(key) { return header.folder.name }
      guard let row = context.live?.row(key) else { return nil }
      switch row.kind {
      case .item(let spec): return spec.item.title
      case .stack(_, _, let repo, let count, _): return "\(repo) stack, \(count) items"
      case .section(let text): return text
      case .more(_, _, let count): return "Show \(count) More"
      case .note(let note): return note.text
      case .footer(_, let count, _): return "\(count) Completed"
      case .completed(_, let done): return done.item.title
      case .stray: return nil
      }
    default: return nil
    }
  }

  func logicalAccessibilityFrame(_ key: String) -> CGRect {
    guard let item = logicalItems[logicalBase(key)], let window else { return .zero }
    return window.convertToScreen(convert(modelFrame(item), to: nil))
  }

  @discardableResult
  func revealLogical(_ key: String) -> Bool {
    guard let item = logicalItems[logicalBase(key)] else { return false }
    if item.region == .scroll {
      let height = max(0, pageLayout.scrollBottom - pageLayout.scrollTop)
      let top = scroll.contentView.bounds.minY
      let next = item.frame.minY < top ? item.frame.minY : item.frame.maxY > top + height ? item.frame.maxY - height : top
      let limit = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
      scroll.contentView.setBoundsOrigin(CGPoint(x: 0, y: max(0, min(limit, next))))
      scroll.reflectScrolledClipView(scroll.contentView)
    }
    reconcileViewport()
    return views[logicalBase(key)] != nil
  }

  func performLogicalAction(_ key: String, action: String) -> Bool {
    guard !stopped, virtualizesRows, logicalLabel(key) != nil, revealLogical(key), let row = views[logicalBase(key)] as? SidebarRowView else { return false }
    if action == "press" {
      switch key {
      case "divider|tidy": context?.send(.tidy); return true
      case "divider|clear": context?.send(.clear); return true
      case "upsell|once": context?.send(.cleanUp(.once)); return true
      case "upsell|daily": context?.send(.cleanUp(.daily)); return true
      case "upsell|dismiss": context?.send(.cleanUp(.dismiss)); return true
      case "upsell|dontAskAgain": context?.send(.cleanUp(.dontAskAgain)); return true
      default: break
      }
    }
    switch action {
    case "press": row.click(SidebarClickMods([]), count: 1)
    case "menu": row.contextMenu()
    case "focus", "reveal", "scroll": break
    default: return false
    }
    return true
  }

  public var hoverKey: String? { hoveredKey }

  public func motionSample() -> [[String: Any]] {
    let folds: [[String: Any]] = boxes.subviews.compactMap { view in
      guard let box = view as? SidebarFoldingBox else { return nil }
      let key = (box as? GroupBoxView)?.item?.key ?? (box as? SidebarRowView)?.item?.key ?? ""
      return ["key": key, "y": box.frame.minY, "height": box.shownHeight, "box": true]
    }
    return folds + rows.subviews.compactMap { view in
      guard let row = view as? SidebarRowView, let key = row.item?.key, let layer = row.layer else { return nil }
      let shown = layer.presentation() ?? layer
      return ["key": key, "y": row.frame.minY, "shownY": shown.frame.minY, "alpha": Double(shown.opacity), "retired": row.retired,
              "clip": (shown.mask?.presentation() ?? shown.mask).map { Double($0.frame.minY) } ?? NSNull()]
    }
  }

  #if SOLARA_PROBES
  public func probeScroll(to y: CGFloat) {
    let height = scroll.contentView.bounds.height
    let limit = max(0, (scroll.documentView?.frame.height ?? 0) - height)
    scroll.contentView.setBoundsOrigin(CGPoint(x: 0, y: max(0, min(limit, y))))
    scroll.reflectScrolledClipView(scroll.contentView)
    scrolled()
  }

  public func probeReveal(key: String) -> Bool { revealLogical(key) }

  public func probeAccessibility(key: String, action: String) -> Bool {
    _ = accessibilityChildren()
    guard let element = logicalElements[key] else { return false }
    switch action {
    case "press": return element.accessibilityPerformPress()
    case "menu": return element.accessibilityPerformShowMenu()
    case "focus": element.setAccessibilityFocused(true); return views[logicalBase(key)] != nil
    case "reveal", "scroll": return revealLogical(key)
    default: return false
    }
  }

  public func probeRealization() -> [String: Any] {
    func rect(_ value: CGRect) -> [CGFloat] { [value.minX, value.minY, value.width, value.height] }
    let logical: [[String: Any]] = pageLayout.items.map { item in
      ["key": item.key, "kind": SidebarRowReuse.kind(item.kind, rail: railShown), "region": String(describing: item.region),
        "frame": rect(modelFrame(item)), "clip": rect(regionClip(item)), "presentation": presentationFrame(item).map(rect) as Any? ?? NSNull()]
    }
    var bound: [[String: Any]] = pageLayout.items.compactMap { item in
      guard let view = views[item.key] else { return nil }
      let id = (view as? SidebarRowView)?.allocationId ?? (view as? GroupBoxView)?.allocationId ?? String(describing: ObjectIdentifier(view))
      let selected: Bool
      let active: Bool
      if case .tab(let tabId) = item.kind {
        active = context?.activeId == tabId
        selected = active || context?.flags.selection.contains(tabId) == true
      } else { active = false; selected = false }
      return ["key": item.key, "kind": SidebarRowReuse.kind(item.kind, rail: railShown), "allocationId": id,
        "token": SidebarViewBinding.token(view), "frame": rect(view.superview?.convert(view.frame, to: self) ?? .zero), "presentation": presentationFrame(item).map(rect) as Any? ?? NSNull(),
        "clip": rect(regionClip(item)), "retired": false, "picture": false, "label": (view as? SidebarRowView)?.accessibleTitle ?? view.accessibilityLabel() ?? "",
        "selected": selected, "active": active]
    }
    bound += retirementPictures.map { id, picture in
      let frame = picture.view.superview?.convert(picture.view.frame, to: self) ?? .zero
      return ["key": picture.item.key, "kind": SidebarRowReuse.kind(picture.item.kind, rail: railShown), "allocationId": id.uuidString,
        "token": 1, "frame": rect(frame), "presentation": rect(frame), "clip": rect(regionClip(picture.item)), "retired": true, "picture": true, "label": "", "selected": false, "active": false,
        "fadeRemaining": picture.expiresAt - CACurrentMediaTime()]
    }
    return ["enabled": virtualizesRows, "effectiveClip": rect(effectiveClip), "profileId": context?.host.profileId ?? "", "mode": railShown ? "rail" : "full",
      "logical": logical, "bound": bound, "reuse": reuse.highWater.keys.sorted().map { kind in ["kind": kind, "count": reuse.bins[kind]?.count ?? 0, "highWater": reuse.highWater[kind] ?? 0] as [String: Any] }]
  }

  public func probeUnreadBadges() -> [[String: Any]] {
    func badges(_ view: NSView) -> [UnreadBadgeView] {
      if let badge = view as? UnreadBadgeView { return [badge] }
      return view.subviews.flatMap(badges)
    }
    return views.keys.sorted().flatMap { key -> [[String: Any]] in
      guard let view = views[key] else { return [] }
      return badges(view).map { badge in
        let rect = badge.convert(badge.bounds, to: self)
        return ["key": key, "visible": !badge.isHiddenOrHasHiddenAncestor,
          "status": badge.status?.accessibilityLabel ?? "", "text": badge.label.stringValue,
          "frame": [rect.minX, rect.minY, rect.width, rect.height]]
      }
    }
  }

  public func probeHoverTargets() -> [String] {
    views.values.compactMap { $0 as? SidebarRowView }.filter { $0.window != nil && !$0.isHidden }.compactMap { $0.item?.key }.sorted()
  }

  public func probeHoverFrames() -> [[String: Any]] {
    var frames: [[String: Any]] = []
    for key in probeHoverTargets() {
      guard let row = views[key] as? SidebarRowView else { continue }
      let frame = row.frame
      frames.append(["id": key, "frame": [frame.minX, frame.minY, frame.width, frame.height]])
      for (index, view) in row.body.subviews.enumerated() where !view.isHidden {
        frames.append(["id": "\(key)/\(index)", "origin": [view.frame.minX, view.frame.minY]])
      }
    }
    return frames
  }

  public func probeHover(_ key: String, on: Bool) -> Bool {
    guard probeHoverTargets().contains(key), let row = views[key] as? SidebarRowView else { return false }
    row.hovered = on
    layoutSubtreeIfNeeded()
    return true
  }
  #endif

  public func hoverShifts() -> (hovered: Int, shifts: [String]) {
    let rows = views.values.compactMap { $0 as? SidebarRowView }.filter { $0.window != nil && !$0.isHidden }
    func placed() -> [String: CGRect] {
      var out: [String: CGRect] = [:]
      for row in rows {
        let key = row.item?.key ?? ""
        out[key] = row.frame
        for (i, view) in row.body.subviews.enumerated() where !view.isHidden {
          out["\(key)/\(i)"] = CGRect(origin: view.frame.origin, size: .zero)
        }
      }
      return out
    }
    var shifts: [String] = []
    for row in rows {
      let before = placed()
      row.hovered = true
      layoutSubtreeIfNeeded()
      let after = placed()
      row.hovered = false
      layoutSubtreeIfNeeded()
      for (key, frame) in before {
        guard let moved = after[key], moved != frame else { continue }
        shifts.append("hovering \(row.item?.key ?? ""): \(key) \(frame) -> \(moved)")
      }
    }
    return (rows.count, shifts)
  }

  public var panelLayer: NSView { panels }
  public var usesIconRail: Bool { windowShell?.fullScreenIconSidebar == true || SidebarRail.contains(width: Double(bounds.width)) }

  public override func setFrameSize(_ newSize: NSSize) {
    let changed = newSize != frame.size
    super.setFrameSize(newSize)
    if changed { needsLayout = true }
  }

  public override func layout() {
    super.layout()
    panels.frame = bounds
    if bounds.size != lastSize {
      lastSize = bounds.size
      reconcile()
    }
    onLayoutAnchorsChange?()
  }

  private var canAnimate: Bool {
    window != nil && !isHiddenOrHasHiddenAncestor && !pageLayout.items.isEmpty && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  }

  private func reconcile(animated: Bool = false) {
    guard let context, bounds.width > 0 else { return }
    guard !placing else { pendingPlacement = true; return }
    var input = SidebarLayoutInput(windowId: windowId, profileId: context.host.profileId, width: bounds.width, height: max(0, bounds.height - bottomBarHeight))
    input.bottomBarHeight = bottomBarHeight
    input.rail = usesIconRail
    if input.rail != railShown {
      SidebarDragController.existing(self)?.cancelForModeChange()
      setHover(nil, group: nil)
      sendHoverTarget()
      railShown = input.rail
      clearRealization()
      reuse.clear()
    }
    input.addressBar = context.host.addressBar
    input.newTabAtTop = context.host.newTabAtTop
    input.balanced = context.state.settings.bool("balancedTopApps")
    var entries = context.entries
    if let live = SidebarLiveFeed.shared.live {
      let blocks = SidebarLiveBlocks(live, state: context.state, windowId: windowId, profileId: context.host.profileId)
      input.live = blocks
      context.live = blocks
      entries.pinned = blocks.sequence(entries.pinned)
    }
    context.host.clear = context.showClear && !entries.list.isEmpty
    input.divided = context.host.tidy || context.host.clear
    input.incognitoBadge = context.host.addressBar && context.host.incognito
    let stacked = Self.players(context.host)
    input.playerHeight = stacked.isEmpty ? 0 : MediaStackGeometry.collapsedHeight(count: stacked.count) + SidebarPlayerView.gap
    if context.host.upsell != nil && context.state.settings.bool("suggestTabCleanUp") {
      input.upsellHeight = CleanUpUpsellView.height(width: bounds.width - SidebarMetrics.inset * 2, product: context.host.product ?? "Solara")
    }
    #if SOLARA_PROBES
    NativeWorkCounters.layoutApplications += 1
    #endif
    let next = SidebarLayout(query: context.query, input: input).layout(entries)
    pageLayout = next
    logicalItems = Dictionary(uniqueKeysWithValues: next.items.map { ($0.key, $0) })
    place(next, context, animated: animated)
  }

  private func place(_ layout: SidebarPageLayout, _ context: SidebarContext, animated: Bool) {
    guard !placing else { pendingPlacement = true; return }
    placing = true
    defer {
      placing = false
      if pendingPlacement {
        pendingPlacement = false
        reconcile()
      }
    }
    let width = bounds.width
    let inset = SidebarMetrics.inset
    fixed.frame = NSRect(x: 0, y: 0, width: width, height: layout.fixedHeight)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    edgeLine.frame = CGRect(x: 0, y: layout.lineY, width: width, height: SidebarMetrics.edgeLine)
    edgeLine.backgroundColor = context.palette.scrollEdge.cgColor
    CATransaction.commit()
    let scrollHeight = max(0, layout.listBottom - layout.scrollTop)
    let visibleHeight = max(0, layout.scrollBottom - layout.scrollTop)
    clip.frame = NSRect(x: 0, y: layout.scrollTop + clipShift, width: width, height: max(0, scrollHeight - clipShift))
    scroll.frame = NSRect(x: 0, y: -clipShift, width: width, height: scrollHeight)
    let underPlayer = layout.listBottom - layout.scrollBottom
    let docHeight = layout.contentHeight > visibleHeight ? layout.contentHeight + underPlayer : scrollHeight
    if document.frame.size != NSSize(width: width, height: docHeight) {
      document.frame = NSRect(x: 0, y: 0, width: width, height: docHeight)
    }
    boxes.frame = NSRect(x: inset, y: 0, width: width - inset * 2, height: docHeight)
    rows.frame = boxes.frame
    placePrimarySyncMark(layout, context)
    dock.frame = bounds
    let pillSize = SidebarActivePill.size
    pill.frame = NSRect(
      x: ((width - pillSize.width) / 2).rounded(), y: layout.scrollBottom - SidebarActivePill.gapAboveDock - pillSize.height,
      width: pillSize.width, height: pillSize.height)

    syncEdge()
    let logicalKeys = Set(layout.items.map(\.key))
    logicalElements = logicalElements.filter { logicalKeys.contains(logicalBase($0.key)) }
    let viewport = virtualizesRows ? effectiveClip : .zero
    let visible = virtualizesRows ? layout.items.filter { shouldRealize($0, in: viewport) } : layout.items
    let wanted = Set(visible.map(\.key))
    if virtualizesRows {
      let demand = Dictionary(grouping: visible, by: { SidebarRowReuse.kind($0.kind, rail: railShown) }).mapValues(\.count)
      let size = viewport.size
      reuse.demand(demand, shrinking: size.width < viewportSize.width || size.height < viewportSize.height)
      viewportSize = size
      for key in Array(views.keys) where !wanted.contains(key) {
        guard let view = views.removeValue(forKey: key) else { continue }
        if animated && !logicalKeys.contains(key) && (view.superview === rows || view.superview === boxes) {
          makeRetirementPicture(view)
        }
        recycle(view, key: key)
      }
      trimRetirementPictures()
    }
    var seen = Set<String>()
    var slides: [(view: NSView, to: NSRect)] = []
    var inserted: [NSRect] = []
    for item in visible {
      seen.insert(item.key)
      let parent = container(item)
      let known = views[item.key]
      let kind = SidebarRowReuse.kind(item.kind, rail: railShown)
      let view = known ?? (virtualizesRows ? reuse.take(kind) { make(item.kind) } : make(item.kind))
      bindingKinds[item.key] = kind
      views[item.key] = view
      let reparented = view.superview !== parent
      if reparented { parent.addSubview(view) }
      let slidesHere = animated && known != nil && !reparented && item.region == .scroll
      if view.frame != item.frame {
        if slidesHere && (view.frame.size == item.frame.size || parent === rows || parent === boxes) {
          slides.append((view, item.frame))
        } else {
          view.frame = item.frame
        }
      }
      if animated && known == nil && item.region == .scroll && parent === rows { inserted.append(item.frame) }
      if let row = view as? SidebarRowView {
        row.update(item, context)
        row.hovered = hoveredKey == item.key
        if animated, case .tab(let id) = item.kind, openingTabs.remove(id) != nil { NewTabOpening.apply(row, horizontal: false) }
      } else if let box = view as? GroupBoxView {
        box.update(item, context)
        box.show(hoveredGroup == groupId(item.kind), animated: false)
      }
    }
    for (key, view) in views where !seen.contains(key) {
      views[key] = nil
      if animated && (view.superview === rows || view.superview === boxes) { retire(view) } else { view.removeFromSuperview() }
    }
    if let hoveredKey, !seen.contains(hoveredKey) { self.hoveredKey = nil }
    if !slides.isEmpty {
      slide(slides, under: inserted)
      if virtualizesRows { runViewportLink(for: motion.slide) }
    }
    if virtualizesRows && !animated {
      let viewport = effectiveClip
      for item in visible where !shouldRealize(item, in: viewport) {
        guard let view = views.removeValue(forKey: item.key) else { continue }
        recycle(view, key: item.key)
      }
    }
    syncEdge()
    syncPill()
    if animated { syncPointer() }
    placePlayer(layout, context)
    SidebarDragController.placed(self)
  }

  var effectiveClip: CGRect {
    guard !stopped, !detachedFromWindow, !windowSuppressed, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0, window?.isMiniaturized != true else { return .zero }
    var result = bounds
    var ancestor = superview
    while let current = ancestor {
      if current.isHidden { return .zero }
      result = result.intersection(convert(current.bounds, from: current))
      if result.isNull || result.isEmpty { return .zero }
      ancestor = current.superview
    }
    return result
  }

  func container(_ item: SidebarItem) -> NSView {
    switch (item.region, item.kind) {
    case (.fixed, _): fixed
    case (.dock, _): dock
    case (_, .groupBox): boxes
    case (_, .live(let key)) where key.hasPrefix(SidebarLive.prefix): boxes
    default: rows
    }
  }

  func modelFrame(_ item: SidebarItem) -> CGRect { container(item).convert(item.frame, to: self) }

  func regionClip(_ item: SidebarItem) -> CGRect {
    regionClip(item, in: effectiveClip)
  }

  private func regionClip(_ item: SidebarItem, in viewport: CGRect) -> CGRect {
    guard !viewport.isEmpty else { return .zero }
    let region: CGRect
    switch item.region {
    case .scroll: region = clip.convert(clip.bounds, to: self)
    case .fixed: region = fixed.convert(fixed.bounds, to: self)
    case .dock: region = dock.convert(dock.bounds, to: self)
    }
    let intersection = viewport.intersection(region)
    return intersection.isNull ? .zero : intersection
  }

  func presentationRect(of view: NSView) -> CGRect? {
    guard let parent = view.superview else { return nil }
    let target = parent.convert(view.frame, to: self)
    guard let rowLayer = view.layer else { return target }
    let shown = rowLayer.presentation() ?? rowLayer
    let origin = CGPoint(x: rowLayer.position.x - rowLayer.bounds.width * rowLayer.anchorPoint.x,
      y: rowLayer.position.y - rowLayer.bounds.height * rowLayer.anchorPoint.y)
    let delta = CGPoint(x: shown.frame.minX - origin.x, y: shown.frame.minY - origin.y)
    return CGRect(x: target.minX + delta.x, y: target.minY + delta.y, width: shown.frame.width, height: shown.frame.height)
  }

  func presentationFrame(_ item: SidebarItem) -> CGRect? {
    views[item.key].flatMap { presentationRect(of: $0) }
  }

  private func shouldRealize(_ item: SidebarItem, in viewport: CGRect) -> Bool {
    let clip = regionClip(item, in: viewport)
    guard !clip.isEmpty else { return false }
    return modelFrame(item).intersects(clip) || presentationFrame(item)?.intersects(clip) == true
  }

  public func reconcileViewport() {
    guard virtualizesRows, let context, !stopped else { return }
    if effectiveClip.isEmpty { clearRealization(); return }
    place(pageLayout, context, animated: false)
    syncPointer()
  }

  private func recycle(_ view: NSView, key: String) {
    if hoveredKey == key {
      hoveredKey = nil
      sentTarget = nil
      onAction(.hover(kind: nil, id: nil))
    }
    let kind = bindingKinds.removeValue(forKey: key)
    if let row = view as? SidebarRowView { row.prepareForReuse() }
    else if let box = view as? GroupBoxView { box.prepareForReuse() }
    else { SidebarRowReuse.reset(view); view.removeFromSuperview() }
    if let kind { reuse.put(view, kind: kind) }
  }

  private func clearRealization() {
    for key in Array(views.keys) {
      if let view = views.removeValue(forKey: key) {
        if virtualizesRows { recycle(view, key: key) } else { view.removeFromSuperview() }
      }
    }
    bindingKinds.removeAll()
    reuse.clear()
    pill.clearBinding()
    pillShown = false
    for picture in retirementPictures.values { picture.view.removeFromSuperview() }
    retirementPictures.removeAll()
    hoveredKey = nil
    hoveredGroup = nil
    SidebarFolderPanelHost.hide(on: self)
    stopViewportLink()
  }

  private func makeRetirementPicture(_ view: NSView) {
    guard let item = (view as? SidebarRowView)?.item ?? (view as? GroupBoxView)?.item, let parent = view.superview else { return }
    (view as? SidebarRowView)?.retire()
    guard let frame = presentationRect(of: view) else { return }
    let visible = frame.intersection(regionClip(item))
    guard !visible.isNull, !visible.isEmpty, frame.width > 0, frame.height > 0 else { return }
    let source = CGRect(x: view.bounds.minX + (visible.minX - frame.minX) * view.bounds.width / frame.width,
      y: view.bounds.minY + (visible.minY - frame.minY) * view.bounds.height / frame.height,
      width: visible.width * view.bounds.width / frame.width, height: visible.height * view.bounds.height / frame.height)
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: source) else { return }
    view.cacheDisplay(in: source, to: bitmap)
    let image = NSImage(size: visible.size)
    image.addRepresentation(bitmap)
    let picture = NSImageView(frame: parent.convert(visible, from: self))
    picture.image = image
    picture.imageScaling = .scaleAxesIndependently
    picture.wantsLayer = true
    parent.addSubview(picture, positioned: .below, relativeTo: view)
    let id = UUID()
    retirementPictures[id] = SidebarRetirementPicture(view: picture, item: item, expiresAt: CACurrentMediaTime() + motion.fade)
    NSAnimationContext.runAnimationGroup { animation in
      animation.duration = motion.fade
      animation.timingFunction = motion.fadeCurve
      picture.animator().alphaValue = 0
    } completionHandler: { [weak self, weak picture] in
      MainActor.assumeIsolated {
        picture?.removeFromSuperview()
        self?.retirementPictures[id] = nil
      }
    }
    let expiry = Timer(timeInterval: motion.fade, repeats: false) { [weak self, weak picture] _ in
      MainActor.assumeIsolated {
        picture?.removeFromSuperview()
        self?.retirementPictures[id] = nil
      }
    }
    expiry.tolerance = 0
    RunLoop.main.add(expiry, forMode: .common)
    runViewportLink(for: motion.fade)
  }

  private func trimRetirementPictures() {
    let now = CACurrentMediaTime()
    for (id, picture) in retirementPictures {
      let frame = picture.view.superview?.convert(picture.view.frame, to: self) ?? .zero
      if now >= picture.expiresAt || !frame.intersects(regionClip(picture.item)) {
        picture.view.removeFromSuperview()
        retirementPictures[id] = nil
      }
    }
  }

  private func runViewportLink(for duration: TimeInterval) {
    animationEnd = max(animationEnd, CACurrentMediaTime() + duration)
    guard viewportLink == nil, window != nil else { return }
    let link = displayLink(target: self, selector: #selector(viewportTick(_:)))
    viewportLink = link
    #if SOLARA_PROBES
    NativeWorkCounters.link(link)
    #endif
    link.add(to: .main, forMode: .common)
  }

  @objc private func viewportTick(_ link: CADisplayLink) {
    reconcileViewport()
    if CACurrentMediaTime() >= animationEnd { stopViewportLink() }
  }

  private func stopViewportLink() {
    #if SOLARA_PROBES
    NativeWorkCounters.unlink(viewportLink)
    #endif
    viewportLink?.invalidate()
    viewportLink = nil
  }

  private func placePlayer(_ layout: SidebarPageLayout, _ context: SidebarContext) {
    if let sharedPlayer, sharedPlayer.driver !== self { return }
    let players = Self.players(context.host)
    guard let frame = layout.playerFrame, !players.isEmpty else {
      if let player, !player.isHidden, player.alphaValue > 0 { fadePlayer(player, shown: false) }
      return
    }
    let view = player ?? makePlayer()
    view.backdrop = SidebarPalette.parse(context.host.theme["windowTint"])
    view.place(resting: frame)
    view.update(players)
    if view.isHidden || view.alphaValue == 0 { fadePlayer(view, shown: true) }
  }

  private func makePlayer() -> SidebarPlayerStack {
    let made = SidebarPlayerStack()
    made.isHidden = true
    if let sharedPlayer {
      made.onScroll = { [weak sharedPlayer] event in sharedPlayer?.driver?.forwardScroll(event) }
      made.onAction = { [weak sharedPlayer] tabId, action in sharedPlayer?.driver?.onAction(.media(tabId: tabId, action: action)) }
      sharedPlayer.container.addSubview(made)
      sharedPlayer.stack = made
    } else {
      made.onScroll = { [weak self] event in self?.forwardScroll(event) }
      made.onAction = { [weak self] tabId, action in self?.onAction(.media(tabId: tabId, action: action)) }
      addSubview(made, positioned: .below, relativeTo: pill)
      ownPlayer = made
    }
    return made
  }

  #if DEBUG
  var playerFadesIn = 0
  var scrollsForwarded = 0
  #endif

  func forwardScroll(_ event: NSEvent) {
    #if DEBUG
    scrollsForwarded += 1
    #endif
    scroll.scrollWheel(with: event)
  }

  static func players(_ host: SidebarHostState) -> [MediaPlayerState] {
    host.stack ?? host.player.map { [$0] } ?? []
  }

  private func fadePlayer(_ view: SidebarPlayerStack, shown: Bool) {
    #if DEBUG
    if shown { playerFadesIn += 1 }
    #endif
    if shown {
      if view.isHidden { view.alphaValue = 0 }
      view.isHidden = false
    }
    NSAnimationContext.runAnimationGroup { animation in
      animation.duration = Self.fadeDuration
      animation.timingFunction = Self.fadeCurve
      view.animator().alphaValue = shown ? 1 : 0
    } completionHandler: { [weak self, weak view] in
      MainActor.assumeIsolated {
        guard let view, let self, self.player === view, self.pageLayout.playerFrame == nil, view.alphaValue == 0 else { return }
        view.isHidden = true
      }
    }
    view.coverageMoved()
  }

  static let slideDuration: TimeInterval = 0.14
  static let slideCurve = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
  static let fadeDuration: TimeInterval = 0.10
  static let fadeCurve = CAMediaTimingFunction(controlPoints: 0, 0, 0.58, 1)

  var motion = SidebarMotion.standard

  private func slide(_ moves: [(view: NSView, to: NSRect)], under inserted: [NSRect]) {
    let timing = self.motion
    NSAnimationContext.runAnimationGroup { motion in
      motion.duration = timing.slide
      motion.timingFunction = timing.slideCurve
      for (view, to) in moves {
        let from = view.frame
        if let box = view as? SidebarFoldingBox, from.size != to.size {
          box.fold(to: to, motion: timing)
          continue
        }
        view.animator().frame = to
        if to.minY > from.minY, let cover = inserted.first(where: { $0.minY <= from.minY + 0.5 && $0.maxY > from.minY + 0.5 }) {
          clipUnder(view, from: from, to: to, edge: cover.maxY)
        }
      }
    } completionHandler: { [weak self] in
      MainActor.assumeIsolated { self?.onLayoutAnchorsChange?() }
    }
  }

  private func clipUnder(_ view: NSView, from: NSRect, to: NSRect, edge: CGFloat) {
    guard let layer = view.layer else { return }
    let mask = CALayer()
    mask.backgroundColor = NSColor.black.cgColor
    mask.actions = SurfaceLayer.noActions
    let hiddenFrom = edge - from.minY
    let hiddenTo = min(0, edge - to.minY)
    let size = CGSize(width: to.width, height: to.height)
    func originY(_ hidden: CGFloat) -> CGFloat { view.isFlipped ? hidden : -hidden }
    mask.frame = CGRect(origin: CGPoint(x: 0, y: originY(hiddenTo)), size: size)
    layer.mask = mask
    let move = CABasicAnimation(keyPath: "position.y")
    move.fromValue = originY(hiddenFrom) + size.height / 2
    move.toValue = originY(hiddenTo) + size.height / 2
    move.duration = motion.slide
    move.timingFunction = motion.slideCurve
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak layer, weak mask] in
      if let layer, layer.mask === mask { layer.mask = nil }
    }
    mask.add(move, forKey: "clip")
    CATransaction.commit()
  }

  private func retire(_ view: NSView) {
    (view as? SidebarRowView)?.retire()
    view.superview?.addSubview(view, positioned: .below, relativeTo: nil)
    let timing = self.motion
    NSAnimationContext.runAnimationGroup { motion in
      motion.duration = timing.fade
      motion.timingFunction = timing.fadeCurve
      view.animator().alphaValue = 0
    } completionHandler: {
      MainActor.assumeIsolated { view.removeFromSuperview() }
    }
  }

  private func groupId(_ kind: SidebarItemKind) -> String? {
    if case .groupBox(let id) = kind { return id }
    return nil
  }

  private func make(_ kind: SidebarItemKind) -> NSView {
    if railShown, let rail = SidebarRail.make(kind) { return rail }
    return switch kind {
    case .tab: TabRowView()
    case .split: SplitRowView()
    case .groupHeader: GroupHeaderView()
    case .groupBox: GroupBoxView()
    case .newTab: NewTabRowView()
    case .divider: DividerRowView()
    case .tile, .folder: TileView()
    case .incognito: IncognitoBadgeView()
    case .upsell: CleanUpUpsellView()
    case .live(let key): SidebarLiveViews.make(key)
    }
  }

  @objc private func heavyChanged() {
    guard let context else { return }
    update(state: context.state, host: context.host)
  }

  private func accessibilityDisplayChanged() {
    heavyChanged()
  }

  @objc private func liveChanged() {
    guard let context else { return }
    motion = SidebarLiveFeed.shared.motion
    update(state: context.state, host: context.host)
    motion = .standard
  }

  private var scrolledTop: CGFloat = 0

  @objc private func scrolled() {
    let top = scroll.contentView.bounds.minY
    if top != scrolledTop {
      scrolledTop = top
      onAction(.scrolled)
    }
    syncEdge()
    if virtualizesRows { reconcileViewport() }
    syncPill()
    syncPointer()
    onLayoutAnchorsChange?()
  }

  private func placePrimarySyncMark(_ layout: SidebarPageLayout, _ context: SidebarContext) {
    guard let tooltip = context.host.primaryWindowSyncTooltip else {
      primarySyncMark?.isHidden = true
      return
    }
    let glyph: NSImageView
    if let primarySyncMark {
      glyph = primarySyncMark
    } else {
      glyph = NSImageView()
      glyph.image = NSImage(systemSymbolName: "icloud", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
      glyph.imageScaling = .scaleNone
      glyph.setAccessibilityElement(true)
      document.addSubview(glyph)
      primarySyncMark = glyph
    }
    let box = SidebarMetrics.syncGlyphBox
    let x = railShown ? (bounds.width - box) / 2 : bounds.width - SidebarMetrics.inset - SidebarMetrics.dividerLineInset - box
    let top = layout.openTabsTop - (railShown ? SidebarRail.listTop : box)
    let y = layout.item("divider").map { $0.frame.midY - box / 2 } ?? top
    glyph.frame = NSRect(x: x, y: y, width: box, height: box)
    glyph.contentTintColor = context.palette.textSecondary
    if glyph.toolTip != tooltip {
      glyph.toolTip = tooltip
      glyph.setAccessibilityLabel(tooltip)
    }
    glyph.isHidden = false
  }

  #if DEBUG
  public func debugPrimarySyncMark() -> [String: Any] {
    let glyph = primarySyncMark
    return [
      "visible": glyph.map { !$0.isHiddenOrHasHiddenAncestor && $0.image != nil } ?? false,
      "symbol": glyph?.image != nil ? "icloud" : "",
      "tooltip": glyph?.toolTip ?? "",
      "accessibilityLabel": glyph?.accessibilityLabel() ?? "",
      "mode": railShown ? "rail" : "full",
      "dark": context?.palette.dark ?? false,
      "divider": pageLayout.item("divider") != nil,
    ]
  }
  #endif

  private func syncPill() {
    let top = scroll.contentView.bounds.minY
    let viewport = max(0, pageLayout.scrollBottom - pageLayout.scrollTop)
    var shown = false
    if let context, (!virtualizesRows || pill.frame.intersects(effectiveClip)), let active = context.activeId, let tab = context.state.tabs[active], let item = scrollItem(active, context),
      viewport > 0, item.frame.maxY <= top || item.frame.minY >= top + viewport
    {
      shown = true
      pill.set(context.iconSpec(tab), title: context.title(tab), up: item.frame.maxY <= top, palette: context.palette, favicons: favicons)
    }
    if virtualizesRows && !shown { pill.clearBinding() }
    guard shown != pillShown else { return }
    pillShown = shown
    NSAnimationContext.runAnimationGroup { motion in
      motion.duration = 0.1
      motion.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94)
      pill.animator().alphaValue = shown ? 1 : 0
    }
  }

  private func fade(_ line: CALayer, shown: Bool, was: inout Bool) {
    guard shown != was else { return }
    was = shown
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = line.presentation()?.opacity ?? line.opacity
    fade.toValue = shown ? 1 : 0
    fade.duration = 0.1
    fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94)
    line.opacity = shown ? 1 : 0
    line.add(fade, forKey: "edge")
  }

  private func syncEdge() {
    let y = scroll.contentView.bounds.origin.y
    fade(edgeLine, shown: y > 0, was: &edgeShown)
    let shift = min(max(y, 0), 1) * SidebarMetrics.glowRoom
    if shift != clipShift {
      clipShift = shift
      let scrollHeight = max(0, pageLayout.listBottom - pageLayout.scrollTop)
      clip.frame = NSRect(x: 0, y: pageLayout.scrollTop + shift, width: bounds.width, height: max(0, scrollHeight - shift))
      scroll.frame = NSRect(x: 0, y: -shift, width: bounds.width, height: scrollHeight)
    }
    let clipHeight = clip.bounds.height
    let visibleEnd = min(clipHeight, pageLayout.scrollBottom - clip.frame.minY)
    let barHeight = railShown ? 0 : min(bottomBarHeight, bounds.height)
    let clearAt: CGFloat
    let opaqueTo: CGFloat
    let playerTop = railShown ? nil : pageLayout.playerFrame.map { $0.minY - clip.frame.minY }
    if let playerTop {
      clearAt = min(clipHeight, max(0, playerTop))
      opaqueTo = max(0, clearAt - SidebarMetrics.bottomFadeHeight)
    } else if barHeight > 0 {
      opaqueTo = min(clipHeight, max(0, bounds.height - barHeight - clip.frame.minY))
      clearAt = min(clipHeight, opaqueTo + barHeight / 2)
    } else {
      clearAt = min(clipHeight, visibleEnd + (visibleEnd < clipHeight ? SidebarMetrics.bottomFadeUnderPlayer : 0))
      opaqueTo = max(0, clearAt - SidebarMetrics.bottomFadeHeight)
    }
    let rowsBelow = clipHeight > 0 && clearAt > opaqueTo && document.frame.maxY > scroll.contentView.bounds.maxY + 0.5
    let scrimFollowsPlayer = playerTop != nil
    if rowsBelow {
      bottomFade.frame = clip.bounds
      let locations = [0, opaqueTo / clipHeight, clearAt / clipHeight, 1].map { NSNumber(value: Double($0)) }
      if scrimFollowsPlayer != scrimForPlayer, clip.layer?.mask === bottomFade, let from = bottomFade.presentation()?.locations ?? bottomFade.locations {
        let move = CABasicAnimation(keyPath: "locations")
        move.fromValue = from
        move.toValue = locations
        move.duration = Self.fadeDuration
        move.timingFunction = Self.fadeCurve
        bottomFade.add(move, forKey: "scrim")
      }
      bottomFade.locations = locations
      if clip.layer?.mask !== bottomFade { clip.layer?.mask = bottomFade }
    } else if clip.layer?.mask === bottomFade {
      clip.layer?.mask = nil
    }
    scrimForPlayer = scrimFollowsPlayer
  }

  public override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  public override func mouseEntered(with event: NSEvent) { point(event.locationInWindow) }
  public override func mouseMoved(with event: NSEvent) { point(event.locationInWindow) }
  public override func mouseExited(with event: NSEvent) { setHover(nil, group: nil) }

  public override func viewDidHide() {
    super.viewDidHide()
    setHover(nil, group: nil)
    if virtualizesRows {
      SidebarDragController.existing(self)?.cancelForModeChange()
      viewportWatch.stop()
      clearRealization()
    }
  }

  public override func viewDidUnhide() {
    super.viewDidUnhide()
    if virtualizesRows { watchViewport(); reconcileViewport() }
  }

  public override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    if virtualizesRows { watchViewport(); reconcileViewport() }
  }

  public override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    guard virtualizesRows else { return }
    if newWindow != nil { detachedFromWindow = false; windowSuppressed = false }
    else if window != nil { detachedFromWindow = true; viewportWatch.stop(); clearRealization() }
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if virtualizesRows { watchViewport(); reconcileViewport() }
  }

  private func watchViewport() {
    guard virtualizesRows, !stopped, !isHiddenOrHasHiddenAncestor, !detachedFromWindow else { viewportWatch.stop(); return }
    viewportWatch.watch(self) { [weak self] in
      guard let self, !self.stopped else { return }
      if self.bounds.size != self.lastSize {
        self.lastSize = self.bounds.size
        self.reconcile()
      } else { self.reconcileViewport() }
    }
  }

  @objc private func windowVisibilityChanged(_ notification: Notification) {
    guard virtualizesRows, let window, notification.object as AnyObject? === window else { return }
    if window.isVisible { windowWasVisible = true; windowSuppressed = window.isMiniaturized }
    else if windowWasVisible { windowSuppressed = true }
    if windowSuppressed {
      SidebarDragController.existing(self)?.cancelForModeChange()
      clearRealization()
    } else { reconcileViewport() }
    onLayoutAnchorsChange?()
  }

  private func syncPointer() {
    guard let window, !isHiddenOrHasHiddenAncestor else { return }
    let at = window.convertPoint(fromScreen: DevPointer.screenPoint(in: window))
    if bounds.contains(convert(at, from: nil)) { point(at) } else { setHover(nil, group: nil) }
  }

  @objc private func devPointer(_ note: Notification) {
    let inside = DevPointer.inside(self, note)
    guard let window, !isHiddenOrHasHiddenAncestor, let screen = (note.object as? NSValue)?.pointValue else { return }
    let at = window.convertPoint(fromScreen: screen)
    if inside { point(at) } else { setHover(nil, group: nil) }
  }

  @objc private func coverChanged(_ note: Notification) {
    guard let shell = note.object as? NSView, isDescendant(of: shell) else { return }
    syncPointer()
  }

  private func covered() -> Bool {
    var up = superview
    while let at = up, !(at is WindowShellView) { up = at.superview }
    guard let shell = up as? WindowShellView, let mine = shell.slot(containing: self) else { return false }
    return shell.pointerSlot != mine
  }

  private func point(_ windowPoint: NSPoint) {
    if FullScreenIslandCoverage.contains(windowPoint, in: window) || covered() { return setHover(nil, group: nil) }
    let row = rowAt(windowPoint)
    let groups = groupsAt(windowPoint)
    setHover(row, group: groups)
    row?.pointerMoved()
  }

  public func dragCarryTab(at windowPoint: NSPoint) -> String? {
    guard !stopped, !isHiddenOrHasHiddenAncestor, bounds.contains(convert(windowPoint, from: nil)),
      let context, let kind = rowAt(windowPoint)?.item?.kind else { return nil }
    let id: String?
    switch kind {
    case .tab(let tabId), .tile(let tabId): id = tabId
    case .split(let splitId):
      let panes = context.query.splitPanes(splitId)
      id = panes.first { $0 == context.activeId } ?? panes.first
    default: id = nil
    }
    return id == context.activeId ? nil : id
  }

  private func rowAt(_ windowPoint: NSPoint) -> SidebarRowView? {
    if bottomBarHeight > 0, convert(windowPoint, from: nil).y >= bounds.height - bottomBarHeight { return nil }
    if pillShown, pill.bounds.contains(pill.convert(windowPoint, from: nil)) { return nil }
    if panels.hitTest(panels.superview?.convert(windowPoint, from: nil) ?? .zero) != nil { return nil }
    if let row = hoveredKey.flatMap({ views[$0] as? RailTabView }), !row.isHidden,
      row.item?.region != .scroll || clip.bounds.contains(clip.convert(windowPoint, from: nil)),
      row.containsClose(row.convert(windowPoint, from: nil)) { return row }
    for container in [dock, fixed, rows] {
      if container === rows, !clip.bounds.contains(clip.convert(windowPoint, from: nil)) { continue }
      for case let row as SidebarRowView in container.subviews.reversed() where !row.isHidden && !row.retired {
        if row.bounds.contains(row.convert(windowPoint, from: nil)) { return row }
      }
    }
    return nil
  }

  private func groupsAt(_ windowPoint: NSPoint) -> String? {
    if bottomBarHeight > 0, convert(windowPoint, from: nil).y >= bounds.height - bottomBarHeight { return nil }
    guard clip.bounds.contains(clip.convert(windowPoint, from: nil)) else { return nil }
    var best: (id: String, depth: Int)?
    for case let box as GroupBoxView in boxes.subviews {
      guard let item = box.item, case .groupBox(let id) = item.kind, box.bounds.contains(box.convert(windowPoint, from: nil)) else { continue }
      if best == nil || item.groups.count > best!.depth { best = (id, item.groups.count) }
    }
    return best?.id
  }

  func pointerEntered(_ row: SidebarRowView, at windowPoint: NSPoint? = nil) {
    if let windowPoint, bottomBarHeight > 0, convert(windowPoint, from: nil).y >= bounds.height - bottomBarHeight {
      setHover(nil, group: nil)
      return
    }
    let location = windowPoint ?? window.map { $0.convertPoint(fromScreen: DevPointer.screenPoint(in: $0)) }
    if let location, FullScreenIslandCoverage.contains(location, in: window) { return setHover(nil, group: nil) }
    setHover(row, group: row.item?.groups.last)
  }

  func pointerExited(_ row: SidebarRowView) {
    if hoveredKey == row.item?.key { setHover(nil, group: nil) }
  }

  private var sentTarget: String?

  func dismissHover() { sentTarget = nil }

  func hoverTargetMoved() { sendHoverTarget() }

  private func sendHoverTarget() {
    let row = hoveredKey.flatMap { views[$0] as? SidebarRowView }
    let target = row?.hoverTarget
    let key = target.map { "\($0.kind):\($0.id)" }
    guard key != sentTarget else { return }
    sentTarget = key
    onAction(.hover(kind: target?.kind, id: target?.id))
  }

  private func setHover(_ row: SidebarRowView?, group: String?) {
    if SidebarDragController.existing(self)?.active == true { return }
    let key = row?.item?.key
    if key != hoveredKey {
      if let old = hoveredKey, let view = views[old] as? SidebarRowView { view.hovered = false }
      hoveredKey = key
      row?.hovered = true
      sendHoverTarget()
    }
    if group != hoveredGroup {
      if let old = hoveredGroup, let box = views["gb:\(old)"] as? GroupBoxView { box.show(false, animated: true) }
      hoveredGroup = group
      if let group, let box = views["gb:\(group)"] as? GroupBoxView { box.show(true, animated: true) }
    }
  }

  fileprivate func blankMouseDown(_ event: NSEvent) {
    endRename()
    if event.modifierFlags.contains(.control) { return onAction(.sidebarMenu) }
    if event.clickCount == 2 { return onAction(.newTabDoubleClick) }
    window?.performDrag(with: event)
  }

  private func endRename() {
    guard let window, let editor = window.firstResponder as? NSText, let field = editor.delegate as? SidebarRenameField, field.isDescendant(of: self) else { return }
    window.makeFirstResponder(nil)
  }

  public override func mouseDown(with event: NSEvent) { blankMouseDown(event) }
  public override func rightMouseDown(with event: NSEvent) { onAction(.sidebarMenu) }
  public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class SidebarLayer: NSView {
  override var isFlipped: Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }
}

final class SidebarDocumentView: NSView {
  weak var owner: SidebarView?
  override var isFlipped: Bool { true }
  override func mouseDown(with event: NSEvent) { owner?.blankMouseDown(event) }
  override func rightMouseDown(with event: NSEvent) { owner?.onAction(.sidebarMenu) }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
