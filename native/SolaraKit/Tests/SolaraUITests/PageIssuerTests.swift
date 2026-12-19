import Foundation
import SolaraModel
import SolaraStore
import Synchronization
import Testing
@testable import SolaraUI

@Test func pooledGuestDeliveryKeepsOnlyEventsWithGuestConsumers() {
  let events = ["onPageCreated", "onTabStrip", "onReady", "onNavigationChange", "onZoom", "onSecurity", "onFavicon",
    "onPageFocus", "onPagePress", "onDocumentCommitted", "onFindResult", "onProgress", "onPageGone"]
  #expect(events.filter(PageIssuer.pooledGuestNeedsEvent) == ["onPageCreated", "onReady", "onNavigationChange", "onSecurity", "onPageGone"])
}

@MainActor
final class IssuerProducer {
  var commands: [PageCommand] = []
  var created: [Bool] = []
  var clears = 0
  var retries = 0
  var invoke: (@MainActor (PageCommand, @escaping PageRegistry.Completion) -> Void)?

  func perform(_ command: PageCommand, completion: @escaping PageRegistry.Completion) {
    commands.append(command)
    if let invoke { invoke(command, completion) }
    else { completion(.success(.null)) }
  }
}

@MainActor
struct IssuerFixture {
  let store: Store
  let issuer: PageIssuer
  let producer: IssuerProducer
  let binding: PageHostBinding
  var id: String { binding.tabId }

  init(engine: PageEngine = .chromium, host: PageHost = .pooled, shown: String? = nil, fromNewTab: Bool = false, small: Bool = false, deliver: PageRegistry.Deliver? = nil) throws {
    store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://page.example/", "small": .bool(small)]])).result?.string)
    let id = try #require(store.state.windows[window]?.tabIds.first)
    if engine == .webKit { try store.dispatch(Command("updateTab", [.string(id), ["engine": "webkit"]])) }
    issuer = PageIssuer(store: store, registry: PageRegistry(), deliver: deliver)
    producer = IssuerProducer()
    let producer = producer
    let attached = issuer.attach(tabId: id, engine: engine, host: host, owner: producer,
      context: PageHostContext(navigationSeq: store.state.tabs[id]?.navigation.flatMap { Int(exactly: $0.seq) },
        contextRevision: 1, wasNewTab: fromNewTab, newTabShownUrl: shown),
      onCreated: { _, recovered in producer.created.append(recovered) },
      onClearNewTabShown: { _, _ in producer.clears += 1 },
      onNeedsFollow: { _ in producer.retries += 1 },
      perform: producer.perform)
    binding = try #require(attached)
  }

  func feed(_ sequence: Int, epoch: Int) -> JSONValue {
    ["type": "keepAlive", "epoch": JSONValue(epoch), "seq": JSONValue(sequence), "handled": 0,
      "keep": ["capturing": false, "newTabShown": false, "pip": false, "displayRequest": false, "media": "none"],
      "reveal": ["fullscreen": false, "crashed": false, "unresponsive": false, "scrolledDown": false, "sharing": false]]
  }
}

@MainActor
private final class HeldDeliveries {
  var work: [@MainActor () -> Void] = []

  func runOnce() {
    let queued = work
    work.removeAll()
    for item in queued { item() }
  }

  func runAll() {
    var rounds = 0
    while !work.isEmpty && rounds < 10 {
      let queued = work
      work.removeAll()
      for item in queued { item() }
      rounds += 1
    }
  }
}

@MainActor
private func heldPageAnswer(_ command: PageCommand = .livePage, incognito: Bool, closing: Bool, throughRegistry: Bool = false) throws -> [Result<PageValue, PageRegistryError>] {
  let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
  let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://private.example/secret", "incognito": .bool(incognito)]])).result?.string)
  let id = try #require(store.state.windows[window]?.tabIds.first)
  let held = HeldDeliveries()
  let issuer = PageIssuer(store: store, registry: PageRegistry(), deliver: { held.work.append($0) })
  let producer = IssuerProducer()
  producer.invoke = { command, finish in finish(.success(command.resultKind == .array ? .array([]) : .null)) }
  let binding = try #require(issuer.attach(tabId: id, engine: .chromium, host: .pooled, owner: producer,
    context: PageHostContext(navigationSeq: store.state.tabs[id]?.navigation.flatMap { Int(exactly: $0.seq) },
      contextRevision: 1, wasNewTab: false, newTabShownUrl: nil),
    perform: producer.perform))
  held.runAll()
  var results: [Result<PageValue, PageRegistryError>] = []
  if throughRegistry {
    _ = issuer.registry.call(try #require(binding.registration), command: command) { results.append($0) }
  } else {
    store.sequence { issuer.issueInScope(tabId: id, identity: binding.identity, command: command) { results.append($0) } }
  }
  #expect(results.isEmpty)
  if throughRegistry {
    held.runOnce()
    #expect(results.isEmpty)
    #expect(!held.work.isEmpty)
  }
  if closing {
    try store.dispatch(Command("closeWindow", [.string(window)]))
    #expect(!issuer.isCurrent(binding))
    if throughRegistry {
      issuer.retire(binding)
      #expect(issuer.registry.descriptors.isEmpty)
    }
  }
  held.runAll()
  return results
}

