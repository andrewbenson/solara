import XCTest
@testable import SolaraShellCore

final class ShortcutPrecedenceTests: XCTestCase {
  func standard(_ id: String, _ command: String? = nil) -> ShortcutPrecedence {
    ShortcutPrecedence.standard(shortcutId: id, command: command ?? id)
  }

  func testTabAndProfileNavigationGoesToSolaraFirst() {
    for id in ["nextTab", "previousTab", "newTab", "closeTab", "reopenClosedTab", "newWindow", "newIncognitoWindow", "selectLastTab", "nextProfile", "previousProfile"] {
      XCTAssertEqual(standard(id), .solara, id)
    }
    XCTAssertEqual(standard("selectTab:3", "selectTab"), .solara)
    XCTAssertEqual(standard("tabSwitcher:forward", "tabSwitcher"), .solara)
    XCTAssertEqual(standard("switchProfile:p-work", "switchProfile"), .solara)
    XCTAssertEqual(standard("newWindow:p-work", "newWindow"), .solara)
  }

  func testQuitAndCloseWindowGoToSolaraFirst() {
    XCTAssertEqual(ShortcutPrecedence.standard(shortcutId: "std:quit:", command: nil), .solara)
    XCTAssertEqual(ShortcutPrecedence.standard(shortcutId: "std:closeWindow:", command: nil), .solara)
  }

  func testCommandBarGoesToSolaraFirstUnlessTheUserChoosesOtherwise() {
    XCTAssertEqual(standard("focusCommandBar"), .solara)
    XCTAssertFalse(ShortcutPrecedence.isFixed(shortcutId: "focusCommandBar", command: "focusCommandBar"))
    for choice in ShortcutPrecedence.allCases {
      XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: "focusCommandBar", command: "focusCommandBar", chosen: ["focusCommandBar": choice.rawValue]), choice)
    }
    XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: "focusCommandBar", command: "focusCommandBar", chosen: [:]), .solara)
  }

  func testKeysAppsReuseAreShared() {
    for id in ["toggleSidebar", "findInPage", "findNext", "findPrevious", "useSelectionForFind", "jumpToSelection", "togglePinnedRow"] {
      XCTAssertEqual(standard(id), .both, id)
    }
  }

  func testEverythingElseKeepsGoingToTheWebsiteFirst() {
    for id in ["back", "forward", "reload", "print", "openFile", "zoomIn", "devTools", "searchTabs", "copyUrl"] {
      XCTAssertEqual(standard(id), .website, id)
    }
    for id in ["std:copy:", "std:paste:", "std:cut:", "std:selectAll:", "std:undo:", "std:redo:", "std:hide:", "std:checkForUpdates:"] {
      XCTAssertEqual(ShortcutPrecedence.standard(shortcutId: id, command: nil), .website, id)
    }
  }

  func testTheOldReservedShortcutsStaySolaraWhateverIsChosen() {
    let chosen = ["nextTab": "website", "closeTab": "both", "newWindow": "website", "std:quit:": "website", "std:closeWindow:": "both", "tabSwitcher:forward": "website"]
    for (id, command) in [("nextTab", "nextTab"), ("closeTab", "closeTab"), ("newWindow", "newWindow"), ("tabSwitcher:forward", "tabSwitcher")] {
      XCTAssertTrue(ShortcutPrecedence.isFixed(shortcutId: id, command: command), id)
      XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: id, command: command, chosen: chosen), .solara, id)
    }
    for id in ["std:quit:", "std:closeWindow:"] {
      XCTAssertTrue(ShortcutPrecedence.isFixed(shortcutId: id, command: nil), id)
      XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: id, command: nil, chosen: chosen), .solara, id)
    }
    XCTAssertFalse(ShortcutPrecedence.isFixed(shortcutId: "nextProfile", command: "nextProfile"))
    XCTAssertFalse(ShortcutPrecedence.isFixed(shortcutId: "std:copy:", command: nil))
  }

  func testAChoiceOverridesTheStandard() {
    let chosen = ["nextProfile": "website", "findInPage": "solara", "back": "both"]
    XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: "nextProfile", command: "nextProfile", chosen: chosen), .website)
    XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: "findInPage", command: "findInPage", chosen: chosen), .solara)
    XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: "back", command: "back", chosen: chosen), .both)
    XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: "previousProfile", command: "previousProfile", chosen: chosen), .solara)
  }

  func testAChoiceIsPerShortcutNotPerCommand() {
    let chosen = ["selectTab:3": "website"]
    XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: "selectTab:3", command: "selectTab", chosen: chosen), .website)
    XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: "selectTab:4", command: "selectTab", chosen: chosen), .solara)
  }

  func testAnUnknownChoiceFallsBackToTheStandard() {
    let chosen = ["nextProfile": "sometimes"]
    XCTAssertEqual(ShortcutPrecedence.resolve(shortcutId: "nextProfile", command: "nextProfile", chosen: chosen), .solara)
  }
}

extension ShortcutPrecedenceTests {
  func testOverridesReserveOnlyLiveCommandsAndClearEveryAlias() {
    let settings = MenuShortcutSettings(
      overrides: [("findInPage", []), ("findNext", ["F", "command"]), ("missing", ["g", "command"])],
      precedence: [("findNext", "website")]
    )
    let reserved = settings.reserved(liveIds: ["findInPage", "findNext", "findPrevious"]) { key, modifiers in
      key.lowercased() + modifiers.joined()
    }
    XCTAssertEqual(reserved, ["fcommand"])
    XCTAssertEqual(settings.binding(id: "findInPage", carriesOverride: false, defaultBinding: ["g", "command"], defaultCombo: "gcommand", reserved: reserved), [])
    XCTAssertEqual(settings.binding(id: "findPrevious", carriesOverride: true, defaultBinding: ["f", "command"], defaultCombo: "fcommand", reserved: reserved), [])
    XCTAssertEqual(settings.binding(id: "findNext", carriesOverride: true, defaultBinding: ["g", "command"], defaultCombo: "gcommand", reserved: reserved), ["F", "command"])
    XCTAssertEqual(settings.precedence(id: "findNext", command: "findNext"), .website)
  }
}
