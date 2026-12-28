import CryptoKit
import Foundation
import SolaraModel
import SolaraSyncCore

public struct NativeSyncRecoveryMemory: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  public var description: String { "Native sync recovery memory" }
  public var debugDescription: String { description }

  let since: Double
  let device: JSKey
  var unverified: Set<JSKey>
  var looked: JSMap<Set<JSKey>>
  var delivered = JSMap<JSMap<Set<Data>>>()
  var baselines = JSMap<JSMap<JSMap<String>>>()
  var revival: JSONObject

  public func canPrune(scope wireName: String) -> Bool {
    guard let name = NativeWireKeys.decode(wireName) else { return false }
    return !unverified.contains(JSKey(name)) && revival[name] == nil
  }

  public init(_ recovery: LegacySyncRecovery, now: Double) throws {
    func names(_ values: [String]) throws -> [String] {
      try values.map {
        guard let name = NativeWireKeys.decode($0), name == "app" || name.jsStartsWith("p:") else {
          throw SyncError(description: "Sync recovery scope was not admitted")
        }
        return name
      }
    }
    guard let wireDevice = recovery.document["deviceId"]?.string, NativeWireKeys.decode(wireDevice) != nil else {
      throw SyncError(description: "Sync recovery device was not admitted")
    }
    let scopes = try names(recovery.unverified)
    device = JSKey(wireDevice)
    since = now
    unverified = Set<JSKey>(scopes.map(JSKey.init))
    looked = JSMap(scopes.map { ($0, Set<JSKey>()) })
    revival = JSMap(zip(try names(recovery.revivalBatches.keys), recovery.revivalBatches.values).map { ($0, $1) })
  }
}

final class NativeSyncRecoveryGuard {
  private let state: ScopeState
  private let fresh: Bool
  private let now: Double
  private let since: Double
  private(set) var looked: Set<JSKey>?
  private(set) var delivered: JSMap<Set<Data>>
  private(set) var baselines: JSMap<JSMap<String>>
  private(set) var revival: [LogFile]?
  private(set) var verified = false
  private var priorStamps = JSMap<HLC>()
  private var pulled = false
  private var downloading = false
  private var ready = Set<JSKey>()
  private var heldBack = Set<JSKey>()

  init(_ memory: NativeSyncRecoveryMemory, scope: String, state: ScopeState, now: Double) {
    self.state = state
    self.now = now
    since = memory.since
    fresh = memory.unverified.contains(JSKey(scope))
    looked = memory.looked[scope]
    delivered = memory.delivered[scope] ?? [:]
    baselines = memory.baselines[scope] ?? [:]
    revival = memory.revival[scope]?.array?.map(LogFile.init(json:))
    if fresh && !state.outbox.isEmpty {
      state.unknown["heldOutbox"] = .array((state.unknown["heldOutbox"]?.array ?? []) + state.outbox.map(\.json))
      state.outbox = []
    }
  }

  private var waiting: Bool { fresh && downloading && now - since < downloadHoldMs }

  private var stillDownloading: Bool {
    let young: (Double) -> Bool = { self.now - $0 <= ScopeOptions().damagedGiveUp }
    return state.pendingSince?.values.contains(where: young) == true
      || state.damaged.contains { id, at in state.files[id] == nil && young(at) }
  }

  func permitsApply(_ prefix: String) -> Bool {
    !waiting && !(rebuilding(prefix) && stillDownloading)
  }

  func applyBase(_ key: String, prefix: String) -> String? {
    guard rebuilding(prefix) || heldBack.contains(JSKey(key)) else { return nil }
    return baselines[prefix]?[key]
  }

  private func rebuilding(_ prefix: String) -> Bool {
    guard let rebuild = state.unknown["rebuild"] else { return false }
    return rebuild["settled"]?.array?.contains(.string(prefix)) != true
  }

  func prepare(_ adapters: [SyncAdapter], retiring: Bool) async throws -> [SyncAdapter] {
    let needingNotes = adapters.filter {
      (fresh || rebuilding($0.prefix)) && !$0.ownsItsChanges && baselines[$0.prefix] == nil && $0.prefix != "ext:"
    }
    let ordered = needingNotes.filter { $0.prefix != "pw:" } + needingNotes.filter { $0.prefix == "pw:" }
    if !retiring {
      var context = ExtractContext(base: { _ in nil }, queued: { _ in false }, now: now, known: { _ in false },
        remote: { _ in nil }, stamp: { _ in nil }, downloading: { false })
      context.bookmarkWire = true
      for adapter in ordered {
        let extraction = try await adapter.extract(context)
        try Task.checkCancellation()
        if let extraction { noteBaseline(extraction, prefix: adapter.prefix) }
      }
    }
    return adapters.map { GuardedAdapter($0, recovery: self, retiring: retiring) }
  }

