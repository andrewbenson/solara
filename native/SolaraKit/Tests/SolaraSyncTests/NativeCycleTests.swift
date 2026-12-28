import Foundation
import SolaraModel
import SolaraStore
import SolaraSyncCore
import Synchronization
@testable import SolaraSync
import Testing

private struct FrozenCycleCase: Sendable, CustomStringConvertible {
  let input: JSONValue
  let expected: JSONValue
  var description: String { input["mode"]?.string ?? "" }

  static func load() throws -> [Self] {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Cases/native-cycle.json.deflate")
    let data = try Data(contentsOf: path) as NSData
    let decoded = try JSONValue.parseBookmark(data.decompressed(using: .zlib) as Data)
    return try #require(decoded.array).map { try Self(input: #require($0["input"]), expected: #require($0["expected"])) }
  }

  func snapshot() throws -> SyncCycleSnapshot {
    let listings = try #require(input["listings"]?.object).mapValues { listing in
      let files = try (listing["files"]?.array ?? []).map { file in
        try (id: #require(file["id"]?.string), payload: BookmarkString.display(#require(file["payload"]?.string)))
      }
      let damaged = try (listing["damaged"]?.array ?? []).map {
        try (id: #require($0["id"]?.string), age: #require($0["age"]?.number))
      }
      return Listing(files: files, pending: strings(listing["pending"]), damaged: damaged, present: strings(listing["present"]))
    }
    return SyncCycleSnapshot(
      device: try #require(input["device"]?.string), deviceName: BookmarkString.display(try #require(input["deviceName"]?.string)),
      now: try #require(input["now"]?.number), clock: input["lastClock"]?.string, joining: input["joining"]?.bool == true, retiring: input["retiring"]?.bool == true, redesign: input["redesign"]?.bool == true, nativeWorkspace: input["nativeWorkspace"]?.bool == true,
      links: try input["links"].map { try JSONValue.parse($0.bookmarkText()).object ?? [:] } ?? [:],
      scopes: JSMap((input["state"]?.object ?? [:]).map { (BookmarkString.display($0.key), mapBaseText($0.value, BookmarkString.display)) }),
      retired: JSMap(numbers(input["retired"]).map { (BookmarkString.display($0.key), $0.value) }),
      loadedEngines: Set(strings(input["loaded"]).map(JSKey.init)),
      newProfileIDs: JSMap((input["newProfileIDs"]?.object ?? [:]).compactMap { id, value in value.string.map { (id, $0) } }),
      listings: JSMap(listings.map { (BookmarkString.display($0.key), $0.value) }),
      scopeRuntime: JSMap((input["runtime"]?.object ?? [:]).map { key, value in
        (BookmarkString.display(key), .init(waitingAfterPull: value["waitingAfterPull"]?.bool, downloadingRecently: value["downloadingRecently"]?.bool))
      }),
      tileFolders: (input["tileFolders"]?.object ?? [:]).mapValues(strings),
      profileRemovals: try (input["removing"]?.array ?? []).map {
        try .init(root: #require($0["root"]?.string), ids: strings($0["ids"]), stamps: stringMap($0["h"]))
      },
      bookmarkLinkPrefix: "synthetic-fixture\nlocal@0\n",
      bookmarkLinkCheckpoint: input["bookmarkCheckpoint"].flatMap { receipt in
        UInt64(receipt["generation"]?.string ?? "").map { .init(generation: $0, links: stringMap(receipt["links"])) }
      },
      lastFrozenFileID: Int(input["fileID"]?.number ?? 0), waitingForEngines: strings(input["waitingAtStart"]))
  }
}

private func strings(_ value: JSONValue?) -> [String] { value?.array?.compactMap(\.string) ?? [] }

private func stringMap(_ value: JSONValue?) -> JSMap<String> {
  JSMap((value?.object ?? [:]).compactMap { key, value in value.string.map { (key, $0) } })
}

private func jsonStrings(_ table: JSMap<String>) -> JSONValue { .object(table.mapValues(JSONValue.string)) }

private func fixtureText(_ text: String) -> JSONValue { .string(BookmarkString.encode(text)) }

private func mapBaseText(_ state: JSONValue, _ transform: (String) -> String) -> JSONValue {
  guard var object = state.object, let base = object["base"]?.object else { return state }
  object["base"] = .object(base.mapValues { $0.string.map { .string(transform($0)) } ?? $0 })
  return .object(object)
}

private final class RecordedCalls: Sendable {
  private let values = Mutex<[JSONValue]>([])
  var snapshot: [JSONValue] { values.withLock { $0 } }
  func append(_ call: JSONValue) { values.withLock { $0.append(call) } }
  func removeAll() { values.withLock { $0.removeAll() } }
}

private final class RecordedHistoryCommands: Sendable {
  let calls: RecordedCalls
  let refuseAdd: Bool
  let deleteGate: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?

  init(calls: RecordedCalls, refuseAdd: Bool, suspendDelete: Bool) {
    self.calls = calls
    self.refuseAdd = refuseAdd
    deleteGate = suspendDelete ? AsyncStream<Void>.makeStream() : nil
  }

  func submit(_ engine: String, _ command: HistoryCommand) -> Task<Void, any Error> {
    switch command {
    case .add(let visits, let tolerance):
      calls.append(["kind": "historyAdd", "engine": .string(engine), "visits": .array(visits), "tolerance": .number(tolerance)])
      return Task {
        if refuseAdd { throw SyncError(description: "Synthetic history refusal") }
      }
    case .delete(let urls):
      calls.append(["kind": "historyDelete", "engine": .string(engine), "urls": JSONValue(urls)])
      return Task {
        if let deleteGate {
          for await _ in deleteGate.stream {}
          calls.append(["kind": "historyDeleteFinished"])
        }
      }
    }
  }
}

private final class RecordedLedgerHost: LedgerPasswordsHost {
  struct State {
    var attempt = 0
    var mark: String?
    var document: String?
    var rows: [JSONValue]
  }

  let state: Mutex<State>
  let calls: RecordedCalls
  let now: Double

  init(input: JSONValue, now: Double, calls: RecordedCalls) throws {
    let rows = try input["marked"].map { try JSONValue.parse($0.bookmarkText()).array ?? [] } ?? []
    state = Mutex(.init(mark: input["mark"]?.string.map(BookmarkString.display), document: input["ledger"]?.string.map(BookmarkString.display), rows: rows))
    self.now = now
    self.calls = calls
  }

  func engineProfile(_ profileId: String) -> String { "" }

  func readMarked(_ engineProfile: String) async throws -> JSONValue? {
    let (rows, mark) = state.withLock { ($0.rows, $0.mark) }
    calls.append(["kind": "readMarked", "engine": .string(engineProfile), "rows": .array(rows)])
    return ["mark": mark.map(JSONValue.string) ?? .null, "logins": .array(rows)]
  }

  func checkSealed(_ values: [LedgerValue]) async throws -> [JSONValue] { values.map { _ in true } }

  func saveSealed(_ engine: String, _ value: LedgerValue, replacing previous: LedgerValue?) async throws -> Bool {
    let ok = state.withLock { state in
      let accepted = state.attempt > 0 || value.o == "https://remote.example"
      if accepted {
        state.rows.append(["origin": .string(value.o), "username": .string(value.u), "s": .string(value.s), "created": .number(now - 50), "modified": .number(now - 50)])
      }
      return accepted
    }
    calls.append(["kind": "saveSealed", "engine": .string(engine), "origin": .string(value.o), "username": .string(value.u), "token": .string(value.s), "replacing": .bool(previous != nil), "ok": .bool(ok)])
    return ok
  }

  func deletePassword(_ engine: String, _ origin: String, _ username: String) async throws -> Bool {
    Issue.record("The replay unexpectedly deleted a sealed fixture password")
    return false
  }

  func writeMark(_ engine: String, _ value: String) async throws {
    state.withLock { $0.mark = value }
    calls.append(["kind": "ledgerMark", "engine": .string(engine), "mark": .string(value)])
  }

  func readLedgerDocument() -> DocumentRead { state.withLock { $0.document.map(DocumentRead.contents) ?? .missing } }
  func writeLedgerDocument(_ contents: String, replacing expected: DocumentRead) -> Bool { state.withLock { $0.document = contents }; return true }
  func sleep(_ ms: Double) async { calls.append(["kind": "sleep", "delay": .number(ms)]) }
}

private final class RecordedCycleHost: SyncCycleHost, BookmarkSyncHost, HistoryHost, PasswordsHost, ExtensionsHost {
  let store: Store
  let now: Double
  let mode: String
  let redesign: Bool
  let sealed: Bool
  let ledgerScope: String
  var attempt = 0 {
    didSet { ledgerHost.state.withLock { $0.attempt = attempt } }
  }
  let ledgerHost: RecordedLedgerHost
  weak var passwordAdapter: SyncAdapter?
  weak var extensionAdapter: ExtensionsAdapter?
  var binding: BookmarkSyncBinding
  var facts: JSMap<BookmarkSyncFact>
  let bookmarkReady: Bool
  var extensionsInput: LocalExtensions
  var intentsInput: JSMap<ExtensionIntent>
  var document: JSONValue
  var revision: UInt64
  var bookmarkReads = 0
  var entries: [JSONValue]
  var floor: Double?
  let calls: RecordedCalls
  let historyFixture: RecordedHistoryCommands
  let historyCommands: HistoryCommandQueue
  var hostCalls: [JSONValue] { calls.snapshot }
  var applyIntents: [JSONValue] = []
  var loginRows: [JSONValue]
  var reads = 0

  init(_ fixture: FrozenCycleCase, _ snapshot: SyncCycleSnapshot, suspendHistoryDelete: Bool = false) throws {
    now = snapshot.now
    mode = fixture.description
    redesign = snapshot.redesign
    sealed = fixture.input["sealed"]?.truthy == true
    ledgerScope = fixture.input["ledgerScope"]?.string ?? ""
    let calls = RecordedCalls()
    self.calls = calls
    ledgerHost = try RecordedLedgerHost(input: fixture.input, now: snapshot.now, calls: calls)
    let historyFixture = RecordedHistoryCommands(calls: calls, refuseAdd: fixture.description == "history-refused", suspendDelete: suspendHistoryDelete)
    self.historyFixture = historyFixture
    historyCommands = HistoryCommandQueue(submit: historyFixture.submit)
    let recordedBrowser = try #require(fixture.input["browser"])
    let decodedBrowser = try JSONValue.parse(recordedBrowser.bookmarkText())
    let browser = try #require(decodedBrowser.object)
    let at = now
    store = Store(state: try BrowserState(stateJSON: browser), clock: { at })
    entries = browser["history"]?["default"]?.array ?? []
    floor = browser["historyFloor"]?["default"]?.number
    loginRows = try fixture.input["logins"].map { try JSONValue.parse($0.bookmarkText()).array ?? [] } ?? []
    let bookmark = try #require(fixture.input["bookmark"])
    binding = BookmarkSyncBinding(
      engine: try #require(bookmark["engine"]?.string),
      generation: try #require(UInt64(bookmark["generation"]?.string ?? "")), link: bookmark["link"]?.string)
    document = try JSONValue.parseBookmark(BookmarkString.display(#require(bookmark["document"]?.string)))
    revision = try #require(UInt64(bookmark["revision"]?.string ?? ""))
    bookmarkReady = bookmark["readyForSync"]?.bool == true
    let recordedFacts = try JSONValue.parse(#require(bookmark["facts"]?.string))
    facts = try #require(recordedFacts.object).mapValues { fact in
      BookmarkSyncFact(
        seq: try #require(UInt64(fact["seq"]?.string ?? "")), at: try #require(fact["at"]?.number),
        after: fact["after"]?.string, link: try #require(fact["link"]?.string))
    }
    let local = try #require(fixture.input["localExtensions"].flatMap(NativeWireKeys.decodeValue))
    extensionsInput = LocalExtensions(
      ready: local["ready"]?.bool == true, extensions: try #require(local["extensions"]?.array).map { entry in
        LocalExtension(
          id: try #require(entry["id"]?.string), syncable: entry["syncable"]?.bool == true, version: entry["version"]?.string,
          approved: entry["approved"]?.bool, fingerprint: entry["fingerprint"]?.string, userDisabled: entry["userDisabled"]?.bool,
          incognito: entry["incognito"]?.bool, pinned: entry["pinned"]?.bool)
      }, pending: strings(local["pending"]))
    intentsInput = try #require(fixture.input["extensionIntents"].flatMap(NativeWireKeys.decodeValue)?.object).mapValues { entry in
      ExtensionIntent(kind: try #require(ExtensionIntent.Kind(rawValue: entry["kind"]?.string ?? "")), g: try #require(entry["g"]?.number))
    }
  }

  var bookmarks: BookmarkSyncHost { self }
  var history: HistoryHost { self }

  func passwords(profile: String, engine: String, syncID: String) -> SyncAdapter? {
    #expect(profile == "default")
    #expect(engine.isEmpty)
    if let passwordAdapter { return passwordAdapter }
    let at = now
    let redesign = redesign
    let scope = ledgerScope
    let adapter: SyncAdapter = if sealed {
      LedgerPasswordsAdapter(host: ledgerHost, profileId: profile, forced: { false }, ledgerScope: { scope }, now: { at })
    } else {
      PasswordsAdapter(host: self, profileId: profile, forced: { false }, now: { at }, redesign: { redesign })
    }
    passwordAdapter = adapter
    return adapter
  }

  func extensions(profile: String, engine: String) -> ExtensionsAdapter? {
    #expect(profile == "default")
    #expect(engine.isEmpty)
    if let extensionAdapter { return extensionAdapter }
    let adapter = ExtensionsAdapter(host: self)
    extensionAdapter = adapter
    return adapter
  }

  var bookmarkWriterGeneration: UInt64? { binding.generation }

  func checkpointBookmarkLinks(_ links: JSMap<String>, generation: UInt64) async throws -> Bool {
    let ok = generation == binding.generation && generation != 8
    calls.append(["kind": "bookmarkLinks", "links": jsonStrings(links), "ok": .bool(ok)])
    return ok
  }

  func applyPairedTheme(profile: String, patch: JSONObject) throws {
    if mode == "theme-retry", attempt == 0 { throw SyncError(description: "Synthetic theme refusal") }
    try applySyncedProfilePatch(store, profile, patch)
  }

  func applyNativePins(_ command: Command) throws -> JSONValue? {
    let args = command.args
    let inputs = try #require(args.last)
    let result: JSONValue? = if inputs["kind"] == "rows", attempt == 0 {
      .bool(false)
    } else {
      try store.dispatch(command, origin: .sync, fromSync: true).result
    }
    calls.append(["kind": "nativePins", "profile": args[0], "inputs": inputs, "result": result ?? .null])
    return result
  }

  func applyDurably(_ intent: SyncApplyIntent, apply: () async throws -> ApplyOutcome) async throws -> ApplyOutcome {
    do {
      let outcome: ApplyOutcome
      if mode == "sealed-retry", attempt == 0, intent.prefix == "devmode:" { outcome = .failed } else { outcome = try await apply() }
      let result: JSONValue = switch outcome {
      case .applied: "applied"
      case .failed: "failed"
      case .written(let keys): ["written": JSONValue(keys)]
      }
      recordIntent(intent, result: result)
      return outcome
    } catch let refusal as ApplyRefusal {
      recordIntent(intent, result: ["refused": JSONValue(refusal.refused)])
      throw refusal
    } catch {
      recordIntent(intent, result: "failed")
      throw error
    }
  }

  private func recordIntent(_ intent: SyncApplyIntent, result: JSONValue) {
    applyIntents.append([
      "scope": fixtureText(intent.scope), "prefix": .string(intent.prefix), "changed": JSONValue(intent.changed), "visible": .object(intent.visible),
      "base": .object(intent.base.mapValues(fixtureText)), "stamps": .object(intent.stamps.mapValues(JSONValue.string)),
      "now": .number(intent.now), "horizon": .number(intent.horizon), "joined": .bool(intent.joined), "result": result,
    ])
  }

  func syncLink(for profile: String) -> String? { binding.link }

  func snapshot(for profile: String) -> BookmarkSyncSnapshot? {
    #expect(profile == "default")
    bookmarkReads += 1
    if bookmarkReads == 3, mode == "stale" { revision = 10 }
    if mode == "wire", revision == 9 {
      return try? .init(binding: binding, revision: revision, ready: bookmarkReady, document: JSONValue.parse(document.bookmarkText()), facts: facts)
    }
    return .init(binding: binding, revision: revision, ready: bookmarkReady, document: document, wireDocument: document, facts: facts)
  }

  func applyDurably(_ write: BookmarkSyncWrite, profile: String, binding: BookmarkSyncBinding) async throws -> Bool {
    #expect(profile == "default")
    #expect(binding == self.binding)
    var call: JSONObject = [
      "engine": .string(binding.engine), "generation": .string(String(binding.generation)), "link": .string(binding.link ?? "none"), "ok": true,
    ]
    func observed(_ items: [BookmarkSyncWrite.Observation]) -> JSONValue {
      .array(items.map { ["key": .string($0.key), "hlc": .string($0.hlc)] })
    }
    switch write {
    case let .replace(document, revision, observations):
      #expect(revision == self.revision)
      let accepted = mode != "refused"
      call["kind"] = "replace"
      call["document"] = fixtureText(document.bookmarkText())
      call["revision"] = .string(String(revision))
      call["observations"] = observed(observations)
      call["ok"] = .bool(accepted)
      if accepted {
        self.document = document
        self.revision += 1
      }
    case .acknowledge(let records):
      for record in records where facts[record.key].map({ $0.seq <= record.seq }) == true { facts.removeValue(forKey: record.key) }
      call["kind"] = "acknowledge"
      call["records"] = .array(records.map { ["key": .string($0.key), "seq": .string(String($0.seq)), "mintedHLC": .string($0.mintedHLC)] })
    case .observe(let records):
      call["kind"] = "observe"
      call["records"] = observed(records)
    case .clear(let records):
      let accepted = mode != "bookmark-clear" || attempt > 0
      if accepted {
        for record in records where facts[record.key].map({ $0.seq <= record.seq }) == true { facts.removeValue(forKey: record.key) }
      }
      call["kind"] = "clear"
      call["ok"] = .bool(accepted)
      call["records"] = .array(records.map { ["key": .string($0.key), "seq": .string(String($0.seq))] })
    }
    calls.append(.object(call))
    return call["ok"] == true
  }

  func engineProfile(_ profileId: String) -> String {
    #expect(profileId == "default")
    return ""
  }

  func historyReady(_ profileId: String) -> Bool { profileId == "default" }
  func history(_ profileId: String) -> [JSONValue]? { entries }
  func historyFloor(_ profileId: String) -> Double? { floor }
  func setHistoryFloor(_ profileId: String, _ floor: Double) { self.floor = floor }
  func setHistory(_ profileId: String, _ entries: [JSONValue]) { self.entries = entries }

  func addHistoryVisits(_ engine: String, _ visits: [JSONValue], _ sameVisitMs: Double) async throws -> JSONValue? {
    throw SyncError(description: "Cycle history must submit engine commands through its queue")
  }

  func deleteHistoryUrls(_ engine: String, _ urls: [String]) async throws -> JSONValue? {
    throw SyncError(description: "Cycle history must submit engine commands through its queue")
  }

  func readLogins(_ engine: String) async throws -> JSONValue? {
    reads += 1
    if reads == 2 {
      loginRows.append(["origin": "https://kept.example", "url": "https://kept.example", "username": "fixture", "password": "fixture-kept", "created": .number(now - 50)])
    }
    let rows = JSONValue.array(loginRows)
    calls.append(["kind": "readLogins", "engine": .string(engine), "rows": rows])
    return rows
  }

  func replacePassword(_ engine: String, _ origin: String, _ username: String, _ expected: String, _ replacement: String) async throws -> Bool {
    Issue.record("The replay unexpectedly replaced a fixture password")
    return false
  }

  func savePassword(_ engine: String, _ origin: JSONValue?, _ user: JSONValue?, _ password: JSONValue?) async throws -> JSONValue? {
    #expect(engine.isEmpty)
    let url = try #require(origin?.string)
    let username = try #require(user?.string)
    let value = try #require(password)
    loginRows.append(["origin": .string(url + "/"), "url": .string(url), "username": .string(username), "password": value, "created": .number(now)])
    return true
  }

  func deletePassword(_ engine: String, _ origin: String, _ username: String) async throws -> JSONValue? {
    Issue.record("The replay unexpectedly deleted a fixture password")
    return false
  }

  func sleep(_ ms: Double) async { calls.append(["kind": "sleep", "delay": .number(ms)]) }

  func read() async throws -> LocalExtensions? { extensionsInput }
  func intents() -> JSMap<ExtensionIntent> { intentsInput }

  func settleIntents(_ published: JSMap<Double>) {
    calls.append(["kind": "settleExtensions", "published": .object(published.mapValues(JSONValue.number))])
    for id in published.keys { intentsInput.removeValue(forKey: id) }
  }

  private var offered: [String] = []

  func offers(_ ids: [String]) async {
    if let ledger = passwordAdapter as? LedgerPasswordsAdapter { _ = await ledger.finishWrites() }
    for id in ids where !offered.contains(id) { calls.append(["kind": "extensionOffer", "id": .string(id)]) }
    offered = ids
  }

  func change(_ change: ExtensionChange) async throws -> Bool {
    let intent = changeJSON(change)
    calls.append(["kind": "extensionChange", "intent": intent, "ok": true])
    return true
  }
}

private func pinProjection(_ state: BrowserState) -> JSONValue {
  let ids = state.windowOrder.flatMap { state.windows[$0]?.tabIds ?? [] }
  return .array(ids.compactMap { id in
    guard let tab = state.tabs[id] else { return nil }
    let group = state.groups.values.first { $0.tabIds.contains(id) }
    guard tab.pinned || group?.pinned == true else { return nil }
    return [
      "key": .string(tab.pinKeyOrId), "group": group.map { .string($0.pinKeyOrId) } ?? .null, "url": .string(tab.url),
      "home": tab.pinnedUrl.map(JSONValue.string) ?? .null, "row": .bool(tab.pinnedAsRow == true), "groupName": group.map { .string($0.name) } ?? .null,
    ]
  })
}

private func effectJSON(_ effect: SyncCycleEffect) -> JSONValue {
  switch effect {
  case let .read(scope, known): ["read": fixtureText(scope), "known": JSONValue(known)]
  case let .journal(scope, batches): ["journal": fixtureText(scope), "batches": .array(batches.map(fixtureText))]
  case let .write(scope, id, payload): ["write": fixtureText(scope), "id": .string(id), "payload": fixtureText(payload)]
  case let .remove(scope, ids): ["remove": fixtureText(scope), "ids": JSONValue(ids)]
  }
}

struct NativeCycleTests {
  @Test(arguments: ["deferred", "refused", "stale", "fact", "legacy-written", "retiring", "history-refused", "sealed-retry", "theme-retry", "wire", "bookmark-replaced", "bookmark-clear", "wrapped-keys", "wrapped-ledger"])
  func appAndProfileCyclesReplayJavaScriptFilesAndIntents(mode: String) async throws {
    let cases = try FrozenCycleCase.load().filter { $0.description == mode }
    let multiple = ["fact", "legacy-written", "sealed-retry", "theme-retry", "bookmark-replaced", "bookmark-clear"].contains(mode)
    try #require(cases.count == (multiple ? 2 : 1))
    var previous: SyncCycleReplay?
    var previousHost: RecordedCycleHost?
    var retainedAdapters: [SyncAdapter] = []
    defer { withExtendedLifetime(retainedAdapters) {} }
    for fixture in cases {
      var snapshot = try fixture.snapshot()
      let attempt = Int(fixture.input["attempt"]?.number ?? 0)
      let host: RecordedCycleHost
      if attempt == 0 {
        host = try RecordedCycleHost(fixture, snapshot)
        retainedAdapters = [
          host.passwords(profile: "default", engine: "", syncID: ""), host.extensions(profile: "default", engine: ""),
        ].compactMap { $0 }
      } else {
        let prior = try #require(previous)
        host = try #require(previousHost)
        snapshot.clock = prior.clock
        snapshot.joining = prior.joining
        snapshot.links = prior.links
        snapshot.scopes = prior.scopes
        snapshot.retired = prior.retired
        snapshot.scopeRuntime = prior.scopeRuntime
        snapshot.tileFolders = prior.tileFolders
        snapshot.profileRemovals = prior.profileRemovals
        snapshot.bookmarkLinkCheckpoint = prior.bookmarkLinkCheckpoint
        snapshot.pending = prior.pending
        snapshot.waitingForEngines = prior.waitingForEngines
        host.attempt = attempt
        if mode == "bookmark-replaced" {
          let generation = try #require(UInt64(fixture.input["bookmark"]?["generation"]?.string ?? ""))
          host.binding = .init(engine: host.binding.engine, generation: generation, link: host.binding.link)
        }
        if mode == "legacy-written" {
          let retry = try #require(fixture.input["retryHome"]?.string).jsSlice(4)
          let agreed = try #require(fixture.input["agreedHome"]?.string)
          try host.store.transact { session in session.update { $0.tabs[retry]?.pinnedUrl = agreed } }
        }
        host.calls.removeAll()
        host.applyIntents.removeAll()
      }
      let replay = try await replaySyncCycle(snapshot, host: host)
      if let ledger = host.passwordAdapter as? LedgerPasswordsAdapter {
        _ = await ledger.state.withLock { $0.writing }.value
      }
      previous = replay
      previousHost = host
      let calls = host.hostCalls
      func encoded(_ native: JSONValue) throws -> JSONValue { try JSONValue.parseBookmark(native.text()) }
      let wireCalls = try calls.map { call in
        let nativeCalls = ["bookmarkLinks", "historyAdd", "historyDelete", "readLogins", "readMarked", "saveSealed", "extensionChange", "settleExtensions", "extensionOffer", "nativePins"]
        return nativeCalls.contains(call["kind"]?.string ?? "") ? try encoded(call) : call
      }
      let results: JSONObject = [
        "clock": .string(replay.clock), "state": .object(JSMap(replay.scopes.map { (BookmarkString.encode($0.key), mapBaseText($0.value, BookmarkString.encode)) })),
        "links": try encoded(.object(replay.links)), "retired": try encoded(.object(replay.retired.mapValues(JSONValue.number))),
        "waiting": JSONValue(replay.waitingForEngines), "effects": .array(replay.effects.map(effectJSON)), "intents": .array(host.applyIntents),
        "bookmarkFacts": .object(host.facts.mapValues { fact in
          ["seq": .string(String(fact.seq)), "at": .number(fact.at), "after": fact.after.map(JSONValue.string) ?? .null, "link": .string(fact.link)]
        }),
        "hostCalls": .array(wireCalls), "history": try encoded(.array(host.entries)), "floor": host.floor.map(JSONValue.number) ?? .null,
        "profile": try encoded(.object(host.store.state.profiles["default"]?.json ?? [:])), "pending": .number(replay.pending), "joining": .bool(replay.joining),
        "runtime": try encoded(.object(replay.scopeRuntime.mapValues { runtime in
          var fields = JSONObject()
          fields["waitingAfterPull"] = runtime.waitingAfterPull.map(JSONValue.bool)
          fields["downloadingRecently"] = runtime.downloadingRecently.map(JSONValue.bool)
          return .object(fields)
        })),
        "tileFolders": .object(replay.tileFolders.mapValues(JSONValue.init)),
        "pins": snapshot.nativeWorkspace ? pinProjection(host.store.state) : .null,
        "status": replay.completed ? "updated" : "stalled",
        "removing": .array(replay.profileRemovals.map { ["root": .string($0.root), "ids": JSONValue($0.ids), "h": jsonStrings($0.stamps)] }),
        "bookmarkCheckpoint": try replay.bookmarkLinkCheckpoint.map { try encoded(["generation": .string(String($0.generation)), "links": jsonStrings($0.links)]) } ?? .null,
        "ledger": try host.ledgerHost.state.withLock { $0.document }.map(JSONValue.parseBookmark) ?? .null,
      ]
      var oracle = try #require(try expectedAtNativeKeyBoundary(fixture).object)
      var expectedScopes = try #require(oracle["state"]?.object)
      let reads = (oracle["effects"]?.array ?? []).compactMap { $0["read"]?.string }
      for key in expectedScopes.keys where key != "app" && !snapshot.retiring {
        if reads.contains(key) || snapshot.scopes[BookmarkString.display(key)]?["pinKeysChecked"] == true {
          var scope = try #require(expectedScopes[key]?.object)
          scope["pinKeysChecked"] = true
          expectedScopes[key] = .object(scope)
        }
      }
      oracle["state"] = .object(expectedScopes)
      for (field, value) in results {
        let expected = try field == "ledger" ? oracle[field]?.string.map { try JSONValue.parseBookmark(BookmarkString.display($0)) } : oracle[field]
        if let difference = adapterDifference(value, expected ?? .null, path: field) {
          Issue.record("\(fixture.description) cycle \(attempt + 1) \(difference)")
        }
      }
      let callKinds = calls.compactMap { $0["kind"]?.string }
      if fixture.description == "history-refused" {
        #expect(callKinds.contains("historyAdd"))
        #expect(callKinds.contains("historyDelete"))
        let unapplied = strings(replay.scopes["p:primary"]?["unapplied"])
        let historyHeld = unapplied.contains("h:https://local-visit.example/") && unapplied.contains("h:https://new-visit.example/")
        #expect(historyHeld)
      } else {
        #expect(!callKinds.contains("historyDelete"))
      }
      let primary = replay.scopes["p:primary"]
      let unapplied = strings(primary?["unapplied"])
      switch mode {
      case "legacy-written":
        let acceptedHome = try #require(fixture.input["firstHome"]?.string)
        let refusedHome = try #require(fixture.input["retryHome"]?.string)
        let written = host.applyIntents.first { $0["prefix"] == "pgh:" }?["result"]?["written"]
        let pinWriteRecorded = host.applyIntents.contains { $0["prefix"] == "pin" && $0["result"] == "applied" }
        let rowOutcomeRecorded = host.applyIntents.contains { $0["prefix"] == "pinrow:" && ($0["result"] == "failed") == (attempt == 0) }
        #expect(pinWriteRecorded)
        #expect(rowOutcomeRecorded)
        #expect(strings(written) == [attempt == 0 ? acceptedHome : refusedHome])
        let heldHome = unapplied.contains(refusedHome)
        #expect(heldHome == (attempt == 0))
        let projection = pinProjection(host.store.state).array ?? []
        let member = projection.first { $0["key"] == "fixture-remote-member" }
        #expect(member?["groupName"] == "Group")
        #expect(projection.contains { $0["key"] == "fixture-remote-row" })
        let homes = projection.compactMap { $0["home"]?.string }
        let homesMatch = homes.contains("https://remote-home.example/") &&
          homes.contains("https://remote-retry-home.example/") == (attempt > 0)
        #expect(homesMatch)
        if attempt == 0 {
          let passwordOutcomeNormalized = host.applyIntents.contains { $0["prefix"] == "pw:" && $0["result"] == "applied" }
          #expect(passwordOutcomeNormalized)
        }
      case "wrapped-keys":
        let alias = try #require(fixture.input["alias"]?.string)
        #expect(host.store.state.profiles[alias]?.ownTheme?["strength"]?.number == 0.3)
        let appRecords = replay.scopes["app"]?["records"]
        #expect(appRecords?["pth:shared\u{FFFD}"]?["v"]?["t"]?["strength"]?.number == 0.3)
      case "sealed-retry":
        let oneSealedWriteRecorded = host.applyIntents.contains { $0["prefix"] == "pw:" && $0["result"]?["written"]?.array?.count == 1 }
        let outerOutcomeRecorded = host.applyIntents.contains { $0["prefix"] == "devmode:" && ($0["result"] == "failed") == (attempt == 0) }
        let unappliedPasswordCount = unapplied.filter { $0.jsStartsWith("pw:") }.count
        #expect(oneSealedWriteRecorded)
        #expect(outerOutcomeRecorded)
        let heldDeveloperMode = unapplied.contains("devmode:on:example.test")
        #expect(heldDeveloperMode == (attempt == 0))
        #expect(unappliedPasswordCount == (attempt == 0 ? 1 : 0))
        #expect(callKinds.filter { $0 == "ledgerMark" }.count == (attempt == 0 ? 3 : 1))
      case "bookmark-clear":
        let key = "bm:00000000-0000-4000-8000-000000000002"
        let bookmarkWrites = callKinds.filter { ["replace", "observe", "clear"].contains($0) }
        #expect(bookmarkWrites == (attempt == 0 ? ["replace", "clear"] : ["observe", "clear"]))
        #expect(host.facts[key]?.seq == (attempt == 0 ? 21 : nil))
        #expect(host.facts["unrelated"]?.seq == 22)
        let bookmarkSettled = !unapplied.contains(key)
        #expect(bookmarkSettled)
      case "bookmark-replaced":
        #expect(replay.completed == (attempt == 0))
        #expect(replay.bookmarkLinkCheckpoint?.generation == 7)
        let writes = calls.filter { $0["kind"] == "bookmarkLinks" }
        #expect(writes.count == (attempt == 0 ? 1 : 2))
        #expect(writes.last?["ok"]?.bool == (attempt == 0))
      case "deferred":
        #expect(primary?["damaged"]?["damaged"]?.number == snapshot.now)
        #expect(replay.scopeRuntime["p:primary"]?.waitingAfterPull == true)
        #expect(replay.scopeRuntime["p:primary"]?.downloadingRecently == true)
      case "fact":
        #expect(replay.scopes["app"]?["records"]?["prof:orphan"]?["v"] == .null)
        #expect(replay.profileRemovals.count == (attempt == 0 ? 1 : 0))
        #expect(callKinds.filter { $0 == "acknowledge" }.count == (attempt == 0 ? 1 : 0))
      case "theme-retry":
        let appUnapplied = strings(replay.scopes["app"]?["unapplied"])
        #expect(appUnapplied.contains("pth:primary:angle") == (attempt == 0))
        #expect(replay.links["default"]?["themeAdopting"]?.truthy == (attempt == 0 ? true : nil))
        #expect(replay.joining == (attempt == 0))
      default:
        break
      }
      if fixture.description != "theme-retry", let scope = replay.scopes["p:primary"] {
        let evictedRecordRetained = scope["records"]?["h:https://evicted.example/"]?["v"]?["t"] == "Evicted"
        #expect(evictedRecordRetained)
      }
    }
  }
}

extension NativeCycleTests {
  @Test func parityFailuresReportOnlyPathsAndLengths() {
    let marker = "synthetic-diagnostic-marker"
    let origin = "https://synthetic-diagnostic.example"
    let username = "synthetic-diagnostic-user"
    let key = "pw:\(origin)\n\(username)"
    let cases: [(JSONValue, JSONValue, String)] = [
      (["password": .string(marker)], ["password": "different"], "[key 0]"),
      (["payload": .string(marker)], [:], "[key 0]"),
      (["records": .object([key: ["p": .string(marker)]])], ["records": .object([key: ["p": "different"]])], "[key 0][key 0]"),
      (["records": .object([key: ["p": .string(marker)]])], ["records": [:]], "[key 0][key 0]"),
      (["records": [:]], ["records": .object([key: ["p": .string(marker)]])], "[key 0][key 0]"),
      (["batches": [.string(marker)]], ["batches": ["different"]], "[key 0][0]"),
    ]
    let legacy = ScriptedHost(nil, calls: [["n": "savePassword", "a": ["expected-marker"]]])
    _ = legacy.next("savePassword", [.string(marker)])
    let ledger = ScriptedLedgerHost()
    ledger.script.withLock { $0.calls = [["n": "saveSealed", "a": ["expected-marker"]]] }
    _ = ledger.next("saveSealed", [.string(marker)])
    let hostDiagnostics = legacy.problems + ledger.script.withLock { $0.problems }
    #expect(hostDiagnostics.count == 2)
    let intent = SyncApplyIntent(scope: "p:fixture", prefix: "pw:", changed: ["pw:key"], visible: ["pw:key": .string(marker)], base: ["pw:key": marker],
      stamps: [:], now: 0, horizon: 0, joined: true)
    let safeIntent = !String(describing: intent).contains(marker) && !String(reflecting: intent).contains(marker)
    #expect(safeIntent)
    let safeHosts = hostDiagnostics.allSatisfy { !$0.contains(marker) && !$0.contains("expected-marker") }
    #expect(safeHosts)
    for (actual, expected, path) in cases {
      let difference = adapterDifference(actual, expected)
      let safeDiagnostic = difference?.hasPrefix(path) == true && difference?.contains(marker) == false && difference?.contains("different") == false
      #expect(safeDiagnostic)
      let hidesLoginIdentifiers = difference?.contains(origin) == false && difference?.contains(username) == false
      #expect(hidesLoginIdentifiers)
    }
  }

  @Test func parityComparesDistinctJavaScriptKeys() {
    let keys = ["\u{e9}", "e\u{301}"]
    let original = JSONValue.object(JSONObject(keys.map { ($0, .number(0)) }))
    for key in keys {
      var changed = original.object!
      changed[key] = .number(1)
      #expect(adapterDifference(original, .object(changed)) != nil)
    }
  }

  @Test func mixedWireFilesRoundTripJavaScriptCodeUnits() throws {
    let log = #"{"v":1,"kind":"log","device":"peer","seq":1,"at":1,"ops":[{"k":"bm:b","h":"h","v":{"t":"\ud800"}},{"k":"tabs:\ud800","h":"h","v":{"t":"\udfff"}},{"k":"tabs:�","h":"h","v":{"t":"�"}}]}"#
    let snapshot = #"{"v":1,"kind":"snapshot","device":"peer","at":1,"vv":{},"seen":{},"records":{"bm:b":{"h":"h","v":{"t":"\ud800"}},"tabs:\ud800":{"h":"h","v":{"t":"\udfff"}},"tabs:�":{"h":"h","v":{"t":"�"}}}}"#
    for file in [log, snapshot] {
      let decoded = try BookmarkWire.decode(file, enabled: true)
      let rebroadcast = BookmarkWire.encode(decoded, enabled: true)
      let exactBytes = rebroadcast.utf8.elementsEqual(file.utf8)
      #expect(exactBytes)
    }
  }

  @Test func cycleAdmitsWholeMilliseconds() {
    var snapshot = SyncCycleSnapshot(device: "fixture", deviceName: "Fixture", now: 3.75, loadedEngines: [], listings: [:])
    #expect(snapshot.now == 3)
    snapshot.now = 5.25
    #expect(snapshot.now == 5)
  }

  @Test func urlBearingPlaceholderDoesNotDisplaceAnOpenTab() async throws {
    let fixture = try #require(FrozenCycleCase.load().first)
    var browser = try BrowserState(stateJSON: #require(fixture.input["browser"]?.object))
    let first = try #require(browser.tabs.values.first { !$0.pinned })
    var tabs = Table<Tab>()
    for index in 0..<30 {
      var tab = first
      tab.url = "https://ordinary.example/\(index)"
      tab.lastActiveAt = Double(index)
      tab.newTabPlaceholder = false
      tabs["ordinary-\(index)"] = tab
    }
    var placeholder = first
    placeholder.url = "https://placeholder.example/"
    placeholder.lastActiveAt = 1_000
    placeholder.newTabPlaceholder = true
    tabs[first.id] = placeholder
    browser.tabs = tabs
    let store = Store(state: browser)
    let adapter = DeviceTabsAdapter(store: store, profileId: "default", deviceId: "fixture", name: { "Fixture" })
    let result = try await adapter.extract(.init(base: { _ in nil }, queued: { _ in false }, now: 1, known: { _ in false }, remote: { _ in nil }, stamp: { _ in nil }))
    let urls = result?.values.first?.value?["tabs"]?.array?.compactMap { $0["u"]?.string } ?? []
    #expect(urls.count == 30)
    let limitsMatch = urls.contains("https://ordinary.example/0") && !urls.contains("https://placeholder.example/")
    #expect(limitsMatch)
  }
}

extension NativeCycleTests {
  @Test func coldAppScanStillAllowsProfileTabAndPinPublication() async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == "deferred" })
    var snapshot = try fixture.snapshot()
    let host = try RecordedCycleHost(fixture, snapshot)
    snapshot.types = [.tabs, .pinned]
    snapshot.links = JSMap(snapshot.links.compactMap { id, link in
      guard host.store.state.profiles[id] != nil, var fields = link.object else { return nil }
      fields["enabled"] = .bool(id == Settings.defaultProfileID)
      return (id, .object(fields))
    })
    let app = ScopeState()
    app.joined = true
    let profile = ScopeState()
    profile.joined = true
    snapshot.scopes = ["app": app.json, "p:primary": profile.json]
    snapshot.scopeRuntime = [:]
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let keys = SyncKeys(entropy: Data(repeating: 42, count: 32))
    let vault = SyncVault(folder: folder, keys: keys)
    for seq in 1...80 {
      let file = SnapshotFile(device: "peer", at: snapshot.now, vv: ["peer": Double(seq)], seen: [:], records: [:])
      _ = try vault.write(scope: "app", payload: Data(file.json.bookmarkText().utf8))
    }
    let checks = Mutex(0)
    let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: false, scanShouldYield: { _ in
      checks.withLock {
        $0 += 1
        return $0 == 13
      }
    })
    let metadata: JSONObject = ["v": 1, "enabled": true, "deviceId": .string(snapshot.device)]
    let recovery = try LegacySyncRecovery.load(document: metadata, deltas: [], batches: [], sealedPasswords: false, now: snapshot.now) { name, _, _ in
      name == LegacySyncRecovery.stateName ? .opened(["app": app.json]) : .missing
    }
    let journal = try #require(try NativeSyncJournal(recovery: recovery, keys: keys, enabled: true,
      read: { _ in .missing }, insertDurablyIfAbsent: { _, _ in true }))
    let result = try await runDurableSyncCycle(snapshot, host: host, transport: transport, journal: journal)
    let savedApp = ScopeState(json: try #require(result.scopes["app"]))
    let classified = savedApp.files.values.filter { $0.fingerprint != nil }.count
    #expect(classified < 80)
    let files = try await transport.read("p:primary", [])
    let records = try files.files.flatMap { _, payload in
      LogFile(json: try JSONValue.parseBookmark(payload)).ops.map(\.k)
    }
    #expect(records.contains("tabs:local"))
    #expect(records.contains { $0.jsStartsWith("pin:t:") })
  }

  @Test func joiningSkipsProfileIDsThatDecodeLossily() async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == "wire" })
    var snapshot = try fixture.snapshot()
    let host = try RecordedCycleHost(fixture, snapshot)
    let app = ScopeState()
    app.joined = true
    let bad = "prof:" + BookmarkString.encode(units: [0xD800])
    app.records[bad] = SyncRecord(h: "000000001.0000.remote", v: ["n": "Fixture", "d": true], o: Origin("remote", 1))
    snapshot.joining = true
    snapshot.links = [:]
    snapshot.scopes = ["app": app.json]
    snapshot.types = []
    snapshot.loadedEngines = []
    snapshot.listings = ["app": Listing(files: [], pending: [], damaged: [], present: [])]
    for (index, id) in host.store.state.profileOrder.enumerated() {
      snapshot.newProfileIDs[id] = "fixture\(index)"
    }
    let replay = try await replaySyncCycle(snapshot, host: host)
    let defaultID = Settings.defaultProfileID
    let assigned = replay.links[defaultID]?["syncId"]?.string
    #expect(assigned == snapshot.newProfileIDs[defaultID])
  }

  @Test func literalNativeTitlesAndDeviceNamesSurvivePublish() async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == "wire" })
    let snapshot = try fixture.snapshot()
    let literal = "\u{f0000}\u{f0001}"
    #expect(snapshot.deviceName.jsEquals("Fixture " + literal))
    let host = try RecordedCycleHost(fixture, snapshot)
    let openTab = host.store.state.tabs.values.first { $0.url == "https://open.example/" }
    guard let tab = openTab else { Issue.record("Open fixture tab missing"); return }
    #expect(tab.title.jsEquals("Open " + literal))
    let replay = try await replaySyncCycle(snapshot, host: host)
    guard let expectedBase = fixture.expected["state"]?["p:primary"]?["base"]?["tabs:local"]?.string else {
      throw SyncError(description: "Missing frozen canonical base for tabs:local")
    }
    let expectedTabs = try JSONValue.parse(BookmarkString.display(expectedBase))
    let expectedDevice: JSONValue = ["n": .string(snapshot.deviceName)]
    for (scope, key, expected) in [("app", "dev:local", expectedDevice), ("p:primary", "tabs:local", expectedTabs)] {
      guard let record = replay.scopes[scope]?["base"]?[key]?.string else {
        throw SyncError(description: "Missing replay canonical base for \(key)")
      }
      let exactBase = record.utf8.elementsEqual(syncCanonical(expected).utf8)
      #expect(exactBase, "Canonical base differs for \(key)")
      var matchedWrite = false
      var matchedJournal = false
      func matches(_ file: String) throws -> Bool {
        let decoded = try JSONValue.parseBookmark(file)
        guard let value = decoded["ops"]?.array?.first(where: { $0["k"] == .string(key) })?["v"] else { return false }
        return BookmarkWire.canonicalBookmark(value).utf8.elementsEqual(syncCanonical(expected).utf8)
      }
      for effect in replay.effects {
        switch effect {
        case let .write(writtenScope, _, payload) where writtenScope == scope:
          if try matches(payload) { matchedWrite = true }
        case let .journal(writtenScope, batches) where writtenScope == scope:
          for batch in batches where try matches(batch) { matchedJournal = true }
        default: break
        }
      }
      #expect(matchedWrite, "Published log differs for \(key)")
      #expect(matchedJournal, "Journal differs for \(key)")
    }
  }

  @Test(arguments: ["wire", "sealed-retry"])
  func everyScopeExtractorPreservesLiteralNativeStrings(mode: String) async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == mode })
    let snapshot = try fixture.snapshot()
    let host = try RecordedCycleHost(fixture, snapshot)
    let passwords = host.passwords(profile: "default", engine: "", syncID: "")
    let extensions = host.extensions(profile: "default", engine: "")
    defer { withExtendedLifetime((passwords, extensions)) {} }
    let replay = try await replaySyncCycle(snapshot, host: host)
    if let ledger = passwords as? LedgerPasswordsAdapter {
      _ = await ledger.state.withLock { $0.writing }.value
    }
    let marker = "\u{f0000}\u{f0001}"
    func logOps(_ text: String) throws -> [JSONValue] {
      let file = try JSONValue.parseBookmark(text)
      return file["kind"] == "log" ? file["ops"]?.array ?? [] : []
    }
    var writes = JSMap<[JSONValue]>()
    var journals = JSMap<[JSONValue]>()
    for effect in replay.effects {
      switch effect {
      case let .write(scope, _, text): writes[scope] = try (writes[scope] ?? []) + logOps(text)
      case let .journal(scope, batches): journals[scope] = try (journals[scope] ?? []) + batches.flatMap(logOps)
      default: break
      }
    }
    var exercised = Set<String>()
    for effect in fixture.expected["effects"]?.array ?? [] {
      guard let scope = effect["write"]?.string.map(BookmarkString.display), let file = effect["payload"]?.string else { continue }
      for expected in try logOps(BookmarkString.display(file)) where expected.bookmarkText().contains(marker) {
        guard let key = expected["k"]?.string else { throw SyncError(description: "Synthetic log operation is missing its key") }
        let prefix = String(key.prefix { $0 != ":" })
        exercised.insert(prefix)
        let writeMatches = writes[scope]?.contains { $0 == expected } == true
        let journalMatches = journals[scope]?.contains { $0 == expected } == true
        #expect(writeMatches, "Literal wire write differs for \(prefix)")
        #expect(journalMatches, "Literal wire journal differs for \(prefix)")
        if let value = expected["v"], !value.isNull {
          let recorded = fixture.expected["state"]?[BookmarkString.encode(scope)]?["base"]?[key]?.string.map(BookmarkString.display)
          let actual = replay.scopes[scope]?["base"]?[key]?.string
          let sameBase = actual.map(JSKey.init) == recorded.map(JSKey.init)
          #expect(sameBase, "Literal wire base differs for \(prefix)")
        }
      }
    }
    let prefixes: Set<String> = mode == "wire"
      ? ["set", "prof", "pth", "share", "dev", "pin", "pinrow", "pord", "pgc", "pgh", "tilefold", "bm", "h", "tabs", "pw", "devmode", "ext"]
      : ["pw"]
    #expect(exercised == prefixes)
    if mode == "wire" {
      let receivedProfile = host.store.state.profiles["default"]?.name.jsEquals("Remote Profile " + marker) == true
      let receivedHistory = host.entries.contains { $0["title"]?.string?.jsEquals("New visit" + marker) == true }
      let receivedPassword = host.loginRows.contains { $0["password"]?.string?.jsEquals("fixture-remote" + marker) == true }
      #expect(receivedProfile)
      #expect(receivedHistory)
      #expect(receivedPassword)
    }
  }

  @Test(arguments: [false, true])
  func incompletePullDefersRemovalAndDropsStaleConfirmation(stale: Bool) async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == "fact" })
    var snapshot = try fixture.snapshot()
    snapshot.listings["app"]?.pending.append("downloading")
    snapshot.listings["app"]?.present.append("downloading")
    if stale {
      snapshot.profileRemovals = [.init(root: "orphan", ids: ["orphan"], stamps: ["orphan": "older"])]
    }
    let host = try RecordedCycleHost(fixture, snapshot)
    let result = try await replaySyncCycle(snapshot, host: host)
    let value = try #require(result.scopes["app"]?["records"]?["prof:orphan"]?["v"])
    #expect(!value.isNull)
    #expect(result.profileRemovals.count == (stale ? 0 : 1))
  }

  @Test func disabledBookmarksAndPasswordsAreNeverRead() async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == "fact" })
    var snapshot = try fixture.snapshot()
    snapshot.types.subtract([.bookmarks, .passwords])
    let host = try RecordedCycleHost(fixture, snapshot)
    let result = try await replaySyncCycle(snapshot, host: host)
    #expect(result.completed)
    #expect(host.bookmarkReads == 0)
    #expect(!host.hostCalls.contains { $0["kind"] == "readMarked" || $0["kind"] == "readLogins" })
  }

  @Test func replacementBookmarkWriterMustCheckpointTheSameLinks() async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == "fact" })
    var snapshot = try fixture.snapshot()
    let host = try RecordedCycleHost(fixture, snapshot)
    let first = try await replaySyncCycle(snapshot, host: host)
    #expect(first.completed)
    snapshot.links = first.links
    snapshot.scopes = first.scopes
    snapshot.clock = first.clock
    snapshot.retired = first.retired
    snapshot.profileRemovals = first.profileRemovals
    snapshot.bookmarkLinkCheckpoint = first.bookmarkLinkCheckpoint
    host.calls.removeAll()
    host.binding = .init(engine: host.binding.engine, generation: 8, link: host.binding.link)
    let second = try await replaySyncCycle(snapshot, host: host)
    #expect(!second.completed)
    let refusals = host.hostCalls.filter { $0["kind"] == "bookmarkLinks" && $0["ok"] == false }
    #expect(refusals.count == 2)
    let sameLinks = refusals.first?["links"] == first.bookmarkLinkCheckpoint.map { jsonStrings($0.links) }
    #expect(sameLinks)
  }

  @Test func historyRefusalReturnsWhileTheDeleteIsOutstanding() async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == "history-refused" })
    let snapshot = try fixture.snapshot()
    let host = try RecordedCycleHost(fixture, snapshot, suspendHistoryDelete: true)
    let initialEntries = host.entries
    let gate = try #require(host.historyFixture.deleteGate)
    let deadline = Task {
      try await Task.sleep(for: .seconds(10))
      Issue.record("History apply waited for an unrelated engine receipt")
      gate.continuation.finish()
    }
    defer {
      deadline.cancel()
      gate.continuation.finish()
    }
    let replay = try await replaySyncCycle(snapshot, host: host)
    let calls = host.hostCalls.compactMap { $0["kind"]?.string }
    #expect(calls.filter { $0.jsStartsWith("history") } == ["historyDelete", "historyAdd"])
    #expect(strings(replay.scopes["p:primary"]?["unapplied"]).filter { $0.jsStartsWith("h:") }.count == 2)
    gate.continuation.finish()
    let end = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < end, !host.hostCalls.contains(where: { $0["kind"] == "historyDeleteFinished" }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(host.hostCalls.contains { $0["kind"] == "historyDeleteFinished" })
    let replicaUnchanged = adapterDifference(.array(host.entries), .array(initialEntries)) == nil
    #expect(replicaUnchanged)
  }

  @Test func cancelledHistoryApplyRetainsUnappliedKeysAndReplica() async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == "history-refused" })
    let snapshot = try fixture.snapshot()
    let submitted = AsyncStream<Void>.makeStream()
    let receipt = AsyncStream<Void>.makeStream()
    let queue = HistoryCommandQueue { _, _ in
      submitted.continuation.yield(())
      return Task {
        for await _ in receipt.stream {}
        throw SyncError(description: "Synthetic history receipt refused")
      }
    }
    let deadline = Task {
      try await Task.sleep(for: .seconds(10))
      Issue.record("History apply missed its submission deadline")
      submitted.continuation.finish()
      receipt.continuation.finish()
    }
    defer {
      deadline.cancel()
      submitted.continuation.finish()
      receipt.continuation.finish()
    }
    let apply = Task {
      let host = try RecordedCycleHost(fixture, snapshot)
      let initialEntries = host.entries
      let adapter = HistoryAdapter(store: host.store, host: host, profileId: "default", now: { snapshot.now }, commands: queue)
      let state = ScopeState()
      let key = "h:https://cancelled.example/"
      state.records[key] = SyncRecord(h: formatHLC(snapshot.now, 0, "peer"),
        v: ["t": "Cancelled visit", "n": 1, "vt": [.number(snapshot.now)]], o: Origin("peer", 1))
      let unapplied = await applyAdapter(state, adapter, OrderedSet([key]), snapshot.now, 0, true, nil)
      let historyHeld = unapplied == [key] && state.base[key] == nil
      #expect(historyHeld)
      let replicaUnchanged = adapterDifference(.array(host.entries), .array(initialEntries)) == nil
      #expect(replicaUnchanged)
    }
    var submission = submitted.stream.makeAsyncIterator()
    let receivedSubmission = await submission.next() != nil
    #expect(receivedSubmission)
    apply.cancel()
    try await apply.value
  }

  @Test func releasingScenarioAlsoReleasesItsAdapterHosts() throws {
    for mode in ["legacy-written", "sealed-retry"] {
      let fixture = try #require(FrozenCycleCase.load().first { $0.description == mode })
      weak var released: RecordedCycleHost?
      do {
        let host = try RecordedCycleHost(fixture, fixture.snapshot())
        released = host
        _ = host.passwords(profile: "default", engine: "", syncID: "")
        _ = host.extensions(profile: "default", engine: "")
      }
      let hostReleased = released == nil
      #expect(hostReleased, Comment(rawValue: mode))
    }
  }
}

