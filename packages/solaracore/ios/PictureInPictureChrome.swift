import AppKit

@MainActor
@objc(SolaraPictureInPictureChrome)
public final class PictureInPictureChrome: NSView {
  private enum Control: String, CaseIterable {
    case close, backToTab, minimize, mute, playPause

    var label: String {
      switch self {
      case .close: "Close and Pause"
      case .backToTab: "Return to Tab"
      case .minimize: "Minimize"
      case .mute: "Mute"
      case .playPause: "Play"
      }
    }

    var symbol: String {
      switch self {
      case .close: "xmark"
      case .backToTab: "pip.exit"
      case .minimize: "minus"
      case .mute: "speaker.wave.2.fill"
      case .playPause: "play.fill"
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
    reveal(false)
  }

  @objc public func setStashed(_ stashed: Bool) {
    suspended = stashed
    if stashed { reveal(false) }
  }

  @objc public func target(at point: NSPoint) -> NSView? {
    guard hovered, !suspended, state != nil else { return nil }
    let local = convert(point, from: superview)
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
    buttons[.mute]?.frame = NSRect(x: width - inset - size, y: height - inset - size, width: size, height: size)
    buttons[.playPause]?.frame = NSRect(x: ((width - centerSize) / 2).rounded(), y: ((height - centerSize) / 2).rounded(),
                                       width: centerSize, height: centerSize)
    updateButtonHover()
  }

  private func symbolSize(for control: Control) -> CGFloat {
    control == .playPause ? 18 : 12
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
  }

  private func showControls(_ show: Bool) {
    for (control, button) in buttons {
      let playable = control != .playPause || state?["playPause"]?.boolValue == true
      button.isHidden = !show || !playable
    }
    updateButtonHover()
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
    ]
  }

  @objc public func testPoint(_ name: String) -> NSValue? {
    reveal(true)
    layoutSubtreeIfNeeded()
    guard let control = Control(rawValue: name), let button = buttons[control], !button.isHidden else { return nil }
    return NSValue(point: convert(NSPoint(x: button.frame.midX, y: button.frame.midY), to: nil))
  }
  #endif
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
    glass.tintColor = NSColor(white: dark ? 0.04 : 0.12, alpha: isHovered ? 0.37 : 0.20)
    layer?.backgroundColor = solid ? NSColor(white: isHovered ? (dark ? 0.25 : 0.33) : (dark ? 0.12 : 0.22), alpha: 1).cgColor : nil
    glassIcon.alphaValue = pressed ? 0.72 : 1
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

  override func accessibilityPerformPress() -> Bool {
    !isHidden && (invoke?() ?? false)
  }
}
