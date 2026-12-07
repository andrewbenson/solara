import AppKit
import Expo
import React
import SolaraCore
import SolaraModel
import SolaraSettingsAdapter
import SolaraShell
import SolaraStore
import SolaraStoreAdapter
import SolaraSyncAdapter
import ReactAppDependencyProvider
#if SOLARA_PROBES
import Synchronization
#endif

final class AppDelegate: ExpoAppDelegate {
  private var reactNativeDelegate: ExpoReactNativeFactoryDelegate?
  private var storeUnavailable: Bool { MainActor.assumeIsolated { StoreUnavailableWindow.presented } }

  private var testsReactNativeWithUnavailableStore: Bool {
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    return ReactNativeLaunch.startsThisLaunch && environment["SOLARA_TEST_START_RN_WHEN_UNAVAILABLE"] == "1"
      && environment["SOLARA_DATA_DIR"]?.isEmpty == false
    #else
    return false
    #endif
  }

  override func applicationWillFinishLaunching(_ notification: Notification) {
    if ReactNativeLaunch.startsThisLaunch && (NativeStore.shared != nil || testsReactNativeWithUnavailableStore) {
      super.applicationWillFinishLaunching(notification)
    }
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    #if SOLARA_PROBES
    MainActor.assumeIsolated { ProbeHost.start() }
    #endif
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    #endif
    if !testsReactNativeWithUnavailableStore, MainActor.assumeIsolated({ StoreUnavailableWindow.presentIfLaunchFailed(handedOff: NativeStore.handedOff) }) { return }
    MainActor.assumeIsolated {
      ShellApp.saveForQuit = {
        await SyncModule.pauseForApplicationQuit()
        guard !Task.isCancelled, NativeStore.ownsWorkspace, let store = NativeStore.shared else { return .unavailable }
        let attempt = await Task.detached(priority: .userInitiated) { store.flushForQuit(writerTimeout: 30) }.value
        guard !Task.isCancelled, NativeStore.shared === store, NativeStore.ownsWorkspace else { return .unavailable }
        let result = attempt.flushResult
        #if DEBUG
        if environment["SOLARA_BACKGROUND"] == "1", let folder = environment["SOLARA_DATA_DIR"],
          FileManager.default.fileExists(atPath: folder + "/.solara-probe-scratch") {
          NSLog("[quit-test] save=%@", result.description)
        }
        #endif
        if result.isProblem {
          NSLog("[store] quit flush: %@", result.description)
          if case .failed = result { return .failed }
          return .unavailable
        }
        if !NativeStore.safeMode, let workspace = WorkspaceWrites.store { await NativeLaunchScheduler.saveLaunchLook(workspace) }
        return .saved
      }
      ShellApp.setQuitSessionShadowSuppressed = { NativeStore.shared?.setQuitSessionShadowSuppressed($0) }
      ShellApp.resumeAfterQuitCancellation = SyncModule.resumeAfterApplicationQuit
      SyncModule.bindSyncStore(available: {
        NativeStore.ownsWorkspace && !NativeStore.safeMode
      }, storeFence: {
        guard let store = NativeStore.shared, NativeStore.ownsWorkspace, !NativeStore.safeMode else { return nil }
        return { NativeStore.shared === store && NativeStore.ownsWorkspace && !NativeStore.safeMode }
      }, checkpoint: {
        guard let store = NativeStore.shared, NativeStore.ownsWorkspace,
          store.flush(timeout: 0.5) == .saved else { return nil }
        return { NativeStore.shared === store && NativeStore.ownsWorkspace && !NativeStore.safeMode }
      })
      SyncModule.bindNativeSyncAdapters(
        store: { WorkspaceWrites.store },
        history: .init(snapshot: NativeHistorySync.snapshot, add: NativeHistorySync.add, delete: NativeHistorySync.delete),
        engineLoaded: NativeExtensionSync.isLoaded,
        refreshExtensions: NativeExtensionSync.refresh)

    }
    let factory = ReactNativeLaunch.startsThisLaunch ? startReactNativeFactory() : nil
    WindowHost.makeWindow = { BrowserWindow() }
    WindowHost.makeContentView = { _ in EmptyWindowContent() }
    if let factory {
      WindowHost.makeReactNativeView = { [weak factory] module, props in
        (factory?.rootViewFactory as? ExpoReactRootViewFactory)?.superView(
          withModuleName: module, initialProperties: props, launchOptions: nil)
      }
    }
    NativeLaunchScheduler.install()
    NativeSidebarPositionSupport.install()
    NativeHooks.start()
    if let factory {
      factory.rootViewFactory.initializeReactHost(launchOptions: nil)
      super.applicationDidFinishLaunching(notification)
    } else if ProcessInfo.processInfo.environment[ReactNativeLaunch.variable] == "0" {
      NSLog("[launch] React Native is off: %@=0", ReactNativeLaunch.variable)
    } else {
      NSLog("[launch] React Native is off: native window layout")
    }
  }

  private func startReactNativeFactory() -> ExpoReactNativeFactory {
    let delegate = ReactNativeDelegate()
    let factory = ExpoReactNativeFactory(delegate: delegate)
    delegate.dependencyProvider = RCTAppDependencyProvider()
    reactNativeDelegate = delegate
    bindReactNativeFactory(factory)
    return factory
  }

