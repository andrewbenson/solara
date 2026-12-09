import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor ReviewFolder: SyncTransport {
  private var files: [(String, String)] = []
  private var nextID = 0

  func read(_ scope: String, _ known: [String]) -> Listing {
    let mine = files.filter { $0.0.hasPrefix(scope + "/") }
    return Listing(files: mine.filter { !known.contains($0.0) }, pending: [], damaged: [], present: mine.map(\.0))
  }

  func write(_ scope: String, _ payload: String) -> String {
    let id = "\(scope)/file-\(nextID)"
    nextID += 1
    files.append((id, payload))
    return id
  }

  func remove(_ scope: String, _ ids: [String]) { files.removeAll { ids.contains($0.0) } }
}

private final class ReviewPeer {
  let store = Store()
  var states: [String: ScopeState] = [:]
  let device: String
  let clock: Clock

  init(_ device: String) {
    self.device = device
    clock = Clock(device: device, now: { 1_800_000_000_000 })
  }

  var window: String { store.state.primaryWindow("default") ?? store.state.windowOrder.first! }

  func entries(_ store: Store? = nil) -> [PrimaryTabRecords.Entry] {
    let records = (store ?? self.store).state.primaryTabs["default"]?.records ?? [:]
    return PrimaryTabRecords.primary(records.map { ($0.key, $0.value) })
  }

  func urls(_ windowId: String? = nil) -> [String] {
    let id = windowId ?? window
    return (store.state.windows[id]?.tabIds ?? []).compactMap { store.state.tabs[$0] }.filter { !$0.url.isEmpty }.map(\.url)
  }

  func allURLs() -> [String] { store.state.tabs.values.map(\.url).filter { !$0.isEmpty }.sorted() }

  func open(_ suffix: String) throws -> String {
    try XCTUnwrap(store.dispatch(Command("newTab", [.string(window), ["url": .string("https://example.com/\(suffix)")]])).result?.string)
  }

  func localID(_ id: String) throws -> String {
    try XCTUnwrap(store.state.primaryTabs["default"]?.bindings[id])
  }

