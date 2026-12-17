import Foundation
import os

public enum NativeSyncEngine: String, Sendable {
  case swift
  case fallback
  case repair
}

public enum NativeSyncDamagedStateRepair: String, Sendable {
  case none
  case pending
  case repaired
}

public final class NativeSyncLatch: Sendable {
  private let decision = OSAllocatedUnfairLock<NativeSyncEngine?>(initialState: nil)
  private let swiftByDefault: Bool

  public init(override: String?) {
    swiftByDefault = NativeSyncSelection.resolve(override: override)
  }

  public var engine: NativeSyncEngine {
    decision.withLock { decided in
      if let decided { return decided }
      let engine: NativeSyncEngine = swiftByDefault ? .swift : .fallback
      decided = engine
      return engine
    }
  }

  public var usesJavaScript: Bool {
    decision.withLock { engine in engine.map { $0 != .swift } ?? !swiftByDefault }
  }

  public var decided: NativeSyncEngine? { decision.withLock { $0 } }

  public var undecidedSwift: Bool { decision.withLock { $0 == nil && swiftByDefault } }

  public func requireSwift() {
    decision.withLock { $0 = .swift }
  }

  public func repairWithJavaScript() -> Bool {
    decision.withLock { decided in
      guard decided == nil, swiftByDefault else { return false }
      decided = .repair
      return true
    }
  }
}

public enum NativeSyncSelection {
  public static let latch = NativeSyncLatch(override: ProcessInfo.processInfo.environment["SOLARA_NATIVE_SYNC"])

  public static var enabled: Bool { latch.engine == .swift }

  static func resolve(override: String?) -> Bool {
    override != "0"
  }
}
