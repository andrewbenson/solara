import Foundation
import SolaraModel
import SolaraSync
import Synchronization
import Testing

final class LedgerGate: Sendable {
  let reached = AsyncStream<Void>.makeStream()
  let opened = AsyncStream<Void>.makeStream()

  func pass() async {
    reached.continuation.yield()
    for await _ in opened.stream { return }
  }

  func waitReached() async {
    for await _ in reached.stream { return }
  }

  func open() {
    opened.continuation.yield()
    opened.continuation.finish()
  }
}

struct LedgerHostState: Sendable {
  var logins = OrderedDict<String, LocalLogin>()
  var mark: String? = nil
  var doc: String? = nil
  var unopened = OrderedSet<String>()
  var failRead = false
  var failCheck = false
  var failWrite = false
  var conflict = false
  var failReplacement = false
  var throwReplacement = false
  var uncertainReplacement = false
  var calls: [String] = []
  var gates: [String: LedgerGate] = [:]
}

final class LedgerTestHost: LedgerPasswordsHost {
  let state = Mutex(LedgerHostState())

  static func key(_ o: String, _ u: String) -> String { "pw:\(o)\n\(u)" }

  func gate(_ name: String) -> LedgerGate {
    let gate = LedgerGate()
    state.withLock { $0.gates[name] = gate }
    return gate
  }

  func count(_ name: String) -> Int { state.withLock { $0.calls.filter { $0 == name }.count } }

  func passGate(_ name: String) async {
    let gate = state.withLock { s -> LedgerGate? in
      s.calls.append(name)
      let n = s.calls.filter { $0 == name }.count
      return s.gates.removeValue(forKey: "\(name)#\(n)") ?? s.gates.removeValue(forKey: name)
    }
    await gate?.pass()
  }

  var ledger: JSONValue? { state.withLock { $0.doc }.flatMap { try? JSONValue.parse($0) } }

  func engineProfile(_ profileId: String) -> String { profileId }

  func readMarked(_ engineProfile: String) async throws -> JSONValue? {
    await passGate("readMarked")
    return state.withLock { s in
      if s.failRead { return nil }
      let logins = s.logins.values.map { l -> JSONValue in
        ["origin": .string(l.value.o), "username": .string(l.value.u), "s": .string(l.value.s), "modified": .number(l.modified), "created": .number(l.modified)]
      }
      return ["logins": .array(logins), "mark": s.mark.map(JSONValue.string) ?? .null]
    }
  }

  func checkSealed(_ values: [LedgerValue]) async throws -> [JSONValue] {
    await passGate("checkSealed")
    return try state.withLock { s in
      if s.failCheck { throw SyncError(description: "check failed") }
      return values.map { .bool(!s.unopened.contains(Self.key($0.o, $0.u))) }
    }
  }

  func saveSealed(_ engineProfile: String, _ value: LedgerValue, replacing previous: LedgerValue?) async throws -> Bool {
    await passGate("saveSealed")
    let key = Self.key(value.o, value.u)
    try Task.checkCancellation()
    return try state.withLock { s in
      if let previous {
        if s.throwReplacement { throw SyncError(description: "replacement failed") }
        if s.conflict { throw PasswordReplacementError.differentSavedValues }
        guard !s.failReplacement, s.logins[key]?.value == previous else {
          s.calls.append("replacementRefused")
          return false
        }
      }
      s.logins[key] = LocalLogin(value: value, modified: 2_000)
      if previous != nil && s.uncertainReplacement { throw PasswordReplacementError.uncertain }
      return true
    }
  }

  func deletePassword(_ engineProfile: String, _ origin: String, _ username: String) async throws -> Bool {
    await passGate("deletePassword")
    state.withLock { $0.logins[Self.key(origin, username)] = nil }
    return true
  }

  func writeMark(_ engineProfile: String, _ value: String) async throws {
    await passGate("writeMark")
    state.withLock { $0.mark = value }
  }

  func readLedgerDocument() -> DocumentRead { state.withLock { $0.doc.map(DocumentRead.contents) ?? .missing } }

  func writeLedgerDocument(_ contents: String, replacing expected: DocumentRead) -> Bool {
    state.withLock {
      guard !$0.failWrite, ($0.doc.map(DocumentRead.contents) ?? .missing) == expected else { return false }
      $0.calls.append("writeLedgerDocument")
      $0.doc = contents
      return true
    }
  }

  func sleep(_ ms: Double) async { await passGate("sleep") }
}

