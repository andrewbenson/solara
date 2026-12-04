import Foundation
import SolaraModel

public enum DocumentRead: Sendable, Equatable {
  case contents(String)
  case missing
  case failure(String)
}

public protocol LedgerPasswordsHost: AnyObject, Sendable {
  func engineProfile(_ profileId: String) -> String
  func readMarked(_ engineProfile: String) async throws -> JSONValue?
  func checkSealed(_ values: [LedgerValue]) async throws -> [JSONValue]
  func saveSealed(_ engineProfile: String, _ value: LedgerValue, replacing previous: LedgerValue?) async throws -> Bool
  func deletePassword(_ engineProfile: String, _ origin: String, _ username: String) async throws -> Bool
  func writeMark(_ engineProfile: String, _ value: String) async throws
  func readLedgerDocument() -> DocumentRead
  func writeLedgerDocument(_ contents: String, replacing expected: DocumentRead) -> Bool
  func sleep(_ ms: Double) async
}

public func replaceSealedLogin(
  remove: () async throws -> Bool,
  save: () async throws -> Bool,
  restore: @escaping @Sendable () async throws -> Bool
) async throws -> Bool {
  try Task.checkCancellation()
  guard try await remove() else { return false }
  let saved: Bool
  do {
    try Task.checkCancellation()
    saved = try await save()
  } catch {
    try await restoreSealedLogin(restore)
    throw error
  }
  if !saved { try await restoreSealedLogin(restore) }
  return saved
}

public enum SealedLoginReplacementFailure: Error {
  case restorationRefused
}

private func restoreSealedLogin(_ restore: @escaping @Sendable () async throws -> Bool) async throws {
  guard try await Task.detached(operation: restore).value else {
    throw SealedLoginReplacementFailure.restorationRefused
  }
}

public struct LedgerPasswordsMemory: Sendable, Equatable {
  public var lastRead: Double
  public var quietUntil: Double
  public var unconfirmed: OrderedSet<JSKey>
  public var claimed: OrderedSet<JSKey>
  public var held: OrderedSet<JSKey>
  public var heldDigests: OrderedDict<JSKey, String>
  public var confirmed: OrderedSet<JSKey>
  public var restoring: OrderedDict<JSKey, String>
  public var judgedForFolder: OrderedSet<JSKey>

  public init(
    lastRead: Double = 0, quietUntil: Double = 0, unconfirmed: OrderedSet<JSKey> = OrderedSet(), claimed: OrderedSet<JSKey> = OrderedSet(),
    held: OrderedSet<JSKey> = OrderedSet(), heldDigests: OrderedDict<JSKey, String> = OrderedDict(), confirmed: OrderedSet<JSKey> = OrderedSet(),
    restoring: OrderedDict<JSKey, String> = OrderedDict(), judgedForFolder: OrderedSet<JSKey> = OrderedSet()
  ) {
    self.lastRead = lastRead
    self.quietUntil = quietUntil
    self.unconfirmed = unconfirmed
    self.claimed = claimed
    self.held = held
    self.heldDigests = heldDigests
    self.confirmed = confirmed
    self.restoring = restoring
    self.judgedForFolder = judgedForFolder
  }
}
