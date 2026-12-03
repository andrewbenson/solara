import Foundation
import SolaraModel
@testable import SolaraSync
import Testing

final class CollisionHost: PasswordsHost, @unchecked Sendable {
  var logins: [(o: String, u: String, p: String)] = []
  var deletes = 0
  var saves = 0
  var saveResult: JSONValue = true
  func engineProfile(_ profileId: String) -> String { profileId }
  func readLogins(_ engineProfile: String) async throws -> JSONValue? {
    .array(logins.map { ["origin": .string($0.o), "username": .string($0.u), "password": .string($0.p), "created": .number(1)] })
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
  func sleep(_ ms: Double) async {}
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
    host.deletes == 0 && host.saves == 0 && host.logins.count == 1 && host.logins[0].p == "P1"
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

}
