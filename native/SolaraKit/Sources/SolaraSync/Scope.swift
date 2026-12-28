import CryptoKit
import Foundation
import SolaraModel
import SolaraSyncCore

public final class ScopeState: @unchecked Sendable {
  private var recordMap = JSMap<SyncRecord>()
  private var baseMap = JSMap<String>()

  public var records: JSMap<SyncRecord> {
    get { recordMap }
    _modify {
      historyBaselineExpiry = nil
      yield &recordMap
    }
  }

  public var base: JSMap<String> {
    get { baseMap }
    _modify {
      historyBaselineExpiry = nil
      yield &baseMap
    }
  }
  var historyBaselineExpiry: Double?
  static let historyBaselineExpiryField = "historyBaselineExpiry"
  public var unapplied: [String] = []
  private var uncertainPasswords = JSMap<[String]>()

  private func passwordDigest(_ key: String, _ value: String) -> String {
    Data(SHA256.hash(data: Data((key + "\u{0}" + value).utf8))).base64EncodedString()
  }

  fileprivate func matchesReplacement(_ key: String, _ value: String) -> Bool {
    guard let digests = uncertainPasswords[key] else { return false }
    return digests.contains(passwordDigest(key, value))
  }

  fileprivate func rememberReplacement(_ key: String, _ value: String) {
    let digest = passwordDigest(key, value)
    var digests = uncertainPasswords[key] ?? []
    if !digests.contains(digest) {
      digests.append(digest)
      uncertainPasswords[key] = digests
    }
  }

  fileprivate func settleReplacement(_ key: String) {
    if !uncertainPasswords.isEmpty { uncertainPasswords.removeValue(forKey: key) }
  }

  public var vv = JSMap<Double>()
  public var extra = JSMap<[Double]>()
  public var files = JSMap<FileMeta>()
  public var damaged = JSMap<Double>()
  public var pendingSince: JSMap<Double>? = nil
  public var seq: Double = 0
  public var outbox: [Op] = []
  public var journal: [LogFile]? = nil
  public var seen = JSMap<Double>()
  public var joined = false
  public var awaitRemote: Bool? = nil
  public var applyAs: JSMap<String>? = nil
  public var snapshotAt: Double = 0
  public var pending: Double = 0

  public var unknown = JSONObject()

  var settling: [() async -> Void]? = nil
  var bookmarkWire = false
  var waitingAfterPull: Bool? = nil
  var downloadingRecently: Bool? = nil
  var extractedHook: ExtractedHook? = nil

  public init() {}

  public init(json: JSONValue) {
    for (key, value) in json["records"]?.object ?? [:] { records[key] = SyncRecord(json: value) }
    for (key, value) in json["base"]?.object ?? [:] { if let text = value.string { base[key] = text } }
    unapplied = json["unapplied"]?.array?.compactMap(\.string) ?? []
    for (key, value) in json["uncertainPasswords"]?.object ?? [:] { uncertainPasswords[key] = value.array?.compactMap(\.string) }
    vv = numbers(json["vv"])
    for (key, value) in json["extra"]?.object ?? [:] { extra[key] = value.array?.compactMap(\.number) ?? [] }
    for (key, value) in json["files"]?.object ?? [:] { files[key] = FileMeta(json: value) }
    damaged = numbers(json["damaged"])
    pendingSince = json["pendingSince"].map(numbers)
    seq = json["seq"]?.number ?? 0
    outbox = (json["outbox"]?.array ?? []).map(Op.init(json:))
    journal = json["journal"]?.array.map { $0.map(LogFile.init(json:)) }
    seen = numbers(json["seen"])
    joined = json["joined"]?.bool ?? false
    awaitRemote = json["awaitRemote"]?.bool
    if let object = json["applyAs"]?.object {
      var out = JSMap<String>()
      for (key, value) in object { if let text = value.string { out[key] = text } }
      applyAs = out
    }
    snapshotAt = json["snapshotAt"]?.number ?? 0
    pending = json["pending"]?.number ?? 0
    historyBaselineExpiry = json[Self.historyBaselineExpiryField]?.number
    for (key, value) in json.object ?? [:] where !ScopeState.knownKeys.contains(where: { $0.jsEquals(key) }) { unknown[key] = value }
  }

  static let knownKeys = [
    "records", "base", "unapplied", "vv", "extra", "files", "damaged", "pendingSince", "seq", "outbox", "journal", "seen", "joined", "awaitRemote",
    "uncertainPasswords", "applyAs", "snapshotAt", "pending", historyBaselineExpiryField,
  ]

  public var json: JSONValue {
    var out: JSONObject = [
      "records": .object(records.mapValues(\.json)), "base": .object(base.mapValues(JSONValue.string)), "unapplied": JSONValue(unapplied),
      "vv": .object(vv.mapValues(JSONValue.number)), "extra": .object(extra.mapValues { .array($0.map(JSONValue.number)) }),
      "files": .object(files.mapValues(\.json)), "damaged": .object(damaged.mapValues(JSONValue.number)),
    ]
    if !uncertainPasswords.isEmpty { out["uncertainPasswords"] = .object(uncertainPasswords.mapValues { JSONValue($0) }) }
    if let pendingSince { out["pendingSince"] = .object(pendingSince.mapValues(JSONValue.number)) }
    out["seq"] = .number(seq)
    out["outbox"] = .array(outbox.map(\.json))
    if let journal { out["journal"] = .array(journal.map(\.json)) }
    out["seen"] = .object(seen.mapValues(JSONValue.number))
    out["joined"] = .bool(joined)
    if let awaitRemote { out["awaitRemote"] = .bool(awaitRemote) }
    if let applyAs { out["applyAs"] = .object(applyAs.mapValues(JSONValue.string)) }
    out["snapshotAt"] = .number(snapshotAt)
    out["pending"] = .number(pending)
    for (key, value) in unknown { out[key] = value }
    return .object(out)
  }
}

struct NativeSyncPullResume: Sendable {
  struct Basis: Equatable, Sendable {
    let records: JSMap<SyncRecord>
    let files: JSMap<FileMeta>
    let vv: JSMap<Double>
    let extra: JSMap<[Double]>

    init(_ state: ScopeState) {
      records = state.records
      files = state.files
      vv = state.vv
      extra = state.extra
    }
  }

  let basis: Basis
  let pulled: Basis
  let seen: JSMap<Double>
  let damaged: JSMap<Double>
  let pendingSince: JSMap<Double>?
  let changed: [String]
  let entries: JSONObject
  let observation: JSONValue?
  let clock: HLC

