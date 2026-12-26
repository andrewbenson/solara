import SolaraModel

public struct LocalExtension: Sendable, Equatable {
  public var id: String
  public var syncable: Bool
  public var version: String?
  public var approved: Bool?
  public var fingerprint: String?
  public var userDisabled: Bool?
  public var incognito: Bool?
  public var pinned: Bool?

  public init(
    id: String, syncable: Bool, version: String? = nil, approved: Bool? = nil, fingerprint: String? = nil, userDisabled: Bool? = nil,
    incognito: Bool? = nil, pinned: Bool? = nil
  ) {
    self.id = id
    self.syncable = syncable
    self.version = version
    self.approved = approved
    self.fingerprint = fingerprint
    self.userDisabled = userDisabled
    self.incognito = incognito
    self.pinned = pinned
  }
}

public struct LocalExtensions: Sendable, Equatable {
  public var ready: Bool
  public var extensions: [LocalExtension]
  public var pending: [String]
  public var settling: [String]?
  public var queued: [String]?

  public init(ready: Bool, extensions: [LocalExtension], pending: [String], settling: [String]? = nil, queued: [String]? = nil) {
    self.ready = ready
    self.extensions = extensions
    self.pending = pending
    self.settling = settling
    self.queued = queued
  }
}

public struct ExtensionIntent: Sendable, Equatable {
  public enum Kind: String, Sendable { case installed, uninstalled }
  public var kind: Kind
  public var g: Double

  public init(kind: Kind, g: Double) {
    self.kind = kind
    self.g = g
  }
}

public enum ExtensionChange: Sendable, Equatable {
  case reconcile(id: String, on: Bool?, pin: Bool?)
  case cancel(id: String)

  public var id: String {
    switch self {
    case .reconcile(let id, _, _), .cancel(let id): id
    }
  }
}

public protocol ExtensionsHost: AnyObject {
  func read() async throws -> LocalExtensions?
  func change(_ change: ExtensionChange) async throws -> Bool
  func intents() -> JSMap<ExtensionIntent>
  func settleIntents(_ published: JSMap<Double>)
  func offers(_ ids: [String]) async
}

private struct Keys {
  let id: String
  var legacy: String { "ext:" + id }
  var install: String { "ext:i:" + id }
  var initial: String { "ext:s:" + id }
  var on: String { "ext:on:" + id }
  var pin: String { "ext:pin:" + id }

  static func id(_ key: String) -> String? {
    for prefix in ["ext:i:", "ext:s:", "ext:on:", "ext:pin:", "ext:"] where key.jsStartsWith(prefix) {
      let id = key.jsSlice(prefix.utf16.count)
      if !id.utf8.contains(58) { return id }
    }
    return nil
  }
}

private let removed: JSONValue = ["removed": true]

private struct Choice {
  var on: Bool?
  var pin: Bool?
  var deleted = false

  init?(_ k: Keys, _ get: (String) -> JSONValue?, _ stamp: (String) -> HLC?) {
    let old = get(k.legacy), install = get(k.install), initial = get(k.initial)
    for (item, count) in [(old, 3), (install, 2), (initial, 2)] {
      guard let item, item != removed else { continue }
      guard item.object?.count == count, item["on"]?.bool != nil, item["pin"]?.bool != nil,
        count == 2 || item["inc"]?.bool != nil else { return nil }
    }
    guard initial != removed, get(k.on).map({ $0.bool != nil }) ?? true,
      get(k.pin).map({ $0.bool != nil }) ?? true else { return nil }
    let activation = stamp(k.install) ?? ""
    deleted = install == removed || (old == removed && (install == nil || !jsKeyPrecedes(stamp(k.legacy) ?? "", activation)))
    let seed = install ?? old ?? initial
    func field(_ key: String, _ name: String) -> Bool? {
      if let value = get(key)?.bool, install == nil || jsKeyPrecedes(activation, stamp(key) ?? "") { return value }
      return seed?[name]?.bool
    }
    on = field(k.on, "on")
    pin = field(k.pin, "pin")
  }
}

func jsParseInt10(_ text: Substring) -> Double {
  var units = text.utf16.drop { JS.isWhitespace($0) }
  var sign = 1.0
  if let first = units.first, first == 0x2D || first == 0x2B {
    if first == 0x2D { sign = -1 }
    units = units.dropFirst()
  }
  let digits = units.prefix { $0 >= 0x30 && $0 <= 0x39 }
  guard !digits.isEmpty, let value = Double(String(utf16Units: digits)) else { return .nan }
  return sign * value
}

public func compareVersions(_ a: String, _ b: String) -> Int {
  func parts(_ text: String) -> [Double] {
    text.jsSplit(".").map { part in
      let n = jsParseInt10(Substring(part))
      return n.isNaN || n == 0 ? 0 : n
    }
  }
  let pa = parts(a)
  let pb = parts(b)
  for i in 0..<max(pa.count, pb.count) {
    let d = (i < pa.count ? pa[i] : 0) - (i < pb.count ? pb[i] : 0)
    if d != 0 && !d.isNaN { return d < 0 ? -1 : 1 }
  }
  return 0
}

