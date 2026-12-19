import Foundation
import Synchronization
import Testing
@testable import SolaraModel

@Suite struct LaunchSwitchesTests {
  func scratchDefaults() -> UserDefaults {
    let name = "LaunchSwitchesTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  @Test func retiredInterfaceSwitchesIgnoreEnvironmentAndDefaults() {
    let names: [LaunchSwitch] = [
      .nativeWindowLayout, .nativeShell, .shellPanes, .nativePagesPool, .shellMainTop,
      .nativeTopStrip, .nativeBookmarksBar, .nativeBookmarks,
    ]
    let defaults = scratchDefaults()
    let disabled = Dictionary(uniqueKeysWithValues: names.map { ($0.rawValue, "0") })
    for name in names { defaults.set("0", forKey: name.rawValue) }
    for distribution in [false, true] {
      let switches = LaunchSwitches(environment: disabled, distribution: distribution)
      for name in names {
        #expect(switches.isOn(name, defaultOn: false))
        #expect(defaults.string(forKey: name.rawValue) == "0")
      }
    }
  }

  @Test func syncRedesignIsAvailableOnlyInScratchDevelopmentInstances() {
    let name = LaunchSwitch.syncRedesign.rawValue
    let defaults = scratchDefaults()
    defaults.set("1", forKey: name)
    for distribution in [false, true] {
      for isolated in [false, true] {
        var env = [name: "1"]
        if isolated { env["SOLARA_DATA_DIR"] = "/tmp/x" }
        let switches = LaunchSwitches(environment: env, distribution: distribution)
        #expect(switches.isOn(.syncRedesign) == (isolated && !distribution))
      }
    }
    #expect(!LaunchSwitches(environment: [:], distribution: false).isOn(.syncRedesign))
  }

  @Test func twoUnfinishedLaunchesTriggerSafeModeWithoutChangingSwitches() {
    for distribution in [false, true] {
      let defaults = scratchDefaults()
      defaults.set("1", forKey: "SOLARA_NATIVE_PAGES_POOL")
      let launch = { LaunchSwitches.launching(environment: [:], defaults: defaults, distribution: distribution, optionHeld: { false }) }
      #expect(launch().countedLaunch)
      #expect(defaults.integer(forKey: LaunchSwitches.failedLaunchesKey) == 1)
      #expect(launch().countedLaunch)
      #expect(defaults.integer(forKey: LaunchSwitches.failedLaunchesKey) == 2)
      let third = launch()
      #expect(third.safeMode && third.safeModeAfterFailedLaunches && third.countedLaunch)
      #expect(third.isOn(.nativeShell) && third.isOn(.nativeTopStrip) && third.isOn(.nativePagesPool))
      #expect(defaults.object(forKey: "SOLARA_NATIVE_SHELL") == nil)
      #expect(defaults.string(forKey: "SOLARA_NATIVE_PAGES_POOL") == "1")
      #expect(defaults.integer(forKey: LaunchSwitches.failedLaunchesKey) == 2)
      #expect((third.safeModeReport ?? "").contains("twice in a row"))
      let fourth = launch()
      #expect(fourth.safeMode && fourth.safeModeAfterFailedLaunches && fourth.countedLaunch)
      #expect(defaults.integer(forKey: LaunchSwitches.failedLaunchesKey) == 2)
      LaunchSwitches.launchSucceeded(defaults: defaults, isolated: false)
      #expect(defaults.object(forKey: LaunchSwitches.failedLaunchesKey) == nil)
      let fifth = launch()
      #expect(!fifth.safeMode && fifth.countedLaunch)
    }
  }

  @Test func launchesStillCountWhenDevelopmentSwitchesAreStoredOff() {
    let defaults = scratchDefaults()
    defaults.set("0", forKey: LaunchSwitch.nativeShell.rawValue)
    let launch = { LaunchSwitches.launching(environment: [:], defaults: defaults, distribution: false, optionHeld: { false }) }
    #expect(launch().countedLaunch)
    #expect(launch().countedLaunch)
    #expect(launch().safeMode)
    #expect(defaults.string(forKey: LaunchSwitch.nativeShell.rawValue) == "0")
  }

