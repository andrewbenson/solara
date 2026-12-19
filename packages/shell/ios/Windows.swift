import AppKit
import os

public enum LittleWindowEvent: Sendable {
  case focused, frame([Double]), closed
}

public enum WorkspaceWindowEvent: Sendable {
  case focused
  case frame([Double])
  case fullScreen(Bool)
  case closed
}

#if DEBUG
@MainActor
public enum WindowDriver {
  #if SOLARA_PROBES
  public static func immediateClick(_ id: String, x: Double, y: Double, done: @escaping ([String: Any]) -> Void) {
    KeyEquivalents.click(windowId: id, ["x": x, "y": y, "asKey": true, "wait": 0], done)
  }

  public static func tracePages(_ window: NSWindow, closing: NSWindow?, seconds: Double, done: @escaping @MainActor ([[String: Any]]) -> Void) {
    PageFrameProbe.trace(window, closing: closing, seconds: seconds, done: done)
  }
  #endif

  public static var restartToUpdateShown: Bool? { MainMenu.restartToUpdateShown }

  public static func dispatchMenu(_ command: String, argument: String?, windowId: String) -> [String: Any] {
    if command == "closeWindow" {
      WindowManager.shared.windows[windowId]?.performClose(nil)
    } else {
      MenuTarget.shared.dispatchCommand(command, arg: argument, windowId: windowId)
    }
    return ["appearance": NSApp.appearance?.name.rawValue ?? "auto"]
  }

  public static func pageLayers(_ window: NSWindow) -> [[String: Any]] {
    window.contentView.map { PageFrameProbe.describe($0) } ?? []
  }

  public static func retentionRequests(reset: Bool) -> [String] {
    if reset { WindowManager.shared.devRetentionRequests = [] }
    return WindowManager.shared.devRetentionRequests ?? []
  }

  public static func lifecycle(_ action: String, foregroundPolicy: Bool = false) -> [String: Any] {
    WindowManager.shared.devWindowLifecycle(action, foregroundPolicy: foregroundPolicy)
  }
}
#endif

public enum WindowHost {
  public static let littleContentReady = Notification.Name("SolaraLittleContentReady")
  @MainActor public static var createOnReopen: (() -> Void)?
  @MainActor public static var workspaceEvent: ((String, WorkspaceWindowEvent) -> Void)?
  public static var makeWindow: (() -> NSWindow)?
  @MainActor public static var littleWindowEvent: ((String, LittleWindowEvent) -> Void)?
  @MainActor public static var preparePageTransfers: ((String) -> Void)?
  @MainActor public static var retainedSplitResponder: ((String, NSWindow) -> NSView?)?
  @MainActor public static var closeRequest: ((String) -> Bool)?
  nonisolated(unsafe) public static var credentialAdmission: ((Bool) -> Void)?
  @MainActor public static var cancelWorkspaceCloseWarnings: (() -> Void)?
  @MainActor public static var publishesWindowTeardown: Bool { WindowManager.shared.publishesWindowTeardown }
  @MainActor public static func beginCommandFocus(_ command: String, windowId: String, allowTextField: Bool = false) -> Int? {
    guard let window = WindowManager.shared.windows[windowId] else { return nil }
    defer {
      NotificationCenter.default.post(name: Notification.Name("SolaraCommandWillDispatch"), object: window, userInfo: ["command": command])
    }
    let closesPanel = command == "closePanel"
    guard closesPanel || command == "newTab" || command == "findInPage" || command == "focusCommandBar" else { return nil }
    _ = FocusHandoff.shared.takeBegun()
    let generation = FocusHandoff.shared.begin(in: window, allowUnfocused: closesPanel || command == "focusCommandBar", allowTextField: closesPanel || allowTextField)
    _ = FocusHandoff.shared.takeBegun()
    return generation
  }
  @MainActor public static func commandFocusCurrent(_ generation: Int) -> Bool {
    FocusHandoff.shared.isCurrent(generation)
  }
  @MainActor public static func commandFocusEpoch(_ window: NSWindow) -> Int {
    FocusHandoff.shared.commandEpoch(in: window)
  }
  @MainActor public static func commandFocusLive(_ generation: Int) -> Bool {
    FocusHandoff.shared.isLive(generation)
  }
  @MainActor public static func cancelCommandFocus(_ generation: Int, restoring: Bool) {
    FocusHandoff.shared.cancel(generation, restoringSource: restoring)
  }
  @MainActor public static func endCommandFocus(_ windowId: String) {
    guard let window = WindowManager.shared.windows[windowId] else { return }
    FocusHandoff.shared.cancel(in: window)
  }
  @MainActor public static func window(id: String) -> NSWindow? { WindowManager.shared.windows[id] }
  @MainActor public static func contentView(_ id: String) -> NSView? { WindowManager.shared.windows[id]?.contentView }
  @MainActor public static func embeddedContent(of window: NSWindow) -> NSView? { ServerWindowDrag.embeddedRoot(window) }
  @MainActor public static func openBrowserWindow(
    _ id: String, frame: [Double]?, incognito: Bool, profile: String, title: String, focus: Bool, chromeWindow: String?,
    small: Bool, size: [Double]?, claim: String? = nil, pointer: CGPoint? = nil, behind: String? = nil,
    animated: Bool = true, lightsCenter: CGPoint? = nil
  ) {
    if let lightsCenter { WindowManager.shared.setTrafficLightsCenter(id: id, center: lightsCenter) }
    WindowManager.shared.open(id: id, frame: frame, incognito: incognito, title: title, focus: focus,
      kind: small ? "small" : "browser", profile: profile, size: size, behind: behind, chromeWindow: chromeWindow,
      claim: claim, pointer: pointer, animated: animated)
  }
  @MainActor public static var browserWindowIDs: Set<String> { WindowManager.shared.workspaceWindowIDs }
  @MainActor public static var canSyncWorkspaceWindows: Bool { !WindowManager.shared.isTerminating }
  @MainActor public static var workspaceActivationEpoch: Int? {
    canSyncWorkspaceWindows ? WindowManager.shared.quitAttempt : nil
  }
  @MainActor public static func restoreBrowserFullScreen(_ ids: [String], focus: String?) {
    WindowManager.shared.restoreFullScreen(ids: ids, focus: focus)
  }
  @MainActor public static func setBrowserWindowTitle(_ id: String, title: String) { WindowManager.shared.setTitle(id: id, title: title) }
  @MainActor public static func closeBrowserWindow(_ id: String) { WindowManager.shared.close(id: id) }
  @MainActor public static func cancelWindowClose(_ id: String, restoreFocus: Bool = true) { WindowManager.shared.cancelClose(id: id, restoreFocus: restoreFocus) }

  @MainActor public static func retainLastWindow(_ id: String, committingClose: Bool = false) -> Bool {
    WindowManager.shared.retainLastWindow(id: id, committingClose: committingClose)
  }
  @MainActor public static func animateClose(_ id: String, after replacement: String? = nil,
    done: @escaping @MainActor (Bool) -> Void
  ) {
    WindowManager.shared.animateClose(id: id, after: replacement) { completed in MainActor.assumeIsolated { done(completed) } }
  }
  @MainActor public static var hasClosableForeignKeyWindow: Bool {
    guard WindowManager.shared.keyWindowId == nil, let key = NSApp.keyWindow, !(key is NSPanel) else { return false }
    return key.styleMask.contains(.closable)
  }
  @MainActor public static func closeForeignKeyWindow() -> Bool { WindowManager.shared.closeForeignKeyWindow() }
  @MainActor public static func closeAuxiliaryWindow(_ id: String) -> Bool {
    guard WindowManager.shared.auxKinds[id] != nil else { return false }
    WindowManager.shared.close(id: id)
    return true
  }

  nonisolated(unsafe) public static var makeContentView: ((_ windowId: String) -> NSView)?
  #if !SOLARA_NATIVE_ONLY
  nonisolated(unsafe) public static var makeReactNativeView: ((_ module: String, _ props: [String: Any]) -> NSView?)?
  #endif
  @MainActor public static var prepareContent: ((_ windowId: String, _ root: NSView, _ committed: @escaping () -> Void) -> Bool)?
  nonisolated(unsafe) public private(set) static var openingKinds: [String: String] = [:]

  @MainActor public static func openAuxiliary(id: String, kind: String, title: String) {
    WindowManager.shared.open(id: id, frame: nil, incognito: false, title: title, focus: true, kind: kind)
  }

  #if SOLARA_PROBES
  @MainActor public static var retainedWindowId: String? { WindowManager.shared.retainedWindowId }
  #endif

  #if !SOLARA_NATIVE_ONLY
  public static func makeWindowGuest(_ id: String, kind: String) -> NSView? {
    makeReactNativeView?("main", ["windowId": id, "kind": kind])
  }
  #endif

  static func makeRootView(_ make: (String) -> NSView, id: String, kind: String) -> NSView {
    openingKinds[id] = kind
    defer { openingKinds[id] = nil }
    return make(id)
  }
  nonisolated(unsafe) public static var makeAuxController: ((_ windowId: String, _ kind: String) -> NSViewController?)?
}

final class WindowManager: NSObject, NSWindowDelegate {
  static let shared = WindowManager()

  private(set) var windows: [String: NSWindow] = [:]
  #if !SOLARA_NATIVE_ONLY
  var emit: ((String, [String: Any]) -> Void)?
  #endif
  private var closingFromJS = Set<String>()
  private weak var lastPlaced: NSWindow?
  private static let lastFrameKey = "SolaraLastWindowFrame"
  private var lastFrame = UserDefaults.standard.string(forKey: WindowManager.lastFrameKey) ?? UserDefaults.standard.string(forKey: "NSWindow Frame BrowserWindow")
  private(set) var auxKinds: [String: String] = [:]
  private(set) var smallIds = Set<String>()
  private var privateIds = Set<String>()
  private var retention = LastWindowRetention()
  private var closingIntents = Set<String>()
  private var termination = WindowTerminationLifecycle()
  var publishesWindowTeardown: Bool { termination.publishesWindowTeardown }
  var isTerminating: Bool { termination.isTerminating }
  var workspaceWindowIDs: Set<String> {
    Set(windows.keys.filter { auxKinds[$0] == nil && !smallIds.contains($0) })
      .union(pendingOrder.filter { pendingOpens[$0]?.kind == "browser" })
  }
  private var retainedPresentation: LastWindowPresentation?
  var retainedWindowId: String? { retention.id }

  func isRetained(_ id: String) -> Bool { retention.id == id }

  @discardableResult
  func retainLastWindow(id: String, committingClose: Bool = false) -> Bool {
    guard let window = windows[id] else { return false }
    let pendingBrowserIds = pendingOrder.filter { pendingOpens[$0]?.kind == "browser" }
    let browserIds = Set(windows.keys.filter { auxKinds[$0] == nil }).union(pendingBrowserIds)
    let privateIds = self.privateIds.union(pendingBrowserIds.filter { pendingOpens[$0]?.incognito == true })
    guard retention.retain(id, browserIds: browserIds, privateIds: privateIds, smallIds: smallIds, closingIds: closingIntents, terminating: termination.isTerminating) else {
      if committingClose, !termination.isTerminating { closingIntents.insert(id) }
      return false
    }
    if retainedPresentation == nil {
      let presentation = LastWindowPresentation(collection: window.collectionBehavior, excluded: window.isExcludedFromWindowsMenu)
      retainedPresentation = presentation
      window.isExcludedFromWindowsMenu = presentation.retainedExcluded
      window.collectionBehavior = presentation.retainedCollection
      NSApp.removeWindowsItem(window)
      reportKeptOnClose(id: id, on: true)
    }
    if keyOnReveal === window { keyOnReveal = nil }
    if typeAhead?.window === window { endTypeAhead(send: false) }
    window.orderOut(nil)
    CATransaction.flush()
    return true
  }

  private func revealRetained(id: String) {
    guard retention.reveal(id), let window = windows[id] else { return }
    if let presentation = retainedPresentation {
      window.collectionBehavior = presentation.collection
      window.isExcludedFromWindowsMenu = presentation.excluded
      if !presentation.excluded { NSApp.addWindowsItem(window, title: window.title, filename: false) }
    }
    retainedPresentation = nil
    if termination.publishesWindowTeardown { reportKeptOnClose(id: id, on: false) }
  }

  private func reportKeptOnClose(id: String, on: Bool) {
    let info: [String: Any] = ["id": id, "on": on]
    NotificationCenter.default.post(name: Notification.Name("SolaraWindowKeptOnCloseChanged"), object: nil, userInfo: info)
    #if !SOLARA_NATIVE_ONLY
    emit?("onWindowEvent", ["type": "keptOnClose", "id": id, "on": on])
    #endif
  }

  private var hasVisibleBrowserWindow: Bool {
    windows.contains { auxKinds[$0.key] == nil && $0.value.isVisible && !isRetained($0.key) }
  }

  func restoreRetainedWindow() -> Bool {
    guard retention.shouldReopen(hasVisibleBrowser: hasVisibleBrowserWindow, terminating: termination.isTerminating, background: retentionBackground),
      let id = retention.id, windows[id] != nil else { return false }
    focus(id: id)
    return true
  }

  private var retentionBackground: Bool {
    #if DEBUG
    return background && !devForegroundLifecycle
    #else
    return background
    #endif
  }

  #if DEBUG
  private var devForegroundLifecycle = false
  var devRetentionRequests: [String]?
  private var devCloseObservation: DevCloseObservation?

  private final class DevCloseObservation {
    weak var window: NSWindow?
    let number: Int
    var closed = false
    var exitSnapshot: [String: Any]?
    var observer: NSObjectProtocol?

    init(_ window: NSWindow) {
      self.window = window
      number = window.windowNumber
      observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
        guard let self, let watched = self.window, note.object as? NSWindow === watched else { return }
        self.closed = true
      }
    }

    deinit {
      if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var state: [String: Any] {
      var state: [String: Any] = ["number": number, "closed": closed, "visible": window?.isVisible ?? false, "allocated": window != nil]
      state["exitSnapshot"] = exitSnapshot
      return state
    }
  }

  fileprivate func snapshotCloseExit(_ window: NSWindow, opacity: CGFloat) {
    guard let observation = devCloseObservation, observation.window === window else { return }
    observation.exitSnapshot = ["visible": window.isVisible, "opacity": opacity]
  }

