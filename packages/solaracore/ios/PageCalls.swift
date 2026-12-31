import AppKit

extension SolaraCoreWebView {
  public static func updateAutoPictureInPicture(_ enabled: Bool) {
    WebKitHub.shared.autoPictureInPicture = enabled
    setAutoPictureInPictureEnabled(enabled)
  }
}

public enum PageEvents {
  public static let props: [String: String] = [
    "constructorCaptured": "onPageConstructorCaptured",
    "requestAccepted": "onPageRequestAccepted",
    "physicalPage": "onPagePhysical",
    "execution": "onPageExecution",
    "created": "onPageCreated",
    "navigation": "onNavigationChange",
    "documentCommitted": "onDocumentCommitted",
    "progress": "onProgress",
    "pageLoadStarted": "onPageLoadStarted",
    "favicon": "onFavicon",
    "media": "onMedia",
    "nowPlaying": "onNowPlaying",
    "mediaAccess": "onMediaAccess",
    "openWindow": "onOpenWindow",
    "popupBlocked": "onPopupBlocked",
    "find": "onFindResult",
    "fullscreen": "onFullscreen",
    "status": "onStatus",
    "crashed": "onCrashed",
    "unresponsive": "onUnresponsive",
    "responsive": "onResponsive",
    "loadError": "onLoadError",
    "security": "onSecurity",
    "zoom": "onZoom",
    "contentBlocked": "onContentBlocked",
    "downloadNavigation": "onDownloadNavigation",
    "pictureInPicture": "onPictureInPicture",
    "activateRequest": "onActivateRequest",
    "displayMediaRequest": "onDisplayMediaRequest",
    "windowClose": "onWindowClose",
    "command": "onCommand",
    "focus": "onPageFocus",
    "pagePress": "onPagePress",
    "pageMessage": "onPageMessage",
    "ready": "onReady",
    "discarded": "onDiscarded",
    "passwordPrompt": "onPasswordPrompt",
    "autofillPrompt": "onAutofillPrompt",
    "tabStrip": "onTabStrip",
    "externalApp": "onExternalApp",
    "preferredSize": "onPreferredSize",
  ]

  public static let nativeOnly: Set<String> = ["onExternalApp", "onPasswordPrompt", "onAutofillPrompt", "onProgress", "onPageLoadStarted"]

  public static let names: [String] = props.values.filter { !nativeOnly.contains($0) && $0 != "onPagePhysical" && $0 != "onPageExecution" && $0 != "onPageRequestAccepted" && $0 != "onPageConstructorCaptured" }.sorted()

  static func dispatchers<Dispatcher>(of view: Any, as _: Dispatcher.Type) -> [String: Dispatcher] {
    var out: [String: Dispatcher] = [:]
    for child in Mirror(reflecting: view).children {
      if let label = child.label, let dispatcher = child.value as? Dispatcher { out[label] = dispatcher }
    }
    return out
  }
}

public enum PageCallError: Error {
  case argument(String, Int)
}

struct PageArgs {
  let method: String
  let values: [Any]

  func optional(_ i: Int) -> Any? {
    guard i < values.count, !(values[i] is NSNull) else { return nil }
    return values[i]
  }

  func string(_ i: Int) -> String? { optional(i) as? String }
  func bool(_ i: Int) -> Bool? { (optional(i) as? NSNumber)?.boolValue }
  func double(_ i: Int) -> Double? { (optional(i) as? NSNumber)?.doubleValue }
  func int(_ i: Int) -> Int? { (optional(i) as? NSNumber)?.intValue }

  func required<T>(_ i: Int, _ read: (Int) -> T?) throws -> T {
    guard let value = read(i) else { throw PageCallError.argument(method, i) }
    return value
  }

  func string(required i: Int) throws -> String { try required(i, string) }
  func bool(required i: Int) throws -> Bool { try required(i, bool) }
  func double(required i: Int) throws -> Double { try required(i, double) }
  func int(required i: Int) throws -> Int { try required(i, int) }
  func strings(required i: Int) throws -> [String] { try required(i) { optional($0) as? [String] } }
}

@MainActor
public enum PageCalls {
  public typealias Resolve = (Any?) -> Void
  public typealias Reject = (_ code: String, _ message: String) -> Void

  public static func prepareTransfer(_ tabId: String) {
    SolaraCoreWebView.prepareTransfer(tabId)
    if WebKitHub.shared.liveTab(tabId) != nil { WebKitHub.shared.prepareTransfer(tabId) }
  }

  private struct HostTransfer {
    let generation = UUID()
    let engine: String
    let profile: String
  }

  private static var hostTransfers: [String: HostTransfer] = [:]

