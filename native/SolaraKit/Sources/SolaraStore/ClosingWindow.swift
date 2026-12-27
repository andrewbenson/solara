import SolaraModel

struct ClosingWindowUndo: Sendable, Equatable {
  var before: BrowserState
  var after: BrowserState
  var closedAt: Double
  var chromeClosePending = false
  var liveBefore: [String: PageLiveFacts]
  var liveAfter: [String: PageLiveFacts] = [:]
  var affectedLiveIds: Set<String> = []
  var pendingLiveFinalization = true
  var liveChangesCaptured = false
  var heldPages: [String: HeldPageSeed]
  var heldProducers: [String: PageProducerFence]
  var endedHeldPages: Set<String> = []
  var retiredChromiumBrowsers: [String: Int] = [:]
}

func scrubPrivateClosingState(_ source: BrowserState, session: String, profiles: [String]) -> BrowserState {
  func retired(_ profile: String) -> Bool {
    Ids.isIncognitoProfile(profile) && (profiles.contains { $0.jsEquals(profile) } || source.privateSession(profile)?.jsEquals(session) == true)
  }
  let windows = source.windows.values.filter { $0.incognito && retired($0.profileId) }
  let windowIds = Set(windows.map { JSKey($0.id) })
  let tabIds = Set(source.tabs.values.filter { retired($0.profileId) || windowIds.contains(JSKey($0.windowId)) }.map { JSKey($0.id) })
  let groupIds = Set(source.groups.values.filter { retired($0.profileId) || windowIds.contains(JSKey($0.windowId)) }.map { JSKey($0.id) })
  let ids = windowIds.union(tabIds).union(groupIds).union(profiles.map(JSKey.init))
  func references(_ value: JSONValue) -> Bool {
    switch value {
    case .string(let value): retired(value) || ids.contains(JSKey(value)) || value.hasPrefix("restore:") && ids.contains(JSKey(String(value.dropFirst(8))))
    case .array(let values): values.contains(where: references)
    case .object(let values): values.contains { ids.contains(JSKey($0.key)) || references($0.value) }
    default: false
    }
  }
  let cleaner = Session(state: source, memory: StoreMemory(), env: PlainWebAddressing(), config: StoreConfig(), now: 0)
  for window in windows { cleaner.closeWindow(window.id) }
  var next = cleaner.state
  next.tabs = next.tabs.filtered { !retired($0.profileId) && !tabIds.contains(JSKey($0.id)) }
  next.groups = next.groups.filtered { !retired($0.profileId) && !references($0.jsonValue) }
  next.splits = next.splits.filtered { !references($0.jsonValue) }
  next.peeks = Table(next.peeks.map.filter { !windowIds.contains(JSKey($0)) && !references($1.jsonValue) })
  next.closedTabs = next.closedTabs.filter { !retired($0.tab.profileId) && !references($0.jsonValue) }
  next.closedWindows = next.closedWindows.filter { !retired($0.profileId) && !references($0.jsonValue) }
  next.closedGroups = next.closedGroups.filter { !$0.tabs.contains { retired($0.profileId) } && !references($0.jsonValue) }
  next.deletedGroups = next.deletedGroups.filter { !$0.tabs.contains { retired($0.profileId) } && !references($0.jsonValue) }
  next.cleanedTabs = next.cleanedTabs.filter { !retired($0.tab.profileId) && !references($0.jsonValue) }
  next.privateCleanedTabs = next.privateCleanedTabs.filter { key, _ in !windowIds.contains(JSKey(key)) }.mapValues { $0.filter { !retired($0.tab.profileId) && !references($0.jsonValue) } }
  next.privateSiteMutes = next.privateSiteMutes.filter { key, _ in !windowIds.contains(JSKey(key)) }
  next.parkedPins = Table(next.parkedPins.map.filter { !retired($0) && !references($1.jsonValue) })
  next.pinChoices = Table(next.pinChoices.map.filter { key, _ in !retired(key) })
  next.pinSync = Table(next.pinSync.map.filter { key, _ in !retired(key) })
  next.downloads = next.downloads.filter { download in
    if let profile = download.profile, retired(profile) { return false }
    return !(download.offTheRecord && (download.profile ?? "").jsEquals(session))
  }
  next.live = next.live.filter { !tabIds.contains(JSKey($0.key)) }
  next.find = next.find.filter { key, _ in !tabIds.contains(JSKey(key)) }
  next.selection = next.selection.filter { key, _ in !windowIds.contains(JSKey(key)) }.mapValues { TabSelection($0.ids.filter { !tabIds.contains(JSKey($0)) }) }
  next.selectionAnchors = next.selectionAnchors.filter { !windowIds.contains(JSKey($0)) && !tabIds.contains(JSKey($1.tabId)) }
  next.windowUi = next.windowUi.filter { !windowIds.contains(JSKey($0)) && !references($1.jsonValue) }
  next.caches.historyHints = next.caches.historyHints.filter { key, _ in !retired(key) }
  next.caches.playingAudio = next.caches.playingAudio.filter { !tabIds.contains(JSKey($0)) }
  return next
}

