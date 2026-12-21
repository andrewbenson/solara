import AppKit
import Testing
@testable import SolaraUI

@MainActor
struct DockAnimatorLifetimeTests {
  @Test func springTracksMeasuredTravel() {
    let samples: [(Double, Double)] = [
      (0.0337, 0.303), (0.0629, 0.616), (0.0837, 0.805), (0.1212, 0.968), (0.1379, 1.011), (0.1629, 1.011), (0.1837, 1.003),
      (0.0263, 0.246), (0.0596, 0.524), (0.0805, 0.8), (0.1055, 0.951), (0.1305, 1.008), (0.1555, 1.011), (0.1805, 1.003),
      (0.0324, 0.316), (0.0657, 0.586), (0.0949, 0.846), (0.1032, 0.973), (0.1365, 1.011), (0.1532, 1.011), (0.1782, 1.005),
    ]
    let error = samples.reduce(0.0) { sum, sample in
      let delta = DockMotion.springAt(sample.0) - sample.1
      return sum + delta * delta
    }
    #expect((error / Double(samples.count)).squareRoot() < 0.04)
    #expect(DockMotion.springAt(0.1) > 0.88)
    let peak = (0..<60).map { DockMotion.springAt(Double($0) / 120) }.max()!
    #expect(peak > 1.005 && peak < 1.03)
    #expect(abs(DockMotion.springAt(0.3) - 1) < 0.003)
  }

  @Test func trafficLightsFollowTheSidebar() {
    #expect(DockMotion.lightsCenter(offset: 0.2) == nil)
    #expect(DockMotion.lightsCenter(offset: 95) == CGPoint(x: -70, y: 27))
    #expect(DockMotion.lightsCenter(offset: 95, base: ShellMetrics.arcLightsCenter) == CGPoint(x: -70, y: 24))
    for width: CGFloat in [160, 190, 400] {
      #expect(DockMotion.lightsCenter(offset: width)!.x + 46 + 7 < 0)
    }
  }

  @Test func aStoppedRunCanBeResumedToTheSameTarget() {
    let animator = DockAnimator(value: 1)
    var settled: Double?
    animator.onSettle = { settled = $0 }
    animator.animate(to: 0, in: NSView())
    for _ in 0..<3 { animator.step(by: 1.0 / 60) }
    animator.stop()
    #expect(!animator.moving)
    #expect(animator.value > 0)
    animator.animate(to: 0, in: NSView())
    #expect(animator.moving)
    for _ in 0..<60 where animator.moving { animator.step(by: 1.0 / 60) }
    #expect(settled == 0)
    #expect(animator.value == 0)
  }

  @Test func aRetargetFromOnChangeOnTheLastFrameKeepsRunning() {
    let animator = DockAnimator(value: 1)
    let view = NSView()
    var settles: [Double] = []
    animator.onSettle = { settles.append($0) }
    var retargeted = false
    animator.onChange = { value in
      if value == 0 && !retargeted {
        retargeted = true
        animator.animate(to: 1, in: view)
      }
    }
    animator.animate(to: 0, curve: .timed(duration: 0.1, ease: .outCubic), in: view)
    for _ in 0..<6 { animator.step(by: 1.0 / 60) }
    #expect(retargeted)
    #expect(animator.moving)
    #expect(settles.isEmpty)
    for _ in 0..<60 where animator.moving { animator.step(by: 1.0 / 60) }
    #expect(settles == [1])
  }

  @Test func aMovingAnimatorIsNotKeptAliveByItsDisplayLink() {
    weak var weakAnimator: DockAnimator?
    do {
      let animator = DockAnimator(value: 1)
      animator.animate(to: 0, in: NSView())
      #expect(animator.moving)
      weakAnimator = animator
    }
    #expect(weakAnimator == nil)
  }

  @Test func aTimedRunFollowsTheWallClockAfterAStall() {
    let animator = DockAnimator(value: 1)
    animator.animate(to: 0, curve: .timed(duration: 0.1, ease: .outCubic), in: NSView())
    animator.step(by: 0.1)
    #expect(!animator.moving)
    #expect(animator.value == 0)
  }

  @Test func withNoDisplayFramesTheRunStillSettlesOnTheWallClock() {
    var clock: CFTimeInterval = 100
    let animator = DockAnimator(value: 1)
    animator.now = { clock }
    var settled: Double?
    animator.onSettle = { settled = $0 }
    animator.animate(to: 0, curve: .timed(duration: 0.3, ease: .outCubic), in: NSView())
    clock += DockMotion.stalledFrame / 2
    animator.tickIfStalled()
    #expect(animator.value == 1)
    for _ in 0..<40 where animator.moving {
      clock += DockMotion.stalledFrame
      animator.tickIfStalled()
    }
    #expect(settled == 0)
    #expect(animator.value == 0)
  }

  @Test func aFreshDisplayFrameHoldsOffTheStallTick() {
    var clock: CFTimeInterval = 100
    let animator = DockAnimator(value: 1)
    animator.now = { clock }
    animator.animate(to: 0, curve: .timed(duration: 0.3, ease: .outCubic), in: NSView())
    clock += DockMotion.stalledFrame / 2
    animator.tick()
    let afterFrame = animator.value
    clock += DockMotion.stalledFrame / 2
    animator.tickIfStalled()
    #expect(animator.value == afterFrame)
  }

  @Test func aSpringStillClampsAStall() {
    let animator = DockAnimator(value: 1)
    animator.animate(to: 0, in: NSView())
    animator.step(by: 1)
    #expect(animator.moving)
  }
}
