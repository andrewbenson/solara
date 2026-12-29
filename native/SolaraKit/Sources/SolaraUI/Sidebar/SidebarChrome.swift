import AppKit
import SolaraModel

public struct SidebarChromeGeometry: Sendable {
  public let savedWidth: Double
  public let iconsOnly: Bool

  public init?(state: BrowserState, windowId: String) {
    guard let window = state.windows[windowId] else { return nil }
    savedWidth = window.effectiveSidebarWidth(state.settings)
    iconsOnly = window.effectiveSidebarIconsOnly(state.settings)
  }
}

public struct SidebarChromeDot: Decodable, Equatable, Sendable {
  public var id: String
  public var name: String
  public var slot: Double?
  public var icon: String?
  public var shortcut: String?
  public var color: String?

  public init(id: String, name: String, slot: Double?, icon: String? = nil, shortcut: String? = nil, color: String? = nil) {
    self.id = id
    self.name = name
    self.slot = slot
    self.icon = icon
    self.shortcut = shortcut
    self.color = color
  }
}

public struct SidebarChromeState: Decodable, Equatable, Sendable {
  public var controls: StripControlsState
  public var downloads: Bool
  public var addressBar: Bool
  public var dark: Bool
  public var theme: [String: String]
  public var dots: [SidebarChromeDot]
  public var savedWidth: Double
  public var currentProfileId: String?
  public var iconsOnly: Bool?
  public var dropOver: Bool
  public var sidebarPosition: String?
  public var windowFullscreen: Bool?
  public var update: SidebarUpdatePillState?
  public var syncTooltip: String?

  public var rail: Bool { iconsOnly == true }

  public init(
    controls: StripControlsState, downloads: Bool, addressBar: Bool, dark: Bool, theme: [String: String], dots: [SidebarChromeDot], savedWidth: Double,
    iconsOnly: Bool = false, dropOver: Bool = false, update: SidebarUpdatePillState? = nil, currentProfileId: String? = nil, sidebarPosition: String? = nil,
    windowFullscreen: Bool? = nil, syncTooltip: String? = nil
  ) {
    self.controls = controls
    self.downloads = downloads
    self.addressBar = addressBar
    self.dark = dark
    self.theme = theme
    self.dots = dots
    self.savedWidth = savedWidth
    self.currentProfileId = currentProfileId
    self.iconsOnly = iconsOnly
    self.dropOver = dropOver
    self.update = update
    self.sidebarPosition = sidebarPosition
    self.windowFullscreen = windowFullscreen
    self.syncTooltip = syncTooltip
  }

  public static func decode(_ json: String) -> SidebarChromeState? {
    try? JSONDecoder().decode(SidebarChromeState.self, from: Data(json.utf8))
  }
}

public enum SidebarChromeAction: Equatable, Sendable {
  case profileMenu
  case manageProfiles
  case toggleDownloads
  case switchProfile(String)
  case changeProfileIcon(String, String?)
  case profileIntent(String?)
  case liveWidth(Double?)
  case commitWidth(Double)
  case resetWidth
  case installUpdate
  case iconsOnly(Bool)
  case syncMenu
}

public enum SidebarChromeMetrics {
  public static let header: CGFloat = 46
  public static let railButton: CGFloat = 28
  public static let railIcon: CGFloat = 20
  public static let railPadding: CGFloat = 4
  public static let railHeader: CGFloat = railPadding + railButton + railPadding
  public static let fieldRow: CGFloat = 34
  public static let footer: CGFloat = 40
  public static let indicatorX = ShellMetrics.railLightsTrailing + 8 - StripControlsLayout.pad
  public static let headerRight: CGFloat = 7
  public static let controlTop: CGFloat = 10
  public static let downloadsBox: CGFloat = 34
  public static let syncFade: TimeInterval = 0.15
  public static let syncSymbol: CGFloat = 15
  public static let headerButtonGap: CGFloat = 2
  public static let syncInkInset: CGFloat = {
    let config = NSImage.SymbolConfiguration(pointSize: syncSymbol, weight: .regular)
    let image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)?.withSymbolConfiguration(config)
    return (downloadsBox - (image?.size.width ?? syncSymbol)) / 2
  }()
  public static let nameInkGap: CGFloat = 4
  public static let syncShiftLimit: CGFloat = 6
  public static let indicatorSymbol: CGFloat = 16

  public static func indicatorIconInkEnd(x: CGFloat, width: CGFloat, leadingPadding: CGFloat) -> CGFloat {
    x + (width - indicatorSymbol + leadingPadding - StripControlsLayout.pad) / 2 + indicatorSymbol
  }
  public static let footerDownloadsBottom: CGFloat = (40 - 34) / 2
  public static let inset: CGFloat = 6
  public static let resizeStrip: CGFloat = 4
  public static let dotCell: CGFloat = 28
  public static let minDotGap: CGFloat = 1
  public static let dotBand: CGFloat = 24
  public static let dot: CGFloat = 5
  public static let profileButton: CGFloat = 24
  public static let profileGlyph: CGFloat = 13
  public static let profileOpticalBox: CGFloat = 16
  public static let profileInset: CGFloat = 8
  public static let minWidth: Double = 160
  public static let maxWidth: Double = 400
  public static let defaultWidth: Double = 190

  public static func profileRow(count: Int, available: CGFloat) -> (pitch: CGFloat, visible: CGFloat) {
    let gap = dotCell - profileButton
    guard count > 1, dotCell * CGFloat(count) - gap > available else { return (dotCell, max(0, available)) }
    let fitted = ((available - profileButton) / CGFloat(count - 1) * 2).rounded(.down) / 2
    if fitted >= profileButton + minDotGap { return (fitted, available) }
    let shown = max(1, Int(((available + gap) / dotCell).rounded(.down)))
    return (dotCell, CGFloat(shown) * dotCell - gap)
  }

  public static func headerHeight(addressBar: Bool) -> CGFloat { addressBar ? header + fieldRow : header }

  public static func railHeaderShown(_ state: SidebarChromeState) -> Bool { state.controls.incognito }

  public static func footerRowHeight(_ state: SidebarChromeState) -> CGFloat {
    if state.rail { return (state.dots.isEmpty ? 0 : footer) + (state.downloads ? footer : 0) }
    return !state.dots.isEmpty || (footerDownloads(state) && state.downloads) ? footer : 0
  }

  public static func footerHeight(_ state: SidebarChromeState) -> CGFloat {
    let updateBand = state.rail ? SidebarUpdatePillMetrics.railBand : SidebarUpdatePillMetrics.band
    return footerRowHeight(state) + (state.update == nil ? 0 : updateBand)
  }

  public static func footerDownloads(_ state: SidebarChromeState) -> Bool { state.addressBar || state.rail }

  public static func indicatorLeading(windowFullscreen: Bool) -> CGFloat {
    windowFullscreen ? inset : indicatorX
  }

  public static func indicatorRoom(width: CGFloat, downloads: Bool, windowFullscreen: Bool = false) -> CGFloat {
    width - indicatorLeading(windowFullscreen: windowFullscreen) - headerRight - (downloads ? downloadsBox + headerButtonGap : 0)
  }

  public static func dotOpacity(slot: Double?, position: Double, hovered: Bool) -> CGFloat {
    let rest = hovered ? 0.85 : 0.65
    guard let slot else { return rest }
    let distance = min(1, abs(position - slot))
    return CGFloat(1 + (rest - 1) * distance)
  }
}

public enum SidebarResizeMath {
  static let band = 36.0
  static let bandScale = 90.0

  public static func rubberBand(_ width: Double, min: Double = SidebarChromeMetrics.minWidth, max: Double = SidebarChromeMetrics.maxWidth) -> Double {
    if width > max { return max + band * (1 - Foundation.exp(-(width - max) / bandScale)) }
    if width < min { return min - band * (1 - Foundation.exp(-(min - width) / bandScale)) }
    return width
  }

  public static func unstretch(_ width: Double, min: Double = SidebarChromeMetrics.minWidth, max: Double = SidebarChromeMetrics.maxWidth) -> Double {
    let unband = { (stretch: Double) in -bandScale * Foundation.log(1 - Swift.min(stretch, band - 0.01) / band) }
    if width > max { return max + unband(width - max) }
    if width < min { return min - unband(min - width) }
    return width
  }

