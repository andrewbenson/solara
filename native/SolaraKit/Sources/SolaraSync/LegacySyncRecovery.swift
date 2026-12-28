import Foundation
import SolaraModel
import SolaraSyncCore

public enum LegacySyncLocalRead: Sendable, Equatable {
  case missing
  case opened(JSONValue)
  case refused
  case malformed
  case unavailable

  public init(_ read: DocumentRead, kind: LocalDocuments.Kind, part: String? = nil, sealedPasswords: Bool, keys: SyncKeys?) {
    switch read {
    case .missing, .contents(""):
      self = .missing
    case .failure:
      self = .unavailable
    case .contents(let text):
      guard let keys, let data = Data(base64Encoded: text) else {
        self = .refused
        return
      }
      let nativePart = part.flatMap(NativeWireKeys.decode)
      guard part == nil || nativePart != nil else {
        self = .refused
        return
      }
      var malformed = false
      let body: String?
      if sealedPasswords {
        body = LocalDocuments.open(data, kind, part: nativePart, keys: keys) { plaintext in
          malformed = (try? JSONValue.parseBookmark(plaintext, strictSyntax: true)) == nil
          return !malformed
        }
      } else {
        body = (try? keys.open(data, scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: nativePart)))
          .flatMap { String(data: $0, encoding: .utf8) }
      }
      self = malformed ? .malformed : Self(openedBody: body)
    }
  }

  init(openedBody: String?) {
    guard let openedBody, !openedBody.isEmpty else {
      self = .refused
      return
    }
    guard let value = try? JSONValue.parseBookmark(openedBody, strictSyntax: true) else {
      self = .malformed
      return
    }
    self = value.object == nil ? .refused : .opened(value)
  }

  var value: JSONValue? {
    if case .opened(let value) = self { return value }
    return nil
  }

  var holdsJournal: Bool { self == .refused || self == .malformed || self == .unavailable }
}

public struct LegacySyncRecovery: Sendable {
  public static let stateName = "sync-state.nns"
  public static let journalName = "sync-journal.nns"
  public static let deltaPrefix = "sync-state-d-"
  public static let batchPrefix = "sync-journal-b-"

  public let document: JSONObject
  public let journal: JSONObject
  public let legacyJournal: JSONObject
  public let revivalBatches: JSONObject
  public let unverified: [String]
  public let deltaGeneration: LegacySyncDeltaName?
  public let highestGeneration: Double
  public let deltasSupported: Bool
  public let gap: Bool
  public let recordsKnown: Bool
  public let journalRefused: Bool
  public let sealedPasswords: Bool
  let evidenceID = UUID()
  public let stateRead: LegacySyncLocalRead
  public let legacyJournalRead: LegacySyncLocalRead
  public let removals: [String]
  public let repairing: Bool

