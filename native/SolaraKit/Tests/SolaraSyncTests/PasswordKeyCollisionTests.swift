import Foundation
import SolaraModel
@testable import SolaraSync
import Testing

final class CollisionHost: PasswordsHost, @unchecked Sendable {
  var logins: [(o: String, u: String, p: String)] = []
  var replacements = 0
  var sleeps = 0
  var uncertain = false
  var removeDuringReplacement = false
  var conflict = false
  var throwing = false
  var refusing = false
  var deletes = 0
  var saves = 0
  var saveResult: JSONValue = true
  func engineProfile(_ profileId: String) -> String { profileId }
  func readLogins(_ engineProfile: String) async throws -> JSONValue? {
    .array(logins.map { ["origin": .string($0.o), "username": .string($0.u), "password": .string($0.p), "created": .number(1)] })
  }
  func replacePassword(_ engine: String, _ origin: String, _ username: String, _ expected: String, _ replacement: String) async throws -> Bool {
    replacements += 1
    if uncertain { throw PasswordReplacementError.uncertain }
    if username == "middle" && refusing {
      if removeDuringReplacement { logins = [] }
      if conflict { throw PasswordReplacementError.differentSavedValues }
      if throwing { throw SyncError(description: "call failed") }
      return false
    }
    let rows = logins.indices.filter { logins[$0].o.jsEquals(origin) && logins[$0].u.jsEquals(username) }
    guard !rows.isEmpty, rows.allSatisfy({ logins[$0].p.jsEquals(expected) }), saveResult.truthy else { return false }
    for index in rows { logins[index].p = replacement }
    return true
  }
  func savePassword(_ engineProfile: String, _ origin: JSONValue?, _ username: JSONValue?, _ password: JSONValue?) async throws -> JSONValue? {
    saves += 1
    guard saveResult.truthy else { return saveResult }
    let o = origin?.string ?? "", u = username?.string ?? "", p = password?.string ?? ""
    logins.removeAll { $0.o == o && Array($0.u.utf16) == Array(u.utf16) }
    logins.append((o, u, p))
    return true
  }
  func deletePassword(_ engineProfile: String, _ origin: String, _ username: String) async throws -> JSONValue? {
    deletes += 1
    logins.removeAll { $0.o == origin && Array($0.u.utf16) == Array(username.utf16) }
    return true
  }
  func sleep(_ ms: Double) async { sleeps += 1 }
}

@Suite struct PasswordKeyCollisionTests {
  static let origin = "https://a.test"
  static let localKey = "pw:\(origin)\n\u{FFFD}"
  static let loneKey = BookmarkString.encode(units: Array("pw:\(origin)\n".utf16) + [0xD800])
  static func value(_ u: String, _ p: String) -> JSONValue { ["o": .string(origin), "u": .string(u), "p": .string(p)] }

  func run(changed: [String], saveResult: JSONValue = true, writtenOnly: Bool = true, _ setup: (ScopeState) -> Void) async -> (CollisionHost, [String], ScopeState) {
    let host = CollisionHost()
    host.saveResult = saveResult
    host.logins = [(Self.origin, "\u{FFFD}", "P1")]
    let adapter = NativeStringAdapter(PasswordsAdapter(host: host, profileId: "p", forced: { true }, now: { 1000 }), passwordField: "p")
    let state = ScopeState()
    state.bookmarkWire = true
    setup(state)
    let left = await applyAdapter(state, adapter, OrderedSet(changed), 1000, 1e12, writtenOnly, nil)
    return (host, left, state)
  }

  func agreedLocal(_ s: ScopeState) {
    s.records[Self.localKey] = SyncRecord(h: "1", v: Self.value("\u{FFFD}", "P1"), o: Origin("me", 1))
    s.base[Self.localKey] = BookmarkWire.canonical(Self.value("\u{FFFD}", "P1"), enabled: true)
  }

  func untouched(_ host: CollisionHost) -> Bool {
    host.replacements == 0 && host.deletes == 0 && host.saves == 0 && host.logins.count == 1 && host.logins[0].p == "P1"
  }

