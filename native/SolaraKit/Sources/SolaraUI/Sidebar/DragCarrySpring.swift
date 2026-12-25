import AppKit

public enum DragCarryTarget: Equatable, Sendable {
  case tab(String)
  case profile(String)
}

public struct DragCarrySpring: Sendable {
  public private(set) var target: DragCarryTarget?
  private var sequence: Int?
  private var activated = false

  public init() {}

  @discardableResult
  public mutating func update(_ target: DragCarryTarget?, sequence: Int) -> Bool {
    guard self.target != target || self.sequence != sequence else { return false }
    self.target = target
    self.sequence = sequence
    activated = false
    return true
  }

  public mutating func activate(_ target: DragCarryTarget?, sequence: Int) -> DragCarryTarget? {
    guard !activated, self.sequence == sequence, let target, self.target == target else { return nil }
    activated = true
    return target
  }

  public mutating func cancel() {
    target = nil
    sequence = nil
    activated = false
  }

  @MainActor
  public static func accepts(_ board: NSPasteboard) -> Bool {
    board.availableType(from: [.fileURL, .URL, .string, .tiff, .png]) != nil
  }
}

public struct SidebarProfileSpring {
  private var spring = DragCarrySpring()
  public private(set) var deadline: TimeInterval?

  public init() {}

  @MainActor
  public static func target(at point: CGPoint, in frame: CGRect, order: [String], current: String) -> String? {
    guard frame.contains(point), let index = order.firstIndex(of: current) else { return nil }
    let band = min(SidebarDragController.edge / 2, frame.width / 3)
    let offset = point.x < frame.minX + band ? -1 : point.x >= frame.maxX - band ? 1 : 0
    guard offset != 0, order.indices.contains(index + offset) else { return nil }
    return order[index + offset]
  }

  @MainActor
  public mutating func update(_ profile: String?, now: TimeInterval) -> String? {
    let target = profile.map(DragCarryTarget.profile)
    if spring.update(target, sequence: 0) {
      deadline = profile == nil ? nil : now + Double(SidebarDragController.folderHoldMs) / 1000
    }
    guard let deadline, now >= deadline, case .profile(let id) = spring.activate(target, sequence: 0) else { return nil }
    cancel()
    return id
  }

  public mutating func cancel() {
    spring.cancel()
    deadline = nil
  }
}
