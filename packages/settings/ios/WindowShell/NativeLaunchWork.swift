import AppKit
import SolaraCore
import SolaraShell
import SolaraStore
import SolaraStoreAdapter
import SolaraSyncAdapter
import SolaraUI
import SolaraModel

#if SOLARA_PROBES
struct NativeLaunchWorkOptions: Sendable {
  let id: String?
  let windowId: String?
  let chunks: Int?
  let milliseconds: Double?
  let holdMs: Double?
  let priority: Int?
  let deadlineMs: Double?

  init(_ values: [String: Any]) {
    id = values["id"] as? String
    windowId = values["windowId"] as? String
    chunks = values["chunks"] as? Int
    milliseconds = values["milliseconds"] as? Double
    holdMs = values["holdMs"] as? Double
    priority = values["priority"] as? Int
    deadlineMs = values["deadlineMs"] as? Double
  }
}
#endif

@MainActor
public enum NativeLaunchScheduler {
  private static let startup = OwnedStoreStartup()
  private static var installed = false
  #if !SOLARA_NATIVE_ONLY
  private static var generation: UInt64 = 1 << 63
  private static var legacy: [String: NativeLaunchReadiness] = [:]
  #endif

  public static func prepareApplicationURLs() {
    NativeWorkspaceCommands.installApplicationURLs()
  }

  public static func install() {
    guard !installed else { return }
    installed = true
    PageIssuer.routeRendererActivation = { issuer, binding, allowsRetained in
      guard let epoch = WindowHost.workspaceActivationEpoch else { return }
      let ownership = NativeStoreHandle.ownershipGeneration
      issuer.activateFromRenderer(binding, allowsRetained: allowsRetained,
        pooledWindow: { [weak binding] in binding.flatMap { TabPoolHost.shared.placedWindow(for: $0, allowKeeper: true) } },
        allowed: { [weak issuer] in
          guard let issuer else { return false }
          return WorkspaceWrites.store === issuer.store && PageIssuer.shared === issuer &&
            NativeStoreHandle.ownershipGeneration == ownership && WindowHost.workspaceActivationEpoch == epoch
        }, focusWindow: ShellScripting.showWindow)
    }
    PageIssuer.loadProgressChanged = { issuer, binding in
      guard WorkspaceWrites.store === issuer.store, PageIssuer.shared === issuer else { return }
      NativeToolbarPresenter.refreshLoadProgress(binding.tabId)
      NativePeek.progressChanged(tabId: binding.tabId, store: issuer.store)
    }
    NativeLaunchWork.install()
    NativeSettingsWindow.install()
    PairingAdapter.install()
    NativeLegacyHistoryMigration.start()
    NativeBookmarkLaunch.select()
    let integration = NativeAppIntegration.shared
    NativeLittleSolara.startWindowLifecycle()
    NativeWorkspaceCommands.installApplicationURLs()
    WindowHost.createOnReopen = { NativeWorkspaceWindows.reopen() }
    ShellLiveNotifications.receiveResponses { action, tabId, windowId in
      NativeAppStartup.shared.notification(action: action, tabId: tabId, windowId: windowId)
    }
    NativeAppIntegration.startNotificationTransport()
    startup.install { store, isCurrent in
      var cleanup: UUID? = nil
      if !SolaraCoreHost.safeMode, !store.config.safeMode {
        NativeLaunchFavicons.start()
        DispatchQueue.main.async {
          guard isCurrent() else { return }
          NativeDownloadReceiver.cleanRestoredStaging(store: store, isCurrent: isCurrent)
        }
        cleanup = NativeLaunchWork.afterFirstWindow("native.legacyFavicons") {
          guard isCurrent() else { return }
          removeLegacyFavicons(store: store)
        }
      }
      let profiles = WorkspaceProfileLoading(store: store, isCurrent: isCurrent)
      profiles.start()
      let warmup = NativeProfileWarmup.shared
      warmup.start(store: store, isCurrent: isCurrent)
      integration.start(store: store, isCurrent: isCurrent)
      NativeCliControl.shared.bind(store: store, isCurrent: isCurrent)
      let history = NativeLaunchWork.afterFirstWindow("native.historyCatalog") {
        Task { @MainActor in
          guard isCurrent() else { return }
          let state = store.state
          let engines = state.profiles.keys.filter { !Ids.isIncognitoProfile($0) }.map(state.engineProfile)
          await NativeHistoryCatalog.start(engineProfiles: engines)
        }
      }
      DispatchQueue.main.async {
        guard isCurrent() else { return }
        #if DEBUG
        guard !NativeStore.refusesWorkspaceStartupForTesting else { return }
        #endif
        profiles.acceptLaunch()
        let environment = ProcessInfo.processInfo.environment
        let switches = DocumentStore.read("switches-cache.json").map { Data($0.utf8) }
        NativeWorkspaceWindows.start(focusedFirst: EarlyLaunchTabProvider.resolve(
          environment: environment["SOLARA_SWITCHES"], cache: switches, name: "focusedWindowFirst"))
        if !store.config.safeMode, !SolaraCoreHost.safeMode { NativeLiveEngine.shared.start() }
        Task { @MainActor in
          if !store.config.safeMode { await SyncModule.prepareOnboardingPairing() }
          guard isCurrent() else { return }
          NativeAppStartup.shared.start(safeMode: store.config.safeMode)
          NativeAppStartup.shared.scheduleFirstWindow(isCurrent: isCurrent)
        }
      }
      if !SolaraCoreHost.safeMode {
        DispatchQueue.main.async {
          guard isCurrent() else { return }
          let state = store.state
          if state.tabs.keys.contains(where: { store.pageEngine($0, in: state) == "webkit" }) {
            WebKitStartup.prepareContentBlocker()
          }
        }
      }
      return {
        if let cleanup { NativeLaunchWork.cancel(cleanup) }
        NativeLaunchWork.cancel(history)
        profiles.stop()
        warmup.stop()
        integration.stop()
        NativeCliControl.shared.unbind()
        NativeAppStartup.shared.reset()
      }
    }
    #if !SOLARA_NATIVE_ONLY
    WindowHost.prepareContent = { id, root, committed in
      generation += 1
      legacy[id]?.stop()
      let readiness = NativeLaunchReadiness(windowId: id, generation: generation, shell: root, root: root)
      readiness.coherent = { [weak root] in root.map { !$0.bounds.isEmpty } ?? false }
      readiness.guestsReady = { true }
      readiness.revision = { NativeStoreHandle.store?.rev ?? -1 }
      readiness.onStop = { [weak readiness] in
        if legacy[id] === readiness { legacy[id] = nil }
      }
      legacy[id] = readiness
      readiness.attach(committed)
      return true
    }
    #endif
    NativeWindowShell.install()
    NativeLaunchSetup.install()
  }