func scrubPrivateClosingMemory(_ memory: inout StoreMemory, session: String, profiles: [String]) {
  memory.closingWindowUndos = memory.closingWindowUndos.compactMapValues { undo in
    var undo = undo
    undo.before = scrubPrivateClosingState(undo.before, session: session, profiles: profiles)
    undo.after = scrubPrivateClosingState(undo.after, session: session, profiles: profiles)
    return undo
  }
  memory.closingWindowUndos = memory.closingWindowUndos.filter { $0.value.before.windows[$0.key] != nil }
}

private func undoClosingMap<T: Equatable>(_ current: JSMap<T>, _ before: JSMap<T>, _ after: JSMap<T>) -> JSMap<T>? {
  let changed = Set(before.keys + after.keys).filter { before[$0] != after[$0] }
  guard changed.allSatisfy({ current[$0] == after[$0] }) else { return nil }
  var next = current
  for key in changed { next[key] = before[key] }
  return JSMap((before.keys + current.keys.filter { !before.contains($0) }).compactMap { key in next[key].map { (key, $0) } })
}

private func undoClosingTable<T: Sendable & Equatable>(_ current: Table<T>, _ before: Table<T>, _ after: Table<T>) -> Table<T>? {
  undoClosingMap(current.map, before.map, after.map).map(Table.init)
}

private func undoClosingValue<T: Equatable>(_ current: T, _ before: T, _ after: T) -> T? {
  if before == after { return current }
  return current == after ? before : nil
}

private func restoreWindowOrder(_ current: [String], before: [String], id: String) -> [String] {
  guard let oldIndex = before.firstIndex(of: id) else { return current + [id] }
  var next = current
  let following = before.suffix(from: oldIndex + 1).compactMap { current.firstIndex(of: $0) }.first
  let preceding = before.prefix(oldIndex).reversed().compactMap { current.firstIndex(of: $0) }.first
  next.insert(id, at: following ?? preceding.map { $0 + 1 } ?? min(oldIndex, current.count))
  return next
}

private func restoreCloseArchive<T: Equatable>(_ current: [T], before: [T], after: [T], id: (T) -> String) -> [T] {
  if current == after { return before }
  let added = Set(after.map(id)).subtracting(before.map(id))
  return current.filter { !added.contains(id($0)) }
}

private func renamedClosingKey<T>(_ current: JSMap<T>, _ old: String, _ new: String) -> JSMap<T> {
  JSMap(current.map { ($0.key == old ? new : $0.key, $0.value) })
}

extension Session {
  func pruneClosingWindows() {
    memory.closingWindowUndos = memory.closingWindowUndos.filter { $0.value.chromeClosePending || now - $0.value.closedAt <= 30_000 }
    let expiring = memory.closingWindowUndos.filter { !$0.value.chromeClosePending }.sorted { $0.value.closedAt > $1.value.closedAt }
    for (id, _) in expiring.dropFirst(10) { memory.closingWindowUndos.removeValue(forKey: id) }
  }

  func captureClosingWindows(before: BrowserState, after: BrowserState) {
    guard !memory.hydrating else { return }
    pruneClosingWindows()
    for window in before.windows.values where after.windows[window.id] == nil {
      var pages: [String: HeldPageSeed] = [:]
      var producers: [String: PageProducerFence] = [:]
      for id in window.tabIds {
        if let producer = memory.pageProducerFence[id], !producer.retired { producers[id] = producer }
        guard let tab = before.tabs[id], var page = memory.pages[id], let generation = page.generation,
          producers[id]?.generation == generation else { continue }
        page.keepAlive = nil
        page.latchedThrough = 0
        pages[id] = HeldPageSeed(tab: tab, page: page, generation: generation)
      }
      var structuralBefore = before
      structuralBefore.live = [:]
      var structuralAfter = after
      structuralAfter.live = [:]
      memory.closingWindowUndos[window.id] = ClosingWindowUndo(before: structuralBefore, after: structuralAfter,
        closedAt: now, liveBefore: before.live, heldPages: pages, heldProducers: producers)
    }
    pruneClosingWindows()
  }

