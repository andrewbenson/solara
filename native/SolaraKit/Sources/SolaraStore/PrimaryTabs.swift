import CryptoKit
import Foundation
import SolaraModel

extension Session {
  func primaryEligible(_ tab: Tab, in state: BrowserState) -> Bool {
    !state.inPinnedContainer(tab.id) && tab.newTabPlaceholder != true && tab.liveItem == nil
      && state.peeks[tab.windowId]?.tabId != tab.id
  }

  func primaryMembers(_ state: BrowserState, _ profile: String, _ windowId: String) -> [Tab] {
    (state.windows[windowId]?.tabIds ?? []).compactMap { state.tabs[$0] }.filter {
      $0.profileId == profile && primaryEligible($0, in: state)
    }
  }

  private func primarySeedURL(_ tab: Tab) -> String? {
    if let url = memory.pages[tab.id]?.committedURL { return url }
    if config.reportsDocumentCommits && hasPage(tab) { return nil }
    return tab.url
  }

  func enrollPrimaryMembers(_ state: BrowserState, _ profile: String, _ windowId: String,
    prior: BrowserState? = nil, committed: (id: String, url: String)? = nil, list: inout PrimaryTabState,
    container: String = PrimaryTabRecords.container, members: [Tab]? = nil, priorMembers: [Tab]? = nil)
  {
    var byTab: [String: String] = [:]
    for (id, tabId) in list.bindings { byTab[tabId] = id }
    let previous = prior.map { before in
      (priorMembers ?? primaryMembers(before, profile, windowId).filter { objectPlacement($0, in: before, list: list) == nil })
        .map(\.id).filter { byTab[$0] != nil }
    }
    var ids: [String] = []
    var enrolled: [String] = []
    let eligible = members ?? primaryMembers(state, profile, windowId).filter { objectPlacement($0, in: state, list: list) == nil }
    for tab in eligible {
      let before = prior?.tabs[tab.id]
      let commitURL = committed?.id == tab.id ? committed?.url : nil
      let bound = byTab[tab.id]
      let seedURL = commitURL ?? primarySeedURL(tab)
      if bound == nil {
        guard !list.unbound.contains(tab.id),
          prior == nil || before?.windowId != windowId || before?.profileId != profile || commitURL != nil
            || prior?.primaryTabs[profile]?.unbound.contains(tab.id) == true,
          let seedURL, PrimaryTabRecords.eligibleURL(seedURL) else { continue }
      }
      let id = bound ?? UUID().uuidString.lowercased()
      let pageKey = PrimaryTabRecords.key(id, "page")
      let existing = list.records[pageKey]
      if bound == nil {
        list.local.insert(id)
        list.bindings[id] = tab.id
      }
      if let url = commitURL ?? (existing == nil ? seedURL : nil), PrimaryTabRecords.eligibleURL(url),
        existing?["u"]?.string != url {
        let title = commitURL == nil && url == tab.url ? tab.title : ""
        list.recordEdit(pageKey, ["u": .string(url), "t": .string(title), "label": JSONValue(tab.customTitle)])
      } else if before?.customTitle != tab.customTitle, var page = existing?.object {
        page["label"] = JSONValue(tab.customTitle)
        list.recordEdit(pageKey, .object(page))
      }
      if commitURL != nil { list.deferredPages.remove(id) }
      ids.append(id)
      enrolled.append(tab.id)
    }
    guard previous != enrolled || ids.contains(where: { list.records[PrimaryTabRecords.key($0, "place")]?["c"] != .string(container) }) else { return }
    let placements = ids.map { PrimaryTabRecords.key($0, "place") }
    let old = placements.map { key in
      list.records[key]?["c"] == .string(container) ? list.records[key]?["pos"]?.string : nil
    }
    let identity = ids.map { (key: $0, id: $0.filter { $0 != "-" }) }
    guard let positions = try? fractionalPositions(old, bookmarks: identity) else { return }
    for (key, pos) in zip(placements, positions) {
      var placement = list.records[key]?["c"] == .string(container) ? list.records[key]?.object ?? [:] : [:]
      placement["c"] = .string(container)
      placement["pos"] = .string(pos)
      list.recordEdit(key, .object(placement))
    }
  }

