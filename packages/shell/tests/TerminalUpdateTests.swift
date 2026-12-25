import XCTest
@testable import SolaraShellCore

final class TerminalUpdateTests: XCTestCase {
  func testNotes() {
    let notes = TerminalNotes("**Try [tabs](https://example.org).**\n\n## New\n- **Use `tabs`.** Details\n- **Hi\u{1b}\u{202e}!**\n- **Quicker too,** for example")
    XCTAssertEqual(notes?.headline, "Try tabs.")
    XCTAssertEqual(notes?.highlights, ["Use tabs.", "Hi!", "Quicker too"])
    for input in [nil, "", "<html>", "**unfinished", "**<img>**"] {
      XCTAssertNil(TerminalNotes(input))
    }
  }

  func testBounds() {
    let long = String(repeating: "a", count: 500)
    let notes = TerminalNotes("**\(long)**" + String(repeating: "\n- **\(long)**", count: 10))
    XCTAssertEqual(notes?.headline.count, 160)
    XCTAssertEqual(notes?.highlights.map(\.count), Array(repeating: 120, count: 5))
  }

  func testAboutProgressUsesTheCurrentPhaseOnly() {
    var value = TerminalProgress()
    XCTAssertNil(value.percent)
    value.begin()
    value.receive(62)
    XCTAssertNil(value.percent)
    value.total = 100
    XCTAssertEqual(value.percent, 62)
    value.unpack(0.25)
    XCTAssertEqual(value.percent, 25)
    value.begin()
    XCTAssertNil(value.percent)
    value.total = 0
    XCTAssertNil(value.percent)
  }

  func testProgress() {
    var value = TerminalProgress()
    XCTAssertNil(value.received)
    value.begin()
    value.receive(5)
    XCTAssertEqual(value.received, 5)
    XCTAssertNil(value.total)
    value.total = 8
    value.receive(6)
    XCTAssertEqual(value.received, 8)
    value.unpack(1.2)
    XCTAssertEqual(value.fraction, 1)
    value.begin()
    XCTAssertEqual(value.received, 0)
    XCTAssertNil(value.fraction)
    XCTAssertNil(value.total)
  }
}
