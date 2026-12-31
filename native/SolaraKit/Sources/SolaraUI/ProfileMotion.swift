import AppKit

public struct ProfileMotion: Sendable {
  @MainActor public static let axis: Double = NSApp?.userInterfaceLayoutDirection == .rightToLeft ? -1 : 1

  public let position: Double
  public let tracking: Bool
  public let path: [Double]
  public let start: Double
  public let duration: Double

  public init?(_ note: Notification, windowId: String) {
    guard let info = note.userInfo, info["key"] as? String == windowId, let position = info["position"] as? Double else { return nil }
    self.position = position
    tracking = info["tracking"] as? Bool == true
    path = info["path"] as? [Double] ?? []
    start = info["start"] as? Double ?? 0
    duration = info["duration"] as? Double ?? 0
  }

  public var moving: Bool { tracking || !path.isEmpty }

  func covers(_ slot: Int) -> Bool {
    let x = Double(slot)
    return abs(position - x) < 1 || path.contains { abs($0 - x) < 1 }
  }

  public func animate(_ layer: CALayer?, key: String, additive: Bool = false, value: (Double) -> Any) {
    guard let layer else { return }
    let name = "profile." + key
    guard !path.isEmpty, start + duration > CACurrentMediaTime() else {
      layer.removeAnimation(forKey: name)
      return
    }
    let animation = CAKeyframeAnimation(keyPath: key)
    animation.isAdditive = additive
    animation.beginTime = layer.convertTime(start, from: nil)
    animation.duration = duration
    animation.values = path.map(value)
    animation.calculationMode = .linear
    layer.add(animation, forKey: name)
  }

  @MainActor func move(_ page: NSView, slot: Int, width: CGFloat) {
    guard let layer = page.layer else { return }
    let width = width * Self.axis
    let x = ((Double(slot) - position) * width).rounded() - page.frame.minX
    layer.setAffineTransform(CGAffineTransform(translationX: x, y: 0))
    animate(layer, key: "transform.translation.x", additive: true) { (position - $0) * width }
  }

  @MainActor func align<Page: NSView>(_ pages: [(slot: Int, view: Page)]) {
    guard let first = pages.first else { return }
    guard first.view.frame.width > 0 else { return }
    let width = first.view.frame.width * Self.axis
    let visible: Double
    if tracking || CACurrentMediaTime() >= start + duration {
      visible = position
    } else if first.view.window != nil, let layer = first.view.layer?.presentation(), layer.bounds.width > 0 {
      visible = Double(first.slot) - layer.frame.minX / layer.bounds.width * Self.axis
    } else {
      let index = max(0, min(Double(path.count - 1), (CACurrentMediaTime() - start) / duration * Double(path.count - 1)))
      let lo = Int(index)
      visible = path[lo] + (path[min(lo + 1, path.count - 1)] - path[lo]) * (index - Double(lo))
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    for (slot, page) in pages {
      let x = ((Double(slot) - visible) * width).rounded()
      guard page.frame.minX != x else { continue }
      let end = ((Double(slot) - position) * width).rounded()
      page.setFrameOrigin(CGPoint(x: x, y: page.frame.minY))
      page.layer?.setAffineTransform(CGAffineTransform(translationX: end - x, y: 0))
    }
  }

  @MainActor static func reset(_ page: NSView) {
    page.layer?.removeAnimation(forKey: "profile.transform.translation.x")
    page.layer?.setAffineTransform(.identity)
  }

  @MainActor static func presented<Page: NSView>(_ order: [String], _ pages: [String: Page]) -> Double? {
    for (slot, id) in order.enumerated() {
      guard let page = pages[id], !page.isHidden, let layer = page.layer?.presentation(), layer.bounds.width > 0 else { continue }
      return Double(slot) - layer.frame.minX / layer.bounds.width * Self.axis
    }
    return nil
  }
}
