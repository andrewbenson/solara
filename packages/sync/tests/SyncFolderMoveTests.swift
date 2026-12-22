import Foundation
import XCTest
@testable import SolaraLegacySyncCore

final class SyncFolderMoveTests: XCTestCase {
  private let keys = SyncKeys(entropy: Data(repeating: 4, count: 32))

  func testFolderSelectionKeepsLegacyDataAndCustomChoices() throws {
    try fixture { move, _ in
      XCTAssertEqual(move.locations.defaultFolder, move.locations.legacy)
      let custom = move.locations.legacy.deletingLastPathComponent().appendingPathComponent("Dropbox")
      XCTAssertFalse(move.locations.canMove(custom, custom: false))
      XCTAssertTrue(move.locations.canMove(move.locations.legacy, custom: true))
      XCTAssertEqual(SyncFolderLocations(legacy: custom, container: move.locations.container).defaultFolder, custom)
    }
  }

  func testNewReplicaPairsThroughLegacyBeforeAndAfterTheMove() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let peer = cloud.move("peer")
      XCTAssertEqual(peer.locations.defaultFolder, peer.locations.legacy)
      _ = try SyncVault(folder: mover.locations.legacy, keys: keys).write(scope: "app", payload: Data("initial".utf8))
      XCTAssertEqual(try mover.advance(authorized: true), .container)
      try cloud.capture("mover")
      try cloud.deliver(to: "peer", matching: { $0.hasPrefix("Solara Sync") })
      XCTAssertEqual(peer.locations.joiningFolder, peer.locations.legacy)
      try cloud.deliver(to: "peer", matching: { $0.hasPrefix("Documents") })
      XCTAssertEqual(peer.locations.joiningFolder, peer.locations.legacy)
      let box = try PairingMailbox(folder: peer.locations.joiningFolder, cid: keys.chainTag)
      let trusted = try PairingMailbox(folder: mover.locations.legacy, cid: keys.chainTag)
      let kind = PairingMailbox.Kind.request
      let rid = Data(repeating: 3, count: 16)
      let header = try PairingFormat.header(.init(type: kind.rawValue, bodyLength: kind.size - 60,
        cid: PairingFormat.cid(keys.chainTag), rid: rid, aid: Data(count: 16)))
      _ = try box.write(header + Data(count: kind.size - 60), rid: rid, aid: nil, kind: kind)
      try cloud.capture("peer")
      try cloud.deliver(to: "mover")
      XCTAssertEqual(trusted.requests(excluding: []), [rid])
    }
  }

  func testRecordedDefaultFollowsAndExplicitLegacyPickerCanConfirm() {
    XCTAssertTrue(SyncFolderMove.canAdopt(custom: nil, confirmed: false, adopted: false))
    XCTAssertTrue(SyncFolderMove.canAdopt(custom: nil, confirmed: true, adopted: false))
    XCTAssertTrue(SyncFolderMove.canAdopt(custom: false, confirmed: false, adopted: false))
    XCTAssertTrue(SyncFolderMove.canAdopt(custom: true, confirmed: true, adopted: false))
    XCTAssertTrue(SyncFolderMove.canAdopt(custom: nil, confirmed: false, adopted: true))
  }

  func testEveryCrashBoundaryCanResumeWithoutTheMover() throws {
    for boundary in SyncFolderMove.Boundary.allCases {
      try withCloud { cloud in
        let mover = cloud.move("mover")
        let id = try SyncVault(folder: mover.locations.legacy, keys: keys).write(scope: "app", payload: Data("initial".utf8))
        try cloud.capture("mover")
        try cloud.deliver(to: "peer")
        try cloud.deliver(to: "old")
        XCTAssertThrowsError(try mover.advance(authorized: true, boundary: { stage in
          try cloud.capture("mover")
          try cloud.deliver(to: "old", reversed: true)
          XCTAssertEqual(cloud.oldStatus("old"), "ok", stage.rawValue)
          if stage == boundary { throw CocoaError(.userCancelled) }
        }))
        try cloud.deliver(to: "peer", reversed: true)
        let peer = cloud.move("peer")
        XCTAssertEqual(try peer.advance(authorized: false), .container, boundary.rawValue)
        XCTAssertEqual(try cloud.targetIDs("peer"), [id])
      }
    }
  }

  func testStopOnMoverLeavesWorkForPeer() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let id = try SyncVault(folder: mover.locations.legacy, keys: keys).write(scope: "app", payload: Data("initial".utf8))
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      var stopped = false
      XCTAssertThrowsError(try mover.advance(authorized: true, admitted: { !stopped }, boundary: {
        if $0 == .authorized { stopped = true }
      }))
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      XCTAssertEqual(try cloud.move("peer").advance(authorized: false), .container)
      XCTAssertEqual(try cloud.targetIDs("peer"), [id])
    }
  }

  func testConcurrentReceiptsAreIdenticalBeforeEitherMacSeesTheOther() throws {
    try withCloud { cloud in
      let first = cloud.move("mover")
      let legacy = SyncVault(folder: first.locations.legacy, keys: keys)
      try legacy.createChain()
      _ = try legacy.write(scope: "app", payload: Data("shared".utf8))
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      let second = cloud.move("peer")
      XCTAssertEqual(try first.advance(authorized: true), .container)
      XCTAssertEqual(try second.advance(authorized: true), .container)
      let initial = try cloud.containerFiles("mover")
      XCTAssertEqual(initial, try cloud.containerFiles("peer"))
      try cloud.capture("mover")
      try cloud.capture("peer")
      try cloud.deliver(to: "mover", reversed: true)
      try cloud.deliver(to: "peer")
      XCTAssertEqual(initial, try cloud.containerFiles("mover"))
      XCTAssertEqual(initial, try cloud.containerFiles("peer"))
    }
  }

  func testConcurrentMovesMergeDifferentInventories() throws {
    try withCloud { cloud in
      var expected = Set<String>()
      for mac in ["mover", "peer"] {
        let move = cloud.move(mac)
        expected.insert(try SyncVault(folder: move.locations.legacy, keys: keys).write(scope: "app", payload: Data(mac.utf8)))
        XCTAssertEqual(try move.advance(authorized: true), .container)
        try cloud.capture(mac)
      }
      for mac in ["peer", "mover"] {
        try cloud.deliver(to: mac, reversed: true)
        XCTAssertEqual(try cloud.move(mac).advance(authorized: false), .container)
        XCTAssertEqual(Set(try cloud.targetIDs(mac)), expected)
      }
    }
  }

  func testDeviceReviewUsesTheNewestAuthenticatedDeviceRecords() throws {
    try fixture(payload: Data(#"{"kind":"snapshot","records":{"dev:a":{"h":"1","v":{"n":"Previous"}},"dev:b":{"h":"1","v":{"n":"Older Mac"}},"dev:c":{"h":"1","v":{"n":"Removed"}}}}"#.utf8)) { move, _ in
      let vault = SyncVault(folder: move.locations.legacy, keys: keys)
      try vault.write(scope: "app", payload: Data(#"{"kind":"log","ops":[{"k":"dev:a","h":"2","v":{"n":"Updated Mac","version":"0.5.0-nightly.8"}},{"k":"dev:c","h":"2","v":null}]}"#.utf8))
      XCTAssertEqual(try move.devices(), [
        .init(id: "b", name: "Older Mac", version: nil),
        .init(id: "a", name: "Updated Mac", version: "0.5.0-nightly.8"),
      ])
    }
  }

  func testMoveAdoptsOlderChainWithAStalePeerAndAnEmptyContainer() throws {
    let staleDevice = Data(#"{"kind":"snapshot","seen":{"peer":1},"records":{"dev:peer":{"h":"1","v":{"n":"MacBook Air","version":"0.5.0-nightly.7"}}}}"#.utf8)
    try fixture(payload: staleDevice) { move, firstID in
      let fm = FileManager.default
      let legacy = SyncVault(folder: move.locations.legacy, keys: keys)
      let container = try XCTUnwrap(move.locations.container)
      let target = SyncVault(folder: container, keys: keys)
      XCTAssertTrue(try legacy.chainIdentityFiles().isEmpty)
      try Data("Finder".utf8).write(to: legacy.chainURL.appendingPathComponent(".DS_Store"))
      try fm.createDirectory(at: container, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: -1)], ofItemAtPath: container.path)

      let app = keys.scopeTag("app")
      var expected = ["\(app)/\(firstID).nns": try Data(contentsOf: legacy.chainURL.appendingPathComponent("\(app)/\(firstID).nns"))]
      for (index, count) in [16, 25, 32, 48, 63, 75].enumerated() {
        let scope = index == 0 ? app : keys.scopeTag("p:fixture-\(index)")
        let directory = legacy.chainURL.appendingPathComponent(scope, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: index == 0 ? 0o700 : 0o755], ofItemAtPath: directory.path)
        for _ in (index == 0 ? 1 : 0)..<count {
          let id = SyncKeys.newFileId()
          let bytes = try keys.seal(Data(#"{"kind":"log","ops":[]}"#.utf8), scopeTag: scope, fileId: id)
          try bytes.write(to: directory.appendingPathComponent("\(id).nns"))
          expected["\(scope)/\(id).nns"] = bytes
        }
      }
      XCTAssertEqual(try move.devices(), [.init(id: "peer", name: "MacBook Air", version: "0.5.0-nightly.7")])
      let uploader = SyncFolderMove(locations: move.locations, keys: keys, requireUpload: true, uploaded: { _ in true })
      var route: SyncFolderMove.Route?
      for _ in 0..<30 {
        do {
          route = try uploader.advance(authorized: true)
          break
        } catch SyncFolderMove.Failure.waitingForUpload {
          XCTAssertEqual(try uploader.route(), .legacy)
        }
      }

      XCTAssertEqual(route, .container)
      let identities = try legacy.chainIdentityFiles()
      let adopted = try XCTUnwrap(identities.first)
      XCTAssertEqual(identities.count, 1)
      XCTAssertTrue(adopted.lastPathComponent.hasPrefix(".chain-id-"))
      XCTAssertEqual(try target.chainIdentityFiles().map(\.lastPathComponent), [adopted.lastPathComponent])
      XCTAssertFalse(fm.fileExists(atPath: target.chainURL.appendingPathComponent(".DS_Store").path))
      XCTAssertTrue(try uploader.targetReady(in: container))
      for (path, bytes) in expected {
        XCTAssertEqual(try Data(contentsOf: target.chainURL.appendingPathComponent(path)), bytes)
      }
    }
  }

  func testMoveWaitsForAnAdoptedIdentityAndRetriesAfterDownload() throws {
    try fixture { move, _ in
      let fm = FileManager.default
      let legacy = SyncVault(folder: move.locations.legacy, keys: keys)
      let container = try XCTUnwrap(move.locations.container)
      try fm.createDirectory(at: container, withIntermediateDirectories: false)
      XCTAssertTrue(try legacy.chainIdentityFiles().isEmpty)
      let identity = SyncKeys.newFileId()
      let marker = legacy.chainURL.appendingPathComponent(".chain-id-" + identity)
      let placeholder = legacy.chainURL.appendingPathComponent("." + marker.lastPathComponent + ".icloud")
      try Data(identity.utf8).write(to: placeholder)

      XCTAssertThrowsError(try move.advance(authorized: true)) {
        XCTAssertEqual($0 as? SyncFolderMove.Failure, .waitingForDownload)
      }
      XCTAssertTrue(try fm.contentsOfDirectory(atPath: container.path).isEmpty)
      XCTAssertEqual(try move.route(), .legacy)
      try fm.moveItem(at: placeholder, to: marker)
      XCTAssertEqual(try move.advance(authorized: true), .container)
    }
  }

  func testDeviceReviewDistinguishesDamagedAndUndownloadedFiles() throws {
    try fixture { move, id in
      let fm = FileManager.default
      let legacy = SyncVault(folder: move.locations.legacy, keys: keys)
      let directory = legacy.scopeURL("app")
      let file = directory.appendingPathComponent(id + ".nns")
      let placeholder = directory.appendingPathComponent("." + file.lastPathComponent + ".icloud")
      XCTAssertThrowsError(try move.devices()) {
        XCTAssertEqual($0 as? SyncFolderMove.Failure, .unexpectedContents)
      }
      try Data("damaged".utf8).write(to: file)
      XCTAssertThrowsError(try move.devices()) {
        XCTAssertEqual($0 as? SyncFolderMove.Failure, .unexpectedContents)
      }
      try fm.moveItem(at: file, to: placeholder)
      XCTAssertThrowsError(try move.devices()) {
        XCTAssertEqual($0 as? SyncFolderMove.Failure, .waitingForDownload)
      }
    }
  }

  func testLegacyWritesContinueUntilConsentAndResumeInTheContainer() throws {
    try fixture { move, _ in
      XCTAssertEqual(try move.advance(authorized: false), .legacy)
      let vault = SyncVault(folder: move.locations.legacy, keys: keys)
      let beforeConsent = try vault.writeToExistingChain(scope: "app", payload: Data("before consent".utf8))
      XCTAssertEqual(try move.advance(authorized: true), .container)
      let container = try XCTUnwrap(move.locations.container)
      let following = SyncVault(folder: container, keys: keys)
      let afterMove = try following.writeToExistingChain(scope: "app", payload: Data("after move".utf8))
      let files = try following.readFromExistingChain(scope: "app", skipping: []).files
      XCTAssertTrue(files.contains(where: { $0.id == beforeConsent }))
      XCTAssertTrue(files.contains(where: { $0.id == afterMove }))
      XCTAssertEqual(try move.route(), .container)
      XCTAssertEqual(SyncFolderLocations(legacy: move.locations.legacy, container: nil).defaultFolder, move.locations.legacy)
    }
  }

  func testFollowingPeerSweepsDelayedWritesAfterAdoption() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let source = SyncVault(folder: mover.locations.legacy, keys: keys)
      let initial = try source.write(scope: "app", payload: Data("initial".utf8))
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      try cloud.deliver(to: "old")
      let old = SyncVault(folder: cloud.move("old").locations.legacy, keys: keys)
      var late: String?
      XCTAssertEqual(try mover.advance(authorized: true, boundary: {
        if $0 == .copied {
          late = try old.write(scope: "app", payload: Data("published during move".utf8))
          try cloud.capture("old")
        }
      }), .container)
      try cloud.capture("mover")
      try cloud.deliver(to: "peer", matching: { $0.hasPrefix("Documents/") })
      let peer = cloud.move("peer")
      XCTAssertEqual(try peer.advance(authorized: false), .container)
      XCTAssertEqual(try cloud.targetIDs("peer"), [initial])
      try cloud.deliver(to: "peer", reversed: true)
      XCTAssertEqual(try peer.advance(authorized: false, alreadyAdopted: true), .container)
      XCTAssertEqual(Set(try cloud.targetIDs("peer")), [initial, try XCTUnwrap(late)])
    }
  }

  func testDelayedFrozenFilesStayAvailableAcrossCompaction() throws {
    try fixture { move, initial in
      XCTAssertEqual(try move.advance(authorized: true), .container)
      let container = try XCTUnwrap(move.locations.container)
      let target = SyncVault(folder: container, keys: keys)
      try target.removeFromExistingChain(scope: "app", ids: [initial], admitted: { true })
      let frozen = SyncVault(folder: move.frozen, keys: keys)
      let late = try frozen.write(scope: "app", payload: Data("delayed frozen file".utf8))
      XCTAssertEqual(try move.advance(authorized: false), .container)
      XCTAssertEqual(Set(try target.readFromExistingChain(scope: "app", skipping: []).files.map(\.id)), [initial, late])
      let ordinary = try target.writeToExistingChain(scope: "app", payload: Data("container-only log".utf8))
      let snapshot = try target.writeToExistingChain(scope: "app", payload: Data("covering snapshot".utf8))
      let fingerprints = try Dictionary(uniqueKeysWithValues: target.entriesFromExistingChain("app").map {
        ($0.id, try XCTUnwrap($0.fingerprint))
      })
      let candidates = try [initial, late, ordinary].map { (id: $0, fingerprint: try XCTUnwrap(fingerprints[$0])) }
      XCTAssertEqual(try target.pruneCovered(scope: "app", snapshot: snapshot, version: XCTUnwrap(fingerprints[snapshot]),
        targets: candidates, modifiedBefore: .greatestFiniteMagnitude, admitted: { true }), [ordinary])
      XCTAssertEqual(try move.advance(authorized: false), .container)
      XCTAssertEqual(Set(try target.readFromExistingChain(scope: "app", skipping: []).files.map(\.id)), [initial, late, snapshot])
    }
  }

  func testReceiptOnlyDeliveryDoesNotSuppressALateFile() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let old = SyncVault(folder: mover.locations.legacy, keys: keys)
      try old.createChain()
      _ = try old.write(scope: "app", payload: Data("initial".utf8))
      XCTAssertEqual(try mover.advance(authorized: true), .container)
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      let late = try old.write(scope: "app", payload: Data("late".utf8))
      XCTAssertEqual(try mover.advance(authorized: false, alreadyAdopted: true), .container)
      try cloud.capture("mover")
      try cloud.deliver(to: "peer", matching: { !$0.hasPrefix("Documents/") || $0.contains(".move-receipts") })
      XCTAssertFalse(try cloud.targetIDs("peer").contains(late))
      XCTAssertEqual(try cloud.move("peer").advance(authorized: false, alreadyAdopted: true), .container)
      XCTAssertTrue(try cloud.targetIDs("peer").contains(late))
    }
  }

  func testCorruptDestinationAfterVerificationIsRepaired() throws {
    try fixture { move, id in
      XCTAssertThrowsError(try move.advance(authorized: true, boundary: {
        if $0 == .verified { throw CocoaError(.userCancelled) }
      }))
      let container = try XCTUnwrap(move.locations.container)
      let path = SyncVault(folder: container, keys: keys).scopeURL("app").appendingPathComponent("\(id).nns")
      try Data(repeating: 0, count: Data(contentsOf: path).count).write(to: path)
      XCTAssertEqual(try move.advance(authorized: false), .container)
      XCTAssertEqual(try Data(contentsOf: path), try Data(contentsOf: SyncVault(folder: move.locations.legacy, keys: keys).scopeURL("app").appendingPathComponent("\(id).nns")))
      let source = SyncVault(folder: move.locations.legacy, keys: keys)
      XCTAssertEqual(try source.readFromExistingChain(scope: "app", skipping: []).files.map(\.id), [id])
      XCTAssertEqual(try move.route(), .container)
    }
  }

  func testSweepSkipsVerifiedVersionsAndStillImportsLateFiles() throws {
    try fixture { original, initial in
      let uploads = DownloadRequests()
      let locations = original.locations
      func move() -> SyncFolderMove {
        SyncFolderMove(locations: locations, keys: keys, requireUpload: true, uploaded: { url in
          uploads.urls.append(url)
          return true
        })
      }
      XCTAssertEqual(try move().advance(authorized: true), .container)
      let late = try SyncVault(folder: locations.legacy, keys: keys).write(scope: "app", payload: Data("late".utf8))
      uploads.urls.removeAll()
      XCTAssertEqual(try move().advance(authorized: false, alreadyAdopted: true), .container)
      XCTAssertFalse(uploads.urls.contains { $0.lastPathComponent == "\(initial).nns" })
      XCTAssertTrue(uploads.urls.contains { $0.lastPathComponent == "\(late).nns" })

      let target = SyncVault(folder: try XCTUnwrap(locations.container), keys: keys)
      let path = target.scopeURL("app").appendingPathComponent("\(initial).nns")
      let bytes = try Data(contentsOf: path)
      try Data(repeating: 0, count: bytes.count).write(to: path)
      XCTAssertEqual(try move().advance(authorized: false, alreadyAdopted: true), .container)
      XCTAssertEqual(try Data(contentsOf: path), bytes)
    }
  }

  func testDeleteUnmovedChainWithUploadWaitDoesNotCreateContainer() throws {
    try withCloud { cloud in
      let peer = cloud.move("peer")
      let container = try XCTUnwrap(peer.locations.container)
      let vault = SyncVault(folder: peer.locations.legacy, keys: keys)
      try vault.createChain()
      let target = try XCTUnwrap(vault.deleteTarget())
      var uploads: [URL] = []
      XCTAssertEqual(try SyncFolderMove.deleteData(target: target, locations: peer.locations, waitForUpload: { marker in
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), target.identity)
        uploads.append(marker)
      }), .deleted)
      XCTAssertTrue(try target.isGone())
      XCTAssertEqual(uploads, [target.evidence("marker"), target.evidence("complete.marker")])
      XCTAssertFalse(FileManager.default.fileExists(atPath: container.path))
    }
  }

  func testDeleteClearsBothReplicasBeforeAndAfterAdoption() throws {
    for adopted in [false, true] {
      try withCloud { cloud in
        let mover = cloud.move("mover")
        let original = SyncVault(folder: mover.locations.legacy, keys: keys)
        try original.createChain()
        try original.write(scope: "app", payload: Data("initial".utf8))
        try cloud.capture("mover")
        try cloud.deliver(to: "peer")
        if adopted {
          XCTAssertEqual(try mover.advance(authorized: true), .container)
        } else {
          XCTAssertThrowsError(try mover.advance(authorized: true, boundary: {
            if $0 == .copied { throw CocoaError(.userCancelled) }
          }))
        }
        try cloud.capture("mover")
        try cloud.deliver(to: "peer")
        let peer = cloud.move("peer")
        let container = try XCTUnwrap(peer.locations.container)
        let legacy = SyncVault(folder: peer.locations.legacy, keys: keys)
        let moved = SyncVault(folder: container, keys: keys)
        let target = try XCTUnwrap((adopted ? moved : legacy).deleteTarget())
        var marked = 0
        XCTAssertThrowsError(try SyncFolderMove.deleteData(target: target, locations: peer.locations, boundary: {
          if $0 == "beforeMarker", marked == 1 { throw CancellationError() }
          if $0 == "markerWritten" { marked += 1 }
        }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.chainURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.chainURL.path))
        XCTAssertEqual(try SyncFolderMove.deleteData(target: target, locations: peer.locations), .deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.chainURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.chainURL.path))
        try cloud.capture("peer")
        try cloud.deliver(to: "old")
        XCTAssertEqual(cloud.oldStatus("old"), "missing")
      }
    }
  }

  func testDeletionBoundariesNeverPublishADeletionMarkerInsideTheLiveChain() throws {
    for boundary in ["beforeMarker", "afterMarker", "markerWritten", "removedChild", "beforeRmdir", "afterRmdir"] {
      try withCloud { cloud in
        let mover = cloud.move("mover")
        let legacy = SyncVault(folder: mover.locations.legacy, keys: keys)
        try legacy.createChain()
        let initial = try legacy.write(scope: "app", payload: Data("initial".utf8))
        let target = try XCTUnwrap(legacy.deleteTarget())
        try cloud.capture("mover")
        try cloud.deliver(to: "old")
        XCTAssertThrowsError(try SyncFolderMove.deleteData(target: target, locations: mover.locations, boundary: { stage in
          if stage == boundary { throw CancellationError() }
        }))
        try cloud.capture("mover")
        try cloud.deliver(to: "old", matching: { $0.hasSuffix(".marker") })
        let old = SyncVault(folder: cloud.move("old").locations.legacy, keys: keys)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.chainURL.appendingPathComponent(".sync-data-deleted").path))
        XCTAssertEqual(cloud.oldStatus("old"), "ok")
        XCTAssertEqual(old.read(scope: "app", skipping: []).files.map(\.id), [initial])
        try cloud.deliver(to: "old")
        XCTAssertEqual(cloud.oldStatus("old"), boundary == "beforeMarker" ? "ok" : "missing")
        XCTAssertEqual(try SyncFolderMove.deleteData(target: target, locations: mover.locations), .deleted)
      }
    }
  }

  func testDeletionWaitsForMarkerUploadAndRetriesOnlyWhenAsked() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let legacy = SyncVault(folder: mover.locations.legacy, keys: keys)
      try legacy.createChain()
      _ = try legacy.write(scope: "app", payload: Data("initial".utf8))
      XCTAssertEqual(try mover.advance(authorized: true), .container)
      let target = try XCTUnwrap(legacy.deleteTarget())
      try cloud.capture("mover")
      try cloud.deliver(to: "old")
      XCTAssertThrowsError(try SyncFolderMove.deleteData(target: target, locations: mover.locations, waitForUpload: { marker in
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.chainURL.path))
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), target.identity)
        try SyncVault.DeleteTarget.waitUntilUploaded(marker, timeout: 0.01, admitted: { true }, uploaded: { _ in false })
      }))
      XCTAssertNotNil(try target.leftoverPath())
      XCTAssertEqual(try mover.advance(authorized: false), .deleted)
      XCTAssertNotNil(try target.leftoverPath())
      XCTAssertEqual(try SyncFolderMove.deleteData(target: target, locations: mover.locations, waitForUpload: { _ in }), .deleted)
      try cloud.capture("mover")
      try cloud.deliver(to: "old")
      XCTAssertEqual(cloud.oldStatus("old"), "missing")
      XCTAssertTrue(try mover.deleted())
      try legacy.createChain()
      XCTAssertEqual(try mover.route(), .legacy)
      XCTAssertEqual(try SyncFolderMove.deleteData(target: target, locations: mover.locations), .replaced)
      XCTAssertTrue(legacy.chainExists())
    }
  }

  func testRetirementRenameCarriesAnOlderWritersDelayedChild() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let legacy = SyncVault(folder: mover.locations.legacy, keys: keys)
      try legacy.createChain()
      _ = try legacy.write(scope: "app", payload: Data("initial".utf8))
      let target = try XCTUnwrap(legacy.deleteTarget())
      try cloud.capture("mover")
      try cloud.deliver(to: "old")
      let old = SyncVault(folder: cloud.move("old").locations.legacy, keys: keys)
      let late = try old.write(scope: "app", payload: Data("older writer".utf8))
      try cloud.capture("old")
      XCTAssertThrowsError(try target.delete(boundary: {
        if $0 == "afterMarker" { throw CancellationError() }
      }))
      try cloud.capture("mover")
      try cloud.deliver(to: "mover", matching: { $0.hasSuffix(late + ".nns") })
      let aside = try XCTUnwrap(target.leftoverPath())
      let lateURL = URL(fileURLWithPath: aside).appendingPathComponent(keys.scopeTag("app")).appendingPathComponent(late + ".nns")
      XCTAssertTrue(FileManager.default.fileExists(atPath: lateURL.path))
      XCTAssertEqual(cloud.oldStatus("mover"), "missing")
      XCTAssertEqual(try target.delete(), .deleted)
    }
  }

  func testUnknownFolderDownloadStatusKeepsAnUnmovedReplicaOnline() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let id = try SyncVault(folder: mover.locations.legacy, keys: keys).write(scope: "app", payload: Data("initial".utf8))
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      let locations = cloud.move("peer").locations
      let requests = DownloadRequests()
      let peer = SyncFolderMove(locations: locations, keys: keys, folderNotDownloaded: { _ in nil },
        download: { requests.urls.append($0) })
      XCTAssertEqual(try peer.advance(authorized: false), .legacy)
      XCTAssertEqual(try SyncVault(folder: locations.legacy, keys: keys).readFromExistingChain(scope: "app", skipping: []).files.map(\.id), [id])
      XCTAssertTrue(requests.urls.isEmpty)
    }
  }

  func testCopyUploadLeavesLegacyOnlineAndLateEditsKeepArriving() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let old = SyncVault(folder: mover.locations.legacy, keys: keys)
      let id = try old.write(scope: "app", payload: Data("initial".utf8))
      XCTAssertThrowsError(try mover.advance(authorized: true, boundary: {
        if $0 == .authorized { throw CocoaError(.userCancelled) }
      }))
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      let locations = cloud.move("peer").locations
      let observer = SyncFolderMove(locations: locations, keys: keys, requireUpload: true, uploaded: { _ in false })
      XCTAssertEqual(try observer.advance(authorized: false), .legacy)
      XCTAssertEqual(try cloud.move("peer").advance(authorized: false), .container)
      let peerVault = SyncVault(folder: locations.legacy, keys: keys)
      let late = try peerVault.write(scope: "app", payload: Data("after day 30".utf8))
      let ready = try XCTUnwrap(locations.container).appendingPathComponent(SyncFolderMove.markerName(keys.chainTag, "ready"))
      try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-31 * 86400)], ofItemAtPath: ready.path)
      XCTAssertEqual(try cloud.move("peer").advance(authorized: false, alreadyAdopted: true), .container)
      XCTAssertEqual(Set(try cloud.targetIDs("peer")), [id, late])
    }
  }

  func testReadyMarkersBeforeInventoryLeaveFollowerOnLegacy() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      _ = try SyncVault(folder: mover.locations.legacy, keys: keys).write(scope: "app", payload: Data("initial".utf8))
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      XCTAssertEqual(try mover.advance(authorized: true), .container)
      try cloud.capture("mover")
      try cloud.deliver(to: "peer", matching: { !$0.contains("/\(keys.chainTag)/") })
      let peer = cloud.move("peer")
      XCTAssertEqual(try peer.route(), .legacy)
      try cloud.deliver(to: "peer")
      XCTAssertEqual(try peer.route(), .container)
    }
  }

  func testPartialCopyCannotBeDiscoveredAfterLegacyRemoval() throws {
    try fixture { move, _ in
      XCTAssertThrowsError(try move.advance(authorized: true, boundary: {
        if $0 == .copied { throw CancellationError() }
      }))
      try FileManager.default.removeItem(at: SyncVault(folder: move.locations.legacy, keys: keys).chainURL)
      XCTAssertEqual(move.locations.joiningFolder, move.locations.legacy)
    }
  }

  func testReadyCopyRemainsDiscoverableAfterOlderMacRemovesLegacyChain() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let legacy = SyncVault(folder: mover.locations.legacy, keys: keys)
      try legacy.createChain()
      let initial = try legacy.write(scope: "app", payload: Data("initial".utf8))
      XCTAssertEqual(try mover.advance(authorized: true), .container)
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      try cloud.deliver(to: "old")
      let old = SyncVault(folder: cloud.move("old").locations.legacy, keys: keys)
      try FileManager.default.removeItem(at: old.chainURL)
      try cloud.capture("old")
      try cloud.deliver(to: "peer")
      let peer = cloud.move("peer")
      XCTAssertEqual(peer.locations.joiningFolder, peer.locations.legacy)
      XCTAssertEqual(peer.locations.discoverableContainerChains, [keys.chainTag])
      XCTAssertEqual(try peer.route(), .container)
      XCTAssertEqual(try cloud.targetIDs("peer"), [initial])
    }
  }

  func testPairingAndJoiningUseTheContainerOnlyOnceTheLegacyFolderIsGone() throws {
    try fixture { move, _ in
      let locations = move.locations
      let container = try XCTUnwrap(locations.container)
      XCTAssertEqual(locations.pairingFolder(for: locations.legacy), locations.legacy)
      XCTAssertEqual(try move.advance(authorized: true), .container)
      for selected in [locations.legacy, container] {
        XCTAssertEqual(locations.pairingFolder(for: selected).path, locations.legacy.path)
      }
      XCTAssertEqual(locations.joiningFolder, locations.legacy)
      let custom = container.deletingLastPathComponent().appendingPathComponent("Custom", isDirectory: true)
      let parked = container.deletingLastPathComponent().appendingPathComponent("Parked", isDirectory: true)
      try FileManager.default.moveItem(at: locations.legacy, to: parked)
      for selected in [locations.legacy, container] {
        XCTAssertEqual(locations.pairingFolder(for: selected).path, container.path)
      }
      XCTAssertEqual(locations.pairingFolder(for: custom).path, custom.path)
      XCTAssertEqual(locations.joiningFolder, container)
      XCTAssertEqual(try move.route(), .container)
      XCTAssertEqual(try move.advance(authorized: false, alreadyAdopted: true), .container)
      XCTAssertFalse(FileManager.default.fileExists(atPath: locations.legacy.path))
      let placeholder = locations.legacy.deletingLastPathComponent()
        .appendingPathComponent(".\(locations.legacy.lastPathComponent).icloud")
      try Data().write(to: placeholder)
      XCTAssertEqual(locations.joiningFolder, locations.legacy)
      XCTAssertEqual(locations.pairingFolder(for: container).path, locations.legacy.path)
      try FileManager.default.removeItem(at: placeholder)
      try FileManager.default.moveItem(at: parked, to: locations.legacy)
      XCTAssertEqual(locations.pairingFolder(for: container).path, locations.legacy.path)
    }
  }

  func testContainerProbeFailureKeepsLegacyOnline() throws {
    try fixture { move, _ in
      let container = try XCTUnwrap(move.locations.container)
      try Data().write(to: container)
      XCTAssertEqual(try move.route(), .legacy)
      XCTAssertEqual(try move.advance(authorized: false), .legacy)
    }
  }

  func testFreshJoinerCanDeleteWithLegacyChainAlreadyAbsent() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let legacy = SyncVault(folder: mover.locations.legacy, keys: keys)
      try legacy.createChain()
      _ = try legacy.write(scope: "app", payload: Data("initial".utf8))
      XCTAssertEqual(try mover.advance(authorized: true), .container)
      try cloud.capture("mover")
      try cloud.deliver(to: "old")
      let old = SyncVault(folder: cloud.move("old").locations.legacy, keys: keys)
      try FileManager.default.removeItem(at: old.chainURL)
      try cloud.capture("old")
      try cloud.deliver(to: "peer")

      let peer = cloud.move("peer")
      XCTAssertEqual(try peer.route(), .container)
      let container = try XCTUnwrap(peer.locations.container)
      let moved = try XCTUnwrap(SyncVault(folder: container, keys: keys).deleteTarget())
      let target = SyncVault.DeleteTarget(folder: peer.locations.legacy.path, tag: moved.tag, identity: moved.identity)
      XCTAssertTrue(try target.isGone())
      XCTAssertFalse(FileManager.default.fileExists(atPath: target.evidence("complete.marker").path))
      XCTAssertEqual(try SyncFolderMove.deleteData(target: target, locations: peer.locations, expectedContainer: container.path,
        waitForUpload: { marker in
          XCTAssertFalse(marker.lastPathComponent.hasSuffix(".request.marker"))
          XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), moved.identity)
        }), .deleted)
      XCTAssertTrue(try moved.isGone())
    }
  }

  func testObservedMoveWithMissingContainerChainReceivesDurableDeletionEvidence() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      let legacy = SyncVault(folder: mover.locations.legacy, keys: keys)
      try legacy.createChain()
      _ = try legacy.write(scope: "app", payload: Data("initial".utf8))
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      XCTAssertEqual(try mover.advance(authorized: true), .container)
      try cloud.capture("mover")
      try cloud.deliver(to: "peer", matching: { $0.hasPrefix("Solara Sync/") && $0.hasSuffix(" intent.nns") })
      let peer = cloud.move("peer")
      let target = try XCTUnwrap(SyncVault(folder: peer.locations.legacy, keys: keys).deleteTarget())
      XCTAssertEqual(try SyncFolderMove.deleteData(target: target, locations: peer.locations, waitForUpload: { _ in }), .unverified)
      try cloud.capture("peer")
      try cloud.deliver(to: "mover", matching: { $0.hasPrefix("Documents/") })
      XCTAssertEqual(try mover.advance(authorized: false, alreadyAdopted: true), .deleted)
      XCTAssertEqual(try cloud.targetIDs("mover"), [])
      try cloud.capture("mover")
      try cloud.deliver(to: "peer", matching: { $0.hasSuffix(".marker") && !$0.hasSuffix(".complete.marker") })
      XCTAssertEqual(try SyncFolderMove.deleteData(target: target, locations: peer.locations, waitForUpload: { _ in }), .unverified)
      try cloud.deliver(to: "peer")
      XCTAssertEqual(try SyncFolderMove.deleteData(target: target, locations: peer.locations, waitForUpload: { _ in }), .deleted)
    }
  }

  func testAdoptedContainerWaitsForItsChainUntilDeliveryOrDeletion() throws {
    try withCloud { cloud in
      let move = cloud.move("mover")
      let container = try XCTUnwrap(move.locations.container)
      try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
      XCTAssertEqual(try move.advance(authorized: false, alreadyAdopted: true), .waiting)
      let vault = SyncVault(folder: container, keys: keys)
      try vault.createChain()
      XCTAssertEqual(try move.advance(authorized: false, alreadyAdopted: true), .container)
      let target = try XCTUnwrap(vault.deleteTarget())
      XCTAssertEqual(try target.delete(), .deleted)
      XCTAssertEqual(try move.advance(authorized: false, alreadyAdopted: true), .deleted)
    }
  }

  func testMissingLegacyChainDuringCopyWaitsForDeletionEvidence() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      _ = try SyncVault(folder: mover.locations.legacy, keys: keys).write(scope: "app", payload: Data("initial".utf8))
      try cloud.capture("mover")
      try cloud.deliver(to: "old")
      XCTAssertThrowsError(try mover.advance(authorized: true, boundary: {
        if $0 == .copied { throw CocoaError(.userCancelled) }
      }))
      let old = SyncVault(folder: cloud.move("old").locations.legacy, keys: keys)
      try FileManager.default.removeItem(at: old.chainURL)
      try cloud.capture("old")
      try cloud.deliver(to: "mover")
      XCTAssertEqual(try mover.advance(authorized: false), .waiting)
    }
  }

  func testBuildWithoutContainerKeepsTheWorkingLegacyChain() throws {
    try withCloud { cloud in
      let mover = cloud.move("mover")
      _ = try SyncVault(folder: mover.locations.legacy, keys: keys).write(scope: "app", payload: Data("initial".utf8))
      try cloud.capture("mover")
      try cloud.deliver(to: "peer")
      let fallback = SyncFolderMove(locations: .init(legacy: cloud.move("peer").locations.legacy, container: nil), keys: keys)
      XCTAssertEqual(try fallback.advance(authorized: false), .legacy)
      XCTAssertThrowsError(try mover.advance(authorized: true, boundary: {
        if $0 == .verified { throw CocoaError(.userCancelled) }
      }))
      try cloud.capture("mover")
      try cloud.deliver(to: "peer", reversed: true)
      XCTAssertEqual(try fallback.advance(authorized: false), .legacy)
      XCTAssertEqual(try mover.advance(authorized: false), .container)
      try cloud.capture("mover")
      try cloud.deliver(to: "peer", matching: { $0.hasPrefix("Solara Sync/") })
      XCTAssertEqual(try fallback.advance(authorized: false), .legacy)
      XCTAssertEqual(cloud.oldStatus("peer"), "ok")
    }
  }

  func testDeleteReportsUnavailableContainerWithoutClearingLegacy() throws {
    try fixture { move, id in
      XCTAssertEqual(try move.advance(authorized: true), .container)
      let fallback = SyncFolderMove(locations: .init(legacy: move.locations.legacy, container: nil), keys: keys)
      let source = SyncVault(folder: move.locations.legacy, keys: keys)
      try source.createChain()
      let target = try XCTUnwrap(source.deleteTarget())
      XCTAssertThrowsError(try SyncFolderMove.deleteData(target: target, locations: fallback.locations))
      XCTAssertEqual(try source.readFromExistingChain(scope: "app", skipping: []).files.map(\.id), [id])
    }
  }

  func testPlaceholderRequestsDownloadAndBlocksTheMove() throws {
    try fixture { move, _ in
      let vault = SyncVault(folder: move.locations.legacy, keys: keys)
      let missing = vault.scopeURL("app").appendingPathComponent("\(SyncKeys.newFileId()).nns")
      let placeholder = missing.deletingLastPathComponent().appendingPathComponent(".\(missing.lastPathComponent).icloud")
      try Data().write(to: placeholder)
      let requests = DownloadRequests()
      let observing = SyncFolderMove(locations: move.locations, keys: keys, download: { requests.urls.append($0) })
      XCTAssertThrowsError(try observing.advance(authorized: true))
      XCTAssertEqual(requests.urls, [missing])
      XCTAssertTrue(vault.chainExists())
      try FileManager.default.removeItem(at: placeholder)
      XCTAssertEqual(try observing.advance(authorized: true), .container)
    }
  }

  func testRootAndChainPlaceholdersRequestHydrationOnBothRoutes() throws {
    for destination in [false, true] {
      for rootPlaceholder in [false, true] {
        try fixture { move, _ in
          if destination { XCTAssertEqual(try move.advance(authorized: true), .container) }
          let root: URL
          if destination { root = try XCTUnwrap(move.locations.container) }
          else { root = move.locations.legacy }
          let url = rootPlaceholder ? root : SyncVault(folder: root, keys: keys).chainURL
          let backup = url.deletingLastPathComponent().appendingPathComponent("evicted")
          let placeholder = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
          try FileManager.default.moveItem(at: url, to: backup)
          try Data().write(to: placeholder)
          let requests = DownloadRequests()
          let observer = SyncFolderMove(locations: move.locations, keys: keys, download: { requests.urls.append($0) })
          XCTAssertThrowsError(try observer.advance(authorized: !destination, alreadyAdopted: destination))
          XCTAssertEqual(requests.urls.map(\.path), [url.path])
          try FileManager.default.removeItem(at: placeholder)
          try FileManager.default.moveItem(at: backup, to: url)
          XCTAssertEqual(try observer.advance(authorized: !destination, alreadyAdopted: destination), .container)
        }
      }
    }
  }

  private func withCloud(_ test: (ReplicaCloud) throws -> Void) throws {
    let root = SyncTestDirectory.url.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cloud = ReplicaCloud(root: root, keys: keys)
    try test(cloud)
  }

  private final class ReplicaCloud {
    private enum Item: Equatable { case directory, file(Data) }

    private struct Delivery {
      let to: String
      let path: String
      let item: Item?
      var destination: String? = nil
      var identity: UUID? = nil
    }

    private let root: URL
    private let keys: SyncKeys
    private let fm = FileManager.default
    private let macs = ["mover", "peer", "old"]
    private var seen: [String: [String: Item]] = [:]
    private var queue: [Delivery] = []

    init(root: URL, keys: SyncKeys) {
      self.root = root
      self.keys = keys
    }

    func move(_ mac: String) -> SyncFolderMove {
      let home = root.appendingPathComponent(mac)
      return SyncFolderMove(locations: .init(legacy: home.appendingPathComponent("Solara Sync"),
        container: home.appendingPathComponent("Documents")), keys: keys)
    }

    func oldStatus(_ mac: String) -> String {
      let folder = move(mac).locations.legacy
      var directory: ObjCBool = false
      guard fm.fileExists(atPath: folder.path, isDirectory: &directory), directory.boolValue else { return "unavailable" }
      let chain = SyncVault(folder: folder, keys: keys).chainURL
      return fm.fileExists(atPath: chain.path, isDirectory: &directory) && directory.boolValue ? "ok" : "missing"
    }

    func targetIDs(_ mac: String) throws -> [String] {
      let container = try XCTUnwrap(move(mac).locations.container)
      let vault = SyncVault(folder: container, keys: keys)
      guard fm.fileExists(atPath: vault.chainURL.path) else { return [] }
      return try vault.readFromExistingChain(scope: "app", skipping: []).files.map(\.id)
    }

    func containerFiles(_ mac: String) throws -> [String: Data] {
      try snapshot(XCTUnwrap(move(mac).locations.container)).compactMapValues {
        if case .file(let bytes) = $0 { return bytes }
        return nil
      }
    }

    private func snapshot(_ url: URL, prefix: String = "") throws -> [String: Item] {
      var result: [String: Item] = [:]
      for name in try fm.contentsOfDirectory(atPath: url.path) {
        let child = url.appendingPathComponent(name)
        let path = prefix + name
        var directory: ObjCBool = false
        guard fm.fileExists(atPath: child.path, isDirectory: &directory) else { continue }
        if directory.boolValue {
          result[path] = .directory
          result.merge(try snapshot(child, prefix: path + "/")) { _, new in new }
        } else {
          result[path] = .file(try Data(contentsOf: child))
        }
      }
      return result
    }

    private var localDirectories: [String: [String: UInt64]] = [:]
    private var renames: [String: [String: String]] = [:]
    private var directoryIdentities: [String: [String: UUID]] = [:]

    private func directories(in home: URL, items: [String: Item]) throws -> [String: UInt64] {
      var result: [String: UInt64] = [:]
      for (path, item) in items where item == .directory {
        let attributes = try fm.attributesOfItem(atPath: home.appendingPathComponent(path).path)
        result[path] = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
      }
      return result
    }

    private func enqueue(from mac: String, path: String, item: Item?, destination: String? = nil, identity: UUID? = nil) {
      for peer in macs where peer != mac {
        queue.append(Delivery(to: peer, path: path, item: item, destination: destination, identity: identity))
      }
    }

    func capture(_ mac: String) throws {
      let home = root.appendingPathComponent(mac)
      let before = seen[mac] ?? [:]
      let after = try snapshot(home)
      let current = try directories(in: home, items: after)
      let previous = localDirectories[mac] ?? [:]
      var consumed = Set<String>()
      for source in previous.keys.sorted() where after[source] == nil && !consumed.contains(source) {
        guard let next = current.keys.first(where: { before[$0] == nil && current[$0] == previous[source] }) else { continue }
        enqueue(from: mac, path: source, item: nil, destination: next, identity: directoryIdentities[mac]?[source])
        recordRename(on: mac, from: source, to: next)
        for name in before.keys where name == source || name.hasPrefix(source + "/") {
          let moved = next + String(name.dropFirst(source.count))
          if before[name] == after[moved] { consumed.formUnion([name, moved]) }
        }
      }
      for path in Set(before.keys).union(after.keys).sorted() where before[path] != after[path] && !consumed.contains(path) {
        if after[path] == .directory { directoryIdentities[mac, default: [:]][path] = UUID() }
        enqueue(from: mac, path: path, item: after[path], identity: directoryIdentities[mac]?[path])
        if after[path] == nil { directoryIdentities[mac, default: [:]].removeValue(forKey: path) }
      }
      seen[mac] = after
      localDirectories[mac] = current
    }

    private func recordRename(on mac: String, from source: String, to target: String) {
      renames[mac, default: [:]][source] = target
      let prior = directoryIdentities[mac] ?? [:]
      for (path, identity) in prior where path == source || path.hasPrefix(source + "/") {
        directoryIdentities[mac, default: [:]].removeValue(forKey: path)
        directoryIdentities[mac, default: [:]][target + String(path.dropFirst(source.count))] = identity
      }
    }

    func deliver(to mac: String, reversed: Bool = false, matching matches: (String) -> Bool = { _ in true }) throws {
      let deliveries = queue.filter { $0.to == mac && matches($0.path) }
      queue.removeAll { $0.to == mac && matches($0.path) }
      let home = root.appendingPathComponent(mac)
      for change in reversed ? Array(deliveries.reversed()) : deliveries {
        if let destination = change.destination {
          let source = home.appendingPathComponent(change.path)
          let target = home.appendingPathComponent(destination)
          if fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path),
            directoryIdentities[mac]?[change.path] == change.identity {
            try fm.moveItem(at: source, to: target)
            recordRename(on: mac, from: change.path, to: destination)
          }
          continue
        }
        let moved = renames[mac]?.keys.filter { change.path.hasPrefix($0 + "/") }.max { $0.count < $1.count }
        let relative = moved.flatMap { source in renames[mac]?[source].map { $0 + String(change.path.dropFirst(source.count)) } } ?? change.path
        let url = home.appendingPathComponent(relative)
        switch change.item {
        case .directory:
          try fm.createDirectory(at: url, withIntermediateDirectories: true)
          if directoryIdentities[mac]?[relative] == nil {
            directoryIdentities[mac, default: [:]][relative] = change.identity
          }
        case .file(let bytes):
          try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          try bytes.write(to: url)
        case nil:
          if let identity = change.identity, directoryIdentities[mac]?[relative] != identity { continue }
          if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
          directoryIdentities[mac, default: [:]].removeValue(forKey: relative)
        }
      }
      let items = try snapshot(home)
      seen[mac] = items
      localDirectories[mac] = try directories(in: home, items: items)
    }
  }

  private final class DownloadRequests: @unchecked Sendable {
    var urls: [URL] = []
  }

  private func fixture(payload: Data = Data("fixture".utf8), _ test: (SyncFolderMove, String) throws -> Void) throws {
    let root = SyncTestDirectory.url.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let legacy = root.appendingPathComponent("Solara Sync", isDirectory: true)
    let container = root.appendingPathComponent("Documents", isDirectory: true)
    let vault = SyncVault(folder: legacy, keys: keys)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try vault.write(scope: "app", payload: payload)
    try test(SyncFolderMove(locations: .init(legacy: legacy, container: container), keys: keys), id)
  }
}
