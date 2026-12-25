import Synchronization
import AppKit
import Carbon.HIToolbox

public struct OpenURLBatch: Sendable, Equatable {
  public var urls: [String]
  public var profileId: String?

  public init(urls: [String], profileId: String? = nil) {
    self.urls = urls
    self.profileId = profileId
  }
}

public enum OpenURLInbox {
  public typealias Admission = @MainActor @Sendable ([String]) -> [String]?
  private struct Incoming {
    let urls: [String]
    let sourceApp: String?
    let pointer: NSPoint
    let origin: NSRunningApplication?
    let admission: Admission
  }

  private static var pending: [Incoming] = []
  private static var pendingRouted: [(OpenURLBatch, NSPoint, Admission, NSRunningApplication?)] = []
  private static var pendingOutside: [([URL], String?, Admission)] = []
  @MainActor public static var nativeAdmission: (() -> Admission)?
  @MainActor public static var nativeDeliver: (([String], NSPoint, String?, NSRunningApplication?) -> Bool)?
  nonisolated(unsafe) public static var hook: (([String], String?) -> [OpenURLBatch])?
  nonisolated(unsafe) public static var hookPending = false

  private static func admission() -> Admission {
    MainActor.assumeIsolated { nativeAdmission?() ?? { $0 } }
  }

  public static func receive(_ urls: [URL], sourceApp: String? = nil) {
    receive(urls, sourceApp: sourceApp, admission: admission())
  }

  private static func receive(_ urls: [URL], sourceApp: String?, admission: @escaping Admission, origin: NSRunningApplication? = nil) {
    let incoming = Incoming(urls: urls.map(\.absoluteString), sourceApp: sourceApp, pointer: NSEvent.mouseLocation, origin: origin, admission: admission)
    guard MainActor.assumeIsolated({ nativeDeliver != nil }), !hookPending else {
      pending.append(incoming)
      return
    }
    hand(incoming)
  }

  private static func hand(_ incoming: Incoming) {
    guard let urls = MainActor.assumeIsolated({ incoming.admission(incoming.urls) }), !urls.isEmpty else { return }
    let batches = hook?(urls, incoming.sourceApp) ?? [OpenURLBatch(urls: urls)]
    for batch in batches { send(batch, pointer: incoming.pointer, admission: incoming.admission, origin: incoming.origin) }
  }

  private static func send(_ batch: OpenURLBatch, pointer: NSPoint, admission: @escaping Admission, origin: NSRunningApplication? = nil) {
    MainActor.assumeIsolated {
      guard let urls = admission(batch.urls), !urls.isEmpty else { return }
      if nativeDeliver?(urls, pointer, batch.profileId, origin) != true {
        pendingRouted.append((OpenURLBatch(urls: urls, profileId: batch.profileId), pointer, admission, origin))
      }
    }
  }

  public static func flushPending() {
    guard MainActor.assumeIsolated({ nativeDeliver != nil }), !hookPending else { return }
    let routed = pendingRouted
    pendingRouted = []
    for (batch, pointer, admission, origin) in routed { send(batch, pointer: pointer, admission: admission, origin: origin) }
    let waiting = pending
    pending = []
    for incoming in waiting { hand(incoming) }
  }

  public static func hooksReady(_ newHook: (([String], String?) -> [OpenURLBatch])?) {
    hook = newHook
    guard hookPending else { return }
    hookPending = false
    let outside = pendingOutside
    pendingOutside = []
    for (urls, sourceApp, admission) in outside { receiveFromOutside(urls, sourceApp: sourceApp, admission: admission) }
    flushPending()
  }

  public static func receiveFromOutside(_ urls: [URL], sourceApp: String? = nil, origin: NSRunningApplication? = nil) {
    if !OutsideURLs.forwarded { return receive(urls, sourceApp: sourceApp, admission: admission(), origin: origin) }
    receiveFromOutside(urls, sourceApp: sourceApp, admission: admission())
  }

  private static func receiveFromOutside(_ urls: [URL], sourceApp: String?, admission: @escaping Admission) {
    guard OutsideURLs.forwarded else { return receive(urls, sourceApp: sourceApp, admission: admission) }
    guard !hookPending else { return pendingOutside.append((urls, sourceApp, admission)) }
    let pointer = NSEvent.mouseLocation
    guard let hook else { return OutsideURLs.forward(urls, fallback: { receive(urls, sourceApp: sourceApp, admission: admission) }) }
    var forwarded: [URL] = []
    for batch in hook(urls.map(\.absoluteString), sourceApp) where !batch.urls.isEmpty {
      if batch.profileId != nil {
        send(batch, pointer: pointer, admission: admission)
      } else {
        let kept = Set(batch.urls)
        forwarded += urls.filter { kept.contains($0.absoluteString) }
      }
    }
    if !forwarded.isEmpty {
      let links = forwarded
      OutsideURLs.forward(links, fallback: { receive(links, sourceApp: sourceApp, admission: admission) })
    }
  }
}

enum OutsideURLs {
  static let forwarded = OutsideURLRoute.forwards(ProcessInfo.processInfo.environment)

