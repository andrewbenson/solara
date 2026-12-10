import Foundation
import SolaraModel

extension Session {
  public func loadSessionData(_ session: JSONValue?, downloads: JSONValue?, importingLegacy: Bool = false) -> HydrateData? {
    guard let session, session["version"] == .number(2), var object = session.object else { return nil }
    for key in ["launchTab", "launchBackdrop", "linkProfile", "nativeExport", "version"] { object.removeValue(forKey: key) }
    guard var data = try? HydrateData(json: object) else { return nil }
    data.orphanedProfileData = data.orphanedProfileData ?? []
    data.lastProfileId = data.lastProfileId ?? nil
    data.tabs = (data.tabs ?? []).filter { $0.newTabPlaceholder != true }
    data.groups = data.groups ?? JSMap()
    data.splits = data.splits ?? JSMap()
    data.parkedPins = data.parkedPins ?? JSMap()
    data.pinChoices = data.pinChoices ?? JSMap()
    data.pinSync = data.pinSync ?? JSMap()
    data.closedGroups = data.closedGroups ?? []
    data.deletedGroups = data.deletedGroups ?? []
    data.cleanedTabs = data.cleanedTabs ?? []
    let saved = (downloads?["downloads"]?.array ?? []).compactMap { $0.object.map(Download.init) }.filter { !$0.isPrivate }
    var engineIDs: Set<String> = []
    data.downloads = saved.enumerated().compactMap { index, row in
      let download = row.loaded(at: index)
      guard !download.isChromiumDownload || engineIDs.insert(download.id).inserted else { return nil }
      return download
    }
    let closesOrdinaryWindows = session["settings"]?["restoreSession"] == .bool(false)
    if closesOrdinaryWindows {
      var tabsById = JSMap<Tab>()
      for t in data.tabs ?? [] { tabsById[t.id] = t }
      var pinSource = BrowserState()
      pinSource.tabs = Table(tabsById)
      pinSource.groups = Table(data.groups ?? JSMap())
      pinSource.splits = Table(data.splits ?? JSMap())
      pinSource.windows = Table()
      let rawWindows = data.windows ?? JSMap()
      let keptWindows = rawWindows.filter { _, window in
        !window.incognito && !window.isSmall && (window.keptOnClose == true || (!importingLegacy && window.retainedByLegacyImport))
      }
      let closing = rawWindows.filter { id, _ in keptWindows[id] == nil }.values
      pinSource.windows = Table(keptWindows)
      let closingIds = Set(closing.map(\.id))
      var primary = data.primaryTabs ?? [:]
      var managed = Set<String>()
      pinSource.windows = Table(rawWindows)
      pinSource.primaryTabs = Table(primary)
      pinSource.settings = Settings.defaults.merging(data.settings?.object ?? [:])
      for (profileId, original) in primary {
        guard let id = original.windowId, closingIds.contains(id) else { continue }
        managed.formUnion(primaryArchiveExclusions(pinSource, id))
        var list = original
        parkPrimary(pinSource, profileId, &list)
        primary[profileId] = list
      }
      data.primaryTabs = primary
      pinSource.windows = Table(keptWindows)
      var parked = Table(data.parkedPins ?? JSMap())
      for w in closing { parked = parkWindowPins(parked, w, pinSource, history: false) }
      data.parkedPins = parked.map
      var closed = data.closedWindows ?? []
      for w in closing {
        let active = Set(w.activeTabIds.values)
        let tabs = w.tabIds.compactMap { tabsById[$0] }.filter { !managed.contains($0.id) && !pinSource.inPinnedContainer($0.id) }.map {
          ClosedWindowTab(snapshot: snapshotTab($0), active: active.contains($0.id), tabId: nil)
        }
        var entry = ClosedWindow(id: newId("cw"), profileId: w.profileId, sidebarOpen: w.sidebarOpen, frame: w.frame, tabs: tabs, groups: [], closedAt: now)
        entry.keepPresentation(of: w)
        if w.disablesWindowSync || primary.values.contains(where: { $0.scratchWindows.contains(w.id) }) {
          entry.windowSyncDisabled = true
        }
        entry.absent = w.absent.intersection(["frame"])
        if tabs.contains(where: { !$0.snapshot.url.isEmpty }) { closed.append(entry) }
      }
      data.closedWindows = Array(closed.suffix(10))
      data.windows = keptWindows
      data.windowOrder = data.windowOrder?.filter { keptWindows[$0] != nil }
      data.tabs = data.tabs?.filter { keptWindows[$0.windowId] != nil }
      data.groups = data.groups?.filter { _, group in keptWindows[group.windowId] != nil }
      data.splits = data.splits?.filter { _, split in keptWindows[split.windowId] != nil }
    }
    data.windows = data.windows?.mapValues { window in
      var shown = window
      if importingLegacy {
        shown.retainedByLegacyImport = closesOrdinaryWindows && shown.keptOnClose == true
      }
      shown.keptOnClose = nil
      return shown
    }
    return data
  }

  public func loadSession(_ session: JSONValue?, downloads: JSONValue?, importingLegacy: Bool = false) -> BrowserState {
    hydrate(loadSessionData(session, downloads: downloads, importingLegacy: importingLegacy) ?? HydrateData())
    let removed = Set((downloads?["removedDownloadIDs"]?.array ?? []).compactMap(\.string).filter { UUID(uuidString: $0) != nil })
    update {
      $0.removedDownloadIDs = removed
      $0.downloads.removeAll { removed.contains($0.id) }
    }
    return state
  }
}
