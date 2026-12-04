import Testing
@testable import SolaraSync

struct NativeSyncSelectionTests {
  @Test(arguments: [nil, "", "stable", "nightly", "Nightly"] as [String?])
  func environmentOverrideAndChannelDefault(channel: String?) {
    #expect(NativeSyncSelection.resolve(override: "1", channel: channel))
    #expect(!NativeSyncSelection.resolve(override: "0", channel: channel))
    #expect(!NativeSyncSelection.resolve(override: "", channel: channel))
    #expect(!NativeSyncSelection.resolve(override: "true", channel: channel))
    #expect(NativeSyncSelection.resolve(override: nil, channel: channel) == (channel == "nightly"))
  }
}
