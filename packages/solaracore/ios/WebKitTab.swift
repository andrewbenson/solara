import AppKit
#if DEBUG
import OSLog
#endif
import CryptoKit
import WebKit

protocol WebKitTabDelegate: AnyObject {
  func webKitTab(_ tab: WebKitTab, event name: String, payload: [String: Any])
}

final class SolaraWKWebView: WKWebView {
  var progressLoadID = UUID()
  weak var progressNavigation: WKNavigation?
  var onFocus: (() -> Void)?
  var onPageInput: (() -> Void)?

  override func mouseDown(with event: NSEvent) {
    onPageInput?()
    super.mouseDown(with: event)
  }

  override func keyDown(with event: NSEvent) {
    onPageInput?()
    super.keyDown(with: event)
  }

  var automaticPiP: UUID?
  var departureTime: TimeInterval = 0
  var hasPictureInPicture = false
  var pipFrameID: String?
  var pictureInPictureFrame: WKFrameInfo?
  var mediaFrames: [String: WKFrameInfo] = [:]
  var playingFrames = Set<String>()
  var pageMuted = false
  var mainMedia: (id: String, state: [String: Any])?
  var childMedia: (id: String, state: [String: Any])?
  var nowPlayingFrame: String?
  var captureOrigins: [String: Set<String>] = [:]

  override init(frame: CGRect, configuration: WKWebViewConfiguration) {
    super.init(frame: frame, configuration: configuration)
    if WebKitHub.silenced { mutePageAudio() }
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
  }

  var protectedPiP: Bool {
    hasPictureInPicture && (cameraCaptureState != .none || microphoneCaptureState != .none)
  }

  func leavePiP(request: String = "", pause: Bool = false) {
    let code = "window.__solara?.pictureInPicture(false, null, '\(request)', 0, \(pause))"
    evaluateJavaScript(code, in: nil, in: WebKitHub.world) { _ in }
    for frame in mediaFrames.values where !frame.isMainFrame {
      evaluateJavaScript(code, in: frame, in: WebKitHub.world) { _ in }
    }
  }

  private func mutePageAudio() {
    let setPageMuted = NSSelectorFromString("_setPageMuted:")
    guard responds(to: setPageMuted) else { return NSLog("[webkit] page audio can't be muted in background mode") }
    typealias SetPageMuted = @convention(c) (AnyObject, Selector, UInt) -> Void
    let audioMuted: UInt = 1
    unsafeBitCast(method(for: setPageMuted), to: SetPageMuted.self)(self, setPageMuted, audioMuted)
  }

  func stopCapture(_ kind: String) {
    if kind == "camera" { setCameraCaptureState(.none, completionHandler: nil) }
    if kind == "microphone" { setMicrophoneCaptureState(.none, completionHandler: nil) }
  }

  override func becomeFirstResponder() -> Bool {
    let became = super.becomeFirstResponder()
    if became { onFocus?() }
    return became
  }

  override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
    super.willOpenMenu(menu, with: event)
    if WebKitHub.background {
      NSLog("[webkit] context menu (background mode, not shown): %@", menu.items.map(\.title).joined(separator: ", "))
      menu.removeAllItems()
      return
    }
    let renames = [
      "WKMenuItemIdentifierOpenLinkInNewWindow": "Open Link in New Tab",
      "WKMenuItemIdentifierOpenImageInNewWindow": "Open Image in New Tab",
      "WKMenuItemIdentifierOpenMediaInNewWindow": "Open Video in New Tab",
      "WKMenuItemIdentifierOpenFrameInNewWindow": "Open Frame in New Tab",
    ]
    for item in menu.items {
      if let id = item.identifier?.rawValue, let title = renames[id] { item.title = title }
    }
  }
}

@MainActor
final class WebKitDialogs {
  typealias Answer = (Bool) -> Void
  typealias Present = (NSAlert, @escaping (Bool) -> Void) -> Void
  private var pending: [(NSAlert, Answer)] = []
  private var active: UUID?
  private var count = 0
  private var stopped = false
  private var presenter: Present?

  isolated deinit { reset() }

  func enqueue(_ alert: NSAlert, answer: @escaping Answer) {
    guard !stopped else { return answer(false) }
    pending.append((alert, answer))
    showNext()
  }

  func pageInput() { count = 0 }

  func show(using present: Present?) {
    presenter = present
    if present == nil { dismiss() }
    showNext()
  }

  private func dismiss() {
    guard active != nil, let alert = pending.first?.0 else { return }
    active = nil
    let sheet = alert.window
    sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
  }

  func reset() {
    dismiss()
    let retired = pending
    pending.removeAll()
    stopped = false
    count = 0
    for (_, answer) in retired { answer(false) }
  }

  private func showNext() {
    guard active == nil, let present = presenter, let (alert, _) = pending.first else { return }
    let token = UUID()
    active = token
    alert.showsSuppressionButton = count >= 2
    if count >= 2 { alert.suppressionButton?.title = "Stop further dialogs from this page" }
    present(alert) { [weak self] accepted in
      guard let self, active == token else { return }
      active = nil
      let (shown, answer) = pending.removeFirst()
      count += 1
      stopped = shown.showsSuppressionButton && shown.suppressionButton?.state == .on
      let skipped = stopped ? pending : []
      if stopped { pending.removeAll() }
      answer(accepted)
      for (_, reply) in skipped { reply(false) }
      showNext()
    }
  }
}

struct WebKitPiPChoice: Comparable {
  let frame: String
  let rank: Int
  let area: Double
  let since: Double

  init?(_ result: Any?) {
    guard let fields = result as? [String: Any], let frame = fields["frame"] as? String else { return nil }
    self.frame = frame
    since = fields["since"] as? Double ?? 0
    guard since.isFinite, since >= 0 else { return nil }
    if fields["active"] as? Bool == true {
      rank = 3
      area = 0
    } else {
      guard let rank = fields["rank"] as? Int, (0...2).contains(rank),
        let area = fields["area"] as? Double, area.isFinite, area > 0 else { return nil }
      self.rank = rank
      self.area = area
    }
  }

  var active: Bool { rank == 3 }

  static func < (lhs: Self, rhs: Self) -> Bool {
    (lhs.rank, lhs.since, lhs.area, lhs.frame) < (rhs.rank, rhs.since, rhs.area, rhs.frame)
  }
}

