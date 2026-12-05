import AppKit
import CoreGraphics
import Foundation
import SolaraCore
import SolaraModel
import SolaraStore
import SolaraUI

@MainActor
final class NativeProfileWarmup {
  static let shared = NativeProfileWarmup()

  private struct Shown: Equatable, Sendable {
    var windows: [String: String] = [:]
    var profiles: Set<String> = []
  }

  private final class ShownFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Shown?
    private var versions: (UInt64, UInt64)?

    func changed(_ state: BrowserState) -> Shown? {
      let versions = (state.windows.version, state.profiles.version)
      return lock.withLock {
        if let seen = self.versions, seen == versions { return nil }
        self.versions = versions
        var shown = Shown()
        for window in state.windows.values where !window.incognito { shown.windows[window.id] = window.profileId }
        shown.profiles = Set(state.profiles.keys)
        guard shown != last else { return nil }
        last = shown
        return shown
      }
    }
  }

  private var isCurrent: OwnedStoreStartup.IsCurrent?
  private var store: Store?
  private var storeObserver: Int?
  private var started: Bool { isCurrent?() == true }
  private var quitting = false
  private var history = ProfileWarmHistory()
  private var historyURL: URL?
  private var windows: [String: String]?
  private var schedule = IdleWarmSchedule(startedAt: ProcessInfo.processInfo.systemUptime)
  private var debounce = ProfileIntentDebounce()
  private var pendingHover: DispatchWorkItem?
  private var idleCheck: DispatchWorkItem?
  private var loading = Set<String>()
  private var observers: [NSObjectProtocol] = []
  private(set) var warmed: [[String: Any]] = []

  private init() {}

  static var enabled: Bool {
    !["0", "off", "false"].contains(ProcessInfo.processInfo.environment["SOLARA_PROFILE_WARMUP"] ?? "")
  }

  func start(store: Store, isCurrent: @escaping OwnedStoreStartup.IsCurrent) {
    guard Self.enabled else { return }
    self.store = store
    self.isCurrent = isCurrent
    schedule = IdleWarmSchedule(startedAt: ProcessInfo.processInfo.systemUptime)
    historyURL = ProfileWarmup.historyURL(
      environment: ProcessInfo.processInfo.environment,
      applicationSupport: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
      bundleId: Bundle.main.bundleIdentifier)
    history = loadHistory()
    let feed = ShownFeed()
    if let shown = feed.changed(store.state) { observe(shown) }
    storeObserver = store.subscribe { commit in
      guard let shown = feed.changed(commit.state) else { return }
      DispatchQueue.main.async { [weak self] in
        if isCurrent() { self?.observe(shown) }
      }
    }
    for (name, quitting) in [("SolaraWillQuit", true), ("SolaraCoreQuitCancelled", false)] {
      observers.append(NotificationCenter.default.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { if isCurrent() { NativeProfileWarmup.shared.quitting = quitting } }
      })
    }
    checkIdle()
  }

  func stop() {
    if let storeObserver { store?.unsubscribe(storeObserver) }
    storeObserver = nil
    store = nil
    isCurrent = nil
    quitting = false
    windows = nil
    debounce = ProfileIntentDebounce()
    pendingHover?.cancel()
    pendingHover = nil
    idleCheck?.cancel()
    idleCheck = nil
    loading.removeAll()
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers.removeAll()
  }

  private func observe(_ shown: Shown) {
    var changed = false
    if let windows {
      for (id, profileId) in shown.windows where windows[id] != nil && windows[id] != profileId {
        changed = history.switched(to: profileId) || changed
      }
    }
    windows = shown.windows
    changed = history.keepOnly(shown.profiles) || changed
    if changed { saveHistory() }
  }

  func hover(_ profileId: String?, source: String) {
    guard let isCurrent, isCurrent() else { return }
    let now = ProcessInfo.processInfo.systemUptime
    let change = debounce.hover(profileId, now: now)
    if change == .keep { return }
    pendingHover?.cancel()
    pendingHover = nil
    guard case .schedule(let due) = change else { return }
    let work = DispatchWorkItem {
      MainActor.assumeIsolated {
        guard isCurrent() else { return }
        let warmup = NativeProfileWarmup.shared
        warmup.pendingHover = nil
        if let id = warmup.debounce.fire(now: ProcessInfo.processInfo.systemUptime) { warmup.warm(id, source: source) }
      }
    }
    pendingHover = work
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due - now), execute: work)
  }

  func warm(_ profileId: String, source: String) {
    guard started, !quitting, SolaraCoreHost.isStarted, let state = NativeStoreHandle.store?.state,
      !Ids.isIncognitoProfile(profileId), state.profiles[profileId] != nil else { return }
    warmEngine(state.engineProfile(profileId), source: source)
  }

  private func warmEngine(_ engine: String, source: String) {
    guard let isCurrent, isCurrent(), !loading.contains(engine), !SolaraCoreHost.isProfileLoaded(engine) else { return }
    loading.insert(engine)
    let startedAt = ProcessInfo.processInfo.systemUptime
    warmed.append(["engine": engine, "source": source, "at": startedAt])
    if warmed.count > 32 { warmed.removeFirst(warmed.count - 32) }
    SolaraCoreHost.ensureProfile(engine) { ok in
      MainActor.assumeIsolated {
        guard isCurrent() else { return }
        let warmup = NativeProfileWarmup.shared
        warmup.loading.remove(engine)
        if !ok { NSLog("[profiles] warm-up of %@ (%@) did not load", engine, source) }
      }
    }
  }

  private func checkIdle() {
    idleCheck?.cancel()
    idleCheck = nil
    guard let store, let isCurrent, isCurrent(), !quitting else { return }
    let state = store.state
    let shownEngines = Set(state.windows.values.map { state.engineProfile($0.incognito ? $0.originalProfileId ?? Ids.incognitoOriginal($0.profileId) : $0.profileId) })
    let settled = SolaraCoreHost.isStarted && shownEngines.allSatisfy { SolaraCoreHost.isProfileLoaded($0) }
    switch schedule.check(now: ProcessInfo.processInfo.systemUptime, inputIdleSeconds: Self.inputIdleSeconds, launchSettled: settled) {
    case nil: return
    case .wait(let seconds):
      let work = DispatchWorkItem {
        MainActor.assumeIsolated { if isCurrent() { NativeProfileWarmup.shared.checkIdle() } }
      }
      idleCheck = work
      DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    case .warm:
      var engines: [String: String] = [:]
      for id in state.profiles.keys where !Ids.isIncognitoProfile(id) { engines[id] = state.engineProfile(id) }
      guard let engine = ProfileWarmup.idleTarget(
        recent: history.recent, engines: engines, shownEngines: shownEngines,
        loadAll: state.settings.loadAllProfilesAtLaunch, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled) else { return }
      warmEngine(engine, source: "idle")
    }
  }

  private static var inputIdleSeconds: Double {
    guard NSRunningApplication.current.isActive else { return 3600 }
    return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!)
  }

  private func loadHistory() -> ProfileWarmHistory {
    guard let historyURL, let data = try? Data(contentsOf: historyURL) else { return ProfileWarmHistory() }
    return (try? JSONDecoder().decode(ProfileWarmHistory.self, from: data)) ?? ProfileWarmHistory()
  }

  private func saveHistory() {
    guard let historyURL, let data = try? JSONEncoder().encode(history) else { return }
    try? data.write(to: historyURL, options: .atomic)
  }

  #if DEBUG
  func dev(_ action: String) -> String {
    let info: [String: Any] = [
      "enabled": Self.enabled, "started": started, "recent": history.recent, "idleDone": schedule.done,
      "startedAt": schedule.startedAt, "now": ProcessInfo.processInfo.systemUptime, "warmed": warmed, "loading": Array(loading), "hoverPending": debounce.pending ?? NSNull(),
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: info) else { return "null" }
    return String(decoding: data, as: UTF8.self)
  }
  #endif
}

