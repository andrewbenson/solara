import Foundation

public enum ReactNativeLaunch {
  public static let variable = "SOLARA_REACT_NATIVE"

  public static func starts(environment: [String: String]) -> Bool {
    environment[variable] != "0"
  }

  public static let startsThisLaunch = starts(environment: ProcessInfo.processInfo.environment)
}