  func beginPull() {
    if state.unknown["folderScanObserved"] == nil { priorStamps = state.records.mapValues(\.h) }
  }

  func saveScanObservation() -> JSONValue {
    ["stamps": .object(priorStamps.mapValues(JSONValue.string)),
     "delivered": .object(delivered.mapValues { JSONValue($0.map { $0.base64EncodedString() }.sorted()) })]
  }

  func restoreScanObservation(_ saved: JSONValue) {
    priorStamps = JSMap((saved["stamps"]?.object ?? [:]).compactMap { key, value in value.string.map { (key, $0) } })
    for (key, values) in saved["delivered"]?.object ?? [:] {
      let digests = (values.array ?? []).compactMap { $0.string.flatMap { Data(base64Encoded: $0) } }
      delivered[key] = (delivered[key] ?? []).union(digests)
    }
  }

  func classify(_ hasIncompleteFiles: Bool) {
    downloading = hasIncompleteFiles
    priorStamps = [:]
  }

  func observe(_ file: ParsedFile) {
    switch file {
    case .log(let log):
      for op in log.ops { noteDelivered(op.k, value: op.v, stamp: op.h) }
    case .snapshot(let snapshot):
      for (key, record) in snapshot.records { noteDelivered(key, value: record.v, stamp: record.h) }
    }
  }

  private func noteDelivered(_ key: String, value: JSONValue, stamp: HLC) {
    if let old = priorStamps[key], !BookmarkString.precedes(old, stamp) { return }
    var values = delivered[key] ?? []
    values.insert(deliveredDigest(value))
    delivered[key] = values
  }

  func afterPull(device: String, recovered: JSMap<[Op]> = [:]) throws {
    pulled = true
    guard !waiting else { return }
    verified = true
    if fresh {
      let covered = max(state.vv[device] ?? 0, state.extra[device]?.max() ?? 0)
      guard covered >= 0, covered <= 9_007_199_254_740_991, covered.rounded() == covered else {
        throw SyncError(description: "Sync recovery sequence was not admitted")
      }
      if covered > state.seq {
        state.seq = covered
        if state.unknown["rebuild"] == nil { state.unknown["rebuild"] = ["since": .number(now)] }
      }
    }
    if let held = state.unknown.removeValue(forKey: "heldOutbox")?.array?.map(Op.init(json:)) {
      let unseen = held.filter { op in
        recovered[op.k]?.contains { $0.h.jsEquals(op.h) && $0.v == op.v } != true
      }
      for op in unseen {
        if let record = state.records[op.k], record.h.jsEquals(op.h) {
          state.records[op.k] = SyncRecord(h: record.h, v: record.v, o: Origin(device, state.seq + 1))
        }
      }
      state.outbox = unseen + state.outbox
    }
    for file in revival ?? [] {
      for op in file.ops {
        if let record = state.records[op.k], !BookmarkString.precedes(record.h, op.h) { continue }
        state.records[op.k] = SyncRecord(h: op.h, v: op.v, o: Origin(device, state.seq + 1))
        state.outbox.append(op)
      }
    }
    if revival != nil { revival = [] }
  }

  private func noteBaseline(_ extraction: Extraction, prefix: String) {
    guard baselines[prefix] == nil else { return }
    let baseline = JSMap(extraction.values.map { ($0.key, recoveryChoice($0.value)) })
    baselines[prefix] = baseline
    if rebuilding(prefix) { saveNotes(notes(prefix, baseline), prefix) }
  }

  private func notes(_ prefix: String, _ baseline: JSMap<String>) -> JSONObject {
    state.unknown["rebuild"]?["noted"]?[prefix]?.object ?? baseline.mapValues { .string(PasswordText.notedDigest($0)) }
  }

  private func saveNotes(_ notes: JSONObject?, _ prefix: String) {
    guard var rebuild = state.unknown["rebuild"]?.object else { return }
    var byPrefix = rebuild["noted"]?.object ?? [:]
    byPrefix[prefix] = notes.map(JSONValue.object)
    rebuild["noted"] = .object(byPrefix)
    state.unknown["rebuild"] = .object(rebuild)
  }

