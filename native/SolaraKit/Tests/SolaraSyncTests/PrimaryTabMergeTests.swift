import SolaraModel
import SolaraStore
import XCTest
@testable import SolaraSync

final class PrimaryTabMergeTests: XCTestCase {
  func testConcurrentPageEditsAndMovesCompose() throws {
    let records: [(String, JSONValue)] = [
      ("wtab:a:page", ["u": "https://example.com/a-edited", "t": "A"]),
      ("wtab:b:page", ["u": "https://example.com/b-edited", "t": "B"]),
      ("wtab:a:place", ["c": "primary", "pos": "z"]),
      ("wtab:b:place", ["c": "primary", "pos": "B"]),
    ]
    let list = PrimaryTabRecords.primary(records)
    XCTAssertEqual(list.map(\.id), ["b", "a"])
    XCTAssertEqual(list.map(\.url), ["https://example.com/b-edited", "https://example.com/a-edited"])
  }

  func testCloseBeatsNavigationAndPlacementInEitherDeliveryOrder() {
    let records: [(String, JSONValue)] = [
      ("wtab:a:closed", .bool(true)),
      ("wtab:a:place", ["c": "primary", "pos": "B"]),
      ("wtab:a:page", ["u": "https://example.com/navigated", "t": "A"]),
    ]
    XCTAssertTrue(PrimaryTabRecords.primary(records).isEmpty)
    XCTAssertTrue(PrimaryTabRecords.primary(Array(records.reversed())).isEmpty)
  }

  func testDetachedPlacementAndConcurrentPositionTie() {
    let records: [(String, JSONValue)] = [
      ("wtab:c:page", ["u": "https://example.com/c", "t": "C"]),
      ("wtab:b:page", ["u": "https://example.com/b", "t": "B"]),
      ("wtab:a:page", ["u": "https://example.com/a", "t": "A"]),
      ("wtab:c:place", ["c": "primary", "pos": "B"]),
      ("wtab:b:place", ["c": "local", "pos": "B"]),
      ("wtab:a:place", ["c": "primary", "pos": "B"]),
    ]
    XCTAssertEqual(PrimaryTabRecords.primary(records).map(\.id), ["a", "c"])
    XCTAssertEqual(PrimaryTabRecords.primary(Array(records.reversed())).map(\.id), ["a", "c"])
  }
}