private final class CollisionPasswordHost: PasswordsHost {
  struct State {
    var login: JSONValue?
    var replacements = 0
    var deletes = 0
    var saves = 0
  }

  let state: Mutex<State>
  let failSave: Bool

  init(login: JSONValue, failSave: Bool) {
    state = Mutex(State(login: login))
    self.failSave = failSave
  }

  func engineProfile(_ profileId: String) -> String { profileId }
  func readLogins(_ engineProfile: String) async throws -> JSONValue? {
    .array(state.withLock { [$0.login].compactMap { $0 } })
  }

  func replacePassword(_ engine: String, _ origin: String, _ username: String, _ expected: String, _ replacement: String) async throws -> Bool {
    state.withLock {
      $0.replacements += 1
      guard !failSave, $0.login?["origin"] == .string(origin), $0.login?["username"] == .string(username),
        $0.login?["password"] == .string(expected) else { return false }
      $0.login = ["origin": .string(origin), "username": .string(username), "password": .string(replacement), "created": 1]
      return true
    }
  }

  func savePassword(_ profile: String, _ origin: JSONValue?, _ user: JSONValue?, _ password: JSONValue?) async throws -> JSONValue? {
    state.withLock {
      $0.saves += 1
      if !failSave { $0.login = ["origin": origin ?? .null, "username": user ?? .null, "password": password ?? .null, "created": 1] }
    }
    return .bool(!failSave)
  }

