import Foundation
import SolaraModel
import SolaraStore

public struct LedgerValue: Sendable, Equatable {
  public var json: JSONValue

  public init(o: String, u: String, s: String) {
    json = ["o": .string(o), "u": .string(u), "s": .string(s)]
  }

  public init?(json: JSONValue) {
    guard json != .null else { return nil }
    self.json = json
  }

  public var o: String { jsText(json["o"]) }
  public var u: String { jsText(json["u"]) }
  public var s: String { jsText(json["s"]) }
}

public struct LedgerEntry: Sendable, Equatable {
  public var d: [String]
  public var h: HLC?
  public var m: Double
  public var unknown = JSONObject()

  public init(d: [String], h: HLC?, m: Double) {
    self.d = d
    self.h = h
    self.m = m
  }

  public init(json: JSONValue) {
    d = json["d"]?.array?.compactMap(\.string) ?? []
    h = json["h"]?.string
    m = json["m"]?.number ?? 0
    for (key, value) in json.object ?? [:] where !["d", "h", "m"].contains(where: { $0.jsEquals(key) }) { unknown[key] = value }
  }

  public var json: JSONValue {
    var out: JSONObject = ["d": JSONValue(d), "h": h.map(JSONValue.string) ?? .null, "m": .number(m)]
    for (key, value) in unknown { out[key] = value }
    return .object(out)
  }
}

public struct Ledger: Sendable, Equatable {
  public var L: Double
  public var t: Double
  public var keys: JSMap<LedgerEntry>
  public var unknown = JSONObject()

  public init(L: Double, t: Double, keys: JSMap<LedgerEntry>) {
    self.L = L
    self.t = t
    self.keys = keys
  }

  public init(json: JSONValue) {
    L = json["L"]?.number ?? 0
    t = json["t"]?.number ?? 0
    var keys = JSMap<LedgerEntry>()
    for (key, value) in json["keys"]?.object ?? [:] { keys[key] = LedgerEntry(json: value) }
    self.keys = keys
    for (key, value) in json.object ?? [:] where !["v", "L", "t", "keys"].contains(where: { $0.jsEquals(key) }) { unknown[key] = value }
  }

  public var json: JSONValue {
    var out: JSONObject = ["v": 1, "L": .number(L), "t": .number(t), "keys": .object(keys.mapValues(\.json))]
    for (key, value) in unknown { out[key] = value }
    return .object(out)
  }
}

public enum LedgerDocumentState: Sendable, Equatable {
  case doc(JSONObject)
  case older
  case newer
  case unreadable
}

public func readLedgerDocument(_ text: String?) -> LedgerDocumentState {
  guard let text else { return .doc(["v": 2, "profiles": .object(JSONObject())]) }
  return classifyLedgerDocument(try? JSONValue.parse(text))
}

func classifyLedgerDocument(_ value: JSONValue?) -> LedgerDocumentState {
  guard let object = value?.object else { return .unreadable }
  guard object["v"] == .number(2) else {
    if object["v"] == .number(1) {
      guard let profiles = object["profiles"]?.object, profiles.values.allSatisfy(isStoredLedger) else { return .unreadable }
      return .older
    }
    return object.contains("v") ? .newer : .unreadable
  }
  guard let profiles = object["profiles"]?.object, profiles.values.allSatisfy(isStoredLedger) else { return .unreadable }
  return .doc(object)
}

func isLedgerEntry(_ value: JSONValue) -> Bool {
  guard let entry = value.object, let d = entry["d"]?.array, d.allSatisfy({ $0.string != nil }) else { return false }
  guard let h = entry["h"], h == .null || h.string != nil else { return false }
  guard entry["m"]?.number != nil else { return false }
  return true
}