  @Test func conflictingRowsRetryTogetherWithoutEditingTheSibling() async throws {
    let host = CollisionHost()
    let sibling = "https://www.a.test"
    host.logins = [(Self.origin, "user", "other"), (sibling, "user", "old"), (Self.origin, "user", "old")]
    let adapter = PasswordsAdapter(host: host, profileId: "p", forced: { true }, now: { 50000 })
    let key = "pw:\(Self.origin)\nuser"
    let records = ApplyRecords(known: { _ in true }, now: 50000, horizon: 0, joined: true)
    func apply() async throws -> ApplyOutcome {
      try await adapter.applyKeys([(key, Self.value("user", "new"))], [key], { _ in Self.value("user", "old") }, records)
    }
    #expect(try await apply() == .written([]))
    #expect(host.logins.map(\.p) == ["other", "old", "old"])
    host.logins[0].p = "old"
    #expect(try await apply() == .written([key]))
    #expect(host.logins.map(\.p) == ["new", "old", "new"])
    #expect(host.replacements == 2 && host.saves == 0 && host.deletes == 0)
  }

  @Test func baseOnlyTombstone() async {
    let (host, left, state) = await run(changed: [Self.loneKey]) { s in
      s.base[Self.localKey] = BookmarkWire.canonical(Self.value("\u{FFFD}", "P1"), enabled: true)
      s.records[Self.loneKey] = SyncRecord(h: "1", v: .null, o: Origin("remote", 1))
    }
    let loginPreserved = untouched(host)
    #expect(loginPreserved)
    let heldAlias = left == [Self.loneKey]
    #expect(heldAlias)
    let basePresent = state.base[Self.localKey] != nil
    #expect(basePresent)
  }

  @Test func liveTombstone() async {
    let (host, left, _) = await run(changed: [Self.loneKey]) { s in
      agreedLocal(s)
      s.records[Self.loneKey] = SyncRecord(h: "2", v: .null, o: Origin("remote", 1))
    }
    let loginPreserved = untouched(host)
    #expect(loginPreserved)
    let heldAlias = left == [Self.loneKey]
    #expect(heldAlias)
  }

  @Test(arguments: [true, false], [JSONValue(true), JSONValue(false)])
  func liveOtherKey(writtenOnly: Bool, save: JSONValue) async {
    let lone = BookmarkString.encode(units: [0xD800])
    let (host, left, state) = await run(changed: [Self.loneKey], saveResult: save, writtenOnly: writtenOnly) { s in
      agreedLocal(s)
      s.records[Self.loneKey] = SyncRecord(h: "2", v: Self.value(lone, "P2"), o: Origin("remote", 1))
    }
    let loginPreserved = untouched(host)
    #expect(loginPreserved)
    let heldAlias = left == [Self.loneKey]
    #expect(heldAlias)
    let basePreserved = state.base[Self.localKey] == BookmarkWire.canonical(Self.value("\u{FFFD}", "P1"), enabled: true)
    #expect(basePreserved)
  }

  @Test(arguments: [true, false])
  func mixedBatch(writtenOnly: Bool) async {
    let lone = BookmarkString.encode(units: [0xD800])
    let (host, left, state) = await run(changed: [Self.localKey, Self.loneKey], writtenOnly: writtenOnly) { s in
      agreedLocal(s)
      s.records[Self.localKey] = SyncRecord(h: "3", v: Self.value("\u{FFFD}", "P3"), o: Origin("remote", 2))
      s.records[Self.loneKey] = SyncRecord(h: "2", v: Self.value(lone, "P2"), o: Origin("remote", 1))
    }
    let savedCorrectly = host.logins.count == 1 && host.logins[0].p == "P3"
    #expect(savedCorrectly)
    let heldAlias = left == [Self.loneKey]
    #expect(heldAlias)
    let baseUpdated = state.base[Self.localKey] == BookmarkWire.canonical(Self.value("\u{FFFD}", "P3"), enabled: true)
    #expect(baseUpdated)
  }

  @Test func admittedKeyWithLossyValueDoesNotTouchLocalLogin() async {
    let lone = BookmarkString.encode(units: [0xD800])
    let (host, left, state) = await run(changed: [Self.localKey]) { s in
      agreedLocal(s)
      s.records[Self.localKey] = SyncRecord(h: "2", v: Self.value(lone, "P2"), o: Origin("remote", 1))
    }
    #expect(untouched(host))
    let refused = left == [Self.localKey]
    #expect(refused)
    let baseUnchanged = state.base[Self.localKey] == BookmarkWire.canonical(Self.value("\u{FFFD}", "P1"), enabled: true)
    #expect(baseUnchanged)
  }

