import Foundation
import SolaraModel
import SolaraStore
import Synchronization

public enum FlushResult: Sendable, Equatable, CustomStringConvertible {
  case saved
  case failed(String)
  case timedOut
  case skipped(String)

  public static let safeModeOpenedNoDatabase = FlushResult.skipped("safe mode opened no database")

  public static func flushing(_ writer: PersistenceWriter?, timeout: TimeInterval) -> FlushResult {
    writer?.flush(timeout: timeout) ?? safeModeOpenedNoDatabase
  }

  public var isProblem: Bool {
    switch self {
    case .saved, .skipped: false
    case .failed, .timedOut: true
    }
  }

  public var description: String {
    switch self {
    case .saved: "saved"
    case .failed(let message): "failed: \(message)"
    case .timedOut: "timedOut"
    case .skipped(let reason): "skipped: \(reason)"
    }
  }
}

public final class PersistenceWriter: Sendable {
  public static let rowDelay: TimeInterval = 0.25
  public static let shadowDelay: TimeInterval = 2
  public static let retryDelays: [TimeInterval] = [1, 5, 30]
  public static let keptErrors = 20
  public static let troubleAfter = 3

  struct DurableCheckpoint {
    let revision: Int
    let generation: UInt64
    let token: SolaraDatabase.DurabilityToken
  }

  struct Pending {
    var rows = false
    var rowsScheduled = false
    var shadow = false
    var shadowScheduled = false
    var flushes = 0
    var written: WorkspaceRows
    var settings: JSONObject?
    var downloads: [Download]
    var removedDownloadIDs: Set<String>
    var exportedSession: JSONValue?
    var exportedDownloads: JSONValue?
    var failedInARow = 0
    var durable = false
    var frozen = false
    var quitSessionShadowSuppressed = false
    var syncAnchor: String?
    var writtenSyncAnchor: String?
    var requiresBaselineReload = false
    var generation: UInt64 = 0
    var checkpoint: DurableCheckpoint?
    var lastDurableWriteToken: SolaraDatabase.DurabilityToken?
    var durableWaiters: [@Sendable (FlushResult) -> Void] = []
    var durableFlushScheduled = false

    mutating func invalidateCheckpoint() {
      generation &+= 1
      checkpoint = nil
    }
  }

  let store: Store
  let database: SolaraDatabase
  let folder: DataFolder
  let queue = DispatchQueue(label: "solara.persistence", qos: .utility)
  let pending: Mutex<Pending>
  let failures = Mutex<[String]>([])
  let subscription: Mutex<Int?> = Mutex(nil)
  let clock: @Sendable () -> Double
  let trouble: @Sendable (String) -> Void
  let scope: PersistenceScope
  let keepsSessionFile: Bool
  let keepsDownloadsFile: Bool

