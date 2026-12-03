import Foundation
import SolaraModel
import SolaraSync
import Testing

enum Cases {
  static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Cases")

  static func load(_ name: String) throws -> [JSONValue] {
    let data = try (Data(contentsOf: folder.appending(path: "\(name).json.deflate")) as NSData).decompressed(using: .zlib) as Data
    return try JSONValue.parse(data)["cases"]?.array ?? []
  }
}

@Suite struct StateDecodeTests {
  @Test func everyStateCaseGetsTheEnginesVerdicts() throws {
    let cases = try Cases.load("state")
    #expect(cases.count >= 3000)
    var bad = 0
    for (i, item) in cases.enumerated() {
      let value = item["value"] ?? .null
      let object = value.object
      let got: JSONValue = [
        "scope": .bool(readableScope(value)),
        "batch": .bool(readableBatch(object?["journal"]?.array?.first ?? (object?["journal"]?.array != nil ? nil : value))),
        "rebuild": .bool(readableRebuild(object != nil ? object!["rebuild"] : value)),
        "record": .bool(readableRecord(object?["records"]?.object.map { $0.values.first } ?? value)),
        "op": .bool(readableOp(object?["outbox"]?.array.map { $0.first } ?? value)),
      ]
      if got.text() != (item["verdicts"] ?? .null).text() {
        bad += 1
        if bad <= 3 { Issue.record("scope validation differs in case \(i)") }
      }
    }
    #expect(bad == 0, "\(bad) of \(cases.count) state cases differ")
  }

  func validState() throws -> JSONValue {
    try JSONValue.parse(
      #"{"records":{},"base":{},"unapplied":[],"vv":{},"extra":{},"files":{},"damaged":{},"seq":4,"outbox":[],"seen":{},"joined":true,"snapshotAt":0,"pending":0}"#)
  }

  @Test func aScopeWithoutItsSeqIsRejectedNotReadAsZero() throws {
    var object = try validState().object!
    let valid = readableScope(.object(object))
    #expect(valid)
    object.removeValue(forKey: "seq")
    let missingRefused = !readableScope(.object(object))
    #expect(missingRefused, "a scope that lost seq would reuse seqs other Macs already cover")
    object["seq"] = "4"
    let stringRefused = !readableScope(.object(object))
    #expect(stringRefused)
  }

  @Test func keysTheMergeDoesntKnowSurviveARoundTrip() throws {
    var object = try validState().object!
    object["rebuild"] = ["since": 5, "noted": ["pw:": ["pw:a\nb": "4.abc"]]]
    object["heldOutbox"] = [["k": "x:1", "h": "000000001.0000.dev1", "v": 1]]
    object["rebuildBaseline"] = ["x": [1, 2]]
    object["fromANewerVersion"] = ["kept": true]
    let state = ScopeState(json: .object(object))
    let back = state.json.object!
    for key in ["rebuild", "heldOutbox", "rebuildBaseline", "fromANewerVersion"] {
      let kept = back[key] == object[key]
      #expect(kept, "\(key) is kept")
    }
    let stateMatches = syncCanonical(ScopeState(json: state.json).json) == syncCanonical(state.json)
    #expect(stateMatches)
  }

  @Test func aSyncDocFromANewerVersionIsRefused() throws {
    #expect(syncDocIsNewer(try JSONValue.parse(#"{"v":2}"#)))
    #expect(syncDocIsNewer(try JSONValue.parse(#"{"enabled":true}"#)))
    #expect(!syncDocIsNewer(try JSONValue.parse(#"{"v":1}"#)))
    #expect(syncDocIsNewer(try JSONValue.parse("[1]")))
  }

  final class CapturingTransport: SyncTransport, @unchecked Sendable {
    var payloads: [String] = []
    func write(_ scope: String, _ payload: String) async throws -> String {
      payloads.append(payload)
      return "f\(payloads.count)"
    }
    func read(_ scope: String, _ known: [String]) async throws -> Listing { Listing(files: [], pending: [], damaged: [], present: []) }
    func remove(_ scope: String, _ ids: [String]) async throws {}
  }

  @Test func aCrashedBatchFromANewerVersionIsResentWithTheFieldsItCarried() async throws {
    let saved = try JSONValue.parse(
      #"{"v":1,"kind":"log","device":"dev1","seq":1,"at":5,"ops":[{"k":"x:1","h":"000000005.0000.dev1","v":1,"why":"edit"}],"chain":"c1"}"#)
    let state = ScopeState()
    let clock = Clock(device: "dev1", now: { 10 })
    restoreJournal(state, [LogFile(json: saved)], clock)
    let transport = CapturingTransport()
    try await flush(state, transport, "s", "dev1", 10)
    #expect(transport.payloads.count == 1)
    let batchMatches = syncCanonical(try JSONValue.parse(transport.payloads[0])) == syncCanonical(saved)
    #expect(batchMatches, "the re-sent batch is the batch that took the seq, field for field")
  }

  @Test func recordsAndFileEntriesKeepTheirUnknownFieldsThroughSavedState() throws {
    var object = try validState().object!
    object["records"] = ["x:1": ["h": "000000005.0000.dev1", "v": 1, "o": ["dev1", 1], "chain": "c1"]]
    object["files"] = ["f1": ["d": "dev1", "k": "log", "s": 1, "at": 5, "chain": "c1"]]
    object["outbox"] = [["k": "x:2", "h": "000000006.0000.dev1", "v": 2, "why": "edit"]]
    let back = ScopeState(json: .object(object)).json
    for key in ["records", "files", "outbox"] {
      let kept = syncCanonical(back[key] ?? .null) == syncCanonical(object[key] ?? .null)
      #expect(kept, "\(key) keeps its unknown fields")
    }
  }

  @Test func keysThatDifferOnlyInNormalizationStayTwoKeysAsInJS() throws {
    let composed = "bm:caf\u{e9}"
    let decomposed = "bm:cafe\u{301}"
    var map = JSMap<Int>()
    map[composed] = 1
    map[decomposed] = 2
    #expect(map.count == 2 && map[composed] == 1 && map[decomposed] == 2)
    map[decomposed] = nil
    #expect(map.keys == [composed])
    #expect(try JSONValue.parse(#"{"h:caf\u00e9":1,"h:cafe\u0301":2}"#).object?.count == 2)
    #expect(JSONValue.string(composed) != JSONValue.string(decomposed))
    #expect(OrderedSet([composed, decomposed]).count == 2)
    var dict = OrderedDict<String, Int>()
    dict[composed] = 1
    dict[decomposed] = 2
    #expect(dict.count == 2)
    let state = try JSONValue.parse(
      #"{"records":{"x:caf\u00e9":{"bad":true},"x:cafe\u0301":{"h":"1","v":1,"o":["d",1]}},"base":{},"unapplied":[],"vv":{},"extra":{},"files":{},"damaged":{},"seq":1,"outbox":[],"seen":{}}"#)
    let refused = !readableScope(state)
    #expect(refused, "a bad record under one form isn't hidden by a good one under the other")
  }
}
