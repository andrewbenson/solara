import Foundation
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraSync
import SolaraSyncCore

struct NativeSyncInstallationDocument: Sendable {
  private(set) var text: String?
  var fields: JSONObject

  init() throws {
    guard DocumentStore.flush() else { throw PairingInstallationHost.Failure.unavailable }
    let read = DocumentStore.readResult("sync.json")
    text = read["contents"]
    let input: DocumentRead = text.map(DocumentRead.contents) ?? read["failure"].map(DocumentRead.failure) ?? .missing
    switch LegacySyncMetadata(input) {
    case .admitted(let fields):
      guard let decoded = NativeWireKeys.decodeValue(.object(fields))?.object else { throw PairingInstallationHost.Failure.invalid }
      self.fields = decoded
    case .missing:
      self.fields = [:]
    case .refused:
      throw PairingInstallationHost.Failure.invalid
    }
  }

  var enabled: Bool { fields["enabled"] == true }
  var paired: Bool { fields["v"] == 2 }
  var phase: String? { fields["bootstrap"]?["phase"]?.string }
  var current: Bool { DocumentStore.read("sync.json")?.utf8.elementsEqual(text?.utf8 ?? "".utf8) ?? (text == nil) }
  var device: String? { fields["deviceId"]?.string }
  var folder: String? { fields["folder"]?.string }

  static func fresh(types: JSONValue?) -> JSONObject {
    ["v": 1, "enabled": false, "folder": .null, "deviceId": .null, "clock": .null, "profiles": [:],
     "types": types ?? .object(JSONObject(SyncDataType.allCases.map { ($0.rawValue, .bool(true)) })),
     "lastSyncedAt": .null, "setupAt": .null, "joining": false, "seqs": [:]]
  }

  mutating func save(admitted: @Sendable () -> Bool) throws {
    fields["scopes"] = nil
    let next = JSONValue.object(LegacySyncMetadata.diskDocument(fields)).text()
    guard try DocumentStore.compareAndWrite("sync.json", expected: text.map { Data($0.utf8) }, contents: next, admitted: admitted)
    else { throw PairingInstallationHost.Failure.unavailable }
    text = next
  }

  func joining(_ installation: JSONValue, now: Double) -> JSONObject {
    var next = Self.fresh(types: fields["types"])
    next["stopCleanupFolder"] = fields["stopCleanupFolder"]
    next["syncDeleteNotices"] = fields["syncDeleteNotices"]
    next["v"] = 2
    next["profiles"] = fields["profiles"] ?? [:]
    next["enabled"] = true
    next["joining"] = true
    next["folder"] = installation["folder"]
    next["deviceId"] = installation["deviceId"]
    next["setupAt"] = .number(now)
    next["installation"] = installation
    next["joinTransaction"] = installation["transaction"]
    next["stopGeneration"] = installation["stopGeneration"]
    next["bootstrap"] = ["phase": "awaiting-profile", "transaction": installation["transaction"]!, "generation": installation["generation"]!]
    return next
  }
}

struct NativeSyncPairing {
  let host: PairingInstallationHost
  let store: Store
  let entropy: Data
  private var keys: SyncKeys { SyncKeys(entropy: entropy) }
  let sealed: Bool
  let admitted: @Sendable () -> Bool
  let boundary: @Sendable (String) -> Void

  static func dto(_ value: JSONValue) throws -> [String: Any] {
    guard let result = try JSONSerialization.jsonObject(with: Data(value.text().utf8)) as? [String: Any]
    else { throw PairingInstallationHost.Failure.invalid }
    return result
  }

  static func value(_ dto: [String: Any]) throws -> JSONValue {
    try JSONValue.parse(JSONSerialization.data(withJSONObject: dto), strictSyntax: true)
  }

  private static func load(_ doc: NativeSyncInstallationDocument, transaction: String, generation: Double, keys: SyncKeys) throws -> (ScopeState, JSONObject) {
    guard let checkpoint = doc.fields["bootstrap"]?["checkpoint"] else {
      let scope = ScopeState()
      scope.awaitRemote = true
      return (scope, ["transaction": .string(transaction), "generation": .number(generation), "revision": 0])
    }
    guard let name = checkpoint["name"]?.string, let text = DocumentStore.readDurable(name),
      let bytes = Data(base64Encoded: text), let plain = LocalDocuments.open(bytes, .state, keys: keys),
      checkpoint["digest"] == .string(PairingBindingPlan.digest(plain)),
      let replica = try JSONValue.parse(Data(plain.utf8), strictSyntax: true).object,
      replica["transaction"] == .string(transaction), replica["generation"] == .number(generation),
      let revision = replica["revision"]?.number, revision > 0, revision <= 9_007_199_254_740_991,
      revision.rounded() == revision, name == "sync-bootstrap-\(transaction)-\(UInt64(revision)).nns",
      let wire = try JSONValue.parseBookmark(plain, strictSyntax: true)["app"], readableScope(wire)
    else { throw PairingInstallationHost.Failure.invalid }
    return (ScopeState(json: wire), replica)
  }

