import Foundation
import SolaraModel
import SolaraSync
import Testing

final class ExtensionFolder: @unchecked Sendable {
  var files = OrderedDict<String, String>()
  var duringPull: (() -> Void)?
  var counter = 0
  var now: Double = 1_000_000
  var store = OrderedDict<String, (version: String, fingerprint: String)>()

  init() {
    store["a".repeated(32)] = ("1.0", "tabs")
    store["b".repeated(32)] = ("2.0", "storage")
    store["c".repeated(32)] = ("3.0", "all-hosts")
  }
}

extension String {
  func repeated(_ count: Int) -> String { String(repeating: self, count: count) }
}

struct InstalledEntry {
  var id: String
  var syncable: Bool?
  var version: String?
  var fingerprint: String?
  var approved: Bool?
  var userDisabled: Bool?
  var incognito: Bool?
  var pinned: Bool?

  mutating func assign(_ fields: JSONObject) {
    for (key, value) in fields {
      switch key {
      case "id": id = value.string ?? id
      case "syncable": syncable = value.bool
      case "version": version = value.string
      case "fingerprint": fingerprint = value.string
      case "approved": approved = value.bool
      case "userDisabled": userDisabled = value.bool
      case "incognito": incognito = value.bool
      case "pinned": pinned = value.bool
      default: break
      }
    }
  }

  var local: LocalExtension {
    LocalExtension(
      id: id, syncable: syncable ?? false, version: version, approved: approved, fingerprint: fingerprint, userDisabled: userDisabled, incognito: incognito,
      pinned: pinned)
  }

  var json: JSONValue {
    var out = JSONObject()
    out["id"] = .string(id)
    if let syncable { out["syncable"] = .bool(syncable) }
    if let version { out["version"] = .string(version) }
    if let fingerprint { out["fingerprint"] = .string(fingerprint) }
    if let approved { out["approved"] = .bool(approved) }
    if let userDisabled { out["userDisabled"] = .bool(userDisabled) }
    if let incognito { out["incognito"] = .bool(incognito) }
    if let pinned { out["pinned"] = .bool(pinned) }
    return .object(out)
  }
}

func changeJSON(_ change: ExtensionChange) -> JSONValue {
  switch change {
  case .cancel(let id): return ["kind": "cancel", "id": .string(id)]
  case .reconcile(let id, let on, let pin):
    var record = JSONObject()
    record["on"] = on.map(JSONValue.bool)
    record["pin"] = pin.map(JSONValue.bool)
    return ["kind": "reconcile", "id": .string(id), "record": .object(record)]
  }
}

final class FakeChrome: @unchecked Sendable {
  let folder: ExtensionFolder
  let mac: String
  let trace: Trace
  var installed = OrderedDict<String, InstalledEntry>()
  var pending = OrderedDict<String, ExtensionChange>()
  var intents = JSMap<ExtensionIntent>()
  var generation: Double = 0
  var offers: [String] = []
  var ready = true
  var settling: [String] = []
  var queued: [String] = []
  var failing = false

  init(folder: ExtensionFolder, mac: String, trace: Trace) {
    self.folder = folder
    self.mac = mac
    self.trace = trace
  }

  func userInstall(_ id: String, _ extra: JSONObject) {
    let s = folder.store[id]!
    var entry = InstalledEntry(
      id: id, syncable: true, version: s.version, fingerprint: s.fingerprint, approved: true, userDisabled: false, incognito: false, pinned: false)
    entry.assign(extra)
    installed[id] = entry
    generation += 1
    intents[id] = ExtensionIntent(kind: .installed, g: generation)
  }

  func userUninstall(_ id: String) {
    installed[id] = nil
    generation += 1
    intents[id] = ExtensionIntent(kind: .uninstalled, g: generation)
  }

  func finishInstalls() {
    pending = OrderedDict()
  }
}

final class FakeChromeHost: ExtensionsHost {
  let chrome: FakeChrome
  let nullRead: Bool

