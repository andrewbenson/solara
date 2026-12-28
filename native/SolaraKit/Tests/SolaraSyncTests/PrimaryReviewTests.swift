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

private extension ReviewPeer {
  var pinAdapters: [SyncAdapter] {
    pinnedAreaAdapters(store: store, profileId: "default", folders: TileFolderMemory(), nativeApply: { command in
      try self.store.dispatch(command, origin: .sync, fromSync: true).result
    }, wireStrings: true)
  }

  func syncPins(_ folder: ReviewFolder, pulled: (() throws -> Void)? = nil, before: (([String]) -> Void)? = nil) async throws {
    let state = states["pins"] ?? ScopeState()
    state.joined = true
    states["pins"] = state
    var options = ScopeOptions()
    options.beforeApply = before
    options.didPull = pulled
    options.bookmarkWire = true
    let adapters = pinAdapters
    _ = try await syncScope(scope: "pins", state: state, transport: folder, adapters: adapters, clock: clock,
      device: device, now: { 1_800_000_000_000 }, options: options)
  }

  func pin(_ path: String, row: Bool = false) throws -> String {
    let id = try open(path)
    try store.dispatch(Command("pinTabs", [JSONValue([id]), true, .bool(row)]))
    return try XCTUnwrap(store.state.tabs[id]?.pinKeyOrId)
  }

  func pins(_ profile: String = "default") -> [String] {
    let state = store.state
    return (state.tabs.values.filter { $0.profileId == profile && $0.pinned }.map(\.pinKeyOrId)
      + (state.parkedPins[profile]?.tabs.map(\.id) ?? [])).sorted()
  }

  func pinnedID(_ key: String) throws -> String {
    try XCTUnwrap(store.state.tabs.values.first { $0.profileId == "default" && $0.pinned && $0.pinKeyOrId == key }?.id)
  }
}

extension PrimaryReviewTests {
  func testSameHomeLastWindowPublication() async throws {
    let (a, b, folder) = try await pair()
    let tile = try a.pin("docs")
    let row = try b.pin("docs/#part", row: true)
    let both = [tile, row].sorted()
    try await a.syncPins(folder)
    try await b.syncPins(folder)
    try await a.syncPins(folder)
    XCTAssertEqual(a.pins(), both)
    XCTAssertEqual(b.pins(), both)
    XCTAssertEqual(try a.store.state.tabs[a.pinnedID(row)]?.pinnedAsRow, true)
    try a.store.dispatch(Command("closeWindow", [.string(a.window)]))
    XCTAssertTrue(a.store.state.windows.values.isEmpty)
    XCTAssertEqual(a.pins(), both)
    try await a.syncPins(folder)
    XCTAssertEqual(a.states["pins"]?.records["pin:t:" + row]?.v.isNull, false)
    try await b.syncPins(folder)
    XCTAssertEqual(b.pins(), both)
  }
}

private extension ReviewPeer {
  func restarted(_ document: SessionDocument, elapsed: Double = 0) throws -> ReviewPeer {
    let next = ReviewPeer(device)
    try next.store.dispatch(Command("hydrate", [document.json()]))
    next.states = states.mapValues { ScopeState(json: $0.json) }
    next.clock.observe(clock.last)
    next.clock.observe(Clock(device: device, now: { 1_800_000_000_000 + elapsed }).tick())
    return next
  }

  func work() throws -> String {
    let target = try XCTUnwrap(store.dispatch(Command("createProfile", [["name": "Work"]])).result?.string)
    try store.dispatch(Command("switchProfile", [.string(window), "default"]))
    return target
  }
}