@MainActor
@Suite struct PageIssuerTests {
  @Test(arguments: [PageEngine.chromium, .webKit])
  func storedMuteFollowsReadyAndUnmutedMedia(engine: PageEngine) throws {
    let held = HeldDeliveries()
    let fixture = try IssuerFixture(engine: engine, deliver: { held.work.append($0) })
    let issuer = fixture.issuer
    let store = fixture.store
    let binding = fixture.binding
    let startup = OwnedStoreStartup()
    let previous = (PageIssuer.shared, NativeStoreHandle.resolve, NativeStoreHandle.ownsWorkspace, NativeStoreHandle.opened)
    defer {
      startup.stop()
      PageIssuer.shared = previous.0
      NativeStoreHandle.resolve = previous.1
      NativeStoreHandle.ownsWorkspace = previous.2
      NativeStoreHandle.opened = previous.3
    }
    PageIssuer.shared = issuer
    NativeStoreHandle.resolve = { store }
    NativeStoreHandle.ownsWorkspace = true
    NativeStoreHandle.opened = true
    func mute(_ on: Bool) throws {
      _ = try store.dispatch(Command("setMuted", [JSONValue([fixture.id]), .bool(on)]), origin: .native)
    }
    func ready() {
      _ = issuer.reserveEvent(binding, name: "onReady", payload: ["browserId": 42, "tabId": 0])
    }
    func unmuted() {
      _ = issuer.reserveEvent(binding, name: "onMedia", payload: ["playing": true, "muted": false])
    }
    try mute(true)
    held.runAll()
    ready()
    held.runAll()
    #expect(fixture.producer.commands == [.setMuted(true)])
    fixture.producer.commands.removeAll()
    var subscribed = false
    startup.install { source, _ in
      let listener = source.subscribe { _ in }
      subscribed = true
      return { source.unsubscribe(listener) }
    }
    #expect(subscribed)
    ready()
    unmuted()
    held.runAll()
    #expect(fixture.producer.commands == [.setMuted(true)])
    fixture.producer.commands.removeAll()
    _ = issuer.reserveEvent(binding, name: "onMedia", payload: ["playing": true])
    unmuted()
    for _ in 0..<3 {
      _ = issuer.reserveEvent(binding, name: "onMedia", payload: ["playing": true, "muted": true])
      held.runAll()
      #expect(fixture.producer.commands.isEmpty)
    }
    _ = issuer.reserveEvent(binding, name: "onMedia", payload: ["muted": false])
    held.runAll()
    #expect(fixture.producer.commands.isEmpty)
    unmuted()
    held.runAll()
    #expect(fixture.producer.commands == [.setMuted(true)])
    fixture.producer.commands.removeAll()
    unmuted()
    try mute(false)
    held.runAll()
    ready()
    held.runAll()
    #expect(fixture.producer.commands.isEmpty)
    try mute(true)
    let first = NSObject()
    let second = NSObject()
    issuer.associateNativePage(binding, page: first)
    ready()
    _ = issuer.reserveEvent(binding, name: "onCrashed", payload: [:])
    issuer.associateNativePage(binding, page: second)
    held.runAll()
    #expect(fixture.producer.commands.isEmpty)
    ready()
    held.runAll()
    #expect(fixture.producer.commands == [.setMuted(true)])
    fixture.producer.commands.removeAll()
    ready()
    NativeStoreHandle.ownsWorkspace = false
    held.runAll()
    NativeStoreHandle.ownsWorkspace = true
    unmuted()
    issuer.retire(binding)
    held.runAll()
    #expect(fixture.producer.commands.isEmpty)
    try store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": true]]))
    try store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": false]]))
    let awakeOwner = IssuerProducer()
    let awakeTab = try #require(store.state.tabs[fixture.id])
    let awake = try #require(issuer.attach(tabId: fixture.id, engine: engine, host: .pooled,
      owner: awakeOwner, context: issuer.initialContext(for: awakeTab), perform: awakeOwner.perform))
    _ = issuer.reserveEvent(awake, name: "onReady", payload: ["browserId": 43])
    held.runAll()
    #expect(awakeOwner.commands == [.setMuted(true)])
    let destination = try #require(try store.dispatch(Command("createWindow", [])).result?.string)
    try store.dispatch(Command("moveTabsToWindow", [[.string(fixture.id)], .string(destination)]))
    let movedOwner = IssuerProducer()
    let movedTab = try #require(store.state.tabs[fixture.id])
    let moved = try #require(issuer.attach(tabId: fixture.id, engine: engine, host: .pooled,
      owner: movedOwner, context: issuer.initialContext(for: movedTab), perform: movedOwner.perform))
    defer { issuer.retire(moved) }
    _ = issuer.reserveEvent(moved, name: "onReady", payload: ["browserId": 44])
    held.runAll()
    #expect(movedOwner.commands == [.setMuted(true)])
  }

  #if DEBUG && SOLARA_PROBES
  @Test func heldNavigationMatchesOneURLAndReleasesOnce() throws {
    let held = HeldDeliveries()
    let fixture = try IssuerFixture(deliver: { held.work.append($0) })
    let issuer = fixture.issuer
    let target = "https://held.example/"
    let first = "https://first.example/"
    issuer.holdNavigation(tab: fixture.id, url: target)
    _ = issuer.reserveEvent(fixture.binding, name: "onNavigationChange", payload: navigation(first))
    held.runAll()
    #expect(fixture.store.state.tabs[fixture.id]?.url == first)
    #expect(!issuer.navigationHeld(release: false))
    _ = issuer.reserveEvent(fixture.binding, name: "onNavigationChange", payload: navigation(target))
    held.runAll()
    #expect(issuer.navigationHeld(release: false))
    #expect(fixture.store.state.tabs[fixture.id]?.url == first)
    #expect(issuer.navigationHeld(release: true))
    held.runAll()
    #expect(fixture.store.state.tabs[fixture.id]?.url == target)
    #expect(!issuer.navigationHeld(release: true))
  }
  #endif

  private func navigation(_ url: String, title: String = "", loading: Bool = false) -> JSONValue {
    ["url": .string(url), "title": .string(title), "isLoading": .bool(loading), "canGoBack": false, "canGoForward": true]
  }

  @Test(arguments: [PageHost.reactNative, .pooled], [false, true])
  func admittedHistoryReportsCannotRestoreAnOldOverlay(host: PageHost, forward: Bool) throws {
    let kept = "https://page.example/"
    let later = "https://next.example/"
    let held = HeldDeliveries()
    let fixture = try IssuerFixture(host: host, fromNewTab: true, deliver: { held.work.append($0) })
    let issuer = fixture.issuer
    let binding = fixture.binding
    let store = fixture.store
    _ = issuer.reserveEvent(binding, name: "onNavigationChange", payload: navigation("https://current.example/", title: "B"))
    #expect(issuer.presentForwardOverlay(tabId: fixture.id, showing: true, first: (kept, "A")))
    held.runAll()
    let a = try #require(issuer.reserveEvent(binding, name: "onNavigationChange", payload: navigation(kept, title: "A")))
    #expect(issuer.navigationPresentationCrashed(binding, eventSeq: a) == false)
    held.work.append { [self] in
      #expect(issuer.eventEnvelope(binding, name: "onNavigationChange", payload: navigation(kept, title: "A"), eventSeq: a) == nil)
    }
    if forward {
      #expect(issuer.presentForwardOverlay(tabId: fixture.id, showing: false))
    } else {
      _ = issuer.reserveEvent(binding, name: "onNavigationChange", payload: navigation(later, title: "C"))
    }
    held.runAll()
    #expect(issuer.runtimeState(tabId: fixture.id)?.newTabShown == false)
    #expect(store.state.tabs[fixture.id]?.url == (forward ? kept : later))
  }

  @Test(arguments: [PageHost.reactNative, .pooled], [false, true])
  func replacementRetainsTheOverlayUntilItsFirstDifferentDocument(host: PageHost, retireFirst: Bool) throws {
    let kept = "https://page.example/"
    let later = "https://next.example/"
    let fixture = try IssuerFixture(host: host, fromNewTab: true)
    let store = fixture.store
    let issuer = fixture.issuer
    _ = issuer.reserveEvent(fixture.binding, name: "onNavigationChange", payload: navigation("https://current.example/", title: "B"))
    #expect(issuer.presentForwardOverlay(tabId: fixture.id, showing: true, first: (kept, "A")))
    let oldPage = NSObject()
    issuer.associateNativePage(fixture.binding, page: oldPage)
    if retireFirst { issuer.retire(fixture.binding) }
    let owner = IssuerProducer()
    let tab = try #require(store.state.tabs[fixture.id])
    let replacement = try #require(issuer.attach(tabId: fixture.id, engine: .chromium, host: host, owner: owner,
      context: issuer.initialContext(for: tab), perform: owner.perform))
    let nextPage = NSObject()
    issuer.associateNativePage(replacement, page: nextPage)
    if !retireFirst {
      store.enqueuePageReport(id: fixture.id, report: ["type": "gone", "generation": .string(fixture.binding.sessionGeneration)])
      store.sequence {}
    }
    _ = issuer.reserveEvent(replacement, name: "onNavigationChange", payload: navigation(kept, title: "A"))
    #expect(issuer.runtimeState(tabId: fixture.id)?.newTabShown == true)
    #expect(store.state.tabs[fixture.id]?.url == "")
    #expect(issuer.follow(replacement))
    #expect(owner.commands.isEmpty)
    _ = issuer.reserveEvent(replacement, name: "onNavigationChange", payload: navigation(later, title: "C"))
    #expect(issuer.runtimeState(tabId: fixture.id)?.newTabShown == false)
    #expect(store.state.tabs[fixture.id]?.url == later)
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func currentNavigationPresentationCarriesCrashRecovery(host: PageHost) throws {
    let fixture = try IssuerFixture(host: host)
    let issuer = fixture.issuer
    let binding = fixture.binding
    let url = "https://current.example/"
    let previous = PageIssuer.consumePromptEvent
    PageIssuer.consumePromptEvent = { _, _, name, _ in name == "onDocumentCommitted" }
    defer { PageIssuer.consumePromptEvent = previous }
    _ = issuer.reserveEvent(binding, name: "onCrashed", payload: [:])
    let crashed = try #require(issuer.reserveEvent(binding, name: "onNavigationChange", payload: navigation(url)))
    #expect(issuer.navigationPresentationCrashed(binding, eventSeq: crashed) == true)
    _ = issuer.reserveEvent(binding, name: "onDocumentCommitted", payload: [:])
    let recovered = try #require(issuer.reserveEvent(binding, name: "onNavigationChange", payload: navigation(url)))
    #expect(issuer.navigationPresentationCrashed(binding, eventSeq: crashed) == nil)
    #expect(issuer.navigationPresentationCrashed(binding, eventSeq: recovered) == false)
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func outgoingDocumentCanReportBeforeTheKeptHistoryEntryArrives(host: PageHost) throws {
    let fixture = try IssuerFixture(host: host, fromNewTab: true)
    let issuer = fixture.issuer
    let binding = fixture.binding
    let source = "https://current.example/"
    let first = "https://first.example/"
    _ = issuer.reserveEvent(binding, name: "onNavigationChange", payload: navigation(source, title: "B"))
    #expect(issuer.presentForwardOverlay(tabId: fixture.id, showing: true, first: (first, "A")))
    _ = issuer.reserveEvent(binding, name: "onNavigationChange", payload: navigation(source, title: "B", loading: true))
    #expect(fixture.store.forwardOverlay(fixture.id)?.url == first)
    #expect(fixture.store.state.tabs[fixture.id]?.url == "")
    _ = issuer.reserveEvent(binding, name: "onDocumentCommitted", payload: [:])
    _ = issuer.reserveEvent(binding, name: "onNavigationChange", payload: navigation(first, title: "A"))
    #expect(fixture.store.forwardOverlay(fixture.id)?.url == first)
    #expect(issuer.presentForwardOverlay(tabId: fixture.id, showing: false))
    #expect(fixture.store.state.tabs[fixture.id]?.url == first)
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func rendererAndAppHistoryURLsKeepTheSameOverlay(host: PageHost) throws {
    let fixture = try IssuerFixture(host: host, fromNewTab: true)
    _ = fixture.issuer.reserveEvent(fixture.binding, name: "onNavigationChange", payload: navigation("https://current.example/"))
    #expect(fixture.issuer.presentForwardOverlay(tabId: fixture.id, showing: true, first: ("chrome://version/", "Version")))
    _ = fixture.issuer.reserveEvent(fixture.binding, name: "onNavigationChange", payload: navigation("solara://version/"))
    #expect(fixture.store.menuHistoryFacts(fixture.id).newTabShown)
    #expect(fixture.store.state.tabs[fixture.id]?.url == "")
    #expect(fixture.issuer.presentForwardOverlay(tabId: fixture.id, showing: false))
    #expect(fixture.store.state.tabs[fixture.id]?.url == "solara://version/")
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func prewarmAdoptionContinuesSamplingTheSameLoad(host: PageHost) throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
    let window = try #require(try store.dispatch(Command("createWindow", [[]])).result?.string)
    let id = try #require(store.state.windows[window]?.tabIds.first)
    let issuer = PageIssuer(store: store, registry: PageRegistry())
    let producer = IssuerProducer()
    let binding = try #require(issuer.attach(tabId: id, engine: .chromium, host: host, owner: producer,
      context: .init(navigationSeq: nil, contextRevision: 0, wasNewTab: true, newTabShownUrl: nil),
      perform: producer.perform))
    let page = NSObject()
    let loadId = UUID()
    issuer.associateNativePage(binding, page: page, loadId: loadId)
    func sample(_ value: Double, on binding: PageHostBinding, load: UUID) -> Int? {
      issuer.reserveEvent(binding, name: "onProgress", payload: ["progress": .number(value), "loadId": .string(load.uuidString)])
    }
    #expect(sample(0.2, on: binding, load: loadId) == nil)
    #expect(issuer.runtimeState(tabId: id)?.loadProgress == 0)
    let url = "https://prewarm.example/"
    _ = issuer.reserveEvent(binding, name: "onNavigationChange", payload: navigation(url, loading: true))
    #expect(store.state.tabs[id]?.navigation?.url == url)
    #expect(issuer.follow(binding))
    #expect(producer.commands.isEmpty)
    #expect(sample(0.6, on: binding, load: loadId) != nil)
    #expect(issuer.runtimeState(tabId: id)?.loadProgress == 0.6)

    let target = try #require(try store.dispatch(Command("createWindow", [[]])).result?.string)
    try store.dispatch(Command("moveTabsToWindow", [JSONValue([id]), .string(target)]))
    #expect(sample(0.65, on: binding, load: loadId) != nil)
    let moved = try #require(store.state.tabs[id])
    #expect(moved.windowId == target)
    let next = IssuerProducer()
    let rebound = try #require(issuer.attach(tabId: id, engine: .chromium, host: host, owner: next,
      context: issuer.initialContext(for: moved), perform: next.perform))
    issuer.associateNativePage(rebound, page: page, loadId: loadId)
    #expect(issuer.follow(rebound))
    #expect(next.commands.isEmpty)
    #expect(!issuer.isFreshNavigationAfterTransfer(rebound))
    #expect(issuer.runtimeState(tabId: id)?.loadProgress == 0.65)
    #expect(sample(0.75, on: rebound, load: loadId) != nil)
    try store.dispatch(Command("navigate", [.string(id), .string(url)]))
    #expect(issuer.isFreshNavigationAfterTransfer(rebound) == (host == .reactNative))
    #expect(issuer.runtimeState(tabId: id)?.loadProgress == 0)
    #expect(sample(0.8, on: rebound, load: loadId) == nil)
    let request = try #require(store.state.tabs[id]?.navigation)
    var execution = PageExecutionMemory(initial: nil)
    execution.stage(navigation: .init(seq: Int(request.seq), url: url, userInitiated: true), url: url,
      userInitiated: true, revision: store.pageNavigationRevision(id))
    execution.accepted(url: url)
    let nextLoad = UUID()
    issuer.noteExecuted(rebound, execution: execution.execution(url: url, constructor: false), loadId: nextLoad, retry: false)
    #expect(sample(0.9, on: rebound, load: loadId) == nil)
    #expect(sample(0.3, on: rebound, load: nextLoad) != nil)
    _ = issuer.reserveEvent(rebound, name: "onPageLoadStarted", payload: ["loadId": .string(loadId.uuidString)])
    #expect(sample(0.95, on: rebound, load: loadId) == nil)
    #expect(issuer.runtimeState(tabId: id)?.loadProgress == 0.3)
  }

  @Test(arguments: [PageHost.reactNative, .pooled], [false, true])
  func webKitErrorRetryStartsFreshProgress(host: PageHost, bypassCache: Bool) throws {
    let fixture = try IssuerFixture(engine: .webKit, host: host)
    let issuer = fixture.issuer
    let binding = fixture.binding
    let tab = try #require(fixture.store.state.tabs[fixture.id])
    let request = try #require(tab.navigation)
    let revision = fixture.store.pageNavigationRevision(tab.id)
    var execution = PageExecutionMemory(initial: .init(seq: Int(request.seq), url: request.url), revision: revision)
    execution.constructorCaptured(url: request.url)
    let page = NSObject()
    let first = UUID()
    issuer.associateNativePage(binding, page: page, loadId: first)
    issuer.noteExecuted(binding, execution: execution.execution(url: request.url, constructor: true), loadId: first, retry: false)
    func sample(_ value: Double, _ id: UUID) -> Int? {
      issuer.reserveEvent(binding, name: "onProgress", payload: ["progress": .number(value), "loadId": .string(id.uuidString)])
    }
    #expect(sample(0.4, first) != nil)
    #expect(issuer.runtimeState(tabId: tab.id)?.loadProgress == 0.4)
    _ = issuer.reserveEvent(binding, name: "onLoadError", payload: ["url": .string(request.url), "code": -1004])
    #expect(issuer.runtimeState(tabId: tab.id)?.loadProgress == 0)
    #expect(sample(1, first) == nil)
    let retry = UUID()
    let reload: PageCommand = bypassCache ? .forceReload : .reload
    fixture.producer.invoke = { command, finish in
      if command == reload { issuer.noteExecuted(binding, execution: nil, loadId: retry, retry: true) }
      finish(.success(.null))
    }
    issuer.issue(tabId: tab.id, identity: binding.identity, command: reload) { _ in }
    #expect(binding.executedNavigationSeq == Int(request.seq))
    #expect(sample(0.9, first) == nil)
    #expect(sample(0.6, retry) != nil)
    #expect(issuer.runtimeState(tabId: tab.id)?.loadProgress == 0.6)
    issuer.issue(tabId: tab.id, identity: binding.identity, command: .stopLoading) { _ in }
    #expect(sample(1, retry) == nil)
    #expect(issuer.runtimeState(tabId: tab.id)?.loadProgress == 0)
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func adoptedPageProgressSurvivesRemovalOfTheAdoptionID(host: PageHost) throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
    let window = try #require(try store.dispatch(Command("createWindow", [[]])).result?.string)
    let url = "https://adopted.example/"
    let id = try #require(try store.dispatch(Command("newTab", [.string(window), ["url": .string(url), "adoptId": "tab:fixture"]])).result?.string)
    let issuer = PageIssuer(store: store, registry: PageRegistry())
    let producer = IssuerProducer()
    let tab = try #require(store.state.tabs[id])
    #expect(tab.adoptId != nil)
    let binding = try #require(issuer.attach(tabId: id, engine: .chromium, host: host, owner: producer,
      context: issuer.initialContext(for: tab), perform: producer.perform))
    let loadId = UUID()
    let page = NSObject()
    issuer.associateNativePage(binding, page: page, loadId: loadId)
    let progress: JSONValue = ["progress": 0.55, "loadId": .string(loadId.uuidString)]
    #expect(issuer.reserveEvent(binding, name: "onProgress", payload: progress) != nil)
    let destination = try #require(try store.dispatch(Command("createWindow", [[]])).result?.string)
    try store.dispatch(Command("moveTabsToWindow", [JSONValue([id]), .string(destination)]))
    let moved = try #require(store.state.tabs[id])
    #expect(moved.adoptId == nil)
    let replacementOwner = IssuerProducer()
    let replacement = try #require(issuer.attach(tabId: id, engine: .chromium, host: host, owner: replacementOwner,
      context: issuer.initialContext(for: moved), perform: replacementOwner.perform))
    issuer.associateNativePage(replacement, page: page, loadId: loadId)
    #expect(issuer.follow(replacement))
    #expect(replacementOwner.commands.isEmpty)
    #expect(issuer.runtimeState(tabId: id)?.loadProgress == 0.55)
    let other = NSObject()
    issuer.associateNativePage(replacement, page: other, loadId: UUID())
    #expect(issuer.runtimeState(tabId: id)?.loadProgress == 0)
    #expect(issuer.reserveEvent(replacement, name: "onProgress", payload: progress) == nil)
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func navigationFromBlankKeepsHistoryAfterAnEarlierProducerAttached(host: PageHost) throws {
    let fixture = try IssuerFixture(host: host)
    try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["url": "", "title": ""]]))
    let first = "https://first.example/"
    try fixture.store.dispatch(Command("navigate", [.string(fixture.id), .string(first)]))
    #expect(!fixture.store.menuHistoryFacts(fixture.id).backToNewTab)
    #expect(!fixture.issuer.presentForwardOverlay(tabId: fixture.id, showing: true))
    _ = fixture.issuer.reserveEvent(fixture.binding, name: "onNavigationChange", payload: navigation(first))
    #expect(fixture.store.menuHistoryFacts(fixture.id).backToNewTab)
    #expect(fixture.issuer.presentForwardOverlay(tabId: fixture.id, showing: true))
    #expect(fixture.store.forwardOverlay(fixture.id)?.url == first)
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func internalHistoryWorksWhileTheOldPrewarmIsStillRegistered(host: PageHost) throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
    let window = try #require(try store.dispatch(Command("createWindow", [[]])).result?.string)
    let id = try #require(store.state.windows[window]?.tabIds.first)
    let issuer = PageIssuer(store: store, registry: PageRegistry())
    let producer = IssuerProducer()
    let tab = try #require(store.state.tabs[id])
    let prewarm = try #require(issuer.attach(tabId: id, engine: .chromium, host: host, owner: producer,
      context: issuer.initialContext(for: tab), perform: producer.perform))
    try store.dispatch(Command("navigate", [.string(id), "solara://history/"]))
    #expect(!issuer.isCurrent(prewarm))
    #expect(issuer.presentForwardOverlay(tabId: id, showing: true))
    #expect(store.state.tabs[id]?.url == "")
    issuer.retire(prewarm)
    #expect(store.forwardOverlay(id)?.url == "solara://history/")
    #expect(issuer.presentForwardOverlay(tabId: id, showing: false))
    #expect(store.state.tabs[id]?.url == "solara://history/")
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func discardClearsTheCurrentOverlay(host: PageHost) throws {
    let fixture = try IssuerFixture(host: host, fromNewTab: true)
    let url = "https://page.example/"
    _ = fixture.issuer.reserveEvent(fixture.binding, name: "onNavigationChange", payload: navigation(url))
    #expect(fixture.issuer.presentForwardOverlay(tabId: fixture.id, showing: true))
    _ = fixture.issuer.reserveEvent(fixture.binding, name: "onDiscarded", payload: ["url": .string(url)])
    #expect(fixture.store.forwardOverlay(fixture.id) == nil)
    #expect(fixture.issuer.runtimeState(tabId: fixture.id)?.newTabShown == false)
    #expect(!fixture.issuer.presentForwardOverlay(tabId: fixture.id, showing: false))
  }

  @Test(arguments: [PageHost.reactNative, .pooled], [false, true])
  func rendererActivationSurvivesOnlyOnTheCurrentHostAfterCancelledQuit(host: PageHost, retained: Bool) throws {
    let held = HeldDeliveries()
    let fixture = try IssuerFixture(host: host, deliver: { held.work.append($0) })
    let issuer = fixture.issuer
    let store = fixture.store
    let window = try #require(store.state.tabs[fixture.id]?.windowId)
    let selected = try #require(try store.dispatch(Command("newTab", [.string(window), ["url": "https://selected.example/"]])).result?.string)
    let otherWindow = try #require(try store.dispatch(Command("createWindow", [["url": "https://focused.example/"]])).result?.string)
    try store.dispatch(Command("setFocusedWindow", [.string(otherWindow)]))
    try store.dispatch(Command("setWindowKeptOnClose", [.string(window), .bool(retained)]))
    held.runAll()

    var epoch: Int? = 0
    var focused: [String] = []
    let previous = PageIssuer.routeRendererActivation
    defer { PageIssuer.routeRendererActivation = previous }
    PageIssuer.routeRendererActivation = { issuer, binding, allowsRetained in
      guard let admitted = epoch else { return }
      issuer.activateFromRenderer(binding, allowsRetained: allowsRetained, pooledWindow: { window }, allowed: { epoch == admitted },
        focusWindow: { focused.append($0) })
    }
    let reason: JSONValue = ["reason": retained ? "pictureInPicture" : "window"]
    #expect(issuer.reserveEvent(fixture.binding, name: "onActivateRequest", payload: reason) == nil)
    #expect(held.work.count == 1)

    let replacementOwner = IssuerProducer()
    let replacement = try #require(issuer.attach(tabId: fixture.id, engine: .chromium,
      host: host == .reactNative ? .pooled : .reactNative, owner: replacementOwner,
      context: fixture.binding.context, perform: replacementOwner.perform))
    issuer.retire(fixture.binding)
    #expect(issuer.reserveEvent(fixture.binding, name: "onActivateRequest", payload: reason) == nil)
    #expect(issuer.reserveEvent(replacement, name: "onActivateRequest", payload: reason) == nil)
    epoch = nil
    #expect(issuer.reserveEvent(replacement, name: "onActivateRequest", payload: reason) == nil)
    epoch = 1
    held.runAll()

    #expect(issuer.registry.descriptors.map(\.registration) == [replacement.registration].compactMap { $0 })
    #expect(store.state.activeTabId(window) == selected)
    #expect(store.state.ui.focusedWindowId == otherWindow)
    #expect(focused.isEmpty)
    #expect(store.state.windows[window]?.keptOnClose == (retained ? true : nil))

    if retained {
      #expect(issuer.reserveEvent(replacement, name: "onActivateRequest", payload: ["reason": "page"]) == nil)
      held.runAll()
      #expect(focused.isEmpty)
      #expect(store.state.activeTabId(window) == selected)
    }

    #expect(issuer.reserveEvent(replacement, name: "onActivateRequest", payload: reason) == nil)
    store.enqueueSequenced(Command("setFocusedWindow", [.string(window)]), origin: .native)
    held.runAll()
    #expect(store.state.activeTabId(window) == selected)
    #expect(focused.isEmpty)
    try store.dispatch(Command("setFocusedWindow", [.string(otherWindow)]))

    #expect(issuer.reserveEvent(replacement, name: "onActivateRequest", payload: reason) == nil)
    held.runAll()
    #expect(store.state.activeTabId(window) == fixture.id)
    #expect(store.state.ui.focusedWindowId == window)
    #expect(focused == [window])

    let previousLifecycle = PageIssuer.lifecycleEvent
    defer { PageIssuer.lifecycleEvent = previousLifecycle }
    let payload: JSONValue = ["text": "live fixture"]
    var delivered: [PageIdentity] = []
    PageIssuer.lifecycleEvent = { sender, binding, name, report in
      if sender === issuer, name == "onStatus", report == payload { delivered.append(binding.identity) }
    }
    #expect(issuer.reserveEvent(fixture.binding, name: "onStatus", payload: payload) == nil)
    #expect(issuer.reserveEvent(replacement, name: "onStatus", payload: payload) != nil)
    held.runAll()
    #expect(delivered == [replacement.identity])
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func activationRequiresTheCurrentWindowPlacement(host: PageHost) throws {
    let delivery = HeldDeliveries()
    let fixture = try IssuerFixture(host: host, deliver: { delivery.work.append($0) })
    let window = try #require(fixture.store.state.tabs[fixture.id]?.windowId)
    let destination = try #require(try fixture.store.dispatch(Command("createWindow", [])).result?.string)
    var placed = window
    var revealed: [String] = []
    func activate(_ binding: PageHostBinding) {
      fixture.store.sequence {
        fixture.issuer.activateFromRenderer(binding, allowsRetained: false, pooledWindow: { placed },
          allowed: { true }, focusWindow: { revealed.append($0) })
      }
    }
    delivery.runAll()
    activate(fixture.binding)
    try fixture.store.dispatch(Command("moveTabsToWindow", [[.string(fixture.id)], .string(destination)]))
    activate(fixture.binding)
    delivery.runAll()
    #expect(revealed.isEmpty)

    if host == .pooled {
      placed = destination
      activate(fixture.binding)
      delivery.runAll()
    } else {
      let owner = IssuerProducer()
      let context = PageHostContext.initial(navigationSeq: fixture.store.state.tabs[fixture.id]?.navigation.flatMap { Int(exactly: $0.seq) },
        wasNewTab: false, cached: nil)
      let replacement = try #require(fixture.issuer.attach(tabId: fixture.id, engine: .chromium, host: .reactNative,
        owner: owner, context: context, perform: owner.perform))
      activate(replacement)
      delivery.runAll()
    }
    #expect(revealed == [destination])
  }

  @Test(arguments: [false, true])
  func rendererActivationCanTargetTheWindowOfAKeeperParkedPage(retained: Bool) throws {
    let delivery = HeldDeliveries()
    let fixture = try IssuerFixture(deliver: { delivery.work.append($0) })
    let store = fixture.store
    let window = try #require(store.state.tabs[fixture.id]?.windowId)
    let profile = try #require(store.state.tabs[fixture.id]?.profileId)
    let selected = try #require(try store.dispatch(Command("newTab", [.string(window), ["url": "https://other.example/"]])).result?.string)
    try store.dispatch(Command("setWindowKeptOnClose", [.string(window), .bool(retained)]))
    let page = HoldingPage()
    let pool = TabViewPool(slots: TabSlots(), make: { _, _ in page }, schedule: { _ in })
    pool.update([TabViewWanted(tabId: fixture.id, windowId: window, shown: .none, profileId: profile)])
    pool.reconcile()
    #expect(page.view.superview === pool.keeper)
    #expect(store.state.activeTabId(window) == selected)

    let previous = PageIssuer.routeRendererActivation
    defer { PageIssuer.routeRendererActivation = previous }
    var focused: [String] = []
    PageIssuer.routeRendererActivation = { issuer, binding, allowsRetained in
      issuer.activateFromRenderer(binding, allowsRetained: allowsRetained,
        pooledWindow: { pool.placedWindow(binding.tabId, allowKeeper: true, window: { _ in nil }) },
        allowed: { true }, focusWindow: { focused.append($0) })
    }
    if retained {
      #expect(fixture.issuer.reserveEvent(fixture.binding, name: "onActivateRequest", payload: ["reason": "page"]) == nil)
      delivery.runAll()
      #expect(store.state.activeTabId(window) == selected)
      #expect(focused.isEmpty)
    }
    let reason: JSONValue = ["reason": retained ? "pictureInPicture" : "page"]
    #expect(fixture.issuer.reserveEvent(fixture.binding, name: "onActivateRequest", payload: reason) == nil)
    delivery.runAll()
    #expect(store.state.activeTabId(window) == fixture.id)
    #expect(focused == [window])
  }

  @Test func pictureInPictureReturnCannotUndoLaterWindowRetention() throws {
    let delivery = HeldDeliveries()
    let fixture = try IssuerFixture(host: .reactNative, deliver: { delivery.work.append($0) })
    let window = try #require(fixture.store.state.tabs[fixture.id]?.windowId)
    var revealed: [String] = []
    func activate() {
      fixture.issuer.activateFromRenderer(fixture.binding, allowsRetained: true,
        allowed: { true }, focusWindow: { revealed.append($0) })
    }
    activate()
    try fixture.store.dispatch(Command("setWindowKeptOnClose", [.string(window), true]))
    delivery.runAll()
    #expect(revealed.isEmpty)
    activate()
    delivery.runAll()
    #expect(revealed == [window])
  }

  @Test func latestRendererActivationWinsWithoutMaskingUserSelection() throws {
    let delivery = HeldDeliveries()
    let fixture = try IssuerFixture(host: .reactNative, deliver: { delivery.work.append($0) })
    let window = try #require(fixture.store.state.tabs[fixture.id]?.windowId)
    let second = try #require(try fixture.store.dispatch(Command("newTab", [.string(window), ["url": "https://second.example/"]])).result?.string)
    let third = try #require(try fixture.store.dispatch(Command("newTab", [.string(window), ["url": "https://third.example/"]])).result?.string)
    let owner = IssuerProducer()
    let context = PageHostContext.initial(navigationSeq: fixture.store.state.tabs[second]?.navigation.flatMap { Int(exactly: $0.seq) },
      wasNewTab: false, cached: nil)
    let other = try #require(fixture.issuer.attach(tabId: second, engine: .chromium, host: .reactNative,
      owner: owner, context: context, perform: owner.perform))
    var revealed: [String] = []
    func activate(_ binding: PageHostBinding) {
      fixture.issuer.activateFromRenderer(binding, allowsRetained: false,
        allowed: { true }, focusWindow: { revealed.append($0) })
    }
    activate(fixture.binding)
    activate(other)
    delivery.runAll()
    #expect(fixture.store.state.activeTabId(window) == second)
    #expect(revealed == [window])

    activate(fixture.binding)
    try fixture.store.dispatch(Command("activate", [.string(third)]))
    delivery.runAll()
    #expect(fixture.store.state.activeTabId(window) == third)
    #expect(revealed == [window])

    activate(fixture.binding)
    try fixture.store.dispatch(Command("activate", [.string(second)]))
    try fixture.store.dispatch(Command("activate", [.string(third)]))
    delivery.runAll()
    #expect(fixture.store.state.activeTabId(window) == third)
    #expect(revealed == [window])

    activate(fixture.binding)
    activate(other)
    fixture.issuer.retire(other)
    delivery.runAll()
    #expect(fixture.store.state.activeTabId(window) == fixture.id)
    #expect(revealed == [window, window])
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func foregroundSelectionFencesBackgroundActivation(host: PageHost) throws {
    let delivery = HeldDeliveries()
    let fixture = try IssuerFixture(host: host, deliver: { delivery.work.append($0) })
    let window = try #require(fixture.store.state.tabs[fixture.id]?.windowId)
    let foreground = try #require(try fixture.store.dispatch(Command("createWindow", [["url": "https://one.example/"]])).result?.string)
    let first = try #require(fixture.store.state.activeTabId(foreground))
    let second = try #require(try fixture.store.dispatch(Command("newTab", [.string(foreground), ["url": "https://two.example/"]])).result?.string)
    try fixture.store.dispatch(Command("setFocusedWindow", [.string(foreground)]))
    delivery.runAll()
    var focused: [String] = []
    fixture.issuer.activateFromRenderer(fixture.binding, allowsRetained: false, pooledWindow: { window },
      allowed: { true }, focusWindow: { focused.append($0) })
    try fixture.store.dispatch(Command("activate", [.string(first)]))
    try fixture.store.dispatch(Command("activate", [.string(second)]))
    delivery.runAll()
    #expect(fixture.store.state.ui.focusedWindowId == foreground)
    #expect(fixture.store.state.activeTabId(foreground) == second)
    #expect(focused.isEmpty)
  }

  @Test(arguments: [PageHost.reactNative, .pooled], ["Peek", "Little Solara"])
  func deferredRendererEscapeRejectsChangedPlacementQuitOrSurface(host: PageHost, surface: String) throws {
    let held = HeldDeliveries()
    let fixture = try IssuerFixture(host: host, small: surface == "Little Solara", deliver: { held.work.append($0) })
    let store = fixture.store
    let window = try #require(store.state.tabs[fixture.id]?.windowId)
    let peek = surface == "Peek"
    let owner = IssuerProducer()
    let binding: PageHostBinding
    if peek {
      let id = try #require(try store.dispatch(Command("openPeek", [.string(fixture.id), "https://peek.example/"])).result?.string)
      let tab = try #require(store.state.tabs[id])
      binding = try #require(fixture.issuer.attach(tabId: id, engine: .chromium, host: host,
        owner: owner, context: PageHostContext.initial(navigationSeq: tab.navigation.flatMap { Int(exactly: $0.seq) },
          wasNewTab: tab.url.isEmpty, cached: nil), perform: owner.perform))
    } else {
      binding = fixture.binding
    }
    let source = try #require(PageOpenSource(state: store.state, memory: store.memory, tabId: binding.tabId))
    var quitEpoch: Int? = 0
    var pooledWindow: String? = window
    var revision: UInt64 = 0
    var dismissed = 0
    func schedule() throws {
      let current = fixture.issuer.rendererCommandScope(binding, source: source,
        pooledWindow: { pooledWindow }, epoch: { quitEpoch }, allowPeek: peek, surfaceRevisions: { [revision] })
      let admitted = try #require(current)
      fixture.issuer.afterIngress {
        if admitted() { dismissed += 1 }
      }
    }

    try schedule()
    quitEpoch = nil
    quitEpoch = 1
    held.runAll()
    #expect(dismissed == 0)

    try schedule()
    revision += 2
    held.runAll()
    #expect(dismissed == 0)

    try schedule()
    try store.dispatch(Command("setFind", [.string(binding.tabId), ["open": true]]))
    try store.dispatch(Command("setFind", [.string(binding.tabId), ["open": false]]))
    held.runAll()
    #expect(dismissed == 0)

    try schedule()
    held.runAll()
    #expect(dismissed == 1)

    try schedule()
    if peek {
      try store.dispatch(Command("closePeek", [.string(window)]))
      try store.dispatch(Command("openPeek", [.string(fixture.id), "https://peek.example/"]))
    } else {
      let target = try #require(try store.dispatch(Command("createWindow", [[:]])).result?.string)
      try store.dispatch(Command("moveTabsToWindow", [.array([.string(binding.tabId)]), .string(target)]))
      pooledWindow = target
    }
    held.runAll()
    #expect(dismissed == 1)
  }

  @Test func inlinePermissionRegistrationRetiresWhenPoolTakesOver() throws {
    let fixture = try IssuerFixture(host: .reactNative, deliver: { $0() })
    let inlineRegistration = try #require(fixture.binding.registration)
    var retired: [PageRegistration] = []
    _ = fixture.issuer.registry.observe { event in
      if case .retired(let registration) = event { retired.append(registration) }
    }

    let pooled = IssuerProducer()
    let replacement = try #require(fixture.issuer.attach(tabId: fixture.id, engine: .chromium, host: .pooled,
      owner: pooled, context: fixture.binding.context, perform: pooled.perform))
    #expect(retired == [inlineRegistration])
    #expect(fixture.issuer.binding(identity: fixture.binding.identity) == nil)
    #expect(fixture.issuer.binding(tabId: fixture.id) === replacement)
    #expect(fixture.issuer.isCurrent(replacement))

    fixture.issuer.retire(fixture.binding)
    #expect(retired == [inlineRegistration])
    #expect(fixture.issuer.isCurrent(replacement))
  }

  @MainActor
  @Test func lateReadyRefreshesWithoutACommitAndRetirementEvictsOnlyItsBinding() throws {
    let held = HeldDeliveries()
    let fixture = try IssuerFixture(deliver: { held.work.append($0) })
    held.runAll()
    let store = fixture.store
    let issuer = fixture.issuer
    let binding = fixture.binding
    let registration = try #require(binding.registration)
    let other = PageRegistration(tabID: "other", registrationGeneration: registration.registrationGeneration + 1)
    let row: JSONValue = ["ext": ["badgeText": "2"]]
    var cache = ExtensionActionCache()
    var queried: [Int] = []
    cache.refresh(ids: ["ext"], target: { (other, 40) }, read: { _, _ in row })
    issuer.onBrowserReady = { binding, browserId in
      guard let registration = binding.registration else { return }
      cache.refresh(ids: ["ext"], target: { (registration, browserId) }) { id, _ in
        queried.append(id)
        return row
      }
    }
    issuer.registry.observe { event in
      if case .retired(let registration) = event { cache.retire(registration) }
    }
    let beforeReady = store.rev
    #expect(issuer.reserveEvent(binding, name: "onReady", payload: ["browserId": 41]) != nil)
    #expect(store.rev == beforeReady)
    #expect(queried.isEmpty)
    held.runAll()
    #expect(queried == [41])
    #expect(cache.state(browserId: 41, registration: registration) == row.object)
    #expect(cache.state(browserId: 41, registration: other) == nil)
    #expect(issuer.reserveEvent(binding, name: "onReady", payload: ["browserId": 42]) != nil)
    issuer.retire(binding)
    held.runAll()
    #expect(queried == [41])
    #expect(cache.states == [40: row])
  }

  @MainActor
  @Test func mediaOnlyLiveCommitDoesNotRefreshActionsOrSettingsProfile() throws {
    let fixture = try IssuerFixture()
    let store = fixture.store
    let commits = Mutex<[Commit]>([])
    let token = store.subscribe { commit in commits.withLock { $0.append(commit) } }
    defer { store.unsubscribe(token) }
    #expect(fixture.issuer.reserveEvent(fixture.binding, name: "onMedia", payload: ["playing": true]) != nil)
    let media = try #require(commits.withLock { $0.last })
    #expect(media.changes.live.upserted == [fixture.id])
    #expect(media.changes.tabs.isEmpty)
    #expect(!ExtensionPresentation.affectsActions(media))
    #expect(ExtensionPresentation.focusedProfileChange(media, from: ExtensionPresentation.focusedProfile(in: store.state)) == nil)
    let tab = try store.dispatch(Command("updateTab", [.string(fixture.id), ["engine": "webkit"]]), origin: .native)
    #expect(ExtensionPresentation.affectsActions(tab))
  }

  @Test(arguments: [PageEngine.chromium, .webKit], [PageHost.pooled, .reactNative])
  func unsavedWorkProbeDeliversPostedJSON(engine: PageEngine, host: PageHost) throws {
    let fixture = try IssuerFixture(engine: engine, host: host)
    for dirty in [true, false] {
      let posted = dirty ? "true" : "false"
      fixture.producer.invoke = { command, completion in
        #expect(command == .evaluate(EngineCommand.unsavedWork))
        completion(.success(.string(posted)))
      }
      var results: [Result<PageValue, PageRegistryError>] = []
      fixture.store.sequence {
        fixture.issuer.issueInScope(tabId: fixture.id, identity: fixture.binding.identity,
          command: .evaluate(EngineCommand.unsavedWork)) { results.append($0) }
      }
      #expect(results.count == 1)
      let raw = try #require(results.first).get()
      #expect(raw == .string(posted))
      #expect(raw != .bool(dirty))
      #expect(raw.postedJSON?.bool == dirty)
    }
  }

  @Test func runtimeIdentityIsSharedOnlyByTheSameContext() {
    let first = NSObject()
    let second = NSObject()
    #expect(PageIssuer.runtimeID(for: first) == PageIssuer.runtimeID(for: first))
    #expect(PageIssuer.runtimeID(for: first) != PageIssuer.runtimeID(for: second))
  }

  @Test func replacingTheModuleOnOneContextKeepsItsRuntimeThroughTheOldDestroy() throws {
    let fixture = try IssuerFixture()
    let lease = PageRuntimeLease()
    let context = NSObject()
    let old = NSObject()
    let replacement = NSObject()
    let id = PageIssuer.runtimeID(for: context)
    lease.begin(old, id) { fixture.issuer.beginRuntime($0) }
    fixture.issuer.noteDelivery(fixture.binding)
    #expect(fixture.issuer.protectionKnown(fixture.binding))
    lease.begin(replacement, PageIssuer.runtimeID(for: context)) { fixture.issuer.beginRuntime($0) }
    lease.end(old, id) { fixture.issuer.endRuntime($0) }
    #expect(fixture.issuer.protectionKnown(fixture.binding))
    lease.end(replacement, id) { fixture.issuer.endRuntime($0) }
    #expect(!fixture.issuer.protectionKnown(fixture.binding))
  }

  @Test func aLateDestroyAfterAReloadIsIgnoredAndTheNewModuleStillEndsItsRuntime() {
    let lease = PageRuntimeLease()
    let old = NSObject()
    let reloaded = NSObject()
    let oldID = UUID()
    let newID = UUID()
    var stopped: [UUID] = []
    lease.begin(old, oldID) { _ in }
    lease.begin(reloaded, newID) { _ in }
    lease.end(old, oldID) { stopped.append($0) }
    #expect(stopped.isEmpty)
    lease.end(reloaded, newID) { stopped.append($0) }
    #expect(stopped == [newID])
  }

  @Test func coldDeliveryBeforeRuntimeBeginCanBeClaimedByThatRuntime() throws {
    let fixture = try IssuerFixture()
    let runtime = UUID()
    fixture.issuer.noteDelivery(fixture.binding, runtimeID: runtime)
    #expect(!fixture.issuer.protectionKnown(fixture.binding))
    fixture.issuer.beginRuntime(runtime)
    #expect(fixture.issuer.protectionKnown(fixture.binding))
    #expect(fixture.issuer.registry.descriptors.first?.protectionKnown == true)
  }

  @Test func theLockFreeProtectionMirrorFollowsTheIssuerThroughRuntimesAndRetirement() throws {
    let fixture = try IssuerFixture()
    let binding = fixture.binding
    let mirrored = { fixture.issuer.protectionHistoryKnown(tabId: binding.tabId, sessionGeneration: binding.sessionGeneration) }
    #expect(!mirrored())
    let runtime = UUID()
    fixture.issuer.beginRuntime(runtime)
    fixture.issuer.noteDelivery(binding, runtimeID: runtime)
    #expect(fixture.issuer.protectionKnown(binding))
    #expect(mirrored())
    #expect(!fixture.issuer.protectionHistoryKnown(tabId: binding.tabId, sessionGeneration: "other"))
    fixture.issuer.endRuntime(runtime)
    #expect(!fixture.issuer.protectionKnown(binding))
    #expect(!mirrored())
    fixture.issuer.beginRuntime(UUID())
    fixture.issuer.noteDelivery(binding)
    #expect(!fixture.issuer.protectionKnown(binding))
    #expect(!mirrored())
  }

  @Test func retiringABindingClearsItsMirroredProtection() throws {
    let fixture = try IssuerFixture()
    let runtime = UUID()
    fixture.issuer.beginRuntime(runtime)
    fixture.issuer.noteDelivery(fixture.binding, runtimeID: runtime)
    #expect(fixture.issuer.protectionHistoryKnown(tabId: fixture.binding.tabId, sessionGeneration: fixture.binding.sessionGeneration))
    fixture.issuer.retire(fixture.binding)
    #expect(!fixture.issuer.protectionHistoryKnown(tabId: fixture.binding.tabId, sessionGeneration: fixture.binding.sessionGeneration))
  }

  @Test func coldBootstrapCanRecoverReadyAndNavigationWithoutLostProtectionFacts() throws {
    let fixture = try IssuerFixture()
    for name in ["onPageCreated", "onReady", "onNavigationChange", "onStatus", "onProgress"] {
      fixture.issuer.noteDelivery(fixture.binding, runtimeID: nil, eventName: name)
    }
    fixture.issuer.beginRuntime(UUID())
    fixture.issuer.noteDelivery(fixture.binding)
    #expect(fixture.issuer.protectionKnown(fixture.binding))
  }

  @Test(arguments: ["onNowPlaying", "onPictureInPicture", "onDisplayMediaRequest", "onMediaAccess"])
  func missingDeliveryCannotBeRecoveredByBootstrapOrLaterEvents(_ name: String) throws {
    let fixture = try IssuerFixture()
    let runtime = UUID()
    fixture.issuer.noteDelivery(fixture.binding, runtimeID: nil, eventName: name)
    fixture.issuer.beginRuntime(runtime)
    fixture.issuer.noteDelivery(fixture.binding)
    fixture.issuer.noteDelivery(fixture.binding, runtimeID: runtime)
    #expect(!fixture.issuer.protectionKnown(fixture.binding))
    #expect(fixture.issuer.registry.descriptors.first?.protectionKnown == false)
  }

  @Test func staleEmitterCannotAuthorizeANewSessionInTheNextRuntime() throws {
    let fixture = try IssuerFixture()
    let old = UUID()
    fixture.issuer.beginRuntime(old)
    fixture.issuer.endRuntime(old)
    let current = UUID()
    fixture.issuer.beginRuntime(current)
    let owner = IssuerProducer()
    let replacement = try #require(fixture.issuer.attach(tabId: fixture.id, engine: .chromium, host: .pooled,
      owner: owner, context: fixture.binding.context, perform: owner.perform))
    fixture.issuer.noteDelivery(replacement, runtimeID: old)
    fixture.issuer.noteDelivery(replacement)
    fixture.issuer.noteDelivery(replacement, runtimeID: current)
    #expect(!fixture.issuer.protectionKnown(replacement))
    #expect(fixture.issuer.registry.descriptors.first?.protectionKnown == false)
  }

  @Test func aLivePageResultIsDeliveredWhileItsPageIsLive() throws {
    let results = try heldPageAnswer(incognito: true, closing: false)
    #expect(results.count == 1)
    guard case .success(let value)? = results.first else {
      Issue.record("live page result was not delivered: \(results)")
      return
    }
    guard case .object(let fields) = value else {
      Issue.record("live page result is not an object: \(value)")
      return
    }
    #expect(fields["tabId"] != nil)
  }

  @Test(arguments: [false, true])
  func aLivePageResultThroughTheRegistryIsDeliveredWhileItsPageIsLive(throughRegistry: Bool) throws {
    let results = try heldPageAnswer(incognito: true, closing: false, throughRegistry: throughRegistry)
    #expect(results.count == 1)
    if case .failure(let error)? = results.first { Issue.record("live page result failed: \(error)") }
  }

  @Test func aQueuedNativeTagIsNeverDeliveredAfterItsWindowCloses() throws {
    let open = try heldPageAnswer(.nativeTag, incognito: true, closing: false)
    #expect(open.count == 1)
    if case .failure(let error)? = open.first { Issue.record("live native tag failed: \(error)") }
    let results = try heldPageAnswer(.nativeTag, incognito: true, closing: true)
    #expect(results.count == 1)
    if case .success(let value)? = results.first { Issue.record("closed page delivered its native tag \(value)") }
  }

  @Test(arguments: [true, false], [false, true])
  func aQueuedLivePageResultIsNeverDeliveredAfterItsWindowCloses(incognito: Bool, throughRegistry: Bool) throws {
    let results = try heldPageAnswer(incognito: incognito, closing: true, throughRegistry: throughRegistry)
    #expect(results.count == 1)
    if case .success(let value)? = results.first { Issue.record("closed page delivered \(value)") }
    if case .failure(let error)? = results.first { #expect(error.code == "ERR_PAGE_RETIRED") }
  }

  @Test(arguments: [true, false])
  func anAppliedIssueStaysSettledWhenItsPageRetiresBeforeDelivery(incognito: Bool) throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://private.example/secret", "incognito": .bool(incognito)]])).result?.string)
    let id = try #require(store.state.windows[window]?.tabIds.first)
    let held = HeldDeliveries()
    let issuer = PageIssuer(store: store, registry: PageRegistry(), deliver: { held.work.append($0) })
    let producer = IssuerProducer()
    let binding = try #require(issuer.attach(tabId: id, engine: .chromium, host: .reactNative, owner: producer,
      context: PageHostContext(navigationSeq: store.state.tabs[id]?.navigation.flatMap { Int(exactly: $0.seq) },
        contextRevision: 1, wasNewTab: false, newTabShownUrl: nil),
      perform: producer.perform))
    held.runAll()
    issuer.noteExecuted(binding, navigationSeq: binding.context.navigationSeq)
    let preview = try #require(issuer.preview(binding))
    var results: [Result<PageValue, PageRegistryError>] = []
    issuer.issue(tabId: id, identity: binding.identity, command: .finishPageIssue(preview.guardValue)) { results.append($0) }
    held.runOnce()
    #expect(results.isEmpty)
    #expect(!held.work.isEmpty)
    try store.dispatch(Command("closeWindow", [.string(window)]))
    issuer.retire(binding)
    #expect(issuer.registry.descriptors.isEmpty)
    held.runAll()
    #expect(results == [.success(.object(["accepted": .bool(true)]))])
    #expect(!PageCommand.finishPageIssue(preview.guardValue).carriesPageData)
  }

  @Test(arguments: [PageCommand.evaluate("document.title"), .navigationEntries, .pageCookies(["https://private.example/"])], [true, false])
  func aQueuedPageDataResultThroughTheRegistryIsNeverDeliveredAfterItsPageRetires(command: PageCommand, incognito: Bool) throws {
    #expect(command.carriesPageData)
    let open = try heldPageAnswer(command, incognito: incognito, closing: false, throughRegistry: true)
    #expect(open.count == 1)
    if case .failure(let error)? = open.first { Issue.record("live \(command.method) failed: \(error)") }
    let results = try heldPageAnswer(command, incognito: incognito, closing: true, throughRegistry: true)
    #expect(results.count == 1)
    if case .success(let value)? = results.first { Issue.record("retired page delivered \(command.method) result \(value)") }
    if case .failure(let error)? = results.first { #expect(error.code == "ERR_PAGE_RETIRED") }
  }

  @Test(arguments: [true, false])
  func aSettledAckThroughTheRegistrySurvivesItsPageRetiring(incognito: Bool) throws {
    #expect(!PageCommand.reload.carriesPageData)
    let results = try heldPageAnswer(.reload, incognito: incognito, closing: true, throughRegistry: true)
    #expect(results == [.success(.null)])
  }

  @Test func anEndedPrivateSessionReleasesItsRetiredNativeExecutions() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
    let privateWindow = try #require(try store.dispatch(Command("createWindow", [["url": "https://private.example/secret", "incognito": true]])).result?.string)
    let ordinaryWindow = try #require(try store.dispatch(Command("createWindow", [["url": "https://ordinary.example/"]])).result?.string)
    let held = HeldDeliveries()
    let issuer = PageIssuer(store: store, registry: PageRegistry(), deliver: { held.work.append($0) })
    let producer = IssuerProducer()
    let pages = [NSObject(), NSObject()]
    var bindings: [PageHostBinding] = []
    for window in [privateWindow, ordinaryWindow] {
      let id = try #require(store.state.windows[window]?.tabIds.first)
      bindings.append(try #require(issuer.attach(tabId: id, engine: .chromium, host: .pooled, owner: producer,
        context: PageHostContext(navigationSeq: store.state.tabs[id]?.navigation.flatMap { Int(exactly: $0.seq) },
          contextRevision: 1, wasNewTab: false, newTabShownUrl: nil),
        perform: producer.perform)))
    }
    held.runAll()
    for (binding, page) in zip(bindings, pages) { issuer.associateNativePage(binding, page: page) }
    try #require(issuer.retainedNativeExecutions == 2)
    try store.dispatch(Command("closeWindow", [.string(privateWindow)]))
    issuer.retire(bindings[0])
    held.runAll()
    #expect(!issuer.isCurrent(bindings[0]))
    #expect(issuer.retainedNativeExecutions == 2)
    issuer.endPrivateSession(engineProfiles: [bindings[1].profile])
    #expect(issuer.retainedNativeExecutions == 2)
    issuer.endPrivateSession(engineProfiles: [bindings[0].profile])
    #expect(issuer.retainedNativeExecutions == 1)
    #expect(issuer.isCurrent(bindings[1]))
  }

  @Test func endingAPrivateProfileDropsOnlyItsRetiredNativeExecutions() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), checksInvariants: false)
    let privateWindow = try #require(try store.dispatch(Command("createWindow", [["url": "https://ended.example/", "incognito": true]])).result?.string)
    let retiredId = try #require(store.state.windows[privateWindow]?.tabIds.first)
    let liveId = try #require(try store.dispatch(Command("newTab", [.string(privateWindow), ["url": "https://live.example/"]])).result?.string)
    let otherWindow = try #require(try store.dispatch(Command("createWindow", [["url": "https://other.example/", "incognito": true]])).result?.string)
    let otherId = try #require(store.state.windows[otherWindow]?.tabIds.first)
    let ordinaryWindow = try #require(try store.dispatch(Command("createWindow", [["url": "https://ordinary.example/"]])).result?.string)
    let ordinaryId = try #require(store.state.windows[ordinaryWindow]?.tabIds.first)
    let held = HeldDeliveries()
    let issuer = PageIssuer(store: store, registry: PageRegistry(), deliver: { held.work.append($0) })
    let producer = IssuerProducer()
    let pages = [NSObject(), NSObject(), NSObject(), NSObject()]
    var bindings: [PageHostBinding] = []
    for id in [retiredId, liveId, otherId, ordinaryId] {
      bindings.append(try #require(issuer.attach(tabId: id, engine: .chromium, host: .pooled, owner: producer,
        context: PageHostContext(navigationSeq: store.state.tabs[id]?.navigation.flatMap { Int(exactly: $0.seq) },
          contextRevision: 1, wasNewTab: false, newTabShownUrl: nil),
        perform: producer.perform)))
    }
    held.runAll()
    withExtendedLifetime(pages) {
      for (binding, page) in zip(bindings, pages) { issuer.associateNativePage(binding, page: page) }
      #expect(bindings[0].profile == bindings[1].profile)
      #expect(bindings[0].profile != bindings[2].profile)
      #expect(bindings[0].profile != bindings[3].profile)
      issuer.retire(bindings[0])
      issuer.retire(bindings[2])
      held.runAll()
      #expect(bindings[0].retired)
      #expect(bindings[2].retired)
      #expect(issuer.isCurrent(bindings[1]))
      #expect(issuer.isCurrent(bindings[3]))
      #expect(issuer.retainedNativeExecutions == 4)
      issuer.endPrivateSession(engineProfiles: [bindings[0].profile])
      #expect(issuer.retainedNativeExecutions == 3)
      issuer.endPrivateSession(engineProfiles: [bindings[0].profile])
      #expect(issuer.retainedNativeExecutions == 3)
      issuer.endPrivateSession(engineProfiles: [bindings[2].profile])
      #expect(issuer.retainedNativeExecutions == 2)
      issuer.retire(bindings[1])
      held.runAll()
      issuer.endPrivateSession(engineProfiles: [bindings[0].profile])
      #expect(issuer.retainedNativeExecutions == 1)
      #expect(issuer.isCurrent(bindings[3]))
    }
  }

  @Test func inScopeIssueAdmitsNothingBetweenRecheckAndInvoke() throws {
    let fixture = try IssuerFixture()
    let attempting = DispatchSemaphore(value: 0)
    let enqueued = DispatchSemaphore(value: 0)
    let store = fixture.store
    let id = fixture.id
    let generation = fixture.binding.sessionGeneration
    fixture.producer.invoke = { _, finish in
      #expect(attempting.wait(timeout: .now() + 3) == .success)
      #expect(enqueued.wait(timeout: .now() + 0.01) == .timedOut)
      #expect((try? store.pageHostSnapshotInScope(id, generation: generation).facts?.latchedThrough) == 0)
      finish(.success(.null))
    }
    store.sequence {
      DispatchQueue.global().async {
        attempting.signal()
        store.enqueuePageReport(id: id, report: ["type": "latch", "generation": .string(generation), "eventSeq": 9])
        enqueued.signal()
      }
      fixture.issuer.issueInScope(tabId: id, identity: fixture.binding.identity, command: .reload) { _ in }
    }
    #expect(enqueued.wait(timeout: .now() + 3) == .success)
    #expect(store.pageFacts(id)?.latchedThrough == 9)
    #expect(fixture.producer.commands == [.reload])
  }

  @Test func nativeReportPrecedesCallAndAsyncCompletionDoesNotHoldIngress() throws {
    let fixture = try IssuerFixture()
    var pending: PageRegistry.Completion?
    fixture.producer.invoke = { _, finish in
      #expect((try? fixture.store.pageHostSnapshotInScope(fixture.id, generation: fixture.binding.sessionGeneration).state.live[fixture.id]?.playingAudio) == true)
      pending = finish
    }
    fixture.store.enqueuePageReport(id: fixture.id, report: ["type": "media", "generation": .string(fixture.binding.sessionGeneration), "playing": true])
    var completed = false
    fixture.issuer.registry.call(fixture.binding.registration!, command: .evaluate("1")) { _ in completed = true }
    #expect(!completed)
    try fixture.store.dispatch(Command("updateSettings", [["sidebarWidth": 301]]))
    #expect(fixture.store.state.settings["sidebarWidth"] == 301)
    pending?(.success(.string("1")))
    #expect(completed)
  }

  @Test func pendingPageCallsRetireOnceBeforeTheirProducerCompletes() throws {
    for host in [PageHost.pooled, .reactNative] {
      for command in [PageCommand.downloadFavicon("https://slow.example/icon"), .downloadImage("https://slow.example/image", 64)] {
        let fixture = try IssuerFixture(host: host)
        var pending: PageRegistry.Completion?
        fixture.producer.invoke = { _, finish in pending = finish }
        var results: [Result<PageValue, PageRegistryError>] = []
        fixture.issuer.issue(tabId: fixture.id, identity: fixture.binding.identity, command: command) { results.append($0) }
        #expect(fixture.producer.commands == [command])
        #expect(results.isEmpty)
        let finish = try #require(pending)
        fixture.issuer.retire(fixture.binding)
        #expect(results == [.failure(.retired(fixture.binding.registration!))])
        if case .failure(let error)? = results.first { #expect(error.code == "ERR_PAGE_RETIRED") }
        finish(.success(.null))
        #expect(results == [.failure(.retired(fixture.binding.registration!))])
      }
    }
  }

  @Test func pooledReplacementRetiresBothIdentities() throws {
    let fixture = try IssuerFixture()
    let replacement = IssuerProducer()
    let next = try #require(fixture.issuer.attach(tabId: fixture.id, engine: .chromium, host: .pooled, owner: replacement,
      context: fixture.binding.context, perform: replacement.perform))
    #expect(next.sessionGeneration != fixture.binding.sessionGeneration)
    #expect(next.registrationGeneration > fixture.binding.registrationGeneration)
    var error: PageRegistryError?
    fixture.issuer.registry.call(fixture.binding.registration!, command: .reload) { if case .failure(let value) = $0 { error = value } }
    #expect(error == .retired(fixture.binding.registration!))
    #expect(!fixture.issuer.report(fixture.binding, report: ["type": "media", "playing": true]))
    fixture.issuer.retire(fixture.binding)
    #expect(fixture.store.pageFacts(fixture.id)?.generation == next.sessionGeneration)
    #expect(fixture.issuer.registry.descriptor(next.registration!)?.sessionGeneration == next.sessionGeneration)
  }

  @Test func TabSleepReservesEventWatermarksBeforeDelivery() throws {
    let fixture = try IssuerFixture()
    let revision = fixture.store.rev
    let first = try #require(fixture.issuer.reserveEvent(fixture.binding, name: "onMediaAccess", payload: ["camera": true]))
    let second = try #require(fixture.issuer.reserveEvent(fixture.binding, name: "onFullscreen", payload: [:]))
    #expect(first == 1)
    #expect(second == 2)
    #expect(fixture.store.pageFacts(fixture.id)?.latchedThrough == second)
    #expect(fixture.store.rev == revision)
    let envelope = try #require(fixture.issuer.eventEnvelope(fixture.binding, name: "onMediaAccess", payload: ["camera": true], eventSeq: first))
    #expect(envelope["eventSeq"]?.number == Double(first))
  }

  @Test func TabSleepStampsNativeReportsAndRejectsRetiredReservations() throws {
    let fixture = try IssuerFixture()
    let sequence = try #require(fixture.issuer.reserveEvent(fixture.binding, name: "onMedia", payload: ["playing": true]))
    #expect(fixture.store.state.live[fixture.id]?.playingAudio == true)
    #expect(fixture.store.pageFacts(fixture.id)?.newestEventSeq == sequence)
    #expect(fixture.store.pageFacts(fixture.id)?.latchedThrough == sequence)
    fixture.issuer.retire(fixture.binding)
    #expect(fixture.issuer.reserveEvent(fixture.binding, name: "onMediaAccess", payload: ["camera": true]) == nil)
    #expect(fixture.store.pageFacts(fixture.id) == nil)
  }

  @Test func TabSleepRecoveryKeepsEventSequenceMonotonic() throws {
    let fixture = try IssuerFixture()
    let first = try #require(fixture.issuer.reserveEvent(fixture.binding, name: "onMediaAccess", payload: ["camera": true]))
    try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": true]]))
    #expect(fixture.issuer.reserveEvent(fixture.binding, name: "onFullscreen", payload: [:]) == nil)
    try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": false]]))
    let next = try #require(fixture.issuer.reserveEvent(fixture.binding, name: "onFullscreen", payload: [:]))
    #expect(next == first + 1)
    #expect(fixture.store.pageFacts(fixture.id)?.latchedThrough == next)
  }

  @Test func recoveredPageGetsReestablishedEventAndAcceptsNextSeq() throws {
    for engine in [PageEngine.chromium, .webKit] {
      let fixture = try IssuerFixture(engine: engine)
      let epoch = fixture.store.registerKeepAliveRuntime()
      #expect(fixture.issuer.report(fixture.binding, report: ["type": "ready", "browserId": 3]))
      #expect(fixture.issuer.report(fixture.binding, report: fixture.feed(8, epoch: epoch)))
      try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": true]]))
      #expect(!fixture.issuer.report(fixture.binding, report: ["type": "media", "playing": true]))
      try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": false]]))
      #expect(fixture.issuer.ensurePageEstablished(fixture.binding))
      #expect(fixture.producer.created == [false, true])
      #expect(fixture.store.pageFacts(fixture.id)?.generation == fixture.binding.sessionGeneration)
      #expect(fixture.store.pageFacts(fixture.id)?.ready == nil)
      #expect(fixture.store.pageFacts(fixture.id)?.keepAlive == nil)
      #expect(fixture.issuer.report(fixture.binding, report: fixture.feed(8, epoch: epoch)))
      #expect(fixture.store.pageFacts(fixture.id)?.keepAlive == nil)
      #expect(fixture.issuer.report(fixture.binding, report: fixture.feed(9, epoch: epoch)))
      #expect(fixture.store.pageFacts(fixture.id)?.keepAlive?.seq == 9)
      #expect(fixture.producer.commands.isEmpty)
      fixture.issuer.retire(fixture.binding)
      try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": true]]))
      try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": false]]))
      #expect(!fixture.issuer.ensurePageEstablished(fixture.binding))
    }
  }

  @Test func rnIssueFinalizesWithoutLoad() throws {
    let fixture = try IssuerFixture(host: .reactNative)
    fixture.issuer.noteExecuted(fixture.binding, navigationSeq: fixture.binding.context.navigationSeq)
    let preview = try #require(fixture.issuer.preview(fixture.binding))
    #expect(preview.actions == [])
    var accepted: PageValue?
    fixture.issuer.issue(tabId: fixture.id, identity: fixture.binding.identity, command: .finishPageIssue(preview.guardValue)) {
      if case .success(let value) = $0 { accepted = value }
    }
    #expect(accepted == .object(["accepted": .bool(true)]))
    #expect(fixture.producer.commands.isEmpty)
    fixture.issuer.issue(tabId: fixture.id, identity: fixture.binding.identity, command: .finishPageIssue(preview.guardValue)) {
      if case .success(let value) = $0 { accepted = value }
    }
    #expect(accepted == .object(["accepted": .bool(false)]))
    #expect(fixture.producer.commands.isEmpty)
  }

  @Test func changedExecutionMetadataRejectsOldGuard() throws {
    let fixture = try IssuerFixture(host: .reactNative, shown: "https://page.example/")
    let candidate = try #require(fixture.issuer.preview(fixture.binding))
    fixture.issuer.noteExecuted(fixture.binding, navigationSeq: fixture.binding.context.navigationSeq)
    var result: PageValue?
    fixture.issuer.issue(tabId: fixture.id, identity: fixture.binding.identity, command: .finishPageIssue(candidate.guardValue)) {
      if case .success(let value) = $0 { result = value }
    }
    #expect(result == .object(["accepted": .bool(false)]))
    #expect(fixture.producer.commands.isEmpty)
    #expect(fixture.producer.clears == 0)
    #expect(fixture.producer.retries == 1)
  }

  @Test func staleContextCannotPoisonCurrentBinding() throws {
    let fixture = try IssuerFixture()
    let before = fixture.binding.context
    let stale = PageHostContext(navigationSeq: (before.navigationSeq ?? 0) + 1,
      contextRevision: before.contextRevision + 1, wasNewTab: true, newTabShownUrl: "https://stale.example/")
    #expect(!fixture.issuer.updateContext(fixture.binding, context: stale))
    #expect(fixture.binding.context == before)
  }

  @Test func nativeNavigationRefreshDoesNotConsumeTheNextJSContextRevision() throws {
    let fixture = try IssuerFixture()
    let initial = fixture.binding.context
    try fixture.store.dispatch(Command("navigate", [.string(fixture.id), "https://next.example/"]))
    _ = fixture.issuer.preview(fixture.binding)
    #expect(fixture.binding.context.contextRevision == initial.contextRevision)
    let next = PageHostContext(navigationSeq: fixture.store.state.tabs[fixture.id]?.navigation.flatMap { Int(exactly: $0.seq) },
      contextRevision: initial.contextRevision + 1, wasNewTab: false, newTabShownUrl: "https://overlay.example/")
    #expect(fixture.issuer.updateContext(fixture.binding, context: next))
    #expect(fixture.binding.context == next)
  }

  @Test func sameOwnerProfileChangeCreatesFreshPairAndRejectsTransferMetadata() throws {
    let fixture = try IssuerFixture()
    let physicalPage = NSObject()
    fixture.issuer.associateNativePage(fixture.binding, page: physicalPage)
    fixture.issuer.noteExecuted(fixture.binding, navigationSeq: fixture.binding.context.navigationSeq)
    let profile = try #require(try fixture.store.dispatch(Command("createProfile", [["name": "Other"]])).result?.string)
    try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["profileId": .string(profile)]]))
    let next = try #require(fixture.issuer.attach(tabId: fixture.id, engine: .chromium, host: .pooled,
      owner: fixture.producer, context: fixture.binding.context, perform: fixture.producer.perform))
    #expect(next.sessionGeneration != fixture.binding.sessionGeneration)
    #expect(next.registrationGeneration > fixture.binding.registrationGeneration)
    fixture.issuer.associateNativePage(next, page: physicalPage)
    #expect(next.executedNavigationSeq == nil)
    #expect(fixture.issuer.isCurrent(next))
  }

  @Test func pooledLoadProducesOneLoadingEdgePerLoad() throws {
    let fixture = try IssuerFixture()
    let edges = Mutex<[Bool]>([])
    let observer = fixture.store.observeLive(tabId: fixture.id) { change in
      if change.previous?.isLoading != change.current?.isLoading, let loading = change.current?.isLoading {
        edges.withLock { $0.append(loading) }
      }
    }
    defer { fixture.store.unsubscribe(observer.token) }
    for loading in [true, false, false] {
      let report = try #require(PageNativeReport.report(name: "onNavigationChange", payload: ["url": "https://page.example/",
        "title": "Page", "isLoading": .bool(loading), "canGoBack": false, "canGoForward": false]))
      #expect(fixture.issuer.report(fixture.binding, report: report))
    }
    #expect(edges.withLock { $0 } == [true, false])
  }

  @Test func closingTabRemovesLiveEntryAndNotifiesRemoval() throws {
    let fixture = try IssuerFixture()
    let removed = Mutex(0)
    let observer = fixture.store.observeLive(tabId: fixture.id) { change in
      if change.current == nil { removed.withLock { $0 += 1 } }
    }
    defer { fixture.store.unsubscribe(observer.token) }
    try fixture.store.dispatch(Command("closeTab", [.string(fixture.id)]))
    #expect(fixture.store.state.live[fixture.id] == nil)
    #expect(removed.withLock { $0 } == 1)
    #expect(!fixture.issuer.isCurrent(fixture.binding))
    #expect(fixture.issuer.registry.descriptors.isEmpty)
  }

  @Test func registrySnapshotDrainsAndIncludesNotYetReadyOwnedPair() throws {
    let fixture = try IssuerFixture()
    fixture.store.enqueuePageReport(id: fixture.id, report: ["type": "media", "generation": .string(fixture.binding.sessionGeneration), "playing": true])
    let descriptors = fixture.issuer.registry.descriptors
    #expect(descriptors.count == 1)
    #expect(descriptors.first?.sessionGeneration == fixture.binding.sessionGeneration)
    #expect(fixture.store.state.live[fixture.id]?.playingAudio == true)
    #expect(fixture.store.pageFacts(fixture.id)?.ready == nil)
  }

  @Test func transferPreservesOnlyActuallyExecutedNavigationInBothDirections() throws {
    for engine in [PageEngine.chromium, .webKit] {
      for sourceHost in [PageHost.pooled, .reactNative] {
        let fixture = try IssuerFixture(engine: engine, host: sourceHost)
        let physicalPage = NSObject()
        fixture.issuer.associateNativePage(fixture.binding, page: physicalPage)
        fixture.issuer.noteExecuted(fixture.binding, navigationSeq: fixture.binding.context.navigationSeq)
        let nextProducer = IssuerProducer()
        let next = try #require(fixture.issuer.attach(tabId: fixture.id, engine: engine,
          host: sourceHost == .pooled ? .reactNative : .pooled, owner: nextProducer,
          context: fixture.binding.context, perform: nextProducer.perform))
        fixture.issuer.associateNativePage(next, page: physicalPage)
        #expect(next.sessionGeneration != fixture.binding.sessionGeneration)
        #expect(next.registrationGeneration > fixture.binding.registrationGeneration)
        #expect(next.executedNavigationSeq == fixture.binding.executedNavigationSeq)
        #expect(fixture.issuer.follow(next))
        #expect(nextProducer.commands.isEmpty)
        #expect(!fixture.issuer.report(fixture.binding, report: ["type": "ready", "browserId": 99]))
        fixture.issuer.retire(fixture.binding)
        #expect(fixture.issuer.isCurrent(next))
      }
    }
  }

  @Test func physicalTransferKeepsTheDocumentOnlyUntilTheNextCommit() throws {
    let fixture = try IssuerFixture(host: .reactNative)
    let physical = NSObject()
    fixture.issuer.associateNativePage(fixture.binding, page: physical)
    _ = fixture.issuer.reserveEvent(fixture.binding, name: "onDocumentCommitted", payload: [:])
    let source = try #require(fixture.issuer.transferReceipt(tabId: fixture.id))
    let producer = IssuerProducer()
    let moved = try #require(fixture.issuer.attach(tabId: fixture.id, engine: .chromium, host: .pooled, owner: producer,
      context: fixture.binding.context, perform: producer.perform))
    fixture.issuer.associateNativePage(moved, page: physical)
    #expect(fixture.issuer.transferReceipt(tabId: fixture.id) == source)
    let navigation = fixture.store.state.tabs[fixture.id]?.navigation
    _ = fixture.issuer.reserveEvent(moved, name: "onDocumentCommitted", payload: [:])
    #expect(fixture.store.state.tabs[fixture.id]?.navigation == navigation)
    #expect(fixture.issuer.transferReceipt(tabId: fixture.id) != source)

    let afterCommit = try #require(fixture.issuer.transferReceipt(tabId: fixture.id))
    let replacement = NSObject()
    fixture.issuer.associateNativePage(moved, page: replacement)
    #expect(fixture.issuer.transferReceipt(tabId: fixture.id) != afterCommit)
  }

  @Test func transferredWebKitNeverTreatsPendingBAsExecutedA() throws {
    for engine in [PageEngine.chromium, .webKit] {
      let fixture = try IssuerFixture(engine: engine, host: .reactNative)
      let physicalPage = NSObject()
      fixture.issuer.associateNativePage(fixture.binding, page: physicalPage)
      fixture.issuer.noteExecuted(fixture.binding, navigationSeq: fixture.binding.context.navigationSeq)
      let executedA = fixture.binding.executedNavigationSeq
      try fixture.store.dispatch(Command("navigate", [.string(fixture.id), "https://pending-b.example/"]))
      let context = PageHostContext(navigationSeq: fixture.store.state.tabs[fixture.id]?.navigation.flatMap { Int(exactly: $0.seq) },
        contextRevision: fixture.binding.context.contextRevision + 1, wasNewTab: false, newTabShownUrl: nil)
      let nextProducer = IssuerProducer()
      let next = try #require(fixture.issuer.attach(tabId: fixture.id, engine: engine, host: .pooled, owner: nextProducer,
        context: context, perform: nextProducer.perform))
      fixture.issuer.associateNativePage(next, page: physicalPage)
      #expect(next.executedNavigationSeq == executedA)
      #expect(next.executedNavigationSeq != context.navigationSeq)
      #expect(fixture.issuer.follow(next))
      #expect(nextProducer.commands == [.loadUrl("https://pending-b.example/", true)])
      #expect(fixture.issuer.follow(next))
      #expect(nextProducer.commands.count == 1)
    }
  }

  @Test func snapshotClearsOldNavigationButKeepsTriggeringNewFactAfterRecovery() throws {
    let fixture = try IssuerFixture()
    let oldReport = try #require(PageNativeReport.report(name: "onNavigationChange", payload: ["url": "https://old.example/",
      "title": "Old", "isLoading": false, "canGoBack": false, "canGoForward": false]))
    #expect(fixture.issuer.report(fixture.binding, report: oldReport))
    let oldSerial = fixture.binding.establishmentSerial
    try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": true]]))
    try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": false]]))
    #expect(fixture.issuer.ensurePageEstablished(fixture.binding))
    #expect(fixture.binding.establishmentSerial == oldSerial + 1)
    #expect(fixture.issuer.registry.descriptors.first?.navigation == nil)
    let nextReport = try #require(PageNativeReport.report(name: "onNavigationChange", payload: ["url": "https://new.example/",
      "title": "New", "isLoading": false, "canGoBack": false, "canGoForward": false]))
    #expect(fixture.issuer.report(fixture.binding, report: nextReport))
    #expect(fixture.issuer.registry.descriptors.first?.navigation?["url"] == "https://new.example/")
  }

  @Test func finalEngineBoundaryRejectsEarlierCandidates() throws {
    for invalidation in ["navigation", "context", "close"] {
      let fixture = try IssuerFixture(host: .reactNative, shown: "https://page.example/")
      let candidate = try #require(fixture.issuer.preview(fixture.binding))
      switch invalidation {
      case "navigation": try fixture.store.dispatch(Command("navigate", [.string(fixture.id), "https://next.example/"]))
      case "context":
        var context = fixture.binding.context
        context.contextRevision += 1
        context.newTabShownUrl = nil
        #expect(fixture.issuer.updateContext(fixture.binding, context: context))
      default: try fixture.store.dispatch(Command("closeTab", [.string(fixture.id)]))
      }
      var accepted = false
      fixture.issuer.issue(tabId: fixture.id, identity: fixture.binding.identity, command: .finishPageIssue(candidate.guardValue)) {
        if case .success(.object(let fields)) = $0 { accepted = fields["accepted"] == .bool(true) }
      }
      #expect(!accepted)
      #expect(fixture.producer.commands.isEmpty)
      #expect(fixture.producer.clears == 0)
    }
  }

  @Test func retainedPooledMoveToAnotherWindowFollowsWithoutReloadAndTheNextNavigationLoads() throws {
    let fixture = try IssuerFixture()
    #expect(fixture.issuer.follow(fixture.binding))
    let loads = fixture.producer.commands.count
    let other = try #require(try fixture.store.dispatch(Command("createWindow", [])).result?.string)
    let before = fixture.store.state.tabs[fixture.id]?.navigation?.seq
    try fixture.store.dispatch(Command("moveTabsToWindow", [[.string(fixture.id)], .string(other)]))
    #expect(fixture.store.state.tabs[fixture.id]?.windowId == other)
    #expect(fixture.store.state.tabs[fixture.id]?.navigation?.seq != before)
    #expect(fixture.issuer.follow(fixture.binding))
    #expect(fixture.producer.commands.count == loads)
    try fixture.store.dispatch(Command("navigate", [.string(fixture.id), "https://next.example/"]))
    #expect(fixture.issuer.follow(fixture.binding))
    #expect(fixture.producer.commands.count == loads + 1)
    #expect(fixture.producer.commands.last == .loadUrl("https://next.example/", true))
  }

  @Test func anAbandonedMoveIssueDoesNotSuppressASupersedingNavigation() throws {
    let fixture = try IssuerFixture()
    #expect(fixture.issuer.follow(fixture.binding))
    let loads = fixture.producer.commands.count
    let other = try #require(try fixture.store.dispatch(Command("createWindow", [])).result?.string)
    try fixture.store.dispatch(Command("moveTabsToWindow", [[.string(fixture.id)], .string(other)]))
    _ = try #require(fixture.issuer.preview(fixture.binding))
    try fixture.store.dispatch(Command("navigate", [.string(fixture.id), "https://next.example/"]))
    #expect(fixture.issuer.follow(fixture.binding))
    #expect(fixture.producer.commands.count == loads + 1)
    #expect(fixture.producer.commands.last == .loadUrl("https://next.example/", true))
  }

  @Test func sameSequenceContextRetryDoesNotRemainConsumed() throws {
    let fixture = try IssuerFixture(host: .reactNative)
    let candidate = try #require(fixture.issuer.preview(fixture.binding))
    var context = fixture.binding.context
    context.contextRevision += 1
    context.newTabShownUrl = "https://page.example/"
    #expect(fixture.issuer.updateContext(fixture.binding, context: context))
    fixture.issuer.issue(tabId: fixture.id, identity: fixture.binding.identity, command: .finishPageIssue(candidate.guardValue)) { _ in }
    #expect(fixture.producer.commands.isEmpty)
    #expect(fixture.issuer.follow(fixture.binding))
    #expect(fixture.producer.commands == [.loadUrl("https://page.example/", true)])
    #expect(fixture.producer.clears == 1)
    #expect(fixture.issuer.follow(fixture.binding))
    #expect(fixture.producer.commands.count == 1)
    #expect(fixture.producer.clears == 1)
  }

  @Test func sameGenerationResetCannotReusePreparedIssueSerial() throws {
    let fixture = try IssuerFixture(host: .reactNative)
    let candidate = try #require(fixture.issuer.preview(fixture.binding))
    try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": true]]))
    try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["unloaded": false]]))
    #expect(fixture.issuer.ensurePageEstablished(fixture.binding))
    let recovered = try #require(fixture.issuer.preview(fixture.binding))
    #expect(recovered.guardValue.sessionGeneration == candidate.guardValue.sessionGeneration)
    #expect(recovered.guardValue.modelSerial > candidate.guardValue.modelSerial)
    var result: PageValue?
    fixture.issuer.issue(tabId: fixture.id, identity: fixture.binding.identity, command: .finishPageIssue(candidate.guardValue)) {
      if case .success(let value) = $0 { result = value }
    }
    #expect(result == .object(["accepted": .bool(false)]))
    #expect(fixture.producer.commands.isEmpty)
  }

  @Test func unknownActualConstructorDoesNotConsumeUnexecutedWebKitNavigation() throws {
    let fixture = try IssuerFixture(engine: .webKit, host: .reactNative)
    #expect(fixture.binding.executedNavigationSeq == nil)
    fixture.issuer.noteExecuted(fixture.binding, navigationSeq: nil)
    #expect(fixture.issuer.follow(fixture.binding))
    #expect(fixture.producer.commands == [.loadUrl("https://page.example/", true)])
  }

  @Test func unknownActualExecutionPreservesAlreadyFollowedModelState() throws {
    let fixture = try IssuerFixture(host: .reactNative)
    #expect(fixture.issuer.follow(fixture.binding))
    #expect(fixture.producer.commands.count == 1)
    fixture.issuer.noteExecuted(fixture.binding, navigationSeq: nil)
    #expect(fixture.issuer.follow(fixture.binding))
    #expect(fixture.producer.commands.count == 1)
    #expect(fixture.binding.executedNavigationSeq == nil)
  }

  @Test func guardedCommandRoundTripsCanonicalArguments() throws {
    let fixture = try IssuerFixture()
    let guardValue = try #require(fixture.issuer.preview(fixture.binding)).guardValue
    let command = PageCommand.finishPageIssue(guardValue)
    #expect(try PageCommand.decode(method: command.method, args: command.arguments) == command)
    #expect(throws: (any Error).self) { try PageIssueGuard(json: ["sessionGeneration": "G", "modelSerial": -1]) }
  }
}

