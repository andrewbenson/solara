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

  func testDeleteRequiresReachableFolder() throws {
    try vault.createChain()
    let target = try XCTUnwrap(vault.deleteTarget())
    try FileManager.default.removeItem(at: folder)
    XCTAssertThrowsError(try target.delete())
  }

  func testDeleteRetriesAfterLateChildWithMarkerIntact() throws {
    try vault.createChain()
    let target = try XCTUnwrap(vault.deleteTarget())
    try vault.write(scope: "app", payload: Data("payload".utf8))
    let retired = folder.appendingPathComponent(".deleted-\(vault.chainURL.lastPathComponent)-\(try XCTUnwrap(target.identity))")
    let late = retired.appendingPathComponent("late")
    XCTAssertThrowsError(try target.delete(boundary: {
      if $0 == "beforeRmdir" { try Data("arrived late".utf8).write(to: late) }
    }))
    XCTAssertTrue(FileManager.default.fileExists(atPath: late.path))
    let proof = folder.appendingPathComponent(retired.lastPathComponent + ".marker")
    XCTAssertEqual(try String(contentsOf: proof, encoding: .utf8), target.identity)
    XCTAssertEqual(try target.leftoverPath(), retired.path)
    XCTAssertEqual(try target.delete(), .deleted)
    XCTAssertFalse(FileManager.default.fileExists(atPath: retired.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: proof.path))
  }

  func testDeleteLegacyAsideAndRecreatedChainIndependently() throws {
    try vault.createChain()
    let old = try XCTUnwrap(vault.deleteTarget())
    XCTAssertThrowsError(try old.delete { if $0 == "afterMarker" { throw CancellationError() } })
    let tag = vault.chainURL.lastPathComponent
    let legacy = folder.appendingPathComponent(".deleted-\(tag)")
    try FileManager.default.moveItem(at: URL(fileURLWithPath: try XCTUnwrap(old.leftoverPath())), to: legacy)
    try vault.write(scope: "app", payload: Data("older writer".utf8))
    try vault.adoptLegacyChainIdentity(admitted: { true })
    let replacement = try XCTUnwrap(vault.deleteTarget())
    XCTAssertNotEqual(old.identity, replacement.identity)
    XCTAssertThrowsError(try replacement.delete { if $0 == "afterMarker" { throw CancellationError() } })
    let aside = try XCTUnwrap(replacement.leftoverPath())
    XCTAssertNotEqual(aside, legacy.path)
    XCTAssertEqual(try old.leftoverPath(), legacy.path)
    let live = Data("another older writer".utf8)
    try vault.write(scope: "app", payload: live)
    XCTAssertEqual(try old.delete(mayRetireLiveChain: { false }), .deleted)
    XCTAssertTrue(FileManager.default.fileExists(atPath: aside))
    XCTAssertEqual(try replacement.delete(mayRetireLiveChain: { false }), .deleted)
    XCTAssertEqual(vault.read(scope: "app", skipping: []).files.map(\.payload), [live])
  }

  func testChainIdentityPlaceholderDefersAdoptionAndDelete() throws {
    try vault.createChain()
    try vault.write(scope: "app", payload: Data("payload".utf8))
    let target = try XCTUnwrap(vault.deleteTarget())
    let identity = vault.chainURL.appendingPathComponent(".chain-id")
    let placeholder = vault.chainURL.appendingPathComponent("..chain-id.icloud")
    try FileManager.default.moveItem(at: identity, to: placeholder)
    XCTAssertThrowsError(try vault.adoptLegacyChainIdentity(admitted: { true }))
    XCTAssertFalse(FileManager.default.fileExists(atPath: identity.path))
    XCTAssertEqual(try target.delete(), .unverified)
    try FileManager.default.moveItem(at: placeholder, to: identity)
    XCTAssertEqual(try target.delete(), .deleted)
  }

  func testCanonicalIdentityExcludesRestoredLegacy() throws {
    try vault.createChain()
    try vault.write(scope: "app", payload: Data("current".utf8))
    let current = try XCTUnwrap(vault.deleteTarget())
    let old = SyncKeys.newFileId()
    try Data(old.utf8).write(to: vault.chainURL.appendingPathComponent(".chain-id-" + old))
    let observed = try vault.authenticatedDeleteTarget(previous: current, folder: current.folder, admitted: { true }) ?? current
    XCTAssertEqual(observed, current)
    for suffix in ["complete.marker", "request.marker"] {
      let stale = SyncVault.DeleteTarget(folder: current.folder, tag: current.tag, identity: old)
      try Data(old.utf8).write(to: stale.evidence(suffix))
      XCTAssertNil(try vault.deletionEvidence(for: observed))
      XCTAssertTrue(vault.chainExists())
      XCTAssertEqual(try stale.delete(), .replaced)
    }
  }

  func testLegacyRecordLimit() throws {
    try vault.write(scope: "app", payload: Data("current".utf8))
    try vault.adoptLegacyChainIdentity(admitted: { true })
    let first = try XCTUnwrap(vault.deleteTarget())
    for _ in 0..<10 {
      let id = SyncKeys.newFileId()
      try Data(id.utf8).write(to: vault.chainURL.appendingPathComponent(".chain-id-" + id))
    }
    let saved = try XCTUnwrap(vault.authenticatedDeleteTarget(previous: first, folder: first.folder, admitted: { true }))
    XCTAssertEqual(saved.identities.count, 8)
    XCTAssertEqual(saved.identity, first.identity)
    XCTAssertNil(try vault.authenticatedDeleteTarget(previous: saved, folder: first.folder, admitted: { true }))
  }

  func testRecordSaveFailureRetriesNextCycle() throws {
    try vault.createChain()
    try vault.write(scope: "app", payload: Data("current".utf8))
    var saved: SyncVault.DeleteTarget?
    var failures = 0
    for cycle in 0...1 {
      vault.recordIdentities(previous: saved, folder: folder.path, admitted: { true }, save: { target in
        if cycle == 0 { throw CocoaError(.fileWriteUnknown) }
        saved = target
      }, failed: { failures += 1 })
      XCTAssertEqual(failures, 1)
      XCTAssertEqual(saved != nil, cycle == 1)
    }
  }

  func testOnlyAuthenticatedLiveAliasesProveDeletion() throws {
    try vault.write(scope: "app", payload: Data("older writer".utf8))
    try vault.adoptLegacyChainIdentity(admitted: { true })
    let a = try XCTUnwrap(vault.deleteTarget())
    let identity = try XCTUnwrap(a.identity)
    let path = vault.chainURL.appendingPathComponent(".chain-id-" + identity)
    try FileManager.default.removeItem(at: path)
    try vault.adoptLegacyChainIdentity(admitted: { true })
    let b = try XCTUnwrap(vault.deleteTarget())
    XCTAssertNotEqual(a.identity, b.identity)
    try Data(identity.utf8).write(to: path)
    let shared = try XCTUnwrap(vault.authenticatedDeleteTarget(previous: b, folder: b.folder, admitted: { true }))
    XCTAssertEqual(shared.identity, b.identity)
    let completion = a.evidence("complete.marker")
    try Data(identity.utf8).write(to: completion)
    XCTAssertNil(try vault.deletionEvidence(for: shared))
    XCTAssertNotNil(try vault.deletionEvidence(for: a))
    try FileManager.default.removeItem(at: completion)
    let other = a
    let marker = folder.appendingPathComponent(".deleted-" + (try XCTUnwrap(other.tag)) + "-" + (try XCTUnwrap(other.identity)) + ".request.marker")
    try Data(try XCTUnwrap(other.identity).utf8).write(to: marker)
    XCTAssertNotNil(try vault.deletionEvidence(for: shared))
    XCTAssertNil(try vault.deletionEvidence(for: b))
    try FileManager.default.removeItem(at: marker)
    XCTAssertEqual(try other.delete(), .deleted)
    XCTAssertNotNil(try vault.deletionEvidence(for: shared))
    try vault.createChain()
    XCTAssertNil(try vault.deletionEvidence(for: shared))
  }

  func testRetirementCannotSwitchToAnotherMarker() throws {
    try vault.write(scope: "app", payload: Data("current".utf8))
    try vault.adoptLegacyChainIdentity(admitted: { true })
    let first = try XCTUnwrap(vault.deleteTarget())
    let id = SyncKeys.newFileId()
    try Data(id.utf8).write(to: vault.chainURL.appendingPathComponent(".chain-id-" + id))
    let shared = try XCTUnwrap(vault.authenticatedDeleteTarget(previous: first, folder: first.folder, admitted: { true }))
    let other = SyncVault.DeleteTarget(folder: first.folder, tag: first.tag, identity: id)
    try Data(id.utf8).write(to: other.evidence("request.marker"))
    let confirmed = try XCTUnwrap(vault.deletionEvidence(for: shared))
    try FileManager.default.removeItem(at: other.evidence("request.marker"))
    try Data(try XCTUnwrap(first.identity).utf8).write(to: first.evidence("request.marker"))
    XCTAssertNil(try confirmed.retire(in: folder, admitted: { true }))
    XCTAssertTrue(FileManager.default.fileExists(atPath: vault.chainURL.path))
  }

  func testConcurrentLegacyIdentitiesRemainValid() throws {
    for useSecond in [false, true] {
      try vault.write(scope: "app", payload: Data("older writer".utf8))
      try vault.adoptLegacyChainIdentity(admitted: { true })
      let first = try XCTUnwrap(vault.deleteTarget())
      let second = SyncKeys.newFileId()
      try Data(second.utf8).write(to: vault.chainURL.appendingPathComponent(".chain-id-" + second))
      let target = useSecond ? SyncVault.DeleteTarget(folder: first.folder, tag: first.tag, identity: second) : first
      XCTAssertEqual(try target.delete(), .deleted)
    }
  }

  func testDeleteChecksAdmissionBeforeAndAfterMarking() throws {
    try vault.createChain()
    let target = try XCTUnwrap(vault.deleteTarget())
    var admitted = true
    XCTAssertEqual(try target.delete(admitted: { admitted }, boundary: {
      if $0 == "beforeMarker" { admitted = false }
    }), .unverified)
    XCTAssertTrue(vault.chainExists())
    admitted = true
    XCTAssertEqual(try target.delete(admitted: { admitted }, boundary: {
      if $0 == "markerWritten" { admitted = false }
    }), .unverified)
    XCTAssertFalse(vault.chainExists())
    XCTAssertNotNil(try target.leftoverPath())
    XCTAssertEqual(try target.delete(), .deleted)
  }

  func testDeleteWithUnsupportedExclusiveRename() throws {
    try vault.createChain()
    let target = try XCTUnwrap(vault.deleteTarget())
    XCTAssertEqual(try target.delete(admitted: { true }, boundary: { _ in }, exclusiveRename: { _, _ in ENOTSUP }), .deleted)
    XCTAssertFalse(vault.chainExists())
  }

  func testDeletePreservesReplacementInsideOriginalDirectory() throws {
    try vault.createChain()
    let target = try XCTUnwrap(vault.deleteTarget())
    for child in try FileManager.default.contentsOfDirectory(at: vault.chainURL, includingPropertiesForKeys: nil) {
      try FileManager.default.removeItem(at: child)
    }
    try vault.createChain()
    try vault.write(scope: "app", payload: Data("replacement".utf8))
    XCTAssertEqual(try target.delete(), .replaced)
    XCTAssertEqual(vault.read(scope: "app", skipping: []).files.map(\.payload), [Data("replacement".utf8)])
  }

  func testDeleteMarkerSurvivesFailuresAndRetryVerifiesAbsence() throws {
    for boundary in ["beforeMarker", "afterMarker", "markerWritten", "removedChild", "beforeRmdir", "afterRmdir"] {
      try vault.createChain()
      let target = try XCTUnwrap(vault.deleteTarget())
      try vault.write(scope: "app", payload: Data("payload".utf8))
      try vault.write(scope: "other", payload: Data("another".utf8))
      XCTAssertThrowsError(try target.delete { if $0 == boundary { throw CancellationError() } })
      XCTAssertEqual(vault.chainExists(), boundary == "beforeMarker")
      XCTAssertEqual(try target.delete(), .deleted)
      XCTAssertFalse(vault.chainExists())
      XCTAssertTrue(try target.isGone())
      XCTAssertEqual(try target.delete(), .deleted)
    }
  }

  func testLegacyChainIdentityRequiresAuthenticatedData() throws {
    try FileManager.default.createDirectory(at: vault.scopeURL("app"), withIntermediateDirectories: true)
    let unreadable = vault.scopeURL("app").appendingPathComponent(SyncKeys.newFileId() + ".nns")
    try Data("not an authenticated record".utf8).write(to: unreadable)
    try vault.adoptLegacyChainIdentity(admitted: { true })
    XCTAssertNil(try vault.deleteTarget())
    try vault.write(scope: "app", payload: Data("old log".utf8))
    try vault.adoptLegacyChainIdentity(admitted: { false })
    XCTAssertNil(try vault.deleteTarget())
    try vault.adoptLegacyChainIdentity(admitted: { true })
    XCTAssertNotNil(try vault.deleteTarget())
  }

  func testFolderHoldsNoPlaintext() throws {
    try vault.createChain()
    let secrets = ["https://secret-bank.example/login", "Quarterly Plans", "hunter2-password", "alice@example.com"]
    try vault.write(scope: "p:default", payload: try JSONSerialization.data(withJSONObject: ["secrets": secrets]))
    let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
    XCTAssertFalse(files.isEmpty)
    for url in files {
      let name = url.deletingPathExtension().lastPathComponent
      XCTAssertTrue(Base32.isTag(name) || name == ".chain-id", name)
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
    XCTAssertEqual(try XCTUnwrap(vault.deleteTarget()).delete(), .deleted)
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

extension SyncVaultTests {
  func testCoordinatedWriteRejectsSwapAndReopensRedownloadedChain() throws {
    try vault.createChain()
    let fm = FileManager.default
    let chain = vault.chainURL
    let parked = folder.appendingPathComponent("parked")
    let payload = Data("app".utf8)
    try vault.write(scope: "app", payload: payload)
    var calls = 0
    XCTAssertThrowsError(try vault.writeToExistingChain(scope: "app", payload: payload, admitted: {
      calls += 1
      if calls == 2 {
        try? fm.moveItem(at: chain, to: parked)
        try? fm.copyItem(at: parked, to: chain)
      }
      return true
    }))
    XCTAssertTrue(fm.fileExists(atPath: parked.path))
    let restored = SyncVault(folder: folder, keys: vault.keys)
    XCTAssertEqual(try restored.entriesFromExistingChain("app").count, 1)
    XCTAssertNoThrow(try restored.writeToExistingChain(scope: "app", payload: payload))
  }
}

extension SyncVaultTests {
  func testMarkerAndAppPlaceholdersRecoverWithoutAdoptingAnotherChain() throws {
    try vault.createChain()
    let target = try XCTUnwrap(vault.deleteTarget())
    let fm = FileManager.default
    let marker = vault.chainURL.appendingPathComponent(".chain-id")
    let stub = vault.chainURL.appendingPathComponent("..chain-id.icloud")
    func check(_ requireApp: Bool) throws {
      let cycle = SyncVault(folder: folder, keys: vault.keys)
      try cycle.verifyChain(previous: target, folder: folder.path, requireApp: requireApp, admitted: { true })
    }
    try check(false)
    try fm.moveItem(at: marker, to: stub)
    XCTAssertThrowsError(try check(false))
    XCTAssertFalse(fm.fileExists(atPath: marker.path))
    try fm.moveItem(at: stub, to: marker)
    let id = try vault.write(scope: "app", payload: Data("proof".utf8))
    let app = vault.scopeURL("app")
    let file = app.appendingPathComponent(id + ".nns")
    let placeholder = app.appendingPathComponent("." + id + ".nns.icloud")
    try fm.moveItem(at: file, to: placeholder)
    try check(false)
    XCTAssertThrowsError(try check(true))
    try fm.moveItem(at: placeholder, to: file)
    try check(true)
    try vault.verifyChain(previous: target, folder: folder.path, requireApp: true, admitted: { true })
    try Data(SyncKeys.newFileId().utf8).write(to: marker, options: .atomic)
    XCTAssertThrowsError(try check(true))
    XCTAssertThrowsError(try vault.writeToExistingChain(scope: "app", payload: Data()))
    try Data(try XCTUnwrap(target.identity).utf8).write(to: marker, options: .atomic)
    XCTAssertThrowsError(try vault.writeToExistingChain(scope: "app", payload: Data()))
    try check(true)
  }

  func testLegacyAdoptionAliasAndMovedReplicaAfterSleep() throws {
    let fm = FileManager.default
    let keys = vault.keys
    let id = try vault.write(scope: "app", payload: Data("old writer".utf8))
    let source = SyncVault(folder: folder, keys: keys)
    try source.verifyChain(previous: nil, folder: folder.path, requireApp: true, admitted: { true })
    let target = try XCTUnwrap(source.deleteTarget())
    let alias = SyncKeys.newFileId()
    try Data(alias.utf8).write(to: source.chainURL.appendingPathComponent(".chain-id-" + alias))
    let shared = try XCTUnwrap(source.authenticatedDeleteTarget(previous: target, folder: folder.path, admitted: { true }))
    let container = folder.appendingPathComponent("Documents")
    let move = SyncFolderMove(locations: .init(legacy: folder, container: container), keys: keys)
    XCTAssertEqual(try move.advance(authorized: true), .container)
    let moved = SyncVault(folder: container, keys: keys)
    let primary = ".chain-id-" + (try XCTUnwrap(target.identity))
    try fm.moveItem(at: moved.chainURL.appendingPathComponent(primary),
      to: moved.chainURL.appendingPathComponent("." + primary + ".icloud"))
    let file = moved.scopeURL("app").appendingPathComponent(id + ".nns")
    try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 86_400)], ofItemAtPath: file.path)
    try moved.verifyChain(previous: shared, folder: folder.path, requireApp: true, admitted: { true })
    XCTAssertThrowsError(try SyncVault(folder: container, keys: keys).verifyChain(
      previous: target, folder: folder.path, requireApp: true, admitted: { true }))
    let old = folder.appendingPathComponent("oldReplica")
    try fm.moveItem(at: container, to: old)
    try fm.copyItem(at: old, to: container)
    XCTAssertThrowsError(try moved.writeToExistingChain(scope: "app", payload: Data()))
    let refreshed = SyncVault(folder: container, keys: keys)
    try refreshed.verifyChain(previous: shared, folder: folder.path, requireApp: true, admitted: { true })
    XCTAssertNoThrow(try refreshed.writeToExistingChain(scope: "app", payload: Data()))
  }
}

