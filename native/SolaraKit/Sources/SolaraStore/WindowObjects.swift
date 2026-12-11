import Foundation
import SolaraModel

extension Session {
  func detachLinkedWindow(_ group: String, in state: BrowserState) -> BrowserState {
    var next = state
    for (profile, var list) in state.primaryTabs {
      guard let object = list.objects.first(where: { $0.value.group == group })?.key else { continue }
      list.objects[object] = nil
      for (identity, tab) in list.bindings where list.records[PrimaryTabRecords.key(identity, "place")]?["c"] ==
        .string(WindowObjectRecords.container(object)) {
        if state.tabs[tab] != nil { list.unbound.insert(tab) }
        list.bindings[identity] = nil
        list.deferredPages.remove(identity)
      }
      next.primaryTabs[profile] = list
    }
    return next
  }

  func archivingLinkedWindow(_ group: String, before: BrowserState, after: BrowserState) -> BrowserState {
    guard let list = before.primaryTabs.values.first(where: { $0.objects.values.contains { $0.group == group } }),
      let object = list.objects.first(where: { $0.value.group == group }) else { return after }
    let container = JSONValue.string(WindowObjectRecords.container(object.key))
    let known = Set((before.closedGroups + before.deletedGroups).map(\.id))
    func annotate(_ entries: inout [ClosedGroup]) {
      guard let index = entries.lastIndex(where: { !known.contains($0.id) }) else { return }
      let tabs = before.groups[entries[index].group.id]?.tabIds ?? []
      let identities = tabs.map { tab in
        list.bindings.first { $0.value == tab && list.records[PrimaryTabRecords.key($0.key, "place")]?["c"] == container }?.key ?? ""
      }
      entries[index].syncedWindow = ArchivedWindowObject(object: object.key, identities: identities, localCopies: object.value.localCopies)
    }
    var next = after
    annotate(&next.closedGroups)
    annotate(&next.deletedGroups)
    return next
  }

  func reattachLinkedWindow(_ state: BrowserState, entry: ClosedGroup, window: String, group: String, tabs: [String]) -> BrowserState {
    guard let linked = entry.syncedWindow, let profile = tabs.lazy.compactMap({ state.tabs[$0]?.profileId }).first,
      var list = state.primaryTabs[profile] else { return state }
    let shown = tabs.enumerated().filter { entry in
      guard state.tabs[entry.element] != nil, entry.offset < linked.identities.count, !linked.identities[entry.offset].isEmpty,
        let current = list.bindings[linked.identities[entry.offset]] else { return false }
      return current != entry.element && state.tabs[current] != nil
    }.map { $0.element }
    let restored = tabs.filter { state.tabs[$0] != nil && !shown.contains($0) }
    let container = JSONValue.string(WindowObjectRecords.container(linked.object))
    var attached = list
    var bound = false
    if !group.isEmpty, state.groups[group] != nil, list.windowId == window, !sharesTabs(state), list.objects[linked.object] == nil,
      list.records[WindowObjectRecords.key(linked.object, "info")] != nil,
      !WindowObjectRecords.ended(list.records, linked.object) {
      for (index, tab) in tabs.enumerated() where restored.contains(tab) {
        let identity = index < linked.identities.count ? linked.identities[index] : ""
        if !identity.isEmpty, attached.bindings[identity] == nil,
          attached.records[PrimaryTabRecords.key(identity, "place")]?["c"] == container {
          attached.bindings[identity] = tab
          bound = true
        } else {
          attached.unbound.insert(tab)
        }
      }
    }
    var next = shown.isEmpty ? state : removeTabs(state, shown, record: false)
    if bound {
      attached.objects[linked.object] = WindowObjectPlacement(window: window, group: group, localCopies: linked.localCopies)
      next = projectWindowObjects(next, profile, &attached)
      next = refreshPrimaryPages(next, attached.bindings.filter { restored.contains($0.value) }.map { $0.key }, &attached)
      list = attached
    } else {
      list.unbound.formUnion(restored)
    }
    next.primaryTabs[profile] = list
    return next
  }

