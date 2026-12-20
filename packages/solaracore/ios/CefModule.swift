import SolaraEngine
#if !SOLARA_NATIVE_ONLY
import ExpoModulesCore
import React
#endif
import AppKit
import IOKit.ps

public enum SolaraCoreEventTaps {
  @MainActor public static var observers: [(String, [String: Any]) -> Void] = []

  @MainActor public static func installCast() {
    SolaraCoreHost.castUIHandler = { name, payload in send(name, payload) }
  }

  static func send(_ name: String, _ payload: [String: Any]) {
    nonisolated(unsafe) let body = payload
    let deliver = { MainActor.assumeIsolated { for observer in observers { observer(name, body) } } }
    if Thread.isMainThread { deliver() } else { DispatchQueue.main.async(execute: deliver) }
  }
}

public final class ModuleEvents: @unchecked Sendable {
  private let lock = NSLock()
  private var callback: ((String, [String: Any]) -> Void)?

  public init() {}

  #if !SOLARA_NATIVE_ONLY
  public func attach(_ module: Module) {
    lock.withLock {
      callback = { [weak module] name, body in module?.sendEvent(name, body) }
    }
  }
  #endif

  public func send(_ name: String, _ body: [String: Any]) {
    let deliver = lock.withLock { callback }
    deliver?(name, body)
  }
}

@MainActor
public enum SolaraCoreLaunch {
  nonisolated static let engine = ModuleEvents()
  nonisolated static let extensions = ModuleEvents()
  nonisolated static let chromeUI = ModuleEvents()
  nonisolated static let webKit = ModuleEvents()
  private static var installed = false

  public static func install() {
    guard !installed else { return }
    installed = true
    let engine = engine
    SolaraCoreEngineBridge.setEventHandler { topic, json in engine.send("onEngineEvent", ["topic": topic, "payload": json]) }
    SolaraCoreTabStrip.setHandler { tx in
      engine.send("onTabStrip", tx)
      SolaraCoreEventTaps.send("tabStrip", tx)
    }
    SolaraCoreServices.downloadsHandler = { download in engine.send("onDownload", download) }
    SolaraCoreHost.eventHandler = { name, payload in
      SolaraCoreEventTaps.send(name, payload)
      switch name {
      case "profileLoaded": engine.send("onProfileLoaded", payload)
      case "permission": engine.send("onPermission", payload)
      case "permissionDismissed": engine.send("onPermissionDismissed", payload)
      case "download": engine.send("onDownload", payload)
      case "contentBlocker": engine.send("onContentBlocker", payload)
      default: break
      }
    }
    SystemState.shared.onChange = { state in engine.send("onSystemState", state) }
    SystemState.shared.start()
    let extensions = extensions
    SolaraCoreServices.extensionsHandler = { name, payload in
      #if DEBUG && SOLARA_PROBES
      if name == "changed" { SolaraCoreEventTaps.send("extensionChanged", payload) }
      #endif
      if name == "changed" { extensions.send("onChanged", payload) }
    }
    let chromeUI = chromeUI
    SolaraCoreHost.chromeUIHandler = { name, payload in
      SolaraCoreEventTaps.send(name, payload)
      switch name {
      case "actionPopup": chromeUI.send("onActionPopup", payload)
      case "actionShortcut": chromeUI.send("onActionShortcut", payload)
      default: break
      }
    }
    let webKit = webKit
    WebKitHub.shared.events = { name, payload in webKit.send(name, payload) }
  }
}