final class WebKitTab: NSView, WKNavigationDelegate, WKUIDelegate {
  static let zoomLevels: [Double] = [0.25, 0.333, 0.5, 0.667, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5]

  weak var delegate: WebKitTabDelegate?
  var profile = ""
  var initialURL: String?
  var adoptId: String?
  var transferKey: String?
  var temporary = false
  var autoPictureInPicture = true { didSet { if !autoPictureInPicture { cancelAutomaticPiP() } } }
  var visible = true { didSet { updateHidden(); userSightChanged() } }
  var warm = false { didSet { updateHidden() } }
  var pageBackgroundColor: NSColor? { didSet { if let color = pageBackgroundColor { webView?.underPageBackgroundColor = color } } }
  let browserId = WebKitHub.shared.nextBrowserId()

  private(set) var webView: SolaraWKWebView?
  private var observations: [NSKeyValueObservation] = []
  private var started = false
  private var closed = false
  private let dialogs = WebKitDialogs()
  private var navigationQueued = false
  private var constructorNavigation = false
  private var mediaFrames: [String: WKFrameInfo] {
    get { webView?.mediaFrames ?? [:] }
    set { webView?.mediaFrames = newValue }
  }
  private var playingFrames: Set<String> {
    get { webView?.playingFrames ?? [] }
    set { webView?.playingFrames = newValue }
  }
  private var nowPlayingFrame: String? {
    get { webView?.nowPlayingFrame }
    set { webView?.nowPlayingFrame = newValue }
  }
  private var muted = false
  private var errorURL: URL?
  private var showingError = false
  private var findText = ""
  private var findCount = 0
  private var findActive = 0
  private var pipRequest = UUID()
  private var seenByUser = false
  private var sightObserver: NSObjectProtocol?
  private var pipRevision = UUID()