  public static func clamp(_ width: Double, min: Double = SidebarChromeMetrics.minWidth, max: Double = SidebarChromeMetrics.maxWidth) -> Double {
    Swift.min(max, Swift.max(min, width))
  }

  public static func backOut(_ t: Double, overshoot: Double = 1.2) -> Double {
    let u = 1 - t
    return 1 - u * u * ((overshoot + 1) * u - overshoot)
  }

  public static func live(_ width: Double) -> Double { width.rounded() }

  public static let snapIn = SidebarRail.width + 36
  public static let snapOut = SidebarRail.width + 26

  public struct Snap: Equatable, Sendable {
    public var width: Double
    public var rail: Bool
  }

  public static func snap(pointer: Double, fromRail: Bool, saved: Double) -> Snap {
    let rail = Snap(width: SidebarRail.width, rail: true)
    if fromRail {
      guard pointer > snapOut else { return rail }
      return Snap(width: rubberBand(Swift.max(clamp(saved), pointer)), rail: false)
    }
    return pointer < snapIn ? rail : Snap(width: rubberBand(pointer), rail: false)
  }
}

@MainActor
public final class SidebarChromeView: NSView {
  public var onAction: (SidebarChromeAction) -> Void = { _ in }
  public var onBlankMouseDown: (NSEvent) -> Void = { event in event.window?.performDrag(with: event) }
  public let fullScreenHeader = FlippedContainerView()
  public private(set) var fullScreenHeaderOffset: CGFloat = 0
  public var onFullScreenPresentationChange: (() -> Void)?
  private var fullScreenCaptionReserved = false
  public let addressSlot = FlippedContainerView()
  public private(set) var state: SidebarChromeState?

  let indicator = StripProfileIndicator()
  let headerProfile = StripIconButton()
  let headerDownloads = StripIconButton()
  let headerSync = StripIconButton()
  public var syncAnchor: NSView { headerSync }
  private var headerHovered = false
  private var syncAlphaTarget: CGFloat = 0
  let footerDownloads = StripIconButton()
  let resize = SidebarResizeHandle()
  public func cancelResize() { resize.cancelOperation(nil) }
  let updatePill = SidebarUpdatePill()
  private var dots: [SidebarProfileDot] = []
  let profileScroll = SidebarProfileScrollView()
  let profileRow = FlippedContainerView()
  let profileSwitcher = SidebarRailProfileButton()
  let profilePopover = NSPopover()
  private(set) var iconPopover: ProfileIconPopover?
  private var iconProfileId: String?
  private var menuProfileId: String?
  private var railHover: String?
  private let tooltip = SidebarDotTooltip()
  private let dropGlow = CALayer()
  private var pagerPosition: Double?
  private var tracking: NSTrackingArea?
  private weak var fullscreenWindow: NSWindow?
  private var observedWindowFullscreen: Bool?

  public override var isFlipped: Bool { true }
  public override var mouseDownCanMoveWindow: Bool { true }

  public override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    dropGlow.cornerRadius = 10
    dropGlow.cornerCurve = .circular
    dropGlow.borderWidth = 1.5
    dropGlow.opacity = 0
    dropGlow.actions = SurfaceLayer.noActions
    layer?.addSublayer(dropGlow)
    DevPointer.observe(self, #selector(devPointer(_:)))
    fullScreenHeader.wantsLayer = true
    addSubview(fullScreenHeader)
    addressSlot.autoresizingMask = []
    fullScreenHeader.addSubview(addressSlot)
    for button in [headerDownloads, footerDownloads] {
      button.radius = 10
      button.name = "Downloads"
      button.onPress = { [weak self] in self?.onAction(.toggleDownloads) }
      if button === headerDownloads { fullScreenHeader.addSubview(button) } else { addSubview(button) }
    }
    headerSync.radius = 10
    headerSync.isHidden = true
    headerSync.alphaValue = 0
    headerSync.onPress = { [weak self] in self?.onAction(.syncMenu) }
    headerProfile.radius = 8
    headerProfile.isHidden = true
    headerProfile.onPress = { [weak self] in
      guard self?.state?.controls.incognito != true else { return }
      self?.onAction(.profileMenu)
    }
    fullScreenHeader.addSubview(headerProfile)
    indicator.onPress = { [weak self] in self?.onAction(.profileMenu) }
    fullScreenHeader.addSubview(indicator)
    fullScreenHeader.addSubview(headerSync)
    profileScroll.documentView = profileRow
    profileScroll.onScroll = { [weak self] in
      guard let self else { return }
      self.tooltip.hide()
      for dot in self.dots { dot.setHovered(false) }
    }
    addSubview(profileScroll)
    profileSwitcher.isHidden = true
    profileSwitcher.onPress = { [weak self] in self?.showProfiles() }
    profileSwitcher.onMenu = { [weak self] in
      guard let self, let profile = self.currentProfile else { return }
      self.showProfileMenu(profile.id, on: self.profileSwitcher)
    }
    profileSwitcher.onHover = { [weak self] inside in
      guard let self, let profile = self.currentProfile else { return }
      if inside { self.tooltip.show(profile.name, shortcut: profile.shortcut, above: self.profileSwitcher) } else { self.tooltip.hide(self.profileSwitcher) }
      self.onAction(.profileIntent(inside ? profile.id : nil))
    }
    addSubview(profileSwitcher)
    profilePopover.behavior = .transient
    profilePopover.animates = false
    updatePill.isHidden = true
    updatePill.onPress = { [weak self] in self?.onAction(.installUpdate) }
    addSubview(updatePill)
    resize.onWidth = { [weak self] action in self?.onAction(action) }
    resize.savedWidth = { [weak self] in self?.state?.savedWidth ?? SidebarChromeMetrics.defaultWidth }
    resize.railShown = { [weak self] in self?.state?.rail ?? false }
    addSubview(resize)
    tooltip.isHidden = true
    addSubview(tooltip)
  }

  required init?(coder: NSCoder) { fatalError() }

