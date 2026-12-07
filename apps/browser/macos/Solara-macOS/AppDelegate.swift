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

final class AppDelegate: ExpoAppDelegate {
  private var reactNativeDelegate: ExpoReactNativeFactoryDelegate?
  private(set) var reactNativeFactory: RCTReactNativeFactory?
  private var storeUnavailable: Bool { MainActor.assumeIsolated { StoreUnavailableWindow.presented } }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    #if SOLARA_PROBES
    MainActor.assumeIsolated { ProbeHost.start() }
    #endif
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    let startsReactNativeAnyway = environment["SOLARA_TEST_START_RN_WHEN_UNAVAILABLE"] == "1" && environment["SOLARA_DATA_DIR"]?.isEmpty == false
    #else
    let startsReactNativeAnyway = false
    #endif
    if !startsReactNativeAnyway, MainActor.assumeIsolated({ StoreUnavailableWindow.presentIfLaunchFailed(handedOff: NativeStore.handedOff) }) { return }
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
    WindowHost.makeContentView = { [weak factory] windowId in
      (factory?.rootViewFactory as? ExpoReactRootViewFactory)?.superView(
        withModuleName: "main", initialProperties: ["windowId": windowId, "kind": WindowHost.openingKinds[windowId] ?? "browser"], launchOptions: nil) ?? WindowRootWithoutReactNative()
    }
    if let factory {
      WindowHost.makeRootView = { [weak factory] module, props in
        (factory?.rootViewFactory as? ExpoReactRootViewFactory)?.superView(
          withModuleName: module, initialProperties: props, launchOptions: nil)
      }
    }
    NativeLaunchScheduler.install()
    NativeSidebarPositionSupport.install()
    NativeHooks.start()
    if let factory {
      factory.rootViewFactory.initializeReactHost(launchOptions: nil)
    } else if ProcessInfo.processInfo.environment[ReactNativeLaunch.variable] == "0" {
      NSLog("[launch] React Native is off: %@=0", ReactNativeLaunch.variable)
    } else {
      NSLog("[launch] React Native is off: native window layout")
    }

    super.applicationDidFinishLaunching(notification)
  }

  private func startReactNativeFactory() -> ExpoReactNativeFactory {
    let delegate = ReactNativeDelegate()
    let factory = ExpoReactNativeFactory(delegate: delegate)
    delegate.dependencyProvider = RCTAppDependencyProvider()
    reactNativeDelegate = delegate
    reactNativeFactory = factory
    bindReactNativeFactory(factory)
    return factory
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
    super.applicationWillTerminate(notification)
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
    return userActivityType == NSUserActivityTypeBrowsingWeb || super.application(application, willContinueUserActivityWithType: userActivityType)
  }

  override func application(
    _ application: NSApplication,
    continue userActivity: NSUserActivity,
    restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
  ) -> Bool {
    if storeUnavailable { return false }
    return Handoff.continue(userActivity) || super.application(application, continue: userActivity, restorationHandler: restorationHandler)
  }

  func application(_ sender: NSApplication, delegateHandlesKey key: String) -> Bool {
    !storeUnavailable && ShellScripting.handles(key)
  }

  @objc var appleScriptWindows: [NSObject] { storeUnavailable ? [] : ShellScripting.windows }
  @objc var appleScriptProfiles: [NSObject] { storeUnavailable ? [] : ShellScripting.profiles }
  @objc var version: String { ShellScripting.version }
}

final class ReactNativeDelegate: ExpoReactNativeFactoryDelegate {
  override func sourceURL(for bridge: RCTBridge) -> URL? {
    bridge.bundleURL ?? bundleURL()
  }

  override func bundleURL() -> URL? {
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

private final class WindowRootWithoutReactNative: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
