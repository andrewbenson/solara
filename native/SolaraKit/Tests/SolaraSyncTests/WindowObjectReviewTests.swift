import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor WOFolder: SyncTransport {
  private var files: [(String, String)] = []
  private var nextID = 0

  func read(_ scope: String, _ known: [String]) -> Listing {
    Listing(files: files.filter { !known.contains($0.0) }, pending: [], damaged: [], present: files.map(\.0))
  }

  func write(_ scope: String, _ payload: String) -> String {
    let id = "file-\(nextID)"
    nextID += 1
    files.append((id, payload))
    return id
  }

  func remove(_ scope: String, _ ids: [String]) { files.removeAll { ids.contains($0.0) } }
}

private final class WOPeer {
  let store = Store()
  let state = ScopeState()
  let device: String
  let clock: Clock

  init(_ device: String) {
    self.device = device
    clock = Clock(device: device, now: { 1_800_000_000_000 })
    state.joined = true
  }

  var list: PrimaryTabState? { store.state.primaryTabs["default"] }
  var primary: String { store.state.primaryWindow("default") ?? store.state.windowOrder.first! }

  @discardableResult func run(_ name: String, _ args: [JSONValue] = []) throws -> JSONValue? {
    try store.dispatch(Command(name, args)).result
  }

  func window(_ options: JSONValue? = nil) throws -> String {
    try XCTUnwrap(run("createWindow", options.map { [$0] } ?? [])?.string)
  }

  func open(_ window: String, _ suffix: String) throws -> String {
    try XCTUnwrap(run("newTab", [.string(window), ["url": .string("https://example.com/\(suffix)")]])?.string)
  }

  func offers() throws -> [JSONValue] { try XCTUnwrap(run("windowOffers", ["default"])?.array) }
  func foreignOffers() throws -> [JSONValue] {
    try offers().filter { $0["origin"]?.string != device }
  }

  func urls(_ window: String) -> [String] {
    (store.state.windows[window]?.tabIds ?? []).compactMap { store.state.tabs[$0]?.url }.filter { !$0.isEmpty }
  }

  func count(_ suffix: String) -> Int { store.state.tabs.values.filter { $0.url.hasSuffix("/\(suffix)") }.count }

  func sync(_ folder: WOFolder) async throws {
    let adapters: [SyncAdapter] = [PrimaryTabRecords.prefix, WindowObjectRecords.prefix].map { prefix in
      PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
        try self.store.dispatch(command, origin: .sync, fromSync: true).result
      }, checkpoint: {}, device: device, prefix: prefix)
    }
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: adapters, clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

private func closeSnapshot(_ state: BrowserState, _ id: String) -> JSONValue {
  let window = state.windows[id]!
  return [
    "window": .object(window.json),
    "tabs": .array(window.tabIds.map { .object(state.tabs[$0]!.json) }),
    "groups": .array(state.groups.values.filter { $0.windowId == id }.map { .object($0.json) }),
    "splits": .array(state.splits.values.filter { $0.windowId == id }.map { .object($0.json) }),
  ]
}

final class WindowObjectReviewTests: XCTestCase {
  private func setup() async throws -> (WOPeer, WOPeer, WOFolder, String) {
    let a = WOPeer("device-a")
    let b = WOPeer("device-b")
    let folder = WOFolder()
    _ = try a.window()
    _ = try b.window()
    _ = try a.open(a.primary, "shared")
    for _ in 0..<2 {
      try await a.sync(folder)
      try await b.sync(folder)
    }
    let side = try a.window()
    _ = try a.open(side, "one")
    _ = try a.open(side, "two")
    for _ in 0..<2 {
      try await a.sync(folder)
      try await b.sync(folder)
    }
    return (a, b, folder, side)
  }