extension SyncVaultTests {
  func testVerificationBoundsDownloadsAndResumesAfterWake() throws {
    try vault.createChain()
    let target = try XCTUnwrap(vault.deleteTarget())
    let fm = FileManager.default
    let marker = vault.chainURL.appendingPathComponent(".chain-id")
    let stub = vault.chainURL.appendingPathComponent("..chain-id.icloud")
    let scope = vault.scopeURL("app")
    try fm.createDirectory(at: scope, withIntermediateDirectories: false)
    for _ in 0..<20 {
      try Data().write(to: scope.appendingPathComponent(".\(SyncKeys.newFileId()).nns.icloud"))
    }
    func check() throws {
      let next = SyncVault(folder: folder, keys: vault.keys)
      try next.verifyChain(previous: target, folder: folder.path, requireApp: true, admitted: { true })
    }
    let requests = NSMutableArray()
    let method = try XCTUnwrap(class_getInstanceMethod(FileManager.self, #selector(FileManager.startDownloadingUbiquitousItem(at:))))
    let capture: @convention(block) (FileManager, NSURL, NSErrorPointer) -> Bool = { _, url, _ in
      requests.add(url)
      return true
    }
    let replacement = imp_implementationWithBlock(capture)
    let original = method_setImplementation(method, replacement)
    defer {
      method_setImplementation(method, original)
      imp_removeBlock(replacement)
    }
    try fm.moveItem(at: marker, to: stub)
    for _ in 0..<4 { XCTAssertThrowsError(try check()) }
    XCTAssertEqual(requests.count, 1)
    requests.removeAllObjects()
    try fm.moveItem(at: stub, to: marker)
    for _ in 0..<4 { XCTAssertThrowsError(try check()) }
    XCTAssertEqual(requests.count, 1)
    try vault.write(scope: "app", payload: Data("awake".utf8))
    try check()
    XCTAssertEqual(requests.count, 1)
  }

  func testReplacedFilesAndRepeatedRemountsBetweenCycles() throws {
    try vault.createChain()
    let target = try XCTUnwrap(vault.deleteTarget())
    let id = try vault.write(scope: "app", payload: Data("app".utf8))
    let item = vault.scopeURL("app").appendingPathComponent(id + ".nns")
    let fm = FileManager.default
    let parked = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: parked) }
    for _ in 0..<5 {
      let active = SyncVault(folder: folder, keys: vault.keys)
      try active.verifyChain(previous: target, folder: folder.path, requireApp: true, admitted: { true })
      for file in [item, active.chainURL.appendingPathComponent(".chain-id")] {
        try Data(contentsOf: file).write(to: file, options: .atomic)
      }
      try active.operation.verify()
      try fm.moveItem(at: folder, to: parked)
      XCTAssertThrowsError(try active.operation.verify())
      try fm.copyItem(at: parked, to: folder)
      try fm.removeItem(at: parked)
      XCTAssertThrowsError(try active.operation.verify())
    }
  }
}

