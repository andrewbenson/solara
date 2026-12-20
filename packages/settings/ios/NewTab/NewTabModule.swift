import AppKit
import Foundation
import SolaraModel
import SolaraOmnibox
import SolaraStore
import SolaraUI

#if SOLARA_PROBES
public enum NewTabRead {
  public static var available: Bool { NativeSettingsHandle.active }

  #if DEBUG
  @MainActor public static func armChipSelection(windowId: String, tabId: String, targetId: String) -> Bool {
    guard NativeNewTabHost.tourView(windowId: windowId, tabId: tabId)?.canFocusHero == true else { return false }
    NativeOmniboxActions.armChipSelection(windowId: windowId, tabId: tabId, targetId: targetId)
    return true
  }
  #endif

  @MainActor public static func snapshot(windowId: String, tabId: String) -> [String: Any]? {
    guard let view = NativeNewTabHost.tourView(windowId: windowId, tabId: tabId),
      let model = view.hero.model else { return nil }
    var snapshot: [String: Any] = [
      "tabId": tabId, "focused": model.field?.hasFocus == true, "frame": view.measure(),
      "typed": String(model.typed.prefix(512)), "markCount": view.hero.markImages.count,
      "suggestions": model.items.prefix(20).map(NewTabJSON.suggestion),
    ]
    #if DEBUG
    snapshot["checkIn"] = HostedCheckInBanner.drive(windowId, "snapshot", nil)
    snapshot["personalize"] = HostedPersonalize.drive(windowId, "snapshot", nil)
    snapshot["postcard"] = HostedPostcard.drive(windowId, HostedPostcard.postcardKind, "snapshot", nil)
    snapshot["releaseNotes"] = HostedPostcard.drive(windowId, HostedPostcard.pageKind, "snapshot", nil)
    #endif
    return snapshot
  }
}
#endif
