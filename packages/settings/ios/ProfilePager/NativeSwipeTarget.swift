import AppKit
import SolaraCore
import SolaraUI

final class NativeSwipeTarget: NSView, @preconcurrency ACSwipeTarget, @preconcurrency ACPagerPullSurface {
  var canSwipeBack = false
  var canSwipeForward = false
  var tracksUnavailableDirections = false
  var allowsVerticalMotion = false
  @objc var isPager = false
  weak var profileHost: ProfilePagerHost?
  private var indicator: ProfilePullIndicator?
  var pullProgress: Double { Double(indicator?.ring.strokeEnd ?? 0) }

  @objc(acceptsPull:) func acceptsPull(_ direction: Int32) -> Bool {
    isPager && !tracksUnavailableDirections && Int(direction) == -Int(ProfileMotion.axis) && profileHost?.canPull == true
  }

  @objc var coversPage = false
  var measuredWidth: (() -> CGFloat)?
  var onSwipe: (([String: Any]) -> Void)?
  var onPagerState: (([String: Any]) -> Void)?
  private(set) var pager: ACPager?

  @objc var hasNativePager: Bool { pager != nil }
  var pageWidth: Double {
    let width = measuredWidth?() ?? 0
    return Double(width > 0 ? width : bounds.width)
  }
  var surfaceWindow: NSWindow? { window }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      ACSwipe.addTarget(self)
    } else {
      pager?.input(from: self, phase: "cancelled", distance: 0, direction: 0, timestamp: 0)
      ACSwipe.removeTarget(self)
    }
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    if let window { indicator?.setScale(window.backingScaleFactor) }
  }

  func swipeEvent(_ event: [String: Any]) {
    onSwipe?(event)
  }

  @objc(pagerInput:distance:direction:timestamp:)
  func pagerInput(_ phase: String, distance: CGFloat, direction: Int32, timestamp: TimeInterval) {
    pager?.input(from: self, phase: phase, distance: Double(distance), direction: Int(direction) * Int(ProfileMotion.axis), timestamp: timestamp)
  }

  func use(_ next: ACPager?) {
    guard next !== pager else { return }
    let old = pager
    pager = next
    old?.detach(self)
    next?.attach(self)
  }

  func trackPull(stretch: Double, time: TimeInterval) {
    guard let host = profileHost, let window, !isHiddenOrHasHiddenAncestor, host.pullUnobstructed else { return cancelPull() }
    if indicator == nil {
      guard host.canPull, let palette = host.pullPalette(strip: self !== host.sidebarTarget) else { return }
      wantsLayer = true
      guard let layer else { return }
      indicator = ProfilePullIndicator(parent: layer, palette: palette, scale: window.backingScaleFactor)
      for name in [TabDragSession.changed, NSWindow.willBeginSheetNotification] {
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)), name: name, object: nil)
      }
    }
    indicator?.update(stretch: stretch, time: time)
  }

  @objc private func interrupted(_ note: Notification) {
    pager?.input(from: self, phase: "cancelled", distance: 0, direction: 0, timestamp: 0)
  }

  private func cancelPull() {
    finishPull(released: false, time: 0)
  }

  func finishPull(released: Bool, time: TimeInterval) {
    guard let indicator else { return }
    for name in [TabDragSession.changed, NSWindow.willBeginSheetNotification] {
      NotificationCenter.default.removeObserver(self, name: name, object: nil)
    }
    self.indicator = nil
    indicator.hide()
    let allowed = released && window != nil && !isHiddenOrHasHiddenAncestor && profileHost?.canPull == true
    if indicator.pull.finish(time: time, released: released, allowed: allowed), let host = profileHost {
      NativeWorkspaceCommands.perform("newProfile", windowId: host.windowId)
    }
  }

  func pagerMoved(_ position: Double) {}

  func pagerChanged(_ event: [String: Any]) {
    onPagerState?(event)
  }
}

@MainActor
private final class ProfilePullIndicator {
  var pull = ProfilePull()
  let ring = CAShapeLayer()
  private let disc = CALayer()
  private let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  private var edge: CGFloat {
    let bounds = disc.superlayer?.bounds ?? .zero
    return ProfileMotion.axis > 0 ? bounds.maxX : bounds.minX
  }

  init(parent: CALayer, palette: SidebarPalette, scale: CGFloat) {
    parent.masksToBounds = true
    disc.bounds = CGRect(x: 0, y: 0, width: 30, height: 30)
    disc.cornerRadius = 15
    disc.backgroundColor = palette.selected.cgColor
    disc.shadowColor = palette.accent.cgColor
    disc.shadowOpacity = 0.65
    disc.shadowRadius = 8
    disc.shadowOffset = .zero
    disc.shadowPath = CGPath(ellipseIn: disc.bounds, transform: nil)
    let plus = CAShapeLayer()
    let cross = CGMutablePath()
    cross.move(to: CGPoint(x: 10, y: 15))
    cross.addLine(to: CGPoint(x: 20, y: 15))
    cross.move(to: CGPoint(x: 15, y: 10))
    cross.addLine(to: CGPoint(x: 15, y: 20))
    plus.frame = disc.bounds
    plus.path = cross
    plus.strokeColor = palette.selectedText.cgColor
    plus.lineWidth = 2
    plus.lineCap = .round
    disc.addSublayer(plus)
    let circle = CGMutablePath()
    circle.addArc(center: CGPoint(x: 15, y: 15), radius: 14, startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: false)
    ring.frame = disc.bounds
    ring.path = circle
    ring.fillColor = nil
    ring.strokeColor = palette.accent.cgColor
    ring.lineWidth = 2
    ring.lineCap = .round
    disc.addSublayer(ring)
    setScale(scale)
    parent.addSublayer(disc)
  }

  func setScale(_ scale: CGFloat) {
    disc.contentsScale = scale
    disc.sublayers?.forEach { $0.contentsScale = scale }
  }

  func update(stretch: Double, time: Double) {
    let tick = pull.track(stretch: stretch, time: time)
    if tick { ACSwipe.performHaptic("levelChange") }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let inset = reduced ? 21 : 36 * pull.reveal - 15
    disc.position = CGPoint(x: edge - ProfileMotion.axis * inset, y: disc.superlayer?.bounds.midY ?? 0)
    disc.opacity = Float(pull.reveal)
    ring.strokeEnd = pull.progress
    if tick && !reduced {
      let pop = CAKeyframeAnimation(keyPath: "transform.scale")
      pop.values = [1, 1.14, 1]
      pop.duration = 0.2
      disc.add(pop, forKey: "pop")
    }
    CATransaction.commit()
  }

  func hide() {
    CATransaction.begin()
    CATransaction.setAnimationDuration(0.14)
    CATransaction.setCompletionBlock { [disc] in disc.removeFromSuperlayer() }
    disc.opacity = 0
    if !reduced { disc.position.x = edge + ProfileMotion.axis * 15 }
    CATransaction.commit()
  }
}
