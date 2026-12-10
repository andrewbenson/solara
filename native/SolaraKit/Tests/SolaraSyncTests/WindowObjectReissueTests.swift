import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor ReissueFolder: SyncTransport {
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

private final class ReissuePeer {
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

  func open(_ window: String, _ suffix: String) throws {
    _ = try run("newTab", [.string(window), ["url": .string("https://example.com/\(suffix)")]])
  }

  func tab(_ suffix: String) -> String? { store.state.tabs.values.first { $0.url.hasSuffix("/\(suffix)") }?.id }
  func count(_ suffix: String) -> Int { store.state.tabs.values.filter { $0.url.hasSuffix("/\(suffix)") }.count }

  func sync(_ folder: ReissueFolder) async throws {
    let adapters: [SyncAdapter] = [PrimaryTabRecords.prefix, WindowObjectRecords.prefix].map { prefix in
      PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
        try self.store.dispatch(command, origin: .sync, fromSync: true).result
      }, checkpoint: {}, device: device, prefix: prefix)
    }
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: adapters, clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

final class WindowObjectReissueTests: XCTestCase {
  private func converge(_ peers: [ReissuePeer], _ folder: ReissueFolder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      for peer in peers { try await peer.sync(folder) }
    }
  }

  private func shared(_ peer: ReissuePeer, _ suffix: String) -> Int {
    PrimaryTabRecords.primary((peer.list?.records ?? [:]).map { ($0.key, $0.value) }).filter { $0.url.hasSuffix("/\(suffix)") }.count
  }

  func testAReissuedTabClosedBeforeTheWithdrawalArrivesClosesInsteadOfRebinding() async throws {
    let a = ReissuePeer("device-a")
    let b = ReissuePeer("device-b")
    let c = ReissuePeer("device-c")
    let folder = ReissueFolder()
    for peer in [a, b, c] { _ = try peer.window() }
    try a.open(a.primary, "shared")
    try await converge([a, b, c], folder)
    let side = try a.window()
    try a.open(side, "one")
    try a.open(side, "two")
    try await converge([a, b, c], folder)
    let offer = try XCTUnwrap(b.run("windowOffers", ["default"])?.array?.first { $0["origin"]?.string != b.device }?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge([a, b, c], folder)
    let moving = try XCTUnwrap(b.tab("one"))
    try b.run("moveTabsToWindow", [[.string(moving)], .string(b.primary)])
    try await b.sync(folder)
    try await c.sync(folder)
    XCTAssertEqual(c.count("one"), 1)
    try a.run("setWindowSync", [.string(side), false])
    try await a.sync(folder)
    try await b.sync(folder)
    let fresh = try XCTUnwrap(b.list?.bindings.first { $0.value == moving }?.key)
    try b.run("closeTabs", [[.string(moving)]])
    try await b.sync(folder)
    XCTAssertEqual(b.list?.records[PrimaryTabRecords.key(fresh, "closed")], true)
    try await c.sync(folder)
    XCTAssertNil(c.list?.bindings[fresh], "C bound its tab to an identity B had already closed")
    XCTAssertEqual(c.count("one"), 0, "C kept the tab B closed under its reissued identity")
    try await converge([a, b, c], folder, rounds: 3)
    XCTAssertEqual([a, b, c].map { shared($0, "one") }, [0, 0, 0])
    XCTAssertEqual(c.count("one"), 0)
  }
}