  init(_ chrome: FakeChrome, nullRead: Bool) {
    self.chrome = chrome
    self.nullRead = nullRead
  }

  func read() async throws -> LocalExtensions? {
    if nullRead { return nil }
    return LocalExtensions(
      ready: chrome.ready, extensions: chrome.installed.values.map(\.local), pending: chrome.pending.keys, settling: chrome.settling, queued: chrome.queued)
  }

  func change(_ change: ExtensionChange) async throws -> Bool {
    chrome.trace.push(["change": .string(chrome.mac), "value": changeJSON(change)])
    if chrome.failing { return false }
    switch change {
    case .cancel(let id):
      chrome.pending[id] = nil
      chrome.queued.removeAll { $0 == id }
      chrome.settling.removeAll { $0 == id }
    case .reconcile(let id, let on, let pin):
      var e = chrome.installed[id]!
      if let on { e.userDisabled = !on }
      if let pin { e.pinned = pin }
      chrome.installed[id] = e
    }
    return true
  }

  func intents() -> JSMap<ExtensionIntent> { chrome.intents }

  func settleIntents(_ published: JSMap<Double>) {
    for (id, g) in published where chrome.intents[id]?.g == g { chrome.intents.removeValue(forKey: id) }
  }

  func offers(_ ids: [String]) async {
    if chrome.offers != ids { chrome.trace.push(["offers": .string(chrome.mac), "ids": JSONValue(ids)]) }
    chrome.offers = ids
  }
}

final class OtherAdapter: SyncAdapter {
  let prefix = "x:"
  let key: String

  init(device: String) { key = "x:\(device)" }

  func extract(_ context: ExtractContext) async throws -> Extraction? {
    let key = key
    return Extraction(values: [(key, 1)], ignore: { $0 != key })
  }

  func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? { true }
}

struct ExtensionTransport: SyncTransport, @unchecked Sendable {
  let folder: ExtensionFolder
  let mac: String
  let trace: Trace

  func write(_ scope: String, _ payload: String) async throws -> String {
    folder.counter += 1
    let id = "f\(folder.counter)"
    folder.files[id] = payload
    trace.push(["write": .string(mac), "id": .string(id), "payload": .string(payload)])
    return id
  }

  func read(_ scope: String, _ known: [String]) async throws -> Listing {
    folder.duringPull?()
    folder.duringPull = nil
    let knownSet = Set(known)
    return Listing(
      files: folder.files.filter { !knownSet.contains($0.key) }.map { ($0.key, $0.value) }, pending: [], damaged: [], present: folder.files.keys)
  }

  func remove(_ scope: String, _ ids: [String]) async throws {
    trace.push(["remove": .string(mac), "ids": JSONValue(ids)])
    for id in ids { folder.files[id] = nil }
  }
}

final class Mac: @unchecked Sendable {
  let id: String
  let folder: ExtensionFolder
  let trace: Trace
  let chrome: FakeChrome
  var state = ScopeState()
  var clock: Clock!
  var adapter: ExtensionsAdapter
  var legacy = false
  var hold = false

  init(id: String, folder: ExtensionFolder, joining: Bool, trace: Trace) {
    self.id = id
    self.folder = folder
    self.trace = trace
    chrome = FakeChrome(folder: folder, mac: id, trace: trace)
    adapter = ExtensionsAdapter(host: FakeChromeHost(chrome, nullRead: false))
    clock = Clock(device: id, now: { [unowned folder] in folder.now })
    if joining { state.awaitRemote = true } else { state.joined = true }
  }

  var transport: ExtensionTransport { ExtensionTransport(folder: folder, mac: id, trace: trace) }

