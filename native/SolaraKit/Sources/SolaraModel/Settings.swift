public struct Settings: Sendable, Hashable {
  public var values: JSONObject
  public internal(set) var fileLayer: SettingsFileLayer?

  public init(values: JSONObject, fileLayer: SettingsFileLayer? = nil) {
    var values = values
    values.removeValue(forKey: SettingsFileLayer.replicaKey)
    values.removeValue(forKey: "cliControl")
    for key in Self.bookkeepingKeys {
      if let keys = values[key]?.array, keys.contains("cliControl") {
        values[key] = .array(keys.filter { $0 != "cliControl" })
      }
    }
    self.values = values
    self.fileLayer = fileLayer
  }

  public static let defaultProfileID = "default"
  static let toolbarStaysOnScroll = "toolbarStaysOnScroll"
  static let selectionSearchOff = "selectionSearchOff"
  public static let bookkeepingKeys: Set<String> = ["chosen", "inferred"]

  public static let defaults = Settings(values: [
    "warnBeforeQuitting": true,
    "warnBeforeClosingWindow": true,
    "restoreSession": true,
    "loadAllProfilesAtLaunch": false,
    "searchEngine": "google",
    "customSearchUrl": "",
    "customSearchEngines": [],
    "extensionSearchEngines": [],
    "searchSuggestions": true,
    "showSelectionSearch": false,
    "commandBarPreference": "website",
    "tabLayout": "sidebar",
    "hideToolbarWhileScrolling": false,
    "newTabPosition": "top",
    "newTabButtonPosition": "top",
    "newTabOpens": "page",
    "warnBeforeClosingLastTab": true,
    "undoReopensClosedTab": false,
    "showTabNumberHints": true,
    "warnBeforeMovingTabsToProfile": true,
    "shareTabsAcrossWindows": false,
    "tabReorderHaptics": true,
    "extendWebsiteColor": true,
    "cmdClickCreatesTabGroup": true,
    "optShiftClickOpensInGroup": true,
    "peekModifier": "shift",
    "pinnedLinkTarget": "peek",
    "splitLinkModifier": "altShift",
    "autoGroupMeetingTabs": true,
    "cleanUpInactiveTabsAfterHours": nil,
    "suggestTabCleanUp": true,
    "mutedSites": [],
    "neverTranslateSites": [:],
    "developerMode": [:],
    "autoPictureInPicture": true,
    "videoUpscaling": true,
    "sidebarMediaControls": true,
    "hoverCardMemoryUsage": true,
    "sidebarPosition": "left",
    "sidebarWidth": 190,
    "sidebarIconsOnly": false,
    "showSidebarButton": true,
    "showClearButton": true,
    "balancedTopApps": false,
    "pinnedTabIconRing": false,
    "selectedTabGlow": "full",
    "pageScrollBars": "system",
    "fadeUnloadedTabs": false,
    "showUnreadBadges": true,
    "sleepInactiveTabs": true,
    "sleepTabsAfterMinutes": 30,
    "keepAwakeSites": [],
    "keepAwakeAdoptedProfiles": [],
    "warnBeforeClosingTabGroup": true,
    "batterySaverWhen": "lowBattery",
    "extensionSidePanelWidth": 360,
    "showFullUrl": false,
    "allowJavaScriptFromAppleEvents": false,
    "bookmarksBar": "never",
    "hideBookmarksBarImport": false,
    "appearance": "auto",
    "addressBar": "toolbar",
    "commandBarPlacement": "field",
    "spacesFollowAppearance": true,
    "defaultProfileId": .string(defaultProfileID),
    "shortcuts": [:],
    "shortcutPrecedence": [:],
    "openLinksInLittleSolara": true,
    "littleSolaraKeepsNewTabLinks": false,
    "littleSolaraSize": [900, 640],
    "pageEngine": "chromium",
    "websiteEngines": [:],
    "migrations": [.string(toolbarStaysOnScroll), .string(selectionSearchOff)],
    "protectedVideoInWebKit": true,
  ])

  public subscript(key: String) -> JSONValue? {
    get { values[key] }
    set { values[key] = newValue }
  }

  public func string(_ key: String) -> String? { values[key]?.string }
  public func bool(_ key: String) -> Bool { values[key]?.truthy ?? false }
  public func number(_ key: String) -> Double? { values[key]?.number }
  public func strings(_ key: String) -> [String]? { values[key]?.array?.compactMap(\.string) }

  public var chosen: [String]? { strings("chosen") }
  public var inferred: [String]? { strings("inferred") }
  public var migrations: [String]? { strings("migrations") }

  public var littleSolaraGestures: Bool { values["littleSolaraGestures"]?.bool ?? true }
  public var loadAllProfilesAtLaunch: Bool { values["loadAllProfilesAtLaunch"]?.bool ?? false }
  public var restoreSession: Bool { values["restoreSession"]?.bool ?? true }
  public var defaultProfileId: String { string("defaultProfileId") ?? Self.defaultProfileID }
  public var peekModifier: String {
    let value = string("peekModifier") ?? ""
    return ["alt", "shift", "off"].contains(value) ? value : "shift"
  }
  public var splitLinkModifier: String {
    string("splitLinkModifier") == "alt" && peekModifier != "alt" ? "alt" : "altShift"
  }

  public var json: JSONValue { .object(values) }

  public func withLinkKeysApart(_ patch: JSONObject) -> JSONObject {
    var patch = patch
    if patch["peekModifier"]?.string == "alt", !patch.contains("splitLinkModifier"), string("splitLinkModifier") == "alt" {
      patch["splitLinkModifier"] = "altShift"
      return patch
    }
    if patch["splitLinkModifier"]?.string == "alt", !patch.contains("peekModifier"), peekModifier == "alt" {
      patch["peekModifier"] = "shift"
      return patch
    }
    return patch
  }

  public func choosing(_ patch: JSONObject) -> Settings {
    let chosen = self.chosen ?? []
    let added = patch.keys.filter { $0 != "chosen" && $0 != "inferred" && !chosen.contains($0) }
    let (routed, layer) = routedThroughFile(patch)
    var next = values
    for (key, value) in routed { next[key] = value }
    if !added.isEmpty { next["chosen"] = JSONValue(chosen + added) }
    if let inferred = self.inferred {
      next["inferred"] = JSONValue(inferred.filter { !patch.contains($0) })
    }
    return Settings(values: next, fileLayer: layer)
  }

  public func merging(_ patch: JSONObject) -> Settings {
    let (routed, layer) = routedThroughFile(patch)
    var next = values
    for (key, value) in routed { next[key] = value }
    return Settings(values: next, fileLayer: layer)
  }

  public func updated(_ patch: JSONObject, fromSync: Bool) -> Settings {
    fromSync ? merging(patch) : choosing(withLinkKeysApart(patch))
  }

  public static func migrateSaved(_ saved: JSONObject?) -> JSONObject? {
    guard let saved else { return nil }
    return withNewTabButtonPosition(selectionSearchOff(keepToolbarOnScroll(withoutBatterySaver(LegacyNames.settings(saved)))))
  }

  public static func hydrated(from saved: JSONValue?) -> Settings {
    let migrated = migrateSaved(saved?.object)
    let legacy: [String]? = migrated.flatMap { ($0["chosen"]?.truthy ?? false) ? nil : $0.keys }
    var values = defaults.values
    for (key, value) in migrated ?? [:] { values[key] = value }
    let present = { (value: JSONValue?) in value.flatMap { $0.isNull ? nil : $0 } }
    values["chosen"] = legacy.map(JSONValue.init) ?? present(migrated?["chosen"]) ?? []
    values["inferred"] = legacy.map(JSONValue.init) ?? present(migrated?["inferred"]) ?? []
    return Settings(values: values)
  }

  public func repairingDefaultProfile(profileOrder: [String]) -> Settings {
    guard let first = profileOrder.first,
      string("defaultProfileId").map({ id in profileOrder.contains { $0.jsEquals(id) } }) != true
    else { return self }
    var next = self
    next.values["defaultProfileId"] = .string(first)
    return next
  }

  private static func includesMigration(_ name: String, in saved: JSONObject) -> Bool {
    let migrations = saved["migrations"]
    if case .opaqueUTF16(let units) = migrations {
      return String(decoding: units, as: UTF16.self).jsIndexOf(name) >= 0
    }
    return migrations?.string.map { $0.jsIndexOf(name) >= 0 } == true || migrations?.array?.contains(.string(name)) == true
  }

  private static func addingMigration(_ name: String, to saved: JSONObject) -> JSONValue {
    let migrations = saved["migrations"]
    if case .opaqueUTF16(let units) = migrations {
      var entries: [JSONValue] = []
      var index = 0
      while index < units.count {
        let unit = units[index]
        if (0xD800...0xDBFF).contains(unit), index + 1 < units.count, (0xDC00...0xDFFF).contains(units[index + 1]) {
          entries.append(.string(String(decoding: units[index...index + 1], as: UTF16.self)))
          index += 2
        } else {
          entries.append((0xD800...0xDFFF).contains(unit) ? .opaqueUTF16([unit]) : .string(String(decoding: [unit], as: UTF16.self)))
          index += 1
        }
      }
      return .array(entries + [.string(name)])
    }
    let entries = migrations?.array ?? migrations?.string?.unicodeScalars.map { .string(String($0)) } ?? []
    return .array(entries + [.string(name)])
  }

  static func keepToolbarOnScroll(_ saved: JSONObject) -> JSONObject {
    if includesMigration(toolbarStaysOnScroll, in: saved) { return saved }
    var next = saved
    next["hideToolbarWhileScrolling"] = false
    next["migrations"] = addingMigration(toolbarStaysOnScroll, to: saved)
    return next
  }

  static func selectionSearchOff(_ saved: JSONObject) -> JSONObject {
    if includesMigration(selectionSearchOff, in: saved) { return saved }
    let chosen = saved["chosen"]?.array
    let inferred = saved["inferred"]?.array
    let picked = chosen.map { $0.contains("showSelectionSearch") && inferred?.contains("showSelectionSearch") != true } ?? true
    var next = saved
    if !picked {
      next["showSelectionSearch"] = false
      next["chosen"] = .array((chosen ?? []).filter { $0 != "showSelectionSearch" })
      if let inferred { next["inferred"] = .array(inferred.filter { $0 != "showSelectionSearch" }) }
    }
    next["migrations"] = addingMigration(selectionSearchOff, to: saved)
    return next
  }

  static func withNewTabButtonPosition(_ saved: JSONObject) -> JSONObject {
    if saved.contains("newTabButtonPosition") || saved["newTabPosition"]?.string != "top" { return saved }
    func alongside(_ keys: [JSONValue]) -> JSONValue {
      .array(keys.contains("newTabPosition") ? addingChoice("newTabButtonPosition", to: keys) : keys)
    }
    var next = saved
    next["newTabButtonPosition"] = "top"
    if let chosen = saved["chosen"]?.array { next["chosen"] = alongside(chosen) }
    if let inferred = saved["inferred"]?.array { next["inferred"] = alongside(inferred) }
    return next
  }

  private static func addingChoice(_ key: String, to values: [JSONValue]) -> [JSONValue] {
    var seen = Set<JSONValue>()
    return (values + [.string(key)]).filter { value in
      switch value {
      case .array, .object: true
      default: seen.insert(value).inserted
      }
    }
  }

  static func withoutBatterySaver(_ saved: JSONObject) -> JSONObject {
    guard let batterySaver = saved["batterySaver"] else { return saved }
    var rest = saved
    rest.removeValue(forKey: "batterySaver")
    let chosen = rest["chosen"]?.array
    let inferred = rest["inferred"]?.array
    let explicit = batterySaver == .bool(false)
      || (batterySaver == .bool(true) && chosen?.contains("batterySaver") == true && inferred?.contains("batterySaver") != true)
    if let chosen {
      let keys = chosen.filter { $0 != "batterySaver" }
      rest["chosen"] = .array(explicit ? addingChoice("batterySaverWhen", to: keys) : keys)
    }
    if let inferred { rest["inferred"] = .array(inferred.filter { $0 != "batterySaver" }) }
    if explicit, rest["batterySaverWhen"] == nil {
      rest["batterySaverWhen"] = batterySaver == .bool(true) ? "unplugged" : "never"
    }
    return rest
  }
}

public func uniqued(_ keys: [String]) -> [String] {
  var seen = Set<String>()
  return keys.filter { seen.insert($0).inserted }
}
