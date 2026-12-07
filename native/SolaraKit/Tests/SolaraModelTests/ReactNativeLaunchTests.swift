import Testing
@testable import SolaraModel

@Suite struct ReactNativeLaunchTests {
  @Test func nativeLayoutDefaultsToNoReactNative() {
    #expect(!ReactNativeLaunch.starts(environment: [:], nativeWindowLayout: true))
    #expect(ReactNativeLaunch.starts(environment: [:], nativeWindowLayout: false))
    #expect(ReactNativeLaunch.starts(environment: ["SOLARA_TAB_POOL": "0"], nativeWindowLayout: true))
    for nativeWindowLayout in [true, false] {
      #expect(ReactNativeLaunch.starts(environment: ["SOLARA_REACT_NATIVE": "1"], nativeWindowLayout: nativeWindowLayout))
      #expect(!ReactNativeLaunch.starts(environment: ["SOLARA_REACT_NATIVE": "0"], nativeWindowLayout: nativeWindowLayout))
    }
  }

  @Test func theSwitchIsNamedForTheEnvironment() {
    #expect(ReactNativeLaunch.variable == "SOLARA_REACT_NATIVE")
  }
}