  func deletePassword(_ profile: String, _ origin: String, _ username: String) async throws -> JSONValue? {
    state.withLock {
      $0.deletes += 1
      if $0.login?["origin"]?.string?.jsEquals(origin) == true,
        $0.login?["username"]?.string?.jsEquals(username) == true
      {
        $0.login = nil
      }
    }
    return true
  }

  func sleep(_ ms: Double) async {}
}

extension NativeCycleTests {
  @Test(arguments: ["base-only-tombstone", "live-tombstone", "live-record", "refused-save", "representable-refused-save"])
  func malformedPasswordKeyCannotOverwriteOrDeleteOtherLogin(mode: String) async throws {
    let oracle = try #require(FrozenCycleCase.load().first {
      $0.description == "password-key-probe" && $0.input["scenario"]?.string == mode
    }?.expected)
    let origin = "https://collision.example"
    let localUser = "\u{FFFD}"
    let loneUser = BookmarkString.encode(units: [0xD800])
    let localKey = "pw:\(origin)\n\(localUser)"
    let loneKey = "pw:\(origin)\n" + loneUser
    let original: JSONValue = ["origin": .string(origin), "username": .string(localUser), "password": "synthetic-original", "created": 1]
    let agreed: JSONValue = ["o": .string(origin), "u": .string(localUser), "p": "synthetic-original"]
    let base = BookmarkWire.canonical(agreed, enabled: true)
    let host = CollisionPasswordHost(login: original, failSave: mode.hasSuffix("refused-save"))
    let adapter = NativeStringAdapter(PasswordsAdapter(host: host, profileId: "default", forced: { true }, now: { 1000 }))
    let state = ScopeState()
    state.bookmarkWire = true
    state.base[localKey] = base
    if mode != "base-only-tombstone" {
      state.records[localKey] = SyncRecord(h: "1", v: agreed, o: Origin("local", 1))
    }
    let representable = mode == "representable-refused-save"
    let incoming = representable ? localKey : loneKey
    let value: JSONValue = mode.hasSuffix("tombstone") ? .null : [
      "o": .string(origin), "u": .string(representable ? localUser : loneUser), "p": "synthetic-peer",
    ]
    state.records[incoming] = SyncRecord(h: "2", v: value, o: Origin("peer", 1))
    for writtenOnly in [true, false] {
      let left = await applyAdapter(state, adapter, OrderedSet([incoming]), 1000, 1e12, writtenOnly, nil)
      let isUnapplied = left.map(JSKey.init) == [JSKey(incoming)]
      let basePreserved = state.base[localKey] == base && state.base[loneKey] == nil
      let result = host.state.withLock { $0 }
      let loginPreserved = result.login == original
      #expect(isUnapplied)
      #expect(basePreserved)
      #expect(result.deletes == 0)
      #expect(result.saves == 0)
      #expect(result.replacements == (representable ? (writtenOnly ? 1 : 2) : 0))
      if representable {
        #expect(loginPreserved)
        #expect(oracle["preserved"] == false)
        #expect(oracle["unapplied"] == true)
        #expect(oracle["deletes"] == 1)
        #expect(oracle["saves"] == 1)
        continue
      }
      #expect(loginPreserved == oracle["preserved"]?.bool)
      #expect(oracle["unapplied"]?.bool == (mode == "refused-save"))
    }
  }
}

