import AppKit
import Foundation
import Testing

@MainActor
enum SolaraCoreHost {
  static let safeMode = true
  static let windowSeenDidChange = Notification.Name("SolaraCoreWindowSeenDidChange")
  static func userSees(_ window: NSWindow?) -> Bool { false }
  static func confirmDeparture(_ window: NSWindow?, owner: NSObject, then depart: @escaping () -> Void) { depart() }
  static func activateForPictureInPicture(_ why: String) {}
}

@MainActor
final class SolaraCoreWebView: NSObject {
  func exitPictureInPicture() {}
  static func yieldPictureInPicture(_ commit: Bool) -> Bool { true }
}

func SolaraCoreTestHooksAllowed() -> Bool { false }

@MainActor
enum SolaraCoreEngineBridge {
  static func exports(_ name: String) -> Bool { false }
  static func call(_ name: String, profile: String, args: String?, completion: @escaping (String) -> Void) {
    Issue.record("Unexpected engine call: \(name)")
  }
}

@MainActor
enum SolaraCoreFavicons {
  static func fetch(_ url: String, page: String, profile: String, name: String?, completion: @escaping ([String: Any]?) -> Void) {
    Issue.record("Unexpected favicon fetch: \(url)")
  }
}

@MainActor
enum SolaraCoreContentBlocker {
  static func state(_ completion: @escaping ([String: Any]) -> Void) {
    Issue.record("Unexpected content blocker settings fetch")
  }
}
