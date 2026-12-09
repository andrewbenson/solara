import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

final class PrimaryReviewR3AdmissionTests: XCTestCase {
  func testUndoOfParkedPresenterKeepsRemotelyClosedTabLocal() throws {
    let store = Store()
    let primary = try window(store)
    let closed = try open(store, primary, "closed")
    let keep = try open(store, primary, "keep")
    try apply(store)
    let shared = try XCTUnwrap(entries(store).first { $0.url.hasSuffix("/closed") })
    let saved = try XCTUnwrap(store.state.windows[primary])
    let snapshot: JSONValue = [
      "window": .object(saved.json),
      "tabs": .array(saved.tabIds.compactMap { store.state.tabs[$0].map { .object($0.json) } }),
      "groups": [], "splits": [],
    ]

    try store.dispatch(Command("closeWindow", [.string(primary)]))
    try apply(store, [PrimaryTabRecords.key(shared.id, "closed"): true])
    let restored = try XCTUnwrap(store.dispatch(Command("restoreClosingWindow", [snapshot, "chrome", JSONValue([closed, keep])])).result?.string)
    XCTAssertEqual(store.state.primaryWindow("default"), restored)
    XCTAssertTrue(store.state.isUnboundPrimaryTab(closed))
    XCTAssertEqual(entries(store).map(\.url), ["https://example.com/keep"])
    XCTAssertEqual(store.state.primaryTabs["default"]?.records[PrimaryTabRecords.key(shared.id, "closed")], .bool(true))
  }

  func testMakePrimarySharesTheTargetWindowsEligibleTabs() throws {
    let store = Store()
    let primary = try window(store)
    _ = try open(store, primary, "already-shared")
    try apply(store)
    let previous = try XCTUnwrap(entries(store).first)
    let target = try window(store)
    let incumbent = try open(store, target, "incumbent")

    try store.dispatch(Command("makePrimaryWindow", [.string(target)]))
    XCTAssertEqual(store.state.primaryWindow("default"), target)
    XCTAssertFalse(store.state.isUnboundPrimaryTab(incumbent))
    XCTAssertEqual(Set(entries(store).map(\.url)), Set(["https://example.com/already-shared", "https://example.com/incumbent"]))
    XCTAssertEqual(entries(store).first { $0.url == previous.url }?.id, previous.id)
  }

  func testCommitTitleDoesNotRequireAnotherNavigationReport() throws {
    var config = StoreConfig()
    config.reportsDocumentCommits = true
    let store = Store(config: config)
    let primary = try window(store)
    try apply(store)
    let tab = try open(store, primary, "committed")
    let seq = try XCTUnwrap(store.state.tabs[tab]?.navigation?.seq)
    try store.dispatch(Command("pageReport", [.string(tab), ["type": "created", "generation": "G", "engine": "chromium",
      "navigationSeq": JSONValue(seq), "contextRevision": 1, "wasNewTab": false, "newTabShownUrl": .null]]), origin: .engine)
    try store.dispatch(Command("pageReport", [.string(tab), ["type": "documentCommitted", "generation": "G",
      "url": "https://example.com/committed", "title": "Committed"]]), origin: .engine)
    try store.dispatch(Command("publishPrimaryTitles", ["default", "scope"]), origin: .sync, fromSync: true)
    XCTAssertEqual(entries(store).first?.title, "Committed")
  }

  private func window(_ store: Store) throws -> String {
    try XCTUnwrap(store.dispatch(Command("createWindow")).result?.string)
  }

  private func open(_ store: Store, _ id: String, _ suffix: String) throws -> String {
    try XCTUnwrap(store.dispatch(Command("newTab", [.string(id), ["url": .string("https://example.com/\(suffix)")]])).result?.string)
  }

  private func apply(_ store: Store, _ records: JSONObject = [:]) throws {
    try store.dispatch(Command("syncPrimaryTabs", ["default", "scope", .object(records), [:]]), origin: .sync, fromSync: true)
  }

  private func entries(_ store: Store) -> [PrimaryTabRecords.Entry] {
    PrimaryTabRecords.primary((store.state.primaryTabs["default"]?.records ?? [:]).map { ($0.key, $0.value) })
  }
}
