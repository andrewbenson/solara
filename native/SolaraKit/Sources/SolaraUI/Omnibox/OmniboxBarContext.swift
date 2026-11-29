import SolaraModel
import SolaraStore

public struct OmniboxBarContext: Equatable, Sendable {
  public let profileId: String
  public let incognito: Bool
  public let currentUrl: String

  public static func resolve(_ state: BrowserState, windowId: String, tabId: String, opensTab: Bool) -> Self? {
    guard let window = state.windows[windowId], state.activeTabId(windowId) == tabId,
      let tab = state.tabs[tabId], tab.profileId == window.profileId else { return nil }
    return Self(profileId: window.profileId, incognito: window.incognito, currentUrl: opensTab ? "" : tab.url)
  }
}
