import SolaraModel

enum BookmarkWire {
  static func base(_ text: String?, enabled: Bool) -> JSONValue? {
    guard enabled, let text else { return parseBase(text) }
    return try? JSONValue.parseBookmark(text)
  }

  static func canonical(_ value: JSONValue, enabled: Bool) -> String {
    enabled ? canonicalBookmark(value) : syncCanonical(value)
  }

  static func canonicalBookmark(_ value: JSONValue, omittingPrototype: Bool = false) -> String {
    sortedKeys(value, by: BookmarkString.precedes, omittingPrototype: omittingPrototype).bookmarkText()
  }

  static func encode(_ file: JSONValue, enabled: Bool) -> String {
    enabled ? file.bookmarkText() : file.text()
  }

  static func decode(_ payload: String, enabled: Bool) throws -> JSONValue {
    try enabled ? JSONValue.parseBookmark(payload) : JSONValue.parse(payload)
  }
}

extension BookmarkWire {
  static func fromNative(_ value: JSONValue) -> JSONValue {
    mapStrings(value, BookmarkString.encode)
  }

  static func toNative(_ value: JSONValue) -> JSONValue {
    mapStrings(value, BookmarkString.display)
  }

  private static func mapStrings(_ value: JSONValue, _ transform: (String) -> String) -> JSONValue {
    switch value {
    case .string(let text): return .string(transform(text))
    case .array(let values): return .array(values.map { mapStrings($0, transform) })
    case .object(let fields): return .object(JSONObject(fields.map { (transform($0.key), mapStrings($0.value, transform)) }))
    default: return value
    }
  }

  static func nativeEntries<T>(_ entries: [(key: String, value: T)], value: (T) -> JSONValue) -> [(key: String, value: JSONValue)] {
    let keys = NativeWireKeys(entries.map(\.key))
    return entries.compactMap { entry in keys.native(entry.key).map { ($0, toNative(value(entry.value))) } }
  }
}

public struct NativeWireKeys {
  private var originals = JSMap<String>()
  private var collisions = Set<JSKey>()

  init(_ wireKeys: [String]) {
    for wire in wireKeys {
      guard let native = Self.decode(wire), !collisions.contains(JSKey(native)) else { continue }
      if let original = originals[native], !original.jsEquals(wire) {
        originals.removeValue(forKey: native)
        collisions.insert(JSKey(native))
      } else {
        originals[native] = wire
      }
    }
  }

  public static func decode(_ wire: String) -> String? {
    let native = BookmarkString.display(wire)
    return BookmarkString.encode(native).jsEquals(wire) ? native : nil
  }

  func native(_ wire: String) -> String? {
    let native = BookmarkString.display(wire)
    return originals[native]?.jsEquals(wire) == true ? native : nil
  }

  func original(_ native: String) -> String? { originals[native] }
}

final class NativeStringAdapter: SyncAdapter {
  private let inner: SyncAdapter

  init(_ inner: SyncAdapter) { self.inner = inner }

  var prefix: String { inner.prefix }
  var adoptRemoteOnJoin: Bool { inner.adoptRemoteOnJoin }
  var publishAfterPull: Bool { inner.publishAfterPull }
  var publishOnlyAfterPull: Bool { inner.publishOnlyAfterPull }
  var ownsItsChanges: Bool { inner.ownsItsChanges }
  var originalEditTime: Bool { inner.originalEditTime }

  func editedAt(_ value: JSONValue) -> Double? { inner.editedAt(BookmarkWire.toNative(value)) }

  func extract(_ wire: ExtractContext) async throws -> Extraction? {
    let encode: (String) -> String = BookmarkString.encode
    let decode = NativeWireKeys.decode
    let native = ExtractContext(
      base: { wire.base(encode($0)).map(BookmarkWire.toNative) }, queued: { wire.queued(encode($0)) }, now: wire.now,
      known: { wire.known(encode($0)) }, remote: { wire.remote(encode($0)).map(BookmarkWire.toNative) }, stamp: { wire.stamp(encode($0)) },
      downloading: wire.downloading,
      agreedKeys: {
        let keys = wire.agreedKeys()
        return keys.compactMap(NativeWireKeys(keys).native)
      },
      unapplied: { wire.unapplied(encode($0)) })
    guard var result = try await inner.extract(native) else { return nil }
    result.values = result.values.map { (encode($0.key), $0.value.map(BookmarkWire.fromNative)) }
    let ignore = result.ignore
    result.ignore = { key in
      guard let native = decode(key) else { return true }
      return ignore?(native) ?? false
    }
    result.republish = result.republish.map { republish in { decode($0).map(republish) ?? false } }
    result.stamp = result.stamp.map { stamp in { decode($0).flatMap(stamp) } }
    result.remove = result.remove.map(encode)
    result.reapply = result.reapply.map(encode)
    result.published = result.published.map { published in
      { keys, stamps in published(keys.compactMap(decode), JSMap(stamps.compactMap { entry in decode(entry.key).map { ($0, entry.value) } })) }
    }
    result.durable = result.durable.map { durable in
      { keys, stamps in await durable(keys.compactMap(decode), JSMap(stamps.compactMap { entry in decode(entry.key).map { ($0, entry.value) } })) }
    }
    return result
  }

  func apply(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> Bool? {
    try await applyKeys(visible, changed, base, records) != .failed
  }

  func applyKeys(_ visible: [(key: String, value: JSONValue)], _ changed: [String], _ base: (String) -> JSONValue?, _ records: ApplyRecords) async throws -> ApplyOutcome {
    let encode: (String) -> String = BookmarkString.encode
    let keys = NativeWireKeys(visible.map(\.key) + changed)
    let submitted = Set<JSKey>(changed.map(JSKey.init))
    func originalIfSubmitted(_ native: String) -> String? {
      guard let wire = keys.original(native), submitted.contains(JSKey(wire)) else { return nil }
      return wire
    }
    var nativeChanged: [String] = []
    var rejected: [String] = []
    for wire in changed {
      if let native = keys.native(wire) { nativeChanged.append(native) } else { rejected.append(wire) }
    }
    if nativeChanged.isEmpty, !rejected.isEmpty { throw ApplyRefusal(rejected) }
    let nativeVisible = visible.compactMap { entry in keys.native(entry.key).map { ($0, BookmarkWire.toNative(entry.value)) } }
    let nativeRecords = ApplyRecords(known: { records.known(encode($0)) }, stamp: { records.stamp(encode($0)) },
      now: records.now, horizon: records.horizon, joined: records.joined)
    let outcome: ApplyOutcome
    do {
      outcome = try await inner.applyKeys(nativeVisible, nativeChanged, { base(encode($0)).map(BookmarkWire.toNative) }, nativeRecords)
    } catch let refusal as ApplyRefusal {
      let refused = refusal.refused.compactMap(originalIfSubmitted)
      throw ApplyRefusal(rejected + refused)
    }
    switch outcome {
    case .failed: return .failed
    case .applied:
      if !rejected.isEmpty { throw ApplyRefusal(rejected) }
      return .applied
    case .written(let receipt):
      let written = receipt.compactMap(originalIfSubmitted)
      if rejected.isEmpty { return .written(written) }
      if !records.tracksWrittenKeys { throw ApplyRefusal(rejected) }
      let accepted = Set<JSKey>(written.map(JSKey.init))
      throw ApplyRefusal(changed.filter { !accepted.contains(JSKey($0)) })
    }
  }
}
