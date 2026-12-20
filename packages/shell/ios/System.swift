import AppKit
import UniformTypeIdentifiers
import ServiceManagement

public enum SystemServices {
  public static let isolated: Bool = {
    let env = ProcessInfo.processInfo.environment
    return env["SOLARA_BACKGROUND"] == "1" || env["SOLARA_DATA_DIR"] != nil
  }()

  public static func isDefaultBrowser() -> Bool {
    guard let probe = URL(string: "https://example.com"),
          let handler = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return false }
    return handler.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
  }

  public static func setAsDefaultBrowser(_ done: @escaping (Bool) -> Void) {
    if isolated {
      NSLog("SolaraSystem: isolated instance, not setting the default browser")
      return done(false)
    }
    let app = Bundle.main.bundleURL
    NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "http") { error in
      guard error == nil else { return DispatchQueue.main.async { done(false) } }
      NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "https") { _ in
        DispatchQueue.main.async { done(isDefaultBrowser()) }
      }
    }
  }

  public static func launchAtLoginStatus() -> String {
    switch SMAppService.mainApp.status {
    case .enabled: return "enabled"
    case .requiresApproval: return "requiresApproval"
    case .notFound: return "notFound"
    default: return "notRegistered"
    }
  }

  public static func setLaunchAtLogin(_ enabled: Bool) throws {
    if isolated {
      NSLog("SolaraSystem: isolated instance, not changing launch at login")
      return
    }
    if enabled {
      try SMAppService.mainApp.register()
    } else {
      try SMAppService.mainApp.unregister()
    }
  }

  public static var appIconChoices: [(id: String, name: String)] { AppIcons.variants.map { ($0.id, $0.name) } }

  public static func appIconPreview(_ id: String, size: CGFloat) -> NSImage? { AppIcons.image(id, size: size * 2) }

  public static var currentAppIcon: String { AppIcons.current }

  public static func setAppIcon(_ id: String) { AppIcons.set(id, shared: !isolated) }

  public static var isInDock: Bool { DockTile.isInDock }

  @discardableResult
  public static func addToDock() -> Bool { DockTile.add(isolated: isolated) }

  public static func playIntroMusic(cues: [String: Double], muted: Bool) { IntroMusic.shared.play(cues: cues, muted: muted) }

  public static func setIntroMusicMuted(_ muted: Bool) { IntroMusic.shared.setMuted(muted) }

  public static func stopIntroMusic(fade: Double) { IntroMusic.shared.stop(fade: fade) }
}

extension SystemServices {
  public static func setThinScrollBars(_ enabled: Bool) { ThinScrollBars.set(enabled) }
}

enum ThinScrollBars {
  private static var thin = false
  private static var installed = false
  private static let selector = #selector(getter: NSScroller.preferredScrollerStyle)

  static func set(_ on: Bool) {
    guard on != thin else { return }
    if on { install() }
    guard installed else { return }
    thin = on
    NotificationCenter.default.post(name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
  }

  private static func install() {
    guard !installed, let method = class_getClassMethod(NSScroller.self, selector) else { return }
    typealias Preferred = @convention(c) (AnyClass, Selector) -> Int
    let system = unsafeBitCast(method_getImplementation(method), to: Preferred.self)
    let preferred: @convention(block) (AnyClass) -> Int = { scroller in
      thin ? NSScroller.Style.overlay.rawValue : system(scroller, selector)
    }
    method_setImplementation(method, imp_implementationWithBlock(preferred))
    installed = true
  }
}

@MainActor
public enum ShellHaptics {
  #if SOLARA_PROBES
  static var performed = 0
  static var suppressed = 0
  #endif

  public static func tick() {
    alignment()
    HapticLog.note("alignment")
  }

  static func alignment() {
    if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" {
      #if SOLARA_PROBES
      suppressed += 1
      #endif
      return
    }
    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    #if SOLARA_PROBES
    performed += 1
    #endif
  }
}

#if SOLARA_PROBES
@MainActor
public enum ShellHapticRead {
  public static var snapshot: [String: Any] { ["performed": ShellHaptics.performed, "suppressed": ShellHaptics.suppressed] }
}
#endif

enum HapticLog {
  private static let path: String? = {
    let env = ProcessInfo.processInfo.environment
    guard env["SOLARA_BACKGROUND"] == "1", let dir = env["SOLARA_DATA_DIR"] else { return nil }
    return (dir as NSString).appendingPathComponent("haptics.log")
  }()

  private static let queue = DispatchQueue(label: "solara.haptic-log", qos: .utility)
  private static let maxBytes: UInt64 = 64 * 1024

  static func note(_ pattern: String) {
    guard let path else { return }
    let line = "\(Date()) \(pattern)\n"
    queue.async {
      guard let data = line.data(using: .utf8) else { return }
      guard let file = FileHandle(forWritingAtPath: path) else {
        FileManager.default.createFile(atPath: path, contents: data)
        return
      }
      defer { file.closeFile() }
      if file.seekToEndOfFile() < maxBytes { file.write(data) }
    }
  }
}