  static func forward(_ urls: [URL], fallback: @escaping @MainActor @Sendable () -> Void) {
    guard let first = urls.first else { return }
    guard case let .forward(path, newInstance) = route(for: first) else {
      NSLog("\(Bundle.main.productName): no other copy or browser to hand \(urls.count) outside link(s) to; opening them here")
      return MainActor.assumeIsolated { fallback() }
    }
    let app = URL(fileURLWithPath: path)
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = newInstance
    NSLog("\(Bundle.main.productName): a background instance hands \(urls.count) outside link(s) to \(path)")
    NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: configuration) { _, error in
      guard let error else { return }
      NSLog("\(Bundle.main.productName): couldn't hand outside links to \(path) (\(error.localizedDescription)); opening them here")
      DispatchQueue.main.async { fallback() }
    }
  }

  static func route(for url: URL) -> OutsideURLRoute {
    let bundleId = Bundle.main.bundleIdentifier
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId ?? "").compactMap { app -> OutsideURLCandidate? in
      guard app.processIdentifier != getpid(), let url = app.bundleURL else { return nil }
      return OutsideURLCandidate(path: canonical(url), bundleId: app.bundleIdentifier, testInstance: isTestInstance(app.processIdentifier))
    }
    let handler = NSWorkspace.shared.urlForApplication(toOpen: url).map {
      OutsideURLCandidate(path: canonical($0), bundleId: Bundle(url: $0)?.bundleIdentifier)
    }
    let installed = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleId ?? "").filter(isInstalled).map(canonical)
    return OutsideURLRoute.choose(
      environment: ProcessInfo.processInfo.environment, ownPath: canonical(Bundle.main.bundleURL), ownBundleId: bundleId,
      running: running, defaultHandler: handler, installed: installed)
  }

  static func canonical(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }

  static func isInstalled(_ app: URL) -> Bool {
    let folder = URL(fileURLWithPath: canonical(app)).deletingLastPathComponent().path
    return folder == "/Applications" || folder == canonical(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"))
  }

  static func isTestInstance(_ pid: pid_t) -> Bool {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return true }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return true }
    let background = Array("SOLARA_BACKGROUND=1".utf8), dataDir = Array("SOLARA_DATA_DIR=".utf8)
    return buffer[MemoryLayout<Int32>.size..<size].split(separator: 0).contains { Array($0) == background || $0.starts(with: dataDir) }
  }
}

enum DocumentPaths {
  static func documentURL(_ name: String) throws -> URL {
    let dir: URL
    if let custom = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"] {
      dir = URL(fileURLWithPath: custom, isDirectory: true)
    } else {
      let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      dir = base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "Solara", isDirectory: true)
    }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent((name as NSString).lastPathComponent)
  }
}

public enum DocumentStore {
  public typealias Done = (Error?) -> Void
  public static var safeMode: Bool {
    guard let host = NSClassFromString("SolaraCoreHost") as? NSObject.Type else { return false }
    return (host as AnyObject).value(forKey: "safeMode") as? Bool ?? false
  }
  private static let writes = DocumentWriteStore()
  private static var beforeQuitFlush: (() -> Void)?
  private static let flushOnQuit = NotificationCenter.default.addObserver(
    forName: NSApplication.willTerminateNotification, object: nil, queue: nil
  ) { _ in
    beforeQuitFlush?()
    writes.flush(includingHistory: true)
  }

  private static var bookmarkQuitBarrier: ((@escaping @Sendable (Bool) -> Void) -> Void)?
  private static var bookmarkQuitCancellation: (() -> Void)?

  public static func registerBookmarkQuitBarrier(flush: @escaping (@escaping @Sendable (Bool) -> Void) -> Void, cancel: @escaping () -> Void) {
    bookmarkQuitBarrier = flush
    bookmarkQuitCancellation = cancel
  }

  static func flushBookmarksForQuit(_ completion: @escaping @Sendable (Bool) -> Void) {
    if let bookmarkQuitBarrier { bookmarkQuitBarrier(completion) }
    else { completion(true) }
  }

  static func cancelBookmarkQuit() { bookmarkQuitCancellation?() }

  public static func registerBeforeQuitFlush(_ callback: @escaping () -> Void) {
    _ = flushOnQuit
    beforeQuitFlush = callback
  }

  public static func directoryURL() throws -> URL {
    try DocumentPaths.documentURL("bookmarks-pending-native-v1.json").deletingLastPathComponent()
  }

  public static func read(_ name: String) -> String? {
    guard let url = try? DocumentPaths.documentURL(name) else { return nil }
    let pending = writes.pendingContents(for: url)
    return pending ?? (try? String(contentsOf: url, encoding: .utf8))
  }

  public static func readDurable(_ name: String) -> String? {
    guard let url = try? DocumentPaths.documentURL(name) else { return nil }
    return try? String(contentsOf: url, encoding: .utf8)
  }

  public static func list(_ prefix: String) -> [String] {
    guard let dir = try? DocumentPaths.documentURL(prefix).deletingLastPathComponent() else { return [] }
    return DocumentListing.names(
      prefix: prefix,
      pending: { writes.pendingNames() },
      onDisk: { (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] })
  }

  public static func readResult(_ name: String) -> [String: String] {
    guard let url = try? DocumentPaths.documentURL(name) else { return [:] }
    let pending = writes.pendingContents(for: url)
    if let pending { return ["contents": pending] }
    do {
      return ["contents": try String(contentsOf: url, encoding: .utf8)]
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return [:]
    } catch {
      return ["path": url.path, "failure": error.localizedDescription]
    }
  }

  #if DEBUG
  private static let logsAttempts = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"]?.isEmpty == false
  static func logAttemptFromJS(_ change: String, _ name: String) {
    guard logsAttempts, !name.hasPrefix("dev-"), !name.hasPrefix("js-errors"), name != "layout-watch.json" else { return }
    NSLog("[documents] attempt %@ %@", change, name)
  }
  #endif

  public static func write(_ name: String, _ contents: String, done: Done? = nil) throws {
    guard SafeLaunchDocuments.mayWrite(name, safeMode: safeMode) else {
      throw NSError(domain: "SolaraSafeMode", code: 1, userInfo: [NSLocalizedDescriptionKey: "Automatic document writes are disabled in safe mode: \(name)"])
    }
    _ = flushOnQuit
    let url = try DocumentPaths.documentURL(name)
    writes.write(url, contents: contents, done: done)
  }

