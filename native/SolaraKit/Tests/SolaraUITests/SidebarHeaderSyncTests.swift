import AppKit
import SolaraModel
import Testing
@testable import SolaraUI

@MainActor
struct SidebarHeaderSyncTests {
  private let tooltip = "These tabs sync with Studio"

  private func chrome(
    sync: String?, icons: Bool = false, addressBar: Bool = false, downloads: Bool = true, title: String = "Work", width: CGFloat = 190
  ) -> SidebarChromeView {
    let chrome = SidebarChromeView(frame: NSRect(x: 0, y: 0, width: width, height: 600))
    chrome.update(SidebarChromeState(
      controls: StripControlsState(title: title, incognito: false, profiles: 2, nameColor: "#336699", downloadsOpen: false, downloadsTooltip: "Downloads"),
      downloads: downloads, addressBar: addressBar, dark: false, theme: [:], dots: [], savedWidth: Double(width), iconsOnly: icons, windowFullscreen: false,
      syncTooltip: sync))
    chrome.layoutSubtreeIfNeeded()
    return chrome
  }

  @Test func theSyncButtonSitsLeftOfDownloadsAndStaysAccessibleWhileHidden() throws {
    let chrome = chrome(sync: tooltip)
    let sync = try #require(chrome.describe()["headerSync"] as? [String: Any])
    let downloads = try #require(chrome.describe()["headerDownloads"] as? [Double])
    let rect = try #require(sync["rect"] as? [Double])
    #expect(rect[0] + rect[2] + Double(SidebarChromeMetrics.headerButtonGap) == downloads[0])
    #expect(rect[1] == downloads[1])
    #expect(rect[2] == downloads[2] && rect[3] == downloads[3])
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

  @Test func theSyncButtonTakesTheDownloadsSlotWhenDownloadsIsHidden() throws {
    let shown = try #require(chrome(sync: tooltip).describe()["headerDownloads"] as? [Double])
    let chrome = chrome(sync: tooltip, downloads: false)
    #expect(chrome.describe()["headerDownloads"] is NSNull)
    let sync = try #require(chrome.describe()["headerSync"] as? [String: Any])
    let rect = try #require(sync["rect"] as? [Double])
    #expect(rect == shown)
    #expect(rect[0] + rect[2] == 190 - Double(SidebarChromeMetrics.headerRight))
  }

  @Test func theProfileNameKeepsItsWidthBesideTheSyncButton() throws {
    for downloads in [true, false] {
      let without = try #require(chrome(sync: nil, downloads: downloads).describe()["indicator"] as? [Double])
      let with = try #require(chrome(sync: tooltip, downloads: downloads).describe()["indicator"] as? [Double])
      #expect(with == without)
    }
  }

  private func indicatorEnd(_ chrome: SidebarChromeView) throws -> Double {
    let rect = try #require(chrome.describe()["indicator"] as? [Double])
    return rect[0] + rect[2]
  }

  private func hover(_ chrome: SidebarChromeView, _ inside: Bool) {
    chrome.hover(at: inside ? CGPoint(x: 30, y: 20) : nil)
    chrome.layoutSubtreeIfNeeded()
  }

  private let longName = "Personal Projects and Long Research Notes"

  private func textEnd(_ chrome: SidebarChromeView) throws -> Double {
    try indicatorEnd(chrome) - Double(StripControlsLayout.pad)
  }

  private func syncInk(_ chrome: SidebarChromeView) throws -> Double {
    let rect = try #require((chrome.describe()["headerSync"] as? [String: Any])?["rect"] as? [Double])
    return rect[0] + Double(SidebarChromeMetrics.syncInkInset)
  }

  private let gap = Double(SidebarChromeMetrics.nameInkGap)

  @Test func workInARoomyHeaderIsUntouchedWhileTheSyncButtonShows() throws {
    for (downloads, width) in [(false, 190.0), (true, 240.0)] {
      let chrome = chrome(sync: tooltip, downloads: downloads, width: width)
      let resting = try #require(chrome.describe()["indicator"] as? [Double])
      hover(chrome, true)
      #expect((chrome.describe()["headerSync"] as? [String: Any])?["headerHovered"] as? Bool == true)
      #expect(chrome.describe()["indicator"] as? [Double] == resting)
      #expect(chrome.describe()["indicatorShowsName"] as? Bool == true)
      #expect(try textEnd(chrome) <= syncInk(chrome) - gap)
    }
  }

  @Test func workInATightHeaderCutsToKeepFourPointsFromTheArrows() throws {
    let chrome = chrome(sync: tooltip)
    let resting = try #require(chrome.describe()["indicator"] as? [Double])
    #expect(try textEnd(chrome) > syncInk(chrome) - gap)
    hover(chrome, true)
    #expect(chrome.describe()["indicatorShowsName"] as? Bool == true)
    #expect(try textEnd(chrome) <= syncInk(chrome) - gap)
    hover(chrome, false)
    #expect(chrome.describe()["indicator"] as? [Double] == resting)
  }

  @Test func aLongNameAtTheDefaultWidthCutsBeforeTheSyncArrowsAndNeverBecomesTheIcon() throws {
    for downloads in [true, false] {
      let chrome = chrome(sync: tooltip, downloads: downloads, title: longName)
      let resting = try #require(chrome.describe()["indicator"] as? [Double])
      #expect(chrome.describe()["indicatorShowsName"] as? Bool == true)
      #expect(try textEnd(chrome) > syncInk(chrome) - gap)
      hover(chrome, true)
      #expect(chrome.describe()["indicatorShowsName"] as? Bool == true)
      #expect(chrome.indicator.isHidden == false)
      #expect(try textEnd(chrome) <= syncInk(chrome) - gap)
      #expect(try textEnd(chrome) > syncInk(chrome) - gap - 1)
      hover(chrome, false)
      #expect(chrome.describe()["indicator"] as? [Double] == resting)
    }
  }

  @Test func aNarrowSidebarKeepsTheIconAndMovesTheArrowsFourPointsClear() throws {
    let chrome = chrome(sync: tooltip, title: longName, width: 170)
    let resting = try #require(chrome.describe()["indicator"] as? [Double])
    #expect(chrome.describe()["indicatorShowsName"] as? Bool == false)
    let downloads = try #require(chrome.describe()["headerDownloads"] as? [Double])
    let iconEnd = Double(SidebarChromeMetrics.indicatorIconInkEnd(
      x: CGFloat(resting[0]), width: CGFloat(resting[2]), leadingPadding: chrome.indicator.leadingPadding))
    #expect(try syncInk(chrome) >= iconEnd + gap - 0.001)
    let sync = try #require((chrome.describe()["headerSync"] as? [String: Any])?["rect"] as? [Double])
    #expect(sync[0] + sync[2] - downloads[0] < Double(SidebarChromeMetrics.syncShiftLimit))
    hover(chrome, true)
    #expect(chrome.describe()["indicator"] as? [Double] == resting)
    #expect(chrome.describe()["indicatorShowsName"] as? Bool == false)
  }

  @Test func aSidebarTooNarrowToShiftTheArrowsLeavesThemOut() throws {
    let chrome = chrome(sync: tooltip, title: longName, width: 160)
    #expect(chrome.describe()["indicatorShowsName"] as? Bool == false)
    #expect(chrome.describe()["headerSync"] is NSNull)
  }

  @Test func withoutTheSyncButtonHoveringNeverNarrowsTheName() throws {
    let chrome = chrome(sync: nil, title: "Personal Projects and Long Research Notes", width: 300)
    let resting = try indicatorEnd(chrome)
    hover(chrome, true)
    #expect(try indicatorEnd(chrome) == resting)
  }

  @Test func theSyncButtonDrawsAboveTheProfileName() {
    let chrome = chrome(sync: tooltip)
    let siblings = chrome.headerSync.superview?.subviews ?? []
    let sync = siblings.firstIndex { $0 === chrome.headerSync }
    let name = siblings.firstIndex { $0 === chrome.indicator }
    #expect(sync != nil && name != nil && sync! > name!)
  }
}
