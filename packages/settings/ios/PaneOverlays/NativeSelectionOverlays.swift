import AppKit
import SolaraUI

@MainActor
final class NativeSelectionOverlays {
  private(set) var bars: [String: SelectionBarView] = [:]

  func update(_ tabId: String, shown: Bool, theme: [String: Any], slot: NSView) {
    guard shown, let state = NativeSelectionTools.state(tabId, theme: theme) else {
      bars.removeValue(forKey: tabId)?.removeFromSuperview()
      return
    }
    let bar: SelectionBarView
    if let existing = bars[tabId] {
      bar = existing
    } else {
      bar = SelectionBarView(frame: .zero)
      bar.autoresizingMask = [.width, .height]
      bar.onSearch = { click in
        NativeSelectionTools.search(tabId, click: ["metaKey": click.meta, "shiftKey": click.shift, "altKey": click.alt])
      }
      bars[tabId] = bar
    }
    if bar.superview !== slot { slot.addSubview(bar) }
    if bar.frame != slot.bounds { bar.frame = slot.bounds }
    if bar.state != state { bar.update(state) }
  }

  func retainOnly(_ visible: Set<String>) {
    for id in bars.keys where !visible.contains(id) { bars.removeValue(forKey: id)?.removeFromSuperview() }
  }
}