  static func writeIfCurrent(_ name: String, expected: String?, contents: String, done: Done? = nil) throws -> Bool {
    guard SafeLaunchDocuments.mayWrite(name, safeMode: safeMode) else { return false }
    _ = flushOnQuit
    return try writes.writeIfCurrent(DocumentPaths.documentURL(name), expected: expected, contents: contents, done: done)
  }

  public static func compareAndWrite(_ name: String, expected: Data?, contents: String, admitted: () -> Bool) throws -> Bool {
    guard SafeLaunchDocuments.mayWrite(name, safeMode: safeMode) else { return false }
    return try writes.compareAndWrite(DocumentPaths.documentURL(name), expected: expected, contents: contents, admitted: admitted)
  }

  public static func compareAndReplaceHistory(expected: Data, contents: String?) throws -> Bool {
    let name = "history.json"
    guard SafeLaunchDocuments.mayWrite(name, safeMode: safeMode),
      SafeLaunchDocuments.mayRemove(name, safeMode: safeMode) else { return false }
    return try writes.compareAndReplace(DocumentPaths.documentURL(name), expected: expected, contents: contents, admitted: { true })
  }

  public static func compareAndWriteHistoryImportReceipt(_ name: String, expected: Data?, contents: String) throws -> Bool {
    guard name.range(of: #"^history-import-[0-9a-f]{64}-[0-9a-f]{64}\.json$"#, options: .regularExpression) != nil else { return false }
    return try writes.compareAndWrite(DocumentPaths.documentURL(name), expected: expected, contents: contents, admitted: { true })
  }

  public static func remove(_ name: String) throws {
    guard SafeLaunchDocuments.mayRemove(name, safeMode: safeMode) else {
      throw NSError(domain: "SolaraSafeMode", code: 1, userInfo: [NSLocalizedDescriptionKey: "Automatic document removal is disabled in safe mode: \(name)"])
    }
    writes.remove(try DocumentPaths.documentURL(name))
  }

  @discardableResult
  public static func flush() -> Bool {
    writes.flush()
  }
}

@MainActor
public enum ShellLaunch {
  private static let owner = NSObject()
  private static var installed = false
  private static var observers: [(NotificationCenter, NSObjectProtocol)] = []
  private static var flagsMonitor: Any?

  public static func install() {
    guard !installed else { return }
    installed = true
    _ = installTextFieldSelectAll
    _ = installInputSourceKeys
    _ = installWindowMoveFallback
    MenuTarget.shared.handler = { command, arg, windowId in
      if command == "closeTab", WindowManager.shared.closeForeignKeyWindow() { return }
      if let generation = FocusHandoff.shared.takeBegun() {
        FocusHandoff.shared.cancel(generation, restoringSource: true)
      }
    }
    FocusHandoff.shared.install()
    NSApp.mainMenu = MainMenu.build()
    MainMenu.refresh()
    MainMenu.watchBackTab()
    let center = NotificationCenter.default
    observers.append((center, center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
      WindowManager.shared.becameActive()
    }))
    observeForSidebar()
    TabNumberHintMonitor.shared.start(owner: ObjectIdentifier(owner))
  }

  private static func observeForSidebar() {
    let quiet = { NSApp.modalWindow == nil && !NSApp.windows.contains { $0.attachedSheet != nil || $0.isSheet && $0.isVisible } }
    let workspace = NotificationCenter.default
    observers.append((workspace, workspace.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
      if quiet() {
        _ = NativeMenuCommands.switcherRelease?()
      }
    }))
    SwitcherHold.onRelease = { _ = NativeMenuCommands.switcherRelease?() }
    flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
      if SwitcherHold.released(by: event.modifierFlags) { SwitcherHold.onRelease?() }
      return event
    }
  }
}

enum ShellMenuBuilder {
  static func contextMenu(_ items: [[String: Any]], target: MenuChoice) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let modifierNames: [String: NSEvent.ModifierFlags] = [
      "command": .command, "shift": .shift, "option": .option, "control": .control,
    ]
    for item in items {
      if item["separator"] as? Bool == true {
        menu.addItem(.separator())
        continue
      }
      let entry = NSMenuItem(title: item["title"] as? String ?? "", action: nil, keyEquivalent: item["key"] as? String ?? "")
      if let mods = item["modifiers"] as? [String] {
        entry.keyEquivalentModifierMask = NSEvent.ModifierFlags(mods.compactMap { modifierNames[$0] })
      }
      if let children = item["children"] as? [[String: Any]] {
        entry.submenu = contextMenu(children, target: target)
      } else if item["share"] as? Bool == true {
        let id = item["id"] as? String ?? ""
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        SharePicker.menuItems(target: target, action: #selector(MenuChoice.choose(_:)), choice: { "\(id):via:\($0)" })
          .forEach(submenu.addItem)
        entry.submenu = submenu
      } else {
        entry.action = #selector(MenuChoice.choose(_:))
        entry.target = target
        entry.representedObject = item["id"]
      }
      entry.isAlternate = item["alternate"] as? Bool == true
      entry.isEnabled = item["enabled"] as? Bool ?? true
      entry.state = item["checked"] as? Bool == true ? .on : .off
      if let symbol = item["symbol"] as? String {
        entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      } else if let hex = item["swatch"] as? String, let light = NSColor(hex: hex) {
        let dark = (item["swatchDark"] as? String).flatMap { NSColor(hex: $0) } ?? light
        entry.image = light.alphaComponent == 0
          ? emptySwatch() : swatch(NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
        if #available(macOS 27.0, *) { entry.preferredImageVisibility = .visible }
      }
      menu.addItem(entry)
    }
    return menu
  }

  static func swatch(_ color: NSColor) -> NSImage {
    NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
      color.setFill()
      NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
      NSColor.black.withAlphaComponent(0.15).setStroke()
      NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
      return true
    }
  }

