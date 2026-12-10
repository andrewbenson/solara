import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor W5Folder: SyncTransport {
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

private final class W5Peer {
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

  func sync(_ folder: W5Folder) async throws {
    let adapters: [SyncAdapter] = [PrimaryTabRecords.prefix, WindowObjectRecords.prefix].map { prefix in
      PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
        try self.store.dispatch(command, origin: .sync, fromSync: true).result
      }, checkpoint: {}, device: device, prefix: prefix)
    }
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: adapters, clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

final class WindowObjectReviewR5Tests: XCTestCase {
  private func converge(_ peers: [W5Peer], _ folder: W5Folder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      for peer in peers { try await peer.sync(folder) }
    }
  }

  private func setup(_ peers: [W5Peer], _ folder: W5Folder) async throws -> String {
    for peer in peers { _ = try peer.window() }
    _ = try peers[0].open(peers[0].primary, "shared")
    try await converge(peers, folder)
    let side = try peers[0].window()
    _ = try peers[0].open(side, "one")
    _ = try peers[0].open(side, "two")
    try await converge(peers, folder)
    return side
  }

  func testW5LocalNavigationOfAProvisionalCopyIsNotRevertedByTheMoversLateRecords() async throws {
    let a = W5Peer("device-a")
    let b = W5Peer("device-b")
    let c = W5Peer("device-c")
    let folder = W5Folder()
    let side = try await setup([a, b, c], folder)
    let offer = try XCTUnwrap(b.foreignOffers().first?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge([a, b, c], folder)
    let moving = try XCTUnwrap(b.tab("one"))
    try b.run("moveTabsToWindow", [[.string(moving)], .string(b.primary)])
    try await b.sync(folder)
    try await c.sync(folder)
    try await b.sync(folder)
    try a.run("setWindowSync", [.string(side), false])
    try await a.sync(folder)
    try await c.sync(folder)
    let cTab = try XCTUnwrap(c.tab("one"))
    let provisional = c.list?.provisional.sorted() ?? []
    try c.run("updateTab", [.string(cTab), ["url": "https://example.com/cnav", "title": "C nav"]])
    let afterEdit = c.list?.provisional.sorted() ?? []
    try await b.sync(folder)
    try await b.sync(folder)
    try await converge([a, b, c], folder, rounds: 3)
    print("W5 provisional edit: provisional after reissue", provisional, "after C's edit", afterEdit,
      "shared A", a.sharedURLs.sorted(), "B", b.sharedURLs.sorted(), "C", c.sharedURLs.sorted(), "C cnav tabs", c.count("cnav"))
    for peer in [a, b, c] {
      XCTAssertTrue(peer.sharedURLs.contains("https://example.com/cnav"), "\(peer.device): C's own navigation of the reissued tab was reverted by B's late copy")
    }
  }

  func testW5ReopenWhileStoppedThenRejoinMakesNoDuplicate() async throws {
    let a = W5Peer("device-a")
    let b = W5Peer("device-b")
    let folder = W5Folder()
    _ = try await setup([a, b], folder)
    _ = try a.open(a.primary, "p-one")
    _ = try a.open(a.primary, "p-two")
    try await converge([a, b], folder)
    try a.store.dispatch(Command("primaryTabSyncStopped", []), origin: .sync, fromSync: true)
    let cleaned = try a.run("cleanUpTabs", [.string(a.primary), ["inactiveForMs": 0]])
    let afterCleanUp = a.count("p-one") + a.count("p-two") + a.count("shared")
    try a.run("reopenClosed", [.string(a.primary)])
    try a.run("reopenClosed", [.string(a.primary)])
    let afterReopen = a.count("p-one") + a.count("p-two") + a.count("shared")
    try await converge([a, b], folder)
    let counts = ["shared", "p-one", "p-two"].map { a.count($0) }
    let bCounts = ["shared", "p-one", "p-two"].map { b.count($0) }
    print("W5 reopen while stopped: cleaned", cleaned as Any, "after clean-up", afterCleanUp, "after reopen", afterReopen,
      "A counts", counts, "B counts", bCounts, "A shared", a.sharedURLs.sorted())
    XCTAssertEqual(counts, [1, 1, 1], "a tab reopened while sync was stopped comes back twice on rejoin")
    XCTAssertEqual(bCounts, [1, 1, 1])
  }
}
