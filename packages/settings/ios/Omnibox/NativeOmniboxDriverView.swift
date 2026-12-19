#if !SOLARA_NATIVE_ONLY
import AppKit
import ExpoModulesCore
import SolaraShell
import SolaraUI

final class NativeOmniboxDriverView: ExpoView {
  static let events = [
    "onOpen", "onSwitch", "onAction", "onExtension", "onRemoveHistory", "onOpenChip", "onDictate", "onContextMenu",
    "onJourney", "onLatency", "onDriverState", "onDone", "onCancel",
  ]

  let onOpen = EventDispatcher()
  let onSwitch = EventDispatcher()
  let onAction = EventDispatcher()
  let onExtension = EventDispatcher()
  let onRemoveHistory = EventDispatcher()
  let onOpenChip = EventDispatcher()
  let onDictate = EventDispatcher()
  let onContextMenu = EventDispatcher()
  let onJourney = EventDispatcher()
  let onLatency = EventDispatcher()
  let onDriverState = EventDispatcher()
  let onDone = EventDispatcher()
  let onCancel = EventDispatcher()

  private static let views = NSHashTable<NativeOmniboxDriverView>.weakObjects()

  var windowId = ""
  var offline = false
  var driven = false

  var target: NativeOmniboxView? {
    guard let window, let view = NativeOmniboxView.hosts[windowId]?.view, view.window === window else { return nil }
    return view
  }

  var activeBar: OmniboxBarView? {
    guard let target, target.panelShown else { return nil }
    return target.bar
  }

  static func find(windowId: String, window: NSWindow?) -> NativeOmniboxDriverView? {
    guard let window else { return nil }
    return views.allObjects.first { $0.windowId == windowId && $0.window === window }
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { Self.views.add(self) }
    else { Self.views.remove(self) }
    connect()
  }

  func connect() {
    guard let target else { return }
    target.updateDriver()
  }

  func claimFocus(_ generation: Int) -> Bool {
    guard let target, target.panelShown, target.bar.model?.field?.hasFocus == true else { return false }
    FocusMoves.claim(generation, destination: target.bar)
    return true
  }
}
#endif
