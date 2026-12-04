import Foundation

public enum NativeSyncSelection {
  public static let enabled = resolve(
    override: ProcessInfo.processInfo.environment["SOLARA_NATIVE_SYNC"],
    channel: Bundle.main.object(forInfoDictionaryKey: "ACUpdateChannel") as? String
  )

  static func resolve(override: String?, channel: String?) -> Bool {
    switch override {
    case "1": return true
    case nil: return channel == "nightly"
    default: return false
    }
  }
}
