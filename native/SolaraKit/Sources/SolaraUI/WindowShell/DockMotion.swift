import CoreGraphics
import Foundation

public struct ShellSpring: Equatable, Sendable {
  public var response: Double
  public var damping: Double

  public init(response: Double, damping: Double) {
    self.response = response
    self.damping = damping
  }

  public static let dock = ShellSpring(response: 0.215, damping: 0.79)
  public static let arcPeek = ShellSpring(response: 0.185, damping: 0.77)

  public var stiffness: Double { omega * omega }
  public var dampingCoefficient: Double { 2 * damping * omega }
  var omega: Double { 2 * .pi / response }
}

public enum DockMotion {
  public static let arcPeekOutMs: Double = 150
  public static let restDisplacement: Double = 0.001
  public static let restSpeed: Double = 0.01
  public static let maxStep: Double = 0.064
  public static let stalledFrame: Double = 1.5 / 60
  public static let stallCheck: Double = 1.0 / 60

  public static func springAt(_ t: Double, _ spring: ShellSpring = .dock) -> Double {
    if t <= 0 { return 0 }
    let omega = spring.omega
    let zeta = spring.damping
    let wd = omega * (1 - zeta * zeta).squareRoot()
    return 1 - exp(-zeta * omega * t) * (cos(wd * t) + (zeta * omega / wd) * sin(wd * t))
  }

  public static func easeOutCubic(_ u: Double) -> Double { 1 - pow(1 - u, 3) }

  public static func easeInOutCubic(_ u: Double) -> Double { u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2 }

  public static func lightsCenter(offset: CGFloat, down: CGFloat = 0, base: CGPoint = ShellMetrics.lightsCenter) -> CGPoint? {
    let dx = jsRound(offset * 2) / 2
    if dx == 0 && down == 0 && base == ShellMetrics.lightsCenter { return nil }
    return CGPoint(x: base.x - dx, y: base.y + down)
  }

  public static func sidebarLightsCenter(_ input: DockedLayoutInput, base given: CGPoint? = nil) -> CGPoint? {
    guard !input.topTabs else { return nil }
    if input.railFraction > 0, input.chromeNavigationRow || input.chromeCaptionRow { return ShellMetrics.lightsCenter }
    let base = !input.peeking ? ShellMetrics.lightsCenter
      : given ?? (input.addressBarInSidebar ? ShellMetrics.arcLightsCenter : ShellMetrics.lightsCenter)
    if !input.fullscreen, !input.peeking {
      let progress = input.railFraction
      if progress == 0 { return base == ShellMetrics.lightsCenter && input.sidebarSide == .left ? nil : base }
      return CGPoint(x: base.x + (ShellMetrics.railLightsCenter.x - base.x) * progress,
        y: base.y + (ShellMetrics.railLightsCenter.y - base.y) * progress)
    }
    if input.sidebarSide == .right {
      let travel: CGFloat = input.fullscreen ? 0
        : input.peeking ? (input.sidebarWidth + 12) * (1 - input.peekSlide) : input.sidebarWidth * (1 - input.dock)
      let fullY = base.y - jsRound(travel * 2) / 2 + (input.peeking && !input.fullscreen ? ShellMetrics.peekOrigin.y : 0)
      let y = fullY + (ShellMetrics.railLightsCenter.y - fullY) * input.railFraction
      return CGPoint(x: ShellMetrics.lightsCenter.x, y: y)
    }
    let width = input.sidebarWidth
    let offset: CGFloat = input.fullscreen ? 0
      : input.peeking ? (width + 12) * (1 - input.peekSlide) - ShellMetrics.peekOrigin.x : width * (1 - input.dock)
    let full = lightsCenter(offset: offset, down: input.peeking && !input.fullscreen ? ShellMetrics.peekOrigin.y : 0, base: base)
    let progress = input.railFraction
    guard progress > 0 else { return full }
    let start = full ?? ShellMetrics.lightsCenter
    let end = ShellMetrics.railLightsCenter
    return CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
  }

  public static func cardLeft(dock: CGFloat, width: CGFloat, inset: CGFloat) -> CGFloat { inset + (width - inset) * dock }

  static func jsRound(_ x: CGFloat) -> CGFloat { (x + 0.5).rounded(.down) }
}

struct DockSlide {
  static let duration = 0.260
  static let maxStep = 1.0 / 60

  let from: Double
  let to: Double
  var initialVelocity = 0.0