  func sync(duringPull: (() -> Void)? = nil) async {
    folder.now += 10
    do {
      let adapters: [SyncAdapter] = legacy ? [OtherAdapter(device: id)] : [adapter, OtherAdapter(device: id)]
      let folder = folder
      folder.duringPull = duringPull
      let result = try await syncScope(scope: "p", state: state, transport: transport, adapters: adapters, clock: clock, device: id, now: { folder.now })
      if !legacy { try await adapter.reconcile(visible(state, "ext:"), folder.now) { self.state.records[$0]?.h } }
      trace.push(["sync": .string(id), "result": resultJSON(result)])
    } catch {
      trace.push(["sync": .string(id), "error": .string("\(error)")])
    }
    if !hold { chrome.finishInstalls() }
  }

  func inject(_ key: String, _ value: JSONValue) {
    let h = clock.tick()
    state.records[key] = SyncRecord(h: h, v: value, o: Origin(id, state.seq + 1))
    state.outbox.append(Op(k: key, h: h, v: value))
  }

  func record() -> JSONValue {
    var intents = JSONObject()
    for (id, intent) in chrome.intents { intents[id] = ["kind": .string(intent.kind.rawValue), "g": .number(intent.g)] }
    return [
      "mac": .string(id), "state": .string(syncCanonical(state.json)), "installed": .string(syncCanonical(.array(chrome.installed.values.map(\.json)))),
      "pending": JSONValue(chrome.pending.keys), "queued": JSONValue(chrome.queued), "intents": .object(intents), "clock": .string(clock.last),
    ]
  }
}

func runExtensionScenario(_ script: JSONValue) async throws -> [JSONValue] {
  let trace = Trace()
  let folder = ExtensionFolder()
  var macs = OrderedDict<String, Mac>()
  for (id, joining) in script["macs"]?.object ?? [:] { macs[id] = Mac(id: id, folder: folder, joining: joining.truthy, trace: trace) }
  for step in script["steps"]?.array ?? [] {
    let m = step["mac"]?.string.flatMap { macs[$0] }
    let id = step["id"]?.string ?? ""
    switch step["op"]?.string ?? "" {
    case "install": m!.chrome.userInstall(id, step["extra"]?.object ?? [:])
    case "uninstall": m!.chrome.userUninstall(id)
    case "edit": m!.chrome.installed[id]?.assign(step["fields"]?.object ?? [:])
    case "put":
      var entry = InstalledEntry(id: id)
      entry.assign(step["entry"]?.object ?? [:])
      m!.chrome.installed[id] = entry
    case "clearIntents": m!.chrome.intents = JSMap()
    case "store": folder.store[id] = (step["version"]?.string ?? "", step["fingerprint"]?.string ?? "")
    case "chrome":
      let value = step["value"] ?? .null
      switch step["field"]?.string ?? "" {
      case "ready": m!.chrome.ready = value.truthy
      case "failing": m!.chrome.failing = value.truthy
      case "settling": m!.chrome.settling = value.array?.compactMap(\.string) ?? []
      case "queued": m!.chrome.queued = value.array?.compactMap(\.string) ?? []
      default: throw TransportError(description: "unknown chrome field")
      }
    case "hold": m!.hold = step["value"]?.truthy ?? false
    case "finish": m!.chrome.finishInstalls()
    case "clearPending": m!.chrome.pending = OrderedDict()
    case "adapter": m!.adapter = ExtensionsAdapter(host: FakeChromeHost(m!.chrome, nullRead: step["nullRead"]?.truthy ?? false))
    case "legacy": m!.legacy = step["value"]?.truthy ?? false
    case "inject":
      m!.inject(step["key"]?.string ?? "", step["value"] ?? .null)
    case "compact":
      let mac = m!
      var options = ScopeOptions()
      options.pruneGrace = 0
      do {
        let result = try await compact(mac.state, mac.transport, "p", mac.id, folder.now, options, force: true)
        trace.push(["compact": .string(mac.id), "result": .bool(result)])
      } catch {
        trace.push(["compact": .string(mac.id), "error": .string("\(error)")])
      }
    case "advance": folder.now += step["ms"]?.number ?? 0
    case "sync": await m!.sync()
    default: throw TransportError(description: "unknown step")
    }
    trace.push(["step": step["op"] ?? .null, "macs": .array(macs.values.map { $0.record() })])
  }
  return trace.entries
}