  public static func saveLaunchLook(_ store: Store) async {
    let seed = await NativeLaunchFavicons.saved.value
    guard !Task.isCancelled, NativeStoreHandle.store === store, NativeStoreHandle.ownsWorkspace,
      !NativeStoreHandle.frozen, !store.config.safeMode, !SolaraCoreHost.safeMode else { return }
    let state = store.displayState
    let text = LaunchPageTheme.document(state: state, seed: seed) { tabs in
      NativeHistoryCatalog.cachedFaviconURIs(tabs, state: state)
    }
    do { try DocumentStore.write(LaunchPageTheme.documentName, text) }
    catch { NSLog("[launch] couldn't save launch look: %@", error.localizedDescription) }
  }

  private static func removeLegacyFavicons(store: Store) {
    guard let directory = try? DocumentStore.directoryURL() else { return }
    for id in store.displayState.profiles.keys where !Ids.isIncognitoProfile(id) {
      let name = "favicons-\(id).json"
      guard (name as NSString).lastPathComponent == name, FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) else { continue }
      do { try DocumentStore.remove(name) }
      catch { NSLog("[favicons] couldn't remove %@: %@", name, error.localizedDescription) }
    }
  }
}

@MainActor
public enum NativeLaunchSetup {
  private static var installed = false
  private static var steps: [String] = []