private func expectedAtNativeKeyBoundary(_ fixture: FrozenCycleCase) throws -> JSONValue {
  guard ["wrapped-keys", "wrapped-ledger"].contains(fixture.description) else { return fixture.expected }
  var expected = try #require(fixture.expected.object)
  var scopes = try #require(expected["state"]?.object)
  let wrappedPrefixes: Set<String> = ["set:", "share:", "pth:", "pw:", "devmode:", "ext:"]
  var prefixes = Set<String>()
  let intents = try (expected["intents"]?.array ?? []).map { intent -> JSONValue in
    let prefix = try #require(intent["prefix"]?.string)
    guard wrappedPrefixes.contains(prefix) else { return intent }
    let changed = strings(intent["changed"])
    let malformed = changed.filter { !BookmarkString.encode(BookmarkString.display($0)).jsEquals($0) }
    guard !malformed.isEmpty else { return intent }
    try #require(malformed.count == 1)
    let scope = try #require(intent["scope"]?.string)
    prefixes.insert(prefix)
    var state = try #require(scopes[scope]?.object)
    var base = try #require(state["base"]?.object)
    let previous = strings(state["unapplied"])
    let key = malformed[0]
    let sealed = fixture.description == "wrapped-ledger"
    let jsLeftUnapplied = previous.contains { $0.jsEquals(key) }
    #expect(jsLeftUnapplied == sealed)
    if !sealed {
      base.removeValue(forKey: key)
      state["base"] = .object(base)
      state["unapplied"] = JSONValue(previous + [key])
    }
    scopes[scope] = .object(state)
    let jsOutcome = try #require(intent["result"])
    let written = jsOutcome["written"].map { Set(strings($0).map(JSKey.init)) }
    let refused = Set(strings(jsOutcome["refused"]).map(JSKey.init))
    let pending = changed.filter { candidate in
      candidate.jsEquals(key) || refused.contains(JSKey(candidate)) || written?.contains(JSKey(candidate)) == false
    }
    var nativeIntent = try #require(intent.object)
    nativeIntent["result"] = ["refused": JSONValue(pending)]
    return .object(nativeIntent)
  }
  #expect(prefixes == (fixture.description == "wrapped-ledger" ? ["pw:"] : wrappedPrefixes))
  expected["state"] = .object(scopes)
  expected["intents"] = .array(intents)
  let calls = expected["hostCalls"]?.array ?? []
  let nativeCalls = calls.filter { call in
    let key: String?
    if fixture.description == "wrapped-ledger", call["kind"] == "saveSealed" {
      key = call["username"]?.string
    } else if fixture.description == "wrapped-keys", call["kind"] == "extensionOffer" {
      key = call["id"]?.string
    } else {
      key = nil
    }
    guard let key else { return true }
    return BookmarkString.encode(BookmarkString.display(key)).jsEquals(key)
  }
  #expect(nativeCalls.count == calls.count - 1)
  expected["hostCalls"] = .array(nativeCalls)
  return .object(expected)
}

