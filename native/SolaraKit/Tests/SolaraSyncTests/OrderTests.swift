@testable import SolaraSync
import Testing

struct OrderTests {
  @Test func bookmarkPositionsAgreeWithLegacySortingAndDistinguishConcurrentInserts() throws {
    let bookmarks = ["a", "b", "z"].map { (key: $0, id: $0) }
    #expect(try assignPositions(["V", "V"], bookmarks: [bookmarks[0], bookmarks[2]]) == ["V", "V"])
    #expect(try assignPositions([nil]) == ["V"])
    #expect(try assignPositions([nil], bookmarks: [bookmarks[0]]) == ["Va1"])
    #expect(try assignPositions([nil], bookmarks: [bookmarks[2]]) == ["Vz1"])
    let positions = try assignPositions(["V", nil, "V10V"], bookmarks: bookmarks)
    #expect(positions[0] == "V")
    #expect(positions[2] == "V10V")
    #expect(positions[0] < positions[1] && positions[1] < positions[2])
  }

  @Test func anAnchorThatIsNotBase62IsReplacedAsOrderTsReplacesIt() throws {
    let cases: [([String?], [String])] = [
      (["a0", "b", "z", "\u{1F600}", nil, nil], ["J", "b", "z", "zV", "zl", "zt"]),
      (["\u{FFFD}", "m", "\u{e9}", nil], ["O", "m", "t", "x"]),
      ([nil, "a\u{1F600}", "b", "-", "c"], ["J", "S", "b", "bV", "c"]),
      (["V", "\u{1F600}", "V1"], ["V", "V0V", "V1"]),
    ]
    for (existing, expected) in cases {
      #expect(try assignPositions(existing) == expected, "\(existing)")
    }
  }
}
