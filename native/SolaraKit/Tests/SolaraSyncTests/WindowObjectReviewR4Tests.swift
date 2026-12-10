import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor W4Folder: SyncTransport {
  private var files: [(String, String)] = []
  private var nextID = 0

  func read(_ scope: String, _ known: [String]) -> Listing {
    Listing(files: files.filter { !known.contains($0.0) && !held.contains($0.0) }, pending: files.map(\.0).filter { held.contains($0) },
      damaged: [], present: files.map(\.0).filter { !held.contains($0) })
  }

  func write(_ scope: String, _ payload: String) -> String {
    let id = "file-\(nextID)"
    nextID += 1
    files.append((id, payload))
    return id
  }

  func remove(_ scope: String, _ ids: [String]) { files.removeAll { ids.contains($0.0) } }

  private var held: Set<String> = []
  func ids() -> [String] { files.map(\.0) }
  func hold(_ ids: [String]) { held.formUnion(ids) }
  func release() { held = [] }
}

private final class W4Peer {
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

  func sync(_ folder: W4Folder) async throws {
    let adapters: [SyncAdapter] = [PrimaryTabRecords.prefix, WindowObjectRecords.prefix].map { prefix in
      PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
        try self.store.dispatch(command, origin: .sync, fromSync: true).result
      }, checkpoint: {}, device: device, prefix: prefix)
    }
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: adapters, clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

