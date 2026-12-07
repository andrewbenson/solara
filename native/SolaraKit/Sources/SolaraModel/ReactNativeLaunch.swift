import Foundation

public enum ReactNativeLaunch {
  public static let variable = "SOLARA_REACT_NATIVE"

  public static func starts(environment: [String: String], safeMode: Bool) -> Bool {
    environment[variable] == "1" && !safeMode
  }

  public static let startsThisLaunch = starts(environment: ProcessInfo.processInfo.environment,
    safeMode: LaunchSwitches.shared.safeMode)
}