extension SyncVaultTests {
  func testSimultaneousLegacyAdoptionCanJoinWithOneHydratedAlias() throws {
    let fm = FileManager.default
    try vault.write(scope: "app", payload: Data("legacy".utf8))
    let other = folder.appendingPathComponent("replica", isDirectory: true)
    try fm.createDirectory(at: other, withIntermediateDirectories: false)
    let peer = SyncVault(folder: other, keys: vault.keys)
    try fm.copyItem(at: vault.chainURL, to: peer.chainURL)
    for replica in [vault!, peer] {
      try replica.verifyChain(previous: nil, folder: replica.folder.path, requireApp: true, admitted: { true })
    }
    let local = try XCTUnwrap(vault.deleteTarget())
    let remote = try XCTUnwrap(peer.deleteTarget())
    XCTAssertNotEqual(local.identity, remote.identity)
    let name = ".chain-id-" + (try XCTUnwrap(remote.identity))
    let stub = vault.chainURL.appendingPathComponent("." + name + ".icloud")
    try fm.copyItem(at: peer.chainURL.appendingPathComponent(name), to: stub)
    let joining = SyncVault(folder: folder, keys: vault.keys)
    try joining.verifyChain(previous: nil, folder: folder.path, requireApp: true, admitted: { true })
    let saved = try XCTUnwrap(joining.authenticatedDeleteTarget(previous: nil, folder: folder.path, admitted: { true }))
    XCTAssertEqual(saved.identity, local.identity)
    try fm.moveItem(at: stub, to: vault.chainURL.appendingPathComponent(name))
    let merged = try XCTUnwrap(joining.authenticatedDeleteTarget(previous: saved, folder: folder.path, admitted: { true }))
    XCTAssertEqual(merged.identities, local.identities.union(remote.identities))
  }
}

