import Foundation
import SolaraCore
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraSync
import SolaraSyncCore

final class NativeSyncPasswords: PasswordsHost, LedgerPasswordsHost {
  struct Context: Sendable {
    let store: Store
    let ledgerURL: URL
    let keys: SyncKeys
    let sealed: Bool
    let admitted: @Sendable () -> Bool
  }

  private let context: Context
  private let binding: NativeSyncProfile

  init(context: Context, binding: NativeSyncProfile) {
    self.context = context
    self.binding = binding
  }

  private var active: Bool { context.admitted() && binding.matches(context.store.state) }

  func engineProfile(_ profileId: String) -> String { binding.engine }

  private func check(_ engine: String) throws {
    try Task.checkCancellation()
    guard active, engine.jsEquals(binding.engine) else { throw SyncSession.Failure.interrupted }
  }

  @MainActor
  private func read(_ engine: String, sealed: Bool) async throws -> JSONValue? {
    try check(engine)
    guard sealed == context.sealed else { return nil }
    let context = self.context
    let binding = self.binding
    let value: JSONValue? = try await nativeSyncReply { receive in
      SolaraCoreEngineBridge.passwordSyncDecryptor { decryptor in
        SyncDriver.work.async {
          guard context.admitted(), binding.matches(context.store.state), let decryptor,
            let read = SyncDriver.readLogins(engine, decryptor: decryptor)
          else { return receive(nil) }
          do {
            let logins: [JSONValue] = try read.logins.compactMap { row in
              let credential = row.credential
              let realm = credential.realm ?? credential.url
              var login: JSONObject = ["username": .string(credential.username), "created": .number(credential.created ?? 0)]
              if sealed {
                guard let origin = SealedPasswords.origin(of: realm) else { return nil }
                login["origin"] = .string(origin)
                login["s"] = .string(try context.keys.sealPassword(credential.password, origin: origin, username: credential.username))
              } else {
                login["origin"] = .string(realm)
                login["url"] = .string(credential.url)
                login["password"] = .string(credential.password)
              }
              if let modified = row.modified { login["modified"] = .number(Double(modified)) }
              return .object(login)
            }
            receive(sealed ? ["logins": .array(logins), "mark": read.mark.map(JSONValue.string) ?? .null] : .array(logins))
          } catch { receive(nil) }
        }
      }
    }
    try check(engine)
    return value
  }

  func readLogins(_ engineProfile: String) async throws -> JSONValue? { try await read(engineProfile, sealed: false) }

  func readMarked(_ engineProfile: String) async throws -> JSONValue? { try await read(engineProfile, sealed: true) }

  func checkSealed(_ values: [LedgerValue]) async throws -> [JSONValue] {
    try check(binding.engine)
    guard context.sealed else { throw SyncSession.Failure.interrupted }
    return values.map { value in
      guard let fields = value.json.object, fields.count == 3, let origin = fields["o"]?.string,
        let username = fields["u"]?.string, let sealed = fields["s"]?.string else { return .bool(false) }
      return .bool((try? context.keys.openPassword(sealed, origin: origin, username: username)) != nil)
    }
  }

  @MainActor
  private func save(_ engine: String, origin: String, username: String, password: String) async throws -> Bool {
    try check(engine)
    let ok: Bool = try await nativeSyncReply { receive in
      SolaraCoreServices.savePassword(profile: engine, origin: origin, username: username, password: password) { result in
        receive(result["ok"] as? Bool == true && result["error"] == nil)
      }
    }
    try check(engine)
    return ok
  }

  @MainActor
  private func replace(_ engine: String, _ origin: String, _ username: String, _ expected: String, _ replacement: String) async throws -> Bool {
    try check(engine)
    #if DEBUG
    let env = ProcessInfo.processInfo.environment
    if SolaraCoreTestHooksAllowed(), env["SOLARA_BACKGROUND"] == "1", env["SOLARA_SYNC_REPLACE_FIXTURE"] == "1",
      let root = env["SOLARA_DATA_DIR"], !root.isEmpty {
      let gate = URL(fileURLWithPath: root).appendingPathComponent("hold-replacement")
      if FileManager.default.fileExists(atPath: gate.path) {
        try Data().write(to: gate.appendingPathExtension("ready"))
        let deadline = ContinuousClock.now + .seconds(15)
        while FileManager.default.fileExists(atPath: gate.path) {
          guard ContinuousClock.now < deadline else { throw SyncSession.Failure.interrupted }
          try await Task.sleep(for: .milliseconds(25))
        }
        try check(engine)
      }
    }
    #endif
    let changed: Result<Bool, any Error> = try await nativeSyncReply { receive in
      SolaraCoreServices.replaceSyncedPassword(profile: engine, origin: origin, username: username,
        expected: expected, replacement: replacement) { result in
        if result["uncertain"] as? Bool == true { return receive(.failure(PasswordReplacementError.uncertain)) }
        if result["refused"] as? Bool == true { return receive(.success(false)) }
        receive(result["ok"] as? Bool == true && result["error"] == nil ? .success(true) : .failure(NativeSyncEngineFailure.malformedReply))
      }
    }
    try check(engine)
    return try changed.get()
  }

