import Foundation
import SolaraModel
import Testing
@testable import SolaraSync

@Suite struct NativeSyncSchedulerTests {
  @Test func startupEditAndCoalescedCyclesFollowTheRecordedCoordinator() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Cases/native-journal.json")
    let cases = try #require(try JSONValue.parseBookmark(String(contentsOf: path, encoding: .utf8), strictSyntax: true).array)
    for fixture in cases {
      let trace = try #require(fixture["cadence"]?.object)
      let state = SchedulerProbe()
      let scheduler = NativeSyncScheduler(enabled: true, wait: { try await state.timer($0) }, cycle: { try await state.cycle($0) }, busyWrites: { 0 }, stalled: {})
      async let claim = scheduler.claim { try await state.drainLegacy() }
      try await until { await state.draining }
      await scheduler.edited()
      await scheduler.profileLoaded()
      await scheduler.syncNow()
      #expect(await state.events.isEmpty)
      await state.allowLegacyDrain()
      let claimed = try await claim
      #expect(claimed)
      try await until { await state.events.count == 1 }
      await scheduler.edited()
      try await until { await state.events.count == 2 }

      async let cycle: Void = scheduler.syncNow()
      try await until { await state.forced.count == 1 }
      #expect(trace["browserEditDuringCycle"] == trace["duringCycle"])
      await scheduler.edited()
      await scheduler.preferencesChanged()
      try await until { await state.events.count >= 3 }
      await scheduler.syncNow()
      #expect(await state.forced == [true])
      await state.allowCyclesToFinish()
      await cycle
      try await until { await state.events.count >= 5 }
      let delays = try ["startup", "edited", "syncPreferenceDuringCycle", "again", "idle"].map { Duration.milliseconds(try #require(trace[$0]?.number)) }
      #expect(await state.events == delays)
      #expect(await state.forced == [true, true])
      #expect(await scheduler.release())
    }
  }

  @Test func refusedDrainAndHoldNeverArmACycleAndReleaseDrainsInFlightWork() async throws {
    let state = SchedulerProbe()
    let scheduler = NativeSyncScheduler(enabled: true, wait: { try await state.timer($0) }, cycle: { try await state.cycle($0) }, busyWrites: { 0 }, stalled: {})
    await #expect(throws: NativeSyncScheduler.Failure.refusedHandover) {
      try await scheduler.claim { false }
    }
    await scheduler.setHeld(true)
    #expect(try await scheduler.claim { true })
    await scheduler.syncNow()
    #expect(await state.events.isEmpty)
    #expect(await state.forced.isEmpty)
    await scheduler.setHeld(false)
    async let cycle: Void = scheduler.syncNow()
    try await until { await state.forced.count == 1 }
    async let released = scheduler.release()
    try await until { await scheduler.isDraining }
    await scheduler.syncNow()
    await state.allowCyclesToFinish()
    await cycle
    let finished = await released
    #expect(finished)
    #expect(await state.forced == [true])
  }

  private func until(_ condition: () async -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(5)
    while !(await condition()) {
      guard clock.now < deadline else { throw ProbeFailure.deadline }
      try await clock.sleep(for: .milliseconds(2))
    }
  }
}

private enum ProbeFailure: Error { case deadline }

private actor SchedulerProbe {
  private(set) var events: [Duration] = []
  private(set) var forced: [Bool] = []
  private(set) var draining = false
  private var legacyDrained = false
  private var finish = false

  func timer(_ duration: Duration) async throws {
    events.append(duration)
    if duration != .zero { try await Task.sleep(for: .seconds(30)) }
  }

  func drainLegacy() async throws -> Bool {
    draining = true
    let deadline = ContinuousClock.now + .seconds(5)
    while !legacyDrained { try await wait(deadline) }
    return true
  }

  func cycle(_ force: Bool) async throws {
    forced.append(force)
    let deadline = ContinuousClock.now + .seconds(5)
    while !finish { try await wait(deadline) }
  }

  func allowLegacyDrain() { legacyDrained = true }
  func allowCyclesToFinish() { finish = true }

  private func wait(_ deadline: ContinuousClock.Instant) async throws {
    guard ContinuousClock.now < deadline else { throw ProbeFailure.deadline }
    try await Task.sleep(for: .milliseconds(2))
  }
}
