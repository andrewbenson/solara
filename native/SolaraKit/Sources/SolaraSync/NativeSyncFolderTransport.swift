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
