import AppKit
import Foundation
import SolaraCore
internal import SolaraBridgeCore
internal import SolaraModel
internal import SolaraOmnibox
public import SolaraPersistence
internal import SolaraStore
internal import SolaraUI
import Synchronization

public final class NativeStore: Sendable {
  nonisolated(unsafe) public private(set) static var ownsWorkspace = false
  nonisolated(unsafe) public private(set) static var safeMode = false
  nonisolated(unsafe) public private(set) static var safeModeAfterFailedLaunches = false
  nonisolated(unsafe) public private(set) static var safeModeRequestedAfterFailedOpen = false

  private static func removeRetiredCredentials(_ folder: URL) {
    let path = folder.appendingPathComponent("Chromium").path
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return }
    let marker = ".retired-control-cleaned"
    var info = stat()
    if fstatat(fd, marker, &info, AT_SYMLINK_NOFOLLOW) == 0,
      info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
      info.st_size == 0, info.st_mode & 0o777 == 0o600 {
      close(fd)
      return
    }
    guard let directory = fdopendir(fd) else { close(fd); return }
    defer { closedir(directory) }
    var failed = false
    while true {
      errno = 0
      guard let entry = readdir(directory) else {
        guard errno == 0, !failed else { return }
        break
      }
      let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
      if name == "SolaraControl.json" || name.range(of: #"^\.SolaraControl\.json\.[A-Fa-f0-9]{16}\z"#, options: .regularExpression) != nil {
        if unlinkat(fd, name, 0) != 0 && errno != ENOENT {
          failed = true
          NSLog("[store] could not remove a retired control credential")
        }
      }
    }
    let done = openat(fd, marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    if done >= 0 { close(done) }
  }

  static func config(_ folder: URL) -> StoreConfig {
    var config = StoreConfig()
    config.safeMode = safeMode
    config.nativePrivateSessionEffects = true
    config.reportsDocumentCommits = true
    config.retainsReplicaHistory = false
    config.handOffPinsImmediately = false
    config.earlyLaunchTab = earlyLaunchTabSwitch(folder)
    return config
  }

  static func earlyLaunchTabSwitch(_ folder: URL) -> Bool {
    EarlyLaunchTabProvider.resolve(
      environment: ProcessInfo.processInfo.environment["SOLARA_SWITCHES"],
      cache: try? Data(contentsOf: folder.appending(path: "switches-cache.json")))
  }

  nonisolated(unsafe) public private(set) static var shared: NativeStore?
  nonisolated(unsafe) public private(set) static var unavailableReason: String?
  nonisolated(unsafe) public private(set) static var refusedSession: String?
  nonisolated(unsafe) public private(set) static var handedOff = false
  nonisolated(unsafe) static var folderLock: FolderLock?

  @MainActor private static let launchObservers = OwnedStoreStartup()
  #if DEBUG
  public static var refusesWorkspaceStartupForTesting: Bool { debugSnapshotFailure() != nil }
  #endif

