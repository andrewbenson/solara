import Foundation
import SolaraModel
import SolaraStore
import Synchronization

public struct PageIdentity: Sendable, Hashable {
  public let tabId: String
  public let registrationGeneration: PageRegistrationGeneration
  public let sessionGeneration: String

  public init(tabId: String, registrationGeneration: PageRegistrationGeneration, sessionGeneration: String) {
    self.tabId = tabId
    self.registrationGeneration = registrationGeneration
    self.sessionGeneration = sessionGeneration
  }
}

public struct PageHostContext: Sendable, Equatable {
  public var navigationSeq: Int?
  public var contextRevision: Int
  public var wasNewTab: Bool
  public var newTabShownUrl: String?

  public init(navigationSeq: Int?, contextRevision: Int, wasNewTab: Bool, newTabShownUrl: String?) {
    self.navigationSeq = navigationSeq
    self.contextRevision = contextRevision
    self.wasNewTab = wasNewTab
    self.newTabShownUrl = newTabShownUrl
  }

  public init?(json: JSONValue) {
    guard let sequence = json["navigationSeq"], sequence.isNull || Self.safeInteger(sequence) != nil,
      let revision = Self.safeInteger(json["contextRevision"]), let wasNewTab = json["wasNewTab"]?.bool,
      let shown = json["newTabShownUrl"], shown.isNull || shown.string != nil else { return nil }
    self.init(navigationSeq: Self.safeInteger(sequence), contextRevision: revision,
      wasNewTab: wasNewTab, newTabShownUrl: shown.string)
  }

  public static func initial(navigationSeq: Int?, wasNewTab: Bool, cached: JSONValue?) -> PageHostContext {
    if let cached, let context = PageHostContext(json: cached), context.navigationSeq == navigationSeq { return context }
    return PageHostContext(navigationSeq: navigationSeq, contextRevision: 0, wasNewTab: wasNewTab, newTabShownUrl: nil)
  }

  private static func safeInteger(_ value: JSONValue?) -> Int? {
    guard let number = value?.number, number.isFinite, number.rounded() == number,
      number >= 0, number <= 9_007_199_254_740_991 else { return nil }
    return Int(exactly: number)
  }

  public var json: JSONObject {
    ["navigationSeq": navigationSeq.map { JSONValue($0) } ?? .null,
      "contextRevision": JSONValue(contextRevision), "wasNewTab": .bool(wasNewTab),
      "newTabShownUrl": newTabShownUrl.map(JSONValue.string) ?? .null]
  }
}

@MainActor
public final class PageHostBinding {
  public let tabId: String
  public let engine: PageEngine
  public let host: PageHost
  public let profile: String
  public let runtimeID: UUID?
  public let nativeTag: Int?
  public let sessionGeneration: String
  public weak var owner: AnyObject?
  public private(set) var registration: PageRegistration?
  public fileprivate(set) var context: PageHostContext
  public fileprivate(set) var executedNavigationSeq: Int?
  public fileprivate(set) var retired = false
  public fileprivate(set) var eventSeq = 0
  public fileprivate(set) var documentRevision = 0
  fileprivate var firstDeliveryRuntimeID: UUID?
  fileprivate var nativeProtection = false
  fileprivate var protectionHistoryLost = false
  fileprivate var freshDocumentRevision: Int?
  public fileprivate(set) var navigation: JSONValue?
  fileprivate var navigationPresentation: NavigationPresentation?
  public fileprivate(set) var establishmentSerial = 0
  fileprivate let mountedWindowId: String
  fileprivate var transferPrepared = false
  fileprivate var windowId: String?
  fileprivate var movedNavigationSeq: Int?
  fileprivate var sameProfileMove = false
  fileprivate var associatedNativePage = false
  fileprivate var physicalIdentity: ObjectIdentifier?
  fileprivate var runtimeState = PageRuntimeState()
  fileprivate var progressExecution: ProgressExecution?
  fileprivate var transferredLoadRevision: Int?
  fileprivate var progressRefreshPending = false

  fileprivate struct ProgressExecution {
    let id: UUID
    let revision: Int
    var value: Double = 0
    var cancelled = false
    var superseded: Set<UUID> = []
  }

  fileprivate struct NavigationPresentation {
    let identity: PageIdentity
    let eventSeq: Int
    let documentRevision: Int
    let navigationRevision: Int
    let context: PageHostContext
  }
  fileprivate var pendingMuteSequence: Int?
  fileprivate var reportedMedia: Set<NowPlayingStore.Field> = []
  fileprivate let onTransfer: (@MainActor () -> Void)?
  fileprivate let perform: PageRegistry.Perform
  fileprivate let onCreated: @MainActor (PageHostBinding, Bool) -> Void
  fileprivate let onClearNewTabShown: @MainActor (PageHostBinding, PageIssueGuard) -> Void
  fileprivate let onNeedsFollow: @MainActor (PageHostBinding) -> Void

  public var registrationGeneration: PageRegistrationGeneration { registration!.registrationGeneration }
  fileprivate func movedTo(_ navigationSeq: Int?) -> Bool {
    sameProfileMove || (movedNavigationSeq != nil && movedNavigationSeq == navigationSeq)
  }
  public var identity: PageIdentity {
    PageIdentity(tabId: tabId, registrationGeneration: registrationGeneration, sessionGeneration: sessionGeneration)
  }

  fileprivate init(tabId: String, engine: PageEngine, host: PageHost, profile: String, owner: AnyObject,
    runtimeID: UUID?, nativeTag: Int?, context: PageHostContext, executedNavigationSeq: Int?, mountedWindowId: String, perform: @escaping PageRegistry.Perform,
    onCreated: @escaping @MainActor (PageHostBinding, Bool) -> Void,
    onClearNewTabShown: @escaping @MainActor (PageHostBinding, PageIssueGuard) -> Void,
    onNeedsFollow: @escaping @MainActor (PageHostBinding) -> Void, onTransfer: (@MainActor () -> Void)?) {
    self.tabId = tabId
    self.engine = engine
    self.host = host
    self.profile = profile
    self.owner = owner
    self.runtimeID = runtimeID
    self.nativeTag = nativeTag
    self.context = context
    self.executedNavigationSeq = executedNavigationSeq
    self.perform = perform
    self.onCreated = onCreated
    self.onClearNewTabShown = onClearNewTabShown
    self.onNeedsFollow = onNeedsFollow
    self.onTransfer = onTransfer
    self.mountedWindowId = mountedWindowId
    sessionGeneration = UUID().uuidString
  }

  fileprivate func setRegistration(_ registration: PageRegistration) { self.registration = registration }
}

@MainActor
public final class PageIssuer {
  public static var shared: PageIssuer?
  public static var consumeLittleWindowEvent: (@MainActor (PageIssuer, PageHostBinding, String) -> Bool)?
  public static var loadProgressChanged: (@MainActor (PageIssuer, PageHostBinding) -> Void)?
  public static var consumePageOpen: (@MainActor (PageIssuer, PageHostBinding, JSONObject) -> Void)?
  public static var routeRendererActivation: (@MainActor (PageIssuer, PageHostBinding, Bool) -> Void)?
  public static var rendererCloseAllowed: (@MainActor (Store, String) -> Bool)?
  public static var consumePeekEscape: (@MainActor (PageIssuer, PageHostBinding) -> Bool)?
  public static var consumeLifecycleEvent: (@MainActor (PageIssuer, PageHostBinding, String, JSONValue) -> Bool)?
  public static var consumePromptEvent: (@MainActor (PageIssuer, PageHostBinding, String, JSONValue) -> Bool)?
  public static var lifecycleEvent: (@MainActor (PageIssuer, PageHostBinding, String, JSONValue) -> Void)?
  public static var lifecycleObservers: [@MainActor (PageIssuer, PageHostBinding, String, JSONValue) -> Void] = []
  public static var runtimeReplaced: [@MainActor () -> Void] = []
  public static var pageEstablished: [@MainActor (PageIssuer, PageHostBinding) -> Void] = []
  private struct RuntimeOwner {
    weak var owner: AnyObject?
    let id: UUID
  }
  private static var runtimeOwners: [ObjectIdentifier: RuntimeOwner] = [:]

  public static func runtimeID(for owner: AnyObject) -> UUID {
    runtimeOwners = runtimeOwners.filter { $0.value.owner != nil }
    let key = ObjectIdentifier(owner)
    if let runtime = runtimeOwners[key], runtime.owner === owner { return runtime.id }
    let id = UUID()
    runtimeOwners[key] = RuntimeOwner(owner: owner, id: id)
    return id
  }

  public var onBrowserReady: ((PageHostBinding, Int) -> Void)?
  public let store: Store
  public let registry: PageRegistry
  public private(set) var deliveryConfigured: Bool
  private struct NativeExecution {
    weak var page: AnyObject?
    let binding: PageHostBinding
    let id: UUID
    var media: NowPlayingStore.Snapshot? = nil
  }