  static func validateBootstrapForStop(_ doc: NativeSyncInstallationDocument, directory: URL, entropy: Data) throws {
    let keys = SyncKeys(entropy: entropy)
    guard let transaction = doc.fields["joinTransaction"]?.string,
      let generation = doc.fields["bootstrap"]?["generation"]?.number, doc.fields["checkpointFormat"] == nil
    else { throw PairingInstallationHost.Failure.invalid }
    _ = try Self.load(doc, transaction: transaction, generation: generation, keys: keys)
    let prefix = "sync-pairing-" + transaction + "-"
    let state = prefix + LegacySyncRecovery.stateName
    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
      guard name != "sync-checkpoint.nns" else { throw PairingInstallationHost.Failure.invalid }
      if !name.hasPrefix(prefix) { continue }
      guard name == state, doc.phase == "applying", let text = DocumentStore.readDurable(name),
        let bytes = Data(base64Encoded: text), let plain = LocalDocuments.open(bytes, .state, keys: keys),
        let snapshot = try JSONValue.parseBookmark(plain, strictSyntax: true).object,
        snapshot["~device"] == doc.fields["deviceId"], readableScope(snapshot["app"])
      else { throw PairingInstallationHost.Failure.invalid }
    }
  }

  private func seal(_ text: String) throws -> String {
    let bytes = sealed ? try LocalDocuments.seal(text, .state, keys: keys)
      : try keys.seal(Data(text.utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: nil))
    return bytes.base64EncodedString()
  }

  private func checkpoint(_ phase: String, doc: inout NativeSyncInstallationDocument, replica: inout JSONObject, app: ScopeState, links: JSONValue? = nil) throws {
    try requireNativeSync(admitted)
    guard doc.current, let transaction = replica["transaction"]?.string,
      let prior = replica["revision"]?.number, prior >= 0, prior < 9_007_199_254_740_991
    else { throw PairingInstallationHost.Failure.invalid }
    var revision = UInt64(prior) + 1
    var name = "sync-bootstrap-\(transaction)-\(revision).nns"
    while DocumentStore.readDurable(name) != nil {
      guard revision < 9_007_199_254_740_991 else { throw PairingInstallationHost.Failure.invalid }
      revision += 1
      name = "sync-bootstrap-\(transaction)-\(revision).nns"
    }
    replica["revision"] = .number(Double(revision))
    let appText = app.json.bookmarkText()
    replica["app"] = nil
    let text = String(JSONValue.object(replica).text().dropLast()) + ",\"app\":" + appText + "}"
    guard try DocumentStore.compareAndWrite(name, expected: nil, contents: seal(text), admitted: admitted)
    else { throw PairingInstallationHost.Failure.unavailable }
    boundary("pairingCheckpointSealed")
    if let links { doc.fields["profiles"] = links }
    doc.fields["joining"] = .bool(phase != "ready" && phase != "onboarding-completed")
    doc.fields["bootstrap"] = ["phase": .string(phase), "transaction": .string(transaction), "generation": replica["generation"]!,
                              "checkpoint": ["name": .string(name), "digest": .string(PairingBindingPlan.digest(text))]]
    try doc.save(admitted: admitted)
    boundary("pairing-\(phase)")
  }

  private func matches(_ receipt: JSONValue?, _ operation: JSONValue) -> Bool {
    guard let receipt, receipt["value"] == operation["localValue"] else { return false }
    return ["operationId", "transaction", "generation", "key", "disposition"].allSatisfy { receipt[$0] == operation[$0] }
  }

  private func apply(_ operation: JSONValue, key: String, links: JSONObject, doc: NativeSyncInstallationDocument) throws {
    guard let desired = operation["desired"] else { throw PairingInstallationHost.Failure.invalid }
    try store.sequence {
      try requireNativeSync(admitted)
      guard doc.current else { throw PairingInstallationHost.Failure.stopped }
      if key.jsStartsWith("set:"), let value = desired["v"] {
        try store.dispatch(Command("updateSettings", [.object([key.jsSlice(4): value]), ["fromSync": true]]), origin: .sync, fromSync: true)
      } else if let (id, _) = PairingBindingPlan.link(for: key, in: links) {
        if key.jsStartsWith("prof:") {
          guard let name = desired["n"], let color = desired["c"], let icon = desired["i"] else {
            throw PairingInstallationHost.Failure.invalid
          }
          var patch: JSONObject = ["name": name, "color": color, "icon": icon]
          patch["theme"] = desired["theme"]
          try applySyncedProfilePatch(store, id, patch)
        } else if key.jsStartsWith("pth:"), let theme = desired["theme"] {
          try applySyncedProfilePatch(store, id, ["theme": theme])
        } else {
          throw PairingInstallationHost.Failure.invalid
        }
      } else {
        throw PairingInstallationHost.Failure.invalid
      }
    }
  }

  private func bound(to doc: NativeSyncInstallationDocument) throws -> NativeSyncPairing {
    guard let device = doc.device, let folder = doc.folder else { throw PairingInstallationHost.Failure.invalid }
    let routed = doc.fields["icloudMovedFolder"]?.string ?? folder
    let vault = SyncVault(folder: URL(fileURLWithPath: routed, isDirectory: true), keys: keys)
    let operation = try SyncDriver.verifiedOperation(vault, account: device, folder: folder, requireApp: true, admitted: admitted)
    try host.bindVerifiedChain(operation)
    return NativeSyncPairing(host: host, store: store, entropy: entropy, sealed: sealed,
      admitted: { admitted() && (Thread.isMainThread ? !operation.invalidated : (try? operation.verify()) != nil) }, boundary: boundary)
  }

  @MainActor func run(_ starting: NativeSyncInstallationDocument) async throws -> String {
    let pairing = try await Self.onWorker { try bound(to: starting) }
    do {
      let status = try await pairing.runBound(starting)
      guard try await Self.onWorker({ pairing.admitted() }) else { throw SyncVault.Operation.Unavailable() }
      return status
    } catch {
      if !pairing.admitted() || error as? PairingInstallationHost.Failure == .unavailable {
        throw SyncVault.Operation.Unavailable()
      }
      throw error
    }
  }

  @MainActor private func runBound(_ starting: NativeSyncInstallationDocument) async throws -> String {
    var doc = starting
    guard let transaction = doc.fields["joinTransaction"]?.string,
      let generation = doc.fields["bootstrap"]?["generation"]?.number,
      let device = doc.device, let folder = doc.folder, let installation = doc.fields["installation"]
    else { throw PairingInstallationHost.Failure.invalid }

    try await Self.onWorker {
      try requireNativeSync(admitted)
      _ = try host.readInstallation(Self.dto(installation))
      try host.acknowledgeInitialization(transaction: transaction, generation: UInt64(generation), skipRepeat: true, admitted: admitted)
      boundary("pairingInitializationAcknowledged")
    }
    try requireNativeSync(admitted)
    var (app, replica) = try Self.load(doc, transaction: transaction, generation: generation, keys: keys)
    if doc.phase == "ready" || doc.phase == "onboarding-completed" {
      guard app.joined, let plan = replica["plan"], let operations = plan["operations"]?.array, !operations.isEmpty,
        let outcomes = plan["outcomes"]?.object, outcomes.count == operations.count,
        operations.allSatisfy({ operation in
          guard let key = operation["key"]?.string else { return false }
          return matches(outcomes[key], operation)
        }) else { throw PairingInstallationHost.Failure.invalid }
      try await acknowledgeReady(doc, transaction: transaction, generation: UInt64(generation))
      return "ready"
    }

    let now = (Date().timeIntervalSince1970 * 1000).rounded(.down)
    let clock = Clock(device: device, last: doc.fields["clock"]?.string, now: { now })
    let transportFolder = doc.fields["icloudMovedFolder"]?.string ?? folder
    let transport = try await Self.onWorker {
      NativeSyncFolderTransport(folder: URL(fileURLWithPath: transportFolder, isDirectory: true),
        keys: SolaraSyncCore.SyncKeys(entropy: entropy), sealedPasswords: sealed, admitted: admitted)
    }
    guard try await transport.chainStatus() == "ok" else { return "offline" }
    let before = app.json
    try await PairingBindingPlan.read(app, transport: transport, clock: clock, now: now)
    try requireNativeSync(admitted)
    guard doc.current else { throw PairingInstallationHost.Failure.stopped }
    doc.fields["clock"] = .string(clock.last)

    var existingLinks = replica["plan"]?["links"]?.object ?? [:]
    for (id, link) in doc.fields["profiles"]?.object ?? [:] { existingLinks[id] = link }
    try requireNativeSync(admitted)
    let proposed = try PairingBindingPlan.build(app: app, transaction: transaction, generation: generation,
      links: existingLinks, settingsEnabled: doc.fields["types"]?["settings"] != false, store: store)
    if let previous = replica["plan"]?.object,
      proposed.map({ previous["links"] == $0["links"] && PairingBindingPlan.matches(previous, expected: $0) }) != true {
      replica["superseded"] = .array((replica["superseded"]?.array ?? []) + [.object(previous)])
      replica["plan"] = nil
      try await checkpointOnWorker("awaiting-profile", doc: &doc, replica: &replica, app: app)
    }
    if replica["plan"] == nil {
      guard var proposed, let operations = proposed["operations"]?.array else {
        if app.json != before && doc.fields["bootstrap"]?["checkpoint"] == starting.fields["bootstrap"]?["checkpoint"] {
          try await checkpointOnWorker("awaiting-profile", doc: &doc, replica: &replica, app: app)
        }
        return "offline"
      }
      if replica["superseded"] != nil {
        let next = UInt64((replica["revision"]?.number ?? 0) + 1)
        proposed["operations"] = .array(operations.map { operation in
          var fields = operation.object ?? [:]
          if let id = operation["operationId"]?.string { fields["operationId"] = .string("\(id):plan-\(next)") }
          return .object(fields)
        })
      }
      replica["plan"] = .object(proposed)
      try await checkpointOnWorker("binding-persisted", doc: &doc, replica: &replica, app: app)
    }

    try requireNativeSync(admitted)
    guard var plan = replica["plan"]?.object, let links = plan["links"]?.object,
      var operations = plan["operations"]?.array, !operations.isEmpty, var outcomes = plan["outcomes"]?.object,
      let expected = try PairingBindingPlan.build(app: app, transaction: transaction, generation: generation,
        links: links, settingsEnabled: doc.fields["types"]?["settings"] != false, store: store),
      PairingBindingPlan.matches(plan, expected: expected)
    else { throw PairingInstallationHost.Failure.invalid }
    if doc.phase == "binding-persisted" {
      try await checkpointOnWorker("applying", doc: &doc, replica: &replica, app: app, links: .object(links))
    }
    for index in operations.indices {
      try requireNativeSync(admitted)
      guard doc.current, var operation = operations[index].object, let key = operation["key"]?.string,
        let desired = operation["desired"] else { throw PairingInstallationHost.Failure.invalid }
      let current = try PairingBindingPlan.localValue(key, desired: desired, links: .object(links), store: store)
      let setting = key.jsStartsWith("set:")
      if setting ? doc.fields["types"]?["settings"] == false : PairingBindingPlan.link(for: key, in: links)?.1["enabled"] == false {
        operation["disposition"] = "opt-out"
        operation["localValue"] = current
      } else if setting && store.state.settings.own.chosen?.contains(key.jsSlice(4)) == true {
        operation["disposition"] = "local-choice"
        operation["localValue"] = current
      } else if current != operation["before"], current != desired {
        throw PairingInstallationHost.Failure.unavailable
      }
      if .object(operation) != operations[index] {
        let next = (replica["revision"]?.number ?? 0) + 1
        operation["operationId"] = .string("\(transaction):\(UInt64(generation)):\(key):intent-\(UInt64(next))")
        operations[index] = .object(operation)
        outcomes[key] = nil
        plan["operations"] = .array(operations)
        plan["outcomes"] = .object(outcomes)
        replica["plan"] = .object(plan)
        try await checkpointOnWorker("applying", doc: &doc, replica: &replica, app: app)
      }
      let intended = JSONValue.object(operation)
      if matches(outcomes[key], intended), current == operation["localValue"] { continue }
      let receipt = current == operation["localValue"]
        ? try await Self.receipt(host, operation: intended, checkpoint: false, admitted: admitted) : nil
      try requireNativeSync(admitted)
      if !matches(receipt, intended) && operation["disposition"] == "applied" && current != desired {
        try await Self.onWorker { try requireNativeSync(admitted) }
        guard try PairingBindingPlan.localValue(key, desired: desired, links: .object(links), store: store) == current,
          !setting || store.state.settings.own.chosen?.contains(key.jsSlice(4)) != true
        else { throw PairingInstallationHost.Failure.unavailable }
        try apply(intended, key: key, links: links, doc: doc)
        boundary("pairingApplied")
      }
      try requireNativeSync(admitted)
      guard doc.current else { throw PairingInstallationHost.Failure.stopped }
      let saved: JSONValue?
      if let receipt, matches(receipt, intended) { saved = receipt }
      else { saved = try await Self.receipt(host, operation: intended, checkpoint: true, admitted: admitted) }
      try requireNativeSync(admitted)
      boundary("pairingReceipt")
      guard matches(saved, intended), try PairingBindingPlan.localValue(key, desired: desired, links: .object(links), store: store) == operation["localValue"]
      else { throw PairingInstallationHost.Failure.unavailable }
      outcomes[key] = saved
      plan["outcomes"] = .object(outcomes)
      replica["plan"] = .object(plan)
      let wireKey = BookmarkString.encode(key)
      if operation["disposition"] == "applied", let value = app.records[wireKey]?.v {
        app.base[wireKey] = syncCanonical(try requireDecoded(value))
      }
      app.unapplied.removeAll { $0.jsEquals(wireKey) }
      try await checkpointOnWorker("applying", doc: &doc, replica: &replica, app: app)
    }
    app.joined = true
    app.awaitRemote = nil
    try await Self.onWorker { try seedAppScope(app, transaction: transaction, device: device) }
    try await checkpointOnWorker("ready", doc: &doc, replica: &replica, app: app)
    try await acknowledgeReady(doc, transaction: transaction, generation: UInt64(generation))
    boundary("pairingReadyAcknowledged")
    return "ready"
  }

  private func checkpointOnWorker(_ phase: String, doc: inout NativeSyncInstallationDocument, replica: inout JSONObject,
    app: ScopeState, links: JSONValue? = nil) async throws {
    let original = doc
    let prior = replica
    (doc, replica) = try await Self.onWorker {
      var next = original
      var saved = prior
      try checkpoint(phase, doc: &next, replica: &saved, app: app, links: links)
      return (next, saved)
    }
  }

  private func seedAppScope(_ app: ScopeState, transaction: String, device: String) throws {
    let name = "sync-pairing-\(transaction)-\(LegacySyncRecovery.stateName)"
    let prior = DocumentStore.readDurable(name)
    let epoch = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let snapshot: JSONValue = ["app": app.json, "~n": 1, "~epoch": .string(BookmarkString.encode(epoch)),
                               "~device": .string(BookmarkString.encode(device))]
    guard try DocumentStore.compareAndWrite(name, expected: prior.map { Data($0.utf8) },
      contents: seal(snapshot.bookmarkText()), admitted: admitted) else { throw PairingInstallationHost.Failure.unavailable }
    boundary("pairingReplicaSeed")
  }

  func complete(_ original: NativeSyncInstallationDocument, transaction: String, generation: Double) throws {
    var doc = original
    if doc.phase == "onboarding-completed" { return }
    let (app, loaded) = try Self.load(doc, transaction: transaction, generation: generation, keys: keys)
    var replica = loaded
    try bound(to: original).checkpoint("onboarding-completed", doc: &doc, replica: &replica, app: app)
  }

  private func requireDecoded(_ value: JSONValue) throws -> JSONValue {
    guard let decoded = NativeWireKeys.decodeValue(value) else { throw PairingInstallationHost.Failure.invalid }
    return decoded
  }

  private func acknowledgeReady(_ doc: NativeSyncInstallationDocument, transaction: String, generation: UInt64) async throws {
    try requireNativeSync(admitted)
    guard doc.current else { throw PairingInstallationHost.Failure.stopped }
    try await Self.onWorker {
      try requireNativeSync(admitted)
      try host.acknowledgeReady(transaction: transaction, generation: generation, admitted: admitted)
    }
  }

  private static func receipt(_ host: PairingInstallationHost, operation: JSONValue, checkpoint: Bool, admitted: @escaping @Sendable () -> Bool) async throws -> JSONValue? {
    try await onWorker {
      let dto = try Self.dto(operation)
      let result = checkpoint ? try host.checkpointApplied(dto, admitted: admitted) : try host.reconcileApplied(dto)
      return try result.map(Self.value)
    }
  }

  static func onWorker<T>(_ body: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      SyncDriver.work.async { continuation.resume(with: Result(catching: body)) }
    }
  }
}