  static func emptySwatch() -> NSImage {
    NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
      NSColor.tertiaryLabelColor.setStroke()
      NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
      return true
    }
  }
}

#if DEBUG
@MainActor
public enum ContextMenuProbe {
  public static func groupMenu(choice: String?, delay: Double?) -> [String: Any] {
    ShellContextMenuTest.input(delay == nil ? "read" : "arm", choice: choice, delayMs: delay ?? 0)
  }

  public static func capture(choice: String?, open: () -> Bool) -> [String: Any]? {
    guard ShellContextMenuTest.input("arm", choice: choice)["error"] == nil else { return nil }
    defer { _ = ShellContextMenuTest.input("clear", choice: nil) }
    guard open() else { return nil }
    let result = ShellContextMenuTest.input("read", choice: nil)
    return result["items"] == nil ? nil : result
  }
}

@MainActor
enum ShellContextMenuTest {
  private static var armedUntil: Date?
  private static var choice: String?
  private static var snapshot: [String: Any] = [:]
  private static var delayMs: Double = 0

  private static var allowed: Bool {
    let env = ProcessInfo.processInfo.environment
    guard env["SOLARA_BACKGROUND"] == "1", let data = env["SOLARA_DATA_DIR"], !data.isEmpty else { return false }
    return (data as NSString).isAbsolutePath && ACIsolatedDataDirectory() != nil
  }

  static var armed: Bool { allowed && armedUntil != nil }

  static func takeDelay() -> Double {
    defer { delayMs = 0 }
    return allowed ? min(max(delayMs, 0), 3000) : 0
  }

  static func input(_ action: String, choice: String?, delayMs: Double = 0) -> [String: Any] {
    guard allowed else { return ["error": "hidden isolated instances only"] }
    switch action {
    case "arm":
      armedUntil = Date().addingTimeInterval(5)
      self.choice = choice
      self.delayMs = delayMs
      snapshot = [:]
    case "clear":
      armedUntil = nil
      self.choice = nil
      self.delayMs = 0
      snapshot = [:]
    case "read": break
    default: return ["error": "unknown action"]
    }
    return snapshot
  }

  static func consume(_ menu: NSMenu) -> Bool {
    guard allowed, let deadline = armedUntil else { return false }
    armedUntil = nil
    let requested = choice
    choice = nil
    snapshot = ["items": rows(menu), "choice": requested as Any? ?? NSNull(), "accepted": requested == nil]
    guard deadline > Date() else {
      snapshot["accepted"] = false
      snapshot["error"] = "menu arm expired"
      return true
    }
    guard let requested else { return true }
    if let (owner, index) = find(requested, in: menu) {
      owner.performActionForItem(at: index)
      snapshot["accepted"] = true
    }
    return true
  }

  private static func rows(_ menu: NSMenu) -> [[String: Any]] {
    menu.items.map { item in
      if item.isSeparatorItem { return ["separator": true] }
      var row: [String: Any] = ["title": item.title, "id": item.representedObject as Any? ?? NSNull(),
        "enabled": item.isEnabled, "checked": item.state == .on, "image": item.image != nil]
      if let submenu = item.submenu { row["children"] = rows(submenu) }
      return row
    }
  }

  private static func find(_ choice: String, in menu: NSMenu) -> (NSMenu, Int)? {
    for (index, item) in menu.items.enumerated() where item.isEnabled && !item.isSeparatorItem {
      if let submenu = item.submenu, let found = find(choice, in: submenu) { return found }
      if item.submenu == nil, item.representedObject as? String == choice { return (menu, index) }
    }
    return nil
  }
}
#endif

@MainActor
public enum ShellMenus {
  public static var extensionCatalog: (() -> [[String: Any]])?
  public static func refreshExtensions() { MainMenu.refresh() }

  public static func setUndoReopensClosedTab(_ enabled: Bool) {
    guard MenuState.current.undoReopensClosedTab != enabled else { return }
    MenuState.current.undoReopensClosedTab = enabled
    MainMenu.refresh()
  }

  public static func setShortcutSettings(overrides: [(String, [String])], precedence: [(String, String)]) {
    MainMenu.setShortcutSettings(overrides: overrides, precedence: precedence)
  }

  public static var shortcutHints: [[String]] { MainMenu.shortcutHints }

  public static func menuShortcuts() -> [[String: Any]] { MainMenu.shortcutList() }

  @MainActor public static func setRecentlyClosed(entries: [(id: String, title: String)], groups: [(id: String, title: String)]) {
    MainMenu.setRecentlyClosed(entries: entries, groups: groups)
  }

  public static func setWorkspaceDestinations(profiles: [(id: String, title: String, current: Bool)], windows: [(id: String, title: String)]) {
    MainMenu.setWorkspaceDestinations(profiles: profiles, windows: windows)
  }

  public static func setBookmarkMenuSource(_ read: @escaping @MainActor () -> NativeBookmarkMenu) {
    MainMenu.bookmarkMenuSource = { MainActor.assumeIsolated { read() } }
    refreshBookmarkMenus()
  }

  public static func refreshBookmarkMenus() { MainMenu.refreshBookmarkMenus() }

  static var emit: ((String, [String: Any]) -> Void)?

