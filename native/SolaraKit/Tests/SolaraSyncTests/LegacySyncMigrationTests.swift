import Foundation
import SolaraModel
@testable import SolaraSync
import Synchronization
import SolaraSyncCore
import Testing

@Suite struct LegacySyncMigrationTests {
  private let now: Double = 123_456_789

  @Test func engineStartupAndLedgerAdmissionMatchTheRecordedJavaScript() throws {
    let fixture = try readFixture()
    let cases = fixture["cases"]?.array ?? []
    #expect(cases.count == 32)
    var admissionCases = 0
    var publicationCases = 0
    let keys = SyncKeys(entropy: Data(repeating: 0, count: 32))
    for (index, item) in cases.enumerated() {
      let input = item["input"]
      let read = input?["metadata"]?.string.map { DocumentRead.contents(BookmarkString.display($0)) } ?? .missing
      let metadata = LegacySyncMetadata(read)
      let loaded = item["loaded"]
      if loaded?["newerFormat"] == true {
        let refused = metadata == .refused
        #expect(refused, "metadata admission case \(index)")
        continue
      }
      if read == .missing {
        let missing = metadata == .missing
        #expect(missing, "metadata absence case \(index)")
        continue
      }
      guard case .admitted(let document) = metadata else {
        Issue.record("admitted metadata missing in case \(index)")
        continue
      }
      compare(.object(document), loaded?["document"], "metadata", index)
      guard let files = input?["files"]?.object, !files.isEmpty else { continue }

      let sealed = input?["sealedPasswords"]?.bool ?? true
      let names = files.keys.jsSortedStrings()
      let result = try LegacySyncRecovery.load(
        document: document,
        deltas: input?["deltasUnsupported"] == true ? nil : names.filter { $0.hasPrefix(LegacySyncRecovery.deltaPrefix) },
        batches: names.filter { $0.hasPrefix(LegacySyncRecovery.batchPrefix) },
        sealedPasswords: sealed, now: now
      ) { name, kind, part in
        guard let file = files[name] else { return .missing }
        guard file["part"] == (part.map(JSONValue.string) ?? .null), file["kind"] == .string(BookmarkString.encode(kind.rawValue)) else {
          Issue.record("local document binding differs in case \(index)")
          return .refused
        }
        return LegacySyncLocalRead(openedBody: file["body"]?.string.map(BookmarkString.display))
      }

      let expected = item["recovered"]
      let queued = queuedPublications(result.document)
      compare(.object(queued), expected?["pendingPublications"], "pending publication queue", index)
      compare(.object(result.document), expected?["document"], "recovered document", index)
      compare(.object(result.journal), expected?["journal"], "journal", index)
      compare(.object(result.revivalBatches), expected?["revivalBatches"], "revival", index)
      compare(JSONValue(result.unverified), expected?["unverified"], "unverified scopes", index)
      if input?["malformedLocal"] != nil {
        #expect(result.removals.isEmpty, "malformed evidence is preserved in case \(index)")
      } else {
        compare(JSONValue(result.removals.map(BookmarkString.encode)), item["removals"], "removals", index)
      }
      compare(.number(result.highestGeneration), expected?["highestGeneration"], "highest generation", index)
      compare(.bool(result.deltasSupported), expected?["deltasSupported"], "delta support", index)
      compare(.bool(result.gap), expected?["gap"], "delta gap", index)
      compare(.bool(result.recordsKnown), expected?["recordsKnown"], "record admission", index)
      compare(.bool(result.journalRefused), input?["malformedLocal"] == "journal" ? true : expected?["journalRefused"], "journal admission", index)
      let generation: JSONValue = result.deltaGeneration.map {
        ["device": .string(BookmarkString.encode($0.device)), "n": .number($0.generation), "epoch": .string(BookmarkString.encode($0.epoch)), "g": .number($0.index)]
      } ?? .null
      compare(generation, expected?["deltaGeneration"], "delta generation", index)

      let cycles = item["cycles"]?.array ?? []
      if let scope = item["publishingScope"]?.string {
        publicationCases += 1
        #expect(cycles.count == 2, "publication cycle count in case \(index)")
        for cycle in cycles {
          let matches = publicationsMatch(queued, scope: scope, recorded: cycle["publications"])
          #expect(matches, "publication cycle differs in case \(index)")
        }
      }
      guard let firstCycle = cycles.first, let ledger = input?["ledger"]?.string else { continue }
      admissionCases += 1
      let ledgerRead = DocumentRead.contents(BookmarkString.display(ledger))
      var admission = LegacyLedgerAdmission()
      let attempt = admission.prepare(ledgerRead, recovery: result, generation: 0, keys: keys)
      compare(attempt == nil ? 0 : 1, firstCycle["calls"], "startup migration calls", index)
      compare(admission.pause(for: ledgerRead) == .older ? "older" : .null, firstCycle["pause"], "startup migration pause", index)
      if attempt != nil, let request = item["calls"]?.array?.first {
        compare(result.document["scopes"] ?? .null, request["state"], "first migration input", index)
      }
    }
    #expect(admissionCases == 4)
    #expect(publicationCases == 5)
  }