  deinit { NotificationCenter.default.removeObserver(self) }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      tooltip.hide()
      tooltip.removeFromSuperview()
      iconPopover?.close()
      profilePopover.close()
    }
    let center = NotificationCenter.default
    for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
      center.removeObserver(self, name: name, object: fullscreenWindow)
      if let window { center.addObserver(self, selector: #selector(windowFullscreenChanged(_:)), name: name, object: window) }
    }
    fullscreenWindow = window
    observedWindowFullscreen = window?.styleMask.contains(.fullScreen)
    needsLayout = true
  }

  @objc private func windowFullscreenChanged(_ note: Notification) {
    guard let changed = note.object as? NSWindow else { return }
    setWindowFullscreen(note.name == NSWindow.didEnterFullScreenNotification, in: changed)
  }

  func setWindowFullscreen(_ fullscreen: Bool, in changed: NSWindow) {
    guard changed === window else { return }
    observedWindowFullscreen = fullscreen
    needsLayout = true
    layoutSubtreeIfNeeded()
  }

  private var captionFullscreen: Bool {
    if let shell = windowShell { return shell.input.windowFullscreen }
    if let window { return WindowCaptionLayout.fullscreen(in: window, entered: observedWindowFullscreen == true) }
    return state?.windowFullscreen ?? false
  }

  private var profileAtEdge: Bool {
    let right = windowShell.map { $0.input.sidebarSide == .right } ?? (state?.sidebarPosition == "right")
    return right || captionFullscreen
  }

  private var placedAtEdge = false
  public var profileDeferred = false {
    didSet {
      guard oldValue != profileDeferred else { return }
      needsLayout = true
      layoutSubtreeIfNeeded()
    }
  }

  public var reservesFullScreenCaption: Bool {
    guard let state, !state.addressBar, !state.controls.incognito, state.controls.profiles <= 1 else { return false }
    return captionFullscreen
  }

  public var toolbarBandBottom: CGFloat {
    captionFullscreen ? ShellMetrics.cardTop + ShellMetrics.toolbarHeight : ShellMetrics.railToolbarTop + ShellMetrics.railToolbarHeight
  }

  public func sidebarListTopInset(_ top: CGFloat) -> CGFloat {
    let resting = state?.rail == true ? toolbarBandBottom + headerHeight : top
    guard reservesFullScreenCaption else { return resting }
    return max(resting, SidebarChromeMetrics.header) + fullScreenHeaderOffset
  }

  public func setFullScreenHeaderOffset(_ offset: CGFloat) {
    if placedAtEdge != profileAtEdge { needsLayout = true }
    let reserved = reservesFullScreenCaption
    let changed = offset != fullScreenHeaderOffset || reserved != fullScreenCaptionReserved
    fullScreenHeaderOffset = offset
    fullScreenCaptionReserved = reserved
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fullScreenHeader.layer?.transform = CATransform3DMakeTranslation(0, offset, 0)
    CATransaction.commit()
    for bar in addressSlot.subviews.compactMap({ $0 as? SidebarAddressBarView }) { bar.refreshFullScreenAnchors() }
    if changed { onFullScreenPresentationChange?() }
  }

  public var headerHeight: CGFloat {
    guard let state, state.rail else { return SidebarChromeMetrics.headerHeight(addressBar: state?.addressBar ?? false) }
    return SidebarChromeMetrics.railHeaderShown(state) ? SidebarChromeMetrics.railHeader : 0
  }
  public var footerHeight: CGFloat { state.map(SidebarChromeMetrics.footerHeight) ?? 0 }

  public func update(_ next: SidebarChromeState) {
    guard next != state else { return }
    if next.dropOver != state?.dropOver { fadeDropGlow(to: next.dropOver ? 1 : 0) }
    if next.rail != state?.rail || next.dots != state?.dots || next.currentProfileId != state?.currentProfileId { profilePopover.performClose(nil) }
    if next.rail != state?.rail || next.currentProfileId != state?.currentProfileId || iconProfileId.map({ id in !next.dots.contains { $0.id == id } }) == true {
      iconPopover?.close()
      iconProfileId = nil
      tooltip.hide()
    }
    state = next
    syncDots(next.dots)
    needsLayout = true
    layoutSubtreeIfNeeded()
  }

  public func move(_ motion: ProfileMotion) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    pagerPosition = motion.position
    paintDots()
    for dot in dots { dot.move(motion) }
  }

  public func setPagerPosition(_ next: Double) {
    pagerPosition = next
    paintDots()
  }

  private var position: Double {
    pagerPosition ?? state?.dots.first { $0.id == state?.currentProfileId }?.slot ?? 0
  }

  public var downloadsRect: NSRect? {
    let button = [headerDownloads, footerDownloads].first { !$0.isHidden }
    guard let button, window != nil else { return nil }
    return button.fullScreenRect(button.bounds, to: nil)
  }

  public override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard bounds.contains(local) else { return nil }
    let headerPoint = CGPoint(x: local.x, y: local.y - fullScreenHeaderOffset)
    if fullScreenHeader.frame.contains(headerPoint), let hit = fullScreenHeader.hitTest(headerPoint), hit !== fullScreenHeader { return hit }
    let hit = super.hitTest(point)
    if hit !== self, hit !== fullScreenHeader, hit?.isDescendant(of: fullScreenHeader) != true { return hit }
    return fullScreenHeader.frame.contains(headerPoint) || local.y >= bounds.height - footerHeight ? self : nil
  }

  public override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    guard fullScreenHeader.frame.contains(CGPoint(x: point.x, y: point.y - fullScreenHeaderOffset)) else { return }
    onBlankMouseDown(event)
  }
  public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  public override func layout() {
    super.layout()
    guard let state else { return }
    func color(_ key: String) -> NSColor { SidebarPalette.parse(state.theme[key]) ?? .clear }
    let width = bounds.width
    let header = headerHeight
    let leadingAtEdge = profileAtEdge
    placedAtEdge = leadingAtEdge
    fullScreenHeader.frame = CGRect(x: 0, y: 0, width: width, height: header)
    setFullScreenHeaderOffset(fullScreenHeaderOffset)
    let footer = SidebarChromeMetrics.footerRowHeight(state)
    addressSlot.isHidden = !state.addressBar || state.rail
    addressSlot.frame = NSRect(x: 0, y: 0, width: width, height: header)

    let controls = state.controls
    headerProfile.isHidden = !state.rail || !SidebarChromeMetrics.railHeaderShown(state)
    headerProfile.name = controls.title
    headerProfile.set(
      "person.fill", size: SidebarChromeMetrics.railIcon, weight: .regular,
      color: SidebarPalette.parse(controls.nameColor) ?? color("textPrimary"),
      hover: controls.incognito ? .clear : color("toolbarHover"), pressed: controls.incognito ? .clear : color("toolbarPressed"),
      tooltip: controls.incognito ? nil : "Switch between profiles")
    headerProfile.frame = NSRect(
      x: ((width - SidebarChromeMetrics.railButton) / 2).rounded(), y: SidebarChromeMetrics.railPadding,
      width: SidebarChromeMetrics.railButton, height: SidebarChromeMetrics.railButton)
    let inHeader = !state.addressBar && !state.rail
    let syncShown = inHeader && state.syncTooltip != nil
    let box = SidebarChromeMetrics.downloadsBox
    let trailingSlot = width - SidebarChromeMetrics.headerRight - box
    let syncX = inHeader && state.downloads ? trailingSlot - SidebarChromeMetrics.headerButtonGap - box : trailingSlot
    let room = SidebarChromeMetrics.indicatorRoom(width: width, downloads: state.downloads, windowFullscreen: leadingAtEdge)
    let layout = StripControlsLayout.indicator(
      textWidth: StripControlsLayout.nameWidth(controls.title), room: room, incognito: controls.incognito, profiles: controls.profiles)
    let leadingTrim: CGFloat = leadingAtEdge ? 0 : 5
    indicator.leadingPadding = StripControlsLayout.pad - leadingTrim
    indicator.isHidden = profileDeferred || !inHeader || !layout.shown
    indicator.set(
      title: controls.title, showName: layout.showName, color: SidebarPalette.parse(controls.nameColor) ?? color("textPrimary"),
      hover: controls.incognito ? .clear : color("tabHover"), pressed: controls.incognito ? .clear : color("tabPressed"), enabled: !controls.incognito,
      tooltip: controls.incognito ? nil : "Switch between profiles")
    let indicatorX = SidebarChromeMetrics.indicatorLeading(windowFullscreen: leadingAtEdge) + leadingTrim
    var indicatorWidth = layout.shown ? max(0, layout.width - leadingTrim) : 0
    let textLimit = syncX + SidebarChromeMetrics.syncInkInset - SidebarChromeMetrics.nameInkGap
    if syncShown && headerHovered && layout.shown && layout.showName && indicatorX + indicatorWidth - StripControlsLayout.pad > textLimit {
      indicatorWidth = max(2 * StripControlsLayout.pad, textLimit + StripControlsLayout.pad - indicatorX)
    }
    var syncFrameX = syncX
    var syncCrowded = false
    if syncShown && layout.shown && !layout.showName {
      let iconEnd = SidebarChromeMetrics.indicatorIconInkEnd(x: indicatorX, width: indicatorWidth, leadingPadding: indicator.leadingPadding)
      let shift = iconEnd + SidebarChromeMetrics.nameInkGap - (syncX + SidebarChromeMetrics.syncInkInset)
      if shift > SidebarChromeMetrics.syncShiftLimit { syncCrowded = true } else if shift > 0 { syncFrameX = syncX + shift }
    }
    indicator.frame = NSRect(x: indicatorX, y: SidebarChromeMetrics.controlTop, width: indicatorWidth, height: StripControlsLayout.height)

    for button in [headerDownloads, footerDownloads] {
      button.active = controls.downloadsOpen
      button.set(
        "arrow.down.circle", size: 16, weight: .regular, color: color("icon"), hover: color("toolbarHover"), pressed: color("toolbarPressed"),
        tooltip: controls.downloadsOpen ? nil : controls.downloadsTooltip)
    }
    headerDownloads.isHidden = !inHeader || !state.downloads
    headerSync.set(
      "arrow.triangle.2.circlepath", size: SidebarChromeMetrics.syncSymbol, weight: .regular, color: color("icon"), hover: color("toolbarHover"), pressed: color("toolbarPressed"),
      tooltip: state.syncTooltip)
    headerSync.name = state.syncTooltip
    headerSync.isHidden = !syncShown || syncCrowded
    headerSync.frame = NSRect(x: syncFrameX, y: SidebarChromeMetrics.controlTop, width: box, height: box)
    revealSync(animated: false)
    headerDownloads.frame = NSRect(x: trailingSlot, y: SidebarChromeMetrics.controlTop, width: box, height: box)
    footerDownloads.isHidden = !(SidebarChromeMetrics.footerDownloads(state) && state.downloads)
    footerDownloads.frame = NSRect(
      x: state.rail ? ((width - box) / 2).rounded() : SidebarChromeMetrics.inset,
      y: bounds.height - SidebarChromeMetrics.footerDownloadsBottom - box - (state.rail && !state.dots.isEmpty ? SidebarChromeMetrics.footer : 0), width: box, height: box)

    let leadingRoom = footerDownloads.isHidden ? SidebarChromeMetrics.profileInset : footerDownloads.frame.maxX + SidebarChromeMetrics.profileInset
    let row = SidebarChromeMetrics.profileRow(count: dots.count, available: width - leadingRoom - SidebarChromeMetrics.profileInset)
    let cell = row.pitch
    let rowWidth = max(0, cell * CGFloat(dots.count) - (cell - SidebarChromeMetrics.profileButton))
    let rowTop = bounds.height - (state.rail ? SidebarChromeMetrics.footer : footer) + (SidebarChromeMetrics.footer - SidebarChromeMetrics.dotBand) / 2
    profileScroll.isHidden = state.rail || dots.isEmpty
    profileScroll.frame = NSRect(x: leadingRoom, y: rowTop, width: row.visible, height: SidebarChromeMetrics.dotBand)
    profileScroll.snap = rowWidth > row.visible + 0.5 ? cell : 0
    profileRow.frame = NSRect(x: 0, y: 0, width: max(rowWidth, profileScroll.contentSize.width), height: SidebarChromeMetrics.dotBand)
    let rowLeft = (max(0, min((width - rowWidth) / 2 - leadingRoom, profileRow.bounds.width - rowWidth)) * 2).rounded() / 2
    let background = SidebarPalette.parse(state.theme["windowTint"]) ?? NSColor(white: state.dark ? 0.16 : 0.85, alpha: 1)
    for (index, dot) in dots.enumerated() {
      dot.frame = NSRect(x: rowLeft + cell * CGFloat(index), y: 0, width: SidebarChromeMetrics.profileButton, height: SidebarChromeMetrics.dotBand)
      dot.dark = state.dark
      let neutral = SidebarProfileStyle.neutral(dark: state.dark)
      let isStar = ["star", "star.fill"].contains(ProfileIcons.symbol(dot.icon) ?? "")
      let ink = isStar ? neutral : SidebarPalette.parse(state.dots[index].color) ?? neutral
      dot.ink = SidebarProfileStyle.accessibleInk(ink, background: background, dark: state.dark)
      dot.isHidden = state.rail
      if state.rail { dot.setHovered(false) }
    }
    profileSwitcher.isHidden = !state.rail || dots.isEmpty
    if state.rail, let profile = currentProfile {
      let side = SidebarChromeMetrics.profileButton
      profileSwitcher.frame = NSRect(x: ((width - side) / 2).rounded(), y: rowTop, width: side, height: side)
      let neutral = SidebarProfileStyle.neutral(dark: state.dark)
      let isStar = ["star", "star.fill"].contains(ProfileIcons.symbol(profile.icon) ?? "")
      let ink = SidebarProfileStyle.accessibleInk(isStar ? neutral : SidebarPalette.parse(profile.color) ?? neutral, background: background, dark: state.dark)
      profileSwitcher.set(profile, dark: state.dark, ink: ink)
    } else {
      profilePopover.performClose(nil)
    }
    paintDots()
    revealCurrentProfile()

    updatePill.isHidden = state.update == nil
    if let update = state.update {
      updatePill.set(update, color: color("textPrimary"), dark: state.dark, rail: state.rail, sidebar: SelectedTabTint.sidebar(state.theme, dark: state.dark))
      let pill = SidebarUpdatePillMetrics.self
      let height = state.rail ? pill.railHeight : pill.height
      let pillWidth = state.rail ? height : max(0, width - pill.sideInset * 2)
      updatePill.frame = NSRect(
        x: state.rail ? ((width - pillWidth) / 2).rounded() : pill.sideInset,
        y: bounds.height - footer - pill.gap - height, width: pillWidth, height: height)
    }

    let resizeTop = state.rail ? header : SidebarChromeMetrics.header
    resize.frame = NSRect(
      x: state.sidebarPosition == "right" ? 0 : width - SidebarChromeMetrics.resizeStrip, y: resizeTop, width: SidebarChromeMetrics.resizeStrip,
      height: max(0, bounds.height - resizeTop))
    tooltip.look(dark: state.dark, panel: color("panel"), border: color("panelBorder"))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let glowTop = state.rail ? header : 44
    dropGlow.frame = NSRect(x: 5, y: glowTop, width: max(0, width - 10), height: max(0, bounds.height - glowTop - 6))
    dropGlow.borderColor = color("accent").cgColor
    dropGlow.backgroundColor = NSColor(white: state.dark ? 1 : 0, alpha: state.dark ? 0.06 : 0.04).cgColor
    CATransaction.commit()
  }

  private func fadeDropGlow(to target: Float) {
    let from = dropGlow.presentation()?.opacity ?? dropGlow.opacity
    dropGlow.removeAnimation(forKey: "fade")
    dropGlow.opacity = target
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = from
    fade.toValue = target
    fade.duration = 0.14
    fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94)
    dropGlow.add(fade, forKey: "fade")
  }

  private func syncDots(_ given: [SidebarChromeDot]) {
    while dots.count > given.count { dots.removeLast().removeFromSuperview() }
    while dots.count < given.count {
      let dot = SidebarProfileDot()
      dot.onPress = { [weak self, weak dot] in
        guard let self, let dot else { return }
        self.tooltip.hide()
        self.onAction(.switchProfile(dot.profileId))
      }
      dot.onHover = { [weak self, weak dot] inside in
        guard let self, let dot else { return }
        if inside { self.tooltip.show(dot.name, shortcut: dot.shortcut, above: dot) } else { self.tooltip.hide(dot) }
        self.paintDots()
        self.onAction(.profileIntent(self.dots.first { $0.hovered && !$0.isHidden }?.profileId))
      }
      dot.onMenu = { [weak self, weak dot] in
        guard let self, let dot else { return }
        self.showProfileMenu(dot.profileId, on: dot)
      }
      profileRow.addSubview(dot)
      dots.append(dot)
    }
    for (dot, info) in zip(dots, given) {
      dot.profileId = info.id
      dot.name = info.name
      dot.slot = info.slot
      dot.icon = info.icon
      dot.shortcut = info.shortcut
    }
  }

  private var currentProfile: SidebarChromeDot? {
    guard let state else { return nil }
    return state.dots.first { $0.id == state.currentProfileId }
      ?? state.dots.min { abs(($0.slot ?? .infinity) - position) < abs(($1.slot ?? .infinity) - position) }
  }

  private func showProfiles() {
    guard let state, !profileSwitcher.isHidden else { return }
    if profilePopover.isShown { return profilePopover.performClose(nil) }
    let width = CGFloat(min(320, max(200, state.savedWidth)))
    tooltip.hide()
    iconPopover?.close()
    let rowsHeight = CGFloat(state.dots.count) * (FolderPanelMetrics.rowHeight + FolderPanelMetrics.rowGap)
    let height = rowsHeight + FolderPanelMetrics.padding * 2 + 66
    let body = FlippedContainerView(frame: NSRect(x: 0, y: 0, width: width, height: height))
    let colors = FolderPanelColors(dark: state.dark, tokens: state.theme)
    body.wantsLayer = true
    body.layer?.backgroundColor = colors.panel.ns.cgColor
    for (index, profile) in state.dots.enumerated() {
      let row = SidebarRailProfileRow(profile: profile, current: profile.id == currentProfile?.id, color: colors.textPrimary.ns)
      row.onChoose = { [weak self] in
        self?.profilePopover.performClose(nil)
        self?.onAction(.switchProfile(profile.id))
      }
      row.onHover = { [weak self] inside in
        guard let self else { return }
        if inside { self.railHover = profile.id } else if self.railHover == profile.id { self.railHover = nil } else { return }
        self.onAction(.profileIntent(self.railHover))
      }
      row.frame = NSRect(
        x: FolderPanelMetrics.padding, y: FolderPanelMetrics.padding + CGFloat(index) * (FolderPanelMetrics.rowHeight + FolderPanelMetrics.rowGap),
        width: width - FolderPanelMetrics.padding * 2, height: FolderPanelMetrics.rowHeight)
      body.addSubview(row)
    }
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: min(400, height)))
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = height > 400
    scroll.documentView = body
    for (index, title) in ["Change Icon…", "Manage Profiles…"].enumerated() {
      let button = NSButton(title: title, target: self, action: index == 0 ? #selector(changeCurrentIcon) : #selector(manageProfiles))
      button.isBordered = false
      button.alignment = .left
      button.font = .systemFont(ofSize: 13)
      button.frame = NSRect(x: 12, y: rowsHeight + 12 + CGFloat(index) * 30, width: width - 24, height: 30)
      body.addSubview(button)
    }
    let controller = NSViewController()
    controller.view = scroll
    profilePopover.appearance = NSAppearance(named: state.dark ? .darkAqua : .aqua)
    profilePopover.contentViewController = controller
    profilePopover.contentSize = scroll.frame.size
    if profileSwitcher.window != nil { profilePopover.show(relativeTo: profileSwitcher.bounds, of: profileSwitcher, preferredEdge: state.sidebarPosition == "right" ? .minX : .maxX) }
  }

  func showProfileMenu(_ id: String, on anchor: NSView) {
    tooltip.hide()
    profilePopover.performClose(nil)
    menuProfileId = id
    let menu = NSMenu()
    menu.addItem(withTitle: "Change Icon…", action: #selector(changeMenuIcon), keyEquivalent: "").target = self
    menu.addItem(.separator())
    menu.addItem(withTitle: "Manage Profiles…", action: #selector(manageProfiles), keyEquivalent: "").target = self
    if anchor.window != nil { menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: anchor) }
  }

  @objc private func changeMenuIcon() {
    guard let menuProfileId else { return }
    showIconPicker(menuProfileId)
  }

  @objc private func changeCurrentIcon() {
    guard let profile = currentProfile else { return }
    showIconPicker(profile.id)
  }

  @objc private func manageProfiles() {
    profilePopover.performClose(nil)
    onAction(.manageProfiles)
  }

  func showIconPicker(_ id: String) {
    guard let state, let profile = state.dots.first(where: { $0.id == id }) else { return }
    profilePopover.performClose(nil)
    tooltip.hide()
    let anchor: NSView
    if profileSwitcher.isHidden, let dot = dots.first(where: { $0.profileId == id }) { anchor = dot } else { anchor = profileSwitcher }
    iconProfileId = id
    let popover = iconPopover ?? ProfileIconPopover()
    iconPopover = popover
    popover.show(profileId: id, current: profile.icon, dark: state.dark,
      tint: SidebarPalette.parse(profile.color) ?? SidebarPalette.parse(state.theme["accent"]) ?? .controlAccentColor,
      relativeTo: anchor.bounds, of: anchor) { [weak self] icon in
        self?.onAction(.changeProfileIcon(id, icon))
      }
  }

  private func paintDots() {
    let selectedId = currentProfile?.id
    for dot in dots {
      dot.selected = pagerPosition.map { progress in
        dot.slot.map { abs(progress - $0) * 13 < 5 } ?? false
      } ?? (dot.profileId == selectedId)
      dot.opacity = SidebarChromeMetrics.dotOpacity(slot: dot.slot, position: position, hovered: dot.hovered)
    }
  }

  private func revealCurrentProfile() {
    guard !profileScroll.isHidden, let dot = dots.first(where: { $0.selected }) else { return }
    let clip = profileScroll.contentView
    let left = min(clip.bounds.minX, dot.frame.minX)
    var origin = max(left, dot.frame.maxX - clip.bounds.width)
    if profileScroll.snap > 0 { origin = (origin / profileScroll.snap).rounded() * profileScroll.snap }
    clip.scroll(to: NSPoint(x: max(0, min(origin, profileRow.bounds.width - clip.bounds.width)), y: 0))
    profileScroll.reflectScrolledClipView(clip)
  }

  public override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  public override func mouseMoved(with event: NSEvent) { hover(at: isHitBy(event) ? fullScreenPoint(event.locationInWindow, from: nil) : nil) }
  public override func mouseEntered(with event: NSEvent) { hover(at: isHitBy(event) ? fullScreenPoint(event.locationInWindow, from: nil) : nil) }
  public override func mouseExited(with event: NSEvent) { hover(at: nil) }

  @objc private func devPointer(_ note: Notification) {
    guard DevPointer.inside(self, note), let window, let screen = (note.object as? NSValue)?.pointValue else { return hover(at: nil) }
    hover(at: fullScreenPoint(window.convertPoint(fromScreen: screen), from: nil))
  }

  public func dragCarryProfile(at windowPoint: NSPoint) -> String? {
    let point = fullScreenPoint(windowPoint)
    guard !isHiddenOrHasHiddenAncestor, bounds.contains(point), !profileScroll.isHidden,
      profileScroll.frame.contains(point), let dot = dots.first(where: {
        !$0.isHidden && $0.bounds.contains($0.convert(point, from: self))
      }), dot.profileId != state?.currentProfileId else { return nil }
    return dot.profileId
  }

  func hover(at point: NSPoint?) {
    let headerPoint = point.map { CGPoint(x: $0.x, y: $0.y - fullScreenHeaderOffset) }
    let overHeader = headerPoint.map { fullScreenHeader.bounds.contains($0) } ?? false
    if overHeader != headerHovered {
      headerHovered = overHeader
      revealSync(animated: true)
      if !headerSync.isHidden { needsLayout = true }
    }
    headerProfile.hovered = headerPoint.map { !headerProfile.isHidden && headerProfile.frame.contains($0) } ?? false
    indicator.hovered = headerPoint.map { !indicator.isHidden && indicator.frame.contains($0) } ?? false
    headerDownloads.hovered = headerPoint.map { !headerDownloads.isHidden && headerDownloads.frame.contains($0) } ?? false
    footerDownloads.hovered = point.map { !footerDownloads.isHidden && footerDownloads.frame.contains($0) } ?? false
    updatePill.hovered = point.map { !updatePill.isHidden && updatePill.frame.contains($0) } ?? false
    profileSwitcher.hovered = point.map { !profileSwitcher.isHidden && profileSwitcher.frame.contains($0) } ?? false
    for dot in dots {
      dot.setHovered(point.map {
        !profileScroll.isHidden && profileScroll.frame.contains($0) && dot.bounds.contains(dot.convert($0, from: self))
      } ?? false)
    }
  }

  private func revealSync(animated: Bool) {
    let target: CGFloat = headerHovered && !headerSync.isHidden ? 1 : 0
    guard syncAlphaTarget != target else { return }
    syncAlphaTarget = target
    guard animated else {
      headerSync.alphaValue = target
      return
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = SidebarChromeMetrics.syncFade
      headerSync.animator().alphaValue = target
    }
  }

  public func describe() -> [String: Any] {
    func rect(_ view: NSView) -> [Double] {
      let r = view.convert(view.bounds, to: self)
      return [r.minX, r.minY, r.width, r.height]
    }
    func fill(_ dot: SidebarProfileDot) -> [Double] {
      guard let fill = dot.layer?.backgroundColor, let color = NSColor(cgColor: fill)?.usingColorSpace(.sRGB) else { return [0, 0, 0, 0] }
      return [Double(color.redComponent), Double(color.greenComponent), Double(color.blueComponent), Double(color.alphaComponent)]
    }
    return [
      "header": headerHeight, "footer": footerHeight,
      "indicator": indicator.isHidden ? NSNull() : rect(indicator),
      "headerProfile": headerProfile.isHidden ? NSNull() : rect(headerProfile),
      "headerProfileHovered": headerProfile.hovered,
      "indicatorHovered": indicator.hovered,
      "indicatorShowsName": indicator.isHidden ? NSNull() : indicator.showName,
      "headerDownloads": headerDownloads.isHidden ? NSNull() : rect(headerDownloads),
      "headerSync": headerSync.isHidden ? NSNull() : [
        "rect": rect(headerSync), "alpha": Double(headerSync.alphaValue), "headerHovered": headerHovered,
        "tooltip": headerSync.toolTip ?? "", "accessibilityLabel": headerSync.accessibilityLabel() ?? "",
        "accessibilityElement": headerSync.isAccessibilityElement(),
      ] as [String: Any],
      "footerDownloads": footerDownloads.isHidden ? NSNull() : rect(footerDownloads),
      "resize": rect(resize),
      "update": updatePill.isHidden ? NSNull() : ["text": updatePill.text, "rect": rect(updatePill)],
      "dropGlow": Double(dropGlow.opacity),
      "dots": dots.map { ["id": $0.profileId, "rect": rect($0), "opacity": Double($0.opacity), "glyphOpacity": Double($0.glyph.alphaValue), "fill": fill($0), "icon": ($0.icon as Any?) ?? NSNull(), "selected": $0.selected, "hidden": $0.isHidden] },
      "profileSwitcher": profileSwitcher.isHidden ? NSNull() : ["id": currentProfile?.id ?? "", "rect": rect(profileSwitcher), "icon": (currentProfile?.icon as Any?) ?? NSNull(), "label": currentProfile?.name ?? ""],
      "tooltip": tooltip.isHidden ? NSNull() : ["text": tooltip.text, "shortcut": (tooltip.shortcut as Any?) ?? NSNull(), "rect": rect(tooltip), "alpha": Double(tooltip.alphaValue)],
    ]
  }
}

