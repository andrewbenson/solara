import ExpoModulesCore
import Foundation
import SolaraCore
internal import SolaraBridgeCore
internal import SolaraModel
internal import SolaraStore
internal import SolaraUI
internal import SolaraSyncAdapter

public class StoreModule: Module {
  @MainActor private var projectionObservation: OwnedStoreStartup?
  @MainActor private var replicaObservation: OwnedStoreStartup?
  #if DEBUG
  @MainActor private static var replicaObservers = 0
  #endif
  private var pageRuntimeID: UUID?

  public func definition() -> ModuleDefinition {
    Name("SolaraStoreAdapter")

    Events("onStoreCommit", "onWorkspaceProjection")

    OnCreate {
      PairingServices.shared.registerStore(healthy: {
        NativeStore.shared != nil && NativeStore.ownsWorkspace && !NativeStore.safeMode && NativeStore.refusedSession == nil && NativeStore.unavailableReason == nil
      }, revision: { NativeStore.pairingRevision() }, projection: { operation, links in
        try NativeStore.pairingCheckpoint(operation: operation, links: links)
      })
      let sink = StoreModuleSink(self)
      pageMain {
        guard let module = sink.module, let context = module.appContext else { return }
        let id = PageIssuer.runtimeID(for: context)
        module.pageRuntimeID = id
        PageRuntimeLease.shared.begin(module, id) { RNPageReports.beginRuntime($0) }
      }
    }

    OnDestroy {
      let sink = StoreModuleSink(self)
      pageMain {
        guard let module = sink.module else { return }
        module.stopReplicaObservation()
        module.stopProjectionObservation()
        PageRuntimeLease.shared.end(module, module.pageRuntimeID) { RNPageReports.endRuntime($0) }
      }
    }

    AsyncFunction("sleepTab") { (tabId: String) async -> Bool in
      await NativeStore.shared?.tabSleep.sleepOnRequest(tabId) ?? false
    }

    #if DEBUG
    Function("devBenchTabProbe") { (windowId: String?, tabId: String?) -> String? in
      guard SolaraCoreTestHooksAllowed(), devTabSleepScratchData(),
        let store = NativeStore.shared?.bridge.store else { return nil }
      let state = store.state
      guard let id = windowId ?? state.ui.focusedWindowId ?? state.windowOrder.first,
        let window = state.windows[id], !window.incognito, window.fields.kind == nil else { return nil }
      if let tabId {
        guard let tab = benchFixtureTab(tabId, window: window, state: state) else { return nil }
        return JSONValue.object(["url": .string(tab.url), "title": .string(tab.title), "live": state.live[tabId]?.jsonValue ?? .null]).text()
      }
      let tabs = window.tabIds.filter { id in
        benchFixtureTab(id, window: window, state: state)?.pinned == false
      }
      return JSONValue.object(["windowId": .string(id), "active": JSONValue(state.activeTabId(id)),
        "panelOpen": .bool(state.windowUi[id]?.panelOpen == true), "tabs": JSONValue(tabs)]).text()
    }

    AsyncFunction("devBenchActivateTabProbe") { (windowId: String, tabId: String) -> Bool in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed(), devTabSleepScratchData(), let store = WorkspaceWrites.store,
          let window = store.state.windows[windowId], !window.incognito, window.fields.kind == nil,
          benchFixtureTab(tabId, window: window, state: store.state) != nil else { return false }
        guard (try? store.dispatch(Command("activate", [.string(tabId)]), origin: .native)) != nil else { return false }
        FrameUpdates.flush()
        return store.state.activeTabId(windowId) == tabId
      }
    }.runOnQueue(.main)

