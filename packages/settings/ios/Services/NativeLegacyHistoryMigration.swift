import Foundation
import SolaraCore
import SolaraEngine
import SolaraModel
import SolaraShell
import SolaraStore

@MainActor
final class NativeLegacyHistoryMigration {
  nonisolated static let didEvaluate = Notification.Name("SolaraLegacyHistoryEvaluated")
  private static let startup = OwnedStoreStartup()
  private static var active: NativeLegacyHistoryMigration?

  static var status: [String: [String]] {
    ["evaluated": active?.evaluated.map(\.text) ?? [], "ready": active?.ready.map(\.text) ?? []]
  }

  static func start() {
    startup.install { store, isCurrent in
      let migration = NativeLegacyHistoryMigration(store: store, isCurrent: isCurrent)
      active = migration
      migration.start()
      return {
        migration.stop()
        if active === migration { active = nil }
      }
    }
  }

  private let store: Store
  private let service: LegacyHistoryMigration
  private var profileObserver: NSObjectProtocol?
  private var storeObserver: Int?
  private var launch: UUID?
  private var task: Task<Void, Never>?
  private var retry: Task<Void, Never>?
  private var cleanup: Task<Void, Never>?
  private var ticket: LegacyHistoryMigration.Cleanup?
  private var retryRedaction = false
  private var cleanupDue = false
  private var requested = false
  private var redactOnly = false
  private var importLoaded = false
  private var evaluated = Set<JSKey>()
  private var ready = Set<JSKey>()

  private init(store: Store, isCurrent: @escaping OwnedStoreStartup.IsCurrent) {
    self.store = store
    let safeMode = { SolaraCoreHost.safeMode || store.config.safeMode }
    service = LegacyHistoryMigration(
      isCurrent: isCurrent, safeMode: safeMode,
      profiles: {
        let state = store.state
        return JSMap(state.profiles.keys.filter { !Ids.isIncognitoProfile($0) }.compactMap { id in
          let engine = state.engineProfile(id)
          return Ids.isIncognitoProfile(engine) ? nil : (id, engine)
        })
      }, loaded: NativeProfileLoading.isLoaded,
      read: NativeLegacyHistory.read,
      replace: { expected, contents in
        guard isCurrent(), !safeMode() else { return false }
        return try DocumentStore.compareAndReplaceHistory(expected: expected, contents: contents)
      },
      add: NativeLegacyHistory.add
    )
  }

  private func start() {
    storeObserver = store.subscribe { [weak self] commit in
      guard !commit.changes.profiles.isEmpty else { return }
      Task { @MainActor in self?.request(redactOnly: true) }
    }
    profileObserver = NotificationCenter.default.addObserver(forName: SolaraCoreHost.profileDidLoad, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.request() }
    }
    launch = NativeLaunchWork.afterFirstWindow("native.legacyHistory") { [weak self] in
      self?.launch = nil
      self?.importLoaded = true
      self?.request()
    }
    request()
  }

  private func stop() {
    if let launch { NativeLaunchWork.cancel(launch) }
    if let storeObserver { store.unsubscribe(storeObserver) }
    if let profileObserver { NotificationCenter.default.removeObserver(profileObserver) }
    task?.cancel()
    retry?.cancel()
    cleanup?.cancel()
  }

  private func request(redactOnly: Bool = false) {
    guard Self.active === self else { return }
    requested = true
    self.redactOnly = self.redactOnly || redactOnly
    drive()
  }

  private func drive() {
    guard task == nil else { return }
    task = Task { @MainActor in
      defer { task = nil }
      while (requested || cleanupDue) && !Task.isCancelled {
        if cleanupDue {
          finishCleanup()
          continue
        }
        requested = false
        let redact = self.redactOnly
        self.redactOnly = false
        let report = await service.run(importLoaded: importLoaded, redactOnly: redact)
        guard !Task.isCancelled else { return }
        if evaluated != report.evaluated || ready != report.ready {
          evaluated = report.evaluated
          ready = report.ready
          NotificationCenter.default.post(name: Self.didEvaluate, object: nil)
        }
        scheduleCleanup(report.cleanup)
        if report.retry { scheduleRetry(redactOnly: redact) }
      }
    }
  }

  private func scheduleRetry(redactOnly: Bool = false) {
    retryRedaction = retryRedaction || redactOnly
    guard retry == nil else { return }
    retry = Task { @MainActor in
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      retry = nil
      let redact = retryRedaction
      retryRedaction = false
      request(redactOnly: redact)
    }
  }

  private func scheduleCleanup(_ next: LegacyHistoryMigration.Cleanup?) {
    guard ticket != next else { return }
    ticket = next
    cleanupDue = false
    cleanup?.cancel()
    guard next != nil else { return }
    cleanup = Task { @MainActor in
      do { try await Task.sleep(for: .seconds(15)) } catch { return }
      cleanup = nil
      cleanupDue = true
      drive()
    }
  }

  private func finishCleanup() {
    cleanupDue = false
    guard let ticket else { return }
    self.ticket = nil
    do {
      _ = try service.clean(ticket)
    } catch {
      NSLog("[history] keeping the legacy history source after cleanup failed")
      scheduleRetry()
    }
  }
}
