import Foundation
import SolaraModel

public struct AgentGrants {
  public let file: URL

  public init(root: URL) {
    file = root.appendingPathComponent("AgentGrants.json")
  }

  public func read() -> AgentPolicy {
    (try? load()) ?? AgentPolicy()
  }

  public func reconcile(_ profiles: [Profile], blocked: Set<String>) throws {
    let normal = profiles.filter { ProfileDataCleanup.validProfileId($0.id) }
    guard Set(normal.map(\.id)).count == normal.count else { throw CocoaError(.fileReadCorruptFile) }
    var policy: AgentPolicy
    do {
      policy = try load()
    } catch CocoaError.fileReadNoSuchFile {
      policy = AgentPolicy()
    }
    policy.reconcile(normal, blocked: blocked)
    try save(policy)
  }

  public func reset(_ profiles: [Profile]) throws {
    var policy = AgentPolicy()
    policy.reconcile(profiles.filter { ProfileDataCleanup.validProfileId($0.id) }, blocked: [])
    try save(policy)
  }

  public func update(_ change: (inout AgentPolicy) -> Void) throws {
    var policy = try load()
    change(&policy)
    policy.restrictScopes()
    try save(policy)
  }

  public func load() throws -> AgentPolicy {
    try PrivateAgentFile(file: file).load(AgentPolicy.self)
  }

  private func save(_ policy: AgentPolicy) throws {
    try PrivateAgentFile(file: file).save(policy)
  }
}

struct PrivateAgentFile {
  let file: URL

  func load<T: Decodable>(_ type: T.Type) throws -> T {
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      attributes[.ownerAccountID] as? UInt32 == getuid(),
      attributes[.referenceCount] as? Int == 1,
      attributes[.posixPermissions] as? Int == 0o600 else { throw CocoaError(.fileReadNoPermission) }
    return try JSONDecoder().decode(type, from: Data(contentsOf: file))
  }

  func save<T: Encodable>(_ policy: T) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let temporary = file.appendingPathExtension(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let data = try JSONEncoder().encode(policy)
    guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600])
      else { throw CocoaError(.fileWriteUnknown) }
    guard rename(temporary.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  }
}