    AsyncFunction("devBatterySaver") { (simulation: String?) -> String in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed(), devTabSleepScratchData(),
          let sleep = NativeStore.shared?.tabSleep else { return "{}" }
        let simulated = simulation.flatMap { try? JSONValue.parse($0) }?.object
        return JSONValue.object(sleep.batterySaverStatus(simulated: simulated)).text()
      }
    }.runOnQueue(.main)
    #endif

    #if DEBUG
    AsyncFunction("devHoldQuitReports") { (tab: String, milliseconds: Int) async -> Bool in
      await devHoldQuitReports(tab, milliseconds: milliseconds)
    }
    #endif
    AsyncFunction("devTabSleep") { (action: String) async -> String in
      await devTabSleep(action)
    }

    Function("pageFacts") { (tabId: String) -> String? in
      NativeStore.shared?.bridge.store.pageFacts(tabId).map { pageFactsJSON(tabId, $0).text() }
    }

    Function("livePages") { () -> String? in
      guard let pages = NativeStore.shared?.bridge.store.livePages() else { return nil }
      return JSONValue.object(JSONObject(pages.map { ($0.key, pageFactsJSON($0.key, $0.value)) })).text()
    }

    Function("isPageCurrent") { (tabId: String, sessionGeneration: String, registrationGeneration: Double, navigationEventSeq: Int?) -> Bool in
      pageMain {
        RNPageReports.isPageCurrent(tabId: tabId, sessionGeneration: sessionGeneration,
          registrationGeneration: registrationGeneration, navigationEventSeq: navigationEventSeq)
      }
    }

    Function("forwardOverlay") { (tabId: String) -> String? in
      NativeStore.shared?.bridge.store.forwardOverlay(tabId)?.json.text()
    }

    #if DEBUG
    AsyncFunction("devStartProgressTrace") { (tabId: String) in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed(), devTabSleepScratchData() else { return }
        PageIssuer.shared?.startProgressTrace(tabId: tabId)
      }
    }.runOnQueue(.main)

    AsyncFunction("devEndProgressTrace") { () -> [Double] in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed(), devTabSleepScratchData() else { return [] }
        return PageIssuer.shared?.endProgressTrace() ?? []
      }
    }.runOnQueue(.main)

    AsyncFunction("devLoadProgress") { (tabId: String) -> Double? in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed(), devTabSleepScratchData() else { return nil }
        return PageIssuer.shared?.runtimeState(tabId: tabId)?.loadProgress
      }
    }.runOnQueue(.main)
    #endif

    Function("isRNPageCurrent") { (tabId: String, sessionGeneration: String) -> Bool in
      pageMain { RNPageReports.isCurrent(tabId: tabId, sessionGeneration: sessionGeneration) }
    }

    Function("status") { () -> [String: Any] in
      let syncRedesign = LaunchSwitch(rawValue: "SOLARA_SYNC_REDESIGN").map { LaunchSwitches.shared.isOn($0, defaultOn: false) } ?? false
      var status: [String: Any]
      if NativeStore.shared != nil {
        status = ["active": true, "frozen": NativeStoreHandle.frozen, "syncRedesign": syncRedesign]
      } else {
        status = ["active": false, "reason": NativeStore.unavailableReason ?? "not launched", "handedOff": NativeStore.handedOff, "syncRedesign": syncRedesign]
        if let refusedSession = NativeStore.refusedSession { status["refusedSession"] = refusedSession }
      }
      #if DEBUG
      status["debugStartupRefusal"] = debugSnapshotFailure()
      #endif
      status["nativeTabSleep"] = NativeStore.shared?.tabSleep.runningNow == true
      if NativeStore.safeMode { status["safeMode"] = NativeStore.safeModeAfterFailedLaunches ? "failedLaunches" : "option" }
      return status
    }

    #if DEBUG
    AsyncFunction("devStripCommandProbe") { () -> String in
      MainActor.assumeIsolated {
        guard let data = try? JSONSerialization.data(withJSONObject: SolaraCoreStripEngine.commandProbe) else { return "null" }
        return String(data: data, encoding: .utf8) ?? "null"
      }
    }.runOnQueue(.main)
    #endif

    Function("engineProfile") { (id: String) -> String? in
      guard !NativeStoreHandle.frozen, let store = NativeStore.shared?.bridge.store else { return nil }
      return store.state.engineProfile(id)
    }

    Function("readTabProjection") { (id: String) -> String? in
      guard !NativeStoreHandle.frozen, let store = NativeStore.shared?.bridge.store else { return nil }
      let state = store.state
      guard let tab = state.tabs[id] else { return nil }
      return JSONValue.object([
        "tab": tab.jsonValue,
        "live": state.live[id]?.jsonValue ?? .null,
        "engine": .string(store.pageEngine(id, in: state)),
      ]).text()
    }

    Function("readWorkspaceProjection") { (fields: [String]) -> String? in
      guard !NativeStoreHandle.frozen, let store = NativeStore.shared?.bridge.store else { return nil }
      return JSONValue.object(store.state.workspaceProjection(fields)).text()
    }

    Function("snapshot") { () -> String? in
      #if DEBUG
      if let failure = debugSnapshotFailure() { return failure == "null" ? nil : "{invalid" }
      #endif
      return NativeStore.shared?.bridge.snapshotJSON()
    }

    Function("dispatch") { (commandJSON: String, sinceRev: Int) -> String? in
      NativeStore.shared?.bridge.dispatch(commandJSON, sinceRev: sinceRev)
    }

    Function("dispatchCommand") { (commandJSON: String) -> String? in
      NativeStore.shared?.bridge.dispatch(json: commandJSON, sinceRev: 0, includeUpdates: false).text()
    }

    Function("catchUp") { (sinceRev: Int) -> String? in
      guard let bridge = NativeStore.shared?.bridge else { return nil }
      return JSONValue.object(bridge.catchUp(sinceRev: sinceRev)).text()
    }

    Function("useSyncOrigins") { (on: Bool) -> Bool in
      guard let store = NativeStore.shared else { return false }
      store.bridge.store.useSyncOrigins(on)
      return true
    }

    Function("syncAnchor") { () -> String? in
      NativeStore.shared?.writer?.syncAnchor
    }

    Function("setSyncAnchor") { (anchor: String) -> Bool in
      guard let writer = NativeStore.shared?.writer else { return false }
      writer.setSyncAnchor(anchor)
      return true
    }

    Function("freeze") { () -> Bool in
      NativeStore.shared?.freeze()
      return NativeStore.shared != nil
    }

    Function("flush") { (timeout: Double) -> String in
      NativeStore.shared?.host.flush(timeout: timeout).description ?? "failed: the native store is unavailable"
    }

    #if DEBUG
    AsyncFunction("devReplicaObservers") { () -> Int in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed(), devTabSleepScratchData() else { return -1 }
        return StoreModule.replicaObservers
      }
    }.runOnQueue(.main)
    #endif

    OnStartObserving("onStoreCommit") {
      let sink = EventSink(module: self)
      pageMain {
        guard let module = sink.module, module.replicaObservation == nil else { return }
        let observation = OwnedStoreStartup()
        module.replicaObservation = observation
        observation.install { [weak observation] store, isCurrent in
          let id = StoreBridge(store: store).observeForeignCommits { event in
            DispatchQueue.main.async {
              guard isCurrent() else { return }
              sink.module?.sendEvent("onStoreCommit", ["event": event])
            }
          }
          #if DEBUG
          StoreModule.replicaObservers += 1
          #endif
          return {
            store.unsubscribe(id)
            if WorkspaceWrites.store !== store {
              DispatchQueue.main.async { [weak observation] in
                guard let observation, let module = sink.module, module.replicaObservation === observation else { return }
                module.sendEvent("onStoreCommit", ["event": #"{"reset":true}"#])
              }
            }
            #if DEBUG
            StoreModule.replicaObservers -= 1
            #endif
          }
        }
      }
    }

    OnStartObserving("onWorkspaceProjection") {
      let sink = EventSink(module: self)
      pageMain {
        guard let module = sink.module, module.projectionObservation == nil else { return }
        let observation = OwnedStoreStartup()
        module.projectionObservation = observation
        observation.install { [weak observation] store, isCurrent in
          let id = store.subscribe { commit in
            let changes = commit.changes
            let tabs = changes.tabs.upserted + changes.tabs.removed
            let live = changes.live.upserted + changes.live.removed
            let layout = !changes.windows.isEmpty || !changes.windowUi.isEmpty || !changes.find.isEmpty
              || !changes.groups.isEmpty || !changes.splits.isEmpty || !changes.peeks.isEmpty || changes.lists.contains("ui")
            guard !tabs.isEmpty || !live.isEmpty || layout || changes.settings else { return }
            let removed = changes.tabs.removed
            let settings = changes.settings
            DispatchQueue.main.async {
              guard isCurrent() else { return }
              sink.module?.sendEvent("onWorkspaceProjection", [
                "tabs": tabs, "live": live, "removed": removed, "layout": layout, "settings": settings,
              ])
            }
          }
          return {
            store.unsubscribe(id)
            DispatchQueue.main.async { [weak observation] in
              guard let observation, let module = sink.module, module.projectionObservation === observation else { return }
              module.sendEvent("onWorkspaceProjection", ["reset": true, "tabs": [], "live": [], "removed": [], "layout": true, "settings": true])
            }
          }
        }
      }
    }

    OnStopObserving("onWorkspaceProjection") {
      let sink = StoreModuleSink(self)
      pageMain { sink.module?.stopProjectionObservation() }
    }

    OnStopObserving("onStoreCommit") {
      let sink = StoreModuleSink(self)
      pageMain { sink.module?.stopReplicaObservation() }
    }
  }

  @MainActor private func stopProjectionObservation() {
    projectionObservation?.stop()
    projectionObservation = nil
  }

  @MainActor private func stopReplicaObservation() {
    replicaObservation?.stop()
    replicaObservation = nil
  }
}

