import SolaraModel
import Testing
@testable import SolaraStore

@MainActor
struct OwnedStoreStartupTests {
  @Test func stoppingDuringInitialDeliveryDetachesBeforeOwnershipReturns() {
    let oldOpened = NativeStoreHandle.opened
    let oldOwnership = NativeStoreHandle.ownsWorkspace
    let oldResolve = NativeStoreHandle.resolve
    let startup = OwnedStoreStartup()
    defer {
      startup.stop()
      NativeStoreHandle.opened = oldOpened
      NativeStoreHandle.resolve = oldResolve
      NativeStoreHandle.ownsWorkspace = oldOwnership
    }
    let store = Store(state: BrowserState())
    NativeStoreHandle.opened = true
    NativeStoreHandle.ownsWorkspace = true
    NativeStoreHandle.resolve = { store }
    var starts = 0
    var stops = 0
    startup.install { _, _ in
      starts += 1
      startup.stop()
      return { stops += 1 }
    }
    NativeStoreHandle.ownsWorkspace = false
    NativeStoreHandle.ownsWorkspace = true
    #expect(starts == 1)
    #expect(stops == 1)
  }

  @Test func ownershipChangeDuringCleanupCannotStartAnObsoleteOwner() {
    let oldOpened = NativeStoreHandle.opened
    let oldOwnership = NativeStoreHandle.ownsWorkspace
    let oldResolve = NativeStoreHandle.resolve
    let startup = OwnedStoreStartup()
    defer {
      startup.stop()
      NativeStoreHandle.opened = oldOpened
      NativeStoreHandle.resolve = oldResolve
      NativeStoreHandle.ownsWorkspace = oldOwnership
    }
    let original = Store(state: BrowserState())
    let obsolete = Store(state: BrowserState())
    let replacement = Store(state: BrowserState())
    NativeStoreHandle.opened = true
    NativeStoreHandle.ownsWorkspace = true
    NativeStoreHandle.resolve = { original }
    var starts: [Store] = []
    var stops: [Store] = []
    startup.install { store, _ in
      starts.append(store)
      return {
        stops.append(store)
        if store === original { NativeStoreHandle.resolve = { replacement } }
      }
    }
    NativeStoreHandle.resolve = { obsolete }
    #expect(starts.map(ObjectIdentifier.init) == [original, replacement].map(ObjectIdentifier.init))
    startup.stop()
    #expect(stops.map(ObjectIdentifier.init) == [original, replacement].map(ObjectIdentifier.init))
  }

  @Test func failedOwnershipCannotDeliverIntoReplacementStartup() throws {
    let oldOpened = NativeStoreHandle.opened
    let oldOwnership = NativeStoreHandle.ownsWorkspace
    let oldResolve = NativeStoreHandle.resolve
    let startup = OwnedStoreStartup()
    defer {
      startup.stop()
      NativeStoreHandle.opened = oldOpened
      NativeStoreHandle.resolve = oldResolve
      NativeStoreHandle.ownsWorkspace = oldOwnership
    }
    NativeStoreHandle.ownsWorkspace = false
    NativeStoreHandle.opened = false
    let failed = Store(state: BrowserState())
    let replacement = Store(state: BrowserState())
    NativeStoreHandle.resolve = { failed }
    var starts: [Store] = []
    var deliveries: [Store] = []
    var pending: [() -> Void] = []
    var stops = 0
    startup.install { store, isCurrent in
      starts.append(store)
      pending.append {
        if isCurrent() { deliveries.append(store) }
      }
      return { stops += 1 }
    }
    #expect(starts.isEmpty)
    NativeStoreHandle.opened = true
    NativeStoreHandle.ownsWorkspace = true
    #expect(starts.count == 1)
    NativeStoreHandle.ownsWorkspace = false
    #expect(stops == 1)
    NativeStoreHandle.resolve = { replacement }
    NativeStoreHandle.ownsWorkspace = true
    NativeStoreHandle.resolve = { replacement }
    #expect(starts.count == 2)
    #expect(starts.last === replacement)
    for callback in pending { callback() }
    #expect(deliveries.count == 1)
    #expect(deliveries.first === replacement)
    startup.stop()
    #expect(stops == 2)
  }
}

struct ProfileLoadTargetsTests {
  private func workspace() -> BrowserState {
    var state = BrowserState()
    for id in ["default", "work", "play", "alias"] {
      state.profiles[id] = Profile(id: id, name: id, color: "blue", icon: nil, createdAt: 0, dataId: id == "alias" ? "work" : nil)
    }
    state.windows["w"] = BrowserWindow(id: "w", profileId: "default", incognito: false, frame: nil, createdAt: 0)
    return state
  }

  @Test func selectedEagerAndPrivateWindowsUseCanonicalEngines() {
    var state = workspace()
    #expect(state.profileLaunchTargets(allowEager: true) == [""])
    state.windows["w"]?.profileId = "alias"
    #expect(state.profileLaunchTargets(allowEager: true) == ["work"])
    var privateWindow = BrowserWindow(id: "p", profileId: "incognito:1@play", incognito: true, frame: nil, createdAt: 0)
    privateWindow.originalProfileId = "play"
    state.windows["p"] = privateWindow
    #expect(Set(state.profileLaunchTargets(allowEager: true)) == ["work", "play"])
    state.settings = Settings.hydrated(from: ["loadAllProfilesAtLaunch": true])
    #expect(Set(state.profileLaunchTargets(allowEager: false)) == ["work", "play"])
    #expect(Set(state.profileLaunchTargets(allowEager: true)) == ["", "work", "play"])
  }

  @Test func onlyNewChromiumPageIntentsLoadBackgroundProfiles() {
    var state = workspace()
    let store = Store(state: state)
    let cases: [(String, String, String, String?, Bool)] = [
      ("saved", "play", "https://saved.test/", nil, false),
      ("link", "alias", "https://new.test/", nil, false),
      ("webKit", "play", "https://webkit.test/", "webkit", false),
      ("internal", "play", "solara://history", nil, false),
      ("sleeping", "play", "https://sleeping.test/", nil, true),
    ]
    for (id, profile, url, engine, unloaded) in cases {
      var tab = Tab(id: id, windowId: "w", profileId: profile, url: url, now: 0)
      if id != "saved" { tab.navigation = Navigation(url: url, seq: 1) }
      tab.engine = engine
      tab.unloaded = unloaded
      state.tabs[id] = tab
    }
    #expect(store.profilePageTargets(state, previous: nil) == ["work"])
    let old = state
    state.tabs["link"]?.title = "A metadata change"
    #expect(store.profilePageTargets(state, previous: old).isEmpty)
    state.tabs["link"]?.navigation?.seq = 2
    #expect(store.profilePageTargets(state, previous: old) == ["work"])
    var adopted = Tab(id: "adopted", windowId: "w", profileId: "play", url: "", now: 0)
    adopted.adoptId = "solaracore:7"
    state.tabs[adopted.id] = adopted
    #expect(store.profilePageTargets(state, previous: old) == ["work", "play"])
  }
}
