import CryptoKit
import Foundation
import SolaraModel
import SolaraSyncCore

struct NativeSyncCheckpointParts: Sendable {
  struct Manifest: Sendable {
    let header: JSONObject
    let scopes: JSONObject
    let sealedPasswords: Bool

    var ids: Set<JSKey> {
      Set<JSKey>(scopes.values.flatMap { scope in
        (scope.object?.values ?? []).flatMap { $0.array?.compactMap(\.string) ?? [] }
      }.map(JSKey.init))
    }

    func seal(keys: SyncKeys, stateName: String) throws -> String {
      let value: JSONValue = ["header": .object(header), "scopes": .object(scopes), "sealedPasswords": .bool(sealedPasswords)]
      let bytes = Data(try NativeSyncCheckpointParts.strictText(value).utf8)
      guard bytes.count < UInt32.max else { throw NativeSyncCheckpoint.Failure.invalidCheckpoint }
      return try keys.seal(bytes, scopeTag: "local", fileId: stateName + ".manifest.v1").base64EncodedString()
    }

    static func open(_ bytes: Data?, keys: SyncKeys, stateName: String) -> Self? {
      guard let bytes, let text = String(data: bytes, encoding: .utf8), let ciphertext = Data(base64Encoded: text),
        let body = try? keys.open(ciphertext, scopeTag: "local", fileId: stateName + ".manifest.v1"),
        let value = try? JSONValue.parseBookmark(body, strictSyntax: true),
        let header = value["header"]?.object, let scopes = value["scopes"]?.object,
        let format = value["sealedPasswords"]?.bool,
        scopes.allSatisfy({ scope in
          scope.value.object?.allSatisfy { field in
            field.value.array?.allSatisfy { $0.string.map(NativeSyncCheckpointParts.validID) == true } == true
          } == true
        })
      else { return nil }
      return Self(header: header, scopes: scopes, sealedPasswords: format)
    }
  }

  let manifest: Manifest
  let parts: JSMap<Data>

  static let prefix = LocalDocuments.CheckpointFiles.unpairedPartPrefix

  static func prefix(for stateName: String) -> String {
    stateName.jsSlice(0, -LegacySyncRecovery.stateName.jsLength) + prefix
  }

  static func name(_ id: String, stateName: String) -> String {
    prefix(for: stateName) + id + ".nns"
  }

  static func validID(_ id: String) -> Bool {
    id.utf8.count == 26 && id.utf8.allSatisfy { (97...122).contains($0) || (50...55).contains($0) }
  }

  static func isPart(_ name: String, stateName: String) -> Bool {
    let prefix = prefix(for: stateName)
    guard name.jsStartsWith(prefix), name.jsEndsWith(".nns") else { return false }
    return validID(name.jsSlice(prefix.jsLength, -4))
  }

  static func prepare(
    _ snapshot: JSONObject, previous: JSONObject, manifest prior: Manifest?, sealedPasswords: Bool,
    keys: SyncKeys, stateName: String
  ) throws -> Self {
    let prior = prior?.sealedPasswords == sealedPasswords ? prior : nil
    let retained = prior?.ids ?? []
    var header = JSONObject()
    var scopes = JSONObject()
    var parts = JSMap<Data>()
    for (scope, value) in snapshot {
      guard !scope.jsStartsWith("~"), let fields = value.object else {
        header[scope] = value
        continue
      }
      var inline = JSONObject()
      var refs = JSONObject()
      for (field, value) in fields {
        try Task.checkCancellation()
        if let references = prior?.scopes[scope]?[field], value == previous[scope]?[field] {
          inline[field] = .null
          refs[field] = references
          continue
        }
        var ids: [JSONValue] = []
        func add(_ part: JSONValue) throws {
          let body = part.bookmarkText()
          let bytes = Data(body.utf8)
          let id = partID(bytes, keys: keys, stateName: stateName)
          ids.append(.string(id))
          try validatePasswords(part, field: field, sealedPasswords: sealedPasswords)
          guard !retained.contains(JSKey(id)), parts[id] == nil else { return }
          guard bytes.count < UInt32.max, try JSONValue.parseBookmark(bytes, strictSyntax: true) == part else {
            throw NativeSyncCheckpoint.Failure.invalidCheckpoint
          }
          let name = name(id, stateName: stateName)
          parts[id] = try keys.seal(bytes, scopeTag: "local", fileId: name)
        }
        if let object = value.object, object.count > 0 {
          var chunk = JSONObject()
          for (key, entry) in object {
            chunk[key] = entry
            if chunk.count == 128 || (chunk.count >= 8 && boundary(key)) {
              try add(.object(chunk))
              chunk = [:]
            }
          }
          if !chunk.isEmpty { try add(.object(chunk)) }
        } else if let array = value.array, !array.isEmpty {
          for start in stride(from: 0, to: array.count, by: 128) {
            try add(.array(Array(array[start..<min(start + 128, array.count)])))
          }
        }
        if ids.isEmpty {
          inline[field] = value
        } else {
          inline[field] = .null
          refs[field] = .array(ids)
        }
      }
      header[scope] = .object(inline)
      scopes[scope] = .object(refs)
    }
    return Self(manifest: Manifest(header: header, scopes: scopes, sealedPasswords: sealedPasswords), parts: parts)
  }