private final class WireKeyProbeAdapter: SyncAdapter {
  let prefix = "test:"
  var outcome: ApplyOutcome = .applied
  var refusal: ApplyRefusal?
  var received: [String] = []
  var visibleKeys: [String] = []
  var agreed: [String] = []
  var ignore: ((String) -> Bool)?

  func extract(_ context: ExtractContext) async throws -> Extraction? {
    agreed = context.agreedKeys()
    return Extraction(values: [], ignore: ignore, republish: { _ in true })
  }

  func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    try await applyKeys(visible, changed, base, records) != .failed
  }

  func applyKeys(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> ApplyOutcome {
    received = changed
    visibleKeys = visible.map(\.key)
    if let refusal { throw refusal }
    return outcome
  }
}

extension NativeCycleTests {
  @Test(arguments: [true, false])
  func mixedWireKeysKeepExactIdentityAndMapPartialReceipts(writtenOnly: Bool) async {
    let replacement = "test:\u{FFFD}"
    let nativeLiteral = "test:\u{F0000}\u{F0001}"
    let literal = BookmarkString.encode(nativeLiteral)
    let lone = BookmarkString.encode(units: Array("test:".utf16) + [0xD800])
    let other = "test:other"
    let probe = WireKeyProbeAdapter()
    let adapter = NativeStringAdapter(probe)
    let state = ScopeState()
    state.bookmarkWire = true
    for key in [replacement, lone, literal, other] {
      state.records[key] = SyncRecord(h: "1", v: true, o: Origin("peer", 1))
    }
    probe.outcome = .written([nativeLiteral, replacement, "test:unsubmitted"])
    let changed = OrderedSet([lone, literal, replacement, other])
    let pending = await applyAdapter(state, adapter, changed, 1000, 1e12, writtenOnly, nil)
    #expect(pending.map(JSKey.init) == (writtenOnly ? [lone, other] : [lone]).map(JSKey.init))
    #expect(probe.received.map(JSKey.init) == [nativeLiteral, replacement, other].map(JSKey.init))
    #expect(probe.visibleKeys.map(JSKey.init) == [replacement, nativeLiteral, other].map(JSKey.init))
    #expect(state.base[literal] != nil)
    #expect(state.base[replacement] != nil)
    #expect(state.base[lone] == nil)
    probe.refusal = ApplyRefusal([nativeLiteral, "test:unsubmitted"])
    let refused = await applyAdapter(state, adapter, changed, 1000, 1e12, writtenOnly, nil)
    #expect(refused.map(JSKey.init) == [lone, literal].map(JSKey.init))
  }

