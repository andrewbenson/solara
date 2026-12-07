import AppKit
#if SOLARA_PROBES
import SolaraProbes
#endif

public struct SidebarUpdatePillState: Decodable, Equatable, Sendable {
  public var text: String
  public var tooltip: String?

  public init(text: String, tooltip: String? = nil) {
    self.text = text
    self.tooltip = tooltip
  }
}

public enum SidebarUpdatePillMetrics {
  public static let height: CGFloat = 30
  public static let gap: CGFloat = 8
  public static let band: CGFloat = height + gap
  public static let railHeight: CGFloat = 34
  public static let railBand: CGFloat = railHeight + gap
  public static let sideInset: CGFloat = 8
  public static let fontSize: CGFloat = 12

  public static func fill(dark: Bool, hovered: Bool, pressed: Bool) -> NSColor {
    let alpha: CGFloat = pressed ? (dark ? 0.2 : 0.13) : hovered ? (dark ? 0.15 : 0.1) : (dark ? 0.1 : 0.06)
    return NSColor(white: dark ? 1 : 0, alpha: alpha)
  }

  public static func edge(dark: Bool) -> NSColor { NSColor(white: dark ? 1 : 0, alpha: dark ? 0.08 : 0.05) }

  public static func glassTint(_ sidebar: NSColor, dark: Bool) -> NSColor { sidebar.withAlphaComponent(dark ? 0.55 : 0.5) }
}

@MainActor
final class SidebarUpdatePill: NSView {
  var onPress: (() -> Void)?
  private var glass: NSGlassEffectView?
  private let surface = SidebarUpdatePillSurface()
  private let label = NSTextField(labelWithString: "")
  private let icon = NSImageView()
  private var tracking: NSTrackingArea?
  private(set) var text = ""
  private var dark = true
  private var sidebar: NSColor?
  var hovered = false { didSet { if hovered != oldValue { paint() } } }
  private var pressed = false { didSet { if pressed != oldValue { paint() } } }

  var solidBase: CALayer { surface.base }
  var overlay: CALayer { surface.plate }

  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    addSubview(surface)
    label.font = .systemFont(ofSize: SidebarUpdatePillMetrics.fontSize, weight: .medium)
    label.alignment = .center
    label.lineBreakMode = .byTruncatingTail
    label.cell?.truncatesLastVisibleLine = true
    addSubview(label)
    icon.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
    icon.isHidden = true
    addSubview(icon)
    DevPointer.observe(self, #selector(devPointerChanged(_:)))
    #if SOLARA_PROBES
    ProbeCapture.shared.register(self) { $0.prepareForCapture() }
    #endif
  }

  required init?(coder: NSCoder) { fatalError() }

  func set(_ state: SidebarUpdatePillState, color: NSColor, dark: Bool, rail: Bool = false, sidebar: NSColor? = nil) {
    text = state.text
    label.stringValue = state.text
    label.textColor = color
    label.isHidden = rail
    icon.isHidden = !rail
    icon.contentTintColor = color
    toolTip = rail ? state.text : state.tooltip
    self.dark = dark
    self.sidebar = sidebar
    paint()
    needsLayout = true
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && frame.contains(point) ? self : nil }

  func recheckHover() {
    guard let window else { return hovered = false }
    hovered = !isHidden && isHitAt(window.mouseLocationOutsideOfEventStream) && bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
  }

  override func layout() {
    super.layout()
    let radius = bounds.height / 2
    if let glass {
      if glass.frame != bounds { glass.frame = bounds }
      if glass.cornerRadius != radius { glass.cornerRadius = radius }
    }
    surface.place(bounds, radius: radius)
    icon.frame = NSRect(x: ((bounds.width - 16) / 2).rounded(), y: ((bounds.height - 16) / 2).rounded(), width: 16, height: 16)
    let size = label.fittingSize
    let width = min(size.width, max(0, bounds.width - 16))
    label.frame = NSRect(x: ((bounds.width - width) / 2 * 2).rounded() / 2, y: ((bounds.height - size.height) / 2 * 2).rounded() / 2, width: width, height: size.height)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  @objc private func devPointerChanged(_ note: Notification) { hovered = DevPointer.inside(self, note) }

  override func mouseEntered(with event: NSEvent) { hovered = isHitBy(event) }
  override func mouseExited(with event: NSEvent) { hovered = false }
  override func mouseDown(with event: NSEvent) { pressed = true }

  override func mouseUp(with event: NSEvent) {
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    pressed = false
    if inside { onPress?() }
  }

  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .button }
  override func accessibilityLabel() -> String? { text }
  override func accessibilityHelp() -> String? { toolTip }
  override func accessibilityPerformPress() -> Bool {
    onPress?()
    return onPress != nil
  }

  #if SOLARA_PROBES
  private func prepareForCapture() -> ProbeCapture.Restore {
    guard let glass else { return {} }
    let glassHidden = glass.isHidden
    let baseHidden = surface.base.isHidden
    surface.base.isHidden = glassHidden && baseHidden
    glass.isHidden = true
    return { [surface] in
      glass.isHidden = glassHidden
      surface.base.isHidden = baseHidden
    }
  }
  #endif

  private func frostedGlass() -> NSGlassEffectView {
    if let glass { return glass }
    let made = NSGlassEffectView()
    made.style = .regular
    addSubview(made, positioned: .below, relativeTo: surface)
    glass = made
    needsLayout = true
    return made
  }

  private func paint() {
    let frosted = sidebar != nil && !SidebarDisplayOptions.reducesTransparency
    if frosted, let sidebar {
      let glass = frostedGlass()
      let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      if glass.appearance?.name != appearance?.name { glass.appearance = appearance }
      let tint = SidebarUpdatePillMetrics.glassTint(sidebar, dark: dark)
      if glass.tintColor != tint { glass.tintColor = tint }
    }
    if let glass, glass.isHidden == frosted { glass.isHidden = !frosted }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    surface.base.isHidden = sidebar == nil || frosted
    surface.base.backgroundColor = sidebar?.withAlphaComponent(1).cgColor
    surface.plate.backgroundColor = SidebarUpdatePillMetrics.fill(dark: dark, hovered: hovered, pressed: pressed).cgColor
    surface.plate.borderColor = SidebarUpdatePillMetrics.edge(dark: dark).cgColor
    CATransaction.commit()
  }
}

final class SidebarUpdatePillSurface: NSView {
  let base = CALayer()
  let plate = CALayer()
  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    for layer in [base, plate] {
      layer.actions = SurfaceLayer.noActions
      layer.cornerCurve = .continuous
      self.layer?.addSublayer(layer)
    }
    base.isHidden = true
    plate.borderWidth = 0.5
  }

  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  func place(_ rect: NSRect, radius: CGFloat) {
    frame = rect
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for layer in [base, plate] {
      layer.frame = bounds
      layer.cornerRadius = radius
    }
    CATransaction.commit()
  }
}