final class EventSink: @unchecked Sendable {
  weak var module: StoreModule?

  init(module: StoreModule) {
    self.module = module
  }
}

#if DEBUG
@MainActor private func devHoldQuitReports(_ tab: String, milliseconds: Int) -> Bool {
  guard SolaraCoreTestHooksAllowed(), devTabSleepScratchData(), (501...3000).contains(milliseconds),
    let store = NativeStore.shared?.bridge.store, let url = store.state.tabs[tab]?.url,
    let window = NSApp.windows.first(where: { $0.isVisible }), let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window.windowNumber, context: nil, characters: "q", charactersIgnoringModifiers: "q",
      isARepeat: false, keyCode: 12
    ) else { return false }
  let entered = DispatchSemaphore(value: 0)
  let observer = NotificationCenter.default.addObserver(forName: Notification.Name("SolaraWillQuit"), object: nil, queue: nil) { _ in
    DispatchQueue.global(qos: .userInitiated).async {
      store.sequence {
        store.enqueuePageReport(id: tab, report: ["type": "restore", "themes": [
          ["tab": .string(tab), "page": .string(TabPageModel.pageKey(url)), "color": "#123abc"],
        ]])
        entered.signal()
        Thread.sleep(forTimeInterval: Double(milliseconds) / 1000)
      }
      store.sequence {}
    }
    _ = entered.wait(timeout: .now() + 1)
  }
  defer { NotificationCenter.default.removeObserver(observer) }
  return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
}
#endif