private actor PrimaryFolder: SyncTransport {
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

private final class PrimaryPeer {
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

  func go(_ tab: String, _ suffix: String) throws {
    let url = "https://example.com/\(suffix)"
    try store.dispatch(Command("navigate", [.string(tab), .string(url)]))
    try store.dispatch(Command("updateTab", [.string(tab), ["url": .string(url)]]))
  }

  func localID(_ id: String) throws -> String {
    try XCTUnwrap(store.state.primaryTabs["default"]?.bindings[id])
  }

  func sync(_ folder: PrimaryFolder) async throws {
    let adapter = PrimaryTabsAdapter(store: store, profile: "default", scope: "scope", dispatch: { command in
      try self.store.dispatch(command, origin: .sync, fromSync: true).result
    }, checkpoint: {})
    _ = try await syncScope(scope: "scope", state: state, transport: folder, adapters: [adapter], clock: clock,
      device: device, now: { 1_800_000_000_000 })
  }
}

extension PrimaryTabMergeTests {
  func testTwoWritersProjectMovesAndTerminalClose() async throws {
    let a = PrimaryPeer("a")
    let b = PrimaryPeer("b")
    let folder = PrimaryFolder()
    for peer in [a, b] { try peer.store.dispatch(Command("createWindow")) }
    let first = try a.open("first")
    let second = try a.open("second")
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertEqual(a.entries, b.entries)
    let firstKey = try XCTUnwrap(a.entries.first { $0.url.hasSuffix("/first") }?.id)
    let secondKey = try XCTUnwrap(a.entries.first { $0.url.hasSuffix("/second") }?.id)
    let remoteFirst = try b.localID(firstKey)
    let remoteSecond = try b.localID(secondKey)
    XCTAssertEqual(b.store.state.tabs[remoteFirst]?.unloaded, true)

    try a.go(first, "first-a")
    try b.go(remoteSecond, "second-b")
    try a.store.dispatch(Command("placeTabs", [[.string(first)], ["pinned": false, "beforeId": .string(second)]]))
    try await a.sync(folder)
    try await b.sync(folder)
    try await a.sync(folder)
    XCTAssertEqual(a.entries, b.entries)
    XCTAssertEqual(a.entries.map(\.id), [firstKey, secondKey])
    XCTAssertEqual(a.entries.map(\.url), ["https://example.com/first-a", "https://example.com/second-b"])

    let other = try XCTUnwrap(a.store.dispatch(Command("createWindow")).result?.string)
    try a.store.dispatch(Command("moveTabsToWindow", [[.string(second)], .string(other)]))
    try b.go(remoteSecond, "second-b-again")
    try await a.sync(folder)
    try await b.sync(folder)
    try await a.sync(folder)
    XCTAssertEqual(a.entries, b.entries)
    XCTAssertEqual(a.entries.map(\.id), [firstKey])
    XCTAssertEqual(a.store.state.tabs[second]?.windowId, other)
    XCTAssertNil(b.store.state.tabs[remoteSecond])

    try a.store.dispatch(Command("closeTab", [.string(first)]))
    try b.go(remoteFirst, "first-b-after-close")
    try await b.sync(folder)
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertTrue(a.entries.isEmpty)
    XCTAssertTrue(b.entries.isEmpty)
    XCTAssertNil(b.store.state.tabs[remoteFirst])
    XCTAssertEqual(b.state.records[PrimaryTabRecords.key(firstKey, "closed")]?.v, true)

    try a.store.dispatch(Command("reopenClosedTab", [.string(a.window)]))
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertEqual(a.entries, b.entries)
    XCTAssertEqual(a.entries.count, 1)
    XCTAssertNotEqual(a.entries.first?.id, firstKey)
  }

  func testARecoveredPeerDoesNotEchoAnAppliedDetachOverAMoveBack() async throws {
    let a = PrimaryPeer("a")
    let b = PrimaryPeer("b")
    let folder = PrimaryFolder()
    for peer in [a, b] { try peer.store.dispatch(Command("createWindow")) }
    let tab = try a.open("moving")
    try await a.sync(folder)
    try await b.sync(folder)
    let id = try XCTUnwrap(a.entries.first?.id)
    let place = PrimaryTabRecords.key(id, "place")
    let saved = try XCTUnwrap(b.state.base[place])

    let local = try XCTUnwrap(a.store.dispatch(Command("createWindow")).result?.string)
    try a.store.dispatch(Command("moveTabsToWindow", [[.string(tab)], .string(local)]))
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertTrue(b.entries.isEmpty)
    b.state.base[place] = saved

    try a.store.dispatch(Command("moveTabsToWindow", [[.string(tab)], .string(a.window)]))
    try await a.sync(folder)
    try await b.sync(folder)
    try await a.sync(folder)
    XCTAssertEqual(a.entries.map(\.id), [id])
    XCTAssertEqual(b.entries, a.entries)
    XCTAssertEqual(a.store.state.tabs[tab]?.windowId, a.window)
  }

  func testRemoteInsertKeepsLocalGroupContiguous() async throws {
    let a = PrimaryPeer("a")
    let b = PrimaryPeer("b")
    let folder = PrimaryFolder()
    for peer in [a, b] { try peer.store.dispatch(Command("createWindow")) }
    let first = try a.open("first")
    let second = try a.open("second")
    try a.store.dispatch(Command("groupTabs", [[.string(first), .string(second)], ["name": "Local group", "pinned": false]]))
    try await a.sync(folder)
    try await b.sync(folder)
    let anchor = try b.localID(XCTUnwrap(a.entries.last?.id))
    let middle = try b.open("middle")
    try b.store.dispatch(Command("placeTabs", [[.string(middle)], ["pinned": false, "beforeId": .string(anchor)]]))
    try await b.sync(folder)
    try await a.sync(folder)

    XCTAssertEqual(a.entries, b.entries)
    XCTAssertEqual(a.entries[1].url, "https://example.com/middle")
    let window = try XCTUnwrap(a.store.state.windows[a.window])
    let spots = try [first, second].map { try XCTUnwrap(window.tabIds.firstIndex(of: $0)) }
    XCTAssertEqual(abs(spots[0] - spots[1]), 1)
  }

  func testAReplicaWithoutThePrimaryAdapterCompactsCloseMarkersAndPlacements() async throws {
    let a = PrimaryPeer("a")
    let folder = PrimaryFolder()
    try a.store.dispatch(Command("createWindow"))
    let closing = try a.open("closed")
    _ = try a.open("keep")
    try await a.sync(folder)
    let oldID = try XCTUnwrap(a.entries.first { $0.url.hasSuffix("/closed") }?.id)
    try a.store.dispatch(Command("closeTab", [.string(closing)]))
    try await a.sync(folder)

    let legacy = ScopeState()
    let legacyClock = Clock(device: "old", now: { 1_900_000_000_000 })
    _ = try await syncScope(scope: "scope", state: legacy, transport: folder, adapters: [],
      clock: legacyClock, device: "old", now: { 1_900_000_000_000 })
    let compacted = try await compact(legacy, folder, "scope", "old", 1_900_000_000_000, force: true)
    XCTAssertTrue(compacted)

    let b = PrimaryPeer("b")
    try b.store.dispatch(Command("createWindow"))
    try await b.sync(folder)
    XCTAssertEqual(b.entries, a.entries)
    XCTAssertEqual(b.entries.map(\.url), ["https://example.com/keep"])
    XCTAssertEqual(b.state.records[PrimaryTabRecords.key(oldID, "closed")]?.v, true)
  }

  func testPrimaryWindowCloseRoundTripsAndTheNextWindowAdoptsIt() async throws {
    let a = PrimaryPeer("a")
    let folder = PrimaryFolder()
    try a.store.dispatch(Command("createWindow"))
    _ = try a.open("keep")
    try await a.sync(folder)
    let before = a.entries
    let first = a.window
    let second = try XCTUnwrap(a.store.dispatch(Command("createWindow")).result?.string)
    XCTAssertEqual(a.store.state.primaryWindow("default"), first)
    try a.store.dispatch(Command("makePrimaryWindow", [.string(second)]))
    XCTAssertEqual(a.store.state.primaryWindow("default"), second)
    XCTAssertNotNil(a.store.state.windows[first])
    XCTAssertEqual(a.entries, before)
    try a.store.dispatch(Command("closeWindow", [.string(second)]))
    XCTAssertEqual(a.store.state.primaryWindow("default"), first)
    try a.store.dispatch(Command("closeWindow", [.string(first)]))
    XCTAssertNil(a.store.state.primaryWindow("default"))
    XCTAssertTrue(a.store.state.closedWindows.isEmpty)
    XCTAssertEqual(a.entries, before)
    let saved = a.store.sessionDocument().json()
    let restored = Store()
    try restored.transact { session in _ = session.loadSession(saved, downloads: nil) }
    let third = try XCTUnwrap(restored.dispatch(Command("createWindow")).result?.string)
    XCTAssertEqual(restored.state.primaryWindow("default"), third)
    let urls = restored.state.windows[third]!.tabIds.compactMap { restored.state.tabs[$0]?.url }.filter { !$0.isEmpty }
    XCTAssertEqual(urls, ["https://example.com/keep"])
  }
}

extension PrimaryTabMergeTests {
  func testRemotePageWaitsUntilTheLoadedTabIsUnloaded() async throws {
    let a = PrimaryPeer("a")
    let b = PrimaryPeer("b")
    let folder = PrimaryFolder()
    for peer in [a, b] { try peer.store.dispatch(Command("createWindow")) }
    _ = try a.open("original")
    try await a.sync(folder)
    try await b.sync(folder)
    let id = try XCTUnwrap(a.entries.first?.id)
    let local = try a.localID(id)
    let remote = try b.localID(id)
    try b.store.dispatch(Command("activate", [.string(remote)]))
    let previousNavigation = b.store.state.tabs[remote]?.navigation
    try a.go(local, "chosen")
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertEqual(b.entries.first?.url, "https://example.com/chosen")
    XCTAssertEqual(b.store.state.tabs[remote]?.url, "https://example.com/original")
    try b.store.dispatch(Command("activate", [.string(remote)]))
    XCTAssertEqual(b.store.state.tabs[remote]?.navigation, previousNavigation)
    try b.store.dispatch(Command("updateTab", [.string(remote), ["navigation": .null, "unloaded": true]]))
    try b.store.dispatch(Command("activate", [.string(remote)]))
    XCTAssertEqual(b.store.state.tabs[remote]?.navigation?.url, "https://example.com/chosen")
  }

  func testTheMostRecentExistingWindowTakesAParkedListOnCloseAndRelaunch() async throws {
    let peer = PrimaryPeer("a")
    let folder = PrimaryFolder()
    try peer.store.dispatch(Command("createWindow"))
    _ = try peer.open("keep")
    try await peer.sync(folder)
    let primary = peer.window
    let recent = try XCTUnwrap(peer.store.dispatch(Command("createWindow")).result?.string)
    _ = try peer.store.dispatch(Command("createWindow"))
    try peer.store.dispatch(Command("setFocusedWindow", [.string(recent)]))
    try peer.store.dispatch(Command("setFocusedWindow", [.string(primary)]))

    var document = try XCTUnwrap(peer.store.sessionDocument().json().object)
    document["windows"] = .array(try XCTUnwrap(document["windows"]?.array).filter { $0["id"]?.string != primary })
    let restored = Store()
    try restored.transact { session in _ = session.loadSession(.object(document), downloads: nil) }
    XCTAssertEqual(restored.state.primaryWindow("default"), recent)
    XCTAssertTrue(restored.state.windows[recent]?.tabIds.contains(where: { restored.state.tabs[$0]?.url.hasSuffix("/keep") == true }) == true)

    try peer.store.dispatch(Command("closeWindow", [.string(primary)]))
    XCTAssertEqual(peer.store.state.primaryWindow("default"), recent)
    XCTAssertTrue(peer.store.state.windows[recent]?.tabIds.contains(where: { peer.store.state.tabs[$0]?.url.hasSuffix("/keep") == true }) == true)
  }

  func testNonWebNavigationKeepsTheSharedBindingAndLastWebRecord() async throws {
    let a = PrimaryPeer("a")
    let b = PrimaryPeer("b")
    let folder = PrimaryFolder()
    for peer in [a, b] { try peer.store.dispatch(Command("createWindow")) }
    let tab = try a.open("web")
    try await a.sync(folder)
    try await b.sync(folder)
    let key = try XCTUnwrap(a.entries.first?.id)
    try a.store.dispatch(Command("navigate", [.string(tab), "about:blank"]))
    try a.store.dispatch(Command("updateTab", [.string(tab), ["url": "about:blank"]]))
    try await a.sync(folder)
    try await b.sync(folder)
    XCTAssertEqual(a.entries.map(\.id), [key])
    XCTAssertEqual(b.entries.map(\.url), ["https://example.com/web"])
    XCTAssertEqual(a.store.state.primaryTabs["default"]?.bindings[key], tab)
  }
}
