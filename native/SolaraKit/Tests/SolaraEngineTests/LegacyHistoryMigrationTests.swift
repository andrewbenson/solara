import Foundation
import SolaraEngine
import SolaraModel
import Testing

@MainActor
private final class MigrationFixture {
  var profiles: JSMap<String> = JSMap([("default", ""), ("cold", "cold")])
  var loaded: Set<String> = [""]
  var files: [String: String] = [:]
  var visits: [String: [HistoryVisitPage]] = [:]
  var chunks: [Int] = []
  var safeMode = false
  var current = true
  var denyReplacement = false
  var blockedEngine: String?
  var beforeAdd: () -> Void = {}
  var afterAdd: () -> Void = {}
  var exclusions: Set<String> = []
  var source: String? {
    get { files[LegacyHistoryMigration.sourceName] }
    set { files[LegacyHistoryMigration.sourceName] = newValue }
  }

  lazy var service = LegacyHistoryMigration(
    isCurrent: { self.current }, safeMode: { self.safeMode },
    profiles: { self.profiles }, loaded: { self.loaded.contains($0) },
    read: { self.files[$0] },
    replace: { expected, replacement in
      guard !self.denyReplacement, self.source.map({ Data($0.utf8) }) == expected else { return false }
      self.source = replacement
      return true
    }, add: { engine, pages, admitted in
      self.beforeAdd()
      guard try admitted() else { return false }
      if self.blockedEngine == engine { throw LibraryCommandError.historyUnavailable }
      self.chunks.append(pages.count)
      let allowed = LegacyHistoryDeletion.withoutDeletedVisits(pages, excluding: self.exclusions, canonicalURL: { $0 })
      self.visits[engine, default: []].append(contentsOf: allowed)
      self.afterAdd()
      return true
    }
  )
}

@MainActor
@Suite struct LegacyHistoryMigrationTests {
  private static func row(_ name: String, at: Double = 100_000) -> JSONValue {
    ["url": .string("https://\(name).test/"), "lastVisit": .number(at)]
  }

  private static func text(_ history: JSONObject, version: Int = 1) -> String {
    let document: JSONValue = ["version": .number(Double(version)), "history": .object(history)]
    return document.text()
  }

  @Test func retiringSharedAliasMidChunkAndReplacingSourcePreservesSurvivingRows() async throws {
    let h = MigrationFixture()
    h.profiles["retired"] = ""
    let surviving: JSONValue = [Self.row("retained")]
    let cold: JSONValue = [Self.row("cold")]
    h.source = Self.text(JSONObject([
      ("retired", .array((0...500).map { Self.row("retired-\($0)") })),
      ("default", surviving), ("cold", cold)
    ]))
    h.afterAdd = {
      h.profiles["retired"] = nil
      h.files[LegacyHistoryMigration.tombstonesName] = #"{"aliases":["retired"]}"#
    }
    let report = await h.service.run(importLoaded: true)
    #expect(h.chunks == [500, 1])
    #expect(h.visits[""]?.contains { $0.url == "https://retired-500.test/" } == false)
    #expect(h.visits[""]?.contains { $0.url == "https://retained.test/" } == true)
    #expect(h.visits["cold"] == nil)
    #expect(report.ready == [JSKey("")])
    #expect(try JSONValue.parse(#require(h.source))["history"]?["retired"] == nil)
    let ticket = try #require(report.cleanup)
    let replacement = Self.text(["default": surviving, "cold": cold], version: 2)
    h.source = replacement
    #expect(try h.service.clean(ticket) == false)
    #expect(h.source == replacement)
    let resumed = await h.service.run(importLoaded: true)
    #expect(h.chunks == [500, 1])
    #expect(try h.service.clean(#require(resumed.cleanup)))
    #expect(try JSONValue.parse(#require(h.source))["history"]?["cold"] == cold)
    h.loaded.insert("cold")
    let finished = await h.service.run(importLoaded: true)
    #expect(h.visits["cold"]?.map(\.url) == ["https://cold.test/"])
    #expect(try h.service.clean(#require(finished.cleanup)))
    #expect(h.source == nil)
  }

  @Test func aFailedEngineDoesNotHoldAnotherEngineBack() async throws {
    let h = MigrationFixture()
    h.loaded.insert("cold")
    h.blockedEngine = ""
    h.source = Self.text(["default": [Self.row("warm")], "cold": [Self.row("cold")]])
    let report = await h.service.run(importLoaded: true)
    #expect(report.retry)
    #expect(report.ready == [JSKey("cold")])
    #expect(try h.service.clean(#require(report.cleanup)))
    h.blockedEngine = nil
    let retry = await h.service.run(importLoaded: true)
    #expect(h.visits[""]?.map(\.url) == ["https://warm.test/"])
    #expect(h.visits["cold"]?.map(\.url) == ["https://cold.test/"])
    #expect(retry.ready == [JSKey(""), JSKey("cold")])
  }

  @Test func sourceReplacedDuringAnEngineWriteDoesNotAuthorizeCleanup() async throws {
    let h = MigrationFixture()
    h.profiles["shared"] = ""
    h.source = Self.text(["default": [Self.row("old")], "shared": [Self.row("deleted")]])
    let replacement = Self.text(["default": [Self.row("new")]])
    h.afterAdd = { h.source = replacement }
    let report = await h.service.run(importLoaded: true)
    #expect(report.cleanup == nil)
    #expect(h.source == replacement)
    #expect(h.visits[""]?.map(\.url) == ["https://old.test/"])
  }