@MainActor private func devTabSleep(_ action: String) async -> String {
  guard SolaraCoreTestHooksAllowed(), devTabSleepScratchData() else {
    return JSONValue.object(["error": .string("test instances only")]).text()
  }
  guard let tabSleep = NativeStore.shared?.tabSleep else { return JSONValue.object(["error": .string("no native store")]).text() }
  if action == "status" { return JSONValue.object(["running": .bool(tabSleep.isRunning)]).text() }
  if action == "sweep" {
    let slept = await tabSleep.sweepNow()
    return JSONValue.object(["running": .bool(tabSleep.isRunning), "slept": .array(slept.map { .string($0) })]).text()
  }
  if action.hasPrefix("pressure:"), let pressure = TabSleepPolicy.Pressure(rawValue: String(action.dropFirst("pressure:".count))) {
    tabSleep.setPressure(pressure)
    return JSONValue.object(["pressure": .string(pressure.rawValue)]).text()
  }
  return JSONValue.object(["error": .string("unknown action \(action)")]).text()
}

private func devTabSleepScratchData() -> Bool {
  #if DEBUG
  guard let path = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"], path.hasPrefix("/"), path != "/" else { return false }
  let marker = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().appendingPathComponent(".solara-probe-scratch")
  guard let values = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
  return values.isRegularFile == true && values.isSymbolicLink != true
  #else
  return false
  #endif
}

