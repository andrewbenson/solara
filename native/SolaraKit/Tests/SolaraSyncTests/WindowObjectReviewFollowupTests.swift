import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor WindowReviewFolder: SyncTransport {
  private var files: [(String, String)] = []
  private(set) var writes = 0

  func read(_ scope: String, _ known: [String]) -> Listing {
    Listing(files: files.filter { !known.contains($0.0) }, pending: [], damaged: [], present: files.map(\.0))
  }

  func write(_ scope: String, _ payload: String) -> String {
    writes += 1
    let id = "file-\(writes)"
    files.append((id, payload))
    return id
  }

  func remove(_ scope: String, _ ids: [String]) { files.removeAll { ids.contains($0.0) } }
}

private final class WindowReviewPeer {
  let store = Store()
  let state = ScopeState()
  let device: String
  let clock: Clock

  init(_ device: String) {
    self.device = device
    clock = Clock(device: device, now: { 1_800_000_000_000 })
    state.joined = true
  }

  @discardableResult func run(_ name: String, _ args: [JSONValue] = []) throws -> JSONValue? {
    try store.dispatch(Command(name, args)).result
  }

  func window() throws -> String { try XCTUnwrap(run("createWindow")?.string) }

  func tab(_ window: String, _ path: String) throws -> String {
    try XCTUnwrap(run("newTab", [.string(window), ["url": .string("https://example.com/\(path)")]])?.string)
  }

  func sync(_ folder: WindowReviewFolder) async throws {
    let adapters: [SyncAdapter] = [PrimaryTabRecords.prefix, WindowObjectRecords.prefix].map { prefix in
      PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
        try self.store.dispatch(command, origin: .sync, fromSync: true).result
      }, checkpoint: {}, device: device, prefix: prefix)
    }
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: adapters, clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

final class WindowObjectReviewFollowupTests: XCTestCase {
  private func converge(_ a: WindowReviewPeer, _ b: WindowReviewPeer, _ folder: WindowReviewFolder, rounds: Int = 3) async throws {
    for _ in 0..<rounds {
      try await a.sync(folder)
      try await b.sync(folder)
    }
  }

  func testQuietPeersWithDifferentActiveTabsPublishNothing() async throws {
    let a = WindowReviewPeer("a")
    let b = WindowReviewPeer("b")
    let folder = WindowReviewFolder()
    _ = try a.window()
    let primaryB = try b.window()
    try await converge(a, b, folder)
    let side = try a.window()
    let first = try a.tab(side, "first")
    _ = try a.tab(side, "second")
    try a.run("activate", [.string(first)])
    try await converge(a, b, folder)
    let object = try XCTUnwrap(b.store.state.windowOffers("default").first)
    try b.run("openSyncedWindow", [.string(primaryB), .string(object.id), true])
    let other = try XCTUnwrap(b.store.state.tabs.values.first { $0.url.hasSuffix("/second") }?.id)
    try b.run("activate", [.string(other)])
    try await converge(a, b, folder)
    let bWindow = try XCTUnwrap(b.store.state.primaryTabs["default"]?.objects[object.id]?.window)
    XCTAssertEqual(a.store.state.activeTabId(side), first)
    XCTAssertEqual(b.store.state.activeTabId(bWindow), other)
    let writes = await folder.writes
    for offset in 0..<4 {
      let frame: JSONValue = [.number(Double(offset)), 0, 900, 700]
      try a.run("setWindowFrame", [.string(side), frame])
      try b.run("setWindowFrame", [.string(bWindow), frame])
      try await converge(a, b, folder, rounds: 1)
    }
    let after = await folder.writes
    XCTAssertEqual(after, writes)
  }