  func settle(_ adapters: [SyncAdapter], allTypes: Bool) {
    guard pulled, !stillDownloading, var rebuild = state.unknown["rebuild"]?.object else { return }
    let prefixes = adapters.map(\.prefix).sorted { $0.jsLength > $1.jsLength }
    func owns(_ key: String, _ prefix: String) -> Bool {
      prefixes.first { key.jsStartsWith($0) }?.jsEquals(prefix) == true
    }
    var settled = rebuild["settled"]?.array ?? []
    var noted = rebuild["noted"]?.object
    for adapter in adapters {
      let prefix = adapter.prefix
      guard ready.contains(JSKey(prefix)), rebuilding(prefix),
        !state.unapplied.contains(where: { owns($0, prefix) }) else { continue }
      if !adapter.ownsItsChanges {
        let expected = notes(prefix, baselines[prefix] ?? [:])
        let stale = OrderedSet(state.records.keys + expected.keys).elements.filter { key in
          guard owns(key, prefix), let record = state.records[key] else { return false }
          let digest: JSONValue? = record.v.isNull ? nil : .string(PasswordText.notedDigest(recoveryChoice(record.v)))
          return digest != expected[key]
        }
        if !stale.isEmpty {
          state.unapplied += stale
          continue
        }
      }
      settled.append(.string(prefix))
      noted?[prefix] = nil
    }
    if allTypes && prefixes.allSatisfy({ settled.contains(.string($0)) }) {
      state.unknown["rebuild"] = nil
    } else if settled != (rebuild["settled"]?.array ?? []) {
      rebuild["settled"] = .array(settled)
      rebuild["noted"] = noted.map(JSONValue.object)
      state.unknown["rebuild"] = .object(rebuild)
    }
  }

  private final class GuardedAdapter: SyncAdapter {
    let inner: SyncAdapter
    let recovery: NativeSyncRecoveryGuard
    let retiring: Bool

    init(_ inner: SyncAdapter, recovery: NativeSyncRecoveryGuard, retiring: Bool) {
      self.inner = inner
      self.recovery = recovery
      self.retiring = retiring
    }

    var prefix: String { inner.prefix }
    var requiresNativeWireKeys: Bool { inner.requiresNativeWireKeys }
    var adoptRemoteOnJoin: Bool { !recovery.rebuilding(prefix) && inner.adoptRemoteOnJoin }
    var publishAfterPull: Bool { inner.publishAfterPull }
    var publishOnlyAfterPull: Bool { true }
    var ownsItsChanges: Bool { inner.ownsItsChanges }
    var originalEditTime: Bool { inner.originalEditTime }
    func editedAt(_ value: JSONValue) -> Double? { inner.editedAt(value) }

    func extract(_ context: ExtractContext) async throws -> Extraction? {
      guard recovery.pulled, !recovery.waiting else { return nil }
      let value = try await inner.extract(context)
      try Task.checkCancellation()
      guard let value, !retiring else { return value }
      recovery.ready.insert(JSKey(prefix))
      let firstLook = recovery.looked.map { !$0.contains(JSKey(prefix)) } ?? false
      recovery.looked?.insert(JSKey(prefix))
      let rebuild = recovery.rebuilding(prefix)
      guard !ownsItsChanges, firstLook || rebuild else { return value }
      return recovery.filter(value, context: context, prefix: prefix, rebuilding: rebuild)
    }

    func apply(
      _ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords
    ) async throws -> Bool? {
      try await applyKeys(visible, changed, base, records) != .failed
    }

    func applyKeys(
      _ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords
    ) async throws -> ApplyOutcome {
      let rebuild = recovery.rebuilding(prefix)
      var refusal: ApplyRefusal?
      let outcome: ApplyOutcome
      do {
        outcome = try await inner.applyKeys(visible, changed, base, records)
      } catch let error as ApplyRefusal {
        refusal = error
        outcome = .written(changed.filter { key in !error.refused.contains { $0.jsEquals(key) } })
      }
      try Task.checkCancellation()
      if outcome != .failed {
        let written: [String]
        if (refusal != nil || records.tracksWrittenKeys), case .written(let keys) = outcome { written = keys }
        else { written = changed }
        recovery.noteApplied(written, visible: visible, prefix: prefix, rebuilding: rebuild)
      }
      if let refusal { throw refusal }
      return outcome
    }
  }

