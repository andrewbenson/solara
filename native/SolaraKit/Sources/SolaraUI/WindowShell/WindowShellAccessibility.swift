import AppKit

extension WindowShellView {
  public func accessibilityReach(limit: Int = 4000) -> [String: Int] {
    guard let window else { return [:] }
    var counts: [String: Int] = [:]
    var seen = Set<ObjectIdentifier>()
    var queue: [Any] = window.accessibilityChildren() ?? []
    var visited = 0
    while !queue.isEmpty, visited < limit {
      let element = queue.removeFirst()
      guard let object = element as? NSObject, seen.insert(ObjectIdentifier(object)).inserted else { continue }
      visited += 1
      counts[reachedLayer(object), default: 0] += 1
      if let children = (object as? NSAccessibilityProtocol)?.accessibilityChildren() { queue.append(contentsOf: children) }
    }
    if visited >= limit { counts["truncated"] = 1 }
    return counts
  }

  private func reachedLayer(_ element: NSObject) -> String {
    for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      if let button = window?.standardWindowButton(kind), element === button || element === button.cell { return "titlebar" }
    }
    var cursor: Any? = (element as? NSCell)?.controlView ?? element
    while let current = cursor {
      if let view = current as? NSView {
        if !view.isDescendant(of: self) { return "outside:\(type(of: view))" }
        for slot in Slot.allCases { if let mounted = self.view(in: slot), view.isDescendant(of: mounted) { return slot.rawValue } }
        return view.isDescendant(of: hiddenPages) ? "hiddenPages" : "shell"
      }
      cursor = (current as? NSAccessibilityProtocol)?.accessibilityParent()
    }
    return "unparented:\(type(of: element))"
  }
}

public extension NSUserInterfaceItemIdentifier {
  static let shellModal = NSUserInterfaceItemIdentifier("SolaraModal")
}

@MainActor
final class ShellModalAccessibility {
  private static let active = NSMapTable<NSWindow, NSView>.weakToWeakObjects()
  private static var installed: Set<ObjectIdentifier> = []

  private static func routeWindowHits(_ window: NSWindow) {
    let selector = #selector(NSWindow.accessibilityHitTest(_:))
    guard let cls = object_getClass(window), let method = class_getInstanceMethod(cls, selector),
      installed.insert(ObjectIdentifier(cls)).inserted else { return }
    typealias HitTest = @convention(c) (NSWindow, Selector, NSPoint) -> Unmanaged<AnyObject>?
    let original = unsafeBitCast(method_getImplementation(method), to: HitTest.self)
    let hit: @convention(block) (NSWindow, NSPoint) -> AnyObject? = { window, point in
      if let shell = active.object(forKey: window) { return shell.accessibilityHitTest(point) as AnyObject? }
      return original(window, selector, point)?.takeUnretainedValue()
    }
    class_replaceMethod(cls, selector, imp_implementationWithBlock(hit), method_getTypeEncoding(method))
  }

  private weak var titlebarWindow: NSWindow?
  private var titlebarAccessibility: [(button: NSButton, cell: NSCell, accessible: Bool, children: [Any]?)] = []
  private weak var overlay: NSView?

  private var layers: [NSView] {
    guard let overlay, overlay.superview != nil, !overlay.isHidden else { return [] }
    let visible = overlay.subviews.filter { !$0.isHidden }
    guard let index = visible.lastIndex(where: { $0.identifier == .shellModal }) else { return [overlay] }
    return [visible[index]] + visible.dropFirst(index + 1).filter {
      $0 is MeetingAlertFrameView || $0 is TabSearchPanelView || $0 is TabSwitcherPanelView
    }
  }

  var children: [Any] {
    NSAccessibility.unignoredChildren(from: layers)
  }

  func target(at point: NSPoint) -> NSView? {
    let targets = layers
    guard let overlay, let window = overlay.window else { return nil }
    let location = window.convertPoint(fromScreen: point)
    for layer in targets.reversed() {
      if let hit = layer.hitTest(layer.superview?.convert(location, from: nil) ?? location) { return hit }
    }
    return targets.first
  }

  func update(window: NSWindow?, overlay: NSView, shown: Bool) {
    if let titlebarWindow { Self.active.removeObject(forKey: titlebarWindow) }
    if shown, let window, let shell = overlay.superview {
      Self.routeWindowHits(window)
      Self.active.setObject(shell, forKey: window)
    }
    self.overlay = shown ? overlay : nil
    syncTitlebarAccessibility(window: shown ? window : nil)
  }

  private func syncTitlebarAccessibility(window: NSWindow?) {
    for entry in titlebarAccessibility {
      entry.cell.setAccessibilityElement(entry.accessible)
      entry.button.setAccessibilityChildren(entry.children)
    }
    if let titlebarWindow { NSAccessibility.post(element: titlebarWindow, notification: .layoutChanged) }
    titlebarAccessibility.removeAll()
    titlebarWindow = nil
    guard let window else { return }
    titlebarWindow = window
    for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      guard let button = window.standardWindowButton(kind), let cell = button.cell else { continue }
      titlebarAccessibility.append((button, cell, cell.isAccessibilityElement(), button.accessibilityChildren()))
      cell.setAccessibilityElement(false)
      button.setAccessibilityChildren([])
    }
    NSAccessibility.post(element: window, notification: .layoutChanged)
  }
}
