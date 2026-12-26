#if os(macOS)
import AppKit
import SolaraStore
import Testing

@MainActor @Test func secretClipboardExpiresOnlyItsOwnWrite() throws {
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  var timers = [@MainActor @Sendable () -> Void]()
  for value in ["first", "second"] {
    let written = SecretClipboard.copySecret(value, to: board) { seconds, clear in
      #expect(seconds == 90)
      timers.append(clear)
    }
    #expect(written)
    #expect(board.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) == true)
  }
  try #require(timers.count == 2)
  timers[0]()
  #expect(board.string(forType: .string) == "second")
  timers[1]()
  #expect(board.string(forType: .string) == nil)
}
#endif
