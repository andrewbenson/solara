import SolaraModel
@testable import SolaraStore
import Testing

struct PinIdentityReproTests {
  @Test(arguments: ["https://guide.example/doc", "https://guide.example/doc/#part"])
  func sameAddressKeepsDistinctIdentities(home: String) throws {
    let store = Store()
    let window = try #require(try store.dispatch(Command("createWindow")).result?.string)
    let id = try #require(try store.dispatch(Command("newTab", [.string(window), ["url": "https://guide.example/doc"]])).result?.string)
    try store.dispatch(Command("togglePin", [.string(id)]))
    let live = store.state
    let w = try #require(live.windows[window])
    var row = try #require(live.tabs[id])
    row.id = "local-row"
    row.pinKey = "remote-row"
    row.pinnedAsRow = true
    row.pinnedUrl = home
    row.url = home
    var second = live
    second.tabs[id] = nil
    second.tabs[row.id] = row
    second.windows[window]?.tabIds = w.tabIds.map { $0 == id ? row.id : $0 }
    let other = try #require(second.windows[window])
    let expected = Set([id, row.pinKeyOrId])
    try store.transact { session in
      let a = session.sectionOf(live, w, "default", [])
      let b = session.sectionOf(second, other, "default", [])
      for sections in [[a, b], [b, a]] {
        #expect(Set(session.union(sections).items.map(\.tab.pinKeyOrId)) == expected)
      }
      let replaced = session.conform(second, window, "default", a)
      #expect(replaced.tabs[row.id]?.pinKeyOrId != id)
      let parked = session.parkWindowPins(second.parkedPins, other, second)
      let combined = session.parkWindowPins(parked, w, live)
      #expect(Set(combined["default"]!.tabs.map(\.id)) == expected)
      var mixed = live
      mixed.parkedPins = parked
      let adopted = session.adoptParkedPins(mixed, window, "default")
      #expect(Set(adopted.tabs.values.filter(\.pinned).map(\.pinKeyOrId)) == expected)
    }
  }
}

extension PinIdentityReproTests {
  @Test func adoptReusesLiveSplitPaneAndExtractionPrefersLive() throws {
    let store = Store()
    let window = try #require(try store.dispatch(Command("createWindow")).result?.string)
    let ids = try ["one", "two"].map { path in
      try #require(try store.dispatch(Command("newTab", [.string(window), ["url": .string("https://guide.example/" + path)]])).result?.string)
    }
    try store.dispatch(Command("pinTabs", [JSONValue(ids), true, true]))
    try store.dispatch(Command("createSplit", [JSONValue(ids), "vertical"]))
    try store.transact { session in
      var mixed = session.state
      let w = try #require(mixed.windows[window])
      mixed.parkedPins = session.parkWindowPins(mixed.parkedPins, w, mixed)
      mixed.splits = Table()
      mixed.tabs[ids[1]] = nil
      mixed.windows[window]?.tabIds.removeAll { $0 == ids[1] }
      mixed.tabs[ids[0]]?.customTitle = "Live"
      let values = try PinnedSync.pinnedValues(mixed, "default", PinnedLookups(base: { _ in nil })).values
      #expect(values.first { $0.key == "pin:t:" + ids[0] }?.value["t"] == "Live")
      let adopted = session.adoptParkedPins(mixed, window, "default")
      #expect(adopted.tabs.values.filter(\.pinned).count == 2)
      #expect(adopted.splits.values.first?.tabIds == ids)
    }
  }
}
