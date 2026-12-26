#if os(macOS)
import AppKit

@MainActor public enum SecretClipboard {
  @discardableResult
  public static func copySecret(_ text: String, to board: NSPasteboard = .general,
    schedule: (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void = { delay, clear in
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { clear() }
    }) -> Bool {
    let item = NSPasteboardItem()
    guard item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")),
      item.setString(text, forType: .string) else { return false }
    board.prepareForNewContents(with: [.currentHostOnly])
    guard board.writeObjects([item]) else { return false }
    let generation = board.changeCount
    schedule(90) {
      if board.changeCount == generation { board.clearContents() }
    }
    return true
  }
}
#endif