  public static func load(
    document: JSONObject,
    deltas: [String]?,
    batches: [String],
    sealedPasswords: Bool,
    now: Double,
    repairing: Bool = false, generationFloor: Double = 0,
    open: (String, LocalDocuments.Kind, String?) throws -> LegacySyncLocalRead
  ) throws -> Self {
    try Task.checkCancellation()
    guard !syncDocIsNewer(.object(document)) else { throw RecoveryError.refusedMetadata }
    let state = try open(stateName, .state, nil)
    let legacy = try open(journalName, .journal, nil)
    let device = document["deviceId"]?.string
    let deltaFiles = try (deltas ?? []).map { name in
      let id = LegacySyncDeltaName.parse(name)
      let read = try id.flatMap { id in
        id.device.jsEquals(device ?? "") ? try open(name, .state, id.part) : nil
      }
      return (name, id, read)
    }
    let batchFiles = try batches.map { name in
      let id = LegacySyncBatchName.parse(name)
      return (name, id, try id.map { try open(name, .journal, $0.part) })
    }
    try Task.checkCancellation()

    let saved = state.value?.object ?? [:]
    var scopes: JSONObject = saved.filteringValues(readableScope)
    var removals: [String] = []
    var highest = max(generationFloor, saved["~n"]?.number ?? 0)
    var replayed: LegacySyncDeltaName?
    var gap = false
    if deltas != nil {
      if let n = saved["~n"]?.number, let epoch = saved["~epoch"]?.string, let device, !device.isEmpty, saved["~device"] == .string(device) {
        var applicable: [(LegacySyncDeltaName, LegacySyncLocalRead?)] = []
        for (name, id, read) in deltaFiles {
          guard let id else { gap = true; continue }
          if !id.device.jsEquals(device) || id.generation < n - 1 { removals.append(name) }
          else if id.generation > n || (id.generation == n && !id.epoch.jsEquals(epoch)) {
            gap = true
            highest = max(highest, id.generation)
          } else if id.generation == n { applicable.append((id, read)) }
        }
        var index: Double = 0
        for (id, read) in applicable.stableSorted(by: { $0.0.index < $1.0.index }) {
          guard id.index == index + 1, let delta = read?.value, applyLegacySyncDelta(delta, to: &scopes) else {
            gap = true
            break
          }
          index = id.index
        }
        replayed = LegacySyncDeltaName(device: device, generation: n, epoch: epoch, index: index)
      } else if !state.holdsJournal || (repairing && state != .unavailable) {
        removals.append(contentsOf: deltas ?? [])
      }
    }
    scopes = scopes.filteringValues(readableScope)

    var legacyLists: JSONObject = [:]
    for (scope, list) in legacy.value?["journal"]?.object ?? [:] {
      let mine = list.array?.filter { readableBatch($0) && $0["device"] == document["deviceId"] } ?? []
      if !mine.isEmpty { legacyLists[scope] = .array(mine) }
    }
    var journal = legacyLists
    var fileLists = JSMap<[JSONValue]>()
    var refused = legacy == .malformed || legacy == .unavailable || (sealedPasswords && legacy == .refused)
    for (name, id, read) in batchFiles {
      guard let id, let read else { removals.append(name); continue }
      guard let value = read.value else {
        if read == .malformed || read == .unavailable || sealedPasswords { refused = true }
        else { removals.append(name) }
        continue
      }
      guard let list = value["journal"]?[id.scope]?.array, list.count == 1, let batch = list.first,
        readableBatch(batch), batch["device"] == document["deviceId"], batch["seq"] == .number(id.sequence)
      else { removals.append(name); continue }
      fileLists[id.scope] = (fileLists[id.scope] ?? []) + [batch]
    }
    for (scope, files) in fileLists {
      var list = journal[scope]?.array ?? []
      var seen = Set<Double>(list.compactMap { $0["seq"]?.number })
      for batch in files where seen.insert(batch["seq"]!.number!).inserted { list.append(batch) }
      journal[scope] = .array(list.stableSorted { $0["seq"]!.number! < $1["seq"]!.number! })
    }

    var doc = document
    let clock = Clock(device: device ?? "", last: document["clock"]?.string, now: { now })
    var revived = OrderedSet<JSKey>()
    let retired = doc["retired"]?.object ?? [:]
    var seqs = doc["seqs"]?.object ?? [:]
    var profileScopes: [String] = []
    for link in (doc["profiles"]?.object ?? [:]).values {
      guard let syncId = link["syncId"]?.string else { throw RecoveryError.invalidProfileLink }
      let scope = "p:" + syncId
      profileScopes.append(scope)
      guard let floor = retired[scope]?.number else { continue }
      seqs[scope] = .number(max(seqs[scope]?.number ?? 0, floor))
      revived.insert(JSKey(scope))
    }
    if !revived.isEmpty { doc["seqs"] = .object(seqs) }

    func skipped(_ scope: String) -> Bool { retired[scope] != nil && !revived.contains(JSKey(scope)) }
    let expected = OrderedSet((["app"] + profileScopes + seqs.keys + journal.keys).map(JSKey.init))
    for scope in expected.elements.map(\.text) where !skipped(scope) && scopes[scope] == nil {
      var fresh = ScopeState().json.object!
      fresh["rebuild"] = ["since": .number(now)]
      scopes[scope] = .object(fresh)
    }
    let rebuilding = Set<JSKey>((doc["rebuilding"]?.array ?? []).compactMap(\.string).map(JSKey.init))
    for (name, value) in scopes {
      var scope = value.object!
      if (gap || rebuilding.contains(JSKey(name)) || scope["rebuildBaseline"] != nil) && scope["rebuild"] == nil {
        scope["rebuild"] = ["since": .number(now)]
      }
      scope["rebuildBaseline"] = nil
      scopes[name] = .object(scope)
    }
    doc["rebuilding"] = nil

    var revival: JSONObject = [:]
    for scope in OrderedSet((seqs.keys + journal.keys).map(JSKey.init)).elements.map(\.text) where !skipped(scope) {
      let mine = journal[scope]?.array ?? []
      let written = seqs[scope]?.number ?? 0
      let restoring: [JSONValue]
      if revived.contains(JSKey(scope)) {
        revival[scope] = .array(mine.filter { $0["seq"]!.number! <= written })
        restoring = mine.filter { $0["seq"]!.number! > written }
      } else {
        restoring = mine
      }
      var value = scopes[scope]?.object ?? ScopeState().json.object!
      restoreLegacySyncJournal(restoring, in: &value, clock: clock, written: written)
      scopes[scope] = .object(value)
    }
    for scope in revived.elements.map(\.text) where revival[scope] == nil { revival[scope] = [] }
    for scope in scopes.values {
      for record in (scope["records"]?.object ?? [:]).values { clock.observe(record["h"]!.string!) }
    }
    if let device, !device.isEmpty { doc["clock"] = .string(clock.last) }
    doc["scopes"] = .object(scopes)
    let malformedState = state == .malformed || deltaFiles.contains { $0.2 == .malformed }
    let malformedJournal = legacy == .malformed || batchFiles.contains { $0.2 == .malformed }
    try Task.checkCancellation()
    return Self(
      document: doc, journal: journal, legacyJournal: legacyLists, revivalBatches: revival,
      unverified: OrderedSet((expected.elements + scopes.keys.map(JSKey.init))).elements.map(\.text),
      deltaGeneration: replayed, highestGeneration: highest, deltasSupported: deltas != nil, gap: gap,
      recordsKnown: state.value != nil && !gap && !malformedState, journalRefused: refused,
      sealedPasswords: sealedPasswords, stateRead: state, legacyJournalRead: legacy,
      removals: malformedState || malformedJournal ? [] : removals, repairing: repairing && !malformedState && !malformedJournal
    )
  }

