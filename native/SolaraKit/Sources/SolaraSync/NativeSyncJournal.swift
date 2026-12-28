import CryptoKit
import Foundation
import SolaraModel
import SolaraSyncCore

public struct NativeSyncJournal: Sendable {
  public enum Failure: Error, Equatable {
    case refusedRecovery
    case invalidBatch
    case refusedRead
    case refusedInsert
    case conflictingBatch
    case inconclusiveListing
    case refusedPublication
  }

  private let device: String
  private let namespace: String
  private let sealedPasswords: Bool
  private let keys: SyncKeys
  private let read: @Sendable (String) async throws -> DocumentRead
  private let insertDurablyIfAbsent: @Sendable (String, String) async throws -> Bool
  private let recovered: JSONObject
  private let published: @Sendable () -> Void
  let requiresGuardedRecovery: Bool

  public init?(
    recovery: LegacySyncRecovery,
    keys: SyncKeys,
    directory: URL,
    enabled: Bool = NativeSyncSelection.enabled
  ) throws {
    guard enabled else { return nil }
    let files = try LocalDocuments.JournalFiles(directory: directory)
    try self.init(
      recovery: recovery, keys: keys, enabled: enabled,
      read: { try files.read($0).map(DocumentRead.contents) ?? .missing },
      insertDurablyIfAbsent: {
        try files.insert($0, contents: $1)
        return true
      })
  }

  public init?(
    recovery: LegacySyncRecovery,
    keys: SyncKeys,
    enabled: Bool = NativeSyncSelection.enabled,
    rebuildingMissingState: Bool = false,
    read: @escaping @Sendable (String) async throws -> DocumentRead,
    insertDurablyIfAbsent: @escaping @Sendable (String, String) async throws -> Bool,
    published: @escaping @Sendable () -> Void = {}
  ) throws {
    guard enabled else { return nil }
    guard recovery.document["enabled"] == true,
      recovery.recordsKnown || (rebuildingMissingState && recovery.rebuildsUnknownState), !recovery.journalRefused,
      !recovery.legacyJournalRead.holdsJournal,
      let device = recovery.document["deviceId"]?.string, !device.isEmpty, NativeWireKeys.decode(device) != nil
    else { throw Failure.refusedRecovery }
    if recovery.document["v"] == 2 {
      guard let transaction = recovery.document["joinTransaction"]?.string,
        let phase = recovery.document["bootstrap"]?["phase"], phase == "ready" || phase == "onboarding-completed"
      else { throw Failure.refusedRecovery }
      namespace = "sync-pairing-\(transaction)-"
    } else {
      namespace = ""
    }
    self.device = device
    requiresGuardedRecovery = rebuildingMissingState
    self.keys = keys
    sealedPasswords = recovery.sealedPasswords
    self.read = read
    self.insertDurablyIfAbsent = insertDurablyIfAbsent
    self.published = published
    recovered = recovery.journal
  }

  func belongs(to wireDevice: String) -> Bool { device.jsEquals(wireDevice) }

  func recoveredEdits(in scope: String, appliedTo state: ScopeState) -> JSMap<[Op]> {
    var edits = JSMap<[Op]>()
    for value in recovered[BookmarkString.encode(scope)]?.array ?? [] {
      let batch = LogFile(json: value)
      guard isApplied(state, Origin(batch.device, batch.seq)) else { continue }
      for op in batch.ops { edits[op.k] = (edits[op.k] ?? []) + [op] }
    }
    return edits
  }

  public func configure(_ options: inout ScopeOptions) {
    options.bookmarkWire = true
    options.nativeJournal = self
  }

