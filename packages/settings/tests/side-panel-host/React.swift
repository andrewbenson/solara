import AppKit

@MainActor
public final class TestUIManager {
  public var lastSize: CGSize?

  public init() {}

  public func setIntrinsicContentSize(_ size: CGSize, for view: NSView) {
    lastSize = size
  }
}

@MainActor
public final class TestReactBridge {
  public var uiManager: TestUIManager!

  public init() {}
}

extension NSView {
  @MainActor public var reactTag: NSNumber? { 1 }
}