  override var isFlipped: Bool { true }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    webView?.frame = bounds
  }

  override func viewDidHide() {
    super.viewDidHide()
    dialogs.show(using: nil)
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    userSightChanged()
  }

  @objc private func windowClosing(_ note: Notification) { cancelPendingPiP() }

  func cancelPendingPiP() {
    if webView?.pipFrameID == nil { cancelAutomaticPiP() }
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if window !== newWindow {
      cancelPendingPiP()
      NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
      if let newWindow {
        NotificationCenter.default.addObserver(self, selector: #selector(windowClosing(_:)), name: NSWindow.willCloseNotification, object: newWindow)
      }
    }
    super.viewWillMove(toWindow: newWindow)
  }

  override func viewDidMoveToWindow() {
    dialogs.show(using: nil)
    super.viewDidMoveToWindow()
    if let sightObserver { NotificationCenter.default.removeObserver(sightObserver) }
    sightObserver = window.map {
      NotificationCenter.default.addObserver(forName: SolaraCoreHost.windowSeenDidChange, object: $0, queue: .main) { [weak self] _ in
        self?.userSightChanged()
      }
    }
    DispatchQueue.main.async { [weak self] in self?.userSightChanged() }
  }

  private func userSightChanged() {
    let seen = visible && SolaraCoreHost.userSees(window)
    if seen, !closed, !isHiddenOrHasHiddenAncestor, let window {
      dialogs.show { [weak window] alert, reply in
        guard let window else { return reply(false) }
        alert.beginSheetModal(for: window) { reply($0 == .alertFirstButtonReturn) }
      }
    } else {
      dialogs.show(using: nil)
    }
    guard seen != seenByUser else { return }
    seenByUser = seen
    if seen {
      cancelAutomaticPiP()
      if let view = webView, !view.hasPictureInPicture, let frame = view.pictureInPictureFrame {
        runInWorld("window.__solara?.cancelDrainedPiP()", frame: frame.isMainFrame ? nil : frame)
      }
    } else if canStartAutomaticPiP, let view = webView, let source = window {
      let request = UUID()
      pipRequest = request
      view.automaticPiP = request
      view.departureTime = ProcessInfo.processInfo.systemUptime
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self, weak source] in
        guard let self, let source, self.window === source, self.pipRequest == request, self.canStartAutomaticPiP else { return }
        self.choosePiP(request, automatic: true) { [weak self] opened in
          if !opened, self?.pipRequest == request { self?.cancelPendingPiP() }
        }
      }
    }
  }

  private var canStartAutomaticPiP: Bool {
    !closed && !seenByUser && !temporary && !muted && autoPictureInPicture && WebKitHub.shared.autoPictureInPicture &&
      transferKey.map({ WebKitHub.shared.isPrepared($0) }) != true &&
      webView?.hasPictureInPicture == false && !playingFrames.isEmpty && !(visible && SolaraCoreHost.userSees(window))
  }

  func cancelAutomaticPiP() {
    guard let request = webView?.automaticPiP else { return }
    if pipRequest == request { pipRequest = UUID() }
    webView?.automaticPiP = nil
    webView?.leavePiP(request: request.uuidString)
  }

  func yieldPiP(to winner: WebKitTab?) {
    guard webView?.protectedPiP == false else { return }
    if let view = webView, let winner = winner?.webView, view.automaticPiP != nil, winner.automaticPiP != nil,
      view.departureTime > winner.departureTime { return }
    if webView?.hasPictureInPicture == true {
      let request = webView?.automaticPiP?.uuidString ?? ""
      pipRequest = UUID()
      webView?.automaticPiP = nil
      webView?.leavePiP(request: request, pause: true)
    } else {
      cancelAutomaticPiP()
    }
  }

  @objc(_webViewFullscreenMayReturnToInline:)
  func webViewFullscreenMayReturnToInline(_ webView: WKWebView) {
    guard webView === self.webView, !closed else { return }
    exitPictureInPicture()
    SolaraCoreHost.activateForPictureInPicture("Back to Tab (WebKit Picture in Picture)")
    emit("activateRequest", ["reason": "pictureInPicture"])
  }

  @objc(_webView:hasVideoInPictureInPictureDidChange:)
  func webView(_ webView: WKWebView, hasVideoInPictureInPictureDidChange active: Bool) {
    guard webView === self.webView else { return }
    guard !active, let frame = self.webView?.pictureInPictureFrame else {
      pictureInPictureChanged(active, frame: nil)
      return
    }
    let revision = pipRevision
    runInWorld("window.__solara?.pipActive()", frame: frame.isMainFrame ? nil : frame) { [weak self] result in
      guard let self, self.pipRevision == revision else { return }
      self.pictureInPictureChanged(result as? Bool == true, frame: nil)
    }
  }

  #if DEBUG
  func devReturnFromPictureInPicture() -> Bool {
    guard SolaraCoreTestHooksAllowed(), let webView else { return false }
    let selector = NSSelectorFromString("_webViewFullscreenMayReturnToInline:")
    guard responds(to: selector) else { return false }
    perform(selector, with: webView)
    return true
  }
  #endif

  private func pictureInPictureChanged(_ active: Bool, frame: WKFrameInfo?) {
    guard !closed, let webView else { return }
    pipRevision = UUID()
    if active, let frame { webView.pictureInPictureFrame = frame }
    if !active { webView.pipFrameID = nil }
    webView.hasPictureInPicture = active
    emit("pictureInPicture", ["kind": "video", "active": active])
  }

  private func emit(_ name: String, _ payload: [String: Any] = [:]) {
    delegate?.webKitTab(self, event: name, payload: payload)
  }

  func start() {
    guard !started else { return }
    started = true
    begin()
  }

  private func begin() {
    guard !closed else { return }
    if let key = transferKey {
      let hub = WebKitHub.shared
      let handedOver = hub.isPrepared(key) ? hub.liveTab(key).flatMap { $0 !== self && $0.profile == profile ? $0.relinquish() : nil } : nil
      var parked = hub.claimParked(key) as? SolaraWKWebView
      if let candidate = parked, candidate.configuration.websiteDataStore !== hub.dataStore(for: profile) {
        WebKitHub.close(candidate)
        parked = nil
      }
      WebKitHub.shared.noteLive(self, key: key)
      if let view = handedOver ?? parked {
        if let parked, parked !== view { WebKitHub.close(parked) }
        attach(view)
        emitEverything()
        return
      }
    }
    if let id = adoptId, id.hasPrefix("webkit:"), let offered = WebKitHub.shared.claimOffered(id) as? SolaraWKWebView {
      attach(offered)
      emitEverything()
      return
    }
    let created = SolaraWKWebView(frame: bounds, configuration: WebKitHub.shared.configuration(profile: profile))
    attach(created)
    emit("ready", ["browserId": Int(browserId), "tabId": 0])
    if let url = initialURL, !url.isEmpty {
      constructorNavigation = true
      emit("constructorCaptured", ["url": url])
      loadURL(url, userInitiated: false)
      constructorNavigation = false
    }
  }

  func relinquish() -> SolaraWKWebView? {
    guard !closed, let view = webView else { return nil }
    cancelPendingPiP()
    closed = true
    dialogs.show(using: nil)
    dialogs.reset()
    retireExternalAppRequest()
    observations = []
    WebKitHub.shared.dropPermissions(browserId: browserId)
    if let key = transferKey { WebKitHub.shared.forgetLive(self, key: key) }
    webView = nil
    view.onPageInput = nil
    view.onFocus = nil
    WebKitHub.shared.unregister(view)
    view.navigationDelegate = nil
    view.uiDelegate = nil
    view.removeFromSuperview()
    return view
  }

  private func emitEverything() {
    emit("ready", ["browserId": Int(browserId), "tabId": 0])
    queueNavigation()
    if let webView { publishProgress(webView) }
    emit("media", ["playing": !playingFrames.isEmpty, "muted": muted])
    emitSecurity()
    emitZoom()
  }

  private func attach(_ view: SolaraWKWebView) {
    webView = view
    muted = view.pageMuted
    emit("physicalPage", ["page": view, "loadId": view.progressLoadID.uuidString])
    WebKitHub.shared.register(view, tab: self)
    view.navigationDelegate = self
    view.uiDelegate = self
    pictureInPictureChanged(view.hasPictureInPicture, frame: nil)
    seenByUser = false
    userSightChanged()
    view.allowsBackForwardNavigationGestures = true
    view.allowsMagnification = true
    view.isInspectable = WebKitHub.inspectable && !WebKitHub.isPrivate(profile)
    if let color = pageBackgroundColor { view.underPageBackgroundColor = color }
    view.onPageInput = { [weak self] in self?.dialogs.pageInput() }
    view.onFocus = { [weak self] in self?.emit("focus") }
    view.frame = bounds
    view.autoresizingMask = [.width, .height]
    addSubview(view)
    updateHidden()
    observe(view)
    WebKitHub.shared.reconcileCapture(view, profile: profile)
    emitMediaAccess()
  }

  private func observe(_ view: SolaraWKWebView) {
    let navigation: (WKWebView) -> Void = { [weak self] _ in self?.queueNavigation() }
    observations = [
      view.observe(\.url) { [weak self] _, _ in
        if view.automaticPiP != nil && !view.hasPictureInPicture { self?.cancelAutomaticPiP() }
        navigation(view)
      },
      view.observe(\.title) { _, _ in navigation(view) },
      view.observe(\.canGoBack) { _, _ in navigation(view) },
      view.observe(\.canGoForward) { _, _ in navigation(view) },
      view.observe(\.isLoading) { _, _ in navigation(view) },
      view.observe(\.themeColor) { _, _ in navigation(view) },
      view.observe(\.estimatedProgress) { [weak self] v, _ in self?.publishProgress(v) },
      view.observe(\.hasOnlySecureContent) { [weak self] _, _ in self?.emitSecurity() },
      view.observe(\.serverTrust) { [weak self] _, _ in self?.emitSecurity() },
      view.observe(\.cameraCaptureState) { [weak self] _, _ in self?.emitMediaAccess() },
      view.observe(\.microphoneCaptureState) { [weak self] _, _ in self?.emitMediaAccess() },
      view.observe(\.magnification) { [weak self] _, _ in self?.emitZoom() },
    ]
  }

  private func updateHidden() {
    webView?.isHidden = !(visible || warm)
    webView?.alphaValue = visible ? 1 : 0
  }

  private var externalAppRequestId: String?

  private func retireExternalAppRequest() {
    guard let id = externalAppRequestId else { return }
    externalAppRequestId = nil
    WebKitHub.shared.resolveExternalApp(id, open: false, remember: false)
  }

  func close(parking: Bool = true) {
    if let sightObserver {
      NotificationCenter.default.removeObserver(sightObserver)
      self.sightObserver = nil
    }
    guard !closed else { return }
    cancelPendingPiP()
    closed = true
    dialogs.show(using: nil)
    dialogs.reset()
    retireExternalAppRequest()
    observations = []
    WebKitHub.shared.dropPermissions(browserId: browserId)
    if let key = transferKey { WebKitHub.shared.forgetLive(self, key: key) }
    guard let view = webView else { return }
    webView = nil
    view.onPageInput = nil
    view.onFocus = nil
    if parking, let key = transferKey, WebKitHub.shared.isPrepared(key) {
      WebKitHub.shared.unregister(view)
      view.navigationDelegate = nil
      view.uiDelegate = nil
      view.removeFromSuperview()
      WebKitHub.shared.park(view, key: key)
      return
    }
    WebKitHub.close(view)
  }

  private func queueNavigation() {
    guard !navigationQueued else { return }
    navigationQueued = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.navigationQueued = false
      self.emitNavigation()
    }
  }

  private func emitNavigation() {
    guard let view = webView else { return }
    let theme = view.themeColor.flatMap(Self.hex)
    emit("navigation", [
      "url": view.url?.absoluteString ?? "",
      "committedUrl": showingError ? "" : (view.backForwardList.currentItem?.url.absoluteString ?? ""),
      "title": showingError ? "Can't Open This Page" : (view.title ?? ""),
      "canGoBack": view.canGoBack,
      "canGoForward": view.canGoForward,
      "isLoading": view.isLoading,
      "themeColor": theme ?? NSNull(),
      "themeColorSource": theme == nil ? NSNull() : "meta",
    ])
  }

  static func hex(_ color: NSColor) -> String? {
    guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
    let r = Int((rgb.redComponent * 255).rounded()), g = Int((rgb.greenComponent * 255).rounded()), b = Int((rgb.blueComponent * 255).rounded())
    return String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
  }

  private func publishProgress(_ page: WKWebView) {
    guard let view = page as? SolaraWKWebView, view === webView, !showingError else { return }
    emit("progress", ["progress": view.estimatedProgress, "loadId": view.progressLoadID.uuidString])
  }

  private func publishMedia(_ view: SolaraWKWebView) {
    let capturing = view.cameraCaptureState == .active || view.microphoneCaptureState == .active
    func rank(_ state: [String: Any], main: Bool) -> Int {
      let actions = state["actions"] as? [String] ?? []
      if main && capturing && actions.contains(where: { ["togglemicrophone", "togglecamera", "hangup"].contains($0) }) { return 8 }
      let controls = state["controllable"] as? Bool == true ? 4 : 0
      let playing = state["playbackState"] as? String == "playing" ? 2 : 0
      return controls + playing + (main ? 1 : 0)
    }
    var selected = view.mainMedia
    if let child = view.childMedia, rank(child.state, main: false) > (selected.map { rank($0.state, main: true) } ?? -1) {
      selected = child
    }
    guard selected != nil || nowPlayingFrame != nil else { return }
    nowPlayingFrame = selected?.id
    let state: Any = selected.map { $0.state as Any } ?? NSNull()
    emit("nowPlaying", ["state": state, "anyPlaying": !playingFrames.isEmpty || selected?.state["playbackState"] as? String == "playing"])
  }

  private func emitMediaAccess() {
    guard let view = webView else { return }
    emit("mediaAccess", [
      "camera": view.cameraCaptureState == .active, "microphone": view.microphoneCaptureState == .active, "screen": false,
    ])
    publishMedia(view)
  }

  func loadURL(_ url: String, userInitiated: Bool) {
    loadURL(url, retry: false)
  }

  private func loadURL(_ url: String, retry: Bool) {
    guard let view = webView, let target = URL(string: url) else { return }
    cancelAutomaticPiP()
    dialogs.reset()
    showingError = false
    if !constructorNavigation && !retry { emit("requestAccepted", ["url": url]) }
    view.progressLoadID = UUID()
    emit("execution", ["url": url, "constructor": constructorNavigation, "retry": retry, "loadId": view.progressLoadID.uuidString])
    if target.isFileURL {
      view.progressNavigation = view.loadFileURL(target, allowingReadAccessTo: target.deletingLastPathComponent())
    } else {
      view.progressNavigation = view.load(URLRequest(url: target))
    }
  }

  func goBack() {
    if webView?.canGoBack == true { dialogs.reset() }
    webView?.goBack()
  }

  func goForward() {
    if webView?.canGoForward == true { dialogs.reset() }
    webView?.goForward()
  }

  func go(toHistoryOffset offset: Int) {
    guard let view = webView, let item = view.backForwardList.item(at: offset) else { return }
    dialogs.reset()
    view.go(to: item)
  }

  func reload() {
    if showingError, let url = errorURL { return loadURL(url.absoluteString, retry: true) }
    dialogs.reset()
    webView?.reload()
  }

  func reloadIgnoringCache() {
    if showingError, let url = errorURL { return loadURL(url.absoluteString, retry: true) }
    dialogs.reset()
    webView?.reloadFromOrigin()
  }

  func stopLoading() { webView?.stopLoading() }

  func focusPage() {
    guard let view = webView else { return }
    window?.makeFirstResponder(view)
  }

  func setMuted(_ on: Bool) {
    if on { cancelPendingPiP() }
    muted = on
    webView?.pageMuted = on
    let code = muteScript
    runInWorld(code)
    for frame in mediaFrames.values where !frame.isMainFrame { runInWorld(code, frame: frame) }
  }

  private var muteScript: String { "window.__solara && window.__solara.mute(\(muted ? "true" : "false"))" }

  var origin: String? {
    guard let url = webView?.url, let scheme = url.scheme?.lowercased(), let host = url.host, scheme == "http" || scheme == "https" else { return nil }
    return "\(scheme)://\(host.lowercased())" + (url.port.map { ":\($0)" } ?? "")
  }


  private func runInWorld(_ code: String, frame: WKFrameInfo? = nil, completion: ((Any?) -> Void)? = nil) {
    guard let view = webView else {
      completion?(nil)
      return
    }
    view.evaluateJavaScript(code, in: frame, in: WebKitHub.world) { result in
      if case .success(let value) = result { completion?(value) } else { completion?(nil) }
    }
  }

  private var host: String { webView?.url?.host?.lowercased() ?? "" }

  func zoomStep(_ direction: Int) {
    guard let view = webView else { return }
    let current = view.pageZoom
    var next = 1.0
    if direction > 0 { next = Self.zoomLevels.first { $0 > current + 0.001 } ?? current }
    if direction < 0 { next = Self.zoomLevels.last { $0 < current - 0.001 } ?? current }
    view.pageZoom = next
    if !host.isEmpty { WebKitHub.shared.setZoom(next, profile: profile, host: host) }
    emitZoom()
  }

  private func emitZoom() {
    guard let view = webView else { return }
    emit("zoom", ["zoom": view.pageZoom, "host": host, "isDefault": abs(view.pageZoom - 1) < 0.001, "pinchScale": view.magnification])
  }

  func find(_ text: String, forward: Bool, findNext: Bool) {
    guard let view = webView else { return }
    if text.isEmpty {
      findText = ""
      return emit("find", ["count": 0, "active": 0, "final": true])
    }
    let fresh = text != findText
    findText = text
    let configuration = WKFindConfiguration()
    configuration.backwards = !forward
    configuration.caseSensitive = false
    configuration.wraps = true
    let quoted = Self.jsString(text)
    runInWorld("window.__solara ? window.__solara.count(\(quoted)) : 0") { [weak self] value in
      guard let self, self.findText == text else { return }
      self.findCount = (value as? NSNumber)?.intValue ?? 0
      view.find(text, configuration: configuration) { [weak self] result in
        guard let self, self.findText == text else { return }
        if !result.matchFound {
          self.findActive = 0
        } else if fresh || self.findActive == 0 {
          self.findActive = 1
        } else if findNext && self.findCount > 0 {
          self.findActive = forward ? self.findActive % self.findCount + 1 : (self.findActive + self.findCount - 2) % self.findCount + 1
        }
        let count = result.matchFound ? max(self.findCount, 1) : 0
        self.emit("find", ["count": count, "active": min(self.findActive, count), "final": true])
      }
    }
  }

  func stopFinding(_ clearSelection: Bool) {
    findText = ""
    findActive = 0
    if clearSelection { runInWorld("getSelection().removeAllRanges()") }
  }

  static func jsString(_ text: String) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: [text]), let json = String(data: data, encoding: .utf8) else { return "\"\"" }
    return String(json.dropFirst().dropLast())
  }

  func print() {
    guard let view = webView, let window else { return }
    if WebKitHub.background { return NSLog("[webkit] print panel (background mode, not shown)") }
    let operation = view.printOperation(with: NSPrintInfo.shared)
    operation.view?.frame = view.bounds
    operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
  }

  func runPageCommand(_ name: String) {
    if name == "systemPrint" { print() }
  }

  func executeJavaScript(_ code: String) {
    webView?.evaluateJavaScript(code, in: nil, in: .page) { _ in }
  }

  func evaluate(_ code: String, completion: @escaping (String?) -> Void) {
    guard let view = webView else { return completion(nil) }
    let body = "return await new Promise((resolve) => { const post = (kind, json) => { if (kind === \"result\") resolve(json); }; setTimeout(() => resolve(null), 3000); try {\n\(code)\n} catch (e) { resolve(null); } });"
    view.callAsyncJavaScript(body, arguments: [:], in: nil, in: WebKitHub.world) { result in
      if case .success(let value) = result { completion(value as? String) } else { completion(nil) }
    }
  }

  func capturePicture(_ scale: Double, completion: @escaping ([String: Any]?) -> Void) {
    guard let view = webView, let window, !view.isHidden else { return completion(nil) }
    let inWindow = convert(bounds, to: nil)
    let top = window.contentView?.frame.height ?? 0
    let frame: [Double] = [inWindow.minX, top - inWindow.maxY, inWindow.width, inWindow.height]
    let configuration = WKSnapshotConfiguration()
    configuration.snapshotWidth = NSNumber(value: Double(view.bounds.width) * max(0.1, min(scale, 2)))
    view.takeSnapshot(with: configuration) { image, _ in
      guard let image, let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
        let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: scale < 0.5 ? 0.55 : 0.75])
      else { return completion(nil) }
      completion(["data": jpeg.base64EncodedString(), "frame": frame])
    }
  }

  func navigationEntries() -> [[String: Any]] {
    guard let list = webView?.backForwardList else { return [] }
    let entry = { (item: WKBackForwardListItem, current: Bool) -> [String: Any] in
      ["url": item.url.absoluteString, "title": item.title ?? "", "current": current]
    }
    var entries = list.backList.map { entry($0, false) }
    if let current = list.currentItem { entries.append(entry(current, true)) }
    entries += list.forwardList.map { entry($0, false) }
    return entries
  }

  func downloadFavicon(_ url: String, completion: @escaping ([String: Any]?) -> Void) {
    SolaraCoreFavicons.fetch(url, page: webView?.backForwardList.currentItem?.url.absoluteString ?? "", profile: profile, name: nil) { completion($0) }
  }

  func mediaCommand(_ action: String, seconds: Double) {
    let frame = nowPlayingFrame.flatMap { mediaFrames[$0] }
    if ["togglemicrophone", "togglecamera", "hangup"].contains(action) {
      guard frame?.isMainFrame == true, let view = webView, view.mainMedia?.id == nowPlayingFrame,
        (view.mainMedia?.state["actions"] as? [String])?.contains(action) == true,
        view.microphoneCaptureState == .active || view.cameraCaptureState == .active else { return }
    }
    let expected = Self.jsString(nowPlayingFrame ?? "")
    runInWorld("window.__solara && window.__solara.media(\(Self.jsString(action)), \(seconds.isFinite ? seconds : 0), \(expected))", frame: frame?.isMainFrame == true ? nil : frame)
  }

  func exitPictureInPicture() {
    pipRequest = UUID()
    webView?.automaticPiP = nil
    webView?.leavePiP()
  }

  func togglePictureInPicture(completion: @escaping (Bool) -> Void) {
    cancelPendingPiP()
    let request = UUID()
    pipRequest = request
    webView?.automaticPiP = nil
    choosePiP(request, automatic: false, completion: completion)
  }

  private func choosePiP(_ request: UUID, automatic: Bool, completion: @escaping (Bool) -> Void) {
    let frames: [WKFrameInfo?] = [nil] + mediaFrames.values.filter { !$0.isMainFrame }
    var remaining = frames.count
    var best: (choice: WebKitPiPChoice, frame: WKFrameInfo?)?
    for frame in frames {
      runInWorld("window.__solara?.pipChoice(\(automatic))", frame: frame) { [weak self, weak source = window] value in
        if let choice = WebKitPiPChoice(value), best.map({ $0.choice < choice }) ?? true {
          best = (choice, frame)
        }
        remaining -= 1
        guard remaining == 0 else { return }
        guard let self, !self.closed, self.pipRequest == request else { return completion(false) }
        if automatic {
          guard let best, !best.choice.active, best.choice.since > 0, let source, self.window === source,
            self.canStartAutomaticPiP else { return completion(false) }
          return SolaraCoreHost.confirmDeparture(self.visible ? source : nil, owner: self) { [weak self, weak source] in
            guard let self, let source, self.window === source, self.pipRequest == request, self.webView?.automaticPiP == request,
              self.canStartAutomaticPiP, WebKitHub.shared.yieldPiP(to: self, commit: false) else { return completion(false) }
            let code = "window.__solara?.pictureInPicture(true, \(Self.jsString(best.choice.frame)), '\(request.uuidString)', \(best.choice.since))"
            self.runInWorld(code, frame: best.frame) { completion($0 as? Bool == true) }
          }
        }
        guard let best else {
          self.pictureInPictureChanged(false, frame: nil)
          return completion(false)
        }
        if !best.choice.active { self.pictureInPictureChanged(false, frame: nil) }
        let code = "window.__solara?.pictureInPicture(\(!best.choice.active), \(Self.jsString(best.choice.frame)))"
        self.runInWorld(code, frame: best.frame) { completion($0 as? Bool == true) }
      }
    }
  }

  func securityInfo() -> [String: Any] {
    guard let view = webView, let url = view.url, !showingError else {
      return ["level": "none", "url": webView?.url?.absoluteString ?? "", "origin": NSNull()]
    }
    let scheme = url.scheme?.lowercased() ?? ""
    var origin: Any = NSNull()
    if let host = url.host, scheme == "http" || scheme == "https" {
      origin = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
    }
    var info: [String: Any] = ["url": url.absoluteString, "origin": origin]
    switch scheme {
    case "https":
      info["level"] = view.hasOnlySecureContent ? "secure" : "mixed"
      if let trust = view.serverTrust, let certificate = Self.certificate(trust) { info["certificate"] = certificate }
    case "http": info["level"] = "insecure"
    case "file": info["level"] = "local"
    default: info["level"] = "none"
    }
    return info
  }

  private func emitSecurity() {
    guard webView != nil else { return }
    emit("security", securityInfo())
  }

  static func certificate(_ trust: SecTrust) -> [String: Any]? {
    guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
    let keys = [kSecOIDX509V1SubjectName, kSecOIDX509V1IssuerName, kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter] as CFArray
    let values = SecCertificateCopyValues(leaf, keys, nil) as? [String: [String: Any]] ?? [:]
    func principal(_ oid: CFString) -> [String: Any] {
      let entries = values[oid as String]?[kSecPropertyKeyValue as String] as? [[String: Any]] ?? []
      func field(_ name: CFString) -> [String] {
        entries.filter { ($0[kSecPropertyKeyLabel as String] as? String) == name as String }.compactMap { $0[kSecPropertyKeyValue as String] as? String }
      }
      let common = field(kSecOIDCommonName).first ?? ""
      return ["commonName": common, "displayName": common, "organizations": field(kSecOIDOrganizationName), "country": field(kSecOIDCountryName).first ?? ""]
    }
    func date(_ oid: CFString) -> Double {
      guard let value = values[oid as String]?[kSecPropertyKeyValue as String] as? NSNumber else { return 0 }
      return (value.doubleValue + Date.timeIntervalBetween1970AndReferenceDate) * 1000
    }
    let der = SecCertificateCopyData(leaf) as Data
    let sha = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: " ")
    return [
      "subject": principal(kSecOIDX509V1SubjectName), "issuer": principal(kSecOIDX509V1IssuerName),
      "validFrom": date(kSecOIDX509V1ValidityNotBefore), "validUntil": date(kSecOIDX509V1ValidityNotAfter),
      "sha256": sha, "chainLength": chain.count,
    ]
  }

  func clearSiteData(_ completion: @escaping ([String: Any]) -> Void) {
    guard !host.isEmpty else { return completion(["cookies": false, "storage": false]) }
    WebKitHub.shared.clearSiteData(profile: profile, host: host, completion: completion)
  }

  func pageMessage(_ kind: String, data: Any?, frame: String, frameInfo: WKFrameInfo) {
    guard !closed, webView != nil else { return }
    let dict = data as? [String: Any]
    let main = frameInfo.isMainFrame
    switch kind {
    case "media":
      guard let dict else { return }
      mediaFrames[frame] = frameInfo
      if (dict["muted"] as? Bool ?? false) != muted { runInWorld(muteScript, frame: main ? nil : frameInfo) }
      if dict["playing"] as? Bool == true { playingFrames.insert(frame) } else { playingFrames.remove(frame) }
      emit("media", ["playing": !playingFrames.isEmpty, "muted": muted])
    case "nowPlaying":
      guard let view = webView else { return }
      if var state = dict, !state.isEmpty {
        state["main"] = main
        mediaFrames[frame] = frameInfo
        if main { view.mainMedia = (frame, state) }
        else { view.childMedia = (frame, state) }
      } else if main {
        if view.mainMedia?.id == frame { view.mainMedia = nil }
      } else if view.childMedia?.id == frame {
        view.childMedia = nil
      }
      publishMedia(view)
    #if DEBUG
    case "pipCaptionTrack":
      guard let dict, let mode = UserDefaults.standard.string(forKey: "ACWebKitPiPCaptionMode"),
        ["showing", "hidden"].contains(mode),
        let payload = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes]),
        let line = String(data: payload, encoding: .utf8)
      else { return }
      Logger(subsystem: "network.benson.solara.dev", category: "WebKitPiPCaptions").notice("\(line, privacy: .public)")
    #endif
    case "pip":
      let active = dict?["active"] as? Bool ?? false
      let request = dict?["request"] as? String ?? ""
      guard active else {
        guard webView?.pipFrameID == nil || webView?.pipFrameID == frame else { return }
        return pictureInPictureChanged(false, frame: frameInfo)
      }
      if request.isEmpty {
        cancelAutomaticPiP()
        mediaFrames[frame] = frameInfo
        webView?.pipFrameID = frame
        pictureInPictureChanged(true, frame: frameInfo)
        return
      }
      guard request == webView?.automaticPiP?.uuidString else { return }
      let receipt = pipRequest
      runInWorld("window.__solara?.pipActive(\(Self.jsString(frame)), '\(request)')", frame: main ? nil : frameInfo) { [weak self] result in
        guard let self, !self.closed, self.pipRequest == receipt, self.webView?.automaticPiP?.uuidString == request,
          result as? Bool == true else { return }
        self.mediaFrames[frame] = frameInfo
        guard WebKitHub.shared.yieldPiP(to: self, commit: true) else { return self.cancelAutomaticPiP() }
        self.webView?.pipFrameID = frame
        self.pictureInPictureChanged(true, frame: frameInfo)
      }
    case "status":
      emit("status", ["text": data as? String ?? ""])
    case "icons":
      guard main, let urls = dict?["urls"] as? [String], let first = urls.first else { return }
      emit("favicon", ["url": first, "urls": urls])
    case "scroll":
      guard main, let state = dict?["state"] as? String, ["down", "up", "top"].contains(state) else { return }
      emit("pageMessage", ["kind": "scroll", "data": ["state": state]])
    default: break
    }
  }

  private var downloadNavigation: (url: URL, type: WKNavigationType)?

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    if action.targetFrame?.isMainFrame == true { downloadNavigation = nil }
    guard let url = action.request.url else { return decisionHandler(.allow) }
    let scheme = url.scheme?.lowercased() ?? ""
    let webSchemes: Set<String> = ["http", "https", "file", "about", "data", "blob", "javascript", "webkit-pdfjs-viewer"]
    if !webSchemes.contains(scheme) {
      decisionHandler(.cancel)
      guard action.sourceFrame.isMainFrame, self.webView === webView, !closed else { return }
      let source = action.sourceFrame.securityOrigin
      let origin = source.host.isEmpty ? nil : "\(source.protocol)://\(source.host)" + (source.port > 0 ? ":\(source.port)" : "")
      if let request = WebKitHub.shared.externalAppRequest(url: url, origin: origin, profile: profile, webView: webView) {
        retireExternalAppRequest()
        externalAppRequestId = request["id"] as? String
        emit("externalApp", request)
      }
      return
    }
    if action.navigationType == .linkActivated, action.targetFrame != nil {
      let flags = action.modifierFlags
      if flags.contains(.command) || action.buttonNumber == 2 {
        decisionHandler(.cancel)
        let disposition = flags.contains(.shift) ? "foreground" : "background"
        return emit("openWindow", ["url": url.absoluteString, "disposition": disposition, "userGesture": true])
      }
      if flags.contains(.option) { return decisionHandler(.download) }
    }
    WebKitHub.shared.contentBlocker.prepare(webView.configuration.userContentController, url: action.targetFrame?.isMainFrame == true && !action.shouldPerformDownload ? url : nil) { [weak self, weak webView] error in
      guard let self, let webView, self.webView === webView, !self.closed else { return decisionHandler(.cancel) }
      if let error {
        decisionHandler(.cancel)
        NSLog("[webkit-blocker] navigation blocked: %@", error.localizedDescription)
        self.emit("loadError", ["url": url.absoluteString, "code": NSURLErrorCannotLoadFromNetwork, "text": error.localizedDescription])
        return
      }
      if action.targetFrame?.isMainFrame == true && !action.shouldPerformDownload {
        self.downloadNavigation = (url, action.navigationType)
      }
      decisionHandler(action.shouldPerformDownload ? .download : .allow)
    }
  }

  func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
    let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
    let attachment = disposition.hasPrefix("attachment")
    let download = !response.canShowMIMEType || (attachment && response.isForMainFrame)
    if response.isForMainFrame && !download { downloadNavigation = nil }
    if response.isForMainFrame { WebKitHub.shared.contentBlocker.sync(webView, url: download ? webView.backForwardList.currentItem?.url : response.response.url) }
    decisionHandler(download ? .download : .allow)
  }

  func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
    adoptDownload(download, from: webView, type: navigationAction.navigationType)
  }

  func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
    let start = navigationResponse.isForMainFrame ? downloadNavigation : nil
    if navigationResponse.isForMainFrame { downloadNavigation = nil }
    let type = start?.url == download.originalRequest?.url ? start?.type : nil
    adoptDownload(download, from: webView, type: type ?? .other)
  }

  private func adoptDownload(_ download: WKDownload, from webView: WKWebView, type: WKNavigationType) {
    let gesture = WebKitDownloads.gesture(type, initiated: download.isUserInitiated)
    WebKitHub.shared.downloads.adopt(download, profile: profile, webView: webView, gesture: gesture)
    let url = download.originalRequest?.url?.absoluteString ?? ""
    emit("downloadNavigation", ["url": url, "committedUrl": webView.backForwardList.currentItem?.url.absoluteString ?? "", "skipped": false])
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    guard self.webView === webView else { return }
    dialogs.reset()
    retireExternalAppRequest()
    let committedURL = webView.backForwardList.currentItem?.url ?? webView.url
    emit("documentCommitted", ["url": showingError ? "" : (committedURL?.absoluteString ?? ""), "replayed": false])
    WebKitHub.shared.contentBlocker.sync(webView, url: webView.backForwardList.currentItem?.url ?? webView.url)
    if !showingError { errorURL = nil }
    pipRequest = UUID()
    self.webView?.automaticPiP = nil
    self.webView?.pictureInPictureFrame = nil
    pictureInPictureChanged(false, frame: nil)
    resetMedia()
    if !host.isEmpty {
      let zoom = WebKitHub.shared.zoom(profile: profile, host: host)
      if abs(webView.pageZoom - zoom) > 0.001 { webView.pageZoom = zoom }
    }
    if muted { setMuted(true) }
    emitZoom()
    emitSecurity()
    queueNavigation()
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    if muted { setMuted(true) }
    queueNavigation()
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    guard let view = webView as? SolaraWKWebView, view === self.webView else { return }
    pipRequest = UUID()
    if view.pictureInPictureFrame != nil || view.automaticPiP != nil { exitPictureInPicture() }
    dialogs.reset()
    if showingError && view.url != errorURL { showingError = false }
    if !showingError {
      if view.progressNavigation !== navigation {
        view.progressNavigation = navigation
        view.progressLoadID = UUID()
      }
      emit("pageLoadStarted", ["loadId": view.progressLoadID.uuidString])
    }
    emit("status", ["text": ""])
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    WebKitHub.shared.contentBlocker.sync(webView, url: webView.backForwardList.currentItem?.url)
    failed(webView, error)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    failed(webView, error)
  }

  private func failed(_ webView: WKWebView, _ error: Error) {
    let nsError = error as NSError
    if nsError.code == NSURLErrorCancelled || (nsError.domain == "WebKitErrorDomain" && (nsError.code == 102 || nsError.code == 204)) {
      return queueNavigation()
    }
    let failing = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView.url
    emit("loadError", ["url": failing?.absoluteString ?? "", "code": nsError.code, "text": nsError.localizedDescription])
    guard let failing else { return queueNavigation() }
    errorURL = failing
    showingError = true
    webView.loadHTMLString(Self.errorPage(failing, nsError), baseURL: failing)
  }

  static func errorPage(_ url: URL, _ error: NSError) -> String {
    let escape = { (text: String) in
      text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
    return """
      <!doctype html><html><head><meta charset="utf-8"><meta name="color-scheme" content="light dark"><title>Can't Open This Page</title>
      <style>body{font:13px -apple-system,system-ui;display:flex;align-items:center;justify-content:center;height:90vh;margin:0;color:#555}
      @media (prefers-color-scheme: dark){body{color:#bbb;background:#1e1e1e}}main{max-width:460px;text-align:center}
      h1{font-size:20px;font-weight:600;color:CanvasText;margin:0 0 8px}p{margin:4px 0;word-break:break-word}</style></head>
      <body><main><h1>Can't open this page</h1><p>\(escape(url.host ?? url.absoluteString))</p><p>\(escape(error.localizedDescription))</p></main></body></html>
      """
  }

  private func resetMedia() {
    playingFrames.removeAll()
    mediaFrames.removeAll()
    if nowPlayingFrame != nil { emit("nowPlaying", ["state": NSNull(), "anyPlaying": !playingFrames.isEmpty]) }
    nowPlayingFrame = nil
    self.webView?.mainMedia = nil
    self.webView?.childMedia = nil
    self.webView?.captureOrigins.removeAll()
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    guard self.webView === webView else { return }
    dialogs.reset()
    retireExternalAppRequest()
    pipRequest = UUID()
    self.webView?.automaticPiP = nil
    self.webView?.pictureInPictureFrame = nil
    pictureInPictureChanged(false, frame: nil)
    resetMedia()
    emit("crashed", ["status": 0, "reason": "crashed", "code": 0])
  }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
               windowFeatures: WKWindowFeatures) -> WKWebView? {
    configuration.userContentController = WebKitHub.shared.makeUserContentController()
    let child = SolaraWKWebView(frame: .zero, configuration: configuration)
    child.navigationDelegate = WebKitHub.shared.contentBlocker
    WebKitHub.shared.contentBlocker.bind(child)
    let id = WebKitHub.shared.offer(child)
    let flags = action.modifierFlags
    let popup = windowFeatures.width != nil || windowFeatures.height != nil
    let disposition = flags.contains(.command) || action.buttonNumber == 2 ? (flags.contains(.shift) ? "foreground" : "background") : popup ? "popup" : "foreground"
    emit("openWindow", ["url": action.request.url?.absoluteString ?? "", "disposition": disposition, "adoptId": id, "userGesture": true])
    return child
  }

  func webViewDidClose(_ webView: WKWebView) {
    emit("windowClose")
  }

  func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
               type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
    let kinds: [String]
    switch type {
    case .camera: kinds = ["camera"]
    case .microphone: kinds = ["microphone"]
    default: kinds = ["camera", "microphone"]
    }
    let originString = "\(origin.protocol)://\(origin.host)" + (origin.port > 0 ? ":\(origin.port)" : "")
    WebKitHub.shared.requestPermission(browserId: browserId, profile: profile, origin: originString, kinds: kinds) { [weak webView] allowed in
      if allowed, let view = webView as? SolaraWKWebView {
        for kind in kinds { view.captureOrigins[kind, default: []].insert(originString) }
      }
      decisionHandler(allowed ? .grant : .deny)
    }
  }

  func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
               completionHandler: @escaping () -> Void) {
    guard !closed, self.webView === webView, !WebKitHub.background else { return completionHandler() }
    userSightChanged()
    let alert = NSAlert()
    alert.messageText = Self.sheetTitle(frame)
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    dialogs.enqueue(alert) { _ in completionHandler() }
  }

  func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
               completionHandler: @escaping (Bool) -> Void) {
    guard !closed, self.webView === webView, !WebKitHub.background else { return completionHandler(false) }
    userSightChanged()
    let alert = NSAlert()
    alert.messageText = Self.sheetTitle(frame)
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Cancel")
    dialogs.enqueue(alert, answer: completionHandler)
  }

  func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
               initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
    guard !closed, self.webView === webView, !WebKitHub.background else { return completionHandler(nil) }
    userSightChanged()
    let alert = NSAlert()
    alert.messageText = Self.sheetTitle(frame)
    alert.informativeText = prompt
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = defaultText ?? ""
    alert.accessoryView = field
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Cancel")
    dialogs.enqueue(alert) { completionHandler($0 ? field.stringValue : nil) }
  }

  static func sheetTitle(_ frame: WKFrameInfo) -> String {
    let host = frame.securityOrigin.host
    return host.isEmpty ? "This page says" : "\(host) says"
  }

  func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
               completionHandler: @escaping ([URL]?) -> Void) {
    guard let window else { return completionHandler(nil) }
    if WebKitHub.background {
      NSLog("[webkit] file panel (background mode, not shown)")
      return completionHandler(nil)
    }
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection
    panel.canChooseDirectories = parameters.allowsDirectories
    panel.canChooseFiles = true
    panel.beginSheetModal(for: window) { completionHandler($0 == .OK ? panel.urls : nil) }
  }
}