  public static func prepareHostTransfer(_ page: NSView, tabId: String, engine: String, profile: String) {
    if let browser = page as? SolaraCoreWebView {
      guard browser.prepareHostTransfer() else { return }
    } else if let tab = page as? WebKitTab {
      guard tab.webView != nil else { return }
      WebKitHub.shared.prepareTransfer(tabId)
    } else {
      return
    }
    let pending = HostTransfer(engine: engine, profile: profile)
    hostTransfers[tabId] = pending
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
      guard hostTransfers[tabId]?.generation == pending.generation else { return }
      releaseHostTransfer(tabId)
    }
  }

  public static func admitHostTransfer(_ tabId: String, engine: String, profile: String) {
    guard let pending = hostTransfers[tabId], pending.engine != engine || pending.profile != profile else { return }
    releaseHostTransfer(tabId)
  }

  private static func releaseHostTransfer(_ tabId: String) {
    guard let pending = hostTransfers.removeValue(forKey: tabId) else { return }
    if pending.engine == "webkit" { WebKitHub.shared.releaseTransfer(tabId) }
    else { SolaraCoreWebView.releaseTransfer(tabId) }
  }

  public static let methods: Set<String> = [
    "loadUrl", "goBack", "goForward", "goToOffset", "reload", "forceReload", "stopLoading", "focus", "setMuted",
    "zoomStep", "find", "stopFinding", "print", "runPageCommand", "showDevTools", "executeJavaScript", "evaluate",
    "navigationEntries", "capturePicture", "downloadFavicon", "downloadImage", "mediaCommand",
    "requestPictureInPicture", "takeControlPress", "exitPictureInPicture", "getSecurityInfo", "pageCookies",
    "openBlockedPopup", "clearSiteData", "answerPasswordOffer", "answerAutofillOffer", "executeExtensionAction",
    "resolveDisplayMedia", "mediaCaptureSourceId", "resolveUnresponsive", "discard", "setFrozen", "reasonsNotToSleep",
    "sleepIfEligible",
  ]
  public static let nativeOnlyMethods: Set<String> = ["answerPasswordOffer", "answerAutofillOffer"]

  public static func run(_ page: NSView, _ method: String, _ args: [Any], freshNavigationAfterTransfer: Bool = false, resolve: @escaping Resolve, reject: @escaping Reject) {
    let a = PageArgs(method: method, values: args)
    guard methods.contains(method) else { return reject("ERR_PAGE_METHOD", "no page method \(method)") }
    do {
      switch page {
      case let web as SolaraCoreWebView: try engine(web, method, a, freshNavigationAfterTransfer, resolve)
      case let tab as WebKitTab: try webKit(tab, method, a, resolve)
      default: reject("ERR_NO_PAGE", "no page view for \(method)")
      }
    } catch PageCallError.argument(let name, let index) {
      reject("ERR_PAGE_ARGS", "\(name): argument \(index) is missing or of the wrong type")
    } catch {
      reject("ERR_PAGE_CALL", "\(method): \(error)")
    }
  }

  private static func engine(_ web: SolaraCoreWebView, _ method: String, _ a: PageArgs, _ freshNavigationAfterTransfer: Bool, _ resolve: @escaping Resolve) throws {
    switch method {
    case "loadUrl": web.loadURL(try a.string(required: 0), userInitiated: a.bool(1) ?? false, freshNavigationAfterTransfer: freshNavigationAfterTransfer)
    case "goBack": web.goBack()
    case "goForward": web.goForward()
    case "goToOffset": web.go(toHistoryOffset: try a.int(required: 0))
    case "reload": web.reload()
    case "forceReload": web.reloadIgnoringCache()
    case "stopLoading": web.stopLoading()
    case "focus": web.focusPage()
    case "setMuted": web.setMuted(try a.bool(required: 0))
    case "zoomStep": web.zoomStep(try a.int(required: 0))
    case "find": web.find(try a.string(required: 0), forward: try a.bool(required: 1), findNext: try a.bool(required: 2))
    case "stopFinding": web.stopFinding(try a.bool(required: 0))
    case "print": web.print()
    case "runPageCommand": web.runPageCommand(try a.string(required: 0))
    case "showDevTools": web.showDevTools(panel: a.string(0))
    case "executeJavaScript": web.executeJavaScript(try a.string(required: 0))
    case "evaluate": return web.evaluate(try a.string(required: 0)) { resolve($0) }
    case "navigationEntries": return web.navigationEntries { resolve($0) }
    case "capturePicture": return web.capturePicture(try a.double(required: 0)) { resolve($0) }
    case "downloadFavicon": return web.downloadFavicon(try a.string(required: 0), name: nil) { resolve($0) }
    case "downloadImage": return web.downloadImage(try a.string(required: 0), maxPixels: try a.int(required: 1)) { resolve($0) }
    case "mediaCommand": web.mediaCommand(try a.string(required: 0), seconds: a.double(1) ?? 0)
    case "requestPictureInPicture":
      return web.requestPictureInPicture(clickAt: a.double(0) ?? 0, control: a.int(1) ?? 0) { resolve($0) }
    case "takeControlPress": return resolve(web.takeControlPress(clickAt: a.double(0) ?? 0, control: a.int(1) ?? 0))
    case "exitPictureInPicture": web.exitPictureInPicture()
    case "getSecurityInfo": return web.securityInfo { resolve($0) }
    case "pageCookies": return web.pageCookies(try a.strings(required: 0)) { resolve($0 ?? []) }
    case "openBlockedPopup": web.openBlockedPopup(try a.string(required: 0), always: a.bool(1) ?? false)
    case "clearSiteData": return web.clearSiteData { resolve($0) }
    case "answerPasswordOffer":
      return resolve(web.answerPasswordOffer(try a.string(required: 0), presentation: try a.string(required: 1),
        action: try a.string(required: 2), username: a.string(3), password: a.string(4)))
    case "answerAutofillOffer":
      return resolve(web.answerAutofillOffer(try a.string(required: 0), presentation: try a.string(required: 1), action: try a.string(required: 2)))
    case "executeExtensionAction": return resolve(web.executeExtensionAction(try a.string(required: 0)))
    case "resolveDisplayMedia": web.resolveDisplayMedia(try a.string(required: 0), sourceId: a.string(1), audio: try a.bool(required: 2))
    case "mediaCaptureSourceId": return resolve(web.mediaCaptureSourceId)
    case "resolveUnresponsive": web.resolveUnresponsive(terminate: try a.bool(required: 0))
    case "discard": return resolve(web.discard(unload: a.bool(0) ?? false))
    case "reasonsNotToSleep": return resolve(web.reasonsNotToSleep())
    case "sleepIfEligible": return resolve(a.bool(0) == true ? web.sleepIfEligibleWaivingPinned() : web.sleepIfEligible())
    case "setFrozen": web.frozen = try a.bool(required: 0)
    default: break
    }
    resolve(nil)
  }

  private static func webKit(_ tab: WebKitTab, _ method: String, _ a: PageArgs, _ resolve: @escaping Resolve) throws {
    switch method {
    case "loadUrl": tab.loadURL(try a.string(required: 0), userInitiated: a.bool(1) ?? false)
    case "goBack": tab.goBack()
    case "goForward": tab.goForward()
    case "goToOffset": tab.go(toHistoryOffset: try a.int(required: 0))
    case "reload": tab.reload()
    case "forceReload": tab.reloadIgnoringCache()
    case "stopLoading": tab.stopLoading()
    case "focus": tab.focusPage()
    case "setMuted": tab.setMuted(try a.bool(required: 0))
    case "zoomStep": tab.zoomStep(try a.int(required: 0))
    case "find": tab.find(try a.string(required: 0), forward: try a.bool(required: 1), findNext: try a.bool(required: 2))
    case "stopFinding": tab.stopFinding(try a.bool(required: 0))
    case "print": tab.print()
    case "runPageCommand": tab.runPageCommand(try a.string(required: 0))
    case "executeJavaScript": tab.executeJavaScript(try a.string(required: 0))
    case "evaluate": return tab.evaluate(try a.string(required: 0)) { resolve($0) }
    case "navigationEntries": return resolve(tab.navigationEntries())
    case "capturePicture": return tab.capturePicture(try a.double(required: 0)) { resolve($0) }
    case "downloadFavicon", "downloadImage": return tab.downloadFavicon(try a.string(required: 0)) { resolve($0) }
    case "mediaCommand": tab.mediaCommand(try a.string(required: 0), seconds: a.double(1) ?? 0)
    case "requestPictureInPicture": return tab.togglePictureInPicture() { resolve($0) }
    case "takeControlPress": return resolve(true)
    case "exitPictureInPicture": tab.exitPictureInPicture()
    case "getSecurityInfo": return resolve(tab.securityInfo())
    case "pageCookies": return resolve([[String: Any]]())
    case "clearSiteData": return tab.clearSiteData { resolve($0) }
    case "discard": return resolve("unsupported")
    case "reasonsNotToSleep": return resolve(nil)
    case "sleepIfEligible": return resolve("unsupported")
    default: break
    }
    resolve(nil)
  }
}