  func testShowingAnotherProfilePausesTheOfferAndPreservesIdentities() async throws {
    let a = WindowReviewPeer("a")
    let b = WindowReviewPeer("b")
    let folder = WindowReviewFolder()
    _ = try a.window()
    _ = try b.window()
    try await converge(a, b, folder)
    let side = try a.window()
    _ = try a.tab(side, "visible")
    try await converge(a, b, folder)
    let offer = try XCTUnwrap(b.store.state.windowOffers("default").first)
    let work = try XCTUnwrap(a.run("createProfile", [["name": "Work"]])?.string)
    try a.run("switchProfile", [.string(side), .string(work)])
    try await converge(a, b, folder)
    XCTAssertTrue(b.store.state.windowOffers("default").isEmpty)
    try a.run("switchProfile", [.string(side), "default"])
    try await converge(a, b, folder)
    let resumed = try XCTUnwrap(b.store.state.windowOffers("default").first)
    XCTAssertEqual(resumed.id, offer.id)
    XCTAssertEqual(resumed.tabs.map(\.id), offer.tabs.map(\.id))
  }

  func testScratchOptOutSurvivesAReopenedWindowArchive() async throws {
    let a = WindowReviewPeer("a")
    let folder = WindowReviewFolder()
    _ = try a.window()
    try await a.sync(folder)
    let side = try a.window()
    _ = try a.tab(side, "scratch")
    try a.run("setWindowSync", [.string(side), false])
    try a.run("closeWindow", [.string(side)])
    let entry = try XCTUnwrap(a.store.state.closedWindows.last)
    XCTAssertEqual(try ClosedWindow(json: entry.json).windowSyncDisabled, true)
    try a.run("reopenClosedWindow")
    let reopened = try XCTUnwrap(a.store.state.windowOrder.last)
    XCTAssertNotEqual(side, reopened)
    XCTAssertTrue(a.store.state.isWindowSyncDisabled(reopened))
    try await a.sync(folder)
    XCTAssertTrue(a.store.state.windowOffers("default").isEmpty)
  }

  func testDuplicateNumberSurvivesWithdrawalOfTheFirstOffer() async throws {
    let a = WindowReviewPeer("a")
    let folder = WindowReviewFolder()
    _ = try a.window()
    try await a.sync(folder)
    let first = try a.window()
    _ = try a.tab(first, "first")
    try a.run("renameSyncedWindow", [.string(first), "Research"])
    let second = try a.window()
    _ = try a.tab(second, "second")
    try a.run("renameSyncedWindow", [.string(second), "Research"])
    XCTAssertEqual(a.store.state.syncedWindowTitle(second), "Research (2)")
    try a.run("setWindowSync", [.string(first), false])
    XCTAssertEqual(a.store.state.syncedWindowTitle(second), "Research (2)")
  }

  func testProjectingAnInnerGroupKeepsItsLocalTabs() async throws {
    let a = WindowReviewPeer("a")
    let b = WindowReviewPeer("b")
    let folder = WindowReviewFolder()
    _ = try a.window()
    let primaryB = try b.window()
    try await converge(a, b, folder)
    let side = try a.window()
    let web = try a.tab(side, "web")
    let local = try XCTUnwrap(a.run("newTab", [.string(side), ["url": "file:///fixture/local"]])?.string)
    let group = try XCTUnwrap(a.run("groupTabs", [JSONValue([web, local]), ["pinned": false, "name": "Reading"]])?.string)
    try await converge(a, b, folder)
    let object = try XCTUnwrap(b.store.state.windowOffers("default").first)
    try b.run("openSyncedWindow", [.string(primaryB), .string(object.id), true])
    let inner = try XCTUnwrap(b.store.state.groups.values.first { $0.name == "Reading" })
    try b.run("updateGroup", [.string(inner.id), ["name": "Updated"]])
    try await converge(a, b, folder)
    XCTAssertEqual(a.store.state.groups[group]?.name, "Updated")
    XCTAssertEqual(Set(a.store.state.groups[group]?.tabIds ?? []), [web, local])
  }

  func testPromotingAnObjectRequiresConfirmation() async throws {
    let a = WindowReviewPeer("a")
    let folder = WindowReviewFolder()
    let primary = try a.window()
    try await a.sync(folder)
    let second = try a.window()
    _ = try a.tab(second, "second")
    try a.run("makePrimaryWindow", [.string(second)])
    XCTAssertEqual(a.store.state.primaryWindow("default"), primary)
    try a.run("makePrimaryWindow", [.string(second), true])
    XCTAssertEqual(a.store.state.primaryWindow("default"), second)
  }
}