  @discardableResult
  func persist(scope wireScope: String, batches: [LogFile]) async throws -> [LogFile] {
    try Task.checkCancellation()
    guard !wireScope.isEmpty, NativeWireKeys.decode(wireScope) != nil else { throw Failure.invalidBatch }
    var replaying: [LogFile] = []
    for batch in batches {
      guard batch.device.jsEquals(device), batch.seq > 0, batch.seq <= 9_007_199_254_740_991,
        batch.seq.rounded() == batch.seq, batch.at.isFinite
      else { throw Failure.invalidBatch }
      let id = LegacySyncBatchName(scope: wireScope, sequence: batch.seq)
      guard let part = NativeWireKeys.decode(id.part) else { throw Failure.invalidBatch }
      let value: JSONValue = ["journal": [wireScope: [batch.json]]]
      let body = value.bookmarkText()
      guard (try? JSONValue.parseBookmark(body, strictSyntax: true)) == value else { throw Failure.invalidBatch }
      let name = namespace + id.name
      let existing: DocumentRead
      do { existing = try await read(name) } catch is CancellationError { throw CancellationError() }
      catch { throw Failure.refusedRead }
      try Task.checkCancellation()
      switch existing {
      case .failure:
        throw Failure.refusedRead
      case .contents:
        let opened = LegacySyncLocalRead(existing, kind: .journal, part: id.part, sealedPasswords: sealedPasswords, keys: keys)
        guard opened == .opened(value) else { throw Failure.conflictingBatch }
        replaying.append(batch)
      case .missing:
        let sealed: String
        do {
          if sealedPasswords {
            sealed = try LocalDocuments.seal(body, .journal, part: part, keys: keys).base64EncodedString()
          } else {
            sealed = try keys.seal(Data(body.utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: part)).base64EncodedString()
          }
        } catch {
          throw Failure.invalidBatch
        }
        try Task.checkCancellation()
        let landed: Bool
        do { landed = try await insertDurablyIfAbsent(name, sealed) } catch is CancellationError { throw CancellationError() }
        catch { throw Failure.refusedInsert }
        try Task.checkCancellation()
        guard landed else { throw Failure.refusedInsert }
        if recovered[wireScope]?.array?.contains(batch.json) == true { replaying.append(batch) }
      }
    }
    return replaying
  }

  func publish(_ batch: LogFile, scope: String, transport: SyncTransport) async throws -> String {
    try Task.checkCancellation()
    let id: String
    do { id = try await transport.write(scope, batch.transportJSON.bookmarkText()) } catch is CancellationError { throw CancellationError() }
    catch { throw Failure.refusedPublication }
    try Task.checkCancellation()
    guard !id.isEmpty else { throw Failure.refusedPublication }
    published()
    return id
  }

  enum Receipt {
    case log(String)
    case snapshot
  }

