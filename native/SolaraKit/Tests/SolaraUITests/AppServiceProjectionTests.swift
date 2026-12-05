import SolaraModel
import SolaraStore
import SolaraUI
import Testing

@Suite struct AppServiceProjectionTests {
  @Test func scriptStateReadsNativeLoadingWithoutAnEcho() throws {
    let state = try BrowserState(stateJSON: [
      "windowOrder": ["w"],
      "windows": ["w": ["id": "w", "profileId": "default", "tabIds": ["t"]]],
      "tabs": ["t": ["id": "t", "windowId": "w", "profileId": "default"]],
      "live": ["t": ["isLoading": true]],
    ])
    let windows = try #require(ScriptState.build(state)["windows"] as? [[String: Any]])
    let tabs = try #require(windows.first?["tabs"] as? [[String: Any]])
    #expect(tabs.first?["loading"] as? Bool == true)
  }

  @Test func appPreferencesUseEffectiveSettingsAndOnlyProjectChangedValues() throws {
    var projection = AppPreferenceProjection()
    let defaults = try BrowserState(stateJSON: [:]).settings
    let first = projection.adopt(defaults)
    #expect(first.appearance == defaults.string("appearance"))
    #expect(first.thinScrollBars == (defaults.string("pageScrollBars") == "thin"))
    #expect(projection.adopt(defaults).appearance == nil)
    let changed = try BrowserState(stateJSON: ["settings": ["appearance": "dark", "pageScrollBars": "thin"]]).settings
    let update = projection.adopt(changed)
    #expect(update.appearance == "dark")
    #expect(update.thinScrollBars == true)
    #expect(projection.adopt(changed).thinScrollBars == nil)
  }

  @MainActor @Test func nativeNotificationDeliveryWaitsForThePreviousReply() async {
    let (delivered, observations) = AsyncStream<Int>.makeStream()
    var replies: [() -> Void] = []
    let queue = NotificationDeliveryQueue<Int> { event, done in
      replies.append(done)
      observations.yield(event)
    }
    var events = delivered.makeAsyncIterator()
    queue.enqueue(1)
    queue.enqueue(2)
    #expect(await events.next() == 1)
    #expect(replies.count == 1)
    replies.removeFirst()()
    #expect(await events.next() == 2)
    replies.removeFirst()()
    observations.finish()
  }

  @Test func notificationDoesNotActivateAClosingWindow() throws {
    let state = try BrowserState(stateJSON: [
      "windowOrder": ["retiring", "live"],
      "windows": ["retiring": ["id": "retiring", "profileId": "default", "tabIds": ["t"]], "live": ["id": "live", "profileId": "default"]],
      "tabs": ["t": ["id": "t", "windowId": "retiring", "profileId": "default"]],
    ])
    #expect(AppStartupPolicy.notificationTarget(
      state: state, action: "click", tabId: "t", windowId: "live", closing: ["retiring"]
    ) == .window("live"))
  }

  @Test func settingsProfileRowsUseNativeOrderAndDataOwnership() {
    let owner = ProfileSummary(id: "owner", name: "Owner", color: .blue)
    let work = ProfileSummary(id: "work", name: "New name", color: .green, dataId: owner.id)
    let rows = SyncState.localProfileRows([work, owner], flags: ["work": true])
    #expect(rows.map(\.id) == ["work", "owner"])
    #expect(rows.first?.badge.name == "New name")
    #expect(rows.first?.sharesDataWith == "Owner")
    #expect(rows.first?.synced == true)
    #expect(rows.last?.synced == nil)
  }

  @Test func remoteTabsPresentationIsScopedToTheProfileAndRetainsDeviceOrder() {
    let tabs = RemoteTabsPresentation(records: [
      "work": [
        ["deviceId": "2", "name": "Second", "tabs": [["u": "https://second.example/", "t": "Second tab"]]],
        ["deviceId": "1", "name": "First", "tabs": [["u": "https://first.example/"]]],
        ["deviceId": "local", "name": "Local", "tabs": [["u": "https://local.example/"]]],
        ["deviceId": "removed", "name": "Removed", "tabs": [["u": "https://removed.example/"]]],
      ],
    ], names: ["2": "Second", "1": "", "local": "Local"], current: "local")
    #expect(tabs.devices(for: "personal").isEmpty)
    #expect(tabs.devices(for: "work").map(\.name) == ["Second", "First"])
    #expect(tabs.devices(for: "work").last?.tabs.first?.title == "https://first.example/")
  }
}

