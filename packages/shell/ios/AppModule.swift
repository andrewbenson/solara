import AppKit
import MachO

public enum AppArtifact {
  public static let nativeAPI = 159
}

extension Bundle {
  public var productName: String { object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Solara" }
}

@MainActor
public enum AppLaunch {
  private static var installed = false

  public static func install() {
    guard !installed else { return }
    installed = true
    AppIcons.restore()
    DockTile.relabel()
    AppUpdater.shared.start()
  }
}

enum WindowCapture {
  static func snapshot(windowId: String, path: String, transparent: Bool = false) -> Bool {
    guard let view = WindowManager.shared.windows[windowId]?.contentView, let layer = view.layer else { return false }
    let scale = view.window?.backingScaleFactor ?? 2
    let size = view.bounds.size
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: rep) else { return false }
    let cg = context.cgContext
    if !transparent {
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = context
      (view.window?.backgroundColor ?? .windowBackgroundColor).setFill()
      NSRect(origin: .zero, size: CGSize(width: size.width * scale, height: size.height * scale)).fill()
      NSGraphicsContext.restoreGraphicsState()
    }
    cg.scaleBy(x: scale, y: scale)
    if view.isFlipped || layer.isGeometryFlipped {
      cg.translateBy(x: 0, y: size.height)
      cg.scaleBy(x: 1, y: -1)
    }
    layer.render(in: cg)
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: URL(fileURLWithPath: path))) != nil
  }

  #if SOLARA_PROBES
  static func snapshotPixelSize(_ size: CGSize, scale: CGFloat) -> (width: Int, height: Int)? {
    let pixelWidth = size.width * scale
    let pixelHeight = size.height * scale
    guard scale.isFinite, scale > 0, pixelWidth.isFinite, pixelHeight.isFinite,
      pixelWidth > 0, pixelHeight > 0, pixelWidth <= 8192, pixelHeight <= 8192 else { return nil }
    let width = Int(pixelWidth)
    let height = Int(pixelHeight)
    guard width > 0, height > 0 else { return nil }
    let pixels = width.multipliedReportingOverflow(by: height)
    guard !pixels.overflow else { return nil }
    let bytes = pixels.partialValue.multipliedReportingOverflow(by: 4)
    guard !bytes.overflow, bytes.partialValue <= 128 * 1024 * 1024 else { return nil }
    return (width, height)
  }

  static func snapshotData(windowId: String, transparent: Bool = false) -> Data? {
    guard let view = WindowManager.shared.windows[windowId]?.contentView else { return nil }
    return snapshotData(view: view, transparent: transparent)
  }

  static func snapshotData(view: NSView, transparent: Bool = false) -> Data? {
    guard let layer = view.layer else { return nil }
    let scale = view.window?.backingScaleFactor ?? 2
    let size = view.bounds.size
    guard let pixels = snapshotPixelSize(size, scale: scale) else { return nil }
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: pixels.width, pixelsHigh: pixels.height, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    let cg = context.cgContext
    if !transparent {
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = context
      (view.window?.backgroundColor ?? .windowBackgroundColor).setFill()
      NSRect(origin: .zero, size: CGSize(width: size.width * scale, height: size.height * scale)).fill()
      NSGraphicsContext.restoreGraphicsState()
    }
    cg.scaleBy(x: scale, y: scale)
    if view.isFlipped || layer.isGeometryFlipped {
      cg.translateBy(x: 0, y: size.height)
      cg.scaleBy(x: 1, y: -1)
    }
    layer.render(in: cg)
    return rep.representation(using: .png, properties: [:])
  }

  #endif
}

public enum AppEnvironment {
  fileprivate static var testFacilities: Bool { ProcessInfo.processInfo.environment["SOLARA_RELEASE_LAUNCH"] != "1" }

