import SolaraModel
import SolaraStore
import Testing
@testable import SolaraUI

struct OmniboxBarContextTests {
  @Test func resolvesOnlyTheRequestedWindowsActiveTabAndProfile() throws {
    var state = BrowserState()
    var regular = BrowserWindow(id: "regular", profileId: "default", incognito: false, frame: nil, createdAt: 0)
    var privateWindow = BrowserWindow(id: "private", profileId: "incognito:private", incognito: true, frame: nil, createdAt: 0)
    regular.activeTabIds["default"] = "current"
    privateWindow.activeTabIds["incognito:private"] = "secret"
    state.windows[regular.id] = regular
    state.windows[privateWindow.id] = privateWindow
    state.tabs["current"] = Tab(id: "current", windowId: regular.id, profileId: regular.profileId, url: "https://example.test/current", now: 0)
    state.tabs["previous"] = Tab(id: "previous", windowId: regular.id, profileId: regular.profileId, url: "https://example.test/previous", now: 0)
    state.tabs["secret"] = Tab(id: "secret", windowId: privateWindow.id, profileId: privateWindow.profileId, url: "https://private.test/", now: 0)

    let current = try #require(OmniboxBarContext.resolve(state, windowId: regular.id, tabId: "current", opensTab: false))
    #expect(current.profileId == regular.profileId)
    #expect(!current.incognito)
    #expect(current.currentUrl == "https://example.test/current")

    let secret = try #require(OmniboxBarContext.resolve(state, windowId: privateWindow.id, tabId: "secret", opensTab: false))
    #expect(secret.profileId == privateWindow.profileId)
    #expect(secret.incognito)
    #expect(secret.currentUrl == "https://private.test/")

    let newTab = try #require(OmniboxBarContext.resolve(state, windowId: privateWindow.id, tabId: "secret", opensTab: true))
    #expect(newTab.incognito)
    #expect(newTab.currentUrl.isEmpty)
    #expect(OmniboxBarContext.resolve(state, windowId: regular.id, tabId: "secret", opensTab: false) == nil)
    #expect(OmniboxBarContext.resolve(state, windowId: privateWindow.id, tabId: "missing", opensTab: false) == nil)

    state.windows[regular.id]?.activeTabIds["default"] = "previous"
    #expect(OmniboxBarContext.resolve(state, windowId: regular.id, tabId: "current", opensTab: false) == nil)
    state.windows[regular.id]?.activeTabIds["default"] = "secret"
    #expect(OmniboxBarContext.resolve(state, windowId: regular.id, tabId: "secret", opensTab: false) == nil)
  }
}