  @MainActor private static let terminationObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
    guard let store = NativeStore.shared else { return }
    store.profileDataCleanup.stop()
    store.privateSessionEffects.stop()
    store.tabSleep.stop()
    store.keepAwakeSites.stop()
    let result = store.host.termination(reusingCheckpointFrom: store.quitCheckpointBase.withLock { $0 })
    if result != .saved { NSLog("[store] quit flush: %@", result.description) }
  }

  private let quitCheckpointBase = Mutex<Int?>(nil)
  #if DEBUG
  let quitReportHold = Mutex<(@Sendable () -> Bool)?>(nil)
  #endif

  let profileDataCleanup: NativeProfileDataCleanup
  let privateSessionEffects: NativePrivateSessionEffects
  let tabSleep: NativeTabSleep
  let keepAwakeSites: NativeKeepAwakeSites
  let host: StoreHost
  var bridge: StoreBridge { host.bridge }
  var writer: PersistenceWriter? { host.writer }
  let launch: SafeLaunch
  let caches: NativeCacheFeeds
  let strips: StripTransport

  @MainActor
  init(host: StoreHost, launch: SafeLaunch, folder: URL) {
    profileDataCleanup = NativeProfileDataCleanup(store: host.bridge.store, writer: host.writer)
    privateSessionEffects = NativePrivateSessionEffects(store: host.bridge.store)
    let tabSleep = NativeTabSleep(store: host.bridge.store)
    self.tabSleep = tabSleep
    keepAwakeSites = NativeKeepAwakeSites(store: host.bridge.store, folder: folder)
    self.host = host
    let bridge = host.bridge
    self.launch = launch
    caches = NativeCacheFeeds(store: bridge.store, folder: folder, batterySaver: tabSleep.configureBatterySaver)
    strips = StripTransport(store: bridge.store, engine: SolaraCoreStripEngine(), trouble: { NSLog("[store] %@", $0) })
  }

  public static func productName() -> String {
    let info = Bundle.main.infoDictionary ?? [:]
    let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? ""
    return name.trimmingCharacters(in: .whitespaces).isEmpty ? "Solara" : name
  }

  static func dataFolder() -> URL? {
    let environment = ProcessInfo.processInfo.environment
    if let scratch = environment["SOLARA_DATA_DIR"], !scratch.isEmpty {
      let path = scratch.hasPrefix("/") ? scratch : FileManager.default.currentDirectoryPath + "/" + scratch
      return URL(fileURLWithPath: (path as NSString).standardizingPath, isDirectory: true)
    }
    guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
    return support.appending(path: Bundle.main.bundleIdentifier ?? "Solara", directoryHint: .isDirectory)
  }

  static let handOffWait: TimeInterval = 15

  static func chromeSingletonPid(_ folder: URL) -> pid_t? {
    let link = folder.appending(path: "Chromium/SingletonLock").path
    guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link), let dash = target.lastIndex(of: "-") else { return nil }
    return pid_t(target[target.index(after: dash)...])
  }

  static func waitForHolder(_ folder: URL) throws -> FolderLock? {
    let data = DataFolder(url: folder)
    let deadline = Date().addingTimeInterval(handOffWait)
    while Date() < deadline {
      if let lock = try FolderLock.acquire(data) { return lock }
      if let holder = FolderLock.holder(data), chromeSingletonPid(folder) == holder {
        handedOff = true
        unavailableReason = "another instance (pid \(holder)) is using this data folder"
        NSLog("[store] %@; handing this launch to it", unavailableReason ?? "")
        return nil
      }
      usleep(100_000)
    }
    NSLog("[store] the instance holding this data folder never became the browser; quitting")
    if let holder = FolderLock.holder(data) { NSRunningApplication(processIdentifier: holder)?.activate() }
    exit(0)
  }

  @MainActor
  @discardableResult
  public static func launchAtStartup() -> Bool {
    _ = setAppScheme(productName())
    #if DEBUG
    let chosenFolder = storeOpenTestFailure == "noFolder" ? nil : dataFolder()
    #else
    let chosenFolder = dataFolder()
    #endif
    guard let folder = chosenFolder else {
      unavailableReason = "no data folder"
      NativeSettingsHandle.unavailable = StoreUnavailable(cause: .openFailed, detail: "no data folder", dataFolder: nil, errorType: "NoDataFolder")
      return false
    }
    var countedLaunch = false
    do {
      guard let lock = try FolderLock.acquire(DataFolder(url: folder)) ?? waitForHolder(folder) else { return false }
      folderLock = lock
      let switches = LaunchSwitches.countLaunch()
      safeMode = switches.safeMode
      if !safeMode { removeRetiredCredentials(folder) }
      safeModeAfterFailedLaunches = switches.safeModeAfterFailedLaunches
      safeModeRequestedAfterFailedOpen = switches.safeModeRequestedAfterFailedOpen
      countedLaunch = switches.countedLaunch
    } catch {
      unavailableReason = "couldn't lock the data folder: \(error)"
      NativeSettingsHandle.unavailable = StoreUnavailable(
        cause: .openFailed, detail: unavailableReason ?? "", dataFolder: folder, errorType: String(describing: type(of: error)))
      NSLog("[store] %@; store unavailable", unavailableReason ?? "")
      return false
    }
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    let now = Date()
    let clock: @Sendable () -> Double = { (Date().timeIntervalSince1970 * 1000).rounded(.down) }
    let memory = StoreMemory(ids: IdSource.random(now: clock()))
    let addressing = OmniboxAddressing()
    var storeConfig = Self.config(folder)
    let context = LoadContext(env: addressing, config: storeConfig, memory: memory, now: clock())
    let data = DataFolder(url: folder)
    let legacySessionBytes = (try? data.session.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    let launch: SafeLaunch
    do {
      #if DEBUG
      if storeOpenTestFailure == (safeMode ? "safeOpenFailed" : "openFailed") { throw StoreOpenTestFailure(folder: folder) }
      #endif
      launch = try safeMode
        ? Launcher.openSafe(data, appVersion: version, now: now, context: context)
        : SafeLaunch(Launcher.open(data, appVersion: version, now: now, context: context))
    } catch {
      return storeUnavailable(error, folder: folder, offersSafeMode: true)
    }
    do {
      let profileDataTombstones = folder.appending(path: "profile-data-tombstones.json")
      storeConfig.profileDataTombstones = profileDataTombstones
      for note in launch.report.notes { NSLog("[store] %@", note) }
      var state = launch.state
      if !safeMode {
        let scripts = ScriptApproval(root: folder)
        do { try scripts.prepare() }
        catch {
          NSLog("[scripts] couldn't check installed scripts, leaving them off: %@", String(describing: error))
          scripts.stop()
        }
      }
      state.caches.systemDark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
      let configLocation = NativeConfigFiles.prepare(safeMode: safeMode)
      let (configured, configContents) = NativeConfigFiles.applyAtLaunch(configLocation, to: state)
      state = configured
      if safeMode && launch.database == nil {
        storeConfig.persistenceRefusal = "Safe mode could not open the database. Changes to settings and downloads cannot be saved. Open Solara normally to make these changes."
      }
      let store = Store(
        state: state, memory: launch.memory, env: addressing, config: storeConfig,
        onPersistenceRefusal: { message in DispatchQueue.main.async { showPersistenceRefusal(message) } }, clock: clock)
      let host = StoreHost(
        store: store, ownsWorkspace: true, folder: folder,
        restoreTrouble: { NSLog("[store] couldn't restore launch themes: %@", $0) },
        makeWriter: { store in launch.database.map { database in
          PersistenceWriter(
            store: store, database: database, folder: DataFolder(url: folder), persisted: launch.persisted,
            scope: safeMode ? .settingsAndDownloads : .everything,
            trouble: { message in NSLog("[store] %@", message) })
        } })
      do {
        try NewTabsLaunchOverride.apply(store: store, writer: host.writer, folder: folder, safeMode: safeMode)
      } catch {
        host.writer?.freeze()
        throw error
      }
      ownsWorkspace = true
      let issuer = PageIssuer(store: store, deliver: { work in host.deliverPageCallback(work) })
      PageIssuer.shared = issuer
      shared = NativeStore(host: host, launch: launch, folder: folder)
      NativeSettingsHandle.active = true
      NativeStoreHandle.hadSessionAtLaunch = legacySessionBytes > 0 || launch.report.source == .database
      NativeStoreHandle.ownsWorkspace = ownsWorkspace
      NativeStoreHandle.ownedWorkspaceAtLaunch = ownsWorkspace
      NativeStoreHandle.opened = true
      NativeSettingsHandle.resolve = { NativeStore.settingsModel }
      NativeStoreHandle.resolve = { NativeStore.shared?.bridge.store }
      launchObservers.install { store, isCurrent in
        guard let native = shared, native.bridge.store === store, let issuer = PageIssuer.shared,
          issuer.store === store else { return {} }
        NativeConfigFiles.start(location: configLocation, contents: configContents, store: store)
        let previousTabs = Mutex(store.state.tabs)
        let commits = store.subscribe { [weak issuer] commit in
          guard !commit.changes.tabs.isEmpty || !commit.changes.windows.isEmpty else { return }
          let changedMutes = previousTabs.withLock { previous in
            defer { previous = commit.state.tabs }
            return commit.changes.tabs.upserted.filter { id in
              guard let before = previous[id], let after = commit.state.tabs[id] else { return false }
              return before.muted != after.muted
            }
          }
          Task { @MainActor in
            guard isCurrent(), let issuer, PageIssuer.shared === issuer else { return }
            issuer.pruneMedia()
            guard !changedMutes.isEmpty else { return }
            issuer.store.sequence {
              let state = issuer.store.state
              for id in changedMutes {
                guard let tab = state.tabs[id], let binding = issuer.binding(tabId: id), issuer.isCurrent(binding) else { continue }
                issuer.issueInScope(tabId: id, identity: binding.identity, command: .setMuted(tab.muted)) { result in
                  if case .failure(let error) = result { NSLog("[tabs] mute on %@ failed: %@", id, String(describing: error)) }
                }
              }
            }
          }
        }
        let engineReady = NotificationCenter.default.addObserver(forName: SolaraCoreHost.launchLinksDidBecomeReady, object: nil, queue: .main) { [weak store] _ in
          MainActor.assumeIsolated {
            guard isCurrent(), let store, let native = NativeStore.shared, native.bridge.store === store else { return }
            native.tabSleep.engineDidStart()
            let state = store.state
            let hint = store.earlyLaunchTabHint(in: state)
            let id = hint["id"]?.string ?? ""
            let url = hint["url"]?.string ?? ""
            let profile = hint["profile"]?.string ?? ""
            let valid = !safeMode && !NativeStoreHandle.frozen && !id.isEmpty && state.tabs[id]?.navigation?.url == url
            SolaraCoreWebView.claimLaunchTab(valid ? id : "", url: valid ? url : "", profile: valid ? profile : "")
          }
        }
        DispatchQueue.main.async {
          guard isCurrent() else { return }
          StoreAppearanceWatch.start()
          native.strips.start()
        }
        let keptOnClose = NotificationCenter.default.addObserver(forName: Notification.Name("SolaraWindowKeptOnCloseChanged"), object: nil, queue: .main) { note in
          guard let id = note.userInfo?["id"] as? String, let on = note.userInfo?["on"] as? Bool else { return }
          MainActor.assumeIsolated {
            guard isCurrent() else { return }
            do { _ = try store.dispatch(Command("setWindowKeptOnClose", [.string(id), .bool(on)]), origin: .native) }
            catch { NSLog("[store] couldn't save retained window: %@", "\(error)") }
          }
        }
        return {
          store.unsubscribe(commits)
          NotificationCenter.default.removeObserver(engineReady)
          NotificationCenter.default.removeObserver(keptOnClose)
          StoreAppearanceWatch.stop()
          NativeConfigFiles.stop()
          native.strips.stop()
          issuer.endMedia()
        }
      }
      _ = terminationObserver
      if countedLaunch { LaunchSuccessWatch.start() }
      return true
    } catch {
      return storeUnavailable(error, folder: folder, offersSafeMode: false)
    }
  }

  @MainActor
  private static func storeUnavailable(_ error: any Error, folder: URL, offersSafeMode: Bool) -> Bool {
    unavailableReason = "\(error)"
    let refused = error is ImportRefused
    if refused { refusedSession = DataFolder(url: folder).session.path }
    NativeSettingsHandle.unavailable = StoreUnavailable(
      cause: refused ? .refused : .openFailed, detail: "\(error)", dataFolder: folder, offersSafeMode: offersSafeMode,
      errorType: String(describing: type(of: error)), launchWasSafeMode: safeMode)
    NSLog("[store] unavailable: %@", "\(error)")
    return false
  }

  #if DEBUG
  static var storeOpenTestFailure: String? {
    let environment = ProcessInfo.processInfo.environment
    guard let scratch = environment["SOLARA_DATA_DIR"], !scratch.isEmpty else { return nil }
    return environment["SOLARA_TEST_STORE_OPEN_FAIL"].flatMap { ["openFailed", "noFolder", "safeOpenFailed"].contains($0) ? $0 : nil }
  }

  struct StoreOpenTestFailure: Error, CustomStringConvertible {
    let folder: URL

    var description: String {
      let resolved = realpath(folder.path, nil).map { pointer in
        defer { free(pointer) }
        return String(cString: pointer)
      } ?? folder.path
      return "SQLite error 14: unable to open database file \(folder.path)/solara.sqlite (resolved \(resolved)/solara.sqlite, home \(NSHomeDirectory()))\nsecond line that the report leaves out"
    }
  }
  #endif

  @MainActor private static var persistenceAlertVisible = false

  @MainActor
  private static func showPersistenceRefusal(_ message: String) {
    guard !persistenceAlertVisible else { return }
    persistenceAlertVisible = true
    let alert = NSAlert()
    alert.messageText = "Changes Couldn't Be Saved"
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    if let window = NSApp.keyWindow ?? NSApp.mainWindow {
      alert.beginSheetModal(for: window) { _ in persistenceAlertVisible = false }
    } else {
      alert.runModal()
      persistenceAlertVisible = false
    }
  }

  public func syncAnchorFence() -> (@Sendable () -> Bool)? {
    guard Self.ownsWorkspace, let writer, let anchor = writer.syncAnchor,
      writer.flush(timeout: 0.5) == .saved, writer.hasDurableSyncAnchor(anchor)
    else { return nil }
    return { Self.ownsWorkspace && writer.hasDurableSyncAnchor(anchor) }
  }

  public func flush(timeout: TimeInterval) -> FlushResult { FlushResult.flushing(writer, timeout: timeout) }

  public func flushForQuit(barrierTimeout: TimeInterval = 0.5, writerTimeout: TimeInterval = 0.5) -> QuitFlush.AttemptResult {
    #if DEBUG
    let hold = quitReportHold.withLock { pending in
      defer { pending = nil }
      return pending
    }
    let held = hold?() == true
    #endif
    let (result, revision) = host.prepareTermination(barrierTimeout: barrierTimeout, writerTimeout: writerTimeout)
    #if DEBUG
    if held, result == .reportTimedOut { NSLog("[quit-test] report barrier timed out") }
    #endif
    if result.flushResult == .saved { quitCheckpointBase.withLock { $0 = revision } }
    return result
  }

  public func setQuitSessionShadowSuppressed(_ suppressed: Bool) {
    writer?.setQuitSessionShadowSuppressed(suppressed)
  }

  public func freeze() {
    NativeStoreHandle.markFrozen()
    Self.ownsWorkspace = false
    if Thread.isMainThread {
      MainActor.assumeIsolated { NativeStoreHandle.ownsWorkspace = false }
    } else {
      DispatchQueue.main.async { MainActor.assumeIsolated { NativeStoreHandle.ownsWorkspace = false } }
    }
    profileDataCleanup.stop()
    privateSessionEffects.stop()
    tabSleep.stop()
    keepAwakeSites.stop()
    writer?.freeze()
  }
}

@MainActor
enum LaunchSuccessWatch {
  static var tokens: [NSObjectProtocol] = []

  static func start() {
    let success = LaunchSuccess(
      after: { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } } },
      report: {
        LaunchSwitches.launchSucceeded()
        MainActor.assumeIsolated {
          tokens.forEach(NotificationCenter.default.removeObserver)
          tokens = []
        }
      })
    success.start()
    tokens.append(
      NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { success.quitting() }
      })
    for name in [NSWindow.didBecomeMainNotification, NSWindow.didChangeOcclusionStateNotification] {
      tokens.append(
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
          let window = note.object as? NSWindow
          MainActor.assumeIsolated {
            guard let window, window.isVisible, window.occlusionState.contains(.visible) || window.isMainWindow else { return }
            success.windowShown()
          }
        })
    }
  }
}
