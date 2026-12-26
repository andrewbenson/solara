import AppKit
import Testing

@MainActor
@Test func dialogsFollowTabVisibilityAndDocument() {
  let dialogs = WebKitDialogs()
  var replies: [Bool] = []
  var callbacks: [(Bool) -> Void] = []
  let present: WebKitDialogs.Present = { _, callback in callbacks.append(callback) }
  dialogs.enqueue(NSAlert()) { replies.append($0) }
  #expect(replies.isEmpty)
  dialogs.show(using: present)
  dialogs.show(using: nil)
  callbacks[0](true)
  #expect(replies.isEmpty)
  dialogs.show(using: present)
  callbacks[1](true)
  callbacks[1](false)
  dialogs.enqueue(NSAlert()) { replies.append($0) }
  dialogs.enqueue(NSAlert()) { replies.append($0) }
  dialogs.reset()
  callbacks[2](true)
  #expect(replies == [true, false, false])
}

@MainActor
@Test func pageInputRestartsDialogCountAndNavigationClearsSuppression() {
  let dialogs = WebKitDialogs()
  var offers: [Bool] = []
  var replies: [Bool] = []
  dialogs.show { alert, reply in
    offers.append(alert.showsSuppressionButton)
    if alert.showsSuppressionButton { alert.suppressionButton?.state = .on }
    reply(true)
  }
  func send() { dialogs.enqueue(NSAlert()) { replies.append($0) } }
  send()
  dialogs.pageInput()
  for _ in 0..<4 { send() }
  dialogs.reset()
  send()
  #expect(offers == [false, false, false, true, false])
  #expect(replies == [true, true, true, true, false, true])
}
