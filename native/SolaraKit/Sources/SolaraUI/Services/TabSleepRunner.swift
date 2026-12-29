import AppKit
import Dispatch
import SolaraModel
import SolaraStore

@MainActor
public final class TabSleepRunner {
  public typealias Clock = @MainActor () -> Double
  public typealias Schedule = @MainActor (Double, @escaping @MainActor () -> Void) -> (@MainActor () -> Void)
  public typealias ObservePressure = @MainActor (@escaping @MainActor (TabSleepPolicy.Pressure) -> Void) -> (@MainActor () -> Void)

  #if DEBUG
  static var probeRefusal: (id: String, reason: String)?
  #endif
  private static weak var activeRunner: TabSleepRunner?
  public static var hasActiveRunner: Bool { activeRunner?.isRunning == true }
  public private(set) var isRunning = false
  public private(set) var lastChromeReasons: [String: [String]] = [:]
  public private(set) var memoryPressure: TabSleepPolicy.Pressure = .normal

  private let store: Store
  private let pages: PageRegistry
  private let sleep: TabSleep
  public var policy: TabSleepPolicy.Configuration { didSet { ranking = nil } }
  private let profileIdleMs: Double
  private let clock: Clock
  private let automaticAfter: Double
  private let downloadsClear: @MainActor (String) async -> Bool
  private var lastAttempt: String?
  private var ranking: (revision: Int, ids: [String], members: Set<String>)?

  private final class DownloadCheck {
    var clear: [String: Bool] = [:]
  }

  private let initiallyActive: Bool?
  private let notificationCenter: NotificationCenter
  private let schedule: Schedule
  private let observePressure: ObservePressure
  private let isAvailable: @MainActor () -> Bool
  private let workspaceEpoch: @MainActor () -> Int?
  private let pendingPermission: @MainActor (PageDescriptor) -> Bool
  private var appActive = false
  private var activeSince: Double = 0
  private var activeTotal: Double = 0
  private var hiddenAt: [String: Double] = [:]
  private var unusedSince: [String: Double] = [:]
  private var lastShown: Set<String> = []
  private var trackedRevision = -1
  private var observedRevision = -1
  private var storeObserver: Int?
  private var pageObserver: UUID?
  private var appObservers: [NSObjectProtocol] = []
  private var cancelTick: (@MainActor () -> Void)?
  private var cancelPressure: (@MainActor () -> Void)?
  private var tickTask: Task<Void, Never>?
  private var pendingCalls: Set<UUID> = []
  private var runID = UUID()
  private var sweepID: UUID?

  private struct Receipt {
    let page: PageDescriptor
    let windowId: String
    let profileId: String
    let downloadRevision: Int
    let engineProfile: String
    let placement: Int
    let workspaceEpoch: Int
  }

  @MainActor
  private final class CallTicket {
    var id: UUID?
    var completed = false
  }

  public init(
    store: Store,
    pages: PageRegistry = .shared,
    policy: TabSleepPolicy.Configuration = .init(),
    profileIdleMs: Double = 600_000,
    clock: @escaping Clock = { ProcessInfo.processInfo.systemUptime * 1_000 },
    launchTime: Double? = nil,
    downloadsClear: @escaping @MainActor (String) async -> Bool = { _ in false },
    initiallyActive: Bool? = nil,
    notificationCenter: NotificationCenter = .default,
    schedule: @escaping Schedule = TabSleepRunner.scheduleTicks,
    observePressure: @escaping ObservePressure = TabSleepRunner.observeSystemPressure,
    isAvailable: @escaping @MainActor () -> Bool = { true },
    workspaceEpoch: @escaping @MainActor () -> Int? = { 0 },
    pendingPermission: @escaping @MainActor (PageDescriptor) -> Bool = { _ in true }
  ) {
    self.store = store
    self.pages = pages
    sleep = TabSleep(store: store)
    self.policy = policy
    self.profileIdleMs = profileIdleMs
    self.clock = clock
    automaticAfter = (launchTime ?? clock()) + 300_000
    self.downloadsClear = downloadsClear
    self.initiallyActive = initiallyActive
    self.notificationCenter = notificationCenter
    self.schedule = schedule
    self.observePressure = observePressure
    self.isAvailable = isAvailable
    self.workspaceEpoch = workspaceEpoch
    self.pendingPermission = pendingPermission
  }

  isolated deinit { stop() }

  public var activeMilliseconds: Double {
    activeTotal + (appActive ? max(0, clock() - activeSince) : 0)
  }

