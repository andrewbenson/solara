import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor R3Folder: SyncTransport {
  private var files: [(String, String)] = []
  private var nextID = 0

  var count: Int { files.count }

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

private final class R3Peer {
  let store = Store()
  let state = ScopeState()
  let device: String
  let clock: Clock

  init(_ device: String) {
    self.device = device
    clock = Clock(device: device, now: { 1_800_000_000_000 })
    state.joined = true
  }

  var window: String { store.state.primaryWindow("default") ?? store.state.windowOrder.first! }

  var entries: [PrimaryTabRecords.Entry] {
    let records = store.state.primaryTabs["default"]?.records ?? [:]
    return PrimaryTabRecords.primary(records.map { ($0.key, $0.value) })
  }

  func open(_ suffix: String) throws -> String {
    try XCTUnwrap(store.dispatch(Command("newTab", [.string(window), ["url": .string("https://example.com/\(suffix)")]])).result?.string)
  }

  func localID(_ id: String) throws -> String { try XCTUnwrap(store.state.primaryTabs["default"]?.bindings[id]) }

  func sync(_ folder: R3Folder) async throws {
    let adapter = PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
      try self.store.dispatch(command, origin: .sync, fromSync: true).result
    }, checkpoint: {})
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: [adapter], clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

final class PrimaryReviewR3Tests: XCTestCase {
  private func pair() throws -> (R3Peer, R3Peer, R3Folder) {
    let a = R3Peer("a")
    let b = R3Peer("b")
    for peer in [a, b] { try peer.store.dispatch(Command("createWindow")) }
    return (a, b, R3Folder())
  }

  func testR3UnloadedRemoteTabShowsTheNewDestinationAndTitle() async throws {
    let (a, b, folder) = try pair()
    let tab = try a.open("first")
    try a.store.dispatch(Command("updateTab", [.string(tab), ["title": "First"]]))
    try await a.sync(folder)
    try await b.sync(folder)
    let remote = try b.localID(XCTUnwrap(a.entries.first?.id))
    print("R3 before: B tab", b.store.state.tabs[remote].map { ($0.url, $0.title, $0.unloaded as Any) } as Any)
    try a.store.dispatch(Command("updateTab", [.string(tab), ["url": "https://example.com/second", "title": "Second"]]))
    try await a.sync(folder)
    try await b.sync(folder)
    let shown = b.store.state.tabs[remote]
    print("R3 unloaded: B record", b.entries.map { ($0.url, $0.title) }, "B tab", shown.map { ($0.url, $0.title, $0.unloaded as Any) } as Any,
      "deferred", b.store.state.primaryTabs["default"]?.deferredPages as Any)
    XCTAssertEqual(shown?.url, "https://example.com/second", "an unloaded, inactive remote tab keeps showing the old page in B's sidebar")
    XCTAssertEqual(shown?.title, "Second")
  }

  func testR3RetitlingPublishesOncePerCycleAndQuietCyclesPublishNothing() async throws {
    let (a, b, folder) = try pair()
    let tab = try a.open("ticker")
    try a.store.dispatch(Command("updateTab", [.string(tab), ["title": "0"]]))
    try await a.sync(folder)
    try await b.sync(folder)
    let settled = await folder.count
    try await a.sync(folder)
    try await b.sync(folder)
    let quiet = await folder.count
    for n in 1...20 { try a.store.dispatch(Command("updateTab", [.string(tab), ["title": .string("\(n)")]])) }
    try await a.sync(folder)
    let afterTicks = await folder.count
    try await b.sync(folder)
    try await a.sync(folder)
    try await b.sync(folder)
    let echo = await folder.count
    print("R3 files: settled", settled, "quiet", quiet, "after 20 titles", afterTicks, "after both sync again", echo, "B title", b.entries.first?.title as Any)
    XCTAssertEqual(quiet, settled)
    XCTAssertEqual(afterTicks, quiet + 1)
    XCTAssertEqual(echo, afterTicks, "a received title echoed back as a publication")
  }

  func testR3RedirectOnTheOtherMacPublishesOnceAndDoesNotLoop() async throws {
    let (a, b, folder) = try pair()
    let tab = try a.open("start")
    try await a.sync(folder)
    try await b.sync(folder)
    let remote = try b.localID(XCTUnwrap(a.entries.first?.id))
    try b.store.dispatch(Command("activate", [.string(remote)]))
    try b.store.dispatch(Command("updateTab", [.string(remote), ["url": "https://example.com/start/", "title": "Start"]]))
    try a.store.dispatch(Command("updateTab", [.string(tab), ["url": "https://example.com/start", "title": "Start"]]))
    var counts: [Int] = []
    for _ in 0..<4 {
      try await b.sync(folder)
      try await a.sync(folder)
      counts.append(await folder.count)
    }
    print("R3 redirect: files per round", counts, "A record", a.entries.map(\.url), "B record", b.entries.map(\.url),
      "A tab", a.store.state.tabs[tab]?.url as Any, "B tab", b.store.state.tabs[remote]?.url as Any)
    XCTAssertEqual(counts[2], counts[3], "the canonicalized URL keeps bouncing between the Macs")
    XCTAssertEqual(a.entries, b.entries)
  }

  func testR3StaleBackgroundCommitDoesNotOverwriteANewerRemoteDestination() async throws {
    let (a, b, folder) = try pair()
    let tab = try a.open("one")
    try await a.sync(folder)
    try await b.sync(folder)
    let remote = try b.localID(XCTUnwrap(a.entries.first?.id))
    try b.store.dispatch(Command("activate", [.string(remote)]))
    try b.store.dispatch(Command("updateTab", [.string(remote), ["url": "https://example.com/one", "title": "One"]]))
    try a.store.dispatch(Command("updateTab", [.string(tab), ["url": "https://example.com/two", "title": "Two"]]))
    try await a.sync(folder)
    try await b.sync(folder)
    try b.store.dispatch(Command("updateTab", [.string(remote), ["title": "One (1)"]]))
    try await b.sync(folder)
    try await a.sync(folder)
    print("R3 stale: A record", a.entries.map { ($0.url, $0.title) }, "B record", b.entries.map { ($0.url, $0.title) })
    XCTAssertEqual(a.entries.first?.url, "https://example.com/two")
    XCTAssertNotEqual(a.entries.first?.title, "One (1)", "B's title for its old page landed on A's newer destination")
  }
}