  func replacePassword(_ engine: String, _ origin: String, _ username: String, _ expected: String, _ replacement: String) async throws -> Bool {
    guard !context.sealed else { return false }
    return try await replace(engine, origin, username, expected, replacement)
  }

  @MainActor
  private func delete(_ engine: String, origin: String, username: String) async throws -> Bool {
    try check(engine)
    let ok: Bool = try await nativeSyncReply { receive in
      SolaraCoreServices.deletePassword(profile: engine, origin: origin, username: username) { result in
        receive(result["ok"] as? Bool == true && result["error"] == nil)
      }
    }
    try check(engine)
    return ok
  }

  func savePassword(_ engine: String, _ origin: JSONValue?, _ username: JSONValue?, _ password: JSONValue?) async throws -> JSONValue? {
    guard !context.sealed, let origin = origin?.string, let username = username?.string, let password = password?.string else { return .bool(false) }
    return try await .bool(save(engine, origin: origin, username: username, password: password))
  }

  func deletePassword(_ engine: String, _ origin: String, _ username: String) async throws -> JSONValue? {
    try await .bool(delete(engine, origin: origin, username: username))
  }

  func deletePassword(_ engine: String, _ origin: String, _ username: String) async throws -> Bool {
    try await delete(engine, origin: origin, username: username)
  }

  func saveSealed(_ engine: String, _ value: LedgerValue, replacing previous: LedgerValue?) async throws -> Bool {
    try check(engine)
    guard context.sealed, let fields = value.json.object, fields.count == 3, let origin = fields["o"]?.string,
      let username = fields["u"]?.string, let sealed = fields["s"]?.string,
      let password = try? context.keys.openPassword(sealed, origin: origin, username: username) else { return false }
    guard let previous else { return try await save(engine, origin: origin, username: username, password: password) }
    guard previous.o.jsEquals(origin), previous.u.jsEquals(username),
      let original = try? context.keys.openPassword(previous.s, origin: origin, username: username)
    else { return false }
    return try await replace(engine, origin, username, original, password)
  }

  func writeMark(_ engine: String, _ value: String) async throws {
    try check(engine)
    let admitted: @Sendable () -> Bool = { self.active }
    let reply = try await nativeSyncEngineCall(
      "ac_passwords_mark", engine: engine, arguments: ["key": "solara_sync_ledger", "value": .string(value)], admitted: admitted)
    try check(engine)
    guard reply["ok"] == .bool(true) else { throw NativeSyncEngineFailure.malformedReply }
  }

  @MainActor
  func readForMigration() async throws -> [SolaraSyncCore.CodeUnits: SolaraSyncCore.LedgerMigration.Login]? {
    let engine = binding.engine
    try check(engine)
    let context = self.context
    let binding = self.binding
    let logins: [SolaraSyncCore.CodeUnits: SolaraSyncCore.LedgerMigration.Login]? = try await nativeSyncReply { receive in
      SolaraCoreEngineBridge.passwordSyncDecryptor { decryptor in
        SyncDriver.work.async {
          guard context.admitted(), binding.matches(context.store.state), let decryptor,
            let read = SyncDriver.readLogins(engine, decryptor: decryptor) else { return receive(nil) }
          receive(SolaraSyncCore.LedgerMigration.logins(read.logins.map { row in
            let c = row.credential
            return (realm: c.realm ?? c.url, username: c.username, password: c.password)
          }))
        }
      }
    }
    try check(engine)
    return logins
  }

  func readLedgerDocument() -> DocumentRead {
    guard active, !Task.isCancelled else { return .failure("Ledger access unavailable") }
    return Self.readLedgerDocument(context.ledgerURL)
  }

  static func readLedgerDocument(_ url: URL) -> DocumentRead {
    do {
      guard let bytes = try PairingPOSIXDurableIO().readDurablyIfPresent(url, limit: Int.max) else { return .missing }
      guard let text = String(data: bytes, encoding: .utf8),
        let wire = try? JSONValue.parseBookmark(text, strictSyntax: true), NativeWireKeys.decodeValue(wire) != nil else {
        return .failure("Ledger admission failed")
      }
      return .contents(text)
    } catch { return .failure("Ledger read failed") }
  }

  func writeLedgerDocument(_ contents: String, replacing expected: DocumentRead) -> Bool {
    guard active, !Task.isCancelled, case .doc = SolaraSync.readLedgerDocument(expected) else { return false }
    let bytes: Data?
    switch expected {
    case .missing: bytes = nil
    case .contents(let text): bytes = Data(text.utf8)
    case .failure: return false
    }
    do {
      return try DocumentStore.compareAndWrite(context.ledgerURL.lastPathComponent, expected: bytes, contents: contents) {
        self.active && !Task.isCancelled
      }
    } catch { return false }
  }

  func sleep(_ ms: Double) async { try? await Task.sleep(for: .milliseconds(ms)) }
}
