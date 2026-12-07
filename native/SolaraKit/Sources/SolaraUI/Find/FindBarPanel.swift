import AppKit
import QuartzCore

@MainActor
public final class FindBarPanel: NSView {
  public let bar = FindBarView(frame: .zero)
  private let surface = SurfaceLayer()
  private var animated = false

  public override var isFlipped: Bool { true }

  public override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = false
    surface.radius = 12
    surface.border = 0.5
    surface.glowColor = .black
    surface.glowRadius = 16
    surface.glowOffset = CGSize(width: 0, height: 6)
    layer?.addSublayer(surface)
    addSubview(bar)
  }

  required init?(coder: NSCoder) { fatalError() }

  public func setSurface(fill: String, border: String, dark: Bool) {
    surface.fill = CSSColor(fill)?.ns
    surface.borderTint = CSSColor(border)?.ns
    surface.glowOpacity = dark ? 0.5 : 0.18
  }

  public override func layout() {
    super.layout()
    PrimitiveMotion.setInstantly { surface.frame = bounds }
    let scale = window?.backingScaleFactor ?? 2
    let inset = (0.5 * scale).rounded() / scale
    bar.frame = CGRect(x: inset, y: inset, width: max(0, bounds.width - 1), height: max(0, bounds.height - 1))
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window != nil, !animated, let layer else { return }
    animated = true
    let now = CACurrentMediaTime()
    let tween = RNTween(from: 0, to: 1, start: now, duration: 0.16, easing: .outCubic)
    let values = tween.samples()
    layer.add(PrimitiveMotion.keyframes("opacity", values, duration: tween.duration, start: now) { NSNumber(value: $0) }, forKey: "findOpacity")
    layer.add(PrimitiveMotion.keyframes("transform", values, duration: tween.duration, start: now) {
      NSValue(caTransform3D: CATransform3DMakeTranslation(0, -6 * (1 - $0), 0))
    }, forKey: "findSlide")
  }

  #if DEBUG
  public var presentedOpacity: Double { Double(layer?.presentation()?.opacity ?? layer?.opacity ?? 1) }
  #endif
}