  private var devQuitTrace: [[String: Any]] = []
  private var devQuitCancellations = 0
  private var devQuitApprovals = 0
  private var devDownloadQuitPrompts = 0
  private var devDownloadQuitDecision: Bool?
  private var devHoldQuitSaveRecovery = false
  private var devQuitSaveRecoveryPending = false
  private var devQuitLogging: Bool {
    guard background, let directory = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"] else { return false }
    return FileManager.default.fileExists(atPath: directory + "/.solara-probe-scratch")
  }

  private func recordQuitEvent(_ event: String) {
    devQuitTrace.append(["event": event, "kept": retainedWindowId != nil])
    if devQuitTrace.count > 16 { devQuitTrace.removeFirst() }
  }

  func devWindowLifecycle(_ action: String, foregroundPolicy: Bool) -> [String: Any] {
    guard background else { return ["error": "background instances only"] }
    devForegroundLifecycle = foregroundPolicy
    defer { devForegroundLifecycle = false }
    switch action {
    case "dock":
      _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
    case "activation":
      NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
    case "inventory": break
    case "closeObservation":
      return ["closeObservation": devCloseObservation?.state as Any? ?? NSNull()]
    case let watch where watch.hasPrefix("watchClose:"):
      guard let window = windows[String(watch.dropFirst("watchClose:".count))] else { return ["error": "no window to watch"] }
      devCloseObservation = DevCloseObservation(window)
    case "cancelQuit":
      let before = quitAttempt
      NSApp.terminate(nil)
      guard quitStep == .saving, quitAttempt != before else { return ["error": "quit not admitted"] }
      rejectQuit()
    case "cancelDownloadQuit", "approveDownloadQuit":
      guard devQuitLogging else { return ["error": "scratch instances only"] }
      devDownloadQuitDecision = action == "approveDownloadQuit"
    case "holdQuitSaveRecovery":
      guard devQuitLogging else { return ["error": "scratch instances only"] }
      devHoldQuitSaveRecovery = true
    case "waitForQuitSave", "quitWithoutSaving":
      guard devQuitLogging, devQuitSaveRecoveryPending else { return ["error": "quit recovery is not active"] }
      devQuitSaveRecoveryPending = false
      resolveSaveRecovery(action == "waitForQuitSave" ? .wait : .quitWithoutSaving)
    case "quitState":
      guard devQuitLogging else { return ["error": "scratch instances only"] }
      return ["quit": ["cancelled": devQuitCancellations, "approved": devQuitApprovals,
        "downloadPrompts": devDownloadQuitPrompts, "trace": devQuitTrace,
        "saveChoices": devQuitSaveRecoveryPending ? SaveRecovery.allCases.map(\.rawValue) as Any : NSNull()]]
    default: return ["error": "unknown action"]
    }
    let listed = NSApp.windowsMenu?.items.compactMap { item in
      (item.target as? NSWindow ?? item.representedObject as? NSWindow)?.windowNumber
    } ?? []
    return [
      "retained": retainedWindowId as Any? ?? NSNull(),
      "closeObservation": devCloseObservation?.state as Any? ?? NSNull(),
      "windowsMenu": listed,
      "scriptingCount": ShellScripting.windows.count,
      "windows": windows.map { id, window in
        ["id": id, "number": window.windowNumber, "visible": window.isVisible,
         "excluded": window.isExcludedFromWindowsMenu, "collection": window.collectionBehavior.rawValue,
         "frame": [window.frame.origin.x, window.frame.origin.y, window.frame.width, window.frame.height]] as [String: Any]
      },
    ]
  }
  #endif

  func becameActive() {
    _ = restoreRetainedWindow()
  }

  func isBrowserWindow(_ window: NSWindow?) -> Bool {
    guard let id = id(of: window) else { return false }
    return auxKinds[id] == nil
  }

  private func isMainWindow(_ window: NSWindow?) -> Bool {
    guard let id = id(of: window) else { return false }
    return auxKinds[id] == nil && !smallIds.contains(id)
  }

  func id(of window: NSWindow?) -> String? {
    guard let window else { return nil }
    return windows.first { $0.value === window }?.key
  }

  var keyWindowId: String? { id(of: NSApp.keyWindow) ?? id(of: NSApp.mainWindow) }

  func closeForeignKeyWindow() -> Bool {
    guard keyWindowId == nil, let key = NSApp.keyWindow, !(key is NSPanel), key.styleMask.contains(.closable)
    else { return false }
    key.performClose(nil)
    return true
  }

  var keyBrowserWindow: NSWindow? { keyWindowId.flatMap { windows[$0] } }

  var closableWindow: NSWindow? {
    [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 }.first { $0.styleMask.contains(.closable) }
  }

  func toggleKeepOnTop() {
    guard let window = keyBrowserWindow else { return }
    window.level = window.level == .floating ? .normal : .floating
  }

  private struct PendingOpen {
    var frame: [Double]?, incognito: Bool, title: String, kind: String, profile: String?, size: [Double]?, behind: String
    var chromeWindow: String?
    var claim: String?
    var pointer: NSPoint?
    var animated: Bool
  }
  private var pendingOpens: [String: PendingOpen] = [:]
  private var pendingOrder: [String] = []
  private var contentShown = Set<String>()
  private var firstContentObservers: [String: NSObjectProtocol] = [:]
  private static let behindTimeout = 1.5
  private static let typeAheadWait = 2.5

  func nativeLittleWindow(_ id: String) -> Bool {
    smallIds.contains(id) && MainActor.assumeIsolated { WindowHost.littleWindowEvent != nil }
  }

  private func reportLittle(_ id: String, _ event: LittleWindowEvent) -> Bool {
    MainActor.assumeIsolated {
      guard let report = WindowHost.littleWindowEvent else { return false }
      report(id, event)
      return true
    }
  }