  public init(
    store: Store, database: SolaraDatabase, folder: DataFolder, persisted: PersistedState, scope: PersistenceScope = .everything,
    clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 },
    trouble: @escaping @Sendable (String) -> Void = { _ in }
  ) {
    self.store = store
    self.database = database
    self.folder = folder
    self.clock = clock
    self.trouble = trouble
    self.scope = store.config.safeMode ? .settingsAndDownloads : scope
    keepsSessionFile = persisted.keepsSessionFile
    keepsDownloadsFile = persisted.keepsDownloadsFile
    pending = Mutex(
      Pending(
        rows: true, rowsScheduled: true, written: store.config.safeMode ? WorkspaceRows() : persisted.workspace ?? WorkspaceRows(),
        settings: store.config.safeMode ? store.state.settings.ownValues : persisted.settings,
        downloads: store.config.safeMode ? store.state.downloads.filter { !$0.isPrivate }.map { $0.persisted() } : persisted.downloads,
        removedDownloadIDs: persisted.removedDownloadIDs,
        exportedDownloads: store.config.safeMode ? ShadowExport.downloadsDocument(store.state) : nil,
        syncAnchor: persisted.syncAnchor, writtenSyncAnchor: persisted.syncAnchor))
    let id = store.subscribe { [weak self] commit in self?.note(commit) }
    subscription.withLock { $0 = id }
    queue.asyncAfter(deadline: .now() + Self.rowDelay) { self.flushRows() }
  }

  deinit {
    if let id = subscription.withLock({ $0 }) { store.unsubscribe(id) }
  }

  public var errors: [String] { failures.withLock { $0 } }

  public func freeze() {
    pending.withLock {
      $0.frozen = true
      $0.invalidateCheckpoint()
    }
  }

  public func setQuitSessionShadowSuppressed(_ suppressed: Bool) {
    let resumed = pending.withLock { p in
      guard p.quitSessionShadowSuppressed != suppressed else { return false }
      p.quitSessionShadowSuppressed = suppressed
      p.invalidateCheckpoint()
      guard !suppressed, !p.frozen else { return false }
      p.shadow = true
      return true
    }
    if resumed { queue.async { self.writeShadow() } }
  }

  public var flushCount: Int { pending.withLock { $0.flushes } }

  public var syncAnchor: String? { pending.withLock { $0.syncAnchor } }

  public func hasDurableSyncAnchor(_ anchor: String) -> Bool {
    pending.withLock { $0.syncAnchor == anchor && $0.writtenSyncAnchor == anchor }
  }

  public func setSyncAnchor(_ anchor: String) {
    guard !store.config.safeMode else { return }
    let schedule = pending.withLock { p -> Bool in
      guard p.syncAnchor != anchor else { return false }
      p.invalidateCheckpoint()
      p.syncAnchor = anchor
      p.rows = true
      let schedule = !p.rowsScheduled
      if schedule { p.rowsScheduled = true }
      return schedule
    }
    if schedule { queue.asyncAfter(deadline: .now() + Self.rowDelay) { self.flushRows() } }
  }

  func note(_ commit: Commit) {
    var persistent = commit.changes
    persistent.live = TableChange()
    guard !persistent.isEmpty else { return }
    let (scheduleRows, scheduleShadow) = pending.withLock { p -> (Bool, Bool) in
      p.invalidateCheckpoint()
      p.rows = true
      if commit.durable { p.durable = true }
      p.shadow = true
      let rows = !p.rowsScheduled
      if rows { p.rowsScheduled = true }
      let shadow = !p.shadowScheduled
      if shadow { p.shadowScheduled = true }
      return (rows, shadow)
    }
    if commit.durable {
      queue.async { self.writeEverythingDurably() }
    } else if scheduleRows {
      queue.asyncAfter(deadline: .now() + Self.rowDelay) { self.flushRows() }
    }
    if scheduleShadow { queue.asyncAfter(deadline: .now() + Self.shadowDelay) { self.writeShadow() } }
  }

  @discardableResult
  func flushRows() -> String? {
    let (dirty, durable, anchor) = pending.withLock { p -> (Bool, Bool, String?) in
      if p.frozen { return (false, false, nil) }
      defer {
        p.rows = false
        p.rowsScheduled = false
        p.durable = false
      }
      return (p.rows, p.durable, p.syncAnchor)
    }
    guard dirty else { return nil }
    let (rev, state) = store.committedSnapshot
    let rows = scope == .everything ? WorkspaceRows(store.sessionDocument(of: state)) : WorkspaceRows()
    let settings = state.settings.ownValues
    let downloads = state.downloads.filter { !$0.isPrivate }.map { $0.persisted() }
    var committed = false
    do {
      if pending.withLock({ $0.requiresBaselineReload }) {
        let persisted = try database.load()
        pending.withLock {
          $0.written = scope == .everything ? persisted.workspace ?? WorkspaceRows() : WorkspaceRows()
          $0.settings = persisted.settings
          $0.downloads = persisted.downloads
          $0.removedDownloadIDs = persisted.removedDownloadIDs
          $0.writtenSyncAnchor = persisted.syncAnchor
          $0.requiresBaselineReload = false
        }
      }
      let (previous, previousSettings, previousDownloads, previousRemovals, previousAnchor) = pending.withLock {
        ($0.written, $0.settings, $0.downloads, $0.removedDownloadIDs, $0.writtenSyncAnchor)
      }
      let changed = rows != previous || settings != previousSettings || downloads != previousDownloads
        || state.removedDownloadIDs != previousRemovals || anchor != previousAnchor
      if !changed && !durable { return nil }
      let token = try database.write(durable: durable, onCommit: {
        committed = true
        pending.withLock {
          $0.written = rows
          $0.settings = settings
          $0.downloads = downloads
          $0.removedDownloadIDs = state.removedDownloadIDs
          $0.writtenSyncAnchor = anchor
          if changed { $0.flushes += 1 }
        }
      }) { db in
        guard changed else { return }
        if scope == .everything { try Rows.writeWorkspace(db, rows, previous: previous) }
        if settings != previousSettings { try Rows.writeSettings(db, settings) }
        if downloads != previousDownloads { try Rows.writeDownloads(db, downloads) }
        if state.removedDownloadIDs != previousRemovals { try Rows.writeDownloadRemovals(db, state.removedDownloadIDs) }
        if let anchor, anchor != previousAnchor { try Rows.setMeta(db, "sync_anchor", anchor) }
        if !store.config.safeMode { try Rows.setMeta(db, "rev", String(rev)) }
      }
      pending.withLock {
        if durable { $0.lastDurableWriteToken = token }
      }
      succeeded()
      return nil
    } catch {
      pending.withLock {
        if !committed { $0.requiresBaselineReload = true }
        $0.rows = true
        $0.rowsScheduled = true
        $0.durable = $0.durable || durable
      }
      let message = "rows: \(error)"
      failed(message) { self.flushRows() }
      return message
    }
  }

  @discardableResult
  func writeShadow() -> String? {
    let dirty = pending.withLock { p -> Bool in
      if p.frozen { return false }
      defer {
        p.shadow = false
        p.shadowScheduled = false
      }
      return p.shadow
    }
    guard dirty else { return nil }
    let (rev, state) = store.committedSnapshot
    let marker: JSONValue = ["rev": JSONValue(rev), "at": JSONValue(clock().rounded()), "scope": .string(scope.markerName)]
    let (lastSession, lastDownloads, skipSession) = pending.withLock {
      ($0.exportedSession, $0.exportedDownloads, $0.quitSessionShadowSuppressed)
    }
    let document = scope == .everything && !skipSession && !keepsSessionFile ? store.sessionDocument(of: state) : nil
    let downloads = ShadowExport.downloadsDocument(state)
    var errors: [String] = []
    let session = document?.json()
    if let document, let session, session != lastSession {
      do {
        try Importer.writeDurably(Data(document.json(marker: marker).text().utf8), to: folder.session)
        pending.withLock { $0.exportedSession = session }
      } catch {
        errors.append("session: \(error)")
      }
    }
    if downloads != lastDownloads, !keepsDownloadsFile {
      do {
        try Importer.writeDurably(ShadowExport.downloadsJSON(state, marker: marker), to: folder.downloads)
        pending.withLock { $0.exportedDownloads = downloads }
      } catch {
        errors.append("downloads: \(error)")
      }
    }
    if errors.isEmpty {
      succeeded()
      return nil
    }
    pending.withLock {
      $0.shadow = true
      $0.shadowScheduled = true
    }
    let message = "shadow export: \(errors.joined(separator: "; "))"
    failed(message) { self.writeShadow() }
    return message
  }

  func succeeded() {
    pending.withLock { $0.failedInARow = 0 }
  }

  func failed(_ message: String, retry: @escaping @Sendable () -> Void) {
    failures.withLock {
      $0.append(message)
      if $0.count > Self.keptErrors { $0.removeFirst($0.count - Self.keptErrors) }
    }
    let attempt = pending.withLock { p -> Int in
      p.invalidateCheckpoint()
      p.failedInARow += 1
      return p.failedInARow
    }
    if attempt >= Self.troubleAfter { trouble("persistence has failed \(attempt) times in a row; last: \(message)") }
    let delay = Self.retryDelays[min(attempt - 1, Self.retryDelays.count - 1)]
    queue.asyncAfter(deadline: .now() + delay, execute: retry)
  }

  public func markShadowDirty() {
    pending.withLock {
      $0.invalidateCheckpoint()
      $0.shadow = true
    }
  }

  @discardableResult
  public func flush(timeout: TimeInterval = 0.5) -> FlushResult {
    let done = DispatchSemaphore(value: 0)
    let result = Mutex<FlushResult>(.timedOut)
    enqueueDurableFlush { saved in
      result.withLock { $0 = saved }
      done.signal()
    }
    guard done.wait(timeout: .now() + timeout) == .success else { return .timedOut }
    return result.withLock { $0 }
  }

  func enqueueDurableFlush(_ complete: @escaping @Sendable (FlushResult) -> Void) {
    let schedule = pending.withLock { p -> Bool in
      p.durableWaiters.append(complete)
      guard !p.durableFlushScheduled else { return false }
      p.durableFlushScheduled = true
      return true
    }
    if schedule { queue.async { self.flushDurableBatch() } }
  }

  func flushDurableBatch() {
    dispatchPrecondition(condition: .onQueue(queue))
    let waiters = pending.withLock { p in
      let waiters = p.durableWaiters
      p.durableWaiters.removeAll(keepingCapacity: true)
      return waiters
    }
    let result = writeEverythingDurably()
    for complete in waiters { complete(result) }
    let schedule = pending.withLock { p -> Bool in
      if !p.durableWaiters.isEmpty { return true }
      p.durableFlushScheduled = false
      return false
    }
    if schedule { queue.async { self.flushDurableBatch() } }
  }

  @discardableResult
  func writeEverythingDurably() -> FlushResult {
    dispatchPrecondition(condition: .onQueue(queue))
    let revision = store.committedSnapshot.rev
    let checkpoint = pending.withLock { p -> DurableCheckpoint? in
      guard !p.frozen, !p.rows, !p.shadow, !p.durable,
        let checkpoint = p.checkpoint, checkpoint.revision == revision, checkpoint.generation == p.generation else { return nil }
      return checkpoint
    }
    if let checkpoint, (try? database.durabilityToken()) == checkpoint.token,
      store.committedSnapshot.rev == revision,
      pending.withLock({ !$0.frozen && !$0.rows && !$0.shadow && !$0.durable && $0.generation == checkpoint.generation }) {
      return .saved
    }
    for _ in 0..<3 {
      let revision = store.committedSnapshot.rev
      let generation = pending.withLock { p -> UInt64? in
        guard !p.frozen else { return nil }
        p.checkpoint = nil
        p.rows = true
        p.durable = true
        return p.generation
      }
      guard let generation else { return .failed("persistence is frozen") }
      let failures = [flushRows(), writeShadow()].compactMap { $0 }
      if !failures.isEmpty { return .failed(failures.joined(separator: "; ")) }
      let revisionUnchanged = store.committedSnapshot.rev == revision
      let drained = pending.withLock { p in
        guard !p.rows, !p.shadow, !p.durable else { return false }
        if revisionUnchanged, !p.frozen, p.generation == generation, let token = p.lastDurableWriteToken {
          p.checkpoint = DurableCheckpoint(revision: revision, generation: generation, token: token)
        }
        return true
      }
      if drained { return .saved }
    }
    return .timedOut
  }
}

public enum ShadowExport {
  public static func downloadsDocument(_ state: BrowserState) -> JSONValue {
    PersistedState.downloadsDocument(state.downloads.filter { !$0.isPrivate }.map { $0.persisted() }, removed: state.removedDownloadIDs)
  }

  public static func downloadsJSON(_ state: BrowserState, marker: JSONValue) -> Data {
    var document = downloadsDocument(state).object ?? [:]
    document[Launcher.markerKey] = marker
    return Data(JSONValue.object(document).text().utf8)
  }
}