@MainActor
@Suite struct RNPageFollowingTests {
  private func flushFollowing() async {
    for _ in 0..<2 {
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
    }
  }

  @Test func mountedPageFollowsTheLatestStoreRequestOnce() async throws {
    for engine in [PageEngine.chromium, .webKit] {
      let fixture = try IssuerFixture(engine: engine, host: .reactNative)
      fixture.issuer.startFollowingRNPage(fixture.binding)
      try fixture.store.dispatch(Command("navigate", [.string(fixture.id), "https://intermediate.example/"]))
      try fixture.store.dispatch(Command("navigate", [.string(fixture.id), "https://latest.example/"]))
      await flushFollowing()
      #expect(fixture.producer.commands == [.loadUrl("https://latest.example/", true)])
      try fixture.store.dispatch(Command("updateTab", [.string(fixture.id), ["title": "Latest"]]))
      await flushFollowing()
      #expect(fixture.producer.commands.count == 1)
    }
  }

  @Test func queuedFollowAndRendererEventCannotClaimAReplacement() async throws {
    let fixture = try IssuerFixture(host: .reactNative)
    fixture.issuer.startFollowingRNPage(fixture.binding)
    try fixture.store.dispatch(Command("navigate", [.string(fixture.id), "https://next.example/"]))
    let producer = IssuerProducer()
    let context = PageHostContext.initial(navigationSeq: fixture.store.state.tabs[fixture.id]?.navigation.flatMap { Int(exactly: $0.seq) },
      wasNewTab: false, cached: nil)
    let replacement = try #require(fixture.issuer.attach(tabId: fixture.id, engine: .chromium, host: .reactNative,
      owner: producer, context: context, perform: producer.perform))
    #expect(replacement.identity != fixture.binding.identity)
    #expect(fixture.issuer.reserveEvent(fixture.binding, name: "onPageFocus", payload: [:]) == nil)
    fixture.issuer.retire(fixture.binding)
    await flushFollowing()
    #expect(fixture.producer.commands.isEmpty)
    #expect(producer.commands.isEmpty)
    fixture.issuer.startFollowingRNPage(replacement)
    await flushFollowing()
    #expect(producer.commands == [.loadUrl("https://next.example/", true)])
  }

  @Test func aDownloadDismissesOnlyTheCurrentPeek() async throws {
    let fixture = try IssuerFixture(host: .reactNative)
    let window = try #require(fixture.store.state.tabs[fixture.id]?.windowId)
    #expect(fixture.issuer.report(fixture.binding, report: ["type": "media", "playing": true]))
    let peek = try #require(try fixture.store.dispatch(Command("openPeek", [.string(fixture.id), "https://download.example/"])).result?.string)
    let producer = IssuerProducer()
    let context = PageHostContext.initial(navigationSeq: fixture.store.state.tabs[peek]?.navigation.flatMap { Int(exactly: $0.seq) },
      wasNewTab: false, cached: nil)
    let binding = try #require(fixture.issuer.attach(tabId: peek, engine: .chromium, host: .reactNative, owner: producer,
      context: context, perform: producer.perform))
    fixture.issuer.startFollowingRNPage(binding)
    _ = fixture.issuer.reserveEvent(binding, name: "onDownloadNavigation", payload: ["committedUrl": nil, "skipped": true])
    #expect(fixture.store.state.peeks[window] == nil)
    #expect(fixture.store.state.activeTabId(window) == fixture.id)
    #expect(fixture.store.state.live[fixture.id]?.playingAudio == true)
    #expect(fixture.issuer.reserveEvent(binding, name: "onPageFocus", payload: [:]) == nil)
    await flushFollowing()
    #expect(producer.commands.isEmpty)
  }

  @Test func rendererFocusSelectsOnlyAnUncoveredVisiblePane() throws {
    let fixture = try IssuerFixture(host: .reactNative)
    let window = try #require(fixture.store.state.tabs[fixture.id]?.windowId)
    let secondary = try #require(try fixture.store.dispatch(Command("newTab", [.string(window),
      ["url": "https://split.example/", "background": true]])).result?.string)
    let producer = IssuerProducer()
    let context = PageHostContext.initial(navigationSeq: fixture.store.state.tabs[secondary]?.navigation.flatMap { Int(exactly: $0.seq) },
      wasNewTab: false, cached: nil)
    let binding = try #require(fixture.issuer.attach(tabId: secondary, engine: .chromium, host: .reactNative,
      owner: producer, context: context, perform: producer.perform))
    _ = fixture.issuer.reserveEvent(binding, name: "onPageFocus", payload: [:])
    #expect(fixture.store.state.activeTabId(window) == fixture.id)
    try fixture.store.dispatch(Command("createSplit", [[.string(fixture.id), .string(secondary)]]))
    try fixture.store.dispatch(Command("openPeek", [.string(fixture.id), "https://peek.example/"]))
    _ = fixture.issuer.reserveEvent(binding, name: "onPagePress", payload: [:])
    #expect(fixture.store.state.activeTabId(window) == fixture.id)
    #expect(fixture.store.state.peeks[window] != nil)
    try fixture.store.dispatch(Command("closePeek", [.string(window)]))
    _ = fixture.issuer.reserveEvent(binding, name: "onPagePress", payload: [:])
    #expect(fixture.store.state.activeTabId(window) == secondary)
  }

}