extension SyncVaultTests {
  func testPhraseJoinRecordedContainerWhileInstallationKeptLegacyPath() throws {
    try vault.createChain()
    try vault.write(scope: "app", payload: Data("legacy".utf8))
    let container = folder.appendingPathComponent("Documents", isDirectory: true)
    let move = SyncFolderMove(locations: .init(legacy: folder, container: container), keys: vault.keys)
    XCTAssertEqual(try move.advance(authorized: true), .container)
    try FileManager.default.removeItem(at: vault.chainURL)
    XCTAssertEqual(try move.route(), .container)
    let moved = SyncVault(folder: container, keys: vault.keys)
    let recorded = try XCTUnwrap(moved.deleteTarget())
    XCTAssertEqual(recorded.folder, container.path)
    try moved.verifyChain(previous: recorded, folder: folder.path, requireApp: true, admitted: { true })
    let repaired = try XCTUnwrap(moved.authenticatedDeleteTarget(previous: recorded, folder: folder.path, admitted: { true }))
    XCTAssertEqual(repaired.folder, folder.path)
    XCTAssertEqual(repaired.identity, recorded.identity)
    let unrelated = SyncVault.DeleteTarget(folder: folder.appendingPathComponent("other").path,
      tag: recorded.tag, identity: recorded.identity)
    XCTAssertThrowsError(try moved.verifyChain(previous: unrelated, folder: folder.path, requireApp: true, admitted: { true }))
  }
}