  func restoreWindowObjectPresentations(_ state: BrowserState, window: String, restored: String, undo: ClosingWindowUndo) -> BrowserState {
    var next = state
    for (profile, before) in undo.before.primaryTabs {
      guard var list = next.primaryTabs[profile], list.scope == before.scope else { continue }
      var rebound: [String] = []
      if before.scratchWindows.contains(window) {
        list.scratchWindows.remove(window)
        list.scratchWindows.insert(restored)
      }
      for (object, placement) in before.objects where placement.window == window {
        let container = WindowObjectRecords.container(object)
        let live = list.objects[object] == nil && !WindowObjectRecords.ended(list.records, object)
        if live { list.objects[object] = WindowObjectPlacement(window: restored, group: placement.group, localCopies: placement.localCopies) }
        for (identity, tab) in before.bindings where next.tabs[tab]?.windowId == restored &&
          before.records[PrimaryTabRecords.key(identity, "place")]?["c"] == .string(container) {
          if live && list.records[PrimaryTabRecords.key(identity, "place")]?["c"] == .string(container) {
            list.bindings[identity] = tab
            rebound.append(identity)
          } else {
            list.unbound.insert(tab)
          }
        }
      }
      next = refreshPrimaryPages(next, rebound, &list)
      next.primaryTabs[profile] = list
    }
    return next
  }

  func withdrawMarkedWindowTabs(_ list: inout PrimaryTabState) {
    for (key, value) in list.records where key.hasSuffix(":place") {
      guard let identity = PrimaryTabRecords.identity(key), let object = WindowObjectRecords.identity(value["c"]?.string),
        list.records[WindowObjectRecords.key(object, "withdrawn")] == true else { continue }
      if let tab = list.bindings[identity] {
        list.unbound.insert(tab)
        list.withdrawnLocalTabs.insert(tab)
      }
      closePrimaryIdentity(identity, &list, authored: true, field: "withdrawn")
    }
  }

  func assignWindowObjectNumbers(_ list: inout PrimaryTabState) {
    guard let device = list.objectDevice else { return }
    for (object, number) in WindowObjectRecords.numbers(list.records)
      where list.records[WindowObjectRecords.key(object, "info")]?["d"]?.string == device {
      list.recordEdit(WindowObjectRecords.key(object, "number"), number)
    }
  }

  func recordWindowObjectActivation(_ id: String, previous: String?) {
    guard id != previous, let tab = state.tabs[id], var list = state.primaryTabs[tab.profileId],
      state.windows[tab.windowId]?.profileId == tab.profileId,
      let object = WindowObjectRecords.identity(objectPlacement(tab, in: state, list: list)),
      let identity = list.bindings.first(where: { $0.value == id })?.key else { return }
    let key = WindowObjectRecords.key(object, "info")
    guard var info = list.records[key]?.object else { return }
    info["a"] = .string(identity)
    info["at"] = .number(max(now, info["at"]?.number ?? 0))
    list.recordEdit(key, .object(info))
    update { $0.primaryTabs[tab.profileId] = list }
  }

  func objectPlacement(_ tab: Tab, in state: BrowserState, list: PrimaryTabState) -> String? {
    let placements = list.objects.filter { $0.value.window == tab.windowId }
    if let linked = placements.first(where: { $0.value.group.flatMap { state.groups[$0] }?.tabIds.contains(tab.id) == true }) {
      return WindowObjectRecords.container(linked.key)
    }
    guard state.windows[tab.windowId]?.profileId == tab.profileId,
      let separate = placements.first(where: { $0.value.group == nil }) else { return nil }
    return WindowObjectRecords.container(separate.key)
  }

  private func objectGroups(_ state: BrowserState, tab: Tab, object: String, excluding wrapper: String?) -> [JSONValue] {
    state.groups.values.filter { !$0.pinned && $0.id != wrapper && $0.windowId == tab.windowId
      && $0.profileId == tab.profileId && $0.tabIds.contains(tab.id)
    }.sorted {
      let left = Groups.depthOf(state.groups, $0.id)
      let right = Groups.depthOf(state.groups, $1.id)
      return left == right ? jsKeyPrecedes($0.id, $1.id) : left < right
    }.map {
      let prefix = "wobj-group-\(object)-"
      let id = $0.id.hasPrefix(prefix) ? String($0.id.dropFirst(prefix.count)) : $0.id
      return ["id": .string(id), "n": .string(String($0.name.prefix(256)))]
    }
  }

