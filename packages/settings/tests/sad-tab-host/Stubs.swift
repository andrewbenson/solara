import Foundation
import SolaraUI

@MainActor
enum PanePrompts {
  static var calls: [[String]] = []
  static func sadTabAction(_ windowId: String, _ tabId: String, _ action: SadTabAction) {
    calls.append([windowId, tabId, action.rawValue])
  }
}
