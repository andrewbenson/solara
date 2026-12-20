import SolaraEngine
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
