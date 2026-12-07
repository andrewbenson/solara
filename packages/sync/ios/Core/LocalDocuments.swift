import Foundation

public enum LocalDocuments {
  public struct CheckpointFiles: Sendable {
    public enum Failure: Error { case refused }

    private static let namePattern = try! NSRegularExpression(
      pattern: #"\A(?:sync\.json|sync-checkpoint\.nns|(?:sync-pairing-[0-9a-f]{64}-)?sync-state\.nns)\z"#)
    private let directory: URL

    public init(directory: URL) throws {
      let resolved = try PairingDurableStore.canonical(directory)
      try PairingPOSIXDurableIO.validateLocalPlacement(resolved)
      self.directory = resolved
    }

    public func withExclusiveAccess<T>(_ work: () throws -> T) throws -> T {
      try PairingPOSIXDurableIO().withExclusiveDirectory(directory, work)
    }

    public func read(_ name: String) throws -> Data? {
      try PairingPOSIXDurableIO().readDurablyIfPresent(url(name), limit: Int.max)
    }

    public func readEvidence(_ name: String) throws -> Data? {
      try PairingPOSIXDurableIO().readDurablyIfPresent(evidenceURL(name), limit: Int.max)
    }

    public func removeEvidence(_ name: String) throws {
      guard name.range(of: #"\A(?:sync-pairing-[0-9a-f]{64}-)?sync-(?:journal-b-[0-9a-f-]+|state-d-[0-9A-Za-z-]+)\.nns\z"#, options: .regularExpression) != nil
      else { throw Failure.refused }
      try PairingPOSIXDurableIO().removeDurably(evidenceURL(name))
    }

    private func evidenceURL(_ name: String) throws -> URL {
      let pattern = #"\A(?:sync-pairing-[0-9a-f]{64}-)?sync-(?:journal\.nns|journal-b-[0-9a-f-]+\.nns|state-d-[0-9A-Za-z-]+\.nns)\z"#
      guard name.range(of: pattern, options: .regularExpression) != nil else { throw Failure.refused }
      return directory.appendingPathComponent(name, isDirectory: false)
    }

    public func insert(_ data: Data, at name: String) throws {
      try PairingPOSIXDurableIO().createExclusive(data, at: url(name))
    }

    public func replace(_ data: Data, at name: String) throws {
      try PairingPOSIXDurableIO().replace(data, at: url(name))
    }

    public func remove(_ name: String) throws {
      try PairingPOSIXDurableIO().removeDurably(url(name))
    }

    private func url(_ name: String) throws -> URL {
      guard Self.namePattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil else { throw Failure.refused }
      return directory.appendingPathComponent(name, isDirectory: false)
    }
  }

  public struct JournalFiles: Sendable {
    public enum Failure: Error { case refused }

    private static let namePattern = try! NSRegularExpression(
      pattern: #"\A(?:sync-pairing-[0-9a-f]{64}-)?sync-journal-b-(?:[0-9a-f]{4})+-[1-9][0-9]*\.nns\z"#)
    private let directory: URL

    public init(directory: URL) throws {
      let resolved = try PairingDurableStore.canonical(directory)
      try PairingPOSIXDurableIO.validateLocalPlacement(resolved)
      self.directory = resolved
    }

    public func read(_ name: String) throws -> String? {
      guard let bytes = try PairingPOSIXDurableIO().readDurablyIfPresent(url(name), limit: Int.max) else { return nil }
      guard let text = String(data: bytes, encoding: .utf8) else { throw Failure.refused }
      return text
    }

    public func insert(_ name: String, contents: String) throws {
      try PairingPOSIXDurableIO().createExclusive(Data(contents.utf8), at: url(name))
    }

    public func remove(_ name: String) throws {
      try PairingPOSIXDurableIO().removeDurably(url(name))
    }

    private func url(_ name: String) throws -> URL {
      guard Self.namePattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil else { throw Failure.refused }
      return directory.appendingPathComponent(name, isDirectory: false)
    }
  }

  public enum Kind: String, Sendable {
    case state
    case journal

    public var fileId: String { "\(rawValue).v2" }

    public func fileId(part: String?) -> String { part.map { "\(fileId).\($0)" } ?? fileId }
    var shape: PasswordValues.Shape { self == .state ? .state : .journal }
  }

  static let scopeTag = "local"
  public static func legacyFileId(part: String?) -> String { part.map { "state.\($0)" } ?? "state" }

  public static func seal(_ body: String, _ kind: Kind, part: String? = nil, keys: SyncKeys) throws -> Data {
    if try PasswordValues.plainValues(body, kind.shape) { throw PasswordValues.Refused(key: kind.rawValue, reason: "a plain password in the local \(kind.rawValue)") }
    return try keys.seal(wrap(body), scopeTag: scopeTag, fileId: kind.fileId(part: part))
  }

  public static func open(
    _ sealed: Data, _ kind: Kind, part: String? = nil, keys: SyncKeys, validateJSON: (String) -> Bool = { _ in true }
  ) -> String? {
    if let plain = try? keys.open(sealed, scopeTag: scopeTag, fileId: kind.fileId(part: part)) {
      guard validateJSON(String(decoding: plain, as: UTF8.self)) else { return nil }
      return unwrap(plain)
    }
    guard let legacy = try? keys.open(sealed, scopeTag: scopeTag, fileId: legacyFileId(part: part)) else { return nil }
    let body = String(decoding: legacy, as: UTF8.self)
    guard validateJSON(body) else { return nil }
    return try? PasswordValues.convert(body, kind.shape, .seal, keys: keys)
  }

  static func wrap(_ body: String) -> Data {
    Data("{\"sealedPasswords\":1,\"body\":\(PasswordText.jsonString(body))}".utf8)
  }

  static func unwrap(_ data: Data) -> String? {
    var scanner = JSONScanner(Array(data))
    guard let root = try? scanner.document(), let flag = root.member("sealedPasswords"), case .other = flag.kind,
      String(decoding: Array(data)[flag.range], as: UTF8.self) == "1"
    else { return nil }
    return root.member("body")?.text
  }
}
