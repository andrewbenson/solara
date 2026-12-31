public struct ProfilePull {
  public private(set) var progress = 0.0
  public var reveal: Double { min(1, progress * 1.5) }
  private var fullSince: Double?
  private var armed = true
  private var finished = false

  public init() {}

  public static func available(index: Int?, count: Int, allowed: Bool) -> Bool {
    allowed && count > 0 && index == count - 1
  }

  public mutating func track(stretch: Double, time: Double) -> Bool {
    guard !finished else { return false }
    progress = min(1, max(0, stretch / 22.5))
    guard progress == 1 else {
      fullSince = nil
      if progress <= 0.8 { armed = true }
      return false
    }
    if fullSince == nil { fullSince = time }
    defer { armed = false }
    return armed
  }

  public mutating func finish(time: Double, released: Bool, allowed: Bool) -> Bool {
    guard !finished else { return false }
    finished = true
    progress = 0
    guard released, allowed, let fullSince else { return false }
    return time >= fullSince + 0.1
  }
}
