import AppKit
import Carbon.HIToolbox
import Observation
import Foundation
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
final class ShortcutsAdapter: ShortcutsServices {
  private static var lifecycle: Int?
  private static weak var store: Store?
  private static var listener: Int?
  private static var menuObserver: NSObjectProtocol?
  private static var snapshot = CommandShortcutSnapshot(resolvedHints: [:])

  static func install() {
    guard lifecycle == nil else { return }
    captureHints()
    menuObserver = NotificationCenter.default.addObserver(forName: .init("SolaraMenuShortcutsChanged"), object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { LittleShortcut.shared.update() }
      guard MainActor.assumeIsolated({ captureHints() }) else { return }
      Task { @MainActor in
        NativeOmniboxSources.shared.refreshCommandRows()
        NativeToolbarPresenter.refreshContributions()
        NativeSidebar.refreshShortcutHints()
        NativeTopStrip.refreshShortcutHints()
        NativeLayoutChrome.presentationChanged()
      }
    }
    lifecycle = NativeStoreHandle.subscribeLifecycle { bindStore() }
  }

  private static func bindStore() {
    let current = NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    guard store !== current else { return }
    if let listener { store?.unsubscribe(listener) }
    store = current
    listener = current?.subscribe { [weak current] commit in
      let keys: Set<String> = ["shortcuts", "shortcutPrecedence", "littleSolaraGlobalShortcut"]
      guard commit.changes.settingsChanged.contains(where: keys.contains) || commit.changes.settingsRemoved.contains(where: keys.contains) else { return }
      Task { @MainActor in
        guard let current, store === current else { return }
        publish(current.state)
      }
    }
    publish(current?.state)
  }

  private static func publish(_ state: BrowserState?) {
    let overrides = state?.settings["shortcuts"]?.object?.compactMap { id, value in
      value.array.map { (id, $0.compactMap(\.string)) }
    } ?? []
    let precedence = state?.settings["shortcutPrecedence"]?.object?.compactMap { id, value in
      value.string.map { (id, $0) }
    } ?? []
    ShellMenus.setShortcutSettings(overrides: overrides, precedence: precedence)
    LittleShortcut.shared.update()
  }

  @discardableResult
  private static func captureHints() -> Bool {
    let rows = ShellMenus.shortcutHints.map { (JSKey($0[0]), $0[1]) }
    let hints = Dictionary(rows, uniquingKeysWith: { first, _ in first })
    guard hints != snapshot.hints else { return false }
    snapshot = CommandShortcutSnapshot(resolvedHints: hints)
    return true
  }

  static var hints: [JSKey: String] { snapshot.hints }

  static func hint(_ id: String) -> String? { snapshot.hint(id) }

  func menuShortcuts() async -> [MenuShortcutItem] {
    let enabled = Self.store != nil && TabMenuPlan.agentsEnabled
    return ShellMenus.menuShortcuts().filter { enabled || $0["id"] as? String != "copyTabId" }.compactMap(Self.item)
  }

  func menuShortcutChanges() -> AsyncStream<Void> {
    AsyncStream { continuation in
      let token = NotificationCenter.default.addObserver(forName: .init("SolaraMenuShortcutsChanged"), object: nil, queue: .main) { _ in
        continuation.yield()
      }
      let box = ObserverToken(token)
      continuation.onTermination = { _ in NotificationCenter.default.removeObserver(box.token) }
    }
  }

  func openURLs(_ urls: [String]) {
    SettingsDirectWrites.opening?.openURLs(urls)
  }

  static func item(_ dict: [String: Any]) -> MenuShortcutItem? {
    guard let id = dict.string("id") else { return nil }
    let defaultKey = dict.string("defaultKey") ?? ""
    return MenuShortcutItem(
      id: id,
      title: dict.string("title") ?? id,
      path: dict.strings("path"),
      defaultShortcut: defaultKey.isEmpty ? .empty : KeyShortcut(stored: [defaultKey] + dict.strings("defaultModifiers")),
      remappable: dict.bool("remappable") ?? false,
      aliases: dict["aliases"] as? [[String]] ?? [],
      defaultPrecedence: dict.string("defaultPrecedence").flatMap(SolaraUI.ShortcutPrecedence.init(rawValue:)),
      precedenceFixed: dict.bool("precedenceFixed") ?? false,
      bindings: dict["bindings"] as? [[String]]
    )
  }
}

private final class ObserverToken: @unchecked Sendable {
  let token: NSObjectProtocol

  init(_ token: NSObjectProtocol) { self.token = token }
}

@MainActor
@Observable
final class LittleShortcut {
  static let shared = LittleShortcut()
  private(set) var message: String?
  private(set) var binding: [String] = []
  private var registration: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private var serial: UInt32 = 0
  private var quitting = false
  private static let signature: OSType = 0x4C536F6C