  public static func choose(_ items: [[String: Any]], then chosen: @escaping @MainActor (String?) -> Void) {
    let target = MenuChoice()
    let menu = ShellMenuBuilder.contextMenu(items, target: target)
    #if DEBUG
    let delay = ShellContextMenuTest.takeDelay()
    if delay > 0, ShellContextMenuTest.armed {
      shown(menu, true)
      DispatchQueue.main.asyncAfter(deadline: .now() + delay / 1000) {
        MainActor.assumeIsolated {
          _ = ShellContextMenuTest.consume(menu)
          shown(menu, false)
          chosen(target.chosen)
        }
      }
      return
    }
    if ShellContextMenuTest.consume(menu) { return chosen(target.chosen) }
    #endif
    emit?("onAppEvent", ["type": "nativeMenu", "open": true])
    menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        emit?("onAppEvent", ["type": "nativeMenu", "open": false])
        chosen(target.chosen)
      }
    }
  }

  #if DEBUG
  private static func shown(_ menu: NSMenu, _ open: Bool) {
    NotificationCenter.default.post(name: open ? NSMenu.didBeginTrackingNotification : NSMenu.didEndTrackingNotification, object: menu)
    emit?("onAppEvent", ["type": "nativeMenu", "open": open])
  }
  #endif
}

final class MenuChoice: NSObject {
  var chosen: String?
  @objc func choose(_ sender: NSMenuItem) { chosen = sender.representedObject as? String }
}

public enum ShellApp {
  private static let generation = Mutex(0)
  public static var quitGeneration: Int { generation.withLock { $0 } }
  static func setQuitGeneration(_ value: Int) { generation.withLock { $0 = value } }

  public enum QuitSaveOutcome { case saved, unavailable, failed }

  @MainActor public static var saveForQuit: (() async -> QuitSaveOutcome)?
  @MainActor public static var setQuitSessionShadowSuppressed: ((Bool) -> Void)?
  @MainActor public static var resumeAfterQuitCancellation: (() -> Void)?
  private static let quitCancellation = NotificationCenter.default.addObserver(
    forName: Notification.Name("SolaraCoreQuitCancelled"), object: nil, queue: .main
  ) { _ in WindowManager.shared.terminationWasCancelled() }

  public static func shouldTerminate() -> NSApplication.TerminateReply {
    _ = quitCancellation
    let reply = WindowManager.shared.shouldTerminate()
    if reply != .terminateCancel { NotificationCenter.default.post(name: Notification.Name("SolaraWillQuit"), object: nil) }
    return reply
  }
  public static func reopen(hasVisibleWindows: Bool) -> Bool {
    if WindowManager.shared.restoreRetainedWindow() { return true }
    if !hasVisibleWindows { WindowManager.shared.reopen() }
    return true
  }
  public static func dockMenu() -> NSMenu { MainMenu.dockMenu() }
}

enum ServerWindowDrag {
  private static let regions = NSHashTable<NSView>.weakObjects()
  private static let opaqueRectSelector = NSSelectorFromString("_opaqueRectForWindowMoveWhenInTitlebar")
  private static let refreshSelector = NSSelectorFromString("_updateDragRegionForHiddenStateChange")
  private static let enabled = ["1", "all"].contains(ProcessInfo.processInfo.environment["SOLARA_SERVER_WINDOW_DRAG"] ?? "")

  private static let refreshEvery: CFTimeInterval = 0.1
  private static var targets: [ObjectIdentifier: (blocking: [ObjectIdentifier: Bool], open: [NSRect])] = [:]
  private static var refreshedAt: [ObjectIdentifier: CFTimeInterval] = [:]
  private static let watchers = NSMapTable<NSWindow, PointerWatcher>.weakToStrongObjects()

  private static let lastWindow = NSMapTable<NSView, NSWindow>.weakToWeakObjects()

  static func track(_ region: NSView, bridge: AnyObject? = nil) {
    guard enabled, capable else { return }
    if let old = lastWindow.object(forKey: region), old !== region.window { refresh(old) }
    if let window = region.window {
      regions.add(region)
      lastWindow.setObject(window, forKey: region)
      watch(window)
      refresh(window)
    } else {
      regions.remove(region)
      lastWindow.removeObject(forKey: region)
    }
  }

  static func refresh(_ view: NSView) {
    if let window = view.window { refresh(window) }
  }

  static func refresh(_ window: NSWindow) {
    guard enabled, capable, let content = window.contentView else { return }
    targets[ObjectIdentifier(window)] = nil
    refreshedAt[ObjectIdentifier(window)] = CACurrentMediaTime()
    content.perform(refreshSelector)
  }