  @Test func anIsolatedLaunchNeitherCountsNorAsksForOption() {
    let defaults = scratchDefaults()
    defaults.set("1", forKey: "SOLARA_NATIVE_SHELL")
    var asked = false
    for _ in 0..<3 {
      let switches = LaunchSwitches.launching(environment: ["SOLARA_DATA_DIR": "/tmp/x"], defaults: defaults, distribution: false, optionHeld: { asked = true; return true })
      #expect(switches.isOn(.nativeShell, defaultOn: false))
    }
    #expect(!asked)
    #expect(defaults.object(forKey: LaunchSwitches.failedLaunchesKey) == nil)
    #expect(defaults.string(forKey: "SOLARA_NATIVE_SHELL") == "1")
  }

  @Test func holdingOptionStartsSafeModeForOneLaunchWithoutWritingSwitches() {
    for distribution in [false, true] {
      let defaults = scratchDefaults()
      defaults.set("1", forKey: "SOLARA_NATIVE_PAGES_POOL")
      defaults.set(1, forKey: LaunchSwitches.failedLaunchesKey)
      let held = LaunchSwitches.launching(environment: [:], defaults: defaults, distribution: distribution, optionHeld: { true })
      #expect(held.safeMode && held.countedLaunch && !held.safeModeAfterFailedLaunches)
      #expect(held.isOn(.nativeShell) && held.isOn(.nativePagesPool) && held.isOn(.nativeTopStrip))
      #expect(defaults.object(forKey: "SOLARA_NATIVE_SHELL") == nil)
      #expect(defaults.string(forKey: "SOLARA_NATIVE_PAGES_POOL") == "1")
      #expect(defaults.integer(forKey: LaunchSwitches.failedLaunchesKey) == 2)
      let retry = LaunchSwitches.launching(environment: [:], defaults: defaults, distribution: distribution, optionHeld: { false })
      #expect(retry.safeMode && retry.safeModeAfterFailedLaunches && retry.countedLaunch)
      LaunchSwitches.launchSucceeded(defaults: defaults, isolated: false)
      let next = LaunchSwitches.launching(environment: [:], defaults: defaults, distribution: distribution, optionHeld: { false })
      #expect(!next.safeMode && next.isOn(.nativeShell) && next.countedLaunch)
    }
  }

  @Test func holdingOptionAsksFirstAndOpeningNormallyChangesNothing() {
    let defaults = scratchDefaults()
    var asked = 0
    let declined = LaunchSwitches.launching(
      environment: [:], defaults: defaults, distribution: true, optionHeld: { true }, confirmSafeMode: { asked += 1; return false })
    #expect(asked == 1 && !declined.safeMode && declined.countedLaunch)
    #expect(defaults.object(forKey: "SOLARA_NATIVE_SHELL") == nil)
    let accepted = LaunchSwitches.launching(
      environment: [:], defaults: defaults, distribution: true, optionHeld: { true }, confirmSafeMode: { asked += 1; return true })
    #expect(asked == 2 && accepted.safeMode && accepted.isOn(.nativeShell))
    #expect(defaults.object(forKey: "SOLARA_NATIVE_SHELL") == nil)
    let question = LaunchSwitches.safeModeQuestion()
    #expect(question.title == "Open Solara in safe mode?")
    #expect(question.message.contains("saved session") && question.message.contains("extensions"))
  }

  @Test func aScratchSuiteLetsAnIsolatedDevelopmentInstanceCount() {
    let defaults = scratchDefaults()
    defaults.set("1", forKey: "SOLARA_NATIVE_SHELL")
    let env = ["SOLARA_BACKGROUND": "1", "SOLARA_DATA_DIR": "/tmp/x", LaunchSwitches.defaultsVariable: "scratch"]
    let switches = LaunchSwitches.launching(environment: env, defaults: defaults, distribution: false, optionHeld: { false })
    #expect(switches.isolated && switches.usesDefaults && switches.defaultsSuite == "scratch")
    #expect(switches.isOn(.nativeShell, defaultOn: false))
    #expect(switches.countedLaunch)
    _ = LaunchSwitches.launching(environment: env, defaults: defaults, distribution: false, optionHeld: { false })
    #expect(LaunchSwitches.launching(environment: env, defaults: defaults, distribution: false, optionHeld: { false }).safeModeAfterFailedLaunches)
  }

  @Test func aDistributionBuildRefusesTheScratchSuite() {
    let defaults = scratchDefaults()
    defaults.set("1", forKey: "SOLARA_NATIVE_SHELL")
    let env = ["SOLARA_BACKGROUND": "1", LaunchSwitches.defaultsVariable: "scratch"]
    let switches = LaunchSwitches.launching(environment: env, defaults: defaults, distribution: true, optionHeld: { false })
    #expect(switches.defaultsSuite == nil && !switches.usesDefaults)
    #expect(switches.isOn(.nativeShell, defaultOn: false))
    #expect(defaults.object(forKey: LaunchSwitches.failedLaunchesKey) == nil)
  }