  @Test(arguments: [true, false])
  func extractionLookupsAndCallbacksDoNotDecodeMalformedKeys(hasIgnore: Bool) async throws {
    let replacement = "test:\u{FFFD}"
    let lone = BookmarkString.encode(units: Array("test:".utf16) + [0xD800])
    let probe = WireKeyProbeAdapter()
    if hasIgnore { probe.ignore = { _ in false } }
    let adapter = NativeStringAdapter(probe)
    let extraction = try await adapter.extract(ExtractContext(
      base: { _ in nil }, queued: { _ in false }, now: 1000, known: { _ in false }, remote: { _ in nil }, stamp: { _ in nil },
      agreedKeys: { [lone, replacement] }))
    #expect(probe.agreed.map(JSKey.init) == [JSKey(replacement)])
    #expect(extraction?.ignore?(lone) == true)
    #expect(extraction?.republish?(lone) == false)
    #expect(extraction?.ignore?(replacement) == false)
    #expect(extraction?.republish?(replacement) == true)
    let state = ScopeState()
    state.bookmarkWire = true
    state.base[lone] = "true"
    let stamp = Clock(device: "peer", now: { 900 }).tick()
    state.records[lone] = SyncRecord(h: stamp, v: true, o: Origin("peer", 1))
    let published = try await publish(state, [adapter], Clock(device: "local", now: { 1000 }), "local", 1000)
    #expect(published.isEmpty)
    #expect(state.base[lone] != nil)
  }
}