  func captureClosingWindowLiveChanges() {
    for id in memory.closingWindowUndos.keys {
      guard var undo = memory.closingWindowUndos[id], !undo.liveChangesCaptured else { continue }
      let affected = Set(undo.liveBefore.keys).union(state.live.keys).filter { undo.liveBefore[$0] != state.live[$0] }
      undo.affectedLiveIds = Set(affected)
      undo.liveBefore = undo.liveBefore.filter { undo.affectedLiveIds.contains($0.key) }
      undo.liveChangesCaptured = true
      memory.closingWindowUndos[id] = undo
    }
  }

  func finalizeClosingWindowLive() {
    for id in memory.closingWindowUndos.keys {
      guard var undo = memory.closingWindowUndos[id], undo.pendingLiveFinalization else { continue }
      undo.liveAfter = state.live.filter { undo.affectedLiveIds.contains($0.key) }
      undo.pendingLiveFinalization = false
      memory.closingWindowUndos[id] = undo
    }
  }

  func updateHeldPageURL(_ url: String, seed: inout HeldPageSeed, before: BrowserState) {
    guard seed.tab.url != url else { return }
    var context = before
    context.settings = state.settings
    let change = onUrlChange(context, seed.tab, url)
    if let muted = change.muted { seed.tab.muted = muted }
    if let pinned = change.pinnedUrl { seed.tab.pinnedUrl = pinned }
    if truthy(seed.tab.wakeAdoptId) { seed.tab.wakeAdoptId = nil }
    seed.tab.url = url
  }

  func reportHeldPage(_ id: String, report: JSONValue, type: String, generation: String?) throws {
    guard type != "keepAlive", type != "latch", let generation else { return }
    pruneClosingWindows()
    for windowId in memory.closingWindowUndos.keys {
      guard var undo = memory.closingWindowUndos[windowId],
        let producer = undo.heldProducers[id], producer.generation == generation, !producer.retired else { continue }
      if type == "gone" {
        if let seed = undo.heldPages[id], seed.restorable, seed.tab.engine == "chromium",
          let browserId = seed.page.ready?.browserId, browserId > 0 {
          undo.retiredChromiumBrowsers[id] = browserId
        }
        undo.heldPages[id] = nil
        undo.heldProducers[id] = nil
        undo.endedHeldPages.insert(id)
        memory.closingWindowUndos[windowId] = undo
        return
      }
      let allowed: Set<String> = ["navigation", "favicon", "media", "download", "discarded", "ready", "failed", "loadError", "moved", "advance"]
      guard allowed.contains(type), var seed = undo.heldPages[id], seed.generation == generation else { return }
      if type == "favicon" {
        guard let source = report["source"]?.string, !source.isEmpty else { throw CommandError("pageReport: malformed favicon") }
        seed.tab.favicon = source
        seed.page.faviconPage = seed.tab.url.isEmpty ? nil : seed.tab.url
      }
      let others = undo.before.windows[windowId]?.tabIds.contains { $0 != id && undo.before.tabs[$0]?.profileId == seed.tab.profileId } ?? false
      let effects = try interpretPageReport(report, type: type, tab: seed.tab, page: &seed.page, hasOtherProfileTab: others, heldNavigationURL: seed.adoptNavigationURL)
      for effect in effects {
        applyPageLiveEffect(effect, report: report, page: &seed.page)
        switch effect {
        case .navigated(let url, let title, let loading, _, _):
          if faviconOutlivedPage(seed.page, url: url, loading: loading) {
            seed.tab.favicon = nil
            seed.page.faviconPage = nil
          }
          updateHeldPageURL(url, seed: &seed, before: undo.before)
          seed.tab.title = title
        case .adoptNavigation(let url):
          seed.adoptNavigationURL = url
          if truthy(seed.tab.wakeAdoptId) { seed.tab.wakeAdoptId = nil }
        case .updateURL(let url): updateHeldPageURL(url, seed: &seed, before: undo.before)
        case .resetToNewTab:
          updateHeldPageURL("", seed: &seed, before: undo.before)
          seed.tab.title = ""
          seed.tab.favicon = nil
          seed.page.faviconPage = nil
        case .closeTab: seed.restorable = false
        default: break
        }
      }
      undo.heldPages[id] = seed
      memory.closingWindowUndos[windowId] = undo
      return
    }
  }