  @Test func publicationReplayRejectsMissingExtraDuplicateAndReorderedBatches() throws {
    let cases = try readFixture()["cases"]?.array ?? []
    guard let fixture = cases.first(where: { $0["cycles"]?.array?.first?["publications"]?.array?.count == 2 }),
      let scope = fixture["publishingScope"]?.string,
      let queues = fixture["recovered"]?["pendingPublications"]?.object,
      let recorded = fixture["cycles"]?.array?.first?["publications"], let writes = recorded.array,
      let first = writes.first, let last = writes.last
    else { Issue.record("multi-batch publication fixture missing"); return }
    let present = publicationsMatch(queues, scope: scope, recorded: recorded)
    #expect(present)
    for (index, mutations) in [[first], [first, last, first], [first, first], [last, first], []].enumerated() {
      let matches = publicationsMatch(queues, scope: scope, recorded: .array(mutations))
      #expect(!matches, "publication mutation \(index)")
    }
    let empty = publicationsMatch([:], scope: scope, recorded: [])
    let missingFixture = publicationsMatch([:], scope: scope, recorded: nil)
    #expect(empty && !missingFixture)
  }

  private func queuedPublications(_ document: JSONObject) -> JSONObject {
    JSONObject((document["scopes"]?.object ?? [:]).compactMap { scope, state in
      guard let journal = state["journal"]?.array, !journal.isEmpty else { return nil }
      return (scope, .array(journal.map { .string(BookmarkString.encode($0.bookmarkText())) }))
    })
  }

  private func publicationsMatch(_ queues: JSONObject, scope: String, recorded: JSONValue?) -> Bool {
    let payloads = queues[scope]?.array ?? []
    let queuedWrites = payloads.map { payload -> JSONValue in ["scope": .string(scope), "payload": payload] }
    return .array(queuedWrites) == recorded
  }

  @Test func renamedKeysAndLegacyURLsMatchTheRecordedAdapterValues() throws {
    let fixtures = try readFixture()["renamed"]?.array ?? []
    #expect(fixtures.count == 3)
    for (index, item) in fixtures.enumerated() {
      compare(fromLegacy(item["input"] ?? .null), item["output"], "legacy value", index)
    }
  }

