import Foundation
import SolaraModel

public struct LegacySyncDeltaName: Sendable, Equatable {
  public let device: String
  public let generation: Double
  public let epoch: String
  public let index: Double

  public static func parse(_ name: String) -> Self? {
    guard let match = name.wholeMatch(of: /sync-state-d-([A-Za-z0-9]+)-([0-9]+)-([0-9a-f]+)-([0-9]+)\.nns/),
      let generation = Double(match.2), let index = Double(match.4)
    else { return nil }
    return Self(device: String(match.1), generation: generation, epoch: String(match.3), index: index)
  }

  public var part: String { "d.\(device).\(jsNumberText(generation)).\(epoch).\(jsNumberText(index))" }
}

struct LegacySyncBatchName {
  let scope: String
  let sequence: Double

  static func parse(_ name: String) -> Self? {
    guard let match = name.wholeMatch(of: /sync-journal-b-((?:[0-9a-f]{4})+)-([0-9]+)\.nns/),
      let sequence = Double(match.2)
    else { return nil }
    let hex = Array(match.1.utf8)
    let units = stride(from: 0, to: hex.count, by: 4).map { index in
      hex[index..<(index + 4)].reduce(UInt16(0)) { ($0 << 4) | UInt16($1 < 58 ? $1 - 48 : $1 - 87) }
    }
    return Self(scope: BookmarkString.encode(units: units), sequence: sequence)
  }

  var part: String { "b.\(scope).\(jsNumberText(sequence))" }

  var name: String {
    let hex = BookmarkString.units(scope).map { padStart(String($0, radix: 16), 4) }.joined()
    return "\(LegacySyncRecovery.batchPrefix)\(hex)-\(jsNumberText(sequence)).nns"
  }
}

private let keyedFields = ["records", "base", "files"]

private func stringList(_ value: JSONValue?) -> [String]? {
  guard let list = value?.array else { return nil }
  let strings = list.compactMap(\.string)
  return strings.count == list.count ? strings : nil
}

func applyLegacySyncDelta(_ delta: JSONValue, to scopes: inout JSONObject) -> Bool {
  guard let changes = delta.object else { return false }
  var next = scopes
  for (name, value) in changes {
    guard let change = value.object, var scope = scopes[name]?.object,
      keyedFields.allSatisfy({ change[$0]?.object != nil && scope[$0]?.object != nil })
    else { return false }
    let removal = change["~gone"]
    guard let gone = (removal == nil || removal == .null ? JSONValue.object([:]) : removal)?.object,
      (keyedFields + ["rest"]).allSatisfy({ gone[$0] == nil || stringList(gone[$0]) != nil })
    else { return false }

    for (key, value) in change {
      var updated = value
      if let edit = value["~list"] {
        guard let drop = stringList(edit["drop"]), let add = stringList(edit["add"]), let before = stringList(scope[key]) else { return false }
        let removed = Set<JSKey>(drop.map(JSKey.init))
        updated = JSONValue(before.filter { !removed.contains(JSKey($0)) } + add)
      }
      if !keyedFields.contains(key) && key != "~gone" { scope[key] = updated }
    }
    for key in stringList(gone["rest"]) ?? [] where !keyedFields.contains(key) { scope[key] = nil }
    for key in keyedFields {
      var map = scope[key]!.object!
      for (entry, value) in change[key]!.object! { map[entry] = value }
      for entry in stringList(gone[key]) ?? [] { map[entry] = nil }
      scope[key] = .object(map)
    }
    next[name] = .object(scope)
  }
  scopes = next
  return true
}