let ledgerSite = "https://site.example"
let ledgerT: Double = 1_000
let ledgerH = "00000000a0000device"

func ledgerUsers(_ n: Int) -> [String] { (0..<n).map { "user\($0)" } }

func ledgerValue(_ u: String, _ s: String = "p") -> LedgerValue { LedgerValue(o: ledgerSite, u: u, s: "\(s)-\(u)") }

func ledgerContext(records: [String: LedgerValue] = [:]) -> ExtractContext {
  ExtractContext(
    base: { _ in nil }, queued: { _ in false }, now: ledgerT, known: { records[$0] != nil }, remote: { records[$0]?.json },
    stamp: { records[$0] == nil ? nil : ledgerH }, downloading: { false })
}

func heldWorld(held: [String]) -> (LedgerTestHost, LedgerPasswordsAdapter, [String: LedgerValue]) {
  let host = LedgerTestHost()
  var records: [String: LedgerValue] = [:]
  var keys = JSONObject()
  for u in ledgerUsers(8) {
    let key = LedgerTestHost.key(ledgerSite, u)
    records[key] = ledgerValue(u)
    keys[key] = ["d": [.string(digestOf(ledgerValue(u)))], "h": .string(ledgerH), "m": .number(500)]
  }
  host.state.withLock { s in
    s.logins[LedgerTestHost.key(ledgerSite, "user7")] = LocalLogin(value: ledgerValue("user7"), modified: 500)
    s.mark = formatMark(Mark(L: 1, t: ledgerT))
    let stored: JSONValue = [
      "v": 1, "L": 1, "t": .number(ledgerT), "keys": .object(keys), "scope": "s", "held": JSONValue(held), "gated": .object(JSONObject()),
    ]
    s.doc = JSONValue.object(["v": 2, "profiles": ["A": stored]]).text()
  }
  var memory = LedgerPasswordsMemory()
  for key in held {
    memory.held.insert(JSKey(key))
    memory.heldDigests[JSKey(key)] = ""
  }
  let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { ledgerT }, memory: memory)
  return (host, adapter, records)
}

let sevenGone = ledgerUsers(7).map { LedgerTestHost.key(ledgerSite, $0) }