@Suite struct ExtensionScenarioTests {
  @Test func everyExtensionScenarioMatchesItsTrace() async throws {
    let cases = try Scenarios.load("extensions")
    #expect(!cases.isEmpty)
    var bad = 0
    for (index, item) in cases.enumerated() {
      let got = try await runExtensionScenario(item["script"] ?? .null)
      if let diff = Scenarios.firstDifference(item["trace"]?.array ?? [], got) {
        bad += 1
        if bad <= 5 { Issue.record("scenario case \(index), trace entry \(diff) differs") }
      }
    }
    #expect(bad == 0, "\(bad) of \(cases.count) scenarios differ")
  }

  @Test func versionsCompareAsChromeOrdersThem() {
    #expect(compareVersions("1.10", "1.9") == 1)
    #expect(compareVersions("1.0", "1") == 0)
    #expect(compareVersions("2", "10") == -1)
    #expect(compareVersions("x.1", "0.1") == 0)
    #expect(compareVersions(" 3a", "3") == 0)
  }
}

@Suite struct ExtensionOfferTests {
  let id = "a".repeated(32)
  let folder = ExtensionFolder()
  let trace = Trace()
  var legacy: String { "ext:" + id }
  var install: String { "ext:i:" + id }

  func mac(_ name: String, joining: Bool = false) -> Mac {
    Mac(id: name, folder: folder, joining: joining, trace: trace)
  }

  @Test func offersSurviveRestartAndNeverCreateAManagerTarget() async throws {
    let a = mac("A"), b = mac("B", joining: true)
    a.chrome.userInstall(id, ["incognito": true])
    await a.sync()
    b.chrome.queued = [id]
    b.chrome.pending[id] = .cancel(id: id)
    b.hold = true
    await b.sync()
    #expect(b.chrome.queued.isEmpty && b.chrome.pending.isEmpty)
    #expect(b.chrome.offers == [id])
    a.chrome.installed[id]?.pinned = true
    a.chrome.installed[id]?.userDisabled = true
    await a.sync()
    b.adapter = ExtensionsAdapter(host: FakeChromeHost(b.chrome, nullRead: false))
    b.chrome.offers = []
    await b.sync()
    #expect(b.chrome.offers == [id])
    #expect(b.chrome.installed.isEmpty && b.chrome.pending.isEmpty)
    _ = try await compact(a.state, a.transport, "p", "A", folder.now, force: true)
    let c = mac("C", joining: true)
    await c.sync()
    #expect(c.chrome.offers == [id] && c.chrome.installed.isEmpty)
    b.chrome.userInstall(id, [:])
    await b.sync()
    #expect(b.chrome.offers.isEmpty && b.chrome.installed[id]?.incognito == false)
    #expect(!folder.files.values.contains { $0.contains("incognito") || $0.contains("\"inc\"") || $0.contains("tabs") })
  }

  @Test(arguments: [true, false]) func pinAndPowerMergeDuringPull(disabled: Bool) async {
    let a = mac("A"), b = mac("B", joining: true)
    a.chrome.userInstall(id, ["userDisabled": .bool(!disabled)])
    await a.sync()
    b.chrome.installed[id] = a.chrome.installed[id]
    await b.sync()
    a.chrome.installed[id]?.pinned = true
    await a.sync()
    await b.sync { b.chrome.installed[self.id]?.userDisabled = disabled }
    await a.sync()
    for m in [a, b] {
      #expect(m.chrome.installed[id]?.userDisabled == disabled)
      #expect(m.chrome.installed[id]?.pinned == true)
    }
    a.chrome.installed[id]?.userDisabled = !disabled
    await a.sync()
    await b.sync { b.chrome.installed[self.id]?.pinned = false }
    await a.sync()
    for m in [a, b] {
      #expect(m.chrome.installed[id]?.userDisabled == !disabled)
      #expect(m.chrome.installed[id]?.pinned == false)
    }
  }

