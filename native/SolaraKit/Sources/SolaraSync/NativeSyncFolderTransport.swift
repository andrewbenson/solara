import Foundation
import SolaraModel
import SolaraSyncCore

public actor NativeSyncFolderTransport: SyncTransport {
  public enum Failure: Error {
    case readRefused
    case writeRefused
    case pruneRefused
  }

  private let vault: SyncVault
  private let keys: SyncKeys
  private let sealedPasswords: Bool

  public init(folder: URL, keys: SyncKeys, sealedPasswords: Bool) {
    vault = SyncVault(folder: folder, keys: keys)
    self.keys = keys
    self.sealedPasswords = sealedPasswords
  }

  public init(folder: URL, entropy: Data, sealedPasswords: Bool) {
    self.init(folder: folder, keys: SyncKeys(entropy: entropy), sealedPasswords: sealedPasswords)
  }

  public func read(_ scope: String, _ known: [String]) throws -> Listing {
    try Task.checkCancellation()
    let raw: SyncVault.Listing
    do { raw = try vault.readFromExistingChain(scope: scope, skipping: known) }
    catch { throw Failure.readRefused }
    try Task.checkCancellation()
    var files: [(String, String)] = []
    var damaged = raw.damaged.map { ($0.id, $0.age * 1_000) }
    for file in raw.files {
      try Task.checkCancellation()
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
    try Task.checkCancellation()
    guard let file = try? JSONValue.parseBookmark(payload, strictSyntax: true), admissibleReplicaFile(file) else {
      throw Failure.writeRefused
    }
    let receipt: String
    do {
      let body = sealedPasswords ? try SealedPasswords.folderPayload(payload, keys: keys) : payload
      try Task.checkCancellation()
      receipt = try vault.writeToExistingChain(scope: scope, payload: Data(body.utf8))
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw Failure.writeRefused
    }
    try Task.checkCancellation()
    return receipt
  }

  public func remove(_ scope: String, _ ids: [String]) throws {
    try Task.checkCancellation()
    guard ids.isEmpty else { throw Failure.pruneRefused }
  }
}