  static let safeModeToken = "6F1C2B9E-4D0A-4E57-9B1F-3A8C5D2E7F10"
  static let tokenEnvironment = [LaunchSwitches.safeModeRequestVariable: safeModeToken]

  @Test func aSafeModeRequestWithItsTokenOpensThatLaunchInSafeModeOnceWithoutAskingAboutOption() {
    for distribution in [false, true] {
      let defaults = scratchDefaults()
      LaunchSwitches.requestSafeMode(token: Self.safeModeToken, defaults: defaults)
      var asked = false
      let requested = LaunchSwitches.launching(
        environment: Self.tokenEnvironment, defaults: defaults, distribution: distribution, optionHeld: { asked = true; return true })
      #expect(!asked)
      #expect(requested.safeMode && requested.safeModeRequestedAfterFailedOpen && requested.countedLaunch)
      #expect(!requested.safeModeAfterFailedLaunches)
      #expect((requested.safeModeReport ?? "").contains("Open in Safe Mode"))
      #expect(defaults.object(forKey: LaunchSwitches.safeModeRequestKey) == nil)
      #expect(defaults.integer(forKey: LaunchSwitches.failedLaunchesKey) == 2)
      LaunchSwitches.launchSucceeded(defaults: defaults, isolated: false)
      let again = LaunchSwitches.launching(environment: Self.tokenEnvironment, defaults: defaults, distribution: distribution, optionHeld: { false })
      #expect(!again.safeMode && !again.safeModeRequestedAfterFailedOpen && again.countedLaunch)
    }
  }

  @Test func aSafeModeRequestWithoutItsTokenIsRemovedWithoutEffect() {
    let environments: [[String: String]] = [
      [:],
      [LaunchSwitches.safeModeRequestVariable: ""],
      [LaunchSwitches.safeModeRequestVariable: "9A0B1C2D-0000-4000-8000-000000000000"],
      [LaunchSwitches.safeModeRequestVariable: Self.safeModeToken.lowercased()],
    ]
    for environment in environments {
      let defaults = scratchDefaults()
      LaunchSwitches.requestSafeMode(token: Self.safeModeToken, defaults: defaults)
      let switches = LaunchSwitches.launching(environment: environment, defaults: defaults, distribution: false, optionHeld: { false })
      #expect(!switches.safeMode && !switches.safeModeRequestedAfterFailedOpen && switches.countedLaunch, "\(environment)")
      #expect(defaults.object(forKey: LaunchSwitches.safeModeRequestKey) == nil, "\(environment)")
      #expect(defaults.integer(forKey: LaunchSwitches.failedLaunchesKey) == 1, "\(environment)")
    }
  }

  @Test func takingTheRequestRemovesTheTokenFromThisProcessEnvironmentMatchedOrNot() {
    for matching in [true, false] {
      let defaults = scratchDefaults()
      LaunchSwitches.requestSafeMode(token: Self.safeModeToken, defaults: defaults)
      let carried = matching ? Self.safeModeToken : "9A0B1C2D-0000-4000-8000-000000000000"
      setenv(LaunchSwitches.safeModeRequestVariable, carried, 1)
      let taken = LaunchSwitches.takeSafeModeRequest(environment: [LaunchSwitches.safeModeRequestVariable: carried], defaults: defaults)
      #expect(taken == matching)
      #expect(getenv(LaunchSwitches.safeModeRequestVariable) == nil, "matching: \(matching)")
    }
  }

  @Test func anEmptyStoredTokenNeverMatches() {
    let defaults = scratchDefaults()
    LaunchSwitches.requestSafeMode(token: "", defaults: defaults)
    let switches = LaunchSwitches.launching(
      environment: [LaunchSwitches.safeModeRequestVariable: ""], defaults: defaults, distribution: false, optionHeld: { false })
    #expect(!switches.safeMode && !switches.safeModeRequestedAfterFailedOpen)
    #expect(defaults.object(forKey: LaunchSwitches.safeModeRequestKey) == nil)
  }

