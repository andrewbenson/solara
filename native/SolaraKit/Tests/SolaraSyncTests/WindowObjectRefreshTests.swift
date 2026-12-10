import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

private actor RefreshFolder: SyncTransport {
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

private final class RefreshPeer {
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

  func sync(_ folder: RefreshFolder) async throws {
    let adapters: [SyncAdapter] = [PrimaryTabRecords.prefix, WindowObjectRecords.prefix].map { prefix in
      PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
        try self.store.dispatch(command, origin: .sync, fromSync: true).result
      }, checkpoint: {}, device: device, prefix: prefix)
    }
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: adapters, clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

final class WindowObjectRefreshTests: XCTestCase {
  private func converge(_ peers: [RefreshPeer], _ folder: RefreshFolder, rounds: Int = 2) async throws {
    for _ in 0..<rounds {
      for peer in peers { try await peer.sync(folder) }
    }
  }

  func testUndoCloseOfAPresentationWindowShowsTheOwnersNewerPage() async throws {
    let a = RefreshPeer("device-a")
    let b = RefreshPeer("device-b")
    let folder = RefreshFolder()
    _ = try a.window()
    _ = try b.window()
    try a.open(a.primary, "shared")
    try await converge([a, b], folder)
    let side = try a.window()
    try a.open(side, "one")
    try a.open(side, "two")
    try await converge([a, b], folder)
    let offer = try XCTUnwrap(b.run("windowOffers", ["default"])?.array?.first { $0["origin"]?.string != b.device }?["id"]?.string)
    try b.run("openSyncedWindow", [.string(b.primary), .string(offer), true])
    let presented = try XCTUnwrap(b.list?.objects[offer]?.window)
    try await converge([a, b], folder)
    let window = try XCTUnwrap(b.store.state.windows[presented])
    let snapshot: JSONValue = [
      "window": .object(window.json),
      "tabs": .array(window.tabIds.map { .object(b.store.state.tabs[$0]!.json) }),
      "groups": .array(b.store.state.groups.values.filter { $0.windowId == presented }.map { .object($0.json) }),
      "splits": .array(b.store.state.splits.values.filter { $0.windowId == presented }.map { .object($0.json) }),
    ]
    let tabs = window.tabIds
    let inactive = try XCTUnwrap(b.tab("one"))
    XCTAssertNotEqual(b.store.state.activeTabId(presented), inactive)
    try b.run("closeWindow", [.string(presented)])
    let ownersTab = try XCTUnwrap(a.tab("one"))
    try a.run("updateTab", [.string(ownersTab), ["url": "https://example.com/moved", "title": "Moved"]])
    try await converge([a, b], folder)
    let restored = try XCTUnwrap(b.run("restoreClosingWindow", [snapshot, "chrome", .array(tabs.map(JSONValue.string))])?.string)
    XCTAssertEqual(b.list?.objects[offer]?.window, restored)
    let identity = try XCTUnwrap(b.list?.bindings.first { $0.value == inactive }?.key)
    XCTAssertEqual(b.store.state.tabs[inactive]?.url, "https://example.com/moved", "the restored, unloaded tab shows the owner's newer page")
    try b.run("updateTab", [.string(inactive), ["url": "https://example.com/moved"]])
    try await converge([a, b], folder)
    XCTAssertEqual(a.list?.records[PrimaryTabRecords.key(identity, "page")]?["u"]?.string, "https://example.com/moved")
    XCTAssertEqual(a.count("moved"), 1)
    XCTAssertEqual(a.count("one"), 0, "Undo on B put back the page A had navigated away from")
  }

  func testStoppingSyncLetsCleanUpCloseTheWindowsTabsAgain() async throws {
    let a = RefreshPeer("device-a")
    let b = RefreshPeer("device-b")
    let folder = RefreshFolder()
    _ = try a.window()
    _ = try b.window()
    try a.open(a.primary, "shared")
    try await converge([a, b], folder)
    let side = try a.window()
    try a.open(side, "one")
    try a.open(side, "two")
    try await converge([a, b], folder)
    try a.run("cleanUpTabs", [.string(side), ["inactiveForMs": 0]])
    XCTAssertEqual(a.count("one") + a.count("two"), 2, "while sync runs, clean-up keeps the synced window's tabs")
    try a.store.dispatch(Command("primaryTabSyncStopped", []), origin: .sync, fromSync: true)
    XCTAssertEqual(a.list?.syncStopped, true)
    try a.run("cleanUpTabs", [.string(side), ["inactiveForMs": 0]])
    XCTAssertEqual(a.count("one") + a.count("two"), 1, "after Stop Sync, clean-up acts on the window again and keeps only its active tab")
    try await a.sync(folder)
    XCTAssertEqual(a.list?.syncStopped, false, "the next sync cycle clears the stop mark")
    try a.open(side, "three")
    try await converge([a, b], folder)
    XCTAssertEqual(a.count("one"), 1, "the shared tab clean-up closed locally while sync was off is projected again on rejoin")
    try a.run("cleanUpTabs", [.string(side), ["inactiveForMs": 0]])
    XCTAssertEqual(a.count("one") + a.count("two") + a.count("three"), 3,
      "after rejoining, clean-up keeps the synced window's tabs again")
  }
}
