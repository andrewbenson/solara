import SolaraModel
@testable import SolaraStore
import Testing

@Suite struct ProfileDropTests {
  typealias Fixture = TabMenuPlanTests.Fixture

  func command(_ f: Fixture, _ ids: [String], _ placement: JSONValue, confirmed: Bool = false) -> Command {
    Command("dropTabsToProfile", [
      JSONValue(ids), ["type": "tabs", "placement": placement], .string(f.window), "default", .string(f.profile), .bool(confirmed),
      f.store.state.profileDragSnapshot(ids),
    ])
  }

  func add(_ f: Fixture, _ name: String) throws -> String {
    try #require(try f.store.dispatch(Command("newTab", [.string(f.window), [
      "url": .string("https://\(name).example/"), "profileId": .string(f.profile), "background": true,
    ]])).result?.string)
  }

  @Test func placesSelectionInSourceOrderInOneRestorableCommit() throws {
    let f = try TabMenuPlanTests.fixture()
    let a = try add(f, "first")
    let b = try add(f, "second")
    let ids = [f.ids[1], f.ids[0]]
    try f.store.dispatch(Command("setSelection", [.string(f.window), JSONValue(ids)]))
    let before = TabMenuPlanTests.snapshot(f.store.state)
    let revision = f.store.deliveryCursor().committed
    let commit = try f.store.dispatch(command(f, ids, ["beforeId": .string(b)]))
    #expect(commit.result == .bool(true))
    #expect(f.store.deliveryCursor().committed == revision + 1)
    let s = f.store.state
    let w = try #require(s.windows[f.window])
    #expect(w.tabIds.filter { s.tabs[$0]?.profileId == f.profile } == [a, f.ids[0], f.ids[1], b])
    #expect(w.activeTabIds["default"] == f.ids[2])
    #expect(s.activeTabId(f.window) == f.ids[1])
    #expect(s.selection[f.window]?.ids.isEmpty != false)
    #expect(s.closedTabs.isEmpty)
    try f.store.dispatch(Command("applyState", [.object(before)]))
    #expect(TabMenuPlanTests.snapshot(f.store.state) == before)
  }

  @Test func warningCheckedAgainOnCommit() throws {
    var f = try TabMenuPlanTests.fixture()
    try f.store.dispatch(settingsCommand(["warnBeforeMovingTabsToProfile": true]))
    let before = TabMenuPlanTests.snapshot(f.store.state)
    let id = f.ids[1]
    let refused = try f.store.dispatch(command(f, [id], ["pinned": true]))
    #expect(refused.result == .bool(false))
    #expect(TabMenuPlanTests.snapshot(f.store.state) == before)
    try f.store.dispatch(command(f, [id], ["pinned": true], confirmed: true))
    #expect(f.store.state.tabs[id]?.profileId == f.profile)
    #expect(f.store.state.tabs[id]?.pinned == true)
    f.profile = try #require(try f.store.dispatch(Command("createProfile", [["name": "Shared", "shareWith": "default"]])).result?.string)
    try f.store.dispatch(Command("switchProfile", [.string(f.window), "default"]))
    try f.store.dispatch(command(f, [f.ids[2]], ["pinned": false]))
    #expect(f.store.state.tabs[f.ids[2]]?.profileId == f.profile)
  }

  @Test func placesInDestinationGroup() throws {
    let f = try TabMenuPlanTests.fixture()
    let a = try add(f, "first")
    let b = try add(f, "second")
    let group = try #require(try f.store.dispatch(Command("groupTabs", [JSONValue([a, b]), ["pinned": false]])).result?.string)
    try f.store.dispatch(command(f, [f.ids[1]], ["groupId": .string(group), "beforeId": .string(b)]))
    #expect(f.store.state.groups[group]?.tabIds == [a, f.ids[1], b])
  }

  @Test func pinStampsAndRemovalsMatchMenuAcrossWindows() throws {
    let f = try TabMenuPlanTests.fixture()
    let menu = try TabMenuPlanTests.fixture()
    let id = f.ids[1]
    for fixture in [f, menu] { try fixture.store.dispatch(Command("pinTabs", [JSONValue([id]), true])) }
    let key = try #require(f.store.state.tabs[id]?.pinKeyOrId)
    let record = "pin:t:\(key)"
    let row = "pinrow:\(key)"
    let initial = try PinnedSync.pinnedValues(f.store.state, "default", PinnedLookups(base: { _ in nil }))
    let base = try #require(initial.values.first { $0.key == record }?.value)
    let lookups = PinnedLookups(base: { $0 == record ? base : nil })
    try menu.store.dispatch(Command("moveTabToProfile", [.string(id), .string(menu.profile)]))
    try f.store.dispatch(command(f, [id], ["pinned": true]))
    let s = f.store.state
    #expect(!s.tabs.values.contains { $0.profileId == "default" && $0.pinned && $0.pinKeyOrId == key })
    #expect(s.pinChoices[f.profile]?[key] != nil)
    #expect(s.pinChoices[f.profile]?[placeChoiceKey(key)] != nil)
    for state in [s, menu.store.state] {
      let source = try PinnedSync.pinnedValues(state, "default", lookups)
      let rows = PinnedSync.rowValues(state, "default", lookups)
      #expect(!source.values.contains { $0.key == record })
      #expect(!source.ignore(record))
      #expect(!rows.values.contains { $0.key == row })
      #expect(!rows.ignore(row))
      let target = try PinnedSync.pinnedValues(state, f.profile, lookups)
      #expect(target.values.contains { $0.key == record })
      #expect(target.republish?(record) == true)
      #expect(PinnedSync.rowValues(state, f.profile, lookups).republish?(row) == true)
    }
    for field in ["pinChoices", "pinSync"] { #expect(s.stateJSON[field] == menu.store.state.stateJSON[field]) }
  }

  @Test func destinationPinOrderIsExtractedForSync() throws {
    let f = try TabMenuPlanTests.fixture()
    let a = try add(f, "first")
    let b = try add(f, "second")
    let id = f.ids[1]
    try f.store.dispatch(Command("pinTabs", [JSONValue([a, b]), true]))
    try f.store.dispatch(command(f, [id], ["pinned": true, "row": false, "beforeId": .string(b)]))
    let context = PinnedLookups(positions: { $0.indices.map(String.init) }, base: { _ in nil })
    let pins = try PinnedSync.pinnedValues(f.store.state, f.profile, context)
    #expect(pins.values.map(\.key) == [a, id, b].map { "pin:t:\($0)" })
    #expect(pins.values.map { $0.value["pos"]?.string } == ["0", "1", "2"])
  }

  @Test func lastSourcePinLeavesAllWindows() throws {
    let f = try TabMenuPlanTests.fixture()
    let id = f.ids[1]
    try f.store.dispatch(Command("pinTabs", [JSONValue([id]), true]))
    try f.store.dispatch(Command("closeTabs", [JSONValue([f.ids[0], f.ids[2]])]))
    let key = try #require(f.store.state.tabs[id]?.pinKeyOrId)
    let copy = try #require(f.store.state.tabs.values.first { $0.windowId == f.otherWindow && $0.pinKeyOrId == key })
    try f.store.dispatch(Command("switchProfile", [.string(f.window), .string(f.profile)]))
    try f.store.dispatch(command(f, [id], ["pinned": true]))
    #expect(f.store.state.tabs[copy.id]?.pinned != true)
    #expect(f.store.state.tabs[id]?.profileId == f.profile)
    #expect(f.store.state.windows[f.otherWindow] != nil)
  }

  @Test(arguments: [false, true]) func syncWhileDraggingPreservesIncomingPin(collision: Bool) throws {
    let f = try TabMenuPlanTests.fixture()
    let id = f.ids[1]
    let drop = command(f, [id], ["pinned": true])
    try f.store.dispatch(Command("switchProfile", [.string(f.window), .string(f.profile)]))
    let key = collision ? id : "remote"
    let record = JSONValue.string("pin:t:\(key)")
    try f.store.dispatch(Command("syncPinsApply", [.string(f.profile), [
      "kind": "pins", "visible": [[record, ["u": "https://sync.example/", "ti": "Sync", "pos": "V", "g": .null]]],
      "changed": [record], "base": [:], "known": [record], "now": 1_000, "horizon": 0,
    ]]), origin: .sync)
    let incoming = try #require(f.store.state.tabs.values.first { $0.pinKeyOrId == key && $0.profileId == f.profile })
    let before = TabMenuPlanTests.snapshot(f.store.state)
    let commit = try f.store.dispatch(drop)
    if collision {
      #expect(commit.result == .bool(false))
      #expect(TabMenuPlanTests.snapshot(f.store.state) == before)
      return
    }
    let pins = f.store.state.tabs.values.filter { $0.pinned && $0.profileId == f.profile && $0.windowId == f.window }
    #expect(Set(pins.map(\.id)) == Set([id, incoming.id]))
    #expect(f.store.state.activeTabId(f.window) == id)
  }

  @Test(arguments: [false, true]) func rejectsReplacedSourcePinAfterPaging(_ warning: Bool) throws {
    let f = try TabMenuPlanTests.fixture()
    try f.store.dispatch(settingsCommand(["warnBeforeMovingTabsToProfile": .bool(warning)]))
    func receive(_ url: String) throws {
      try f.store.dispatch(Command("syncPinsApply", ["default", [
        "kind": "pins", "visible": [["pin:t:incoming", ["u": .string(url), "ti": "Page", "pos": "V", "g": .null]]],
        "changed": ["pin:t:incoming"], "base": [:], "known": ["pin:t:incoming"], "now": 1_000, "horizon": 0,
      ]]), origin: .sync)
    }
    try receive("https://site.example/#first")
    let id = try #require(f.store.state.tabs.values.first { $0.windowId == f.window && $0.pinKeyOrId == "incoming" }?.id)
    let drop = command(f, [f.ids[0], id], ["pinned": false], confirmed: warning)
    try f.store.dispatch(Command("switchProfile", [.string(f.window), .string(f.profile)]))
    try receive("https://site.example/#second")
    #expect(f.store.state.tabs[id]?.pinnedUrl == "https://site.example/#second")
    let before = TabMenuPlanTests.snapshot(f.store.state)
    let commit = try f.store.dispatch(drop)
    #expect(commit.result == .bool(false))
    #expect(TabMenuPlanTests.snapshot(f.store.state) == before)
  }

  @Test(arguments: ["url", "key", "pin", "row", "folder", "group"])
  func rejectsChangedMemberOfSelection(_ change: String) throws {
    let f = try TabMenuPlanTests.fixture()
    let id = f.ids[1]
    if change == "row" || change == "folder" {
      try f.store.dispatch(Command("pinTabs", [JSONValue([id]), true, false]))
    }
    let drop = command(f, [f.ids[0], id], ["pinned": false])
    switch change {
    case "url": try f.store.dispatch(Command("updateTab", [.string(id), ["url": "https://replacement.example/"]]))
    case "key": try f.store.dispatch(Command("updateTab", [.string(id), ["pinKey": "replacement"]]))
    case "pin": try f.store.dispatch(Command("pinTabs", [JSONValue([id]), true]))
    case "row": try f.store.dispatch(Command("pinTabs", [JSONValue([id]), true, true]))
    case "folder": try f.store.dispatch(Command("newTileFolder", [JSONValue([id, f.ids[2]]), "Folder"]))
    default: try f.store.dispatch(Command("groupTabs", [JSONValue([id, f.ids[2]]), ["pinned": false]]))
    }
    let before = TabMenuPlanTests.snapshot(f.store.state)
    let commit = try f.store.dispatch(drop)
    #expect(commit.result == .bool(false))
    #expect(TabMenuPlanTests.snapshot(f.store.state) == before)
  }

  @Test func rejectsFragmentCollisionBeforeParking() throws {
    let f = try TabMenuPlanTests.fixture()
    let id = f.ids[1]
    try f.store.dispatch(Command("updateTab", [.string(id), ["url": "https://app.example/#home"]]))
    let drop = command(f, [id], ["pinned": true, "row": false])
    try f.store.dispatch(Command("switchProfile", [.string(f.window), .string(f.profile)]))
    try f.store.dispatch(Command("syncPinsApply", [.string(f.profile), [
      "kind": "pins", "visible": [["pin:t:work", ["u": "https://app.example/#work", "ti": "Work", "pos": "V", "g": .null]]],
      "changed": ["pin:t:work"], "base": ["pinrow:work": 1], "known": ["pin:t:work"], "now": 1_000, "horizon": 0,
    ]]), origin: .sync)
    let before = TabMenuPlanTests.snapshot(f.store.state)
    let commit = try f.store.dispatch(drop)
    #expect(commit.result == .bool(false))
    #expect(TabMenuPlanTests.snapshot(f.store.state) == before)
    try f.store.dispatch(Command("closeWindow", [.string(f.window)]))
    let parked = try #require(f.store.state.parkedPins[f.profile]?.tabs.first { $0.id == "work" })
    #expect(parked.snapshot.pinnedAsRow == true)
    let rows = PinnedSync.rowValues(f.store.state, f.profile, PinnedLookups(base: { _ in nil }))
    #expect(rows.values.contains { $0.key == "pinrow:work" && $0.value == 1 })
    let pins = try PinnedSync.pinnedValues(f.store.state, f.profile, PinnedLookups(base: { _ in nil }))
    #expect(pins.values.contains { $0.key == "pin:t:work" && $0.value["u"] == "https://app.example/#work" })
  }

  @Test func filesInExistingDestinationFolderAndPublishesMembership() throws {
    let f = try TabMenuPlanTests.fixture()
    let a = try add(f, "first")
    let b = try add(f, "second")
    let folder = try #require(try f.store.dispatch(Command("newTileFolder", [JSONValue([a, b]), "Work"])).result?.string)
    let id = f.ids[1]
    let ids = [id]
    let drop: JSONValue = ["type": "folder", "ontoId": .string(a), "beforeId": .string(b)]
    let commit = try f.store.dispatch(Command("dropTabsToProfile", [
      JSONValue(ids), drop, .string(f.window), "default", .string(f.profile), false, f.store.state.profileDragSnapshot(ids),
    ]))
    #expect(commit.result == .bool(true))
    let s = f.store.state
    #expect(folderMembers(s, f.window, folder) == [a, id, b])
    let records = PinnedSync.tileFolderValues(s, f.profile, PinnedLookups(base: { _ in nil }), TileFolderMemory())
    #expect(records.values.contains { $0.key == "tilefold:\(id)" && $0.value["f"]?.string == folder })
  }

  @Test func lastSharedRegularTabKeepsTheOtherWindowsPageAndRecords() throws {
    let f = try TabMenuPlanTests.fixture()
    let id = f.ids[1]
    try f.store.dispatch(settingsCommand(["shareTabsAcrossWindows": true]))
    let others = try #require(f.store.state.windows[f.window]).tabIds.filter { $0 != id }
    try f.store.dispatch(Command("closeTabs", [JSONValue(others)]))
    let key = try #require(f.store.state.tabs[id]?.pinKeyOrId)
    let copy = try #require(f.store.state.tabs.values.first { $0.windowId == f.otherWindow && $0.pinKeyOrId == key })
    try f.store.transact { session in
      var list = PrimaryTabState(scope: "test")
      list.windowId = f.otherWindow
      list.bindings["shared"] = copy.id
      list.records["wtab:shared:page"] = ["u": .string(copy.url), "t": "Shared"]
      list.records["wtab:shared:place"] = ["c": "primary", "pos": "V"]
      session.update { $0.primaryTabs["default"] = list }
    }
    let drop = command(f, [id], ["pinned": false])
    try f.store.dispatch(Command("switchProfile", [.string(f.window), .string(f.profile)]))
    let commit = try f.store.dispatch(drop)
    #expect(commit.result == .bool(true))
    #expect(f.store.state.tabs[id]?.profileId == f.profile)
    #expect(f.store.state.tabs[copy.id]?.profileId == "default")
    #expect(f.store.state.windows[f.otherWindow] != nil)
    let list = try #require(f.store.state.primaryTabs["default"])
    #expect(list.bindings["shared"] == copy.id)
    #expect(list.records["wtab:shared:closed"] == nil)
    #expect(list.records["wtab:shared:place"]?["c"] == "primary")
  }

  @Test func privateWindowCannotSendTabs() throws {
    var f = try TabMenuPlanTests.fixture()
    f.window = try #require(try f.store.dispatch(Command("createWindow", [["incognito": true]])).result?.string)
    let id = try #require(f.store.state.activeTabId(f.window))
    let before = TabMenuPlanTests.snapshot(f.store.state)
    let result = try f.store.dispatch(command(f, [id], ["pinned": false], confirmed: true))
    #expect(result.result == .bool(false))
    #expect(TabMenuPlanTests.snapshot(f.store.state) == before)
  }

  @Test(arguments: ["closed", "profile", "split", "anchor", "moved"])
  func rejectsEntireStaleDrop(_ reason: String) throws {
    let f = try TabMenuPlanTests.fixture()
    let anchor = try add(f, "anchor")
    let ids = Array(f.ids.prefix(2))
    let drop = command(f, ids, ["beforeId": .string(anchor)])
    switch reason {
    case "closed": try f.store.dispatch(Command("closeTab", [.string(ids[0])]))
    case "profile": try f.store.dispatch(Command("deleteProfile", [.string(f.profile)]))
    case "split": try f.store.dispatch(Command("createSplit", [JSONValue([ids[0], f.ids[2]])]))
    case "anchor": try f.store.dispatch(Command("closeTab", [.string(anchor)]))
    default: try f.store.dispatch(Command("moveTabToProfile", [.string(ids[0]), .string(f.profile)]))
    }
    let before = TabMenuPlanTests.snapshot(f.store.state)
    let commit = try f.store.dispatch(drop)
    #expect(commit.result == .bool(false))
    #expect(TabMenuPlanTests.snapshot(f.store.state) == before)
  }
}