public struct ExtensionSyncMemory: Sendable {
  var unsettled = OrderedSet<String>()

  public init() {}
}

public final class ExtensionsAdapter: SyncAdapter {
  public let prefix = "ext:"
  public var adoptRemoteOnJoin: Bool { true }
  let host: ExtensionsHost
  public private(set) var memory: ExtensionSyncMemory

  public init(host: ExtensionsHost, memory: ExtensionSyncMemory = ExtensionSyncMemory()) {
    self.host = host
    self.memory = memory
  }

  public func extract(_ context: ExtractContext) async throws -> Extraction? {
    guard let local = try await host.read(), local.ready else { return nil }
    let intents = host.intents()
    var values = OrderedDict<String, JSONValue>()
    var captured = JSMap<Double>()
    let settling = OrderedSet(local.pending + (local.settling ?? []) + (local.queued ?? []) + memory.unsettled.elements)
    for e in local.extensions where e.syncable && e.version?.isEmpty == false && !settling.contains(e.id) {
      let k = Keys(id: e.id)
      guard let remote = Choice(k, context.remote, context.stamp), let base = Choice(k, context.base, context.stamp) else { continue }
      let on = !(e.userDisabled ?? false), pin = e.pinned ?? false
      let state: JSONValue = ["on": .bool(on), "pin": .bool(pin)]
      if let intent = intents[e.id], intent.kind == .installed {
        values[k.install] = state
        captured[k.install] = intent.g
      } else if !remote.deleted && !base.deleted && !context.incoming(k.install)
        && context.base(k.install) == context.remote(k.install) {
        if remote.on == nil && remote.pin == nil {
          values[k.initial] = state
        } else {
          if let previous = base.on, previous != on { values[k.on] = .bool(on) }
          if let previous = base.pin, previous != pin { values[k.pin] = .bool(pin) }
        }
      }
    }
    for (id, intent) in intents where intent.kind == .uninstalled {
      let k = Keys(id: id)
      guard Choice(k, context.remote, context.stamp) != nil else { continue }
      values[k.install] = removed
      captured[k.install] = intent.g
    }
    let host = host
    return Extraction(
      values: values.map { ($0.key, $0.value) }, ignore: { values[$0] == nil },
      republish: { key in !context.queued(key) },
      published: { keys, _ in
        var settled = JSMap<Double>()
        for key in keys {
          if let g = captured[key], let id = Keys.id(key) { settled[id] = g }
        }
        if !settled.isEmpty { host.settleIntents(settled) }
      })
  }

  public func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    guard let local = try await host.read(), local.ready else { return false }
    let intents = host.intents()
    let shown = JSMap(visible.map { ($0.key, $0.value) })
    let copies = JSMap(local.extensions.map { ($0.id, $0) })
    let edits = OrderedSet(changed)
    var ok = true
    for id in OrderedSet(changed.compactMap(Keys.id)) {
      memory.unsettled.remove(id)
      let k = Keys(id: id)
      guard intents[id] == nil, let e = copies[id], e.syncable,
        let choice = Choice(k, { shown[$0] }, records.stamp), !choice.deleted else { continue }
      let both = edits.contains(k.install) || edits.contains(k.legacy) || edits.contains(k.initial)
      let on = (both || edits.contains(k.on)) && choice.on != !(e.userDisabled ?? false) ? choice.on : nil
      let pin = (both || edits.contains(k.pin)) && choice.pin != (e.pinned ?? false) ? choice.pin : nil
      if on != nil || pin != nil {
        memory.unsettled.insert(id)
        if try await host.change(.reconcile(id: id, on: on, pin: pin)) { memory.unsettled.remove(id) } else { ok = false }
      }
    }
    return ok
  }

  public func reconcile(_ visible: [(key: String, value: JSONValue)], _ now: Double, stamp: (String) -> HLC? = { _ in nil }) async throws {
    guard let local = try await host.read(), local.ready else { return }
    for id in OrderedSet(local.pending + (local.queued ?? []) + (local.settling ?? [])) {
      _ = try await host.change(.cancel(id: id))
    }
    let installed = OrderedSet(local.extensions.map(\.id))
    let shown = JSMap(visible.map { ($0.key, $0.value) })
    let intents = host.intents()
    let ids = OrderedSet(visible.compactMap { Keys.id($0.key) })
    await host.offers(ids.filter { id in
      guard !installed.contains(id), intents[id]?.kind != .uninstalled,
        let choice = Choice(Keys(id: id), { shown[$0] }, stamp) else { return false }
      return !choice.deleted && choice.on != nil && choice.pin != nil
    })
  }
}