  private func objectName(_ members: [Tab], in state: BrowserState, wrapper: String?) -> String {
    guard !members.isEmpty else { return "" }
    let ids = Set(members.map(\.id))
    let groups = state.groups.values.filter {
      !$0.pinned && $0.id != wrapper && !$0.name.isEmpty && $0.windowId == members[0].windowId && $0.profileId == members[0].profileId
    }.map { ($0, Set($0.tabIds).intersection(ids).count) }.filter { $0.1 * 2 > members.count }
    if let group = groups.sorted(by: { left, right in
      left.1 == right.1 ? jsKeyPrecedes(left.0.id, right.0.id) : left.1 > right.1
    }).first { return group.0.name }
    let sites = Dictionary(grouping: members, by: { siteKey($0.url) })
    let ranked = sites.keys.filter { !$0.isEmpty }.sorted {
      let left = sites[$0]?.count ?? 0
      let right = sites[$1]?.count ?? 0
      return left == right ? jsKeyPrecedes($0, $1) : left > right
    }
    guard let first = ranked.first else { return "" }
    let top = sites[first]?.count ?? 0
    let tied = ranked.count > 1 && sites[ranked[1]]?.count == top
    let count = !tied && top * 5 >= members.count * 2 ? 1 : 2
    return ranked.prefix(count).compactMap { sites[$0].map { siteName($0.map { ($0.url, $0.title) }) } }.joined(separator: " & ")
  }

  func reconcileWindowObjects(_ state: BrowserState, previous: BrowserState?, profile: String,
    committed: (id: String, url: String)? = nil, list: inout PrimaryTabState)
  {
    guard let device = list.objectDevice, !sharesTabs(state) else { return }
    for (id, object) in list.objects {
      guard let window = state.windows[object.window], !window.incognito, !window.isSmall else {
        list.objects[id] = nil
        for (identity, tab) in list.bindings where state.tabs[tab] == nil &&
          list.records[PrimaryTabRecords.key(identity, "place")]?["c"] == .string(WindowObjectRecords.container(id)) {
          list.bindings[identity] = nil
        }
        continue
      }
      if object.group == nil && list.windowId == window.id {
        list.objects[id] = nil
        for (identity, _) in list.bindings where list.records[PrimaryTabRecords.key(identity, "place")]?["c"] ==
          .string(WindowObjectRecords.container(id)) {
          list.bindings[identity] = nil
        }
      }
    }
    for window in state.windows.values where window.profileId == profile && !window.incognito && !window.isSmall
      && window.id != list.windowId && !state.isWindowSyncDisabled(window.id) && !list.scratchWindows.contains(window.id)
      && !state.hasSeparateWindowObject(window.id, outside: profile)
      && !list.objects.values.contains(where: { $0.window == window.id && $0.group == nil }) {
      list.objects[UUID().uuidString.lowercased()] = WindowObjectPlacement(window: window.id)
    }
    for (id, placement) in list.objects {
      let infoKey = WindowObjectRecords.key(id, "info")
      let old = list.records[infoKey]
      let paused = WindowObjectRecords.key(id, "paused")
      let ownsOffer = old?["d"]?.string == device
      let showsProfile = state.windows[placement.window]?.profileId == profile
      if ownsOffer && !showsProfile { list.recordEdit(paused, true) }
      guard showsProfile else { continue }
      if ownsOffer && list.records[paused] == true { list.recordEdit(paused, false) }
      if let wrapper = placement.group, let old = previous?.groups[wrapper],
        let title = state.groups[wrapper]?.name.jsTrim(), !title.isEmpty, old.name != title {
        list.recordEdit(WindowObjectRecords.key(id, "name"), .string(String(title.prefix(256))))
      }
      let container = WindowObjectRecords.container(id)
      let members = primaryMembers(state, profile, placement.window).filter {
        objectPlacement($0, in: state, list: list) == container
      }
      let priorMembers = previous.map { before in
        primaryMembers(before, profile, placement.window).filter {
          objectPlacement($0, in: before, list: list) == container
        }
      }
      let memberIDs = Set(members.map(\.id))
      let bindings = list.bindings
      for (identity, tabId) in bindings {
        let key = PrimaryTabRecords.key(identity, "place")
        guard list.records[key]?["c"] == .string(container), !memberIDs.contains(tabId) else { continue }
        guard let before = previous?.tabs[tabId], before.windowId == placement.window, before.profileId == profile else { continue }
        if state.tabs[tabId] == nil {
          closePrimaryIdentity(identity, &list, authored: true)
        } else if placement.group != nil, state.tabs[tabId]?.windowId == list.windowId,
          state.tabs[tabId]?.profileId == profile, !windowObjectDragTabs.contains(tabId) {
          list.unbound.insert(tabId)
          list.bindings[identity] = nil
          list.deferredPages.remove(identity)
          list.objects[id]?.localCopies.insert(identity)
        } else {
          list.recordEdit(key, ["c": "local", "pos": list.records[key]?["pos"] ?? "V"])
        }
      }
      enrollPrimaryMembers(state, profile, placement.window, prior: previous, committed: committed, list: &list,
        container: container, members: members, priorMembers: priorMembers)
      let entries = members.compactMap { tab -> (String, Tab)? in
        guard let identity = list.bindings.first(where: { $0.value == tab.id })?.key,
          let page = PrimaryTabRecords.page(identity, records: list.records), let url = page["u"]?.string else { return nil }
        var display = tab
        display.url = url
        display.title = page["t"]?.string ?? ""
        let key = PrimaryTabRecords.key(identity, "place")
        if var place = list.records[key]?.object {
          place["g"] = .array(objectGroups(state, tab: tab, object: id, excluding: placement.group))
          list.recordEdit(key, .object(place))
        }
        return (identity, display)
      }
      let name = list.records[WindowObjectRecords.key(id, "freeze")]?.string ?? objectName(entries.map(\.1), in: state, wrapper: placement.group)
      if entries.isEmpty && old == nil { continue }
      var info = old?.object ?? ["d": .string(device), "at": .number(now), "a": .null]
      if ownsOffer || old == nil { info["n"] = .string(String(name.prefix(256))) }
      list.recordEdit(infoKey, .object(info))
    }
    assignWindowObjectNumbers(&list)
  }

