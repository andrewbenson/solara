import AppKit

@MainActor
@objc(SolaraPictureInPictureChrome)
public final class PictureInPictureChrome: NSView {
  private enum Control: String, CaseIterable {
    case close, backToTab, minimize, mute, playPause, skipBack, skipForward

    var label: String {
      switch self {
      case .close: "Close and Pause"
      case .backToTab: "Return to Tab"
      case .minimize: "Minimize"
      case .mute: "Mute"
      case .playPause: "Play"
      case .skipBack: "Back 10 Seconds"
      case .skipForward: "Forward 10 Seconds"
      }
    }

    var symbol: String {
      switch self {
      case .close: "xmark"
      case .backToTab: "pip.exit"
      case .minimize: "minus"
      case .mute: "speaker.wave.2.fill"
      case .playPause: "play.fill"
      case .skipBack: "gobackward.10"
      case .skipForward: "goforward.10"
      }
    }
  }

  @objc public static let videoCornerRadius: CGFloat = 12

  private let readState: () -> [String: NSNumber]?
  private let performAction: (String) -> Bool
  private var buttons: [Control: PictureInPictureGlassButton] = [:]
  private var tracking: NSTrackingArea?
  private var refreshTimer: Timer?
  private var hovered = false
  private var pointer: NSPoint?
  private var state: [String: NSNumber]?
  private var suspended = false
  private var appAppearanceObservation: NSKeyValueObservation?
  private let progress = PictureInPictureProgress()
  private let elapsed = NSTextField(labelWithString: "")
  private let remaining = NSTextField(labelWithString: "")
  private var timeline: (position: Double, duration: Double)?
  private var timelineFrame: String?
  @objc public var seekVideo: ((Double, String) -> Bool)?
  private let captionBar = NSView()
  private let captionLabel = NSTextField(wrappingLabelWithString: "")
  private var captionEnabled = false
  private var captionTimer: Timer?
  private var captionFrame: String?
  private var pendingCaption: (id: String, sentAt: TimeInterval)?
  @objc public var requestCaptions: ((String, String?) -> Bool)?
  #if DEBUG
  private var reduceTransparencyOverride: Bool?
  private var appearanceOverridden = false
  #endif

  public override var isFlipped: Bool { true }

  @objc(initWithFrame:readState:performAction:)
  public init(frame: NSRect, readState: @escaping () -> [String: NSNumber]?, performAction: @escaping (String) -> Bool) {
    self.readState = readState
    self.performAction = performAction
    super.init(frame: frame)
    autoresizingMask = [.width, .height]
    captionBar.wantsLayer = true
    captionBar.layer?.cornerRadius = 4
    captionBar.isHidden = true
    captionLabel.textColor = .white
    captionLabel.alignment = .center
    captionLabel.cell?.truncatesLastVisibleLine = true
    captionBar.addSubview(captionLabel)
    addSubview(captionBar)
    for field in [elapsed, remaining] {
      field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
      field.textColor = .white
      field.isHidden = true
      field.shadow = NSShadow()
      field.shadow?.shadowColor = .black
      field.shadow?.shadowBlurRadius = 3
      addSubview(field)
    }
    remaining.alignment = .right
    progress.isHidden = true
    addSubview(progress)
    progress.seek = { [weak self] fraction in
      guard let self, let timeline, let timelineFrame,
            seekVideo?(fraction, timelineFrame) == true else { return false }
      self.timeline = (fraction * timeline.duration, timeline.duration)
      pendingCaption = nil
      updateTimeline()
      refreshCaptions()
      return true
    }
    progress.previewChanged = { [weak self] in self?.updateTimeline() }
    progress.scrubEnded = { [weak self] point in
      guard let self, !NSPointInRect(convert(point, from: nil), bounds) else { return }
      pointer = nil
      reveal(false)
    }
    for control in Control.allCases {
      let button = PictureInPictureGlassButton()
      button.invoke = { [weak self] in
        guard let self else { return false }
        let performed = self.performAction(control.rawValue)
        self.refresh()
        return performed
      }
      button.setSymbol(control.symbol, label: control.label, pointSize: symbolSize(for: control))
      button.isHidden = true
      buttons[control] = button
      addSubview(button)
    }
    needsLayout = true
  }