  private init() {
    NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated {
        Self.shared.quitting = true
        Self.shared.stop()
      }
    }
    NotificationCenter.default.addObserver(forName: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { Self.shared.update(force: true) }
    }
  }

  private func stop() {
    if let registration { UnregisterEventHotKey(registration) }
    if let handler { RemoveEventHandler(handler) }
    registration = nil
    handler = nil
    binding = []
    message = nil
  }

  func update(force: Bool = false) {
    if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" {
      #if DEBUG
      guard ProcessInfo.processInfo.environment["SOLARA_TEST_LITTLE_HOTKEY"] == "1" else { return stop() }
      #else
      return stop()
      #endif
    }
    guard !quitting, WorkspaceWrites.store?.state.settings.bool("littleSolaraGlobalShortcut") == true else { return stop() }
    let row = ShellMenus.menuShortcuts().first { $0["id"] as? String == "newLittleSolara" }
    let next = (row?["bindings"] as? [[String]])?.first ?? []
    if !force, registration != nil, binding == next { return }
    stop()
    let shortcut = KeyShortcut(stored: next)
    guard let code = Self.keyCode(shortcut.key) else {
      message = "Choose a supported shortcut for New Little \(Bundle.main.productName) Window in Keyboard Shortcuts."
      return
    }
    var flags: UInt32 = 0
    if shortcut.modifiers.contains(.command) { flags |= UInt32(cmdKey) }
    if shortcut.modifiers.contains(.control) { flags |= UInt32(controlKey) }
    if shortcut.modifiers.contains(.option) { flags |= UInt32(optionKey) }
    if shortcut.modifiers.contains(.shift) { flags |= UInt32(shiftKey) }
    if shortcut.modifiers.contains(.function) { flags |= UInt32(kEventKeyModifierFnMask) }
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
      var key = EventHotKeyID()
      guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr else { return OSStatus(eventNotHandledErr) }
      return MainActor.assumeIsolated {
        guard key.signature == LittleShortcut.signature, key.id == LittleShortcut.shared.serial,
          LittleShortcut.shared.registration != nil else { return OSStatus(eventNotHandledErr) }
        LittleShortcut.shared.open()
        return noErr
      }
    }, 1, &spec, nil, &handler)
    serial &+= 1
    let key = EventHotKeyID(signature: Self.signature, id: serial)
    guard installed == noErr, RegisterEventHotKey(code, flags, key, GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &registration) == noErr else {
      stop()
      message = "\(shortcut.formatted) is unavailable. Another app or macOS may already use it. Choose another shortcut in Keyboard Shortcuts."
      return
    }
    binding = next
    message = "Press \(shortcut.formatted) in any app to open a new Little \(Bundle.main.productName) window."
  }

  #if DEBUG
  func simulatePress() {
    var event: EventRef?
    guard CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), GetCurrentEventTime(),
      0, &event) == noErr, let event else { return }
    defer { ReleaseEvent(event) }
    var key = EventHotKeyID(signature: Self.signature, id: serial)
    guard SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
      MemoryLayout<EventHotKeyID>.size, &key) == noErr else { return }
    SendEventToEventTarget(event, GetApplicationEventTarget())
  }
  #endif

  private func open() {
    guard registration != nil, WorkspaceWrites.store?.state.settings.bool("littleSolaraGlobalShortcut") == true else { return }
    if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] != "1" { NSApp.activate() }
    NativeWorkspaceCommands.perform("newLittleSolara", windowId: nil)
  }

  private static func keyCode(_ key: String) -> UInt32? {
    guard let scalar = key.unicodeScalars.first, key.count == 1 else { return nil }
    let special: [UInt32: UInt32] = [9: 48, 13: 36, 3: 76, 8: 51, 127: 51, 27: 53, 32: 49,
      0xF700: 126, 0xF701: 125, 0xF702: 123, 0xF703: 124, 0xF728: 117, 0xF729: 115, 0xF72B: 119, 0xF72C: 116, 0xF72D: 121]
    if let code = special[scalar.value] { return code }
    if (0xF704...0xF717).contains(scalar.value) {
      return [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90][Int(scalar.value - 0xF704)]
    }
    guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
    guard let data = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
    let layout = unsafeBitCast(data, to: CFData.self)
    return withExtendedLifetime(source) {
      guard let bytes = CFDataGetBytePtr(layout) else { return nil }
      let keyboard = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
      for code in UInt16(0)...UInt16(127) {
        var dead: UInt32 = 0
        var count = 0
        var chars = [UniChar](repeating: 0, count: 8)
        if UCKeyTranslate(keyboard, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
          OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, chars.count, &count, &chars) == noErr,
          String(utf16CodeUnits: chars, count: count).lowercased() == key { return UInt32(code) }
      }
      return nil
    }
  }
}
