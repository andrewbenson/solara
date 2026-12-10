import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor W3Folder: SyncTransport {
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

private final class W3Peer {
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

  func window() throws -> String { try XCTUnwrap(run("createWindow")?.string) }

  func open(_ window: String, _ suffix: String) throws -> String {
    try XCTUnwrap(run("newTab", [.string(window), ["url": .string("https://example.com/\(suffix)")]])?.string)
  }

  func foreignOffers() throws -> [JSONValue] {
    try XCTUnwrap(run("windowOffers", ["default"])?.array).filter { $0["origin"]?.string != device }
  }

  func tab(_ suffix: String) -> String? { store.state.tabs.values.first { $0.url.hasSuffix("/\(suffix)") }?.id }
  func count(_ suffix: String) -> Int { store.state.tabs.values.filter { $0.url.hasSuffix("/\(suffix)") }.count }

  var sharedURLs: [String] {
    PrimaryTabRecords.primary((list?.records ?? [:]).map { ($0.key, $0.value) }).map(\.url)
  }

  func sync(_ folder: W3Folder) async throws {
    let adapters: [SyncAdapter] = [PrimaryTabRecords.prefix, WindowObjectRecords.prefix].map { prefix in
      PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
        try self.store.dispatch(command, origin: .sync, fromSync: true).result
      }, checkpoint: {}, device: device, prefix: prefix)
    }
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: adapters, clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

final class WindowObjectReviewR3Tests: XCTestCase {
  private func converge(_ peers: [W3Peer], _ folder: W3Folder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      for peer in peers { try await peer.sync(folder) }
    }
  }

  private func setup(_ peers: [W3Peer], _ folder: W3Folder) async throws -> String {
    for peer in peers { _ = try peer.window() }
    _ = try peers[0].open(peers[0].primary, "shared")
    try await converge(peers, folder)
    let side = try peers[0].window()
    _ = try peers[0].open(side, "one")
    _ = try peers[0].open(side, "two")
    try await converge(peers, folder)
    return side
  }

  func testW3ReopenedLinkedGroupDoesNotRevertTheOwnersNewerPage() async throws {
    let a = W3Peer("device-a")
    let b = W3Peer("device-b")
    let folder = W3Folder()
    _ = try await setup([a, b], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer)])
    let group = try XCTUnwrap(b.list?.objects[offer]?.group)
    try await converge([a, b], folder)
    try b.run("closeGroup", [.string(group)])
    try await converge([a, b], folder)
    let ownersTab = try XCTUnwrap(a.tab("one"))
    try a.run("updateTab", [.string(ownersTab), ["url": "https://example.com/moved", "title": "Moved"]])
    try await converge([a, b], folder)
    try b.run("reopenClosed", [.string(b.primary)])
    let reattached = b.list?.objects[offer] != nil
    let restored = try XCTUnwrap(b.tab("one") ?? b.tab("moved"))
    let shownOnB = b.store.state.tabs[restored]?.url ?? ""
    try await converge([a, b], folder)
    let shownAfterSync = b.store.state.tabs[restored]?.url ?? ""
    let identity = b.list?.bindings.first { $0.value == restored }?.key ?? ""
    let recordBefore = b.list?.records[PrimaryTabRecords.key(identity, "page")]?["u"]?.string ?? ""
    try b.run("updateTab", [.string(restored), ["url": .string(shownOnB)]])
    let authored = b.list?.authored.contains(PrimaryTabRecords.key(identity, "page")) ?? false
    let recordAfterCommit = b.list?.records[PrimaryTabRecords.key(identity, "page")]?["u"]?.string ?? ""
    try await converge([a, b], folder)
    print("W3 reopen stale: reattached", reattached, "B shows", shownOnB, "after sync", shownAfterSync, "record", recordBefore,
      "after B commit", recordAfterCommit, "authored", authored, "A one", a.count("one"), "A moved", a.count("moved"),
      "A record", a.list?.records[PrimaryTabRecords.key(identity, "page")]?["u"]?.string ?? "", "A deferred", a.list?.deferredPages.contains(identity) ?? false)
    XCTAssertTrue(reattached)
    XCTAssertEqual(a.list?.records[PrimaryTabRecords.key(identity, "page")]?["u"]?.string, "https://example.com/moved",
      "B's load of the reopened tab overwrote A's newer page in the shared record")
    XCTAssertTrue(shownAfterSync.hasSuffix("/moved"), "the reattached tab on B keeps the old page while its shared record has A's newer one")
    XCTAssertEqual(a.count("moved"), 1, "loading the reopened tab on B put back the page A had already navigated away from")
  }

  func testW3WithdrawalRaceOnThreeMacsKeepsOneSharedCopy() async throws {
    let a = W3Peer("device-a")
    let b = W3Peer("device-b")
    let c = W3Peer("device-c")
    let folder = W3Folder()
    let side = try await setup([a, b, c], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge([a, b, c], folder)
    let moving = try XCTUnwrap(b.tab("one"))
    try b.run("moveTabsToWindow", [[.string(moving)], .string(b.primary)])
    try await b.sync(folder)
    try await c.sync(folder)
    let cBound = c.count("one")
    try a.run("setWindowSync", [.string(side), false])
    try await converge([a, b, c], folder, rounds: 3)
    let counts = [a, b, c].map { peer in peer.sharedURLs.filter { $0.hasSuffix("/one") }.count }
    print("W3 three-mac race: C had one before", cBound, "shared /one counts A B C", counts, "C tabs", c.count("one"), "B tabs", b.count("one"))
    XCTAssertEqual(counts, [1, 1, 1], "each Mac that held the moved tab reissued it under its own new identity")
    XCTAssertEqual(c.count("one"), 1)
  }

  func testW3ReopeningAGroupWhoseTabMovedToThePrimaryMakesNoSecondCopy() async throws {
    let a = W3Peer("device-a")
    let b = W3Peer("device-b")
    let folder = W3Folder()
    _ = try await setup([a, b], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer)])
    let group = try XCTUnwrap(b.list?.objects[offer]?.group)
    try await converge([a, b], folder)
    try b.run("closeGroup", [.string(group)])
    try await converge([a, b], folder)
    let ownersTab = try XCTUnwrap(a.tab("one"))
    try a.run("moveTabsToWindow", [[.string(ownersTab)], .string(a.primary)])
    try await converge([a, b], folder)
    let before = b.count("one")
    try b.run("reopenClosed", [.string(b.primary)])
    try await converge([a, b], folder)
    print("W3 reopen after move: B one before reopen", before, "after", b.count("one"), "B shared", b.sharedURLs)
    XCTAssertEqual(b.count("one"), 1, "the reopened group brought back a local copy of a tab B already shows in its primary")
  }

  func testW3CleanUpStillClosesInactiveUnsyncedTabs() async throws {
    let a = W3Peer("device-a")
    let b = W3Peer("device-b")
    let folder = W3Folder()
    let side = try await setup([a, b], folder)
    let scratch = try a.window()
    try a.run("setWindowSync", [.string(scratch), false])
    _ = try a.open(scratch, "scratch-one")
    _ = try a.open(scratch, "scratch-two")
    try await converge([a, b], folder)
    let cleanedScratch = try a.run("cleanUpTabs", [.string(scratch), ["inactiveForMs": 0]])
    let cleanedSide = try a.run("cleanUpTabs", [.string(side), ["inactiveForMs": 0]])
    try await converge([a, b], folder)
    print("W3 cleanup: scratch", cleanedScratch as Any, "side", cleanedSide as Any, "scratch tabs", a.count("scratch-one") + a.count("scratch-two"),
      "side tabs", a.count("one") + a.count("two"), "B one", b.count("one"))
    XCTAssertEqual(a.count("one") + a.count("two"), 2)
    XCTAssertLessThan(a.count("scratch-one") + a.count("scratch-two"), 2, "clean-up no longer closes inactive tabs in a window that isn't synced")
  }
}