  static func install() {
    guard !installed else { return }
    installed = true
    #if !SOLARA_NATIVE_ONLY
    if ReactNativeLaunch.startsThisLaunch {
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { installSteps() } }
      return
    }
    #endif
    DispatchQueue.main.async { MainActor.assumeIsolated { installSteps() } }
  }

  #if !SOLARA_NATIVE_ONLY
  public nonisolated static func runtimeCreatingModules() {
    DispatchQueue.main.async { MainActor.assumeIsolated { installRuntimeSteps() } }
  }

  public nonisolated static func runNow(_ name: String) {
    MainActor.assumeIsolated { runStep(name) }
  }

  public nonisolated static func runSoon(_ name: String) {
    DispatchQueue.main.async { MainActor.assumeIsolated { runStep(name) } }
  }
  #endif

  private static let table: [(String, @MainActor () -> Void)] = [
    ("settings.prepare", SettingsLaunch.prepare),
    ("hosted.declare", HostedLaunch.declare),
    ("solaraCore", SolaraCoreLaunch.install),
    ("store", StoreLaunch.install),
    ("sync.prepare", SyncModule.prepareAtLaunch),
    ("settings", SettingsLaunch.install),
    ("hosted", HostedLaunch.install),
    ("omnibox", OmniboxLaunch.install),
    ("toolbar", ToolbarLaunch.install),
    ("media", MediaLaunch.install),
    ("topStrip", { FrameUpdates.readOnMain { NativeTopStrip.register() } }),
    ("sidebarDrag", SidebarDragLaunch.install),
    ("autoHide", AutoHideLaunch.install),
    ("tabPool", { TabPoolHost.shared.startAtLaunch() }),
    ("sidebarAddress", SidebarAddressBridge.install),
    ("shell", ShellLaunch.install),
    ("app", AppLaunch.install),
    ("sync", SyncModule.installAtLaunch),
  ]

  #if !SOLARA_NATIVE_ONLY
  private static let runtimeSteps = ["solaraCore", "tabPool", "shell", "app"]
  #endif

  private static func installSteps() {
    guard installed else { return }
    for (name, _) in table { runStep(name) }
  }

  #if !SOLARA_NATIVE_ONLY
  private static func installRuntimeSteps() {
    guard installed else { return }
    for name in runtimeSteps { runStep(name) }
  }
  #endif

  private static func runStep(_ name: String) {
    guard !steps.contains(name), let step = table.first(where: { $0.0 == name })?.1 else { return }
    steps.append(name)
    step()
  }

  #if SOLARA_PROBES
  public static var probeSteps: [String] { steps }

  public static var probeFacts: [String: Any] {
    #if !SOLARA_NATIVE_ONLY
    let selectionTools = NativeSelectionTools.popoversChanged != nil
    #else
    let selectionTools = PageIssuer.lifecycleEvent != nil
    #endif
    return ["engineCommands": NativeEngineCommands.backChanged != nil, "extensionCatalog": NativeExtensionCatalog.emit != nil,
     "selectionTools": selectionTools, "sidebarDrag": SidebarDragHub.bridge != nil,
     "pairing": PairingServices.shared.probeState]
  }
  #endif
}

@MainActor
enum NativeLaunchWork {
  static let scheduler = LaunchWorkScheduler()
  private static var installed = false
  private static var observer: CFRunLoopObserver?
  private static var eventMonitor: Any?
  private static var notifications: [NSObjectProtocol] = []
  private static var lifecycle: Int?
  private static var ownershipGeneration = 0
  private static var ownedWorkspace = false
  private static var waitingAt: Double?
  private static var slept = false
  private static var timer: Timer?
  private static let interaction = LaunchWorkInteraction()
  private static var quitting = false
  private static var admitted = false
  private static var admission: UUID?
  private static var bridgeJobs: [UUID: UUID] = [:]
  #if SOLARA_PROBES
  private static var testJobs: [String: (token: UUID, runs: Int, generation: UInt64?)] = [:]
  #endif

