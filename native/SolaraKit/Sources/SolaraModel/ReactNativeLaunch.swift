import Foundation
import Synchronization

public enum ReactNativeLaunch {
  public static let variable = "SOLARA_REACT_NATIVE"

  public static func starts(environment: [String: String], safeMode: Bool) -> Bool {
    environment[variable] == "1" && !safeMode
  }

  struct Policy: Sendable {
    private var nativeOnly = false

    mutating func disableForNativeApp() {
      nativeOnly = true
    }

    func starts(environment: [String: String], safeMode: Bool) -> Bool {
      !nativeOnly && ReactNativeLaunch.starts(environment: environment, safeMode: safeMode)
    }
  }

  private static let policy = Mutex(Policy())

  public static func disableForNativeApp() {
    policy.withLock { $0.disableForNativeApp() }
  }

  public static let startsThisLaunch = policy.withLock { $0 }.starts(
    environment: ProcessInfo.processInfo.environment, safeMode: LaunchSwitches.shared.safeMode)
}