  private func primaryPresenter(in state: BrowserState, profile: String, among candidates: Set<String>? = nil) -> String? {
    let order = state.ui.focusOrder + Array(state.windowOrder.reversed())
    return order.first { id in
      guard let window = state.windows[id], !window.incognito, !window.isSmall, !state.isWindowSyncDisabled(id) else { return false }
      guard !state.hasSeparateWindowObject(id, outside: profile) else { return false }
      return candidates?.contains(id) ?? (window.profileId == profile)
    }
  }

  private func attachPrimary(_ list: inout PrimaryTabState, to id: String, profile: String, incumbents: BrowserState) {
    list.windowId = id
    if let object = list.objects.first(where: { $0.value.window == id && $0.value.group == nil }) {
      list.objects[object.key] = WindowObjectPlacement(window: id, group: newId("g"))
    }
    let bound = Set(list.bindings.values)
    list.unbound.formUnion(primaryMembers(incumbents, profile, id).map(\.id).filter { !bound.contains($0) })
  }

  func restoreParkedPrimaryTabs(_ state: BrowserState) -> BrowserState {
    guard !sharesTabs(state) else { return state }
    var next = state
    for (profile, original) in state.primaryTabs where original.windowId == nil {
      guard let id = primaryPresenter(in: state, profile: profile) else { continue }
      var list = original
      attachPrimary(&list, to: id, profile: profile, incumbents: state)
      next = projectPrimary(next, profile, &list)
      next = projectWindowObjects(next, profile, &list)
      next.primaryTabs[profile] = list
    }
    return next
  }

  func reconcilePrimaryTabs(_ input: BrowserState, previous: BrowserState) -> BrowserState {
    guard !primaryTabsApplying, !input.primaryTabs.isEmpty,
      input.tabs.changed(from: previous.tabs) || input.windows.changed(from: previous.windows)
        || input.groups.changed(from: previous.groups) || input.peeks.changed(from: previous.peeks)
        || input.profiles.changed(from: previous.profiles) || input.primaryTabs.changed(from: previous.primaryTabs)
        || sharesTabs(input) != sharesTabs(previous) else { return input }
    var next = input
    for (profile, original) in input.primaryTabs {
      guard input.profiles[profile] != nil else {
        next.primaryTabs.remove([profile])
        continue
      }
      var list = original
      list.withdrawnLocalTabs = Set(list.withdrawnLocalTabs.filter { input.tabs[$0]?.profileId == profile })
      list.unbound = Set(list.unbound.filter {
        guard let tab = input.tabs[$0], tab.profileId == profile else { return false }
        if tab.windowId == list.windowId { return true }
        guard list.objectDevice != nil else { return false }
        return previous.tabs[$0].map { $0.windowId != list.windowId } ?? true
      })
      let sharing = sharesTabs(input)
      let remirroring = sharing || sharesTabs(previous) || mirroring > 0
      let lostWindow = list.windowId.map { input.windows[$0] == nil } ?? false
      if remirroring {
        for (identity, tabId) in list.bindings where next.tabs[tabId] == nil {
          guard let old = previous.tabs[tabId], let tab = next.tabs.values.first(where: {
            $0.profileId == profile && primaryEligible($0, in: next)
              && ($0.pinKeyOrId == old.pinKeyOrId || previous.tabs[$0.id]?.pinKeyOrId == old.pinKeyOrId)
          }) else { continue }
          list.bindings[identity] = tab.id
        }
      }
      if lostWindow {
        let survivors = list.bindings.compactMap { id, tabId -> Tab? in
          guard list.records[PrimaryTabRecords.key(id, "place")]?["c"] == .string(PrimaryTabRecords.container),
            let tab = input.tabs[tabId], tab.profileId == profile, primaryEligible(tab, in: input) else { return nil }
          return tab
        }
        let destination = primaryPresenter(in: input, profile: profile, among: Set(survivors.map(\.windowId)))
        parkPrimary(previous, profile, &list, excluding: Set(survivors.map(\.id)))
        if !sharing, let destination { attachPrimary(&list, to: destination, profile: profile, incumbents: previous) }
      } else {
        var rebound = false
        for (identity, tabId) in list.bindings {
          let placeKey = PrimaryTabRecords.key(identity, "place")
          guard let place = list.records[placeKey], place["c"] == .string(PrimaryTabRecords.container),
            let oldId = original.bindings[identity], previous.tabs[oldId]?.profileId == profile else { continue }
          if let tab = next.tabs[tabId] {
            if !sharing && (tab.profileId != profile || !primaryEligible(tab, in: next)
              || (tab.windowId != list.windowId && !remirroring && list.windowId != nil))
            {
              list.recordEdit(placeKey, ["c": "local", "pos": place["pos"] ?? "V"])
            }
            rebound = rebound || tab.id != oldId || (!sharing && remirroring && tab.windowId != list.windowId)
          } else {
            closePrimaryIdentity(identity, &list, authored: true)
          }
        }
        if rebound && !sharing { next = projectPrimary(next, profile, &list) }
      }
      if !sharing {
        if list.windowId == nil, let id = primaryPresenter(in: next, profile: profile) {
          attachPrimary(&list, to: id, profile: profile, incumbents: previous)
        }
        if lostWindow || original.windowId == nil {
          next = projectPrimary(next, profile, &list)
          next = projectWindowObjects(next, profile, &list)
        }
        reconcileWindowObjects(next, previous: previous, profile: profile, list: &list)
        if let id = list.windowId { enrollPrimaryMembers(next, profile, id, prior: previous, list: &list) }
      }
      if list != original { next.primaryTabs[profile] = list }
    }
    return next
  }

