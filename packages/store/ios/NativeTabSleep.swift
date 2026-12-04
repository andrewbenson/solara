import AppKit
import Synchronization
import SolaraCore
internal import SolaraModel
internal import SolaraStore
internal import SolaraUI

@MainActor
final class NativeTabSleep {
  private let store: Store
  private let runner: TabSleepRunner
  private let batterySaver: NativeBatterySaver
  private var lifecycle: Int?
  private var settingsObserver: Int?
  private var feedObserver: NSObjectProtocol?
  private var stopped = false
  private var loadedProfiles = Set<String>()
  private var cancelProfileRelease: (@MainActor () -> Void)?
  private var configured: (sleeps: Bool, minutes: Int)?
  private nonisolated let running = Mutex(false)
  nonisolated static let runningChanged = Notification.Name("SolaraNativeTabSleepRunningChanged")

  var isRunning: Bool { runner.isRunning }

  nonisolated var runningNow: Bool { running.withLock { $0 } }

  func useNativeBatterySaver(chrome: Bool) -> Bool {
    LaunchSwitches.shared.isOn(.nativeTabSleep) && batterySaver.start(chrome: chrome)
  }

  func sleepOnRequest(_ id: String) async -> Bool? {
    guard runner.isRunning else { return nil }
    return await runner.sleepOnRequest(id)
  }

  func sweepNow() async -> [String] { await runner.sweep() }

  func setPressure(_ pressure: TabSleepPolicy.Pressure) { runner.setMemoryPressure(pressure) }

  init(store: Store) {
    self.store = store
    runner = TabSleepRunner(store: store,
      isAvailable: { NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen && NativeStoreHandle.store === store },
      workspaceEpoch: { TabSleepPermissionFeed.workspaceEpoch() }, pendingPermission: TabSleepPermissionFeed.protects)
    batterySaver = NativeBatterySaver(store: store, runner: runner)
    PageIssuer.lifecycleObservers.append { [weak self] issuer, binding, event, _ in
      guard let self, !self.stopped, issuer.store === self.store, event == "onReady",
        !binding.profile.isEmpty, !Ids.isIncognitoProfile(binding.profile) else { return }
      self.loadedProfiles.insert(binding.profile)
    }
    lifecycle = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.reconcile() }
    feedObserver = NotificationCenter.default.addObserver(forName: TabSleepPermissionFeed.changed, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.reconcile() }
    }
    settingsObserver = store.subscribe { [weak self] commit in
      let settings = commit.state.settings
      let wanted = (sleeps: settings["sleepInactiveTabs"]?.bool != false, minutes: KeepAwakeSites.sleepAfterMinutes(settings["sleepTabsAfterMinutes"]))
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, !self.stopped, self.configured?.sleeps != wanted.sleeps || self.configured?.minutes != wanted.minutes else { return }
          self.reconcile()
        }
      }
    }
  }

  private func reconcile() {
    guard !stopped else { return }
    let ownsStore = NativeStoreHandle.ownsWorkspace && NativeStoreHandle.store === store
    if ownsStore {
      if cancelProfileRelease == nil {
        cancelProfileRelease = TabSleepRunner.scheduleTicks(30_000) { [weak self] in self?.releaseUnusedProfiles() }
      }
    } else {
      cancelProfileRelease?()
      cancelProfileRelease = nil
      loadedProfiles.removeAll()
    }
    let settings = store.state.settings
    let sleeps = settings["sleepInactiveTabs"]?.bool != false
    let minutes = KeepAwakeSites.sleepAfterMinutes(settings["sleepTabsAfterMinutes"])
    configured = (sleeps, minutes)
    runner.policy = TabSleepPolicy.Configuration(idleMs: Double(minutes) * 60_000)
    let wanted = sleeps && LaunchSwitches.shared.isOn(.nativeTabSleep) && !NativeStore.safeMode && NativeStoreHandle.ownsWorkspace && TabSleepPermissionFeed.servesPages
    guard wanted, !NativeStoreHandle.frozen, NativeStoreHandle.store === store else {
      runner.stop()
      publishRunning(startPending: wanted && NativeStoreHandle.resolve == nil)
      return
    }
    let wasRunning = running.withLock { value in
      defer { value = true }
      return value
    }
    runner.start()
    if !wasRunning, runner.isRunning { NotificationCenter.default.post(name: Self.runningChanged, object: nil, userInfo: ["running": true]) }
    publishRunning()
  }

  private func releaseUnusedProfiles() {
    guard !loadedProfiles.isEmpty, !NativeStoreHandle.frozen, NativeStoreHandle.ownsWorkspace,
      NativeStoreHandle.store === store else { return }
    let inUse = store.sequence {
      let state = store.state
      let profiles = state.windows.values.map { state.engineProfile($0.profileId) }
      let pageProfiles = PageRegistry.shared.descriptors.compactMap { descriptor in
        state.tabs[descriptor.tabID].map { state.engineProfile($0.profileId) }
      }
      return Set(profiles + pageProfiles)
    }
    let unused = loadedProfiles.subtracting(inUse)
    loadedProfiles.subtract(unused)
    for profile in unused { SolaraCoreHost.releaseProfile(profile) }
  }

  private func publishRunning(startPending: Bool = false) {
    let runner = runner
    if runner.isRunning {
      HeavyTabs.sleep = { (id: String) async -> Bool in await runner.sleepOnRequest(id) }
    } else {
      HeavyTabs.sleep = nil
    }
    let now = runner.isRunning || startPending
    let changed = running.withLock { value in
      defer { value = now }
      return value != now
    }
    if changed { NotificationCenter.default.post(name: Self.runningChanged, object: nil, userInfo: ["running": now]) }
  }

  nonisolated func stop() {
    if Thread.isMainThread { MainActor.assumeIsolated { stopOnMain() } }
    else { DispatchQueue.main.sync { MainActor.assumeIsolated { stopOnMain() } } }
  }

  private func stopOnMain() {
    stopped = true
    batterySaver.stop()
    cancelProfileRelease?()
    cancelProfileRelease = nil
    loadedProfiles.removeAll()
    runner.stop()
    publishRunning()
    if let lifecycle { NativeStoreHandle.unsubscribeLifecycle(lifecycle) }
    lifecycle = nil
    if let settingsObserver { store.unsubscribe(settingsObserver) }
    settingsObserver = nil
    if let feedObserver { NotificationCenter.default.removeObserver(feedObserver) }
    feedObserver = nil
  }
}