  private var nativeExecutions: [ObjectIdentifier: NativeExecution] = [:]
  var retainedNativeExecutions: Int { nativeExecutions.count }
  private let deliver: PageRegistry.Deliver
  private var bindings: [String: PageHostBinding] = [:]
  private struct RNFollowRequest: Equatable {
    let windowId: String
    let navigation: Navigation?
  }

  private var rnFollowRequests: [PageIdentity: RNFollowRequest] = [:]
  private var rnFollowSubscription: Int?
  private var scheduledRNFollows: Set<PageIdentity> = []
  private var protectionRuntimeID: UUID?
  private var hasBegunRuntime = false
  private var mediaEnded = false
  private nonisolated let cleanProtection = Mutex<[String: String]>([:])
  private nonisolated let documents = Mutex([String: DocumentStamp]())

  public struct DocumentStamp: Equatable, Sendable {
    let identity: PageIdentity
    let revision: Int
    let physical: ObjectIdentifier?
  }

  public nonisolated func documentStamp(tabId: String) -> DocumentStamp? {
    documents.withLock { $0[tabId] }
  }

  private func publishDocument(_ binding: PageHostBinding) {
    let stamp = DocumentStamp(identity: binding.identity, revision: binding.documentRevision, physical: binding.physicalIdentity)
    documents.withLock { $0[binding.tabId] = stamp }
  }
  private var registrations: [PageRegistration: PageHostBinding] = [:]
  private var rendererActivations: [@MainActor () -> Bool] = []
  #if DEBUG
  #if SOLARA_PROBES
  private var heldNavigation: (tab: String, url: String, payload: JSONValue?)?

  public func holdNavigation(tab: String, url: String) {
    heldNavigation = (tab, url, nil)
  }

  public func navigationHeld(release: Bool) -> Bool {
    guard let held = heldNavigation else { return false }
    if release {
      heldNavigation = nil
      if let payload = held.payload { store.sequence { store.enqueuePageReport(id: held.tab, report: payload) } }
    }
    return held.payload != nil
  }
  #endif

  private var progressTrace: (tabId: String, samples: [Double])?

  public func startProgressTrace(tabId: String) {
    progressTrace = (tabId, [])
  }

  public func endProgressTrace() -> [Double] {
    defer { progressTrace = nil }
    return progressTrace?.samples ?? []
  }
  #endif

  public init(store: Store, registry: PageRegistry = .shared, deliver: PageRegistry.Deliver? = nil) {
    self.store = store
    self.registry = registry
    self.deliver = deliver ?? { work in
      store.afterSequence {
        if Thread.isMainThread { MainActor.assumeIsolated { work() } }
        else { DispatchQueue.main.async { work() } }
      }
    }
    deliveryConfigured = registry.configureDelivery(self.deliver)
    #if DEBUG
      precondition(deliveryConfigured, "PageRegistry delivery must be configured before registration")
    #endif
    if !deliveryConfigured { NSLog("[store] PageRegistry delivery configuration failed; page registration refused") }
    let snapshotConfigured = registry.configureSnapshot { [weak self] capture in
      guard let self else { return [] }
      return self.store.sequence {
        return capture().compactMap { descriptor in
          guard let binding = self.registrations[descriptor.registration] else { return descriptor.sessionGeneration == nil ? descriptor : nil }
          guard self.ensurePageEstablished(binding), self.currentInScope(binding, requirePage: true),
            let snapshot = try? self.store.pageHostSnapshotInScope(binding.tabId, generation: binding.sessionGeneration) else { return nil }
          var copy = descriptor
          copy.runtimeState = self.runtimeState(binding)
          copy.protectionKnown = self.protectionKnown(binding)
          copy.documentRevision = binding.documentRevision
          copy.ready = snapshot.facts?.ready
          copy.navigation = binding.navigation
          return copy
        }
      }
    }
    #if DEBUG
      precondition(snapshotConfigured, "PageRegistry snapshots must be configured before registration")
    #endif
    if !snapshotConfigured { NSLog("[store] PageRegistry snapshot configuration failed") }
    let callConfigured = registry.configureCallScope { action in store.sequence(action) }
    #if DEBUG
      precondition(callConfigured, "PageRegistry call scope must be configured before registration")
    #endif
    deliveryConfigured = deliveryConfigured && snapshotConfigured && callConfigured
    if !callConfigured { NSLog("[store] PageRegistry call configuration failed; page registration refused") }

  }

  deinit {
    if let rnFollowSubscription { store.unsubscribe(rnFollowSubscription) }
  }