@MainActor
final class SidebarProfileDot: NSView {
  var profileId = ""
  var name = ""
  var slot: Double?
  var shortcut: String?
  var icon: String? { didSet { repaint() } }
  var onPress: (() -> Void)?
  var onHover: ((Bool) -> Void)?
  var onMenu: (() -> Void)?
  private(set) var hovered = false
  private var pressed = false
  let glyph = SidebarProfileGlyph()
  var dark = false { didSet { repaint() } }
  var ink: NSColor = .black { didSet { repaint() } }
  var opacity: CGFloat = 0.65 { didSet { glyph.alphaValue = pressed || selected ? 1 : opacity } }
  var selected = false { didSet { if selected != oldValue { repaint() } } }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.cornerRadius = 6
    addSubview(glyph)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    glyph.frame = bounds
  }

  func move(_ motion: ProfileMotion) {
    guard let slot else { return }
    func selectedAt(_ p: Double) -> Bool { abs(p - slot) * 13 < 5 }
    func fill(_ p: Double) -> CGColor {
      SidebarProfileStyle.fill(dark: dark, selected: selectedAt(p), hovered: hovered, pressed: pressed).cgColor
    }
    func alpha(_ p: Double) -> CGFloat {
      pressed || selectedAt(p) ? 1 : SidebarChromeMetrics.dotOpacity(slot: slot, position: p, hovered: hovered)
    }
    motion.animate(layer, key: "backgroundColor", value: fill)
    motion.animate(layer, key: "borderWidth") { selectedAt($0) ? 0.5 : 0.0 }
    motion.animate(glyph.layer, key: "opacity", value: alpha)
  }

  private func repaint() {
    layer?.backgroundColor = SidebarProfileStyle.fill(dark: dark, selected: selected, hovered: hovered, pressed: pressed).cgColor
    layer?.borderWidth = selected ? 0.5 : 0
    layer?.borderColor = NSColor(white: dark ? 1 : 0, alpha: dark ? 0.14 : 0.08).cgColor
    glyph.set(icon, color: ink, opacity: pressed || selected ? 1 : opacity)
    setAccessibilityValue(NSNumber(value: selected))
  }

  func setHovered(_ inside: Bool) {
    guard inside != hovered else { return }
    hovered = inside
    if !inside { pressed = false }
    repaint()
    onHover?(inside && !pressed)
  }

  override func mouseDown(with event: NSEvent) {
    if event.modifierFlags.contains(.control) { return rightMouseDown(with: event) }
    pressed = true
    onHover?(false)
    repaint()
  }

  override func mouseUp(with event: NSEvent) {
    let choose = pressed && bounds.contains(convert(event.locationInWindow, from: nil))
    pressed = false
    repaint()
    if choose { onPress?() }
  }

  override func rightMouseDown(with event: NSEvent) { onMenu?() }
  override func isAccessibilityElement() -> Bool { !isHidden }
  override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
  override func accessibilityLabel() -> String? { name }
  override func accessibilityHelp() -> String? { shortcut }
  override func accessibilityPerformPress() -> Bool { onPress?(); return true }
  override func accessibilityPerformShowMenu() -> Bool { onMenu?(); return true }
}

