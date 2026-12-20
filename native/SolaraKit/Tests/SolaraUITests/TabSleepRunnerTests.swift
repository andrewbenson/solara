import AppKit
import JavaScriptCore
import SolaraModel
@testable import SolaraStore
@testable import SolaraUI
import Testing

@MainActor
@Suite(.serialized) struct TabSleepRunnerTests {
  private static let workProbe = PageCommand.evaluate(EngineCommand.tabSleepWork)

  private static func successfulReply(_ command: PageCommand) -> PageValue {
    switch command {
    case .reasonsNotToSleep: .array([])
    case workProbe: .string("false")
    default: .string("discarded")
    }
  }

  @MainActor
  private final class Fixture {
    let store: Store
    let pages = PageRegistry()
    let notifications = NotificationCenter()
    var now: Double = 0
    var engineDownloads: [[String: Any]] = []
    var fullSnapshots = 0
    var beforeWork: (() -> Void)?
    var scans: [String] = []
    var commands: [String: [PageCommand]] = [:]
    var replies: [String: Result<PageValue, PageRegistryError>] = [:]
    var workReply: PageValue = .string("false")
    var outcomes: [String: String] = [:]
    var beforeReasons: ((String) -> Void)?
    var pendingPermission: Set<String> = []
    var scheduledTick: (@MainActor () -> Void)?
    var scheduledInterval: Double?
    var timerCancelled = false
    var epoch = 0

    init(count: Int = 1, pinned: Bool = false, backgroundSplit: Bool = false, registerPages: Bool = true, otherProfile: Bool = false) throws {
      var state = BrowserState()
      let profile = BrowserState.defaultProfile.id
      if otherProfile {
        state.profiles["other"] = Profile(id: "other", name: "Other", color: "plum", icon: nil, createdAt: 1)
        state.profileOrder.append("other")
      }
      var window = BrowserWindow(id: "window", profileId: profile, incognito: false, frame: nil, createdAt: 0)
      window.tabIds = ["active"]
      window.activeTabIds[profile] = "active"
      var active = Tab(id: "active", windowId: window.id, profileId: profile, url: "https://active.example/", now: 100)
      active.navigation = Navigation(url: active.url, seq: 1)
      state.tabs[active.id] = active
      for index in 0..<count {
        let id = "target\(index)"
        var tab = Tab(id: id, windowId: window.id, profileId: otherProfile && index.isMultiple(of: 2) ? "other" : profile, url: "https://\(id).example/", now: Double(index))
        tab.navigation = Navigation(url: tab.url, seq: 2 + Double(index))
        tab.pinned = pinned
        if pinned { tab.pinnedUrl = tab.url }
        state.tabs[id] = tab
        if pinned { window.tabIds.insert(id, at: index) }
        else { window.tabIds.append(id) }
      }
      state.windows[window.id] = window
      state.windowOrder = [window.id]
      state.ui.focusedWindowId = window.id
      if backgroundSplit {
        state.splits["background"] = SplitView(id: "background", windowId: "window", tabIds: ["target0", "target1"], orientation: "horizontal", sizes: [0.5, 0.5])
      }
      store = Store(state: state)
      epoch = store.registerKeepAliveRuntime()
      if registerPages {
        let configured = pages.configureSnapshot { [unowned self] capture in
          let captured = capture()
          if captured.count > 1 { fullSnapshots += 1 }
          return captured.map { descriptor in
            var descriptor = descriptor
            descriptor.protectionKnown = true
            descriptor.documentRevision = 0
            return descriptor
          }
        }
        #expect(configured)
      }
      for index in 0..<count {
        let id = "target\(index)"
        try report(id, ["type": "created", "generation": "G", "engine": "chromium",
          "navigationSeq": JSONValue(2 + index), "contextRevision": 1, "wasNewTab": false, "newTabShownUrl": .null])
        try report(id, ["type": "ready", "generation": "G", "browserId": JSONValue(100 + index)])
        try feed(id)
        if registerPages { register(id) }
      }
    }

    func register(_ id: String, generation: String = "G") {
      pages.register(tabID: id, engine: .chromium, host: .pooled, sessionGeneration: generation) { [weak self] command, finish in
        guard let self else { return }
        commands[id, default: []].append(command)
        if command == .reasonsNotToSleep {
          beforeReasons?(id)
          finish(replies[id] ?? .success(.array([])))
        } else if command == workProbe {
          beforeWork?()
          finish(.success(workReply))
        } else {
          finish(.success(.string(outcomes[id] ?? "discarded")))
        }
      }
    }

    func report(_ id: String, _ report: JSONValue) throws {
      try store.dispatch(Command("pageReport", [.string(id), report]))
    }

    func feed(_ id: String, handled: Int = 0, keep: JSONValue? = nil, generation: String = "G") throws {
      try report(id, ["type": "keepAlive", "generation": .string(generation), "epoch": JSONValue(epoch), "seq": JSONValue(handled + 1), "handled": JSONValue(handled),
        "keep": keep ?? ["capturing": false, "newTabShown": false, "pip": false, "displayRequest": false, "media": "none"],
        "reveal": ["fullscreen": false, "crashed": false, "unresponsive": false, "scrolledDown": false, "sharing": false]])
    }

    func runner(idleMs: Double = 0, protectedRecent: Int = 0, perSweep: Int = 6, launchTime: Double = -300_000) -> TabSleepRunner {
      TabSleepRunner(store: store, pages: pages,
        policy: .init(idleMs: idleMs, protectedRecent: protectedRecent, perSweep: perSweep),
        clock: { [unowned self] in now }, launchTime: launchTime,
        downloadsClear: { [unowned self] profile in
          scans.append(profile)
          return TabSleepRunner.downloadsAreClear(["downloads": profile.isEmpty ? engineDownloads : []])
        }, initiallyActive: true,
        notificationCenter: notifications,
        schedule: { [unowned self] interval, tick in
          scheduledInterval = interval
          scheduledTick = tick
          return { [weak self] in self?.timerCancelled = true }
        }, observePressure: { _ in {} },
        pendingPermission: { [unowned self] in pendingPermission.contains($0.tabID) })
    }
  }

