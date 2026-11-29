import Foundation
import SolaraModel
import SolaraStore
import Testing
@testable import SolaraUI

@Suite struct PageHostContextTests {
  @Test func cachedOverlayRetainsRevisionBeforeAttachment() {
    let cached: JSONValue = ["navigationSeq": 0, "contextRevision": 12, "wasNewTab": true,
      "newTabShownUrl": "https://page.example/", "appDark": true]
    let context = PageHostContext.initial(navigationSeq: 0, wasNewTab: false, cached: cached)
    #expect(context.contextRevision == 12)
    #expect(context.wasNewTab)
    #expect(context.newTabShownUrl == "https://page.example/")
  }

  @Test func staleCachedNavigationCannotSeedAnotherRequest() {
    let cached: JSONValue = ["navigationSeq": 3, "contextRevision": 12, "wasNewTab": true,
      "newTabShownUrl": "https://old.example/"]
    let context = PageHostContext.initial(navigationSeq: 4, wasNewTab: false, cached: cached)
    #expect(context.navigationSeq == 4)
    #expect(context.contextRevision == 0)
    #expect(!context.wasNewTab)
    #expect(context.newTabShownUrl == nil)
  }

  @Test func explicitNullContextSurvivesAppearanceProps() {
    let cached: JSONValue = ["navigationSeq": nil, "contextRevision": 13, "wasNewTab": true,
      "newTabShownUrl": nil, "appDark": false, "appearance": "dark"]
    let context = PageHostContext.initial(navigationSeq: nil, wasNewTab: false, cached: cached)
    #expect(context.navigationSeq == nil)
    #expect(context.contextRevision == 13)
    #expect(context.wasNewTab)
    #expect(context.newTabShownUrl == nil)
  }

  @Test func malformedCachedContextNeverBecomesAuthority() {
    let invalid: [JSONValue] = [
      ["navigationSeq": 0, "contextRevision": -1, "wasNewTab": true, "newTabShownUrl": "overlay"],
      ["navigationSeq": 0, "contextRevision": 1.5, "wasNewTab": true, "newTabShownUrl": "overlay"],
      ["navigationSeq": 0, "contextRevision": .number(.infinity), "wasNewTab": true, "newTabShownUrl": "overlay"],
      ["navigationSeq": 0, "contextRevision": 9_007_199_254_740_992, "wasNewTab": true, "newTabShownUrl": "overlay"],
      ["navigationSeq": -1, "contextRevision": 1, "wasNewTab": true, "newTabShownUrl": "overlay"],
      ["navigationSeq": 0, "contextRevision": 1, "wasNewTab": "true", "newTabShownUrl": "overlay"],
      ["navigationSeq": 0, "contextRevision": 1, "wasNewTab": true, "newTabShownUrl": 4],
      ["navigationSeq": 0, "contextRevision": 1, "wasNewTab": true],
    ]
    for value in invalid {
      #expect(PageHostContext(json: value) == nil)
      let context = PageHostContext.initial(navigationSeq: 0, wasNewTab: false, cached: value)
      #expect(context.contextRevision == 0)
      #expect(context.newTabShownUrl == nil)
    }
  }
}

@MainActor
@Suite struct PageHostInitialContextTests {
  @Test func compatibleHostHandoffRetiresOnceAndReplacementStaysCurrent() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
    let result = try store.dispatch(Command("createWindow", [["url": "https://page.example/"]]))
    let window = try #require(result.result?.string)
    let id = try #require(store.state.windows[window]?.tabIds.first)
    let owner = NSObject()
    let replacement = NSObject()
    let sequence = store.state.tabs[id]?.navigation.flatMap { Int(exactly: $0.seq) }
    let context = PageHostContext.initial(navigationSeq: sequence, wasNewTab: false, cached: nil)
    let issuer = PageIssuer(store: store, registry: PageRegistry())
    var transfers = 0
    let source = issuer.attach(tabId: id, engine: .chromium, host: .reactNative, owner: owner,
      context: context, onTransfer: { transfers += 1 }, perform: { _, finish in finish(.success(.null)) })
    let first = try #require(source)
    let destination = issuer.attach(tabId: id, engine: .chromium, host: .pooled, owner: replacement,
      context: context, onTransfer: { transfers += 1 }, perform: { _, finish in finish(.success(.null)) })
    let second = try #require(destination)
    issuer.retire(first)
    #expect(transfers == 1)
    #expect(first.retired)
    #expect(issuer.binding(identity: first.identity) == nil)
    #expect(issuer.binding(identity: second.identity) === second)