  private static func watch(_ window: NSWindow) {
    guard watchers.object(forKey: window) == nil, let frame = window.contentView?.superview else { return }
    watchers.setObject(PointerWatcher(frame), forKey: window)
    let key = ObjectIdentifier(window)
    var closing: NSObjectProtocol?
    closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
      targets[key] = nil
      refreshedAt[key] = nil
      pending[key]?.cancel()
      pending[key] = nil
      if let closing { NotificationCenter.default.removeObserver(closing) }
    }
  }

  static func pointerMoved(in window: NSWindow, at point: NSPoint) {
    guard point.y >= window.frame.height - band(window) else { return }
    scheduleRefresh(window)
    let now = CACurrentMediaTime()
    if let last = refreshedAt[ObjectIdentifier(window)], now - last < refreshEvery { return }
    refresh(window)
  }

  private static var pending: [ObjectIdentifier: DispatchWorkItem] = [:]

  static func scheduleRefresh(_ window: NSWindow) {
    let key = ObjectIdentifier(window)
    pending[key]?.cancel()
    let work = DispatchWorkItem { [weak window] in
      pending[key] = nil
      if let window { refresh(window) }
    }
    pending[key] = work
    DispatchQueue.main.asyncAfter(deadline: .now() + refreshEvery, execute: work)
  }

  static func scheduleRefreshAll() {
    var seen = Set<ObjectIdentifier>()
    for region in regions.allObjects {
      guard let window = region.window, seen.insert(ObjectIdentifier(window)).inserted else { continue }
      scheduleRefresh(window)
    }
  }

  static func band(_ window: NSWindow) -> CGFloat {
    max(0, window.frame.height - window.contentLayoutRect.height)
  }

  private static func openRects(_ window: NSWindow) -> [NSRect] {
    let height = window.frame.height
    let strip = NSRect(x: 0, y: height - band(window), width: window.frame.width, height: band(window))
    return regions.allObjects.filter { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }
      .map { windowRect($0).intersection(strip) }
      .filter { !$0.isEmpty }
  }

  private static func topLayer(_ window: NSWindow?) -> CALayer? { window?.contentView?.superview?.layer }

  static func windowRect(_ view: NSView) -> NSRect {
    if let layer = view.layer, let top = topLayer(view.window) { return layer.convert(layer.bounds, to: top) }
    return view.convert(view.bounds, to: nil)
  }

  private static func transformed(_ view: NSView) -> Bool {
    guard let layer = view.layer else { return false }
    return !CATransform3DIsIdentity(layer.transform) || !layer.affineTransform().isIdentity
  }

  private static func zOrdered(_ view: NSView) -> [NSView] {
    return view.subviews
  }

  private enum Layer { case region, beneath, above, inert }

  private static func classify(_ window: NSWindow) -> (blocking: [ObjectIdentifier: Bool], open: [NSRect]) {
    let key = ObjectIdentifier(window)
    if let cached = targets[key] { return cached }
    let open = openRects(window)
    var blocking: [ObjectIdentifier: Bool] = [:]
    func pointerEvents(_ view: NSView) -> Int { 0 }
    var moving = false
    func visit(_ view: NSView, _ layer: Layer) {
      let frame = windowRect(view)
      guard !moving, !view.isHidden, open.contains(where: { $0.intersects(frame) }) else { return }
      if transformed(view) {
        moving = true
        return
      }
      var children = layer
      switch leadsToRegion(view) ? .region : layer {
      case .region:
        blocking[ObjectIdentifier(view)] = false
        var passed = false
        for child in zOrdered(view) {
          if leadsToRegion(child) {
            passed = true
            visit(child, .region)
          } else {
            visit(child, passed ? .above : .beneath)
          }
        }
        return
      case .beneath, .inert:
        blocking[ObjectIdentifier(view)] = false
      case .above:
        if pointerEvents(view) == 1 {
          blocking[ObjectIdentifier(view)] = false
          children = .inert
        } else if takesPresses(view, in: frame, open) {
          blocking[ObjectIdentifier(view)] = view.alphaValue > 0
          return
        } else {
          blocking[ObjectIdentifier(view)] = false
        }
      }
      for child in zOrdered(view) { visit(child, children) }
    }
    if let root = embeddedRoot(window), leadsToRegion(root) { visit(root, .region) }
    if moving {
      targets[key] = ([:], [])
      return ([:], [])
    }
    targets[key] = (blocking, open)
    return (blocking, open)
  }

  private static func takesPresses(_ view: NSView, in frame: NSRect, _ open: [NSRect]) -> Bool {
    guard let parent = view.superview else { return true }
    for rect in open {
      let area = rect.intersection(frame)
      if area.isEmpty { continue }
      for i in 0..<5 {
        for j in 0..<3 {
          let point = NSPoint(x: area.minX + area.width * (CGFloat(i) + 0.5) / 5, y: area.minY + area.height * (CGFloat(j) + 0.5) / 3)
          let local = parent.layer.flatMap { layer in topLayer(view.window).map { layer.convert(point, from: $0) } } ?? parent.convert(point, from: nil)
          if view.hitTest(local) === view { return true }
        }
      }
    }
    return false
  }

  static func blocks(_ view: NSView) -> Bool {
    guard let window = view.window else { return true }
    return classify(window).blocking[ObjectIdentifier(view)] ?? true
  }

  static func leadsToRegion(_ view: NSView) -> Bool {
    regions.allObjects.contains { $0 === view || $0.isDescendant(of: view) }
  }

  private static let embeddedSelector = NSSelectorFromString("solaraEmbeddedSubview")

  static func embeddedRoot(_ window: NSWindow?) -> NSView? {
    guard let content = window?.contentView, content.responds(to: embeddedSelector) else { return nil }
    return content.perform(embeddedSelector)?.takeUnretainedValue() as? NSView
  }

  static func hostsRoot(_ view: NSView) -> Bool {
    embeddedRoot(view.window) != nil && view === view.window?.contentView
  }

  static func inRoot(_ view: NSView) -> Bool {
    guard let root = embeddedRoot(view.window) else { return false }
    return view === root || view.isDescendant(of: root)
  }

  #if DEBUG
  static func blockedRects(_ window: NSWindow) -> [[Double]] {
    typealias Region = @convention(c) (AnyObject, Selector, NSRect) -> OpaquePointer?
    typealias Enumerate = @convention(c) (OpaquePointer) -> OpaquePointer?
    typealias Next = @convention(c) (OpaquePointer) -> UnsafePointer<CGRect>?
    let sel = NSSelectorFromString("_regionForOpaqueViewsBlockingDraggableFrame:")
    targets[ObjectIdentifier(window)] = nil
    guard window.responds(to: sel), let frame = window.contentView?.superview,
          let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
          let enumerate = dlsym(sky, "CGSRegionEnumerator"), let next = dlsym(sky, "CGSNextRect"),
          let region = unsafeBitCast(window.method(for: sel), to: Region.self)(window, sel, frame.bounds),
          let rects = unsafeBitCast(enumerate, to: Enumerate.self)(region)
    else { return [] }
    var out: [[Double]] = []
    while let r = unsafeBitCast(next, to: Next.self)(rects) {
      out.append([r.pointee.minX, frame.bounds.height - r.pointee.maxY, r.pointee.width, r.pointee.height])
    }
    return out
  }
  #endif

  private static let capable = false
}