  @Test func anInadmissibleLinkOrScopeRefusesTheWholeLedgerMigration() async throws {
    let bad = BookmarkString.encode(units: [0xD800])
    let ledger = DocumentRead.contents(#"{"v":1,"profiles":{}}"#)
    let keys = SyncKeys(entropy: Data(repeating: 1, count: 32))
    let normalLinks: JSONValue = ["default": ["syncId": "shared"]]
    let invalidLinks: [JSONValue] = [
      [bad: ["syncId": "shared"]],
      ["default": ["syncId": .string(bad)]],
      normalLinks,
    ]
    for (index, links) in invalidLinks.enumerated() {
      let scope = index == 2 ? "p:" + bad : "p:shared"
      let saved: JSONValue = ["app": ScopeState().json, scope: ScopeState().json]
      let recovered = try LegacySyncRecovery.load(
        document: ["v": 1, "deviceId": "fixture", "profiles": links],
        deltas: [], batches: [], sealedPasswords: true, now: now
      ) { name, _, _ in
        name == LegacySyncRecovery.stateName ? .opened(saved) : .missing
      }
      var admission = LegacyLedgerAdmission()
      let prepared = admission.prepare(ledger, recovery: recovered, generation: 1, keys: keys)
      let migration = try #require(prepared)
      let owner = LedgerOwner(read: ledger, fence: recovered.ledgerFence(generation: 1))
      let migrated = try await migration.commit(
        engineProfile: { $0 },
        readLogins: { _ in Issue.record("Inadmissible migration read logins in case \(index)"); return nil },
        activeFence: owner.activeFence, compareAndWrite: owner.replace
      )
      #expect(!migrated && owner.writes == 0, "ledger admission case \(index)")
    }
  }

  @Test func protectedOldJournalRecoversWithNativeSealingAndLedgerMigration() async throws {
    let keys = SyncKeys(entropy: Data(repeating: 1, count: 32))
    let wrongKeys = SyncKeys(entropy: Data(repeating: 2, count: 32))
    let origin = "https://migration.invalid"
    let username = "\u{FFFD}"
    let engine = "engine-\u{F0000}"
    let engineWire = BookmarkString.encode(engine)
    let password = "generated-fixture-password"
    let identity = BookmarkString.encode("pw:\(origin)\n\(username)")
    let shadowIdentity = BookmarkString.encode(units: Array("pw:\(origin)\n".utf16) + [0xD800])
    let stamp = "000000006.0000.device"
    let scope = "p:profile"
    let device = "device"
    let oldBatch: JSONValue = [
      "v": 1, "kind": "log", "device": .string(BookmarkString.encode(device)), "seq": 4, "at": 5,
      "ops": [[
        "k": .string(identity), "h": .string(BookmarkString.encode(stamp)),
        "v": ["o": .string(BookmarkString.encode(origin)), "u": .string(BookmarkString.encode(username)), "p": .string(BookmarkString.encode(password))],
      ], [
        "k": .string(shadowIdentity), "h": .string(BookmarkString.encode(stamp)),
        "v": ["o": .string(BookmarkString.encode(origin)), "u": .string(BookmarkString.encode(username)), "p": "shadow-fixture-password"],
      ]],
    ]
    let metadata: JSONObject = [
      "v": 1, "deviceId": .string(BookmarkString.encode(device)), "profiles": ["default": ["syncId": "profile", "enabled": true]],
    ]
    let state: JSONValue = ["app": ScopeState().json, scope: ScopeState().json]
    let journal: JSONValue = ["journal": [scope: [oldBatch]]]
    let protectedState = try LocalDocuments.seal(state.bookmarkText(), .state, keys: keys).base64EncodedString()
    let protectedJournal = try keys.seal(Data(journal.bookmarkText().utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: nil)).base64EncodedString()
    let digest = PasswordText.ledgerDigest(origin: origin, username: username, last: password)
    let legacyLedger: JSONValue = [
      "v": 1, "profiles": [engineWire: ["L": 1, "t": 2, "keys": [identity: ["h": .null, "m": 0, "d": [.string(BookmarkString.encode(digest))]]]]],
    ]
    let read = DocumentRead.contents(legacyLedger.bookmarkText())
    func load(journalKeys: SyncKeys) throws -> LegacySyncRecovery {
      try LegacySyncRecovery.load(document: metadata, deltas: [], batches: [], sealedPasswords: true, now: now) { name, kind, part in
        let isState = name == LegacySyncRecovery.stateName
        return LegacySyncLocalRead(.contents(isState ? protectedState : protectedJournal), kind: kind, part: part, sealedPasswords: true, keys: isState ? keys : journalKeys)
      }
    }

    let blocked = try load(journalKeys: wrongKeys)
    #expect(blocked.journalRefused && blocked.recordsKnown && blocked.removals.isEmpty)
    var admission = LegacyLedgerAdmission()
    let held = admission.prepare(read, recovery: blocked, generation: 1, keys: keys) == nil
    #expect(held)
    #expect(!admission.migrationTried)

    let recovered = try load(journalKeys: keys)
    #expect(!recovered.journalRefused && recovered.recordsKnown)
    let replay = recovered.document["scopes"]?[scope]
    let originalStamp = replay?["records"]?[identity]?["h"] == oldBatch["ops"]?.array?.first?["h"]
    #expect(originalStamp)
    let sequence = replay?["seq"]?.number
    #expect(sequence == 4)
    let matchingBatches = replay?["journal"] == recovered.legacyJournal[scope] && replay?["journal"]?.array?.count == 1
    #expect(matchingBatches)
    let attempt = admission.prepare(read, recovery: recovered, generation: 1, keys: keys)
    guard let attempt else { Issue.record("recovered migration was not admitted"); return }
    #expect(admission.migrationTried)
    let owner = LedgerOwner(read: read, fence: recovered.ledgerFence(generation: 1))
    let unreadable = try await attempt.commit(
      engineProfile: { _ in engine }, readLogins: { _ in nil }, activeFence: owner.activeFence, compareAndWrite: owner.replace
    )
    #expect(!unreadable && owner.writes == 0)
    owner.read = .missing
    let replaced = try await attempt.commit(
      engineProfile: { _ in engine }, readLogins: { _ in [:] }, activeFence: owner.activeFence, compareAndWrite: owner.replace
    )
    #expect(!replaced && owner.writes == 0)
    owner.read = read
    do {
      let cancelled = Task {
        try await attempt.commit(
          engineProfile: { _ in engine },
          readLogins: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return [:]
          },
          activeFence: owner.activeFence, compareAndWrite: owner.replace
        )
      }
      _ = try await cancelled.value
      Issue.record("cancelled migration returned successfully")
    } catch is CancellationError {}
    #expect(owner.writes == 0)

    let originalFence = owner.fence
    let sameRecords = try load(journalKeys: keys)
    for (index, replacement) in [blocked.ledgerFence(generation: 1), sameRecords.ledgerFence(generation: 1),
      recovered.ledgerFence(generation: 2), nil].enumerated()
    {
      owner.fence = replacement
      let substituted = try await attempt.commit(
        engineProfile: { _ in engine }, readLogins: { _ in
          Issue.record("a stale ticket read logins in case \(index)")
          return [:]
        }, activeFence: owner.activeFence, compareAndWrite: owner.replace
      )
      #expect(!substituted && owner.writes == 0, "stale ticket at entry in case \(index)")

      owner.fence = originalFence
      let interrupted = try await attempt.commit(
        engineProfile: { _ in engine }, readLogins: { _ in
          await Task.yield()
          owner.fence = replacement
          return [:]
        }, activeFence: owner.activeFence, compareAndWrite: { _ in
          Issue.record("stale ticket reached the durable owner in case \(index)")
          return false
        }
      )
      #expect(!interrupted && owner.writes == 0, "stale ticket after login await in case \(index)")

      owner.fence = originalFence
      let lostCommit = try await attempt.commit(
        engineProfile: { _ in engine }, readLogins: { _ in [:] },
        activeFence: owner.activeFence, compareAndWrite: {
          owner.fence = replacement
          return owner.replace($0)
        }
      )
      #expect(!lostCommit && owner.writes == 0, "stale ticket at durable commit in case \(index)")
    }
    owner.fence = originalFence
    let competingWrite = try await attempt.commit(
      engineProfile: { _ in engine }, readLogins: { _ in [:] }, activeFence: owner.activeFence, compareAndWrite: {
        owner.read = .missing
        return owner.replace($0)
      }
    )
    #expect(!competingWrite && owner.writes == 0)
    owner.read = read
    let wrote = try await attempt.commit(
      engineProfile: { _ in engine }, readLogins: { requested in
        let matched = requested.jsEquals(engine)
        #expect(matched)
        return [:]
      }, activeFence: owner.activeFence, compareAndWrite: owner.replace
    )
    #expect(wrote)
    guard case .contents(let committed) = owner.read else { Issue.record("ledger commit missing"); return }
    let parsed = try? JSONValue.parseBookmark(committed)
    let sealed = try keys.sealPassword(password, origin: origin, username: username)
    let next = PasswordText.ledgerDigest(origin: origin, username: username, last: sealed)
    let matches = parsed?["v"] == 2 && parsed?["profiles"]?[engineWire]?["keys"]?[identity]?["d"] == [JSONValue.string(BookmarkString.encode(next))]
    #expect(matches, "migration validates against the replayed record")
    let alreadyMigrated = admission.prepare(.contents(committed), recovery: recovered, generation: 1, keys: keys) == nil
    #expect(alreadyMigrated)
  }

