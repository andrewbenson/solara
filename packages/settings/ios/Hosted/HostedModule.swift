import AppKit
#if !SOLARA_NATIVE_ONLY
import ExpoModulesCore
#endif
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

#if !SOLARA_NATIVE_ONLY
public class HostedModule: Module {
  private let themeFeed = ThemeScopeFeed()

  public func definition() -> ModuleDefinition {
    Name("SolaraHosted")

    Events("onHostedEvent", "onThemeScopeChanged")

    let themeFeed = self.themeFeed
    Function("themeScopeSnapshot") { (windowId: String?, pageProfileId: String?) in
      themeFeed.snapshot(windowId: windowId, pageProfileId: pageProfileId)
    }

    OnStartObserving("onThemeScopeChanged") {
      let sink = HostedSink(self)
      DispatchQueue.main.async {
        themeFeed.start { sink.module?.sendEvent("onThemeScopeChanged", [:]) }
      }
    }

    OnStopObserving("onThemeScopeChanged") {
      DispatchQueue.main.async { themeFeed.stop() }
    }

    OnDestroy {
      DispatchQueue.main.async { themeFeed.stop() }
    }


    OnCreate {
      HostedLaunch.hosted.attach(self)
      NativeLaunchSetup.runNow("hosted.declare")
      NativeLaunchSetup.runSoon("hosted")
    }

    #if DEBUG
      AsyncFunction("devCompatibilityProfiles") { (windowId: String) -> String in
        FrameUpdates.readOnMain {
          let value = CompatibilityProfileChrome.describe(windowId: windowId)
          let data = (try? JSONSerialization.data(withJSONObject: value)) ?? Data("[]".utf8)
          return String(decoding: data, as: UTF8.self)
        }
      }.runOnQueue(.main)

      Function("setPersonalizeOpen") { (windowId: String?) in
        if Thread.isMainThread {
          FrameUpdates.readOnMain { HostedPersonalize.setOpen(windowId) }
        } else {
          DispatchQueue.main.sync { FrameUpdates.readOnMain { HostedPersonalize.setOpen(windowId) } }
        }
      }

      AsyncFunction("devGroupPanel") { (windowId: String, action: String, argument: String?) -> String in
        FrameUpdates.readOnMain {
          let data = (try? JSONSerialization.data(withJSONObject: HostedGroupPanel.drive(windowId, action, argument))) ?? Data("{}".utf8)
          return String(decoding: data, as: UTF8.self)
        }
      }.runOnQueue(.main)
      AsyncFunction("devToolbarBackdrops") { (windowId: String) -> String in
        FrameUpdates.readOnMain {
          let data = (try? JSONSerialization.data(withJSONObject: HostedToolbarBackdrop.describe(windowId))) ?? Data("[]".utf8)
          return String(decoding: data, as: UTF8.self)
        }
      }.runOnQueue(.main)
      AsyncFunction("devSmallWindowCards") { (windowId: String) -> String in
        FrameUpdates.readOnMain {
          let data = (try? JSONSerialization.data(withJSONObject: HostedSmallWindowCard.describe(windowId))) ?? Data("[]".utf8)
          return String(decoding: data, as: UTF8.self)
        }
      }.runOnQueue(.main)
      AsyncFunction("devCheckInBanner") { (windowId: String, action: String, argument: String?) -> String in
        FrameUpdates.readOnMain {
          let value = HostedCheckInBanner.drive(windowId, action, argument)
          let data = (try? JSONSerialization.data(withJSONObject: value)) ?? Data("{}".utf8)
          return String(decoding: data, as: UTF8.self)
        }
      }.runOnQueue(.main)
      AsyncFunction("devNewTabNotices") { (action: String, argument: String?) -> String in
        FrameUpdates.readOnMain {
          let environment = ProcessInfo.processInfo.environment
          guard environment["SOLARA_BACKGROUND"] == "1",
            environment["SOLARA_DATA_DIR"]?.isEmpty == false else { return "{}" }
          return NativeNewTabNotices.shared.drive(action, argument).text()
        }
      }.runOnQueue(.main)
      AsyncFunction("devPostcard") { (windowId: String, kind: String, action: String, argument: String?) -> String in
        FrameUpdates.readOnMain {
          let value = HostedPostcard.drive(windowId, kind, action, argument)
          let data = (try? JSONSerialization.data(withJSONObject: value)) ?? Data("{}".utf8)
          return String(decoding: data, as: UTF8.self)
        }
      }.runOnQueue(.main)
      AsyncFunction("devFavicons") { (windowId: String) -> String in
        FrameUpdates.readOnMain {
          let data = (try? JSONSerialization.data(withJSONObject: HostedFavicon.describe(windowId))) ?? Data("[]".utf8)
          return String(decoding: data, as: UTF8.self)
        }
      }.runOnQueue(.main)

      AsyncFunction("devAreaRecovery") { (windowId: String, action: String) -> String in
        FrameUpdates.readOnMain {
          let data = (try? JSONSerialization.data(withJSONObject: HostedAreaRecovery.drive(windowId, action))) ?? Data("{}".utf8)
          return String(decoding: data, as: UTF8.self)
        }
      }.runOnQueue(.main)

      AsyncFunction("devPersonalize") { (windowId: String, action: String, argument: String?) -> String in
        FrameUpdates.readOnMain {
          let value = HostedPersonalize.drive(windowId, action, argument)
          let data = (try? JSONSerialization.data(withJSONObject: value)) ?? Data("{}".utf8)
          return String(decoding: data, as: UTF8.self)
        }
      }.runOnQueue(.main)
    #endif

    AsyncFunction("bookmarkScale") { (windowId: String, operation: String, value: String?) -> String in
      FrameUpdates.readOnMain {
        let environment = ProcessInfo.processInfo.environment
        guard !LaunchSwitches.shared.distribution, environment["AC_BENCH_BOOKMARKS"] == "1",
          environment["SOLARA_BACKGROUND"] == "1", environment["SOLARA_DATA_DIR"]?.isEmpty == false else { return "null" }
        return NativeBookmarksBar.scaleJSON(windowId: windowId, operation: operation, value: value)
      }
    }.runOnQueue(.main)

    Function("kinds") { () -> [String] in
      HostedViews.kinds
    }

    AsyncFunction("sidebarRowFrame") { (windowId: String, key: String) -> [String: Double]? in
      FrameUpdates.readOnMain { NativeSidebar.rowFrame(windowId: windowId, key: key) }
    }.runOnQueue(.main)

    AsyncFunction("beginRename") { (windowId: String, kind: String, id: String) -> Bool in
      MainActor.assumeIsolated { NativeWorkspaceRename.begin(windowId: windowId, kind: kind == "group" ? .group : .tab, id: id) }
    }.runOnQueue(.main)

    AsyncFunction("sidebarHoverShifts") { (windowId: String) -> String in
      FrameUpdates.readOnMain { NativeSidebar.hoverShifts(windowId: windowId) ?? "null" }
    }.runOnQueue(.main)

    AsyncFunction("sidebarMotion") { (windowId: String) -> String in
      FrameUpdates.readOnMain { NativeSidebar.motion(windowId: windowId) ?? "null" }
    }.runOnQueue(.main)

    AsyncFunction("sidebarHoverCard") { (windowId: String) -> String in
      FrameUpdates.readOnMain { NativeSidebarHoverCard.describe(windowId) }
    }.runOnQueue(.main)

    AsyncFunction("dismissSidebarHover") { (windowId: String?) in
      FrameUpdates.readOnMain { NativeSidebarHoverCard.dismiss(windowId) }
    }.runOnQueue(.main)

    #if DEBUG
    AsyncFunction("holdSidebarHover") { (windowId: String, held: Bool) in
      FrameUpdates.readOnMain { NativeSidebarHoverCard.hold(windowId, held) }
    }.runOnQueue(.main)
    #endif

    AsyncFunction("sidebarIconPicker") { (windowId: String) -> String in
      FrameUpdates.readOnMain { NativeSidebarIconPicker.describe(windowId) }
    }.runOnQueue(.main)

    AsyncFunction("sidebarIconPickerInput") { (windowId: String, action: String) in
      FrameUpdates.readOnMain { NativeSidebarIconPicker.devInput(windowId, action) }
    }.runOnQueue(.main)

    #if DEBUG
    AsyncFunction("devTabNumberHintViews") { (windowId: String) -> String in
      FrameUpdates.readOnMain {
        guard let root = ShellDrag.window(windowId)?.contentView,
          let data = try? JSONSerialization.data(withJSONObject: TabNumberHintInspection.views(in: root))
        else { return "[]" }
        return String(data: data, encoding: .utf8) ?? "[]"
      }
    }.runOnQueue(.main)
    #endif

    AsyncFunction("sidebarShell") { (windowId: String) -> String in
      FrameUpdates.readOnMain { NativeSidebarShell.describe(windowId) }
    }.runOnQueue(.main)

    AsyncFunction("presentedAt") { (windowId: String, x: Double, y: Double, width: [Double], height: [Double]) -> String in
      FrameUpdates.readOnMain {
        guard width.count == 2, height.count == 2 else { return "null" }
        return NativeSidebarHoverCard.presented(windowId, at: CGPoint(x: x, y: y), width: width[0]...width[1], height: height[0]...height[1])
      }
    }.runOnQueue(.main)

    Function("takeSwitcherPress") { (windowId: String) -> Int in
      NativeTabPickers.switcherPresses.take(windowId)
    }

    #if DEBUG
    AsyncFunction("devReleaseTabSwitcher") { () in
      _ = NativeMenuCommands.switcherRelease?()
    }.runOnQueue(.main)
    #endif

    AsyncFunction("tabPickers") { (windowId: String) -> String in
      FrameUpdates.readOnMain { NativeTabPickers.describe(windowId) }
    }.runOnQueue(.main)

    AsyncFunction("downloadMagnet") { (windowId: String) -> String in
      FrameUpdates.readOnMain { NativeDownloadMagnet.describe(windowId) }
    }.runOnQueue(.main)

    AsyncFunction("sidebarPages") { (windowId: String) -> String in
      FrameUpdates.readOnMain { NativeSidebar.pages(windowId: windowId) ?? "null" }
    }.runOnQueue(.main)

    #if SOLARA_PROBES
    AsyncFunction("sidebarRealization") { (windowId: String) -> String in
      FrameUpdates.readOnMain {
        guard let pager = NativeSidebar.hosts[windowId]?.view,
          let data = try? JSONSerialization.data(withJSONObject: pager.probeRealization())
        else { return "null" }
        return String(data: data, encoding: .utf8) ?? "null"
      }
    }.runOnQueue(.main)

    AsyncFunction("devSidebarAccessibility") { (windowId: String, key: String, action: String) -> String in
      FrameUpdates.readOnMain {
        let performed = NativeSidebar.hosts[windowId]?.view.current?.probeAccessibility(key: key, action: action) ?? false
        return performed ? "{\"performed\":true}" : "{\"performed\":false}"
      }
    }.runOnQueue(.main)
    #endif

    View(SolaraHostedView.self) {
      Prop("kind") { (view: SolaraHostedView, v: String) in MainActor.assumeIsolated { view.kind = v } }
      Prop("windowId") { (view: SolaraHostedView, v: String) in MainActor.assumeIsolated { view.windowId = v } }
      Prop("active") { (view: SolaraHostedView, v: Bool?) in MainActor.assumeIsolated { view.active = v ?? true } }
      Prop("state") { (view: SolaraHostedView, v: String?) in MainActor.assumeIsolated { view.state = v ?? "" } }

      OnViewDidUpdateProps { (view: SolaraHostedView) in FrameUpdates.readOnMain { view.propsDidUpdate() } }
    }

    #if DEBUG
    AsyncFunction("devUnreadBadgeStats") { () async -> [String: Int] in
      await UnreadBadges.diagnostics()
    }

    AsyncFunction("devTabMemory") { (spec: String?) in
      FrameUpdates.readOnMain { NativeTabMemory.devSet(spec) }
    }.runOnQueue(.main)

    AsyncFunction("devBookmarksBarLayout") { (windowId: String) -> String in
      FrameUpdates.readOnMain { NativeBookmarksBar.devLayoutJSON(windowId: windowId) }
    }.runOnQueue(.main)

    AsyncFunction("devBookmarksBarMenu") { (windowId: String, trigger: String, id: String?) -> String in
      FrameUpdates.readOnMain { NativeBookmarksBar.devMenuJSON(windowId: windowId, trigger: trigger, id: id) }
    }.runOnQueue(.main)

    AsyncFunction("devBookmarksBarChoose") { (windowId: String, trigger: String, id: String?, choiceId: String) -> String in
      FrameUpdates.readOnMain { NativeBookmarksBar.devChooseJSON(windowId: windowId, trigger: trigger, id: id, choiceId: choiceId) }
    }.runOnQueue(.main)

    AsyncFunction("devBookmarksBarKey") { (windowId: String, key: String, id: String?, modifiers: Int, fullKeyboardAccess: Bool) -> String in
      FrameUpdates.readOnMain { NativeBookmarksBar.devKeyJSON(windowId: windowId, key: key, id: id, modifiers: modifiers, fullKeyboardAccess: fullKeyboardAccess) }
    }.runOnQueue(.main)

    AsyncFunction("devBookmarksBarAccessibility") { (windowId: String) -> String in
      FrameUpdates.readOnMain { NativeBookmarksBar.devAccessibilityJSON(windowId: windowId) }
    }.runOnQueue(.main)

    AsyncFunction("devBookmarksBarDrop") { (windowId: String, x: Double, folderId: String?, payload: String) -> String in
      FrameUpdates.readOnMain { NativeBookmarksBar.devDropJSON(windowId: windowId, x: x, folderId: folderId, payload: payload) }
    }.runOnQueue(.main)

    AsyncFunction("devBookmarksBarInput") { (windowId: String, action: String, id: String?, modifiers: Int, x: Double?) -> Bool in
      FrameUpdates.readOnMain { NativeBookmarksBar.devInput(windowId: windowId, action: action, id: id, modifiers: modifiers, x: x) }
    }.runOnQueue(.main)
    #endif

    AsyncFunction("devHost") { (kind: String, windowId: String, on: Bool) -> [String: String] in
      FrameUpdates.readOnMain { DevHost.toggle(kind: kind, windowId: windowId, on: on) }
    }.runOnQueue(.main)
  }
}

private final class HostedSink: @unchecked Sendable {
  weak var module: HostedModule?
  init(_ module: HostedModule) { self.module = module }
}
#endif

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