  var rebuildsUnknownState: Bool {
    stateRead == .missing || (repairing && stateRead != .unavailable)
  }

  public enum RecoveryError: Error {
    case refusedMetadata
    case invalidProfileLink
  }
}

private extension JSONObject {
  func filteringValues(_ predicate: (JSONValue) -> Bool) -> JSONObject {
    JSONObject(compactMap { predicate($0.value) ? ($0.key, $0.value) : nil })
  }
}

private func restoreLegacySyncJournal(_ batches: [JSONValue], in scope: inout JSONObject, clock: Clock, written: Double) {
  var records = scope["records"]!.object!
  var base = scope["base"]!.object!
  let coverage = ScopeState()
  coverage.vv = numbers(scope["vv"])
  coverage.extra = scope["extra"]!.object!.mapValues { $0.array!.compactMap(\.number) }
  let saved = scope["seq"]!.number!
  var sequence = saved
  for batch in batches.stableSorted(by: { $0["seq"]!.number! < $1["seq"]!.number! }) {
    let seq = batch["seq"]!.number!
    guard seq > sequence else { continue }
    restorePinDepartures(batch["pinDepartures"], in: &scope)
    if seq == saved + 1 { scope["outbox"] = [] }
    let device = batch["device"]!.string!
    for op in batch["ops"]!.array! {
      let key = op["k"]!.string!
      let stamp = op["h"]!.string!
      clock.observe(stamp)
      if records[key]?["h"]?.string.map({ BookmarkString.precedes($0, stamp) }) ?? true {
        var record: JSONObject = ["h": .string(stamp)]
        record["v"] = op["v"]
        record["o"] = [.string(device), .number(seq)]
        records[key] = .object(record)
      }
      base[key] = op["v"].flatMap { $0.isNull ? nil : .string(BookmarkString.encode(BookmarkWire.canonicalBookmark($0, omittingPrototype: true))) }
    }
    sequence = seq
    if seq <= written { markApplied(coverage, device, seq) }
    else { scope["journal"] = .array((scope["journal"]?.array ?? []) + [batch]) }
  }
  scope["records"] = .object(records)
  scope["base"] = .object(base)
  if sequence > saved { scope[ScopeState.historyBaselineExpiryField] = nil }
  scope["vv"] = .object(coverage.vv.mapValues(JSONValue.number))
  scope["extra"] = .object(coverage.extra.mapValues { .array($0.map(JSONValue.number)) })
  scope["seq"] = .number(max(sequence, written))
}