func isStoredLedger(_ value: JSONValue) -> Bool {
  guard let stored = value.object, stored["L"]?.number != nil, stored["t"]?.number != nil else { return false }
  guard let keys = stored["keys"]?.object, keys.values.allSatisfy(isLedgerEntry) else { return false }
  if let scope = stored["scope"], scope.string == nil { return false }
  if let held = stored["held"], !(held.array?.allSatisfy { $0.string != nil } ?? false) { return false }
  if let gated = stored["gated"], !(gated.object?.values.allSatisfy { $0.number != nil } ?? false) { return false }
  return true
}

public func readLedgerDocument(_ read: DocumentRead) -> LedgerDocumentState {
  switch read {
  case .contents(let text): readLedgerDocument(text)
  case .missing: readLedgerDocument(nil as String?)
  case .failure: .unreadable
  }
}

public struct LocalLogin: Sendable, Equatable {
  public var value: LedgerValue
  public var modified: Double

  public init(value: LedgerValue, modified: Double) {
    self.value = value
    self.modified = modified
  }
}

public struct LedgerRecord: Sendable, Equatable {
  public var v: LedgerValue?
  public var h: HLC

  public init(v: LedgerValue?, h: HLC) {
    self.v = v
    self.h = h
  }
}

public struct Mark: Sendable, Equatable {
  public var L: Double
  public var t: Double

  public init(L: Double, t: Double) {
    self.L = L
    self.t = t
  }

  public var json: JSONValue { ["L": .number(L), "t": .number(t)] }
}

public struct Claim: Sendable, Equatable {
  public var key: String
  public var v: LedgerValue?
  public var at: Double
  public var afterRecord: HLC?

  public var json: JSONValue {
    ["key": .string(key), "v": v?.json ?? .null, "at": .number(at), "afterRecord": afterRecord.map(JSONValue.string) ?? .null]
  }
}

public struct Judgement: Sendable, Equatable {
  public enum Mode: String, Sendable { case consistent, rebuild, upgrade }
  public var mode: Mode
  public var claims: [Claim]
  public var apply: OrderedSet<String>
  public var seed: OrderedSet<String>
  public var deletedBeforeUpgrade: OrderedSet<String>
}

let digestsKept = 4

public func parseMark(_ value: String?) -> Mark? {
  let parts = (value ?? "").jsSplit("@")
  guard parts.count == 2, let L = asciiDigits(Substring(parts[0])), let t = asciiDigits(Substring(parts[1])) else { return nil }
  return Mark(L: L, t: t)
}

func asciiDigits(_ text: Substring) -> Double? {
  guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
  return Double(text)
}

public func formatMark(_ mark: Mark) -> String { "\(jsNumberText(mark.L))@\(jsNumberText(mark.t))" }

public func digestOf(_ value: LedgerValue?) -> String {
  guard let value, value.json.truthy else { return "" }
  let text = Array("\(value.o)\u{0}\(value.u)\u{0}\(value.s)".utf16)
  var h: UInt32 = 0x811c_9dc5
  for unit in text {
    h ^= UInt32(unit)
    h = h &* 0x0100_0193
  }
  return "\(text.count).\(String(h, radix: 36))"
}