  func open(
    id: String, frame: [Double]?, incognito: Bool, title: String, focus: Bool, kind: String = "browser", profile: String? = nil,
    size: [Double]? = nil, behind: String? = nil, chromeWindow: String? = nil, claim: String? = nil, pointer: NSPoint? = nil,
    animated: Bool = false
  ) {
    if let existing = windows[id] {
      if focus { self.focus(id: id) }
      return
    }
    if kind == "small" { ChromeWindows.noteLittleWindowOpening() }
    if let behind, !focus, windows[behind] != nil, !contentShown.contains(behind) {
      if pendingOpens[id] == nil { pendingOrder.append(id) }
      pendingOpens[id] = PendingOpen(
        frame: frame, incognito: incognito, title: title, kind: kind, profile: profile, size: size, behind: behind, chromeWindow: chromeWindow,
        claim: claim, pointer: pointer, animated: animated)
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.behindTimeout) { [weak self] in self?.openPending(behind: behind) }
      return
    }
    let small = kind == "small"
    if kind != "browser" && !small { return openAux(id: id, kind: kind, title: title) }
    guard let makeWindow = WindowHost.makeWindow, let makeContentView = WindowHost.makeContentView else { return }
    if !small, ChromeWindows.takeDismissed(appWindow: id) {
      reportWorkspaceEvent(id, .closed)
      NotificationCenter.default.post(name: Notification.Name("SolaraPrivateWindowClosed"), object: nil, userInfo: ["id": id])
      #if !SOLARA_NATIVE_ONLY
      emit?("onWindowEvent", ["type": "close", "id": id])
      #endif
      return
    }
    if small, let claim, ChromeWindows.takeDismissed(appWindow: claim) {
      NotificationCenter.default.post(name: Notification.Name("SolaraPrivateWindowClosed"), object: nil, userInfo: ["id": id])
      if !reportLittle(id, .closed) {
        #if !SOLARA_NATIVE_ONLY
        emit?("onWindowEvent", ["type": "close", "id": id])
        #endif
      }
      return
    }
    if incognito { privateIds.insert(id) }
    if small { smallIds.insert(id) }
    if let chromeWindow = ChromeWindows.makeWindow(profile: profile, chromeWindow: chromeWindow, appWindow: small ? claim : id) {
      if incognito { chromeWindow.appearance = NSAppearance(named: .darkAqua) }
      let root = WindowHost.makeRootView(makeContentView, id: id, kind: small ? "small" : "browser")
      ChromeWindows.embed(root, in: chromeWindow)
      if small || animated, !chromeWindow.isVisible { entrances[id] = !small || frame == nil }
      holdUntilContent(chromeWindow, id: id, root: root, admit: !small)
      noteFirstContent(id: id, root: root)
      #if !SOLARA_NATIVE_ONLY
      if WindowHost.makeReactNativeView != nil { keepContentSizedAcrossReloads(id: id, root: root) }
      #endif
      ChromeWindows.onSwap { [weak self] from, to in self?.adopt(from: from, to: to) }
      observeDelegateNotifications(chromeWindow)
      if small { configureSmall(chromeWindow) }
      return show(chromeWindow, id: id, frame: frame, title: title, focus: focus, smallSize: small ? size ?? [] : nil, smallPointer: pointer, behind: behind)
    }
    let window = makeWindow()
    let controller = NSViewController()
    controller.view = WindowHost.makeRootView(makeContentView, id: id, kind: small ? "small" : "browser")
    controller.view.frame = NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size)
    window.contentViewController = controller
    window.delegate = self
    if incognito { window.appearance = NSAppearance(named: .darkAqua) }
    if small { configureSmall(window) }
    show(window, id: id, frame: frame, title: title, focus: focus, smallSize: small ? size ?? [] : nil, smallPointer: pointer)
  }

  private func show(
    _ window: NSWindow, id: String, frame: [Double]?, title: String, focus: Bool, smallSize: [Double]? = nil, smallPointer: NSPoint? = nil,
    behind: String? = nil
  ) {
    defer { LeftEdgeWatcher.shared.registered(id) }
    window.title = title
    if let smallSize, frame == nil { placeSmall(window, size: smallSize, pointer: smallPointer) } else if frame != nil || !window.isVisible { place(window, frame: frame) }
    relayoutRoot(window)
    windows[id] = window
    if let center = lightsCenters[id] { ChromeWindows.setTrafficLightsCenter(center, in: window) }
    if smallSize == nil { lastPlaced = window }
    if window.isMiniaturized {
      observeFrame(window)
      return reportFrame(window)
    }
    if focus, unrevealed[id] != nil {
      window.orderFront(nil)
      keyOnReveal = window
      holdTyping(in: window)
      unrevealed[id]!.append { [weak self, weak window] in
        guard let self, let window, self.windows[id] === window, self.keyOnReveal === window else { return }
        self.keyOnReveal = nil
        window.makeKeyAndOrderFront(nil)
        self.typeAheadKeyed(window)
      }
    } else if focus {
      window.makeKeyAndOrderFront(nil)
    } else if let behind, let above = windows[behind], above !== window, above.isVisible {
      window.order(.below, relativeTo: above.windowNumber)
    } else if let key = NSApp.keyWindow, key !== window {
      window.order(.below, relativeTo: key.windowNumber)
    } else {
      window.orderFront(nil)
    }
    observeFrame(window)
    reportFrame(window)
    if fullScreenEntering == nil, fullScreenQueue.first == id { nextFullScreen() }
  }

  private var fullScreenIds = Set<String>()
  private var fullScreenTransitions = Set<String>()
  private var fullScreenQueue: [String] = []
  private var fullScreenEntering: String?
  private var fullScreenFocus: String?
  private var fullScreenToggled = false
  private var fullScreenTurn = 0
  private static let fullScreenOpenWait = 5.0
  private static let fullScreenEnterWait = 3.0
  private static let fullScreenCloseWait = 8.0

  func restoreFullScreen(ids: [String], focus: String?) {
    fullScreenQueue = ids.filter { !fullScreenIds.contains($0) }
    fullScreenEntering = nil
    fullScreenFocus = focus
    fullScreenToggled = false
    nextFullScreen()
  }

  private func nextFullScreen() {
    fullScreenTurn += 1
    let turn = fullScreenTurn
    fullScreenEntering = nil
    guard let id = fullScreenQueue.first else { return endFullScreenRestore() }
    guard windows[id] != nil else {
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.fullScreenOpenWait) { [weak self] in
        guard let self, self.fullScreenTurn == turn else { return }
        self.giveUpFullScreen(id)
      }
      return
    }
    fullScreenEntering = id
    whenRevealed(id) { [weak self] in
      guard let self, self.fullScreenTurn == turn else { return }
      guard let window = self.windows[id], window.isVisible, !window.isMiniaturized else { return self.giveUpFullScreen(id) }
      if self.fullScreenIds.contains(id) { return self.enteredFullScreen(id) }
      self.fullScreenToggled = true
      window.toggleFullScreen(nil)
      guard self.fullScreenTurn == turn else { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.fullScreenEnterWait) { [weak self] in
        guard let self, self.fullScreenTurn == turn else { return }
        self.giveUpFullScreen(id)
      }
    }
  }

  private func enteredFullScreen(_ id: String) {
    guard fullScreenQueue.first == id else { return }
    fullScreenQueue.removeFirst()
    DispatchQueue.main.async { [weak self] in self?.nextFullScreen() }
  }

  private func reportWorkspaceEvent(_ id: String, _ event: WorkspaceWindowEvent) {
    guard !termination.isTerminating else { return }
    MainActor.assumeIsolated { WindowHost.workspaceEvent?(id, event) }
  }

  private func giveUpFullScreen(_ id: String) {
    if !fullScreenIds.contains(id) {
      reportWorkspaceEvent(id, .fullScreen(false))
      #if !SOLARA_NATIVE_ONLY
      emit?("onWindowEvent", ["type": "fullScreen", "id": id, "on": false])
      #endif
    }
    fullScreenQueue.removeAll { $0 == id }
    nextFullScreen()
  }

  private func endFullScreenRestore() {
    let focus = fullScreenFocus.flatMap { isRetained($0) ? nil : windows[$0] }
    fullScreenFocus = nil
    guard fullScreenToggled, let focus, !background, NSApp.isActive else { return }
    fullScreenToggled = false
    focus.makeKeyAndOrderFront(nil)
  }

  @objc private func fullScreenChanged(_ notification: Notification) {
    guard let window = notification.object as? NSWindow, let id = id(of: window) else { return }
    if notification.name == NSWindow.willEnterFullScreenNotification || notification.name == NSWindow.willExitFullScreenNotification {
      fullScreenTransitions.insert(id)
      return
    }
    fullScreenTransitions.remove(id)
    let entered = notification.name == NSWindow.didEnterFullScreenNotification
    if entered { fullScreenIds.insert(id) } else { fullScreenIds.remove(id) }
    if isMainWindow(window) {
      let fullScreen = entered && !ChromeWindows.fullScreenIsForPage(window)
      reportWorkspaceEvent(id, .fullScreen(fullScreen))
      #if !SOLARA_NATIVE_ONLY
      emit?("onWindowEvent", ["type": "fullScreen", "id": id, "on": fullScreen])
      #endif
    }
    if entered, fullScreenEntering == id { enteredFullScreen(id) }
    if let exit = exits[id], exit.fullScreen {
      DispatchQueue.main.async { [weak self] in self?.continueFullScreenClose(id, exit: exit) }
    }
  }

  private func isFullScreen(_ window: NSWindow, id: String) -> Bool {
    fullScreenIds.contains(id) || window.styleMask.contains(.fullScreen)
  }

  private func continueFullScreenClose(_ id: String, exit: WindowExit) {
    guard exits[id] === exit, let window = exit.window, windows[id] === window,
      !fullScreenTransitions.contains(id) else { return }
    guard isFullScreen(window, id: id) else { return finishCloseAnimation(id, exit: exit) }
    window.toggleFullScreen(nil)
  }

  private final class WindowExit {
    weak var window: NSWindow?
    var callbacks: [(Bool) -> Void]
    let fullScreen: Bool

    init(window: NSWindow, fullScreen: Bool, done: @escaping (Bool) -> Void) {
      self.window = window
      self.fullScreen = fullScreen
      callbacks = [done]
    }
  }

  private var unrevealed: [String: [() -> Void]] = [:]
  private var revealObservers: [String: NSObjectProtocol] = [:]
  private var entrances: [String: Bool] = [:]
  private var exits: [String: WindowExit] = [:]

  private func holdUntilContent(_ window: NSWindow, id: String, root: NSView, admit: Bool) {
    let needsReveal = !window.isVisible
    if needsReveal {
      window.alphaValue = 0
      unrevealed[id] = []
    }
    let reveal: () -> Void = { [weak self, weak window] in
      guard let self, let window, self.windows[id] === window else { return }
      if let observer = self.revealObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
      guard needsReveal, let waiting = self.unrevealed.removeValue(forKey: id) else { return }
      if let scales = self.entrances.removeValue(forKey: id) {
        WindowMotion.enter(window, style: self.motionStyle(id), scales: scales)
      } else {
        window.alphaValue = 1
      }
      CATransaction.flush()
      waiting.forEach { $0() }
    }
    let committed: () -> Void = needsReveal ? reveal : {}
    if admit, MainActor.assumeIsolated({ WindowHost.prepareContent?(id, root, committed) == true }) { return }
    #if !SOLARA_NATIVE_ONLY
    let contentReady = admit ? Notification.Name("RCTContentDidAppearNotification") : WindowHost.littleContentReady
    #else
    guard !admit else { return }
    let contentReady = WindowHost.littleContentReady
    #endif
    revealObservers[id] = NotificationCenter.default.addObserver(forName: contentReady, object: root, queue: .main) { _ in
      CATransaction.begin()
      CATransaction.setCompletionBlock {
        DispatchQueue.main.async {
          reveal()
          NotificationCenter.default.post(name: Notification.Name("SolaraWindowChromeCommitted"), object: root)
        }
      }
      root.layoutSubtreeIfNeeded()
      root.displayIfNeeded()
      CATransaction.commit()
      CATransaction.flush()
    }
  }

  private func noteFirstContent(id: String, root: NSView) {
    if let old = firstContentObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(old) }
    firstContentObservers[id] = NotificationCenter.default.addObserver(
      forName: Notification.Name("SolaraWindowChromeCommitted"), object: root, queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      if let observer = self.firstContentObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
      guard self.windows[id] != nil else { return }
      self.contentShown.insert(id)
      guard self.pendingOrder.contains(where: { self.pendingOpens[$0]?.behind == id }) else { return }
      CATransaction.flush()
      self.openPending(behind: id)
    }
  }

  private func openPending(behind: String) {
    let ids = pendingOrder.filter { pendingOpens[$0]?.behind == behind }
    for id in ids {
      guard let o = pendingOpens.removeValue(forKey: id) else { continue }
      pendingOrder.removeAll { $0 == id }
      contentShown.insert(behind)
      open(
        id: id, frame: o.frame, incognito: o.incognito, title: o.title, focus: false, kind: o.kind, profile: o.profile, size: o.size,
        behind: behind, chromeWindow: o.chromeWindow, claim: o.claim, pointer: o.pointer, animated: o.animated)
    }
  }

  func whenRevealed(_ id: String, _ then: @escaping () -> Void) {
    if unrevealed[id] != nil { unrevealed[id]!.append(then) } else { then() }
  }

  private final class TypeAhead {
    weak var window: NSWindow?
    var keys: [NSEvent] = []
    var watches: [NSObjectProtocol] = []
    var keyed = false
    var passing = false
    init(_ window: NSWindow) { self.window = window }
  }
  private var typeAhead: TypeAhead?
  private var typingMonitor: Any?
  private weak var keyOnReveal: NSWindow?

  private func holdTyping(in window: NSWindow) {
    endTypeAhead(send: false)
    typingMonitor = typingMonitor ?? NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown]) { [weak self] event in
      if event.type == .leftMouseDown || event.type == .rightMouseDown {
        if let self, let held = self.typeAhead, held.keyed, event.window === held.window { self.endTypeAheadSoon(held) }
        return event
      }
      guard let self, let held = self.typeAhead, let window = held.window, !held.passing, !held.keyed || event.window === window,
        !held.keys.isEmpty || (event.type == .keyDown && (!held.keyed || !event.modifierFlags.contains(.command)))
      else { return event }
      guard held.keys.count < 256 else {
        self.endTypeAhead(send: false)
        return event
      }
      held.keys.append(event)
      return nil
    }
    let held = TypeAhead(window)
    held.watches.append(window.observe(\.firstResponder) { [weak self, weak held] window, _ in
      guard let held, held.keyed, let responder = window.firstResponder, responder !== window else { return }
      self?.endTypeAheadSoon(held)
    })
    for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
      held.watches.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self, weak held] _ in
        if let held, self?.typeAhead === held { self?.endTypeAhead(send: false) }
      })
    }
    held.watches.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) {
      [weak self, weak held, weak window] note in
      guard let self, let held, self.typeAhead === held, !held.keyed, note.object as? NSWindow !== window else { return }
      if self.keyOnReveal === window { self.keyOnReveal = nil }
      self.endTypeAhead(send: false)
    })
    typeAhead = held
  }

  private func typeAheadKeyed(_ window: NSWindow) {
    guard let held = typeAhead, held.window === window, !held.keyed else { return }
    held.keyed = true
    held.keys = held.keys.compactMap { Self.retarget($0, to: window) }
    if Self.takesTyping(window.firstResponder) || !window.isKeyWindow { return endTypeAhead(send: window.isKeyWindow) }
    let first = held.keys.firstIndex { $0.type == .keyDown && !$0.modifierFlags.contains(.command) } ?? held.keys.endIndex
    let now = held.keys[..<first]
    held.keys.removeFirst(first)
    held.passing = true
    now.forEach { NSApp.sendEvent($0) }
    held.passing = false
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.typeAheadWait) { [weak self, weak held] in
      if let held, self?.typeAhead === held { self?.endTypeAhead(send: true) }
    }
  }

  private func endTypeAheadSoon(_ held: TypeAhead) {
    DispatchQueue.main.async { [weak self, weak held] in
      if let held, self?.typeAhead === held { self?.endTypeAhead(send: true) }
    }
  }

  private static func retarget(_ event: NSEvent, to window: NSWindow) -> NSEvent? {
    if event.windowNumber == window.windowNumber { return event }
    return NSEvent.keyEvent(
      with: event.type, location: event.locationInWindow, modifierFlags: event.modifierFlags, timestamp: event.timestamp,
      windowNumber: window.windowNumber, context: nil, characters: event.characters ?? "",
      charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "", isARepeat: event.isARepeat, keyCode: event.keyCode)
  }

  private func endTypeAhead(send: Bool) {
    guard let held = typeAhead else { return }
    typeAhead = nil
    for watch in held.watches {
      if let focused = watch as? NSKeyValueObservation { focused.invalidate() } else { NotificationCenter.default.removeObserver(watch) }
    }
    if send { held.keys.forEach { NSApp.sendEvent($0) } }
  }

  private static func takesTyping(_ responder: NSResponder?) -> Bool {
    responder is NSTextView || responder.map { String(describing: type(of: $0)) == "RenderWidgetHostViewCocoa" } == true
  }

  private func observeFrame(_ window: NSWindow) {
    for name in [NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(frameChanged(_:)), name: name, object: window)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(sizeChanged(_:)), name: NSWindow.didResizeNotification, object: window)
    for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification,
                 NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(fullScreenChanged(_:)), name: name, object: window)
    }
  }

  private func observeDelegateNotifications(_ window: NSWindow) {
    for (name, selector) in [
      (NSWindow.didBecomeKeyNotification, #selector(windowDidBecomeKey(_:))),
      (NSWindow.willCloseNotification, #selector(windowWillClose(_:))),
    ] {
      NotificationCenter.default.addObserver(self, selector: selector, name: name, object: window)
    }
  }

  private var lightsCenters: [String: NSPoint] = [:]

  func setTrafficLightsCenter(id: String, center: NSPoint?) {
    lightsCenters[id] = center
    guard let window = windows[id] else { return }
    ChromeWindows.setTrafficLightsCenter(center, in: window)
  }

  private func adopt(from: NSWindow, to: NSWindow) {
    guard let id = id(of: from) else { return }
    if let exit = exits[id] { finishCloseAnimation(id, exit: exit, completed: false) }
    NotificationCenter.default.removeObserver(self, name: nil, object: from)
    windows[id] = to
    fullScreenTransitions.remove(id)
    if isRetained(id), let presentation = retainedPresentation {
      to.isExcludedFromWindowsMenu = presentation.retainedExcluded
      to.collectionBehavior = presentation.retainedCollection
      to.orderOut(nil)
      NSApp.removeWindowsItem(to)
    }
    if lastPlaced === from { lastPlaced = to }
    observeDelegateNotifications(to)
    observeFrame(to)
    reportFrame(to)
    LeftEdgeWatcher.shared.registered(id)
  }

  private func openAux(id: String, kind: String, title: String) {
    guard let controller = WindowHost.makeAuxController?(id, kind) else {
      NSLog("[window] %@ is unavailable", kind)
      return
    }
    let settings = kind == "settings"
    let size = settings ? NSSize(width: 820, height: 640) : NSSize(width: 640, height: 600)
    var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
    if settings { style.insert(.resizable) }
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.title = title
    window.isReleasedWhenClosed = false
    window.minSize = settings ? NSSize(width: 720, height: 480) : size
    window.tabbingMode = .disallowed
    controller.view.frame = NSRect(origin: .zero, size: size)
    window.contentViewController = controller
    window.setContentSize(size)
    window.delegate = self
    auxKinds[id] = kind
    windows[id] = window
    if !window.setFrameUsingName("Solara\(kind.capitalized)") { window.center() }
    window.setFrameAutosaveName("Solara\(kind.capitalized)")
    relayoutRoot(window)
    window.makeKeyAndOrderFront(nil)
    LeftEdgeWatcher.shared.registered(id)
  }

  private func configureSmall(_ window: NSWindow) {
    window.identifier = NSUserInterfaceItemIdentifier("solara.window.small")
    window.minSize = NSSize(width: 420, height: 300)
    window.tabbingMode = .disallowed
    window.collectionBehavior.insert(.moveToActiveSpace)
  }

  private func placeSmall(_ window: NSWindow, size: [Double], pointer: NSPoint?) {
    let mouse = pointer ?? NSEvent.mouseLocation
    let screen = (pointer == nil && NSApp.isActive ? NSApp.keyWindow?.screen : nil)
      ?? NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    guard let visible = screen?.visibleFrame else { return window.center() }
    let width = min(max(size.count == 2 ? size[0] : 900, window.minSize.width), visible.width)
    let height = min(max(size.count == 2 ? size[1] : 640, window.minSize.height), visible.height)
    let lift = min(visible.height * 0.05, (visible.height - height) / 2)
    let origin = NSPoint(x: (visible.midX - width / 2).rounded(), y: (visible.midY - height / 2 + lift).rounded())
    window.setFrame(NSRect(origin: origin, size: NSSize(width: width.rounded(), height: height.rounded())), display: false)
  }

  private func place(_ window: NSWindow, frame: [Double]?) {
    if let frame, frame.count == 4 {
      window.setFrame(NSRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3]), display: false)
      if let screen = window.screen ?? NSScreen.main {
        window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: false)
      }
    } else if let source = [NSApp.keyWindow, NSApp.mainWindow, lastPlaced].compactMap({ $0 }).first(where: { isMainWindow($0) })
                ?? windows.values.first(where: { $0.isVisible && isMainWindow($0) }) {
      window.setFrame(NSRect(origin: .zero, size: source.frame.size), display: false)
      let topLeft = NSPoint(x: source.frame.minX, y: source.frame.maxY)
      window.setFrameTopLeftPoint(window.cascadeTopLeft(from: topLeft))
    } else if let lastFrame {
      window.setFrame(from: lastFrame)
    } else {
      window.center()
    }
  }

  func animateClose(id: String, after replacement: String?, done: @escaping (Bool) -> Void) {
    closingIntents.insert(id)
    if let exit = exits[id] { return exit.callbacks.append(done) }
    guard let window = windows[id], isBrowserWindow(window), window.isVisible, !window.isMiniaturized,
      unrevealed[id] == nil else { return done(true) }
    let exit = WindowExit(window: window, fullScreen: isFullScreen(window, id: id) || fullScreenTransitions.contains(id), done: done)
    exits[id] = exit
    if keyOnReveal === window { keyOnReveal = nil }
    if typeAhead?.window === window { endTypeAhead(send: false) }
    if exit.fullScreen {
      continueFullScreenClose(id, exit: exit)
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.fullScreenCloseWait) { [weak self] in
        self?.finishCloseAnimation(id, exit: exit)
      }
      return
    }
    if replacement == nil, !smallIds.contains(id), !privateIds.contains(id), window.isKeyWindow { nextKeyWindow(after: window)?.makeKey() }
    if let replacement, replacement != id, let successor = windows[replacement] {
      return whenRevealed(replacement) {
        DispatchQueue.main.asyncAfter(deadline: .now() + WindowMotion.Style.little.entranceDuration) { [weak self, weak successor] in
          guard let self else { return }
          self.finishCloseAnimation(id, exit: exit, completed: successor != nil && self.windows[replacement] === successor)
        }
      }
    }
    let orderOut = closeOrdering(id)
    WindowMotion.exit(window, style: motionStyle(id), orderOut: { [weak self] window in
      guard self?.exits[id] === exit else { return }
      orderOut(window)
    }) { [weak self, weak window] in
      guard let self, self.exits[id] === exit else { return }
      self.finishCloseAnimation(id, exit: exit)
      if let window, self.windows[id] === window, !window.isVisible, !window.isMiniaturized {
        window.orderFront(nil)
      }
    }
  }

  private func finishCloseAnimation(_ id: String, exit: WindowExit, completed: Bool = true) {
    guard exits[id] === exit else { return }
    exits[id] = nil
    let current = exit.window != nil && exit.window === windows[id]
    closingIntents.remove(id)
    exit.callbacks.forEach { $0(completed && current) }
  }

  private func finishClosesForQuit() {
    MainActor.assumeIsolated { WindowHost.cancelWorkspaceCloseWarnings?() }
    for (id, exit) in exits {
      let exitedFullScreen = exit.window.map { !isFullScreen($0, id: id) && !fullScreenTransitions.contains(id) } == true
      finishCloseAnimation(id, exit: exit, completed: !exit.fullScreen || exitedFullScreen)
    }
  }

  private func motionStyle(_ id: String) -> WindowMotion.Style { smallIds.contains(id) ? .little : .main }

  private func nextKeyWindow(after closing: NSWindow) -> NSWindow? {
    NSApp.orderedWindows.first { $0 !== closing && $0.isVisible && !$0.isMiniaturized && $0.canBecomeKey && isBrowserWindow($0) && exits[id(of: $0) ?? ""] == nil }
  }

  private func closeOrdering(_ id: String) -> (NSWindow) -> Void {
    smallIds.contains(id) ? ChromeWindows.orderOutForLittleClose : { $0.orderOut(nil) }
  }

  func close(id: String) {
    LeftEdgeWatcher.shared.watch(id: id, on: false, hold: 0)
    if let exit = exits[id] { finishCloseAnimation(id, exit: exit, completed: false) }
    closingIntents.remove(id)
    revealRetained(id: id)
    privateIds.remove(id)
    if pendingOpens.removeValue(forKey: id) != nil {
      pendingOrder.removeAll { $0 == id }
      NotificationCenter.default.post(name: Notification.Name("SolaraPrivateWindowClosed"), object: nil, userInfo: ["id": id])
      return
    }
    entrances[id] = nil
    if let observer = revealObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
    contentShown.remove(id)
    if let observer = firstContentObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
    guard let window = windows[id] else { return }
    if ChromeWindows.root(of: window) != nil {
      MainActor.assumeIsolated { WindowHost.preparePageTransfers?(id) }
      NotificationCenter.default.removeObserver(self, name: nil, object: window)
      windows[id] = nil
      window.animationBehavior = .none
      if !isFullScreen(window, id: id), !fullScreenTransitions.contains(id) { closeOrdering(id)(window) }
      CATransaction.flush()
      unrevealed[id] = nil
      #if !SOLARA_NATIVE_ONLY
      stopKeepingContentSized(id)
      #endif
      lightsCenters[id] = nil
      fullScreenIds.remove(id)
      fullScreenTransitions.remove(id)
      auxKinds[id] = nil
      let small = smallIds.remove(id) != nil
      ChromeWindows.close(window, appWindow: id, small: small)
      DispatchQueue.main.async { ChromeWindows.removeRoot(of: window) }
      return
    }
    closingFromJS.insert(id)
    window.close()
  }

  func cancelClose(id: String, restoreFocus: Bool) {
    closingIntents.remove(id)
    if restoreFocus, !termination.isTerminating, windows[id]?.isKeyWindow == true { focus(id: id) }
  }

  func focus(id: String, cancellingClose: Bool = false) {
    if cancellingClose { closingIntents.remove(id) }
    if isRetained(id), termination.isTerminating { return }
    if let o = pendingOpens.removeValue(forKey: id) {
      pendingOrder.removeAll { $0 == id }
      return open(
        id: id, frame: o.frame, incognito: o.incognito, title: o.title, focus: true, kind: o.kind, profile: o.profile, size: o.size,
        pointer: o.pointer)
    }
    guard let window = windows[id] else { return }
    let previous = window.initialFirstResponder
    let responder = isRetained(id) ? MainActor.assumeIsolated { WindowHost.retainedSplitResponder?(id, window) } : nil
    if let responder {
      window.initialFirstResponder = responder
      if window.firstResponder !== responder { window.makeFirstResponder(responder) }
    }
    revealRetained(id: id)
    window.makeKeyAndOrderFront(nil)
    if let responder, window.initialFirstResponder === responder { window.initialFirstResponder = previous }
  }

  func setTitle(id: String, title: String) {
    if pendingOpens[id] != nil { pendingOpens[id]!.title = title }
    guard let window = windows[id], window.title != title else { return }
    window.title = title
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    switch termination.userCloseDisposition {
    case .physicalTeardown: return true
    case .deferUntilSaved: return false
    case .userRequest: break
    }
    if let id = id(of: sender), retainLastWindow(id: id) { return false }
    guard let id = id(of: sender), auxKinds[id] == nil else { return true }
    #if DEBUG
    devRetentionRequests?.append(id)
    #endif
    if MainActor.assumeIsolated({ WindowHost.closeRequest?(id) == true }) { return false }
    #if !SOLARA_NATIVE_ONLY
    guard appEventsObserved, let emit else { return true }
    emit("onWindowEvent", ["type": "closeRequest", "id": id])
    return false
    #else
    return true
    #endif
  }

  func windowDidBecomeKey(_ notification: Notification) {
    guard let window = notification.object as? NSWindow, let id = id(of: window) else { return }
    if isMainWindow(window) { lastPlaced = window }
    if !smallIds.contains(id) { reportWorkspaceEvent(id, .focused) }
    if !smallIds.contains(id) || !reportLittle(id, .focused) {
      #if !SOLARA_NATIVE_ONLY
      emit?("onWindowEvent", ["type": "focus", "id": id])
      #endif
    }
  }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow, let id = id(of: window) else { return }
    LeftEdgeWatcher.shared.watch(id: id, on: false, hold: 0)
    if let exit = exits[id] { finishCloseAnimation(id, exit: exit, completed: false) }
    closingIntents.remove(id)
    revealRetained(id: id)
    privateIds.remove(id)
    NotificationCenter.default.removeObserver(self, name: nil, object: window)
    windows[id] = nil
    entrances[id] = nil
    #if !SOLARA_NATIVE_ONLY
    stopKeepingContentSized(id)
    #endif
    lightsCenters[id] = nil
    fullScreenIds.remove(id)
    fullScreenTransitions.remove(id)
    auxKinds[id] = nil
    let small = smallIds.remove(id) != nil
    if closingFromJS.remove(id) == nil, !small || !reportLittle(id, .closed) {
      if !small { reportWorkspaceEvent(id, .closed) }
      #if !SOLARA_NATIVE_ONLY
      emit?("onWindowEvent", ["type": "close", "id": id])
      #endif
    }
    if ChromeWindows.root(of: window) != nil {
      MainActor.assumeIsolated { WindowHost.preparePageTransfers?(id) }
    }
    NotificationCenter.default.post(name: Notification.Name("SolaraPrivateWindowClosed"), object: nil, userInfo: ["id": id])
    DispatchQueue.main.async {
      if ChromeWindows.root(of: window) != nil { return ChromeWindows.removeRoot(of: window) }
      window.contentViewController = nil
    }
  }

  private static let resizeReportDelay: TimeInterval = 0.25

  @objc private func sizeChanged(_ notification: Notification) {
    guard let window = notification.object as? NSWindow, !window.inLiveResize else { return }
    relayoutRoot(window)
    NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(reportResized(_:)), object: window)
    perform(#selector(reportResized(_:)), with: window, afterDelay: Self.resizeReportDelay)
  }

  @objc private func reportResized(_ window: NSWindow) {
    reportFrame(window)
  }

  #if !SOLARA_NATIVE_ONLY
  private var contentSizers: [String: NSObjectProtocol] = [:]

  private func keepContentSized(id: String, root: NSView) {
    if let old = contentSizers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(old) }
    guard let content = root.subviews.first(where: { NSStringFromClass(type(of: $0)).hasSuffix("RootContentView") }) else { return }
    content.postsFrameChangedNotifications = true
    contentSizers[id] = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: content, queue: .main) {
      [weak root, weak content] _ in
      guard let root, let content, content.superview === root, root.window != nil, !root.bounds.isEmpty,
        content.frame.size != root.bounds.size
      else { return }
      root.needsLayout = true
      content.needsLayout = true
    }
  }

  private var contentReloads: [String: NSObjectProtocol] = [:]

  private func keepContentSizedAcrossReloads(id: String, root: NSView) {
    keepContentSized(id: id, root: root)
    contentReloads[id] = NotificationCenter.default.addObserver(forName: Notification.Name("RCTContentDidAppearNotification"), object: root, queue: .main) {
      [weak self, weak root] _ in
      guard let self, let root, self.contentReloads[id] != nil else { return }
      self.keepContentSized(id: id, root: root)
    }
  }

  private func stopKeepingContentSized(_ id: String) {
    for token in [contentSizers.removeValue(forKey: id), contentReloads.removeValue(forKey: id)] {
      if let token { NotificationCenter.default.removeObserver(token) }
    }
  }
  #endif

  private func relayoutRoot(_ window: NSWindow) {
    guard let root = ChromeWindows.root(of: window) ?? window.contentView else { return }
    root.needsLayout = true
    for view in root.subviews { view.needsLayout = true }
    root.layoutSubtreeIfNeeded()
  }

  @objc private func frameChanged(_ notification: Notification) {
    guard let window = notification.object as? NSWindow, !window.inLiveResize else { return }
    NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(reportMoved(_:)), object: window)
    perform(#selector(reportMoved(_:)), with: window, afterDelay: 0, inModes: [.default])
  }

  @objc private func reportMoved(_ window: NSWindow) {
    reportFrame(window)
  }

  private func reportFrame(_ window: NSWindow) {
    guard let id = id(of: window), !window.styleMask.contains(.fullScreen), window.parent == nil else { return }
    if isMainWindow(window) {
      lastFrame = window.frameDescriptor
      UserDefaults.standard.set(lastFrame, forKey: Self.lastFrameKey)
    }
    let f = window.frame
    let frame: [Double] = [f.minX, f.minY, f.width, f.height]
    if !smallIds.contains(id) { reportWorkspaceEvent(id, .frame(frame)) }
    if !smallIds.contains(id) || !reportLittle(id, .frame(frame)) {
      #if !SOLARA_NATIVE_ONLY
      emit?("onWindowEvent", ["type": "frame", "id": id, "frame": frame])
      #endif
    }
  }

  #if !SOLARA_NATIVE_ONLY
  var appEventsObserved = false
  var runtime: ObjectIdentifier?

  func runtimeGone(_ gone: ObjectIdentifier) {
    guard runtime == gone else { return }
    runtime = nil
    closingIntents.removeAll()
    pendingOpens = [:]
    pendingOrder = []
    emit = nil
    appEventsObserved = false
  }
  #endif

  func confirmQuit() {
    if NativeMenuCommands.quitFacts?().warnBeforeQuitting == true {
      let alert = NSAlert()
      alert.messageText = "Are you sure you want to quit \(Bundle.main.productName)?"
      alert.informativeText = "Your windows and tabs will be restored the next time you open it."
      alert.addButton(withTitle: "Quit")
      alert.addButton(withTitle: "Cancel")
      alert.showsSuppressionButton = true
      alert.suppressionButton?.title = "Don't ask again"
      let response = alert.runModal()
      if alert.suppressionButton?.state == .on { NativeMenuCommands.suppressQuitWarning?() }
      guard response == .alertFirstButtonReturn else { return }
    }
    userRequestedQuit = true
    defer { userRequestedQuit = false }
    NSApp.terminate(nil)
  }

  func shouldTerminate() -> NSApplication.TerminateReply {
    if termination.approved { return .terminateNow }
    guard quitStep == .none else { return .terminateLater }
    let updating = UpdateQuitApproval.consume()
    guard updating || confirmActiveDownloads() else { return .terminateCancel }
    interactiveSaveRecovery = userRequestedQuit && !updating
    finishClosesForQuit()
    quitAttempt += 1
    quitStep = .saving
    bookmarksReady = false
    workspaceSaved = false
    recordLaunchOnQuit = false
    beginTermination()
    let attempt = quitAttempt
    #if DEBUG
    if devQuitLogging { recordQuitEvent("admitted") }
    #endif
    let finishBookmarks: @Sendable (Bool) -> Void = { [weak self] saved in
      DispatchQueue.main.async {
        guard let self, self.quitAttempt == attempt, self.quitStep == .saving, !self.bookmarksReady else { return }
        self.bookmarkQuitWait?.invalidate()
        self.bookmarkQuitWait = nil
        if !saved, self.interactiveSaveRecovery, !self.termination.sessionShadowSuppressedForQuit { return self.rejectQuit() }
        self.bookmarksReady = true
        self.advanceQuitIfReady()
      }
    }
    let bookmarkTimer = Timer(timeInterval: 30, repeats: false) { _ in finishBookmarks(false) }
    bookmarkQuitWait = bookmarkTimer
    RunLoop.main.add(bookmarkTimer, forMode: .common)
    DocumentStore.flushBookmarksForQuit(finishBookmarks)
    startWorkspaceSave()
    return .terminateLater
  }

  private func startWorkspaceSave() {
    let attempt = quitAttempt
    let timer = Timer(timeInterval: 31, repeats: false) { [weak self] _ in
      guard let self, self.quitAttempt == attempt, self.quitStep == .saving else { return }
      self.quitSave?.cancel()
      self.finishWorkspaceSave(.unavailable)
    }
    RunLoop.main.add(timer, forMode: .common)
    workspaceSaveDeadline = timer
    quitSave = Task { @MainActor [weak self] in
      guard !Task.isCancelled else { return }
      let saved = await ShellApp.saveForQuit?() ?? .unavailable
      guard let self, self.quitAttempt == attempt, self.quitStep == .saving, !Task.isCancelled else { return }
      self.finishWorkspaceSave(saved)
    }
  }

  private func finishWorkspaceSave(_ outcome: ShellApp.QuitSaveOutcome) {
    workspaceSaveDeadline?.invalidate()
    workspaceSaveDeadline = nil
    quitSave = nil
    if outcome == .failed, interactiveSaveRecovery { return offerSaveRecovery() }
    recordLaunchOnQuit = outcome == .saved
    workspaceSaved = true
    advanceQuitIfReady()
  }

  private enum SaveRecovery: String, CaseIterable {
    case wait = "Wait"
    case quitWithoutSaving = "Quit Without Saving"
  }

  private enum QuitStep { case none, saving, waitingForUpdater }
  private var quitStep = QuitStep.none
  private var userRequestedQuit = false
  private var interactiveSaveRecovery = false
  private(set) var quitAttempt = 0
  private var quitSave: Task<Void, Never>?
  private var bookmarksReady = false
  private var workspaceSaved = false
  private var recordLaunchOnQuit = false
  private var workspaceSaveDeadline: Timer?
  private var saveRecoveryAlert: NSAlert?
  private var bookmarkQuitWait: Timer?
  private let background = ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1"

  private func offerSaveRecovery() {
    guard quitStep == .saving, saveRecoveryAlert == nil else { return }
    let message = "\(Bundle.main.productName) can't save your session right now."
    if background {
      #if DEBUG
      if devQuitLogging, devHoldQuitSaveRecovery {
        devQuitSaveRecoveryPending = true
        return
      }
      #endif
      NSLog("[shell] quit alert: \(message) (Wait / Quit Without Saving)")
      return finishWorkspaceSave(.unavailable)
    }
    let attempt = quitAttempt
    let alert = NSAlert()
    alert.messageText = message
    alert.informativeText = "If you quit now, your windows and tabs open as they were when it last saved."
    for choice in SaveRecovery.allCases { alert.addButton(withTitle: choice.rawValue) }
    saveRecoveryAlert = alert
    let response = alert.runModal()
    saveRecoveryAlert = nil
    guard quitStep == .saving, quitAttempt == attempt else { return }
    switch response {
    case .alertFirstButtonReturn: resolveSaveRecovery(.wait)
    case .alertSecondButtonReturn: resolveSaveRecovery(.quitWithoutSaving)
    default: rejectQuit()
    }
  }

  private func resolveSaveRecovery(_ choice: SaveRecovery) {
    switch choice {
    case .wait:
      startWorkspaceSave()
    case .quitWithoutSaving: quitWithoutSaving()
    }
  }

  private func quitWithoutSaving() {
    guard quitStep == .saving else { return }
    quitSave?.cancel()
    quitSave = nil
    recordLaunchOnQuit = false
    workspaceSaved = true
    termination.suppressSessionShadowForQuit()
    MainActor.assumeIsolated { ShellApp.setQuitSessionShadowSuppressed?(true) }
    advanceQuitIfReady()
  }

  fileprivate static func confirmActiveDownloads() -> Bool { shared.confirmActiveDownloads() }

  private func confirmActiveDownloads() -> Bool {
    let count = NativeMenuCommands.quitFacts?().downloadsInProgress ?? 0
    guard count > 0 else { return true }
    #if DEBUG
    if let answer = devDownloadQuitDecision {
      devDownloadQuitDecision = nil
      devDownloadQuitPrompts += 1
      return answer
    }
    #endif
    let alert = NSAlert()
    alert.messageText = "Are you sure you want to quit \(Bundle.main.productName)?"
    alert.informativeText = count == 1
      ? "You have 1 download in progress. If you quit now, this download will be cancelled."
      : "You have \(count) downloads in progress. If you quit now, these downloads will be cancelled."
    alert.addButton(withTitle: "Quit")
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
  }

  private func advanceQuitIfReady() {
    guard quitStep == .saving, workspaceSaved, bookmarksReady else { return }
    clearQuitWaits()
    if recordLaunchOnQuit {
      let flushed = DocumentStore.flush()
      if !DocumentStore.safeMode {
        if flushed { ChromeWindows.recordLaunchLayout() } else { ChromeWindows.forgetLaunchPictures() }
      }
    }
    quitStep = .waitingForUpdater
    let attempt = quitAttempt
    AppUpdater.shared.dropOffChannelStagedUpdateBeforeQuit { [weak self] in
      guard let self, self.quitAttempt == attempt, self.quitStep == .waitingForUpdater else { return }
      self.termination.approve()
      self.quitStep = .none
      #if DEBUG
      if self.devQuitLogging {
        self.devQuitApprovals += 1
        NSLog("[quit-test] reply=true")
      }
      #endif
      NSApp.reply(toApplicationShouldTerminate: true)
    }
  }

  private func clearQuitWaits() {
    workspaceSaveDeadline?.invalidate()
    workspaceSaveDeadline = nil
    bookmarkQuitWait?.invalidate()
    bookmarkQuitWait = nil
    if saveRecoveryAlert != nil { NSApp.stopModal(withCode: .abort) }
    #if DEBUG
    devQuitSaveRecoveryPending = false
    #endif
  }

  private func rejectQuit() {
    guard quitStep == .saving else { return }
    terminationWasCancelled()
    NSApp.reply(toApplicationShouldTerminate: false)
  }

  func terminationWasCancelled() {
    MainActor.assumeIsolated { WindowHost.cancelWorkspaceCloseWarnings?() }
    guard termination.isTerminating else { return }
    quitSave?.cancel()
    quitSave = nil
    clearQuitWaits()
    quitStep = .none
    DocumentStore.cancelBookmarkQuit()
    if termination.cancel() {
      MainActor.assumeIsolated { ShellApp.setQuitSessionShadowSuppressed?(false) }
    }
    WindowHost.credentialAdmission?(true)
    quitAttempt += 1
    ShellApp.setQuitGeneration(-quitAttempt)
    MainActor.assumeIsolated { ShellApp.resumeAfterQuitCancellation?() }
    #if DEBUG
    devQuitCancellations += 1
    if devQuitLogging { recordQuitEvent("cancelled") }
    #endif
  }

  private func beginTermination() {
    WindowHost.credentialAdmission?(false)
    termination.begin()
    ShellApp.setQuitGeneration(quitAttempt)
  }

  func reopen() {
    if restoreRetainedWindow() { return }
    guard retention.shouldCreateWindow(hasVisibleBrowser: hasVisibleBrowserWindow, terminating: termination.isTerminating) else { return }
    MainActor.assumeIsolated { WindowHost.createOnReopen?() }
  }
}

