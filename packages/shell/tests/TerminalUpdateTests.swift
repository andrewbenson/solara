import XCTest
@testable import SolaraShellCore

final class TerminalUpdateTests: XCTestCase {
  func testNotes() {
    let notes = TerminalNotes("**Try [tabs](https://example.org).**\n\n## New\n- **Use `tabs`.** Details\n- **Hi\u{1b}\u{202e}!**")
    XCTAssertEqual(notes?.headline, "Try tabs.")
    XCTAssertEqual(notes?.highlights, ["Use tabs.", "Hi!"])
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