  func sync(_ folder: ReviewFolder, scope: String = "scope") async throws {
    let state = states[scope] ?? {
      let s = ScopeState()
      s.joined = true
      return s
    }()
    states[scope] = state
    let adapter = PrimaryTabsAdapter(store: store, profile: "default", scope: scope, dispatch: { command in
      try self.store.dispatch(command, origin: .sync, fromSync: true).result
    }, checkpoint: {})
    _ = try await syncScope(scope: scope, state: state, transport: folder, adapters: [adapter], clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

final class PrimaryReviewTests: XCTestCase {
  private func pair() async throws -> (ReviewPeer, ReviewPeer, ReviewFolder) {
    let a = ReviewPeer("a")
    let b = ReviewPeer("b")
    let folder = ReviewFolder()
    for peer in [a, b] { try peer.store.dispatch(Command("createWindow")) }
    return (a, b, folder)
  }

  func testReviewAutoCleanUpOnIdleMacClosesTabsInUseElsewhere() async throws {
    let (a, b, folder) = try await pair()
    _ = try b.open("in-use-on-b")
    _ = try b.open("also-on-b")
    try await b.sync(folder)
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertEqual(a.entries().count, 2)
    let cleaned = try a.store.dispatch(Command("cleanUpTabs", [.string(a.window), ["inactiveForMs": 0]])).result
    print("REVIEW cleaned on A:", cleaned as Any)
    try await a.sync(folder)
    try await b.sync(folder)
    print("REVIEW B urls after A's clean-up:", b.urls())
    XCTAssertEqual(b.entries().count, 2, "A's local inactivity clean-up closed B's tabs everywhere")
  }

  func testReviewMergeAllWindowsFromSecondaryEmptiesSharedList() async throws {
    let (a, b, folder) = try await pair()
    _ = try a.open("one")
    _ = try a.open("two")
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertEqual(b.entries().count, 2)
    let other = try XCTUnwrap(a.store.dispatch(Command("createWindow")).result?.string)
    _ = try a.store.dispatch(Command("newTab", [.string(other), ["url": "https://example.com/other"]]))
    try a.store.dispatch(Command("mergeAllWindows", [.string(other)]))
    print("REVIEW A primary after merge:", a.store.state.primaryWindow("default") as Any, "windows:", a.store.state.windowOrder)
    try await a.sync(folder)
    try await b.sync(folder)
    print("REVIEW B urls after A's merge:", b.urls(), "B entries:", b.entries().map(\.url))
    XCTAssertEqual(b.entries().count, 2, "Merge All Windows from a secondary window detached the whole shared list")
  }

  func testReviewConcurrentPinAndReorderDuplicates() async throws {
    let (a, b, folder) = try await pair()
    let x = try a.open("x")
    _ = try a.open("y")
    try await a.sync(folder)
    try await b.sync(folder)
    let xKey = try XCTUnwrap(a.entries().first { $0.url.hasSuffix("/x") }?.id)
    let bx = try b.localID(xKey)
    let by = try b.localID(XCTUnwrap(a.entries().first { $0.url.hasSuffix("/y") }?.id))
    try a.store.dispatch(Command("togglePin", [.string(x)]))
    _ = by
    let side = try XCTUnwrap(b.store.dispatch(Command("createWindow")).result?.string)
    try b.store.dispatch(Command("moveTabsToWindow", [[.string(bx)], .string(side)]))
    try b.store.dispatch(Command("moveTabsToWindow", [[.string(bx)], .string(b.window)]))
    try await a.sync(folder)
    try await b.sync(folder)
    try await a.sync(folder)
    let copies = a.store.state.tabs.values.filter { $0.url.hasSuffix("/x") }
    print("REVIEW A copies of x:", copies.map { ($0.id, $0.pinned, a.store.state.inPinnedContainer($0.id)) })
    XCTAssertEqual(copies.count, 1, "concurrent pin on A and reorder on B left a pinned and an unpinned copy")
  }

  func testReviewNewScopeOnBothMacsDuplicatesTheList() async throws {
    let (a, b, folder) = try await pair()
    _ = try a.open("one")
    _ = try a.open("two")
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertEqual(b.entries().count, 2)
    try await a.sync(folder, scope: "scope2")
    try await a.sync(folder, scope: "scope2")
    try await b.sync(folder, scope: "scope2")
    try await b.sync(folder, scope: "scope2")
    try await a.sync(folder, scope: "scope2")
    print("REVIEW after rescope A:", a.entries().map(\.url), "B:", b.entries().map(\.url))
    XCTAssertEqual(a.entries().count, 2, "re-linking the profile to a new sync scope duplicated every tab")
  }

  func testReviewCloseWhileSharingIsOnResurrects() async throws {
    let (a, b, folder) = try await pair()
    let gone = try a.open("gone")
    _ = try a.open("keep")
    try await a.sync(folder)
    try await b.sync(folder)
    try a.store.dispatch(Command("updateSettings", [["shareTabsAcrossWindows": true]]))
    try a.store.dispatch(Command("closeTab", [.string(gone)]))
    try a.store.dispatch(Command("updateSettings", [["shareTabsAcrossWindows": false]]))
    try await a.sync(folder)
    try await b.sync(folder)
    print("REVIEW B after A closed during sharing:", b.allURLs())
    _ = try b.open("from-b")
    try await b.sync(folder)
    try await a.sync(folder)
    print("REVIEW after share toggle:", a.allURLs(), a.entries().map(\.url))
    XCTAssertFalse(a.allURLs().contains("https://example.com/gone"), "a tab closed while sharing was on came back")
  }

  func testReviewMakePrimaryWithLocalGroupKeepsInvariants() async throws {
    let (a, _, folder) = try await pair()
    let one = try a.open("one")
    let two = try a.open("two")
    try a.store.dispatch(Command("groupTabs", [[.string(one), .string(two)], ["name": "G", "pinned": false]]))
    try await a.sync(folder)
    let first = a.window
    let second = try XCTUnwrap(a.store.dispatch(Command("createWindow")).result?.string)
    try a.store.dispatch(Command("makePrimaryWindow", [.string(second)]))
    let groups = a.store.state.groups.values.filter { $0.tabIds.contains(one) }
    print("REVIEW groups holding one:", groups.map { ($0.id, $0.windowId, $0.tabIds) }, "first:", first, "second:", second)
    XCTAssertEqual(groups.count, 1)
    XCTAssertEqual(a.urls(second).filter { $0.hasPrefix("https://example.com/") }.count, 2)
  }
}
