import AppKit
import SolaraCore
import SolaraModel
import SolaraSettingsAdapter
import SolaraShell
import SolaraStore
import SolaraStoreAdapter
import SolaraSyncAdapter
#if !SOLARA_NATIVE_ONLY
import Expo
import React
import ReactAppDependencyProvider
#if SOLARA_PROBES
import Synchronization
#endif
#endif

@MainActor
private enum AppLifecycle {
  static func prepareLaunch() -> Bool {
    #if SOLARA_PROBES
    ProbeHost.start()
    #endif
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    #endif
    if StoreUnavailableWindow.presentIfLaunchFailed(handedOff: NativeStore.handedOff) {
      NSLog("[launch] React Native is off: store unavailable")
      return false
    }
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
    return true
  }

  static func installWindows() {
    WindowHost.makeWindow = { BrowserWindow() }
    WindowHost.makeContentView = { _ in EmptyWindowContent() }
  }

  static func startServices() {
    NativeLaunchScheduler.install()
    NativeSidebarPositionSupport.install()
    NativeHooks.start()
  }

  static func open(_ urls: [URL]) {
    if StoreUnavailableWindow.presented { return StoreUnavailableWindow.droppedOpen(urls) }
    let sourceApp = NSAppleEventManager.shared().currentAppleEvent != nil ? SolaraCoreHost.senderOfCurrentAppleEvent() : SolaraCoreHost.takeLaunchLinkSender()
    NativeHooks.start()
    NativeLaunchScheduler.prepareApplicationURLs()
    OpenURLInbox.receiveFromOutside(urls, sourceApp: sourceApp)
  }

  static func willContinue(_ type: String, fallback: () -> Bool = { false }) -> Bool {
    guard !StoreUnavailableWindow.presented else { return false }
    return type == NSUserActivityTypeBrowsingWeb || fallback()
  }

  static func continueActivity(_ activity: NSUserActivity, fallback: () -> Bool = { false }) -> Bool {
    guard !StoreUnavailableWindow.presented else { return false }
    return Handoff.continue(activity) || fallback()
  }

  static func willTerminate() {
    atexit {
      fflush(nil)
      _exit(0)
    }
  }
}

#if !SOLARA_NATIVE_ONLY
final class AppDelegate: ExpoAppDelegate {
  private var reactNativeDelegate: ExpoReactNativeFactoryDelegate?

  private var startsReactNative: Bool { NativeStore.shared != nil && ReactNativeLaunch.startsThisLaunch }

  override func applicationWillFinishLaunching(_ notification: Notification) {
    if startsReactNative {
      super.applicationWillFinishLaunching(notification)
    }
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    guard AppLifecycle.prepareLaunch() else { return }
    let factory = startsReactNative ? startReactNativeFactory() : nil
    AppLifecycle.installWindows()
    if let factory {
      WindowHost.makeReactNativeView = { [weak factory] module, props in
        (factory?.rootViewFactory as? ExpoReactRootViewFactory)?.superView(
          withModuleName: module, initialProperties: props, launchOptions: nil)
      }
    }
    AppLifecycle.startServices()
    if let factory {
      factory.rootViewFactory.initializeReactHost(launchOptions: nil)
      super.applicationDidFinishLaunching(notification)
    } else {
      NSLog("[launch] React Native is off")
    }
  }

  private func startReactNativeFactory() -> ExpoReactNativeFactory {
    NSLog("[launch] Starting React Native")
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
    AppLifecycle.open(urls)
  }

  override func applicationWillTerminate(_ notification: Notification) {
    if factory != nil { super.applicationWillTerminate(notification) }
    #if SOLARA_PROBES
    MainActor.assumeIsolated { ProbeHost.recordReactNativeAtQuit() }
    #endif
    AppLifecycle.willTerminate()
  }

  override func application(_ application: NSApplication, willContinueUserActivityWithType userActivityType: String) -> Bool {
    AppLifecycle.willContinue(userActivityType) {
      factory != nil && super.application(application, willContinueUserActivityWithType: userActivityType)
    }
  }

  override func application(
    _ application: NSApplication,
    continue userActivity: NSUserActivity,
    restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
  ) -> Bool {
    AppLifecycle.continueActivity(userActivity) {
      factory != nil && super.application(application, continue: userActivity, restorationHandler: restorationHandler)
    }
  }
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
    let bundle = Bundle.main.url(forResource: "main", withExtension: "jsbundle")
    if bundle != nil { NSLog("[launch] React Native requested the bundled script") }
    return bundle
    #endif
  }
}
#else
final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationDidFinishLaunching(_ notification: Notification) {
    guard AppLifecycle.prepareLaunch() else { return }
    AppLifecycle.installWindows()
    AppLifecycle.startServices()
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    AppLifecycle.open(urls)
  }

  func applicationWillTerminate(_ notification: Notification) {
    AppLifecycle.willTerminate()
  }

  func application(_ application: NSApplication, willContinueUserActivityWithType userActivityType: String) -> Bool {
    AppLifecycle.willContinue(userActivityType)
  }

  func application(
    _ application: NSApplication,
    continue userActivity: NSUserActivity,
    restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
  ) -> Bool {
    AppLifecycle.continueActivity(userActivity)
  }
}
#endif

extension AppDelegate {
  private var storeUnavailable: Bool { MainActor.assumeIsolated { StoreUnavailableWindow.presented } }

  @objc func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { storeUnavailable }

  @objc func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    ShellApp.shouldTerminate()
  }

  @objc func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if storeUnavailable {
      MainActor.assumeIsolated { StoreUnavailableWindow.bringForward() }
      return false
    }
    return ShellApp.reopen(hasVisibleWindows: flag)
  }

  @objc func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
    storeUnavailable ? nil : ShellApp.dockMenu()
  }

  @objc func application(_ sender: NSApplication, delegateHandlesKey key: String) -> Bool {
    !storeUnavailable && ShellScripting.handles(key)
  }

  @objc var appleScriptWindows: [NSObject] { storeUnavailable ? [] : ShellScripting.windows }
  @objc var appleScriptProfiles: [NSObject] { storeUnavailable ? [] : ShellScripting.profiles }
  @objc var version: String { ShellScripting.version }
}

private final class EmptyWindowContent: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
