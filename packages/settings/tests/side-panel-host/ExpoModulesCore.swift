import AppKit
import React

@MainActor
public final class AppContext {
  public let reactBridge: TestReactBridge? = TestReactBridge()

  public init() {}
}

open class ExpoView: NSView {
  public private(set) weak var appContext: AppContext?

  required public init(appContext: AppContext? = nil) {
    self.appContext = appContext
    super.init(frame: .zero)
  }

  @available(*, unavailable)
  required public init?(coder: NSCoder) { nil }
}