@MainActor public protocol DevDropDestination: AnyObject {}

public enum WindowTitlebar {
  @MainActor public static func doubleClick(_ window: NSWindow, _ modifiers: NSEvent.ModifierFlags) {
    let sel = NSSelectorFromString("_handlePossibleDoubleClickWithModifiers:")
    if let frame = window.contentView?.superview, let method = class_getInstanceMethod(type(of: frame), sel),
       method_getNumberOfArguments(method) == 3, returnType(method) == "v" {
      typealias Handle = @convention(c) (AnyObject, Selector, UInt) -> Void
      unsafeBitCast(method_getImplementation(method), to: Handle.self)(frame, sel, modifiers.rawValue)
      return
    }
    let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain) ?? [:]
    let fill = NSSelectorFromString("_zoomFill:")
    switch global["AppleActionOnDoubleClick"] as? String {
    case "Minimize": window.performMiniaturize(nil)
    case "None": break
    case "Fill" where window.responds(to: fill): window.perform(fill, with: nil)
    case nil where (global["AppleMiniaturizeOnDoubleClick"] as? Bool) == true: window.performMiniaturize(nil)
    default: window.performZoom(nil)
    }
  }

  static func returnType(_ method: Method) -> String {
    let type = method_copyReturnType(method)
    defer { free(type) }
    return String(cString: type)
  }
}

public enum DroppedLinks {
  static let maxItems = 50
  static let linkFileExtensions: Set<String> = ["webloc", "inetloc", "url"]
  private static let maxLinkFileSize = 64 * 1024

  static func webURL(_ raw: String) -> String? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.count < 8192, let url = URL(string: text), let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
    return url.absoluteString
  }

  static func hostLike(_ raw: String) -> String? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.count < 2048, text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
    if let colon = text.firstIndex(of: ":") {
      let scheme = text[..<colon]
      if !scheme.isEmpty, scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+.-".contains($0) }), !scheme.contains(".") {
        return webURL(text)
      }
    }
    return text.contains(".") ? text : nil
  }

  static func linkTarget(_ file: URL) -> String? {
    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
    guard size <= maxLinkFileSize, let data = try? Data(contentsOf: file) else { return nil }
    if file.pathExtension.lowercased() == "url" {
      let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
      for line in text.components(separatedBy: .newlines) where line.lowercased().hasPrefix("url=") {
        return webURL(String(line.dropFirst(4)))
      }
      return nil
    }
    let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    return (plist?["URL"] as? String).flatMap(webURL)
  }

  static func fileURLs(_ pasteboard: NSPasteboard) -> [URL] {
    (pasteboard.pasteboardItems ?? []).compactMap { item -> URL? in
      guard let raw = item.string(forType: .fileURL), let url = URL(string: raw), url.isFileURL else { return nil }
      let path = ((url as NSURL).filePathURL ?? url).standardizedFileURL
      return path.isFileURL && path.path.hasPrefix("/") ? path : nil
    }
  }

  static func webURLs(_ pasteboard: NSPasteboard) -> [String] {
    (pasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: .URL).flatMap(webURL) }
  }

  public static func items(_ pasteboard: NSPasteboard) -> [[String: String]] {
    let files = fileURLs(pasteboard)
    if !files.isEmpty {
      return Array(files.prefix(maxItems).compactMap { file -> [String: String]? in
        if linkFileExtensions.contains(file.pathExtension.lowercased()) { return linkTarget(file).map { ["kind": "url", "url": $0] } }
        return FileManager.default.fileExists(atPath: file.path) ? ["kind": "file", "url": file.absoluteString] : nil
      })
    }
    let links = webURLs(pasteboard)
    if !links.isEmpty { return links.prefix(maxItems).map { ["kind": "url", "url": $0] } }
    if let text = pasteboard.string(forType: .string), let candidate = hostLike(text) {
      return [webURL(candidate).map { ["kind": "url", "url": $0] } ?? ["kind": "text", "text": candidate]]
    }
    return []
  }

  public static func count(_ pasteboard: NSPasteboard) -> Int {
    items(pasteboard).count
  }
}

@MainActor
public enum SidebarFileDrop {
  public static var handle: ((String, String, CGPoint, Int, [[String: String]]) -> Bool)?
}

enum FileDragState {
  static let background = ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1"
  static var lastFileDrag: [URL] = []
}

