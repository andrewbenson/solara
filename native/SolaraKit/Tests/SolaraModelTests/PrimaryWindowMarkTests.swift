import SolaraModel
import XCTest

final class PrimaryWindowMarkTests: XCTestCase {
  func testMarkRequiresAnotherOrdinaryWindowOfTheSameSyncedProfile() {
    let profile = Settings.defaultProfileID
    var state = BrowserState()
    var primary = PrimaryTabState(scope: "scope")
    primary.windowId = "primary"
    state.primaryTabs[profile] = primary
    state.windows["primary"] = BrowserWindow(id: "primary", profileId: profile, incognito: false, frame: nil, createdAt: 0)

    XCTAssertNil(state.primaryWindowSyncTooltip("primary", syncedProfiles: [profile], otherDeviceNames: []))

    state.windows["other"] = BrowserWindow(id: "other", profileId: "work", incognito: false, frame: nil, createdAt: 0)
    XCTAssertNil(state.primaryWindowSyncTooltip("primary", syncedProfiles: [profile], otherDeviceNames: []))

    state.windows["other"]?.profileId = profile
    state.windows["other"]?.incognito = true
    XCTAssertNil(state.primaryWindowSyncTooltip("primary", syncedProfiles: [profile], otherDeviceNames: []))
    XCTAssertNil(state.primaryWindowSyncTooltip("other", syncedProfiles: [profile], otherDeviceNames: []))

    state.windows["other"]?.incognito = false
    state.windows["other"]?.kind = "small"
    XCTAssertNil(state.primaryWindowSyncTooltip("primary", syncedProfiles: [profile], otherDeviceNames: []))

    state.windows["other"]?.kind = nil
    XCTAssertEqual(state.primaryWindowSyncTooltip("primary", syncedProfiles: [profile], otherDeviceNames: []),
      "These tabs sync with your other Macs")
    XCTAssertEqual(state.primaryWindowSyncTooltip("primary", syncedProfiles: [profile], otherDeviceNames: ["Studio"]),
      "These tabs sync with Studio")
    XCTAssertEqual(state.primaryWindowSyncTooltip("primary", syncedProfiles: [profile], otherDeviceNames: ["Studio", "Air"]),
      "These tabs sync with Studio and Air")
    XCTAssertEqual(state.primaryWindowSyncTooltip("primary", syncedProfiles: [profile], otherDeviceNames: ["Studio", "Air", "Mini"]),
      "These tabs sync with Studio and 2 others")
    XCTAssertNil(state.primaryWindowSyncTooltip("other", syncedProfiles: [profile], otherDeviceNames: ["Studio"]))
    XCTAssertNil(state.primaryWindowSyncTooltip("primary", syncedProfiles: [], otherDeviceNames: ["Studio"]))
    XCTAssertNil(state.primaryWindowSyncTooltip("primary", syncedProfiles: ["work"], otherDeviceNames: ["Studio"]))

    state.windows.remove(["other"])
    XCTAssertNil(state.primaryWindowSyncTooltip("primary", syncedProfiles: [profile], otherDeviceNames: ["Studio"]))
  }

  func testSyncDestinationNamesTheOtherMacs() {
    XCTAssertEqual(BrowserState.syncDestination([]), "your other Macs")
    XCTAssertEqual(BrowserState.syncDestination(["Studio"]), "Studio")
    XCTAssertEqual(BrowserState.syncDestination(["Studio", "Air"]), "Studio and Air")
    XCTAssertEqual(BrowserState.syncDestination(["Studio", "Air", "Mini"]), "Studio and 2 others")
  }

  func testAWindowWithoutAnObjectHasNoLinkedTooltip() {
    var state = BrowserState()
    state.windows["w"] = BrowserWindow(id: "w", profileId: "default", incognito: false, frame: nil, createdAt: 0)
    XCTAssertNil(state.linkedWindowSyncTooltip("w", otherDeviceNames: ["Studio"]))
  }
}