  public required init?(coder: NSCoder) { nil }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let center = NSWorkspace.shared.notificationCenter
    let name = NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
    center.removeObserver(self, name: name, object: nil)
    updateCaptionTimer()
    guard window != nil else {
      appAppearanceObservation = nil
      reveal(false)
      return
    }
    center.addObserver(self, selector: #selector(accessibilityDisplayChanged(_:)), name: name, object: nil)
    appAppearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
      MainActor.assumeIsolated { self?.followAppAppearance() }
    }
    followAppAppearance()
    refreshAppearance()
  }

  private func followAppAppearance() {
    #if DEBUG
    if appearanceOverridden { return }
    #endif
    appearance = NSApp.effectiveAppearance
  }

  public override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refreshAppearance()
  }

  public override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let next = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self)
    addTrackingArea(next)
    tracking = next
  }

  public override func mouseEntered(with event: NSEvent) {
    pointer = convert(event.locationInWindow, from: nil)
    reveal(true)
  }

  public override func mouseMoved(with event: NSEvent) {
    pointer = convert(event.locationInWindow, from: nil)
    reveal(true)
  }

  public override func mouseExited(with event: NSEvent) {
    pointer = nil
    if progress.preview == nil { reveal(false) }
  }

  @objc public func setStashed(_ stashed: Bool) {
    guard suspended != stashed else { return }
    suspended = stashed
    if stashed { reveal(false) }
    updateCaptionTimer()
  }

  @objc public func clearCaptions() {
    pendingCaption = nil
    captionFrame = nil
    timeline = nil
    timelineFrame = nil
    updateTimeline()
    updateCaption("", enabled: false)
  }

  private func dropStaleCaption() {
    pendingCaption = nil
    captionFrame = nil
    updateCaption("", enabled: false)
  }

  @objc(receiveCaption:enabled:request:frame:position:duration:)
  public func receiveCaption(_ text: String, enabled: Bool, request: String, frame: String, position: Double, duration: Double) {
    guard !suspended, window?.isVisible == true, pendingCaption?.id == request else { return }
    pendingCaption = nil
    captionFrame = frame
    timeline = position.isFinite && duration.isFinite && duration > 0
      ? (min(duration, max(0, position)), duration) : nil
    timelineFrame = timeline == nil ? nil : frame
    updateTimeline()
    updateCaption(enabled ? text : "", enabled: enabled)
  }

  private func updateCaption(_ text: String, enabled: Bool) {
    captionEnabled = enabled
    guard captionLabel.stringValue != text else { return }
    captionLabel.stringValue = text
    captionBar.isHidden = text.isEmpty
    needsLayout = true
  }

  private func updateCaptionTimer() {
    guard window != nil, !suspended, requestCaptions != nil else {
      captionTimer?.invalidate()
      captionTimer = nil
      clearCaptions()
      return
    }
    guard captionTimer == nil else { return }
    let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self else {
          timer.invalidate()
          return
        }
        self.refreshCaptions()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    captionTimer = timer
    refreshCaptions()
  }

  private func refreshCaptions() {
    guard window?.isVisible == true else {
      clearCaptions()
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    if let pendingCaption {
      guard now - pendingCaption.sentAt >= 0.45 else { return }
      dropStaleCaption()
    }
    let request = UUID().uuidString
    pendingCaption = (request, now)
    if requestCaptions?(request, captionFrame) != true { clearCaptions() }
  }

  private func layoutCaption() {
    guard !captionBar.isHidden else { return }
    let horizontalInset: CGFloat = 40
    let bottomInset: CGFloat = progress.isHidden ? 8 : (elapsed.isHidden ? 25 : 43)
    let padding = NSSize(width: 8, height: 4)
    let fieldPadding = NSSize(width: 8, height: 3)
    let availableWidth = max(1, bounds.width - 2 * (horizontalInset + padding.width))
    let font = NSFont.systemFont(ofSize: min(28, max(12, (bounds.height * 0.08).rounded())), weight: .semibold)
    let lineHeight = ceil(font.ascender - font.descender + font.leading)
    let lines = min(3, max(1, Int(bounds.height * 0.42 / lineHeight)))
    let text = (captionLabel.stringValue as NSString).boundingRect(
      with: NSSize(width: max(1, availableWidth - fieldPadding.width), height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      attributes: [.font: font]
    )
    let width = min(availableWidth, ceil(text.width) + fieldPadding.width)
    let height = min(lineHeight * CGFloat(lines), ceil(text.height)) + fieldPadding.height
    let barWidth = width + 2 * padding.width
    let barHeight = height + 2 * padding.height
    captionLabel.font = font
    captionLabel.maximumNumberOfLines = lines
    captionLabel.frame = NSRect(x: padding.width, y: padding.height, width: width, height: height)
    captionBar.frame = NSRect(x: ((bounds.width - barWidth) / 2).rounded(),
                              y: bounds.height - bottomInset - barHeight, width: barWidth, height: barHeight)
  }

  @objc public func target(at point: NSPoint) -> NSView? {
    guard hovered, !suspended, state != nil else { return nil }
    let local = convert(point, from: superview)
    if !progress.isHidden && progress.canSeek && NSPointInRect(local, progress.frame) { return progress }
    return buttons.values.first { button in
      !button.isHidden && button.containsPoint(convert(local, to: button))
    }
  }

  public override func layout() {
    super.layout()
    let width = bounds.width
    let height = bounds.height
    let inset: CGFloat = 8
    let size: CGFloat = 28
    let centerSize: CGFloat = min(44, max(24, height - 2 * (inset + size + 2)))
    buttons[.close]?.frame = NSRect(x: inset, y: inset, width: size, height: size)
    buttons[.backToTab]?.frame = NSRect(x: width - inset - size, y: inset, width: size, height: size)
    let minimizeX = width - inset - 2 * size - 6
    let compact = minimizeX < inset + size + 6
    buttons[.minimize]?.frame = NSRect(x: compact ? inset : minimizeX,
                                      y: compact ? height - inset - size : inset,
                                      width: size, height: size)
    let muteLift: CGFloat = timeline == nil ? 36 : width >= 400 ? 76 : 64
    buttons[.mute]?.frame = NSRect(x: width - inset - size, y: height - muteLift, width: size, height: size)
    buttons[.playPause]?.frame = NSRect(x: ((width - centerSize) / 2).rounded(), y: ((height - centerSize) / 2).rounded(),
                                       width: centerSize, height: centerSize)
    let skipSize: CGFloat = 32
    let skipOffset = centerSize / 2 + 12 + skipSize / 2
    for (control, direction) in [(Control.skipBack, -1.0), (.skipForward, 1.0)] {
      buttons[control]?.frame = NSRect(x: (width / 2 + direction * skipOffset - skipSize / 2).rounded(),
                                      y: ((height - skipSize) / 2).rounded(), width: skipSize, height: skipSize)
    }
    progress.trackHeight = width < 280 ? 3 : 5
    progress.frame = NSRect(x: 12, y: height - 24, width: max(0, width - 24), height: 22)
    elapsed.frame = NSRect(x: 12, y: height - 41, width: 80, height: 14)
    remaining.frame = NSRect(x: width - 92, y: height - 41, width: 80, height: 14)
    showControls(hovered && state?["controlsHidden"]?.boolValue == true)
    layoutCaption()
  }

  private func symbolSize(for control: Control) -> CGFloat {
    switch control {
    case .playPause: 18
    case .skipBack, .skipForward: 16
    default: 12
    }
  }

  private func reveal(_ reveal: Bool) {
    let next = reveal && !suspended
    if hovered == next {
      updateButtonHover()
      return
    }
    hovered = next
    if next {
      refresh()
      let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] timer in
        MainActor.assumeIsolated {
          guard let self else {
            timer.invalidate()
            return
          }
          self.refresh()
        }
      }
      RunLoop.main.add(timer, forMode: .common)
      refreshTimer = timer
    } else {
      refreshTimer?.invalidate()
      refreshTimer = nil
      state = nil
      progress.cancelScrub()
      showControls(false)
    }
  }

  private func refresh() {
    guard hovered else { return }
    if window?.isVisible == false {
      pointer = nil
      reveal(false)
      return
    }
    let next = readState()
    if state == next { return }
    state = next
    let playing = next?["playing"]?.boolValue ?? false
    let muted = next?["muted"]?.boolValue ?? false
    buttons[.playPause]?.setSymbol(playing ? "pause.fill" : "play.fill", label: playing ? "Pause" : "Play", pointSize: symbolSize(for: .playPause))
    buttons[.mute]?.setSymbol(muted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: muted ? "Unmute" : "Mute", pointSize: symbolSize(for: .mute))
    showControls(next?["controlsHidden"]?.boolValue == true)
    needsLayout = true
  }

  private func showControls(_ show: Bool) {
    for (control, button) in buttons {
      let available: Bool
      switch control {
      case .playPause: available = state?["playPause"]?.boolValue == true
      case .skipBack, .skipForward: available = bounds.width >= 280 && timeline != nil
      case .mute: available = bounds.width >= 280
      default: available = true
      }
      button.isHidden = !show || !available
    }
    let hideProgress = !show || timeline == nil
    let hideTimes = hideProgress || bounds.width < 400
    if progress.isHidden != hideProgress || elapsed.isHidden != hideTimes { needsLayout = true }
    progress.isHidden = hideProgress
    elapsed.isHidden = hideTimes
    remaining.isHidden = hideTimes
    updateButtonHover()
  }

  private func updateTimeline() {
    let show = hovered && state?["controlsHidden"]?.boolValue == true
    let canSeek = timeline != nil
    if progress.canSeek != canSeek { needsLayout = true }
    progress.canSeek = canSeek
    if let timeline {
      let fraction = progress.preview ?? timeline.position / timeline.duration
      let position = fraction * timeline.duration
      progress.fraction = fraction
      elapsed.stringValue = Self.timestamp(position)
      remaining.stringValue = "−" + Self.timestamp(timeline.duration - position)
    }
    showControls(show)
  }

  private static func timestamp(_ value: Double) -> String {
    let seconds = Int(min(359_999_999, max(0, value.rounded(.down))))
    return seconds >= 3600
      ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
      : String(format: "%d:%02d", seconds / 60, seconds % 60)
  }

  private func updateButtonHover() {
    for button in buttons.values {
      button.isHovered = hovered && !button.isHidden && (pointer.map { button.containsPoint(convert($0, to: button)) } ?? false)
    }
  }

  private var reduceTransparency: Bool {
    #if DEBUG
    if let reduceTransparencyOverride { return reduceTransparencyOverride }
    #endif
    return NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
  }

  private var darkAppearance: Bool {
    effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
  }

  @objc private func accessibilityDisplayChanged(_ notification: Notification) {
    refreshAppearance()
  }

  private func refreshAppearance() {
    let dark = darkAppearance
    let opaque = reduceTransparency
    progress.solidTrack = opaque
    captionBar.layer?.backgroundColor = NSColor(white: 0, alpha: opaque ? 1 : 0.82).cgColor
    for button in buttons.values {
      button.setAppearance(dark: dark, opaque: opaque)
    }
  }

  #if DEBUG
  @objc public func inspect(_ command: String) -> [String: Any]? {
    switch command {
    case "light", "dark", "reduced":
      appearanceOverridden = true
      appearance = NSAppearance(named: command == "dark" ? .darkAqua : .aqua)
      reduceTransparencyOverride = command == "reduced"
      reveal(true)
      refreshAppearance()
    case "hover":
      reveal(true)
      layoutSubtreeIfNeeded()
      pointer = buttons[.close].map { NSPoint(x: $0.frame.midX, y: $0.frame.midY) }
      updateButtonHover()
    case "rest":
      reveal(false)
      appearanceOverridden = false
      followAppAppearance()
      reduceTransparencyOverride = nil
      refreshAppearance()
    case "":
      break
    default:
      return nil
    }
    layoutSubtreeIfNeeded()
    let frames = buttons.reduce(into: [String: [CGFloat]]()) { frames, entry in
      let rect = entry.value.frame
      frames[entry.key.rawValue] = [rect.minX, rect.minY, rect.width, rect.height]
    }
    return [
      "glass": buttons.values.allSatisfy { $0.glass.superview === $0 },
      "appActive": NSApp.isActive,
      "keyWindow": window?.isKeyWindow == true,
      "hoveredControl": buttons.first { $0.value.isHovered }?.key.rawValue ?? "",
      "glassSurfaces": glassSurfaces(),
      "glassVisible": buttons.values.contains { !$0.isHidden && !$0.glass.isHidden },
      "opaqueControls": buttons.values.allSatisfy { $0.layer?.backgroundColor?.alpha == 1 },
      "engineControlsHidden": readState()?["controlsHidden"]?.boolValue == true,
      "hovered": hovered,
      "suspended": suspended,
      "state": state ?? [:],
      "shown": buttons.filter { !$0.value.isHidden }.map(\.key.rawValue).sorted(),
      "appearance": reduceTransparency ? "reduced" : darkAppearance ? "dark" : "light",
      "size": [bounds.width, bounds.height],
      "buttons": frames,
      "progress": [
        "visible": !progress.isHidden,
        "trackHeight": progress.trackHeight,
        "timesVisible": !elapsed.isHidden && !remaining.isHidden,
        "elapsed": elapsed.stringValue,
        "remaining": remaining.stringValue,
        "frame": [progress.frame.minX, progress.frame.minY, progress.frame.width, progress.frame.height],
      ],
      "caption": ["enabled": captionEnabled, "text": captionLabel.stringValue, "visible": !captionBar.isHidden],
    ]
  }

  private func glassSurfaces() -> [String: [String: Bool]] {
    guard let root = window?.contentView?.superview?.layer ?? window?.contentView?.layer else { return [:] }
    func descendants(_ layer: CALayer) -> [CALayer] {
      [layer] + (layer.sublayers ?? []).flatMap(descendants)
    }
    func path(_ layer: CALayer) -> [CALayer] {
      var branch = [layer]
      while let current = branch.last, current !== root, let parent = current.superlayer {
        branch.append(parent)
      }
      return branch.last === root ? branch.reversed() : []
    }
    func above(_ upper: [CALayer], _ lower: [CALayer]) -> Bool {
      let shared = zip(upper, lower).prefix { $0.0 === $0.1 }.count
      guard shared > 0, shared < upper.count, shared < lower.count else { return false }
      let a = upper[shared], b = lower[shared]
      if a.zPosition != b.zPosition { return a.zPosition > b.zPosition }
      let siblings = upper[shared - 1].sublayers ?? []
      guard let aIndex = siblings.firstIndex(of: a), let bIndex = siblings.firstIndex(of: b) else { return false }
      return aIndex > bIndex
    }
    let layers = descendants(root)
    let videoLayers = layers.filter { NSStringFromClass(type(of: $0)) == "CALayerHost" }
    let opaqueLayers = layers.filter { $0.backgroundColor?.alpha == 1 }
    func drawnRect(_ layer: CALayer) -> CGRect {
      var sized = layer
      while sized.bounds.isEmpty, let parent = sized.superlayer, parent !== root { sized = parent }
      return sized.convert(sized.bounds, to: root)
    }
    func isVisible(_ branch: [CALayer]) -> Bool {
      !branch.isEmpty && branch.allSatisfy { !$0.isHidden && $0.opacity > 0 }
    }
    var surfaces = buttons.filter { !$0.value.isHidden }.map { ($0.key.rawValue, $0.value.glass) }
    if !progress.isHidden { surfaces.append(("progress", progress.glass)) }
    return Dictionary(uniqueKeysWithValues: surfaces.map { name, glass in
      guard let layer = glass.layer else { return (name, ["active": false, "aboveVideo": false]) }
      let branch = path(layer)
      let rect = layer.convert(layer.bounds, to: root)
      let visible = !glass.isHiddenOrHasHiddenAncestor && NSContainsRect(glass.visibleRect, glass.bounds)
        && isVisible(branch)
      let backdrop = descendants(layer).contains { layer in
        NSStringFromClass(type(of: layer)) == "CABackdropLayer" &&
          !layer.isHidden && layer.opacity > 0 &&
          (layer.filters ?? []).contains { String(describing: $0) == "glassBackground" }
      }
      let aboveVideo = videoLayers.contains {
        let videoBranch = path($0)
        return isVisible(videoBranch) && drawnRect($0).intersects(rect) && above(branch, videoBranch)
      }
      let occluded = opaqueLayers.contains {
        let coveringBranch = path($0)
        return isVisible(coveringBranch) && $0.convert($0.bounds, to: root).contains(rect) && above(coveringBranch, branch)
      }
      return (name, ["active": visible && !occluded && backdrop && glass.style == .clear && glass.tintColor == nil,
                     "aboveVideo": aboveVideo])
    })
  }

  @objc public func seekPoint(_ fraction: Double) -> NSValue? {
    reveal(true)
    layoutSubtreeIfNeeded()
    guard !progress.isHidden, progress.canSeek, (0...1).contains(fraction) else { return nil }
    return NSValue(point: progress.convert(NSPoint(x: progress.bounds.width * fraction, y: progress.bounds.midY), to: nil))
  }
  #endif

  @objc public func centerOfControl(_ name: String) -> NSValue? {
    reveal(true)
    layoutSubtreeIfNeeded()
    guard let control = Control(rawValue: name), let button = buttons[control], !button.isHidden else { return nil }
    return NSValue(point: convert(NSPoint(x: button.frame.midX, y: button.frame.midY), to: nil))
  }
}

