import AppKit
import Testing
@testable import SolaraUI

@MainActor
struct ToolbarViewTests {
  @Test func unpinnedPopupUsesThePanesSyntheticAnchor() {
    let toolbar = ToolbarView(frame: CGRect(x: 0, y: 0, width: 300, height: 42))
    var state = ToolbarWebKitPillTests.state(extensions: "")
    state.inSplit = true
    toolbar.update(state)
    toolbar.layoutSubtreeIfNeeded()
    #expect(toolbar.extensionAnchor("unpinned", fallback: false) == nil)
    let anchor = toolbar.extensionAnchor("unpinned", fallback: true)
    #expect(anchor?.maxX == 292)
    #expect(anchor?.size == CGSize(width: 28, height: 28))
  }

  @Test func exactAnchorWinsOverOverflow() {
    let toolbar = ToolbarView(frame: CGRect(x: 0, y: 0, width: 300, height: 42))
    toolbar.update(ToolbarWebKitPillTests.state(extensions:
      #"{"id":"ext:a","icon":"puzzlepiece","anchor":"a"},{"id":"ext-overflow","icon":"ellipsis","anchor":"*"}"#))
    toolbar.layoutSubtreeIfNeeded()
    let exact = toolbar.extensionAnchor("a", fallback: true)
    let overflow = toolbar.extensionAnchor("other", fallback: true)
    #expect(exact != nil && overflow != nil && exact != overflow)
    #expect(toolbar.extensionAnchor("a", fallback: false) == exact)
  }

  @Test func switchingTabsReusesNavigationButtonsAndInvalidatesOldActions() throws {
    let toolbar = ToolbarView(frame: CGRect(x: 0, y: 0, width: 300, height: 42))
    var state = ToolbarWebKitPillTests.state(extensions:
      #"{"id":"back","icon":"chevron.left"},{"id":"ext:a","icon":"puzzlepiece","anchor":"a"}"#)
    state.left = Array((state.extensions ?? []).prefix(1))
    state.extensions = Array((state.extensions ?? []).dropFirst())
    var targets: [String] = []
    toolbar.onClick = { [weak toolbar] _ in targets.append(toolbar?.state?.tabId ?? "") }
    toolbar.update(state)
    let buttons = { toolbar.subviews.flatMap(\.subviews).compactMap { $0 as? ToolbarButtonView } }
    let back = try #require(buttons().first { $0.state.id == "back" })
    let oldBackClick = back.onClick
    let oldExtension = try #require(buttons().first { $0.state.id == "ext:a" })

    state.tabId = "replacement"
    toolbar.update(state)

    #expect(buttons().first { $0.state.id == "back" } === back)
    #expect(oldExtension.superview == nil)
    oldBackClick(ToolbarClick(id: "back", kind: .press))
    oldExtension.onClick(ToolbarClick(id: "ext:a", kind: .menu))
    back.onClick(ToolbarClick(id: "back", kind: .press))
    #expect(targets == ["replacement"])
  }

  @Test(arguments: [false, true])
  func switchingTabsRebindsAnIdleAddressFieldAndItsActions(clearFirst: Bool) throws {
    let toolbar = ToolbarView(frame: CGRect(x: 0, y: 0, width: 300, height: 42))
    var state = ToolbarWebKitPillTests.state(extensions: #"{"id":"copy","icon":"doc.on.doc"}"#)
    state.url?.hoverButtons = state.extensions ?? []
    state.extensions = []
    var targets: [String] = []
    toolbar.onClick = { [weak toolbar] _ in targets.append(toolbar?.state?.tabId ?? "") }
    toolbar.update(state)
    let field = try #require(ToolbarWebKitPillTests.fieldIn(toolbar))
    let button = try #require(ToolbarWebKitPillTests.buttons(in: field).first)
    let oldFieldClick = field.onClick
    let oldButtonClick = button.onClick

    if clearFirst {
      toolbar.clearPresentation(keepingPassiveControls: true)
      #expect(toolbar.state == nil && toolbar.isHidden)
    }
    state.tabId = "replacement"
    state.url?.host = "replacement.example"
    toolbar.update(state)

    #expect(ToolbarWebKitPillTests.fieldIn(toolbar) === field)
    #expect(ToolbarWebKitPillTests.buttons(in: field).first === button)
    #expect(field.state?.host == "replacement.example")
    let click = ToolbarClick(id: "copy", kind: .press)
    oldFieldClick(click)
    oldButtonClick(click)
    button.onClick(click)
    #expect(targets == ["replacement"])
  }

  @Test func reboundButtonsActOnTheNewTabAndRetiredButtonsDoNothing() throws {
    let toolbar = ToolbarView(frame: CGRect(x: 0, y: 0, width: 300, height: 42))
    var state = ToolbarWebKitPillTests.state(extensions: #"{"id":"ext:a","icon":"puzzlepiece","anchor":"a"}"#)
    var targets: [String] = []
    toolbar.onClick = { [weak toolbar] _ in targets.append(toolbar?.state?.tabId ?? "") }
    toolbar.update(state)
    let first = try #require(toolbar.subviews.flatMap(\.subviews).compactMap { $0 as? ToolbarButtonView }.first)
    toolbar.clearPresentation()
    state.tabId = "replacement"
    toolbar.update(state)
    let replacement = try #require(toolbar.subviews.flatMap(\.subviews).compactMap { $0 as? ToolbarButtonView }.first)
    let click = ToolbarClick(id: "ext:a", kind: .menu)
    first.onClick(click)
    replacement.onClick(click)
    #expect(first !== replacement)
    #expect(targets == ["replacement"])
  }

}
