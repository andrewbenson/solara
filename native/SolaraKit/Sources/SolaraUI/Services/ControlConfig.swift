import Foundation
import SolaraModel
import SolaraStore

extension ControlPlan {
  static let settingsKeys: Set<String> = [
    "warnBeforeQuitting", "warnBeforeClosingWindow", "restoreSession", "searchSuggestions",
    "showSelectionSearch", "commandBarPreference", "tabLayout", "hideToolbarWhileScrolling",
    "newTabPosition", "newTabButtonPosition", "newTabOpens", "warnBeforeClosingLastTab",
    "undoReopensClosedTab", "showTabNumberHints", "warnBeforeMovingTabsToProfile",
    "tabReorderHaptics", "extendWebsiteColor", "cmdClickCreatesTabGroup", "optShiftClickOpensInGroup",
    "pinnedLinkTarget", "suggestTabCleanUp", "autoPictureInPicture", "videoUpscaling",
    "sidebarMediaControls", "hoverCardMemoryUsage", "sidebarWidth", "showSidebarButton",
    "showClearButton", "balancedTopApps", "pinnedTabIconRing", "selectedTabGlow", "pageScrollBars",
    "fadeUnloadedTabs", "showUnreadBadges", "sleepInactiveTabs", "sleepTabsAfterMinutes",
    "warnBeforeClosingTabGroup", "batterySaverWhen", "extensionSidePanelWidth", "showFullUrl",
    "bookmarksBar", "hideBookmarksBarImport", "appearance", "addressBar", "commandBarPlacement",
    "spacesFollowAppearance", "openLinksInLittleSolara", "littleSolaraKeepsNewTabLinks",
  ]

  mutating func config() throws -> Work {
    let settings = state.settings
    if handler == .config_list {
      var result: JSONObject = [:]
      for key in Self.settingsKeys.sorted() {
        if let value = settings.values[key], ConfigCatalog.kinds[key]?.accepts(value) == true { result[key] = value }
      }
      receipt = ["settings": .object(result)]
      let overrides = result.keys.filter { settings.fileSource($0) != nil }
      if !overrides.isEmpty { receipt["overridden"] = JSONValue(overrides) }
      return .preview
    }
    guard let key = args["key"]?.string, Self.settingsKeys.contains(key), let kind = ConfigCatalog.kinds[key] else {
      throw ControlRefusal.denied
    }
    if handler == .config_get {
      guard let value = settings.values[key], kind.accepts(value) else { throw ControlRefusal.denied }
      receipt = ["key": .string(key), "value": value]
    }
    if settings.fileSource(key) != nil {
      if handler == .config_set { receipt["success"] = false }
      receipt["source"] = "config.json"
      return .preview
    }
    if handler == .config_get { return .preview }
    guard let raw = args["value"]?.string, let value = try? JSONValue.parseUnique(Data(raw.utf8)), kind.accepts(value) else {
      throw ControlRefusal.invalid_arguments
    }
    return .commands([Command("updateSettings", [.object([key: value])])], nil)
  }
}