@MainActor
private final class PictureInPictureGlassButton: NSView {
  let glass = NSGlassEffectView()
  private let glassIcon = NSImageView()
  private let solidIcon = NSImageView()
  private var dark = false
  private var solid = false
  private var pressed = false
  var invoke: (() -> Bool)?
  var isHovered = false {
    didSet { if oldValue != isHovered { refreshSurface() } }
  }

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    glass.style = .clear
    glass.contentView = glassIcon
    for icon in [glassIcon, solidIcon] {
      icon.imageScaling = .scaleNone
      icon.contentTintColor = .white
      icon.setAccessibilityElement(false)
    }
    addSubview(glass)
    addSubview(solidIcon)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    glass.frame = bounds
    glass.cornerRadius = bounds.height / 2
    glassIcon.frame = glass.bounds
    solidIcon.frame = bounds
    layer?.cornerRadius = bounds.height / 2
  }

  func containsPoint(_ point: NSPoint) -> Bool {
    hypot(point.x - bounds.midX, point.y - bounds.midY) <= bounds.width / 2
  }

  func setSymbol(_ name: String, label: String, pointSize: CGFloat) {
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: pointSize, weight: .semibold))
    glassIcon.image = image
    solidIcon.image = image
    setAccessibilityLabel(label)
    toolTip = label
  }

  func setAppearance(dark: Bool, opaque: Bool) {
    self.dark = dark
    self.solid = opaque
    refreshSurface()
  }

  private func refreshSurface() {
    glass.isHidden = solid
    solidIcon.isHidden = !solid
    layer?.backgroundColor = solid ? NSColor(white: isHovered ? (dark ? 0.25 : 0.33) : (dark ? 0.12 : 0.22), alpha: 1).cgColor : nil
    glassIcon.alphaValue = pressed ? 0.72 : isHovered ? 1 : 0.90
    solidIcon.alphaValue = pressed ? 0.72 : 1
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }

  override func mouseDown(with event: NSEvent) {
    pressed = true
    refreshSurface()
  }

  override func mouseUp(with event: NSEvent) {
    let click = pressed && !isHidden && containsPoint(convert(event.locationInWindow, from: nil))
    pressed = false
    refreshSurface()
    if click { _ = invoke?() }
  }

  override func mouseDragged(with event: NSEvent) {}

  override func accessibilityPerformPress() -> Bool {
    !isHidden && (invoke?() ?? false)
  }
}