public struct PooledPageSpec: Equatable {
  public var engine: String
  public var profile: String
  public var url: String?
  public var adoptId: String?
  public var temporarySource: String?
  public var startsHidden: Bool

  public init(engine: String, profile: String, url: String?, adoptId: String?, temporarySource: String?, startsHidden: Bool = false) {
    self.engine = engine
    self.profile = profile
    self.url = url
    self.adoptId = adoptId
    self.temporarySource = temporarySource
    self.startsHidden = startsHidden
  }
}

@MainActor
public final class PooledPage {
  public let tabId: String
  public let spec: PooledPageSpec
  public let view: NSView
  private let events: PooledPageEvents
  private var retired = false
  private var background: NSColor?
  private var crashed = false

  public init(tabId: String, spec: PooledPageSpec, onEvent: @escaping @MainActor (String, [String: Any]) -> Void) {
    self.tabId = tabId
    self.spec = spec
    events = PooledPageEvents(onEvent)
    if spec.engine == "webkit" {
      let tab = WebKitTab(frame: .zero)
      if spec.startsHidden { tab.visible = false }
      tab.temporary = spec.temporarySource != nil
      tab.profile = spec.profile
      tab.initialURL = spec.url
      tab.adoptId = spec.adoptId
      tab.transferKey = tabId
      view = tab
    } else {
      let web = SolaraCoreWebView(frame: .zero)
      if spec.startsHidden { web.visible = false }
      web.owned = true
      web.profile = spec.profile
      web.initialURL = spec.url
      web.adoptId = spec.adoptId
      web.transferKey = tabId
      web.temporary = spec.temporarySource != nil
      web.temporarySource = spec.temporarySource
      view = web
    }
    (view as? SolaraCoreWebView)?.delegate = events
    if let tab = view as? WebKitTab {
      tab.delegate = events
      tab.start()
    }
  }