  private static func infoString(_ key: String) -> String? {
    let value = (Bundle.main.object(forInfoDictionaryKey: key) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return value?.isEmpty == false ? value : nil
  }

  public static var systemInfo: [String: Any] {
    let info = Bundle.main.infoDictionary ?? [:]
    let env = ProcessInfo.processInfo.environment
    let os = ProcessInfo.processInfo.operatingSystemVersion
    var model = [CChar](repeating: 0, count: 256)
    var size = model.count
    sysctlbyname("hw.model", &model, &size, nil, 0)
    #if DEBUG
    let configuration = "Debug"
    #else
    let configuration = "Release"
    #endif
    return [
      "appName": Bundle.main.productName,
      "appVersion": info["CFBundleShortVersionString"] as? String ?? "",
      "appBuild": info["CFBundleVersion"] as? String ?? "",
      "bundleId": Bundle.main.bundleIdentifier ?? "",
      "configuration": configuration,
      "osVersion": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
      "osBuild": Self.osBuild,
      "arch": Self.arch,
      "model": String(cString: model),
      "memoryGB": Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824,
      "locale": Locale.current.identifier,
      "updates": AppUpdater.shared.isAvailable,
      "feedbackURL": Self.infoString("ACFeedbackURL") as Any,
      "feedbackEmail": Self.infoString("ACFeedbackEmail") as Any,
      "videoTourURL": Self.infoString("ACVideoTourURL") as Any,
      "releaseNotesURL": Self.infoString("ACReleaseNotesURL") as Any,
      "updateFeedURL": Self.infoString("SUFeedURL") as Any,
      "releaseRepo": Self.infoString("ACReleaseRepo") as Any,
      "switchesURL": Self.infoString("ACSwitchesURL") as Any,
      "isolatedInstance": env["SOLARA_BACKGROUND"] == "1" || env["SOLARA_DATA_DIR"] != nil,
      "testFacilities": Self.testFacilities,
      "forceReleaseNotes": env["SOLARA_RELEASE_NOTES"] == "1",
      "processStart": Self.processStart as Any,
      "bootTime": Self.bootTime as Any,
      "inApplicationsFolder": Self.inApplicationsFolder,
    ]
  }

  private static var osBuild: String {
    var size = 0
    sysctlbyname("kern.osversion", nil, &size, nil, 0)
    var build = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("kern.osversion", &build, &size, nil, 0)
    return String(cString: build)
  }

  private static var arch: String {
    #if arch(arm64)
    "arm64"
    #else
    "x86_64"
    #endif
  }

  private static var inApplicationsFolder: Bool {
    let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
    let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
    return path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/")
  }
}

extension AppEnvironment {
  fileprivate static let bootTime: Double? = {
    var boot = timeval()
    var size = MemoryLayout<timeval>.stride
    var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
    guard sysctl(&mib, 2, &boot, &size, nil, 0) == 0 else { return nil }
    return Double(boot.tv_sec) * 1000 + Double(boot.tv_usec) / 1000
  }()

