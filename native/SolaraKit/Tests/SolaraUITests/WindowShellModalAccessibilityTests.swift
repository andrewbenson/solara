import AppKit
import Testing
@testable import SolaraUI

@MainActor
struct WindowShellModalAccessibilityTests {
  @Test func commandPanelAndGuestModalKeepIndependentOwnership() {
    let shell = WindowShellView(windowId: "w")
    shell.setCommandPanelModal(shown: true)
    #expect(shell.modalShown)
    shell.setModal("mainRoot", shown: true)
    shell.setCommandPanelModal(shown: false)
    #expect(shell.modalShown)
    shell.setCommandPanelModal(shown: true)
    shell.setModal("mainRoot", shown: false)
    #expect(shell.modalShown)
    shell.setCommandPanelModal(shown: false)
    #expect(!shell.modalShown)
  }

  @Test func titlebarButtonsLeaveTheWindowTreeDuringAModalAndReturnAfterIt() {
    let shell = WindowShellView(windowId: "w")
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
    shell.mount(.react, root)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: true)
    window.isReleasedWhenClosed = false
    window.contentView?.addSubview(shell)
    let cells = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0)?.cell }
    let zoomChild = window.standardWindowButton(.zoomButton)?.accessibilityChildren()?.first as? NSObject
    #expect(cells.count == 3)
    #expect(zoomChild != nil)
    #expect(cells.allSatisfy { reachable($0, from: window) })
    #expect(shell.accessibilityReach()["titlebar"] == 3)
    #expect(zoomChild.map { reachable($0, from: window) } == true)
    shell.setModal("mainRoot", shown: true)
    #expect(cells.allSatisfy { !reachable($0, from: window) })
    #expect(shell.accessibilityReach()["titlebar"] == nil)
    #expect(zoomChild.map { !reachable($0, from: window) } == true)
    shell.removeFromSuperview()
    #expect(cells.allSatisfy { reachable($0, from: window) })
    window.contentView?.addSubview(shell)
    #expect(cells.allSatisfy { !reachable($0, from: window) })
    shell.setModal("mainRoot", shown: false)
    #expect(cells.allSatisfy { reachable($0, from: window) })
    #expect(shell.accessibilityReach()["titlebar"] == 3)
    #expect(zoomChild.map { reachable($0, from: window) } == true)
  }

  @Test func aModalKeepsTheOverlayReachableAndHidesTheLayersUnderTheMainRoot() {
    let shell = WindowShellView(windowId: "w")
    shell.frame = NSRect(x: 0, y: 0, width: 500, height: 400)
    let root = NSView(frame: shell.bounds)
    shell.mount(.react, root)
    let card = NSButton(title: "Card", target: nil, action: nil)
    card.frame = NSRect(x: 200, y: 200, width: 100, height: 30)
    shell.card.addSubview(card)
    let panel = NSButton(title: "Panel", target: nil, action: nil)
    panel.frame = NSRect(x: 20, y: 20, width: 100, height: 30)
    shell.overlay.addSubview(panel)
    let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView?.addSubview(shell)
    shell.layoutSubtreeIfNeeded()
    #expect(reachable(card.cell!, from: window))
    #expect(reachable(panel.cell!, from: window))
    shell.setCommandPanelModal(shown: true)
    #expect(!reachable(card.cell!, from: window))
    #expect(reachable(panel.cell!, from: window))
    #expect(shell.accessibilityReach()["overlay"] != nil)
    #expect(shell.accessibilityReach()["card"] == nil)
    shell.setCommandPanelModal(shown: false)
    #expect(reachable(card.cell!, from: window))
  }

  @Test(arguments: ["command", "extensionSheet", "bookmarkForm", "createProfile", "onboarding"])
  func nativeModalIsolatesTheWindow(owner: String) {
    let shell = WindowShellView(windowId: "w")
    checkModal(shell, background: shell.card, overlay: shell.overlay) { shown in
      if owner == "command" { shell.setCommandPanelModal(shown: shown) }
      else { shell.setModal(owner, shown: shown) }
    }
  }

  @Test func littlePanelIsolatesTheWindow() {
    let shell = LittleSolaraShellView(windowId: "little")
    let page = NSView()
    shell.mount(.page, page)
    checkModal(shell, background: page, overlay: shell.overlay, show: shell.setCommandPanelModal)
  }

  @Test func modalExcludesOtherOverlayControls() {
    let shell = WindowShellView(windowId: "w")
    shell.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    let window = NSWindow(contentRect: shell.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView?.addSubview(shell)
    let other = NSTextField(frame: NSRect(x: 30, y: 80, width: 130, height: 28))
    let panel = NSView(frame: shell.bounds)
    panel.identifier = .shellModal
    let field = NSTextField(frame: NSRect(x: 30, y: 20, width: 100, height: 28))
    panel.addSubview(field)
    shell.overlay.addSubview(other)
    shell.overlay.addSubview(panel)
    window.makeFirstResponder(other)
    shell.setModal("sheet", shown: true)
    #expect(!reachable(other.cell!, from: window))
    #expect(reachable(field.cell!, from: window))
    #expect(other.currentEditor() != nil)
    let alert = MeetingAlertFrameView(frame: NSRect(x: 200, y: 120, width: 300, height: 100))
    let join = NSButton(title: "Join", target: nil, action: nil)
    join.frame = alert.bounds
    alert.addSubview(join)
    shell.overlay.addSubview(alert)
    shell.layoutSubtreeIfNeeded()
    #expect(reachable(join.cell!, from: window))
    #expect(reachable(field.cell!, from: window))
    alert.model.onEvent(.height(100))
    let point = window.convertPoint(toScreen: join.convert(NSPoint(x: 50, y: 50), to: nil))
    #expect(shell.accessibilityHitTest(point) as? NSObject === join.cell)
    alert.isHidden = true
    #expect(!reachable(join.cell!, from: window))
    shell.setModal("sheet", shown: false)
    #expect(other.currentEditor() != nil)
  }

  private func checkModal(_ shell: NSView, background: NSView, overlay: NSView, show: (Bool) -> Void) {
    shell.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    let window = NSWindow(contentRect: shell.frame, styleMask: [.titled, .closable], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView?.addSubview(shell)
    let field = NSTextField(frame: NSRect(x: 30, y: 80, width: 130, height: 28))
    background.addSubview(field)
    let panel = NSTextField(frame: NSRect(x: 30, y: 20, width: 100, height: 28))
    overlay.addSubview(panel)
    shell.layoutSubtreeIfNeeded()
    window.makeFirstResponder(field)
    let point = window.convertPoint(toScreen: field.convert(NSPoint(x: 10, y: 10), to: nil))
    let hit = window.accessibilityHitTest(point) as? NSObject
    #expect(hit === field.cell)
    #expect(reachable(field.cell!, from: window))
    for _ in 0..<2 {
      show(true)
      #expect(!reachable(field.cell!, from: window))
      #expect(reachable(panel.cell!, from: window))
      #expect(!reachable(window.standardWindowButton(.closeButton)!.cell!, from: window))
      #expect(window.accessibilityHitTest(point) as? NSObject !== hit)
      #expect(shell.accessibilityHitTest(point) as? NSObject !== hit)
      #expect(field.currentEditor() != nil)
      window.makeFirstResponder(panel)
      #expect(panel.currentEditor() != nil)
      show(false)
      #expect(window.accessibilityHitTest(point) as? NSObject === hit)
      #expect(reachable(field.cell!, from: window))
      #expect(panel.currentEditor() != nil)
      window.makeFirstResponder(field)
    }
  }

  private func reachable(_ target: NSObject, from window: NSWindow) -> Bool {
    var queue: [Any] = window.accessibilityChildren() ?? []
    while !queue.isEmpty {
      let element = queue.removeFirst()
      if let object = element as? NSObject, object === target { return true }
      queue += (element as? NSAccessibilityProtocol)?.accessibilityChildren() ?? []
    }
    return false
  }
}