  @Test func aValueForADifferentLoginDoesNotReplaceEitherLogin() async {
    let (host, left, _) = await run(changed: [Self.localKey]) { s in
      agreedLocal(s)
      s.records[Self.localKey] = SyncRecord(h: "2", v: Self.value("different", "P2"), o: Origin("remote", 1))
    }
    #expect(untouched(host))
    let refused = left == [Self.localKey]
    #expect(refused)
  }

  @Test func removedDuringReplacementHasNoNotice() async throws {
    let host = CollisionHost()
    host.logins = [(Self.origin, "middle", "old")]
    host.refusing = true
    host.conflict = true
    host.removeDuringReplacement = true
    let adapter = PasswordsAdapter(host: host, profileId: "p", forced: { true }, now: { 50000 })
    let key = "pw:\(Self.origin)\nmiddle"
    let outcome = try await adapter.applyKeys([(key, Self.value("middle", "new"))], [key],
      { _ in Self.value("middle", "old") }, ApplyRecords(known: { _ in true }, now: 50000, horizon: 0, joined: true))
    #expect(outcome == .written([]))
    #expect(host.replacements == 1 && adapter.conflictSites.isEmpty)
  }

  @Test(arguments: [true, false], ["refused", "throwing", "conflict"])
  func refusedOrThrownReplacementLeavesOnlyThatKeyPending(legacy: Bool, reply: String) async throws {
    let host = CollisionHost()
    host.logins = [(Self.origin, "first", "old"), (Self.origin, "middle", "old"), (Self.origin, "last", "old")]
    let plain = PasswordsAdapter(host: host, profileId: "p", forced: { true }, now: { 50000 })
    let adapter = NativeStringAdapter(plain, passwordField: "p")
    let state = ScopeState()
    state.bookmarkWire = true
    let keys = host.logins.map { "pw:\($0.o)\n\($0.u)" }
    for (key, row) in zip(keys, host.logins) {
      state.base[key] = BookmarkWire.canonical(Self.value(row.u, row.p), enabled: true)
      state.records[key] = SyncRecord(h: "2", v: Self.value(row.u, "peer"), o: Origin("peer", 1))
    }
    let original = state.base[keys[1]]
    host.throwing = reply == "throwing"
    host.conflict = reply == "conflict"
    host.refusing = true
    let left = await applyAdapter(state, adapter, OrderedSet(keys), 50000, 1e12, true, nil, normalizeWritten: legacy)
    #expect(plain.conflictSites == (host.conflict ? ["a.test"] : []))
    #expect(left == [keys[1]])
    #expect(state.base[keys[1]] == original)
    #expect(host.logins.map(\.p) == ["peer", "old", "peer"])
    #expect(host.replacements == 3)
    #expect(host.saves == 0 && host.deletes == 0 && host.sleeps == 0)
    #expect(plain.memory.quietUntil == 0)
    host.logins[1].p = "edited"
    let next = PasswordsAdapter(host: host, profileId: "p", forced: { true }, now: { 65000 }, memory: plain.memory)
    let kept = await applyAdapter(state, NativeStringAdapter(next, passwordField: "p"), OrderedSet(left), 65000, 1e12, true, nil, normalizeWritten: legacy)
    #expect(kept == left)
    #expect(host.replacements == 3 && host.sleeps == 0)
    #expect(host.logins[1].p == "edited")
    host.logins.append((Self.origin, "upload", "local"))
    let read = try await next.extract(ledgerContext())
    #expect(read?.values.contains { $0.key == "pw:\(Self.origin)\nupload" } == true)
    host.logins[1].p = "old"
    host.refusing = false
    host.throwing = false
    let retry = await applyAdapter(state, adapter, OrderedSet(left), 65000, 1e12, true, nil, normalizeWritten: legacy)
    #expect(retry.isEmpty)
    #expect(plain.conflictSites.isEmpty)
    #expect(host.replacements == 4)
    #expect(host.logins[1].p == "peer")
  }
}