@Suite struct LedgerPasswordsAdapterTests {
  @Test(arguments: [false, true])
  func pendingDeletionAcrossRestartYieldsToANewerLoginOrExpires(changed: Bool) async throws {
    let (host, _, records) = heldWorld(held: [])
    let key = sevenGone[0]
    host.state.withLock { state in
      for other in sevenGone.dropFirst() {
        state.logins[other] = LocalLogin(value: records[other]!, modified: 500)
      }
    }
    func read(_ time: Double, _ newer: Bool) async throws -> Extraction {
      let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { time })
      let context = ExtractContext(base: { _ in nil }, queued: { _ in false }, now: time, known: { records[$0] != nil },
        remote: { newer && $0 == key ? ledgerValue("user0", "new").json : records[$0]?.json },
        stamp: { newer && $0 == key ? "0000000rs.0000.peer" : ledgerH }, downloading: { true })
      let result = try await adapter.extract(context)
      return try #require(result)
    }
    let first = try await read(ledgerT, false)
    #expect(first.remove.isEmpty)
    #expect(host.ledger?["profiles"]?["A"]?["gated"]?[key]?.number == ledgerT)
    let waiting = try await read(ledgerT + downloadHoldMs - 1, false)
    #expect(waiting.remove.isEmpty)
    let last = try await read(ledgerT + downloadHoldMs, changed)
    #expect(last.remove == (changed ? [] : [key]))
    #expect(last.reapply.contains(key) == changed)
    if changed {
      #expect(host.ledger?["profiles"]?["A"]?["gated"]?[key] == nil)
    }
  }

  @Test func interruptedPasswordRebuildNeverTurnsMissingLoginsIntoDeletes() async throws {
    let (host, _, records) = heldWorld(held: [])
    host.state.withLock { $0.mark = nil }
    for attempt in 0..<3 {
      let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { ledgerT })
      let result = try await adapter.extract(ledgerContext(records: records))
      let extraction = try #require(result)
      #expect(extraction.remove.isEmpty)
      if attempt == 0 { #expect(Set(extraction.reapply) == Set(sevenGone)) }
      #expect(adapter.held() == 0)
    }
  }

  @Test func restoringLoginDataDoesNotReleaseHeldDeletions() async throws {
    let (host, _, records) = heldWorld(held: sevenGone)
    host.state.withLock { $0.mark = nil }
    let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { ledgerT })
    let result = try await adapter.extract(ledgerContext(records: records))
    let extraction = try #require(result)
    #expect(adapter.held() == sevenGone.count)
    #expect(extraction.remove.isEmpty && extraction.reapply.isEmpty)
  }

  @Test(arguments: [false, true])
  func rolledBackPasswordDoesNotDisplaceANewerFolderValue(olderBase: Bool) async throws {
    let (host, adapter, records) = heldWorld(held: [])
    let key = sevenGone[0]
    let newer = ledgerValue("user0", "new")
    host.state.withLock { state in
      for other in sevenGone {
        state.logins[other] = LocalLogin(value: records[other]!, modified: 500)
      }
      state.mark = formatMark(Mark(L: 2, t: 2_000))
    }
    let context = ExtractContext(base: { _ in olderBase ? ledgerValue("user0", "old").json : nil },
      queued: { _ in false }, now: ledgerT, known: { records[$0] != nil },
      remote: { $0 == key ? newer.json : records[$0]?.json }, stamp: { _ in ledgerH }, unapplied: { $0 == key })
    let result = try await adapter.extract(context)
    let extraction = try #require(result)
    #expect(extraction.values.isEmpty && extraction.reapply.contains(key))
    let written = try await adapter.applyKeys([(key, newer.json)], [key], context.base,
      ApplyRecords(known: { _ in true }, now: ledgerT, horizon: 0, joined: true))
    #expect(written == .written([key]))
    let matches = host.state.withLock { $0.logins[key]?.value.s == newer.s }
    #expect(matches)
  }

  @Test func changingFoldersRejudgesAnUnchangedLoginWithTheSameProfileID() async throws {
    let (host, _, _) = heldWorld(held: [])
    let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "new" }, now: { ledgerT })
    let result = try await adapter.extract(ledgerContext())
    let extraction = try #require(result)
    #expect(extraction.values.map(\.key) == [LedgerTestHost.key(ledgerSite, "user7")])
    #expect(extraction.remove.isEmpty)
  }

  @Test(arguments: [false, true])
  func upgradeDeletesOnlyAnAgreedLoginThatWasActuallyApplied(unapplied: Bool) async throws {
    let host = LedgerTestHost()
    let key = LedgerTestHost.key(ledgerSite, "gone")
    let other = LedgerTestHost.key(ledgerSite, "other")
    let value = ledgerValue("gone").json
    host.state.withLock { $0.logins[other] = LocalLogin(value: ledgerValue("other"), modified: 500) }
    let context = ExtractContext(base: { $0 == key ? value : nil }, queued: { _ in false }, now: ledgerT,
      known: { $0 == key }, remote: { $0 == key ? value : nil }, stamp: { $0 == key ? ledgerH : nil },
      downloading: { false }, agreedKeys: { [key] }, unapplied: { $0 == key && unapplied })
    let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { ledgerT })
    let first = try await adapter.extract(context)
    #expect(first?.reapply.contains(key) == unapplied)
    let second = try await adapter.extract(context)
    #expect(second?.remove.contains(key) == !unapplied)
  }

  @Test func heldDeletionsStayHeldWhenTheLedgerGrows() async throws {
    let (host, adapter, records) = heldWorld(held: sevenGone)
    let additions = (8..<16).map { ledgerValue("user\($0)") }
    let pairs = additions.map { (LedgerTestHost.key($0.o, $0.u), $0.json) }
    let keys = pairs.map { $0.0 }
    let written = try await adapter.applyKeys(pairs, keys, { _ in nil },
      ApplyRecords(known: { _ in true }, now: ledgerT, horizon: 0, joined: true))
    #expect(written == .written(keys))
    let restart = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { ledgerT })
    let result = try await restart.extract(ledgerContext(records: records))
    let extraction = try #require(result)
    #expect(extraction.remove.isEmpty)
    #expect(restart.held() == sevenGone.count)
  }

  @Test func resavedLoginIsStampedAfterAFutureTombstone() async throws {
    let (host, adapter, _) = heldWorld(held: [])
    let key = LedgerTestHost.key(ledgerSite, "again")
    host.state.withLock { $0.logins[key] = LocalLogin(value: ledgerValue("again"), modified: ledgerT) }
    let future = "00000cvro.0000.peer"
    let context = ExtractContext(base: { _ in nil }, queued: { _ in false }, now: ledgerT, known: { $0 == key },
      remote: { _ in nil }, stamp: { $0 == key ? future : nil }, downloading: { false })
    let result = try await adapter.extract(context)
    let extraction = try #require(result)
    #expect(extraction.values.contains { $0.key == key })
    #expect(extraction.stamp?(key)?.after == future)
  }

  @Test(arguments: [false, true]) func failedReplacementDoesNotWithholdAnotherLoginsReceipt(conflict: Bool) async throws {
    let (host, adapter, _) = heldWorld(held: [])
    let refused = LedgerTestHost.key(ledgerSite, "user7")
    let accepted = LedgerTestHost.key(ledgerSite, "new")
    host.state.withLock { $0.failReplacement = true; $0.conflict = conflict }
    let result = try await adapter.applyKeys(
      [(refused, ledgerValue("user7", "replacement").json), (accepted, ledgerValue("new").json)],
      [refused, accepted], { _ in nil }, ApplyRecords(known: { _ in true }, now: ledgerT, horizon: 0, joined: true))
    #expect(adapter.conflictSites == (conflict ? ["site.example"] : []))
    #expect(result == .written([accepted]))
    #expect(host.ledger?["profiles"]?["A"]?["keys"]?[accepted] != nil)
    host.state.withLock { $0.failRead = true }
    let failed = try await adapter.applyKeys([], [refused], { _ in nil },
      ApplyRecords(known: { _ in true }, now: ledgerT, horizon: 0, joined: true))
    #expect(failed == .failed)
    #expect(adapter.conflictSites.isEmpty)
    #expect(host.count("restoreLogin") == 0)
  }

  @Test func refusedReplacementKeepsTheExistingLoginAndIsNotAcknowledged() async throws {
    let (host, adapter, _) = heldWorld(held: [])
    let key = LedgerTestHost.key(ledgerSite, "user7")
    let before = host.state.withLock { $0.logins[key] }
    host.state.withLock { $0.failReplacement = true }

    let outcome = try await adapter.applyKeys(
      [(key, ledgerValue("user7", "replacement").json)], [key], { _ in nil },
      ApplyRecords(known: { _ in true }, now: ledgerT, horizon: 0, joined: true))

    #expect(outcome == .written([]))
    #expect(host.count("saveSealed") == 1)
    #expect(host.count("deletePassword") == 0)
    #expect(host.count("replacementRefused") == 1)
    #expect(host.count("restoreLogin") == 0)
    #expect(host.state.withLock { $0.logins[key] } == before)
  }

  @Test func refusedLedgerWriteDoesNotPublishClaims() async throws {
    let host = LedgerTestHost()
    host.state.withLock { state in
      state.logins[LedgerTestHost.key(ledgerSite, "user0")] = LocalLogin(value: ledgerValue("user0"), modified: 500)
      state.failWrite = true
    }
    let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { ledgerT })
    let refused = try await adapter.extract(ledgerContext()) == nil
    #expect(refused)
    #expect(host.count("writeMark") == 1)
    #expect(host.ledger == nil)
  }

  @Test func secondExtractWhileTheFirstIsParkedReturnsNil() async throws {
    let host = LedgerTestHost()
    let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { ledgerT })
    let gate = host.gate("readMarked")
    let first = Task { try await adapter.extract(ledgerContext()) != nil }
    await gate.waitReached()
    let second = try await adapter.extract(ledgerContext())
    let refusedOverlap = second == nil
    #expect(refusedOverlap)
    #expect(host.count("readMarked") == 1)
    gate.open()
    #expect(try await first.value)
  }

  @Test func aThrowFromCheckSealedDoesNotLeaveExtractLocked() async throws {
    let host = LedgerTestHost()
    host.state.withLock { $0.logins[LedgerTestHost.key(ledgerSite, "user0")] = LocalLogin(value: ledgerValue("user0"), modified: 500) }
    let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { ledgerT })
    host.state.withLock { $0.failCheck = true }
    await #expect(throws: SyncError.self) { try await adapter.extract(ledgerContext()) }
    host.state.withLock { $0.failCheck = false }
    let extracted = try await adapter.extract(ledgerContext()) != nil
    #expect(extracted)
    #expect(host.count("readMarked") == 2)
  }

  @Test func aLedgerThatWouldNotReadBackIsNotWritten() async throws {
    let host = LedgerTestHost()
    let key = LedgerTestHost.key(ledgerSite, "user0")
    host.state.withLock { $0.logins[key] = LocalLogin(value: ledgerValue("user0"), modified: .nan) }
    let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { ledgerT })
    let refused = try await adapter.extract(ledgerContext(records: [key: ledgerValue("user0")])) == nil
    let ledgerMissing = host.state.withLock { $0.doc == nil }
    #expect(refused && ledgerMissing)
  }

  @Test func aLiveFractionalClockStillWritesAnAdmissibleMark() async throws {
    let host = LedgerTestHost()
    let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { 2_000.75 })
    _ = try await adapter.extract(ledgerContext())
    let mark = host.state.withLock { $0.mark }
    #expect(parseMark(mark)?.t == 2_000)
    #expect(host.ledger?["profiles"]?["A"]?["t"]?.number == 2_000)
  }

  @Test func aSettingsChoiceNeedsTheSameHeldSetAndADurableLedgerWrite() {
    let (host, adapter, _) = heldWorld(held: sevenGone)
    let presented = adapter.memory
    var stale = presented
    stale.held = OrderedSet()
    #expect(!adapter.resolveHeld(.confirm, matching: stale))
    #expect(adapter.held() == sevenGone.count)

    host.state.withLock { $0.failWrite = true }
    #expect(!adapter.resolveHeld(.confirm, matching: presented))
    #expect(adapter.held() == sevenGone.count)
    #expect(adapter.memory.confirmed.isEmpty)

    host.state.withLock { $0.failWrite = false }
    #expect(adapter.resolveHeld(.confirm, matching: presented))
    #expect(adapter.held() == 0)
    #expect(adapter.memory.confirmed.count == sevenGone.count)
  }

  @Test(arguments: [HeldChoice.confirm, .restore])
  func aChoiceMadeWhileALedgerWriteWaitsOnTheMarkIsNotUndone(_ choice: HeldChoice) async throws {
    let (host, adapter, _) = heldWorld(held: sevenGone)
    #expect(adapter.held() == 7)
    let changed = LedgerTestHost.key(ledgerSite, "user7")
    let gate = host.gate("writeMark")
    let applying = Task { try await adapter.applyKeys([(changed, ledgerValue("user7", "changed").json)], [changed], { _ in nil }, ApplyRecords(known: { _ in true }, now: ledgerT, horizon: 0, joined: true)) }
    await gate.waitReached()
    adapter.resolveHeld(choice)
    let heldClearedBeforeWrite = host.ledger?["profiles"]?["A"]?["held"] == JSONValue([String]())
    #expect(heldClearedBeforeWrite)
    gate.open()
    let expectedWrite = try await applying.value == .written([changed])
    let ledgerAdvanced = (host.ledger?["profiles"]?["A"]?["L"]?.number ?? 0) > 1
    let heldClearedAfterWrite = host.ledger?["profiles"]?["A"]?["held"] == JSONValue([String]())
    #expect(expectedWrite && ledgerAdvanced && heldClearedAfterWrite)
    #expect(adapter.held() == 0)
    if choice == .confirm {
      let keysMatch = adapter.memory.confirmed == OrderedSet(sevenGone.map(JSKey.init))
      #expect(keysMatch)
    } else {
      let keysMatch = adapter.memory.restoring.keys == sevenGone.map(JSKey.init)
      #expect(keysMatch)
    }
  }

  @Test(arguments: [HeldChoice?.none, .confirm, .restore])
  func aChoiceMadeWhileExtractWaitsOnTheRecordCheckSurvives(_ choice: HeldChoice?) async throws {
    let (host, adapter, records) = heldWorld(held: sevenGone)
    let gate = host.gate("checkSealed#2")
    let extracting = Task {
      let extraction = try await adapter.extract(ledgerContext(records: records))
      return (extraction?.remove ?? [], extraction?.reapply ?? [])
    }
    await gate.waitReached()
    if let choice { adapter.resolveHeld(choice) }
    gate.open()
    let (remove, reapply) = try await extracting.value
    switch choice {
    case nil:
      #expect(adapter.held() == 7)
      #expect(remove.isEmpty)
    case .confirm:
      #expect(adapter.held() == 0)
      let removalsMatch = remove == sevenGone
      #expect(removalsMatch)
    case .restore:
      #expect(adapter.held() == 0)
      #expect(remove.isEmpty)
      let reapplicationsMatch = OrderedSet(reapply) == OrderedSet(sevenGone)
      #expect(reapplicationsMatch)
    }
  }
}
