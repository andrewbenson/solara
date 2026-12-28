import Foundation
import os
import SolaraModel
import SolaraSyncCore

public final class NativeSyncScanMemory: Sendable {
  private struct Progress: Sendable {
    var receipts = JSMap<JSONObject>()
    var pulls = JSMap<NativeSyncPullResume>()
    var lastProfile: String?
  }

  private let progress = OSAllocatedUnfairLock(initialState: Progress())

  public init() {}

  func receipts(_ scope: String) -> JSONObject { progress.withLock { $0.receipts[scope] ?? [:] } }

  func saveReceipts(_ scope: String, _ entries: JSONObject) {
    progress.withLock { $0.receipts[scope] = entries.isEmpty ? nil : entries }
  }

  func hasPull(_ scope: String) -> Bool { progress.withLock { $0.pulls[scope] != nil } }

  func takePull(_ scope: String) -> NativeSyncPullResume? {
    progress.withLock { $0.pulls.removeValue(forKey: scope) }
  }

  func savePull(_ scope: String, _ resume: NativeSyncPullResume) {
    progress.withLock { $0.pulls[scope] = resume }
  }

  func clearVerifiedWork(receipts: Set<JSKey>, pulls: Set<JSKey>) {
    progress.withLock {
      for scope in receipts { $0.receipts[scope.text] = nil }
      for scope in pulls { $0.pulls[scope.text] = nil }
    }
  }

  func orderedProfiles(_ profiles: [String]) -> [String] {
    let last = progress.withLock { $0.lastProfile }
    guard let last, let index = profiles.firstIndex(of: last) else { return profiles }
    let next = profiles.index(after: index)
    return Array(profiles[next...] + profiles[..<next])
  }

  func visitedProfile(_ profile: String) { progress.withLock { $0.lastProfile = profile } }
}

final class NativeSyncScanBudget: Sendable {
  private let limit: Duration?
  private let cycleDeadline: ContinuousClock.Instant?
  private let started = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
  private let shouldYield: (@Sendable (ContinuousClock.Instant) -> Bool)?

  init(limit: Duration?, cycleDeadline: ContinuousClock.Instant?, shouldYield: (@Sendable (ContinuousClock.Instant) -> Bool)?) {
    self.limit = limit
    self.cycleDeadline = cycleDeadline
    self.shouldYield = shouldYield
  }

  var exhausted: Bool {
    let now = ContinuousClock.now
    let start = started.withLock { start in
      if let start { return start }
      start = now
      return now
    }
    return cycleDeadline.map { now >= $0 } == true
      || limit.map { start.duration(to: now) >= $0 } == true || shouldYield?(start) == true
  }

  struct Deferred: Error {}
}

struct NativeSyncScanEntry {
  let saved: JSONValue

  init?(_ saved: JSONValue?, matching entry: SyncVault.Entry) {
    guard let saved, saved["version"]?.string == entry.fingerprint,
      saved["downloaded"]?.bool == entry.isDownloaded else { return nil }
    self.saved = saved
  }

  init(_ entry: SyncVault.Entry, result: NativeSyncFolderTransport.ReplicaRead, journal: NativeSyncJournal?) {
    var saved: JSONObject = ["downloaded": .bool(entry.isDownloaded)]
    saved["version"] = entry.fingerprint.map(JSONValue.string)
    switch result {
    case .file(let value):
      let device = value["device"]!.string!
      var meta = FileMeta(
        d: device, k: value["kind"] == "log" ? .log : .snapshot, s: value["seq"]?.number,
        vv: value["vv"].map(numbers), at: value["at"]!.number!)
      if meta.k == .log, journal?.belongs(to: device) == true {
        meta.batchDigest = NativeSyncJournal.digest(value)
        saved["orderedBatchDigest"] = .string(NativeSyncJournal.digest(value, sortedKeys: false))
      }
      saved["file"] = meta.json
    case .pending: saved["pending"] = true
    case .notDownloaded: saved["evicted"] = true
    case .damaged(let age): saved["damaged"] = .number(age)
    }
    self.saved = .object(saved)
  }

  var file: FileMeta? {
    guard let value = saved["file"] else { return nil }
    var meta = FileMeta(json: value)
    meta.fingerprint = saved["version"]?.string
    return meta
  }
  var unread: NativeSyncFolderTransport.ReplicaRead? {
    if let age = saved["damaged"]?.number { return .damaged(age) }
    if saved["pending"] == true { return .pending }
    if saved["evicted"] == true { return .notDownloaded }
    return nil
  }
}

