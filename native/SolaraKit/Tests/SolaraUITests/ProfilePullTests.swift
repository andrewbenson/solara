import Testing
import SolaraUI

struct ProfilePullTests {
  @Test func onlyLastEligibleProfile() {
    #expect(ProfilePull.available(index: 0, count: 1, allowed: true))
    #expect(ProfilePull.available(index: 2, count: 3, allowed: true))
    #expect(!ProfilePull.available(index: 0, count: 2, allowed: true))
    #expect(!ProfilePull.available(index: nil, count: 0, allowed: true))
    #expect(!ProfilePull.available(index: 0, count: 1, allowed: false))
  }

  @Test func revealAndHold() {
    var pull = ProfilePull()
    #expect(pull.track(stretch: 15, time: 0) == false)
    #expect(pull.reveal == 1)
    #expect(pull.progress < 1)
    #expect(pull.track(stretch: 22.49, time: 0.2) == false)
    #expect(pull.track(stretch: 22.5, time: 1) == true)
    #expect(pull.track(stretch: 40, time: 1.05) == false)
    #expect(pull.progress == 1)
    #expect(pull.finish(time: 1.1, released: true, allowed: true) == true)
    #expect(pull.progress == 0)
    #expect(pull.finish(time: 2, released: true, allowed: true) == false)
  }

  @Test func retreatResetsHoldBeforeItRearmsFeedback() {
    var pull = ProfilePull()
    #expect(pull.track(stretch: 23, time: 0) == true)
    #expect(pull.track(stretch: 22, time: 0.2) == false)
    #expect(pull.track(stretch: 23, time: 0.3) == false)
    #expect(pull.finish(time: 0.399, released: true, allowed: true) == false)
    pull = ProfilePull()
    #expect(pull.track(stretch: 23, time: 1) == true)
    #expect(pull.track(stretch: 18, time: 1.1) == false)
    #expect(pull.track(stretch: 23, time: 1.2) == true)
    #expect(pull.track(stretch: 20, time: 1.4) == false)
    #expect(pull.finish(time: 2, released: true, allowed: true) == false)
  }

  @Test func cancelRefusalAndMomentumAfterLift() {
    var pull = ProfilePull()
    #expect(pull.track(stretch: 24, time: 0) == true)
    #expect(pull.finish(time: 1, released: false, allowed: true) == false)
    pull = ProfilePull()
    #expect(pull.track(stretch: 24, time: 2) == true)
    #expect(pull.finish(time: 3, released: true, allowed: false) == false)
    pull = ProfilePull()
    #expect(pull.track(stretch: 24, time: 4) == true)
    #expect(pull.finish(time: 4.05, released: true, allowed: true) == false)
    #expect(pull.track(stretch: 50, time: 4.2) == false)
    #expect(pull.finish(time: 5, released: true, allowed: true) == false)
    #expect(pull.progress == 0)
  }
}
