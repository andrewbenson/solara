import Foundation

public enum ReactNativeLaunch {
  public static let variable = "SOLARA_REACT_NATIVE"

  public static func starts(environment: [String: String], nativeWindowLayout: Bool) -> Bool {
    switch environment[variable] {
    case "0": false
    case "1": true
    default: !nativeWindowLayout || environment["SOLARA_TAB_POOL"] == "0"
    }
  }

  public static let startsThisLaunch = starts(environment: ProcessInfo.processInfo.environment,
    nativeWindowLayout: LaunchSwitches.shared.isOn(.nativeWindowLayout))
}