  func restore(_ state: ScopeState, clock: Clock) {
    state.records = pulled.records
    state.files = pulled.files
    state.vv = pulled.vv
    state.extra = pulled.extra
    for (device, time) in seen { see(state, device, time) }
    for (id, at) in damaged { state.damaged[id] = min(state.damaged[id] ?? at, at) }
    for id in pulled.files.keys where pulled.files[id] != basis.files[id] { state.damaged[id] = nil }
    if let pendingSince {
      if state.pendingSince == nil { state.pendingSince = [:] }
      for (id, at) in pendingSince {
        let firstSeen = min(state.pendingSince?[id] ?? at, at)
        state.pendingSince?[id] = firstSeen
      }
    }
    state.unapplied = OrderedSet(state.unapplied + changed).elements
    state.unknown["folderPullScan"] = .object(entries)
    state.unknown["folderScanObserved"] = observation
    clock.observe(self.clock)
  }
}

public protocol SyncTransport: Sendable {
  func write(_ scope: String, _ payload: String) async throws -> String
  func read(_ scope: String, _ known: [String]) async throws -> Listing
  func remove(_ scope: String, _ ids: [String]) async throws
}

public struct Listing: Sendable {
  public var files: [(id: String, payload: String)]
  public var pending: [String]
  public var damaged: [(id: String, age: Double)]
  public var present: [String]

  public init(files: [(id: String, payload: String)], pending: [String], damaged: [(id: String, age: Double)], present: [String]) {
    self.files = files
    self.pending = pending
    self.damaged = damaged
    self.present = present
  }
}

public struct Stamped {
  public var at: Double
  public var after: HLC?

  public init(at: Double, after: HLC? = nil) {
    self.at = at
    self.after = after
  }
}

public struct Extraction {
  public var values: [(key: String, value: JSONValue?)]
  public var ignore: ((String) -> Bool)?
  public var republish: ((String) -> Bool)?
  public var published: (([String], JSMap<HLC>) -> Void)?
  public var committed: (() -> Void)?
  var durable: (([String], JSMap<HLC>) async -> Void)?
  var durableWhenEmpty = false
  public var stamp: ((String) -> Stamped?)?
  var departures = JSMap<Double>()
  public var remove: [String]
  public var reapply: [String]

  public init(
    values: [(key: String, value: JSONValue?)], ignore: ((String) -> Bool)? = nil, republish: ((String) -> Bool)? = nil,
    published: (([String], JSMap<HLC>) -> Void)? = nil, committed: (() -> Void)? = nil, stamp: ((String) -> Stamped?)? = nil, remove: [String] = [], reapply: [String] = []
  ) {
    self.values = values
    self.ignore = ignore
    self.republish = republish
    self.published = published
    self.committed = committed
    self.stamp = stamp
    self.remove = remove
    self.reapply = reapply
  }
}

public struct ExtractContext {
  public let base: (String) -> JSONValue?
  public let queued: (String) -> Bool
  public let now: Double
  public let known: (String) -> Bool
  public let remote: (String) -> JSONValue?
  public let stamp: (String) -> HLC?
  public let downloading: () -> Bool
  public let agreedKeys: () -> [String]
  public let unapplied: (String) -> Bool
  var matchesReplacement: (String, String) -> Bool = { _, _ in false }
  var pinUpgrade: ScopeState?
  var completePinPull = false
  var deliveredDepartures = JSMap<Double>()
  var incoming: (String) -> Bool = { _ in false }
  public var peers: () -> JSMap<Double> = { [:] }
  public var caughtUp: () -> Bool = { false }
  var bookmarkWire = false

  func nativeString(_ value: String) -> String { bookmarkWire ? BookmarkString.encode(value) : value }

  public init(
    base: @escaping (String) -> JSONValue?, queued: @escaping (String) -> Bool, now: Double, known: @escaping (String) -> Bool,
    remote: @escaping (String) -> JSONValue?, stamp: @escaping (String) -> HLC?, downloading: @escaping () -> Bool = { true },
    agreedKeys: @escaping () -> [String] = { [] }, unapplied: @escaping (String) -> Bool = { _ in false }
  ) {
    self.base = base
    self.queued = queued
    self.now = now
    self.known = known
    self.remote = remote
    self.stamp = stamp
    self.downloading = downloading
    self.agreedKeys = agreedKeys
    self.unapplied = unapplied
  }
}

public struct ApplyRecords {
  public let known: (String) -> Bool
  public let stamp: (String) -> HLC?
  public let now: Double
  public let horizon: Double
  public let joined: Bool
  var bookmarkWire = false
  var tracksWrittenKeys = true
  var matchesReplacement: (String, String) -> Bool = { _, _ in false }
  var rememberReplacement: (String, String) -> Void = { _, _ in }

  func nativeString(_ value: String) -> String { bookmarkWire ? BookmarkString.display(value) : value }
  func nativeValue(_ value: JSONValue) -> JSONValue { bookmarkWire ? BookmarkWire.toNative(value) : value }

  public init(known: @escaping (String) -> Bool, stamp: @escaping (String) -> HLC? = { _ in nil }, now: Double, horizon: Double, joined: Bool) {
    self.known = known
    self.stamp = stamp
    self.now = now
    self.horizon = horizon
    self.joined = joined
  }
}

public struct ApplyRefusal: Error, Sendable {
  public let refused: [String]

  public init(_ refused: [String]) {
    self.refused = refused
  }
}

public enum ApplyOutcome: Sendable, Equatable {
  case failed
  case applied
  case written([String])
}

public protocol SyncAdapter: AnyObject {
  var prefix: String { get }
  var requiresNativeWireKeys: Bool { get }
  var adoptRemoteOnJoin: Bool { get }
  var publishAfterPull: Bool { get }
  var publishOnlyAfterPull: Bool { get }
  var ownsItsChanges: Bool { get }
  var originalEditTime: Bool { get }
  func extract(_ context: ExtractContext) async throws -> Extraction?
  func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool?
  func applyKeys(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> ApplyOutcome
  func editedAt(_ value: JSONValue) -> Double?
}

public extension SyncAdapter {
  var requiresNativeWireKeys: Bool { false }
  var adoptRemoteOnJoin: Bool { false }
  var publishAfterPull: Bool { false }
  var publishOnlyAfterPull: Bool { false }
  var ownsItsChanges: Bool { false }
  var originalEditTime: Bool { false }
  func editedAt(_ value: JSONValue) -> Double? { nil }