  @Test(arguments: ["onReady", "onNavigationChange", "onMedia", "onDocumentCommitted", "onDiscarded", "onNowPlaying", "onPictureInPicture", "onDisplayMediaRequest", "onMediaAccess", "onFullscreen", "onCrashed", "onUnresponsive", "onResponsive", "onPageMessage", "runtime"])
  func unknownNativeHistoryNeverBecomesEligible(_ lost: String) async throws {
    let fixture = try Fixture(registerPages: false)
    let issuer = PageIssuer(store: fixture.store, registry: fixture.pages)
    let owner = NSObject()
    let page = NSObject()
    defer { withExtendedLifetime((owner, page)) {} }
    let tab = try #require(fixture.store.state.tabs["target0"])
    let binding = try #require(issuer.attach(tabId: tab.id, engine: .chromium, host: .pooled, owner: owner,
      nativeProtection: true, context: issuer.initialContext(for: tab)) { command, finish in
        fixture.commands[tab.id, default: []].append(command)
        finish(.success(Self.successfulReply(command)))
      })
    defer { issuer.retire(binding) }
    issuer.associateNativePage(binding, page: page, replayComplete: true)
    #expect(issuer.report(binding, report: ["type": "ready", "browserId": 100]))
    #expect(issuer.protectionKnown(binding))
    if lost == "runtime" { issuer.beginRuntime(UUID()) }
    else {
      let revision = binding.documentRevision
      #expect(issuer.pooledEvent(binding, name: lost, payload: ["bad": Double.nan]) == .failed)
      #expect(binding.documentRevision == revision + 1)
    }
    _ = issuer.reserveEvent(binding, name: "onResponsive", payload: [:])
    #expect(!issuer.protectionKnown(binding))
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    runner.setMemoryPressure(.critical)
    #expect(await runner.sweep().isEmpty)
    #expect(!(await runner.sleepOnRequest(tab.id)))
    #expect(fixture.commands.isEmpty)
  }

  @Test(arguments: ["replay", "onReady", "onNavigationChange", "onDocumentCommitted", "onDiscarded", "onMedia",
    "onMediaAccess", "onFullscreen", "onNowPlaying", "onPictureInPicture", "onPageMessage", "onDisplayMediaRequest",
    "onDownloadNavigation", "onLoadError"])
  func onlyAFreshDocumentRecoversIncompleteHistory(_ cause: String) throws {
    let fixture = try Fixture(registerPages: false)
    let issuer = PageIssuer(store: fixture.store, registry: fixture.pages)
    let owner = NSObject(), page = NSObject()
    defer { withExtendedLifetime((owner, page)) {} }
    let tab = try #require(fixture.store.state.tabs["target0"])
    let binding = try #require(issuer.attach(tabId: tab.id, engine: .chromium, host: .pooled, owner: owner,
      nativeProtection: true, context: issuer.initialContext(for: tab)) { _, _ in })
    defer { issuer.retire(binding) }
    issuer.associateNativePage(binding, page: page, replayComplete: cause != "replay")
    #expect(issuer.report(binding, report: ["type": "ready", "browserId": 100]))
    #expect(issuer.pooledEvent(binding, name: "onPictureInPicture", payload: ["kind": "video", "active": false]) == .consumed)
    if cause != "replay" {
      #expect(issuer.protectionKnown(binding))
      if cause == "onMediaAccess" {
        _ = issuer.pooledEvent(binding, name: cause, payload: ["camera": true, "microphone": false, "screen": false])
      }
      let revision = binding.documentRevision
      #expect(issuer.pooledEvent(binding, name: cause, payload: [:]) == .failed)
      #expect(binding.documentRevision > revision)
      if cause == "onMediaAccess" { #expect(issuer.runtimeState(tabId: tab.id)?.capturing == true) }
    }
    _ = issuer.pooledEvent(binding, name: "onDocumentCommitted", payload: ["url": tab.url, "replayed": true])
    _ = issuer.pooledEvent(binding, name: "onResponsive", payload: [:])
    #expect(!issuer.protectionKnown(binding))
    _ = issuer.pooledEvent(binding, name: "onDocumentCommitted", payload: ["url": tab.url, "replayed": false])
    #expect(!issuer.protectionKnown(binding))
    _ = issuer.pooledEvent(binding, name: "onPageMessage", payload: ["kind": "freshDocument", "data": true])
    #expect(issuer.protectionKnown(binding))
    _ = issuer.pooledEvent(binding, name: "onDocumentCommitted", payload: ["url": tab.url, "replayed": false])
    #expect(!issuer.protectionKnown(binding))
    issuer.lostEvent(binding, name: "onMedia")
    _ = issuer.pooledEvent(binding, name: "onPageMessage", payload: ["kind": "freshDocument", "data": true])
    #expect(!issuer.protectionKnown(binding))
    issuer.endMedia()
    let revision = binding.documentRevision
    #expect(issuer.pooledEvent(binding, name: "onPictureInPicture", payload: ["kind": "video", "active": false]) == .failed)
    #expect(binding.documentRevision == revision + 1)
    #expect(!issuer.protectionKnown(binding))
  }

  @Test(arguments: ["onDocumentCommitted", "onNavigationChange", "retire"])
  func lostDeliveryDuringWorkInvalidatesEvenARecoveredPage(_ event: String) async throws {
    let fixture = try Fixture(registerPages: false)
    let issuer = PageIssuer(store: fixture.store, registry: fixture.pages)
    let owner = NSObject(), page = NSObject()
    defer { withExtendedLifetime((owner, page)) {} }
    let tab = try #require(fixture.store.state.tabs["target0"])
    let binding = try #require(issuer.attach(tabId: tab.id, engine: .chromium, host: .pooled, owner: owner,
      nativeProtection: true, context: issuer.initialContext(for: tab)) { command, finish in
        fixture.commands[tab.id, default: []].append(command)
        if command == Self.workProbe, let current = issuer.binding(tabId: tab.id) {
          if event == "retire" {
            issuer.retire(current)
          } else {
            #expect(issuer.pooledEvent(current, name: event, payload: [:]) == .failed)
            _ = issuer.pooledEvent(current, name: "onDocumentCommitted", payload: ["url": tab.url, "replayed": false])
            _ = issuer.pooledEvent(current, name: "onPageMessage", payload: ["kind": "freshDocument", "data": true])
            #expect(issuer.protectionKnown(current))
          }
        }
        finish(.success(Self.successfulReply(command)))
      })
    defer { issuer.retire(binding) }
    issuer.associateNativePage(binding, page: page, replayComplete: true)
    #expect(issuer.report(binding, report: ["type": "ready", "browserId": 100]))
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands[tab.id] == [.reasonsNotToSleep, Self.workProbe])
  }

  @Test func nativeHistoryFollowsThePhysicalPageAndItsRegistration() throws {
    let fixture = try Fixture(registerPages: false)
    let issuer = PageIssuer(store: fixture.store, registry: fixture.pages)
    let owners = [NSObject(), NSObject(), NSObject()]
    let page = NSObject()
    let fresh = NSObject()
    defer { withExtendedLifetime((owners, page, fresh)) {} }
    func attach(_ index: Int, _ physical: NSObject) throws -> PageHostBinding {
      let tab = try #require(fixture.store.state.tabs["target0"])
      let binding = try #require(issuer.attach(tabId: "target0", engine: .chromium, host: .pooled, owner: owners[index], nativeProtection: true, context: issuer.initialContext(for: tab)) { command, finish in
        finish(.success(Self.successfulReply(command)))
      })
      issuer.associateNativePage(binding, page: physical, replayComplete: true)
      #expect(issuer.report(binding, report: ["type": "ready", "browserId": JSONValue(100 + index)]))
      return binding
    }
    let original = try attach(0, page)
    let destination = try #require(try fixture.store.dispatch(Command("createWindow", [])).result?.string)
    _ = try fixture.store.dispatch(Command("moveTabsToWindow", [["target0"], .string(destination)]))
    #expect(issuer.protectionKnown(original))
    _ = issuer.reserveEvent(original, name: "onMediaAccess", payload: ["camera": true, "screen": false, "microphone": false])
    #expect(issuer.runtimeState(tabId: "target0")?.capturing == true)
    let transferred = try attach(1, page)
    #expect(!issuer.protectionKnown(original))
    #expect(!issuer.protectionKnown(transferred))
    _ = issuer.reserveEvent(transferred, name: "onCrashed", payload: [:])
    let recreated = try attach(2, fresh)
    defer { issuer.retire(recreated) }
    #expect(!issuer.protectionKnown(transferred))
    #expect(issuer.protectionKnown(recreated))
    issuer.associateNativePage(recreated, page: page)
    #expect(!issuer.protectionKnown(recreated))
  }

  @Test func pooledPageWithNativeHistorySleepsWithoutAJavaScriptRuntime() async throws {
    let fixture = try Fixture(registerPages: false)
    let issuer = PageIssuer(store: fixture.store, registry: fixture.pages)
    let owner = NSObject()
    let page = NSObject()
    defer { withExtendedLifetime((owner, page)) {} }
    let context = PageHostContext(navigationSeq: 2, contextRevision: 1, wasNewTab: false, newTabShownUrl: nil)
    let binding = try #require(issuer.attach(tabId: "target0", engine: .chromium, host: .pooled, owner: owner, nativeProtection: true, context: context) { command, finish in
      fixture.commands["target0", default: []].append(command)
      finish(.success(Self.successfulReply(command)))
    })
    #expect(!issuer.protectionKnown(binding))
    issuer.associateNativePage(binding, page: page, replayComplete: true)
    #expect(issuer.report(binding, report: ["type": "ready", "browserId": 100]))
    defer { issuer.retire(binding) }
    let runner = fixture.runner(idleMs: 900_000)
    runner.start()
    defer { runner.stop() }
    #expect(await runner.sweep() == [])
    #expect(fixture.commands.isEmpty)
    #expect(issuer.protectionKnown(binding))
    let descriptor = try #require(fixture.pages.descriptors.first)
    if !ReactNativeLaunch.startsThisLaunch { #expect(!runner.canFreeze(descriptor)) }
    runner.setMemoryPressure(.critical)
    #expect(await runner.sweep() == ["target0"])
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep, Self.workProbe, .sleepIfEligible(false)])
  }

  @Test(arguments: ["camera", "microphone", "screen", "onFullscreen", "onUnresponsive", "onCrashed", "onNowPlaying", "onPictureInPicture", "otherStream", "activityOnly", "download", "draft", "upload"])
  func nativeProtectionKeepsBusyPooledPageAwake(_ reason: String) async throws {
    let fixture = try Fixture(registerPages: false)
    let issuer = PageIssuer(store: fixture.store, registry: fixture.pages)
    let owner = NSObject()
    let page = NSObject()
    defer { withExtendedLifetime((owner, page)) {} }
    let context = PageHostContext(navigationSeq: 2, contextRevision: 1, wasNewTab: false, newTabShownUrl: nil)
    let binding = try #require(issuer.attach(tabId: "target0", engine: .chromium, host: .pooled, owner: owner, nativeProtection: true, context: context) { command, finish in
      fixture.commands["target0", default: []].append(command)
      if command == Self.workProbe && ["draft", "upload"].contains(reason) { finish(.success(.string("true"))) }
      else { finish(.success(Self.successfulReply(command))) }
    })
    defer { issuer.retire(binding) }
    issuer.associateNativePage(binding, page: page, replayComplete: true)
    #expect(issuer.report(binding, report: ["type": "ready", "browserId": 100]))
    switch reason {
    case "camera", "microphone", "screen":
      _ = issuer.reserveEvent(binding, name: "onMediaAccess", payload: ["camera": .bool(reason == "camera"), "microphone": .bool(reason == "microphone"), "screen": .bool(reason == "screen")])
    case "onFullscreen":
      _ = issuer.reserveEvent(binding, name: reason, payload: ["fullscreen": true])
    case "activityOnly":
      #expect(issuer.pooledEvent(binding, name: "onNowPlaying", payload: ["anyPlaying": true, "state": NSNull()]) == .consumed)
    case "onNowPlaying", "otherStream":
      #expect(issuer.pooledEvent(binding, name: "onNowPlaying", payload: ["anyPlaying": true,
        "state": ["playbackState": reason == "otherStream" ? "paused" : "playing", "title": "Fixture"]]) == .consumed)
    case "onPictureInPicture":
      _ = issuer.reserveEvent(binding, name: reason, payload: ["kind": "video", "active": true])
    case "download":
      fixture.engineDownloads = [["state": "downloading", "paused": false]]
      _ = try fixture.store.dispatch(Command("upsertDownload", [["id": "fixture", "state": "downloading", "url": "https://target0.example/file"]]))
    case "draft", "upload": break
    default:
      _ = issuer.reserveEvent(binding, name: reason, payload: [:])
    }
    let runner = fixture.runner()
    runner.start()
    defer { runner.stop() }
    runner.setMemoryPressure(.critical)
    #expect(issuer.protectionKnown(binding))
    #expect(await runner.sweep().isEmpty)
    #expect(!(await runner.sleepOnRequest("target0")))
    let calls = fixture.commands["target0"] ?? []
    if ["draft", "upload"].contains(reason) {
      #expect(calls == [.reasonsNotToSleep, Self.workProbe, .reasonsNotToSleep, Self.workProbe])
    } else {
      #expect(calls.isEmpty)
    }
    if reason == "activityOnly" || reason == "otherStream" {
      #expect(issuer.pooledEvent(binding, name: "onNowPlaying", payload: ["anyPlaying": true, "state": NSNull()]) == .consumed)
      #expect(!(await runner.sleepOnRequest("target0")))
      #expect(issuer.pooledEvent(binding, name: "onNowPlaying", payload: ["anyPlaying": false, "state": NSNull()]) == .consumed)
      #expect(await runner.sleepOnRequest("target0"))
    }
  }

  @Test func nativePageProtectionDoesNotNeedAnAcknowledgementFromJavaScript() async throws {
    let fixture = try Fixture(registerPages: false)
    let issuer = PageIssuer(store: fixture.store, registry: fixture.pages)
    let owner = NSObject()
    issuer.beginRuntime(UUID())
    let context = PageHostContext(navigationSeq: 2, contextRevision: 1, wasNewTab: false, newTabShownUrl: nil)
    let binding = try #require(issuer.attach(tabId: "target0", engine: .chromium, host: .pooled, owner: owner, context: context) { command, finish in
      fixture.commands["target0", default: []].append(command)
      finish(.success(Self.successfulReply(command)))
    })
    issuer.noteDelivery(binding)
    #expect(issuer.report(binding, report: ["type": "ready", "browserId": 100]))
    #expect(issuer.reserveEvent(binding, name: "onMediaAccess", payload: ["camera": true]) != nil)
    let runner = fixture.runner()
    runner.start()
    defer { runner.stop() }
    #expect(!(await runner.sleepOnRequest("target0")))
    #expect(fixture.commands["target0"] == nil)
    #expect(issuer.reserveEvent(binding, name: "onMediaAccess", payload: ["camera": false]) != nil)
    #expect(await runner.sleepOnRequest("target0"))
  }

  @Test func disablingBatterySaverThawsARecentlySelectedRegistrationAndRetriesFailedThaw() throws {
    let fixture = try Fixture(registerPages: false)
    let issuer = PageIssuer(store: fixture.store, registry: fixture.pages)
    let owner = NSObject()
    var frozen = false
    var thawAttempts = 0
    let tabId = "target0"
    let binding = try #require(issuer.attach(tabId: tabId, engine: .chromium, host: .reactNative, owner: owner,
      context: PageHostContext(navigationSeq: fixture.store.state.tabs[tabId]?.navigation.flatMap { Int(exactly: $0.seq) },
        contextRevision: 1, wasNewTab: false, newTabShownUrl: nil)) { command, reply in
        guard case .setFrozen(let next) = command else { reply(.success(.null)); return }
        if !next {
          thawAttempts += 1
          if thawAttempts == 1 { reply(.failure(.invalidValue)); return }
        }
        frozen = next
        reply(.success(.null))
      })
    let registration = try #require(binding.registration)
    let tracker = TabFreezeTracker(pages: fixture.pages)
    tracker.freeze(registration)
    #expect(frozen)
    try fixture.store.dispatch(Command("activate", [.string(tabId)]))
    #expect(fixture.runner().shownPages.contains(tabId))

    tracker.thaw()
    #expect(thawAttempts == 1)
    #expect(frozen)
    tracker.thaw(shown: fixture.runner().shownPages)
    #expect(thawAttempts == 2)
    #expect(!frozen)
    tracker.thaw()
    #expect(thawAttempts == 2)
  }

  enum InlineChange: CaseIterable {
    case capture, replacement, document
  }

  @Test(arguments: InlineChange.allCases, [(false, false), (false, true), (true, false), (true, true)])
  func inlineProtectionIsRecheckedAfterProbe(change: InlineChange, timing: (manual: Bool, duringWork: Bool)) async throws {
    let fixture = try Fixture(registerPages: false)
    let issuer = PageIssuer(store: fixture.store, registry: fixture.pages)
    let owner = NSObject()
    let replacementOwner = NSObject()
    let runtime = UUID()
    issuer.beginRuntime(runtime)
    let context = PageHostContext(navigationSeq: 2, contextRevision: 1, wasNewTab: false, newTabShownUrl: nil)
    var receiveProbe: ((@escaping PageRegistry.Completion) -> Void)?
    var commands: [Int: [PageCommand]] = [:]
    let delayedCommand: PageCommand = timing.duringWork ? Self.workProbe : .reasonsNotToSleep
    func attach(_ owner: NSObject, browser: Int) throws -> PageHostBinding {
      let perform: PageRegistry.Perform = { command, finish in
        commands[browser, default: []].append(command)
        if command == delayedCommand { receiveProbe?(finish) }
        else { finish(.success(Self.successfulReply(command))) }
      }
      let binding = try #require(issuer.attach(tabId: "target0", engine: .chromium, host: .reactNative,
        owner: owner, runtimeID: runtime, context: context, perform: perform))
      issuer.noteDelivery(binding)
      #expect(issuer.reserveEvent(binding, name: "onReady", payload: ["browserId": JSONValue(browser)]) != nil)
      return binding
    }
    let binding = try attach(owner, browser: 100)
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }

    var protectedBeforeReply = false
    receiveProbe = { reply in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          defer { reply(.success(Self.successfulReply(delayedCommand))) }
          if change == .document {
            let previous = binding.documentRevision
            _ = issuer.reserveEvent(binding, name: "onDocumentCommitted", payload: [:])
            protectedBeforeReply = issuer.isCurrent(binding) && binding.documentRevision == previous + 1
          } else {
            guard let protected = change == .replacement ? try? attach(replacementOwner, browser: 101) : binding else { return }
            protectedBeforeReply = issuer.reserveEvent(protected, name: "onMediaAccess", payload: ["camera": true]) != nil
          }
        }
      }
    }
    let page = try #require(fixture.pages.descriptors.first)
    #expect(page.protectionKnown)
    #expect(page.ready?.browserId == 100)
    #expect(runner.canFreeze(page) == ReactNativeLaunch.startsThisLaunch)
    if timing.manual { #expect(await runner.sleepOnRequest("target0") == false) }
    else { #expect(await runner.sweep().isEmpty) }
    withExtendedLifetime((owner, replacementOwner)) {}
    #expect(protectedBeforeReply)
    let expected: [PageCommand] = timing.duringWork ? [.reasonsNotToSleep, Self.workProbe] : [.reasonsNotToSleep]
    #expect(commands == [100: expected])
    if let current = issuer.binding(tabId: "target0") {
      _ = issuer.reserveEvent(current, name: "onMediaAccess", payload: ["camera": false])
    }
  }

  @Test(arguments: [false, true])
  func runtimeHistoryProtectsReloadSurvivorsUntilANewSession(_ reload: Bool) async throws {
    let fixture = try Fixture(pinned: true, registerPages: false)
    let issuer = PageIssuer(store: fixture.store, registry: fixture.pages)
    let owner = NSObject()
    let context = PageHostContext(navigationSeq: 2, contextRevision: 1, wasNewTab: false, newTabShownUrl: nil)
    let perform: PageRegistry.Perform = { command, finish in
      fixture.commands["target0", default: []].append(command)
      let reply: PageValue = command == .reasonsNotToSleep ? .array([.string("pinnedTab")]) : Self.successfulReply(command)
      finish(.success(reply))
    }
    let binding = try #require(issuer.attach(tabId: "target0", engine: .chromium, host: .pooled,
      owner: owner, context: context, perform: perform))
    let firstRuntime = UUID()
    issuer.beginRuntime(firstRuntime)
    issuer.beginRuntime(firstRuntime)
    issuer.noteDelivery(binding)
    #expect(issuer.report(binding, report: ["type": "ready", "browserId": 100]))
    #expect(issuer.reserveEvent(binding, name: "onMediaAccess", payload: ["camera": true]) != nil)
    issuer.noteDelivery(binding)
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(issuer.reserveEvent(binding, name: "onMediaAccess", payload: ["camera": false]) != nil)
    if reload {
      issuer.endRuntime(firstRuntime)
      let nextRuntime = UUID()
      issuer.beginRuntime(nextRuntime)
      issuer.endRuntime(firstRuntime)
      issuer.noteDelivery(binding)
      #expect(issuer.reserveEvent(binding, name: "onStatus", payload: ["status": "ready"]) != nil)
      issuer.noteDelivery(binding)
      #expect(await runner.sweep().isEmpty)
      runner.setMemoryPressure(.critical)
      #expect(await runner.sweep().isEmpty)
      #expect(fixture.commands.isEmpty)
      let replacementOwner = NSObject()
      let replacement = try #require(issuer.attach(tabId: "target0", engine: .chromium, host: .pooled,
        owner: replacementOwner, context: context, perform: perform))
      issuer.noteDelivery(replacement)
      #expect(issuer.report(replacement, report: ["type": "ready", "browserId": 101]))
      #expect(await runner.sweep() == ["target0"])
    } else {
      #expect(issuer.reserveEvent(binding, name: "onStatus", payload: ["status": "ready"]) != nil)
      issuer.noteDelivery(binding)
      #expect(await runner.sweep() == ["target0"])
    }
  }

  @Test func pinnedOnlyWaivesPinnedInOneEngineCallAndLeavesLiveFactsToReports() async throws {
    let fixture = try Fixture(pinned: true)
    fixture.replies["target0"] = .success(.array([.string("pinnedTab")]))
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    let before = fixture.store.state
    #expect(await runner.sweep() == ["target0"])
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep, Self.workProbe, .sleepIfEligible(true)])
    #expect(runner.lastChromeReasons["target0"] == ["pinnedTab"])
    #expect(fixture.store.state == before)
  }

  @Test(arguments: [["pinnedTab", "audible"], ["optedOut"]])
  func chromeProtectionIsNeverOverridden(_ reasons: [String]) async throws {
    let fixture = try Fixture(pinned: true)
    fixture.replies["target0"] = .success(.array(reasons.map(PageValue.string)))
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep])
    #expect(runner.lastChromeReasons["target0"] == reasons)
  }

  @Test(arguments: [false, true])
  func retainedWindowKeepsItsSelectionAndSplitWhileEligibleBackgroundPagesSleep(criticalPressure: Bool) async throws {
    let fixture = try Fixture(count: 3, backgroundSplit: true)
    try fixture.store.dispatch(Command("setWindowKeptOnClose", ["window", true]))
    let before = fixture.store.state
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    if criticalPressure { runner.setMemoryPressure(.critical) }
    #expect(await runner.sweep() == ["target2"])
    #expect(!(await runner.sleepOnRequest("active")))
    #expect(!(await runner.sleepOnRequest("target0")))
    #expect(!(await runner.sleepOnRequest("target1")))
    #expect(fixture.commands["active"] == nil)
    #expect(fixture.commands["target0"] == nil)
    #expect(fixture.commands["target1"] == nil)
    #expect(fixture.commands["target2"] == [.reasonsNotToSleep, Self.workProbe, .sleepIfEligible(false)])
    #expect(fixture.store.state.windows["window"]?.keptOnClose == true)
    #expect(fixture.store.state.windows["window"]?.activeTabIds == before.windows["window"]?.activeTabIds)
    #expect(fixture.store.state.splits["background"] == before.splits["background"])
    #expect(fixture.store.state == before)
  }

  @Test func backgroundSplitNeverReachesChrome() async throws {
    let fixture = try Fixture(count: 2, backgroundSplit: true)
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands.isEmpty)
  }

  @Test(arguments: [Result<PageValue, PageRegistryError>.success(.null), .failure(.failed("unavailable"))])
  func unavailableChromeReasonsProtectThePage(_ reply: Result<PageValue, PageRegistryError>) async throws {
    let fixture = try Fixture()
    fixture.replies["target0"] = reply
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep])
  }

  @Test(arguments: [PageValue.string("true"), .null, .string("null"), .string("0"), .string("invalid")])
  func dirtyOrUnavailableWorkProtectsAgainstManualAndAutomaticSleep(_ reply: PageValue) async throws {
    let fixture = try Fixture()
    fixture.workReply = reply
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(!(await runner.sleepOnRequest("target0")))
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep, Self.workProbe, .reasonsNotToSleep, Self.workProbe])
  }

  @Test func probeFindsNestedWorkAndStopsAtLimits() throws {
    let context = try #require(JSContext())
    context.evaluateScript("""
      var result, post = (_, value) => result = value;
      var frame = (...frames) => ({frames, document: {querySelectorAll: () => []}});
      var leaf = frame(), window = frame(frame(leaf)), fields = [];
      leaf.document.querySelectorAll = () => fields;
      """)
    for (setup, expected) in [
      ("fields = []", "false"), ("fields = [{type:'textarea', value:'draft', defaultValue:''}]", "true"),
      ("fields = [{type:'text', value:'', defaultValue:'original'}]", "true"),
      ("fields = [{type:'file', disabled:true, files:[{}]}]", "true"),
      ("window = frame(...Array.from({length:255}, () => frame()))", "true"),
      ("window = frame(); for (let i=0;i<16;i++) window=frame(window)", "true")
    ] {
      context.evaluateScript("result = null; " + setup)
      context.evaluateScript(EngineCommand.tabSleepWork)
      #expect(context.exception == nil)
      #expect(context.evaluateScript("result")?.toString() == expected)
    }
  }

  @Test(arguments: [TabSleepPolicy.Pressure.normal, .warning, .critical])
  func firstFiveMinutesBlockOnlyAutomaticSleep(_ pressure: TabSleepPolicy.Pressure) async throws {
    let fixture = try Fixture()
    let runner = fixture.runner(launchTime: 0)
    #expect(runner.start())
    defer { runner.stop() }
    runner.setMemoryPressure(pressure)
    fixture.now = 299_999
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.scans.isEmpty && fixture.commands.isEmpty)
    #expect(await runner.sleepOnRequest("target0"))
    fixture.now = 300_000
    #expect(await runner.sweep() == ["target0"])
  }

  @Test func downloadSnapshotIgnoresOrphansAndPausedRowsButNeverExpiresLiveWork() async throws {
    let fixture = try Fixture(count: 3)
    _ = try fixture.store.dispatch(Command("upsertDownload", [["id": "orphan", "state": "downloading", "url": "https://example.org/file"]]))
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    fixture.engineDownloads = [["state": "downloading", "paused": false, "received": 1, "speed": 0]]
    fixture.now = 86_400_000
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.scans.count == 1)
    fixture.engineDownloads = [["state": "downloading", "paused": true]]
    #expect(await runner.sweep().count == 3)
    #expect(fixture.scans.count == 5)
    fixture.engineDownloads = []
    #expect(await runner.sleepOnRequest("target0"))
    #expect(!TabSleepRunner.downloadsAreClear([:]))
    #expect(!TabSleepRunner.downloadsAreClear(["downloads": [["state": "unknown"]]]))
  }

  @Test func zeroByteDownloadProtectsOnlyItsEngineProfile() async throws {
    let fixture = try Fixture(count: 4, otherProfile: true)
    _ = try fixture.store.dispatch(Command("upsertDownload", [["id": "orphan", "profile": "other", "state": "downloading", "url": "https://example.org/file"]]))
    fixture.engineDownloads = [["state": "downloading", "paused": false, "received": 0, "speed": 0]]
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().sorted() == ["target0", "target2"])
    #expect(fixture.scans.sorted() == ["", "other", "other", "other"])
    #expect(fixture.commands["target1"] == nil && fixture.commands["target3"] == nil)
  }

  @Test func liveResumeWithoutStoreNotificationBlocksFinalRequest() async throws {
    let fixture = try Fixture()
    fixture.beforeWork = { [unowned fixture] in
      fixture.engineDownloads = [["state": "downloading", "paused": false]]
    }
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(!(await runner.sleepOnRequest("target0")))
    #expect(fixture.scans == ["", ""])
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep, Self.workProbe])
  }

  @Test func unrelatedDownloadProgressDoesNotCancelWork() async throws {
    let fixture = try Fixture(otherProfile: true)
    fixture.beforeReasons = { [unowned fixture] _ in
      try! fixture.store.dispatch(Command("upsertDownload", [["id": "live", "state": "downloading", "url": "https://example.org/file"]]))
    }
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep() == ["target0"])
    #expect(fixture.scans == ["other", "other"])
  }

  @Test func stableSweepRanksOnceAndPressureChangeRechecksRecency() async throws {
    let fixture = try Fixture(count: 12)
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    fixture.fullSnapshots = 0
    #expect(await runner.sweep().count == 6)
    #expect(fixture.fullSnapshots == 1)
    runner.policy = .init(idleMs: 0, protectedRecent: 20)
    runner.setMemoryPressure(.critical)
    fixture.beforeReasons = { [weak runner] _ in runner?.setMemoryPressure(.normal) }
    #expect(await runner.sweep().isEmpty)
  }

  @Test func downloadStartingDuringReasonsCancelsTheProbe() async throws {
    let fixture = try Fixture()
    fixture.beforeReasons = { [unowned fixture] _ in
      _ = try! fixture.store.dispatch(Command("upsertDownload", [["id": "live", "state": "downloading", "url": "https://example.org/file"]]))
    }
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep])
  }

  @Test func refusalsCountAgainstCapAndNextSweepContinues() async throws {
    let fixture = try Fixture(count: 3)
    fixture.outcomes["target0"] = "refused"
    let runner = fixture.runner(perSweep: 1)
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands.count == 1)
    #expect(await runner.sweep() == ["target1"])
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep, Self.workProbe, .sleepIfEligible(false)])
    #expect(fixture.commands["target1"] == [.reasonsNotToSleep, Self.workProbe, .sleepIfEligible(false)])
    #expect(fixture.commands["target2"] == nil)
  }

  @Test(arguments: [false, true])
  func restoreRefusalsRotateWithoutExceedingTheBudget(loaded: Bool) async throws {
    let fixture = try Fixture(count: 500, registerPages: loaded)
    for i in 0..<500 { fixture.outcomes["target\(i)"] = "refused" }
    let runner = fixture.runner(launchTime: 0)
    #expect(runner.start())
    defer { runner.stop() }
    for time in [0.0, 299_999] {
      fixture.now = time
      for pressure in [TabSleepPolicy.Pressure.warning, .critical] {
        runner.setMemoryPressure(pressure)
        #expect(await runner.sweep().isEmpty)
        #expect(fixture.scans.isEmpty && fixture.commands.isEmpty)
      }
    }
    fixture.now = 300_000
    for sweep in 1...2 {
      #expect(await runner.sweep().isEmpty)
      #expect(fixture.scans.count == (loaded ? 7 * sweep : 0))
      #expect(fixture.commands.count == (loaded ? 6 * sweep : 0))
      #expect(fixture.commands.values.allSatisfy { $0 == [.reasonsNotToSleep, Self.workProbe, .sleepIfEligible(false)] })
    }
    try fixture.store.dispatch(Command("updateSettings", [["sleepInactiveTabs": false]]))
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    fixture.commands = [:]
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands.isEmpty)
    if loaded {
      try fixture.store.dispatch(Command("updateSettings", [["sleepInactiveTabs": true]]))
      await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
      fixture.beforeReasons = { [unowned fixture] _ in
        try! fixture.store.dispatch(Command("updateSettings", [["sleepInactiveTabs": false]]))
      }
      #expect(await runner.sweep().isEmpty)
      #expect(fixture.commands.count == 1)
      #expect(fixture.commands.values.allSatisfy { $0 == [.reasonsNotToSleep] })
    }
  }

  @Test func criticalPressureIgnoresRecentProtection() async throws {
    let fixture = try Fixture()
    let runner = fixture.runner(idleMs: 1_000, protectedRecent: 10)
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    runner.setMemoryPressure(.critical)
    #expect(await runner.sweep() == ["target0"])
  }

  @Test func selectionChangingDuringReasonsProtectsThePage() async throws {
    let fixture = try Fixture()
    fixture.beforeReasons = { [unowned fixture] id in try! fixture.store.dispatch(Command("activate", [.string(id)])) }
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep])
  }

  @Test func registrationChangingDuringReasonsProtectsReplacement() async throws {
    let fixture = try Fixture()
    fixture.beforeReasons = { [unowned fixture] id in
      fixture.beforeReasons = nil
      fixture.register(id)
    }
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep])
  }

  @Test func stoppingDuringReasonsPreventsDiscard() async throws {
    let fixture = try Fixture()
    let runner = fixture.runner()
    fixture.beforeReasons = { [weak runner] _ in runner?.stop() }
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep])
  }

  @Test func stoppingInsideEngineCallCancelsAnUnfinishedRequest() async throws {
    let fixture = try Fixture()
    var cancelled = false
    let pages = PageRegistry(scheduleTimeout: { _, _ in { cancelled = true } })
    let runner = TabSleepRunner(store: fixture.store, pages: pages,
      policy: .init(idleMs: 0, protectedRecent: 0), launchTime: -300_000, downloadsClear: { _ in true }, initiallyActive: true,
      schedule: { _, _ in {} }, observePressure: { _ in {} }, pendingPermission: { _ in false })
    pages.register(tabID: "target0", engine: .chromium, host: .pooled, sessionGeneration: "G") { _, finish in
      runner.stop()
      Task { @MainActor in
        #expect(cancelled)
        finish(.success(.array([])))
      }
    }
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
  }

  @Test func replacementSessionDuringReasonsProtectsThePage() async throws {
    let fixture = try Fixture()
    fixture.beforeReasons = { [unowned fixture] id in
      try! fixture.report(id, ["type": "created", "generation": "replacement", "engine": "chromium",
        "navigationSeq": 2, "contextRevision": 1, "wasNewTab": false, "newTabShownUrl": .null])
    }
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep])
  }

  @Test(arguments: ["capturing", "newTabShown", "pip", "displayRequest", "media"])
  func keepAliveFeedProtectsNativeAndHostActivity(_ reason: String) async throws {
    let fixture = try Fixture(pinned: true)
    var keep: JSONObject = ["capturing": false, "newTabShown": false, "pip": false, "displayRequest": false, "media": "none"]
    keep[reason] = reason == "media" ? "present" : true
    try fixture.feed("target0", handled: 1, keep: .object(keep))
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands.isEmpty)
  }

  @Test func missingAndStaleKeepAliveFactsProtectThePage() async throws {
    let fixture = try Fixture()
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    try fixture.report("target0", ["type": "latch", "generation": "G", "eventSeq": 3])
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands.isEmpty)
    try fixture.feed("target0", handled: 3)
    #expect(await runner.sweep() == ["target0"])
    fixture.commands.removeAll()
    _ = fixture.store.registerKeepAliveRuntime()
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands.isEmpty)
  }

  @Test func pendingNativePermissionProtectsThePage() async throws {
    let fixture = try Fixture()
    fixture.pendingPermission.insert("target0")
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands.isEmpty)
  }

  @Test func appClockStopsWhileInactiveAndTimerCancels() async throws {
    let fixture = try Fixture()
    let runner = fixture.runner(idleMs: 1_000)
    #expect(runner.start())
    defer { runner.stop() }
    #expect(fixture.scheduledInterval == 30_000)
    fixture.now = 400
    fixture.notifications.post(name: NSApplication.didResignActiveNotification, object: nil)
    fixture.now = 10_000
    #expect(runner.activeMilliseconds == 400)
    #expect(await runner.sweep().isEmpty)
    fixture.notifications.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    fixture.now = 10_600
    #expect(runner.activeMilliseconds == 1_000)
    #expect(await runner.sweep() == ["target0"])
    runner.stop()
    #expect(fixture.timerCancelled)
  }

  @Test func delayedSelectionCommitsResetTheHiddenClock() async throws {
    let fixture = try Fixture()
    let runner = fixture.runner(idleMs: 1_000)
    #expect(runner.start())
    defer { runner.stop() }
    fixture.now = 900
    #expect(fixture.store.pauseDeliveryForTesting())
    try fixture.store.dispatch(Command("activate", ["target0"]))
    try fixture.store.dispatch(Command("activate", ["active"]))
    #expect(await runner.sweep().isEmpty)
    fixture.store.resumeDeliveryForTesting()
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    fixture.now = 1_000
    #expect(await runner.sweep().isEmpty)
    fixture.now = 1_900
    #expect(await runner.sweep() == ["target0"])
  }

  @Test func undeliveredSelectionCommitsProtectThePagePastItsOldDeadline() async throws {
    let fixture = try Fixture()
    let runner = fixture.runner(idleMs: 1_000)
    #expect(runner.start())
    defer { runner.stop() }
    fixture.now = 900
    #expect(fixture.store.pauseDeliveryForTesting())
    try fixture.store.dispatch(Command("activate", ["target0"]))
    try fixture.store.dispatch(Command("activate", ["active"]))
    fixture.now = 1_500
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands.isEmpty)
    fixture.store.resumeDeliveryForTesting()
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    #expect(await runner.sweep().isEmpty)
  }

  @Test func restartClearsReasonsForRegistrationsReplacedWhileStopped() async throws {
    let fixture = try Fixture()
    fixture.replies["target0"] = .success(.array([.string("optedOut")]))
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(runner.lastChromeReasons["target0"] == ["optedOut"])
    runner.stop()
    fixture.register("target0")
    #expect(runner.start())
    #expect(runner.lastChromeReasons["target0"] == nil)
  }

  @Test func restartingResetsPressureUntilTheNewObserverReports() throws {
    let fixture = try Fixture()
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    runner.setMemoryPressure(.critical)
    runner.stop()
    #expect(runner.start())
    #expect(runner.memoryPressure == .normal)
  }

  @Test func onlyOneRunnerCanStartAtATime() throws {
    let fixture = try Fixture()
    let first = fixture.runner()
    let second = fixture.runner()
    #expect(first.start())
    defer { first.stop(); second.stop() }
    #expect(!second.start())
    #expect(TabSleepRunner.hasActiveRunner)
    first.stop()
    #expect(second.start())
  }

  @Test func sleepOnRequestSleepsAPlainBackgroundTabWithoutWaitingForTheIdleTimer() async throws {
    let fixture = try Fixture()
    let runner = fixture.runner(idleMs: 36_000_000)
    #expect(runner.start())
    defer { runner.stop() }
    #expect(await runner.sweep().isEmpty)
    #expect(fixture.commands.isEmpty)
    #expect(await runner.sleepOnRequest("target0"))
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep, Self.workProbe, .sleepIfEligible(false)])
  }

  @Test func sleepOnRequestRefusesAProtectedTabWithoutAskingChrome() async throws {
    let fixture = try Fixture()
    try fixture.feed("target0", handled: 1, keep: ["capturing": true, "newTabShown": false, "pip": false, "displayRequest": false, "media": "none"])
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(!(await runner.sleepOnRequest("target0")))
    #expect(!(await runner.sleepOnRequest("active")))
    #expect(fixture.commands.isEmpty)
  }

  @Test func sleepOnRequestRefusesATabAskingForPermission() async throws {
    let fixture = try Fixture()
    fixture.pendingPermission = ["target0"]
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(!(await runner.sleepOnRequest("target0")))
    #expect(fixture.commands.isEmpty)
  }

  @Test(arguments: [["siteException"], ["audible"], ["pinnedTab", "audible"]])
  func sleepOnRequestHonoursChromesReasonsIncludingSiteExceptions(_ reasons: [String]) async throws {
    let fixture = try Fixture()
    fixture.replies["target0"] = .success(.array(reasons.map(PageValue.string)))
    let runner = fixture.runner()
    #expect(runner.start())
    defer { runner.stop() }
    #expect(!(await runner.sleepOnRequest("target0")))
    #expect(fixture.commands["target0"] == [.reasonsNotToSleep])
    #expect(runner.lastChromeReasons["target0"] == reasons)
  }

  @Test func sleepOnRequestDoesNothingWhileTheRunnerIsStopped() async throws {
    let fixture = try Fixture()
    let runner = fixture.runner()
    #expect(!(await runner.sleepOnRequest("target0")))
    #expect(fixture.commands.isEmpty)
  }
}