  @Test(arguments: [true, false]) func oldRevocationNeverTravelsBack(duringPull: Bool) async {
    let a = mac("old"), b = mac("B", joining: true)
    a.legacy = true
    a.inject(legacy, ["on": true, "inc": true, "pin": false])
    a.inject("ext:v:" + id, ["v": "1.0", "fps": ["tabs"]])
    await a.sync()
    b.chrome.installed[id] = InstalledEntry(id: id, syncable: true, version: "1.0", fingerprint: "tabs", approved: false, userDisabled: false, incognito: false, pinned: false)
    await b.sync()
    #expect(b.chrome.installed[id]?.approved == false && b.chrome.installed[id]?.incognito == false)
    a.inject(legacy, ["on": true, "inc": false, "pin": false])
    await a.sync()
    if !duringPull { b.chrome.installed[id]?.pinned = true }
    await b.sync { b.chrome.installed[self.id]?.pinned = true }
    b.chrome.installed[id]?.incognito = true
    let writes = folder.counter
    for _ in 0..<12 { await a.sync(); await b.sync() }
    #expect(folder.counter == writes)
    #expect(a.state.records[legacy]?.v["inc"] == false)
    #expect(a.state.records["ext:pin:" + id]?.v == true)
    #expect(b.chrome.installed[id]?.incognito == true)
    a.inject(legacy, ["removed": true])
    await a.sync()
    await b.sync()
    b.chrome.installed[id]?.pinned = false
    await b.sync()
    #expect(b.state.records[install] == nil)
    b.chrome.userInstall(id, [:])
    await b.sync()
    let c = mac("C", joining: true)
    await c.sync()
    #expect(c.chrome.offers == [id])
    a.inject(legacy, ["removed": true])
    await a.sync()
    await c.sync()
    #expect(c.chrome.offers.isEmpty)
  }

  @Test func removalBeatsLateCopiesJoinAndEditsUntilManualReinstall() async {
    let a = mac("A"), b = mac("B", joining: true)
    a.chrome.userInstall(id, [:])
    await a.sync()
    b.chrome.installed[id] = a.chrome.installed[id]
    await b.sync()
    a.chrome.userUninstall(id)
    a.chrome.installed[id] = b.chrome.installed[id]
    a.chrome.queued = [id]
    await a.sync()
    await b.sync { b.chrome.installed[self.id]?.userDisabled = true }
    #expect(a.chrome.intents.isEmpty && a.state.records[install]?.v["removed"] == true)
    let c = mac("C", joining: true)
    c.chrome.installed[id] = b.chrome.installed[id]
    await c.sync()
    await c.sync()
    c.inject(legacy, ["on": true, "inc": true, "pin": true])
    await c.sync()
    await b.sync()
    #expect(b.state.records[install]?.v["removed"] == true)
    #expect(b.chrome.installed[id]?.userDisabled == true)
    a.chrome.userInstall(id, [:])
    await a.sync()
    await b.sync()
    #expect(b.chrome.installed[id]?.userDisabled == false)
    #expect(b.chrome.intents.isEmpty)
  }

  @Test func idleCopyDoesNotRepublishOffAcrossEqualReinstall() async {
    let a = mac("A"), b = mac("B", joining: true)
    a.chrome.userInstall(id, [:])
    await a.sync()
    b.chrome.installed[id] = a.chrome.installed[id]
    await b.sync()
    a.chrome.installed[id]?.userDisabled = true
    await a.sync()
    await b.sync()
    #expect(b.chrome.installed[id]?.userDisabled == true)
    a.chrome.userUninstall(id)
    await a.sync()
    a.chrome.userInstall(id, [:])
    await a.sync()
    await b.sync()
    await a.sync()
    #expect(b.chrome.installed[id]?.userDisabled == false)
    #expect(a.chrome.installed[id]?.userDisabled == false)
  }

