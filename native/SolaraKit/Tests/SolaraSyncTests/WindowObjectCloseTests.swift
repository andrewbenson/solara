import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor W6Folder: SyncTransport {
  private var files: [(String, String)] = []
  private var nextID = 0

  private var holding: String?
  private var held: Set<String> = []

  func read(_ scope: String, _ known: [String]) -> Listing {
    Listing(files: files.filter { !known.contains($0.0) && !held.contains($0.0) }, pending: files.map(\.0).filter { held.contains($0) },
      damaged: [], present: files.map(\.0).filter { !held.contains($0) })
  }

  func hold(device: String) { holding = device }
  func release() {
    holding = nil
    held = []
  }
  func snapshots() -> Int { files.filter { $0.1.contains("\"snapshot\"") }.count }

  func write(_ scope: String, _ payload: String) -> String {
    let id = "file-\(nextID)"
    nextID += 1
    files.append((id, payload))
    if let holding, payload.contains("\"\(holding)\"") { held.insert(id) }
    return id
  }

  func remove(_ scope: String, _ ids: [String]) { files.removeAll { ids.contains($0.0) } }
  func size() -> Int { files.count }
}

private final class W6Time: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Double = 1_800_000_000_000
  var ms: Double {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
  func days(_ count: Double) { ms += (count * 86_400_000).rounded(.down) }
}

private final class W6Peer {
  let store: Store
  let state = ScopeState()
  let device: String
  let clock: Clock
  let time: W6Time

  init(_ device: String, time: W6Time) {
    self.device = device
    self.time = time
    store = Store(clock: { time.ms })
    clock = Clock(device: device, now: { time.ms })
    state.joined = true
  }

  var list: PrimaryTabState? { store.state.primaryTabs["default"] }
  var primary: String { store.state.primaryWindow("default") ?? store.state.windowOrder.first! }

  @discardableResult func run(_ name: String, _ args: [JSONValue] = []) throws -> JSONValue? {
    try store.dispatch(Command(name, args)).result
  }

  func window() throws -> String { try XCTUnwrap(run("createWindow")?.string) }

  func open(_ window: String, _ suffix: String) throws -> String {
    try XCTUnwrap(run("newTab", [.string(window), ["url": .string("https://example.com/\(suffix)")]])?.string)
  }

  func offers() throws -> [JSONValue] { try XCTUnwrap(run("windowOffers", ["default"])?.array) }
  func foreignOffers() throws -> [JSONValue] { try offers().filter { $0["origin"]?.string != device } }

  func tab(_ suffix: String) -> String? { store.state.tabs.values.first { $0.url.hasSuffix("/\(suffix)") }?.id }
  func count(_ suffix: String) -> Int { store.state.tabs.values.filter { $0.url.hasSuffix("/\(suffix)") }.count }
  func urls(_ window: String) -> [String] { store.state.windows[window]?.tabIds.compactMap { store.state.tabs[$0]?.url } ?? [] }

  var sharedURLs: [String] {
    PrimaryTabRecords.primary((list?.records ?? [:]).map { ($0.key, $0.value) }).map(\.url)
  }

  func sync(_ folder: W6Folder) async throws {
    let adapters: [SyncAdapter] = [PrimaryTabRecords.prefix, WindowObjectRecords.prefix].map { prefix in
      PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
        try self.store.dispatch(command, origin: .sync, fromSync: true).result
      }, checkpoint: {}, device: device, prefix: prefix)
    }
    let time = self.time
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: adapters, clock: clock,
      device: device, now: { time.ms })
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