  static func install() {
    guard !installed else { return }
    installed = true
    #if SOLARA_PROBES
    NativeWorkCounters.launchWorkRead = { snapshot() }
    #endif
    LaunchAdmission.cancelScheduled = { token in
      if let scheduled = bridgeJobs.removeValue(forKey: token) { scheduler.cancel(scheduled) }
      wakeIfNeeded()
    }
    LaunchAdmission.schedule = { token, action in
      bridgeJobs[token] = scheduler.enqueue(id: "js.\(token)", cancelled: {
        bridgeJobs[token] = nil
        action(false)
      }) { _ in
        bridgeJobs[token] = nil
        action(true)
        return true
      }
      wakeIfNeeded()
    }
    let activity = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue
    observer = CFRunLoopObserverCreateWithHandler(nil, activity, true, 2_000_000) { _, activity in
      MainActor.assumeIsolated {
        let now = ProcessInfo.processInfo.systemUptime
        if activity == .afterWaiting {
          slept = waitingAt.map { now - $0 >= 0.001 } ?? false
          waitingAt = nil
        } else {
          updatePause()
          if slept { _ = scheduler.idleOpportunity() }
          slept = false
          wakeIfNeeded()
          waitingAt = ProcessInfo.processInfo.systemUptime
        }
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .leftMouseDown, .leftMouseUp,
      .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .mouseMoved, .leftMouseDragged,
      .rightMouseDragged, .otherMouseDragged, .scrollWheel, .beginGesture, .endGesture, .magnify, .rotate, .swipe]) { event in
      input(event)
      return event
    }
    let center = NotificationCenter.default
    for name in [NSWindow.willStartLiveResizeNotification, NSWindow.didEndLiveResizeNotification] {
      notifications.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
        let window = note.object as? NSWindow
        let active = note.name == NSWindow.willStartLiveResizeNotification
        MainActor.assumeIsolated {
          guard let window else { return }
          interaction.resize(window: window.windowNumber, active: active)
          wakeIfNeeded()
        }
      })
    }
    notifications.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { interaction.deactivate(); wakeIfNeeded() }
    })
    notifications.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
      let window = note.object as? NSWindow
      MainActor.assumeIsolated {
        if let window { interaction.close(window: window.windowNumber) }
        wakeIfNeeded()
      }
    })
    notifications.append(center.addObserver(forName: Notification.Name("SolaraWindowKeptOnCloseChanged"), object: nil, queue: .main) { note in
      let id = note.userInfo?["id"] as? String
      let on = note.userInfo?["on"] as? Bool == true
      MainActor.assumeIsolated {
        guard let id, let window = scheduler.window(id) else { return }
        interaction.setRetained(windowId: id, generation: window.generation, on: on)
        scheduler.suspend(window, on)
        readinessChanged()
      }
    })
    for (name, stopping) in [("SolaraWillQuit", true), ("SolaraCoreQuitCancelled", false)] {
      notifications.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
        MainActor.assumeIsolated {
          quitting = stopping
          if stopping { scheduler.cancelPending(); revokeAdmission() }
          readinessChanged()
        }
      })
    }
    notifications.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { scheduler.quit(); revokeAdmission(); timer?.invalidate(); timer = nil }
    })
    lifecycle = NativeStoreHandle.subscribeLifecycle {
      let current = NativeStoreHandle.ownershipGeneration
      let owned = NativeStoreHandle.ownsWorkspace
      if current != ownershipGeneration || (ownedWorkspace && !owned) {
        revokeAdmission()
        scheduler.invalidateWindows()
        scheduler.cancelPending()
      }
      ownershipGeneration = current
      ownedWorkspace = owned
      readinessChanged()
    }
  }

  static func afterFirstWindow(_ id: String, run: @escaping @MainActor () -> Void) -> UUID {
    let token = scheduler.enqueue(id: id) { _ in
      run()
      return true
    }
    wakeIfNeeded()
    return token
  }

  static func cancel(_ token: UUID) {
    scheduler.cancel(token)
    wakeIfNeeded()
  }

  static func readinessChanged() {
    updatePause()
    if !scheduler.hasReadyWindow || quitting { revokeAdmission() }
    else if !admitted, admission == nil {
      admission = scheduler.enqueue(id: "native.admission", priority: 100) { _ in
        admission = nil
        guard scheduler.hasReadyWindow, !quitting else { return true }
        admitted = true
        LaunchAdmission.setAdmitted(true)
        return true
      }
    }
    wakeIfNeeded()
  }

  static func attachOwner(_ token: LaunchWorkScheduler.Window, number: Int) {
    interaction.register(windowId: token.id, generation: token.generation, number: number)
  }

  static func endOwner(_ token: LaunchWorkScheduler.Window) {
    interaction.endOwner(windowId: token.id, generation: token.generation)
    scheduler.end(token)
    readinessChanged()
  }

  private static func revokeAdmission() {
    if let admission { scheduler.cancel(admission) }
    admission = nil
    admitted = false
    LaunchAdmission.setAdmitted(false)
  }

  private static func input(_ event: NSEvent) {
    let window = event.windowNumber
    switch event.type {
    case .keyDown: interaction.hold("key.\(event.keyCode)", window: window, active: true)
    case .keyUp: interaction.hold("key.\(event.keyCode)", window: window, active: false)
    case .leftMouseDown, .rightMouseDown, .otherMouseDown: interaction.hold("mouse.\(event.buttonNumber)", window: window, active: true)
    case .leftMouseUp, .rightMouseUp, .otherMouseUp: interaction.hold("mouse.\(event.buttonNumber)", window: window, active: false)
    case .beginGesture: interaction.hold("gesture", window: window, active: true)
    case .endGesture: interaction.hold("gesture", window: window, active: false)
    case .scrollWheel:
      if event.phase.contains(.began) || event.momentumPhase.contains(.began) { interaction.hold("scroll", window: window, active: true) }
      if event.phase.contains(.ended) || event.phase.contains(.cancelled) || event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) { interaction.hold("scroll", window: window, active: false) }
    default: break
    }
    interaction.activity()
    wakeIfNeeded()
  }

  private static func updatePause() {
    scheduler.paused = quitting || interaction.paused
  }

  private static func wakeIfNeeded() {
    updatePause()
    guard !quitting, !interaction.held, scheduler.hasReadyWindow, scheduler.pending > 0 else {
      timer?.invalidate()
      timer = nil
      return
    }
    guard scheduler.runnable || interaction.paused else {
      timer?.invalidate()
      timer = nil
      return
    }
    guard timer == nil else { return }
    let delay = interaction.retryDelay
    let created = Timer(timeInterval: delay, repeats: false) { _ in
      MainActor.assumeIsolated { timer = nil; updatePause() }
    }
    timer = created
    RunLoop.main.add(created, forMode: .common)
  }

  #if SOLARA_PROBES
  static func snapshot() -> [String: Any] {
    var value = scheduler.snapshot()
    value["admitted"] = admitted
    value["jobs"] = testJobs.sorted { $0.key < $1.key }.map { id, job in
      ["id": id, "runs": job.runs, "pending": scheduler.contains(job.token),
        "cancelled": !scheduler.contains(job.token) && job.runs == 0,
        "windowGeneration": job.generation.map { $0 as Any } ?? NSNull()] as [String: Any]
    }
    return value
  }

  static func dev(_ command: String, _ options: NativeLaunchWorkOptions) -> String {
    let id = options.id ?? UUID().uuidString
    switch command {
    case "queue":
      let chunks = min(100, max(1, options.chunks ?? 1))
      let milliseconds = min(2, max(0, options.milliseconds ?? 0))
      let window = options.windowId.flatMap { scheduler.window($0) }
      if let existing = testJobs[id] { scheduler.cancel(existing.token) }
      let token = scheduler.enqueue(id: id, window: window, priority: options.priority ?? 0,
        deadline: (options.deadlineMs ?? 30_000) / 1000) { deadline in
          let end = min(deadline, ProcessInfo.processInfo.systemUptime + milliseconds / 1000)
          while ProcessInfo.processInfo.systemUptime < end {}
          guard var job = testJobs[id] else { return true }
          job.runs += 1
          testJobs[id] = job
          return job.runs >= chunks
        }
      testJobs[id] = (token, 0, window?.generation)
    case "promote": if let job = testJobs[id] { scheduler.promote(job.token) }
    case "cancel": if let job = testJobs[id] { scheduler.cancel(job.token) }
    case "input": interaction.activity(quietFor: min(2000, max(0, options.holdMs ?? 120)) / 1000)
    default: break
    }
    wakeIfNeeded()
    guard let data = try? JSONSerialization.data(withJSONObject: snapshot()) else { return "null" }
    return String(data: data, encoding: .utf8) ?? "null"
  }
  #endif
}