  public func setShown(_ shown: Bool, warm: Bool, neighbour: Bool) {
    if let web = view as? SolaraCoreWebView {
      if web.warm != warm { web.warm = warm }
      if web.neighbour != neighbour { web.neighbour = neighbour }
      if web.visible != shown { web.visible = shown }
    } else if let tab = view as? WebKitTab {
      if tab.warm != warm { tab.warm = warm }
      if tab.visible != shown { tab.visible = shown }
    }
  }

  public var holdsUntilDrawn: Bool { view is SolaraCoreWebView }

  public func flushPainting() {
    (view as? SolaraCoreWebView)?.flushPainting()
  }

  public func setHeld(_ held: Bool) {
    (view as? SolaraCoreWebView)?.held = held
  }

  public func notePresentationEvent(_ name: String, payload: [String: Any]) {
    guard view is SolaraCoreWebView else { return }
    switch name {
    case "onNavigationChange":
      if payload["themeColorSource"] as? String == "background" {
        background = (payload["themeColor"] as? String).flatMap(Self.color)
      }
    case "onCrashed":
      crashed = true
      setFrameFill(nil)
    case "onDocumentCommitted":
      crashed = false
      background = nil
    default: break
    }
  }

  public func setFrameFill(_ fill: NSView?) {
    guard let web = view as? SolaraCoreWebView else { return }
    guard let fill, !retired, !crashed else {
      web.frameFill = nil
      return
    }
    fill.frame = view.bounds
    fill.autoresizingMask = [.width, .height]
    fill.wantsLayer = true
    let color = background ?? web.pageBackgroundColor ?? web.contentsBackgroundColor ?? .windowBackgroundColor
    fill.layer?.backgroundColor = color.withAlphaComponent(1).cgColor
    web.frameFill = fill
  }

  public func whenDrawn(returningFromNewTab: Bool, _ done: @escaping @MainActor (_ drawn: Bool) -> Void) {
    guard let web = view as? SolaraCoreWebView else { return done(true) }
    web.whenDrawn(returningFromNewTab: returningFromNewTab) { drawn in MainActor.assumeIsolated { done(drawn) } }
  }

  public func apply(_ props: [String: Any]) {
    if let tab = view as? WebKitTab, let value = props["autoPictureInPicture"] {
      tab.autoPictureInPicture = (value as? NSNumber)?.boolValue ?? false
    }
    guard let web = view as? SolaraCoreWebView else { return }
    for (key, value) in props {
      let given: Any? = value is NSNull ? nil : value
      switch key {
      case "pageColor": web.pageColor = given as? String
      case "contentsBackgroundColor": web.contentsBackgroundColor = (given as? String).flatMap(Self.color)
      case "autoPictureInPicture": web.autoPictureInPicture = (given as? NSNumber)?.boolValue ?? false
      case "shownUrl": web.shownURL = given as? String
      default: break
      }
    }
  }

  public func focus() {
    if let web = view as? SolaraCoreWebView {
      web.focusPage()
    } else if let tab = view as? WebKitTab {
      tab.focusPage()
    }
  }

  public func discard() {
    if let parked = WebKitHub.shared.claimParked(tabId) { WebKitHub.close(parked) }
    if let tab = view as? WebKitTab {
      tab.delegate = nil
      tab.close(parking: false)
    }
    retire()
  }