@MainActor
final class SidebarKeycap: NSView {
  var stringValue = "" { didSet { if stringValue != oldValue { needsDisplay = true } } }
  var textColor: NSColor = .labelColor { didSet { if textColor != oldValue { needsDisplay = true } } }
  var font: NSFont = .systemFont(ofSize: 12, weight: .semibold) { didSet { needsDisplay = true } }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  var glyphRect: NSRect {
    let text = NSAttributedString(string: stringValue, attributes: [.font: font])
    let ink = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(text), .useGlyphPathBounds)
    let scale = window?.backingScaleFactor ?? 2
    let origin = convert(NSPoint(x: bounds.midX - ink.width / 2, y: bounds.midY - ink.height / 2), to: nil)
    let snapped = convert(NSPoint(x: (origin.x * scale).rounded() / scale, y: (origin.y * scale).rounded() / scale), from: nil)
    return NSRect(origin: snapped, size: ink.size)
  }

  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    let text = NSAttributedString(string: stringValue, attributes: [.font: font, .foregroundColor: textColor])
    let line = CTLineCreateWithAttributedString(text)
    let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let target = glyphRect
    context.saveGState()
    context.textMatrix = .identity
    context.translateBy(x: target.minX - ink.minX, y: target.maxY + ink.minY)
    context.scaleBy(x: 1, y: -1)
    context.textPosition = .zero
    CTLineDraw(line, context)
    context.restoreGState()
  }
}