private actor LosePublicationReceipt: SyncTransport {
  let folder: NativeSyncFolderTransport

  init(_ folder: NativeSyncFolderTransport) { self.folder = folder }

  func read(_ scope: String, _ known: [String]) async throws -> Listing { try await folder.read(scope, known) }

  func write(_ scope: String, _ payload: String) async throws -> String {
    _ = try await folder.write(scope, payload)
    throw NativeSyncFolderTransport.Failure.writeRefused
  }

  func remove(_ scope: String, _ ids: [String]) async throws { try await folder.remove(scope, ids) }
}

extension NativeCycleTests {
  @Test(arguments: [false, true])
  func durableCycleRecoversALostFolderReceiptBeforeCheckpointing(_ guarded: Bool) async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == "wire" })
    var snapshot = try fixture.snapshot()
    let host = try RecordedCycleHost(fixture, snapshot)
    let temp = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
      ?? FileManager.default.temporaryDirectory
    let directory = temp.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let cloud = directory.appending(path: "cloud", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let entropy = Data(repeating: 17, count: 32)
    let keys = SyncKeys(entropy: entropy)
    try SyncVault(folder: cloud, keys: keys).createChain()
    let folder = NativeSyncFolderTransport(folder: cloud, keys: keys, sealedPasswords: true)
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    let journals = try LocalDocuments.JournalFiles(directory: directory)

    snapshot.types = []
    snapshot.joining = false
    snapshot.retiring = false
    snapshot.clock = nil
    snapshot.scopeRuntime = [:]
    snapshot.profileRemovals = []
    snapshot.links = try snapshot.links.mapValues { ["syncId": try #require($0["syncId"]), "enabled": false] }
    let app = ScopeState()
    app.joined = true
    snapshot.scopes = ["app": app.json]
    for link in snapshot.links.values {
      snapshot.scopes[BookmarkString.encode("p:\(syncIdOf(link))")] = ScopeState().json
    }
    let initial: JSONObject = [
      "v": 1, "enabled": true, "deviceId": .string(snapshot.device), "folder": .string(cloud.path),
      "profiles": BookmarkWire.fromNative(.object(snapshot.links)),
    ]
    let metadata = JSONValue.object(initial).bookmarkText()
    let saved = try LocalDocuments.seal(JSONValue.object(snapshot.scopes).bookmarkText(), .state, keys: keys).base64EncodedString()
    try files.insert(Data(metadata.utf8), at: "sync.json")
    try files.insert(Data(saved.utf8), at: LegacySyncRecovery.stateName)

    let unacknowledged = LosePublicationReceipt(folder)
    func recover(_ batches: [String]) throws -> LegacySyncRecovery {
      try LegacySyncRecovery.load(document: initial, deltas: [], batches: batches, sealedPasswords: true, now: snapshot.now) { name, kind, part in
        let text: String? = switch name {
        case LegacySyncRecovery.stateName: saved
        case LegacySyncRecovery.journalName: nil
        default: try journals.read(name)
        }
        return LegacySyncLocalRead(text.map(DocumentRead.contents) ?? .missing, kind: kind, part: part, sealedPasswords: true, keys: keys)
      }
    }

    let before = try recover([])
    let journal = try #require(try NativeSyncJournal(recovery: before, keys: keys, directory: directory, enabled: true))
    let firstLook = guarded ? try NativeSyncRecoveryMemory(before, now: snapshot.now) : nil
    await #expect(throws: NativeSyncJournal.Failure.refusedPublication) {
      try await runDurableSyncCycle(snapshot, host: host, transport: unacknowledged, journal: journal, recoveryMemory: firstLook)
    }
    let landed = try await folder.read("app", [])
    try #require(landed.present.count == 1)
    let unchanged = try files.read("sync.json") == Data(metadata.utf8)
    #expect(unchanged)
    let batches = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(LegacySyncRecovery.batchPrefix) }
    try #require(batches.count == 1)
    let recovered = try recover(batches)
    snapshot.scopes = try #require(recovered.document["scopes"]?.object)
    snapshot.clock = recovered.document["clock"]?.string
    let reopened = try #require(try NativeSyncJournal(recovery: recovered, keys: keys, directory: directory, enabled: true))
    let restartedLook = guarded ? try NativeSyncRecoveryMemory(recovered, now: snapshot.now) : nil
    let result = try await runDurableSyncCycle(snapshot, host: host, transport: folder, journal: reopened, recoveryMemory: restartedLook)
    #expect(result.recoveryMemory?.unverified.contains(JSKey("app")) == (guarded ? false : nil))
    let after = try await folder.read("app", [])
    let reusedPublication = after.present == landed.present
    #expect(reusedPublication)
    #expect(result.scopes["app"]?["seq"] == 1)
    #expect(result.scopes["app"]?["journal"] == nil)
    let hasLocalDevice = result.scopes["app"]?["records"]?["dev:" + snapshot.device]?["v"]?.object != nil
    #expect(hasLocalDevice)

    var document = recovered.document
    document["scopes"] = .object(result.scopes)
    document["clock"] = .string(result.clock)
    document["profiles"] = BookmarkWire.fromNative(.object(result.links))
    document["retired"] = BookmarkWire.fromNative(.object(result.retired.mapValues(JSONValue.number)))
    let receipt = try await NativeSyncCheckpointStorage.saveLiveCheckpoint(
      directory: directory, entropy: entropy, document: document, pruning: [:], pruningIsAnchored: { false }, sealedPasswords: true)
    let savedMetadata = try #require(try files.read("sync.json"))
    let cursor = try JSONValue.parseBookmark(savedMetadata, strictSyntax: true)["seqs"]?["app"]
    #expect(receipt.number == 1)
    #expect(cursor == 1)
  }
}