  @Test func stateAndJournalPartsUseTheirOriginalAuthenticationBindings() throws {
    let keys = SyncKeys(entropy: Data(repeating: 3, count: 32))
    let body: JSONValue = ["p:fixture": ScopeState().json]
    let part = "d.device.3.aaaa.2"
    let old = try keys.seal(Data(body.bookmarkText().utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: part))
    let current = try LocalDocuments.seal(body.bookmarkText(), .state, part: part, keys: keys)
    for (index, file) in [old, current].enumerated() {
      let read = DocumentRead.contents(file.base64EncodedString())
      let opened = LegacySyncLocalRead(read, kind: .state, part: part, sealedPasswords: true, keys: keys) == .opened(body)
      let legacyOnly = LegacySyncLocalRead(read, kind: .state, part: part, sealedPasswords: false, keys: keys)
      let expected = index == 0 ? legacyOnly == .opened(body) : legacyOnly == .refused
      let wrongPart = LegacySyncLocalRead(read, kind: .state, part: "d.device.3.aaaa.3", sealedPasswords: true, keys: keys) == .refused
      #expect(opened && expected && wrongPart, "state binding cohort \(index)")
    }

    let journal: JSONValue = ["journal": [:]]
    let batchPart = "b.p:fixture.4"
    let batch = try LocalDocuments.seal(journal.bookmarkText(), .journal, part: batchPart, keys: keys)
    let read = DocumentRead.contents(batch.base64EncodedString())
    let opened = LegacySyncLocalRead(read, kind: .journal, part: batchPart, sealedPasswords: true, keys: keys) == .opened(journal)
    let wrongKind = LegacySyncLocalRead(read, kind: .state, part: batchPart, sealedPasswords: true, keys: keys) == .refused
    let wrongPart = LegacySyncLocalRead(read, kind: .journal, part: "b.p:fixture.5", sealedPasswords: true, keys: keys) == .refused
    #expect(opened && wrongKind && wrongPart)

    let replacementPart = "b.p:\u{FFFD}.4"
    let unpairedPart = BookmarkString.encode(units: Array("b.p:".utf16) + [0xD800] + Array(".4".utf16))
    let replacementBatch = try LocalDocuments.seal(journal.bookmarkText(), .journal, part: replacementPart, keys: keys)
    let replacementRead = DocumentRead.contents(replacementBatch.base64EncodedString())
    let replacementOpened = LegacySyncLocalRead(replacementRead, kind: .journal, part: BookmarkString.encode(replacementPart), sealedPasswords: true, keys: keys) == .opened(journal)
    let unpairedRefused = LegacySyncLocalRead(replacementRead, kind: .journal, part: unpairedPart, sealedPasswords: true, keys: keys) == .refused
    #expect(replacementOpened && unpairedRefused)
  }