final class WindowObjectCloseTests: XCTestCase {
  private func converge(_ peers: [W6Peer], _ folder: W6Folder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      for peer in peers { try await peer.sync(folder) }
    }
  }

  private func setup(_ peers: [W6Peer], _ folder: W6Folder) async throws -> String {
    for peer in peers { _ = try peer.window() }
    _ = try peers[0].open(peers[0].primary, "shared")
    try await converge(peers, folder)
    let side = try peers[0].window()
    _ = try peers[0].open(side, "one")
    _ = try peers[0].open(side, "two")
    try await converge(peers, folder)
    return side
  }

  private func peers(_ names: [String]) -> ([W6Peer], W6Folder, W6Time) {
    let time = W6Time()
    return (names.map { W6Peer($0, time: time) }, W6Folder(), time)
  }

  private func objectWindow(_ peer: W6Peer, _ object: String) -> String? {
    peer.list?.objects[object].flatMap { $0.group == nil ? $0.window : nil }
  }

  func testW6CloseHereKeepsTheOfferAndTheOtherPresentation() async throws {
    let (all, folder, _) = peers(["device-a", "device-b"])
    let (a, b) = (all[0], all[1])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(all, folder)
    let presented = try XCTUnwrap(objectWindow(b, offer))
    try a.run("closeWindow", [.string(side)])
    try await converge(all, folder)
    print("W6 here: B window", b.urls(presented), "B offers", try b.offers().count)
    XCTAssertEqual(b.urls(presented).filter { $0.hasSuffix("/one") || $0.hasSuffix("/two") }.count, 2)
    XCTAssertEqual(try a.foreignOffers().count + (try a.offers().count), 1, "closing on this Mac only removed the offer")
    XCTAssertNil(a.list?.records[WindowObjectRecords.key(offer, "closed")])
  }

  func testW6EverywhereClosesTheOtherMacsWindowThroughItsArchive() async throws {
    let (all, folder, _) = peers(["device-a", "device-b"])
    let (a, b) = (all[0], all[1])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(all, folder)
    let presented = try XCTUnwrap(objectWindow(b, offer))
    let archived = b.store.state.closedWindows.count
    try a.run("closeWindow", [.string(side), "everywhere"])
    XCTAssertNil(a.store.state.windows[side])
    XCTAssertEqual(a.list?.records[WindowObjectRecords.key(offer, "closed")], true)
    try await converge(all, folder)
    let entry = b.store.state.closedWindows.last
    print("W6 everywhere: B windows", b.store.state.windowOrder, "B archive", b.store.state.closedWindows.count,
      "entry urls", entry?.tabs.map(\.snapshot.url) ?? [], "B offers", try b.offers().count, "A offers", try a.offers().count)
    XCTAssertNil(b.store.state.windows[presented], "B's presentation stayed open after Close Everywhere")
    XCTAssertEqual(b.count("one") + b.count("two"), 0)
    XCTAssertEqual(b.store.state.closedWindows.count, archived + 1, "B closed the window without archiving it")
    XCTAssertEqual(entry?.windowSyncDisabled, true)
    XCTAssertEqual(Set(entry?.tabs.map(\.snapshot.url) ?? []), ["https://example.com/one", "https://example.com/two"])
    XCTAssertTrue(try b.offers().isEmpty)
    XCTAssertTrue(try a.offers().isEmpty)
    try b.run("reopenClosedWindow")
    try await converge(all, folder)
    print("W6 reopen: B one", b.count("one"), "A one", a.count("one"), "A offers", try a.offers().count, "B offers", try b.offers().count)
    XCTAssertEqual(b.count("one"), 1, "Reopen Closed Window didn't bring the window back on B")
    XCTAssertEqual(a.count("one"), 0, "reopening on B synced the closed window back to A")
    XCTAssertTrue(try a.offers().isEmpty, "reopening on B offered the window again")
    XCTAssertTrue(try b.offers().isEmpty)
    let reopened = try XCTUnwrap(b.store.state.tabs[XCTUnwrap(b.tab("one"))]?.windowId)
    XCTAssertTrue(b.store.state.isWindowSyncDisabled(reopened), "the reopened window isn't a local scratch window")
  }

  func testW6APresenterClosingEverywhereClosesTheOriginWindowThroughItsArchive() async throws {
    let (all, folder, _) = peers(["device-a", "device-b"])
    let (a, b) = (all[0], all[1])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(all, folder)
    let presented = try XCTUnwrap(objectWindow(b, offer))
    let archived = a.store.state.closedWindows.count
    try b.run("closeWindow", [.string(presented), "everywhere"])
    try await converge(all, folder)
    let entry = a.store.state.closedWindows.last
    print("W6 presenter closes: A side", a.store.state.windows[side] != nil, "A archive", a.store.state.closedWindows.count,
      "offers A", try a.offers().count, "B", try b.offers().count)
    XCTAssertNil(a.store.state.windows[side], "the origin window stayed open after Close Everywhere on B")
    XCTAssertEqual(a.store.state.closedWindows.count, archived + 1)
    XCTAssertEqual(entry?.windowSyncDisabled, true)
    XCTAssertTrue(try a.offers().isEmpty)
    XCTAssertTrue(try b.offers().isEmpty)
    try a.run("reopenClosedWindow")
    try await converge(all, folder)
    XCTAssertEqual(a.count("one"), 1)
    XCTAssertEqual(b.count("one"), 0, "reopening on A synced the window back to B")
    XCTAssertTrue(try b.offers().isEmpty)
    XCTAssertTrue(try a.offers().isEmpty)
  }

  func testW6EverywhereClosesALinkedGroupThroughItsArchive() async throws {
    let (all, folder, _) = peers(["device-a", "device-b"])
    let (a, b) = (all[0], all[1])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer)])
    try await converge(all, folder)
    let group = try XCTUnwrap(b.list?.objects[offer]?.group)
    XCTAssertEqual(b.count("one"), 1)
    let closedGroups = b.store.state.closedGroups.count
    try a.run("closeWindow", [.string(side), "everywhere"])
    try await converge(all, folder)
    print("W6 group: B group", b.store.state.groups[group] as Any, "B one", b.count("one"), "closed groups", b.store.state.closedGroups.count)
    XCTAssertNil(b.store.state.groups[group])
    XCTAssertEqual(b.count("one") + b.count("two"), 0)
    XCTAssertEqual(b.store.state.closedGroups.count, closedGroups + 1, "B closed the linked group without archiving it")
    try b.run("reopenClosed", [.string(b.primary)])
    try await converge(all, folder)
    print("W6 group reopen: B one", b.count("one"), "A shared", a.sharedURLs, "A one", a.count("one"))
    XCTAssertEqual(b.count("one"), 1)
    XCTAssertFalse(a.sharedURLs.contains("https://example.com/one"), "the reopened group published into the primary")
    XCTAssertEqual(a.count("one"), 0)
    XCTAssertTrue(try a.offers().isEmpty)
  }

  func testW6UndoAfterEverywhereRestoresALocalWindowOnly() async throws {
    let (all, folder, _) = peers(["device-a", "device-b"])
    let (a, b) = (all[0], all[1])
    let side = try await setup(all, folder)
    let tabs = try XCTUnwrap(a.store.state.windows[side]?.tabIds)
    let snapshot = closeSnapshot(a.store.state, side)
    try a.run("closeWindow", [.string(side), "everywhere"])
    let restored = try XCTUnwrap(a.run("restoreClosingWindow", [snapshot, "chrome", .array(tabs.map(JSONValue.string))])?.string)
    try await converge(all, folder)
    print("W6 undo: A one", a.count("one"), "B offers", try b.offers().count, "A offers", try a.offers().count)
    XCTAssertEqual(a.count("one"), 1)
    XCTAssertTrue(a.store.state.isWindowSyncDisabled(restored), "Undo after Close Everywhere made the window sync again")
    XCTAssertTrue(try b.offers().isEmpty, "Undo after Close Everywhere republished the object")
    XCTAssertTrue(try a.offers().isEmpty)
  }

  func testW6CloseBeatsAConcurrentNavigationAndAddedTab() async throws {
    let (all, folder, _) = peers(["device-a", "device-b", "device-c"])
    let (a, b, c) = (all[0], all[1], all[2])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try c.run("openSyncedWindow", [.string(c.primary), .string(offer), true])
    try await converge(all, folder)
    let presented = try XCTUnwrap(objectWindow(b, offer))
    try b.run("updateTab", [.string(XCTUnwrap(b.tab("one"))), ["url": "https://example.com/bnav", "title": "B nav"]])
    _ = try b.open(presented, "three")
    try a.run("closeWindow", [.string(side), "everywhere"])
    try await b.sync(folder)
    try await a.sync(folder)
    try await converge(all, folder, rounds: 3)
    for peer in all {
      let left = ["one", "two", "three", "bnav"].map { peer.count($0) }
      print("W6 concurrent:", peer.device, left, "offers", try peer.offers().count)
      XCTAssertEqual(left, [0, 0, 0, 0], "\(peer.device): a concurrent edit survived Close Everywhere")
      XCTAssertTrue(try peer.offers().isEmpty)
    }
    let closed = (c.list?.records ?? [:]).filter { $0.key.hasSuffix(":closed") && $0.value == true }.count
    XCTAssertGreaterThanOrEqual(closed, 3, "the late tab's identity isn't closed")
  }

  func testW6CloseWinsAgainstMoveIntoPrimaryInBothOrders() async throws {
    for closerFirst in [true, false] {
      let (all, folder, _) = peers(["device-a", "device-b"])
      let (a, b) = (all[0], all[1])
      let side = try await setup(all, folder)
      let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
      try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
      try await converge(all, folder)
      let presented = try XCTUnwrap(objectWindow(b, offer))
      try b.run("foldSyncedWindow", [.string(presented), .string(offer)])
      try a.run("closeWindow", [.string(side), "everywhere"])
      if closerFirst {
        try await a.sync(folder)
        try await b.sync(folder)
      } else {
        try await b.sync(folder)
        try await a.sync(folder)
      }
      try await converge(all, folder, rounds: 3)
      print("W6 fold race closerFirst=\(closerFirst): A", a.count("one"), a.count("two"), "B", b.count("one"), b.count("two"),
        "A shared", a.sharedURLs, "B shared", b.sharedURLs)
      for peer in all {
        XCTAssertEqual(peer.count("one") + peer.count("two"), 0, "\(peer.device) closerFirst=\(closerFirst): the fold beat the close")
        XCTAssertFalse(peer.sharedURLs.contains { $0.hasSuffix("/one") || $0.hasSuffix("/two") })
        XCTAssertTrue(try peer.offers().isEmpty)
      }
      XCTAssertEqual(a.sharedURLs.sorted(), b.sharedURLs.sorted())
    }
  }

  func testW6EverywhereWritesMarkersAStepTwoPeerActsOn() async throws {
    let (all, folder, _) = peers(["device-a", "device-b"])
    let (a, b) = (all[0], all[1])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    let identities = (a.list?.records ?? [:]).compactMap { key, value -> String? in
      key.hasSuffix(":place") && value["c"]?.string == WindowObjectRecords.container(offer) ? PrimaryTabRecords.identity(key) : nil
    }
    XCTAssertEqual(identities.count, 2)
    try a.run("closeWindow", [.string(side), "everywhere"])
    let records = try XCTUnwrap(a.list?.records)
    XCTAssertEqual(records[WindowObjectRecords.key(offer, "withdrawn")], true, "no withdrawal for step-2 peers")
    XCTAssertTrue(WindowObjectRecords.valid(true, for: WindowObjectRecords.key(offer, "closed")))
    XCTAssertFalse(WindowObjectRecords.valid(false, for: WindowObjectRecords.key(offer, "closed")))
    for identity in identities {
      XCTAssertEqual(records[PrimaryTabRecords.key(identity, "closed")], true)
      XCTAssertNil(records[PrimaryTabRecords.key(identity, "page")])
    }
  }

  func testW6EverywhereOnAWindowShowingAnotherProfileClosesOnlyTheObjectsTabs() async throws {
    let (all, folder, _) = peers(["device-a", "device-b"])
    let (a, b) = (all[0], all[1])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(all, folder)
    let presented = try XCTUnwrap(objectWindow(b, offer))
    let work = try XCTUnwrap(b.run("createProfile", [["name": "Work"]])?.string)
    try b.run("switchProfile", [.string(presented), .string(work)])
    _ = try b.run("newTab", [.string(presented), ["url": "https://work.example/keep", "profileId": .string(work)]])
    let recentlyClosed = b.store.state.closedTabs.count
    try a.run("closeWindow", [.string(side), "everywhere"])
    try await converge(all, folder)
    print("W6 profiles: B window", b.urls(presented), "closed tabs", recentlyClosed, "->", b.store.state.closedTabs.count)
    XCTAssertEqual(b.store.state.closedTabs.count, recentlyClosed + 2, "the object's tabs didn't go to Recently Closed")
    XCTAssertNotNil(b.store.state.windows[presented], "closing the object closed another profile's tabs")
    XCTAssertTrue(b.urls(presented).contains("https://work.example/keep"))
    XCTAssertEqual(b.count("one") + b.count("two"), 0)
  }

  func testW6UnusedOffersExpireAfterThirtyDays() async throws {
    let (all, folder, time) = peers(["device-a", "device-b"])
    let (a, b) = (all[0], all[1])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try a.run("closeWindow", [.string(side)])
    try await converge(all, folder)
    time.days(29)
    try await converge(all, folder)
    XCTAssertEqual(try b.foreignOffers().count, 1, "the offer expired early")
    time.days(1.5)
    try await converge(all, folder)
    XCTAssertNil(b.list?.records[WindowObjectRecords.key(offer, "withdrawn")], "B aged the object without hearing from A")
    XCTAssertEqual(try b.foreignOffers().count, 1, "B hid the offer without hearing from A")
    _ = try a.open(a.primary, "later")
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertTrue(try b.foreignOffers().isEmpty, "the expired offer is still listed")
    try await converge(all, folder)
    let records = b.list?.records ?? [:]
    let leftovers = records.filter { key, value in key.hasSuffix(":page") || (key.hasSuffix(":place") && value["c"]?.string == WindowObjectRecords.container(offer)) }
    print("W6 expiry: B offers", try b.offers().count, "withdrawn", records[WindowObjectRecords.key(offer, "withdrawn")] as Any,
      "leftover object pages", leftovers.keys.sorted())
    XCTAssertEqual(records[WindowObjectRecords.key(offer, "withdrawn")], true, "the expired object wasn't compacted")
    XCTAssertTrue(records.keys.filter { $0.hasSuffix(":place") }.allSatisfy { records[$0]?["c"]?.string != WindowObjectRecords.container(offer) })
    XCTAssertTrue(try a.offers().isEmpty)
    XCTAssertEqual(a.sharedURLs.sorted(), ["https://example.com/later", "https://example.com/shared"], "compaction touched the primary")
  }

  func testW6OpeningAnOfferResetsTheClock() async throws {
    let (all, folder, time) = peers(["device-a", "device-b", "device-c"])
    let (a, b, c) = (all[0], all[1], all[2])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try a.run("closeWindow", [.string(side)])
    try await converge(all, folder)
    time.days(20)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(all, folder)
    let presented = try XCTUnwrap(objectWindow(b, offer))
    try b.run("closeWindow", [.string(presented)])
    try await converge(all, folder)
    time.days(25)
    try await converge(all, folder)
    XCTAssertEqual(try c.foreignOffers().map { $0["id"]?.string }, [offer], "opening the offer didn't reset its clock")
    time.days(6)
    _ = try a.open(a.primary, "later")
    try await converge(all, folder)
    XCTAssertTrue(try c.foreignOffers().isEmpty)
    XCTAssertEqual(c.list?.records[WindowObjectRecords.key(offer, "withdrawn")], true)
  }

  func testW6AnOpenPresentationKeepsTheObjectAlive() async throws {
    let (all, folder, time) = peers(["device-a", "device-b", "device-c"])
    let (a, b, c) = (all[0], all[1], all[2])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try a.run("closeWindow", [.string(side)])
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(all, folder)
    for _ in 0..<8 {
      time.days(5)
      try await converge(all, folder)
    }
    print("W6 alive: C offers", try c.foreignOffers().count, "B one", b.count("one"))
    XCTAssertEqual(try c.foreignOffers().count, 1, "an object open on B expired")
    XCTAssertEqual(b.count("one"), 1)
  }

  func testW6AnOfflinePresenterKeepsItsTabsWhenTheObjectExpires() async throws {
    let (all, folder, time) = peers(["device-a", "device-b", "device-c"])
    let (a, b, c) = (all[0], all[1], all[2])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(all, folder)
    let presented = try XCTUnwrap(objectWindow(b, offer))
    try a.run("closeWindow", [.string(side)])
    try await a.sync(folder)
    time.days(40)
    _ = try c.open(c.primary, "later")
    try await c.sync(folder)
    try await a.sync(folder)
    try await a.sync(folder)
    XCTAssertEqual(a.list?.records[WindowObjectRecords.key(offer, "withdrawn")], true)
    try await b.sync(folder)
    try await converge(all, folder)
    print("W6 offline: B window", b.urls(presented), "scratch", b.store.state.isWindowSyncDisabled(presented))
    XCTAssertEqual(b.count("one"), 1, "the offline presenter lost its tabs when the object expired")
    XCTAssertEqual(b.count("two"), 1)
    XCTAssertTrue(b.store.state.isWindowSyncDisabled(presented))
    XCTAssertTrue(try a.offers().isEmpty)
  }

  func testW6ALaptopOfflineThirtyOneDaysKeepsItsOpenWindowAsScratch() async throws {
    let (all, folder, time) = peers(["device-a", "device-b", "device-c"])
    let (a, b, c) = (all[0], all[1], all[2])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(all, folder)
    let presented = try XCTUnwrap(objectWindow(b, offer))
    try a.run("closeWindow", [.string(side)])
    try await a.sync(folder)
    let archivedTabs = b.store.state.closedTabs.count
    let archivedWindows = b.store.state.closedWindows.count
    time.days(31)
    _ = try c.open(c.primary, "later")
    try await c.sync(folder)
    try await a.sync(folder)
    XCTAssertEqual(a.list?.records[WindowObjectRecords.key(offer, "withdrawn")], true, "A didn't expire the unpresented object")
    try await b.sync(folder)
    try await converge(all, folder)
    print("W6 offline 31: B window", b.urls(presented), "scratch", b.store.state.isWindowSyncDisabled(presented))
    XCTAssertNotNil(b.store.state.windows[presented], "the laptop's open window closed")
    XCTAssertEqual(Set(b.urls(presented)), ["https://example.com/one", "https://example.com/two"])
    XCTAssertTrue(b.store.state.isWindowSyncDisabled(presented))
    XCTAssertEqual(b.store.state.closedTabs.count, archivedTabs, "expiry closed a tab")
    XCTAssertEqual(b.store.state.closedWindows.count, archivedWindows)
    XCTAssertNil(b.list?.records[WindowObjectRecords.key(offer, "closed")])
  }

  func testW6TwoPresentersRefreshLastUsedAtMostOncePerDay() async throws {
    let (all, folder, time) = peers(["device-a", "device-b", "device-c"])
    let (a, b, c) = (all[0], all[1], all[2])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try a.run("closeWindow", [.string(side)])
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try c.run("openSyncedWindow", [.string(c.primary), .string(offer), true])
    try await converge(all, folder, rounds: 3)
    let key = WindowObjectRecords.key(offer, "info")
    let settled = await folder.size()
    try await converge(all, folder, rounds: 3)
    let quiet = await folder.size()
    time.days(1.2)
    try await converge(all, folder, rounds: 3)
    let refreshed = await folder.size()
    let at = try XCTUnwrap(c.list?.records[key]?["at"]?.number)
    try await converge(all, folder, rounds: 4)
    time.days(0.5)
    try await converge(all, folder, rounds: 4)
    let after = await folder.size()
    print("W6 refresh: files settled", settled, "quiet", quiet, "refreshed", refreshed, "after", after,
      "at", at, "now", time.ms)
    XCTAssertEqual(quiet, settled, "a quiet cycle wrote a batch")
    XCTAssertGreaterThan(refreshed, quiet, "nobody refreshed last used after a day")
    XCTAssertLessThanOrEqual(refreshed - quiet, 2, "the presenters rewrote last used more than once each")
    XCTAssertEqual(after, refreshed, "last used was rewritten again within the day")
    for peer in all { XCTAssertEqual(peer.list?.records[key]?["at"]?.number, at) }
  }

  func testW6ALaptopWithAnotherMacsFilesButNotThePresentersDoesNotWithdraw() async throws {
    let (all, folder, time) = peers(["device-a", "device-b", "device-l"])
    let (a, b, laptop) = (all[0], all[1], all[2])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(laptop.foreignOffers().first?["id"]?.string)
    let info = WindowObjectRecords.key(offer, "info")
    let before = a.list?.records[info]?["at"]?.number
    await folder.hold(device: "device-a")
    for step in 0..<4 {
      time.days(8)
      try await a.sync(folder)
      _ = try b.open(b.primary, "b-\(step)")
      try await b.sync(folder)
    }
    try await laptop.sync(folder)
    try await laptop.sync(folder)
    let snapshots = await folder.snapshots()
    let refreshed = a.list?.records[info]?["at"]?.number
    let withdrawn = laptop.list?.records[WindowObjectRecords.key(offer, "withdrawn")] == true
    let listed = try laptop.foreignOffers().count
    print("W6 partial download: snapshots", snapshots, "A refreshed", before as Any, "->", refreshed as Any,
      "laptop has B's last tab", laptop.count("b-3"), "withdrew", withdrawn, "listed", listed, "aging", laptop.list?.aging as Any)
    XCTAssertEqual(snapshots, 0, "a compaction snapshot carried A's refreshed info")
    XCTAssertNotEqual(refreshed, before, "A never refreshed last used")
    XCTAssertEqual(laptop.count("b-3"), 1, "the laptop didn't get B's newer files")
    XCTAssertFalse(withdrawn, "the laptop withdrew a window A has open because B's files arrived before A's")
    XCTAssertEqual(listed, 1, "the laptop hid the offer of a window A has open")
    time.days(1.5)
    try await laptop.sync(folder)
    try await laptop.sync(folder)
    print("W6 partial download after the download give-up: withdrew",
      laptop.list?.records[WindowObjectRecords.key(offer, "withdrawn")] as Any, "listed", try laptop.foreignOffers().count)
    XCTAssertNotEqual(laptop.list?.records[WindowObjectRecords.key(offer, "withdrawn")], true,
      "once it stopped waiting for A's files, the laptop withdrew a window A has open")
    XCTAssertEqual(try laptop.foreignOffers().count, 1)
    await folder.release()
    try await converge(all, folder, rounds: 3)
    XCTAssertFalse(a.store.state.isWindowSyncDisabled(side))
    XCTAssertEqual(try laptop.foreignOffers().count, 1)
  }

  func testW6TheCloseSheetAsksOnlyForSyncedObjectWindows() async throws {
    let (all, folder, _) = peers(["device-a", "device-b"])
    let (a, b) = (all[0], all[1])
    let side = try await setup(all, folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(all, folder)
    let presented = try XCTUnwrap(objectWindow(b, offer))
    let scratch = try a.window()
    _ = try a.open(scratch, "scratch")
    try a.run("setWindowSync", [.string(scratch), false])
    let empty = try a.window()
    let policy = { (peer: W6Peer, window: String) in WorkspaceClosePolicy.syncedWindowClose(windowId: window, state: peer.store.state) }
    XCTAssertEqual(policy(a, side), .ask)
    XCTAssertEqual(policy(b, presented), .ask)
    XCTAssertNil(policy(a, a.primary))
    XCTAssertNil(policy(a, scratch))
    XCTAssertNil(policy(a, empty))
    try a.run("updateSettings", [["syncedWindowClose": "everywhere"]])
    XCTAssertEqual(policy(a, side), .everywhere)
    try a.run("updateSettings", [["syncedWindowClose": "here"]])
    XCTAssertEqual(policy(a, side), .here)
    try a.run("updateSettings", [["syncedWindowClose": "ask"]])
    XCTAssertEqual(policy(a, side), .ask)
    try a.run("updateSettings", [["shareTabsAcrossWindows": true]])
    XCTAssertNil(policy(a, side))
  }
}