extension PrimaryReviewTests {
  func testReviewPinsLegacyParkedOmissionAtUpgrade() async throws {
    let (a, b, folder) = try await pair()
    let x = try a.pin("guide")
    let y = try b.pin("guide/#part", row: true)
    _ = try a.open("regular")
    try await a.syncPins(folder)
    try await b.syncPins(folder)
    try await a.syncPins(folder)
    try a.store.dispatch(Command("closeWindow", [.string(a.window)]))
    var doc = a.store.sessionDocument()
    var park = try XCTUnwrap(doc.parkedPins["default"]?.object)
    let tabs = try XCTUnwrap(park["tabs"]?.array)
    park["tabs"] = .array(tabs.filter { $0["id"] != .string(y) })
    doc.parkedPins["default"] = .object(park)
    a.states["pins"]?.unknown["pinKeysChecked"] = nil
    let next = try a.restarted(doc, elapsed: 604_800_000)
    XCTAssertEqual(next.pins(), [x])
    try next.store.dispatch(Command("reopenClosedWindow"))
    for _ in 0..<3 {
      try await next.syncPins(folder)
      try await b.syncPins(folder)
    }
    XCTAssertEqual(b.pins(), [x, y].sorted())
    let row = try b.pinnedID(y)
    try b.store.dispatch(Command("togglePin", [.string(row)]))
    try b.store.dispatch(Command("pinTabs", [JSONValue([row]), true, true]))
    try await b.syncPins(folder)
    try await next.syncPins(folder)
    XCTAssertEqual(next.pins(), [x, y].sorted())
    XCTAssertEqual(b.pins(), [x, y].sorted())
  }

  func testReviewPinsOccupiedIDAfterLegacyRelabel() async throws {
    let (a, b, folder) = try await pair()
    let x = try a.pin("guide")
    let y = try b.pin("guide/#part", row: true)
    var doc = a.store.sessionDocument()
    var tab = try XCTUnwrap(doc.tabs[x]?.object)
    tab["pinKey"] = .string(y)
    doc.tabs[x] = .object(tab)
    let next = try b.restarted(doc)
    XCTAssertEqual(next.pins(), [y])
    try await next.syncPins(folder)
    try await a.syncPins(folder)
    for _ in 0..<3 {
      try await next.syncPins(folder)
      try await a.syncPins(folder)
    }
    XCTAssertEqual(next.pins(), [x, y].sorted())
    XCTAssertEqual(a.pins(), [x, y].sorted())
  }
}

extension PrimaryReviewTests {
  func testReviewPinsSplitAndGroupSurviveReopen() async throws {
    let (a, b, folder) = try await pair()
    _ = try a.open("ordinary")
    let left = try a.pin("guide", row: true)
    let right = try a.pin("guide/#other", row: true)
    let tile = try a.pin("guide")
    let twin = try a.pin("guide/#tile")
    let member = try a.open("guide")
    try a.store.dispatch(Command("groupTabs", [JSONValue([member]), ["name": "Group", "pinned": true]]))
    try a.store.dispatch(Command("createSplit", [JSONValue([left, right]), "vertical"]))
    let expected = [left, right, tile, twin, member].sorted()
    XCTAssertEqual(a.store.state.splits.values.first?.tabIds, [left, right])
    try await a.syncPins(folder)
    try await b.syncPins(folder)
    try a.store.dispatch(Command("closeWindow", [.string(a.window)]))
    let next = try a.restarted(a.store.sessionDocument())
    try next.store.dispatch(Command("reopenClosedWindow"))
    let s = next.store.state
    XCTAssertEqual(s.splits.values.first?.tabIds.compactMap { s.tabs[$0]?.pinKeyOrId }, [left, right])
    XCTAssertEqual(s.groups.values.first(where: { $0.pinned })?.tabIds.compactMap { s.tabs[$0]?.pinKeyOrId }, [member])
    try await next.syncPins(folder)
    try await b.syncPins(folder)
    XCTAssertEqual(b.store.state.tabs.values.filter { b.store.state.inPinnedContainer($0.id) }.map(\.pinKeyOrId).sorted(), expected)
  }
}

