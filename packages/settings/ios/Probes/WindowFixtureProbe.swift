#if DEBUG
import AppKit
import Foundation
import SolaraModel
import SolaraStore

@MainActor
public enum WindowFixtureProbe {
  public static func scheduler(_ task: String, options: [String: Any]) throws -> [String: Any] {
    let result = NativeLaunchWork.dev(task, NativeLaunchWorkOptions(options))
    return (try JSONSerialization.jsonObject(with: Data(result.utf8))) as? [String: Any] ?? [:]
  }

  public static func materialize(before: BrowserState, after: BrowserState) {
    NativeWorkspaceCommands.materializeChanges(before: before, after: after)
  }

  public static func favicon(_ url: String) async -> String? {
    await NativeHistoryCatalog.faviconURI(page: url, source: nil, profileId: Settings.defaultProfileID, dark: false)
  }

  public static func mountToolbarBackdrop(windowId: String, tabId: String, dark: Bool, window: NSWindow) -> Bool {
    HostedToolbarBackdrop.mountDriverFixture(windowId: windowId, tabId: tabId, dark: dark, window: window)
  }

  public static func backdrops(_ windowId: String) -> [[String: Any]] {
    HostedToolbarBackdrop.describe(windowId)
  }
}
#endif
