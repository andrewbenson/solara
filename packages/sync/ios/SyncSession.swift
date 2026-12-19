import AppKit
import os
import SolaraCore
import SolaraSync

@MainActor
final class SyncSession {
  private struct Request {
    let ticket: String
    let result: CheckedContinuation<Void, Error>
    let permit = NativeSyncPermit()
    var accepted = false
    var startedReplica = false
    var expired = false
  }

  enum Failure: Error { case interrupted }

  nonisolated static var enabled: Bool { NativeSyncSelection.enabled }

  let ownershipPermit = NativeSyncPermit()
  private let send: (String, [String: Any]) -> Void
  private let eligible: () -> Bool
  private var request: Request?
  private var watchdog: Task<Void, Never>?
  private var observers: [NSObjectProtocol] = []
  private var sleeping = false
  private var pausing = false
  private var quitting = false
  private var held: Bool { pausing || quitting }
  private(set) var pauseEpoch = 0
  private var closed = false
  private var retirement: NativeSyncPermit?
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
    guard (0...15_000).contains(delay), eligible(), !closed, !sleeping, !held else { return }
    await scheduler.schedule(afterMilliseconds: delay)
  }

  func syncNow() async {
    guard eligible(), !closed, !sleeping, !held else { return }
    await scheduler.syncNow()
  }

  func resolveHeldPasswords(_ profile: String, choice: HeldChoice) async -> Bool {
    guard ownsSync, eligible(), !held, !sleeping, replica.adapters.resolveHeld(profile, choice: choice) else { return false }
    await scheduler.syncNow()
    return true
  }

  func pause(interrupt: Bool) async {
    pauseEpoch += 1
    pausing = true
    if interrupt {
      interruptWork()
      await scheduler.setHeld(true, cancelRunning: false)
    } else {
      await scheduler.suspendAndDrain()
    }
  }

  func resume() async {
    pausing = false
    guard !closed else { return }
    await scheduler.setHeld(sleeping || held, cancelRunning: false)
  }

  func setQuitting(_ value: Bool) async {
    guard !closed, quitting != value else { return }
    quitting = value
    if value {
      pauseEpoch += 1
      interruptWork()
    }
    await scheduler.setHeld(sleeping || held, cancelRunning: false)
  }

  func interruptForStop() { interruptWork() }

  private func interruptWork() {
    request?.expired = true
    request?.permit.revoke()
    retirement?.revoke()
  }

  func close() async {
    if let closing { return await closing.value }
    closed = true
    ownershipPermit.revoke()
    observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    observers.removeAll()
    retirement?.revoke()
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
    guard !closed, !sleeping, !held, eligible(), request?.ticket == ticket, request?.accepted == false, request?.expired == false else { return false }
    request?.accepted = true
    cycles += 1
    return true
  }

  func allowsIO(_ ticket: String) -> Bool {
    eligible() && !closed && request?.ticket == ticket && request?.accepted == true && request?.expired == false
  }

  func finish(_ ticket: String, outcome: String, busy: Double) {
    guard let current = request, current.ticket == ticket else { return }
    current.permit.revoke()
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

  func beginReplica(_ ticket: String) -> NativeSyncPermit? {
    guard allowsIO(ticket), request?.startedReplica == false else { return nil }
    request?.startedReplica = true
    return request?.permit
  }

  func retire(_ work: (NativeSyncPermit) async -> Bool) async -> Bool {
    guard ownsSync, eligible(), pausing, !quitting, request == nil, retirement == nil else { return false }
    let permit = NativeSyncPermit()
    retirement = permit
    defer {
      permit.revoke()
      retirement = nil
    }
    return await work(permit)
  }

  let replica = NativeSyncReplica()

  #if DEBUG
  var holdRetirement = false
  var retirementHeld = false
  var holdFolderStatus = false
  var folderStatusHeld = false
  #endif

  var ownsSync: Bool { claims == 1 && !closed }
  var admitsSettings: Bool { ownsSync && !held && !sleeping && eligible() }
  var hasReplicaOperation: Bool { activeOperations > 0 }
  var hasPendingSyncWork: Bool { request != nil || retirement != nil || hasReplicaOperation }

  func checkpointSaved() { checkpoints += 1 }

  #if DEBUG
  func status() -> [String: Any] {
    ["claimed": claims, "cycles": cycles, "completed": completed, "checkpoints": checkpoints, "inFlight": request?.accepted == true, "retirementHeld": retirementHeld, "folderStatusHeld": folderStatusHeld, "sleeping": sleeping]
  }

  #endif

  static let replicaWatchdogMilliseconds: Int = {
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    if environment["SOLARA_DATA_DIR"]?.isEmpty == false,
      let value = environment["SOLARA_SYNC_WATCHDOG_MS"].flatMap(Int.init), (2_000...115_000).contains(value) {
      return value
    }
    #endif
    return 115_000
  }()

  private func run(_ force: Bool) async throws {
    guard eligible(), !closed, !sleeping, !held else { throw NativeSyncScheduler.Failure.idle }
    let ticket = UUID().uuidString
    try await withCheckedThrowingContinuation { continuation in
      request = Request(ticket: ticket, result: continuation)
      send("nativeSyncCycle", ["ticket": ticket, "forcePasswords": force])
      watchdog = Task { @MainActor [weak self] in
        do {
          try await Task.sleep(for: .seconds(5))
          guard self?.request?.ticket == ticket else { return }
          if self?.request?.accepted == false {
            NativeSyncDiagnostic.cycleTimedOut.log(type: .error)
            self?.finish(ticket, outcome: "interrupted", busy: 0)
            return
          }
          try await Task.sleep(for: .milliseconds(Self.replicaWatchdogMilliseconds))
          guard self?.request?.ticket == ticket else { return }
          NativeSyncDiagnostic.cycleTimedOut.log(type: .error)
          self?.request?.expired = true
          self?.request?.permit.revoke()
          self?.send("nativeSyncStalled", ["ticket": ticket])
        } catch {
          self?.finish(ticket, outcome: "interrupted", busy: 0)
        }
      }
    }
  }

  private func setSleeping(_ asleep: Bool) {
    sleeping = asleep
    if asleep {
      request?.expired = true
      request?.permit.revoke()
    }
    Task { await scheduler.setHeld(sleeping || held, cancelRunning: false) }
  }
}

final class NativeSyncPermit: Sendable {
  private let state = OSAllocatedUnfairLock(initialState: true)

  var admitted: Bool { state.withLock { $0 } }

  func revoke() { state.withLock { $0 = false } }
}
