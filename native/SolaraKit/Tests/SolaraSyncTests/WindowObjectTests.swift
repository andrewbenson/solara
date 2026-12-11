import SolaraModel
import SolaraStore
import XCTest

final class WindowObjectTests: XCTestCase {
  private func run(_ store: Store, _ name: String, _ args: [JSONValue] = []) throws -> JSONValue? {
    try store.dispatch(Command(name, args)).result
  }

  private func pull(_ store: Store, _ records: JSONObject = [:], device: String = "device-a") throws {
    _ = try store.dispatch(Command("syncPrimaryTabs", ["default", "scope", .object(records), [:], .string(device)]),
      origin: .sync, fromSync: true)
  }

  private func window(_ store: Store) throws -> String {
    try XCTUnwrap(run(store, "createWindow")?.string)
  }

  private func open(_ store: Store, _ window: String, _ url: String) throws -> String {
    try XCTUnwrap(run(store, "newTab", [.string(window), ["url": .string(url)]])?.string)
  }

  private func offers(_ store: Store) throws -> [JSONValue] {
    try XCTUnwrap(run(store, "windowOffers", ["default"])?.array)
  }

  func testNamingPreferenceAndDuplicateNames() throws {
    let store = Store()
    _ = try window(store)
    try pull(store)
    let first = try window(store)
    _ = try open(store, first, "https://git.example.com/one")
    _ = try open(store, first, "https://example.com/two")
    _ = try open(store, first, "https://other.com/three")
    let second = try window(store)
    _ = try open(store, second, "https://example.com/four")
    _ = try window(store)
    XCTAssertEqual(Set(try offers(store).compactMap { $0["name"]?.string }), ["Example", "Example (2)"])
    _ = try run(store, "renameSyncedWindow", [.string(first), "Research"])
    XCTAssertEqual(Set(try offers(store).compactMap { $0["name"]?.string }), ["Research", "Example (2)"])
  }

  func testTiedTopSitesNameBothSitesUntilOneLeads() throws {
    let store = Store()
    _ = try window(store)
    try pull(store)
    let tied = try window(store)
    _ = try open(store, tied, "https://beta.example/one")
    _ = try open(store, tied, "https://alpha.example/two")
    _ = try open(store, tied, "https://beta.example/three")
    _ = try open(store, tied, "https://alpha.example/four")
    XCTAssertEqual(try offers(store).first?["name"], "Alpha & Beta")
    _ = try open(store, tied, "https://alpha.example/five")
    XCTAssertEqual(try offers(store).first?["name"], "Alpha")
  }

  func testAnAutomaticNameFreezesWhenAnotherDeviceOpensTheWindow() throws {
    let source = Store()
    let receiver = Store()
    _ = try window(source)
    let primary = try window(receiver)
    try pull(source)
    let separate = try window(source)
    _ = try open(source, separate, "https://charlie.example/one")
    _ = try open(source, separate, "https://beta.example/two")
    _ = try open(source, separate, "https://alpha.example/three")
    let offer = try XCTUnwrap(offers(source).first)
    XCTAssertEqual(offer["name"], "Alpha & Beta")
    try pull(receiver, try XCTUnwrap(source.state.primaryTabs["default"]?.records), device: "device-b")
    let id = try XCTUnwrap(offer["id"]?.string)
    _ = try run(receiver, "openSyncedWindow", [.string(primary), .string(id)])
    let freeze = WindowObjectRecords.key(id, "freeze")
    XCTAssertEqual(receiver.state.primaryTabs["default"]?.records[freeze], "Alpha & Beta")
    try pull(source, [freeze: "Alpha & Beta"])
    _ = try open(source, separate, "https://charlie.example/four")
    XCTAssertEqual(try offers(source).first?["name"], "Alpha & Beta")
    _ = try run(source, "renameSyncedWindow", [.string(separate), "Project"])
    XCTAssertEqual(try offers(source).first?["name"], "Project")
  }