@Suite struct ExternalLinkDeliveryTests {
  @Test func explicitLinkRouteTargetsTheWorkWindowEvenWhenProfilesShareData() throws {
    let store = try linkStore(shared: true)
    let personal = try #require(store.dispatch(Command("createWindow", [["profileId": "default"]])).result?.string)
    let work = try #require(store.dispatch(Command("createWindow", [["profileId": "work"]])).result?.string)
    try store.dispatch(Command("setFocusedWindow", [.string(personal)]))
    let url = "https://fixture.invalid/work"
    try store.transact { session in
      #expect(session.openExternalLinks([url], engineProfile: nil, profileId: "work",
        adoptIds: [], dismissed: [], pointer: nil) == work)
    }
    #expect(store.state.ui.focusedWindowId == work)
    let landed = store.state.tabs.values.filter { $0.navigation?.url == url }
    #expect(landed.map(\.profileId) == ["work"])
    #expect(landed.map(\.windowId) == [work])
  }

  @Test func explicitLinkRouteCreatesItsOwnWindowWhenTheMatchingWindowIsClosing() throws {
    let store = try linkStore(shared: true)
    let personal = try #require(store.dispatch(Command("createWindow", [["profileId": "default"]])).result?.string)
    let work = try #require(store.dispatch(Command("createWindow", [["profileId": "work"]])).result?.string)
    try store.dispatch(Command("setWindowClosing", [.string(work), true]))
    let url = "https://fixture.invalid/new-work-window"
    var focus: String?
    try store.transact { session in
      focus = session.openExternalLinks([url], engineProfile: nil, profileId: "work",
        adoptIds: [], dismissed: [], pointer: nil)
    }
    let replacement = try #require(focus)
    #expect(replacement != personal && replacement != work)
    #expect(store.state.windows[replacement]?.profileId == "work")
    #expect(store.state.activeTab(replacement)?.navigation?.url == url)
  }

  @Test func explicitLinkRouteDropsAProfileRetiredAfterAdmission() throws {
    let store = try linkStore(shared: false)
    let personal = try #require(store.dispatch(Command("createWindow", [["profileId": "default"]])).result?.string)
    let url = "https://fixture.invalid/retired"
    let receipt = ExternalLinkDelivery(ownership: 1, settings: store.state.settings)
    let admitted = receipt.admit([url])
    try store.dispatch(Command("deleteProfile", ["work"]))
    let links = try #require(receipt.deliver(admitted, ownership: 1, settings: store.state.settings))
    let before = store.state
    try store.transact { session in
      #expect(session.openExternalLinks(links, engineProfile: nil, profileId: "work",
        adoptIds: [], dismissed: [], pointer: nil) == nil)
    }
    #expect(store.state == before)
    #expect(store.state.ui.focusedWindowId == personal)
    #expect(!store.state.tabs.values.contains { $0.navigation?.url == url })
  }

  private func linkStore(shared: Bool) throws -> Store {
    var work: JSONObject = ["id": "work", "name": "Work"]
    if shared { work["dataId"] = "default" }
    return Store(state: try BrowserState(stateJSON: [
      "profiles": ["default": ["id": "default", "name": "Personal"], "work": .object(work)],
      "profileOrder": ["default", "work"],
      "settings": ["openLinksInLittleSolara": false],
    ]))
  }

  @Test func externalURLPolicyMatchesChromiumSchemeParsing() {
    let settings = Settings.hydrated(from: nil)
    for url in [
      "javascript:void(0)", "JaVaScRiPt://%0Avoid(0)", "  javascript:void(0)", "\u{1}javascript:void(0)",
      "java\tscript:void(0)", "java\nscript://x%0Avoid(0)", "jav\rascript:void(0)",
    ] {
      #expect(!ExternalLinkDelivery.permits(url, settings: settings))
    }
    for url in [
      "https://example.com/javascript:x", "example.com", "about:blank", "javascript tutorial",
      "%6Aavascript:void(0)", "file:///fixture/javascript:x",
    ] {
      #expect(ExternalLinkDelivery.permits(url, settings: settings))
    }
  }

  @Test func blockedInputsStayBlockedAndDeliveryRechecksSettingsAndOwner() throws {
    let blocked = try BrowserState(stateJSON: [:]).settings
    let allowed = try BrowserState(stateJSON: ["settings": ["allowJavaScriptFromAppleEvents": true]]).settings
    let script = "JaVa\tScRiPt:void(0)"
    let valid = "https://trusted.example/"
    let receipt = ExternalLinkDelivery(ownership: 1, settings: blocked)
    let waiting = receipt.admit([script, valid])
    #expect(waiting == [valid])
    #expect(receipt.deliver(waiting, ownership: 1, settings: allowed) == [valid])
    #expect(receipt.deliver(waiting, ownership: 2, settings: allowed) == nil)
    let store = Store(
      state: BrowserState(settings: allowed), memory: StoreMemory(ids: IdSource(launch: "pending-links")),
      checksInvariants: true, clock: { 1_000 })
    let fallback = try #require(store.dispatch(Command("createWindow")).result?.string)
    let retiring = try #require(store.dispatch(Command("createWindow")).result?.string)
    try store.dispatch(Command("setFocusedWindow", [.string(retiring)]))
    try store.dispatch(Command("setWindowClosing", [.string(retiring), true]))
    if let links = receipt.deliver(waiting, ownership: 2, settings: store.state.settings) {
      try store.transact { session in
        _ = session.openExternalLinks(links, engineProfile: nil, adoptIds: [], dismissed: [], pointer: nil)
      }
    }
    #expect(!store.state.tabs.keys.contains { store.state.tabs[$0]?.navigation?.url == valid })
    let current = ExternalLinkDelivery(ownership: 2, settings: store.state.settings)
    let links = try #require(current.deliver([valid], ownership: 2, settings: store.state.settings))
    var focused: String?
    try store.transact { session in
      focused = session.openExternalLinks(links, engineProfile: nil, adoptIds: [], dismissed: [], pointer: nil)
    }
    #expect(focused == fallback)
    #expect(store.state.ui.focusedWindowId == fallback)
    let targets = store.state.tabs.keys.compactMap { store.state.tabs[$0] }.filter { $0.navigation?.url == valid }
    #expect(targets.map(\.windowId) == [fallback])
    let permissive = ExternalLinkDelivery(ownership: 2, settings: allowed)
    #expect(permissive.deliver([script, valid], ownership: 2, settings: blocked) == [valid])
  }
}