  @Test func upgradeAndOpaqueRecordsAreQuiet() async {
    let a = mac("A")
    a.chrome.installed[id] = InstalledEntry(id: id, syncable: true, version: "1", userDisabled: false, incognito: true, pinned: false)
    let old: JSONValue = ["on": true, "inc": false, "pin": false]
    a.inject(legacy, old)
    a.state.base[legacy] = syncCanonical(old)
    await a.sync()
    let writes = folder.counter
    await a.sync()
    #expect(folder.counter == writes && a.state.records[install] == nil)
    #expect(a.chrome.installed[id]?.incognito == true)
    for value: JSONValue in [["on": false, "pin": true], ["on": false, "pin": true, "inc": false, "extra": 1]] {
      a.inject(legacy, value)
      await a.sync()
      await a.sync()
      #expect(a.state.records[legacy]?.v == value && a.state.records["ext:on:" + id] == nil)
      #expect(a.chrome.installed[id]?.userDisabled == false)
    }
  }
}

extension ExtensionOfferTests {
  @Test func staleReceiptAndInterruptedPublicationPreserveRemoval() async throws {
    let a = mac("A")
    a.chrome.userInstall(id, [:])
    let stale = a.chrome.generation
    a.chrome.userUninstall(id)
    FakeChromeHost(a.chrome, nullRead: false).settleIntents(JSMap([(id, stale)]))
    var options = ScopeOptions()
    options.persist = { _ in throw TransportError(description: "interrupted") }
    do {
      _ = try await syncScope(scope: "p", state: a.state, transport: a.transport, adapters: [a.adapter], clock: a.clock,
        device: a.id, now: { folder.now }, options: options)
      Issue.record("A failed save must interrupt publication")
    } catch is TransportError {}
    #expect(a.chrome.intents[id]?.kind == .uninstalled)
    a.state = ScopeState()
    a.state.joined = true
    a.adapter = ExtensionsAdapter(host: FakeChromeHost(a.chrome, nullRead: false))
    await a.sync()
    #expect(a.state.records[install]?.v["removed"] == true && a.chrome.intents.isEmpty)
  }

  @Test func equalPinCancelsStaleQueueAndNewPermissionsStayLocal() async {
    let a = mac("A"), b = mac("B", joining: true)
    a.chrome.userInstall(id, ["pinned": true])
    await a.sync()
    b.chrome.queued = [id]
    b.chrome.settling = [id]
    b.chrome.installed[id] = InstalledEntry(id: id, syncable: true, version: "2", fingerprint: "hosts", approved: false, userDisabled: false, incognito: true, pinned: false)
    a.chrome.installed[id]?.pinned = false
    await a.sync()
    await b.sync()
    #expect(b.chrome.queued.isEmpty && b.chrome.settling.isEmpty)
    a.inject("ext:v:" + id, ["v": "2", "fps": ["hosts"]])
    await a.sync()
    await b.sync()
    #expect(b.chrome.installed[id]?.approved == false && b.chrome.installed[id]?.incognito == true)
    #expect(b.chrome.installed[id]?.pinned == false && a.chrome.installed[id]?.pinned == false)
  }
}

extension ExtensionOfferTests {
  @Test func upgradeLeavesFiveHundredExistingCopiesAlone() async throws {
    let a = mac("A")
    for n in 0..<500 {
      let id = String(n)
      a.chrome.installed[id] = InstalledEntry(id: id, syncable: true, version: "1", userDisabled: false, incognito: n.isMultiple(of: 2), pinned: false)
      let old: JSONValue = ["on": true, "inc": false, "pin": false]
      a.state.records["ext:" + id] = SyncRecord(h: a.clock.tick(), v: old, o: Origin("old", 1))
      a.state.base["ext:" + id] = syncCanonical(old)
    }
    let writes = try await publish(a.state, [a.adapter], a.clock, a.id, folder.now)
    #expect(writes.isEmpty && a.state.outbox.isEmpty)
    #expect(a.chrome.installed.values.allSatisfy { $0.userDisabled == false })
    #expect(a.chrome.installed.values.filter { $0.incognito == true }.count == 250)
  }
}
