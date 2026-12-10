import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor W2Folder: SyncTransport {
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

private final class W2Peer {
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

  func sync(_ folder: W2Folder) async throws {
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

final class WindowObjectReviewR2Tests: XCTestCase {
  private func setup() async throws -> (W2Peer, W2Peer, W2Folder, String) {
    let a = W2Peer("device-a")
    let b = W2Peer("device-b")
    let folder = W2Folder()
    _ = try a.window()
    _ = try b.window()
    _ = try a.open(a.primary, "shared")
    try await converge(a, b, folder)
    let side = try a.window()
    _ = try a.open(side, "one")
    _ = try a.open(side, "two")
    try await converge(a, b, folder)
    return (a, b, folder, side)
  }

  private func converge(_ a: W2Peer, _ b: W2Peer, _ folder: W2Folder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      try await a.sync(folder)
      try await b.sync(folder)
    }
  }

  private func sharedURLs(_ peer: W2Peer) -> [String] {
    let records = peer.list?.records ?? [:]
    return PrimaryTabRecords.primary(records.map { ($0.key, $0.value) }).map(\.url)
  }

  func testW2CleanUpOnTheOriginDoesNotCloseTabsTheOtherMacUses() async throws {
    let (a, b, folder, side) = try await setup()
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(a, b, folder)
    let cleaned = try a.run("cleanUpTabs", [.string(side), ["inactiveForMs": 0]])
    try await converge(a, b, folder)
    print("W2 cleanup: cleaned on A", cleaned as Any, "B one", b.count("one"), "B two", b.count("two"))
    XCTAssertEqual(b.count("one") + b.count("two"), 2, "inactivity clean-up on the origin closed the window's tabs on the Mac using them")
  }

  func testW2WithdrawalRacingAMoveIntoThePrimaryKeepsTheMovedTabShared() async throws {
    let (a, b, folder, side) = try await setup()
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(a, b, folder)
    let moving = try XCTUnwrap(b.store.state.tabs.values.first { $0.url.hasSuffix("/one") }?.id)
    try b.run("moveTabsToWindow", [[.string(moving)], .string(b.primary)])
    try a.run("setWindowSync", [.string(side), false])
    try await converge(a, b, folder, rounds: 3)
    print("W2 withdraw race: A shared", sharedURLs(a), "B shared", sharedURLs(b), "B one", b.count("one"))
    XCTAssertTrue(sharedURLs(b).contains { $0.hasSuffix("/one") }, "a tab B moved into the shared primary was withdrawn by A's opt-out")
    XCTAssertEqual(sharedURLs(a), sharedURLs(b))
  }

  func testW2ReopeningAClosedLinkedGroupStaysLocal() async throws {
    let (a, b, folder, _) = try await setup()
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer)])
    let group = try XCTUnwrap(b.list?.objects[offer]?.group)
    try await converge(a, b, folder)
    try b.run("closeGroup", [.string(group)])
    try b.run("reopenClosed", [.string(b.primary)])
    try await converge(a, b, folder)
    print("W2 reopen group: B one", b.count("one"), "A shared", sharedURLs(a), "A primary", a.urls(a.primary))
    XCTAssertFalse(sharedURLs(a).contains { $0.hasSuffix("/one") || $0.hasSuffix("/two") },
      "reopening the closed linked group put the window's tabs into the shared primary list")
  }

  func testW2UngroupedLocalCopiesStayLocalAfterBrowsing() async throws {
    let (a, b, folder, side) = try await setup()
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer)])
    let group = try XCTUnwrap(b.list?.objects[offer]?.group)
    try await converge(a, b, folder)
    try b.run("ungroup", [.string(group)])
    let copy = try XCTUnwrap(b.store.state.tabs.values.first { $0.url.hasSuffix("/one") }?.id)
    try b.run("updateTab", [.string(copy), ["url": "https://example.com/browsed", "title": "Browsed"]])
    try await converge(a, b, folder)
    print("W2 ungroup browse: A side", a.urls(side), "A shared", sharedURLs(a))
    XCTAssertEqual(a.urls(side).count, 2)
    XCTAssertFalse(sharedURLs(a).contains { $0.hasSuffix("/browsed") })
  }

  func testW2ProfilePauseAndResumeKeepTheSameOffer() async throws {
    let (a, b, folder, side) = try await setup()
    let before = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    let work = try XCTUnwrap(a.run("createProfile", [["name": "Work"]])?.string)
    try a.run("switchProfile", [.string(side), .string(work)])
    _ = try a.run("newTab", [.string(side), ["url": "https://work.example/secret", "profileId": .string(work)]])
    try await converge(a, b, folder)
    let paused = try b.foreignOffers().count
    try a.run("switchProfile", [.string(side), "default"])
    try await converge(a, b, folder)
    let after = try b.foreignOffers().map { $0["id"]?.string ?? "" }
    let leaked = b.state.records.values.contains { $0.v.text().contains("work.example") }
    print("W2 pause: paused offers", paused, "after", after, "before", before, "leaked", leaked)
    XCTAssertEqual(paused, 0)
    XCTAssertEqual(after, [before])
    XCTAssertFalse(leaked)
  }

  func testW2MakePrimaryOnAnObjectNeedsConfirmation() async throws {
    let (a, b, folder, side) = try await setup()
    try a.run("makePrimaryWindow", [.string(side)])
    try await converge(a, b, folder)
    let unconfirmed = (a.store.state.primaryWindow("default"), try b.foreignOffers().count)
    try a.run("makePrimaryWindow", [.string(side), true])
    try await converge(a, b, folder)
    print("W2 make primary: unconfirmed", unconfirmed, "confirmed primary", a.store.state.primaryWindow("default") as Any, "side", side,
      "B offers", try b.foreignOffers().count, "B shared", sharedURLs(b))
    XCTAssertNotEqual(unconfirmed.0, side)
    XCTAssertEqual(unconfirmed.1, 1)
    XCTAssertEqual(a.store.state.primaryWindow("default"), side)
    XCTAssertTrue(sharedURLs(b).contains { $0.hasSuffix("/one") })
  }

  func testW2UndoCloseOfAPresentationWindowOnTheOpenerStaysLinked() async throws {
    let (a, b, folder, side) = try await setup()
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    let presented = try XCTUnwrap(b.list?.objects[offer]?.window)
    try await converge(a, b, folder)
    let tabs = try XCTUnwrap(b.store.state.windows[presented]?.tabIds)
    let snapshot = closeSnapshot(b.store.state, presented)
    try b.run("closeWindow", [.string(presented)])
    let restored = try XCTUnwrap(b.run("restoreClosingWindow", [snapshot, "chrome", .array(tabs.map(JSONValue.string))])?.string)
    _ = try b.open(restored, "added-on-b")
    try await converge(a, b, folder)
    let aOffers = try a.foreignOffers().count
    print("W2 undo presentation: B object window", b.list?.objects[offer]?.window as Any, "restored", restored, "A side", a.urls(side), "A sees offers from B", aOffers)
    XCTAssertEqual(b.list?.objects[offer]?.window, restored)
    XCTAssertTrue(a.urls(side).contains { $0.hasSuffix("/added-on-b") })
    XCTAssertEqual(aOffers, 0)
  }
}