  func windowOfferCommand(_ window: String, object id: String?, asWindow: Bool, tab: String?) {
    let s = state
    guard let source = s.windows[window], !source.incognito, !source.isSmall, !sharesTabs(s),
      var list = s.primaryTabs[source.profileId], let device = list.objectDevice else { return }
    let profile = source.profileId
    let offers = s.windowOffers(profile, now: now).filter { id == nil ? $0.origin != device : $0.id == id }
    var next = s
    for offer in offers {
      if let tab {
        guard let entry = offer.tabs.first(where: { $0.id == tab }) else { continue }
        var options = NewTabOptions()
        options.url = entry.url
        let destination = list.windowId ?? window
        let made = withNewTab(next, destination, options)
        next = made.0
        if destination == list.windowId { list.unbound.insert(made.1) }
        continue
      }
      guard list.objects[offer.id] == nil else { continue }
      let infoKey = WindowObjectRecords.key(offer.id, "info")
      if var info = list.records[infoKey]?.object, (info["at"]?.number ?? 0) < now {
        info["at"] = .number(now)
        list.recordEdit(infoKey, .object(info))
      }
      if device != offer.origin && list.records[WindowObjectRecords.key(offer.id, "freeze")] == nil {
        let name = list.records[WindowObjectRecords.key(offer.id, "info")]?["n"]?.string ?? offer.name
        list.recordEdit(WindowObjectRecords.key(offer.id, "freeze"), .string(name))
      }
      if asWindow || list.windowId == nil {
        let id = newId("w")
        next = withWindow(next, emptyWindow(id, profile, false))
        list.objects[offer.id] = WindowObjectPlacement(window: id)
      } else if let primary = list.windowId {
        list.objects[offer.id] = WindowObjectPlacement(window: primary, group: newId("g"))
      }
    }
    next = projectWindowObjects(next, profile, &list)
    next.primaryTabs[profile] = list
    setPrimaryState(next)
  }