  fileprivate static let processStart: Double? = {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
    let start = info.kp_proc.p_starttime
    return Double(start.tv_sec) * 1000 + Double(start.tv_usec) / 1000
  }()
}

#if DEBUG
enum KeyEquivalents {
  private static let modifierNames: [String: NSEvent.ModifierFlags] = [
    "command": .command, "shift": .shift, "option": .option, "control": .control, "function": .function,
  ]
  #if SOLARA_PROBES
  static func postFixtureKeys(windowId: String, window: NSWindow, presses: [[String: Any]], done: @escaping ([Double]) -> Void) {
    let precise = presses.first?["precise"] as? Bool == true
    let queue = precise ? DispatchQueue(label: "solara.devPostKeys", qos: .userInteractive) : DispatchQueue.main
    let windowNumber = window.windowNumber
    let app = NSApp!
    let names: [String: NSEvent.ModifierFlags] = [
      "command": .command, "shift": .shift, "option": .option, "control": .control, "function": .function,
    ]
    var postedAt: [Double] = []
    func post(_ index: Int) {
      guard index < presses.count else {
        let times = postedAt
        let finish = {
          KeyEquivalents.probePostTimes[windowId] = times
          done(times)
        }
        if precise { DispatchQueue.main.async(execute: finish) } else { finish() }
        return
      }
      let press = presses[index]
      let after = press["after"] as? Int ?? 0
      let send = {
        let key = press["key"] as? String ?? ""
        let mods = NSEvent.ModifierFlags((press["modifiers"] as? [String] ?? []).compactMap { names[$0] })
        let phase = press["phase"] as? String
        let types: [NSEvent.EventType] = phase == "down" ? [.keyDown] : phase == "up" ? [.keyUp] : [.keyDown, .keyUp]
        for type in types {
          if let event = NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: false, keyCode: UInt16(press["keyCode"] as? Int ?? 0)) {
            app.postEvent(event, atStart: false)
          }
        }
        postedAt.append(ProcessInfo.processInfo.systemUptime * 1000)
        post(index + 1)
      }
      if after > 0 { queue.asyncAfter(deadline: .now() + .milliseconds(after), execute: send) } else { send() }
    }
    if precise { queue.async { post(0) } } else { post(0) }
  }
  static var probePresses: [String: [String: Any]] = [:]
  static var probeLateBounces: [String] = []
  static var probePostTimes: [String: [Double]] = [:]
  #endif
  private static var fired: [[String: Any]] = []
  private static var matched: [[String: Any]] = []
  private static var watching = false
  private static var pressing = 0, dryPressing = 0
  private static var handler: ((String, String?, String?) -> Void)?
  private static var nativeHandlers: [String: (String?) -> Void] = [:]
  private static var nativeArgumentHandlers: [String: (String?, String?) -> Bool] = [:]
  private static var menuKeyIMP: IMP?
  private static var awaitingDry: [TimeInterval: String] = [:]
  private static var lateDry: [TimeInterval: String] = [:]
  private static var lateBounces: [String] = []
  private static let lateDryKept = 30.0

  static func drainLateBounces() -> [String] {
    #if SOLARA_PROBES
    probeLateBounces = lateBounces
    #endif
    defer { lateBounces = [] }
    return lateBounces
  }
  private(set) static var trace: [String] = []

  private static func note(_ line: String) {
    trace.append(String(format: "%.1f ", CACurrentMediaTime() * 1000) + line)
    if trace.count > 40 { trace.removeFirst(trace.count - 40) }
  }

