import SolaraModel

extension Session {
  func closeWindowObjectEverywhere(_ window: String) {
    guard let object = state.windowObject(window), var list = state.primaryTabs[object.profile], list.objectDevice != nil,
      !WindowObjectRecords.ended(list.records, object.id) else { return }
    var next = state
    list.objects[object.id] = nil
    list.recordEdit(WindowObjectRecords.key(object.id, "closed"), true)
    list.recordEdit(WindowObjectRecords.key(object.id, "withdrawn"), true)
    closeMarkedObjectTabs(&list)
    list.scratchWindows.insert(window)
    next.windows[window]?.disablesWindowSync = true
    next.primaryTabs[object.profile] = list
    setPrimaryState(next)
  }

  func closeMarkedObjectTabs(_ list: inout PrimaryTabState, closing: Set<String> = []) {
    for (key, value) in list.records where key.hasSuffix(":place") {
      guard let identity = PrimaryTabRecords.identity(key), let object = WindowObjectRecords.identity(value["c"]?.string),
        closing.contains(object) || list.records[WindowObjectRecords.key(object, "closed")] == true else { continue }
      if let tab = list.bindings[identity] { list.unbound.insert(tab) }
      closePrimaryIdentity(identity, &list, authored: true)
    }
  }

  func closedWindowObjects(_ list: PrimaryTabState, hinted: Set<String>, changes: JSONObject = [:]) -> Set<String> {
    var closing = hinted
    for key in Array(list.records.keys) + Array(changes.keys) where key.hasSuffix(":closed") && (changes[key] ?? list.records[key]) == true {
      if let object = WindowObjectRecords.recordIdentity(key) { closing.insert(object) }
    }
    return closing
  }

  func closeEndedPresentations(_ profile: String, closing: Set<String>) {
    guard let list = state.primaryTabs[profile] else { return }
    let ended = list.objects.filter { closing.contains($0.key) || list.records[WindowObjectRecords.key($0.key, "closed")] == true }
    for (id, place) in ended.sorted(by: { jsKeyPrecedes($0.key, $1.key) }) {
      if let group = place.group, state.groups[group] != nil {
        closeGroup(group)
        if state.primaryTabs[profile]?.objects[id] != nil { update { $0.primaryTabs[profile]?.objects[id] = nil } }
        continue
      }
      var next = state
      guard var current = next.primaryTabs[profile] else { return }
      current.objects[id] = nil
      guard place.group == nil, let window = next.windows[place.window] else {
        next.primaryTabs[profile] = current
        setPrimaryState(next)
        continue
      }
      current.scratchWindows.insert(window.id)
      next.windows[window.id]?.disablesWindowSync = true
      next.primaryTabs[profile] = current
      setPrimaryState(next)
      let mine = window.tabIds.filter { state.tabs[$0]?.profileId == profile && !state.inPinnedContainer($0) }
      if window.tabIds.contains(where: { state.tabs[$0].map { $0.profileId != profile } ?? false }) {
        if !mine.isEmpty { set(removeTabs(state, mine, record: true)) }
      } else {
        closeWindow(window.id)
      }
    }
  }

  func ageWindowObjects(_ profile: String, scope: String, remote: JSONObject, peers: JSONObject, caughtUp: Bool) {
    guard !sharesTabs(state), var list = state.primaryTabs[profile], list.scope == scope, list.objectDevice != nil else { return }
    let before = list
    for (device, value) in peers {
      guard let at = value.number, at > (list.aging["p:\(device)"]?.number ?? -Double.infinity) else { continue }
      list.aging["p:\(device)"] = .number(at)
      list.aging["h:\(device)"] = .number(now)
    }
    if list.aging["caughtUp"] != .bool(caughtUp) { list.aging["caughtUp"] = .bool(caughtUp) }
    var live = Set<String>()
    for (key, local) in list.records where key.hasPrefix(WindowObjectRecords.prefix) && key.hasSuffix(":info") {
      guard let id = WindowObjectRecords.recordIdentity(key), !WindowObjectRecords.ended(list.records, id),
        remote[id]?["ended"] != true, var info = local.object, let localAt = info["at"]?.number else { continue }
      if !list.authored.contains(key), let newer = remote[id]?["info"], WindowObjectRecords.valid(newer, for: key), let remoteAt = newer["at"]?.number,
        remoteAt != localAt, let object = newer.object {
        info = object
      }
      live.insert(id)
      let slot = PrimaryTabState.agingSlot(id)
      let at = info["at"]?.number ?? localAt
      if list.aging[slot]?["at"]?.number != at { list.aging[slot] = ["at": .number(at), "seen": .number(now)] }
      let seen = list.aging[slot]?["seen"]?.number ?? now
      if let place = list.objects[id], let window = state.windows[place.window], place.group != nil || window.profileId == profile {
        guard now - seen >= WindowObjectRecords.refresh else { continue }
        info["at"] = .number(now)
        list.recordEdit(key, .object(info))
        list.aging[slot] = ["at": .number(now), "seen": .number(now)]
      } else if list.objects[id] == nil, list.objectExpired(id, now: now) {
        list.recordEdit(WindowObjectRecords.key(id, "withdrawn"), true)
      }
    }
    for key in Array(list.aging.keys) where key.hasPrefix("o:") && !live.contains(String(key.dropFirst(2))) { list.aging[key] = nil }
    guard list != before else { return }
    withdrawMarkedWindowTabs(&list)
    update { $0.primaryTabs[profile] = list }
  }
}
