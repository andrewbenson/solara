import Foundation
import SolaraModel
import SolaraSyncCore

public struct LegacyLedgerAdmission: Sendable {
  public private(set) var migrationTried = false

  public init() {}

  public enum Pause: Sendable, Equatable {
    case older
    case newer
    case unreadable
    case unwritable
  }

  public struct Fence: Sendable, Equatable {
    fileprivate let recoveryID: UUID
    public let generation: UInt64
  }

  public func pause(for read: DocumentRead, unwritable: Bool = false) -> Pause? {
    switch legacyLedgerDocument(read) {
    case .older: migrationTried ? .older : nil
    case .newer: .newer
    case .unreadable: .unreadable
    case .doc: unwritable ? .unwritable : nil
    }
  }

  public mutating func prepare(
    _ read: DocumentRead, recovery: LegacySyncRecovery, generation: UInt64, keys: SyncKeys
  ) -> Migration? {
    guard recovery.sealedPasswords, recovery.recordsKnown, !recovery.journalRefused,
      case .contents(let text) = read, legacyLedgerDocument(read) == .older
    else { return nil }
    migrationTried = true
    return Migration(source: text, recovery: recovery, fence: recovery.ledgerFence(generation: generation), keys: keys)
  }

  public struct LedgerReplacement: Sendable {
    public let text: String
    private let source: String
    private let fence: Fence

    fileprivate init(text: String, source: String, fence: Fence) {
      self.text = text
      self.source = source
      self.fence = fence
    }

    public func canReplace(_ current: DocumentRead, at currentFence: Fence?) -> Bool {
      guard !Task.isCancelled, currentFence == fence, case .contents(let text) = current else { return false }
      return text.utf8.elementsEqual(source.utf8)
    }
  }

  public struct Migration: Sendable {
    private let source: String
    private let recovery: LegacySyncRecovery
    private let fence: Fence
    private let keys: SyncKeys

    fileprivate init(source: String, recovery: LegacySyncRecovery, fence: Fence, keys: SyncKeys) {
      self.source = source
      self.recovery = recovery
      self.fence = fence
      self.keys = keys
    }

    public func commit(
      engineProfile: (String) -> String,
      readLogins: (String) async throws -> [CodeUnits: LedgerMigration.Login]?,
      activeFence: () -> Fence?,
      compareAndWrite: (LedgerReplacement) throws -> Bool
    ) async throws -> Bool {
      try Task.checkCancellation()
      guard activeFence() == fence, LedgerMigration.needsMigration(source),
        let profiles = (try? JSONValue.parseBookmark(source, strictSyntax: true))?["profiles"]?.object
      else { return false }
      var scopes = JSMap<String>()
      let links = recovery.document["profiles"]?.object ?? [:]
      let linkKeys = NativeWireKeys(links.keys)
      for (profile, link) in links {
        guard let native = linkKeys.native(profile), let syncId = link["syncId"]?.string.flatMap(NativeWireKeys.decode)
        else { return false }
        scopes[BookmarkString.encode(engineProfile(native))] = "p:" + syncId
      }
      let recoveredScopes = recovery.document["scopes"]?.object ?? [:]
      let scopeKeys = NativeWireKeys(recoveredScopes.keys)
      var admittedState: JSONObject = [:]
      for (scope, value) in recoveredScopes {
        guard scopeKeys.native(scope) != nil, let records = value["records"]?.object else { return false }
        let recordKeys = NativeWireKeys(records.keys)
        let admitted = JSONObject(records.compactMap { key, record in
          recordKeys.native(key) == nil ? nil : (key, record)
        })
        admittedState[scope] = ["records": .object(admitted)]
      }
      let state = JSONValue.object(admittedState).bookmarkText()
      let profileKeys = NativeWireKeys(profiles.keys)
      var pending: [(wire: String, native: String)] = []
      for (profile, ledger) in profiles {
        guard let entries = ledger["keys"]?.object, !entries.isEmpty else { continue }
        let ledgerKeys = NativeWireKeys(entries.keys)
        guard let native = profileKeys.native(profile), entries.keys.allSatisfy({ ledgerKeys.native($0) != nil }) else { return false }
        pending.append((profile, native))
      }
      var inputs = JSMap<LedgerMigration.Profile>()
      for (profile, native) in pending {
        let logins = try await readLogins(native)
        try Task.checkCancellation()
        guard activeFence() == fence, let logins else { return false }
        let records = scopes[profile].map { LedgerMigration.records(fromState: state, scope: $0, keys: keys) } ?? [:]
        inputs[profile] = LedgerMigration.Profile(logins: logins, records: records)
      }
      guard activeFence() == fence,
        let migrated = try? LedgerMigration.migrate(source, keys: keys, profile: { inputs[BookmarkString.encode($0)] }),
        case .doc = legacyLedgerDocument(.contents(migrated))
      else { return false }
      try Task.checkCancellation()
      return try compareAndWrite(LedgerReplacement(text: migrated, source: source, fence: fence))
    }
  }
}

public extension LegacySyncRecovery {
  func ledgerFence(generation: UInt64) -> LegacyLedgerAdmission.Fence {
    LegacyLedgerAdmission.Fence(recoveryID: evidenceID, generation: generation)
  }
}

private func legacyLedgerDocument(_ read: DocumentRead) -> LedgerDocumentState {
  switch read {
  case .missing: readLedgerDocument(nil as String?)
  case .failure: .unreadable
  case .contents(let text): classifyLedgerDocument(try? JSONValue.parseBookmark(text, strictSyntax: true))
  }
}