  @discardableResult
  public func start() -> Bool {
    if isRunning { return true }
    guard Self.activeRunner == nil else { return false }
    Self.activeRunner = self
    isRunning = true
    runID = UUID()
    activeTotal = 0
    activeSince = clock()
    appActive = initiallyActive ?? NSApplication.shared.isActive
    memoryPressure = .normal
    lastChromeReasons.removeAll()
    hiddenAt.removeAll()
    unusedSince.removeAll()
    lastShown.removeAll()
    trackedRevision = -1
    let run = runID
    storeObserver = store.subscribe { [weak self] commit in
      guard commit.changes.affectsSleepRanking else { return }
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, self.isCurrent(run) else { return }
          self.track(commit.state, revision: commit.rev)
          self.observedRevision = max(self.observedRevision, commit.rev)
        }
      }
    }
    trackCurrent()
    observedRevision = trackedRevision
    pageObserver = pages.observe { [weak self] event in
      guard let self, isRunning else { return }
      ranking = nil
      switch event {
      case .registered(let descriptor): lastChromeReasons.removeValue(forKey: descriptor.tabID)
      case .retired(let registration): lastChromeReasons.removeValue(forKey: registration.tabID)
      }
      trackCurrent()
    }
    for (name, active) in [(NSApplication.didBecomeActiveNotification, true), (NSApplication.didResignActiveNotification, false)] {
      appObservers.append(notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.setAppActive(active) }
      })
    }
    cancelTick = schedule(30_000) { [weak self] in self?.scheduleSweep() }
    cancelPressure = observePressure { [weak self] pressure in
      guard let self, isRunning else { return }
      let rose = pressure != .normal && pressure != memoryPressure
      setMemoryPressure(pressure)
      if rose { scheduleSweep() }
    }
    return true
  }

  public func stop() {
    guard isRunning else { return }
    isRunning = false
    runID = UUID()
    sweepID = nil
    cancelTick?()
    cancelTick = nil
    cancelPressure?()
    cancelPressure = nil
    tickTask?.cancel()
    tickTask = nil
    if let storeObserver { store.unsubscribe(storeObserver) }
    storeObserver = nil
    if let pageObserver { pages.removeObserver(pageObserver) }
    pageObserver = nil
    for observer in appObservers { notificationCenter.removeObserver(observer) }
    appObservers.removeAll()
    let calls = pendingCalls
    pendingCalls.removeAll()
    for id in calls { pages.cancel(id) }
    if Self.activeRunner === self { Self.activeRunner = nil }
  }

  public func setMemoryPressure(_ pressure: TabSleepPolicy.Pressure) {
    if pressure != memoryPressure { ranking = nil }
    memoryPressure = pressure
  }

  public var launchGraceRemaining: Double { max(0, automaticAfter - clock()) }

  public func sweep() async -> [String] {
    guard launchGraceRemaining == 0, isRunning, Self.activeRunner === self, sweepID == nil else { return [] }
    let sweep = UUID()
    sweepID = sweep
    let run = runID
    defer {
      if sweepID == sweep {
        sweepID = nil
        ranking = nil
      }
    }
    ranking = nil
    let downloads = DownloadCheck()
    var attempted: Set<String> = []
    var slept: [String] = []
    while attempted.count < policy.perSweep, isCurrent(run), !Task.isCancelled {
      let candidates = store.sequence { rankedCandidates() }
      guard let id = candidates.first(where: { !attempted.contains($0) }) else { break }
      attempted.insert(id)
      lastAttempt = id
      if await discard(id, run: run, automatic: true, downloads: downloads) { slept.append(id) }
    }
    return slept
  }

  public func sleepOnRequest(_ id: String, allowed: @escaping @MainActor () -> Bool = { true }) async -> Bool {
    await discard(id, run: runID, automatic: false, downloads: DownloadCheck(), allowed: allowed)
  }

  private func discard(_ id: String, run: UUID, automatic: Bool, downloads: DownloadCheck, allowed: @escaping @MainActor () -> Bool = { true }) async -> Bool {
    @MainActor func refused(_ reason: @autoclosure () -> String) -> Bool {
      #if DEBUG
      if !automatic { Self.probeRefusal = (id, reason()) }
      #endif
      return false
    }
    guard isCurrent(run) else { return refused("runner unavailable") }
    guard let receipt = store.sequence({ receipt(id) }) else {
      return refused(store.sequence {
        guard let page = pages.descriptor(tabID: id) else { return "no descriptor" }
        return keepAliveReason(page, state: store.state) ?? "no workspace receipt"
      })
    }
    let profile = receipt.engineProfile
    if downloads.clear[profile] == nil { downloads.clear[profile] = await downloadsClear(profile) }
    guard downloads.clear[profile] == true else { return refused("downloads") }
    var stage = "Chromium eligibility"
    do {
      let reply = try await request(receipt, .reasonsNotToSleep, run: run, automatic: automatic)
      guard store.sequence({ current(receipt, run: run) && eligibleDescriptor(id) == receipt.page }) else { return refused("page changed after eligibility check") }
      if automatic || reply != nil { lastChromeReasons[id] = reply }
      guard let reasons = reply else { return refused("no Chromium reply") }
      guard reasons.allSatisfy({ $0 == "pinnedTab" }) else { return refused("Chromium \(reasons)") }
      guard receipt.page.documentRevision != nil else { return refused("no document revision") }
      stage = "unsaved work"
      let work = try await request(receipt, .evaluate(EngineCommand.tabSleepWork), run: run, automatic: automatic, timeout: .seconds(2))
      guard work == .bool(false) else { return refused("unsaved work or invalid probe result") }
      guard isCurrent(run), await downloadsClear(profile) else { return refused("runner or downloads changed") }
      let command: PageRequest<PageDiscardOutcome> = .sleepIfEligible(waivingPinned: reasons.contains("pinnedTab"))
      stage = "discard"
      let outcome = try await request(receipt, command, run: run, automatic: automatic, allowed: allowed)
      guard outcome == .discarded else { return refused("engine \(outcome)") }
      let confirmed = store.sequence {
        guard current(receipt, run: run), let page = pages.descriptor(receipt.page.registration) else { return false }
        if page.documentRevision == receipt.page.documentRevision { return true }
        return store.state.live[id]?.discarded == true &&
          receipt.page.documentRevision.map { $0 &+ 1 } == page.documentRevision
      }
      return confirmed || refused("discard returned but page changed")
    } catch {
      return refused("\(stage) request failed (\(type(of: error)))")
    }
  }

  private func receipt(_ id: String) -> Receipt? {
    guard let epoch = workspaceEpoch(), let page = eligibleDescriptor(id), let tab = store.state.tabs[id] else { return nil }
    let profile = store.state.privateSession(tab.profileId) ?? store.state.engineProfile(tab.profileId)
    return Receipt(page: page, windowId: tab.windowId, profileId: tab.profileId,
      downloadRevision: store.downloadRevision(profile), engineProfile: profile,
      placement: store.pagePlacementRevision(id), workspaceEpoch: epoch)
  }

  private func current(_ receipt: Receipt, run: UUID) -> Bool {
    let id = receipt.page.tabID
    let tab = store.state.tabs[id]
    return isCurrent(run) && workspaceEpoch() == receipt.workspaceEpoch && !Task.isCancelled && tab?.windowId == receipt.windowId && tab?.profileId == receipt.profileId &&
      store.pagePlacementRevision(id) == receipt.placement && !store.memory.closingWindows.contains(receipt.windowId) &&
      (store.state.privateSession(receipt.profileId) ?? store.state.engineProfile(receipt.profileId)) == receipt.engineProfile
  }

  private func requestable(_ id: String) -> Bool {
    let state = store.state
    return state.tabs[id] != nil && !shownIDs(state).contains(id) && state.live[id]?.discarded != true
  }

  private func request<Output>(_ receipt: Receipt, _ request: PageRequest<Output>, run: UUID, automatic: Bool,
    timeout: Duration? = nil, allowed: @escaping @MainActor () -> Bool = { true }) async throws -> Output {
    let descriptor = receipt.page
    let value: PageValue = try await withCheckedThrowingContinuation { continuation in
      store.sequence {
        guard allowed(), store.downloadRevision(receipt.engineProfile) == receipt.downloadRevision, current(receipt, run: run),
          requestable(descriptor.tabID), !automatic || automaticCandidate(descriptor.tabID),
          eligibleDescriptor(descriptor.tabID) == descriptor else {
          continuation.resume(throwing: PageRegistryError.cancelled(descriptor.registration))
          return
        }
        let ticket = CallTicket()
        ticket.id = pages.call(descriptor.registration, command: request.command, timeout: timeout) { [weak self] result in
          ticket.completed = true
          if let id = ticket.id { self?.pendingCalls.remove(id) }
          continuation.resume(with: result)
        }
        if !ticket.completed, let id = ticket.id {
          if isCurrent(run), !Task.isCancelled { pendingCalls.insert(id) }
          else { pages.cancel(id) }
        }
      }
    }
    return try request.decode(value)
  }

  private func isCurrent(_ run: UUID) -> Bool {
    isRunning && Self.activeRunner === self && runID == run && isAvailable()
  }

  private func scheduleSweep() {
    guard isRunning, sweepID == nil, store.state.settings["sleepInactiveTabs"]?.bool != false else { return }
    tickTask = Task { @MainActor [weak self] in _ = await self?.sweep() }
  }

  private func setAppActive(_ active: Bool) {
    guard isRunning, appActive != active else { return }
    if appActive { activeTotal += max(0, clock() - activeSince) }
    else { activeSince = clock() }
    appActive = active
  }

  private func trackCurrent() {
    store.sequence { track(store.state, revision: store.rev) }
  }

  private func track(_ state: BrowserState, revision: Int) {
    guard isRunning else { return }
    let shown = shownIDs(state)
    let now = activeMilliseconds
    guard revision >= trackedRevision else {
      for id in shown where hiddenAt[id] != nil && !lastShown.contains(id) { hiddenAt[id] = now }
      return
    }
    trackedRevision = revision
    for id in lastShown where !shown.contains(id) { hiddenAt[id] = now }
    for id in shown { hiddenAt.removeValue(forKey: id) }
    for id in pages.registeredTabIDs where !shown.contains(id) && hiddenAt[id] == nil {
      hiddenAt[id] = now
    }
    hiddenAt = hiddenAt.filter { state.tabs[$0.key] != nil }
    lastChromeReasons = lastChromeReasons.filter { state.tabs[$0.key] != nil }
    lastShown = shown
  }

  public nonisolated static func downloadsAreClear(_ result: [String: Any]) -> Bool {
    guard let rows = result["downloads"] as? [[String: Any]] else { return false }
    return rows.allSatisfy { row in
      switch row["state"] as? String {
      case "finished", "failed", "cancelled": return true
      case "downloading": return row["paused"] as? Bool == true
      default: return false
      }
    }
  }

  public func canFreeze(_ descriptor: PageDescriptor) -> Bool { false }

  public var shownPages: Set<String> { store.sequence { shownIDs(store.state) } }

  private func shownIDs(_ state: BrowserState) -> Set<String> {
    var shown: Set<String> = []
    for window in state.windows.values {
      guard let active = state.activeTabId(window.id) else { continue }
      shown.insert(active)
      if let peek = state.peeks[window.id]?.tabId { shown.insert(peek) }
      if let held = state.tabs[active]?.pageIn, !held.isEmpty { shown.insert(held) }
      shown.formUnion(Splits.splitOf(state, active)?.tabIds ?? [])
    }
    return shown
  }

  private func automaticCandidate(_ id: String) -> Bool {
    _ = rankedCandidates()
    return ranking?.members.contains(id) == true
  }

  private func rankedCandidates() -> [String] {
    let revision = store.sleepRankingRevision
    guard observedRevision >= revision, store.deliveryCursor().delivered >= revision else {
      ranking = nil
      return []
    }
    if let ranking, ranking.revision == revision { return ranking.ids }
    ranking = nil
    let state = store.state
    guard state.settings["sleepInactiveTabs"]?.bool != false else { return [] }
    track(state, revision: store.rev)
    let now = activeMilliseconds
    let unused = TabSleepPolicy.unusedProfiles(profileIds: state.profiles.keys,
      shownProfileIds: Set(state.windows.values.map(\.profileId)), unusedSince: unusedSince, now: now, idleMs: profileIdleMs)
    unusedSince = unused.unusedSince
    let descriptors = pages.descriptors
    var keepAlive: [String: String] = [:]
    for descriptor in descriptors {
      if let reason = keepAliveReason(descriptor, state: state) { keepAlive[descriptor.tabID] = reason }
    }
    let ids = TabSleepPolicy.candidates(
      tabs: state.tabs.values.map { .init(id: $0.id, url: $0.url, profileId: $0.profileId, lastActiveAt: $0.lastActiveAt) },
      shownIds: shownIDs(state), discardedIds: Set(state.live.compactMap { $0.value.discarded ? $0.key : nil }),
      loadedIds: descriptors.map(\.tabID), hiddenAt: hiddenAt, now: now, pressure: memoryPressure,
      unusedProfileIds: Set(unused.eligibleIds), policy: policy, keepAliveReasons: keepAlive)
    let start = lastAttempt.flatMap { ids.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
    let ordered = Array(ids[start...] + ids[..<start])
    ranking = (revision, ordered, Set(ids))
    return ordered
  }

  private func eligibleDescriptor(_ id: String) -> PageDescriptor? {
    guard let descriptor = pages.descriptor(tabID: id),
      keepAliveReason(descriptor, state: store.state) == nil else { return nil }
    return descriptor
  }

  private func keepAliveReason(_ descriptor: PageDescriptor, state: BrowserState) -> String? {
    let id = descriptor.tabID
    guard state.tabs[id].map({ !store.memory.closingWindows.contains($0.windowId) }) == true else { return "closing" }
    guard descriptor.protectionKnown else { return "awaiting runtime page facts" }
    if let reason = sleep.solaraReasonNotToSleep(id) { return reason }
    if Splits.splitOf(state, id) != nil { return "in a split" }
    guard descriptor.engine == .chromium, let tab = state.tabs[id], let live = state.live[id] else { return "no page" }
    if live.discarded { return "discarded" }
    if live.playingAudio { return "playing audio" }
    if live.isLoading { return "loading" }
    if let reason = CaptureSleepProtection.reason?(id) { return reason }
    if pendingPermission(descriptor) { return "asking for permission" }
    guard let facts = store.pageFacts(id), facts.generation == descriptor.sessionGeneration, facts.ready != nil else { return "awaiting page facts" }
    if let runtime = descriptor.runtimeState {
      if runtime.anyPlaying { return "media" }
      if runtime.capturing { return "capturing" }
      if runtime.fullscreen { return "fullscreen" }
      if runtime.crashed { return "crashed" }
      if runtime.unresponsive { return "unresponsive" }
      if runtime.newTabShown { return "kept for Forward" }
    } else {
      guard let feed = facts.keepAlive, feed.handled >= max(facts.latchedThrough, facts.newestEventSeq) else { return "awaiting page facts" }
      if feed.keep.capturing { return "capturing" }
      if feed.keep.newTabShown { return "kept for Forward" }
      if feed.keep.pip { return "picture in picture" }
      if feed.keep.displayRequest { return "choosing a screen to share" }
      if feed.keep.media == .playing || (tab.pinned && feed.keep.media == .present) { return "media" }
    }
    if let reason = NowPlayingStore.shared.protectionReason(tabId: id, pinned: tab.pinned) { return reason }
    return nil
  }

  public static func scheduleTicks(_ intervalMs: Double, _ tick: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
    let interval = max(intervalMs / 1_000, 0.001)
    let now = Date().timeIntervalSinceReferenceDate
    let firstOnSharedGrid = Date(timeIntervalSinceReferenceDate: (floor(now / interval) + 1) * interval)
    let timer = Timer(fire: firstOnSharedGrid, interval: interval, repeats: true) { _ in MainActor.assumeIsolated { tick() } }
    timer.tolerance = interval / 10
    RunLoop.main.add(timer, forMode: .common)
    return { timer.invalidate() }
  }

  public static func observeSystemPressure(_ receive: @escaping @MainActor (TabSleepPolicy.Pressure) -> Void) -> @MainActor () -> Void {
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
    source.setEventHandler {
      MainActor.assumeIsolated {
        let flags = source.data
        receive(flags.contains(.critical) ? .critical : flags.contains(.warning) ? .warning : .normal)
      }
    }
    source.resume()
    return {
      source.setEventHandler(handler: nil)
      source.cancel()
    }
  }
}


@MainActor
public final class TabFreezeTracker {
  private let pages: PageRegistry
  private var frozen: Set<PageRegistration> = []
  private var thawing: Set<PageRegistration> = []

  public init(pages: PageRegistry) {
    self.pages = pages
  }

  public func freeze(_ registration: PageRegistration) {
    guard frozen.insert(registration).inserted else { return }
    pages.call(registration, command: .setFrozen(true)) { [self] result in
      if case .failure(.retired) = result { retired(registration) }
    }
  }

  public func retired(_ registration: PageRegistration) {
    frozen.remove(registration)
    thawing.remove(registration)
  }

  public func thaw(shown: Set<String>? = nil) {
    for registration in frozen where shown?.contains(registration.tabID) != false {
      guard thawing.insert(registration).inserted else { continue }
      pages.call(registration, command: .setFrozen(false)) { [self] result in
        thawing.remove(registration)
        switch result {
        case .success, .failure(.retired): retired(registration)
        case .failure: break
        }
      }
    }
  }
}
