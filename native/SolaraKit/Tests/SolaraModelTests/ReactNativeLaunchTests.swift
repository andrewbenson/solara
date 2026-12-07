import Testing
@testable import SolaraModel

@Suite struct ReactNativeLaunchTests {
  @Test func onlyExplicitOptInStartsReactNative() {
    for layout in [nil, "0", "1"] {
      for pool in [nil, "0", "1"] {
        var environment: [String: String] = [:]
        environment["SOLARA_NATIVE_WINDOW_LAYOUT"] = layout
        environment["SOLARA_TAB_POOL"] = pool
        for value in [nil, "", "0", "on", "1"] {
          environment[ReactNativeLaunch.variable] = value
          #expect(ReactNativeLaunch.starts(environment: environment, safeMode: false) == (value == "1"))
          #expect(!ReactNativeLaunch.starts(environment: environment, safeMode: true))
        }
      }
    }
  }

  @Test func theSwitchIsNamedForTheEnvironment() {
    #expect(ReactNativeLaunch.variable == "SOLARA_REACT_NATIVE")
  }
}
