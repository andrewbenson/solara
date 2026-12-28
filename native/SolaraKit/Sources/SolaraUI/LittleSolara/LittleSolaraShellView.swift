import AppKit

public enum LittleSolaraMetrics {
  public static let lightsCenter = CGPoint(x: 20, y: SmallBarMetrics.height / 2)

  public static func barFrame(in bounds: CGRect) -> CGRect {
    CGRect(x: 0, y: 0, width: bounds.width, height: SmallBarMetrics.height)
  }

  public static func cardFrame(in bounds: CGRect) -> CGRect {
    let inset = SmallBarMetrics.inset
    return CGRect(x: inset, y: SmallBarMetrics.height, width: max(0, bounds.width - 2 * inset), height: max(0, bounds.height - SmallBarMetrics.height - inset))
  }
}

@MainActor
public final class LittleSolaraShellView: NSView {
  public enum Slot: String, CaseIterable, Sendable {
    case backdrop
    case bar
    case page
    case overlay
  }

  public let windowId: String
  public let bar = SmallBarView()
  public let overlay = LittleSolaraOverlayView()
  public var onWindowChange: (() -> Void)?
  public var onResize: (() -> Void)?
  private let modalAccess = ShellModalAccessibility()
  private var panelShown = false
  private let strip = LittleSolaraDragStrip()
  private var mounted: [Slot: NSView] = [:]

  public override var isFlipped: Bool { true }

  public init(windowId: String) {
    self.windowId = windowId
    super.init(frame: .zero)
    wantsLayer = true
    strip.addSubview(bar)
    mount(.bar, strip)
    mount(.overlay, overlay)
  }

  required init?(coder: NSCoder) { fatalError() }

  public func view(in slot: Slot) -> NSView? { mounted[slot] }

  public var barFrame: CGRect { LittleSolaraMetrics.barFrame(in: bounds) }
  public var cardFrame: CGRect { LittleSolaraMetrics.cardFrame(in: bounds) }

  public func mount(_ slot: Slot, _ view: NSView?) {
    if let current = mounted[slot], current === view { return }
    mounted[slot]?.removeFromSuperview()
    mounted[slot] = view
    guard let view else { return }
    view.autoresizingMask = []
    let above = Slot.allCases.drop { $0 != slot }.dropFirst().lazy.compactMap { self.mounted[$0] }.first { $0.superview === self }
    if let above { addSubview(view, positioned: .below, relativeTo: above) } else { addSubview(view) }
    place(slot, view)
  }

  public override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    relayout()
    onResize?()
  }

  public override func layout() {
    super.layout()
    relayout()
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    modalAccess.update(window: window, overlay: overlay, shown: panelShown)
    onWindowChange?()
  }

  public func setCommandPanelModal(shown: Bool) {
    guard panelShown != shown else { return }
    panelShown = shown
    modalAccess.update(window: window, overlay: overlay, shown: shown)
  }

  public override func accessibilityChildren() -> [Any]? {
    guard panelShown else { return super.accessibilityChildren() }
    return modalAccess.children
  }

  public override func accessibilityHitTest(_ point: NSPoint) -> Any? {
    let (shown, target) = MainActor.assumeIsolated { (panelShown, modalAccess.target(at: point)) }
    guard shown else { return super.accessibilityHitTest(point) }
    return target?.accessibilityHitTest(point) ?? target ?? self
  }

  public override func hitTest(_ point: NSPoint) -> NSView? {
    guard frame.contains(point) else { return nil }
    let local = convert(point, from: superview)
    if let hit = overlay.hitTest(local) { return hit }
    if barFrame.contains(local) { return strip.hitTest(local) }
    return mounted[.page]?.hitTest(local)
  }

  public func followSpread(_ amount: CGFloat, finished: Bool, commit: Bool) {
    guard let page = mounted[.page], !page.bounds.isEmpty else { return }
    page.wantsLayer = true
    guard let layer = page.layer else { return }
    let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let progress = reduce ? 0 : PeekPinch.follow(amount).expand
    let pose = PeekPose.at(progress: 1, expand: progress, frame: cardFrame, container: bounds.size, from: nil, fade: reduce)
    let offset = CGPoint(x: layer.anchorPoint.x * page.bounds.width, y: layer.anchorPoint.y * page.bounds.height)
    var transform = CATransform3DMakeTranslation(pose.translateX + (page.bounds.midX - offset.x) * (1 - pose.scaleX),
      pose.translateY + (page.bounds.midY - offset.y) * (1 - pose.scaleY), 0)
    transform = CATransform3DScale(transform, pose.scaleX, pose.scaleY, 1)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.removeAnimation(forKey: "spread")
    let previous = layer.transform
    layer.transform = finished ? CATransform3DIdentity : transform
    if finished && !commit && !reduce {
      let spring = CASpringAnimation(keyPath: "transform")
      spring.fromValue = NSValue(caTransform3D: previous)
      spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
      spring.stiffness = PeekTiming.growStiffness
      spring.damping = PeekTiming.growDampingCoefficient
      spring.duration = spring.settlingDuration
      layer.add(spring, forKey: "spread")
    }
    CATransaction.commit()
  }

  private func relayout() {
    for (slot, view) in mounted { place(slot, view) }
    if bar.frame != strip.bounds { bar.frame = strip.bounds }
  }

  private func place(_ slot: Slot, _ view: NSView) {
    let frame: CGRect
    switch slot {
    case .bar: frame = barFrame
    case .page: frame = cardFrame
    case .overlay, .backdrop: frame = bounds
    }
    if view.frame != frame { view.frame = frame }
    if slot == .bar, bar.frame != view.bounds { bar.frame = view.bounds }
  }
}

public final class LittleSolaraOverlayView: NSView {
  public override var isFlipped: Bool { true }

  public override func hitTest(_ point: NSPoint) -> NSView? {
    guard let hit = super.hitTest(point), hit !== self else { return nil }
    return hit
  }
}

final class LittleSolaraDragStrip: NSView {
  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    guard let window else { return }
    var key = NSApp.keyWindow
    while let k = key, k !== window { key = k.parent }
    if key == nil, window.canBecomeKey, !event.modifierFlags.contains(.command) { window.makeKeyAndOrderFront(nil) }
    if event.clickCount == 2 { return }
    window.performDrag(with: event)
  }
}