public enum SidebarDotTooltipMetrics {
  public static let height: CGFloat = 23
  public static let labelFont: CGFloat = 12
  public static let keycapHeight: CGFloat = 16
  public static let keycapFont: CGFloat = 10
  public static let keycapMinWidth: CGFloat = 16
  public static let keycapPadding: CGFloat = 8
  public static let keycapGap: CGFloat = 3
  public static let keycapRadius: CGFloat = 4.5
  public static let leading: CGFloat = 9
  public static let trailing: CGFloat = 9
  public static let keysInset: CGFloat = 3.5
  public static let labelToKeys: CGFloat = 6
  public static let gap: CGFloat = 12

  public static func keycapWidth(_ key: String) -> CGFloat {
    max(keycapMinWidth, (key as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: keycapFont, weight: .semibold)]).width + keycapPadding)
  }
}

@MainActor
final class SidebarDotTooltip: NSView {
  static let delay: TimeInterval = 0.5
  static let fade: TimeInterval = 0.1
  private let ring = CALayer()
  private let plate = CALayer()
  private let glass = NewTabGlassSurface(frame: .zero)
  private var glassApplied: (size: CGSize, dark: Bool)?
  private let label = StripLabel()
  private var keycaps: [SidebarKeycap] = []
  private var shownKeycaps = 0
  var compatibility = false
  private var dark = false
  private(set) var usesGlass = false
  private(set) var shortcut: String?
  private var pending: DispatchWorkItem?
  private weak var anchor: NSView?
  private(set) var text = ""
  #if DEBUG
  var forcedReduceTransparency: Bool?
  #endif

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    let m = SidebarDotTooltipMetrics.self
    ring.actions = SurfaceLayer.noActions
    plate.actions = SurfaceLayer.noActions
    ring.cornerRadius = m.height / 2
    ring.borderWidth = 0.5
    ring.shadowColor = NSColor.black.cgColor
    ring.shadowRadius = 4
    ring.shadowOffset = CGSize(width: 0, height: -1)
    plate.cornerRadius = m.height / 2 - 0.5
    plate.borderWidth = 1
    layer?.addSublayer(ring)
    layer?.addSublayer(plate)
    addSubview(glass)
    label.font = .systemFont(ofSize: m.labelFont, weight: .medium)
    addSubview(label)
  }

  required init?(coder: NSCoder) { fatalError() }

  private var reduceTransparency: Bool {
    #if DEBUG
    if let forcedReduceTransparency { return forcedReduceTransparency }
    #endif
    return NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
  }

  var keycapViews: [SidebarKeycap] { Array(keycaps.prefix(shownKeycaps)) }

  func look(dark: Bool, panel: NSColor, border: NSColor) {
    self.dark = dark
    ring.borderColor = NSColor.black.withAlphaComponent(dark ? 0.4 : 0.12).cgColor
    ring.shadowOpacity = dark ? 0.15 : 0.08
    plate.backgroundColor = (dark ? NSColor(srgbRed: 0x26 / 255, green: 0x26 / 255, blue: 0x26 / 255, alpha: 1) : panel).cgColor
    plate.borderColor = border.cgColor
    if compatibility {
      ring.cornerRadius = 4.5
      plate.cornerRadius = 4
    }
    paint()
  }

  private func paint() {
    usesGlass = !compatibility && !reduceTransparency
    let ink = NSColor(white: dark ? 1 : 0, alpha: 1)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    ring.isHidden = usesGlass
    plate.isHidden = usesGlass
    for keycap in keycaps {
      keycap.textColor = usesGlass ? ink.withAlphaComponent(dark ? 0.9 : 0.75) : (dark ? .white : NSColor(white: 0.2, alpha: 1))
      keycap.layer?.backgroundColor = (usesGlass ? ink.withAlphaComponent(dark ? 0.12 : 0.05) : NSColor(white: dark ? 1 : 0, alpha: dark ? 0.1 : 0.04)).cgColor
      keycap.layer?.borderColor = (usesGlass ? ink.withAlphaComponent(dark ? 0.2 : 0.14) : NSColor(white: dark ? 1 : 0, alpha: 0.16)).cgColor
    }
    CATransaction.commit()
    glass.isHidden = !usesGlass
    label.textColor = ink.withAlphaComponent(usesGlass ? (dark ? 0.92 : 0.85) : 0.85)
    applyGlass()
  }

  private func applyGlass() {
    guard usesGlass, glassApplied?.size != bounds.size || glassApplied?.dark != dark else { return }
    glass.frame = bounds
    glass.apply(frame: bounds, radius: bounds.height / 2, tint: NewTabTheme(dark: dark, tokens: [:]).ntpBarSolid.ns, dark: dark)
    glassApplied = (bounds.size, dark)
  }

  func show(_ text: String, shortcut: String? = nil, above view: NSView) {
    self.shortcut = shortcut
    pending?.cancel()
    anchor = view
    var sidebar = view.superview
    while sidebar != nil, !(sidebar is SidebarChromeView) { sidebar = sidebar?.superview }
    if let parent = view.window?.contentView ?? sidebar ?? view.superview, superview !== parent {
      removeFromSuperview()
      parent.addSubview(self)
    }
    guard !text.isEmpty else { return hide() }
    let work = DispatchWorkItem { [weak self] in self?.appear(text) }
    pending = work
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.delay, execute: work)
  }

  static func keys(_ shortcut: String?) -> [String] {
    guard let shortcut, !shortcut.isEmpty else { return [] }
    var keys: [String] = []
    var key = ""
    for character in shortcut {
      if "⌃⌥⇧⌘".contains(character) {
        if !key.isEmpty { keys.append(key); key = "" }
        keys.append(String(character))
      } else {
        key.append(character)
      }
    }
    if !key.isEmpty { keys.append(key) }
    return keys
  }

  func hide(_ from: NSView? = nil) {
    if let from, from !== anchor { return }
    pending?.cancel()
    pending = nil
    anchor = nil
    isHidden = true
    alphaValue = 0
  }

  func appear(_ text: String) {
    guard let anchor, let superview else { return }
    var parent = anchor.superview
    while parent != nil, !(parent is SidebarChromeView) { parent = parent?.superview }
    guard let sidebar = compatibility ? superview : parent ?? anchor.superview else { return }
    let m = SidebarDotTooltipMetrics.self
    self.text = text
    label.stringValue = text
    let textWidth = StripControlsLayout.measuredLikeYoga((text as NSString).size(withAttributes: [.font: label.font]).width)
    let keys = Self.keys(shortcut)
    while keycaps.count < keys.count {
      let keycap = SidebarKeycap()
      keycap.font = .systemFont(ofSize: m.keycapFont, weight: .semibold)
      keycap.wantsLayer = true
      keycap.layer?.cornerRadius = m.keycapRadius
      keycap.layer?.borderWidth = 0.5
      addSubview(keycap)
      keycaps.append(keycap)
    }
    for (index, keycap) in keycaps.enumerated() {
      keycap.isHidden = index >= keys.count
      if index < keys.count { keycap.stringValue = keys[index] }
    }
    shownKeycaps = keys.count
    let widths = keys.map(m.keycapWidth)
    let shortcutWidth = widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * m.keycapGap
    let windowBounds = sidebar.convert(superview.bounds, from: superview).insetBy(dx: 4, dy: 4)
    var room = windowBounds
    if !compatibility, (sidebar as? SidebarChromeView)?.state?.rail != true {
      room = room.intersection(sidebar.bounds.insetBy(dx: 4, dy: 0))
    }
    let leading = compatibility ? 7.0 : m.leading
    let tail = compatibility ? 7.0 : keys.isEmpty ? m.trailing : m.labelToKeys + shortcutWidth + m.keysInset
    let size = NSSize(width: min(room.width, textWidth + leading + tail), height: compatibility ? 25 : m.height)
    let item = anchor.convert(anchor.bounds, to: sidebar)
    let gap = compatibility ? 3.75 : m.gap
    let y = sidebar.isFlipped ? item.minY - gap - size.height : item.maxY + gap
    let target = NSRect(x: max(room.minX, min((item.midX - size.width / 2).rounded(), room.maxX - size.width)), y: y, width: size.width, height: size.height)
    let minimumWidth = compatibility ? leading + tail + 1 : shortcutWidth + m.leading + m.keysInset + m.labelToKeys
    guard size.width >= minimumWidth, room.contains(target) else { return hide() }
    let scale = window?.backingScaleFactor ?? 2
    func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
    let placed = sidebar.convert(target, to: superview)
    frame = NSRect(x: pixel(placed.minX), y: pixel(placed.minY), width: placed.width, height: placed.height)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    ring.frame = bounds
    plate.frame = bounds.insetBy(dx: 0.5, dy: 0.5)
    CATransaction.commit()
    paint()
    let labelWidth = max(0, size.width - leading - tail)
    label.frame = NSRect(x: leading, y: 0, width: labelWidth, height: size.height)
    var keyX = size.width - m.keysInset - shortcutWidth
    for (keycap, width) in zip(keycaps, widths) {
      keycap.frame = NSRect(x: pixel(keyX), y: pixel((size.height - m.keycapHeight) / 2), width: pixel(keyX + width) - pixel(keyX), height: m.keycapHeight)
      keyX += width + m.keycapGap
    }
    isHidden = false
    alphaValue = 0
    NSAnimationContext.runAnimationGroup { context in
      context.duration = Self.fade
      context.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94)
      animator().alphaValue = 1
    }
  }
}