  func applyKeys(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> ApplyOutcome {
    try await apply(visible, changed, base, records) == false ? .failed : .applied
  }
}

public typealias ExtractedHook = (_ prefix: String, _ keys: [String], _ ignore: (String) -> Bool) -> Void

public let downloadHoldMs: Double = 10 * 60_000

public struct ScopeOptions {
  public var expired: (String, JSONValue, Double) -> Bool = { _, _, _ in false }
  public var tombstoneTTL: Double = 45 * 86_400_000
  public var compactAfterFiles: Double = 40
  public var compactInterval: Double = 10 * 60_000
  public var pruneGrace: Double = 60 * 60_000
  public var damagedGiveUp: Double = 86_400_000
  public var persist: (([LogFile]) async throws -> Void)? = nil
  var nativeJournal: NativeSyncJournal?
  public var writtenKeysOnly = false
  var legacyNativeWorkspaceOutcomes = false
  var willPull: (() -> Void)?
  var willIngest: ((ParsedFile) -> Void)?
  var saveScanObservation: (() -> JSONValue)?
  var restoreScanObservation: ((JSONValue) -> Void)?
  var scanBudget: NativeSyncScanBudget?
  var didClassify: ((Bool) -> Void)?
  var didPull: (() throws -> Void)?
  var canCompact: (() -> Bool)?
  var canApply: ((String) -> Bool)?
  var recoveryBase: ((String, String) -> String?)?
  var durableApply: SyncDurableApply?
  var bookmarkWire = false
  public var beforeApply: (([String]) -> Void)? = nil
  public var extracted: ExtractedHook? = nil