enum UpdateQuitApproval {
  static let lifetime: TimeInterval = 30
  private static var approvedUntil: Date?

  static func approve() -> Bool {
    approvedUntil = nil
    guard (NativeMenuCommands.quitFacts?().downloadsInProgress ?? 0) > 0 else { return true }
    guard WindowManager.confirmActiveDownloads() else { return false }
    approvedUntil = Date().addingTimeInterval(lifetime)
    return true
  }

  static func revoke() { approvedUntil = nil }

  static func consume() -> Bool {
    defer { approvedUntil = nil }
    return approvedUntil.map { Date() < $0 } ?? false
  }
}

enum WindowMotion {
  struct Style {
    let entranceDuration: CFTimeInterval
    let exitDuration: CFTimeInterval
    let entranceScale: CGFloat
    let exitScale: CGFloat
    static let little = Style(entranceDuration: 0.2, exitDuration: 0.15, entranceScale: 0.97, exitScale: 0.985)
    static let main = Style(entranceDuration: 0.25, exitDuration: 0.18, entranceScale: 0.98, exitScale: 0.99)
  }
  private static let settleAfter: TimeInterval = 0.5
  private static let entranceKey = "solara.window.entrance"
  private static let exitKey = "solara.window.exit"
  private static let curve = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)

  private final class Look {
    let opaque: Bool
    let shadow: Bool
    init(_ window: NSWindow) {
      opaque = window.isOpaque
      shadow = window.hasShadow
    }
  }
  private static let looks = NSMapTable<NSWindow, Look>.weakToStrongObjects()

  private static var scales: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

  private static func frameView(of window: NSWindow) -> NSView? {
    guard let view = window.contentView?.superview ?? window.contentView else { return nil }
    view.wantsLayer = true
    return view.layer == nil ? nil : view
  }

  private static func scaled(_ layer: CALayer, by factor: CGFloat) -> CATransform3D {
    let bounds = layer.bounds
    var scale = CATransform3DMakeScale(factor, factor, 1)
    scale.m41 = (bounds.midX - (bounds.minX + layer.anchorPoint.x * bounds.width)) * (1 - factor)
    scale.m42 = (bounds.midY - (bounds.minY + layer.anchorPoint.y * bounds.height)) * (1 - factor)
    return CATransform3DConcat(scale, layer.transform)
  }

  private static func dropShadow(_ window: NSWindow) {
    if looks.object(forKey: window) == nil { looks.setObject(Look(window), forKey: window) }
    window.isOpaque = false
    window.hasShadow = false
  }

  private static func restoreShadow(_ window: NSWindow) {
    guard let look = looks.object(forKey: window) else { return }
    looks.removeObject(forKey: window)
    window.isOpaque = look.opaque
    window.hasShadow = look.shadow
    if look.shadow { window.invalidateShadow() }
  }

  private static func group(_ parts: [CAAnimation], duration: CFTimeInterval) -> CAAnimationGroup {
    let group = CAAnimationGroup()
    group.animations = parts
    group.duration = duration
    group.timingFunction = curve
    group.fillMode = .backwards
    return group
  }

  static func enter(_ window: NSWindow, style: Style, scales scaling: Bool) {
    guard window.isVisible, let view = frameView(of: window), let layer = view.layer else {
      window.alphaValue = 1
      return
    }
    dropShadow(window)
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0
    fade.toValue = 1
    var parts: [CAAnimation] = [fade]
    if scaling, scales {
      let grow = CABasicAnimation(keyPath: "transform")
      grow.fromValue = NSValue(caTransform3D: scaled(layer, by: style.entranceScale))
      grow.toValue = NSValue(caTransform3D: layer.transform)
      parts.append(grow)
    }
    let settle: () -> Void = { [weak window, weak layer] in
      guard let window, let layer, layer.animation(forKey: exitKey) == nil else { return }
      layer.removeAnimation(forKey: entranceKey)
      restoreShadow(window)
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    CATransaction.setCompletionBlock(settle)
    view.alphaValue = 1
    layer.add(group(parts, duration: style.entranceDuration), forKey: entranceKey)
    CATransaction.commit()
    CATransaction.flush()
    window.alphaValue = 1
    DispatchQueue.main.asyncAfter(deadline: .now() + settleAfter, execute: settle)
  }

  static func exit(_ window: NSWindow, style: Style, orderOut: @escaping (NSWindow) -> Void, then done: @escaping () -> Void) {
    guard window.isVisible, window.alphaValue > 0, let view = frameView(of: window), let layer = view.layer else { return done() }
    let shown = layer.presentation() ?? layer
    let fromTransform = shown.transform
    let fromOpacity = shown.opacity
    layer.removeAnimation(forKey: entranceKey)
    dropShadow(window)
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = fromOpacity
    fade.toValue = 0
    var parts: [CAAnimation] = [fade]
    if scales {
      let shrink = CABasicAnimation(keyPath: "transform")
      shrink.fromValue = NSValue(caTransform3D: fromTransform)
      shrink.toValue = NSValue(caTransform3D: scaled(layer, by: style.exitScale))
      parts.append(shrink)
    }
    var finished = false
    let finish: () -> Void = { [weak window, weak view, weak layer] in
      guard !finished else { return }
      finished = true
      if let window { orderOut(window) }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer?.removeAnimation(forKey: exitKey)
      view?.alphaValue = 1
      CATransaction.commit()
      if let window {
        restoreShadow(window)
        #if DEBUG
        if let view { WindowManager.shared.snapshotCloseExit(window, opacity: view.alphaValue) }
        #endif
      }
      done()
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    CATransaction.setCompletionBlock(finish)
    view.alphaValue = 0
    layer.add(group(parts, duration: style.exitDuration), forKey: exitKey)
    CATransaction.commit()
    DispatchQueue.main.asyncAfter(deadline: .now() + settleAfter, execute: finish)
  }
}

public enum FocusMoves {
  #if DEBUG
  @MainActor public static func trace(_ event: String) { FocusHandoff.shared.note(event) }
  #endif
  public typealias PageFocus = @MainActor (@escaping @MainActor () -> Bool) -> Bool
  @MainActor public static var preparePageFocus: (@MainActor (NSView) -> PageFocus?)?

  @MainActor public static func claim(_ generation: Int, destination: NSView) {
    FocusHandoff.shared.claim(generation, destination: destination)
  }
}

@MainActor public protocol FocusHandoffDestination: AnyObject {
  var focusDestination: NSView { get }
}

final class FocusHandoff {
  static let shared = FocusHandoff()
  static let outgoingFocus = Notification.Name("SolaraOutgoingFocus")
  static let handoffEnded = Notification.Name("SolaraFocusHandoffEnded")
  static let editActions: Set<Selector> = [
    #selector(NSText.cut(_:)), #selector(NSText.copy(_:)), #selector(NSText.paste(_:)), #selector(NSText.selectAll(_:)),
    Selector(("pasteAndMatchStyle:")),
  ]

  private enum Input {
    case action(Selector)
    case key(NSEvent, up: NSEvent?)
  }

  private final class Pending {
    weak var window: NSWindow?
    weak var page: NSView?
    let acceptsRepostedInput: Bool
    var hold: FocusKeyHold
    var held: [Held] = []
    var stream: [NSEvent] = []
    init(_ window: NSWindow, page: NSView?, _ hold: FocusKeyHold, acceptsRepostedInput: Bool) {
      self.window = window
      self.page = page
      self.hold = hold
      self.acceptsRepostedInput = acceptsRepostedInput
    }
  }

  private struct Released {
    let pressedAt: TimeInterval
    let count: Int
    let command: String
  }

  private struct Held {
    var input: Input
    var generation: Int?
    let at: TimeInterval
  }

  private final class Release {
    weak var target: NSResponder?
  }

  private final class Generation {
    let id: Int
    weak var destination: NSView?
    weak var page: NSView?
    var pageFocus: FocusMoves.PageFocus?
    var claimed = false
    init(_ id: Int) { self.id = id }
  }

  private final class Gate {
    weak var window: NSWindow?
    weak var resigned: NSView?
    var restoresSource = true
    var deadline: CFTimeInterval = 0
    var generations: [Generation] = []
    var held: [Held] = []
    var watches: [NSObjectProtocol] = []
    init(_ window: NSWindow) { self.window = window }
  }

  private var gates: [ObjectIdentifier: Gate] = [:]
  private var pendings: [ObjectIdentifier: Pending] = [:]
  private var resending = false
  private var reposted: Set<String> = []
  private var lastReleased: [ObjectIdentifier: Released] = [:]
  private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Solara", category: "focus")
  private var generations = 0
  private let commandEpochs = NSMapTable<NSWindow, NSNumber>.weakToStrongObjects()
  private var begun: Int?
  private var monitor: Any?
  private let editKeys = NSMapTable<NSEvent, NSArray>(keyOptions: .weakMemory, valueOptions: .strongMemory)
  private var epochs: [Int: Int] = [:]
  private var releases: [UInt16: Release] = [:]
  private var closedAt: [Int: TimeInterval] = [:]
  private var barCommittedAt: [Int: TimeInterval] = [:]
  private let resignedPages = NSMapTable<NSNumber, NSView>(keyOptions: .strongMemory, valueOptions: .weakMemory)
  static let barCommitted = Notification.Name("SolaraBarCommitted")
  private var typedAfterGate: [Int: TimeInterval] = [:]
  private weak var acknowledged: NSEvent?
  private(set) var trace: [String] = []
  var afterPendingUI: (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }

  var gatesKeyWindow: Bool { NSApp.keyWindow.map { gates[ObjectIdentifier($0)] != nil } ?? false }

  @discardableResult
  func begin(in window: NSWindow, allowUnfocused: Bool = false, allowTextField: Bool = false) -> Int? {
    guard window.isKeyWindow, WindowManager.shared.id(of: window) != nil else { return nil }
    let focused = window.firstResponder
    let existing = gates[ObjectIdentifier(window)]
    let pageFocused = Self.isPage(focused)
    guard existing != nil || pageFocused || (allowUnfocused && Self.unfocused(window))
      || (allowTextField && MainMenu.editsText(focused)) else { return nil }
    if (pageFocused || allowTextField), let input = focused as? NSTextInputClient, input.hasMarkedText() { return nil }
    let gate = existing ?? open(in: window)
    if pageFocused, let page = focused as? NSView {
      NotificationCenter.default.post(name: Self.outgoingFocus, object: page)
      gate.resigned = page
      resignedPages.setObject(page, forKey: NSNumber(value: window.windowNumber))
      window.makeFirstResponder(nil)
    }
    generations += 1
    commandEpochs.setObject(NSNumber(value: generations), forKey: window)
    let pressed = Self.origin(of: acknowledged ?? NSApp.currentEvent)
    drop(in: gate) { !FocusGateRules.keepsAfterBegin(heldAt: $0.at, commandPressedAt: pressed) }
    for index in gate.held.indices { gate.held[index].generation = generations }
    gate.generations.append(Generation(generations))
    begun = generations
    note("begin \(generations)")
    adoptPending(in: window, from: focused, into: gate)
    return generations
  }

  func commandEpoch(in window: NSWindow) -> Int {
    commandEpochs.object(forKey: window)?.intValue ?? 0
  }

  func takeBegun() -> Int? {
    defer { begun = nil }
    return begun
  }

  func defers(_ action: Selector) -> Bool {
    let window = NSApp.keyWindow
    let pressed = Self.origin(of: acknowledged ?? NSApp.currentEvent)
    if FocusGateRules.pressedBeforeBarCommitted(pressedAt: pressed, barCommittedAt: window.flatMap { barCommittedAt[$0.windowNumber] }) {
      note("drop \(action): pressed before the bar committed")
      NSSound.beep()
      return true
    }
    let gate = window.flatMap { gates[ObjectIdentifier($0)] }
    let deferral = FocusGateRules.deferral(pressedAt: pressed, gateLive: gate.map(live) ?? false,
      hasGeneration: !(gate?.generations.isEmpty ?? true), heldEmpty: gate?.held.isEmpty ?? true)
    switch deferral {
    case .notGated:
      return dropsLateAcknowledgement(action, in: window)
    case .settle:
      note("defer \(action)")
      if let gate { settle(gate) }
      return false
    case .hold(let at):
      note("defer \(action)")
      if let gate { hold(.action(action), at: at, in: gate) }
      return true
    case .holdNow:
      note("defer \(action)")
      if let gate { hold(.action(action), at: ProcessInfo.processInfo.systemUptime, in: gate) }
      return true
    case .dropWithoutOrigin:
      note("defer \(action)")
      note("drop \(action): no origin")
      NSSound.beep()
      return true
    }
  }

  private func noteTyped(_ down: NSEvent, in window: NSWindow) {
    guard FocusGateRules.notesTyping(now: ProcessInfo.processInfo.systemUptime, gateClosedAt: closedAt[window.windowNumber]) else { return }
    typedAfterGate[window.windowNumber] = max(typedAfterGate[window.windowNumber] ?? 0, down.timestamp)
  }

  private func dropsLateAcknowledgement(_ action: Selector, in window: NSWindow?) -> Bool {
    guard let window, FocusGateRules.dropsLateAcknowledgement(acknowledgedAt: acknowledged?.timestamp,
      gateClosedAt: closedAt[window.windowNumber], typedAfterAt: typedAfterGate[window.windowNumber]) else { return false }
    note("drop \(action): acknowledged after later keys were replayed")
    NSSound.beep()
    return true
  }

  private static func origin(of event: NSEvent?) -> TimeInterval? {
    guard let event else { return nil }
    let kind: FocusGateRules.EventKind
    switch event.type {
    case .keyDown where event.modifierFlags.contains(.command): kind = .commandKeyDown
    case .leftMouseDown, .leftMouseUp: kind = .mouseButton
    case .applicationDefined: kind = .focusMarker(subtype: event.subtype.rawValue)
    default: kind = .other
    }
    return FocusGateRules.origin(of: kind, at: event.timestamp)
  }

  func claim(_ id: Int, destination: NSView) {
    note("claim \(id) \(type(of: destination))")
    guard let gate = gate(of: id), live(gate), let newest = gate.generations.last, newest.id == id else { return }
    newest.destination = destination
    newest.page = Self.webView(in: destination)
    newest.pageFocus = MainActor.assumeIsolated {
      guard let page = newest.page else { return nil }
      guard let prepare = FocusMoves.preparePageFocus else { return { _ in false } }
      return prepare(page)
    }
    newest.claimed = true
    deliverIfReady(gate)
    DispatchQueue.main.async { [weak self, weak gate] in
      guard let self, let gate, gate.generations.last?.id == id else { return }
      self.focusClaimedPage(gate)
    }
  }

  func cancel(_ id: Int, restoringSource: Bool) {
    note("cancel \(id) restoring=\(restoringSource)")
    guard let gate = gate(of: id), let index = gate.generations.firstIndex(where: { $0.id == id }) else { return }
    if !restoringSource { gate.restoresSource = false }
    drop(in: gate) { $0.generation == id }
    gate.generations.remove(at: index)
    settle(gate)
  }

  func cancel(in window: NSWindow) {
    guard let gate = gates[ObjectIdentifier(window)] else { return }
    end(gate, restoring: false)
  }

  func refusesUnhandledKey(_ event: NSEvent, in window: NSWindow) -> Bool {
    let current = [window.windowNumber, epochs[window.windowNumber] ?? 0]
    switch FocusGateRules.unhandledKey(tag: editKeys.object(forKey: event) as? [Int], current: current, windowIsKey: NSApp.keyWindow === window) {
    case .untagged:
      return false
    case .acknowledge:
      acknowledged = event
      DispatchQueue.main.async { [weak self] in if self?.acknowledged === event { self?.acknowledged = nil } }
      return false
    case .refuse:
      NSSound.beep()
      return true
    }
  }

  func install() {
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown]) { [weak self] event in
      guard let self, let window = event.window else { return event }
      let key = ObjectIdentifier(window)
      let gate = self.gates[key]
      let replayed = self.reposted.remove(Self.repostKey(event)) != nil
      let pending = self.pendings[key]
      let canHold = !self.resending && (!replayed || pending?.acceptsRepostedInput == true)
      if event.type == .flagsChanged {
        guard canHold, let pending, !pending.held.isEmpty else { return event }
        pending.stream.append(event)
        return nil
      }
      if event.type == .leftMouseDown || event.type == .rightMouseDown {
        let windows = replayed ? [] : self.pendings.values.compactMap(\.window)
        if !windows.isEmpty {
          for (index, held) in windows.enumerated() { self.releasePending(in: held, reason: "click", then: index == windows.count - 1 ? event : nil) }
          return nil
        }
        if let gate { self.end(gate, restoring: false) }
        return event
      }
      if event.type == .keyDown, Self.isEditKey(event) {
        self.editKeys.setObject([window.windowNumber, self.epochs[window.windowNumber] ?? 0] as NSArray, forKey: event)
      }
      if event.type == .keyUp { return self.releases(event, in: gate) ? nil : event }
      if canHold, self.holdsPending(event, in: window) { return nil }
      if !self.resending, gate == nil { self.openPending(event, in: window, reposted: replayed) }
      if gate == nil, !event.modifierFlags.contains(.command) { self.noteTyped(event, in: window) }
      guard let gate, !event.modifierFlags.contains(.command), self.live(gate), !gate.generations.isEmpty else {
        if !event.isARepeat { self.releases[event.keyCode] = nil }
        return event
      }
      self.releases[event.keyCode] = Release()
      self.hold(.key(event, up: nil), at: event.timestamp, in: gate)
      return nil
    }
    let center = NotificationCenter.default
    center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
      guard let self, let window = note.object as? NSWindow else { return }
      self.epochs[window.windowNumber, default: 0] += 1
    }
    for name in [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification] {
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        guard let self else { return }
        for pending in Array(self.pendings.values) {
          if let window = pending.window, !window.isKeyWindow { self.releasePending(in: window, reason: "resigned") }
        }
        self.releases.removeAll()
      }
    }
    center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
      guard let self, let window = note.object as? NSWindow else { return }
      self.closedAt[window.windowNumber] = nil
      self.pendings[ObjectIdentifier(window)] = nil
      self.lastReleased[ObjectIdentifier(window)] = nil
      self.typedAfterGate[window.windowNumber] = nil
      self.barCommittedAt[window.windowNumber] = nil
    }
    center.addObserver(forName: Notification.Name("SolaraBarRemovedWithFocus"), object: nil, queue: .main) { [weak self] note in
      guard let self, let window = note.object as? NSWindow else { return }
      DispatchQueue.main.async { [weak self, weak window] in
        guard let self, let window, Self.unfocused(window), let page = self.resignedPages.object(forKey: NSNumber(value: window.windowNumber)),
          page.window === window, !page.isHiddenOrHasHiddenAncestor else { return }
        self.note("bar removed with the focus: back to the page")
        window.makeFirstResponder(page)
      }
    }
    center.addObserver(forName: Self.barCommitted, object: nil, queue: .main) { [weak self] note in
      guard let self, let window = note.object as? NSWindow else { return }
      self.barCommittedAt[window.windowNumber] = ProcessInfo.processInfo.systemUptime
    }
  }

  func noteForwarded(_ action: Selector) { note("forward \(action)") }

  private func releases(_ up: NSEvent, in gate: Gate?) -> Bool {
    guard let release = releases.removeValue(forKey: up.keyCode) else { return false }
    let pending = up.window.flatMap { pendings[ObjectIdentifier($0)] }
    if let pending, let index = Self.unreleasedDown(up, in: pending.held), case .key(let down, _) = pending.held[index].input {
      pending.held[index].input = .key(down, up: up)
      pending.stream.append(up)
    } else if let gate, let index = Self.unreleasedDown(up, in: gate.held), case .key(let down, _) = gate.held[index].input {
      gate.held[index].input = .key(down, up: up)
    } else {
      release.target?.keyUp(with: up)
    }
    return true
  }

  private static func unreleasedDown(_ up: NSEvent, in held: [Held]) -> Int? {
    held.lastIndex {
      if case .key(let down, nil) = $0.input { return down.keyCode == up.keyCode }
      return false
    }
  }

  private func openPending(_ event: NSEvent, in window: NSWindow, reposted: Bool) {
    guard event.type == .keyDown, event.modifierFlags.contains(.command), window.isKeyWindow, WindowManager.shared.id(of: window) != nil else { return }
    let focused = window.firstResponder
    let marked = (focused as? NSTextInputClient)?.hasMarkedText() ?? false
    let key = ObjectIdentifier(window)
    let commands = reposted ? ["focusCommandBar"] : MenuTarget.focusMovingCommands
    guard FocusKeyHold.opens(focusMoving: true, pageFocused: Self.isPage(focused), markedText: marked, gateOpen: gates[key] != nil,
      holding: pendings[key] != nil, isRepeat: event.isARepeat),
      let command = MainMenu.command(for: event, among: commands, solaraFirst: reposted) else { return }
    let hold = FocusKeyHold(command: command, pressedAt: event.timestamp,
      dispatchedAt: reposted ? ProcessInfo.processInfo.systemUptime : nil)
    let pending = Pending(window, page: focused as? NSView, hold, acceptsRepostedInput: reposted)
    pendings[key] = pending
    note(reposted ? "hold for reposted \(command)" : "hold for \(command)")
    DispatchQueue.main.asyncAfter(deadline: .now() + FocusKeyHold.cap) { [weak self, weak pending, weak window] in
      guard let self, let pending, let window, self.pendings[ObjectIdentifier(window)] === pending else { return }
      self.releasePending(in: window, reason: "cap")
    }
  }

  private func holdsPending(_ event: NSEvent, in window: NSWindow) -> Bool {
    guard event.type == .keyDown, let pending = pendings[ObjectIdentifier(window)] else { return false }
    if event.isARepeat, !pending.held.contains(where: { if case .key(let down, _) = $0.input { return down.keyCode == event.keyCode }; return false }) {
      return false
    }
    switch pending.hold.keyDown(command: event.modifierFlags.contains(.command), at: event.timestamp) {
    case .pass:
      return false
    case .release:
      releasePending(in: window, reason: pending.hold.held >= FocusKeyHold.capacity ? "full" : "cap", then: event)
      return true
    case .hold:
      releases[event.keyCode] = Release()
      pending.held.append(Held(input: .key(event, up: nil), generation: nil, at: event.timestamp))
      pending.stream.append(event)
      return true
    }
  }

  private func adoptPending(in window: NSWindow, from focused: NSResponder?, into gate: Gate) {
    let key = ObjectIdentifier(window)
    let now = ProcessInfo.processInfo.systemUptime
    if let pending = pendings[key], pending.page == nil || pending.page !== focused {
      releasePending(in: window, reason: "page changed")
    } else if let pending = pendings.removeValue(forKey: key) {
      let ms = pending.hold.milliseconds(at: now)
      note("adopt \(pending.held.count) after \(ms) ms")
      Self.log.info("focus hold for \(pending.hold.command, privacy: .public): \(pending.held.count) keys adopted \(ms) ms after the press")
      for entry in pending.held { hold(entry.input, at: entry.at, in: gate) }
    } else if let released = lastReleased.removeValue(forKey: key),
      FocusKeyHold.beganLate(pressedAt: released.pressedAt, released: released.count, at: now) {
      let ms = Int(((now - released.pressedAt) * 1000).rounded())
      note("late begin \(ms) ms, \(released.count) already released")
      Self.log.notice("focus hold for \(released.command, privacy: .public): the command arrived \(ms) ms after the press, after \(released.count) keys went to the page")
    }
  }

  private static func repostKey(_ event: NSEvent) -> String {
    let code = event.type == .keyDown || event.type == .keyUp ? Int(event.keyCode) : -1
    return "\(event.type.rawValue)|\(code)|\(event.timestamp)|\(event.windowNumber)"
  }

  private func repost(_ events: [NSEvent]) {
    for event in events.reversed() {
      reposted.insert(Self.repostKey(event))
      NSApp.postEvent(event, atStart: true)
    }
  }

  private func releasePending(in window: NSWindow, reason: String, then trailing: NSEvent? = nil) {
    guard let pending = pendings.removeValue(forKey: ObjectIdentifier(window)) else { return }
    let ms = pending.hold.milliseconds(at: ProcessInfo.processInfo.systemUptime)
    guard !pending.held.isEmpty else {
      if let trailing { repost([trailing]) }
      return note("hold for \(pending.hold.command) ended empty (\(reason)) after \(ms) ms")
    }
    note("release \(pending.held.count) to the page (\(reason)) after \(ms) ms")
    Self.log.notice("focus hold for \(pending.hold.command, privacy: .public): \(pending.held.count) keys released to the page (\(reason, privacy: .public)) \(ms) ms after the press")
    lastReleased[ObjectIdentifier(window)] = Released(pressedAt: pending.hold.pressedAt, count: pending.held.count, command: pending.hold.command)
    let samePage = reason != "resigned" && pending.page != nil && window.firstResponder === pending.page
    if samePage {
      for event in pending.stream where event.type == .keyDown && !pending.held.contains(where: { Self.upHeld(for: event, in: $0) }) {
        releases[event.keyCode] = nil
      }
      repost(pending.stream + (trailing.map { [$0] } ?? []))
      return
    }
    deliver(pending, straightTo: window, reason: reason)
    if let trailing { repost([trailing]) }
  }

  private static func upHeld(for down: NSEvent, in entry: Held) -> Bool {
    if case .key(let held, let up) = entry.input { return held === down && up != nil }
    return false
  }

  private func deliver(_ pending: Pending, straightTo window: NSWindow, reason: String) {
    guard let page = pending.page, page.window === window else {
      for event in pending.stream where event.type == .keyDown { releases[event.keyCode] = nil }
      note("drop \(pending.held.count): the page is gone (\(reason))")
      Self.log.notice("focus hold for \(pending.hold.command, privacy: .public): \(pending.held.count) keys dropped because their page went away (\(reason, privacy: .public))")
      return NSSound.beep()
    }
    var shortcuts = 0
    var skipped: Set<UInt16> = []
    for event in pending.stream {
      switch event.type {
      case .keyDown where event.modifierFlags.contains(.command):
        shortcuts += 1
        skipped.insert(event.keyCode)
        releases[event.keyCode] = nil
      case .keyDown:
        skipped.remove(event.keyCode)
        page.keyDown(with: event)
        releases[event.keyCode]?.target = page
      case .keyUp where !skipped.contains(event.keyCode):
        page.keyUp(with: event)
      case .flagsChanged:
        page.flagsChanged(with: event)
      default:
        break
      }
    }
    guard shortcuts > 0 else { return }
    note("drop \(shortcuts) held shortcuts (\(reason))")
    Self.log.notice("focus hold for \(pending.hold.command, privacy: .public): \(shortcuts) held shortcuts dropped because the focus moved (\(reason, privacy: .public))")
    NSSound.beep()
  }

  private func hold(_ input: Input, at: TimeInterval, in gate: Gate) {
    guard gate.held.count < FocusGateRules.capacity else { return NSSound.beep() }
    let index = FocusGateRules.insertionIndex(of: at, among: gate.held.map(\.at))
    gate.held.insert(Held(input: input, generation: gate.generations.last?.id, at: at), at: index)
  }

  private func open(in window: NSWindow) -> Gate {
    let gate = Gate(window)
    let key = ObjectIdentifier(window)
    gates[key] = gate
    gate.deadline = CACurrentMediaTime() + FocusGateRules.lifetime
    DispatchQueue.main.asyncAfter(deadline: .now() + FocusGateRules.lifetime) { [weak self, weak gate] in
      guard let self, let gate, self.gates[key] === gate else { return }
      self.note("deadline")
      self.end(gate, restoring: true)
    }
    gate.watches.append(window.observe(\.firstResponder) { [weak self, weak gate] _, _ in
      DispatchQueue.main.async {
        guard let self, let gate, self.gates[key] === gate else { return }
        self.focusClaimedPage(gate)
        self.deliverIfReady(gate)
      }
    })
    for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
      gate.watches.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self, weak gate] _ in
        guard let self, let gate, self.gates[key] === gate else { return }
        self.end(gate, restoring: false)
      })
    }
    return gate
  }

  private func live(_ gate: Gate) -> Bool {
    if FocusGateRules.live(now: CACurrentMediaTime(), deadline: gate.deadline) { return true }
    note("expired")
    end(gate, restoring: true)
    return false
  }

  private func settle(_ gate: Gate) {
    if gate.generations.isEmpty || !FocusGateRules.live(now: CACurrentMediaTime(), deadline: gate.deadline) { end(gate, restoring: true) }
  }

  private func deliverIfReady(_ gate: Gate) {
    guard ready(gate) != nil else { return }
    afterPendingUI { [weak self, weak gate] in
      guard let self, let gate, let window = gate.window, self.gates[ObjectIdentifier(window)] === gate, self.live(gate),
        let (newest, responder) = self.ready(gate) else { return }
      let mine = gate.held.filter { $0.generation == newest.id }
      self.drop(in: gate) { $0.generation != newest.id }
      gate.held = []
      self.close(gate)
      if let destination = newest.destination { self.replay(mine, into: destination, in: window) }
    }
  }

  private func ready(_ gate: Gate) -> (Generation, NSView)? {
    guard let window = gate.window, let newest = gate.generations.last, newest.claimed, let claimed = newest.destination,
      let responder = window.firstResponder as? NSView, Self.holds(responder, claimed)
    else { return nil }
    return (newest, responder)
  }

  private func end(_ gate: Gate, restoring: Bool) {
    note("end restoring=\(restoring && gate.restoresSource)")
    drop(in: gate) { _ in true }
    close(gate)
    guard restoring, gate.restoresSource, let window = gate.window, Self.unfocused(window), let page = gate.resigned,
      page.window === window, !page.isHiddenOrHasHiddenAncestor else { return }
    window.makeFirstResponder(page)
  }

  private func close(_ gate: Gate) {
    guard let window = gate.window else { return }
    closedAt[window.windowNumber] = ProcessInfo.processInfo.systemUptime
    typedAfterGate[window.windowNumber] = nil
    let key = ObjectIdentifier(window)
    if gates[key] === gate { gates[key] = nil }
    gate.watches.forEach { ($0 as? NSKeyValueObservation)?.invalidate() ?? NotificationCenter.default.removeObserver($0) }
    gate.watches = []
    if let resigned = gate.resigned { NotificationCenter.default.post(name: Self.handoffEnded, object: resigned) }
  }

  private func gate(of id: Int) -> Gate? {
    gates.values.first { $0.generations.contains { $0.id == id } }
  }

  func isCurrent(_ id: Int) -> Bool {
    guard let gate = gate(of: id), gate.generations.last?.id == id else { return false }
    return live(gate)
  }

  func isLive(_ id: Int) -> Bool {
    guard let gate = gate(of: id) else { return false }
    return FocusGateRules.live(now: CACurrentMediaTime(), deadline: gate.deadline)
  }

  func claimedElsewhere(in window: NSWindow, than view: NSView) -> Bool {
    guard let gate = gates[ObjectIdentifier(window)], FocusGateRules.live(now: CACurrentMediaTime(), deadline: gate.deadline), let newest = gate.generations.last else { return false }
    guard newest.claimed, let claimed = newest.destination else { return true }
    return !Self.holds(view, claimed)
  }

  private func focusClaimedPage(_ gate: Gate) {
    guard let window = gate.window, gates[ObjectIdentifier(window)] === gate, FocusGateRules.live(now: CACurrentMediaTime(), deadline: gate.deadline), Self.unfocused(window),
      let newest = gate.generations.last, newest.claimed, let claimed = newest.destination, let page = newest.page,
      Self.webView(in: claimed) === page,
      page.window === window, !page.isHiddenOrHasHiddenAncestor
    else { return }
    note("focus claimed page \(newest.id)")
    let current: @MainActor () -> Bool = { [weak self, weak gate, weak newest, weak claimed, weak page, weak window] in
      guard let self, let gate, let newest, let claimed, let page, let window else { return false }
      return self.gates[ObjectIdentifier(window)] === gate && gate.window === window && FocusGateRules.live(now: CACurrentMediaTime(), deadline: gate.deadline) &&
        gate.generations.last === newest && newest.claimed && newest.destination === claimed && newest.page === page &&
        Self.unfocused(window) && Self.webView(in: claimed) === page && page.window === window && !page.isHiddenOrHasHiddenAncestor
    }
    MainActor.assumeIsolated {
      if let focus = newest.pageFocus { _ = focus(current) }
      else if current() { _ = page.perform(Self.focusPageSelector) }
    }
  }

  private static let focusPageSelector = NSSelectorFromString("focusPage")
  private static let webViewClass: AnyClass? = NSClassFromString("SolaraCoreWebView")

  private static func webView(in view: NSView) -> NSView? {
    guard let webViewClass else { return nil }
    if view.isKind(of: webViewClass) { return view.responds(to: focusPageSelector) ? view : nil }
    return view.subviews.first { $0.isKind(of: webViewClass) && $0.responds(to: focusPageSelector) }
  }

  private static func holds(_ responder: NSView, _ claimed: NSView) -> Bool {
    let destination = MainActor.assumeIsolated { (claimed as? FocusHandoffDestination)?.focusDestination } ?? claimed
    return responder === destination || responder.isDescendant(of: destination)
  }

  private func replay(_ held: [Held], into destination: NSView, in window: NSWindow) {
    guard !held.isEmpty else { return }
    note("replay \(held.count) into \(type(of: destination))")
    resending = true
    defer { resending = false }
    for entry in held { if case .key(let down, _) = entry.input { noteTyped(down, in: window) } }
    for (index, entry) in held.enumerated() {
      guard let responder = window.firstResponder as? NSView, Self.holds(responder, destination) else {
        return beep(Array(held[index...]))
      }
      switch entry.input {
      case .key(let down, let up):
        NSApp.sendEvent(down)
        if let up {
          responder.keyUp(with: up)
        } else if let release = releases[down.keyCode] {
          release.target = responder
        }
      case .action(let action):
        var selector = action
        if selector == Selector(("pasteAndMatchStyle:")), !responder.responds(to: selector) {
          selector = #selector(NSTextView.pasteAsPlainText(_:))
        }
        NSApp.sendAction(selector, to: responder, from: nil)
      }
    }
  }

  private func drop(in gate: Gate, where dropped: (Held) -> Bool) {
    let gone = gate.held.filter(dropped)
    guard !gone.isEmpty else { return }
    gate.held.removeAll(where: dropped)
    beep(gone)
  }

  private func beep(_ held: [Held]) {
    guard !held.isEmpty else { return }
    note("drop \(held.count)")
    NSSound.beep()
  }

  fileprivate func note(_ event: @autoclosure () -> String) {
    #if DEBUG
    let responder = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
    trace.append(String(format: "%.1f ", CACurrentMediaTime() * 1000) + event() + " fr=" + responder)
    if trace.count > 200 { trace.removeFirst(trace.count - 200) }
    #endif
  }

  private static func isEditKey(_ event: NSEvent) -> Bool {
    FocusGateRules.isEditKey(command: event.modifierFlags.contains(.command), control: event.modifierFlags.contains(.control),
      key: event.charactersIgnoringModifiers)
  }

  static func isPage(_ responder: NSResponder?) -> Bool {
    responder.map { String(describing: type(of: $0)) == "RenderWidgetHostViewCocoa" } ?? false
  }

  private static func unfocused(_ window: NSWindow) -> Bool {
    window.firstResponder == nil || window.firstResponder === window
  }
}