  public func retire() {
    guard !retired else { return }
    retired = true
    if let web = view as? SolaraCoreWebView {
      web.delegate = nil
      web.closeBrowser()
    } else if let tab = view as? WebKitTab {
      tab.delegate = nil
      tab.close()
    }
    view.removeFromSuperview()
  }

  static func color(_ hex: String) -> NSColor? {
    var digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
    if digits.count == 3 { digits = digits.map { "\($0)\($0)" }.joined() }
    guard digits.count == 6 || digits.count == 8, let value = UInt64(digits, radix: 16) else { return nil }
    let rgba = digits.count == 6 ? value << 8 | 0xff : value
    let channel = { (shift: UInt64) in CGFloat((rgba >> shift) & 0xff) / 255 }
    return NSColor(srgbRed: channel(24), green: channel(16), blue: channel(8), alpha: channel(0))
  }
}

final class PooledPageEvents: NSObject, SolaraCoreWebViewDelegate, WebKitTabDelegate {
  private let onEvent: @MainActor (String, [String: Any]) -> Void

  init(_ onEvent: @escaping @MainActor (String, [String: Any]) -> Void) {
    self.onEvent = onEvent
  }

  func webView(_ view: SolaraCoreWebView, event name: String, payload: [String: Any]) {
    guard let prop = PageEvents.props[name] else { return }
    MainActor.assumeIsolated { onEvent(prop, payload) }
  }

  func webKitTab(_ tab: WebKitTab, event name: String, payload: [String: Any]) {
    guard let prop = PageEvents.props[name] else { return }
    MainActor.assumeIsolated { onEvent(prop, payload) }
  }
}

#if DEBUG && SOLARA_PROBES
@MainActor
enum AcceptanceEngine {
  enum Failure: Error { case invalid, rejected }

