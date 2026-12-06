import Foundation
import SolaraModel
import SolaraPersistence
import SolaraStore
import Testing

@Suite struct LaunchBackdropPersistenceTests {
  @Test func rowsAndShadowUseTheCurrentProfileThemeAtExport() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let launch = try open(folder)
    let store = store(for: launch)
    let writer = PersistenceWriter(store: store, database: launch.database, folder: folder, persisted: launch.persisted)
    defer { writer.freeze() }
    let id = try #require(try store.dispatch(Command("createWindow", [["url": "https://example.com/"]])).result?.string)
    try store.dispatch(Command("setFocusedWindow", [.string(id)]))
    #expect(writer.flush(timeout: 5) == .saved)
    let first = try JSONValue.parse(Data(contentsOf: folder.session))["launchBackdrop"]
    #expect(first != nil && first != .null)
    #expect(try launch.database.load().workspace?.values["launchBackdrop"].flatMap { try? JSONValue.parse($0) } == first)
    try store.dispatch(Command("updateProfile", ["default", ["color": "blue"]]))
    try store.updateAppAppearance(true)
    #expect(writer.flush(timeout: 5) == .saved)
    let second = try JSONValue.parse(Data(contentsOf: folder.session))["launchBackdrop"]
    #expect(second?["dark"] == .bool(true))
    #expect(second != first)
    #expect(try launch.database.load().workspace?.values["launchBackdrop"].flatMap { try? JSONValue.parse($0) } == second)
    try store.updateAppAppearance(false)
    #expect(writer.flush(timeout: 5) == .saved)
    let third = try JSONValue.parse(Data(contentsOf: folder.session))["launchBackdrop"]
    #expect(third?["dark"] == .bool(false))
    #expect(third != second)
    #expect(try launch.database.load().workspace?.values["launchBackdrop"].flatMap { try? JSONValue.parse($0) } == third)
  }

  @Test func launchLookOrdersPublicTabsAndRetainsScopedFaviconSeeds() throws {
    let store = Store()
    let first = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.example/#part"]])).result?.string)
    let focused = try #require(try store.dispatch(Command("createWindow", [["url": "https://two.example/"]])).result?.string)
    let hidden = try #require(try store.dispatch(Command("createWindow", [["url": "https://private.example/", "incognito": true]])).result?.string)
    let a = try #require(store.state.windows[first]?.tabIds.first)
    let b = try #require(store.state.windows[focused]?.tabIds.first)
    let privateTab = try #require(store.state.windows[hidden]?.tabIds.first)
    _ = try store.dispatch(Command("setFocusedWindow", [.string(focused)]))
    let peek = try #require(try store.dispatch(Command("openPeek", [.string(b), "https://peek.example/"])).result?.string)
    var state = store.state
    state.live[a] = PageLiveFacts(themeColor: "#123456")
    state.live[b] = PageLiveFacts(themeColor: "#234567")
    state.live[privateTab] = PageLiveFacts(themeColor: "#345678")
    state.live[peek] = PageLiveFacts(themeColor: "#456789")
    let image = "data:image/png;base64,AAAA"
    let seed: JSONValue = ["images": [.string(image)],
      "profiles": ["": ["pages": ["https://one.example/": 0], "srcs": [:]]],
      "themes": ["0": ["kind": "template"]]]
    let text = LaunchPageTheme.document(state: state, seed: seed) { tabs in
      #expect(tabs.map(\.id) == [b, a])
      return [b: image, privateTab: "data:image/png;base64,PRIVATE", peek: "data:image/png;base64,PEEK"]
    }
    let look = try JSONValue.parse(text)
    #expect(look["version"] == 2)
    #expect(look["themes"]?.array?.compactMap { $0["tab"]?.string } == [b, a])
    #expect(look["themes"]?.array?.last?["page"] == "https://one.example/")
    #expect(look["favicons"]?["images"]?.array == [.string(image)])
    let icon = LaunchPageTheme.seededFavicon(look["favicons"], engine: "", key: "https://one.example/", source: false)
    #expect(icon?.uri == image)
    #expect(LaunchPageTheme.seededFavicon(look["favicons"], engine: "incognito:w@default", key: "https://one.example/", source: false) == nil)
    #expect(!text.contains("private.example"))
    #expect(!text.contains("peek.example"))
  }

  @Test func launchFaviconDocumentIsBoundedAndDeduplicated() throws {
    let store = Store()
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.example/"]])).result?.string)
    for index in 0..<150 {
      _ = try store.dispatch(Command("newTab", [.string(window), ["url": .string("https://site\(index).example/")]]))
    }
    let look = try JSONValue.parse(LaunchPageTheme.document(state: store.state, seed: nil) { tabs in
      Dictionary(uniqueKeysWithValues: tabs.enumerated().map { (i, tab) in
        (tab.id, "data:image/png;base64," + String(i / 2) + String(repeating: "A", count: 16 * 1024 - 32))
      })
    })
    let favicons = try #require(look["favicons"])
    let entries = try #require(favicons["images"]?.array)
    let images = entries.compactMap(\.string)
    #expect(favicons.text().utf8.count <= 1024 * 1024)
    #expect(Set(images).count == images.count)
    #expect(images.count >= 50)
    #expect(images.count < 75)
  }

  @Test func addingAnAliasPreservesExistingFaviconSeedsAcrossSaves() throws {
    let store = Store()
    let added = "https://example.test/page-241"
    let original = "https://example.test/page-1"
    let window = try #require(try store.dispatch(Command("createWindow", [["url": .string(added)]])).result?.string)
    let addedTab = try #require(store.state.windows[window]?.tabIds.first)
    var pages = JSONObject()
    for index in 1...240 {
      let page = "https://example.test/page-\(index)"
      _ = try store.dispatch(Command("newTab", [.string(window), ["url": .string(page)]]))
      pages[page] = 0
    }
    let png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGMwzVz9HwAEaQJJI2pJAAAAAABJRU5ErkJggg=="
    let seed: JSONValue = ["images": [.string(png)], "profiles": ["": ["pages": .object(pages), "srcs": [:]]]]
    let firstSave = try JSONValue.parse(LaunchPageTheme.document(state: store.state, seed: seed) { _ in [addedTab: png] })
    let saved = try #require(firstSave["favicons"])
    #expect(saved["profiles"]?[""]?["pages"]?.object?.count == 241)
    #expect(saved["images"]?.array == [.string(png)])

    let secondSave = try JSONValue.parse(LaunchPageTheme.document(state: store.state, seed: saved) { _ in [:] })
    for favicons in [saved, try #require(secondSave["favicons"])] {
      #expect(LaunchPageTheme.seededFavicon(favicons, engine: "", key: original, source: false)?.uri == png)
      #expect(LaunchPageTheme.seededFavicon(favicons, engine: "", key: added, source: false)?.uri == png)
    }
  }
}