public func judge(
  _ local: OrderedDict<String, LocalLogin>, _ mark: Mark?, _ ledger: Ledger?, _ records: OrderedDict<String, LedgerRecord>, _ now: Double,
  agreedHere: (String) -> LedgerValue? = { _ in nil }, unapplied: (String) -> Bool = { _ in false }
) -> Judgement {
  var claims: [Claim] = []
  var apply = OrderedSet<String>()
  var seed = OrderedSet<String>()
  var deletedBeforeUpgrade = OrderedSet<String>()
  func recordDigest(_ key: String) -> String { digestOf(records[key]?.v) }
  let consistent = ledger != nil && mark != nil && mark!.L == ledger!.L && mark!.t == ledger!.t
  let mode: Judgement.Mode = consistent ? .consistent : ledger == nil ? .upgrade : .rebuild
  let after = mode == .rebuild ? jsMax(mark?.t ?? 0, ledger?.t ?? 0) : 0
  func claim(_ key: String, _ v: LedgerValue?, _ modified: Double) {
    let entry = ledger?.keys[key]
    let record = records[key]
    let agreed = entry != nil && recordDigest(key) == (entry!.d.first ?? "")
    claims.append(Claim(key: key, v: v, at: agreed ? jsMin(modified, now) : modified, afterRecord: agreed ? record?.h : nil))
  }
  var keys = OrderedSet<String>()
  for key in local.keys { keys.insert(key) }
  for key in records.keys { keys.insert(key) }
  for key in ledger?.keys.keys ?? [] { keys.insert(key) }
  for key in keys.elements {
    let here = local[key]
    let record = records[key]
    let entry = ledger?.keys[key]
    let mine = digestOf(here?.value)
    if here != nil, mine == recordDigest(key) {
      seed.insert(key)
      continue
    }
    if mode == .upgrade {
      guard let here else {
        guard let record, record.v?.json.truthy == true else { continue }
        if unapplied(key) {
          apply.insert(key)
        } else if digestOf(agreedHere(key)) != recordDigest(key) {
          apply.insert(key)
        } else if local.count == 0 {
          apply.insert(key)
        } else {
          deletedBeforeUpgrade.insert(key)
        }
        continue
      }
      if let record {
        if here.modified > hlcWall(record.h) {
          claims.append(Claim(key: key, v: here.value, at: here.modified, afterRecord: nil))
        } else {
          apply.insert(key)
        }
      } else {
        claim(key, here.value, here.modified)
      }
      continue
    }
    if mode == .rebuild {
      if let here, here.modified > after {
        claim(key, here.value, here.modified)
      } else {
        seed.insert(key)
        if record != nil { apply.insert(key) }
      }
      continue
    }
    guard let here else {
      guard let entry else {
        if record?.v?.json.truthy == true { apply.insert(key) }
        continue
      }
      if recordDigest(key) == entry.d.first {
        claims.append(Claim(key: key, v: nil, at: now, afterRecord: record?.h))
      } else if record?.v?.json.truthy == true {
        apply.insert(key)
      }
      continue
    }
    guard let entry else {
      if record == nil || record!.v == nil {
        claims.append(Claim(key: key, v: here.value, at: jsMin(here.modified, now), afterRecord: record?.h))
      } else {
        claims.append(Claim(key: key, v: here.value, at: here.modified, afterRecord: nil))
      }
      continue
    }
    if mine == entry.d.first {
      if record != nil {
        apply.insert(key)
      } else if entry.h == nil {
        claims.append(Claim(key: key, v: here.value, at: jsMin(here.modified, now), afterRecord: nil))
      }
      continue
    }
    let older = entry.d.dropFirst().contains(where: { $0.jsEquals(mine) })
    if older && here.modified <= entry.m {
      if record != nil { apply.insert(key) }
      continue
    }
    claim(key, here.value, here.modified)
  }
  return Judgement(mode: mode, claims: claims, apply: apply, seed: seed, deletedBeforeUpgrade: deletedBeforeUpgrade)
}

public func nextLedger(
  _ ledger: Ledger?, _ local: OrderedDict<String, LocalLogin>, _ records: OrderedDict<String, LedgerRecord>, _ mark: Mark, _ keys: [String],
  deletedBeforeUpgrade: [String] = []
) -> Ledger {
  var out = Ledger(L: mark.L, t: mark.t, keys: ledger?.keys ?? JSMap())
  for key in deletedBeforeUpgrade {
    guard let record = records[key], let v = record.v, v.json.truthy, local[key] == nil else { continue }
    out.keys[key] = LedgerEntry(d: [digestOf(v)], h: record.h, m: 0)
  }
  for key in keys {
    guard let here = local[key] else {
      out.keys.removeValue(forKey: key)
      continue
    }
    let digest = digestOf(here.value)
    let was = out.keys[key]?.d ?? []
    out.keys[key] = LedgerEntry(d: Array(([digest] + was.filter { !$0.jsEquals(digest) }).prefix(digestsKept)), h: records[key]?.h, m: jsMin(here.modified, mark.t))
  }
  return out
}