final class WindowObjectReviewR4Tests: XCTestCase {
  private func converge(_ peers: [W4Peer], _ folder: W4Folder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      for peer in peers { try await peer.sync(folder) }
    }
  }

  private func setup(_ peers: [W4Peer], _ folder: W4Folder) async throws -> String {
    for peer in peers { _ = try peer.window() }
    _ = try peers[0].open(peers[0].primary, "shared")
    try await converge(peers, folder)
    let side = try peers[0].window()
    _ = try peers[0].open(side, "one")
    _ = try peers[0].open(side, "two")
    try await converge(peers, folder)
    return side
  }

  private func pages(_ peer: W4Peer) -> [String] {
    let records = peer.list?.records ?? [:]
    return PrimaryTabRecords.primary(records.map { ($0.key, $0.value) }).map(\.url).sorted()
  }

  func testW4ReissueWhenTheWithdrawalArrivesAfterTheReissuedRecordsLeavesOneCopy() async throws {
    let a = W4Peer("device-a")
    let b = W4Peer("device-b")
    let c = W4Peer("device-c")
    let folder = W4Folder()
    let side = try await setup([a, b, c], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge([a, b, c], folder)
    let moving = try XCTUnwrap(b.tab("one"))
    try b.run("moveTabsToWindow", [[.string(moving)], .string(b.primary)])
    try await b.sync(folder)
    try await c.sync(folder)
    try a.run("setWindowSync", [.string(side), false])
    let before = await folder.ids()
    try await a.sync(folder)
    let withdrawal = await folder.ids().filter { !before.contains($0) }
    try await b.sync(folder)
    await folder.hold(withdrawal)
    try await c.sync(folder)
    let early = c.count("one")
    await folder.release()
    try await converge([a, b, c], folder, rounds: 3)
    let counts = [a, b, c].map { peer in peer.sharedURLs.filter { $0.hasSuffix("/one") }.count }
    print("W4 late withdrawal: C tabs while held", early, "shared /one A B C", counts, "C tabs", c.count("one"), "B tabs", b.count("one"))
    XCTAssertEqual(counts, [1, 1, 1], "a Mac that projected the reissued identity before the withdrawal reached it ends with two shared copies")
    XCTAssertEqual(c.count("one"), 1, "the tab C projected for the reissued identity is left behind when C reissues its own copy onto it")
  }

  func testW4PassiveMacReissueDoesNotOverwriteTheMoversNewerPage() async throws {
    let a = W4Peer("device-a")
    let b = W4Peer("device-b")
    let c = W4Peer("device-c")
    let folder = W4Folder()
    let side = try await setup([a, b, c], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge([a, b, c], folder)
    let moving = try XCTUnwrap(b.tab("one"))
    try b.run("moveTabsToWindow", [[.string(moving)], .string(b.primary)])
    try await b.sync(folder)
    try await c.sync(folder)
    try b.run("updateTab", [.string(moving), ["url": "https://example.com/newer", "title": "Newer"]])
    try a.run("setWindowSync", [.string(side), false])
    try await a.sync(folder)
    try await b.sync(folder)
    try await c.sync(folder)
    try await converge([a, b, c], folder, rounds: 3)
    print("W4 passive reissue: A", pages(a), "B", pages(b), "C", pages(c), "B newer tabs", b.count("newer"), "B one tabs", b.count("one"))
    for peer in [a, b, c] {
      XCTAssertTrue(peer.sharedURLs.contains("https://example.com/newer"), "\(peer.device): a passive Mac's reissue overwrote the page B navigated to")
      XCTAssertFalse(peer.sharedURLs.contains("https://example.com/one"))
    }
  }

  func testW4RejoinAfterStopSyncDoesNotPublishCleanUpCloses() async throws {
    let a = W4Peer("device-a")
    let b = W4Peer("device-b")
    let folder = W4Folder()
    let side = try await setup([a, b], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge([a, b], folder)
    try a.store.dispatch(Command("primaryTabSyncStopped", []), origin: .sync, fromSync: true)
    let cleaned = try a.run("cleanUpTabs", [.string(side), ["inactiveForMs": 0]])
    try await converge([a, b], folder)
    print("W4 rejoin: cleaned", cleaned as Any, "A tabs", a.count("one") + a.count("two"), "B tabs", b.count("one") + b.count("two"),
      "A stopped", a.list?.syncStopped as Any)
    XCTAssertEqual(b.count("one") + b.count("two"), 2, "tabs clean-up closed while sync was off are closed on the other Mac when sync resumes")
  }

  func testW4ReopenAfterTheOtherMacNavigatedShowsTheNewerPageWithoutRevert() async throws {
    let a = W4Peer("device-a")
    let b = W4Peer("device-b")
    let folder = W4Folder()
    _ = try await setup([a, b], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer)])
    let group = try XCTUnwrap(b.list?.objects[offer]?.group)
    try await converge([a, b], folder)
    try b.run("closeGroup", [.string(group)])
    try await converge([a, b], folder)
    try a.run("updateTab", [.string(try XCTUnwrap(a.tab("one"))), ["url": "https://example.com/moved", "title": "Moved"]])
    try a.run("updateTab", [.string(try XCTUnwrap(a.tab("two"))), ["url": "https://example.com/moved2", "title": "Moved 2"]])
    try await converge([a, b], folder)
    try b.run("reopenClosed", [.string(b.primary)])
    let active = b.store.state.activeTabId(b.primary)
    let activeURL = active.flatMap { b.store.state.tabs[$0]?.url } ?? ""
    for id in b.store.state.tabs.values.filter({ $0.url.hasSuffix("/moved") || $0.url.hasSuffix("/moved2") || $0.url.hasSuffix("/one") || $0.url.hasSuffix("/two") }).map(\.id) {
      try b.run("updateTab", [.string(id), ["url": .string(b.store.state.tabs[id]!.url)]])
    }
    try await converge([a, b], folder)
    print("W4 reopen refresh: B active", activeURL, "B one", b.count("one"), "two", b.count("two"), "moved", b.count("moved"), "moved2", b.count("moved2"),
      "A shared", pages(a))
    XCTAssertFalse(pages(a).contains("https://example.com/one"), "a reopened tab's load published the page A had left")
    XCTAssertFalse(pages(a).contains("https://example.com/two"), "a reopened tab's load published the page A had left")
  }
}
