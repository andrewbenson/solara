import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor W8Folder: SyncTransport {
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

private final class W8Time: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Double = 1_800_000_000_000
  var ms: Double {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
  func days(_ count: Double) { ms += (count * 86_400_000).rounded(.down) }
}

private final class W8Peer {
  let store: Store
  let state = ScopeState()
  let device: String
  let clock: Clock
  let time: W8Time

  init(_ device: String, time: W8Time) {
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

  func sync(_ folder: W8Folder) async throws {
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

final class WindowObjectReviewW8Tests: XCTestCase {
  private func converge(_ peers: [W8Peer], _ folder: W8Folder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      for peer in peers { try await peer.sync(folder) }
    }
  }

  private func setup(_ peers: [W8Peer], _ folder: W8Folder) async throws -> String {
    for peer in peers { _ = try peer.window() }
    _ = try peers[0].open(peers[0].primary, "shared")
    try await converge(peers, folder)
    let side = try peers[0].window()
    _ = try peers[0].open(side, "one")
    _ = try peers[0].open(side, "two")
    try await converge(peers, folder)
    return side
  }

  func testW8ARemoteCloseOfAPrimaryTabStillWinsOverAConcurrentReorder() async throws {
    let time = W8Time()
    let a = W8Peer("device-a", time: time)
    let b = W8Peer("device-b", time: time)
    let folder = W8Folder()
    for peer in [a, b] { _ = try peer.window() }
    _ = try a.open(a.primary, "p-one")
    _ = try a.open(a.primary, "p-two")
    _ = try a.open(a.primary, "p-three")
    try await converge([a, b], folder)
    let onB = try XCTUnwrap(b.tab("p-one"))
    try b.run("moveTab", [.string(onB), 2])
    let authored = b.list?.authored.contains { $0.hasSuffix(":place") } ?? false
    try a.run("closeTab", [.string(try XCTUnwrap(a.tab("p-one")))])
    try await a.sync(folder)
    try await b.sync(folder)
    try await converge([a, b], folder)
    print("W8 close vs reorder: B authored place", authored, "A p-one", a.count("p-one"), "B p-one", b.count("p-one"), "A shared", a.sharedURLs.sorted())
    XCTAssertEqual(a.count("p-one"), 0, "a tab A closed came back because B had reordered it")
    XCTAssertEqual(b.count("p-one"), 0)
  }

  func testW8APresenterWhoseClockIsAMonthBehindKeepsItsOffer() async throws {
    let time = W8Time()
    let slow = W8Time()
    slow.ms = time.ms
    slow.days(-31)
    let s = W8Peer("device-s", time: slow)
    let a = W8Peer("device-a", time: time)
    let c = W8Peer("device-c", time: time)
    let folder = W8Folder()
    let side = try await setup([s, a, c], folder)
    for _ in 0..<3 {
      time.days(1)
      slow.days(1)
      _ = try c.open(c.primary, "c-\(Int(time.ms))")
      try await converge([s, a, c], folder)
    }
    let offer = try XCTUnwrap(s.list?.records.keys.first { $0.hasPrefix(WindowObjectRecords.prefix) && $0.hasSuffix(":info") }.flatMap(WindowObjectRecords.recordIdentity))
    print("W8 slow presenter: A sees offers", try a.foreignOffers().count, "C sees", try c.foreignOffers().count, "withdrawn", s.list?.records[WindowObjectRecords.key(offer, "withdrawn")] as Any,
      "S side scratch", s.store.state.isWindowSyncDisabled(side))
    XCTAssertNotEqual(s.list?.records[WindowObjectRecords.key(offer, "withdrawn")], true,
      "a window open and syncing on a Mac whose clock is a month behind was expired by the others")
    XCTAssertEqual(try a.foreignOffers().count, 1, "the other Macs never see the slow Mac's offer")
  }

  func testW8CloseEverywhereVersusAnUnpublishedMoveOnThreeMacsLeavesOneCopy() async throws {
    let time = W8Time()
    let a = W8Peer("device-a", time: time)
    let b = W8Peer("device-b", time: time)
    let c = W8Peer("device-c", time: time)
    let folder = W8Folder()
    let side = try await setup([a, b, c], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try c.run("openSyncedWindow", [.string(c.primary), .string(offer), true])
    try await converge([a, b, c], folder)
    let moving = try XCTUnwrap(b.tab("one"))
    try b.run("moveTabsToWindow", [[.string(moving)], .string(b.primary)])
    try a.run("closeWindow", [.string(side), "everywhere"])
    try await a.sync(folder)
    try await c.sync(folder)
    try await b.sync(folder)
    try await converge([a, b, c], folder, rounds: 3)
    let shared = [a, b, c].map { peer in peer.sharedURLs.filter { $0.hasSuffix("/one") }.count }
    let tabs = [a, b, c].map { $0.count("one") }
    print("W8 close vs move 3 Macs: shared /one", shared, "tabs", tabs, "C archived",
      c.store.state.closedWindows.contains { $0.tabs.contains { $0.snapshot.url.hasSuffix("/one") } })
    XCTAssertEqual(shared, [1, 1, 1])
    XCTAssertEqual(tabs, [1, 1, 1], "the moved tab is missing or doubled on some Mac")
  }

  func testW8AnObjectCloseDoesNotArchiveUnrelatedRemotePrimaryCloses() async throws {
    let time = W8Time()
    let a = W8Peer("device-a", time: time)
    let b = W8Peer("device-b", time: time)
    let folder = W8Folder()
    let side = try await setup([a, b], folder)
    _ = try a.open(a.primary, "p-other")
    try await converge([a, b], folder)
    try a.run("closeTab", [.string(try XCTUnwrap(a.tab("p-other")))])
    try a.run("closeWindow", [.string(side), "everywhere"])
    try await converge([a, b], folder)
    let archived = b.store.state.closedTabs.contains { $0.tab.url.hasSuffix("/p-other") }
    print("W8 unrelated archive: B p-other", b.count("p-other"), "archived on B", archived)
    XCTAssertEqual(b.count("p-other"), 0)
    XCTAssertFalse(archived, "a plain remote close in the same batch as Close Everywhere went to B's Recently Closed")
  }
}
