import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

final class PrimaryWindowAdmissionTests: XCTestCase {
  func testFirstSyncPrefersTheMostRecentPopulatedWindow() throws {
    let store = Store()
    let first = try window(store)
    _ = try open(store, first, "older")
    let recent = try window(store)
    _ = try open(store, recent, "recent")
    _ = try window(store)
    try start(store)
    XCTAssertEqual(store.state.primaryWindow("default"), recent)
  }

  func testIncumbentTabStaysLocalUntilDroppedIntoSharedList() throws {
    let store = Store()
    let first = try window(store)
    _ = try open(store, first, "shared")
    try start(store)
    let second = try window(store)
    let local = try open(store, second, "local")
    try store.dispatch(Command("closeWindow", [.string(first)]))
    XCTAssertTrue(store.state.isUnboundPrimaryTab(local))
    try store.dispatch(Command("navigate", [.string(local), "https://example.com/local-next"]))
    try store.dispatch(Command("updateTab", [.string(local), ["url": "https://example.com/local-next"]]))
    XCTAssertEqual(entries(store).map(\.url), ["https://example.com/shared"])
    let shared = try XCTUnwrap(store.state.primaryTabs["default"]?.bindings[try XCTUnwrap(entries(store).first?.id)])
    try store.dispatch(Command("dropTabs", [JSONValue([local]), ["type": "tabs", "placement": ["beforeId": .string(shared)]]]))
    XCTAssertFalse(store.state.isUnboundPrimaryTab(local))
    XCTAssertEqual(entries(store).map(\.url), ["https://example.com/local-next", "https://example.com/shared"])
  }

  func testUndoRebindsTheOriginalTabsWithoutAuthoringCloses() throws {
    let store = Store()
    let first = try window(store)
    let one = try open(store, first, "one")
    let two = try open(store, first, "two")
    try start(store)
    let shared = entries(store)
    _ = try window(store)
    let original = try XCTUnwrap(store.state.windows[first])
    let snapshot: JSONValue = [
      "window": .object(original.json),
      "tabs": .array(original.tabIds.compactMap { store.state.tabs[$0].map { .object($0.json) } }),
      "groups": [], "splits": [],
    ]
    try store.dispatch(Command("closeWindow", [.string(first)]))
    let restored = try XCTUnwrap(store.dispatch(Command("restoreClosingWindow", [snapshot, "chrome", JSONValue([one, two])])).result?.string)
    XCTAssertEqual(store.state.primaryWindow("default"), restored)
    XCTAssertEqual(entries(store), shared)
    XCTAssertEqual(Set(store.state.primaryTabs["default"].map { Array($0.bindings.values) } ?? []), Set([one, two]))
  }

  func testDocumentCommitDrivesPublicationAndTitleUpdatesAreCoalesced() throws {
    var config = StoreConfig()
    config.reportsDocumentCommits = true
    let store = Store(config: config)
    let presenter = try window(store)
    try start(store)
    let id = try open(store, presenter, "typed")
    let seq = try XCTUnwrap(store.state.tabs[id]?.navigation?.seq)
    try report(store, id, ["type": "created", "generation": "G", "engine": "chromium",
      "navigationSeq": JSONValue(seq), "contextRevision": 1, "wasNewTab": false, "newTabShownUrl": .null])
    try navigation(store, id, "redirecting", title: "Provisional")
    XCTAssertTrue(entries(store).isEmpty)
    try report(store, id, ["type": "documentCommitted", "generation": "G", "url": "https://example.com/committed"])
    XCTAssertEqual(entries(store).map(\.url), ["https://example.com/committed"])
    try navigation(store, id, "committed", title: "First")
    try navigation(store, id, "committed", title: "Second")
    XCTAssertEqual(entries(store).first?.title, "")
    try store.dispatch(Command("publishPrimaryTitles", ["default", "scope"]), origin: .sync, fromSync: true)
    XCTAssertEqual(entries(store).first?.title, "Second")
    try navigation(store, id, "committed#section", title: "Fragment")
    try navigation(store, id, "push-state", title: "History API")
    try store.dispatch(Command("publishPrimaryTitles", ["default", "scope"]), origin: .sync, fromSync: true)
    XCTAssertEqual(entries(store).first?.url, "https://example.com/committed")
    XCTAssertEqual(entries(store).first?.title, "Second")
  }

  private func navigation(_ store: Store, _ id: String, _ path: String, title: String) throws {
    try report(store, id, ["type": "navigation", "generation": "G", "url": .string("https://example.com/\(path)"),
      "title": .string(title), "isLoading": false, "canGoBack": false, "canGoForward": false])
  }

  private func report(_ store: Store, _ id: String, _ payload: JSONValue) throws {
    try store.dispatch(Command("pageReport", [.string(id), payload]), origin: .engine)
  }

  private func window(_ store: Store) throws -> String {
    try XCTUnwrap(store.dispatch(Command("createWindow")).result?.string)
  }

  private func open(_ store: Store, _ id: String, _ path: String) throws -> String {
    try XCTUnwrap(store.dispatch(Command("newTab", [.string(id), ["url": .string("https://example.com/\(path)")]])).result?.string)
  }

  private func start(_ store: Store) throws {
    try store.dispatch(Command("syncPrimaryTabs", ["default", "scope", [:], [:]]), origin: .sync, fromSync: true)
  }

  private func entries(_ store: Store) -> [PrimaryTabRecords.Entry] {
    PrimaryTabRecords.primary((store.state.primaryTabs["default"]?.records ?? [:]).map { ($0.key, $0.value) })
  }
}