  static func press(windowId: String, _ press: [String: Any], _ done: @escaping ([String: Any]) -> Void) {
    guard let window = WindowManager.shared.windows[windowId] else { return done(["error": "no window \(windowId)"]) }
    note("press \(press["key"] ?? "") \(press["modifiers"] ?? "") focus=\(press["focus"] ?? "-")")
    watch()
    let key = press["key"] as? String ?? ""
    let mods = NSEvent.ModifierFlags((press["modifiers"] as? [String] ?? []).compactMap { modifierNames[$0] })
    switch press["focus"] as? String {
    case "window": window.makeFirstResponder(nil)
    case "page": if let page = pageViews(in: window).first { window.makeFirstResponder(page) }
    case "devtools": if let devTools = pageViews(in: window).first(where: isDevTools) { window.makeFirstResponder(devTools) }
    case let focus? where focus.hasPrefix("label:"):
      var control = window.contentView.flatMap { labeledView(String(focus.dropFirst(6)), in: $0) }
      while let view = control, !view.acceptsFirstResponder { control = view.superview }
      guard let control, window.makeFirstResponder(control) else { return done(["error": "can't focus \(focus)"]) }
    default: break
    }
    if let settle = press["settle"] as? Int, settle > 0 {
      var next = press
      next["settle"] = 0
      next["focus"] = nil
      return DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(settle)) {
        Self.press(windowId: windowId, next, done)
      }
    }
    #if DEBUG && SOLARA_PROBES
    if press["dry"] as? Bool == true && key == "\u{0}" {
      let responder = { window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil" }
      let before = responder()
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(press["wait"] as? Int ?? 10)) {
        done(["firstResponder": before, "firstResponderAtDispatch": before, "firstResponderAfter": responder()])
      }
      return
    }
    #endif
    guard let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window.windowNumber, context: nil, characters: press["characters"] as? String ?? key,
      charactersIgnoringModifiers: key, isARepeat: false, keyCode: UInt16(press["keyCode"] as? Int ?? 0))
    else { return done(["error": "no event for \(key)"]) }
    let restoreKeyWindow = press["asKey"] as? Bool == true ? standInKeyWindow(window) : nil
    let dry = press["dry"] as? Bool == true
    let throughAppKit = press["send"] as? Bool == true && !dry
    if !throughAppKit { begin(dry: dry) }
    fired = []
    matched = []
    NSApp.postEvent(event, atStart: true)
    let current = NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true) ?? event
    if dry { awaitingDry[current.timestamp] = ((press["modifiers"] as? [String] ?? []) + [key]).joined(separator: "+") }
    var result: [String: Any] = ["firstResponder": window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"]
    if press["send"] as? Bool == true {
      NSApp.sendEvent(current)
      let keyEvent = { (type: NSEvent.EventType, repeated: Bool) in
        NSEvent.keyEvent(
          with: type, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, characters: press["characters"] as? String ?? key,
          charactersIgnoringModifiers: key, isARepeat: repeated, keyCode: UInt16(press["keyCode"] as? Int ?? 0))
      }
      let repeats = press["repeats"] as? Int ?? 0
      let every = press["repeatEvery"] as? Int ?? 50
      if repeats > 0 {
        for index in 1...repeats {
          DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(index * every)) {
            keyEvent(.keyDown, true).map { NSApp.sendEvent($0) }
            if index == repeats { keyEvent(.keyUp, false).map { NSApp.sendEvent($0) } }
          }
        }
      } else {
        keyEvent(.keyUp, false).map { NSApp.sendEvent($0) }
      }
      result["handledBy"] = "sent"
    } else if !window.isKeyWindow, let page = window.firstResponder, String(describing: type(of: page)) == "RenderWidgetHostViewCocoa" {
      let selector = NSSelectorFromString("keyEvent:wasKeyEquivalent:")
      typealias KeyEvent = @convention(c) (AnyObject, Selector, NSEvent, ObjCBool) -> Void
      unsafeBitCast(page.method(for: selector), to: KeyEvent.self)(page, selector, current, true)
      result["handledBy"] = "page"
    } else if window.performKeyEquivalent(with: current) {
      result["handledBy"] = "window"
    } else if dry, let (item, _) = menuItem(for: current), !(item is CommandItem) {
      result["handledBy"] = "menu"
      fired = [describe(item).merging(["dry": true]) { a, _ in a }]
    } else if NSApp.mainMenu?.performKeyEquivalent(with: current) == true {
      result["handledBy"] = "menu"
    } else {
      result["handledBy"] = "none"
    }
    note("dispatched \(result["handledBy"] ?? "")")
    #if DEBUG
    result["firstResponderAtDispatch"] = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
    #endif
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(press["wait"] as? Int ?? 250)) {
      result["firstResponderAfter"] = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
      restoreKeyWindow?()
      if dry, let label = awaitingDry.removeValue(forKey: current.timestamp), fired.isEmpty, matched.isEmpty {
        lateDry[current.timestamp] = label
        DispatchQueue.main.asyncAfter(deadline: .now() + lateDryKept) {
          lateDry.removeValue(forKey: current.timestamp)
          restoreMenuKeyIfIdle()
        }
      }
      if !throughAppKit { end(dry: dry) }
      result["lateBounces"] = drainLateBounces()
      result["fired"] = fired
      result["matched"] = matched
      note("resolved")
      #if SOLARA_PROBES
      probePresses[windowId] = result
      #endif
      done(result)
    }
  }

  static func click(windowId: String, _ click: [String: Any], _ done: @escaping ([String: Any]) -> Void) {
    guard let window = WindowManager.shared.windows[windowId], let content = window.contentView else {
      return done(["error": "no window \(windowId)"])
    }
    var origin = NSPoint.zero
    if let label = click["label"] as? String {
      guard let target = labeledView(label, in: content) else { return done(["error": "no view labeled \(label)"]) }
      let frame = target.convert(target.bounds, to: content)
      origin = NSPoint(x: frame.midX, y: content.isFlipped ? frame.midY : content.bounds.height - frame.midY)
    } else if click["in"] as? String == "page" {
      guard let page = pageViews(in: window).first else { return done(["error": "no page in \(windowId)"]) }
      let frame = page.convert(page.bounds, to: content)
      origin = NSPoint(x: frame.minX, y: content.isFlipped ? frame.minY : content.bounds.height - frame.maxY)
    }
    let x = origin.x + (click["x"] as? Double ?? 0), y = origin.y + (click["y"] as? Double ?? 0)
    let point = content.convert(NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y), to: nil)
    let responderName = { window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil" }
    let hit = content.superview.flatMap { $0.hitTest(point) }
    var result: [String: Any] = ["firstResponder": responderName(), "hit": hit.map { String(describing: type(of: $0)) } ?? "nil"]
    let restoreKeyWindow = click["asKey"] as? Bool == false ? nil : standInKeyWindow(window)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      guard let event = NSEvent.mouseEvent(
        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
      else { return done(["error": "no mouse event"]) }
      if type == .leftMouseUp { result["at"] = event.timestamp * 1000 }
      if click["queued"] as? Bool == true { NSApp.postEvent(event, atStart: false) } else { NSApp.sendEvent(event) }
    }
    result["firstResponderOnClick"] = responderName()
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(click["wait"] as? Int ?? 250)) {
      result["firstResponderAfter"] = responderName()
      restoreKeyWindow?()
      done(result)
    }
  }

  private static func begin(dry: Bool) {
    if menuKeyIMP == nil, let method = class_getInstanceMethod(NSMenu.self, #selector(NSMenu.performKeyEquivalent(with:))) {
      let original = method_getImplementation(method)
      menuKeyIMP = original
      typealias PerformKey = @convention(c) (NSMenu, Selector, NSEvent) -> Bool
      let block: @convention(block) (NSMenu, NSEvent) -> Bool = { menu, event in
        guard menu === NSApp.mainMenu else {
          return unsafeBitCast(original, to: PerformKey.self)(menu, #selector(NSMenu.performKeyEquivalent(with:)), event)
        }
        awaitingDry.removeValue(forKey: event.timestamp)
        if let label = lateDry.removeValue(forKey: event.timestamp) {
          lateBounces.append(label)
          note("late dry bounce \(label) dropped")
          return true
        }
        guard pressing > 0 else {
          return unsafeBitCast(original, to: PerformKey.self)(menu, #selector(NSMenu.performKeyEquivalent(with:)), event)
        }
        guard let (item, parent) = menuItem(for: event) else { return false }
        parent.update()
        matched.append(describe(item).merging(["enabled": item.isEnabled]) { a, _ in a })
        guard item.isEnabled else { return false }
        parent.performActionForItem(at: parent.index(of: item))
        return true
      }
      method_setImplementation(method, imp_implementationWithBlock(block))
    }
    pressing += 1
    if dry {
      if dryPressing == 0 {
        handler = MenuTarget.shared.handler
        nativeHandlers = NativeMenuCommands.handlers
        nativeArgumentHandlers = NativeMenuCommands.argumentHandlers
      }
      dryPressing += 1
      MenuTarget.shared.handler = { _, _, _ in }
      NativeMenuCommands.handlers = [:]
      NativeMenuCommands.argumentHandlers = [:]
    }
  }

  private static func end(dry: Bool) {
    if dry {
      dryPressing -= 1
      if dryPressing == 0 {
        MenuTarget.shared.handler = handler
        NativeMenuCommands.handlers = nativeHandlers
        NativeMenuCommands.argumentHandlers = nativeArgumentHandlers
      }
    }
    pressing -= 1
    restoreMenuKeyIfIdle()
  }

  private static func restoreMenuKeyIfIdle() {
    guard pressing == 0, lateDry.isEmpty, let imp = menuKeyIMP,
      let method = class_getInstanceMethod(NSMenu.self, #selector(NSMenu.performKeyEquivalent(with:))) else { return }
    method_setImplementation(method, imp)
    menuKeyIMP = nil
  }

  private static func menuItem(for event: NSEvent, in menu: NSMenu? = NSApp.mainMenu) -> (NSMenuItem, NSMenu)? {
    guard let menu else { return nil }
    let relevant: NSEvent.ModifierFlags = [.command, .shift, .option, .control, .function]
    var key = event.charactersIgnoringModifiers ?? ""
    if key == "\u{7f}" { key = "\u{8}" }
    if key == "\u{19}" { key = "\t" }
    let functionKey = key.unicodeScalars.first.map { (0xF700...0xF8FF).contains($0.value) } ?? false
    var mods = event.modifierFlags.intersection(relevant)
    if functionKey { mods.remove(.function) }
    for item in menu.items {
      if let submenu = item.submenu, submenu !== NSApp.servicesMenu, let found = menuItem(for: event, in: submenu) { return found }
      guard !item.keyEquivalent.isEmpty, !item.isHidden || item.allowsKeyEquivalentWhenHidden,
            item.keyEquivalent.lowercased() == key.lowercased() else { continue }
      let itemMods = item.keyEquivalentModifierMask.intersection(relevant)
        .union(item.keyEquivalent != item.keyEquivalent.lowercased() ? .shift : [])
      let printable = key.unicodeScalars.first.map { $0.value >= 0x20 && $0.value != 0x7f } ?? false
      let shiftedSymbol = printable && key.lowercased() == key.uppercased() && !functionKey
      if itemMods == mods || (shiftedSymbol && itemMods.union(.shift) == mods) { return (item, menu) }
    }
    return nil
  }

  private static func watch() {
    guard !watching else { return }
    watching = true
    NotificationCenter.default.addObserver(forName: NSMenu.willSendActionNotification, object: nil, queue: nil) { note in
      guard let item = note.userInfo?["MenuItem"] as? NSMenuItem else { return }
      fired.append(describe(item))
    }
  }

  private static func describe(_ item: NSMenuItem) -> [String: Any] {
    var entry: [String: Any] = ["title": item.title, "action": item.action.map(NSStringFromSelector) ?? ""]
    if let command = item as? CommandItem {
      entry["command"] = command.command
      if let arg = command.arg { entry["arg"] = arg }
    }
    return entry
  }

  private static func standInKeyWindow(_ window: NSWindow) -> () -> Void {
    let previous = NSApp.keyWindow
    window.makeKey()
    return { [weak window, weak previous] in
      if let window, NSApp.keyWindow === window, previous !== window { previous?.makeKey() }
    }
  }

  private static func labeledView(_ label: String, in root: NSView) -> NSView? {
    guard !root.isHidden, root.alphaValue > 0 else { return nil }
    for child in root.subviews.reversed() {
      if let found = labeledView(label, in: child) { return found }
    }
    return root.accessibilityLabel() == label && !root.visibleRect.isEmpty ? root : nil
  }

  private static func pageViews(in window: NSWindow) -> [NSView] {
    var views: [NSView] = []
    func walk(_ view: NSView) {
      guard !view.isHidden, view.alphaValue > 0 else { return }
      if String(describing: type(of: view)) == "RenderWidgetHostViewCocoa", !view.visibleRect.isEmpty { views.append(view) }
      view.subviews.forEach(walk)
    }
    window.contentView.map(walk)
    let area = { (v: NSView) in v.visibleRect.width * v.visibleRect.height }
    let devTools = views.filter(isDevTools)
    return views.filter { !isDevTools($0) }.sorted { area($0) > area($1) } + devTools.sorted { area($0) > area($1) }
  }

  private static func isDevTools(_ view: NSView) -> Bool {
    var tab: NSView? = view.superview
    while let current = tab, String(describing: type(of: current)) != "SolaraCoreWebView" { tab = current.superview }
    guard let tab, let devTools = tab.value(forKey: "devtoolsView") as? NSView else { return false }
    return view.isDescendant(of: devTools)
  }
}
#endif

#if SOLARA_PROBES
@MainActor
public enum WindowCaptureRead {
  public static func png(windowId: String) -> Data? {
    WindowCapture.snapshotData(windowId: windowId)
  }

  public static func png(view: NSView) -> Data? {
    WindowCapture.snapshotData(view: view)
  }
}
#endif

#if SOLARA_PROBES
@MainActor
enum HoverStatsProbeCapture {
  static var latest: [String: Any] = [:]
}

@MainActor
public enum HoverStatsRead {
  public static func snapshot() -> [String: Any] { values(HoverStatsProbeCapture.latest) }

  public static func current() -> [String: Any] {
    return values([:])
  }

  private static func values(_ source: [String: Any]) -> [String: Any] {
    let log = Array((source["log"] as? [[Any]] ?? []).prefix(512))
    return ["passes": source["passes"] ?? 0, "registered": source["registered"] ?? 0, "log": log]
  }
}
#endif

#if SOLARA_PROBES
@MainActor
public enum ShortcutRead {
  public static func table(titles: [String]) -> [[String: Any]] {
    var items: [[String: Any]] = []
    var visited = 0
    func walk(_ menu: NSMenu, depth: Int) {
      guard depth < 12, items.count < 16, visited < 2048 else { return }
      for item in menu.items {
        guard visited < 2048 else { return }
        visited += 1
        if let child = item.submenu, child !== NSApp.servicesMenu { walk(child, depth: depth + 1) }
        guard !item.keyEquivalent.isEmpty, items.count < 16,
          titles.contains(where: { item.title.hasPrefix($0) }) else { continue }
        var entry: [String: Any] = ["title": String(item.title.prefix(512)), "key": String(item.keyEquivalent.prefix(8))]
        if let command = item as? CommandItem {
          entry["command"] = command.command
          if let arg = command.arg { entry["arg"] = arg }
        }
        items.append(entry)
      }
    }
    if let menu = NSApp.mainMenu { walk(menu, depth: 0) }
    return items
  }

  public static func snapshot(windowId: String, focusTrace: Bool) -> [String: Any] {
    var result: [String: Any] = ["lateBounces": KeyEquivalents.probeLateBounces,
      "postTimes": KeyEquivalents.probePostTimes[windowId] ?? []]
    if let press = KeyEquivalents.probePresses[windowId] { result["press"] = press }
    else { result["press"] = NSNull() }
    if focusTrace { result["focusTrace"] = FocusHandoff.shared.trace }
    return result
  }

  #if DEBUG
  public static func inspectClose(windowId: String, done: @escaping (String?) -> Void) {
    KeyEquivalents.press(windowId: windowId, ["key": "w", "keyCode": 13, "modifiers": ["command"],
      "focus": "window", "dry": true]) { result in
      done((result["fired"] as? [[String: Any]])?.first?["title"] as? String)
    }
  }

  public static func historyMenu(window: NSWindow, restoreTitle: String?) -> [String: Any] {
    guard let menu = NSApp.mainMenu?.items.first(where: { $0.title == "History" })?.submenu else { return [:] }
    let previous = NSApp.keyWindow
    if restoreTitle != nil, previous !== window { window.makeKey() }
    defer {
      if restoreTitle != nil, previous !== window, NSApp.keyWindow === window {
        if let previous { previous.makeKey() }
        else { window.resignKey() }
      }
    }
    menu.delegate?.menuNeedsUpdate?(menu)
    menu.update()
    let items = menu.items.map { ["title": $0.isSeparatorItem ? "-" : $0.title, "key": $0.keyEquivalent] }
    let index = restoreTitle.flatMap { title in
      menu.items.firstIndex { item in
        (item as? CommandItem)?.command == "restoreClosed" && item.title == title && item.isEnabled
      }
    }
    if let index { menu.performActionForItem(at: index) }
    return ["items": items, "performed": index != nil]
  }

  public static func click(windowId: String, x: Double, y: Double, queued: Bool = false, done: @escaping ([String: Any]) -> Void) {
    KeyEquivalents.click(windowId: windowId, ["x": x, "y": y, "queued": queued], done)
  }

  public static func press(windowId: String, key: String, modifiers: [String], keyCode: Int, focus: String?, send: Bool, wait: Int = 250, done: @escaping (String?) -> Void) {
    var press: [String: Any] = ["key": key, "modifiers": modifiers, "keyCode": keyCode, "asKey": true, "send": send, "wait": wait]
    if let focus { press["focus"] = focus }
    KeyEquivalents.press(windowId: windowId, press) {
      done($0["handledBy"] as? String)
    }
  }
  #endif
}
#endif