extension PrimaryReviewTests {
  func testReviewPinsClosingOnlyWindowOfOneProfile() async throws {
    let (a, b, folder) = try await pair()
    let x = try a.pin("guide")
    let y = try b.pin("guide/#other", row: true)
    let window = a.window
    let work = try a.work()
    try a.store.dispatch(Command("createWindow", [["profileId": .string(work), "url": "https://work.example"]]))
    try await a.syncPins(folder)
    try await b.syncPins(folder)
    try await a.syncPins(folder)
    let both = [x, y].sorted()
    XCTAssertEqual(a.pins(), both)
    try a.store.dispatch(Command("commitChromeWindowClose", [.string(window)]))
    XCTAssertEqual(a.store.state.windows.count, 1)
    XCTAssertEqual(a.store.state.parkedPins["default"]?.tabs.map(\.id).sorted(), both)
    try await a.syncPins(folder)
    try await b.syncPins(folder)
    XCTAssertEqual(b.pins(), both)
    try a.store.dispatch(Command("createWindow", [["profileId": "default"]]))
    XCTAssertEqual(a.pins(), both)
  }
}

extension PrimaryReviewTests {
  func testStagedUpgradeAndUnpin() async throws {
    for beforeSync in [true, false] {
      let (a, b, folder) = try await pair()
      let c = ReviewPeer("c")
      try c.store.dispatch(Command("createWindow"))
      let x = try a.pin("guide")
      let y = try a.pin("guide/#end", row: true)
      for peer in [a, b, c] { try await peer.syncPins(folder) }
      a.states["pins"]?.unknown["pinKeysChecked"] = nil
      b.states["pins"]?.unknown["pinKeysChecked"] = nil
      var doc = a.store.sessionDocument()
      if beforeSync {
        try a.store.dispatch(Command("togglePin", [.string(y)]))
        doc = a.store.sessionDocument()
      } else {
        doc.tabs[y] = nil
        var window = try XCTUnwrap(doc.windows[a.window]?.object)
        window["tabIds"] = JSONValue(a.store.state.windows[a.window]!.tabIds.filter { $0 != y })
        doc.windows[a.window] = .object(window)
      }
      let next = try a.restarted(doc, elapsed: 604_800_000)
      try await next.syncPins(folder)
      XCTAssertEqual(next.states["pins"]?.unknown["pinKeysChecked"], true)
      if !beforeSync {
        XCTAssertEqual(next.pins(), [x, y].sorted())
        let row = try next.pinnedID(y)
        XCTAssertEqual(next.store.state.tabs[row]?.pinnedAsRow, true)
        try next.store.dispatch(Command("togglePin", [.string(row)]))
      }
      let final = try next.restarted(next.store.sessionDocument())
      for peer in [final, b, c] {
        try await peer.syncPins(folder)
        XCTAssertEqual(peer.pins(), [x])
      }
      let files = await folder.read("pins", []).present
      for _ in 0..<10 {
        for peer in [final, b, c] {
          try await peer.syncPins(folder)
          XCTAssertEqual(peer.pins(), [x])
        }
      }
      let after = await folder.read("pins", []).present
      XCTAssertEqual(after, files)
    }
  }

  func testRestoreOffKeepsFolderTwinsAndNestedMembers() throws {
    let a = ReviewPeer("a")
    try a.store.dispatch(Command("createWindow"))
    let x = try a.pin("doc")
    let y = try a.pin("doc/#end")
    try a.store.dispatch(Command("newTileFolder", [JSONValue([x, y]), "Guides"]))
    let z = try a.open("doc")
    let w = try a.open("doc")
    let parent = try XCTUnwrap(a.store.dispatch(Command("groupTabs", [JSONValue([z]), ["name": "Parent"]])).result?.string)
    let child = try XCTUnwrap(a.store.dispatch(Command("groupTabs", [JSONValue([w]), ["name": "Child"]])).result?.string)
    try a.store.dispatch(Command("moveGroup", [.string(child), ["pinned": true, "parentId": .string(parent)]]))
    var doc = a.store.sessionDocument()
    doc.settings = ["restoreSession": false]
    try a.store.transact { session in
      let data = try XCTUnwrap(session.loadSessionData(doc.json(), downloads: nil))
      let park = try XCTUnwrap(data.parkedPins?["default"])
      XCTAssertEqual(park.tabs.map(\.id).sorted(), [x, y, z, w].sorted())
      XCTAssertEqual(park.tabs.compactMap { $0.snapshot.tileFolder?.name }, ["Guides", "Guides"])
      XCTAssertEqual(park.groups.first { $0.id == child }?.parentId, parent)
    }
  }
}