public actor NativeSyncFolderTransport: SyncTransport {
  public enum Failure: Error {
    case readRefused
    case writeRefused
  }

  private let vault: SyncVault
  nonisolated let operation: SyncVault.Operation
  private let keys: SyncKeys
  private let sealedPasswords: Bool
  private let admitted: @Sendable () -> Bool
  nonisolated let scanMemory: NativeSyncScanMemory
  private nonisolated let scanBudget: Duration?
  private nonisolated let cycleDeadline: ContinuousClock.Instant?
  private nonisolated let scanShouldYield: (@Sendable (ContinuousClock.Instant) -> Bool)?
  private struct ScannedScopes: Sendable {
    var receipts: Set<JSKey> = []
    var pulls: Set<JSKey> = []
  }
  private let scannedScopes = OSAllocatedUnfairLock(initialState: ScannedScopes())

  public init(
    folder: URL, keys: SyncKeys, sealedPasswords: Bool, admitted: @escaping @Sendable () -> Bool = { true },
    verifyFolder: @escaping @Sendable () throws -> Void = {},
    scanBudget: Duration? = nil, cycleDeadline: ContinuousClock.Instant? = nil,
    scanMemory: NativeSyncScanMemory = NativeSyncScanMemory(),
    scanShouldYield: (@Sendable (ContinuousClock.Instant) -> Bool)? = nil
  ) {

    let binding = SyncVault.Operation(folder: folder, keys: keys, verifyOwner: verifyFolder)
    self.operation = binding
    vault = SyncVault(folder: folder, keys: keys, operation: binding)
    self.keys = keys
    self.sealedPasswords = sealedPasswords
    self.admitted = admitted
    self.scanBudget = scanBudget
    self.cycleDeadline = cycleDeadline
    self.scanMemory = scanMemory
    self.scanShouldYield = scanShouldYield
  }

  public init(folder: URL, entropy: Data, sealedPasswords: Bool) {
    self.init(folder: folder, keys: SyncKeys(entropy: entropy), sealedPasswords: sealedPasswords)
  }

  nonisolated func beginScan(_ scope: String) -> NativeSyncScanBudget? {
    guard scanBudget != nil || cycleDeadline != nil || scanShouldYield != nil else { return nil }
    return NativeSyncScanBudget(limit: scanBudget, cycleDeadline: cycleDeadline, shouldYield: scanShouldYield)
  }

  nonisolated var cycleBudgetExhausted: Bool {
    cycleDeadline.map { ContinuousClock.now >= $0 } == true
  }

  nonisolated func saveReceiptScan(_ scope: String, _ entries: JSONObject) {
    scanMemory.saveReceipts(scope, entries)
    scannedScopes.withLock { _ = $0.receipts.insert(JSKey(scope)) }
  }

  nonisolated func savePullScan(_ scope: String, _ resume: NativeSyncPullResume, completed: Bool) {
    scanMemory.savePull(scope, resume)
    scannedScopes.withLock {
      $0.pulls.insert(JSKey(scope))
      if completed { $0.receipts.insert(JSKey(scope)) }
    }
  }

  public nonisolated func scanCheckpointSaved() {
    let saved = scannedScopes.withLock { $0 }
    scanMemory.clearVerifiedWork(receipts: saved.receipts, pulls: saved.pulls)
  }

  func checkAdmission() throws {
    try Task.checkCancellation()
    guard admitted() else { throw CancellationError() }
    try checkLocation()
  }

  private func checkLocation() throws {
    guard operation.current else { throw SyncVault.Operation.Unavailable() }
  }

  public func chainStatus() throws -> String {
    try Task.checkCancellation()
    guard admitted() else { throw CancellationError() }
    let values = try? vault.folder.resourceValues(forKeys: [.isDirectoryKey])
    guard values?.isDirectory == true else { return "unavailable" }
    let present = vault.chainExists()
    if !present && operation.location == nil { return "missing" }
    try operation.verify()
    try checkAdmission()
    return present ? "ok" : "missing"
  }

  public func read(_ scope: String, _ known: [String]) throws -> Listing {
    try checkAdmission()
    let raw: SyncVault.Listing
    do { raw = try vault.readFromExistingChain(scope: scope, skipping: known) }
    catch { throw Failure.readRefused }
    try checkAdmission()
    var files: [(String, String)] = []
    var damaged = raw.damaged.map { ($0.id, $0.age * 1_000) }
    for file in raw.files {
      try checkAdmission()
      guard let payload = String(data: file.payload, encoding: .utf8),
        (try? JSONValue.parseBookmark(payload, strictSyntax: true)) != nil
      else {
        damaged.append((file.id, 0))
        continue
      }
      if sealedPasswords {
        if let sealed = try? PasswordValues.convert(payload, .folderFile, .seal, keys: keys) {
          files.append((file.id, sealed))
        } else {
          damaged.append((file.id, 0))
        }
      } else {
        files.append((file.id, payload))
      }
    }
    try checkAdmission()
    return Listing(files: files, pending: raw.pending, damaged: damaged, present: raw.present)
  }

  enum ReplicaRead: Sendable {
    case file(JSONValue)
    case pending
    case notDownloaded
    case damaged(Double)
  }

  func inventory(_ scope: String) throws -> [SyncVault.Entry] {
    try checkAdmission()
    do {
      let entries = try autoreleasepool { try vault.entriesFromExistingChain(scope) }
      try checkLocation()
      return entries
    } catch {
      throw NativeSyncJournal.Failure.inconclusiveListing
    }
  }

  func receiptAvailable(_ scope: String, _ entry: SyncVault.Entry) throws -> Bool {
    try checkAdmission()
    let result: Bool = vault.receiptAvailable(entry, scope: scope)
    try checkLocation()
    return result
  }

  func readReplica(_ scope: String, _ entry: SyncVault.Entry, requestDownload: Bool) throws -> ReplicaRead {
    try checkAdmission()
    let result: ReplicaRead = autoreleasepool {
      switch vault.readEntry(entry, scope: scope, requestDownload: requestDownload) {
      case .pending: return .pending
      case .notDownloaded: return .notDownloaded
      case .damaged(let age): return .damaged(age * 1_000)
      case .payload(let data):
        guard let file = try? JSONValue.parseBookmark(data, strictSyntax: true), admissibleReplicaFile(file) else {
          return .damaged(0)
        }
        guard sealedPasswords, hasPasswordRecords(file) else { return .file(file) }
        guard let text = String(data: data, encoding: .utf8),
          let sealed = try? PasswordValues.convert(text, .folderFile, .seal, keys: keys),
          let converted = try? JSONValue.parseBookmark(sealed, strictSyntax: true) else { return .damaged(0) }
        return .file(converted)
      }
    }
    try checkLocation()
    return result
  }

  private func hasPasswordRecords(_ file: JSONValue) -> Bool {
    if file["kind"] == "log" {
      return file["ops"]?.array?.contains { $0["k"]?.string?.jsStartsWith("pw:") == true } == true
    }
    return file["records"]?.object?.contains { key, _ in key.jsStartsWith("pw:") } == true
  }

  func firstPruneWitness(_ scope: String, candidates: [(id: String, fingerprint: String)]) throws -> String? {
    try checkAdmission()
    let result: String? = vault.firstPruneWitness(scope: scope, candidates: candidates)
    try checkLocation()
    return result
  }

  func prune(_ scope: String, snapshot: String, version: String, targets: [(id: String, fingerprint: String)], before: Double,
    budget: NativeSyncScanBudget?
  ) throws -> [String] {
    try checkAdmission()
    let removed = try vault.pruneCovered(scope: scope, snapshot: snapshot, version: version, targets: targets,
      modifiedBefore: before / 1_000, admitted: admitted, shouldYield: { budget?.exhausted == true })
    try checkAdmission()
    return removed
  }

  public func write(_ scope: String, _ payload: String) throws -> String {
    do { try checkAdmission() }
    catch is SyncVault.Operation.Unavailable { throw Failure.writeRefused }
    guard let file = try? JSONValue.parseBookmark(payload, strictSyntax: true), admissibleReplicaFile(file) else {
      throw Failure.writeRefused
    }
    let receipt: String
    do {
      let body = sealedPasswords ? try SealedPasswords.folderPayload(payload, keys: keys) : payload
      try checkAdmission()
      receipt = try vault.writeToExistingChain(scope: scope, payload: Data(body.utf8), admitted: admitted)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw Failure.writeRefused
    }
    try checkAdmission()
    return receipt
  }

  public func remove(_ scope: String, _ ids: [String]) throws {
    try checkAdmission()
    try vault.removeFromExistingChain(scope: scope, ids: ids, admitted: admitted)
    try checkAdmission()
  }
}