  func rememberClosingWindow(_ id: String, before: BrowserState) {
    pruneClosingWindows()
    guard var undo = memory.closingWindowUndos[id] else { return }
    var structuralBefore = before
    structuralBefore.live = [:]
    var structuralAfter = state
    structuralAfter.live = [:]
    undo.before = structuralBefore
    undo.after = structuralAfter
    memory.closingWindowUndos[id] = undo
  }

  public func restoreClosingWindow(_ window: BrowserWindow, _ tabs: [Tab], _ groups: [TabGroup], _ splits: [SplitView], chromeWindow: String,
    liveTabIds: [String], recoveringChromeClose: Bool = false, reofferedTabIds: Set<String> = []) -> String? {
    let s = state
    pruneClosingWindows()
    guard let undo = memory.closingWindowUndos[window.id],
          let original = undo.before.windows[window.id], original.profileId == window.profileId, original.kind == window.kind,
          original.incognito == window.incognito, original.tabIds == window.tabIds,
          Set(original.tabIds).count == original.tabIds.count,
          Set(tabs.map(\.id)) == Set(original.tabIds), tabs.count == original.tabIds.count,
          Set(groups.map(\.id)) == Set(undo.before.groups.values.filter { $0.windowId == window.id }.map(\.id)),
          Set(splits.map(\.id)) == Set(undo.before.splits.values.filter { $0.windowId == window.id }.map(\.id)) else { return nil }
    let profileId = original.incognito ? (original.originalProfileId ?? Ids.incognitoOriginal(original.profileId)) : original.profileId
    let wanted = Set(original.tabIds)
    let live = Set(liveTabIds).intersection(wanted).filter {
      undo.before.tabs[$0]?.newTabPlaceholder != true && (!undo.endedHeldPages.contains($0) || reofferedTabIds.contains($0))
        && undo.heldPages[$0]?.restorable != false
    }
    guard !live.isEmpty else { return nil }
    let wantedGroups = Set(groups.map(\.id))
    let wantedSplits = Set(splits.map(\.id))
    guard s.profiles[profileId] != nil,
          original.tabIds.allSatisfy({ s.tabs[$0] == nil && undo.before.tabs[$0].map { tab in
            s.profiles[Ids.isIncognitoProfile(tab.profileId) ? Ids.incognitoOriginal(tab.profileId) : tab.profileId] != nil
          } == true }),
          wantedGroups.allSatisfy({ s.groups[$0] == nil }),
          wantedSplits.allSatisfy({ s.splits[$0] == nil }),
          !s.windows.values.contains(where: { $0.tabIds.contains(where: wanted.contains) || $0.activeTabIds.values.contains(where: wanted.contains) }),
          !s.groups.values.contains(where: { !$0.tabIds.allSatisfy { !wanted.contains($0) } || $0.parentId.map(wantedGroups.contains) == true || $0.pinnedOpenerId.map(wanted.contains) == true }),
          !s.splits.values.contains(where: { !$0.tabIds.allSatisfy { !wanted.contains($0) } }) else { return nil }
    let before = undo.before
    let after = undo.after
    guard undo.affectedLiveIds.allSatisfy({ id in
      s.live[id] == undo.liveAfter[id] || undo.liveAfter[id] == nil && s.live[id] == PageLiveFacts()
    }) else { return nil }
    let seedCount = live.filter { undo.heldPages[$0] != nil }.count
    guard memory.nextPageModelSerial <= pageMaximumSafeInteger - seedCount else { return nil }
    guard let windows = undoClosingTable(s.windows, before.windows, after.windows),
          let restoredTabs = undoClosingTable(s.tabs, before.tabs, after.tabs),
          let restoredGroups = undoClosingTable(s.groups, before.groups, after.groups),
          let restoredSplits = undoClosingTable(s.splits, before.splits, after.splits),
          let peeks = undoClosingTable(s.peeks, before.peeks, after.peeks),
          let parkedPins = undoClosingTable(s.parkedPins, before.parkedPins, after.parkedPins),
          let pinChoices = undoClosingTable(s.pinChoices, before.pinChoices, after.pinChoices),
          let pinSync = undoClosingTable(s.pinSync, before.pinSync, after.pinSync),
          let privateCleanedTabs = undoClosingMap(s.privateCleanedTabs, before.privateCleanedTabs, after.privateCleanedTabs),
          let privateSiteMutes = undoClosingMap(s.privateSiteMutes, before.privateSiteMutes, after.privateSiteMutes),
          let find = undoClosingMap(s.find, before.find, after.find),
          let selection = undoClosingMap(s.selection, before.selection, after.selection),
          let selectionAnchors = undoClosingMap(s.selectionAnchors, before.selectionAnchors, after.selectionAnchors),
          let windowUi = undoClosingMap(s.windowUi, before.windowUi, after.windowUi) else { return nil }
    let closedTabs: [ClosedTab]
    let closedWindows: [ClosedWindow]
    let windowOrder: [String]
    var ui = s.ui
    if recoveringChromeClose {
      closedTabs = restoreCloseArchive(s.closedTabs, before: before.closedTabs, after: after.closedTabs, id: \.id)
      closedWindows = restoreCloseArchive(s.closedWindows, before: before.closedWindows, after: after.closedWindows, id: \.id)
      windowOrder = restoreWindowOrder(s.windowOrder, before: before.windowOrder, id: window.id)
      ui.focusedWindowId = window.id
      ui.focusOrder = [window.id] + s.ui.focusOrder.filter { $0 != window.id }
      ui.lastProfileId = linkProfileOf(before, original) ?? s.ui.lastProfileId
    } else {
      guard let tabs = undoClosingValue(s.closedTabs, before.closedTabs, after.closedTabs),
        let windows = undoClosingValue(s.closedWindows, before.closedWindows, after.closedWindows),
        let order = undoClosingValue(s.windowOrder, before.windowOrder, after.windowOrder),
        let focus = undoClosingValue(s.ui.focusedWindowId, before.ui.focusedWindowId, after.ui.focusedWindowId),
        let focusOrder = undoClosingValue(s.ui.focusOrder, before.ui.focusOrder, after.ui.focusOrder),
        let profile = undoClosingValue(s.ui.lastProfileId, before.ui.lastProfileId, after.ui.lastProfileId) else { return nil }
      closedTabs = tabs
      closedWindows = windows
      windowOrder = order
      ui.focusedWindowId = focus
      ui.focusOrder = focusOrder
      ui.lastProfileId = profile
    }
    let pinTabs = Set(original.tabIds.compactMap { before.tabs[$0] }.filter { before.inPinnedContainer($0.id) }.map(\.pinKeyOrId))
    let pinGroups = Set(before.groups.values.filter { $0.windowId == window.id && $0.pinned }.map(\.pinKeyOrId))
    guard !parkedPins.values.contains(where: { park in
      park.tabs.contains { wanted.contains($0.id) || pinTabs.contains($0.id) || $0.groupId.map { wantedGroups.contains($0) || pinGroups.contains($0) } == true } || park.groups.contains { wantedGroups.contains($0.id) || pinGroups.contains($0.id) || $0.parentId.map { wantedGroups.contains($0) || pinGroups.contains($0) } == true }
        || (park.splits ?? []).contains { $0.ids.contains { wanted.contains($0) || pinTabs.contains($0) } }
    }) else { return nil }
    let id = newId("w")
    var next = s
    var restored = original
    restored.id = id
    restored.chromeWindow = chromeWindow
    var remappedWindows = windows.map
    remappedWindows[window.id] = restored
    next.windows = Table(renamedClosingKey(remappedWindows, window.id, id))
    next.tabs = Table(restoredTabs.map.mapValues { tab in
      var tab = tab
      if tab.windowId == window.id { tab.windowId = id }
      return tab
    })
    next.groups = Table(restoredGroups.map.mapValues { group in
      var group = group
      if group.windowId == window.id { group.windowId = id }
      return group
    })
    next.splits = Table(restoredSplits.map.mapValues { split in
      var split = split
      if split.windowId == window.id { split.windowId = id }
      return split
    })
    next.peeks = Table(renamedClosingKey(peeks.map, window.id, id))
    next.parkedPins = parkedPins
    next.pinChoices = pinChoices
    next.pinSync = pinSync
    next.privateCleanedTabs = renamedClosingKey(privateCleanedTabs, window.id, id)
    next.privateSiteMutes = renamedClosingKey(privateSiteMutes, window.id, id)
    next.closedTabs = closedTabs
    next.closedWindows = closedWindows
    next.windowOrder = windowOrder.map { $0 == window.id ? id : $0 }
    if ui.focusedWindowId == window.id { ui.focusedWindowId = id }
    ui.focusOrder = ui.focusOrder.map { $0 == window.id ? id : $0 }
    next.ui = ui
    next.find = find
    let retained = live.union(original.tabIds.filter { id in
      guard let tab = before.tabs[id], tab.newTabPlaceholder != true, !hasOwnOrSharedPage(tab),
        undo.heldPages[id] == nil, !undo.endedHeldPages.contains(id) else { return false }
      return tab.url.isEmpty || tab.unloaded == true
    })
    var activeTabIds = JSMap<String>()
    for tabId in original.tabIds where retained.contains(tabId) {
      let profileId = before.tabs[tabId]!.profileId
      if activeTabIds[profileId] == nil { activeTabIds[profileId] = tabId }
    }
    for (profileId, tabId) in original.activeTabIds where retained.contains(tabId) { activeTabIds[profileId] = tabId }
    next.windows[id]!.activeTabIds = activeTabIds
    if activeTabIds[original.profileId] == nil {
      let profileId = before.tabs[original.tabIds.first(where: retained.contains)!]!.profileId
      next.windows[id]!.profileId = profileId
      if next.ui.focusedWindowId == id && !original.incognito { next.ui.lastProfileId = profileId }
    }
    if let peek = next.peeks[id], !retained.contains(peek.tabId) { next = withoutPeek(next, id) }
    let missing = original.tabIds.filter { !retained.contains($0) }
    next = unloadPinnedTabs(next, missing, expand: false)
    next = removeTabs(next, missing.filter { !next.inPinnedContainer($0) }, record: true)
    next.find = next.find.filter { tabId, _ in !wanted.contains(tabId) || retained.contains(tabId) && next.tabs[tabId]?.unloaded != true }
    next.selection = renamedClosingKey(selection, window.id, id)
    if let picked = next.selection[id] {
      let kept = picked.ids.filter { retained.contains($0) && next.tabs[$0]?.unloaded != true && next.tabs[$0] != nil }
      next.selection[id] = kept.isEmpty ? nil : TabSelection(kept)
    }
    next.selectionAnchors = renamedClosingKey(selectionAnchors, window.id, id)
    if let anchor = next.selectionAnchors[id], !retained.contains(anchor.tabId) || next.tabs[anchor.tabId]?.unloaded == true || next.tabs[anchor.tabId] == nil {
      next.selectionAnchors[id] = nil
    }
    next.windowUi = renamedClosingKey(windowUi, window.id, id)
    for tabId in undo.affectedLiveIds where next.tabs[tabId] != nil && !wanted.contains(tabId) {
      next.live[tabId] = undo.liveBefore[tabId]
    }
    for tabId in original.tabIds {
      guard var tab = next.tabs[tabId], live.contains(tabId), tab.unloaded != true else { continue }
      if var seed = undo.heldPages[tabId], let producer = undo.heldProducers[tabId],
        producer.generation == seed.generation, !producer.retired {
        if let url = seed.adoptNavigationURL { seed.tab.navigation = navigationTo(url) }
        tab.url = seed.tab.url
        tab.title = seed.tab.title
        tab.takeFavicon(from: seed.tab)
        tab.muted = seed.tab.muted
        tab.pinnedUrl = seed.tab.pinnedUrl
        tab.wakeAdoptId = seed.tab.wakeAdoptId
        tab.navigation = seed.tab.navigation
        tab.markAbsent(seed.tab.absent.intersection(["pinnedUrl", "navigation"]))
        memory.nextPageModelSerial += 1
        seed.page.modelSerial = memory.nextPageModelSerial
        seed.page.keepAlive = nil
        seed.page.latchedThrough = 0
        memory.pages[tabId] = seed.page
        memory.pageProducerFence[tabId] = producer
        next.live[tabId] = seed.page.live.facts
      } else {
        next.live[tabId] = undo.liveBefore[tabId] ?? PageLiveFacts()
        memory.pages[tabId] = nil
        if let producer = undo.heldProducers[tabId], !producer.retired { memory.pageProducerFence[tabId] = producer }
      }
      memory.feedWatermark[tabId] = nil
      next.tabs[tabId] = tab
    }
    next = restorePrimaryPresenters(next, window: window.id, restored: id, undo: undo)
    next = restoreWindowObjectPresentations(next, window: window.id, restored: id, undo: undo)
    memory.closingWindowUndos.removeValue(forKey: window.id)
    set(next)
    return id
  }
}