@MainActor
final class NativeLaunchReadiness {
  let token: LaunchWorkScheduler.Window
  private weak var shell: NSView?
  #if !SOLARA_NATIVE_ONLY
  private weak var root: NSView?
  #endif
  private weak var ownerWindow: NSWindow?
  #if !SOLARA_NATIVE_ONLY
  private weak var mountCoordinator: AnyObject?
  private var mountWatcher: LaunchMountWatcher?
  #endif
  private var ownerReady = false
  #if !SOLARA_NATIVE_ONLY
  private let requiresGuest: Bool
  private var guestReady = false
  #endif
  private var committing = false
  private var stopped = false
  private var committed = false
  private var observers: [NSObjectProtocol] = []
  private var reveal: (() -> Void)?
  var coherent: (() -> Bool)?
  var guestsReady: (() -> Bool)?
  var revision: (() -> Int)?
  var onStop: (() -> Void)?

  init(windowId: String, generation: UInt64, shell: NSView, root: NSView?) {
    NativeLaunchWork.install()
    token = NativeLaunchWork.scheduler.begin(windowId: windowId, generation: generation)
    self.shell = shell
    #if !SOLARA_NATIVE_ONLY
    self.root = root
    requiresGuest = root != nil
    if let root { observeMounting(root) }
    #endif
    let center = NotificationCenter.default
    #if !SOLARA_NATIVE_ONLY
    let changes = [Notification.Name("RCTContentDidAppearNotification"), PaneOverlays.changed]
    #else
    let changes = [PaneOverlays.changed]
    #endif
    for name in changes {
      observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        #if !SOLARA_NATIVE_ONLY
        let view = note.object as? NSView
        #endif
        MainActor.assumeIsolated {
          guard let self, !self.stopped else { return }
          #if !SOLARA_NATIVE_ONLY
          if let view, view === self.root {
            self.guestReady = true
            #if DEBUG || SOLARA_PERF_TRACE
            LayoutTrace.event("windowRootAppeared", self.token.id)
            #endif
          }
          #endif
          DispatchQueue.main.async { [weak self] in self?.refresh() }
        }
      })
    }
    observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
      let window = note.object as? NSWindow
      MainActor.assumeIsolated {
        guard let self, let window, self.ownerWindow === window else { return }
        self.stop()
      }
    })
  }

  func attach(_ reveal: @escaping () -> Void) {
    guard !stopped else { return }
    ownerWindow = shell?.window
    if let number = ownerWindow?.windowNumber { NativeLaunchWork.attachOwner(token, number: number) }
    if committed { reveal(); return }
    self.reveal = reveal
    ownerReady = true
    refresh()
  }

  func refresh() {
    guard !stopped, !committed, !committing, let shell, let ownerWindow,
      shell.window === ownerWindow, guestAttached(to: ownerWindow),
      NativeStoreHandle.opened, NativeStoreHandle.store != nil else { return }
    let scheduler = NativeLaunchWork.scheduler
    guard scheduler.reach(.store, window: token), ownerReady, scheduler.reach(.owner, window: token),
      !shell.bounds.isEmpty, coherent?() == true, scheduler.reach(.slots, window: token) else { return }
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.event("windowSlotsReady", token.id)
    #endif
    guard hasReadyGuest() else { return }
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.event("windowGuestReady", token.id)
    #endif
    guard guestsReady?() != false, scheduler.reach(.guest, window: token) else { return }
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.event("windowPaneGuestsReady", token.id)
    #endif
    committing = true
    FrameUpdates.flush()
    flushShellLayout(shell)
    let revision = revision?() ?? 0
    #if DEBUG || SOLARA_PERF_TRACE
    let traceWindowId = token.id
    #endif
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      #if DEBUG || SOLARA_PERF_TRACE
      LayoutTrace.event("windowCACompleted", traceWindowId)
      #endif
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, !self.stopped, !self.committed else { return }
          guard let shell = self.shell, let ownerWindow = self.ownerWindow,
            shell.window === ownerWindow, self.guestAttached(to: ownerWindow) else {
            self.committing = false
            return
          }
          FrameUpdates.flush()
          self.flushShellLayout(shell)
          guard shell.window === ownerWindow, self.guestAttached(to: ownerWindow),
            self.coherent?() == true, self.hasReadyGuest(),
            self.guestsReady?() != false, (self.revision?() ?? 0) == revision else {
            self.committing = false
            self.refresh()
            return
          }
          guard NativeLaunchWork.scheduler.reach(.chromeCommit, window: self.token) else { return }
          if let at = NativeLaunchWork.scheduler.chromeCommittedAt { LaunchAdmission.recordChromeCommit(at) }
          self.committed = true
          self.committing = false
          #if !SOLARA_NATIVE_ONLY
          self.stopMounting()
          #endif
          self.reveal?()
          self.reveal = nil
          NotificationCenter.default.post(name: Notification.Name("SolaraWindowChromeCommitted"), object: shell)
          NativeLaunchWork.readinessChanged()
        }
      }
    }
    #if DEBUG || SOLARA_PERF_TRACE
    LayoutTrace.event("windowCABegin", token.id)
    #endif
    shell.displayIfNeeded()
    CATransaction.commit()
    CATransaction.flush()
  }

  func stop() {
    guard !stopped else { return }
    stopped = true
    #if !SOLARA_NATIVE_ONLY
    stopMounting()
    #endif
    reveal = nil
    coherent = nil
    guestsReady = nil
    revision = nil
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
    NativeLaunchWork.endOwner(token)
    let onStop = onStop
    self.onStop = nil
    onStop?()
  }

  private func flushShellLayout(_ view: NSView) {
    #if DEBUG || SOLARA_PERF_TRACE
    let trace = LayoutTrace.begin("windowRevealShellLayout", token.id)
    defer { LayoutTrace.end(trace) }
    #endif
    if let shell = view as? WindowShellView, NativeWindowShell.nativeLayoutActive(token.id) || shell.ownsPaneSlots {
      #if DEBUG || SOLARA_PERF_TRACE
      LayoutTrace.event("windowRevealLayoutMode", "\(token.id) frame")
      #endif
      shell.layoutFrameIfNeeded()
    } else {
      #if DEBUG || SOLARA_PERF_TRACE
      LayoutTrace.event("windowRevealLayoutMode", "\(token.id) subtree")
      #endif
      view.layoutSubtreeIfNeeded()
    }
  }

  private func guestAttached(to window: NSWindow) -> Bool {
    #if !SOLARA_NATIVE_ONLY
    !requiresGuest || root?.window === window
    #else
    true
    #endif
  }

  private func hasReadyGuest() -> Bool {
    #if !SOLARA_NATIVE_ONLY
    guard requiresGuest else { return true }
    guard guestReady, let root else { return false }
    return LaunchGuestReadiness.contains(in: root, windowId: token.id)
    #else
    return true
    #endif
  }

  #if !SOLARA_NATIVE_ONLY
  private func observeMounting(_ root: NSView) {
    guard root.responds(to: NSSelectorFromString("bridge")), let bridge = root.value(forKey: "bridge") as AnyObject?,
      let manager = bridge.value(forKey: "uiManager") as AnyObject?,
      let coordinator = manager.value(forKey: "observerCoordinator") as AnyObject?,
      coordinator.responds(to: NSSelectorFromString("addObserver:")) else { return }
    let watcher = LaunchMountWatcher { [weak self] in self?.refresh() }
    _ = coordinator.perform(NSSelectorFromString("addObserver:"), with: watcher)
    mountCoordinator = coordinator
    mountWatcher = watcher
  }

  private func stopMounting() {
    if let mountCoordinator, let mountWatcher {
      _ = mountCoordinator.perform(NSSelectorFromString("removeObserver:"), with: mountWatcher)
    }
    mountCoordinator = nil
    mountWatcher = nil
  }
  #endif
}

#if !SOLARA_NATIVE_ONLY
@MainActor
private final class LaunchMountWatcher: NSObject {
  private let mounted: () -> Void

  init(_ mounted: @escaping () -> Void) { self.mounted = mounted }

  @objc nonisolated func uiManagerDidPerformMounting(_ manager: AnyObject) {
    DispatchQueue.main.async { [weak self] in self?.mounted() }
  }
}
#endif
