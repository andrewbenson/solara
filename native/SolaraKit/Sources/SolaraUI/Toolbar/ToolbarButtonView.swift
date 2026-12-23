import AppKit

extension NSView {
  func isHitBy(_ event: NSEvent) -> Bool { isHitAt(event.locationInWindow) }

  func isHitAt(_ point: NSPoint) -> Bool {
    guard !FullScreenIslandCoverage.contains(point, in: window, for: self) else { return false }
    guard let frame = window?.contentView?.superview, let hit = frame.hitTest(point) else { return true }
    return hit === self || hit.isDescendant(of: self)
  }
}

final class ToolbarButtonView: NSView {
  var state: ToolbarButtonState { didSet { if state != oldValue { apply() } } }
  var palette: ToolbarPaletteState { didSet { if palette != oldValue { apply() } } }
  var onClick: (ToolbarClick) -> Void = { _ in }
  var supportsAccessibilityPress = false
  var forcedHover = false { didSet { apply() } }

  private let plate = CALayer()
  private let image = NSImageView()
  private let title = NSTextField(labelWithString: "")
  static let labelFont = NSFont.systemFont(ofSize: 12, weight: .medium)
  static let labelPadding: CGFloat = 10
  static let labelGap: CGFloat = 4
  private var badge: CornerBadge?
  static let badgeFont = NSFont.systemFont(ofSize: 8.5, weight: .bold)
  private struct Symbol: Equatable {
    let name: String
    let size: CGFloat
    let weight: NSFont.Weight
    let description: String?
  }