@Suite struct LatePasswordWriteTests {
  @Test(arguments: [true, false], [true, false])
  func lateWriteDoesNotOutrankPeer(sealed: Bool, newer: Bool) async throws {
    let plain = CollisionHost()
    let ledger = LedgerTestHost()
    let key = LedgerTestHost.key(ledgerSite, "user")
    func value(_ password: String) -> JSONValue {
      if sealed { return ledgerValue("user", password).json }
      return ["o": .string(ledgerSite), "u": "user", "p": .string(password)]
    }
    func adapter() -> NativeStringAdapter {
      if sealed {
        return NativeStringAdapter(LedgerPasswordsAdapter(host: ledger, profileId: "A", forced: { true },
          ledgerScope: { "s" }, now: { 3000 }), passwordField: "s")
      }
      return NativeStringAdapter(PasswordsAdapter(host: plain, profileId: "A", forced: { true }, now: { 50000 }), passwordField: "p")
    }
    func local(_ password: String, _ at: Double) {
      plain.logins = [(ledgerSite, "user", password)]
      ledger.state.withLock { $0.logins[key] = LocalLogin(value: ledgerValue("user", password), modified: at) }
    }
    let clock = Clock(device: "local", now: { 3000 })
    let state = ScopeState()
    state.bookmarkWire = true
    state.joined = true
    state.records[key] = SyncRecord(h: formatHLC(500, 0, "peer"), v: value("old"), o: Origin("peer", 1))
    state.base[key] = BookmarkWire.canonical(value("old"), enabled: true)
    local("old", 500)
    let first = adapter()
    _ = try await publishAdapter(state, first, clock, "local", 3000)
    state.records[key] = SyncRecord(h: formatHLC(1000, 0, "peer"), v: value("target"), o: Origin("peer", 2))
    plain.uncertain = true
    ledger.state.withLock { $0.uncertainReplacement = true }
    state.unapplied = await applyAdapter(state, first, OrderedSet([key]), 3000, 1e12, true, nil)
    #expect(state.unapplied == [key])
    local("target", 2000)
    plain.uncertain = false
    ledger.state.withLock { $0.uncertainReplacement = false }
    let resumed = ScopeState(json: state.json)
    resumed.bookmarkWire = true
    if newer { resumed.records[key] = SyncRecord(h: formatHLC(1500, 0, "peer"), v: value("next"), o: Origin("peer", 3)) }
    let next = adapter()
    let published = try await publishAdapter(resumed, next, clock, "local", 3000)
    #expect(published.isEmpty)
    #expect(resumed.outbox.isEmpty)
    if !sealed {
      if newer {
        plain.uncertain = true
      } else {
        plain.logins.insert((ledgerSite, "user", "old"), at: 0)
      }
      let pending = await applyAdapter(resumed, next, OrderedSet([key]), 3000, 1e12, true, nil)
      #expect(pending == [key])
      #expect(resumed.base[key] == state.base[key])
      plain.uncertain = false
      local("target", 2000)
      let retry = try await publishAdapter(resumed, next, clock, "local", 3000)
      #expect(retry.isEmpty)
    }
    let left = await applyAdapter(resumed, next, OrderedSet([key]), 3000, 1e12, true, nil)
    #expect(resumed.json["uncertainPasswords"] == nil)
    #expect(left.isEmpty)
    let wanted = newer ? "next" : "target"
    if sealed {
      #expect(ledger.state.withLock { $0.logins[key]?.value } == ledgerValue("user", wanted))
    } else {
      #expect(plain.logins.first?.p == wanted)
    }
    local("edit", 2900)
    let edits = try await publishAdapter(resumed, next, clock, "local", 3000)
    #expect(edits.elements == [key])
  }
}

@Test func replacementReplies() {
  let reason = "differentSavedValues"
  #expect(PasswordReplacementReply(["ok": true]) == .saved)
  #expect(PasswordReplacementReply(["refused": true]) == .refused)
  #expect(PasswordReplacementReply(["refused": true, "reason": "other"]) == .refused)
  #expect(PasswordReplacementReply(["refused": true, "reason": reason]) == .differentSavedValues)
  #expect(PasswordReplacementReply(["uncertain": true, "reason": reason]) == .uncertain)
  for reply: [String: Any] in [[:], ["reason": reason], ["ok": true, "refused": true],
    ["refused": 1, "reason": reason], ["refused": true, "reason": reason, "error": "sentinel"],
    ["refused": true, "reason": 1], ["ok": true, "reason": reason]] {
    #expect(PasswordReplacementReply(reply as NSDictionary) == .malformed)
  }
}

@Test func conflictSitesArePlainHosts() {
  var sites = PasswordConflictSites()
  for origin in ["https://Example.test:443", "http://example.test", "https://user-sentinel@site.test",
    "https://site.test/path-sentinel", "ftp://site.test", "https://site.test?secret", "https://site.test#secret",
    "https://a..test", "https://127.1", "https://site.test:65536", "https://site.test\n", "https://%73ite.test"] {
    sites.insert(origin)
  }
  #expect(sites.hosts == ["example.test"])
}
