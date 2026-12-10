import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor W9Folder: SyncTransport {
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

private final class W9Time: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Double = 1_800_000_000_000
  var ms: Double {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
  func days(_ count: Double) { ms += (count * 86_400_000).rounded(.down) }
}

private final class W9Peer {
  let store: Store
  let state = ScopeState()
  let device: String
  let clock: Clock
  let time: W9Time

  init(_ device: String, time: W9Time) {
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

  func sync(_ folder: W9Folder) async throws {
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

final class WindowObjectReviewW9Tests: XCTestCase {
  private func converge(_ peers: [W9Peer], _ folder: W9Folder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      for peer in peers { try await peer.sync(folder) }
    }
  }

  private func setup(_ peers: [W9Peer], _ folder: W9Folder) async throws -> String {
    for peer in peers { _ = try peer.window() }
    _ = try peers[0].open(peers[0].primary, "shared")
    try await converge(peers, folder)
    let side = try peers[0].window()
    _ = try peers[0].open(side, "one")
    _ = try peers[0].open(side, "two")
    try await converge(peers, folder)
    return side
  }

  func testW9ALaptopThatDownloadsAnotherMacsFilesBeforeThePresentersDoesNotEndTheWindow() async throws {
    let time = W9Time()
    let a = W9Peer("device-a", time: time)
    let b = W9Peer("device-b", time: time)
    let laptop = W9Peer("device-l", time: time)
    let folder = W9Folder()
    let side = try await setup([a, b, laptop], folder)
    let offer = try XCTUnwrap(laptop.foreignOffers().first?["id"]?.string)
    var fromA: [String] = []
    for day in 0..<31 {
      time.days(1)
      var before = await folder.ids()
      try await a.sync(folder)
      fromA += await folder.ids().filter { !before.contains($0) }
      _ = try b.open(b.primary, "b-\(day)")
      try await b.sync(folder)
      before = await folder.ids()
      try await a.sync(folder)
      fromA += await folder.ids().filter { !before.contains($0) }
    }
    await folder.hold(fromA)
    try await laptop.sync(folder)
    try await laptop.sync(folder)
    let withdrawnOnLaptop = laptop.list?.records[WindowObjectRecords.key(offer, "withdrawn")] == true
    await folder.release()
    try await converge([a, b, laptop], folder, rounds: 3)
    print("W9 partial download: A files held", fromA.count, "laptop withdrew", withdrawnOnLaptop,
      "A side scratch", a.store.state.isWindowSyncDisabled(side))
    XCTAssertFalse(withdrawnOnLaptop, "the laptop withdrew a window A has open because B's files arrived before A's")
    XCTAssertFalse(a.store.state.isWindowSyncDisabled(side))
  }

  func testW9CloseEverywhereAfterThePresenterAlreadyPublishedAMoveDoesNotLoseTheTab() async throws {
    let time = W9Time()
    let a = W9Peer("device-a", time: time)
    let b = W9Peer("device-b", time: time)
    let folder = W9Folder()
    let side = try await setup([a, b], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge([a, b], folder)
    let moving = try XCTUnwrap(b.tab("one"))
    try b.run("moveTabsToWindow", [[.string(moving)], .string(b.primary)])
    try await b.sync(folder)
    try a.run("closeWindow", [.string(side), "everywhere"])
    try await a.sync(folder)
    try await b.sync(folder)
    try await converge([a, b], folder)
    let archived = b.store.state.closedTabs.contains { $0.tab.url.hasSuffix("/one") } ||
      b.store.state.closedWindows.contains { $0.tabs.contains { $0.snapshot.url.hasSuffix("/one") } }
    print("W9 published move vs close: B one", b.count("one"), "archived on B", archived)
    XCTAssertTrue(b.count("one") == 1 || archived, "a tab B had moved and synced before A's Close Everywhere vanished from B with no Recently Closed entry")
  }

  func testW9AgingSurvivesAStateRoundTrip() async throws {
    let time = W9Time()
    let a = W9Peer("device-a", time: time)
    let b = W9Peer("device-b", time: time)
    let folder = W9Folder()
    _ = try await setup([a, b], folder)
    time.days(2)
    try await converge([a, b], folder)
    let list = try XCTUnwrap(b.list)
    let copy = try PrimaryTabState(json: list.json)
    print("W9 aging:", list.aging)
    XCTAssertFalse(list.aging.isEmpty)
    XCTAssertEqual(copy.aging, list.aging)
  }
}