  @Test func malformedJSONCannotAdmitMetadataStateJournalOrLedger() throws {
    let keys = SyncKeys(entropy: Data(repeating: 4, count: 32))
    let delta = "sync-state-d-device-5-ab-1.nns"
    let batch = "sync-journal-b-006100700070-1.nns"
    let malformed = [
      "01", "-01", "+1", ".1", "-.1", "1.", "1.e1", "1e", "1e+", "1e--1", "0x1", "Infinity", "NaN",
      "\"\u{0}\"", "\"before\\nafter\u{1}\"", "[1,]", "{\"k\":1,}", "true false",
    ]
    for (index, number) in malformed.enumerated() {
      let badDocument = "{\"v\": 1, \"extra\": \(number)}"
      let metadataRefused = LegacySyncMetadata(.contents(badDocument)) == .refused
      #expect(metadataRefused, "metadata syntax case \(index)")
      let ledger = DocumentRead.contents("{\"v\": 1, \"profiles\": {}, \"extra\": \(number)}")
      let ledgerRefused = LegacyLedgerAdmission().pause(for: ledger) == .unreadable
      #expect(ledgerRefused, "ledger syntax case \(index)")
      for protected in [false, true] {
        let recovery = try LegacySyncRecovery.load(
          document: ["v": 1, "deviceId": "device"], deltas: [delta], batches: [batch],
          sealedPasswords: protected, now: now
        ) { _, kind, part in
          let file: Data
          if protected {
            let wrapped: JSONValue = ["sealedPasswords": 1, "body": .string(BookmarkString.encode(badDocument))]
            file = try keys.seal(Data(wrapped.bookmarkText().utf8), scopeTag: "local", fileId: kind.fileId(part: part))
          } else {
            file = try keys.seal(Data(badDocument.utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: part))
          }
          return LegacySyncLocalRead(.contents(file.base64EncodedString()), kind: kind, part: part, sealedPasswords: protected, keys: keys)
        }
        #expect(!recovery.recordsKnown && recovery.journalRefused && recovery.removals.isEmpty, "sealed recovery syntax case \(index)")
      }
    }
  }