  private func converge(_ a: WOPeer, _ b: WOPeer, _ folder: WOFolder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      try await a.sync(folder)
      try await b.sync(folder)
    }
  }

  func testWOUnopenedOfferCreatesNothing() async throws {
    let (_, b, _, _) = try await setup()
    print("WO offers on B:", try b.foreignOffers().map { ($0["name"] as Any, $0["tabs"]?.array?.count as Any) })
    XCTAssertEqual(try b.foreignOffers().count, 1)
    XCTAssertEqual(b.store.state.windowOrder.count, 1)
    XCTAssertEqual(b.count("one") + b.count("two"), 0)
  }

  func testWOClosingALinkedGroupOnBDoesNotEmptyAsWindow() async throws {
    let (a, b, folder, side) = try await setup()
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer)])
    let group = try XCTUnwrap(b.list?.objects[offer]?.group)
    XCTAssertEqual(b.count("one"), 1)
    try await converge(a, b, folder)
    try b.run("closeGroup", [.string(group)])
    try await converge(a, b, folder)
    print("WO closeGroup: A side", a.urls(side), "A offers", try a.offers().map { $0["name"] as Any })
    XCTAssertEqual(a.urls(side).count, 2, "closing the linked group on B closed A's window tabs everywhere")
  }

  func testWOUngroupingALinkedGroupDoesNotMoveAsWindowIntoTheSharedList() async throws {
    let (a, b, folder, side) = try await setup()
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer)])
    let group = try XCTUnwrap(b.list?.objects[offer]?.group)
    try await converge(a, b, folder)
    try b.run("ungroup", [.string(group)])
    try await converge(a, b, folder)
    let primaryA = a.urls(a.primary)
    print("WO ungroup: A side", a.urls(side), "A primary", primaryA)
    XCTAssertEqual(a.urls(side).count, 2, "ungrouping the linked group on B pulled A's separate window into A's primary")
    XCTAssertFalse(primaryA.contains { $0.hasSuffix("/one") })
  }

  func testWOUndoCloseOfAnObjectWindowDoesNotDuplicateTheOffer() async throws {
    let (a, b, folder, side) = try await setup()
    XCTAssertEqual(try b.foreignOffers().count, 1)
    let tabs = try XCTUnwrap(a.store.state.windows[side]?.tabIds)
    let snapshot = closeSnapshot(a.store.state, side)
    try a.run("closeWindow", [.string(side)])
    let restored = try a.run("restoreClosingWindow", [snapshot, "chrome", .array(tabs.map(JSONValue.string))])
    try await converge(a, b, folder)
    let names = try b.foreignOffers().map { ($0["id"]?.string ?? "", $0["name"]?.string ?? "", $0["tabs"]?.array?.count ?? 0) }
    print("WO undo: restored", restored as Any, "B offers", names)
    XCTAssertEqual(names.count, 1, "Undo Close Window left the old offer and added a second one with the same tabs")
  }

  func testWOScratchWindowStaysScratchAfterUndoClose() async throws {
    let (a, b, folder, side) = try await setup()
    try a.run("setWindowSync", [.string(side), false])
    try await converge(a, b, folder)
    XCTAssertEqual(try b.foreignOffers().count, 0)
    let tabs = try XCTUnwrap(a.store.state.windows[side]?.tabIds)
    let snapshot = closeSnapshot(a.store.state, side)
    try a.run("closeWindow", [.string(side)])
    _ = try a.run("restoreClosingWindow", [snapshot, "chrome", .array(tabs.map(JSONValue.string))])
    try await converge(a, b, folder)
    let offers = try b.foreignOffers().map { ($0["name"]?.string ?? "", $0["tabs"]?.array?.compactMap { $0["url"]?.string } ?? []) }
    print("WO scratch undo: B offers", offers)
    XCTAssertTrue(offers.isEmpty, "a 'Don't sync this window' window started syncing again after Undo Close Window")
  }

  func testWOWithdrawalRemovesThePagesFromTheReplica() async throws {
    let (a, b, folder, side) = try await setup()
    try a.run("setWindowSync", [.string(side), false])
    try await converge(a, b, folder)
    let live = b.state.records.filter { key, record in
      key.hasPrefix("wtab:") && key.hasSuffix(":page") && !record.v.isNull
        && (record.v["u"]?.string?.hasSuffix("/one") == true || record.v["u"]?.string?.hasSuffix("/two") == true)
    }
    print("WO withdrawal: live page records for the withdrawn window on B", live.count)
    XCTAssertEqual(live.count, 0, "'Don't sync this window' leaves the window's URLs in the shared replica")
  }

  func testWOFoldRacingANewTabOnTheOtherMac() async throws {
    let (a, b, folder, side) = try await setup()
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(a, b, folder)
    let bWindow = try XCTUnwrap(b.list?.objects[offer]?.window)
    _ = try b.open(bWindow, "late")
    try a.run("foldSyncedWindow", [.string(side)])
    try await converge(a, b, folder, rounds: 3)
    print("WO fold race: A windows", a.store.state.windowOrder.count, "A primary", a.urls(a.primary), "B windows", b.store.state.windowOrder.count,
      "B primary", b.urls(b.primary))
    for peer in [a, b] {
      XCTAssertEqual(peer.count("late"), 1)
      XCTAssertEqual(peer.count("one"), 1)
      XCTAssertTrue(peer.urls(peer.primary).contains { $0.hasSuffix("/late") })
    }
    XCTAssertEqual(a.store.state.windowOrder.count, 1)
    XCTAssertEqual(b.store.state.windowOrder.count, 1)
  }

  func testWOFoldRacingACloseOnTheOtherMac() async throws {
    let (a, b, folder, side) = try await setup()
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(a, b, folder)
    let doomed = try XCTUnwrap(b.store.state.tabs.values.first { $0.url.hasSuffix("/two") }?.id)
    try b.run("closeTab", [.string(doomed)])
    try a.run("foldSyncedWindow", [.string(side)])
    try await converge(a, b, folder, rounds: 3)
    print("WO fold close: A two", a.count("two"), "B two", b.count("two"), "A one", a.count("one"), "B one", b.count("one"))
    XCTAssertEqual(a.count("two"), 0)
    XCTAssertEqual(b.count("two"), 0)
    XCTAssertEqual(a.count("one"), 1)
    XCTAssertEqual(b.count("one"), 1)
  }

  func testWOPrivateWindowIsNeverOffered() async throws {
    let (a, b, folder, _) = try await setup()
    let secret = try a.window(["incognito": true])
    _ = try a.open(secret, "secret")
    try await converge(a, b, folder)
    let urls = try b.foreignOffers().flatMap { $0["tabs"]?.array?.compactMap { $0["url"]?.string } ?? [] }
    let leaked = b.state.records.values.contains { $0.v["u"]?.string?.hasSuffix("/secret") == true }
    print("WO private: offered urls", urls, "leaked", leaked)
    XCTAssertFalse(leaked)
  }

  func testWOAnotherProfilesTabsAndGroupNamesStayLocal() async throws {
    let (a, b, folder, side) = try await setup()
    let work = try XCTUnwrap(a.run("createProfile", [["name": "Work"]])?.string)
    let workTab = try XCTUnwrap(a.run("newTab", [.string(side), ["url": "https://work.example/secret", "profileId": .string(work)]])?.string)
    _ = try a.run("groupTabs", [[.string(workTab)], ["name": "Work Secret Group", "pinned": false]])
    try await converge(a, b, folder)
    let leaked = b.state.records.contains { key, record in
      let text = record.v.text()
      return text.contains("work.example") || text.contains("Work Secret Group")
    }
    print("WO profile: leaked", leaked, "B offers", try b.foreignOffers().map { $0["name"] as Any })
    XCTAssertFalse(leaked)
  }

  func testWONameIsStableAcrossMacsAndRounds() async throws {
    let (a, b, folder, _) = try await setup()
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(a, b, folder)
    var names: [String] = []
    for _ in 0..<3 {
      try await converge(a, b, folder)
      names.append(try a.offers().first { $0["id"]?.string == offer }?["name"]?.string ?? "-")
      names.append(try b.offers().first { $0["id"]?.string == offer }?["name"]?.string ?? "-")
    }
    print("WO names:", names)
    XCTAssertEqual(Set(names).count, 1)
  }
}