  func projectWindowObjects(_ state: BrowserState, _ profile: String, _ list: inout PrimaryTabState,
    refreshing: Set<String> = [], closing: Set<String> = []) -> BrowserState
  {
    guard list.objectDevice != nil else { return state }
    var next = state
    let offers = Dictionary(uniqueKeysWithValues: WindowObjectRecords.offers(list.records, includePaused: true).map { ($0.id, $0) })
    for (id, place) in list.objects {
      if closing.contains(id) || list.records[WindowObjectRecords.key(id, "closed")] == true { continue }
      guard let window = next.windows[place.window], !window.incognito, !window.isSmall,
        place.group != nil || window.profileId == profile else { continue }
      if list.records[WindowObjectRecords.key(id, "fold")] != nil {
        list.objects[id] = nil
        if let group = place.group {
          next.groups.remove([group])
        } else if let primary = list.windowId, primary != window.id, next.windows[primary] != nil {
          let remaining = window.tabIds.filter { tab in
            guard let row = next.tabs[tab] else { return false }
            return row.profileId != profile || !row.url.isEmpty || next.inPinnedContainer(tab)
          }
          next = moveTabsInto(next, remaining, primary)
          next = removeTabs(next, next.windows[window.id]?.tabIds ?? [], record: false)
          next.windows.remove([window.id])
          next.windowOrder.removeAll { $0 == window.id }
          next.ui.focusOrder.removeAll { $0 == window.id }
          if next.ui.focusedWindowId == window.id { next.ui.focusedWindowId = primary }
        }
        continue
      }
      if list.records[WindowObjectRecords.key(id, "withdrawn")] == true {
        list.objects[id] = nil
        if let group = place.group, var row = next.groups[group] {
          row.icon = nil
          next.groups[group] = row
        } else {
          list.scratchWindows.insert(place.window)
          next.windows[place.window]?.disablesWindowSync = true
        }
        for (identity, _) in list.bindings where list.records[PrimaryTabRecords.key(identity, "place")]?["c"] ==
          .string(WindowObjectRecords.container(id)) {
          list.bindings[identity] = nil
        }
        continue
      }
      let container = WindowObjectRecords.container(id)
      next = projectPrimary(next, profile, &list, refreshing: refreshing, container: container, presenter: place.window,
        excluding: place.localCopies)
      let entries = (offers[id]?.tabs ?? []).filter { !place.localCopies.contains($0.id) }
      let members = entries.compactMap { list.bindings[$0.id] }
      if let group = place.group, let offer = offers[id], !members.isEmpty {
        let name = offer.name
        let id = group
        var row = next.groups[id] ?? TabGroup(id: id, windowId: window.id, profileId: profile, name: name,
          icon: "link", color: nil, collapsed: false, pinned: false, tabIds: members, createdAt: now)
        row.windowId = window.id
        row.name = name
        row.icon = "link"
        row.tabIds = members
        next.groups[id] = row
      }
      next = projectObjectGroups(next, profile: profile, object: id, placement: place, entries: entries, list: list)
      if place.group == nil, next.activeTabId(window.id) == nil,
        let selected = offers[id]?.active.flatMap({ list.bindings[$0] }) ?? members.first {
        next = activated(next, selected)
      }
    }
    return next
  }

  private func projectObjectGroups(_ state: BrowserState, profile: String, object: String, placement: WindowObjectPlacement,
    entries: [PrimaryTabRecords.Entry], list: PrimaryTabState) -> BrowserState
  {
    var next = state
    let prefix = "wobj-group-\(object)-"
    let bound = Set(list.bindings.values)
    var groups: [String: TabGroup] = [:]
    for entry in entries {
      guard let tab = list.bindings[entry.id] else { continue }
      var parent = placement.group
      for value in entry.groups.prefix(8) {
        guard let remote = value["id"]?.string, !remote.isEmpty, remote.count <= 128,
          let name = value["n"]?.string, name.count <= 256 else { continue }
        let local = next.groups[remote]
        let id = local?.windowId == placement.window && local?.profileId == profile && local?.pinned == false
          ? remote : prefix + remote
        guard parent != id else { continue }
        var group = groups[id] ?? next.groups[id] ?? TabGroup(id: id, windowId: placement.window, profileId: profile,
          name: name, icon: nil, color: nil, collapsed: false, pinned: false, tabIds: [], createdAt: now)
        if groups[id] == nil { group.tabIds.removeAll(where: bound.contains) }
        group.name = name
        group.parentId = parent
        group.tabIds.append(tab)
        groups[id] = group
        parent = id
      }
    }
    for var group in next.groups.values where group.id.hasPrefix(prefix) && groups[group.id] == nil {
      group.tabIds.removeAll(where: bound.contains)
      if group.tabIds.isEmpty { next.groups.remove([group.id]) }
      else { next.groups[group.id] = group }
    }
    for (id, group) in groups { next.groups[id] = group }
    return Groups.withGroupsPlaced(next, placement.window, next.groups)
  }