@MainActor
final class WorkspaceProfileLoading {
  private let store: Store
  private let isCurrent: OwnedStoreStartup.IsCurrent
  private var observer: Int?
  private var previous: BrowserState?
  private var pending = Set<String>()
  private var failed = Set<String>()
  private var scheduled = false
  private var launchAccepted = false
  private var live = Set<String>()
  private var loaded = Set<String>()
  private var profileObserver: NSObjectProtocol?

  init(store: Store, isCurrent: @escaping OwnedStoreStartup.IsCurrent) {
    self.store = store
    self.isCurrent = isCurrent
  }

  func start() {
    profileObserver = NotificationCenter.default.addObserver(forName: SolaraCoreHost.profileDidLoad, object: nil, queue: .main) { [weak self] note in
      let engine = note.userInfo?["profile"] as? String
      MainActor.assumeIsolated {
        guard let self, self.isCurrent(), let engine, self.live.contains(engine) else { return }
        self.loaded.insert(engine)
      }
    }
    observer = store.subscribe { [weak self] commit in
      let changes = commit.changes
      guard !changes.tabs.isEmpty || !changes.windows.isEmpty || !changes.profiles.isEmpty ||
        changes.settingsChanged.contains("loadAllProfilesAtLaunch") ||
        changes.settingsRemoved.contains("loadAllProfilesAtLaunch") else { return }
      DispatchQueue.main.async { self?.schedule() }
    }
    schedule()
  }

  func acceptLaunch() {
    guard isCurrent(), !launchAccepted else { return }
    launchAccepted = true
    schedule()
  }

  func stop() {
    if let observer { store.unsubscribe(observer) }
    observer = nil
    if let profileObserver { NotificationCenter.default.removeObserver(profileObserver) }
    profileObserver = nil
  }

  private func schedule() {
    guard !scheduled, isCurrent() else { return }
    scheduled = true
    DispatchQueue.main.async { [weak self] in self?.request() }
  }

  private func request() {
    scheduled = false
    guard isCurrent() else { return }
    let state = store.state
    let before = previous
    previous = state
    if state.profiles.version != before?.profiles.version {
      live = Set(state.profiles.keys.filter { !Ids.isIncognitoProfile($0) }.map(state.engineProfile))
      loaded = live.intersection(SolaraCoreHost.loadedProfileNames)
    }
    guard !live.isSubset(of: loaded.union(pending)) else { return }
    if state.windows.version != before?.windows.version || state.profiles.version != before?.profiles.version {
      failed.removeAll()
    }
    let pages = store.profilePageTargets(state, previous: before)
    for engine in state.profileLaunchTargets(allowEager: launchAccepted) + pages.sorted() {
      guard !loaded.contains(engine), !pending.contains(engine), !failed.contains(engine) || pages.contains(engine) else { continue }
      if SolaraCoreHost.isProfileLoaded(engine) {
        loaded.insert(engine)
        continue
      }
      pending.insert(engine)
      SolaraCoreHost.ensureProfile(engine) { [weak self] loaded in
        MainActor.assumeIsolated {
          guard let self, self.isCurrent() else { return }
          self.pending.remove(engine)
          if loaded {
            if self.live.contains(engine) { self.loaded.insert(engine) }
          } else {
            self.failed.insert(engine)
          }
        }
      }
    }
  }
}