  @Test func strictMetadataKeepsJSONNumbersAndUTF16CodeUnits() {
    let nested = String(repeating: "[", count: 640) + "0" + String(repeating: "]", count: 640)
    let text = #"{"v":1E+0,"marker":"\ud800","values":[-0,0.5,-2e-12,1e400,1e-400],"nested":"# + nested + "}"
    guard case .admitted(let metadata) = LegacySyncMetadata(.contents(text)), let values = metadata["values"]?.array else {
      Issue.record("valid JSON was refused")
      return
    }
    let exactUnits = metadata["marker"]?.string.map(BookmarkString.units) == [0xD800]
    let valuesMatch = values.count == 5 && values[0].number?.sign == .minus && values[1] == .number(0.5)
      && values[2] == .number(-2e-12) && values[3].number == .infinity && values[4] == 0
    #expect(exactUnits && valuesMatch)
  }

  @Test func malformedAuthenticatedEnvelopeIsNotOpened() throws {
    let keys = SyncKeys(entropy: Data(repeating: 5, count: 32))
    let plain = #"{"sealedPasswords":1,"body":"{}","extra":01}"#
    let sealed = try keys.seal(Data(plain.utf8), scopeTag: "local", fileId: LocalDocuments.Kind.state.fileId)
    let result = LegacySyncLocalRead(.contents(sealed.base64EncodedString()), kind: .state, sealedPasswords: true, keys: keys)
    let refused = result == .malformed
    #expect(refused)
  }

  @Test func unavailableReadsKeepTheEvidenceForRecovery() throws {
    let meta = LegacySyncMetadata(.failure("I/O refused"))
    #expect(meta == .refused)
    let delta = "sync-state-d-device-5-ab-1.nns"
    let batch = "sync-journal-b-006100700070-1.nns"
    let result = try LegacySyncRecovery.load(
      document: ["v": 1, "deviceId": "device"], deltas: [delta], batches: [batch],
      sealedPasswords: false, now: now
    ) { _, _, _ in .unavailable }
    let held = result.stateRead == .unavailable && result.legacyJournalRead == .unavailable
    #expect(held)
    #expect(!result.recordsKnown && result.journalRefused && result.removals.isEmpty)
  }

  private func readFixture() throws -> JSONValue {
    let file = Cases.folder.appending(path: "legacySync.json")
    return try JSONValue.parseBookmark(Data(contentsOf: file))
  }

  private func compare(_ actual: JSONValue, _ expected: JSONValue?, _ field: String, _ index: Int) {
    if actual != expected { Issue.record("\(field) differs in fixture case \(index)") }
  }
}

private final class LedgerOwner: Sendable {
  private struct State {
    var read: DocumentRead
    var fence: LegacyLedgerAdmission.Fence?
    var writes = 0
  }
  private let state: Mutex<State>

  var read: DocumentRead {
    get { state.withLock { $0.read } }
    set { state.withLock { $0.read = newValue } }
  }

  var fence: LegacyLedgerAdmission.Fence? {
    get { state.withLock { $0.fence } }
    set { state.withLock { $0.fence = newValue } }
  }

  var writes: Int { state.withLock { $0.writes } }

  init(read: DocumentRead, fence: LegacyLedgerAdmission.Fence) {
    state = Mutex(State(read: read, fence: fence))
  }

  func activeFence() -> LegacyLedgerAdmission.Fence? { fence }

  func replace(_ replacement: LegacyLedgerAdmission.LedgerReplacement) -> Bool {
    state.withLock { current in
      guard replacement.canReplace(current.read, at: current.fence) else { return false }
      current.read = .contents(replacement.text)
      current.writes += 1
      return true
    }
  }
}