  func setWindowSync(_ window: String, enabled: Bool) {
    var next = state
    guard let row = next.windows[window], !row.incognito, !row.isSmall, !sharesTabs(next),
      var list = next.primaryTabs[row.profileId], list.objectDevice != nil, list.windowId != window else { return }
    next.windows[window]?.disablesWindowSync = !enabled
    if enabled {
      for (profile, var other) in next.primaryTabs where other.scratchWindows.remove(window) != nil {
        next.primaryTabs[profile] = other
      }
      list.scratchWindows.remove(window)
      list.unbound.subtract(row.tabIds)
      list.withdrawnLocalTabs.subtract(row.tabIds)
    } else {
      list.scratchWindows.insert(window)
      for (profile, var other) in next.primaryTabs where profile != row.profileId {
        withdrawObjects(in: window, list: &other)
        next.primaryTabs[profile] = other
      }
      withdrawObjects(in: window, list: &list)
    }
    next.primaryTabs[row.profileId] = list
    reconcileWindowObjects(next, previous: nil, profile: row.profileId, list: &list)
    next.primaryTabs[row.profileId] = list
    setPrimaryState(next)
  }

  private func withdrawObjects(in window: String, list: inout PrimaryTabState) {
    for (id, placement) in list.objects where placement.window == window && placement.group == nil {
      list.objects[id] = nil
      list.recordEdit(WindowObjectRecords.key(id, "withdrawn"), true)
    }
    withdrawMarkedWindowTabs(&list)
  }

  func renameSyncedWindow(_ window: String, name: String) {
    guard let object = state.windowObject(window), var list = state.primaryTabs[object.profile] else { return }
    let title = String(name.jsTrim().prefix(256))
    guard !title.isEmpty else { return }
    list.recordEdit(WindowObjectRecords.key(object.id, "name"), .string(title))
    update { $0.primaryTabs[object.profile] = list }
  }

  func foldSyncedWindow(_ window: String, object explicit: String?) {
    let s = state
    guard let source = s.windows[window], !source.incognito, !source.isSmall, !sharesTabs(s),
      var list = s.primaryTabs[source.profileId], list.windowId != nil,
      let id = explicit ?? s.windowObject(window)?.id,
      let offer = s.windowOffers(source.profileId).first(where: { $0.id == id }) else { return }
    let profile = source.profileId
    list.recordEdit(WindowObjectRecords.key(id, "fold"), .string(offer.name))
    promoteFoldedWindows(&list)
    var next = projectPrimary(s, profile, &list)
    next = projectWindowObjects(next, profile, &list)
    next.primaryTabs[profile] = list
    setPrimaryState(next)
  }

  func promoteFoldedWindows(_ list: inout PrimaryTabState) {
    for (key, value) in list.records where key.hasSuffix(":place") {
      guard let id = WindowObjectRecords.identity(value["c"]?.string),
        list.records[WindowObjectRecords.key(id, "fold")] != nil else { continue }
      list.recordEdit(key, ["c": .string(PrimaryTabRecords.container), "pos": value["pos"] ?? "V", "f": .string(id)])
    }
  }

  func projectFoldedGroups(_ state: BrowserState, _ profile: String, window: String,
    entries: [PrimaryTabRecords.Entry], list: PrimaryTabState) -> BrowserState
  {
    var next = state
    for (object, folded) in Dictionary(grouping: entries.filter { $0.fold != nil }, by: { $0.fold! }) {
      guard let name = list.records[WindowObjectRecords.key(object, "fold")]?.string else { continue }
      let id = "folded-window-\(object)-\(window)"
      let tabs = folded.compactMap { list.bindings[$0.id] }
      var group = next.groups[id] ?? TabGroup(id: id, windowId: window, profileId: profile, name: name,
        icon: nil, color: nil, collapsed: false, pinned: false, tabIds: tabs, createdAt: now)
      group.tabIds = tabs
      next.groups[id] = group
    }
    return next
  }
}
