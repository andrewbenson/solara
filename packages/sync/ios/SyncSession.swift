import AppKit
import SolaraCore
import SolaraSync

@MainActor
final class SyncSession {
  private struct Request {
    let ticket: String
    let result: CheckedContinuation<Void, Error>
    var accepted = false
    var expired = false
  }

  enum Failure: Error { case interrupted }

  nonisolated static let enabled = ProcessInfo.processInfo.environment["SOLARA_NATIVE_SYNC"] == "1"

  private let send: (String, [String: Any]) -> Void
  private let eligible: () -> Bool
  private var request: Request?
  private var watchdog: Task<Void, Never>?
  private var observers: [NSObjectProtocol] = []
  private var sleeping = false
  private var pausing = false
  private var closed = false
  private var closing: Task<Void, Never>?
  private var activeOperations = 0
  private var operationsDrained: CheckedContinuation<Void, Never>?
  private var claims = 0
  private var cycles = 0
  private var completed = 0
  private var checkpoints = 0
  private final class Metrics: @unchecked Sendable {
    private let lock = NSLock()
    private var count: UInt64 = 0

    func record(_ increment: UInt64) { lock.withLock { count &+= increment } }
    func read() -> UInt64 { lock.withLock { count } }
  }

  private let metrics = Metrics()

  private lazy var scheduler = NativeSyncScheduler(
    enabled: Self.enabled,
    cycle: { [weak self] force in
      guard let self else { throw Failure.interrupted }
      try await self.run(force)
    },
    busyWrites: { [metrics] in metrics.read() },
    stalled: { [weak self] in Task { @MainActor in self?.send("nativeSyncStalled", [:]) } }
  )

  init(eligible: @escaping () -> Bool, send: @escaping (String, [String: Any]) -> Void) {
    self.send = send
    self.eligible = eligible
  }

  func claim(legacyDrained: Bool) async throws -> Bool {
    guard !closed, eligible(), !SolaraCoreHost.safeMode else { return false }
    let claimed = try await scheduler.claim(armInitial: false) { legacyDrained }
    guard claimed, !closed else { return false }
    claims += 1
    let center = NSWorkspace.shared.notificationCenter
    observers = [
      center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.setSleeping(true) }
      },
      center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.setSleeping(false) }
      },
    ]
    return true
  }

  func schedule(_ delay: Int) async {
    guard (0...15_000).contains(delay), eligible(), !closed, !sleeping, !pausing else { return }
    await scheduler.schedule(afterMilliseconds: delay)
  }

  func syncNow() async {
    guard eligible(), !closed, !sleeping, !pausing else { return }
    await scheduler.syncNow()
  }

  func pause(interrupt: Bool) async {
    pausing = true
    if interrupt {
      request?.expired = true
      await scheduler.setHeld(true, cancelRunning: false)
    } else {
      await scheduler.suspendAndDrain()
    }
  }

  func resume() async {
    pausing = false
    guard !closed, !sleeping else { return }
    await scheduler.setHeld(false, cancelRunning: false)
  }

  func close() async {
    if let closing { return await closing.value }
    closed = true
    observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    observers.removeAll()
    if let request { finish(request.ticket, outcome: "interrupted", busy: 0) }
    let close = Task {
      _ = await scheduler.release()
      if activeOperations > 0 {
        await withCheckedContinuation { operationsDrained = $0 }
      }
    }
    closing = close
    await close.value
  }

  func withOperation<T>(ticket: String? = nil, _ work: @MainActor () async throws -> T) async throws -> T {
    guard ownsSync, eligible(), ticket.map(allowsIO) ?? true else { throw Failure.interrupted }
    activeOperations += 1
    defer {
      activeOperations -= 1
      if activeOperations == 0 {
        operationsDrained?.resume()
        operationsDrained = nil
      }
    }
    let result = try await work()
    guard ticket.map(allowsIO) ?? true else { throw Failure.interrupted }
    return result
  }

  func accept(_ ticket: String) -> Bool {
    guard !closed, !sleeping, !pausing, eligible(), request?.ticket == ticket, request?.accepted == false, request?.expired == false else { return false }
    request?.accepted = true
    cycles += 1
    return true
  }

  func allowsIO(_ ticket: String) -> Bool {
    eligible() && !closed && request?.ticket == ticket && request?.accepted == true && request?.expired == false
  }

  func finish(_ ticket: String, outcome: String, busy: Double) {
    guard let current = request, current.ticket == ticket else { return }
    request = nil
    watchdog?.cancel()
    watchdog = nil
    if busy > 0, busy < 9_007_199_254_740_992 { metrics.record(UInt64(busy)) }
    switch outcome {
    case "ok" where current.accepted && !current.expired:
      completed += 1
      current.result.resume()
    case "retry" where current.accepted && !current.expired:
      current.result.resume(throwing: NativeSyncScheduler.Failure.retry)
    case "idle":
      current.result.resume(throwing: NativeSyncScheduler.Failure.idle)
    default:
      current.result.resume(throwing: Failure.interrupted)
    }
  }

  var ownsSync: Bool { claims == 1 && !closed }

  func checkpointSaved() { checkpoints += 1 }

  func status() -> [String: Any] {
    ["claimed": claims, "cycles": cycles, "completed": completed, "checkpoints": checkpoints, "inFlight": request?.accepted == true]
  }

  private func run(_ force: Bool) async throws {
    guard eligible(), !closed, !sleeping, !pausing else { throw NativeSyncScheduler.Failure.idle }
    let ticket = UUID().uuidString
    try await withCheckedThrowingContinuation { continuation in
      request = Request(ticket: ticket, result: continuation)
      send("nativeSyncCycle", ["ticket": ticket, "forcePasswords": force])
      watchdog = Task { @MainActor [weak self] in
        do {
          try await Task.sleep(for: .seconds(5))
          guard self?.request?.ticket == ticket else { return }
          if self?.request?.accepted == false {
            self?.finish(ticket, outcome: "interrupted", busy: 0)
            return
          }
          try await Task.sleep(for: .seconds(115))
          guard self?.request?.ticket == ticket else { return }
          self?.request?.expired = true
          self?.send("nativeSyncStalled", ["ticket": ticket])
        } catch {
          self?.finish(ticket, outcome: "interrupted", busy: 0)
        }
      }
    }
  }

  private func setSleeping(_ asleep: Bool) {
    sleeping = asleep
    Task { await scheduler.setHeld(sleeping || pausing, cancelRunning: false) }
  }
}
