import Testing
@testable import SolaraModel

@Suite struct ReactNativeLaunchTests {
  @Test func reactNativeStartsUnlessTheSwitchIsZero() {
    #expect(ReactNativeLaunch.starts(environment: [:]))
    #expect(ReactNativeLaunch.starts(environment: ["SOLARA_REACT_NATIVE": "1"]))
    #expect(ReactNativeLaunch.starts(environment: ["SOLARA_REACT_NATIVE": ""]))
    #expect(!ReactNativeLaunch.starts(environment: ["SOLARA_REACT_NATIVE": "0"]))
  }

  @Test func theSwitchIsNamedForTheEnvironment() {
    #expect(ReactNativeLaunch.variable == "SOLARA_REACT_NATIVE")
  }
}
