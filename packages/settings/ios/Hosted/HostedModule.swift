import AppKit
import SolaraModel
import SolaraUI
import SolaraShell
import SolaraCore

@MainActor
enum HostedLaunch {
  nonisolated static let hosted = ModuleEvents()

  static func declare() {
    HostedViews.declare(NativeExtensionSidePanel.kind)
    HostedViews.declare(NativeSheets.kind)
    if NativeBookmarksBar.enabled { HostedViews.declare(NativeBookmarksBar.kind) }
    HostedViews.declare(PanePrompts.kind)
    if NativeSidebarShell.enabled { HostedViews.declare(NativeSidebarShell.topic) }
    HostedViews.declare(HostedPersonalize.kind)
    HostedViews.declare(HostedCheckInBanner.kind)
    HostedViews.declare(HostedPostcard.postcardKind)
    HostedViews.declare(HostedPostcard.pageKind)
    HostedViews.declare(HostedFavicon.kind)
    HostedViews.declare(HostedAreaRecovery.kind)
    HostedViews.declare(HostedToolbarBackdrop.kind)
    HostedViews.declare("developerStripes")
    HostedViews.declare(HostedSmallWindowCard.kind)
    HostedViews.declare(HostedGroupPanel.kind)
    HostedViews.declare(NativeDownloadsPanel.surfaceKind)
    HostedViews.declare(NativeDownloadsPanel.buttonKind)
  }

  static func install() {
    let hosted = hosted
    FrameUpdates.readOnMain {
      HostedViews.emit = { body in hosted.send("onHostedEvent", body) }
      NativeStatusBubble.register(); NativeSidebar.register(); NativeTabPickers.register()
      CompatibilityProfileChrome.register()
      HostedPersonalize.register()
      HostedCheckInBanner.register()
      HostedPostcard.register()
      HostedFavicon.register()
      HostedAreaRecovery.register()
      HostedToolbarBackdrop.register()
      HostedViews.register("developerStripes") { _ in
        let view = DeveloperStripesView(frame: .zero)
        return HostedContent(view: view, takesFocus: false) { [weak view] state in
          view?.show(state.isEmpty ? nil : state)
        }
      }
      HostedSmallWindowCard.register()
      HostedGroupPanel.register()
      NativeDownloadsPanel.register()
      if NativeBookmarksBar.enabled { NativeBookmarksBar.register() }
    }
  }
}

@MainActor
enum DevHost {
  private static var hosts: [String: DevHostView] = [:]
  private static let fieldKind = "dev.field"

  static func toggle(kind: String, windowId: String, on: Bool) -> [String: String] {
    #if DEBUG
    if kind == fieldKind { registerField() }
    let window = NSApp.windows.filter { $0.isVisible && $0.contentView != nil }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    let before = describe(window?.firstResponder)
    if on, let content = window?.contentView, hosts[kind] == nil {
      let host = DevHostView(kind: kind, windowId: windowId)
      host.frame = content.bounds
      host.autoresizingMask = [.width, .height]
      hosts[kind] = host
      content.addSubview(host)
    } else if !on, let host = hosts.removeValue(forKey: kind) {
      host.removeFromSuperview()
    }
    return ["before": before, "after": describe(window?.firstResponder), "mounted": String(hosts[kind]?.mountedView != nil), "unmounts": String(unmounts)]
    #else
    return [:]
    #endif
  }

  private static func describe(_ responder: NSResponder?) -> String {
    guard let responder else { return "nil" }
    if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate {
      return "field editor of \(type(of: field))"
    }
    return String(describing: type(of: responder))
  }

  private static func registerField() {
    HostedViews.register(fieldKind) { _ in
      let box = NSView()
      let field = NSTextField(string: "")
      field.frame = NSRect(x: 20, y: 20, width: 200, height: 24)
      box.addSubview(field)
      let probe = DevFieldBox(field: field)
      return HostedContent(view: probe.adopt(box), onUnmount: { DevHost.unmounts += 1 })
    }
  }

  static var unmounts = 0
}

final class DevFieldBox: NSView {
  let field: NSTextField

  init(field: NSTextField) {
    self.field = field
    super.init(frame: .zero)
  }

  required init?(coder: NSCoder) { fatalError() }

  func adopt(_ box: NSView) -> NSView {
    box.frame = bounds
    box.autoresizingMask = [.width, .height]
    addSubview(box)
    return self
  }

  override var acceptsFirstResponder: Bool { true }

  override func becomeFirstResponder() -> Bool {
    DispatchQueue.main.async { [field] in field.window?.makeFirstResponder(field) }
    return true
  }
}

final class DevHostView: NSView {
  let kind: String
  let windowId: String
  private var mount: HostedMount?

  init(kind: String, windowId: String) {
    self.kind = kind
    self.windowId = windowId
    super.init(frame: .zero)
  }

  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard mount == nil, let window, let content = HostedViews.make(kind, windowId: windowId) else { return }
    mount = HostedMount(content: content, in: self, window: window)
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil {
      let current = mount
      mount = nil
      current?.end()
    }
    super.viewWillMove(toWindow: newWindow)
  }

  override func keyUp(with event: NSEvent) {}

  override func flagsChanged(with event: NSEvent) {}

  var mountedView: NSView? { mount?.content.view }
}

#if SOLARA_PROBES
public enum HostedRead {
  public static var kinds: [String] { HostedViews.kinds }
}
#endif

#if SOLARA_PROBES
@MainActor
public enum HoverLayoutRead {
  public static func snapshot(windowId: String, area: String) -> [String: Any]? {
    switch area {
    case "sidebar":
      guard let page = NativeSidebar.hosts[windowId]?.view.current else { return nil }
      return ["area": area, "targets": page.probeHoverTargets(), "frames": page.probeHoverFrames(), "unreadBadges": page.probeUnreadBadges()]
    case "topStrip":
      guard let page = NativeTopStrip.hosts[windowId]?.view.current else { return nil }
      return ["area": area, "targets": page.probeHoverTargets(), "frames": page.probeHoverFrames()]
    case "downloads":
      var result = DownloadsHoverShifts.probeSnapshot(windowId: windowId)
      result["area"] = area
      return result
    default: return nil
    }
  }
}

@MainActor
public enum HoverLayoutInput {
  public static func perform(windowId: String, area: String, target: String, on: Bool) -> Bool {
    switch area {
    case "sidebar": return NativeSidebar.hosts[windowId]?.view.current?.probeHover(target, on: on) ?? false
    case "topStrip": return NativeTopStrip.hosts[windowId]?.view.current?.probeHover(target, on: on) ?? false
    case "downloads": return DownloadsHoverShifts.probeHover(windowId: windowId, key: target, on: on)
    default: return false
    }
  }
}
#endif