  func testObjectProjectsOnlyAfterExplicitOpenAndCloseBeatsNavigation() throws {
    let a = Store()
    let b = Store()
    _ = try window(a)
    let primary = try window(b)
    try pull(a)
    try pull(b)
    let source = try window(a)
    let tab = try open(a, source, "https://example.com/research")
    let records = try XCTUnwrap(a.state.primaryTabs["default"]?.records)
    try pull(b, records)
    XCTAssertEqual(b.state.windowOrder, [primary])
    XCTAssertFalse(b.state.tabs.values.contains { $0.url.hasSuffix("/research") })
    XCTAssertTrue(PrimaryTabRecords.primary(records.map { ($0.key, $0.value) }).isEmpty)
    let offer = try XCTUnwrap(offers(b).first?["id"]?.string)
    _ = try run(b, "openSyncedWindow", [.string(primary), .string(offer)])
    XCTAssertEqual(b.state.windowOrder, [primary])
    XCTAssertEqual(b.state.tabs.values.filter { $0.url.hasSuffix("/research") }.count, 1)
    XCTAssertTrue(PrimaryTabRecords.primary(b.state.primaryTabs["default"]!.records.map { ($0.key, $0.value) }).isEmpty)
    let identity = try XCTUnwrap(a.state.primaryTabs["default"]?.bindings.first { $0.value == tab }?.key)
    let close = PrimaryTabRecords.key(identity, "closed")
    let page = PrimaryTabRecords.key(identity, "page")
    try pull(b, [close: true, page: ["u": "https://example.com/late"]])
    XCTAssertFalse(b.state.tabs.values.contains { $0.url.hasSuffix("/research") || $0.url.hasSuffix("/late") })
  }

  func testOpeningOneOfferedTabCreatesAnUnboundPrimaryCopy() throws {
    let source = Store()
    let receiver = Store()
    _ = try window(source)
    let primary = try window(receiver)
    try pull(source)
    try pull(receiver)
    let second = try window(source)
    _ = try open(source, second, "https://example.com/single")
    try pull(receiver, try XCTUnwrap(source.state.primaryTabs["default"]?.records))
    let offer = try XCTUnwrap(offers(receiver).first)
    let id = try XCTUnwrap(offer["id"]?.string)
    let member = try XCTUnwrap(offer["tabs"]?.array?.first?["id"]?.string)
    _ = try run(receiver, "openSyncedWindow", [.string(primary), .string(id), false, .string(member)])
    let opened = try XCTUnwrap(receiver.state.tabs.values.first { $0.url.hasSuffix("/single") })
    XCTAssertTrue(receiver.state.isUnboundPrimaryTab(opened.id))
    XCTAssertEqual(receiver.state.windowOrder, [primary])
    XCTAssertNil(receiver.state.primaryTabs["default"]?.bindings[member])
  }

  func testStepOneReceivesPrimaryButIgnoresWindowObjects() throws {
    let current = Store()
    let legacy = Store()
    let primary = try window(current)
    _ = try window(legacy)
    _ = try open(current, primary, "https://example.com/primary")
    try pull(current)
    let secondary = try window(current)
    _ = try open(current, secondary, "https://example.com/object")
    let records = try XCTUnwrap(current.state.primaryTabs["default"]?.records)
    XCTAssertEqual(try offers(current).count, 1)
    _ = try legacy.dispatch(Command("syncPrimaryTabs", ["default", "scope", .object(records), [:]]),
      origin: .sync, fromSync: true)
    XCTAssertTrue(try offers(legacy).isEmpty)
    XCTAssertTrue(legacy.state.tabs.values.contains { $0.url.hasSuffix("/primary") })
    XCTAssertFalse(legacy.state.tabs.values.contains { $0.url.hasSuffix("/object") })
    XCTAssertEqual(legacy.state.windowOrder.count, 1)
  }

  func testFoldMovesTheSameIdentityAndClosesSeparatePresentations() throws {
    let a = Store()
    let b = Store()
    let primaryA = try window(a)
    let primaryB = try window(b)
    try pull(a)
    try pull(b)
    let secondary = try window(a)
    let tab = try open(a, secondary, "https://example.com/one")
    let id = try XCTUnwrap(offers(a).first?["id"]?.string)
    let identity = try XCTUnwrap(a.state.primaryTabs["default"]?.bindings.first { $0.value == tab }?.key)
    try pull(b, try XCTUnwrap(a.state.primaryTabs["default"]?.records))
    _ = try run(b, "openSyncedWindow", [.string(primaryB), .string(id), true])
    XCTAssertEqual(b.state.windowOrder.count, 2)
    _ = try run(a, "foldSyncedWindow", [.string(secondary)])
    let records = try XCTUnwrap(a.state.primaryTabs["default"]?.records)
    let folded = PrimaryTabRecords.primary(records.map { ($0.key, $0.value) })
    XCTAssertEqual(folded.map(\.id), [identity])
    try pull(b, records)
    XCTAssertEqual(a.state.windowOrder, [primaryA])
    XCTAssertEqual(b.state.windowOrder, [primaryB])
    XCTAssertTrue(try offers(a).isEmpty)
    XCTAssertTrue(try offers(b).isEmpty)
    XCTAssertTrue(b.state.groups.values.contains { $0.name == "Example" && $0.tabIds.count == 1 })
  }