  static func call(_ method: String, _ input: [Any]) async throws -> Any {
    guard let root = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"], !root.isEmpty,
      ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" else { throw Failure.invalid }
    func arg<T>(_ i: Int) throws -> T {
      guard input.indices.contains(i), let value = input[i] as? T else { throw Failure.invalid }
      return value
    }
    func optional<T>(_ i: Int) -> T? { input.indices.contains(i) ? input[i] as? T : nil }
    func boxed(_ result: Any?) -> Any {
      if result is Void { return NSNull() }
      return result ?? NSNull()
    }
    func number(_ index: Int) throws -> Int32 {
      let integer: Int = try arg(index)
      guard let result = Int32(exactly: integer) else { throw Failure.invalid }
      return result
    }
    func fixture(_ path: String) throws {
      let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
      let base = URL(fileURLWithPath: root).resolvingSymlinksInPath()
      guard url.path.hasPrefix(base.path + "/") else { throw Failure.invalid }
    }
    switch method {
    case "chrome.devChooserEvents": return SolaraCoreHost.testChooserEvents()
    case "chrome.devShowBluetoothChooser": return SolaraCoreHost.devShowBluetoothChooser(browserId: try number(0), unauthorized: try arg(1))
    case "chrome.devSelectDevice":
      SolaraCoreHost.deviceChooser(try number(0), select: try number(1))
      return true
    case "chrome.actionStates": return SolaraCoreHost.actionStates(browserId: try number(0), extensions: try arg(1))
    case "chrome.sidePanelURL": return boxed(SolaraCoreHost.sidePanelURL(browserId: try number(0), extension: try arg(1)))
    case "chrome.changeCaptureSource": return SolaraCoreHost.shareTabInstead(capturer: try number(0), target: try number(1))
    case "chrome.displayCaptureState": return SolaraCoreHost.displayCaptureState(browserId: try number(0))
    case "chrome.stopCapture": return boxed(SolaraCoreHost.stopCapture(browserId: try number(0)))
    case "chrome.showAutofillSuggestions": return boxed(SolaraCoreHost.showAutofillSuggestions(browserId: try number(0), passwords: try arg(1)))
    case "webKit.devReturnFromPictureInPicture": return boxed(WebKitHub.shared.devReturnFromPictureInPicture(browserId: try number(0)))
    case "tabStrips": return SolaraCoreTabStrip.allStrips
    case "isTracing": return SolaraCoreHost.isTracing
    case "devCanonicalBookmarkURL":
      let draftJSON: String = try arg(0)
      return await Task.detached { () -> [String: Any] in
        do {
          let draft = try JSONDecoder().decode(String.self, from: Data(draftJSON.utf8))
          let canonical: String? = try SolaraCoreEngineBridge.canonicalBookmarkURL(draft)
          guard let url = canonical else {
            return ["ok": false, "domain": "SolaraCoreBookmarkURL", "code": 3]
          }
          return ["ok": true, "url": url, "mainThread": Thread.isMainThread]
        } catch {
          let failure = error as NSError
          return ["ok": false, "domain": failure.domain, "code": failure.code, "mainThread": Thread.isMainThread]
        }
      }.value
    case "engineCall", "devFingerprintProbe":
      let name: String = try arg(0)
      guard ["ac_tabs_cpu", "ac_tabs_memory", "ac_task_manager_open", "ac_history_query", "ac_favicons_set",
        "ac_noise_exceptions", "ac_noise_global", "ac_noise_site_set", "ac_noise_state"].contains(name)
      else { return #"{"error":"not an engine call"}"# }
      let profile: String = method == "engineCall" ? try arg(1) : ""
      guard !profile.hasPrefix("incognito") else { return #"{"error":"no engine data for a private profile"}"# }
      let args: String? = optional(method == "engineCall" ? 2 : 1)
      return await withCheckedContinuation { reply in
        SolaraCoreEngineBridge.call(name, profile: profile, args: args) { reply.resume(returning: $0) }
      }
    case "allowSavingPasswords":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.allowSaving(profile: profile, origin: origin) { reply.resume(returning: boxed($0)) }
      }
    case "beginTracing":
      return await withCheckedContinuation { reply in
        SolaraCoreHost.beginTracing { reply.resume(returning: boxed($0)) }
      }
    case "cancelDownload":
      let id: String = try arg(0)
      return boxed(SolaraCoreServices.downloadCommand("cancel", id: id))
    case "chromeTabId":
      let browserId: Int = try arg(0)
      guard Int32(exactly: browserId) != nil else { throw Failure.invalid }
      return boxed(Int(SolaraCoreHost.chromeTabId(browserId: Int32(browserId))))
    case "clearBrowsingData":
      let profile: String = try arg(0)
      let types: [String] = try arg(1)
      let since: Double? = optional(2)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.clearBrowsingData(profile: profile, types: types, since: since ?? 0) { reply.resume(returning: NSNull()) }
      }
    case "clearSiteData":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.clearSiteData(profile: profile, origin: origin) { reply.resume(returning: boxed($0)) }
      }
    case "components":
      return await withCheckedContinuation { reply in
        SolaraCoreServices.components { reply.resume(returning: boxed($0)) }
      }
    case "deleteAutofillEntry":
      let profile: String = try arg(0)
      let id: String = try arg(1)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.deleteAutofillEntry(id, profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "deletePassword":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      let username: String = try arg(2)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.deletePassword(profile: profile, origin: origin, username: username) { reply.resume(returning: boxed($0)) }
      }
    case "deleteProfileData":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreProfileData.delete(profile) { reply.resume(returning: ["remaining": $0]) }
      }
    case "devCloseBrowserKeepingWindow":
      let browserId: Int = try arg(0)
      guard Int32(exactly: browserId) != nil else { throw Failure.invalid }
      return boxed(SolaraCoreWebView.devCloseBrowserKeepingWindow(browserId: Int32(browserId)))
    case "devContentBlockerDelayNextLoad":
      let ms: Double = try arg(0)
      return boxed(SolaraCoreContentBlocker.devDelayNextLoad(ms))
    case "devContentBlockerFailNextMessage":
      return boxed(SolaraCoreContentBlocker.devFailNextMessage())
    case "devExternalLaunches":
      return boxed(SolaraCoreHost.testExternalLaunches())
    case "devFailKeptMoves":
      let count: Int = try arg(0)
      return boxed(SolaraCoreWebView.devFailKeptMoves(count))
    case "devKeepBrowsersOnClose":
      let keep: [Int] = try arg(0)
      let failing: [Int] = try arg(1)
      return boxed(SolaraCoreWebView.devKeepBrowsersOnClose(keep.map { NSNumber(value: $0) }, failing: failing.map { NSNumber(value: $0) }))
    case "devKeepTabsOnClose":
      let count: Int = try arg(0)
      return boxed(SolaraCoreWebView.devKeepTabsOnClose(count))
    case "devLiveExtensionViews":
      let host: String = try arg(0)
      return boxed(SolaraCoreWebView.devLiveExtensionViews(host))
    case "devPictureInPicture":
      return boxed(SolaraCoreWebView.devPictureInPicture())
    case "devPictureInPictureAction":
      let action: String = try arg(0)
      return boxed(SolaraCoreWebView.devPictureInPictureAction(action))
    case "devPictureInPictureEnter":
      let tabId: String = try arg(0)
      return boxed(await PictureInPictureCenter.shared.enter(tabID: tabId))
    case "devPictureInPictureHolder":
      return boxed(PictureInPictureCenter.shared.tabID ?? "")
    case "devPictureInPictureMinimize":
      return boxed(PictureInPictureCenter.shared.minimize())
    case "devResolveExternalApp":
      let id: String = try arg(0)
      let open: Bool = try arg(1)
      let remember: Bool = try arg(2)
      return boxed(SolaraCoreHost.resolveExternalApp(id, open: open, remember: remember))
    case "displayMediaSources":
      return boxed(SolaraCoreHost.displayMediaSources)
    case "endTracing":
      let keep: Bool = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreHost.endTracing(keep: keep) { reply.resume(returning: boxed($0)) }
      }
    case "exportPasswords":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.exportPasswords(profile: profile, path: nil) { reply.resume(returning: boxed($0)) }
      }
    case "exts.configure":
      let id: String = try arg(0)
      let profile: String = try arg(1)
      let options: [String: Any] = try arg(2)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.configureExtension(id, profile: profile, options: options) { reply.resume(returning: boxed($0)) }
      }
    case "exts.inspectUnpacked":
      let path: String = try arg(0)
      try fixture(path)
      return boxed(SolaraCoreServices.inspectUnpacked(path))
    case "exts.install":
      let path: String = try arg(0)
      try fixture(path)
      let profile: String = try arg(1)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.installExtension(path: path, profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "exts.list":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.listExtensions(profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "exts.reload":
      let id: String = try arg(0)
      let profile: String = try arg(1)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.reloadExtension(id, profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "exts.searchEngineList":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.searchEngineList(profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "exts.setEnabled":
      let id: String = try arg(0)
      let profile: String = try arg(1)
      let enabled: Bool = try arg(2)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.setExtension(id, enabled: enabled, profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "exts.uninstall":
      let id: String = try arg(0)
      let profile: String = try arg(1)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.uninstallExtension(id, profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "fetchFavicon":
      let url: String = try arg(0)
      let profile: String = try arg(1)
      return await withCheckedContinuation { reply in
        SolaraCoreFavicons.fetch(url, page: optional(2) ?? "", profile: profile, name: nil) { reply.resume(returning: boxed($0)) }
      }
    case "getAutofillSettings":
      let profile: String = try arg(0)
      return boxed([
        "addresses": SolaraCoreServices.boolPreference("autofill.profile_enabled", profile: profile),
        "cards": SolaraCoreServices.boolPreference("autofill.credit_card_enabled", profile: profile),
      ])
    case "getContentBlocker":
      return await withCheckedContinuation { reply in
        SolaraCoreContentBlocker.state { reply.resume(returning: boxed($0)) }
      }
    case "getExternalAppAllowances":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.externalAppAllowances(profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "getNeverSavePasswordOrigins":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.neverSaveOrigins(profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "getPassword":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      let username: String = try arg(2)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.password(profile: profile, origin: origin, username: username) { reply.resume(returning: boxed($0)) }
      }
    case "getPasswordAutofill":
      let profile: String = try arg(0)
      return boxed(SolaraCoreServices.boolPreference("credentials_enable_service", profile: profile))
    case "getSiteSettings":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.siteSettings(profile: profile, origin: origin) { reply.resume(returning: boxed($0)) }
      }
    case "getSiteSettingsOrigins":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.siteSettingsOrigins(profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "getZoomLevels":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.zoomLevels(profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "isContentBlockerAllowed":
      let host: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreContentBlocker.isAllowed(host: host) { reply.resume(returning: boxed($0)) }
      }
    case "listAddresses":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.addresses(profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "listCards":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.cards(profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "listPasswords":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.listPasswords(profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "listTasks":
      return await withCheckedContinuation { reply in
        SolaraCoreServices.tasks { reply.resume(returning: boxed($0)) }
      }
    case "notificationDebugDisplayed":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      return await withCheckedContinuation { reply in
        MainActor.assumeIsolated { SolaraCoreNotifications.debugDisplayed(profile, origin: origin) { reply.resume(returning: boxed($0)) } }
      }
    case "notificationDebugSnapshot":
      return await withCheckedContinuation { reply in
        MainActor.assumeIsolated { SolaraCoreNotifications.debugSnapshot { reply.resume(returning: boxed($0)) } }
      }
    case "pauseDownload":
      let id: String = try arg(0)
      return boxed(SolaraCoreServices.downloadCommand("pause", id: id))
    case "removeExternalAppAllowance":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      let scheme: String = try arg(2)
      return boxed(SolaraCoreServices.removeExternalAppAllowance(profile: profile, origin: origin, scheme: scheme))
    case "resetSiteSettings":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      return boxed(SolaraCoreServices.resetSiteSettings(profile: profile, origin: origin))
    case "resolvePermission":
      let id: String = try arg(0)
      let result: String = try arg(1)
      let remember: Bool? = optional(2)
      return boxed(SolaraCoreHost.resolvePermission(id, result: result, remember: remember ?? false))
    case "resumeDownload":
      let id: String = try arg(0)
      return boxed(SolaraCoreServices.downloadCommand("resume", id: id))
    case "revealCardNumber":
      let profile: String = try arg(0)
      let id: String = try arg(1)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.revealCardNumber(id, profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "saveAddress":
      let profile: String = try arg(0)
      let address: [String: Any] = try arg(1)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.saveAddress(address, profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "saveCard":
      let profile: String = try arg(0)
      let card: [String: Any] = try arg(1)
      let number: String? = optional(2)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.saveCard(card, number: number, profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "savePassword":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      let username: String = try arg(2)
      let password: String = try arg(3)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.savePassword(profile: profile, origin: origin, username: username, password: password) { reply.resume(returning: boxed($0)) }
      }
    case "setAutoPictureInPicture":
      let enabled: Bool = try arg(0)
      return boxed(SolaraCoreWebView.updateAutoPictureInPicture(enabled))
    case "setAutofillSettings":
      let profile: String = try arg(0)
      let addresses: Bool? = optional(1)
      let cards: Bool? = optional(2)
      if let addresses { SolaraCoreServices.setBoolPreference("autofill.profile_enabled", value: addresses, profile: profile) }
      if let cards { SolaraCoreServices.setBoolPreference("autofill.credit_card_enabled", value: cards, profile: profile) }
      return NSNull()
    case "setContentBlockerAllowed":
      let host: String = try arg(0)
      let allowed: Bool = try arg(1)
      return try await withCheckedThrowingContinuation { reply in
        SolaraCoreContentBlocker.setAllowed(allowed, host: host) { error in
          if error != nil { reply.resume(throwing: Failure.rejected) } else { reply.resume(returning: NSNull()) }
        }
      }
    case "setContentBlockerEnabled":
      let enabled: Bool = try arg(0)
      return try await withCheckedThrowingContinuation { reply in
        SolaraCoreContentBlocker.setEnabled(enabled) { error in
          if error != nil { reply.resume(throwing: Failure.rejected) } else { reply.resume(returning: NSNull()) }
        }
      }
    case "setDisplayMediaPicker":
      let enabled: Bool = try arg(0)
      return boxed(SolaraCoreWebView.setDisplayMediaPicker(enabled))
    case "setFilterListEnabled":
      let id: String = try arg(0)
      let enabled: Bool = try arg(1)
      return try await withCheckedThrowingContinuation { reply in
        SolaraCoreContentBlocker.setList(id, enabled: enabled) { error in
          if error != nil { reply.resume(throwing: Failure.rejected) } else { reply.resume(returning: NSNull()) }
        }
      }
    case "setPasswordAutofill":
      let profile: String = try arg(0)
      let enabled: Bool = try arg(1)
      return boxed(SolaraCoreServices.setBoolPreference("credentials_enable_service", value: enabled, profile: profile))
    case "setSearchEngineName":
      let name: String = try arg(0)
      return boxed(SolaraCoreWebView.setSearchEngineName(name))
    case "setSiteSetting":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      let type: String = try arg(2)
      let value: String = try arg(3)
      return boxed(SolaraCoreServices.setSiteSetting(value, profile: profile, origin: origin, type: type))
    case "setSleepExceptions":
      let profile: String = try arg(0)
      let patterns: [String] = try arg(1)
      return boxed(SolaraCoreServices.setSleepExceptions(patterns, profile: profile))
    case "setZoom":
      let profile: String = try arg(0)
      let host: String = try arg(1)
      let zoom: Double = try arg(2)
      return boxed(SolaraCoreServices.setZoom(zoom, profile: profile, host: host))
    case "sleepExceptions":
      let profile: String = try arg(0)
      return boxed(SolaraCoreServices.sleepExceptions(profile: profile))
    case "unlockPasswords":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.unlockPasswords(profile: profile) { reply.resume(returning: boxed($0)) }
      }
    case "updatePassword":
      let profile: String = try arg(0)
      let origin: String = try arg(1)
      let username: String = try arg(2)
      let newUsername: String? = optional(3)
      let newPassword: String? = optional(4)
      return await withCheckedContinuation { reply in
        SolaraCoreServices.updatePassword(profile: profile, origin: origin, username: username, newUsername: newUsername,
                                    newPassword: newPassword) { reply.resume(returning: boxed($0)) }
      }
    case "webKit.deleteProfileData":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        WebKitHub.shared.deleteProfileData(profile) { reply.resume(returning: boxed($0)) }
      }
    case "webKit.devHoldStore":
      let profile: String = try arg(0)
      return boxed(WebKitHub.shared.holdStoreForTest(profile))
    case "webKit.devStoreExists":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        WebKitHub.shared.storeExists(profile) { reply.resume(returning: boxed($0)) }
      }
    case "webKit.devTouchStore":
      let profile: String = try arg(0)
      return await withCheckedContinuation { reply in
        WebKitHub.shared.touchStore(profile) { reply.resume(returning: boxed($0)) }
      }
    default: throw Failure.invalid
    }
  }
}
#endif