  static func load(
    _ manifest: Manifest, sealedPasswords: Bool, keys: SyncKeys, stateName: String, read: (String) throws -> Data?
  ) throws -> JSONObject {
    guard sealedPasswords || !manifest.sealedPasswords else { throw NativeSyncCheckpointStorage.Failure.refused }
    var snapshot = manifest.header
    for (scope, refs) in manifest.scopes {
      guard var fields = snapshot[scope]?.object, let refs = refs.object else { throw NativeSyncCheckpointStorage.Failure.refused }
      for (field, ids) in refs {
        guard fields[field] == .null, let ids = ids.array, !ids.isEmpty else { throw NativeSyncCheckpointStorage.Failure.refused }
        var members = JSONObject()
        var items: [JSONValue] = []
        var isArray: Bool?
        for id in ids {
          try Task.checkCancellation()
          guard let id = id.string else { throw NativeSyncCheckpointStorage.Failure.refused }
          let part = try openPart(id, stateName: stateName, keys: keys, read: read)
          if let object = part.object, isArray != true {
            isArray = false
            for (key, value) in object {
              guard members[key] == nil else { throw NativeSyncCheckpointStorage.Failure.refused }
              members[key] = value
            }
          } else if let array = part.array, isArray != false {
            isArray = true
            items.append(contentsOf: array)
          } else {
            throw NativeSyncCheckpointStorage.Failure.refused
          }
        }
        fields[field] = isArray == true ? .array(items) : .object(members)
      }
      snapshot[scope] = .object(fields)
    }
    return sealedPasswords && !manifest.sealedPasswords ? try sealingPasswords(in: snapshot, keys: keys) : snapshot
  }

  static func sealingPasswords(in snapshot: JSONObject, keys: SyncKeys) throws -> JSONObject {
    let converted = try PasswordValues.convert(JSONValue.object(snapshot).bookmarkText(), .state, .seal, keys: keys)
    guard let object = try JSONValue.parseBookmark(converted, strictSyntax: true).object else {
      throw NativeSyncCheckpointStorage.Failure.refused
    }
    return object
  }

  static func verify(
    _ ids: Set<JSKey>, stateName: String, keys: SyncKeys, read: (String) throws -> Data?
  ) throws {
    for id in ids {
      try Task.checkCancellation()
      _ = try partBytes(id.text, stateName: stateName, keys: keys, read: read)
    }
  }

  private static func openPart(
    _ id: String, stateName: String, keys: SyncKeys, read: (String) throws -> Data?
  ) throws -> JSONValue {
    let bytes = try partBytes(id, stateName: stateName, keys: keys, read: read)
    guard let part = try? JSONValue.parseBookmark(bytes, strictSyntax: true) else { throw NativeSyncCheckpointStorage.Failure.refused }
    return part
  }

  private static func partBytes(
    _ id: String, stateName: String, keys: SyncKeys, read: (String) throws -> Data?
  ) throws -> Data {
    let name = name(id, stateName: stateName)
    guard let ciphertext = try read(name),
      let bytes = try? keys.open(ciphertext, scopeTag: "local", fileId: name),
      partID(bytes, keys: keys, stateName: stateName) == id
    else { throw NativeSyncCheckpointStorage.Failure.refused }
    return bytes
  }

  private static func partID(_ body: Data, keys: SyncKeys, stateName: String) -> String {
    keys.scopeTag(stateName + "/part/" + Data(SHA256.hash(data: body)).base64EncodedString())
  }

  private static func boundary(_ key: String) -> Bool {
    var hash: UInt32 = 2_166_136_261
    for byte in key.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
    return hash & 63 == 0
  }

  private static func validatePasswords(_ part: JSONValue, field: String, sealedPasswords: Bool) throws {
    guard sealedPasswords, ["records", "base", "outbox", "heldOutbox", "journal"].contains(field) else { return }
    let wrapped: JSONValue = ["scope": .object(JSONObject([(field, part)]))]
    guard try !PasswordValues.plainValues(wrapped.bookmarkText(), .state) else {
      throw NativeSyncCheckpoint.Failure.invalidCheckpoint
    }
  }

  private static func strictText(_ value: JSONValue) throws -> String {
    let text = value.bookmarkText()
    guard try JSONValue.parseBookmark(text, strictSyntax: true) == value else { throw NativeSyncCheckpoint.Failure.invalidCheckpoint }
    return text
  }
}