#if DEBUG
final class DevDraggingInfo: NSObject, NSDraggingInfo {
  let draggingDestinationWindow: NSWindow?
  let draggingLocation: NSPoint
  let draggingPasteboard: NSPasteboard
  let draggingSequenceNumber: Int
  let draggingSourceOperationMask: NSDragOperation = [.copy, .link, .generic, .move]
  var draggedImageLocation: NSPoint { draggingLocation }
  var draggedImage: NSImage? { nil }
  var draggingSource: Any? { nil }
  var draggingFormation: NSDraggingFormation = .default
  var animatesToDestination = false
  var numberOfValidItemsForDrop = 0
  var springLoadingHighlight: NSSpringLoadingHighlight { .none }

  init(window: NSWindow, location: NSPoint, pasteboard: NSPasteboard, sequence: Int) {
    draggingDestinationWindow = window
    draggingLocation = location
    draggingPasteboard = pasteboard
    draggingSequenceNumber = sequence
  }

  func slideDraggedImage(to screenPoint: NSPoint) {}
  func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                              searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                              using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
  func resetSpringLoading() {}
}

enum DevDragSession {
  private static var pasteboard: NSPasteboard?
  private static weak var target: NSView?
  private static var sequence = 0

  static func act(windowId: String, action: String, x: Double, y: Double, payload: [String: Any]) -> String {
    guard let window = WindowManager.shared.windows[windowId], let content = window.contentView, let frameView = content.superview else { return "no window" }
    if pasteboard == nil || !payload.isEmpty {
      let board = NSPasteboard.withUniqueName()
      board.clearContents()
      var writers: [NSPasteboardWriting] = []
      if payload["fileDrag"] as? Bool == true { writers += FileDragState.lastFileDrag.map { $0 as NSURL } }
      writers += (payload["files"] as? [String] ?? []).map { URL(fileURLWithPath: $0) as NSURL }
      writers += (payload["urls"] as? [String] ?? []).compactMap { NSURL(string: $0) }
      if let text = payload["text"] as? String { writers.append(text as NSString) }
      for raw in payload["publicURLs"] as? [String] ?? [] {
        let item = NSPasteboardItem()
        item.setString(raw, forType: .URL)
        writers.append(item)
      }
      guard !writers.isEmpty else { return "nothing to drag" }
      board.writeObjects(writers)
      pasteboard = board
      sequence += 1
    }
    guard let board = pasteboard else { return "no drag" }
    let local = NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y)
    let location = content.convert(local, to: nil)
    let info = DevDraggingInfo(window: window, location: location, pasteboard: board, sequence: sequence)
    let types = Set(board.types ?? [])
    var under = frameView.hitTest(location)
    while let view = under, Set(view.registeredDraggedTypes).isDisjoint(with: types) { under = view.superview }
    let ours = under.flatMap { $0 is DevDropDestination ? $0 : nil }
    let name = { (view: NSView?) in view.map { NSStringFromClass(type(of: $0)) } ?? "none" }
    func finish() {
      pasteboard = nil
      target = nil
    }
    if action == "cancel" || action == "end" {
      if action == "cancel" { target?.draggingExited(info) }
      target?.draggingEnded(info)
      finish()
      return action == "cancel" ? "cancelled" : "ended"
    }
    var operation: NSDragOperation = []
    if ours !== target {
      target?.draggingExited(info)
      target = ours
      operation = ours?.draggingEntered(info) ?? []
    } else {
      operation = ours?.draggingUpdated(info) ?? []
    }
    guard action == "drop" else { return "\(name(under)) \(operation.rawValue)" }
    defer { finish() }
    guard let view = ours, !operation.isEmpty else {
      ours?.draggingExited(info)
      ours?.draggingEnded(info)
      return "\(name(under)) refused"
    }
    guard view.prepareForDragOperation(info) else { return "\(name(view)) refused prepare" }
    let performed = view.performDragOperation(info)
    view.concludeDragOperation(info)
    view.draggingEnded(info)
    return "\(name(view)) \(performed ? "performed" : "declined")"
  }
}
#endif

#if SOLARA_PROBES
@MainActor
public enum FileDragRead {
  public static var results: [[String: Any]] { FileDragProbe.results }
  public static var urls: [String] { FileDragState.lastFileDrag.prefix(16).map(\.absoluteString) }

  #if DEBUG
  public static func perform(windowId: String, action: String, x: Double, y: Double, payload: [String: Any]) -> String {
    let result = DevDragSession.act(windowId: windowId, action: action, x: x, y: y, payload: payload)
    FileDragProbe.append(windowId: windowId, phase: action, result: result)
    return result
  }
  #endif
}
#endif

#if SOLARA_PROBES
@MainActor
private enum FileDragProbe {
  static var sequence = 0
  static var results: [[String: Any]] = []

  static func append(windowId: String, phase: String, result: String) {
    sequence += 1
    results.append(["sequence": sequence, "windowId": String(windowId.prefix(128)),
      "phase": String(phase.prefix(32)), "result": String(result.prefix(512))])
    if results.count > 128 { results.removeFirst(results.count - 128) }
  }
}
#endif
