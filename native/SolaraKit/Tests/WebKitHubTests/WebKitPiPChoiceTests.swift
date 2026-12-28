import Testing

struct WebKitPiPChoiceTests {
  @Test func activeFrameWinsThenPlaybackSoundAndArea() throws {
    let active = try #require(WebKitPiPChoice(["frame": "active", "active": true]))
    let ranked = try [(0, 500.0), (1, 200.0), (2, 50.0), (2, 100.0)].map { rank, area in
      try #require(WebKitPiPChoice(["frame": "frame", "rank": rank, "area": area]))
    }
    #expect((ranked + [active]).reversed().sorted() == ranked + [active])
    #expect(active.active)
    #expect(!ranked[0].active)
    #expect(WebKitPiPChoice(nil) == nil)
    #expect(WebKitPiPChoice(["frame": "empty", "area": 0.0, "rank": 1]) == nil)
  }
}