@MainActor
private final class PictureInPictureProgress: NSView {
  let glass = NSGlassEffectView()
  private let track = NSView()
  private let fill = NSView()
  var seek: ((Double) -> Bool)?
  var previewChanged: (() -> Void)?
  var scrubEnded: ((NSPoint) -> Void)?
  private(set) var preview: Double?
  var canSeek = false
  var trackHeight: CGFloat = 5 { didSet { if oldValue != trackHeight { needsLayout = true } } }
  var fraction: Double = 0 { didSet { if oldValue != fraction { needsLayout = true } } }
  var solidTrack = false { didSet { updateAppearance() } }

  init() {
    super.init(frame: .zero)
    track.wantsLayer = true
    fill.wantsLayer = true
    glass.style = .clear
    glass.contentView = track
    track.addSubview(fill)
    addSubview(glass)
    updateAppearance()
    setAccessibilityElement(true)
    setAccessibilityRole(.slider)
    setAccessibilityLabel("Playback Position")
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    glass.frame = NSRect(x: 0, y: bounds.midY - trackHeight / 2, width: bounds.width, height: trackHeight)
    glass.cornerRadius = trackHeight / 2
    track.frame = solidTrack ? glass.frame : glass.bounds
    track.layer?.cornerRadius = trackHeight / 2
    track.layer?.masksToBounds = true
    fill.frame = NSRect(x: 0, y: 0, width: track.bounds.width * fraction, height: trackHeight)
  }