@MainActor
public final class SidebarResizeHandle: NSView {
  var onWidth: (SidebarChromeAction) -> Void = { _ in }
  var savedWidth: () -> Double = { SidebarChromeMetrics.defaultWidth }
  var railShown: () -> Bool = { false }
  private var escapeMonitor: Any?
  public private(set) var dragging = false {
    didSet {
      if !dragging, let escapeMonitor {
        NSEvent.removeMonitor(escapeMonitor)
        self.escapeMonitor = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
      }
    }
  }
  private var live: Double?
  private var start: Double = 0
  private var fromRail = false
  private var downX: CGFloat = 0
  private var spring: (from: Double, to: Double, began: CFTimeInterval, link: CADisplayLink)?

  public override var isFlipped: Bool { true }
  public override var mouseDownCanMoveWindow: Bool { false }
  public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  public override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

  private func show(_ width: Double) {
    live = width
    onWidth(.liveWidth(SidebarResizeMath.live(width)))
  }

  private func commit(_ width: Double) {
    if live != width { show(width) }
    live = nil
    dragging = false
    onWidth(.commitWidth(width))
    onWidth(.liveWidth(nil))
  }

  private func commitRail() {
    live = nil
    dragging = false
    onWidth(.iconsOnly(true))
    onWidth(.liveWidth(nil))
  }

  private func snapped(_ event: NSEvent) -> SidebarResizeMath.Snap {
    SidebarResizeMath.snap(pointer: start + Double((windowShell?.input.sidebarSide ?? .left).widthDelta(event.locationInWindow.x - downX)), fromRail: fromRail, saved: savedWidth())
  }

