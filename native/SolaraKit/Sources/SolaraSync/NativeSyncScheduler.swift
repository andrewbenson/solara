import Foundation

public actor NativeSyncScheduler {
  public enum Failure: Error {
    case alreadyOwned
    case refusedHandover
    case idle
    case retry
  }

  private enum Ownership {
    case inactive
    case acquiring(UInt64, Task<Bool, Error>)
    case active
    case draining
  }

  private let enabled: Bool
  private let wait: @Sendable (Duration) async throws -> Void
  private let cycle: @Sendable (_ forcePasswords: Bool) async throws -> Void
  private let busyWrites: @Sendable () -> UInt64
  private let stalled: @Sendable () -> Void
  private var owner = Ownership.inactive
  private var claimID: UInt64 = 0
  private var held = false
  private var timer: Task<Void, Never>?
  private var timerID: UInt64 = 0
  private var running: Task<Void, Never>?
  private var again = false
  private var forcePasswords = false
  private var forceRequest: UInt64 = 0
  private var backoff = 0
  private static let cadence = 15_000

  public init(
    enabled: Bool = ProcessInfo.processInfo.environment["SOLARA_NATIVE_SYNC"] == "1",
    wait: @escaping @Sendable (Duration) async throws -> Void = { try await ContinuousClock().sleep(for: $0) },
    cycle: @escaping @Sendable (_ forcePasswords: Bool) async throws -> Void,
    busyWrites: @escaping @Sendable () -> UInt64,
    stalled: @escaping @Sendable () -> Void
  ) {
    self.enabled = enabled
    self.wait = wait
    self.cycle = cycle
    self.busyWrites = busyWrites
    self.stalled = stalled
  }

  @discardableResult
  public func claim(armInitial: Bool = true, drainingLegacy: @escaping @Sendable () async throws -> Bool) async throws -> Bool {
    guard enabled else { return false }
    guard case .inactive = owner else { throw Failure.alreadyOwned }
    try Task.checkCancellation()
    claimID &+= 1
    let id = claimID
    let drain = Task { try await drainingLegacy() }
    owner = .acquiring(id, drain)
    do {
      let drained = try await drain.value
      try Task.checkCancellation()
      guard case .acquiring(id, _) = owner else { return false }
      guard drained else { throw Failure.refusedHandover }
      owner = .active
      if armInitial { arm(500) }
      return true
    } catch {
      if case .acquiring(id, _) = owner { owner = .inactive }
      if error is CancellationError { throw CancellationError() }
      throw Failure.refusedHandover
    }
  }

  public func edited() {
    if running == nil { arm(3_000) }
  }

  public func schedule(afterMilliseconds delay: Int) { arm(max(0, delay)) }

  public func suspendAndDrain() async {
    setHeld(true, cancelRunning: false)
    await running?.value
  }

  public func preferencesChanged() { arm(0) }

  public func profileLoaded() { arm(500) }

  public func syncNow() async {
    guard canRun else { return }
    forcePasswords = true
    forceRequest &+= 1
    if let task = begin() { await task.value }
  }

  public func setHeld(_ held: Bool, cancelRunning: Bool = true) {
    guard self.held != held else { return }
    self.held = held
    if held {
      disarm()
      if cancelRunning { running?.cancel() }
    } else {
      arm(500)
    }
  }

  @discardableResult
  public func release() async -> Bool {
    switch owner {
    case .inactive: return true
    case .draining: return false
    case .acquiring(_, let drain):
      owner = .draining
      _ = await drain.result
    case .active:
      owner = .draining
      disarm()
      await running?.value
    }
    again = false
    forcePasswords = false
    backoff = 0
    owner = .inactive
    return true
  }

  var isDraining: Bool {
    if case .draining = owner { return true }
    return false
  }

  private var canRun: Bool {
    if case .active = owner { return !held }
    return false
  }

  private func disarm() {
    timerID &+= 1
    timer?.cancel()
    timer = nil
  }

  private func arm(_ delay: Int) {
    guard canRun else { return }
    disarm()
    let id = timerID
    timer = Task {
      do {
        try await wait(.milliseconds(delay))
        try Task.checkCancellation()
        guard id == timerID else { return }
        timer = nil
        _ = begin()
      } catch is CancellationError {
      } catch {
        guard id == timerID else { return }
        timer = nil
        stalled()
      }
    }
  }

  private func begin() -> Task<Void, Never>? {
    guard canRun else { return nil }
    guard running == nil else {
      again = true
      return nil
    }
    disarm()
    let force = forcePasswords
    let request = forceRequest
    let task = Task {
      let busyBefore = busyWrites()
      var idle = false
      do {
        try await cycle(force)
        try Task.checkCancellation()
        if request == forceRequest { forcePasswords = false }
      } catch Failure.idle {
        idle = true
      } catch Failure.retry {
      } catch {
        if canRun { stalled() }
      }
      running = nil
      guard canRun else { return }
      if again {
        again = false
        arm(0)
      } else if !idle {
        backoff = busyWrites() != busyBefore ? min(backoff == 0 ? 400 : backoff * 2, Self.cadence) : 0
        arm(backoff == 0 ? Self.cadence : backoff)
      }
    }
    running = task
    return task
  }
}