  public func startFollowingRNPage(_ binding: PageHostBinding) {
    guard binding.host == .reactNative, rnFollowRequests[binding.identity] == nil,
      isCurrent(binding), let tab = store.state.tabs[binding.tabId] else { return }
    rnFollowRequests[binding.identity] = RNFollowRequest(windowId: tab.windowId, navigation: tab.navigation)
    if rnFollowSubscription == nil {
      rnFollowSubscription = store.subscribe { [weak self] commit in
        let ids = commit.changes.tabs.upserted
        guard !ids.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in self?.followChangedRNPages(ids) }
      }
    }
    scheduleRNFollow(binding)
  }

  private func followChangedRNPages(_ ids: [String]) {
    let state = store.state
    for id in ids {
      guard let binding = bindings[id], let previous = rnFollowRequests[binding.identity],
        let tab = state.tabs[id] else { continue }
      let request = RNFollowRequest(windowId: tab.windowId, navigation: tab.navigation)
      guard request != previous else { continue }
      rnFollowRequests[binding.identity] = request
      scheduleRNFollow(binding)
    }
  }

  private func scheduleRNFollow(_ binding: PageHostBinding) {
    let identity = binding.identity
    guard scheduledRNFollows.insert(identity).inserted else { return }
    DispatchQueue.main.async { [weak self, weak binding] in
      guard let self else { return }
      self.scheduledRNFollows.remove(identity)
      guard let binding, self.rnFollowRequests[identity] != nil else { return }
      _ = self.follow(binding)
    }
  }

  public func beginRuntime(_ id: UUID) {
    let replaced = store.sequence { () -> Bool in
      guard protectionRuntimeID != id else { return false }
      if let old = protectionRuntimeID { endRuntime(old) }
      let replaced = hasBegunRuntime
      for binding in bindings.values where binding.nativeProtection { binding.protectionHistoryLost = true }
      protectionRuntimeID = id
      hasBegunRuntime = true
      publishProtectionInScope()
      return replaced
    }
    if replaced { afterSequence { for observer in Self.runtimeReplaced { observer() } } }
  }

  public func endRuntime(_ id: UUID) {
    store.sequence {
      guard protectionRuntimeID == id else { return }
      for binding in bindings.values { binding.protectionHistoryLost = true }
      protectionRuntimeID = nil
      publishProtectionInScope()
    }
  }

  public func noteDelivery(_ binding: PageHostBinding) {
    store.sequence {
      guard let runtime = protectionRuntimeID else { return }
      noteDelivery(binding, runtimeID: runtime)
    }
  }

  private static let protectionEvents: Set<String> = [
    "onReady", "onNavigationChange", "onMedia", "onDocumentCommitted", "onDiscarded", "onPagePhysical",
    "onNowPlaying", "onPictureInPicture", "onDisplayMediaRequest", "onMediaAccess", "onFullscreen",
    "onCrashed", "onUnresponsive", "onResponsive", "onPageMessage", "onDownloadNavigation", "onLoadError"
  ]

  public func lostEvent(_ binding: PageHostBinding, name: String) {
    guard Self.protectionEvents.contains(name) else { return }
    store.sequence {
      guard bindings[binding.tabId] === binding, !binding.retired else { return }
      binding.protectionHistoryLost = true
      binding.documentRevision &+= 1
      publishDocument(binding)
      publishProtectionInScope(binding)
    }
  }

  public func noteDelivery(_ binding: PageHostBinding, runtimeID: UUID?, eventName: String? = nil) {
    store.sequence {
      guard currentInScope(binding, requirePage: true) else { return }
      if runtimeID == nil, !binding.nativeProtection, let eventName,
        !["onNowPlaying", "onPictureInPicture", "onDisplayMediaRequest", "onMediaAccess", "onFullscreen",
          "onCrashed", "onUnresponsive", "onResponsive", "onPageMessage"].contains(eventName) { return }
      guard let runtimeID, binding.host != .reactNative || binding.runtimeID == runtimeID else {
        lostEvent(binding, name: eventName ?? "onReady")
        return
      }
      guard !binding.protectionHistoryLost else { return }
      if binding.firstDeliveryRuntimeID == nil { binding.firstDeliveryRuntimeID = runtimeID }
      if let current = protectionRuntimeID, current != runtimeID { binding.protectionHistoryLost = true }
      publishProtectionInScope(binding)
    }
  }

  public nonisolated func protectionHistoryKnown(tabId: String, sessionGeneration: String) -> Bool {
    cleanProtection.withLock { $0[tabId] == sessionGeneration }
  }

  private func protectionHistoryClean(_ binding: PageHostBinding) -> Bool {
    !binding.retired && bindings[binding.tabId] === binding && !binding.protectionHistoryLost &&
      protectionRuntimeID != nil && binding.firstDeliveryRuntimeID == protectionRuntimeID
  }

  private func publishProtectionInScope(_ binding: PageHostBinding) {
    let clean = protectionHistoryClean(binding)
    cleanProtection.withLock { table in
      if clean { table[binding.tabId] = binding.sessionGeneration }
      else if table[binding.tabId] == binding.sessionGeneration { table[binding.tabId] = nil }
    }
  }

  private func publishProtectionInScope() {
    let table = Dictionary(uniqueKeysWithValues: bindings.values.filter(protectionHistoryClean).map { ($0.tabId, $0.sessionGeneration) })
    cleanProtection.withLock { $0 = table }
  }

  public func protectionKnown(_ binding: PageHostBinding) -> Bool {
    store.sequence {
      guard currentInScope(binding, requirePage: true), !binding.protectionHistoryLost else { return false }
      if binding.nativeProtection {
        guard !mediaEnded, let key = binding.physicalIdentity, let execution = nativeExecutions[key] else { return false }
        return execution.binding === binding && execution.page != nil
      }
      return (binding.host != .reactNative || binding.windowId == binding.mountedWindowId) &&
        protectionRuntimeID != nil && binding.firstDeliveryRuntimeID == protectionRuntimeID
    }
  }

  public func runtimeState(tabId: String) -> PageRuntimeState? {
    store.sequence {
      guard let binding = bindings[tabId], currentInScope(binding, requirePage: true) else { return nil }
      return runtimeState(binding)
    }
  }

  private func runtimeState(_ binding: PageHostBinding) -> PageRuntimeState {
    var result = binding.runtimeState
    result.newTabShown = store.menuHistoryFacts(binding.tabId).newTabShown
    if let progress = binding.progressExecution, progress.revision == store.pageNavigationRevision(binding.tabId), !progress.cancelled {
      result.loadProgress = progress.value
    }
    result.capturing = result.capturing || NowPlayingStore.shared.capture[binding.tabId] != nil
    return result
  }

  public func afterSequence(_ work: @escaping @MainActor () -> Void) { deliver(work) }

  public func afterIngress(_ work: @escaping @MainActor () -> Void) { afterSequence(work) }

  public func binding(tabId: String) -> PageHostBinding? {
    store.sequenceIfNeeded { bindings[tabId] }
  }

  public func transferReceipt(tabId: String) -> String? {
    store.sequenceIfNeeded {
      guard let binding = bindings[tabId], currentInScope(binding, requirePage: true),
        let key = binding.physicalIdentity, let execution = nativeExecutions[key], execution.binding === binding,
        execution.page != nil else { return nil }
      return "\(execution.id.uuidString):\(binding.documentRevision)"
    }
  }

  public func commandReceipt(tabId: String) -> String? {
    store.sequenceIfNeeded {
      guard let tab = store.state.tabs[tabId] else { return nil }
      let placement = store.pagePlacementRevision(tabId)
      if let binding = bindings[tabId], currentInScope(binding, requirePage: true) {
        return "\(placement):\(binding.sessionGeneration):\(binding.registrationGeneration):\(binding.documentRevision):\(binding.context.contextRevision):\(tab.navigation?.seq ?? -1)"
      }
      return "\(placement):unmounted:\(tab.navigation?.seq ?? -1)"
    }
  }

  public func binding(identity: PageIdentity) -> PageHostBinding? {
    store.sequenceIfNeeded { exactBinding(identity) }
  }

  public func attach(tabId: String, engine: PageEngine, host: PageHost, owner: AnyObject, runtimeID: UUID? = nil, nativeTag: Int? = nil,
    nativeProtection: Bool = false, context: PageHostContext, executedNavigationSeq: Int? = nil,
    onCreated: @escaping @MainActor (PageHostBinding, Bool) -> Void = { _, _ in },
    onClearNewTabShown: @escaping @MainActor (PageHostBinding, PageIssueGuard) -> Void = { _, _ in },
    onNeedsFollow: @escaping @MainActor (PageHostBinding) -> Void = { _ in },
    onTransfer: (@MainActor () -> Void)? = nil,
    perform: @escaping PageRegistry.Perform) -> PageHostBinding? {
    store.sequence {
      guard deliveryConfigured else { return nil }
      let state = store.state
      guard let tab = state.tabs[tabId], eligible(tab, state: state, engine: engine),
        context.navigationSeq == tab.navigation.flatMap({ Int(exactly: $0.seq) }) else { return nil }
      if let old = bindings[tabId], old.owner === owner, old.host == host, old.runtimeID == runtimeID,
        old.engine == engine, old.profile == state.engineProfile(tab.profileId), !old.retired {
        return ensurePageEstablished(old) ? old : nil
      }
      if let old = bindings[tabId] { retireInScope(old) }
      let binding = PageHostBinding(tabId: tabId, engine: engine, host: host, profile: state.engineProfile(tab.profileId),
        owner: owner, runtimeID: runtimeID, nativeTag: nativeTag, context: context, executedNavigationSeq: executedNavigationSeq, mountedWindowId: tab.windowId,
        perform: perform, onCreated: onCreated, onClearNewTabShown: onClearNewTabShown, onNeedsFollow: onNeedsFollow, onTransfer: onTransfer)
      let registration = registry.register(tabID: tabId, engine: engine, host: host, nativeTag: nativeTag, sessionGeneration: binding.sessionGeneration) { [weak self, weak binding] command, finish in
        guard let self, let binding else { finish(.failure(.noPage(tabId))); return }
        _ = self.ensurePageEstablished(binding)
        self.issueInScope(tabId: tabId, identity: binding.identity, command: command, completion: finish)
      }
      binding.nativeProtection = nativeProtection && host == .pooled && engine == .chromium && !hasBegunRuntime &&
        (tab.adoptId ?? "").isEmpty
      binding.protectionHistoryLost = hasBegunRuntime && protectionRuntimeID == nil
      binding.setRegistration(registration)
      bindings[tabId] = binding
      registrations[registration] = binding
      publishDocument(binding)
      publishProtectionInScope(binding)
      guard establishInScope(binding, reestablished: false) else {
        retireInScope(binding)
        return nil
      }
      return binding
    }
  }

  public func prepareWindowTransfers(_ windowId: String) {
    store.sequence {
      let state = store.state
      for binding in bindings.values where binding.host == .reactNative && binding.mountedWindowId == windowId {
        guard let tab = state.tabs[binding.tabId], tab.windowId != windowId else { continue }
        prepareTransfer(binding, tab: tab, state: state)
      }
    }
  }

  private func prepareTransfer(_ binding: PageHostBinding, tab: Tab, state: BrowserState) {
    guard let onTransfer = binding.onTransfer, !binding.transferPrepared, binding.owner != nil,
      eligible(tab, state: state, engine: binding.engine), state.engineProfile(tab.profileId) == binding.profile,
      PageMountProjection.retains(tab), state.windows[tab.windowId]?.tabIds.contains(tab.id) == true else { return }
    binding.transferPrepared = true
    onTransfer()
  }

  public func retire(_ binding: PageHostBinding) { store.sequence { retireInScope(binding) } }

  private func retireInScope(_ binding: PageHostBinding) {
    guard !binding.retired else { return }
    binding.retired = true
    let state = store.state
    if let tab = state.tabs[binding.tabId] { prepareTransfer(binding, tab: tab, state: state) }
    if rnFollowRequests.removeValue(forKey: binding.identity) != nil, rnFollowRequests.isEmpty,
      let subscription = rnFollowSubscription {
      store.unsubscribe(subscription)
      rnFollowSubscription = nil
    }
    if bindings[binding.tabId] === binding {
      bindings[binding.tabId] = nil
      documents.withLock { $0[binding.tabId] = nil }
      if !mediaEnded {
        rememberMediaInScope(binding)
        NowPlayingStore.shared.end(tabId: binding.tabId)
      }
    }
    publishProtectionInScope(binding)
    if let registration = binding.registration {
      registrations[registration] = nil
      registry.retire(registration)
    }
    store.enqueuePageReport(id: binding.tabId, report: ["type": "gone", "generation": .string(binding.sessionGeneration)])
    store.sequence {}
  }

  public func isCurrent(_ binding: PageHostBinding, eligible: Bool = true) -> Bool {
    store.sequenceIfNeeded { currentInScope(binding, requirePage: eligible) }
  }

  public func isPlaced(_ binding: PageHostBinding, in windowId: String, pooledWindow: String?) -> Bool {
    (binding.host == .reactNative ? binding.mountedWindowId : pooledWindow) == windowId
  }

  public func rendererCommandScope(_ binding: PageHostBinding, source: PageOpenSource,
    pooledWindow: @escaping @MainActor () -> String?, epoch: @escaping @MainActor () -> Int?,
    allowPeek: Bool = false, surfaceRevisions: (@MainActor () -> [UInt64])? = nil) -> (@MainActor () -> Bool)? {
    func visible(in state: BrowserState) -> Bool {
      if source.isVisible(in: state) { return true }
      guard allowPeek, let peek = state.peeks[source.windowId], peek.tabId == source.tabId else { return false }
      return state.activeTabId(source.windowId) == peek.sourceId
    }
    return store.sequenceIfNeeded {
      guard binding.tabId == source.tabId, currentInScope(binding, requirePage: true), visible(in: store.state),
        let admittedEpoch = epoch(), isPlaced(binding, in: source.windowId, pooledWindow: pooledWindow()) else { return nil }
      let identity = binding.identity
      let document = binding.documentRevision
      let establishment = binding.establishmentSerial
      let placement = store.pagePlacementRevision(source.tabId)
      let selection = store.workspaceActivationStamp(source.windowId)
      let surface = surfaceRevisions?()
      let modelSurfaces = store.pageEscapeSurfaceStamp(tabId: source.tabId, windowId: source.windowId)
      return { [weak self, weak binding] in
        guard let self, let binding, epoch() == admittedEpoch else { return false }
        return self.store.sequenceIfNeeded {
          guard self.exactBinding(identity) === binding, self.currentInScope(binding, requirePage: true),
            binding.documentRevision == document, binding.establishmentSerial == establishment,
            self.store.pagePlacementRevision(source.tabId) == placement,
            self.store.workspaceActivationStamp(source.windowId) == selection,
            self.isPlaced(binding, in: source.windowId, pooledWindow: pooledWindow()),
            visible(in: self.store.state),
            PageOpenSource(state: self.store.state, memory: self.store.memory, tabId: source.tabId) == source else { return false }
          guard let surfaceRevisions else { return true }
          return surfaceRevisions() == surface
            && self.store.pageEscapeSurfaceStamp(tabId: source.tabId, windowId: source.windowId) == modelSurfaces
        }
      }
    }
  }

  public func ensurePageEstablished(_ binding: PageHostBinding) -> Bool {
    store.sequence {
      guard let snapshot = currentTabInScope(binding) else { return false }
      refreshContext(binding, tab: snapshot.tab)
      guard snapshot.producerCurrent else { return false }
      if let facts = snapshot.facts { return facts.generation == binding.sessionGeneration }
      return establishInScope(binding, reestablished: true)
    }
  }

  private func establishInScope(_ binding: PageHostBinding, reestablished: Bool) -> Bool {
    guard binding.establishmentSerial < 9_007_199_254_740_991, refreshContextInScope(binding) else { return false }
    var report = binding.context.json
    report["type"] = "created"
    report["generation"] = .string(binding.sessionGeneration)
    report["engine"] = .string(binding.engine.rawValue)
    report["handoffSeq"] = binding.executedNavigationSeq.map { JSONValue($0) } ?? .null
    if reestablished { report["reestablished"] = true }
    store.enqueuePageReport(id: binding.tabId, report: .object(report))
    store.sequence {}
    guard currentInScope(binding, requirePage: true) else { return false }
    binding.establishmentSerial += 1
    if reestablished { binding.navigation = nil }
    afterSequence { [weak self, weak binding] in
      guard let self, let binding, self.isCurrent(binding) else { return }
      binding.onCreated(binding, reestablished)
      for observer in Self.pageEstablished where self.isCurrent(binding) { observer(self, binding) }
    }
    return true
  }

  public func initialContext(for tab: Tab) -> PageHostContext {
    let history = store.pageHistoryContext(tab.id, generation: nil)
    return PageHostContext(navigationSeq: tab.navigation.flatMap { Int(exactly: $0.seq) },
      contextRevision: history.revision, wasNewTab: history.wasNewTab, newTabShownUrl: history.shown)
  }

  @discardableResult
  public func presentForwardOverlay(tabId: String, showing: Bool, first: (url: String, title: String)? = nil) -> Bool {
    store.sequenceIfNeeded {
      let binding = bindings[tabId].flatMap { ensurePageEstablished($0) ? $0 : nil }
      var changed = false
      guard (try? store.transactInScope { session in
        changed = try session.setForwardOverlay(id: tabId, generation: binding?.sessionGeneration, showing: showing,
          first: first, documentRevision: binding?.documentRevision)
      }) != nil else { return false }
      if changed, let binding { _ = refreshContextInScope(binding) }
      return changed
    }
  }

  public func updateContext(_ binding: PageHostBinding, context: PageHostContext) -> Bool {
    store.sequence {
      guard ensurePageEstablished(binding),
        let snapshot = try? store.pageHostSnapshotInScope(binding.tabId, generation: binding.sessionGeneration),
        let tab = snapshot.state.tabs[binding.tabId],
        context.navigationSeq == tab.navigation.flatMap({ Int(exactly: $0.seq) }),
        context.contextRevision >= binding.context.contextRevision else { return false }
      if context.contextRevision == binding.context.contextRevision && context != binding.context { return false }
      var payload = context.json
      payload["type"] = "context"
      binding.context = context
      return report(binding, report: .object(payload))
    }
  }

  @discardableResult
  public func report(_ binding: PageHostBinding, report: JSONValue) -> Bool {
    store.sequence {
      guard ensurePageEstablished(binding), var payload = report.object else { return false }
      payload["generation"] = .string(binding.sessionGeneration)
      for (key, value) in binding.context.json where payload[key] == nil { payload[key] = value }
      #if DEBUG && SOLARA_PROBES
      if let held = heldNavigation, held.payload == nil, held.tab == binding.tabId,
        payload["type"]?.string == "navigation", payload["url"]?.string == held.url {
        heldNavigation?.payload = .object(payload)
        return true
      }
      #endif
      store.enqueuePageReport(id: binding.tabId, report: .object(payload))
      store.sequence {}
      guard currentInScope(binding, requirePage: true) else { return false }
      _ = refreshContextInScope(binding)
      if payload["type"]?.string == "navigation" {
        let eventSeq = payload["eventSeq"]?.int
        if payload["nativeAdmission"]?.bool == true {
          guard let eventSeq, store.pageFacts(binding.tabId)?.newestEventSeq == eventSeq else { return false }
        }
        binding.navigation = .object(payload)
        binding.navigationPresentation = eventSeq.map { eventSeq in
          .init(identity: binding.identity, eventSeq: eventSeq, documentRevision: binding.documentRevision,
            navigationRevision: store.pageNavigationRevision(binding.tabId), context: binding.context)
        }
      }
      if payload["type"]?.string == "ready", binding.engine == .chromium,
        let browserId = payload["browserId"]?.int, browserId != 0, let onBrowserReady {
        afterSequence { [weak self, weak binding] in
          guard let self, let binding, self.store.sequence({
            self.currentInScope(binding, requirePage: true)
              && (try? self.store.pageHostSnapshotInScope(binding.tabId, generation: binding.sessionGeneration))?.facts?.ready?.browserId == browserId
          }) else { return }
          onBrowserReady(binding, browserId)
        }
      }
      return true
    }
  }

  public nonisolated static let pooledPresentationEvents = [
    "onPageCreated", "onPageGone", "onReady", "onNavigationChange", "onDownloadNavigation", "onLoadError",
    "onMedia", "onStatus", "onCrashed", "onUnresponsive", "onResponsive", "onFullscreen", "onMediaAccess",
    "onSecurity", "onContentBlocked", "onDiscarded", "onPageMessage",
  ]

  public nonisolated static func pooledGuestNeedsEvent(_ name: String) -> Bool {
    pooledPresentationEvents.contains(name)
  }

  public enum EventResult: Equatable {
    case reserved(Int), consumed, failed
  }

  public func pooledEvent(_ binding: PageHostBinding, name: String, payload: [String: Any]) -> EventResult {
    guard JSONSerialization.isValidJSONObject(payload), let data = try? JSONSerialization.data(withJSONObject: payload),
      let value = try? JSONValue.parse(data) else {
      lostEvent(binding, name: name)
      return .failed
    }
    return receiveEvent(binding, name: name, payload: value)
  }

  private func validProtectionEvent(_ name: String, _ value: JSONValue) -> Bool {
    guard value.object != nil else { return false }
    switch name {
    case "onReady": return value["browserId"]?.int != nil && (value["tabId"] == nil || value["tabId"]?.int != nil)
    case "onDownloadNavigation": return value["url"]?.string != nil && value["skipped"]?.bool != nil
    case "onLoadError": return value["url"]?.string != nil && value["code"]?.int != nil
    case "onNavigationChange":
      return value["url"]?.string != nil && value["title"]?.string != nil &&
        ["canGoBack", "canGoForward", "isLoading"].allSatisfy { value[$0]?.bool != nil }
    case "onDocumentCommitted": return value["url"]?.string != nil && value["replayed"]?.bool != nil
    case "onDiscarded": return value["url"]?.string != nil
    case "onMedia": return value["playing"]?.bool != nil && value["muted"]?.bool != nil
    case "onMediaAccess": return ["camera", "microphone", "screen"].allSatisfy { value[$0]?.bool != nil }
    case "onFullscreen": return value["fullscreen"]?.bool != nil
    case "onPictureInPicture": return ["video", "document"].contains(value["kind"]?.string ?? "") && value["active"]?.bool != nil
    case "onNowPlaying":
      guard let state = value["state"], value["anyPlaying"]?.bool != nil else { return false }
      return state.isNull || ["none", "paused", "playing"].contains(state["playbackState"]?.string ?? "")
    case "onPageMessage": return value["kind"]?.string != nil && value["data"] != nil
    case "onDisplayMediaRequest": return value["id"]?.string?.isEmpty == false && value["origin"]?.string != nil
    default: return true
    }
  }

  public func reserveEvent(_ binding: PageHostBinding, name: String, payload: JSONValue) -> Int? {
    if case .reserved(let sequence) = receiveEvent(binding, name: name, payload: payload) { return sequence }
    return nil
  }

  private func receiveEvent(_ binding: PageHostBinding, name: String, payload: JSONValue) -> EventResult {
    if binding.nativeProtection, Self.protectionEvents.contains(name), !validProtectionEvent(name, payload) {
      lostEvent(binding, name: name)
      return .failed
    }
    if name == "onPageMessage", payload["kind"]?.string == "freshDocument", binding.nativeProtection {
      if payload["data"]?.bool == true, !hasBegunRuntime, binding.physicalIdentity != nil,
        binding.freshDocumentRevision == binding.documentRevision, isCurrent(binding) {
        binding.protectionHistoryLost = false
      }
      binding.freshDocumentRevision = nil
      return .consumed
    }
    let revision = binding.documentRevision
    let result = processEvent(binding, name: name, payload: payload)
    if result == .failed {
      lostEvent(binding, name: name)
    } else if name == "onDocumentCommitted", binding.nativeProtection, !hasBegunRuntime,
      binding.physicalIdentity != nil, payload["replayed"]?.bool == false, binding.documentRevision == revision &+ 1 {
      binding.protectionHistoryLost = true
      binding.freshDocumentRevision = binding.documentRevision
    }
    return result
  }

  private func processEvent(_ binding: PageHostBinding, name: String, payload: JSONValue) -> EventResult {
    if name == "onActivateRequest" {
      Self.routeRendererActivation?(self, binding, payload["reason"]?.string == "pictureInPicture")
      return .consumed
    }
    if name == "onNowPlaying" || name == "onPictureInPicture" {
      return store.sequence {
        guard !mediaEnded, ensurePageEstablished(binding), currentInScope(binding, requirePage: true) else { return .failed }
        if name == "onNowPlaying" {
          binding.runtimeState.anyPlaying = payload["anyPlaying"]?.bool == true
          binding.reportedMedia.insert(.session)
          NowPlayingStore.shared.report(tabId: binding.tabId, NowPlayingReport(json: payload))
        } else if let kind = payload["kind"]?.string, let active = payload["active"]?.bool {
          if kind == "video" || kind == "document" { binding.reportedMedia.insert(.pictureInPicture(kind)) }
          NowPlayingStore.shared.setPictureInPicture(tabId: binding.tabId, kind: kind, active: active)
        }
        return .consumed
      }
    }
    if ["onDocumentCommitted", "onDiscarded", "onCrashed"].contains(name) {
      guard store.sequence({
        guard ensurePageEstablished(binding), currentInScope(binding, requirePage: true) else { return false }
        binding.documentRevision &+= 1
        publishDocument(binding)
        if !mediaEnded, name != "onDocumentCommitted" || payload["replayed"]?.bool != true {
          binding.runtimeState.anyPlaying = false
          binding.runtimeState.capturing = false
          binding.reportedMedia.formUnion([.session, .capture, .pictureInPicture("video"), .pictureInPicture("document")])
          NowPlayingStore.shared.end(tabId: binding.tabId)
        }
        if name == "onDocumentCommitted" {
          guard let commit = PageNativeReport.report(name: name, payload: payload), report(binding, report: commit) else { return false }
          binding.runtimeState.crashed = false
        }
        return true
      }) else { return .failed }
    }
    if Self.consumePromptEvent?(self, binding, name, payload) == true { return .consumed }
    if name == "onOpenWindow", let request = payload.object, let consume = Self.consumePageOpen {
      store.sequence {
        guard ensurePageEstablished(binding), currentInScope(binding, requirePage: true) else { return }
        consume(self, binding, request)
      }
      return .consumed
    }
    let escape = name == "onCommand" && payload["command"]?.string == "escape"
    if name == "onWindowClose", Self.rendererCloseAllowed?(store, binding.tabId) != true { return .consumed }
    if escape || name == "onWindowClose", store.sequence({
      guard ensurePageEstablished(binding), currentInScope(binding, requirePage: true) else { return false }
      if escape, Self.consumeLifecycleEvent?(self, binding, name, payload) == true || Self.consumePeekEscape?(self, binding) == true {
        return true
      }
      return Self.consumeLittleWindowEvent?(self, binding, name) == true
    }) { return .consumed }
    let sequence = reserveEventInScope(binding, name: name, payload: payload)
    if !mediaEnded, sequence != nil, name == "onMediaAccess" {
      binding.reportedMedia.insert(.capture)
      NowPlayingStore.shared.setCapture(tabId: binding.tabId, microphone: payload["microphone"]?.bool == true,
        camera: payload["camera"]?.bool == true, screen: payload["screen"]?.bool == true)
    }
    if !escape, sequence != nil, Self.consumeLifecycleEvent?(self, binding, name, payload) == true { return .consumed }
    if sequence != nil {
      Self.lifecycleEvent?(self, binding, name, payload)
      for observer in Self.lifecycleObservers { observer(self, binding, name, payload) }
      if name == "onWindowClose" {
        store.sequence {
          guard Self.rendererCloseAllowed?(store, binding.tabId) == true, currentInScope(binding, requirePage: true) else { return }
          let options: JSONValue = ["lastClosesWindow": true, "windowClosedByChrome": .bool(payload["withWindow"]?.bool == true)]
          _ = try? store.dispatch(Command("closeTabs", [JSONValue([binding.tabId]), options]), origin: .engine)
        }
        return .consumed
      }
    }
    return sequence.map(EventResult.reserved) ?? .failed
  }

  public func activateFromRenderer(_ binding: PageHostBinding, allowsRetained: Bool,
    pooledWindow: @escaping @MainActor () -> String? = { nil },
    allowed: @escaping @MainActor () -> Bool, focusWindow: @escaping @MainActor (String) -> Void) {
    func placement(_ binding: PageHostBinding) -> String? {
      binding.host == .reactNative ? binding.mountedWindowId : pooledWindow()
    }
    store.sequenceIfNeeded {
      let state = store.state
      guard allowed(), currentInScope(binding, requirePage: true),
        let source = PageOpenSource(state: state, memory: store.memory, tabId: binding.tabId),
        placement(binding) == source.windowId,
        let window = state.windows[source.windowId], allowsRetained || window.keptOnClose != true else { return }
      let retained = window.keptOnClose == true
      let documentRevision = binding.documentRevision
      let placementRevision = store.pagePlacementRevision(binding.tabId)
      let establishment = binding.establishmentSerial
      let stamp = store.workspaceActivationStamp(source.windowId)
      let schedule = rendererActivations.isEmpty
      rendererActivations.append { [weak self, weak binding] in
        guard let self, let binding else { return false }
        let focusStamp = self.store.sequence { () -> (Int, Int, Int)? in
          let current = self.store.state
          guard allowed(), self.currentInScope(binding, requirePage: true),
            self.store.workspaceActivationStamp(source.windowId) == stamp,
            binding.documentRevision == documentRevision, placement(binding) == source.windowId,
            self.store.pagePlacementRevision(binding.tabId) == placementRevision, binding.establishmentSerial == establishment,
            PageOpenSource(state: current, memory: self.store.memory, tabId: binding.tabId) == source,
            (current.windows[source.windowId]?.keptOnClose == true) == retained else { return nil }
          guard (try? self.store.transactInScope(origin: .engine) { session in
            session.activate(binding.tabId)
            session.setFocusedWindow(source.windowId)
          }) != nil else { return nil }
          return self.store.workspaceActivationStamp(source.windowId)
        }
        guard let focusStamp else { return false }
        if self.store.sequence({
          let current = self.store.state
          return allowed() && self.currentInScope(binding, requirePage: true) &&
            self.rendererActivations.isEmpty && self.store.workspaceActivationStamp(source.windowId) == focusStamp &&
            binding.documentRevision == documentRevision && placement(binding) == source.windowId &&
            self.store.pagePlacementRevision(binding.tabId) == placementRevision && binding.establishmentSerial == establishment &&
            current.tabs[binding.tabId]?.windowId == source.windowId &&
            !self.store.memory.closingWindows.contains(source.windowId) &&
            (current.windows[source.windowId]?.keptOnClose == true) == retained &&
            current.ui.focusedWindowId == source.windowId
        }) { focusWindow(source.windowId) }
        return true
      }
      if schedule {
        afterSequence { [weak self] in
          guard let self else { return }
          let requests = self.rendererActivations
          self.rendererActivations.removeAll(keepingCapacity: true)
          for request in requests.reversed() {
            if request() { return }
          }
        }
      }
    }
  }

  private func reconcileMute(_ binding: PageHostBinding, sequence: Int, name: String, payload: JSONValue) {
    guard store.state.tabs[binding.tabId]?.muted == true,
      store.pageFacts(binding.tabId)?.newestEventSeq == sequence else { return }
    if name == "onMedia" {
      guard let muted = payload["muted"]?.bool else { return }
      if muted {
        binding.pendingMuteSequence = nil
        return
      }
    }
    let identity = binding.identity
    let physical = binding.physicalIdentity
    let establishment = binding.establishmentSerial
    let generation = NativeStoreHandle.ownershipGeneration
    binding.pendingMuteSequence = sequence
    afterIngress { [weak self, weak binding] in
      guard let self, let binding, PageIssuer.shared === self, NativeStoreHandle.opened,
        NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen, NativeStoreHandle.store === self.store,
        NativeStoreHandle.ownershipGeneration == generation else { return }
      self.store.sequence {
        guard binding.pendingMuteSequence == sequence, binding.physicalIdentity == physical, binding.establishmentSerial == establishment,
          self.exactBinding(identity) === binding, self.currentInScope(binding, requirePage: true),
          self.store.state.tabs[binding.tabId]?.muted == true else { return }
        binding.pendingMuteSequence = nil
        self.issueInScope(tabId: binding.tabId, identity: identity, command: .setMuted(true)) { result in
          if case .failure(let error) = result { NSLog("[tabs] mute on %@ failed: %@", identity.tabId, String(describing: error)) }
        }
      }
    }
  }

  private func reserveEventInScope(_ binding: PageHostBinding, name: String, payload: JSONValue) -> Int? {
    store.sequence {
      guard ensurePageEstablished(binding), currentInScope(binding, requirePage: true),
        binding.eventSeq < 9_007_199_254_740_991 else { return nil }
      binding.eventSeq += 1
      let sequence = binding.eventSeq
      if name == "onDownloadNavigation", dismissDownloadingPeekInScope(binding, payload: payload) { return nil }
      if name != "onDocumentCommitted", var report = PageNativeReport.report(name: name, payload: payload)?.object {
        report["eventSeq"] = JSONValue(sequence)
        if name == "onNavigationChange" {
          if let url = report["url"]?.string,
            store.forwardOverlay(binding.tabId)?.isOutgoingReport(url: url, generation: binding.sessionGeneration,
              documentRevision: binding.documentRevision) == true { return nil }
          report["nativeAdmission"] = true
          for (key, value) in binding.context.json { report[key] = value }
        }
        guard self.report(binding, report: .object(report)) else { return nil }
        if binding.nativeProtection, Self.protectionEvents.contains(name),
          store.pageFacts(binding.tabId)?.newestEventSeq != sequence { return nil }
        if name == "onReady" || name == "onMedia" {
          reconcileMute(binding, sequence: sequence, name: name, payload: payload)
        }
      }
      if name == "onProgress", !receiveProgress(binding, payload: payload) { return nil }
      if name == "onPageLoadStarted", let id = progressID(payload) { resumeProgress(binding, id: id) }
      if ["onLoadError", "onDownloadNavigation", "onDiscarded", "onCrashed"].contains(name) {
        resetProgress(binding, cancelled: true)
      }
      binding.runtimeState.receive(name, payload: payload)
      applyRendererEventInScope(binding, name: name, payload: payload)
      store.enqueuePageReport(id: binding.tabId, report: ["type": "latch",
        "generation": .string(binding.sessionGeneration), "eventSeq": JSONValue(sequence)])
      store.sequence {}
      guard currentInScope(binding, requirePage: true) else { return nil }
      return sequence
    }
  }

  private func receiveProgress(_ binding: PageHostBinding, payload: JSONValue) -> Bool {
    guard let value = payload["progress"]?.number, (0...1).contains(value), let tab = store.state.tabs[binding.tabId],
      !tab.url.isEmpty || (tab.navigation?.url != nil && tab.navigation?.url != "about:blank") ||
        tab.adoptId?.isEmpty == false || store.forwardOverlay(tab.id) != nil,
      let execution = binding.progressExecution, execution.revision == store.pageNavigationRevision(tab.id),
      execution.id == progressID(payload), !execution.cancelled else { return false }
    if execution.value != value {
      binding.progressExecution?.value = value
      #if DEBUG
      if progressTrace?.tabId == binding.tabId, (progressTrace?.samples.count ?? 0) < 256 {
        progressTrace?.samples.append(value)
      }
      #endif
      publishProgress(binding)
    }
    return true
  }

  private func progressID(_ payload: JSONValue) -> UUID? {
    payload["loadId"]?.string.flatMap(UUID.init(uuidString:))
  }

  private func resetProgress(_ binding: PageHostBinding, cancelled: Bool) {
    let hadProgress = (binding.progressExecution?.value ?? 0) != 0
    binding.progressExecution?.value = 0
    binding.progressExecution?.cancelled = cancelled
    if hadProgress { publishProgress(binding) }
  }

  private func resumeProgress(_ binding: PageHostBinding, id: UUID) {
    guard let execution = binding.progressExecution,
      execution.revision == store.pageNavigationRevision(binding.tabId) else { return }
    startProgress(binding, id: id, revision: execution.revision)
  }

  private func startProgress(_ binding: PageHostBinding, id: UUID, revision: Int) {
    let previous = binding.progressExecution
    var superseded = previous?.superseded ?? []
    guard !superseded.contains(id), previous?.id != id || previous?.revision != revision else { return }
    if let previous, previous.id != id { superseded.insert(previous.id) }
    resetProgress(binding, cancelled: false)
    binding.progressExecution = .init(id: id, revision: revision, superseded: superseded)
  }

  private func publishProgress(_ binding: PageHostBinding) {
    guard !binding.progressRefreshPending, Self.loadProgressChanged != nil else { return }
    binding.progressRefreshPending = true
    afterSequence { [weak self, weak binding] in
      guard let self, let binding else { return }
      binding.progressRefreshPending = false
      guard self.isCurrent(binding) else { return }
      Self.loadProgressChanged?(self, binding)
    }
  }

  private func dismissDownloadingPeekInScope(_ binding: PageHostBinding, payload: JSONValue) -> Bool {
    if let committed = payload["committedUrl"], !committed.isNull {
      guard let url = committed.string, url.isEmpty || url == "about:blank" else { return false }
    }
    if let skipped = payload["skipped"], skipped.bool == nil { return false }
    let state = store.state
    guard let tab = state.tabs[binding.tabId], state.peeks[tab.windowId]?.tabId == binding.tabId else { return false }
    return (try? store.dispatch(Command("closePeek", [.string(tab.windowId)]), origin: .engine)) != nil
  }

  private func applyRendererEventInScope(_ binding: PageHostBinding, name: String, payload: JSONValue) {
    let id = binding.tabId
    let command: Command
    switch name {
    case "onZoom":
      guard let zoom = payload["zoom"]?.number, zoom.isFinite, zoom > 0 else { return }
      command = Command("updateTab", [.string(id), ["zoom": .number(zoom)]])
    case "onFindResult":
      guard let count = payload["count"]?.int, let active = payload["active"]?.int else { return }
      command = Command("setFind", [.string(id), ["count": JSONValue(count), "active": JSONValue(active)]])
    case "onPageFocus", "onPagePress":
      let state = store.state
      guard let tab = state.tabs[id], state.activeTabId(tab.windowId) != id else { return }
      command = Command("activateVisiblePane", [.string(tab.windowId), .string(id)])
    default:
      return
    }
    _ = try? store.dispatch(command, origin: .engine)
  }

  public func navigationPresentationCrashed(_ binding: PageHostBinding, eventSeq: Int) -> Bool? {
    store.sequenceIfNeeded {
      guard currentInScope(binding, requirePage: true), refreshContextInScope(binding),
        let decision = binding.navigationPresentation, decision.eventSeq == eventSeq,
        decision.identity == binding.identity, decision.documentRevision == binding.documentRevision,
        decision.navigationRevision == store.pageNavigationRevision(binding.tabId),
        decision.context == binding.context else { return nil }
      return binding.runtimeState.crashed
    }
  }

  public func eventEnvelope(_ binding: PageHostBinding, name: String, payload: JSONValue, eventSeq: Int? = nil) -> JSONValue? {
    store.sequence {
      guard currentInScope(binding, requirePage: true) else { return nil }
      var payload = payload
      if name == "onNavigationChange", let eventSeq {
        guard let crashed = navigationPresentationCrashed(binding, eventSeq: eventSeq),
          var navigation = payload.object else { return nil }
        navigation["rendererCrashed"] = .bool(crashed)
        payload = .object(navigation)
      }
      return ["tabId": .string(binding.tabId), "registrationGeneration": JSONValue(Double(binding.registrationGeneration)),
        "sessionGeneration": .string(binding.sessionGeneration), "name": .string(name), "payload": payload,
        "eventSeq": eventSeq.map { JSONValue($0) } ?? .null]
    }
  }

  public func endPrivateSession(engineProfiles: [String]) {
    store.sequence {
      nativeExecutions = nativeExecutions.filter { entry in
        entry.value.page != nil && !(entry.value.binding.retired && engineProfiles.contains(entry.value.binding.profile))
      }
    }
  }

  public func associateNativePage(_ binding: PageHostBinding, page: AnyObject, loadId: UUID? = nil, replayComplete: Bool = false) {
    store.sequence {
      guard currentInScope(binding, requirePage: true) else { return }
      let key = ObjectIdentifier(page)
      let previous = nativeExecutions[key]
      let replaced = binding.associatedNativePage && (previous?.binding !== binding || previous?.page !== page)
      if binding.nativeProtection && (!replayComplete || replaced || (previous?.page === page && previous?.binding !== binding)) {
        lostEvent(binding, name: "onPagePhysical")
      }
      if replaced {
        resetProgress(binding, cancelled: true)
        binding.progressExecution = nil
        binding.transferredLoadRevision = nil
        binding.navigation = nil
        binding.navigationPresentation = nil
        binding.runtimeState = PageRuntimeState()
        nativeExecutions = nativeExecutions.filter { $0.value.binding !== binding }
        binding.reportedMedia.removeAll()
        if !mediaEnded { NowPlayingStore.shared.end(tabId: binding.tabId) }
      }
      nativeExecutions = nativeExecutions.filter { $0.value.page != nil }
      if let source = nativeExecutions[key], source.page === page,
        source.binding !== binding, source.binding.engine == binding.engine, source.binding.profile == binding.profile {
        transferExecutionInScope(from: source, to: binding)
      }
      if binding.progressExecution == nil, let loadId, !binding.associatedNativePage || replaced,
        let tab = store.state.tabs[binding.tabId], tab.adoptId?.isEmpty == false ||
          (tab.url.isEmpty && (tab.navigation == nil || tab.navigation?.url == "about:blank")) ||
          binding.executedNavigationSeq == binding.context.navigationSeq && binding.executedNavigationSeq != nil {
        binding.progressExecution = .init(id: loadId, revision: store.pageNavigationRevision(binding.tabId))
      }
      binding.associatedNativePage = true
      binding.physicalIdentity = key
      let physicalReceipt = previous.flatMap { previous -> UUID? in
        guard previous.page === page, previous.binding.engine == binding.engine,
          previous.binding.profile == binding.profile else { return nil }
        return previous.id
      }
      nativeExecutions[key] = NativeExecution(page: page, binding: binding, id: physicalReceipt ?? UUID())
      if replaced && !binding.nativeProtection { binding.documentRevision &+= 1 }
      publishDocument(binding)
      if replaced {
        for observer in Self.lifecycleObservers { observer(self, binding, "onPagePhysicalReplaced", .null) }
      }
    }
  }

  private func transferExecutionInScope(from source: NativeExecution, to binding: PageHostBinding) {
    if !mediaEnded, source.binding.tabId == binding.tabId, let media = source.media,
      source.binding.context.navigationSeq == binding.context.navigationSeq ||
      movedMediaWindowInScope(source.binding, windowId: binding.windowId) {
      NowPlayingStore.shared.restore(media, tabId: binding.tabId, excluding: binding.reportedMedia)
    }
    binding.documentRevision &+= source.binding.documentRevision
    binding.executedNavigationSeq = source.binding.executedNavigationSeq
    if source.binding.tabId == binding.tabId, let execution = source.binding.progressExecution {
      if binding.host == .reactNative, source.binding.mountedWindowId != binding.mountedWindowId {
        binding.transferredLoadRevision = execution.revision
      }
      if execution.revision == store.pageNavigationRevision(binding.tabId) {
        binding.progressExecution = execution
        binding.executedNavigationSeq = binding.context.navigationSeq
        publishProgress(binding)
      }
    }
    binding.sameProfileMove = true
    try? store.rebasePageExecutionInScope(binding.tabId, generation: binding.sessionGeneration,
      executedNavigationSeq: binding.executedNavigationSeq)
  }

  public func nativePage(_ binding: PageHostBinding) -> AnyObject? {
    store.sequence {
      guard currentInScope(binding, requirePage: true) else { return nil }
      return nativeExecutions.values.first(where: { $0.binding === binding })?.page
    }
  }

  public func isFreshNavigationAfterTransfer(_ binding: PageHostBinding) -> Bool {
    guard let transferred = binding.transferredLoadRevision else { return false }
    return store.pageNavigationRevision(binding.tabId) != transferred
  }

  public func noteExecuted(_ binding: PageHostBinding, execution: PageExecutionMemory.Execution?, loadId: UUID?, retry: Bool) {
    store.sequenceIfNeeded {
      guard currentInScope(binding, requirePage: true) else { return }
      if retry {
        if let loadId { resumeProgress(binding, id: loadId) }
        return
      }
      guard let execution else {
        resetProgress(binding, cancelled: true)
        binding.progressExecution = nil
        noteExecuted(binding, navigationSeq: nil)
        return
      }
      guard execution.revision == store.pageNavigationRevision(binding.tabId) else { return }
      if let loadId {
        startProgress(binding, id: loadId, revision: execution.revision)
      } else {
        resetProgress(binding, cancelled: false)
        binding.progressExecution = nil
      }
      noteExecuted(binding, navigationSeq: execution.sequence)
    }
  }

  public func noteExecuted(_ binding: PageHostBinding, navigationSeq: Int?) {
    store.sequence {
      guard currentInScope(binding, requirePage: true),
        navigationSeq.map({ $0 >= 0 && $0 <= 9_007_199_254_740_991 }) ?? true else { return }
      binding.executedNavigationSeq = navigationSeq
      try? store.confirmPageExecutionInScope(binding.tabId, generation: binding.sessionGeneration)
    }
  }

  public func preview(_ binding: PageHostBinding) -> PreparedPageIssue? {
    store.sequence {
      guard ensurePageEstablished(binding) else { return nil }
      return prepareInScope(binding)
    }
  }

  @discardableResult
  public func follow(_ binding: PageHostBinding) -> Bool {
    store.sequence {
      guard ensurePageEstablished(binding), let prepared = prepareInScope(binding) else { return false }
      return finishInScope(binding, prepared: prepared)
    }
  }

  public func dismissMedia(tabId: String, identity: PageIdentity) {
    guard !mediaEnded, let binding = self.binding(identity: identity), tabId == identity.tabId, isCurrent(binding),
      let entry = NowPlayingStore.shared.entries[tabId], !entry.removed else { return }
    NowPlayingStore.shared.remove(tabId)
    if entry.report.call == nil && entry.report.playing {
      issue(tabId: tabId, identity: identity, command: .mediaCommand("pause", 0)) { _ in }
    }
  }

  public func toggleMediaPictureInPicture(tabId: String, identity: PageIdentity, clickAt: Double, control: Int = 0) {
    guard !mediaEnded, clickAt.isFinite, clickAt >= 0, clickAt > 0 || control > 0, let binding = self.binding(identity: identity),
      tabId == identity.tabId, isCurrent(binding) else { return }
    guard binding.engine != .webKit, let kind = NowPlayingStore.shared.pictureInPicture[tabId], let press = NowPlayingStore.shared.pipReceipt(tabId: tabId) else {
      issue(tabId: tabId, identity: identity, command: .requestPictureInPicture(clickAt, control)) { _ in }
      return
    }
    issue(tabId: tabId, identity: identity, command: .takeControlPress(clickAt, control)) { [weak self] result in
      guard let self, case .success(.bool(true)) = result,
        !self.mediaEnded, NowPlayingStore.shared.pipReceipt(tabId: tabId) == press else { return }
      let command: PageCommand = kind == "document" ? .executeJavaScript("window.documentPictureInPicture?.window?.close()") : .exitPictureInPicture
      self.issue(tabId: tabId, identity: identity, command: command) { _ in }
    }
  }

  public func pruneMedia() {
    store.sequence {
      guard !mediaEnded else { return }
      let media = NowPlayingStore.shared
      for id in Set(media.entries.keys).union(media.pictureInPicture.keys).union(media.capture.keys) {
        guard let binding = bindings[id], !currentInScope(binding, requirePage: true) else { continue }
        if movedMediaWindowInScope(binding, windowId: store.state.tabs[id]?.windowId) {
          rememberMediaInScope(binding)
        }
        media.end(tabId: id)
      }
    }
  }

  private func movedMediaWindowInScope(_ source: PageHostBinding, windowId: String?) -> Bool {
    guard let windowId, source.windowId != windowId, let tab = store.state.tabs[source.tabId],
      store.state.engineProfile(tab.profileId) == source.profile, let navigation = tab.navigation else { return false }
    return navigation.url == tab.url && navigation.userInitiated != true
  }

  private func rememberMediaInScope(_ binding: PageHostBinding) {
    guard let media = NowPlayingStore.shared.snapshot(tabId: binding.tabId) else { return }
    for key in Array(nativeExecutions.keys) where nativeExecutions[key]?.binding === binding {
      nativeExecutions[key]?.media = media
    }
  }

  public func endMedia() {
    store.sequence {
      guard !mediaEnded else { return }
      mediaEnded = true
      for id in Array(nativeExecutions.keys) { nativeExecutions[id]?.media = nil }
      for id in bindings.keys { NowPlayingStore.shared.end(tabId: id) }
    }
  }

  public func issue(tabId: String, identity: PageIdentity, command: PageCommand, completion: @escaping PageRegistry.Completion) {
    store.sequence {
      guard tabId == identity.tabId, let registration = exactBinding(identity)?.registration else {
        afterSequence { completion(.failure(.retired(PageRegistration(tabID: identity.tabId, registrationGeneration: identity.registrationGeneration)))) }
        return
      }
      registry.call(registration, command: command, completion: completion)
    }
  }

  public func issueInScope(tabId: String, identity: PageIdentity, command: PageCommand, completion: @escaping PageRegistry.Completion) {
    do {
      try store.withinSequence {
        guard tabId == identity.tabId, let binding = exactBinding(identity), currentInScope(binding, requirePage: true) else {
          afterSequence { completion(.failure(.retired(PageRegistration(tabID: identity.tabId, registrationGeneration: identity.registrationGeneration)))) }
          return
        }
        guard command.supports(engine: binding.engine) else {
          afterSequence { completion(.failure(.unsupported(binding.engine, command.method))) }
          return
        }
        if command == .nativeTag {
          let value = binding.nativeTag.map { PageValue.number(Double($0)) } ?? .null
          afterSequence { [weak self, weak binding] in
            guard let self, let binding, self.isCurrent(binding) else {
              completion(.failure(.retired(PageRegistration(tabID: identity.tabId, registrationGeneration: identity.registrationGeneration))))
              return
            }
            completion(.success(value))
          }
          return
        }
        if command == .livePage {
          let snapshot = try store.pageHostSnapshotInScope(binding.tabId, generation: binding.sessionGeneration)
          let ready = snapshot.facts?.ready.map { PageValue.object(["browserId": .number(Double($0.browserId)), "tabId": $0.tabId.map { .number(Double($0)) } ?? .null]) } ?? .null
          let value: PageValue = .object(["tabId": .string(binding.tabId), "engine": .string(binding.engine.rawValue),
            "host": .string(binding.host.rawValue), "registrationGeneration": .number(Double(binding.registrationGeneration)),
            "sessionGeneration": .string(binding.sessionGeneration), "ready": ready,
            "navigation": PageValue(json: binding.navigation ?? .null)])
          afterSequence { [weak self, weak binding] in
            guard let self, let binding, self.isCurrent(binding) else {
              completion(.failure(.retired(PageRegistration(tabID: identity.tabId, registrationGeneration: identity.registrationGeneration))))
              return
            }
            completion(.success(value))
          }
          return
        }
        if case .finishPageIssue(let guardValue) = command {
          let accepted = finishInScope(binding, guardValue: guardValue)
          afterSequence { completion(.success(.object(["accepted": .bool(accepted)]))) }
          return
        }
        if command == .stopLoading { resetProgress(binding, cancelled: true) }
        binding.perform(command) { [weak self, weak binding] result in
          guard let self else { return }
          self.afterSequence {
            guard let binding, self.isCurrent(binding) else {
              completion(.failure(.retired(PageRegistration(tabID: identity.tabId, registrationGeneration: identity.registrationGeneration))))
              return
            }
            completion(result)
          }
        }
      }
    } catch {
      afterSequence { completion(.failure(.failed("Page issuance requires the caller's Store sequence"))) }
    }
  }

  private func exactBinding(_ identity: PageIdentity) -> PageHostBinding? {
    let registration = PageRegistration(tabID: identity.tabId, registrationGeneration: identity.registrationGeneration)
    guard let binding = registrations[registration], binding.sessionGeneration == identity.sessionGeneration,
      bindings[identity.tabId] === binding, !binding.retired else { return nil }
    return binding
  }

  private func eligible(_ tab: Tab, state: BrowserState, engine: PageEngine) -> Bool {
    tab.unloaded != true && (tab.pageIn ?? "").isEmpty && state.windows[tab.windowId] != nil &&
      store.pageEngine(tab.id, in: state) == engine.rawValue
  }

  private func currentInScope(_ binding: PageHostBinding, requirePage: Bool) -> Bool {
    guard let snapshot = currentTabInScope(binding) else { return false }
    return !requirePage || (snapshot.producerCurrent && snapshot.facts?.generation == binding.sessionGeneration)
  }

  private func currentTabInScope(_ binding: PageHostBinding) -> (tab: Tab, facts: PageFacts?, producerCurrent: Bool)? {
    guard !binding.retired, binding.owner != nil, let registration = binding.registration,
      bindings[binding.tabId] === binding, registrations[registration] === binding,
      let snapshot = try? store.pageHostSnapshotInScope(binding.tabId, generation: binding.sessionGeneration),
      let tab = snapshot.state.tabs[binding.tabId], eligible(tab, state: snapshot.state, engine: binding.engine),
      snapshot.state.engineProfile(tab.profileId) == binding.profile else { return nil }
    return (tab, snapshot.facts, snapshot.producerCurrent)
  }

  private func refreshContextInScope(_ binding: PageHostBinding) -> Bool {
    guard let snapshot = try? store.pageHostSnapshotInScope(binding.tabId, generation: binding.sessionGeneration),
      let tab = snapshot.state.tabs[binding.tabId] else { return false }
    refreshContext(binding, tab: tab)
    return true
  }

  private func refreshContext(_ binding: PageHostBinding, tab: Tab) {
    let sequence = tab.navigation.flatMap { Int(exactly: $0.seq) }
    if let previous = binding.windowId, previous != tab.windowId, sequence != binding.context.navigationSeq { binding.movedNavigationSeq = sequence }
    binding.windowId = tab.windowId
    binding.context.navigationSeq = sequence
    if let facts = try? store.pageHostSnapshotInScope(binding.tabId, generation: binding.sessionGeneration).facts,
      facts.generation == binding.sessionGeneration {
      let history = store.pageHistoryContext(binding.tabId, generation: binding.sessionGeneration)
      binding.context.contextRevision = history.revision
      binding.context.wasNewTab = history.wasNewTab
      binding.context.newTabShownUrl = history.shown
    }
  }

  private func prepareInScope(_ binding: PageHostBinding) -> PreparedPageIssue? {
    guard let snapshot = try? store.pageHostSnapshotInScope(binding.tabId, generation: binding.sessionGeneration),
      let tab = snapshot.state.tabs[binding.tabId] else { return nil }
    refreshContext(binding, tab: tab)
    var report = binding.context.json
    report["generation"] = .string(binding.sessionGeneration)
    if let navigation = tab.navigation {
      report["navigation"] = ["seq": JSONValue(navigation.seq), "url": .string(navigation.url),
        "userInitiated": .bool(navigation.userInitiated ?? false)]
    } else { report["navigation"] = .null }
    report["startedEarly"] = .bool(binding.executedNavigationSeq != nil && binding.executedNavigationSeq == binding.context.navigationSeq)
    report["sameProfileMove"] = .bool(binding.movedTo(binding.context.navigationSeq))
    return try? store.preparePageIssueInScope(id: binding.tabId, report: .object(report))
  }

  private func finishInScope(_ binding: PageHostBinding, guardValue: PageIssueGuard) -> Bool {
    guard currentInScope(binding, requirePage: true), let prepared = prepareInScope(binding),
      prepared.guardValue == guardValue else { return retryFollow(binding) }
    return finishInScope(binding, prepared: prepared)
  }

  private func retryFollow(_ binding: PageHostBinding) -> Bool {
    afterSequence { [weak binding] in if let binding, !binding.retired { binding.onNeedsFollow(binding) } }
    return false
  }

  private func finishInScope(_ binding: PageHostBinding, prepared: PreparedPageIssue) -> Bool {
    guard currentInScope(binding, requirePage: true), store.consumePooledIssue(id: binding.tabId, prepared: prepared) else {
      return retryFollow(binding)
    }
    for action in prepared.actions.array ?? [] {
      if action["type"]?.string == "clearNewTabShown" {
        binding.context.newTabShownUrl = nil
        let consumed = prepared.guardValue
        afterSequence { [weak self, weak binding] in
          guard let self, let binding, self.isCurrent(binding) else { return }
          binding.onClearNewTabShown(binding, consumed)
        }
      } else if action["type"]?.string == "load", let url = action["url"]?.string {
        binding.perform(.loadUrl(url, action["userInitiated"]?.bool ?? false)) { _ in }
      }
    }
    binding.sameProfileMove = false
    binding.movedNavigationSeq = nil
    return true
  }
}
