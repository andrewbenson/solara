import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor W7Folder: SyncTransport {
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

private final class W7Time: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Double = 1_800_000_000_000
  var ms: Double {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
  func days(_ count: Double) { ms += (count * 86_400_000).rounded(.down) }
}

private final class W7Peer {
  let store: Store
  let state = ScopeState()
  let device: String
  let clock: Clock
  let time: W7Time

  init(_ device: String, time: W7Time) {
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

  func sync(_ folder: W7Folder) async throws {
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

final class WindowObjectReviewW7Tests: XCTestCase {
  private func converge(_ peers: [W7Peer], _ folder: W7Folder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      for peer in peers { try await peer.sync(folder) }
    }
  }

  private func setup(_ peers: [W7Peer], _ folder: W7Folder) async throws -> String {
    for peer in peers { _ = try peer.window() }
    _ = try peers[0].open(peers[0].primary, "shared")
    try await converge(peers, folder)
    let side = try peers[0].window()
    _ = try peers[0].open(side, "one")
    _ = try peers[0].open(side, "two")
    try await converge(peers, folder)
    return side
  }

  private func offerIDs(_ peer: W7Peer) throws -> [String] { try peer.offers().compactMap { $0["id"]?.string } }

  func testW7ALaptopBackAfterAMonthWithUndownloadedFilesDoesNotEndAWindowOpenElsewhere() async throws {
    let time = W7Time()
    let a = W7Peer("device-a", time: time)
    let laptop = W7Peer("device-l", time: time)
    let folder = W7Folder()
    let side = try await setup([a, laptop], folder)
    let offer = try XCTUnwrap(laptop.foreignOffers().first?["id"]?.string)
    let before = await folder.ids()
    for _ in 0..<31 {
      time.days(1)
      try await a.sync(folder)
    }
    let whileAway = await folder.ids().filter { !before.contains($0) }
    await folder.hold(whileAway)
    try await laptop.sync(folder)
    await folder.release()
    try await converge([a, laptop], folder, rounds: 3)
    print("W7 returning laptop: files while away", whileAway.count, "A side scratch", a.store.state.isWindowSyncDisabled(side),
      "withdrawn", a.list?.records[WindowObjectRecords.key(offer, "withdrawn")] as Any, "laptop offers", try offerIDs(laptop))
    XCTAssertNotEqual(a.list?.records[WindowObjectRecords.key(offer, "withdrawn")], true,
      "a laptop that hadn't downloaded the month's files yet withdrew a window A has open")
    XCTAssertFalse(a.store.state.isWindowSyncDisabled(side))
  }

  func testW7AMacWhoseClockRunsAMonthAheadDoesNotEndWindowsOpenElsewhere() async throws {
    let time = W7Time()
    let skewed = W7Time()
    let a = W7Peer("device-a", time: time)
    let b = W7Peer("device-b", time: time)
    let c = W7Peer("device-c", time: skewed)
    let folder = W7Folder()
    let side = try await setup([a, b, c], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge([a, b, c], folder)
    skewed.ms = time.ms
    skewed.days(31)
    try await converge([a, b, c], folder, rounds: 3)
    print("W7 skewed clock: withdrawn", a.list?.records[WindowObjectRecords.key(offer, "withdrawn")] as Any,
      "A side scratch", a.store.state.isWindowSyncDisabled(side), "B offers", try b.foreignOffers().count)
    XCTAssertNotEqual(a.list?.records[WindowObjectRecords.key(offer, "withdrawn")], true,
      "one Mac with a clock a month ahead ended a window open on two other Macs")
  }

  func testW7CloseEverywhereRacingAMoveIntoThePrimaryKeepsOrArchivesTheMovedTab() async throws {
    let time = W7Time()
    let a = W7Peer("device-a", time: time)
    let b = W7Peer("device-b", time: time)
    let folder = W7Folder()
    let side = try await setup([a, b], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge([a, b], folder)
    let moving = try XCTUnwrap(b.tab("one"))
    try b.run("moveTabsToWindow", [[.string(moving)], .string(b.primary)])
    try a.run("closeWindow", [.string(side), "everywhere"])
    try await a.sync(folder)
    try await b.sync(folder)
    try await converge([a, b], folder)
    let archived = b.store.state.closedTabs.contains { $0.tab.url.hasSuffix("/one") } ||
      b.store.state.closedWindows.contains { $0.tabs.contains { $0.snapshot.url.hasSuffix("/one") } }
    print("W7 close vs move: B one", b.count("one"), "archived on B", archived, "B primary", b.urls(b.primary))
    XCTAssertTrue(b.count("one") == 1 || archived, "the tab B had just moved into its primary vanished without a Recently Closed entry")
  }

  func testW7TwoPresentersStayQuietAfterTheDailyRefresh() async throws {
    let time = W7Time()
    let a = W7Peer("device-a", time: time)
    let b = W7Peer("device-b", time: time)
    let folder = W7Folder()
    _ = try await setup([a, b], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge([a, b], folder, rounds: 3)
    var perDay: [Int] = []
    var quiet: [Int] = []
    for _ in 0..<5 {
      time.days(1)
      let start = await folder.ids().count
      try await converge([a, b], folder, rounds: 2)
      let mid = await folder.ids().count
      try await converge([a, b], folder, rounds: 4)
      let end = await folder.ids().count
      perDay.append(mid - start)
      quiet.append(end - mid)
    }
    print("W7 quiet: files per day", perDay, "files in later same-day cycles", quiet)
    XCTAssertEqual(quiet, [0, 0, 0, 0, 0], "two presenting Macs keep rewriting info after the daily refresh")
    XCTAssertTrue(perDay.allSatisfy { $0 <= 2 }, "the daily refresh wrote more than one batch per Mac")
  }
}