  func testLeavingLinkedGroupMovesOneIdentityIntoPrimary() throws {
    let source = Store()
    let receiver = Store()
    _ = try window(source)
    let primary = try window(receiver)
    _ = try open(receiver, primary, "https://primary.example/anchor")
    try pull(source)
    try pull(receiver)
    let separate = try window(source)
    let moved = try open(source, separate, "https://example.com/move")
    _ = try open(source, separate, "https://example.com/preserve")
    let id = try XCTUnwrap(offers(source).first?["id"]?.string)
    let identity = try XCTUnwrap(source.state.primaryTabs["default"]?.bindings.first { $0.value == moved }?.key)
    try pull(receiver, try XCTUnwrap(source.state.primaryTabs["default"]?.records))
    _ = try run(receiver, "openSyncedWindow", [.string(primary), .string(id)])
    let linked = try XCTUnwrap(receiver.state.primaryTabs["default"]?.bindings[identity])
    _ = try run(receiver, "placeTabs", [[.string(linked)], ["pinned": false, "groupId": .null]])
    let records = try XCTUnwrap(receiver.state.primaryTabs["default"]?.records)
    XCTAssertTrue(PrimaryTabRecords.primary(records.map { ($0.key, $0.value) }).contains { $0.id == identity })
    XCTAssertEqual(try offers(receiver).first?["tabs"]?.array?.count, 1)
  }

  func testScratchWindowWithdrawsItsOfferAndCanOptBackIn() throws {
    let store = Store()
    _ = try window(store)
    try pull(store)
    let secondary = try window(store)
    _ = try open(store, secondary, "https://example.com/scratch")
    let first = try XCTUnwrap(offers(store).first?["id"]?.string)
    _ = try run(store, "setWindowSync", [.string(secondary), false])
    XCTAssertTrue(store.state.isWindowSyncDisabled(secondary))
    XCTAssertTrue(try offers(store).isEmpty)
    XCTAssertEqual(store.state.primaryTabs["default"]?.records[WindowObjectRecords.key(first, "withdrawn")], true)
    _ = try run(store, "setWindowSync", [.string(secondary), true])
    XCTAssertFalse(store.state.isWindowSyncDisabled(secondary))
    XCTAssertEqual(try offers(store).count, 1)
    XCTAssertNotEqual(try offers(store).first?["id"]?.string, first)
  }

  func testUndoAfterRemoteMoveKeepsTheArchivedTabLocal() throws {
    let store = Store()
    let primary = try window(store)
    let moved = try open(store, primary, "https://example.com/moved")
    let keep = try open(store, primary, "https://example.com/keep")
    try pull(store)
    let original = try XCTUnwrap(store.state.primaryTabs["default"]?.bindings.first { $0.value == moved }?.key)
    let initial = try XCTUnwrap(store.state.primaryTabs["default"]?.records)
    _ = try store.dispatch(Command("settlePrimaryTabEdits", ["default", "scope", .object(initial)]), origin: .sync, fromSync: true)
    let saved = try XCTUnwrap(store.state.windows[primary])
    let snapshot: JSONValue = [
      "window": .object(saved.json),
      "tabs": .array(saved.tabIds.compactMap { store.state.tabs[$0]?.jsonValue }),
      "groups": [], "splits": [],
    ]
    _ = try run(store, "closeWindow", [.string(primary)])
    let placement = PrimaryTabRecords.key(original, "place")
    try pull(store, [placement: ["c": "local", "pos": "V"]])
    XCTAssertEqual(store.state.primaryTabs["default"]?.records[placement]?["c"], "local")
    let restored = try XCTUnwrap(run(store, "restoreClosingWindow", [snapshot, "chrome", JSONValue([moved, keep])])?.string)
    XCTAssertEqual(store.state.primaryWindow("default"), restored)
    XCTAssertTrue(store.state.isUnboundPrimaryTab(moved))
    let records = try XCTUnwrap(store.state.primaryTabs["default"]?.records)
    XCTAssertEqual(PrimaryTabRecords.primary(records.map { ($0.key, $0.value) }).map(\.url), ["https://example.com/keep"])
  }
}
