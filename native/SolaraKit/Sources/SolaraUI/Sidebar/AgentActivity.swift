import AppKit

@MainActor
public enum AgentActivity {
  private static var tabs: [UUID: String] = [:]
  private static let marks = NSHashTable<AgentMark>.weakObjects()

  public static func begin(tabId: String) -> UUID {
    let token = UUID()
    tabs[token] = tabId
    refresh(tabId)
    return token
  }

  public static func end(_ token: UUID) {
    if let tabId = tabs.removeValue(forKey: token) { refresh(tabId) }
  }

  static func observe(_ mark: AgentMark) {
    marks.add(mark)
    mark.isHidden = !tabs.values.contains { $0 == mark.tabId }
  }

  private static func refresh(_ tabId: String) {
    for mark in marks.allObjects where mark.tabId == tabId {
      mark.isHidden = !tabs.values.contains(tabId)
    }
  }
}

@MainActor
final class AgentMark: NSImageView {
  var tabId: String? {
    didSet {
      if oldValue != tabId { AgentActivity.observe(self) }
    }
  }

  override init(frame: NSRect) {
    super.init(frame: frame)
    isHidden = true
    image = NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: "Agent active")
    contentTintColor = .white
    wantsLayer = true
    layer?.backgroundColor = NSColor.systemBlue.cgColor
    layer?.cornerRadius = 6
    toolTip = "Agent active"
    setAccessibilityLabel("Agent active")
  }

  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  func place(on icon: NSView) {
    frame = NSRect(x: icon.frame.minX - 4, y: icon.frame.minY - 4, width: 12, height: 12)
  }
}