  func receipts(
    for batches: [LogFile], scope: String, state: ScopeState, transport: SyncTransport, now: Double, giveUp: Double, budget: NativeSyncScanBudget? = nil
  ) async throws -> [Double: Receipt] {
    guard !batches.isEmpty else { return [:] }
    var incomplete = false
    func noteDamage(_ id: String, age: Double = 0) {
      let key = BookmarkString.encode(id)
      let firstSeen = min(state.damaged[key] ?? now, now - age)
      state.damaged[key] = firstSeen
      if now - firstSeen <= giveUp { incomplete = true }
    }
    func notePending(_ id: String) {
      let key = BookmarkString.encode(id)
      let firstSeen = min(state.pendingSince?[key] ?? now, now)
      if state.pendingSince == nil { state.pendingSince = [:] }
      state.pendingSince?[key] = firstSeen
      if now - firstSeen <= giveUp { incomplete = true }
    }
    var matching: [Double: LogFile] = [:]
    for batch in batches {
      guard matching.updateValue(batch, forKey: batch.seq) == nil else { throw Failure.invalidBatch }
    }
    var expectedDigests: [Double: String] = [:]
    var expectedOrderedDigests: [Double: String] = [:]
    var coverage: Double = 0
    var matches: [Double: Receipt] = [:]
    func inspect(_ id: String, _ file: JSONValue) throws {
      if file["kind"] == "log" {
        guard file["device"] == .string(device), let sequence = file["seq"]?.number, let batch = matching[sequence] else { return }
        guard file == batch.transportJSON || file == batch.json else { throw Failure.conflictingBatch }
        matches[sequence] = .log(BookmarkString.encode(id))
      } else {
        coverage = max(coverage, file["vv"]?[device]?.number ?? 0)
      }
    }
    if let folder = transport as? NativeSyncFolderTransport {
      let entries = try await folder.inventory(scope)
      var cache = budget == nil ? [:] : state.unknown["folderReceiptScan"]?.object ?? [:]
      if budget != nil {
        for (id, value) in folder.scanMemory.receipts(scope) { cache[id] = value }
        let present = Set<JSKey>(entries.map { JSKey($0.id) })
        cache = JSONObject(cache.filter { present.contains(JSKey($0.key)) })
      }
      let firstReplay = matching.keys.min()!
      var snapshots: [(SyncVault.Entry, Double)] = []
      var completed = false
      defer {
        if budget != nil {
          if completed { cache = JSONObject(cache.filter { $0.value["file"] != nil }) }
          state.unknown["folderReceiptScan"] = cache.isEmpty ? nil : .object(cache)
          folder.saveReceiptScan(scope, cache)
        }
      }
      for entry in entries {
        try Task.checkCancellation()
        let known = state.files[entry.id]
        if known != nil && !entry.isDownloaded {
          cache[entry.id] = nil
          continue
        }
        var meta: FileMeta?
        var orderedDigest: String?
        if let known, known.matches(entry.fingerprint), known.k != .log || known.batchDigest != nil || !known.d.jsEquals(device) {
          meta = known
          cache[entry.id] = nil
        } else {
          let scanned: NativeSyncScanEntry
          if let cached = NativeSyncScanEntry(cache[entry.id], matching: entry) {
            scanned = cached
          } else {
            if budget?.exhausted == true { throw NativeSyncScanBudget.Deferred() }
            let result = try await folder.readReplica(scope, entry, requestDownload: known == nil)
            scanned = NativeSyncScanEntry(entry, result: result, journal: self)
            if budget != nil { cache[entry.id] = scanned.saved }
          }
          meta = scanned.file
          orderedDigest = scanned.saved["orderedBatchDigest"]?.string
          switch scanned.unread {
          case .notDownloaded where known != nil: break
          case .pending, .notDownloaded: notePending(entry.id)
          case .damaged(let age):
            if known?.k != .bad { noteDamage(entry.id, age: age) }
          default: break
          }
        }
        if let meta {
          switch meta.k {
          case .bad: break
          case .snapshot:
            if let sequence = meta.vv?[device], sequence >= firstReplay {
              snapshots.append((entry, sequence))
            }
          case .log:
            guard meta.d.jsEquals(device), let sequence = meta.s, let batch = matching[sequence] else { continue }
            guard try await folder.receiptAvailable(scope, entry) else {
              if known == nil { notePending(entry.id) }
              continue
            }
            if let orderedDigest {
              let expected = expectedOrderedDigests[sequence] ?? Self.digest(batch.transportJSON, sortedKeys: false)
              expectedOrderedDigests[sequence] = expected
              guard orderedDigest == expected || orderedDigest == Self.digest(batch.json, sortedKeys: false) else { throw Failure.conflictingBatch }
            } else {
              let expected = expectedDigests[sequence] ?? Self.digest(batch.transportJSON)
              expectedDigests[sequence] = expected
              guard meta.batchDigest == expected || meta.batchDigest == Self.digest(batch.json) else { throw Failure.conflictingBatch }
            }
            matches[sequence] = .log(entry.id)
          }
        }
      }
      completed = true
      try await folder.checkAdmission()
      if !incomplete, let lowest = batches.filter({ matches[$0.seq] == nil }).map(\.seq).min() {
        for (entry, sequence) in snapshots.sorted(by: { $0.1 > $1.1 }) where sequence >= lowest {
          if try await folder.receiptAvailable(scope, entry) {
            coverage = sequence
            break
          }
          if state.files[entry.id] == nil { notePending(entry.id) }
        }
      }
      if incomplete, budget != nil { throw NativeSyncScanBudget.Deferred() }
    } else {
      let ignored = state.files.filter { _, file in file.k == .bad }.keys.compactMap(NativeWireKeys.decode)
      let listing: Listing
      do { listing = try await transport.read(scope, ignored) } catch is CancellationError { throw CancellationError() }
      catch { throw Failure.inconclusiveListing }
      try Task.checkCancellation()
      let present = Set<JSKey>(listing.present.map(JSKey.init))
      let classifiedIDs = listing.files.map(\.id) + listing.pending + listing.damaged.map(\.id)
      let classified = Set<JSKey>(classifiedIDs.map(JSKey.init))
      guard !present.contains(JSKey("")), present.count == listing.present.count, classified.count == classifiedIDs.count,
        classified.isSubset(of: present), present.isSubset(of: classified.union(ignored.map(JSKey.init)))
      else { throw Failure.inconclusiveListing }

      for (id, age) in listing.damaged {
        guard age.isFinite, age >= 0 else { throw Failure.inconclusiveListing }
        noteDamage(id, age: age)
      }
      for id in listing.pending { notePending(id) }
      for (id, payload) in listing.files {
        try Task.checkCancellation()
        guard let file = try? JSONValue.parseBookmark(payload, strictSyntax: true), admissibleReplicaFile(file)
        else { noteDamage(id); continue }
        try inspect(id, file)
      }
    }
    guard !incomplete else { throw Failure.inconclusiveListing }
    for batch in batches where batch.seq <= coverage && matches[batch.seq] == nil {
      matches[batch.seq] = .snapshot
    }
    return matches
  }

  static func digest(_ file: JSONValue, sortedKeys: Bool = true) -> String {
    Data(SHA256.hash(data: Data(file.bookmarkText(sortedKeys: sortedKeys).utf8))).base64EncodedString()
  }
}