  override func applicationDidBecomeActive(_ notification: Notification) {
    if factory != nil { super.applicationDidBecomeActive(notification) }
  }

  override func applicationWillResignActive(_ notification: Notification) {
    if factory != nil { super.applicationWillResignActive(notification) }
  }

  override func applicationDidHide(_ notification: Notification) {
    if factory != nil { super.applicationDidHide(notification) }
  }

  override func applicationWillUnhide(_ notification: Notification) {
    if factory != nil { super.applicationWillUnhide(notification) }
  }

  override func application(_ application: NSApplication, open urls: [URL]) {
    if storeUnavailable { return MainActor.assumeIsolated { StoreUnavailableWindow.droppedOpen(urls) } }
    let sourceApp = NSAppleEventManager.shared().currentAppleEvent != nil ? SolaraCoreHost.senderOfCurrentAppleEvent() : SolaraCoreHost.takeLaunchLinkSender()
    MainActor.assumeIsolated {
      NativeHooks.start()
      NativeLaunchScheduler.prepareApplicationURLs()
      OpenURLInbox.receiveFromOutside(urls, sourceApp: sourceApp)
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { storeUnavailable }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    ShellApp.shouldTerminate()
  }

  override func applicationWillTerminate(_ notification: Notification) {
    if factory != nil { super.applicationWillTerminate(notification) }
    #if SOLARA_PROBES
    MainActor.assumeIsolated { ProbeHost.recordReactNativeAtQuit() }
    #endif
    atexit {
      fflush(nil)
      _exit(0)
    }
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if storeUnavailable {
      MainActor.assumeIsolated { StoreUnavailableWindow.bringForward() }
      return false
    }
    return ShellApp.reopen(hasVisibleWindows: flag)
  }

  func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
    storeUnavailable ? nil : ShellApp.dockMenu()
  }

  override func application(_ application: NSApplication, willContinueUserActivityWithType userActivityType: String) -> Bool {
    if storeUnavailable { return false }
    return userActivityType == NSUserActivityTypeBrowsingWeb || (factory != nil && super.application(application, willContinueUserActivityWithType: userActivityType))
  }

  override func application(
    _ application: NSApplication,
    continue userActivity: NSUserActivity,
    restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
  ) -> Bool {
    if storeUnavailable { return false }
    return Handoff.continue(userActivity) || (factory != nil && super.application(application, continue: userActivity, restorationHandler: restorationHandler))
  }

  func application(_ sender: NSApplication, delegateHandlesKey key: String) -> Bool {
    !storeUnavailable && ShellScripting.handles(key)
  }

  @objc var appleScriptWindows: [NSObject] { storeUnavailable ? [] : ShellScripting.windows }
  @objc var appleScriptProfiles: [NSObject] { storeUnavailable ? [] : ShellScripting.profiles }
  @objc var version: String { ShellScripting.version }
}

final class ReactNativeDelegate: ExpoReactNativeFactoryDelegate {
  #if SOLARA_PROBES
  private static let activity = Mutex((roots: 0, bundleRequests: 0, localBundleRequests: 0, scriptLoads: 0))

  static func probeState(factory: RCTReactNativeFactory?) -> [String: Int] {
    activity.withLock {
      ["factories": factory == nil ? 0 : 1, "roots": $0.roots,
        "bridges": factory?.rootViewFactory.bridge == nil ? 0 : 1,
        "hosts": factory?.rootViewFactory.value(forKey: "reactHost") == nil ? 0 : 1,
        "bundleRequests": $0.bundleRequests, "localBundleRequests": $0.localBundleRequests, "scriptLoads": $0.scriptLoads]
    }
  }

  static func observeScriptLoads() {
    _ = NotificationCenter.default.addObserver(forName: Notification.Name("RCTBridgeWillDownloadScriptNotification"),
      object: nil, queue: nil) { _ in activity.withLock { $0.scriptLoads += 1 } }
  }

  override func customize(_ rootView: NSView) {
    Self.activity.withLock { $0.roots += 1 }
    super.customize(rootView)
  }
  #endif

  override func sourceURL(for bridge: RCTBridge) -> URL? {
    bridge.bundleURL ?? bundleURL()
  }

  override func bundleURL() -> URL? {
    #if SOLARA_PROBES
    Self.activity.withLock { $0.bundleRequests += 1 }
    #endif
    let url = resolveBundleURL()
    #if SOLARA_PROBES
    if url?.isFileURL == true { Self.activity.withLock { $0.localBundleRequests += 1 } }
    #endif
    return url
  }

  private func resolveBundleURL() -> URL? {
    #if DEBUG
    if let location = ProcessInfo.processInfo.environment["SOLARA_JS_LOCATION"], !location.isEmpty {
      var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
      arguments["RCT_jsLocation"] = location
      UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
    return RCTBundleURLProvider.sharedSettings().jsBundleURL(forBundleRoot: "index")
    #else
    return Bundle.main.url(forResource: "main", withExtension: "jsbundle")
    #endif
  }
}

private final class EmptyWindowContent: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