@MainActor
private final class NativeBatterySaver {
  private let store: Store
  private let runner: TabSleepRunner
  private let pages = PageRegistry.shared
  private var chrome: Bool?
  private var chromeOwns = false
  private var enabled: Bool?
  private var lowBatteryHeld = false
  private var setting: String?
  private var negotiating = false
  private var appliedMode: String?
  private var revision = 0
  private var sweeping = false
  private var activeTotal: Double = 0
  private var activeSince: Double?
  private var hiddenAt: [PageRegistration: Double] = [:]
  private var streak: [PageRegistration: Int] = [:]
  private let freezes = TabFreezeTracker(pages: .shared)
  private var stopTimer: (() -> Void)?
  private var listener: Int?
  private var observers: [NSObjectProtocol] = []
  private var pageObserver: UUID?

  init(store: Store, runner: TabSleepRunner) {
    self.store = store
    self.runner = runner
  }

  private var current: Bool {
    chrome != nil && NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen && NativeStoreHandle.store === store
  }

  private var activeClock: Double {
    activeTotal + (activeSince.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0)
  }

  func start(chrome: Bool) -> Bool {
    guard NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen,
      NativeStoreHandle.store === store, !NativeStore.safeMode else { return false }
    if self.chrome != nil {
      self.chrome = chrome
      reconcile()
      return true
    }
    self.chrome = chrome
    SolaraPowerState.start()
    SolaraCoreEventTaps.observers.append { [weak self] name, _ in
      if name == "systemState" { self?.reconcile() }
    }
    activeSince = NSApp?.isActive == true ? ProcessInfo.processInfo.systemUptime : nil
    for (name, active) in [(NSApplication.didBecomeActiveNotification, true), (NSApplication.didResignActiveNotification, false)] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.setActive(active) }
      })
    }
    listener = store.subscribe { [weak self] commit in
      guard commit.changes.settingsChanged.contains("batterySaverWhen") || commit.changes.settingsRemoved.contains("batterySaverWhen") ||
        !commit.changes.windows.isEmpty || !commit.changes.splits.isEmpty || !commit.changes.peeks.isEmpty else { return }
      Task { @MainActor in
        self?.reconcile()
        self?.track()
      }
    }
    pageObserver = pages.observe { [weak self] event in
      if case .retired(let registration) = event { self?.freezes.retired(registration) }
      self?.track()
    }
    stopTimer = TabSleepRunner.scheduleTicks(30_000) { [weak self] in self?.sweep() }
    reconcile()
    track()
    return true
  }

  func stop() {
    chrome = nil
    revision += 1
    if let listener { store.unsubscribe(listener) }
    listener = nil
    if let pageObserver { pages.removeObserver(pageObserver) }
    pageObserver = nil
    observers.forEach(NotificationCenter.default.removeObserver)
    observers.removeAll()
    stopTimer?()
    stopTimer = nil
    thaw()
  }

  private func setActive(_ active: Bool) {
    if active {
      if activeSince == nil { activeSince = ProcessInfo.processInfo.systemUptime }
    } else if activeSince != nil {
      activeTotal = activeClock
      activeSince = nil
    }
  }

  private func reconcile() {
    guard current else { return }
    let sys = SolaraPowerState.snapshot
    let next = store.state.settings.string("batterySaverWhen") ?? "lowBattery"
    if next != setting {
      setting = next
      lowBatteryHeld = false
    }
    let battery = sys["onBattery"] as? Bool == true
    let level = (sys["batteryLevel"] as? Double).map { ($0 * 100).rounded() }
    lowBatteryHeld = next == "lowBattery" && battery && (lowBatteryHeld || level.map { $0 <= 20 } == true)
    let wanted = next != "never" && (sys["lowPowerMode"] as? Bool == true || (battery && next == "unplugged") || lowBatteryHeld)
    if enabled != wanted {
      enabled = wanted
      revision += 1
      if !wanted { thaw() }
    }
    negotiate()
  }

  private func negotiate() {
    guard current, !negotiating, let chrome, let enabled else { return }
    let mode = chrome ? (enabled ? "on" : "off") : "default"
    guard mode != appliedMode else { return }
    negotiating = true
    SolaraCoreEngineBridge.call("ac_battery_saver", profile: "", args: JSONValue.object(["mode": .string(mode)]).text()) { [weak self] raw in
      let state = (try? JSONValue.parse(raw))?["state"]?.int
      Task { @MainActor in
        guard let self, self.current else { return }
        self.negotiating = false
        self.appliedMode = mode
        self.chromeOwns = mode != "default" && state == (mode == "on" ? 3 : 0)
        if self.chromeOwns { self.thaw() }
        self.negotiate()
      }
    }
  }

  private func track() {
    guard current else { return }
    let shown = runner.shownPages
    let hidden = Set(pages.descriptors.filter { !shown.contains($0.tabID) }.map(\.registration))
    hiddenAt = hiddenAt.filter { hidden.contains($0.key) }
    streak = streak.filter { hidden.contains($0.key) }
    freezes.thaw(shown: enabled == true && !chromeOwns ? shown : nil)
    for page in hidden where hiddenAt[page] == nil { hiddenAt[page] = activeClock }
  }

  private func thaw() {
    freezes.thaw()
    streak.removeAll()
  }

  private func sweep() {
    guard current, enabled == true, !chromeOwns, !negotiating, !sweeping else { return }
    sweeping = true
    let stamp = revision
    guard let epoch = TabSleepPermissionFeed.workspaceEpoch() else { sweeping = false; return }
    track()
    SolaraCoreServices.tasks { _ in }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
      guard let self, self.current, self.revision == stamp, TabSleepPermissionFeed.workspaceEpoch() == epoch,
        self.enabled == true, !self.chromeOwns else {
        self?.sweeping = false
        return
      }
      SolaraCoreServices.tasks { [weak self] tasks in
        let rows = (tasks as? [[String: Any]] ?? []).compactMap { row -> (Double, [Int])? in
          guard let cpu = row["cpu"] as? Double, cpu >= 0, let ids = row["browserIds"] as? [Int] else { return nil }
          return (cpu, ids)
        }
        Task { @MainActor in
          guard TabSleepPermissionFeed.workspaceEpoch() == epoch else { self?.sweeping = false; return }
          self?.finishSweep(rows, revision: stamp)
        }
      }
    }
  }

  private func finishSweep(_ tasks: [(Double, [Int])], revision stamp: Int) {
    sweeping = false
    guard current, revision == stamp, enabled == true, !chromeOwns, !negotiating else { return }
    let descriptors = pages.descriptors
    let shown = runner.shownPages
    let shownBrowsers = Set(descriptors.filter { shown.contains($0.tabID) }.compactMap { $0.ready?.browserId })
    var cpu: [Int: Double] = [:]
    for (load, ids) in tasks where shownBrowsers.isDisjoint(with: ids) {
      for id in ids { cpu[id] = max(cpu[id] ?? 0, load) }
    }
    let now = activeClock
    for page in descriptors {
      guard !shown.contains(page.tabID), let browser = page.ready?.browserId else { continue }
      let registration = page.registration
      streak[registration] = (cpu[browser] ?? 0) >= 10 ? (streak[registration] ?? 0) + 1 : 0
      guard (streak[registration] ?? 0) >= 2, now - (hiddenAt[registration] ?? now) >= 60,
        runner.canFreeze(page) else { continue }
      freezes.freeze(registration)
    }
  }
}