  public override func mouseDown(with event: NSEvent) {
    if event.clickCount == 2 {
      cancelOperation(nil)
      return onWidth(railShown() ? .iconsOnly(false) : .resetWidth)
    }
    stopSpring()
    dragging = true
    if escapeMonitor == nil, let window {
      NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(cancelOperation(_:)),
        name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
      escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
        guard let self, let window, event.window === window, event.keyCode == 53 else { return event }
        self.cancelOperation(nil)
        return nil
      }
    }
    downX = event.locationInWindow.x
    fromRail = live == nil && railShown()
    start = fromRail ? SidebarRail.width : SidebarResizeMath.unstretch(live ?? savedWidth())
    show(fromRail ? SidebarRail.width : SidebarResizeMath.rubberBand(start))
  }

  public override func mouseDragged(with event: NSEvent) {
    guard dragging else { return }
    show(snapped(event).width)
  }

  public override func mouseUp(with event: NSEvent) {
    guard dragging else { return }
    let snap = snapped(event)
    if snap.rail { return commitRail() }
    let raw = snap.width
    let target = SidebarResizeMath.clamp(raw)
    if raw == target { return commit(target) }
    let link = displayLink(target: self, selector: #selector(step(_:)))
    #if SOLARA_PROBES
    NativeWorkCounters.link(link)
    #endif
    link.add(to: .main, forMode: .common)
    spring = (raw, target, CACurrentMediaTime(), link)
  }

  @objc private func step(_ link: CADisplayLink) {
    guard let spring else { return }
    let t = min(1, (CACurrentMediaTime() - spring.began) / 0.26)
    show(spring.from + (spring.to - spring.from) * SidebarResizeMath.backOut(t))
    if t >= 1 {
      stopSpring()
      commit(spring.to)
    }
  }

  private func stopSpring() {
    #if SOLARA_PROBES
    NativeWorkCounters.unlink(spring?.link)
    #endif
    spring?.link.invalidate()
    spring = nil
  }

  public override func cancelOperation(_ sender: Any?) {
    guard dragging else { return }
    stopSpring()
    dragging = false
    live = nil
    onWidth(.liveWidth(fromRail ? SidebarRail.width : savedWidth()))
    onWidth(.liveWidth(nil))
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { cancelOperation(nil) }
  }

  isolated deinit {
    if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
  }
}

@MainActor
public final class CompatibilityProfileChromeView: NSView {
  public enum Control: Equatable { case dots, indicator }

  public var onProfile: (String) -> Void = { _ in }
  public var onMenu: () -> Void = {}
  private let control: Control
  private let indicator = StripProfileIndicator()
  private let tooltip = SidebarDotTooltip()
  private var dots: [CompatibilityProfileDot] = []
  private var chrome: SidebarChromeState?
  private var tracking: NSTrackingArea?

  public init(control: Control) {
    self.control = control
    super.init(frame: .zero)
    tooltip.compatibility = true
    if control == .indicator {
      indicator.allowsKeyboardActivation = true
      indicator.focusRingType = .exterior
      indicator.onPress = { [weak self] in self?.onMenu() }
      addSubview(indicator)
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  public override var isFlipped: Bool { true }

  public override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  public func update(_ state: SidebarChromeState?) {
    guard chrome != state else { return }
    chrome = state
    if control == .dots {
      let profiles = state?.dots ?? []
      if dots.map(\.profileId) != profiles.map(\.id) { tooltip.hide() }
      while dots.count > profiles.count { dots.removeLast().removeFromSuperview() }
      while dots.count < profiles.count {
        let dot = CompatibilityProfileDot()
        dot.onChoose = { [weak self, weak dot] in
          guard let self, let dot else { return }
          self.tooltip.hide()
          self.onProfile(dot.profileId)
        }
        addSubview(dot)
        dots.append(dot)
      }
      let dark = state?.dark == true
      tooltip.look(dark: dark, panel: CSSColor(state?.theme["panel"] ?? "")?.ns ?? .windowBackgroundColor,
        border: CSSColor(state?.theme["panelBorder"] ?? "")?.ns ?? .clear)
      for (dot, profile) in zip(dots, profiles) {
        dot.profileId = profile.id
        dot.name = profile.name
        dot.selected = profile.id == state?.currentProfileId
        dot.ink = dark ? .white : .black
        dot.repaint()
      }
    }
    needsLayout = true
  }

  private func indicatorLayout(_ profile: StripControlsState) -> StripIndicatorLayout {
    StripControlsLayout.indicator(textWidth: StripControlsLayout.nameWidth(profile.title),
      room: bounds.width, incognito: profile.incognito, profiles: profile.profiles)
  }

  public override func layout() {
    super.layout()
    if control == .indicator {
      guard let chrome else { indicator.isHidden = true; return }
      let profile = chrome.controls
      let layout = indicatorLayout(profile)
      indicator.isHidden = !layout.shown
      indicator.set(title: profile.title, showName: layout.showName,
        color: CSSColor(profile.nameColor)?.ns ?? .labelColor,
        hover: profile.incognito ? .clear : CSSColor(chrome.theme["tabHover"] ?? "")?.ns ?? .clear,
        pressed: profile.incognito ? .clear : CSSColor(chrome.theme["tabPressed"] ?? "")?.ns ?? .clear,
        enabled: !profile.incognito, tooltip: profile.incognito ? nil : "Switch between profiles")
      indicator.frame = CGRect(x: 0, y: 0.5, width: layout.width, height: StripControlsLayout.height)
    } else {
      let x = (bounds.width - CGFloat(dots.count) * 12) / 2
      for (index, dot) in dots.enumerated() {
        dot.frame = CGRect(x: x + CGFloat(index) * 12, y: 5, width: 12, height: 28)
      }
    }
  }

  public override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  public override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
  public override func mouseExited(with event: NSEvent) { updateHover(nil) }

  public override func mouseMoved(with event: NSEvent) {
    updateHover(convert(event.locationInWindow, from: nil))
  }

  private func updateHover(_ point: CGPoint?) {
    if control == .indicator {
      indicator.hovered = point.map { !indicator.isHidden && indicator.frame.contains($0) } ?? false
      return
    }
    let dot = point.flatMap { point in dots.first { $0.frame.contains(point) } }
    guard dot !== dots.first(where: \.hovered) else { return }
    for item in dots { item.hovered = item === dot }
    tooltip.hide()
    if let dot { tooltip.show(dot.name, above: dot) }
  }

  public override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil {
      tooltip.hide()
      tooltip.removeFromSuperview()
    }
    super.viewWillMove(toWindow: newWindow)
  }

  #if DEBUG
  public func describe() -> [[String: Any]] {
    guard let root = window?.contentView, !isHiddenOrHasHiddenAncestor else { return [] }
    func rect(_ view: NSView) -> [CGFloat] {
      let frame = view.convert(view.bounds, to: root)
      return [frame.minX, root.isFlipped ? frame.minY : root.bounds.height - frame.maxY, frame.width, frame.height]
    }
    if control == .indicator {
      guard !indicator.isHidden, let controls = chrome?.controls else { return [] }
      return [["label": controls.title, "frame": rect(indicator), "text": indicatorLayout(controls).showName, "role": "button"]]
    }
    return dots.map { ["label": $0.name, "frame": rect($0), "selected": $0.selected, "ink": Double($0.inkOpacity * 100).rounded() / 100, "role": "button"] }
  }
  #endif
}

@MainActor
private final class CompatibilityProfileDot: StripHoverView {
  var profileId = ""
  var name = ""
  var selected = false
  var ink: NSColor = .black
  var onChoose: (() -> Void)?
  private let dot = CALayer()

  var inkOpacity: Float { selected ? 0.85 : hovered ? 0.4 : 0.2 }
  override var accessibleName: String? { name }
  override var keyboardActivationEnabled: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    focusRingType = .exterior
    dot.cornerRadius = 3
    dot.actions = SurfaceLayer.noActions
    layer?.addSublayer(dot)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    dot.frame = CGRect(x: bounds.midX - 3, y: bounds.midY - 3, width: 6, height: 6)
  }

  override func repaint() {
    dot.backgroundColor = ink.cgColor
    dot.opacity = inkOpacity
  }

  override func press(_ mods: SidebarClickMods) { onChoose?() }

  override func accessibilityValue() -> Any? { NSNumber(value: selected) }
}