@MainActor
@Suite(.serialized) struct PageIssuerRuntimeReplacementTests {
  @Test func onlyAReplacedRuntimeNotifiesAndOnlyAfterTheSequence() throws {
    let held = HeldDeliveries()
    let fixture = try IssuerFixture(deliver: { held.work.append($0) })
    var replaced = 0
    let observers = PageIssuer.runtimeReplaced
    PageIssuer.runtimeReplaced = [{ replaced += 1 }]
    defer { PageIssuer.runtimeReplaced = observers }
    let first = UUID()
    fixture.issuer.beginRuntime(first)
    held.runOnce()
    #expect(replaced == 0)
    fixture.issuer.beginRuntime(first)
    held.runOnce()
    #expect(replaced == 0)
    fixture.issuer.beginRuntime(UUID())
    #expect(replaced == 0)
    held.runOnce()
    #expect(replaced == 1)
  }
}

@MainActor
@Suite(.serialized) struct PageIssuerEstablishmentTests {
  @Test func establishingAPageNotifiesAfterTheSequenceForTheCurrentBinding() throws {
    let held = HeldDeliveries()
    var seen: [String] = []
    let observers = PageIssuer.pageEstablished
    PageIssuer.pageEstablished = [{ _, binding in seen.append(binding.tabId) }]
    defer { PageIssuer.pageEstablished = observers }
    let fixture = try IssuerFixture(deliver: { held.work.append($0) })
    #expect(fixture.issuer.ensurePageEstablished(fixture.binding))
    #expect(seen.isEmpty)
    held.runOnce()
    #expect(seen == [fixture.id])
  }
}