  func closePrimaryIdentity(_ id: String, _ list: inout PrimaryTabState, authored: Bool, field: String = "closed") {
    let close = PrimaryTabRecords.key(id, field)
    if authored { list.recordEdit(close, true) }
    else { list.records[close] = true }
    for field in ["page", "title", "place"] {
      let key = PrimaryTabRecords.key(id, field)
      list.records[key] = nil
      list.authored.remove(key)
      list.provisional.remove(key)
    }
    list.parked[id] = nil
    list.deferredPages.remove(id)
    list.local.remove(id)
    list.bindings[id] = nil
  }

  func reissuePrimaryIdentity(_ id: String, _ list: inout PrimaryTabState) -> Bool {
    let fresh = reissuedIdentity(id)
    guard let tab = list.bindings[id], list.records[PrimaryTabRecords.key(fresh, "closed")] != true,
      list.records[PrimaryTabRecords.key(fresh, "withdrawn")] != true else { return false }
    let fields = ["page", "title", "place"]
    let known = fields.contains { list.records[PrimaryTabRecords.key(fresh, $0)] != nil }
    for field in fields {
      let old = PrimaryTabRecords.key(id, field)
      let new = PrimaryTabRecords.key(fresh, field)
      let edited = list.authored.contains(old)
      guard let value = list.records[old], !known || edited else { continue }
      list.recordEdit(new, value)
      if edited { list.provisional.remove(new) } else { list.provisional.insert(new) }
    }
    if list.deferredPages.contains(id) { list.deferredPages.insert(fresh) }
    if !known { list.local.insert(fresh) }
    list.bindings[fresh] = tab
    return true
  }