extension NativeCycleTests {
  @Test func pinChecksFollowLocalScopeAcrossDisableAndRelink() async throws {
    let fixture = try #require(FrozenCycleCase.load().first { $0.description == "deferred" })
    var snapshot = try fixture.snapshot()
    snapshot.nativeWorkspace = true
    snapshot.types = [.pinned]
    let empty = Listing(files: [], pending: [], damaged: [], present: [])
    snapshot.listings = ["app": empty, "p:primary": empty, "p:replacement": empty]
    snapshot.scopes = [:]
    snapshot.scopeRuntime = [:]
    let host = try RecordedCycleHost(fixture, snapshot)
    snapshot.links = snapshot.links.filter { id, _ in host.store.state.profiles[id] != nil }
    for id in snapshot.links.keys {
      var link = try #require(snapshot.links[id]?.object)
      link["enabled"] = .bool(id == "default")
      snapshot.links[id] = .object(link)
    }
    let first = try await replaySyncCycle(snapshot, host: host)
    #expect(first.scopes["p:primary"]?["pinKeysChecked"] == true)
    #expect(host.store.state.pinSync["default"]?["pinScope"] == "primary")
    snapshot.scopes = first.scopes
    snapshot.links["default"] = ["enabled": false, "syncId": "primary"]
    try host.store.transact { session in
      session.update { state in
        state.pinChoices["default"] = ["remove:offline": 42]
      }
    }
    let paused = try await replaySyncCycle(snapshot, host: host)
    #expect(paused.scopes["p:primary"]?["pinKeysChecked"] == true)
    #expect(host.store.state.pinChoices["default"]?["remove:offline"] == 42)
    snapshot.scopes = paused.scopes
    snapshot.links["default"] = ["enabled": true, "syncId": "primary"]
    let resumed = try await replaySyncCycle(snapshot, host: host)
    #expect(resumed.scopes["p:primary"]?["pinKeysChecked"] == true)
    #expect(host.store.state.pinChoices["default"]?["remove:offline"] == nil)
    try host.store.transact { session in
      session.update { state in
        state.pinChoices["default"] = ["remove:former": 43]
      }
    }
    snapshot.links["default"] = ["enabled": true, "syncId": "replacement"]
    snapshot.scopes = [:]
    let replacement = try await replaySyncCycle(snapshot, host: host)
    #expect(replacement.scopes["p:replacement"]?["pinKeysChecked"] == true)
    #expect(host.store.state.pinSync["default"]?["pinScope"] == "replacement")
    #expect(host.store.state.pinChoices["default"]?["remove:former"] == nil)
    #expect(replacement.scopes["p:replacement"]?["records"]?["pin:t:former"] == nil)
  }
}
