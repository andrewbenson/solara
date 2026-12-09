import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor R2Folder: SyncTransport {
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

private final class R2Peer {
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

  func count(_ suffix: String) -> Int { store.state.tabs.values.filter { $0.url.hasSuffix("/\(suffix)") }.count }

  func open(_ suffix: String, in windowId: String? = nil) throws -> String {
    try XCTUnwrap(store.dispatch(Command("newTab", [.string(windowId ?? window), ["url": .string("https://example.com/\(suffix)")]])).result?.string)
  }

  func localID(_ id: String) throws -> String { try XCTUnwrap(store.state.primaryTabs["default"]?.bindings[id]) }

  func sync(_ folder: R2Folder) async throws {
    let adapter = PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
      try self.store.dispatch(command, origin: .sync, fromSync: true).result
    }, checkpoint: {})
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: [adapter], clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

private func closeSnapshot(_ state: BrowserState, _ id: String) -> JSONValue {
  let window = state.windows[id]!
  return [
    "window": .object(window.json),
    "tabs": .array(window.tabIds.map { .object(state.tabs[$0]!.json) }),
    "groups": .array(state.groups.values.filter { $0.windowId == id }.map { .object($0.json) }),
    "splits": .array(state.splits.values.filter { $0.windowId == id }.map { .object($0.json) }),
  ]
}

final class PrimaryReviewR2Tests: XCTestCase {
  private func pair() throws -> (R2Peer, R2Peer, R2Folder) {
    let a = R2Peer("a")
    let b = R2Peer("b")
    for peer in [a, b] { try peer.store.dispatch(Command("createWindow")) }
    return (a, b, R2Folder())
  }

  func testR2ClosingPrimaryWithAnotherWindowOpenKeepsTheListEverywhere() async throws {
    let (a, b, folder) = try pair()
    _ = try a.open("one")
    _ = try a.open("two")
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertEqual(b.entries.count, 2)
    let primary = a.window
    let other = try XCTUnwrap(a.store.dispatch(Command("createWindow")).result?.string)
    try a.store.dispatch(Command("closeWindow", [.string(primary)]))
    try await a.sync(folder)
    try await b.sync(folder)
    print("R2 close: A primary", a.store.state.primaryWindow("default") as Any, "other", other, "A one/two", a.count("one"), a.count("two"), "B entries", b.entries.map(\.url))
    XCTAssertEqual(b.entries.count, 2)
    XCTAssertEqual(a.count("one"), 1)
  }

  func testR2UndoCloseOfPrimaryWithAnotherWindowOpenDuplicates() async throws {
    let (a, b, folder) = try pair()
    let primary = a.window
    let one = try a.open("one")
    let two = try a.open("two")
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertEqual(b.entries.count, 2)
    XCTAssertEqual(a.window, primary)
    _ = try XCTUnwrap(a.store.dispatch(Command("createWindow")).result?.string)
    let snapshot = closeSnapshot(a.store.state, primary)
    try a.store.dispatch(Command("closeWindow", [.string(primary)]))
    let restored = try a.store.dispatch(Command("restoreClosingWindow", [snapshot, "chrome", [.string(one), .string(two)]])).result
    try await a.sync(folder)
    try await b.sync(folder)
    let recs = a.store.state.primaryTabs["default"]?.records ?? [:]
    print("R2 undo records:", recs.keys.sorted().map { "\($0)=\(recs[$0]!)" }, "primary", a.store.state.primaryWindow("default") as Any, "restored windows", a.store.state.windowOrder)
    print("R2 merge-profile-check")
    print("R2 undo: restored", restored as Any, "A one", a.count("one"), "two", a.count("two"), "B entries", b.entries.map(\.url))
    XCTAssertEqual(a.count("one"), 1, "Undo Close Window on the primary left the tab in the restored window and in the window that took the list")
  }

  func testR2MergeIntoAWindowShowingAnotherProfileDetachesTheList() async throws {
    let (a, b, folder) = try pair()
    _ = try a.open("one")
    _ = try a.open("two")
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertEqual(b.entries.count, 2)
    let work = try XCTUnwrap(a.store.dispatch(Command("createProfile", [["name": "Work"]])).result?.string)
    let other = try XCTUnwrap(a.store.dispatch(Command("createWindow")).result?.string)
    try a.store.dispatch(Command("switchProfile", [.string(other), .string(work)]))
    try a.store.dispatch(Command("mergeAllWindows", [.string(other)]))
    try await a.sync(folder)
    try await b.sync(folder)
    let mrecs = a.store.state.primaryTabs["default"]?.records ?? [:]
    print("R2 merge records:", mrecs.keys.sorted().map { "\($0)=\(mrecs[$0]!)" })
    print("R2 merge-profile: A primary", a.store.state.primaryWindow("default") as Any, "A one", a.count("one"), "B entries", b.entries.map(\.url), "B one", b.count("one"))
    XCTAssertEqual(b.entries.count, 2, "merging into a window that shows another profile detached the shared list")
  }

  func testR2EngineTitleReachesTheOtherMac() async throws {
    let (a, b, folder) = try pair()
    let tab = try a.open("titled")
    try a.store.dispatch(Command("updateTab", [.string(tab), ["title": "Real Title"]]))
    try await a.sync(folder)
    try await b.sync(folder)
    try a.store.dispatch(Command("navigate", [.string(tab), "https://example.com/next"]))
    try a.store.dispatch(Command("updateTab", [.string(tab), ["url": "https://example.com/next", "title": "Next Title"]]))
    try await a.sync(folder)
    try await b.sync(folder)
    print("R2 titles on B:", b.entries.map { ($0.url, $0.title) })
    XCTAssertEqual(b.entries.first?.title, "Next Title", "the other Mac never receives the page's title")
  }

  func testR2LinkNavigationIsShared() async throws {
    let (a, b, folder) = try pair()
    let tab = try a.open("start")
    try await a.sync(folder)
    try await b.sync(folder)
    try a.store.dispatch(Command("updateTab", [.string(tab), ["url": "https://example.com/clicked", "title": "Clicked"]]))
    try await a.sync(folder)
    try await b.sync(folder)
    print("R2 link nav: A", a.store.state.tabs[tab]?.url as Any, "B entries", b.entries.map(\.url))
    XCTAssertEqual(b.entries.first?.url, "https://example.com/clicked", "link navigation in a shared tab never reaches the other Mac")
  }

  func testR2DeferredRemotePageOverridesLaterLocalBrowsing() async throws {
    let (a, b, folder) = try pair()
    let local = try a.open("original")
    try await a.sync(folder)
    try await b.sync(folder)
    let remote = try b.localID(XCTUnwrap(a.entries.first?.id))
    let spare = try b.open("spare")
    try b.store.dispatch(Command("activate", [.string(remote)]))
    try a.store.dispatch(Command("navigate", [.string(local), "https://example.com/chosen-on-a"]))
    try await a.sync(folder)
    try await b.sync(folder)
    try b.store.dispatch(Command("updateTab", [.string(remote), ["url": "https://example.com/read-on-b", "title": "B"]]))
    try b.store.dispatch(Command("activate", [.string(spare)]))
    try b.store.dispatch(Command("activate", [.string(remote)]))
    let t = b.store.state.tabs[remote]
    print("R2 deferred: B url", t?.url as Any, "nav", t?.navigation?.url as Any)
    XCTAssertEqual(t?.url, "https://example.com/read-on-b", "a stale deferred remote page navigated B away on a tab switch")
  }
}