  @Test func aTokenWithNothingStoredDoesNothing() {
    let defaults = scratchDefaults()
    let switches = LaunchSwitches.launching(environment: Self.tokenEnvironment, defaults: defaults, distribution: false, optionHeld: { false })
    #expect(!switches.safeMode && !switches.safeModeRequestedAfterFailedOpen && switches.countedLaunch)
  }

  @Test func onlyACountedLaunchTakesTheSafeModeRequest() {
    let defaults = scratchDefaults()
    LaunchSwitches.requestSafeMode(token: Self.safeModeToken, defaults: defaults)
    let uncounted = LaunchSwitches.launching(
      environment: Self.tokenEnvironment, defaults: defaults, distribution: false, optionHeld: { false }, counting: false)
    #expect(!uncounted.safeMode)
    #expect(defaults.string(forKey: LaunchSwitches.safeModeRequestKey) == Self.safeModeToken)
    let isolated = LaunchSwitches.launching(
      environment: Self.tokenEnvironment.merging(["SOLARA_DATA_DIR": "/tmp/x"]) { $1 }, defaults: defaults, distribution: false,
      optionHeld: { false })
    #expect(!isolated.safeMode && !isolated.usesDefaults)
    #expect(defaults.string(forKey: LaunchSwitches.safeModeRequestKey) == Self.safeModeToken)
    let suite = Self.tokenEnvironment.merging(["SOLARA_BACKGROUND": "1", "SOLARA_DATA_DIR": "/tmp/x", LaunchSwitches.defaultsVariable: "scratch"]) { $1 }
    let counted = LaunchSwitches.launching(environment: suite, defaults: defaults, distribution: false, optionHeld: { false })
    #expect(counted.safeMode && counted.safeModeRequestedAfterFailedOpen)
    #expect(defaults.object(forKey: LaunchSwitches.safeModeRequestKey) == nil)
  }

  @Test func theOptionQuestionIsSkippedOnlyWhenTheLaunchCarriesTheStoredToken() {
    let defaults = scratchDefaults()
    LaunchSwitches.requestSafeMode(token: Self.safeModeToken, defaults: defaults)
    var asked = 0
    let matching = LaunchSwitches.safeModeAnswer(
      environment: Self.tokenEnvironment, defaults: defaults, distribution: false, optionHeld: { asked += 1; return true },
      confirm: { asked += 1; return true })
    #expect(matching == nil)
    #expect(asked == 0)
    for environment in [[:], [LaunchSwitches.safeModeRequestVariable: "another"]] as [[String: String]] {
      var confirmed = 0
      let answer = LaunchSwitches.safeModeAnswer(
        environment: environment, defaults: defaults, distribution: false, optionHeld: { true }, confirm: { confirmed += 1; return true })
      #expect(answer == true, "\(environment)")
      #expect(confirmed == 1, "\(environment)")
    }
    let nothingStored = scratchDefaults()
    let held = LaunchSwitches.safeModeAnswer(
      environment: Self.tokenEnvironment, defaults: nothingStored, distribution: false, optionHeld: { true }, confirm: { false })
    #expect(held == false)
    #expect(defaults.string(forKey: LaunchSwitches.safeModeRequestKey) == Self.safeModeToken)
  }

  @Test func theOptionQuestionIsAskedWithoutHoldingTheSwitchLock() {
    let cell = Mutex<LaunchSwitches?>(nil)
    let defaults = scratchDefaults()
    var lockFreeWhileAsking: [Bool] = []
    var answers: [Bool?] = []
    let build: (Bool?) -> LaunchSwitches = { answer in
      answers.append(answer)
      return LaunchSwitches.launching(
        environment: [:], defaults: defaults, distribution: true, optionHeld: { answer != nil }, confirmSafeMode: { answer ?? false })
    }
    let first = LaunchSwitches.resolve(cell, ask: {
      lockFreeWhileAsking.append(cell.withLockIfAvailable { _ in true } ?? false)
      return true
    }, build: build)
    #expect(lockFreeWhileAsking == [true])
    #expect(answers == [true])
    #expect(first.safeMode && first.isOn(.nativeShell))
    #expect(defaults.object(forKey: "SOLARA_NATIVE_SHELL") == nil)
    let again = LaunchSwitches.resolve(cell, ask: {
      lockFreeWhileAsking.append(false)
      return false
    }, build: build)
    #expect(lockFreeWhileAsking == [true], "once resolved, nothing asks again")
    #expect(again.safeMode && answers.count == 1)
  }
}