extension PrimaryReviewTests {
  func testOlderWriterTombstoneWinsOverUpgrade() async throws {
    let (a, b, folder) = try await pair()
    let x = try a.pin("same")
    let y = try a.pin("same", row: true)
    try await a.syncPins(folder)
    try await b.syncPins(folder)
    try b.store.dispatch(Command("closeWindow", [.string(b.window)]))
    XCTAssertEqual(b.pins(), [x, y].sorted())
    var doc = b.store.sessionDocument()
    var park = try XCTUnwrap(doc.parkedPins["default"]?.object)
    park["tabs"] = .array(try XCTUnwrap(park["tabs"]?.array).filter { $0["id"] != .string(y) })
    doc.parkedPins["default"] = .object(park)
    let old = try b.restarted(doc)
    let state = try XCTUnwrap(old.states["pins"])
    let adapters = [PinnedRowsAdapter(store: old.store, profileId: "default") as SyncAdapter,
      PinnedAdapter(store: old.store, profileId: "default")]
    _ = try await publish(state, adapters, old.clock, old.device, 1_800_000_000_000)
    try await flush(state, folder, "pins", old.device, 1_800_000_000_000)
    XCTAssertEqual(state.records["pin:t:" + y]?.v, .null)
    a.states["pins"]?.unknown["pinKeysChecked"] = nil
    try await a.syncPins(folder)
    XCTAssertEqual(a.pins(), [x])
  }
}

extension PrimaryReviewTests {
  func testSharedAddressUpgradeOnTwoPeers() async throws {
    let (a, b, folder) = try await pair()
    var expected = [String]()
    var rows = Set<String>()
    for i in 0..<120 {
      let key = try a.pin("page-\(i % 30)/#\(i)", row: i >= 60)
      expected.append(key)
      if i >= 60 { rows.insert(key) }
    }
    for peer in [a,b,a] { try await peer.syncPins(folder) }
    var upgrading = [ReviewPeer]()
    for peer in [a,b] {
      let window = peer.window
      let target = try peer.work()
      try peer.store.dispatch(Command("createWindow", [["profileId": .string(target), "url": "https://work.example"]]))
      try peer.store.dispatch(Command("commitChromeWindowClose", [.string(window)]))
      var doc = peer.store.sessionDocument()
      var park = try XCTUnwrap(doc.parkedPins["default"]?.object)
      let tabs = try XCTUnwrap(park["tabs"]?.array)
      park["tabs"] = .array(Array(tabs.prefix(30)))
      doc.parkedPins["default"] = .object(park)
      peer.states["pins"]?.unknown["pinKeysChecked"] = nil
      let next = try peer.restarted(doc)
      XCTAssertEqual(next.pins().count, 30)
      upgrading.append(next)
    }
    let before = await folder.read("pins", []).files.count
    for _ in 0..<3 {
      for peer in upgrading {
        try await peer.syncPins(folder)
        XCTAssertEqual(peer.pins(), expected.sorted())
        XCTAssertEqual(peer.states["pins"]?.unknown["pinKeysChecked"], true)
        let parked = peer.store.state.parkedPins["default"]?.tabs ?? []
        XCTAssertEqual(Set(parked.filter { $0.snapshot.pinnedAsRow == true }.map(\.id)), rows)
      }
    }
    let after = await folder.read("pins", []).files.count
    XCTAssertEqual(after, before)
  }
}
