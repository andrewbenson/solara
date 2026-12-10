import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor RaceFolder: SyncTransport {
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

private final class RacePeer {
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

  func open(_ window: String, _ suffix: String) throws {
    _ = try run("newTab", [.string(window), ["url": .string("https://example.com/\(suffix)")]])
  }

  func sharedPrimary() -> [PrimaryTabRecords.Entry] {
    PrimaryTabRecords.primary((list?.records ?? [:]).map { ($0.key, $0.value) })
  }

  func sync(_ folder: RaceFolder) async throws {
    let adapters: [SyncAdapter] = [PrimaryTabRecords.prefix, WindowObjectRecords.prefix].map { prefix in
      PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
        try self.store.dispatch(command, origin: .sync, fromSync: true).result
      }, checkpoint: {}, device: device, prefix: prefix)
    }
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: adapters, clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

final class WindowObjectWithdrawalRaceTests: XCTestCase {
  private func converge(_ a: RacePeer, _ b: RacePeer, _ folder: RaceFolder, rounds: Int) async throws {
    for _ in 0..<rounds {
      try await a.sync(folder)
      try await b.sync(folder)
    }
  }

  func testWithdrawalRacingAMoveReissuesTheMovedTabOnceAndKeepsTheOldIdentityWithdrawn() async throws {
    let a = RacePeer("device-a")
    let b = RacePeer("device-b")
    let folder = RaceFolder()
    _ = try a.run("createWindow")
    _ = try b.run("createWindow")
    try a.open(a.primary, "shared")
    try await converge(a, b, folder, rounds: 2)
    let side = try XCTUnwrap(a.run("createWindow")?.string)
    try a.open(side, "one")
    try a.open(side, "two")
    try await converge(a, b, folder, rounds: 2)
    let offer = try XCTUnwrap(b.run("windowOffers", ["default"])?.array?.first { $0["origin"]?.string != b.device }?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    try await converge(a, b, folder, rounds: 2)
    let moving = try XCTUnwrap(b.store.state.tabs.values.first { $0.url.hasSuffix("/one") }?.id)
    let old = try XCTUnwrap(b.list?.bindings.first { $0.value == moving }?.key)
    try b.run("moveTabsToWindow", [[.string(moving)], .string(b.primary)])
    try a.run("setWindowSync", [.string(side), false])
    try await converge(a, b, folder, rounds: 3)
    for peer in [a, b] {
      let moved = peer.sharedPrimary().filter { $0.url.hasSuffix("/one") }
      XCTAssertEqual(moved.count, 1, "\(peer.device) shares the moved tab exactly once")
      XCTAssertNotEqual(moved.first?.id, old, "\(peer.device) shares the moved tab under a new identity")
      XCTAssertEqual(peer.list?.records[PrimaryTabRecords.key(old, "withdrawn")], true, "\(peer.device) keeps the old identity withdrawn")
      XCTAssertNil(peer.list?.records[PrimaryTabRecords.key(old, "place")])
      XCTAssertNil(peer.list?.bindings[old])
    }
    XCTAssertEqual(b.list?.bindings[try XCTUnwrap(b.sharedPrimary().first { $0.url.hasSuffix("/one") }?.id)], moving,
      "B's moved tab stays open and bound to the new identity")
    XCTAssertEqual(a.sharedPrimary().map(\.id).sorted(), b.sharedPrimary().map(\.id).sorted())
  }
}