#if !SOLARA_NATIVE_ONLY
public class CefModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraCEF")
    Events("onDownload", "onPermission", "onPermissionDismissed", "onContentBlocker", "onSystemState", "onEngineEvent", "onTabStrip", "onProfileLoaded")

    OnCreate { SolaraCoreLaunch.engine.attach(self) }

    AsyncFunction("notificationControl") { (payload: [String: Any], promise: Promise) in
      MainActor.assumeIsolated { SolaraCoreNotifications.control(payload) { promise.resolve($0) } }
    }.runOnQueue(.main)
    AsyncFunction("notificationDebugSnapshot") { (promise: Promise) in
      MainActor.assumeIsolated { SolaraCoreNotifications.debugSnapshot { promise.resolve($0) } }
    }.runOnQueue(.main)
    AsyncFunction("notificationDebugDisplayed") { (profile: String, origin: String, promise: Promise) in
      MainActor.assumeIsolated { SolaraCoreNotifications.debugDisplayed(profile, origin: origin) { promise.resolve($0) } }
    }.runOnQueue(.main)

    AsyncFunction("engineInfo") { SolaraCoreHost.engineInfo }.runOnQueue(.main)
    AsyncFunction("forwardEngineTopics") { (topics: [String]) in SolaraCoreEngineBridge.forwardTopics(topics) }.runOnQueue(.main)
    AsyncFunction("loadedProfiles") { SolaraCoreHost.loadedProfileNames }.runOnQueue(.main)
    AsyncFunction("ensureProfile") { (profile: String, promise: Promise) in
      SolaraCoreHost.ensureProfile(profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("chromeWindows") { SolaraCoreHost.chromeWindows }.runOnQueue(.main)
    #if DEBUG
    AsyncFunction("devCredentialRevokeBeforeApply") { (on: Bool) in SolaraCoreCredentialGate.setDevRevokeBeforeApply(on) }.runOnQueue(.main)
    AsyncFunction("devCredentialNoteRace") { (promise: Promise) in
      SolaraCoreCredentialGate.devNoteRace("solara-race-fixture", stale: "stale", current: "current", window: "w") { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("devCredentialRouteLeak") { SolaraCoreWebView.devCredentialRouteLeak() }.runOnQueue(.main)
    AsyncFunction("devCredentialRouteRekey") { SolaraCoreWebView.devCredentialRouteRekey() }.runOnQueue(.main)
    AsyncFunction("devCredentialPrunesRemovedTab") { SolaraCoreCredentialGate.devPrunesRemovedTab() }.runOnQueue(.main)
    AsyncFunction("devResolveExternalApp") { (id: String, open: Bool, remember: Bool) in
      SolaraCoreHost.resolveExternalApp(id, open: open, remember: remember)
    }.runOnQueue(.main)
    #endif
    AsyncFunction("devExternalLaunches") { SolaraCoreHost.testExternalLaunches() }.runOnQueue(.main)
    AsyncFunction("devEvents") { (browserId: Int) in SolaraCoreWebView.devEvents(browserId: Int32(browserId)) }.runOnQueue(.main)
    AsyncFunction("devWindowNumber") { (browserId: Int) in SolaraCoreWebView.devWindowNumber(browserId: Int32(browserId)) }.runOnQueue(.main)
    AsyncFunction("devCloseBrowserKeepingWindow") { (browserId: Int) in SolaraCoreWebView.devCloseBrowserKeepingWindow(browserId: Int32(browserId)) }.runOnQueue(.main)
    AsyncFunction("devLiveExtensionViews") { (host: String) in SolaraCoreWebView.devLiveExtensionViews(host) }.runOnQueue(.main)
    AsyncFunction("devPictureInPicture") { SolaraCoreWebView.devPictureInPicture() }.runOnQueue(.main)
    AsyncFunction("devPictureInPictureAction") { (action: String) in SolaraCoreWebView.devPictureInPictureAction(action) }.runOnQueue(.main)
    AsyncFunction("devKeepBrowsersOnClose") { (keep: [Int], failing: [Int]) in
      SolaraCoreWebView.devKeepBrowsersOnClose(keep.map { NSNumber(value: $0) }, failing: failing.map { NSNumber(value: $0) })
    }.runOnQueue(.main)
    AsyncFunction("devKeptOnClose") { (browserId: Int) in SolaraCoreWebView.devKeptOnClose(browserId: Int32(browserId)) }.runOnQueue(.main)
    AsyncFunction("devFailKeptMoves") { (count: Int) in SolaraCoreWebView.devFailKeptMoves(count) }.runOnQueue(.main)
    AsyncFunction("devKeepTabsOnClose") { (count: Int) in SolaraCoreWebView.devKeepTabsOnClose(count) }.runOnQueue(.main)
    #if DEBUG
    AsyncFunction("devRevealProbe") { (action: String, tabId: String, value: String) in
      SolaraCoreWebView.devRevealProbe(action, tabId: tabId, value: value)
    }.runOnQueue(.main)
    #endif
    AsyncFunction("devFocusPage") { (browserId: Int) in SolaraCoreWebView.devFocusPage(browserId: Int32(browserId)) }.runOnQueue(.main)
    AsyncFunction("devWindow") { (windowNumber: Int, action: String) -> String in
      guard let window = NSApp.window(withWindowNumber: windowNumber) else { return "" }
      return ACChromeWindowHost.devAction(action, window: window) ?? ""
    }.runOnQueue(.main)
    AsyncFunction("tabStripCommand") { (id: Int, command: [String: Any]) in
      if SolaraCoreTabStrip.commandsClaimed { return NSLog("[tabs] a script sent a strip command after Swift took over the strip; dropped") }
      SolaraCoreTabStrip.command(id, command: command)
    }
      .runOnQueue(.main)
    AsyncFunction("tabStrips") { SolaraCoreTabStrip.allStrips }.runOnQueue(.main)
    AsyncFunction("chromeTabId") { (browserId: Int) -> Int in
      guard let bridgeId = Int32(exactly: browserId) else { return -1 }
      return Int(SolaraCoreHost.chromeTabId(browserId: bridgeId))
    }.runOnQueue(.main)
    AsyncFunction("components") { (promise: Promise) in SolaraCoreServices.components { promise.resolve($0) } }.runOnQueue(.main)

    AsyncFunction("beginTracing") { (promise: Promise) in SolaraCoreHost.beginTracing { promise.resolve($0) } }.runOnQueue(.main)
    AsyncFunction("endTracing") { (keep: Bool, promise: Promise) in SolaraCoreHost.endTracing(keep: keep) { promise.resolve($0) } }
      .runOnQueue(.main)
    AsyncFunction("isTracing") { SolaraCoreHost.isTracing }.runOnQueue(.main)
    AsyncFunction("setSearchEngineName") { (name: String) in SolaraCoreWebView.setSearchEngineName(name) }.runOnQueue(.main)
    AsyncFunction("setDisplayMediaPicker") { (enabled: Bool) in SolaraCoreWebView.setDisplayMediaPicker(enabled) }.runOnQueue(.main)
    AsyncFunction("setSelectionPopover") { (enabled: Bool) in SolaraCoreWebView.setSelectionPopoverEnabled(enabled) }.runOnQueue(.main)
    AsyncFunction("devPostPeekMouseUp") { (keys: String, tabId: String) in SolaraCoreWebView.devPostPeekMouseUp(keys, over: tabId) }.runOnQueue(.main)
    AsyncFunction("setAutoPictureInPicture") { (enabled: Bool) in SolaraCoreWebView.setAutoPictureInPictureEnabled(enabled) }.runOnQueue(.main)
    AsyncFunction("setVideoUpscaling") { (enabled: Bool) in SolaraCoreWebView.setVideoUpscalingEnabled(enabled) }.runOnQueue(.main)
    AsyncFunction("setVideoUpscalingTestConditions") { (conditions: [String: Bool]) in
      SolaraCoreWebView.setVideoUpscalingTestConditions(conditions.mapValues { NSNumber(value: $0) })
    }.runOnQueue(.main)
    AsyncFunction("videoUpscalingState") { SolaraCoreWebView.videoUpscalingState() }.runOnQueue(.main)
    AsyncFunction("displayMediaSources") { SolaraCoreHost.displayMediaSources }.runOnQueue(.main)
    AsyncFunction("listTasks") { (promise: Promise) in SolaraCoreServices.tasks { promise.resolve($0) } }.runOnQueue(.main)
    AsyncFunction("getWebKitContentBlocker") { (host: String) -> [String: Any] in
      MainActor.assumeIsolated { SolaraCoreSiteControlsBridge.webKitBlockerStatus(host: host) }
    }.runOnQueue(.main)
    AsyncFunction("systemState") { SystemState.shared.snapshot }.runOnQueue(.main)
    Function("inputIdleSeconds") { () -> Double in
      guard NSRunningApplication.current.isActive else { return 3600 }
      return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!)
    }

    AsyncFunction("cancelDownload") { (id: String) in SolaraCoreServices.downloadCommand("cancel", id: id) }.runOnQueue(.main)
    AsyncFunction("pauseDownload") { (id: String) in SolaraCoreServices.downloadCommand("pause", id: id) }.runOnQueue(.main)
    AsyncFunction("resumeDownload") { (id: String) in SolaraCoreServices.downloadCommand("resume", id: id) }.runOnQueue(.main)
    AsyncFunction("keepDownload") { (id: String) in SolaraCoreServices.downloadCommand("keep", id: id) }.runOnQueue(.main)

    AsyncFunction("resolvePermission") { (id: String, result: String, remember: Bool?) in
      SolaraCoreHost.resolvePermission(id, result: result, remember: remember ?? false)
    }.runOnQueue(.main)
    AsyncFunction("getExternalAppAllowances") { (profile: String, promise: Promise) in
      SolaraCoreServices.externalAppAllowances(profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("removeExternalAppAllowance") { (profile: String, origin: String, scheme: String) in
      SolaraCoreServices.removeExternalAppAllowance(profile: profile, origin: origin, scheme: scheme)
    }.runOnQueue(.main)

    AsyncFunction("clearBrowsingData") { (profile: String, types: [String], since: Double?, promise: Promise) in
      SolaraCoreServices.clearBrowsingData(profile: profile, types: types, since: since ?? 0) { promise.resolve(nil) }
    }.runOnQueue(.main)
    AsyncFunction("releaseProfile") { (profile: String) in SolaraCoreHost.releaseProfile(profile) }.runOnQueue(.main)
    AsyncFunction("deleteProfileData") { (profile: String, promise: Promise) in
      SolaraCoreProfileData.delete(profile) { promise.resolve(["remaining": $0]) }
    }.runOnQueue(.main)

    AsyncFunction("fetchFavicon") { (url: String, profile: String, promise: Promise) in
      SolaraCoreFavicons.fetch(url, profile: profile, name: nil) { promise.resolve($0) }
    }.runOnQueue(.main)
    #if DEBUG
    AsyncFunction("devPictureInPictureEnter") { (tabId: String, promise: Promise) in
      Task { @MainActor in promise.resolve(await PictureInPictureCenter.shared.enter(tabID: tabId)) }
    }.runOnQueue(.main)
    AsyncFunction("devPictureInPictureMinimize") {
      MainActor.assumeIsolated { PictureInPictureCenter.shared.minimize() }
    }.runOnQueue(.main)
    AsyncFunction("devPictureInPictureHolder") { () -> String in
      MainActor.assumeIsolated { PictureInPictureCenter.shared.tabID ?? "" }
    }.runOnQueue(.main)
    AsyncFunction("devWebKitBlockerStatus") { (host: String) -> [String: Any] in
      let environment = ProcessInfo.processInfo.environment
      guard environment["SOLARA_BACKGROUND"] == "1", !(environment["SOLARA_DATA_DIR"] ?? "").isEmpty else { return [:] }
      return MainActor.assumeIsolated { SolaraCoreSiteControlsBridge.webKitBlockerStatus(host: host) }
    }.runOnQueue(.main)
    AsyncFunction("devFingerprintProbe") { (name: String, args: String, promise: Promise) in
      let environment = ProcessInfo.processInfo.environment
      guard environment["SOLARA_BACKGROUND"] == "1", !(environment["SOLARA_DATA_DIR"] ?? "").isEmpty,
        ["ac_noise_state", "ac_noise_site_set", "ac_noise_exceptions", "ac_noise_global"].contains(name)
      else { return promise.resolve(#"{"error":"fingerprint probe unavailable"}"#) }
      SolaraCoreEngineBridge.call(name, profile: "", args: args) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("devCanonicalBookmarkURL") { (draftJSON: String) -> [String: Any] in
      let environment = ProcessInfo.processInfo.environment
      guard environment["SOLARA_BACKGROUND"] == "1", !(environment["SOLARA_DATA_DIR"] ?? "").isEmpty else {
        return ["ok": false, "domain": "SolaraCoreBookmarkURLAcceptance", "code": 1]
      }
      do {
        let draft = try JSONDecoder().decode(String.self, from: Data(draftJSON.utf8))
        let value: String? = try SolaraCoreEngineBridge.canonicalBookmarkURL(draft)
        guard let value else {
          return ["ok": false, "domain": "SolaraCoreBookmarkURL", "code": 3]
        }
        return ["ok": true, "url": value, "mainThread": Thread.isMainThread]
      } catch {
        let failure = error as NSError
        return ["ok": false, "domain": failure.domain, "code": failure.code, "mainThread": Thread.isMainThread]
      }
    }.runOnQueue(DispatchQueue.global(qos: .userInitiated))
    #endif
    AsyncFunction("engineCall") { (name: String, profile: String, args: String?, promise: Promise) in
      if ["ac_bookmarks_tree", "ac_bookmarks_apply", "ac_bookmarks_watch"].contains(name) {
        return promise.resolve(#"{"error":"bookmarks are owned by the native coordinator"}"#)
      }
      if !SolaraCoreEngineCalls.engineCalls.contains(name) { return promise.resolve(#"{"error":"not an engine call: \#(name)"}"#) }
      if profile.hasPrefix("incognito") { return promise.resolve(#"{"error":"no engine data for a private profile"}"#) }
      SolaraCoreEngineBridge.call(name, profile: profile, args: args) { promise.resolve($0) }
    }.runOnQueue(.main)

    AsyncFunction("getContentBlocker") { (promise: Promise) in
      SolaraCoreContentBlocker.state { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("setContentBlockerEnabled") { (enabled: Bool, promise: Promise) in
      SolaraCoreContentBlocker.setEnabled(enabled) { CefModule.settle(promise, $0) }
    }.runOnQueue(.main)
    AsyncFunction("setFilterListEnabled") { (id: String, enabled: Bool, promise: Promise) in
      SolaraCoreContentBlocker.setList(id, enabled: enabled) { CefModule.settle(promise, $0) }
    }.runOnQueue(.main)
    AsyncFunction("isContentBlockerAllowed") { (host: String, promise: Promise) in
      SolaraCoreContentBlocker.isAllowed(host: host) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("setContentBlockerAllowed") { (host: String, allowed: Bool, promise: Promise) in
      SolaraCoreContentBlocker.setAllowed(allowed, host: host) { CefModule.settle(promise, $0) }
    }.runOnQueue(.main)
    AsyncFunction("devContentBlockerFailNextMessage") { SolaraCoreContentBlocker.devFailNextMessage() }.runOnQueue(.main)
    AsyncFunction("devContentBlockerDelayNextLoad") { (ms: Double) in SolaraCoreContentBlocker.devDelayNextLoad(ms) }.runOnQueue(.main)

    AsyncFunction("setSiteSetting") { (profile: String, origin: String, type: String, value: String) in
      SolaraCoreServices.setSiteSetting(value, profile: profile, origin: origin, type: type)
    }.runOnQueue(.main)
    AsyncFunction("getSiteSettings") { (profile: String, origin: String, promise: Promise) in
      SolaraCoreServices.siteSettings(profile: profile, origin: origin) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("getSiteSettingsOrigins") { (profile: String, promise: Promise) in
      SolaraCoreServices.siteSettingsOrigins(profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("resetSiteSettings") { (profile: String, origin: String) in
      SolaraCoreServices.resetSiteSettings(profile: profile, origin: origin)
    }.runOnQueue(.main)
    AsyncFunction("clearSiteData") { (profile: String, origin: String, promise: Promise) in
      SolaraCoreServices.clearSiteData(profile: profile, origin: origin) { promise.resolve($0) }
    }.runOnQueue(.main)

    AsyncFunction("setZoom") { (profile: String, host: String, zoom: Double) in
      SolaraCoreServices.setZoom(zoom, profile: profile, host: host)
    }.runOnQueue(.main)
    AsyncFunction("getZoomLevels") { (profile: String, promise: Promise) in
      SolaraCoreServices.zoomLevels(profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)

    AsyncFunction("listPasswords") { (profile: String, promise: Promise) in
      SolaraCoreServices.listPasswords(profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("unlockPasswords") { (profile: String, promise: Promise) in
      SolaraCoreServices.unlockPasswords(profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("getPassword") { (profile: String, origin: String, username: String, promise: Promise) in
      SolaraCoreServices.password(profile: profile, origin: origin, username: username) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("savePassword") { (profile: String, origin: String, username: String, password: String, promise: Promise) in
      SolaraCoreServices.savePassword(profile: profile, origin: origin, username: username, password: password) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("updatePassword") {
      (profile: String, origin: String, username: String, newUsername: String?, newPassword: String?, promise: Promise) in
      SolaraCoreServices.updatePassword(profile: profile, origin: origin, username: username, newUsername: newUsername,
                                    newPassword: newPassword) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("deletePassword") { (profile: String, origin: String, username: String, promise: Promise) in
      SolaraCoreServices.deletePassword(profile: profile, origin: origin, username: username) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("getNeverSavePasswordOrigins") { (profile: String, promise: Promise) in
      SolaraCoreServices.neverSaveOrigins(profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("allowSavingPasswords") { (profile: String, origin: String, promise: Promise) in
      SolaraCoreServices.allowSaving(profile: profile, origin: origin) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("exportPasswords") { (profile: String, promise: Promise) in
      SolaraCoreServices.exportPasswords(profile: profile, path: nil) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("getPasswordAutofill") { (profile: String) in
      SolaraCoreServices.boolPreference("credentials_enable_service", profile: profile)
    }.runOnQueue(.main)
    AsyncFunction("setPasswordAutofill") { (profile: String, enabled: Bool) in
      SolaraCoreServices.setBoolPreference("credentials_enable_service", value: enabled, profile: profile)
    }.runOnQueue(.main)
    AsyncFunction("sleepExceptions") { (profile: String) in
      SolaraCoreServices.sleepExceptions(profile: profile)
    }.runOnQueue(.main)
    AsyncFunction("setSleepExceptions") { (profile: String, patterns: [String]) in
      SolaraCoreServices.setSleepExceptions(patterns, profile: profile)
    }.runOnQueue(.main)

    AsyncFunction("getAutofillSettings") { (profile: String) in
      [
        "addresses": SolaraCoreServices.boolPreference("autofill.profile_enabled", profile: profile),
        "cards": SolaraCoreServices.boolPreference("autofill.credit_card_enabled", profile: profile),
      ]
    }.runOnQueue(.main)
    AsyncFunction("setAutofillSettings") { (profile: String, addresses: Bool?, cards: Bool?) in
      if let addresses { SolaraCoreServices.setBoolPreference("autofill.profile_enabled", value: addresses, profile: profile) }
      if let cards { SolaraCoreServices.setBoolPreference("autofill.credit_card_enabled", value: cards, profile: profile) }
    }.runOnQueue(.main)
    AsyncFunction("listAddresses") { (profile: String, promise: Promise) in
      SolaraCoreServices.addresses(profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("saveAddress") { (profile: String, address: [String: Any], promise: Promise) in
      SolaraCoreServices.saveAddress(address, profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("listCards") { (profile: String, promise: Promise) in
      SolaraCoreServices.cards(profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("saveCard") { (profile: String, card: [String: Any], number: String?, promise: Promise) in
      SolaraCoreServices.saveCard(card, number: number, profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("deleteAutofillEntry") { (profile: String, id: String, promise: Promise) in
      SolaraCoreServices.deleteAutofillEntry(id, profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)
    AsyncFunction("revealCardNumber") { (profile: String, id: String, promise: Promise) in
      SolaraCoreServices.revealCardNumber(id, profile: profile) { promise.resolve($0) }
    }.runOnQueue(.main)

    View(CefWebView.self) {
      Events(CefWebView.events)

      Prop("url") { (view: CefWebView, url: String?) in view.browser.initialURL = url }
      Prop("profile") { (view: CefWebView, profile: String?) in view.browser.profile = profile ?? "" }
      Prop("adoptId") { (view: CefWebView, id: String?) in view.browser.adoptId = id }
      Prop("transferKey") { (view: CefWebView, key: String?) in view.browser.transferKey = key }
      Prop("pageContext") { (view: CefWebView, context: [String: Any]?) in view.pageContext = context ?? [:] }
      Prop("standalone") { (view: CefWebView, standalone: Bool?) in view.browser.standalone = standalone ?? false }
      Prop("temporary") { (view: CefWebView, temporary: Bool?) in view.browser.temporary = temporary ?? false }
      Prop("temporarySource") { (view: CefWebView, source: String?) in view.browser.temporarySource = source }
      Prop("extensionHost") { (view: CefWebView, kind: String?) in view.browser.extensionHost = kind }
      Prop("visible") { (view: CefWebView, visible: Bool?) in view.browser.visible = visible ?? true }
      Prop("warm") { (view: CefWebView, warm: Bool?) in view.browser.warm = warm ?? false }
      Prop("neighbour") { (view: CefWebView, neighbour: Bool?) in view.browser.neighbour = neighbour ?? false }
      Prop("pageBackgroundColor") { (view: CefWebView, color: NSColor?) in view.browser.pageBackgroundColor = color }
      Prop("pageColor") { (view: CefWebView, color: String?) in view.browser.pageColor = color }
      Prop("contentsBackgroundColor") { (view: CefWebView, color: NSColor?) in view.browser.contentsBackgroundColor = color }
      Prop("shownUrl") { (view: CefWebView, url: String?) in view.browser.shownURL = url }
      Prop("autoPictureInPicture") { (view: CefWebView, enabled: Bool?) in
        view.browser.autoPictureInPicture = enabled ?? false
      }

      AsyncFunction("loadUrl") { (view: CefWebView, url: String, userInitiated: Bool?, promise: Promise) in view.call("loadUrl", [url, userInitiated ?? false], promise) }.runOnQueue(.main)
      AsyncFunction("goBack") { (view: CefWebView, promise: Promise) in view.call("goBack", [], promise) }.runOnQueue(.main)
      AsyncFunction("goForward") { (view: CefWebView, promise: Promise) in view.call("goForward", [], promise) }.runOnQueue(.main)
      AsyncFunction("goToOffset") { (view: CefWebView, offset: Int, promise: Promise) in view.call("goToOffset", [offset], promise) }.runOnQueue(.main)
      AsyncFunction("reload") { (view: CefWebView, promise: Promise) in view.call("reload", [], promise) }.runOnQueue(.main)
      AsyncFunction("forceReload") { (view: CefWebView, promise: Promise) in view.call("forceReload", [], promise) }.runOnQueue(.main)
      AsyncFunction("stopLoading") { (view: CefWebView, promise: Promise) in view.call("stopLoading", [], promise) }.runOnQueue(.main)
      AsyncFunction("focus") { (view: CefWebView, promise: Promise) in view.call("focus", [], promise) }.runOnQueue(.main)
      AsyncFunction("setMuted") { (view: CefWebView, muted: Bool, promise: Promise) in view.call("setMuted", [muted], promise) }.runOnQueue(.main)
      AsyncFunction("zoomStep") { (view: CefWebView, direction: Int, promise: Promise) in view.call("zoomStep", [direction], promise) }.runOnQueue(.main)
      AsyncFunction("find") { (view: CefWebView, text: String, forward: Bool, findNext: Bool, promise: Promise) in view.call("find", [text, forward, findNext], promise) }.runOnQueue(.main)
      AsyncFunction("stopFinding") { (view: CefWebView, clear: Bool, promise: Promise) in view.call("stopFinding", [clear], promise) }.runOnQueue(.main)
      AsyncFunction("print") { (view: CefWebView, promise: Promise) in view.call("print", [], promise) }.runOnQueue(.main)
      AsyncFunction("runPageCommand") { (view: CefWebView, name: String, promise: Promise) in view.call("runPageCommand", [name], promise) }.runOnQueue(.main)
      AsyncFunction("showDevTools") { (view: CefWebView, panel: String?, promise: Promise) in view.call("showDevTools", [panel as Any? ?? NSNull()], promise) }.runOnQueue(.main)
      AsyncFunction("executeJavaScript") { (view: CefWebView, code: String, promise: Promise) in view.call("executeJavaScript", [code], promise) }.runOnQueue(.main)
      AsyncFunction("evaluate") { (view: CefWebView, code: String, promise: Promise) in view.call("evaluate", [code], promise) }.runOnQueue(.main)
      AsyncFunction("navigationEntries") { (view: CefWebView, promise: Promise) in view.call("navigationEntries", [], promise) }.runOnQueue(.main)
      AsyncFunction("capturePicture") { (view: CefWebView, scale: Double, promise: Promise) in view.call("capturePicture", [scale], promise) }.runOnQueue(.main)
      AsyncFunction("downloadFavicon") { (view: CefWebView, url: String, promise: Promise) in view.call("downloadFavicon", [url], promise) }.runOnQueue(.main)
      AsyncFunction("downloadImage") { (view: CefWebView, url: String, maxPixels: Int, promise: Promise) in view.call("downloadImage", [url, maxPixels], promise) }.runOnQueue(.main)
      AsyncFunction("mediaCommand") { (view: CefWebView, action: String, seconds: Double?, promise: Promise) in view.call("mediaCommand", [action, seconds ?? 0], promise) }.runOnQueue(.main)
      AsyncFunction("requestPictureInPicture") { (view: CefWebView, clickAt: Double?, control: Int?, promise: Promise) in view.call("requestPictureInPicture", [clickAt ?? 0, control ?? 0], promise) }.runOnQueue(.main)
      AsyncFunction("takeControlPress") { (view: CefWebView, clickAt: Double?, control: Int?, promise: Promise) in view.call("takeControlPress", [clickAt ?? 0, control ?? 0], promise) }.runOnQueue(.main)
      AsyncFunction("exitPictureInPicture") { (view: CefWebView, promise: Promise) in view.call("exitPictureInPicture", [], promise) }.runOnQueue(.main)
      AsyncFunction("getSecurityInfo") { (view: CefWebView, promise: Promise) in view.call("getSecurityInfo", [], promise) }.runOnQueue(.main)
      AsyncFunction("pageCookies") { (view: CefWebView, urls: [String], promise: Promise) in view.call("pageCookies", [urls], promise) }.runOnQueue(.main)
      AsyncFunction("openBlockedPopup") { (view: CefWebView, id: String, always: Bool?, promise: Promise) in view.call("openBlockedPopup", [id, always ?? false], promise) }.runOnQueue(.main)
      AsyncFunction("clearSiteData") { (view: CefWebView, promise: Promise) in view.call("clearSiteData", [], promise) }.runOnQueue(.main)
      AsyncFunction("executeExtensionAction") { (view: CefWebView, extensionId: String, promise: Promise) in view.call("executeExtensionAction", [extensionId], promise) }.runOnQueue(.main)
      AsyncFunction("resolveDisplayMedia") { (view: CefWebView, id: String, sourceId: String?, audio: Bool, promise: Promise) in view.call("resolveDisplayMedia", [id, sourceId as Any? ?? NSNull(), audio], promise) }.runOnQueue(.main)
      AsyncFunction("mediaCaptureSourceId") { (view: CefWebView, promise: Promise) in view.call("mediaCaptureSourceId", [], promise) }.runOnQueue(.main)
      AsyncFunction("resolveUnresponsive") { (view: CefWebView, terminate: Bool, promise: Promise) in view.call("resolveUnresponsive", [terminate], promise) }.runOnQueue(.main)
      AsyncFunction("discard") { (view: CefWebView, unload: Bool?, promise: Promise) in view.call("discard", [unload ?? false], promise) }.runOnQueue(.main)
      AsyncFunction("reasonsNotToSleep") { (view: CefWebView, promise: Promise) in view.call("reasonsNotToSleep", [], promise) }.runOnQueue(.main)
      AsyncFunction("sleepIfEligible") { (view: CefWebView, waivingPinned: Bool, promise: Promise) in view.call("sleepIfEligible", [waivingPinned], promise) }.runOnQueue(.main)
      AsyncFunction("setFrozen") { (view: CefWebView, frozen: Bool, promise: Promise) in view.call("setFrozen", [frozen], promise) }.runOnQueue(.main)

      OnViewDidUpdateProps { (view: CefWebView) in view.propsDidUpdate() }
    }
  }

  static func settle(_ promise: Promise, _ error: String?) {
    if let error { promise.reject("ERR_CONTENT_BLOCKER", error) } else { promise.resolve(nil) }
  }
}

final class CefWebView: ExpoView, SolaraCoreWebViewDelegate, @preconcurrency RCTInvalidating {
  static let events = PageEvents.names

  let browser = SolaraCoreWebView(frame: .zero)

  let onPageCreated = EventDispatcher()
  let onNavigationChange = EventDispatcher()
  let onFavicon = EventDispatcher()
  let onMedia = EventDispatcher()
  let onNowPlaying = EventDispatcher()
  let onMediaAccess = EventDispatcher()
  let onOpenWindow = EventDispatcher()
  let onPopupBlocked = EventDispatcher()
  let onFindResult = EventDispatcher()
  let onFullscreen = EventDispatcher()
  let onStatus = EventDispatcher()
  let onCrashed = EventDispatcher()
  let onUnresponsive = EventDispatcher()
  let onResponsive = EventDispatcher()
  let onLoadError = EventDispatcher()
  let onSecurity = EventDispatcher()
  let onZoom = EventDispatcher()
  let onContentBlocked = EventDispatcher()
  let onDownloadNavigation = EventDispatcher()
  let onPictureInPicture = EventDispatcher()
  let onActivateRequest = EventDispatcher()
  let onWindowClose = EventDispatcher()
  let onCommand = EventDispatcher()
  let onPageFocus = EventDispatcher()
  let onPagePress = EventDispatcher()
  let onPageMessage = EventDispatcher()
  let onReady = EventDispatcher()
  let onDiscarded = EventDispatcher()
  let onTabStrip = EventDispatcher()
  let onPreferredSize = EventDispatcher()

  var pageContext: [String: Any] = [:]

  private var propsReady = false
  private var attachment: RNPageAttachment?
  private var invalidated = false
  private var mounted = false

  required init(appContext: AppContext? = nil) {
    super.init(appContext: appContext)
    browser.delegate = self
    wantsLayer = true
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    browser.frame = bounds
  }

  func propsDidUpdate() {
    propsReady = true
    syncAttachment()
  }

  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    guard superview != nil else { return }
    if propsReady { syncAttachment() }
  }

  func invalidate() {
    guard !invalidated else { return }
    invalidated = true
    RNPageEventTap.detach(attachment)
  }

  private func syncAttachment() {
    guard !invalidated, superview != nil else { return }
    attachment = RNPageEventTap.attach(owner: self, page: browser, tabId: browser.transferKey,
      engine: "chromium", profile: browser.profile, context: pageContext, previous: attachment) { [weak self] name, payload in
        self?.dispatchers[name]?(payload)
      }
    guard !mounted, attachment?.allowsStart != false else { return }
    RNPageEventTap.start(attachment: attachment) { [self] in
      mounted = true
      browser.frame = bounds
      addSubview(browser)
    }
  }

  func call(_ method: String, _ args: [Any], _ promise: Promise) {
    RNPageEventTap.call(attachment: attachment, page: browser, transferKey: browser.transferKey, propsReady: propsReady, method: method, args: args,
      resolve: { @MainActor in promise.resolve($0) }, reject: { @MainActor in promise.reject($0, $1) })
  }

  deinit {
    browser.closeBrowser()
  }

  private lazy var dispatchers = PageEvents.dispatchers(of: self, as: EventDispatcher.self)

  func webView(_ view: SolaraCoreWebView, event name: String, payload: [String: Any]) {
    guard let prop = PageEvents.props[name] else { return }
    RNPageEventTap.forward(attachment: attachment, name: prop, payload: payload) { [weak self] body in
      self?.dispatchers[prop]?(body)
    }
  }
}
#endif

@MainActor
public enum SolaraPowerState {
  public static var snapshot: [String: Any] { SystemState.shared.snapshot }

  public static func start() { SystemState.shared.start() }
}

final class SystemState {
  static let shared = SystemState()
  var onChange: (([String: Any]) -> Void)?
  private var memoryPressure = "normal"
  private var memorySource: DispatchSourceMemoryPressure?
  private var powerSource: CFRunLoopSource?
  private var lowPowerObserver: NSObjectProtocol?

  var snapshot: [String: Any] {
    let battery = SystemState.battery()
    return [
      "onBattery": battery.onBattery,
      "batteryLevel": battery.level as Any,
      "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
      "memoryPressure": memoryPressure,
      "physicalMemory": Double(ProcessInfo.processInfo.physicalMemory),
    ]
  }

  func start() {
    guard memorySource == nil else { return }
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
    source.setEventHandler { [weak self, weak source] in
      guard let self, let event = source?.data else { return }
      self.memoryPressure = event.contains(.critical) ? "critical" : event.contains(.warning) ? "warning" : "normal"
      self.changed()
    }
    source.resume()
    memorySource = source

    let context = Unmanaged.passUnretained(self).toOpaque()
    if let loop = IOPSNotificationCreateRunLoopSource({ context in
      guard let context else { return }
      Unmanaged<SystemState>.fromOpaque(context).takeUnretainedValue().changed()
    }, context)?.takeRetainedValue() {
      CFRunLoopAddSource(CFRunLoopGetMain(), loop, .defaultMode)
      powerSource = loop
    }
    lowPowerObserver = NotificationCenter.default.addObserver(
      forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
    ) { [weak self] _ in self?.changed() }
  }

  private func changed() {
    let state = snapshot
    SolaraCoreEventTaps.send("systemState", state)
    if Thread.isMainThread { onChange?(state) } else { DispatchQueue.main.async { self.onChange?(state) } }
  }

  private static func battery() -> (onBattery: Bool, level: Double?) {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return (false, nil) }
    let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
    var level: Double?
    let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
    for source in sources {
      guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
        description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
        let current = description[kIOPSCurrentCapacityKey] as? Double,
        let max = description[kIOPSMaxCapacityKey] as? Double, max > 0
      else { continue }
      level = current / max
    }
    return (providing == kIOPMBatteryPowerKey, level)
  }
}

#if SOLARA_PROBES
#if DEBUG
@MainActor
public enum PageMuteRead {
  public static func snapshot(_ id: String, webKit: Bool, clear: Bool) async -> [String: Any] {
    guard SolaraCoreTestHooksAllowed() else { return [:] }
    if !webKit { return SolaraCoreWebView.devPageMute(id, clear: clear) }
    guard let tab = WebKitHub.shared.liveTab(id), let view = tab.webView else { return [:] }
    if clear {
      tab.setMuted(false)
      tab.delegate?.webKitTab(tab, event: "media", payload: ["playing": !view.playingFrames.isEmpty, "muted": false])
    }
    let element: String? = await withCheckedContinuation { reply in
      tab.evaluate("post('result', String(document.querySelector('audio')?.muted))") { reply.resume(returning: $0) }
    }
    return ["engine": "webkit", "muted": view.pageMuted, "element": element ?? ""]
  }
}
#endif

@MainActor
public enum SavedLoginRead {
  public static func exists(origin: String, username: String) async -> Bool {
    await withCheckedContinuation { continuation in
      SolaraCoreServices.listPasswords(profile: "") { result in
        let rows = result["passwords"] as? [[String: Any]] ?? []
        let exists = rows.contains { row in
          let savedOrigin = (row["origin"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
          return savedOrigin == origin && row["username"] as? String == username
        }
        continuation.resume(returning: exists)
      }
    }
  }
}
#endif

#if SOLARA_PROBES
@MainActor
public enum WindowAccessibilityRead {
  public static func shortcutFields(windowNumber: Int) -> [[String: Any]] {
    guard let window = NSApp.window(withWindowNumber: windowNumber), let root = window.contentView else { return [] }
    var result: [[String: Any]] = []
    var visited = 0
    func walk(_ view: NSView, depth: Int) {
      guard depth <= 40, visited < 2048, result.count < 64 else { return }
      visited += 1
      guard !view.isHiddenOrHasHiddenAncestor, !NSStringFromClass(type(of: view)).contains("RenderWidgetHostView"), !(view is NSSecureTextField), !NSStringFromClass(type(of: view)).contains("Secure") else { return }
      if let role = view.accessibilityRole(), [NSAccessibility.Role.textField, .textArea].contains(role) {
        let label = String((view.accessibilityLabel() ?? "").prefix(512))
        let value = (view as? NSTextField)?.stringValue ?? view.accessibilityValue() as? String ?? ""
        result.append(["role": role.rawValue, "label": label, "value": String(value.prefix(512))])
      }
      for child in view.subviews { walk(child, depth: depth + 1) }
    }
    walk(root, depth: 0)
    return result
  }

  public static func textFieldCount(windowNumber: Int) -> Int? {
    guard let window = NSApp.window(withWindowNumber: windowNumber),
      let listing = ACChromeWindowHost.devAction("ax", window: window) else { return nil }
    return listing.split(separator: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("AXTextField") }.count
  }
}
#endif

#if SOLARA_PROBES
@MainActor
public enum WindowPointRead {
  public static func samples(windowNumber: Int, points: [[Double]], labels: Bool) -> [[String: Any]] {
    guard let window = NSApp.window(withWindowNumber: windowNumber) else { return [] }
    var rows: [[String: Any]] = []
    for point in points {
      let position = "\(point[0]),\(point[1])"
      var row: [String: Any] = ["x": point[0], "y": point[1]]
      if labels {
        row["tip"] = ACChromeWindowHost.devAction("tip:" + position, window: window) ?? ""
        row["ax"] = ACChromeWindowHost.devAction("ax:" + position, window: window) ?? ""
      } else {
        row["hit"] = ACChromeWindowHost.devAction("hit:" + position, window: window) ?? ""
      }
      rows.append(row)
    }
    return rows
  }
}
#endif

#if SOLARA_PROBES
public enum VideoUpscalingRead {
  public static func snapshot() -> [String: Any] { SolaraCoreWebView.videoUpscalingState() as? [String: Any] ?? [:] }
}
#endif

#if SOLARA_PROBES
import ObjectiveC

@MainActor
private enum WindowDragCounter {
  static var installed = false
  static var count = 0

  static func snapshot() -> Int {
    if !installed {
      installed = true
      for name in ["performWindowDragWithEvent:", "performWindowDragWithEvent:completionHandler:"] {
        let selector = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { continue }
        let original = method_getImplementation(method)
        if name.hasSuffix("Handler:") {
          let block: @convention(block) (NSWindow, NSEvent, AnyObject?) -> Void = { window, event, completion in
            MainActor.assumeIsolated { count += 1 }
            typealias Call = @convention(c) (AnyObject, Selector, NSEvent, AnyObject?) -> Void
            unsafeBitCast(original, to: Call.self)(window, selector, event, completion)
          }
          method_setImplementation(method, imp_implementationWithBlock(block))
        } else {
          let block: @convention(block) (NSWindow, NSEvent) -> Void = { window, event in
            MainActor.assumeIsolated { count += 1 }
            typealias Call = @convention(c) (AnyObject, Selector, NSEvent) -> Void
            unsafeBitCast(original, to: Call.self)(window, selector, event)
          }
          method_setImplementation(method, imp_implementationWithBlock(block))
        }
      }
    }
    return count
  }
}

@MainActor
public enum WindowDragRead {
  public static var count: Int { WindowDragCounter.snapshot() }
}
#endif

#if SOLARA_PROBES
@MainActor
public enum DragPointRead {
  public static func hit(windowNumber: Int, x: Double, y: Double) -> String? {
    guard let window = NSApp.window(withWindowNumber: windowNumber) else { return nil }
    return ACChromeWindowHost.devAction("hit:\(x),\(y)", window: window).map { String($0.prefix(4096)) }
  }
}
#endif