  @Test func aliasRetiredWhileWaitingForAdmissionNeverSubmitsItsChunk() async {
    let h = MigrationFixture()
    h.profiles["retired"] = ""
    h.source = Self.text(["retired": [Self.row("gone")], "default": [Self.row("keep")]])
    h.beforeAdd = {
      h.profiles["retired"] = nil
      h.files[LegacyHistoryMigration.tombstonesName] = #"{"aliases":["retired"]}"#
    }
    _ = await h.service.run(importLoaded: true)
    #expect(h.visits[""]?.map(\.url) == ["https://keep.test/"])
  }

  @Test func deletionReceiptPreventsReplayOfMixedLegacyTimesAndKeepsUnclearedVisits() async throws {
    let h = MigrationFixture()
    let row: JSONValue = ["url": "https://keep.test/", "lastVisit": 100_000, "visitTimes": [100_000, "invalid", 300_000]]
    let original = Self.text(["default": [row]])
    h.source = original
    #expect(LegacyHistoryDeletion.refuses(original, engineProfile: "", engineForProfile: { _ in "" },
      urls: nil, since: 200_000))
    h.exclusions = try LegacyHistoryDeletion.replayKeys(original, engineProfile: "", engineForProfile: { _ in "" },
      canonicalURL: { $0 }, urls: nil, since: 200_000)
    let result = await h.service.run(importLoaded: true)
    #expect(h.visits[""]?.flatMap(\.visitTimes) == [100_000])
    #expect(try h.service.clean(#require(result.cleanup)))
  }

  @Test(arguments: [false, true])
  func malformedDocumentsDoNotScheduleRetries(tombstones: Bool) async {
    let name = tombstones ? LegacyHistoryMigration.tombstonesName : LegacyHistoryMigration.sourceName
    let h = MigrationFixture()
    h.source = Self.text(["default": [Self.row("keep")]])
    h.files[name] = "{"
    let report = await h.service.run(importLoaded: true)
    #expect(!report.retry)
    #expect(report.cleanup == nil)
    #expect(h.files[name] == "{")
    #expect(h.chunks.isEmpty)
  }

  @Test func aFailedRunPreservesPreviouslyReadyLoadedEngines() async {
    let h = MigrationFixture()
    #expect(await h.service.run(importLoaded: true).ready == [JSKey("")])
    h.source = "{"
    h.loaded.insert("cold")
    let report = await h.service.run(importLoaded: true)
    #expect(report.ready == [JSKey("")])
    #expect(report.evaluated == [JSKey(""), JSKey("cold")])
  }

  @Test func aSourceReplacementPreservesPreviouslyReadyLoadedEngines() async {
    let h = MigrationFixture()
    #expect(await h.service.run(importLoaded: true).ready == [JSKey("")])
    h.source = Self.text(["default": [Self.row("old")]])
    h.afterAdd = { h.source = Self.text(["default": [Self.row("new")]]) }
    let report = await h.service.run(importLoaded: true)
    #expect(report.ready == [JSKey("")])
    #expect(report.cleanup == nil)
  }

  @Test func aWaitingDeletionRunsBeforeTheNextMigrationChunk() async throws {
    let admission = HistoryMutationAdmission()
    var order: [String] = []
    var deletion: Task<Void, Error>?
    try await admission.withMutation(engine: "", migrating: true, isCurrent: { true }) {
      order.append("first chunk")
      await withCheckedContinuation { continuation in
        deletion = Task { @MainActor in
          var entered = false
          try await admission.withMutation(engine: "", isCurrent: {
            if !entered {
              entered = true
              continuation.resume()
            }
            return true
          }) {
            order.append("delete")
          }
        }
      }
    }
    try await admission.withMutation(engine: "", migrating: true, isCurrent: { true }) {
      order.append("next chunk")
    }
    try await deletion?.value
    #expect(order == ["first chunk", "delete", "next chunk"])
  }

  @Test func redactionRefusesSafeModeAndFailedWritesBeforeImporting() async throws {
    let h = MigrationFixture()
    let original = Self.text(["default": [Self.row("keep")], "Gone": [Self.row("gone")], "gone": [Self.row("unknown")]])
    h.source = original
    h.files[LegacyHistoryMigration.tombstonesName] = #"{"aliases":["Gone"],"deleted":[""],"reserved":["gone"]}"#
    h.profiles["default"] = "live"
    h.loaded.insert("live")
    h.safeMode = true
    #expect(await h.service.run(importLoaded: true).cleanup == nil)
    #expect(h.source == original)
    h.safeMode = false
    h.denyReplacement = true
    #expect(await h.service.run(importLoaded: true).retry)
    #expect(h.source == original)
    #expect(h.chunks.isEmpty)
    h.denyReplacement = false
    _ = await h.service.run(importLoaded: false, redactOnly: true)
    #expect(h.chunks.isEmpty)
    let history = try JSONValue.parse(#require(h.source))["history"]
    #expect(history?["Gone"] == nil)
    #expect(history?["gone"] != nil)
    #expect(history?["default"] != nil)
    let result = await h.service.run(importLoaded: true)
    #expect(h.visits["live"]?.map(\.url) == ["https://keep.test/"])
    h.safeMode = true
    #expect(try h.service.clean(#require(result.cleanup)) == false)
    h.safeMode = false
    h.current = false
    #expect(try h.service.clean(#require(result.cleanup)) == false)
  }
}
