import Foundation
import SolaraModel
import SolaraSyncCore

public actor NativeSyncFolderTransport: SyncTransport {
  public enum Failure: Error {
    case readRefused
    case writeRefused
  }

  private let vault: SyncVault
  private let keys: SyncKeys
  private let sealedPasswords: Bool
  private let admitted: @Sendable () -> Bool

  public init(folder: URL, keys: SyncKeys, sealedPasswords: Bool, admitted: @escaping @Sendable () -> Bool = { true }) {
    vault = SyncVault(folder: folder, keys: keys)
    self.keys = keys
    self.sealedPasswords = sealedPasswords
    self.admitted = admitted
  }

  public init(folder: URL, entropy: Data, sealedPasswords: Bool) {
    self.init(folder: folder, keys: SyncKeys(entropy: entropy), sealedPasswords: sealedPasswords)
  }

  private func checkAdmission() throws {
    try Task.checkCancellation()
    guard admitted() else { throw CancellationError() }
  }

  public func chainStatus() throws -> String {
    try checkAdmission()
    let values = try? vault.folder.resourceValues(forKeys: [.isDirectoryKey])
    guard values?.isDirectory == true else { return "unavailable" }
    let present = vault.chainExists()
    try checkAdmission()
    return present ? "ok" : "missing"
  }

  public func read(_ scope: String, _ known: [String]) throws -> Listing {
    try checkAdmission()
    let raw: SyncVault.Listing
    do { raw = try vault.readFromExistingChain(scope: scope, skipping: known) }
    catch { throw Failure.readRefused }
    try checkAdmission()
    var files: [(String, String)] = []
    var damaged = raw.damaged.map { ($0.id, $0.age * 1_000) }
    for file in raw.files {
      try checkAdmission()
      guard let payload = String(data: file.payload, encoding: .utf8),
        (try? JSONValue.parseBookmark(payload, strictSyntax: true)) != nil
      else {
        damaged.append((file.id, 0))
        continue
      }
      if sealedPasswords {
        if let sealed = try? PasswordValues.convert(payload, .folderFile, .seal, keys: keys) {
          files.append((file.id, sealed))
        } else {
          damaged.append((file.id, 0))
        }
      } else {
        files.append((file.id, payload))
      }
    }
    return Listing(files: files, pending: raw.pending, damaged: damaged, present: raw.present)
  }

  enum ReplicaRead: Sendable {
    case file(JSONValue)
    case pending
    case notDownloaded
    case damaged(Double)
  }

  func inventory(_ scope: String) throws -> [SyncVault.Entry] {
    try checkAdmission()
    do {
      return try autoreleasepool { try vault.entriesFromExistingChain(scope) }
    } catch {
      throw NativeSyncJournal.Failure.inconclusiveListing
    }
  }

  func readReplica(_ scope: String, _ entry: SyncVault.Entry, requestDownload: Bool) throws -> ReplicaRead {
    try checkAdmission()
    return autoreleasepool {
      switch vault.readEntry(entry, scope: scope, requestDownload: requestDownload) {
      case .pending: return .pending
      case .notDownloaded: return .notDownloaded
      case .damaged(let age): return .damaged(age * 1_000)
      case .payload(let data):
        guard let file = try? JSONValue.parseBookmark(data, strictSyntax: true), admissibleReplicaFile(file) else {
          return .damaged(0)
        }
        guard sealedPasswords, hasPasswordRecords(file) else { return .file(file) }
        guard let text = String(data: data, encoding: .utf8),
          let sealed = try? PasswordValues.convert(text, .folderFile, .seal, keys: keys),
          let converted = try? JSONValue.parseBookmark(sealed, strictSyntax: true) else { return .damaged(0) }
        return .file(converted)
      }
    }
  }

  private func hasPasswordRecords(_ file: JSONValue) -> Bool {
    if file["kind"] == "log" {
      return file["ops"]?.array?.contains { $0["k"]?.string?.jsStartsWith("pw:") == true } == true
    }
    return file["records"]?.object?.contains { key, _ in key.jsStartsWith("pw:") } == true
  }

  func firstPruneWitness(_ scope: String, candidates: [(id: String, fingerprint: String)]) throws -> String? {
    try checkAdmission()
    return vault.firstPruneWitness(scope: scope, candidates: candidates)
  }

  func prune(_ scope: String, snapshot: String, version: String, targets: [(id: String, fingerprint: String)], before: Double) throws -> [String] {
    try checkAdmission()
    let removed = try vault.pruneCovered(scope: scope, snapshot: snapshot, version: version, targets: targets,
      modifiedBefore: before / 1_000, admitted: admitted)
    try checkAdmission()
    return removed
  }

  public func write(_ scope: String, _ payload: String) throws -> String {
    try checkAdmission()
    guard let file = try? JSONValue.parseBookmark(payload, strictSyntax: true), admissibleReplicaFile(file) else {
      throw Failure.writeRefused
    }
    let receipt: String
    do {
      let body = sealedPasswords ? try SealedPasswords.folderPayload(payload, keys: keys) : payload
      try checkAdmission()
      receipt = try vault.writeToExistingChain(scope: scope, payload: Data(body.utf8), admitted: admitted)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw Failure.writeRefused
    }
    try checkAdmission()
    return receipt
  }

  public func remove(_ scope: String, _ ids: [String]) throws {
    try checkAdmission()
    try vault.removeFromExistingChain(scope: scope, ids: ids, admitted: admitted)
    try checkAdmission()
  }
}
