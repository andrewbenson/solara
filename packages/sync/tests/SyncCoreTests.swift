import Foundation
import Darwin
import XCTest
@testable import SolaraLegacySyncCore

enum SyncTestDirectory {
  static var url: URL {
    let path = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
    guard let pointer = realpath(path, nil) else { preconditionFailure("test temporary directory unavailable") }
    defer { free(pointer) }
    return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
  }
}

final class RecoveryPhraseTests: XCTestCase {
  func testReferenceVectors() throws {
    let vectors: [(UInt8, String)] = [
      (0x00, Array(repeating: "abandon", count: 23).joined(separator: " ") + " art"),
      (0x7f, "legal winner thank year wave sausage worth useful legal winner thank year wave sausage worth useful legal winner thank year wave sausage worth title"),
      (0x80, "letter advice cage absurd amount doctor acoustic avoid letter advice cage absurd amount doctor acoustic avoid letter advice cage absurd amount doctor acoustic bless"),
      (0xff, Array(repeating: "zoo", count: 23).joined(separator: " ") + " vote"),
    ]
    for (byte, phrase) in vectors {
      let entropy = Data(repeating: byte, count: 32)
      XCTAssertEqual(RecoveryPhrase.words(for: entropy).joined(separator: " "), phrase)
      XCTAssertEqual(try RecoveryPhrase.entropy(from: phrase), entropy)
    }
  }
}

final class SyncCryptoTests: XCTestCase {
  let keys = SyncKeys(entropy: RecoveryPhrase.generateEntropy())

  func testSyncFormatIsUnchanged() throws {
    let keys = SyncKeys(entropy: Data(repeating: 0, count: 32))
    XCTAssertEqual(keys.chainTag, "gbcx4r55mk3rlaegbggknyx4ta")
    XCTAssertEqual(keys.scopeTag("app"), "nr4ncp5iyqzqgjn6ol4zksqtne")
    let sealed = try XCTUnwrap(Data(base64Encoded: try String(contentsOf: URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().appendingPathComponent("fixtures/sealed-0.2.32.b64"), encoding: .utf8)
      .trimmingCharacters(in: .whitespacesAndNewlines)))
    XCTAssertEqual(try keys.open(sealed, scopeTag: keys.scopeTag("app"), fileId: "f1"), Data("from 0.2.32".utf8))
  }

  func testTamperingIsDetected() throws {
    let sealed = try keys.seal(Data("bookmark".utf8), scopeTag: "s", fileId: "f")
    for index in [4, 10, 16, 40, sealed.count - 1] {
      var bad = sealed
      bad[index] ^= 0x01
      XCTAssertThrowsError(try keys.open(bad, scopeTag: "s", fileId: "f")) { XCTAssertEqual($0 as? SyncKeys.Failure, .authentication) }
    }
    XCTAssertThrowsError(try keys.open(sealed.prefix(sealed.count / 2), scopeTag: "s", fileId: "f"))
    XCTAssertThrowsError(try keys.open(sealed.prefix(10), scopeTag: "s", fileId: "f")) { XCTAssertEqual($0 as? SyncKeys.Failure, .format) }
    XCTAssertThrowsError(try keys.open(Data(), scopeTag: "s", fileId: "f")) { XCTAssertEqual($0 as? SyncKeys.Failure, .format) }
    XCTAssertThrowsError(try keys.open(sealed, scopeTag: "s", fileId: "g")) { XCTAssertEqual($0 as? SyncKeys.Failure, .authentication) }
    XCTAssertThrowsError(try keys.open(sealed, scopeTag: "t", fileId: "f")) { XCTAssertEqual($0 as? SyncKeys.Failure, .authentication) }
  }

  func testWrongPhraseCantOpen() throws {
    let sealed = try keys.seal(Data("bookmark".utf8), scopeTag: "s", fileId: "f")
    let other = SyncKeys(entropy: RecoveryPhrase.generateEntropy())
    XCTAssertThrowsError(try other.open(sealed, scopeTag: "s", fileId: "f")) { XCTAssertEqual($0 as? SyncKeys.Failure, .authentication) }
    XCTAssertNotEqual(other.chainTag, keys.chainTag)
  }
}

final class SyncVaultTests: XCTestCase {
  var folder: URL!
  let entropy = RecoveryPhrase.generateEntropy()
  var vault: SyncVault!

  override func setUpWithError() throws {
    folder = SyncTestDirectory.url.appendingPathComponent("ac-sync-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    vault = SyncVault(folder: folder, keys: SyncKeys(entropy: entropy))
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: folder)
  }

  func testFolderHoldsNoPlaintext() throws {
    try vault.createChain()
    let secrets = ["https://secret-bank.example/login", "Quarterly Plans", "hunter2-password", "alice@example.com"]
    try vault.write(scope: "p:default", payload: try JSONSerialization.data(withJSONObject: ["secrets": secrets]))
    let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
    XCTAssertFalse(files.isEmpty)
    for url in files {
      let name = url.deletingPathExtension().lastPathComponent
      XCTAssertTrue(Base32.isTag(name), name)
      for secret in secrets + ["default", "app"] {
        XCTAssertFalse(url.path.dropFirst(folder.path.count).contains(secret))
      }
      guard let data = try? Data(contentsOf: url) else { continue }
      for secret in secrets { XCTAssertNil(data.range(of: Data(secret.utf8)), "\(secret) in \(url.lastPathComponent)") }
    }
  }

  func testDeleteChainLeavesOtherPhrases() throws {
    try vault.createChain()
    try vault.write(scope: "app", payload: Data("mine".utf8))
    let other = SyncVault(folder: folder, keys: SyncKeys(entropy: RecoveryPhrase.generateEntropy()))
    try other.createChain()
    try other.write(scope: "app", payload: Data("theirs".utf8))
    try vault.deleteChain()
    XCTAssertFalse(vault.chainExists())
    XCTAssertEqual(other.read(scope: "app", skipping: []).files.count, 1)
  }

  func testStrictWriteSweepsOnlyExpiredStagingFiles() throws {
    try vault.createChain()
    let scope = "app"
    let directory = vault.scopeURL(scope)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let expired = Date().addingTimeInterval(-8 * 86_400)
    let stale = directory.appendingPathComponent(".pending-" + SyncKeys.newFileId())
    let fresh = directory.appendingPathComponent(".pending-" + SyncKeys.newFileId())
    let unrelated = directory.appendingPathComponent(".pending-unrelated")
    let staleLink = directory.appendingPathComponent(".pending-" + SyncKeys.newFileId())
    for file in [stale, fresh, unrelated] { try Data().write(to: file) }
    for file in [stale, unrelated] {
      try FileManager.default.setAttributes([.modificationDate: expired], ofItemAtPath: file.path)
    }
    try FileManager.default.createSymbolicLink(at: staleLink, withDestinationURL: unrelated)
    XCTAssertTrue(try vault.readFromExistingChain(scope: scope, skipping: []).present.isEmpty)

    let receipt = try vault.writeToExistingChain(scope: scope, payload: Data("fixture".utf8))

    XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: staleLink.path))
    let listed = try vault.readFromExistingChain(scope: scope, skipping: [])
    XCTAssertEqual(listed.present, [receipt])
    XCTAssertTrue(listed.files.first?.payload == Data("fixture".utf8))
  }
}