final class PointerWatcher: NSObject {
  private weak var view: NSView?
  private var area: NSTrackingArea?

  init(_ view: NSView) {
    self.view = view
    super.init()
    let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
    view.addTrackingArea(area)
    self.area = area
  }

  deinit {
    if let area { view?.removeTrackingArea(area) }
  }

  @objc(mouseMoved:) func mouseMoved(with event: NSEvent) {
    guard let window = event.window else { return }
    ServerWindowDrag.pointerMoved(in: window, at: event.locationInWindow)
  }

  @objc(mouseEntered:) func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
  @objc(mouseExited:) func mouseExited(with event: NSEvent) {}
}

@MainActor
public enum OutsidePressPolicy {
  public static var deferPress: ((NSView, NSEvent, @escaping () -> Void) -> Bool)?

  public static func targetsWindowDrag(_ target: NSView) -> Bool {
    return false
  }
}

@MainActor
public enum WindowMagnify {
  #if DEBUG && SOLARA_PROBES
  public static func simulate(_ window: NSWindow, x: Double, y: Double, scale: Double, cancel: Bool) -> [Bool] {
    guard let content = window.contentView else { return [] }
    let location = content.convert(NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y), to: nil)
    let phases: [NSEvent.Phase] = [.began, .changed, cancel ? .cancelled : .ended]
    return phases.map { route(window: window, location: location, phase: $0, magnification: $0 == .changed ? scale : 0) }
  }
  #endif

  public typealias Target = (NSEvent.Phase, CGFloat) -> Void
  public static var nativeTarget: ((NSWindow, NSView) -> Target?)?
  private static var target: Target?
  private static var total: CGFloat = 0

  public static func install() { _ = monitor }

  fileprivate static func phaseName(_ phase: NSEvent.Phase) -> String {
    if phase.contains(.ended) { return "ended" }
    if phase.contains(.cancelled) { return "cancelled" }
    return phase.contains(.began) ? "began" : "changed"
  }

  fileprivate static func route(window: NSWindow?, location: NSPoint, phase: NSEvent.Phase, magnification: Double) -> Bool {
    if phase.contains(.began) {
      target = nil
      total = 0
      if let window, let hit = window.contentView?.superview?.hitTest(location) {
        target = nativeTarget?(window, hit)
      }
    }
    guard let target else { return false }
    total += CGFloat(magnification)
    if phase.contains(.ended) || phase.contains(.cancelled) { self.target = nil }
    target(phase, total)
    return true
  }

  private static let monitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify]) { event in
    MainActor.assumeIsolated {
      route(window: event.window, location: event.locationInWindow, phase: event.phase, magnification: Double(event.magnification)) ? nil : event
    }
  }
}

extension NSColor {
  convenience init?(hex: String) {
    var s = hex.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
    let rgba = s.count == 6 ? (v << 8) | 0xFF : v
    self.init(
      srgbRed: CGFloat((rgba >> 24) & 0xFF) / 255, green: CGFloat((rgba >> 16) & 0xFF) / 255,
      blue: CGFloat((rgba >> 8) & 0xFF) / 255, alpha: CGFloat(rgba & 0xFF) / 255)
  }
}