  func reissuedIdentity(_ id: String) -> String {
    var bytes = Array(Insecure.SHA1.hash(data: Data("solara-primary-reissue:\(id)".utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x50
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    let uuid = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
      bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    return uuid.uuidString.lowercased()
  }

  func refreshPrimaryPages(_ state: BrowserState, _ identities: [String], _ list: inout PrimaryTabState) -> BrowserState {
    var next = state
    for identity in identities {
      guard let tabId = list.bindings[identity], var tab = next.tabs[tabId],
        let page = PrimaryTabRecords.page(identity, records: list.records), let url = page["u"]?.string,
        url != tab.url || (page["t"]?.string ?? "") != tab.title || page["label"]?.string != tab.customTitle else { continue }
      if hasPage(tab) || next.activeTabId(tab.windowId) == tab.id {
        list.deferredPages.insert(identity)
      } else {
        setPrimaryPage(page, tab: &tab, in: next)
        next.tabs[tab.id] = tab
        list.deferredPages.remove(identity)
      }
    }
    return next
  }

  func primaryArchiveExclusions(_ state: BrowserState, _ window: String) -> Set<String> {
    guard !sharesTabs(state) else { return [] }
    return Set(state.primaryTabs.values.filter { $0.windowId == window }.flatMap { list in
      PrimaryTabRecords.primary(list.records.map { ($0.key, $0.value) }).compactMap { list.bindings[$0.id] }
    })
  }

  func parkPrimary(_ state: BrowserState, _ profile: String, _ list: inout PrimaryTabState, excluding: Set<String> = []) {
    guard let windowId = list.windowId else { return }
    let managed = PrimaryTabRecords.primary(list.records.map { ($0.key, $0.value) })
    let ids = Set(managed.compactMap { list.bindings[$0.id] }).subtracting(excluding)
    for entry in managed {
      if let tabId = list.bindings[entry.id], ids.contains(tabId), let tab = state.tabs[tabId], tab.windowId == windowId {
        list.parked[entry.id] = snapshotTab(tab)
      }
    }
    list.groups = state.groups.values.filter {
      !$0.pinned && $0.windowId == windowId && $0.profileId == profile && $0.tabIds.contains(where: ids.contains)
    }
    list.windowId = nil
  }

  func projectPrimary(_ state: BrowserState, _ profile: String, _ list: inout PrimaryTabState, refreshing: Set<String> = [],
    container: String = PrimaryTabRecords.container, presenter: String? = nil, excluding: Set<String> = []) -> BrowserState
  {
    guard let windowId = presenter ?? list.windowId, state.windows[windowId] != nil else { return state }
    let entries = (PrimaryTabRecords.containers(list.records)[container] ?? []).filter { !excluding.contains($0.id) }
    var next = state
    var ids: [String] = []
    var remapped: [String: String] = [:]
    for entry in entries {
      let previous = list.bindings[entry.id]
      if let previous, let tab = next.tabs[previous] {
        guard tab.profileId == profile, primaryEligible(tab, in: next), next.windows[tab.windowId]?.incognito == false else {
          list.recordEdit(PrimaryTabRecords.key(entry.id, "place"), ["c": "local", "pos": .string(entry.position)])
          continue
        }
        if tab.windowId != windowId {
          next = moveTabsInto(keepShownProfile(next, tab.windowId, [previous]), [previous], windowId)
        }
      }
      if var tab = previous.flatMap({ next.tabs[$0] }) {
        if refreshing.contains(entry.id) {
          if hasPage(tab) || next.activeTabId(windowId) == tab.id {
            list.deferredPages.insert(entry.id)
          } else if let page = PrimaryTabRecords.page(entry.id, records: list.records) {
            setPrimaryPage(page, tab: &tab, in: next)
            next.tabs[tab.id] = tab
            list.deferredPages.remove(entry.id)
          }
        }
        ids.append(tab.id)
      } else {
        let snapshot = list.parked[entry.id]
        var tab = makeTab(windowId, profile, entry.url, snapshot.map(TabPatch.init))
        tab.url = entry.url
        tab.title = entry.title
        tab.customTitle = entry.customTitle
        tab.navigation = nil
        tab.unloaded = true
        next.tabs[tab.id] = tab
        next.windows[windowId]!.tabIds.append(tab.id)
        list.bindings[entry.id] = tab.id
        list.deferredPages.remove(entry.id)
        ids.append(tab.id)
      }
      if let previous { remapped[previous] = ids.last }
      list.parked[entry.id] = nil
    }
    if container == PrimaryTabRecords.container && !list.groups.isEmpty {
      var groupIds: [String: String] = [:]
      let groups = list.groups.filter { $0.tabIds.contains { remapped[$0] != nil } }
      for group in groups { groupIds[group.id] = next.groups[group.id] == nil ? group.id : newId("g") }
      for var group in groups {
        let old = group.id
        group.id = groupIds[old]!
        group.windowId = windowId
        group.parentId = group.parentId.flatMap { groupIds[$0] }
        group.tabIds = group.tabIds.compactMap { remapped[$0] }
        next.groups[group.id] = group
      }
      list.groups = []
    }
    var window = next.windows[windowId]!
    let shared = Set(ids)
    var ordered = ids.makeIterator()
    window.tabIds = window.tabIds.map { shared.contains($0) ? ordered.next()! : $0 }
    next.windows[windowId] = window
    if container == PrimaryTabRecords.container {
      next = projectFoldedGroups(next, profile, window: windowId, entries: entries, list: list)
    }
    return Groups.withGroupsPlaced(next, windowId, next.groups)
  }

  private func setPrimaryPage(_ page: JSONValue, tab: inout Tab, in state: BrowserState) {
    if let url = page["u"]?.string, tab.url != url {
      let change = onUrlChange(state, tab, url)
      if let muted = change.muted { tab.muted = muted }
      tab.url = url
      tab.favicon = nil
      tab.wakeAdoptId = nil
    }
    tab.title = page["t"]?.string ?? ""
    tab.customTitle = page["label"]?.string
  }

  func takeDeferredPrimaryPage(_ tab: inout Tab, in state: inout BrowserState) {
    let profile = tab.profileId
    guard !hasPage(tab), !sharesTabs(state), var list = state.primaryTabs[profile],
      primaryEligible(tab, in: state), !list.deferredPages.isEmpty,
      let id = list.bindings.first(where: { $0.value == tab.id && list.deferredPages.contains($0.key) })?.key,
      list.records[PrimaryTabRecords.key(id, "place")]?["c"]?.string == presentedContainer(tab, state, list),
      let page = PrimaryTabRecords.page(id, records: list.records) else { return }
    setPrimaryPage(page, tab: &tab, in: state)
    list.deferredPages.remove(id)
    state.primaryTabs[profile] = list
  }

  func makePrimaryWindow(_ id: String, confirmedObject: Bool = false) {
    let s = state
    let object = s.windowObject(id)
    guard let window = s.windows[id], !window.incognito, !window.isSmall, !sharesTabs(s), !s.isWindowSyncDisabled(id),
      !s.hasSeparateWindowObject(id, outside: window.profileId),
      object == nil || confirmedObject,
      var list = s.primaryTabs[window.profileId], list.windowId != id else { return }
    let profile = window.profileId
    var next = s
    let previousPresenter = list.windowId
    if let old = previousPresenter {
      parkPrimary(s, profile, &list)
      let bound = primaryArchiveExclusions(s, old)
      let moving = primaryMembers(s, profile, old).map(\.id).filter(bound.contains)
      next = moveTabsInto(keepShownProfile(s, old, moving), moving, id)
    }
    list.unbound = []
    if let object, let name = s.syncedWindowTitle(id) {
      list.recordEdit(WindowObjectRecords.key(object.id, "fold"), .string(name))
      promoteFoldedWindows(&list)
    }
    for (object, placement) in list.objects where placement.group != nil && placement.window == previousPresenter {
      list.objects[object] = WindowObjectPlacement(window: id, group: placement.group, localCopies: placement.localCopies)
    }
    list.windowId = id
    next = projectPrimary(next, profile, &list)
    next = projectWindowObjects(next, profile, &list)
    list.parked = [:]
    enrollPrimaryMembers(next, profile, id, list: &list)
    reconcileWindowObjects(next, previous: nil, profile: profile, list: &list)
    next.primaryTabs[profile] = list
    setPrimaryState(next)
  }

  func syncPrimaryTabs(_ profile: String, scope: String, changes: JSONObject, base: JSONObject, device: String?,
    withdrawnObjects: Set<String> = [], closedObjects: Set<String> = []) -> JSONValue
  {
    let s = state
    guard s.profiles[profile] != nil, !Ids.isIncognitoProfile(profile), !scope.isEmpty, !sharesTabs(s) else { return .bool(false) }
    let saved = s.primaryTabs[profile]
    var list = saved ?? PrimaryTabState(scope: scope)
    list.syncStopped = false
    if list.scope != scope { list.relink(to: scope) }
    if let device, !device.isEmpty { list.objectDevice = device }
    var next = s
    if saved == nil {
      let populated = Set(s.windows.keys.filter { id in
        primaryMembers(s, profile, id).contains { !(memory.pages[$0.id]?.committedURL ?? $0.url).isEmpty }
      })
      list.windowId = primaryPresenter(in: s, profile: profile, among: populated) ?? primaryPresenter(in: s, profile: profile)
      if let id = list.windowId { enrollPrimaryMembers(s, profile, id, list: &list) }
    }
    if saved?.objectDevice == nil, list.objectDevice != nil {
      reconcileWindowObjects(next, previous: nil, profile: profile, list: &list)
    }
    let previousRecords = list.records
    var accepted: [String] = []
    var changedPages = Set<String>()
    var removed: [String] = []
    var reissuing: [String] = []
    var closedReissuing: [String] = []
    var archiving = Set<String>()
    let closing = closedWindowObjects(list, hinted: closedObjects, changes: changes)
    let withdrawing = withdrawnObjects.union((Array(list.records.keys) + Array(changes.keys)).compactMap { key in
      key.hasSuffix(":withdrawn") && (list.records[key] ?? changes[key]) == true ? WindowObjectRecords.recordIdentity(key) : nil
    })
    for (key, value) in changes {
      if WindowObjectRecords.valid(value, for: key), list.objectDevice != nil {
        let old = list.records[key]
        if list.authored.contains(key), !PrimaryTabRecords.same(old, base[key]), !PrimaryTabRecords.same(old, value) { continue }
        accepted.append(key)
        list.authored.remove(key)
        list.records[key] = value
        continue
      }
      guard let id = PrimaryTabRecords.identity(key), PrimaryTabRecords.valid(value, for: key) else {
        accepted.append(key)
        continue
      }
      let close = key.hasSuffix(":closed")
      let withdrawn = key.hasSuffix(":withdrawn")
      let prior = list.records[key]
      if !close, !withdrawn, list.authored.contains(key), !list.provisional.contains(key),
        !PrimaryTabRecords.same(prior, base[key]), !PrimaryTabRecords.same(prior, value) { continue }
      accepted.append(key)
      list.authored.remove(key)
      list.provisional.remove(key)
      let closeKey = PrimaryTabRecords.key(id, "closed")
      if withdrawn {
        let container = list.records[PrimaryTabRecords.key(id, "place")]?["c"]?.string
        let placedElsewhere = container == PrimaryTabRecords.container ||
          WindowObjectRecords.identity(container).map { !withdrawing.contains($0) } == true
        if let binding = list.bindings[id], next.tabs[binding]?.profileId == profile {
          if placedElsewhere {
            reissuing.append(id)
            continue
          }
          list.unbound.insert(binding)
          list.withdrawnLocalTabs.insert(binding)
        }
        closePrimaryIdentity(id, &list, authored: false, field: "withdrawn")
        continue
      }
      if list.records[PrimaryTabRecords.key(id, "withdrawn")] == true { continue }
      if !close, list.records[closeKey] != nil { continue }
      if close, let tabId = list.bindings[id], next.tabs[tabId]?.profileId == profile, !next.inPinnedContainer(tabId) {
        let placeKey = PrimaryTabRecords.key(id, "place")
        let place = list.records[placeKey]
        let container = place?["c"]?.string
        let movedOut = place?["f"]?.string == nil && (container == PrimaryTabRecords.container ||
          WindowObjectRecords.identity(container).map { !closing.contains($0) } == true)
        let fromClosing = WindowObjectRecords.identity(base[placeKey]?["c"]?.string).map(closing.contains) == true
        let leftClosing = list.movedOut[id].map(closing.contains) == true
        if movedOut && fromClosing && list.authored.contains(placeKey) {
          closedReissuing.append(id)
          continue
        }
        if movedOut && (fromClosing || leftClosing) { archiving.insert(tabId) }
      }
      let previousPlace = list.records[PrimaryTabRecords.key(id, "place")]?["c"]
      list.records[key] = value
      let destination = value["c"]?.string
      let nextPresenter = destination == PrimaryTabRecords.container ? list.windowId :
        WindowObjectRecords.identity(destination).flatMap { list.objects[$0]?.window }
      if close || (key.hasSuffix(":place") && nextPresenter == nil) {
        let endingHere = WindowObjectRecords.identity(previousPlace?.string).map { closing.contains($0) && list.objects[$0] != nil } == true
        if endingHere, let tabId = list.bindings[id] {
          list.unbound.insert(tabId)
          list.bindings[id] = nil
        } else if let tabId = list.bindings[id], let tab = next.tabs[tabId],
          tab.profileId == profile, !next.inPinnedContainer(tabId),
          let presenter = previousPlace == .string(PrimaryTabRecords.container) ? list.windowId :
            WindowObjectRecords.identity(previousPlace?.string).flatMap({ list.objects[$0]?.window }),
          tab.windowId == presenter {
          removed.append(tabId)
          list.bindings[id] = nil
        }
        list.parked[id] = nil
        list.deferredPages.remove(id)
        if close { closePrimaryIdentity(id, &list, authored: false) }
      } else if key.hasSuffix(":page") || key.hasSuffix(":title") {
        changedPages.insert(id)
      }
    }
    for id in reissuing {
      if list.records[PrimaryTabRecords.key(reissuedIdentity(id), "closed")] == true, let tabId = list.bindings[id],
        !next.inPinnedContainer(tabId) {
        removed.append(tabId)
        list.bindings[id] = nil
      } else if !reissuePrimaryIdentity(id, &list), let tabId = list.bindings[id] {
        list.unbound.insert(tabId)
        list.withdrawnLocalTabs.insert(tabId)
      }
      closePrimaryIdentity(id, &list, authored: false, field: "withdrawn")
    }
    for id in closedReissuing {
      if let tabId = list.bindings[id], !reissuePrimaryIdentity(id, &list) {
        archiving.insert(tabId)
        removed.append(tabId)
      }
      closePrimaryIdentity(id, &list, authored: false)
    }
    if !removed.isEmpty {
      for window in Set(removed.compactMap { next.tabs[$0]?.windowId }) { next = keepShownProfile(next, window, removed) }
      let archived = removed.filter(archiving.contains)
      if !archived.isEmpty { next = removeTabs(next, archived, record: true) }
      next = removeTabs(next, removed.filter { !archiving.contains($0) }, record: false)
    }
    let refreshing = changedPages.filter { id in
      !PrimaryTabRecords.same(PrimaryTabRecords.page(id, records: previousRecords), PrimaryTabRecords.page(id, records: list.records))
    }
    closeMarkedObjectTabs(&list, closing: closing)
    withdrawMarkedWindowTabs(&list)
    for identity in Array(list.movedOut.keys) where list.records[PrimaryTabRecords.key(identity, "place")] == nil {
      list.movedOut[identity] = nil
    }
    assignWindowObjectNumbers(&list)
    promoteFoldedWindows(&list)
    next = projectPrimary(next, profile, &list, refreshing: refreshing)
    next = projectWindowObjects(next, profile, &list, refreshing: refreshing, closing: closing)
    if next.primaryTabs[profile] != list || next != s {
      next.primaryTabs[profile] = list
      setPrimaryState(next)
    }
    if list.objects.keys.contains(where: closing.contains) { closeEndedPresentations(profile, closing: closing) }
    return JSONValue(accepted)
  }

  func restorePrimaryPresenters(_ input: BrowserState, window: String, restored: String, undo: ClosingWindowUndo) -> BrowserState {
    var next = input
    for (profile, before) in undo.before.primaryTabs where before.windowId == window {
      guard var list = next.primaryTabs[profile], list.scope == before.scope,
        list.windowId == undo.after.primaryTabs[profile]?.windowId else { continue }
      list.unbound = Set(before.unbound.filter { next.tabs[$0]?.windowId == restored })
      for (identity, oldTab) in before.bindings where next.tabs[oldTab]?.windowId == restored {
        if list.records[PrimaryTabRecords.key(identity, "closed")] == true ||
          list.records[PrimaryTabRecords.key(identity, "withdrawn")] == true ||
          list.records[PrimaryTabRecords.key(identity, "place")]?["c"] != .string(PrimaryTabRecords.container) {
          list.unbound.insert(oldTab)
          if list.bindings[identity] == oldTab { list.bindings[identity] = nil }
        } else {
          list.bindings[identity] = oldTab
        }
      }
      list.windowId = restored
      if !sharesTabs(next) { next = projectPrimary(next, profile, &list) }
      next.primaryTabs[profile] = list
    }
    return next
  }

  func recordPrimaryCommit(_ tabId: String, url: String) {
    memory.primaryTitles[tabId] = nil
    let s = state
    guard let tab = s.tabs[tabId], var list = s.primaryTabs[tab.profileId] else { return }
    if let id = list.bindings.first(where: { $0.value == tabId })?.key {
      list.deferredPages.remove(id)
    }
    if !sharesTabs(s), primaryEligible(tab, in: s) {
      if objectPlacement(tab, in: s, list: list) != nil {
        reconcileWindowObjects(s, previous: s, profile: tab.profileId, committed: (tabId, url), list: &list)
      } else if list.windowId == tab.windowId {
        enrollPrimaryMembers(s, tab.profileId, tab.windowId, prior: s, committed: (tabId, url), list: &list)
      }
    }
    if list != s.primaryTabs[tab.profileId] { update { $0.primaryTabs[tab.profileId] = list } }
  }

  private func presentedContainer(_ tab: Tab, _ state: BrowserState, _ list: PrimaryTabState) -> String? {
    objectPlacement(tab, in: state, list: list) ?? (list.windowId == tab.windowId ? PrimaryTabRecords.container : nil)
  }

  func notePrimaryTitle(_ tabId: String, url: String, title: String) {
    guard !title.isEmpty, !sharesTabs(state), let tab = state.tabs[tabId], let list = state.primaryTabs[tab.profileId],
      let id = list.bindings.first(where: { $0.value == tabId })?.key,
      list.records[PrimaryTabRecords.key(id, "place")]?["c"]?.string == presentedContainer(tab, state, list),
      list.records[PrimaryTabRecords.key(id, "page")]?["u"]?.string == url else { return }
    memory.primaryTitles[tabId] = PrimaryPageTitle(url: url, title: title)
  }

  func publishPrimaryTitles(_ profile: String, scope: String, pulledPages: JSONObject) {
    guard var list = state.primaryTabs[profile], list.scope == scope else { return }
    for (id, tabId) in list.bindings {
      let page = PrimaryTabRecords.key(id, "page")
      guard let title = memory.primaryTitles.removeValue(forKey: tabId), let tab = state.tabs[tabId],
        list.records[PrimaryTabRecords.key(id, "place")]?["c"]?.string == presentedContainer(tab, state, list),
        list.records[page]?["u"]?.string == title.url else { continue }
      if let pulled = pulledPages[id]?.string, pulled != title.url, !list.authored.contains(page) { continue }
      list.recordEdit(PrimaryTabRecords.key(id, "title"), ["u": .string(title.url), "t": .string(title.title)])
    }
    if list != state.primaryTabs[profile] { update { $0.primaryTabs[profile] = list } }
  }

  func sharedPrimaryDrop(_ state: BrowserState, ids: [String], drop: Drop) -> BrowserState {
    let anchor: String?
    switch drop {
    case .tabs(let placement) where !placement.pinned: anchor = placement.beforeId ?? nil
    case .onto(let target): anchor = target
    default: return state
    }
    guard let anchor, let target = state.tabs[anchor], var list = state.primaryTabs[target.profileId],
      list.windowId == target.windowId, state.primaryTabIDs().contains(anchor) else { return state }
    let joining = ids.filter { id in
      guard let tab = state.tabs[id] else { return false }
      return tab.windowId == target.windowId && tab.profileId == target.profileId && primaryEligible(tab, in: state)
    }
    guard !list.unbound.isDisjoint(with: joining) else { return state }
    list.unbound.subtract(joining)
    list.withdrawnLocalTabs.subtract(joining)
    var next = state
    next.primaryTabs[target.profileId] = list
    return next
  }

  func markPrimaryTabSyncStopped() {
    let running = state.primaryTabs.compactMap { profile, list in list.syncStopped ? nil : profile }
    guard !running.isEmpty else { return }
    update { state in
      for profile in running { state.primaryTabs[profile]?.syncStopped = true }
    }
  }

  func settlePrimaryTabEdits(_ profile: String, scope: String, values: JSONObject) {
    guard var list = state.primaryTabs[profile], list.scope == scope else { return }
    let before = list.authored
    let provisional = list.provisional
    for (key, value) in values where PrimaryTabRecords.same(list.records[key], value) {
      list.authored.remove(key)
      list.provisional.remove(key)
    }
    if before != list.authored || provisional != list.provisional { update { $0.primaryTabs[profile] = list } }
  }

  func setPrimaryState(_ next: BrowserState) {
    primaryTabsApplying = true
    defer { primaryTabsApplying = false }
    set(next)
  }
}
