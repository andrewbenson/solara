import Foundation
import SolaraModel
@testable import SolaraStore
import Testing

@Suite struct GroupOfFixtureTests {
  private func session() -> Session {
    Session(state: BrowserState(), memory: StoreMemory(ids: IdSource(launch: "groups")), env: PlainWebAddressing(), config: StoreConfig(), now: 1)
  }

  @Test func groupNamesKeepIpAddressesAndUseTheRegistrableLabel() {
    let s = session()
    #expect(s.autoGroupName([("http://127.0.0.1:9471/d", "")]) == "127.0.0.1")
    #expect(s.autoGroupName([("http://[::1]:8080/", "")]) == "[::1]")
    #expect(s.siteKey("http://10.0.0.2/a") == "10.0.0.2")
    #expect(s.autoGroupName([("https://news.bbc.co.uk/x", "")]) == "Bbc")
  }

  @Test func siteRulesOverrideStreamingDefaultsOnlyForTheExactOrigin() {
    let s = session()
    #expect(s.siteOf("https://www.Netflix.com/watch/1?x=2#y") == "https://www.netflix.com")
    #expect(s.siteOf("http://localhost:8080/a") == "http://localhost:8080")
    #expect(s.siteOf("https://example.com:443/") == "https://example.com")
    #expect(s.siteOf("solara://settings") == nil)
    #expect(s.siteOf("not a url") == nil)
    for url in ["https://www.netflix.com/watch/1", "https://netflix.com/", "https://open.spotify.com/track/1"] {
      #expect(s.protectedVideoSite(url))
    }
    for url in ["https://www.spotify.com/", "https://netflix.com.example.com/", "https://notnetflix.com/", "http://www.netflix.com/"] {
      #expect(!s.protectedVideoSite(url))
    }
    var state = BrowserState()
    state.settings["protectedVideoInWebKit"] = true
    state.settings["websiteEngines"] = ["https://www.netflix.com": "chromium"]
    #expect(s.engineForUrl(state, "https://www.netflix.com/") == "chromium")
    #expect(s.engineForUrl(state, "https://netflix.com/") == "webkit")
    #expect(s.ruleFor(state, "https://netflix.com/") == nil)
  }

  @Test func innermostGroupOfMatchesTheFixtureJavaScriptIsCheckedAgainst() throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Cases/group-of.json")
    let fixture = try JSONValue.parse(Data(contentsOf: url))
    let state = try BrowserState(stateJSON: ["groups": fixture["groups"]!])
    for (tabId, groupId) in fixture["expected"]?.object ?? [:] {
      #expect(Groups.innermostGroupOf(state.groups, tabId)?.id == groupId.string, "\(tabId)")
    }
  }
}
