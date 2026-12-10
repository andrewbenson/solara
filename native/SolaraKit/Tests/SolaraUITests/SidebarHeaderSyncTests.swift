import AppKit
import SolaraModel
import Testing
@testable import SolaraUI

@MainActor
struct SidebarHeaderSyncTests {
  private let tooltip = "These tabs sync with Studio"

  private func chrome(sync: String?, icons: Bool = false, addressBar: Bool = false, downloads: Bool = true) -> SidebarChromeView {
    let chrome = SidebarChromeView(frame: NSRect(x: 0, y: 0, width: 190, height: 600))
    chrome.update(SidebarChromeState(
      controls: StripControlsState(title: "Work", incognito: false, profiles: 2, nameColor: "#336699", downloadsOpen: false, downloadsTooltip: "Downloads"),
      downloads: downloads, addressBar: addressBar, dark: false, theme: [:], dots: [], savedWidth: 190, iconsOnly: icons, windowFullscreen: false,
      syncTooltip: sync))
    chrome.layoutSubtreeIfNeeded()
    return chrome
  }

  @Test func theSyncButtonSitsRightOfTheProfileNameAndStaysAccessibleWhileHidden() throws {
    let chrome = chrome(sync: tooltip)
    let sync = try #require(chrome.describe()["headerSync"] as? [String: Any])
    let indicator = try #require(chrome.describe()["indicator"] as? [Double])
    let downloads = try #require(chrome.describe()["headerDownloads"] as? [Double])
    let rect = try #require(sync["rect"] as? [Double])
    #expect(abs(rect[0] - (indicator[0] + indicator[2] - Double(SidebarChromeMetrics.syncOverlap))) < 0.5)
    #expect(SidebarChromeMetrics.syncOverlap == 12)
    #expect(rect[0] + rect[2] <= downloads[0])
    #expect(rect[2] == Double(SidebarChromeMetrics.downloadsBox))
    #expect(sync["alpha"] as? Double == 0)
    #expect(sync["headerHovered"] as? Bool == false)
    #expect(sync["tooltip"] as? String == tooltip)
    #expect(sync["accessibilityLabel"] as? String == tooltip)
    #expect(sync["accessibilityElement"] as? Bool == true)
    #expect(chrome.headerSync.isHidden == false)
  }

  @Test func theSyncButtonIsAbsentWithoutATooltipInTheRailAndWithTheAddressField() {
    #expect(chrome(sync: nil).describe()["headerSync"] is NSNull)
    #expect(chrome(sync: tooltip, icons: true).describe()["headerSync"] is NSNull)
    #expect(chrome(sync: tooltip, addressBar: true).describe()["headerSync"] is NSNull)
  }

  @Test func pressingTheSyncButtonAsksForItsMenu() {
    let chrome = chrome(sync: tooltip)
    var actions: [SidebarChromeAction] = []
    chrome.onAction = { actions.append($0) }
    chrome.headerSync.onPress?()
    #expect(actions == [.syncMenu])
    #expect(chrome.syncAnchor === chrome.headerSync)
  }

  @Test func theNameGivesUpRoomForTheSyncButton() throws {
    let without = try #require(chrome(sync: nil).describe()["indicator"] as? [Double])
    let with = try #require(chrome(sync: tooltip).describe()["indicator"] as? [Double])
    #expect(with[2] <= without[2])
  }
}
