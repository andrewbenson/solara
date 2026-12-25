import AppKit
import SolaraCore
import SolaraModel
import SolaraSettingsAdapter
import SolaraShell
import SolaraStore
import SolaraStoreAdapter
import SolaraSyncAdapter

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
      await SyncDriver.pauseForApplicationQuit()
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
    ShellApp.resumeAfterQuitCancellation = SyncDriver.resumeAfterApplicationQuit
    SyncDriver.bindSyncStore(available: {
      NativeStore.ownsWorkspace && !NativeStore.safeMode
    }, storeFence: {
      guard let store = NativeStore.shared, NativeStore.ownsWorkspace, !NativeStore.safeMode else { return nil }
      return { NativeStore.shared === store && NativeStore.ownsWorkspace && !NativeStore.safeMode }
    }, checkpoint: {
      guard let store = NativeStore.shared, NativeStore.ownsWorkspace,
        store.flush(timeout: 0.5) == .saved else { return nil }
      return { NativeStore.shared === store && NativeStore.ownsWorkspace && !NativeStore.safeMode }
    })
    SyncDriver.bindNativeSyncAdapters(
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
    let origin = SolaraCoreHost.takeLinkOrigin()
    let sourceApp = NSAppleEventManager.shared().currentAppleEvent != nil ? SolaraCoreHost.senderOfCurrentAppleEvent() : SolaraCoreHost.takeLaunchLinkSender()
    NativeHooks.start()
    NativeLaunchScheduler.prepareApplicationURLs()
    OpenURLInbox.receiveFromOutside(urls, sourceApp: sourceApp, origin: origin)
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