  private func updateAppearance() {
    if solidTrack {
      glass.contentView = nil
      if track.superview !== self { addSubview(track) }
    } else if glass.contentView !== track {
      glass.contentView = track
    }
    glass.isHidden = solidTrack
    track.layer?.backgroundColor = NSColor(white: solidTrack ? 0.25 : 1, alpha: solidTrack ? 1 : 0.28).cgColor
    needsLayout = true
    fill.layer?.backgroundColor = NSColor.white.cgColor
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }

  private func fraction(at event: NSEvent) -> Double {
    min(1, max(0, convert(event.locationInWindow, from: nil).x / max(1, bounds.width)))
  }

  func cancelScrub() {
    guard preview != nil else { return }
    preview = nil
    previewChanged?()
  }

  override func mouseDown(with event: NSEvent) {
    guard canSeek else { return }
    preview = fraction(at: event)
    previewChanged?()
  }

  override func mouseDragged(with event: NSEvent) {
    guard preview != nil else { return }
    preview = fraction(at: event)
    previewChanged?()
  }

  override func mouseUp(with event: NSEvent) {
    guard preview != nil else { return }
    preview = nil
    if seek?(fraction(at: event)) != true { previewChanged?() }
    scrubEnded?(event.locationInWindow)
  }

  override func accessibilityValue() -> Any? { NSNumber(value: fraction) }
  override func accessibilityMinValue() -> Any? { NSNumber(value: 0) }
  override func accessibilityMaxValue() -> Any? { NSNumber(value: 1) }

  override func setAccessibilityValue(_ value: Any?) {
    guard canSeek, let number = value as? NSNumber, number.doubleValue.isFinite else { return }
    _ = seek?(min(1, max(0, number.doubleValue)))
  }

  override func accessibilityPerformIncrement() -> Bool {
    canSeek && (seek?(min(1, fraction + 0.05)) ?? false)
  }

  override func accessibilityPerformDecrement() -> Bool {
    canSeek && (seek?(max(0, fraction - 0.05)) ?? false)
  }
}