  private var shownSymbol: Symbol?
  private var decoded: (uri: String, image: NSImage?)?
  private var hovered = false
  private var pressed = false
  private var longPressTimer: Timer?
  private var longPressFired = false
  private var tracking: NSTrackingArea?

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }

  private var extensionAction: Bool { state.id.hasPrefix("ext:") || state.id == "ext-overflow" || state.id == "ext-cast" }

  override var acceptsFirstResponder: Bool { extensionAction && enabled && !isHiddenOrHasHiddenAncestor }
  override var needsPanelToBecomeKey: Bool { extensionAction ? false : super.needsPanelToBecomeKey }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { extensionAction && enabled }

  override var canBecomeKeyView: Bool { extensionAction ? acceptsFirstResponder && super.canBecomeKeyView : super.canBecomeKeyView }
  override var focusRingMaskBounds: NSRect { extensionAction ? plate.frame : super.focusRingMaskBounds }

  override func drawFocusRingMask() {
    guard extensionAction else { return super.drawFocusRingMask() }
    NSColor.black.setFill()
    NSBezierPath(roundedRect: plate.frame, xRadius: CGFloat(state.radius ?? 7), yRadius: CGFloat(state.radius ?? 7)).fill()
  }

  override func becomeFirstResponder() -> Bool {
    guard extensionAction else { return super.becomeFirstResponder() }
    guard acceptsFirstResponder else { return false }
    needsDisplay = true
    noteFocusRingMaskChanged()
    return true
  }

  override func resignFirstResponder() -> Bool {
    guard extensionAction else { return super.resignFirstResponder() }
    needsDisplay = true
    noteFocusRingMaskChanged()
    return true
  }

  override func isAccessibilityEnabled() -> Bool {
    supportsAccessibilityPress ? enabled : super.isAccessibilityEnabled()
  }

  override func accessibilityPerformPress() -> Bool {
    guard extensionAction || supportsAccessibilityPress, enabled, !isHiddenOrHasHiddenAncestor else { return false }
    onClick(ToolbarClick(id: state.id, kind: .press))
    return true
  }

  override func accessibilityPerformShowMenu() -> Bool {
    guard extensionAction, enabled, state.menu == true, !isHiddenOrHasHiddenAncestor else { return false }
    onClick(ToolbarClick(id: state.id, kind: .menu))
    return true
  }

  override func keyDown(with event: NSEvent) {
    guard extensionAction, enabled else { return super.keyDown(with: event) }
    let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if event.keyCode == 48, modifiers.isEmpty || modifiers == .shift {
      if modifiers == .shift { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
      return
    }
    if event.keyCode == 109, modifiers == .shift, accessibilityPerformShowMenu() { return }
    if event.keyCode == 110, modifiers.isEmpty, accessibilityPerformShowMenu() { return }
    if [36, 49, 76].contains(event.keyCode), modifiers.isEmpty {
      if !event.isARepeat { _ = accessibilityPerformPress() }
      return
    }
    super.keyDown(with: event)
  }

  var box: CGFloat { CGFloat(state.box ?? 30) }

  var width: CGFloat {
    guard let label = state.label else { return box }
    let text = ceil((label as NSString).size(withAttributes: [.font: ToolbarButtonView.labelFont]).width)
    let glyph = state.icon.isEmpty ? 0 : CGFloat(state.size ?? 15) + ToolbarButtonView.labelGap
    return text + glyph + 2 * ToolbarButtonView.labelPadding
  }

  init(state: ToolbarButtonState, palette: ToolbarPaletteState) {
    self.state = state
    self.palette = palette
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(plate)
    image.imageScaling = .scaleNone
    addSubview(image)
    title.font = ToolbarButtonView.labelFont
    title.isHidden = true
    addSubview(title)
    apply()
    DevPointer.observe(self, #selector(devPointerChanged(_:)))
  }

  required init?(coder: NSCoder) { fatalError() }

  @objc private func devPointerChanged(_ note: Notification) {
    hovered = DevPointer.inside(self, note)
    apply()
  }

  var enabled: Bool { state.enabled ?? true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  override func mouseEntered(with event: NSEvent) {
    hovered = isHitBy(event) && bounds.contains(fullScreenPoint(event.locationInWindow))
    apply()
  }

  func recheckHover() {
    guard hovered, let window else { return }
    let inside = isHitAt(window.mouseLocationOutsideOfEventStream) && bounds.contains(fullScreenPoint(window.mouseLocationOutsideOfEventStream))
    if !inside {
      hovered = false
      apply()
    }
  }

  override func mouseExited(with event: NSEvent) {
    hovered = isHitBy(event) && bounds.contains(fullScreenPoint(event.locationInWindow))
    apply()
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard enabled || state.menu == true else { return nil }
    return super.hitTest(point) == nil ? nil : self
  }

  override func mouseDown(with event: NSEvent) {
    guard isHitBy(event) else { return super.mouseDown(with: event) }
    guard enabled else { return }
    if extensionAction, state.menu == true, event.modifierFlags.contains(.control) {
      pressed = false
      onClick(ToolbarClick(id: state.id, kind: .menu))
      return
    }
    pressed = true
    longPressFired = false
    apply()
    if state.longPress == true {
      longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, self.pressed else { return }
          self.longPressFired = true
          self.pressed = false
          self.apply()
          self.onClick(ToolbarClick(id: self.state.id, kind: .menu))
        }
      }
    }
  }

  func cancelPress() {
    longPressTimer?.invalidate()
    longPressTimer = nil
    guard pressed else { return }
    pressed = false
    apply()
  }

  override func mouseUp(with event: NSEvent) {
    longPressTimer?.invalidate()
    longPressTimer = nil
    let wasPressed = pressed
    pressed = false
    apply()
    guard wasPressed, !longPressFired, bounds.contains(fullScreenPoint(event.locationInWindow)) else { return }
    onClick(ToolbarClick(id: state.id, kind: .press, flags: event.modifierFlags))
  }

  override func rightMouseDown(with event: NSEvent) {
    guard state.menu == true, enabled, isHitBy(event) else { return super.rightMouseDown(with: event) }
    onClick(ToolbarClick(id: state.id, kind: .menu))
  }

  override func otherMouseDown(with event: NSEvent) {
    guard event.buttonNumber == 2, state.middle == true, enabled, isHitBy(event) else { return super.otherMouseDown(with: event) }
    onClick(ToolbarClick(id: state.id, kind: .middle, flags: event.modifierFlags))
  }

  override func layout() {
    super.layout()
    apply()
  }

  func apply() {
    focusRingType = extensionAction ? .exterior : .default
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let b = box
    let labeled = state.label != nil
    plate.frame = labeled ? bounds : CGRect(x: (bounds.width - b) / 2, y: (bounds.height - b) / 2, width: b, height: b)
    plate.cornerRadius = labeled ? bounds.height / 2 : CGFloat(state.radius ?? 7)
    let plain = state.plain == true
    let background: String? =
      plain || !enabled ? nil : pressed || state.active == true ? palette.pressed : (hovered || forcedHover) ? palette.hover : labeled ? palette.pill : nil
    plate.backgroundColor = toolbarColor(background)?.cgColor
    CATransaction.commit()
    let tint = toolbarColor(state.color) ?? toolbarColor(enabled ? palette.icon : palette.iconDisabled) ?? .labelColor
    title.isHidden = !labeled
    if let label = state.label {
      title.stringValue = label
      title.textColor = toolbarColor(palette.text) ?? .labelColor
      let size = title.fittingSize
      let glyph = state.icon.isEmpty ? 0 : CGFloat(state.size ?? 15)
      showSymbol(size: glyph, description: nil)
      image.imageScaling = .scaleNone
      image.contentTintColor = tint
      image.alphaValue = 1
      image.frame = CGRect(x: ToolbarButtonView.labelPadding, y: (bounds.height - glyph) / 2, width: glyph, height: glyph)
      let left = ToolbarButtonView.labelPadding + (glyph > 0 ? glyph + ToolbarButtonView.labelGap : 0)
      title.frame = CGRect(x: left, y: ((bounds.height - size.height) / 2 * 2).rounded() / 2, width: max(0, bounds.width - left - ToolbarButtonView.labelPadding + 2), height: size.height)
      applyBadge()
      toolTip = state.tooltip
      setAccessibilityLabel(state.tooltip ?? label)
      setAccessibilityRole(.button)
      return
    }
    if let picture = picture() {
      let side = CGFloat(state.imageSize ?? 16)
      shownSymbol = nil
      image.image = picture
      image.imageScaling = .scaleProportionallyUpOrDown
      image.contentTintColor = nil
      image.alphaValue = state.dimmed == true ? 0.45 : 1
      image.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
    } else {
      showSymbol(size: CGFloat(state.size ?? 15), description: state.tooltip)
      image.imageScaling = .scaleNone
      image.contentTintColor = tint
      image.alphaValue = 1
      image.frame = CGRect(x: (bounds.width - b) / 2, y: (bounds.height - b) / 2, width: b, height: b)
    }
    applyBadge()
    toolTip = state.tooltip
    setAccessibilityLabel(state.tooltip)
    setAccessibilityRole(.button)
  }

  private func showSymbol(size: CGFloat, description: String?) {
    let symbol = Symbol(name: state.icon, size: size, weight: Self.weight(state.weight), description: description)
    guard shownSymbol != symbol else { return }
    shownSymbol = symbol
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: symbol.weight)
    image.image = symbol.name.isEmpty ? nil : NSImage(systemSymbolName: symbol.name, accessibilityDescription: description)?.withSymbolConfiguration(config)
  }

  private func picture() -> NSImage? {
    guard let uri = state.image, !uri.isEmpty else { return nil }
    if let decoded, decoded.uri == uri { return decoded.image }
    let made = PromptBodyView.image(uri)
    decoded = (uri, made)
    return made
  }

  private func applyBadge() {
    guard let spec = state.badge, !spec.text.isEmpty else {
      badge?.removeFromSuperview()
      badge = nil
      return
    }
    let chip = badge ?? {
      let v = CornerBadge()
      addSubview(v)
      badge = v
      return v
    }()
    chip.show(ToolbarButtonView.badgeSpec(spec, text: toolbarColor(spec.textColor) ?? .white, fill: toolbarColor(spec.color) ?? .clear), in: bounds.size)
  }

  static func badgeSpec(_ badge: ToolbarBadgeState, text: NSColor, fill: NSColor) -> CornerBadgeSpec {
    CornerBadgeSpec(
      shape: .chip(text: badge.text, font: badgeFont, color: text, minWidth: 13, radius: 3),
      fill: fill, corner: .bottomTrailing, size: 11, outset: CGPoint(x: -1, y: -3))
  }

  static func weight(_ name: String?) -> NSFont.Weight {
    switch name {
    case "medium": .medium
    case "semibold": .semibold
    case "bold": .bold
    case "light": .light
    default: .regular
    }
  }
}