    try store.dispatch(Command("updateTab", [.string(id), ["engine": "webkit"]]))
    issuer.retire(second)
    issuer.retire(second)
    #expect(transfers == 1)
    #expect(second.retired)
    #expect(issuer.binding(identity: second.identity) == nil)
  }

  @Test func movingLastPageArmsTransferBeforeItsWindowCloses() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
    let first = try store.dispatch(Command("createWindow", [["url": "https://page.example/"]]))
    let source = try #require(first.result?.string)
    let id = try #require(store.state.windows[source]?.tabIds.first)
    let second = try store.dispatch(Command("createWindow", []))
    let destination = try #require(second.result?.string)
    let sequence = store.state.tabs[id]?.navigation.flatMap { Int(exactly: $0.seq) }
    let context = PageHostContext.initial(navigationSeq: sequence, wasNewTab: false, cached: nil)
    let issuer = PageIssuer(store: store, registry: PageRegistry())
    let owner = NSObject()
    var preparations = 0
    let attached = issuer.attach(tabId: id, engine: .chromium, host: .reactNative, owner: owner,
      context: context, onTransfer: { preparations += 1 }, perform: { _, finish in finish(.success(.null)) })
    let binding = try #require(attached)
    issuer.prepareWindowTransfers(source)
    #expect(preparations == 0)

    try store.dispatch(Command("moveTabsToWindow", [[.string(id)], .string(destination)]))
    #expect(store.state.windows[source] == nil)
    #expect(store.state.tabs[id]?.windowId == destination)
    issuer.prepareWindowTransfers(source)
    issuer.prepareWindowTransfers(source)
    #expect(preparations == 1)
    #expect(!binding.retired)
    issuer.retire(binding)
    #expect(preparations == 1)
    #expect(binding.retired)
  }

  @Test func cachedOverlayReachesFirstNativeIssueOnBothEngines() throws {
    for engine in [PageEngine.chromium, .webKit] {
      let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
      let creation = try store.dispatch(Command("createWindow", [["url": "https://page.example/"]]))
      let window = try #require(creation.result?.string)
      let first = store.state.windows[window]?.tabIds.first
      let id = try #require(first)
      if engine == .webKit { try store.dispatch(Command("updateTab", [.string(id), ["engine": "webkit"]])) }
      let sequence = store.state.tabs[id]?.navigation.flatMap { Int(exactly: $0.seq) }
      let cached: JSONValue = ["navigationSeq": sequence.map { JSONValue($0) } ?? .null,
        "contextRevision": 12, "wasNewTab": true, "newTabShownUrl": "https://page.example/"]
      let context = PageHostContext.initial(navigationSeq: sequence, wasNewTab: false, cached: cached)
      let owner = NSObject()
      let issuer = PageIssuer(store: store, registry: PageRegistry())
      let attached = issuer.attach(tabId: id, engine: engine, host: .pooled, owner: owner,
        context: context, perform: { _, finish in finish(.success(.null)) })
      let binding = try #require(attached)
      let reported = issuer.report(binding, report: ["type": "ready", "browserId": 3])
      #expect(reported)
      let candidate = issuer.preview(binding)
      let prepared = try #require(candidate)
      #expect(prepared.guardValue.contextRevision == 12)
      #expect(prepared.actions.array?.first?["type"]?.string == "clearNewTabShown")
      let accepted = issuer.follow(binding)
      #expect(accepted)
      let shown = binding.context.newTabShownUrl
      #expect(shown == nil)
    }
  }
}