  func sample(_ seconds: Double) -> (value: Double, velocity: Double, done: Bool) {
    if seconds >= Self.duration { return (to, 0, true) }
    if seconds <= 0 { return (from, initialVelocity, false) }
    let time = seconds / Self.duration
    if initialVelocity != 0 {
      let room = initialVelocity > 0 ? 1 - from : from
      let brake = min(Self.duration, 3 * room / abs(initialVelocity))
      let remaining = brake > 0 ? max(0, 1 - seconds / brake) : 0
      let offset = initialVelocity * seconds * remaining * remaining
      let speed = initialVelocity * remaining * (3 * remaining - 2)
      let eased = time * time * (3 - 2 * time)
      return (from + (to - from) * eased + offset,
        (to - from) * 6 * time * (1 - time) / Self.duration + speed, false)
    }

    let x1 = 0.32, x2 = 0.0
    let y1 = from + (to - from) * 0.72
    func cubic(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ u: Double) -> (value: Double, slope: Double) {
      let v = 1 - u
      let ab = v * a + u * b, bc = v * b + u * c, cd = v * c + u * d
      let left = v * ab + u * bc, right = v * bc + u * cd
      return (v * left + u * right, 3 * (right - left))
    }

    var low = 0.0, high = 1.0
    for _ in 0..<40 {
      let mid = (low + high) / 2
      if cubic(0, x1, x2, 1, mid).value < time { low = mid } else { high = mid }
    }
    let u = (low + high) / 2
    let y = cubic(from, y1, to, to, u)
    return (y.value, y.slope / (Self.duration * cubic(0, x1, x2, 1, u).slope), false)
  }
}

public struct SpringRun: Equatable, Sendable {
  public let from: Double
  public let to: Double
  public let spring: ShellSpring
  public let initialVelocity: Double

  public init(from: Double, to: Double, spring: ShellSpring = .dock, initialVelocity: Double = 0) {
    self.from = from
    self.to = to
    self.spring = spring
    self.initialVelocity = initialVelocity
  }

  public func sample(_ t: Double) -> (value: Double, velocity: Double, done: Bool) {
    let k = spring.stiffness
    let c = spring.dampingCoefficient
    let zeta = c / (2 * k.squareRoot())
    let omega0 = k.squareRoot()
    let v0 = -initialVelocity
    let x0 = to - from
    var position: Double
    var velocity: Double
    if zeta < 1 {
      let omega1 = omega0 * (1 - zeta * zeta).squareRoot()
      let envelope = exp(-zeta * omega0 * t)
      let a = (v0 + zeta * omega0 * x0) / omega1
      position = to - envelope * (a * sin(omega1 * t) + x0 * cos(omega1 * t))
      velocity =
        zeta * omega0 * envelope * (sin(omega1 * t) * (v0 + zeta * omega0 * x0) / omega1 + x0 * cos(omega1 * t))
        - envelope * (cos(omega1 * t) * (v0 + zeta * omega0 * x0) - omega1 * x0 * sin(omega1 * t))
    } else {
      let envelope = exp(-omega0 * t)
      position = to - envelope * (x0 + (v0 + omega0 * x0) * t)
      velocity = envelope * (v0 * (t * omega0 - 1) + t * x0 * omega0 * omega0)
    }
    let done = abs(velocity) <= DockMotion.restSpeed && abs(to - position) <= DockMotion.restDisplacement
    if done { position = to }
    return (position, velocity, done)
  }
}

public struct TimedRun: Equatable, Sendable {
  public let from: Double
  public let to: Double
  public let duration: Double
  public let ease: Ease

  public enum Ease: Equatable, Sendable { case outCubic, inOutCubic, outBack(Double) }

  public init(from: Double, to: Double, duration: Double, ease: Ease) {
    self.from = from
    self.to = to
    self.duration = duration
    self.ease = ease
  }

  public func sample(_ t: Double) -> (value: Double, done: Bool) {
    if t >= duration - 1e-9 { return (to, true) }
    let u = max(0, t / duration)
    let eased: Double
    switch ease {
    case .outCubic: eased = DockMotion.easeOutCubic(u)
    case .inOutCubic: eased = DockMotion.easeInOutCubic(u)
    case .outBack(let overshoot):
      let t = 1 - u
      eased = 1 - t * t * (t + overshoot * (t - 1))
    }
    return (from + (to - from) * eased, false)
  }
}
