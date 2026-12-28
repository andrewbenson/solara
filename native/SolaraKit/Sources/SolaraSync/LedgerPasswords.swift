import Foundation
import SolaraModel

public enum DocumentRead: Sendable, Equatable {
  case contents(String)
  case missing
  case failure(String)
}

public enum PasswordReplacementError: Error { case uncertain, differentSavedValues }

public enum PasswordReplacementReply: Sendable {
  case saved, refused, differentSavedValues, uncertain, malformed

  public init(_ reply: NSDictionary) {
    func flag(_ key: String) -> Bool {
      guard let value = reply[key] as? NSNumber else { return false }
      return CFGetTypeID(value) == CFBooleanGetTypeID() && value.boolValue
    }
    if flag("uncertain") { self = .uncertain }
    else if flag("ok"), reply.count == 1 { self = .saved }
    else if flag("refused"), reply.count == 1 { self = .refused }
    else if flag("refused"), reply.count == 2, let reason = reply["reason"] as? String {
      self = reason == "differentSavedValues" ? .differentSavedValues : .refused
    } else { self = .malformed }
  }
}

struct PasswordConflictSites: Sendable {
  private var names = OrderedSet<JSKey>()
  var hosts: [String] { names.map(\.text) }

  mutating func insert(_ origin: String) {
    guard origin.utf8.allSatisfy({ (33...126).contains($0) }),
      let url = URLComponents(string: origin, encodingInvalidCharacters: false),
      url.scheme == "https" || url.scheme == "http", let host = url.percentEncodedHost?.lowercased(),
      host.utf8.count <= 253, url.user == nil, url.password == nil, url.path.isEmpty,
      url.query == nil, url.fragment == nil, !origin.jsEndsWith(":"),
      url.port.map({ (1...65535).contains($0) }) ?? true,
      origin.lowercased() == "\(url.scheme ?? "")://\(host)" + (url.port.map { ":\($0)" } ?? "") else { return }
    let labels = host.jsSplit(".")
    guard let last = labels.last, last.contains(where: { $0.isLetter }), !last.jsStartsWith("0x"),
      labels.allSatisfy({ label in
        (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
          label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
      }) else { return }
    names.insert(JSKey(host))
  }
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

struct ExpectedReplacement: Sendable, Equatable {
  let local: String
  let target: String
  var refused = false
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
  var expectedPasswords = [JSKey: ExpectedReplacement]()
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