  public init() {}
}

public struct SyncError: Error, CustomStringConvertible {
  public let description: String
  public init(description: String) { self.description = description }
}

public func covered(_ vv: JSMap<Double>, _ origin: Origin) -> Bool { vv[device: origin.device] >= origin.seq }

func markApplied(_ state: ScopeState, _ device: String, _ seq: Double) {
  if covered(state.vv, Origin(device, seq)) { return }
  var extra = Set(state.extra[device] ?? [])
  extra.insert(seq)
  var top = state.vv[device: device]
  while extra.remove(top + 1) != nil { top += 1 }
  state.vv[device] = top
  if extra.isEmpty {
    state.extra.removeValue(forKey: device)
  } else {
    state.extra[device] = extra.sorted()
  }
}

func isApplied(_ state: ScopeState, _ origin: Origin) -> Bool {
  covered(state.vv, origin) || (state.extra[origin.device]?.contains(origin.seq) ?? false)
}

func see(_ state: ScopeState, _ device: String, _ at: Double) {
  if let known = state.seen[device], !(at > known) { return }
  state.seen[device] = at
}

func mergeRecord(_ state: ScopeState, _ key: String, _ record: SyncRecord, _ clock: Clock) -> Bool {
  clock.observe(record.h)
  if let current = state.records[key], !jsKeyPrecedes(current.h, record.h) { return false }
  state.records[key] = record
  return true
}

func ingestLog(_ state: ScopeState, _ file: LogFile, _ clock: Clock, _ changed: inout OrderedSet<String>) {
  see(state, file.device, file.at)
  if isApplied(state, Origin(file.device, file.seq)) { return }
  for op in file.ops where mergeRecord(state, op.k, SyncRecord(h: op.h, v: op.v, o: Origin(file.device, file.seq)), clock) { changed.insert(op.k) }
  markApplied(state, file.device, file.seq)
}

public func ingestSnapshot(_ state: ScopeState, _ file: SnapshotFile, _ clock: Clock, _ changed: inout OrderedSet<String>) {
  for (device, at) in file.seen { see(state, device, at) }
  see(state, file.device, file.at)
  for (key, record) in file.records {
    if !state.records.contains(key) && isApplied(state, record.o) { continue }
    if mergeRecord(state, key, record, clock) { changed.insert(key) }
  }
  for (key, record) in state.records where !file.records.contains(key) && covered(file.vv, record.o) {
    state.records.removeValue(forKey: key)
    changed.insert(key)
  }
  for (device, seq) in file.vv where seq > state.vv[device: device] {
    state.vv[device] = seq
    var extra = (state.extra[device] ?? []).filter { $0 > seq }
    var top = seq
    while let first = extra.first, first == top + 1 {
      state.vv[device] = extra.removeFirst()
      top += 1
    }
    if extra.isEmpty { state.extra.removeValue(forKey: device) } else { state.extra[device] = extra }
  }
}

public func visible(_ state: ScopeState, _ prefix: String) -> [(key: String, value: JSONValue)] {
  state.records.compactMap { key, record in !record.v.isNull && key.jsStartsWith(prefix) ? (key, record.v) : nil }
}

func parseBase(_ text: String?) -> JSONValue? {
  guard let text else { return nil }
  return try? JSONValue.parse(text)
}

func settleWhenDurable(_ state: ScopeState, _ settle: @escaping () async -> Void) {
  if state.settling == nil { state.settling = [] }
  state.settling!.append(settle)
}

func settleDurable(_ state: ScopeState) async {
  guard let queue = state.settling else { return }
  state.settling = nil
  for settle in queue { await settle() }
}

func stampedHLC(_ clock: Clock, _ device: String, _ stamped: Stamped, _ originalTime: Bool = false) -> HLC {
  let h = editHLC(originalTime ? stamped : Stamped(at: hlcWall(clock.at(stamped.at)), after: stamped.after), device)
  clock.observe(h)
  return h
}

func publishAdapter(_ state: ScopeState, _ adapter: SyncAdapter, _ clock: Clock, _ device: String, _ now: Double, beforePull: Bool = false, incoming: OrderedSet<String> = OrderedSet()) async throws
  -> OrderedSet<String>
{
  var published = OrderedSet<String>()
  if beforePull && adapter.publishOnlyAfterPull { return published }
  if adapter.adoptRemoteOnJoin && !state.joined { return published }
  if adapter.publishAfterPull && state.waitingAfterPull != false { return published }
  var pendingKeys: Set<JSKey>? = nil
  let queued: (String) -> Bool = { key in
    if pendingKeys == nil { pendingKeys = Set((state.outbox + (state.journal ?? []).flatMap(\.ops)).map { JSKey($0.k) }) }
    return pendingKeys!.contains(JSKey(key))
  }
  var context = ExtractContext(
    base: { BookmarkWire.base(state.base[$0], enabled: state.bookmarkWire) }, queued: queued, now: now, known: { state.records.contains($0) }, remote: { state.records[$0]?.v },
    stamp: { state.records[$0]?.h }, downloading: { state.downloadingRecently != false },
    agreedKeys: { state.base.keys.filter { key in key.jsStartsWith(adapter.prefix) && !state.unapplied.contains(where: { $0.jsEquals(key) }) } },
    unapplied: { key in state.unapplied.contains(where: { $0.jsEquals(key) }) })
  if adapter.prefix == "pin" {
    context.completePinPull = !beforePull && state.waitingAfterPull == false && state.pending == 0 && state.extra.isEmpty
    context.deliveredDepartures = numbers(state.unknown["pinDepartures"])
  }
  let pendingApply = beforePull ? OrderedSet(state.unapplied) : incoming
  context.incoming = { pendingApply.contains($0) }
  context.bookmarkWire = state.bookmarkWire
  if adapter.prefix == "tilefold:", state.unknown["pinKeysChecked"] == nil { context.pinUpgrade = state }
  context.matchesReplacement = state.matchesReplacement
  context.peers = {
    var heard = JSMap<Double>()
    for (_, file) in state.files where file.k == .snapshot || file.k == .log && (file.s.map { covered(state.vv, Origin(file.d, $0)) } ?? false) {
      heard[file.d] = max(heard[file.d] ?? file.at, file.at)
    }
    return heard
  }
  context.caughtUp = { state.pending == 0 && state.extra.isEmpty }
  let extractedValues = try await adapter.extract(context)
  try Task.checkCancellation()
  guard let extraction = extractedValues else { return published }
  if let hook = state.extractedHook {
    var keys = OrderedSet<String>()
    for (key, _) in extraction.values { keys.insert(key) }
    hook(adapter.prefix, keys.elements) { extraction.ignore?($0) ?? false }
  }
  var stamps = JSMap<HLC>()
  func put(_ key: String, _ value: JSONValue) -> Bool {
    let known = state.records[key]
    let stamped = extraction.stamp?(key)
    let editedAt = known == nil && !value.isNull ? adapter.editedAt(value) : nil
    let h = if let stamped { stampedHLC(clock, device, stamped, adapter.originalEditTime) } else { editedAt.map(clock.at) ?? clock.tick() }
    if let known, !jsKeyPrecedes(known.h, h) { return false }
    state.records[key] = SyncRecord(h: h, v: value, o: Origin(device, state.seq + 1))
    state.outbox.append(Op(k: key, h: h, v: value))
    published.insert(key)
    state.settleReplacement(key)
    stamps[key] = h
    return true
  }
  var extracted = Set<JSKey>()
  for (key, value) in extraction.values {
    guard let value, !value.isNull else { throw SyncError(description: "[sync] \(adapter.prefix): a live value can't be null") }
    extracted.insert(JSKey(key))
    let json = BookmarkWire.canonical(value, enabled: state.bookmarkWire)
    if state.base[key]?.jsEquals(json) == true && !(extraction.republish?(key) ?? false) { continue }
    if put(key, value) { state.base[key] = json }
  }
  for key in state.base.keys {
    if !key.jsStartsWith(adapter.prefix) || extracted.contains(JSKey(key)) || (extraction.ignore?(key) ?? false) { continue }
    if put(key, .null) { state.base.removeValue(forKey: key) }
  }
  var removing = OrderedSet<String>()
  for key in extraction.remove { removing.insert(key) }
  for key in removing.elements {
    if !key.jsStartsWith(adapter.prefix) || extracted.contains(JSKey(key)) { continue }
    guard let record = state.records[key], !record.v.isNull else { continue }
    if put(key, .null) { state.base.removeValue(forKey: key) }
  }
  if adapter.prefix == "pin" {
    let live = extraction.departures
    var delivered = context.deliveredDepartures.filter { key, generation in live[key] == generation || state.records[key]?.v.isNull == true }
    for key in published.elements {
      if let generation = live[key] { delivered[key] = generation }
    }
    state.unknown["pinDepartures"] = delivered.isEmpty ? nil : .object(delivered.mapValues(JSONValue.number))
  }
  var reapplying = OrderedSet<String>()
  for key in extraction.reapply { reapplying.insert(key) }
  for key in reapplying.elements where key.jsStartsWith(adapter.prefix) && !state.unapplied.contains(where: { $0.jsEquals(key) }) { state.unapplied.append(key) }
  if let settle = extraction.published, !published.isEmpty {
    let keys = published.elements
    let minted = stamps
    settleWhenDurable(state) { settle(keys, minted) }
  }
  if let committed = extraction.committed { settleWhenDurable(state, committed) }
  if let durable = extraction.durable, !published.isEmpty || extraction.durableWhenEmpty {
    let keys = published.elements
    let minted = stamps
    settleWhenDurable(state) { await durable(keys, minted) }
  }
  return published
}

public func publish(_ state: ScopeState, _ adapters: [SyncAdapter], _ clock: Clock, _ device: String, _ now: Double) async throws -> OrderedSet<String> {
  var published = OrderedSet<String>()
  for adapter in adapters { for key in try await publishAdapter(state, adapter, clock, device, now, beforePull: true).elements { published.insert(key) } }
  return published
}

public func flush(_ state: ScopeState, _ transport: SyncTransport, _ scope: String, _ device: String, _ now: Double, _ options: ScopeOptions = ScopeOptions()) async throws {
  try Task.checkCancellation()
  if !state.outbox.isEmpty {
    state.seq += 1
    if state.journal == nil { state.journal = [] }
    var file = LogFile(device: device, seq: state.seq, at: now, ops: state.outbox)
    if options.nativeJournal != nil { file.unknown["publication"] = 1 }
    if let departures = state.unknown["pinDepartures"]?.object {
      let matching = JSONObject(file.ops.compactMap { op in departures[op.k].map { (op.k, $0) } })
      if !matching.isEmpty { file.unknown["pinDepartures"] = .object(matching) }
    }
    state.journal!.append(file)
    state.outbox = []
  }
  guard let journal = state.journal, !journal.isEmpty else {
    if state.settling != nil {
      try await options.persist?([])
      try Task.checkCancellation()
      await settleDurable(state)
    }
    return
  }
  var receipts: [Double: NativeSyncJournal.Receipt] = [:]
  if let nativeJournal = options.nativeJournal {
    let replaying = try await nativeJournal.persist(scope: BookmarkString.encode(scope), batches: journal)
    try Task.checkCancellation()
    await settleDurable(state)
    receipts = try await nativeJournal.receipts(
      for: replaying, scope: scope, state: state, transport: transport, now: now, giveUp: options.damagedGiveUp, budget: options.scanBudget)
  } else if let persist = options.persist {
    try await persist(journal)
    try Task.checkCancellation()
    await settleDurable(state)
  }
  while let file = state.journal?.first {
    try Task.checkCancellation()
    let id: String?
    switch receipts[file.seq] {
    case .log(let known):
      id = known
    case .snapshot:
      id = nil
    case nil:
      let received: String
      if let nativeJournal = options.nativeJournal {
        received = try await nativeJournal.publish(file, scope: scope, transport: transport)
      } else {
        received = try await transport.write(scope, BookmarkWire.encode(file.transportJSON, enabled: options.bookmarkWire))
      }
      guard !received.isEmpty else { throw SyncError(description: "Missing sync publication receipt") }
      id = options.nativeJournal == nil ? received : BookmarkString.encode(received)
    }
    try Task.checkCancellation()
    try (transport as? NativeSyncFolderTransport)?.operation.verify()
    if let id, state.files[id]?.fingerprint == nil {
      state.files[id] = FileMeta(d: file.device, k: .log, s: file.seq, at: file.at)
    }
    state.journal!.removeFirst()
    markApplied(state, file.device, file.seq)
    see(state, file.device, now)
  }
  state.journal = nil
  await settleDurable(state)
}

func restorePinDepartures(_ value: JSONValue?, in scope: inout JSONObject) {
  guard let batch = value?.object else { return }
  var saved = scope["pinDepartures"]?.object ?? [:]
  for (key, generation) in batch { saved[key] = generation }
  scope["pinDepartures"] = .object(saved)
}

public func restoreJournal(_ state: ScopeState, _ batches: [LogFile], _ clock: Clock, _ written: Double = 0) {
  let saved = state.seq
  for file in batches.stableSorted(by: { $0.seq < $1.seq }) {
    if file.seq <= state.seq { continue }
    restorePinDepartures(file.unknown["pinDepartures"], in: &state.unknown)
    if file.seq == saved + 1 { state.outbox = [] }
    for op in file.ops {
      _ = mergeRecord(state, op.k, SyncRecord(h: op.h, v: op.v, o: Origin(file.device, file.seq)), clock)
      if op.v.isNull { state.base.removeValue(forKey: op.k) } else { state.base[op.k] = syncCanonical(op.v) }
    }
    state.seq = file.seq
    if file.seq <= written {
      markApplied(state, file.device, file.seq)
    } else {
      if state.journal == nil { state.journal = [] }
      state.journal!.append(file)
    }
  }
  state.seq = max(state.seq, written)
}

public func writtenSeq(_ state: ScopeState) -> Double { state.seq - Double(state.journal?.count ?? 0) }

enum ParsedFile {
  case log(LogFile)
  case snapshot(SnapshotFile)
}

func parseFile(_ payload: String, bookmarkWire: Bool = false, strict: Bool = false) -> ParsedFile? {
  let json = if strict { try? JSONValue.parseBookmark(payload, strictSyntax: true) }
    else { try? BookmarkWire.decode(payload, enabled: bookmarkWire) }
  guard let json, json["v"] == .number(1), !strict || admissibleReplicaFile(json) else { return nil }
  switch json["kind"]?.string {
  case "log": return .log(LogFile(json: json))
  case "snapshot": return .snapshot(SnapshotFile(json: json))
  default: return nil
  }
}

func admissibleReplicaFile(_ file: JSONValue) -> Bool {
  guard file["v"] == 1, let at = file["at"]?.number, at.isFinite,
    let device = file["device"]?.string, !device.isEmpty, NativeWireKeys.decode(device) != nil
  else { return false }
  switch file["kind"] {
  case .string("log"):
    guard let seq = file["seq"]?.number, seq > 0, seq <= 9_007_199_254_740_991, seq.rounded() == seq else { return false }
    return readableBatch(file)
  case .string("snapshot"):
    guard let vv = file["vv"]?.object, let seen = file["seen"]?.object, let records = file["records"]?.object else { return false }
    return vv.values.allSatisfy { value in
      guard let seq = value.number else { return false }
      return seq >= 0 && seq <= 9_007_199_254_740_991 && seq.rounded() == seq
    } && seen.values.allSatisfy { $0.number?.isFinite == true } && records.values.allSatisfy(readableRecord)
  default:
    return false
  }
}

private func listingForPull(
  _ state: ScopeState, _ transport: SyncTransport, _ scope: String, strict: Bool
) async throws -> Listing {
  try Task.checkCancellation()
  guard strict else { return try await transport.read(scope, state.files.keys) }
  let known = state.files.keys.compactMap(NativeWireKeys.decode)
  guard known.count == state.files.count else { throw NativeSyncJournal.Failure.inconclusiveListing }
  let listing: Listing
  do { listing = try await transport.read(scope, known) } catch is CancellationError { throw CancellationError() }
  catch { throw NativeSyncJournal.Failure.inconclusiveListing }
  try Task.checkCancellation()
  let files = listing.files.map { (BookmarkString.encode($0.id), $0.payload) }
  let pending = listing.pending.map(BookmarkString.encode)
  let damaged = listing.damaged.map { (BookmarkString.encode($0.id), $0.age) }
  let present = listing.present.map(BookmarkString.encode)
  let classifiedIDs = files.map(\.0) + pending + damaged.map(\.0)
  let listed = Set<JSKey>(present.map(JSKey.init))
  let classified = Set<JSKey>(classifiedIDs.map(JSKey.init))
  let knownKeys = Set<JSKey>(state.files.keys.map(JSKey.init))
  guard !listed.contains(JSKey("")), listed.count == present.count, classified.count == classifiedIDs.count,
    classified.isSubset(of: listed), listed.isSubset(of: classified.union(knownKeys))
  else { throw NativeSyncJournal.Failure.inconclusiveListing }
  return Listing(files: files, pending: pending, damaged: damaged, present: present)
}

public func pull(_ state: ScopeState, _ transport: SyncTransport, _ scope: String, _ clock: Clock, _ now: Double, _ options: ScopeOptions = ScopeOptions()) async throws
  -> OrderedSet<String>
{
  let strict = options.nativeJournal != nil
  if options.bookmarkWire, let folder = transport as? NativeSyncFolderTransport {
    return try await pullNative(state, folder, scope, clock, now, options)
  }
  let listing = try await listingForPull(state, transport, scope, strict: strict)
  try Task.checkCancellation()
  var changed = OrderedSet<String>()
  var parsed: [(id: String, file: ParsedFile)] = []
  options.willPull?()
  for (id, payload) in listing.files {
    if let file = parseFile(payload, bookmarkWire: options.bookmarkWire, strict: strict) {
      options.willIngest?(file)
      parsed.append((id, file))
    } else {
      noteBadFile(state, id, now: now, giveUp: options.damagedGiveUp)
    }
  }
  for (id, _) in listing.damaged { noteBadFile(state, id, now: now, giveUp: options.damagedGiveUp) }
  options.didClassify?(!listing.pending.isEmpty || !listing.damaged.isEmpty || parsed.count != listing.files.count)
  let ordered = parsed.stableSorted { a, b in
    if case .snapshot = a.file, case .log = b.file { return true }
    return false
  }
  for (id, file) in ordered {
    state.files[id] = ingestFile(state, file, clock, &changed)
    state.damaged.removeValue(forKey: id)
  }
  finishPull(state, present: listing.present, pending: listing.pending, now: now, giveUp: options.damagedGiveUp)
  return changed
}

private func noteBadFile(_ state: ScopeState, _ id: String, now: Double, giveUp: Double, fingerprint: String? = nil) {
  state.damaged[id] = min(state.damaged[id] ?? now, now)
  if now - state.damaged[id]! > giveUp {
    var meta = FileMeta(d: "", k: .bad, at: now)
    meta.fingerprint = fingerprint
    state.files[id] = meta
    state.damaged.removeValue(forKey: id)
  }
}

private func ingestFile(_ state: ScopeState, _ file: ParsedFile, _ clock: Clock, _ changed: inout OrderedSet<String>) -> FileMeta {
  switch file {
  case .snapshot(let snapshot):
    ingestSnapshot(state, snapshot, clock, &changed)
    return FileMeta(d: snapshot.device, k: .snapshot, vv: snapshot.vv, at: snapshot.at)
  case .log(let log):
    ingestLog(state, log, clock, &changed)
    return FileMeta(d: log.device, k: .log, s: log.seq, at: log.at)
  }
}

private func pullNative(
  _ state: ScopeState, _ folder: NativeSyncFolderTransport, _ scope: String, _ clock: Clock, _ now: Double, _ options: ScopeOptions
) async throws -> OrderedSet<String> {
  let entries = try await folder.inventory(scope)
  try Task.checkCancellation()
  let budget = options.scanBudget
  let basis = budget.map { _ in NativeSyncPullResume.Basis(state) }
  if let basis, let resume = folder.scanMemory.takePull(scope), resume.basis == basis {
    resume.restore(state, clock: clock)
  }
  if let saved = state.unknown["folderScanObserved"] { options.restoreScanObservation?(saved) }
  options.willPull?()
  var changed = OrderedSet<String>()
  var pending: [String] = []
  var logs: [(SyncVault.Entry, FileMeta)] = []
  var incomplete = false
  var completed = false
  var completedObservation: JSONValue?
  var scanned = state.unknown["folderPullScan"]?.object ?? [:]
  let receiptScan = state.unknown["folderReceiptScan"]?.object ?? [:]
  if budget != nil {
    let present = Set<JSKey>(entries.map { JSKey($0.id) })
    scanned = JSONObject(scanned.filter { present.contains(JSKey($0.key)) })
  }
  defer {
    if let basis {
      let observation = completedObservation ?? options.saveScanObservation?()
      let unapplied = OrderedSet(state.unapplied + changed.elements).elements
      if !completed {
        state.unapplied = unapplied
        state.unknown["folderPullScan"] = .object(scanned)
        state.unknown["folderScanObserved"] = observation
      }
      folder.savePullScan(scope, NativeSyncPullResume(
        basis: basis, pulled: .init(state), seen: state.seen, damaged: state.damaged,
        pendingSince: state.pendingSince, changed: unapplied, entries: scanned, observation: observation, clock: clock.last), completed: completed)
    }
  }
  func noteUnread(_ entry: SyncVault.Entry, _ result: NativeSyncFolderTransport.ReplicaRead) {
    let known = state.files[entry.id]
    if case .notDownloaded = result, known != nil { return }
    if case .damaged = result, var known, known.k == .bad {
      known.fingerprint = entry.fingerprint
      state.files[entry.id] = known
      state.damaged.removeValue(forKey: entry.id)
      return
    }
    if known?.k != .bad { state.files.removeValue(forKey: entry.id) }
    incomplete = true
    if case .damaged = result {
      noteBadFile(state, entry.id, now: now, giveUp: options.damagedGiveUp, fingerprint: entry.fingerprint)
    } else {
      pending.append(entry.id)
      if state.pendingSince == nil { state.pendingSince = [:] }
      let firstSeen = min(state.pendingSince?[entry.id] ?? now, now)
      state.pendingSince?[entry.id] = firstSeen
    }
  }

  for entry in entries {
    try Task.checkCancellation()
    let known = state.files[entry.id]
    if var known, !entry.isDownloaded || known.matches(entry.fingerprint) {
      scanned[entry.id] = nil
      if known.unknown["folderSnapshotOrigins"] != nil, known.vv != nil {
        known.snapshotOrigins = known.snapshotOrigins
        state.files[entry.id] = known
      }
      continue
    }
    if let cached = NativeSyncScanEntry(scanned[entry.id], matching: entry) {
      if let log = cached.file, log.k == .log {
        state.files.removeValue(forKey: entry.id)
        logs.append((entry, log))
        continue
      }
      if let unread = cached.unread {
        noteUnread(entry, unread)
        continue
      }
    }
    if let log = NativeSyncScanEntry(receiptScan[entry.id], matching: entry)?.file, log.k == .log {
      state.files.removeValue(forKey: entry.id)
      logs.append((entry, log))
      continue
    }
    if budget?.exhausted == true { throw NativeSyncScanBudget.Deferred() }
    let result = try await folder.readReplica(scope, entry, requestDownload: known == nil)
    guard case .file(let value) = result else {
      if budget != nil { scanned[entry.id] = NativeSyncScanEntry(entry, result: result, journal: nil).saved }
      noteUnread(entry, result)
      continue
    }
    if value["kind"] == "log" {
      state.files.removeValue(forKey: entry.id)
      let evidence = NativeSyncScanEntry(entry, result: result, journal: options.nativeJournal)
      if budget != nil { scanned[entry.id] = evidence.saved }
      logs.append((entry, evidence.file!))
    } else {
      let snapshot = SnapshotFile(json: value)
      options.willIngest?(.snapshot(snapshot))
      var meta = ingestFile(state, .snapshot(snapshot), clock, &changed)
      meta.fingerprint = entry.fingerprint
      var origins = snapshot.vv
      for record in snapshot.records.values {
        origins[record.o.device] = max(origins[device: record.o.device], record.o.seq)
      }
      meta.snapshotOrigins = origins
      state.files[entry.id] = meta
      state.damaged.removeValue(forKey: entry.id)
    }
  }
  for (entry, meta) in logs {
    try Task.checkCancellation()
    if isApplied(state, Origin(meta.d, meta.s!)) {
      see(state, meta.d, meta.at)
    } else {
      if budget?.exhausted == true { throw NativeSyncScanBudget.Deferred() }
      let result = try await folder.readReplica(scope, entry, requestDownload: true)
      guard case .file(let value) = result, value["kind"] == "log" else {
        if budget != nil { scanned[entry.id] = NativeSyncScanEntry(entry, result: result, journal: nil).saved }
        noteUnread(entry, result)
        continue
      }
      let log = LogFile(json: value)
      options.willIngest?(.log(log))
      ingestLog(state, log, clock, &changed)
    }
    state.files[entry.id] = meta
    state.damaged.removeValue(forKey: entry.id)
    scanned[entry.id] = nil
  }
  try await folder.checkAdmission()
  if budget != nil { completedObservation = options.saveScanObservation?() }
  options.didClassify?(incomplete)
  finishPull(state, present: entries.map(\.id), pending: pending, now: now, giveUp: options.damagedGiveUp)
  state.unknown["folderPullScan"] = nil
  state.unknown["folderReceiptScan"] = nil
  state.unknown["folderScanObserved"] = nil
  completed = true
  return changed
}

private func finishPull(_ state: ScopeState, present ids: [String], pending: [String], now: Double, giveUp: Double) {
  let present = OrderedSet(ids)
  for id in state.files.keys where !present.contains(id) { state.files.removeValue(forKey: id) }
  for id in state.damaged.keys where !present.contains(id) { state.damaged.removeValue(forKey: id) }
  state.pending = Double(pending.count)
  var pendingSince = JSMap<Double>()
  for id in pending { pendingSince[id] = min(state.pendingSince?[id] ?? now, now) }
  state.pendingSince = pending.isEmpty ? nil : pendingSince
  let downloading = pendingSince.values.contains { now - $0 <= giveUp }
  state.waitingAfterPull = downloading || !state.damaged.isEmpty
  state.downloadingRecently = (pendingSince.values + state.damaged.values).contains { now - $0 <= downloadHoldMs }
}

func applyAdapter(
  _ state: ScopeState, _ adapter: SyncAdapter, _ keys: OrderedSet<String>, _ now: Double, _ horizon: Double, _ writtenKeysOnly: Bool,
  _ beforeApply: (([String]) -> Void)?, scope: String = "", durableApply: SyncDurableApply? = nil,
  operation: SyncVault.Operation? = nil, normalizeWritten: Bool = false, recoveryBase: ((String) -> String?)? = nil
) async -> [String] {
  let mine = keys.elements.filter { $0.jsStartsWith(adapter.prefix) }
  if mine.isEmpty { return mine }
  let view = visible(state, adapter.prefix)
  if state.applyAs == nil { state.applyAs = JSMap() }
  if state.applyAs![adapter.prefix] == nil { state.applyAs![adapter.prefix] = state.joined ? "joined" : "joining" }
  var records = ApplyRecords(known: { state.records.contains($0) }, stamp: { state.records[$0]?.h }, now: now, horizon: horizon, joined: state.applyAs![adapter.prefix] == "joined")
  records.bookmarkWire = state.bookmarkWire
  records.matchesReplacement = state.matchesReplacement
  records.rememberReplacement = state.rememberReplacement
  records.tracksWrittenKeys = writtenKeysOnly && !normalizeWritten
  beforeApply?(mine)
  var effectiveBase = state.base.filter { key, _ in key.jsStartsWith(adapter.prefix) }
  if let recoveryBase {
    for key in mine where effectiveBase[key] == nil { effectiveBase[key] = recoveryBase(key) }
  }
  let outcome: ApplyOutcome
  var refused = Set<JSKey>()
  do {
    let apply = {
      try operation?.verify()
      let outcome = try await adapter.applyKeys(view, mine, { key in
        BookmarkWire.base(state.base[key] ?? effectiveBase[key], enabled: state.bookmarkWire)
      }, records)
      if normalizeWritten, case .written = outcome { return ApplyOutcome.applied }
      return outcome
    }
    if let durableApply {
      let intent = SyncApplyIntent(
        scope: scope, prefix: adapter.prefix, changed: mine, visible: shown(view),
        base: effectiveBase,
        stamps: state.records.filter { key, _ in key.jsStartsWith(adapter.prefix) }.mapValues(\.h), now: now, horizon: horizon, joined: records.joined)
      outcome = try await durableApply.applyDurably(intent, apply: apply)
    } else {
      outcome = try await apply()
    }
  } catch let error as ApplyRefusal {
    refused = Set<JSKey>(error.refused.map(JSKey.init))
    outcome = .applied
  } catch {
    outcome = .failed
  }
  if outcome == .failed { return mine }
  state.applyAs![adapter.prefix] = "joined"
  var shown = JSMap<JSONValue>()
  for (key, value) in view { shown[key] = value }
  let written: Set<JSKey>? = if writtenKeysOnly, case .written(let keys) = outcome { Set(keys.map(JSKey.init)) } else { nil }
  var left: [String] = []
  for key in mine {
    if refused.contains(JSKey(key)) || (written.map { !$0.contains(JSKey(key)) } ?? false) {
      left.append(key)
      continue
    }
    state.settleReplacement(key)
    if let value = shown[key] {
      state.base[key] = BookmarkWire.canonical(value, enabled: state.bookmarkWire)
    } else {
      state.base.removeValue(forKey: key)
    }
  }
  return left
}

private func pruneNative(
  _ state: ScopeState, _ transport: NativeSyncFolderTransport, _ scope: String, _ now: Double, _ grace: Double,
  _ budget: NativeSyncScanBudget?
) async throws {
  let candidates = state.files.compactMap { id, file -> (id: String, fingerprint: String, sequences: Double, at: Double)? in
    guard file.k == .snapshot, let fingerprint = file.fingerprint, let coverage = file.vv else { return nil }
    return (id, fingerprint, coverage.values.reduce(0, +), file.at)
  }.sorted { a, b in
    if a.sequences != b.sequences { return a.sequences > b.sequences }
    if a.at != b.at { return a.at > b.at }
    return a.id > b.id
  }
  guard !candidates.isEmpty,
    let witness = try await transport.firstPruneWitness(scope, candidates: candidates.map { ($0.id, $0.fingerprint) }),
    let snapshot = state.files[witness], let coverage = snapshot.vv, let version = snapshot.fingerprint else { return }
  let targets = state.files.compactMap { id, file -> (id: String, fingerprint: String)? in
    guard id != witness, now - file.at >= grace, let fingerprint = file.fingerprint else { return nil }
    switch file.k {
    case .log:
      guard covered(coverage, Origin(file.d, file.s ?? .infinity)) else { return nil }
    case .snapshot:
      guard file.at < snapshot.at || (file.at == snapshot.at && id < witness),
        let origins = file.snapshotOrigins, origins.allSatisfy({ d, s in coverage[device: d] >= s }) else { return nil }
    case .bad:
      return nil
    }
    return (id, fingerprint)
  }
  guard !targets.isEmpty else { return }
  for id in try await transport.prune(scope, snapshot: witness, version: version, targets: targets, before: now - grace, budget: budget) {
    state.files.removeValue(forKey: id)
  }
}

@discardableResult
public func compact(
  _ state: ScopeState, _ transport: SyncTransport, _ scope: String, _ device: String, _ now: Double, _ options: ScopeOptions = ScopeOptions(),
  force: Bool = false
) async throws -> Bool {
  let nativeFolder = options.nativeJournal == nil ? nil : transport as? NativeSyncFolderTransport
  if let nativeFolder { try await pruneNative(state, nativeFolder, scope, now, options.pruneGrace, options.scanBudget) }
  if options.scanBudget?.exhausted == true { return false }
  let count = Double(nativeFolder == nil ? state.files.count : state.files.values.filter { $0.k != .bad }.count)
  let newestSnapshot = ([state.snapshotAt] + state.files.values.filter { $0.k == .snapshot }.map(\.at)).reduce(-Double.infinity) { jsMax($0, $1) }
  if !force && (count <= options.compactAfterFiles || now - newestSnapshot < options.compactInterval) { return false }
  if !force, nativeFolder != nil, state.files.values.contains(where: { file in
    guard file.k == .snapshot, let coverage = file.vv else { return false }
    return state.vv.allSatisfy { d, s in coverage[device: d] >= s }
  }) { return false }
  try await flush(state, transport, scope, device, now, options)
  var records = JSMap<SyncRecord>()
  let tombstoneTTL = state.extra.isEmpty ? options.tombstoneTTL : 2 * options.tombstoneTTL
  for (key, record) in state.records {
    let drop = record.v.isNull ? now - hlcWall(record.h) > tombstoneTTL : options.expired(key, record.v, now)
    if !drop { records[key] = record }
  }
  let vv = state.vv
  let file = SnapshotFile(device: device, at: now, vv: vv, seen: state.seen, records: records)
  try Task.checkCancellation()
  let receipt: String
  do {
    receipt = try await transport.write(scope, BookmarkWire.encode(file.json, enabled: options.bookmarkWire))
  } catch is CancellationError {
    throw CancellationError()
  } catch {
    if options.nativeJournal != nil { throw NativeSyncJournal.Failure.refusedPublication }
    throw error
  }
  try Task.checkCancellation()
  try (transport as? NativeSyncFolderTransport)?.operation.verify()
  guard !receipt.isEmpty else { throw SyncError(description: "Missing sync snapshot receipt") }
  let id = options.nativeJournal == nil ? receipt : BookmarkString.encode(receipt)
  state.records = records
  state.files[id] = FileMeta(d: device, k: .snapshot, vv: vv, at: now)
  state.snapshotAt = now
  if options.nativeJournal != nil { return true }
  func dominated(_ other: JSMap<Double>) -> Bool { other.allSatisfy { d, s in vv[device: d] >= s } }
  let prune = state.files.filter { fileId, f in
    if fileId.jsEquals(id) || now - f.at < options.pruneGrace { return false }
    switch f.k {
    case .log: return covered(vv, Origin(f.d, f.s ?? .infinity))
    case .snapshot: return dominated(f.vv ?? JSMap())
    case .bad: return false
    }
  }.keys
  if !prune.isEmpty {
    try Task.checkCancellation()
    try await transport.remove(scope, prune)
    try Task.checkCancellation()
    for fileId in prune { state.files.removeValue(forKey: fileId) }
  }
  return true
}

func jsMax(_ a: Double, _ b: Double) -> Double {
  if a.isNaN || b.isNaN { return .nan }
  return max(a, b)
}

public struct CycleResult: Sendable, Equatable {
  public var published: Int
  public var changed: Int
  public var pending: Double
  public var compacted: Bool
  public var scanDeferred = false
}

public func syncScope(
  scope: String, state: ScopeState, transport: SyncTransport, adapters: [SyncAdapter], clock: Clock, device: String, now: () -> Double,
  options: ScopeOptions = ScopeOptions()
) async throws -> CycleResult {
  var options = options
  let folder = transport as? NativeSyncFolderTransport
  options.scanBudget = folder?.beginScan(scope)
  state.extractedHook = options.extracted
  state.bookmarkWire = options.bookmarkWire
  let resumingPull = options.scanBudget != nil
    && (state.unknown["folderPullScan"] != nil || folder?.scanMemory.hasPull(scope) == true)
  var published = resumingPull ? 0 : try await publish(state, adapters, clock, device, now()).count
  let changed: OrderedSet<String>
  do {
    try await flush(state, transport, scope, device, now(), options)
    changed = try await pull(state, transport, scope, clock, now(), options)
  } catch is NativeSyncScanBudget.Deferred {
    state.waitingAfterPull = true
    state.downloadingRecently = true
    return CycleResult(published: published, changed: 0, pending: state.pending, compacted: false, scanDeferred: true)
  }
  try Task.checkCancellation()
  try folder?.operation.verify()
  try options.didPull?()
  let trackWireRefusals = options.nativeJournal != nil
  var refusals = OrderedSet(trackWireRefusals ? state.unknown["wireRefusals"]?.array?.compactMap(\.string) ?? [] : [])
  if !refusals.isEmpty {
    var pending = OrderedSet(state.unapplied)
    for key in refusals.elements where state.records.contains(key) {
      if adapters.contains(where: { !$0.requiresNativeWireKeys && key.jsStartsWith($0.prefix) }) {
        pending.insert(key)
      }
    }
    state.unapplied = pending.elements
  }
  var keys = OrderedSet(state.unapplied)
  for key in changed.elements { keys.insert(key) }
  var unapplied: [String] = []
  var resolvedRefusals = Set<JSKey>()
  for adapter in adapters {
    let late = try await publishAdapter(state, adapter, clock, device, now(), incoming: keys)
    published += late.count
    for key in state.unapplied where key.jsStartsWith(adapter.prefix) { keys.insert(key) }
    for key in late.elements {
      keys.remove(key)
      if refusals.contains(key) { resolvedRefusals.insert(JSKey(key)) }
    }
    if trackWireRefusals && adapter.requiresNativeWireKeys {
      for key in keys.elements where key.jsStartsWith(adapter.prefix) && NativeWireKeys.decode(key) == nil {
        if state.records.contains(key) { refusals.insert(key) }
        keys.remove(key)
      }
    }
    if options.canApply?(adapter.prefix) == false {
      unapplied += keys.elements.filter { $0.jsStartsWith(adapter.prefix) }
      continue
    }
    let normalizeWritten = options.legacyNativeWorkspaceOutcomes && !nativePinPrefixes.contains(JSKey(adapter.prefix))
    let left = await applyAdapter(
      state, adapter, keys, now(), 2 * options.tombstoneTTL, options.writtenKeysOnly, options.beforeApply,
      scope: scope, durableApply: options.durableApply, operation: folder?.operation, normalizeWritten: normalizeWritten,
      recoveryBase: options.recoveryBase.map { recover in { recover($0, adapter.prefix) } })
    try Task.checkCancellation()
    unapplied += left
    if !refusals.isEmpty {
      let remaining = OrderedSet(left)
      for key in refusals.elements where key.jsStartsWith(adapter.prefix) && keys.contains(key) && !remaining.contains(key) {
        resolvedRefusals.insert(JSKey(key))
      }
    }
  }
  try folder?.operation.verify()
  state.unapplied = unapplied + keys.elements.filter { key in !adapters.contains { key.jsStartsWith($0.prefix) } }
  if state.awaitRemote != true || state.seen.keys.contains(where: { $0 != device }) {
    state.joined = true
    state.awaitRemote = nil
  }
  var publicationDeferred = false
  do {
    try await flush(state, transport, scope, device, now(), options)
  } catch is NativeSyncScanBudget.Deferred {
    publicationDeferred = true
  }
  let compacted = if !publicationDeferred, options.scanBudget?.exhausted != true, options.canCompact?() != false { try await compact(state, transport, scope, device, now(), options) } else { false }
  if trackWireRefusals {
    let present = refusals.elements.filter { state.records.contains($0) && !resolvedRefusals.contains(JSKey($0)) }
    if present.isEmpty {
      state.unknown.removeValue(forKey: "wireRefusals")
    } else {
      state.unknown["wireRefusals"] = JSONValue(present)
    }
  }
  return CycleResult(published: published, changed: changed.count, pending: state.pending, compacted: compacted, scanDeferred: publicationDeferred)
}
