import AppKit
public enum NativeSidebarPositionCapability {
  nonisolated(unsafe) public static var enabled = false
}
@MainActor public enum ShellLiveNotifications { public static var silencesSite: ((_ profileDirectory: String, _ origin: String) -> Bool)? }
@MainActor public enum WindowHost {
  public static var makeAuxController: ((String, String) -> NSViewController?)?

  public static func openAuxiliary(id: String, kind: String, title: String) {
    _ = makeAuxController?(id, kind)
  }
}
@MainActor public enum ShellScripting {
  public static var nativeCommand: (([String: Any], @escaping (Any?, String?) -> Void) -> Bool)?
  public static var windows: [Int] = []
  public static var loadingTabs: [String] = []
}