let installTextFieldSelectAll: Void = {
  let block: @convention(block) (NSTextField, Any?) -> Void = { field, sender in
    if let editor = field.currentEditor() { editor.selectAll(sender) } else { field.selectText(sender) }
  }
  class_addMethod(NSTextField.self, #selector(NSText.selectAll(_:)), imp_implementationWithBlock(block), "v@:@")
}()

let installInputSourceKeys: Void = {
  let processKeyBindings = NSSelectorFromString("processInputKeyBindings:")
  let keyDown = #selector(NSResponder.keyDown(with:))
  guard NSTextInputContext.responds(to: processKeyBindings), let method = class_getInstanceMethod(NSTextView.self, keyDown) else { return }
  typealias KeyDown = @convention(c) (NSTextView, Selector, NSEvent) -> Void
  typealias ProcessKeyBindings = @convention(c) (AnyClass, Selector, NSEvent) -> ObjCBool
  let original = unsafeBitCast(method_getImplementation(method), to: KeyDown.self)
  let process = unsafeBitCast(NSTextInputContext.method(for: processKeyBindings), to: ProcessKeyBindings.self)
  let inputSourceKeys: Set<UInt16> = [UInt16(kVK_JIS_Eisu), UInt16(kVK_JIS_Kana)]
  let block: @convention(block) (NSTextView, NSEvent) -> Void = { view, event in
    if inputSourceKeys.contains(event.keyCode) {
      _ = process(NSTextInputContext.self, processKeyBindings, event)
    } else {
      original(view, keyDown, event)
    }
  }
  let imp = imp_implementationWithBlock(block)
  if !class_addMethod(NSTextView.self, keyDown, imp, method_getTypeEncoding(method)) { method_setImplementation(method, imp) }
}()

let installWindowMoveFallback: Void = {
  guard WindowMove.replacesNativeDrag else { return }
  let selector = #selector(NSWindow.performDrag(with:))
  guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
  typealias PerformDrag = @convention(c) (NSWindow, Selector, NSEvent) -> Void
  let original = unsafeBitCast(method_getImplementation(method), to: PerformDrag.self)
  let block: @convention(block) (NSWindow, NSEvent) -> Void = { window, event in
    if !WindowMove.follow(window, from: event) { original(window, selector, event) }
  }
  method_setImplementation(method, imp_implementationWithBlock(block))
}()

enum WindowMove {
  static let replacesNativeDrag = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 0))
  private static var following = false
  private static let staleAfter: TimeInterval = 0.012

  static func follow(_ window: NSWindow, from event: NSEvent) -> Bool {
    guard !following, event.type == .leftMouseDown, event.clickCount < 2,
          window.isMovable, !window.styleMask.contains(.fullScreen), window.isVisible
    else { return false }
    following = true
    defer { following = false }
    let start = screenPoint(event)
    let origin = window.frame.origin
    var wasActive = NSApp.isActive
    func move(to event: NSEvent) {
      let target = place(window, origin, start, screenPoint(event))
      guard !near(window.frame.origin, target) else { return }
      window.setFrameOrigin(target)
    }
    while window.isVisible {
      if NSApp.isActive { wasActive = true } else if wasActive { return true }
      guard var next = nextGestureEvent() else {
        if NSEvent.pressedMouseButtons & 1 == 0 { return true }
        continue
      }
      var latest: NSEvent?
      while next.type == .leftMouseDragged, next.windowNumber == window.windowNumber {
        latest = next
        guard ProcessInfo.processInfo.systemUptime - next.timestamp > staleAfter,
              let queued = NSApp.nextEvent(matching: gestureEvents, until: .distantPast, inMode: .eventTracking, dequeue: true)
        else { break }
        next = queued
      }
      if next.type == .leftMouseUp, next.windowNumber == window.windowNumber { latest = next }
      if let latest { move(to: latest) }
      if next.type != .leftMouseDragged || next.windowNumber != window.windowNumber {
        NSApp.postEvent(next, atStart: true)
        return true
      }
    }
    return true
  }

  private static let gestureEvents: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]

  private static func nextGestureEvent() -> NSEvent? {
    let pressed = NSEvent.pressedMouseButtons & 1 != 0
    return NSApp.nextEvent(matching: gestureEvents, until: pressed ? Date(timeIntervalSinceNow: 0.1) : .distantPast, inMode: .eventTracking, dequeue: true)
  }

  private static func place(_ window: NSWindow, _ origin: NSPoint, _ start: NSPoint, _ pointer: NSPoint) -> NSPoint {
    let target = NSRect(origin: NSPoint(x: origin.x + pointer.x - start.x, y: origin.y + pointer.y - start.y), size: window.frame.size)
    guard let screen = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) }) ?? window.screen else { return NSPoint(x: target.minX.rounded(), y: target.minY.rounded()) }
    let constrained = window.constrainFrameRect(target, to: screen)
    return NSPoint(x: constrained.minX.rounded(), y: (constrained.maxY - target.height).rounded())
  }

  private static func screenPoint(_ event: NSEvent) -> NSPoint {
    guard let location = event.cgEvent?.location, let primary = NSScreen.screens.first else { return NSEvent.mouseLocation }
    return NSPoint(x: location.x, y: primary.frame.maxY - location.y)
  }

  private static func near(_ a: NSPoint, _ b: NSPoint) -> Bool { abs(a.x - b.x) < 0.5 && abs(a.y - b.y) < 0.5 }
}

final class SwitcherPointer {
  private let lock = NSLock()
  private var origin: NSPoint?
  private var hasMoved = false

  func start(_ point: NSPoint?) {
    lock.lock()
    origin = point
    hasMoved = false
    lock.unlock()
  }

  func moved(to point: NSPoint) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let origin else { return true }
    if hypot(point.x - origin.x, point.y - origin.y) >= 1 { hasMoved = true }
    return hasMoved
  }
}

final class SavedKeyResponders {
  static let shared = SavedKeyResponders()

  private final class Saved {
    weak var window: NSWindow?
    weak var responder: NSView?
    let selection: NSRange?
    init(window: NSWindow, responder: NSView, selection: NSRange?) {
      self.window = window
      self.responder = responder
      self.selection = selection
    }
  }

  private var saved: [Int: Saved] = [:]
  private var next = 0

  func save(_ window: NSWindow?) -> Int {
    saved = saved.filter { $0.value.window != nil && $0.value.responder != nil }
    guard let window, let responder = Self.owner(of: window.firstResponder) else { return 0 }
    let editor = window.firstResponder as? NSTextView
    next += 1
    saved[next] = Saved(window: window, responder: responder, selection: editor?.isFieldEditor == true ? editor?.selectedRange() : nil)
    return next
  }

  func restore(_ token: Int) -> Bool {
    guard let entry = saved.removeValue(forKey: token), let window = entry.window, let view = entry.responder,
      view.window === window, !view.isHiddenOrHasHiddenAncestor, view.acceptsFirstResponder
    else { return false }
    guard window.makeFirstResponder(view) else { return false }
    if let selection = entry.selection, let editor = (view as? NSTextField)?.currentEditor() as? NSTextView,
      NSMaxRange(selection) <= (editor.string as NSString).length
    {
      editor.setSelectedRange(selection)
    }
    return true
  }

  func discard(_ token: Int) {
    saved.removeValue(forKey: token)
  }

  private static func owner(of responder: NSResponder?) -> NSView? {
    if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView { return field }
    return responder as? NSView
  }
}

@MainActor
public enum ShellDragEscape {
  public static var swallows: ((NSEvent, () -> Void) -> Bool)?
}
