import SolaraModel
import Testing

@Test func downloadSourceRequiresWebAddress() {
  for url in ["file:///tmp/a", "data:,a", "about:blank", "solara://version", "https:///a", "custom://host"] {
    let d = Download(json: ["url": .string(url), "state": "failed"])
    #expect(!d.allows(.source))
    #expect(!d.allows(.retry))
    #expect(d.allows(.copy))
  }
  for url in ["HTTP://example.org", "https://example.org/file"] {
    #expect(Download(json: ["url": .string(url)]).allows(.source))
  }
}