  private func noteApplied(_ keys: [String], visible: [(key: String, value: JSONValue)], prefix: String, rebuilding: Bool) {
    guard var baseline = baselines[prefix] else { return }
    let values = JSMap(visible.map { ($0.key, recoveryChoice($0.value)) })
    var noted = rebuilding ? notes(prefix, baseline) : nil
    for key in keys {
      baseline[key] = values[key]
      noted?[key] = values[key].map { .string(PasswordText.notedDigest($0)) }
    }
    baselines[prefix] = baseline
    if let noted { saveNotes(noted, prefix) }
  }

  private func filter(_ extraction: Extraction, context: ExtractContext, prefix: String, rebuilding: Bool) -> Extraction {
    noteBaseline(extraction, prefix: prefix)
    var kept = baselines[prefix] ?? [:]
    var noted = rebuilding ? notes(prefix, kept) : nil
    let proposed = JSMap(extraction.values.map { ($0.key, $0.value ?? .null) })
    let unapplied = Set<JSKey>(state.unapplied.map(JSKey.init))
    let delivered = self.delivered
    let downloading = rebuilding && stillDownloading
    func fromFolder(_ key: String, _ value: JSONValue) -> Bool {
      delivered[key]?.contains(deliveredDigest(value)) == true
        || (!rebuilding && prefix != "pw:" && unapplied.contains(JSKey(key)))
    }
    func edited(_ key: String, _ value: JSONValue) -> Bool {
      let choice = recoveryChoice(value)
      if let noted { return noted[key] != .string(PasswordText.notedDigest(choice)) }
      return kept[key]?.jsEquals(choice) != true
    }
    func changedHere(_ key: String, _ value: JSONValue) -> Bool {
      kept[key].map { !$0.jsEquals(recoveryChoice(value)) } ?? false
    }
    func publishes(_ key: String, _ value: JSONValue) -> Bool {
      if extraction.stamp?(key) != nil || !context.known(key) { return !downloading }
      if !rebuilding { return edited(key, value) || !fromFolder(key, value) }
      let recorded = state.records[key].map { !$0.v.isNull && recoveryChoice($0.v).jsEquals(recoveryChoice(value)) } ?? false
      return !recorded && (changedHere(key, value) || (edited(key, value) && !fromFolder(key, value)))
    }

    let values = proposed.filter(publishes)
    let removals = extraction.remove.filter {
      extraction.departures.contains($0) ? !stillDownloading && !self.downloading : publishes($0, .null)
    }
    let gone = (noted?.keys ?? kept.keys).filter {
      $0.jsStartsWith(prefix) && proposed[$0] == nil && extraction.ignore?($0) != true && context.known($0)
    }
    let deleted = Set<JSKey>(gone.filter { !rebuilding || kept[$0] != nil || !fromFolder($0, .null) }.map(JSKey.init))
    for key in gone where deleted.contains(JSKey(key)) && state.base[key] == nil {
      if let record = state.records[key], !record.v.isNull { state.base[key] = BookmarkWire.canonicalBookmark(record.v) }
    }
    let backToBase = Set<JSKey>(values.compactMap { key, value in
      (rebuilding ? changedHere(key, value) : edited(key, value)) && state.base[key]?.jsEquals(BookmarkWire.canonicalBookmark(value)) == true
        ? JSKey(key) : nil
    })
    for (key, value) in proposed where values[key] != nil || (rebuilding && context.known(key) && edited(key, value)) {
      let choice = recoveryChoice(value)
      kept[key] = choice
      noted?[key] = .string(PasswordText.notedDigest(choice))
    }
    for key in gone {
      kept[key] = nil
      noted?[key] = nil
    }
    baselines[prefix] = kept
    if let noted { saveNotes(noted, prefix) }
    for key in proposed.keys where context.known(key) && values[key] == nil { heldBack.insert(JSKey(key)) }

    var result = extraction
    result.values = extraction.values.filter { values[$0.key] != nil }
    result.remove = removals
    result.ignore = { key in
      extraction.ignore?(key) == true || (values[key] == nil && !deleted.contains(JSKey(key))
        && (rebuilding || fromFolder(key, proposed[key] ?? .null)))
    }
    result.republish = { backToBase.contains(JSKey($0)) || extraction.republish?($0) == true }
    return result
  }
}

private func recoveryChoice(_ value: JSONValue?) -> String {
  var value = value ?? .null
  if var fields = value.object, fields.removeValue(forKey: "pos") != nil { value = .object(fields) }
  return BookmarkWire.canonicalBookmark(value, omittingPrototype: true)
}


private func deliveredDigest(_ value: JSONValue) -> Data {
  Data(SHA256.hash(data: Data(recoveryChoice(value).utf8)))
}
