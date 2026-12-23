import Foundation

public enum AgentAccess: String, Codable, Comparable, Sendable {
  case off, read, act, developer

  public static func < (lhs: Self, rhs: Self) -> Bool {
    switch (lhs, rhs) {
    case (.off, .read), (.off, .act), (.off, .developer), (.read, .act), (.read, .developer), (.act, .developer): true
    default: false
    }
  }
}

public struct AgentClient: Codable, Sendable {
  public enum Scope: Codable, Sendable {
    case all
    case only(Set<String>)
  }

  public var cap: AgentAccess
  public var scope: Scope
  public let registration: UUID?

  public init(cap: AgentAccess = .read, scope: Scope = .all, registration: UUID? = nil) {
    self.registration = registration
    self.cap = cap
    self.scope = scope
  }
}

public struct AgentPolicy: Codable, Sendable {
  private struct Entry: Codable, Sendable {
    let createdAt: Double
    var level: AgentAccess
  }

  public var enabled = false
  public var ownerExecEnabled = false
  public var clients: [String: AgentClient] = [:]
  private var profiles: [String: Entry] = [:]

  public init() {}

  public func level(client: String, profile: Profile, incognito: Bool) -> AgentAccess {
    guard enabled, !incognito, !Ids.isIncognitoProfile(profile.id), !client.isEmpty,
      let grant = clients[client], let entry = profiles[profile.id], entry.createdAt == profile.createdAt else { return .off }
    if case .only(let ids) = grant.scope, !ids.contains(profile.id) { return .off }
    return min(entry.level, grant.cap)
  }

  package func allowsContinuation(from previous: AgentPolicy, client: String, profile: Profile) -> Bool {
    guard level(client: client, profile: profile, incognito: false) > .off,
      previous.level(client: client, profile: profile, incognito: false) > .off,
      let old = previous.profiles[profile.id], let current = profiles[profile.id],
      let before = previous.clients[client], let after = clients[client] else { return false }
    return current.level >= old.level && after.cap >= before.cap
  }

  public func level(for profile: Profile) -> AgentAccess {
    guard let entry = profiles[profile.id], entry.createdAt == profile.createdAt else { return .off }
    return entry.level
  }

  public mutating func setLevel(_ level: AgentAccess, for profile: Profile) {
    guard profiles[profile.id]?.createdAt == profile.createdAt else { return }
    profiles[profile.id]?.level = level
  }

  package mutating func reconcile(_ live: [Profile], blocked: Set<String>) {
    var next: [String: Entry] = [:]
    var retained = Set<String>()
    for profile in live {
      let id = profile.id
      var entry = Entry(createdAt: profile.createdAt, level: .read)
      if let existing = profiles[id], existing.createdAt == profile.createdAt {
        entry = existing
        retained.insert(id)
      }
      if blocked.contains(id) { entry.level = .off }
      next[id] = entry
    }
    profiles = next
    restrictScopes(to: retained)
  }

  package mutating func restrictScopes(to allowed: Set<String>? = nil) {
    let ids = allowed ?? Set(profiles.keys)
    for (client, grant) in clients {
      if case .only(let selected) = grant.scope {
        clients[client]?.scope = .only(selected.intersection(ids))
      }
    }
  }
}