final class DragPreview {
  static let shared = DragPreview()

  static let card = NSSize(width: 209, height: 110)
  private static let pillMs = 0.03
  private static let morph = 0.06
  private static let grow = 0.2
  private static let fadeOut = 0.1

  private final class Panel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
  }

  private var panel: Panel?
  private let rim = CALayer()
  private let picture = CALayer()
  private var windowAspect: CGFloat = 0
  private weak var source: NSWindow?
  private var sourceClosing: NSObjectProtocol?
  private var windowImage: CGImage?
  private var pageImage: (image: CGImage, frame: NSRect)?
  private var placeholder = false
  private var cardImage: CGImage?
  private var pillImage: CGImage?
  private var pillSize = NSSize(width: 173, height: 32)
  private var grab = NSPoint(x: 86, y: 16)
  private var shape = "hidden" { didSet { if shape != oldValue { shapes.append(shape) } } }
  private var shapes: [String] = []
  private var wanted = "hidden"
  private var lastPoint = NSPoint.zero
  private var shownAt = 0.0
  private var generation = 0
  private let background = ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1"
  private var animation: Timer?
  private var desired = NSRect.zero

  #if SOLARA_PROBES
  fileprivate var probeSequence = 0
  fileprivate var probeGrowth: [String: Any]?
  #endif

  func begin(windowId: String, chip: NSRect, grab: NSPoint) {
    cancel()
    #if SOLARA_PROBES
    probeSequence += 1
    probeGrowth = nil
    #endif
    shapes = []
    guard let window = WindowManager.shared.windows[windowId] else { return }
    source = window
    sourceClosing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
      [weak self] _ in self?.cancel()
    }
    pillSize = chip.size
    self.grab = NSPoint(x: grab.x - chip.minX, y: grab.y - chip.minY)
    windowImage = Self.snapshot(window, scale: 0.5)
    pillImage = Self.snapshot(window, scale: window.backingScaleFactor, of: chip)
    composeCard()
  }

  func setPage(_ data: Data, frame: NSRect) {
    guard source != nil, let image = NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
    pageImage = (image, frame)
    placeholder = false
    composeCard()
    if shape == "card" { show(cardImage) }
  }

  func setPlaceholder(title: String, favicon: String?) {
    guard let window = source, pageImage == nil else { return }
    let size = window.frame.size
    let top: CGFloat = 42
    let page = NSRect(x: 0, y: top, width: size.width, height: max(1, size.height - top))
    let icon: NSImage? = favicon.flatMap { spec -> NSImage? in
      guard let url = URL(string: spec) else { return nil }
      if url.isFileURL { return NSImage(contentsOf: url) }
      if url.scheme == "data", let data = try? Data(contentsOf: url) { return NSImage(data: data) }
      return nil
    } ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
    let image = NSImage(size: page.size, flipped: false) { rect in
      let dark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.97, alpha: 1)).setFill()
      rect.fill()
      let iconSide: CGFloat = 64
      let ink = dark ? NSColor(white: 1, alpha: 0.7) : NSColor(white: 0, alpha: 0.6)
      let label = NSAttributedString(string: title, attributes: [
        .font: NSFont.systemFont(ofSize: 34, weight: .medium),
        .foregroundColor: ink,
      ])
      let textSize = label.size()
      let textWidth = min(textSize.width, rect.width - 80)
      let icon = icon?.isTemplate == true ? icon?.withSymbolConfiguration(.init(paletteColors: [ink])) ?? icon : icon
      icon?.draw(in: NSRect(x: rect.midX - iconSide / 2, y: rect.midY + 12, width: iconSide, height: iconSide))
      label.draw(with: NSRect(x: rect.midX - textWidth / 2, y: rect.midY - 12 - textSize.height, width: textWidth, height: textSize.height),
        options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
      return true
    }
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
    pageImage = (cg, page)
    placeholder = true
    composeCard()
    if shape == "card" { show(cardImage) }
  }

  func update(shape next: String, at local: NSPoint) {
    guard let source else { return }
    let point = NSPoint(x: source.frame.minX + local.x, y: source.frame.maxY - local.y)
    wanted = next
    lastPoint = point
    if next == "hidden" {
      hide()
      return
    }
    let panel = self.panel ?? makePanel()
    if shape == "hidden" {
      shownAt = ProcessInfo.processInfo.systemUptime
      shape = "pill"
      animation?.invalidate()
      animation = nil
      panel.alphaValue = 1
      place(panel, shape: "pill", at: point, animated: false)
      if background { panel.order(.above, relativeTo: source.windowNumber) } else { panel.orderFrontRegardless() }
      guard next == "card" else { return }
      let gen = generation
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.pillMs) { [weak self] in
        guard let self, self.generation == gen, self.shape == "pill", self.wanted == "card" else { return }
        self.shape = "card"
        self.place(panel, shape: "card", at: self.lastPoint, animated: true)
      }
    } else if shape != next, !(next == "card" && ProcessInfo.processInfo.systemUptime - shownAt < Self.pillMs) {
      shape = next
      place(panel, shape: next, at: point, animated: true)
    } else {
      place(panel, shape: shape, at: point, animated: false)
    }
  }

  func end(windowId: String?, fallback: NSRect?) {
    let panel = self.panel
    let showing = shape != "hidden"
    let whole = windowId != nil ? composeWindow() : nil
    release()
    guard let panel, showing else {
      panel?.orderOut(nil)
      return
    }
    let gen = generation
    let fade: () -> Void = { [weak self] in
      guard let self, self.generation == gen else { return }
      self.animate(panel, to: panel.frame, alpha: 0, duration: Self.fadeOut) { panel.orderOut(nil) }
    }
    guard let windowId, let fallback, fallback.width > 0 else { return fade() }
    if let whole { show(whole.image, windowAspect: whole.aspect) }
    var tries = 0
    func grow() {
      guard generation == gen else { return }
      guard let window = WindowManager.shared.windows[windowId] else {
        tries += 1
        if tries > 20 { return animate(panel, to: fallback, alpha: 1, duration: Self.grow, then: fade) }
        return DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { grow() }
      }
      if background { panel.order(.above, relativeTo: window.windowNumber) }
      animate(panel, to: window.frame, alpha: 1, duration: Self.grow) {
        #if SOLARA_PROBES
        if self.generation == gen, self.probeGrowth == nil {
          self.probeGrowth = ["sequence": self.probeSequence, "visible": panel.isVisible,
            "width": panel.frame.width, "height": panel.frame.height,
            "targetWidth": window.frame.width, "targetHeight": window.frame.height]
        }
        #endif
        WindowManager.shared.whenRevealed(windowId, fade)
      }
    }
    grow()
  }

  func cancel() {
    animation?.invalidate()
    animation = nil
    panel?.orderOut(nil)
    release()
  }

  private func release() {
    generation += 1
    shape = "hidden"
    wanted = "hidden"
    windowAspect = 0
    if let sourceClosing { NotificationCenter.default.removeObserver(sourceClosing) }
    sourceClosing = nil
    source = nil
    windowImage = nil
    pageImage = nil
    placeholder = false
    cardImage = nil
    pillImage = nil
  }

  private func hide() {
    animation?.invalidate()
    animation = nil
    guard shape != "hidden" else { return }
    shape = "hidden"
    panel?.orderOut(nil)
  }

  var debugState: [String: Any] {
    let frame = panel?.frame ?? .zero
    return [
      "shape": shape, "shapes": shapes, "visible": panel?.isVisible ?? false, "alpha": panel?.alphaValue ?? 0,
      "frame": [frame.minX, frame.minY, frame.width, frame.height], "page": pageImage != nil, "placeholder": placeholder,
      "key": panel?.isKeyWindow ?? false, "ignoresMouse": panel?.ignoresMouseEvents ?? false,
      "level": panel?.level.rawValue ?? 0, "activeApp": NSRunningApplication.current.isActive,
    ]
  }

  private func animate(_ panel: NSPanel, to frame: NSRect, alpha: CGFloat, duration: Double, then done: (() -> Void)? = nil) {
    animation?.invalidate()
    desired = frame
    let from = panel.frame, fromAlpha = panel.alphaValue
    let start = ProcessInfo.processInfo.systemUptime
    let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
      let t = min(1, (ProcessInfo.processInfo.systemUptime - start) / max(duration, 0.001))
      let target = self?.desired ?? frame
      let e = 1 - pow(1 - t, 3)
      let mix = { (a: CGFloat, b: CGFloat) in a + (b - a) * e }
      panel.setFrame(NSRect(x: mix(from.minX, target.minX), y: mix(from.minY, target.minY), width: mix(from.width, target.width),
        height: mix(from.height, target.height)), display: true)
      self?.layoutPicture()
      panel.alphaValue = mix(fromAlpha, alpha)
      guard t >= 1 else { return }
      timer.invalidate()
      if self?.animation === timer { self?.animation = nil }
      done?()
    }
    RunLoop.main.add(timer, forMode: .common)
    animation = timer
  }

  private func makePanel() -> Panel {
    let panel = Panel(contentRect: NSRect(origin: .zero, size: Self.card), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.isFloatingPanel = !background
    panel.level = background ? .normal : .floating
    panel.ignoresMouseEvents = true
    panel.hidesOnDeactivate = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.animationBehavior = .none
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary, .canJoinAllSpaces]
    let view = NSView(frame: panel.contentLayoutRect)
    view.wantsLayer = true
    view.autoresizingMask = [.width, .height]
    rim.frame = view.bounds
    rim.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    rim.masksToBounds = true
    rim.borderWidth = 0.5
    picture.frame = rim.bounds
    picture.contentsGravity = .resizeAspectFill
    rim.addSublayer(picture)
    view.layer?.addSublayer(rim)
    panel.contentView = view
    self.panel = panel
    return panel
  }

  private func place(_ panel: NSPanel, shape: String, at point: NSPoint, animated: Bool) {
    let pill = shape == "pill"
    let size = pill ? pillSize : Self.card
    let offset = pill ? grab : NSPoint(x: size.width / 2, y: size.height / 2)
    let frame = NSRect(x: (point.x - offset.x).rounded(), y: (point.y - size.height + offset.y).rounded(), width: size.width, height: size.height)
    show(pill ? pillImage : cardImage, fit: pill)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    rim.cornerRadius = pill ? 10 : 4
    rim.borderColor = NSColor(white: 1, alpha: pill ? 0.15 : 0.3).cgColor
    CATransaction.commit()
    if animated, panel.frame.size != frame.size {
      animate(panel, to: frame, alpha: 1, duration: Self.morph)
    } else if animation == nil {
      panel.setFrame(frame, display: false)
    } else {
      desired = frame
    }
    layoutPicture()
  }

  private func show(_ image: CGImage?, windowAspect: CGFloat = 0, fit: Bool = false) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    self.windowAspect = windowAspect
    picture.contents = image
    picture.contentsGravity = windowAspect > 0 ? .resize : fit ? .resizeAspect : .resizeAspectFill
    CATransaction.commit()
    layoutPicture()
  }

  private func layoutPicture() {
    guard let bounds = panel?.contentView?.bounds else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    rim.frame = bounds
    if windowAspect > 0 {
      let height = bounds.width * windowAspect
      picture.frame = CGRect(x: 0, y: bounds.height - height, width: bounds.width, height: height)
    } else {
      picture.frame = bounds
    }
    CATransaction.commit()
  }

  private func composeWindow() -> (image: CGImage, aspect: CGFloat)? {
    guard let window = source, let base = windowImage else { return nil }
    let size = window.frame.size
    guard size.width > 0, size.height > 0 else { return nil }
    let width = base.width, height = base.height
    let scale = CGFloat(width) / size.width
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.interpolationQuality = .high
    ctx.draw(base, in: CGRect(x: 0, y: 0, width: width, height: height))
    if let page = pageImage {
      let r = page.frame
      ctx.draw(page.image, in: CGRect(x: r.minX * scale, y: CGFloat(height) - r.maxY * scale, width: r.width * scale, height: r.height * scale))
    }
    guard let image = ctx.makeImage() else { return nil }
    return (image, size.height / size.width)
  }

  private func composeCard() {
    guard let window = source, let base = windowImage else { return }
    let size = window.frame.size
    let scale = 2.0
    let width = Int(Self.card.width * scale), height = Int(Self.card.height * scale)
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    let fit = max(Self.card.width / size.width, Self.card.height / size.height) * scale
    let drawn = CGRect(x: 0, y: CGFloat(height) - size.height * fit, width: size.width * fit, height: size.height * fit)
    ctx.interpolationQuality = .high
    ctx.draw(base, in: drawn)
    if let page = pageImage {
      let r = page.frame
      ctx.draw(page.image, in: CGRect(x: r.minX * fit, y: drawn.maxY - r.maxY * fit, width: r.width * fit, height: r.height * fit))
    }
    cardImage = ctx.makeImage()
  }

  private static func snapshot(_ window: NSWindow, scale: CGFloat, of rect: NSRect? = nil) -> CGImage? {
    guard let view = window.contentView, let layer = view.layer else { return nil }
    let size = view.bounds.size
    let part = rect ?? NSRect(origin: .zero, size: size)
    guard part.width > 0, part.height > 0,
      let ctx = CGContext(data: nil, width: Int(part.width * scale), height: Int(part.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    ctx.setFillColor((window.backgroundColor ?? .windowBackgroundColor).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: part.width * scale, height: part.height * scale))
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: -part.minX, y: part.maxY - size.height)
    if view.isFlipped || layer.isGeometryFlipped {
      ctx.translateBy(x: 0, y: size.height)
      ctx.scaleBy(x: 1, y: -1)
    }
    layer.render(in: ctx)
    return ctx.makeImage()
  }
}

#if SOLARA_PROBES
@MainActor
public enum DragPreviewRead {
  public static var snapshot: [String: Any] {
    let preview = DragPreview.shared
    var result = preview.debugState
    result["sequence"] = preview.probeSequence
    result["growth"] = preview.probeGrowth as Any? ?? NSNull()
    return result
  }
}
#endif