private final class StoreModuleSink: @unchecked Sendable {
  weak var module: StoreModule?
  init(_ module: StoreModule) { self.module = module }
}

private func pageMain<T: Sendable>(_ work: @MainActor () -> T) -> T {
  if Thread.isMainThread { return MainActor.assumeIsolated { work() } }
  return DispatchQueue.main.sync { MainActor.assumeIsolated { work() } }
}

private func pageFactsJSON(_ tabId: String, _ facts: PageFacts) -> JSONValue {
  var value: JSONObject = ["generation": .string(facts.generation), "ready": .null,
    "protectionKnown": .bool(RNPageReports.protectionKnownNow(tabId: tabId, sessionGeneration: facts.generation)),
    "keepAlive": .null, "latchedThrough": JSONValue(facts.latchedThrough), "newestEventSeq": JSONValue(facts.newestEventSeq)]
  if let ready = facts.ready {
    var readyJSON: JSONObject = ["browserId": JSONValue(ready.browserId)]
    if let tabId = ready.tabId { readyJSON["tabId"] = JSONValue(tabId) }
    value["ready"] = .object(readyJSON)
  }
  if let feed = facts.keepAlive {
    value["keepAlive"] = ["epoch": JSONValue(feed.epoch), "seq": JSONValue(feed.seq), "handled": JSONValue(feed.handled),
      "keep": ["capturing": .bool(feed.keep.capturing), "newTabShown": .bool(feed.keep.newTabShown),
        "pip": .bool(feed.keep.pip), "displayRequest": .bool(feed.keep.displayRequest), "media": .string(feed.keep.media.rawValue)],
      "reveal": ["fullscreen": .bool(feed.reveal.fullscreen), "crashed": .bool(feed.reveal.crashed),
        "unresponsive": .bool(feed.reveal.unresponsive), "scrolledDown": .bool(feed.reveal.scrolledDown), "sharing": .bool(feed.reveal.sharing)]]
  }
  return .object(value)
}

#if DEBUG
private func benchFixtureTab(_ id: String, window: BrowserWindow, state: BrowserState) -> Tab? {
  guard let tab = state.tabs[id], tab.windowId == window.id, tab.profileId == window.profileId,
    let url = URL(string: tab.url), url.scheme == "http", url.host == "127.0.0.1",
    url.user == nil, url.password == nil else { return nil }
  return tab
}

func debugSnapshotFailure() -> String? {
  let environment = ProcessInfo.processInfo.environment
  guard let folder = environment["SOLARA_DATA_DIR"], !folder.isEmpty else { return nil }
  let failure = environment["SOLARA_TEST_STORE_SNAPSHOT_FAIL"]
  return failure == "null" || failure == "invalid" ? failure : nil
}
#endif
