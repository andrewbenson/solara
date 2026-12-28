import CryptoKit
import Foundation
import SolaraModel
import SolaraStore
import SolaraSyncCore
import Synchronization
import Testing
@testable import SolaraSync

@Suite struct NativeSyncJournalTests {
  private let keys = SyncKeys(entropy: Data(repeating: 42, count: 32))

  @Test(arguments: [false, true])
  func newlyEnabledLegacyInstallationAdmitsClearedJournalAndState(_ clearedState: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    var metadata: JSONObject = ["v": 1, "enabled": true, "deviceId": "fixture", "folder": "/fixture", "profiles": [:]]
    try files.insert(Data(JSONValue.object(metadata).text().utf8), at: "sync.json")
    try Data().write(to: directory.appending(path: LegacySyncRecovery.journalName))
    if clearedState { try files.insert(Data(), at: LegacySyncRecovery.stateName) }

    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys)
    let admitted = try await storage.admitLive(sealedPasswords: false, now: 100)
    #expect(admitted.recovery.legacyJournalRead == .missing)
    #expect(admitted.recovery.stateRead == .missing)
    #expect(admitted.journal.requiresGuardedRecovery)

    try files.replace(Data(), at: LegacySyncRecovery.stateName)
    metadata["seqs"] = ["app": 1]
    try files.replace(Data(JSONValue.object(metadata).text().utf8), at: "sync.json")
    await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
      try await storage.admitLive(sealedPasswords: false, now: 100)
    }
  }

  @Test func revokedCheckpointAdmissionPreservesPreparedRecovery() async throws {
    let fixture = try #require(try fixtures().first)
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    var files = try documents(fixture.before, sealed: fixture.sealed)
    files["sync.json"] = try nativeText(fixture.before["metadata"])
    for (name, contents) in files {
      try Data(contents.utf8).write(to: directory.appending(path: name))
    }
    let live = Mutex(true)
    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys, admitted: { live.withLock { $0 } })
    let recovery = try recover(fixture.before, files: files, fixture: fixture)
    let meta = try await storage.read("sync.json")
    let state = try await storage.read(LegacySyncRecovery.stateName)
    let checkpoint = try #require(try NativeSyncCheckpoint(
      recovery: recovery, keys: keys, metadata: meta, state: state, enabled: true,
      read: { try await storage.read($0) }, compareAndCommitDurably: { edits in
        try await storage.compareAndCommit(edits) { step in
          if step == .prepared {
            live.withLock { $0 = false }
            throw NativeSyncCheckpointStorage.Failure.refused
          }
        }
      }))
    var document = recovery.document
    var scopes = try #require(document["scopes"]?.object)
    var edited = try #require(scopes[fixture.scope]?.object)
    edited["pending"] = 1
    scopes[fixture.scope] = .object(edited)
    document["scopes"] = .object(scopes)
    await #expect(throws: NativeSyncCheckpoint.Failure.refusedCheckpoint) {
      try await checkpoint.save(document: document)
    }
    await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) { try await storage.recover() }
    let marker = directory.appending(path: "sync-checkpoint.nns")
    #expect(FileManager.default.fileExists(atPath: marker.path))
    let unmodified = try Data(contentsOf: directory.appending(path: LegacySyncRecovery.stateName)) == Data(try #require(files[LegacySyncRecovery.stateName]).utf8)
    #expect(unmodified)
    live.withLock { $0 = true }
    try await storage.recover()
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    #expect(try await storage.read(LegacySyncRecovery.stateName) != state)
  }

  @Test func realFolderDoesNotTreatALostChainAsAnEmptyScope() async throws {
    let temp = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
      ?? FileManager.default.temporaryDirectory
    let folder = temp.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    for fixture in try fixtures() {
      let vault = SyncVault(folder: folder, keys: keys)
      let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: fixture.sealed)
      try vault.createChain()
      let empty = try await transport.read(fixture.scope, [])
      #expect(empty.present.isEmpty)

      let local = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
      let before = try documents(fixture.before, sealed: fixture.sealed)
      let recovery = try recover(fixture.before, files: before, fixture: fixture)
      let scope = try #require(recovery.document["scopes"]?[fixture.scope])
      let state = ScopeState(json: scope)
      state.outbox = fixture.batch.ops
      var options = ScopeOptions()
      let journal = try #require(try NativeSyncJournal(recovery: recovery, keys: keys, directory: local, enabled: true))
      journal.configure(&options)
      let target = try #require(try vault.deleteTarget())
      #expect(try target.delete() == .deleted)

      await #expect(throws: NativeSyncJournal.Failure.refusedPublication) {
        try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time, options)
      }
      #expect(writtenSeq(state) == fixture.batch.seq - 1)
      let files = try LocalDocuments.JournalFiles(directory: local)
      let ciphertext = try #require(try files.read(fixture.batchName))
      await #expect(throws: NativeSyncFolderTransport.Failure.writeRefused) {
        try await transport.write(fixture.scope, fixture.payload)
      }
      #expect(throws: (any Error).self) { try files.insert(fixture.batchName, contents: "conflict") }
      let retained = try files.read(fixture.batchName) == ciphertext
      #expect(retained)
      #expect(!vault.chainExists())

      try vault.createChain()
      var restartedFiles = before
      restartedFiles[fixture.batchName] = ciphertext
      let restarted = try recover(fixture.before, files: restartedFiles, fixture: fixture)
      let resumed = ScopeState(json: try #require(restarted.document["scopes"]?[fixture.scope]))
      let reopened = try #require(try NativeSyncJournal(recovery: restarted, keys: keys, directory: local, enabled: true))
      reopened.configure(&options)
      try await flush(resumed, transport, fixture.scope, fixture.batch.device, fixture.time, options)
      let landed = try await transport.read(fixture.scope, [])
      #expect(landed.files.count == 1)
      var expected = fixture.batch
      expected.unknown["publication"] = 1
      let matchesBatch = try JSONValue.parseBookmark(landed.files.first?.payload ?? "", strictSyntax: true) == expected.json
      #expect(matchesBatch)
      #expect(writtenSeq(resumed) == fixture.batch.seq)

      let retry = ScopeState(json: try #require(restarted.document["scopes"]?[fixture.scope]))
      try await flush(retry, transport, fixture.scope, fixture.batch.device, fixture.time, options)
      let afterRetry = try await transport.read(fixture.scope, [])
      #expect(afterRetry.present == landed.present)
      #expect(writtenSeq(retry) == fixture.batch.seq)
      let retriedTarget = try #require(try vault.deleteTarget())
      #expect(try retriedTarget.delete() == .deleted)
    }
  }

  @Test func refusalStopsBeforePublicationAndLeavesTheSameBatchForRetry() async throws {
    for fixture in try fixtures() {
      let disk = JournalDisk(try documents(fixture.before, sealed: fixture.sealed))
      let recovery = try recover(fixture.before, files: await disk.files, fixture: fixture)
      let scope = try #require(recovery.document["scopes"]?[fixture.scope])
      let state = ScopeState(json: scope)
      state.outbox = fixture.batch.ops
      let before = writtenSeq(state)
      var options = ScopeOptions()
      let disabled = try NativeSyncJournal(
        recovery: recovery, keys: keys, enabled: false, read: { await disk.read($0) }, insertDurablyIfAbsent: { await disk.insert($0, $1) })
      #expect(disabled == nil)
      try makeJournal(recovery, disk).configure(&options)
      let transport = JournalFolder()
      await disk.refuseNextInsert()
      await #expect(throws: NativeSyncJournal.Failure.refusedInsert) {
        try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time, options)
      }
      #expect(writtenSeq(state) == before)
      #expect(await transport.writeCount == 0)
      #expect(await disk.read(fixture.batchName) == .missing)

      try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time, options)
      #expect(writtenSeq(state) == fixture.batch.seq)
      #expect(await transport.writeCount == 1)
      let published = await transport.onlyPayload()
      let batch = try JSONValue.parseBookmark(try #require(published), strictSyntax: true)
      var expected = fixture.batch
      expected.unknown["publication"] = 1
      let matchesBatch = batch == expected.json
      #expect(matchesBatch)
      try await checkJournal(on: disk, fixture: fixture, publication: expected)
    }
  }

  @Test func restartAtTheRecordedJournalPublishAndPruneBoundaries() async throws {
    for fixture in try fixtures() {
      var files = try documents(fixture.before, sealed: fixture.sealed)
      files[fixture.batchName] = try seal(fixture.staged, sealed: fixture.sealed)
      let disk = JournalDisk(files)
      let folder = JournalFolder()

      func restart(_ boot: JSONValue, disk: JournalDisk) async throws -> (ScopeState, ScopeOptions) {
        let recovery = try recover(boot, files: await disk.files, fixture: fixture)
        let scope = try #require(recovery.document["scopes"]?[fixture.scope])
        var options = ScopeOptions()
        try makeJournal(recovery, disk).configure(&options)
        return (ScopeState(json: scope), options)
      }

      let (beforePublish, firstOptions) = try await restart(fixture.before, disk: disk)
      #expect(writtenSeq(beforePublish) == fixture.batch.seq - 1)
      await folder.loseNextReceipt()
      await #expect(throws: NativeSyncJournal.Failure.refusedPublication) {
        try await flush(beforePublish, folder, fixture.scope, fixture.batch.device, fixture.time, firstOptions)
      }
      #expect(writtenSeq(beforePublish) == fixture.batch.seq - 1)
      #expect(await folder.writeCount == 1)

      let (afterPublish, secondOptions) = try await restart(fixture.before, disk: disk)
      #expect(writtenSeq(afterPublish) == fixture.batch.seq - 1)
      try await flush(afterPublish, folder, fixture.scope, fixture.batch.device, fixture.time, secondOptions)
      #expect(writtenSeq(afterPublish) == fixture.batch.seq)
      #expect(await folder.writeCount == 1)
      #expect(afterPublish.files.count >= 1)
      try await checkJournal(on: disk, fixture: fixture)

      let pruned = try documents(fixture.after, sealed: fixture.sealed)
      var checkpointed = pruned
      checkpointed[fixture.batchName] = files[fixture.batchName]
      for boundary in [checkpointed, pruned] {
        let (state, options) = try await restart(fixture.after, disk: JournalDisk(boundary))
        #expect(writtenSeq(state) == fixture.batch.seq)
        let editSurvived = fixture.batch.ops.allSatisfy { state.records[$0.k]?.v == $0.v }
        #expect(editSurvived)
        try await flush(state, folder, fixture.scope, fixture.batch.device, fixture.time, options)
        #expect(await folder.writeCount == 1)
      }
    }
  }

  @Test func checkpointRefusalAndPruneRefusalPreserveRollbackEvidence() async throws {
    for fixture in try fixtures() {
      var files = try documents(fixture.before, sealed: fixture.sealed)
      files["sync.json"] = try nativeText(fixture.before["metadata"])
      files[fixture.batchName] = try seal(fixture.staged, sealed: fixture.sealed)
      let disk = JournalDisk(files)
      let recovery = try recover(fixture.before, files: files, fixture: fixture)
      let scope = try #require(recovery.document["scopes"]?[fixture.scope])
      let state = ScopeState(json: scope)
      var options = ScopeOptions()
      try makeJournal(recovery, disk).configure(&options)
      let folder = JournalFolder()
      try await flush(state, folder, fixture.scope, fixture.batch.device, fixture.time, options)

      let checkpoint = try #require(NativeSyncCheckpoint(
        recovery: recovery, keys: keys, metadata: await disk.read("sync.json"),
        state: await disk.read(LegacySyncRecovery.stateName), enabled: true,
        read: { await disk.read($0) }, compareAndCommitDurably: { try await disk.commit($0) }))
      var document = recovery.document
      var scopes = try #require(document["scopes"]?.object)
      scopes[fixture.scope] = state.json
      document["scopes"] = .object(scopes)

      var missingCoverage = state.json.object!
      missingCoverage["vv"] = [:]
      var unsafeScopes = scopes
      unsafeScopes[fixture.scope] = .object(missingCoverage)
      var unsafe = document
      unsafe["scopes"] = .object(unsafeScopes)
      await #expect(throws: NativeSyncCheckpoint.Failure.invalidCheckpoint) {
        try await checkpoint.save(document: unsafe, pruning: recovery.journal)
      }
      await disk.refuseNextCheckpoint()
      await #expect(throws: NativeSyncCheckpoint.Failure.refusedCheckpoint) {
        try await checkpoint.save(document: document, pruning: recovery.journal)
      }
      let unchanged = await disk.files == files
      #expect(unchanged)
      await disk.refuseNextPrune()
      await #expect(throws: NativeSyncCheckpoint.Failure.refusedPrune) {
        try await checkpoint.save(document: document, pruning: recovery.journal)
      }
      try await checkJournal(on: disk, fixture: fixture)

      let withEvidence = await disk.files
      try checkRestart(withEvidence, fixture: fixture)
      try await checkpoint.save(document: document, pruning: recovery.journal)
      #expect(await disk.read(fixture.batchName) == .missing)
      #expect(await folder.writeCount == 1)
      try checkRestart(await disk.files, fixture: fixture)
      for name in files.keys where name.hasPrefix(LegacySyncRecovery.deltaPrefix) {
        let retained = await disk.files[name] == files[name]
        #expect(retained)
      }
    }
  }

  @Test(arguments: [false, true])
  func aLandedCheckpointWithALostAcknowledgementCanBeReplayed(_ throwsError: Bool) async throws {
    let fixture = try #require(try fixtures().first)
    var files = try documents(fixture.before, sealed: fixture.sealed)
    files["sync.json"] = try nativeText(fixture.before["metadata"])
    files[fixture.batchName] = try seal(fixture.staged, sealed: fixture.sealed)
    let disk = JournalDisk(files)
    let recovery = try recover(fixture.before, files: files, fixture: fixture)
    var document = recovery.document
    var scopes = try #require(document["scopes"]?.object)
    let state = ScopeState(json: try #require(scopes[fixture.scope]))
    var options = ScopeOptions()
    try makeJournal(recovery, disk).configure(&options)
    try await flush(state, JournalFolder(), fixture.scope, fixture.batch.device, fixture.time, options)
    scopes[fixture.scope] = state.json
    document["scopes"] = .object(scopes)
    let checkpoint = try #require(try NativeSyncCheckpoint(
      recovery: recovery, keys: keys, metadata: await disk.read("sync.json"),
      state: await disk.read(LegacySyncRecovery.stateName), enabled: true,
      read: { await disk.read($0) }, compareAndCommitDurably: { try await disk.commit($0) }))

    await disk.loseNextCheckpointAcknowledgement(throwsError: throwsError)
    await #expect(throws: NativeSyncCheckpoint.Failure.refusedCheckpoint) {
      try await checkpoint.save(document: document, pruning: recovery.journal)
    }
    try await checkJournal(on: disk, fixture: fixture)
    try await checkpoint.save(document: document, pruning: recovery.journal)
    #expect(await disk.read(fixture.batchName) == .missing)
    try checkRestart(await disk.files, fixture: fixture)
  }

  @Test(arguments: [false, true])
  func fileCheckpointRecoversAtEveryDurableBoundary(legacy: Bool) async throws {
    struct Interrupted: Error {}
    let temp = FileManager.default.temporaryDirectory
    for fixture in try fixtures() {
      for step in NativeSyncCheckpointStorage.Step.allCases where !legacy || step != .stateStaged {
        let directory = temp.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        var files = try documents(fixture.before, sealed: fixture.sealed)
        files["sync.json"] = try nativeText(fixture.before["metadata"])
        files[fixture.batchName] = try seal(fixture.staged, sealed: fixture.sealed)
        for (name, contents) in files {
          try Data(contents.utf8).write(to: directory.appending(path: name))
        }
        let recovery = try recover(fixture.before, files: files, fixture: fixture)
        let state = ScopeState(json: try #require(recovery.document["scopes"]?[fixture.scope]))
        let journal = try #require(try NativeSyncJournal(recovery: recovery, keys: keys, directory: directory, enabled: true))
        var options = ScopeOptions()
        journal.configure(&options)
        let folder = JournalFolder()
        try await flush(state, folder, fixture.scope, fixture.batch.device, fixture.time, options)
        let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys)
        let metadata = try await storage.read("sync.json")
        let snapshot = try await storage.read(LegacySyncRecovery.stateName)
        let prepared = try NativeSyncCheckpoint(
          recovery: recovery, keys: keys, metadata: metadata, state: snapshot, enabled: true,
          read: { try await storage.read($0) }, compareAndCommitDurably: { edits in
            if legacy {
              try writeNightlyCheckpoint(edits, interruptedAt: step, directory: directory)
              throw Interrupted()
            }
            return try await storage.compareAndCommit(edits) { if $0 == step { throw Interrupted() } }
          })
        let checkpoint = try #require(prepared)
        var document = recovery.document
        var scopes = try #require(document["scopes"]?.object)
        scopes[fixture.scope] = state.json
        document["scopes"] = .object(scopes)
        await #expect(throws: NativeSyncCheckpoint.Failure.refusedCheckpoint) {
          try await checkpoint.save(document: document, pruning: recovery.journal)
        }
        let rawMetadata = try Data(contentsOf: directory.appending(path: "sync.json"))
        let rawState = try Data(contentsOf: directory.appending(path: LegacySyncRecovery.stateName))
        let originalMetadata = try #require(files["sync.json"])
        let originalState = try #require(files[LegacySyncRecovery.stateName])
        let metadataUnchanged = rawMetadata == Data(originalMetadata.utf8)
        let stateUnchanged = rawState == Data(originalState.utf8)
        #expect(metadataUnchanged == (step != .metadataWritten))
        #expect(stateUnchanged == (step == .prepared || step == .stateStaged))
        let reopened = try NativeSyncCheckpointStorage(directory: directory, keys: keys)
        let staging = directory.appending(path: "sync-checkpoint-state.nns")
        if step == .stateStaged {
          try await reopened.recover()
          #expect(!FileManager.default.fileExists(atPath: staging.path))
          #expect(try Data(contentsOf: directory.appending(path: "sync.json")) == rawMetadata)
          #expect(try Data(contentsOf: directory.appending(path: LegacySyncRecovery.stateName)) == rawState)
          let retry = try #require(try NativeSyncCheckpoint(
            recovery: recovery, keys: keys, metadata: metadata, state: snapshot, storage: reopened, enabled: true))
          try await retry.save(document: document)
        } else {
          await #expect(throws: NativeSyncCheckpointStorage.Failure.pendingRecovery) {
            try await reopened.read("sync.json")
          }
        }
        if !legacy && step == .prepared {
          let original = try Data(contentsOf: staging)
          try Data("damaged stage".utf8).write(to: staging)
          await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) { try await reopened.recover() }
          #expect(try Data(contentsOf: directory.appending(path: LegacySyncRecovery.stateName)) == rawState)
          try original.write(to: staging)
        }
        if step == .stateWritten {
          let path = directory.appending(path: "sync.json")
          let other = Data("{}".utf8)
          try other.write(to: path)
          await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) { try await reopened.recover() }
          let retained = try Data(contentsOf: path) == other
          #expect(retained)
          try Data(try #require(files["sync.json"]).utf8).write(to: path)
        }
        try await reopened.recover()
        try await reopened.recover()
        for name in ["sync.json", LegacySyncRecovery.stateName] {
          files[name] = try String(contentsOf: directory.appending(path: name), encoding: .utf8)
        }
        let journalHeld = try LocalDocuments.JournalFiles(directory: directory).read(fixture.batchName) != nil
        #expect(journalHeld)
        try checkRestart(files, fixture: fixture)
        #expect(await folder.writeCount == 1)
        if step == .metadataWritten {
          let text = try #require(files["sync.json"])
          let resumed = try recover(["metadata": .string(BookmarkString.encode(text))], files: files, fixture: fixture)
          let currentMetadata = try await reopened.read("sync.json")
          let currentState = try await reopened.read(LegacySyncRecovery.stateName)
          let unanchored = try #require(try NativeSyncCheckpoint(
            recovery: resumed, keys: keys, metadata: currentMetadata, state: currentState,
            storage: reopened, enabled: true))
          await #expect(throws: NativeSyncCheckpoint.Failure.refusedPrune) {
            try await unanchored.save(document: resumed.document, pruning: recovery.journal)
          }
          let retained = try await reopened.read(fixture.batchName) != .missing
          #expect(retained)
          let anchored = try NativeSyncCheckpointStorage(directory: directory, keys: keys, pruningIsAnchored: { true })
          let anchoredMetadata = try await anchored.read("sync.json")
          let anchoredState = try await anchored.read(LegacySyncRecovery.stateName)
          for name in ["sync.json", LegacySyncRecovery.stateName] {
            files[name] = try String(contentsOf: directory.appending(path: name), encoding: .utf8)
          }
          let checkpointText = try #require(files["sync.json"])
          let refreshed = try recover(["metadata": .string(BookmarkString.encode(checkpointText))], files: files, fixture: fixture)
          let next = try #require(try NativeSyncCheckpoint(
            recovery: refreshed, keys: keys, metadata: anchoredMetadata, state: anchoredState,
            storage: anchored, enabled: true))
          try await next.save(document: refreshed.document, pruning: recovery.journal)
          let pruned = try await anchored.read(fixture.batchName) == .missing
          #expect(pruned)
        }
      }
    }
  }

  @Test(arguments: [false, true])
  func segmentedCheckpointRecoversAtEveryDurableBoundary(sealed: Bool) async throws {
    struct Interrupted: Error {}
    let name = LegacySyncRecovery.stateName
    for step in NativeSyncCheckpointStorage.Step.allCases {
      let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: directory) }
      let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys)
      let metadata: JSONValue = ["v": 1, "enabled": true, "deviceId": "local"]
      let replica = ScopeState()
      replica.joined = true
      replica.base["h:older"] = "old"
      replica.base["h:earlier"] = "earlier"
      replica.seen["peer"] = 1
      let priorBody = JSONValue.object(["app": replica.json]).bookmarkText()
      let prior = if sealed {
        try LocalDocuments.seal(priorBody, .state, keys: keys)
      } else {
        try keys.seal(Data(priorBody.utf8), scopeTag: "local", fileId: "state")
      }
      let beforeState = prior.base64EncodedString()
      try Data(beforeState.utf8).write(to: directory.appendingPathComponent(name))
      let beforeMetadata = metadata.bookmarkText()
      try Data(beforeMetadata.utf8).write(to: directory.appendingPathComponent("sync.json"))

      let first = try await storage.admitLive(sealedPasswords: sealed, now: 1)
      try await first.checkpoint.save(document: first.recovery.document)
      let current = try await storage.admitLive(sealedPasswords: sealed, now: 2)
      let currentMetadata = try await storage.read("sync.json")
      let currentState = try await storage.read(name)
      let ciphertext = try #require(currentState.contentsForTest)
      let manifest = try #require(NativeSyncCheckpointParts.Manifest.open(Data(ciphertext.utf8), keys: keys, stateName: name))
      let oldSnapshot = try #require(current.recovery.stateRead.value?.object)
      #expect(oldSnapshot["app"]?["base"]?.object?.keys == ["h:older", "h:earlier"])
      replica.base["h:older"] = "new"
      var next = oldSnapshot
      next["app"] = replica.json
      next["~n"] = 2
      var nextMetadata = current.recovery.document
      nextMetadata["scopes"] = nil
      nextMetadata["lastSyncedAt"] = 2
      let parts = try NativeSyncCheckpointParts.prepare(next, previous: oldSnapshot, manifest: manifest,
        sealedPasswords: sealed, keys: keys, stateName: name)
      let afterMetadata = JSONValue.object(LegacySyncMetadata.diskDocument(nextMetadata)).bookmarkText()
      let edits = [
        NativeSyncCheckpoint.Edit(name: "sync.json", expected: currentMetadata, contents: afterMetadata),
        NativeSyncCheckpoint.Edit(name: name, expected: currentState, contents: try parts.manifest.seal(keys: keys, stateName: name)),
      ]
      let marker = directory.appendingPathComponent("sync-checkpoint.nns")
      let missingID = try #require(parts.parts.keys.first)
      let missing = directory.appendingPathComponent(NativeSyncCheckpointParts.name(missingID, stateName: name))
      if step == .stateStaged {
        let retainedID = try #require(parts.manifest.ids.intersection(manifest.ids).first)
        let retained = directory.appendingPathComponent(NativeSyncCheckpointParts.name(retainedID.text, stateName: name))
        let retainedBytes = try Data(contentsOf: retained)
        try FileManager.default.removeItem(at: retained)
        try FileManager.default.createSymbolicLink(at: retained, withDestinationURL: directory.appendingPathComponent(name))
        #expect(await storage.takeoverVerdict(now: 2) == .indeterminate)
        #expect(!(await storage.repairable(sealedPasswords: sealed, now: 2)))
        try FileManager.default.removeItem(at: retained)
        await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
          try await storage.compareAndCommit(edits, parts: parts)
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        try retainedBytes.write(to: retained)
        try await storage.recover()

        let live = Mutex(true)
        let interrupted = try NativeSyncCheckpointStorage(directory: directory, keys: keys,
          admitted: { live.withLock { $0 } }, boundary: { event in
            if event == "checkpointPartReused" || NativeSyncCheckpointParts.isPart(event, stateName: name) {
              live.withLock { $0 = false }
            }
          })
        await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
          try await interrupted.compareAndCommit(edits, parts: parts)
        }
        #expect(FileManager.default.fileExists(atPath: missing.path))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(try await storage.read(name) == currentState)
        try await storage.recover()
        #expect(FileManager.default.fileExists(atPath: missing.path))
      }
      await #expect(throws: Interrupted.self) {
        try await storage.compareAndCommit(edits, parts: parts) { if $0 == step { throw Interrupted() } }
      }

      if step == .prepared {
        #expect(try !NativeSyncCheckpointStorage.savePreferences(directory: directory,
          expected: currentMetadata.contentsForTest, contents: afterMetadata, admitted: { true }))
        try Data("corrupt new part".utf8).write(to: missing)
        try await storage.recover()
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        #expect(try await storage.read(name) == currentState)
        #expect(try await storage.read("sync.json") == currentMetadata)
        let recovered = try await storage.admitLive(sealedPasswords: sealed, now: 3)
        #expect(recovered.recovery.stateRead.value?.object == oldSnapshot)
        #expect(try NativeSyncCheckpointStorage.savePreferences(directory: directory,
          expected: currentMetadata.contentsForTest, contents: afterMetadata, admitted: { true }))
        #expect(try await storage.read("sync.json") == .contents(afterMetadata))
        #expect(try await storage.admitLive(sealedPasswords: sealed, now: 3).recovery.recordsKnown)
        continue
      }
      let partBytes = try Data(contentsOf: missing)
      if step != .stateStaged {
        let oldMarker = try keys.open(Data(contentsOf: marker), scopeTag: "local", fileId: "sync-checkpoint.nns")
        let plist = try #require(PropertyListSerialization.propertyList(from: oldMarker, format: nil) as? [String: Any])
        #expect(plist["state"] == nil)
        try Data("corrupt part".utf8).write(to: missing)
        await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) { try await storage.recover() }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        try partBytes.write(to: missing)
      }
      try await storage.recover()
      let resumed = try await storage.admitLive(sealedPasswords: sealed, now: 3)
      #expect(resumed.recovery.stateRead.value?.object == (step == .stateStaged ? oldSnapshot : next))
      if step == .stateStaged {
        #expect(FileManager.default.fileExists(atPath: missing.path))
      } else {
        let unused = try #require(manifest.ids.subtracting(parts.manifest.ids).first)
        let url = directory.appendingPathComponent(NativeSyncCheckpointParts.name(unused.text, stateName: name))
        #expect(!FileManager.default.fileExists(atPath: url.path))
      }
      #expect(!FileManager.default.fileExists(atPath: marker.path))
      let raw = try #require(try await storage.read("sync.json").contentsForTest)
      #expect(try JSONValue.parseBookmark(raw, strictSyntax: true)["v"] == 3)
    }
  }

  @Test(arguments: [false, true])
  func replicaSealsAfterPhraseRecoveryOrPreparedCheckpointReplay(interrupted: Bool) async throws {
    struct Interrupted: Error {}
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let name = LegacySyncRecovery.stateName
    let metadata: JSONValue = ["v": 1, "enabled": true, "deviceId": "local", "folder": "/fixture"]
    let replica = ScopeState()
    replica.joined = true
    let body = JSONValue.object(["app": replica.json]).bookmarkText()
    let prior = try keys.seal(Data(body.utf8), scopeTag: "local", fileId: "state").base64EncodedString()
    try Data(prior.utf8).write(to: directory.appendingPathComponent(name))
    try Data(metadata.bookmarkText().utf8).write(to: directory.appendingPathComponent("sync.json"))
    let writer = try NativeSyncCheckpointStorage(directory: directory, keys: keys)
    let unsealed = try await writer.admitLive(sealedPasswords: false, now: 1)
    try await unsealed.checkpoint.save(document: unsealed.recovery.document)
    #expect(!(await writer.checkpointUsesSealedPasswords()))

    let upgrade = try await writer.admitLive(sealedPasswords: true, now: 2)
    if interrupted {
      let state = try await writer.read(name)
      let meta = try await writer.read("sync.json")
      let snapshot = try #require(upgrade.recovery.stateRead.value?.object)
      let parts = try NativeSyncCheckpointParts.prepare(snapshot, previous: [:], manifest: nil,
        sealedPasswords: true, keys: keys, stateName: name)
      let edits = [
        NativeSyncCheckpoint.Edit(name: "sync.json", expected: meta, contents: try #require(meta.contentsForTest)),
        NativeSyncCheckpoint.Edit(name: name, expected: state, contents: try parts.manifest.seal(keys: keys, stateName: name)),
      ]
      await #expect(throws: Interrupted.self) {
        try await writer.compareAndCommit(edits, parts: parts) { if $0 == .prepared { throw Interrupted() } }
      }
      #expect(!(await writer.checkpointUsesSealedPasswords()))
    } else {
      try await upgrade.checkpoint.save(document: upgrade.recovery.document)
      #expect(await writer.checkpointUsesSealedPasswords())
    }

    let sealing = SealedPasswords()
    #expect(!sealing.latched)
    let entropy = Data(repeating: 42, count: 32)
    let recovered = try RecoveryPhrase.entropy(from: RecoveryPhrase.words(for: entropy).joined(separator: " "))
    let storage = try NativeSyncCheckpointStorage(directory: directory, entropy: interrupted ? entropy : recovered)
    try await storage.recoverReplicaSealing(latched: sealing.latched, latch: { sealing.latch() })
    let cycle = try await storage.admitLive(sealedPasswords: sealing.latched, now: 3)
    #expect(sealing.latched)
    #expect(cycle.recovery.sealedPasswords)
    #expect(cycle.recovery.recordsKnown)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("sync-checkpoint.nns").path))
  }

  @Test func replicaRepairsDamagedManifestAfterPhraseRecovery() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    let metadata = JSONValue.object(["v": 3, "checkpointFormat": 1, "enabled": true, "deviceId": "local"]).text()
    let name = LegacySyncRecovery.stateName
    try files.insert(Data(metadata.utf8), at: "sync.json")
    try files.insert(Data([0xFF]), at: name)

    let entropy = Data(repeating: 42, count: 32)
    let phrase = RecoveryPhrase.words(for: entropy).joined(separator: " ")
    let storage = try NativeSyncCheckpointStorage(directory: directory, entropy: RecoveryPhrase.entropy(from: phrase))
    let sealing = SealedPasswords()
    try await storage.recoverReplicaSealing(latched: sealing.latched, latch: { sealing.latch() })
    #expect(sealing.latched)

    await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
      try await storage.admitLive(sealedPasswords: sealing.latched, now: 1, repairing: false)
    }
    await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
      try await storage.admitReplica(sealedPasswords: false, now: 1, repairing: false, expectedMetadata: metadata)
    }
    await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
      try await storage.admitReplica(sealedPasswords: sealing.latched, now: 1, repairing: false, expectedMetadata: "")
    }
    let cycle = try await storage.admitReplica(
      sealedPasswords: sealing.latched, now: 1, repairing: false, expectedMetadata: metadata)
    #expect(cycle.recovery.repairing)
    try await cycle.checkpoint.save(document: cycle.recovery.document)
    let repaired = try #require(NativeSyncCheckpointParts.Manifest.open(
      try files.readCurrent(name), keys: keys, stateName: name))
    #expect(repaired.sealedPasswords)
  }

  @Test(arguments: [false, true])
  func unreadableSealedManifestRefusesUnsealedRepair(invalidUTF8: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    let metadata = Data(JSONValue.object(["v": 3, "checkpointFormat": 1, "enabled": true, "deviceId": "local"]).text().utf8)
    let name = LegacySyncRecovery.stateName
    let manifest = NativeSyncCheckpointParts.Manifest(header: [:], scopes: [:], sealedPasswords: true)
    try files.insert(metadata, at: "sync.json")
    try files.insert(Data(try manifest.seal(keys: keys, stateName: name).utf8), at: name)
    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys)
    #expect(await storage.checkpointUsesSealedPasswords())

    let damaged = invalidUTF8 ? Data([0xFF]) : Data("unreadable".utf8)
    try files.replace(damaged, at: name)
    #expect(await storage.checkpointUsesSealedPasswords())
    #expect(await storage.takeoverVerdict(now: 1) == .damaged)
    #expect(!(await storage.repairable(sealedPasswords: false, now: 1)))
    await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
      try await storage.admitLive(sealedPasswords: false, now: 1, repairing: true)
    }
    #expect(try files.readCurrent(name) == damaged)
    #expect(try files.readCurrent("sync.json") == metadata)

    #expect(await storage.repairable(sealedPasswords: true, now: 1))
    if invalidUTF8 {
      let stale = try await storage.admitLive(sealedPasswords: true, now: 1, repairing: true)
      let replacement = Data([0xFE])
      try files.replace(replacement, at: name)
      await #expect(throws: NativeSyncCheckpoint.Failure.refusedCheckpoint) {
        try await stale.checkpoint.save(document: stale.recovery.document)
      }
      #expect(try files.readCurrent(name) == replacement)
    }
    let repaired = try await storage.admitLive(sealedPasswords: true, now: 1, repairing: true)
    #expect(repaired.recovery.sealedPasswords)
    try await repaired.checkpoint.save(document: repaired.recovery.document)
    let saved = try #require(NativeSyncCheckpointParts.Manifest.open(
      try files.readCurrent(name), keys: keys, stateName: name))
    #expect(saved.sealedPasswords)
  }

  @Test func obsoleteDeltasRequireAnAnchoredCheckpointAndLeaveRecentEvidence() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let device = "local"
    let epoch = "abcd"
    let metadata: JSONValue = ["v": 1, "enabled": true, "deviceId": .string(device)]
    let snapshot: JSONValue = ["app": ScopeState().json, "~n": 4, "~device": .string(device), "~epoch": .string(epoch)]
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    try files.insert(Data(metadata.bookmarkText().utf8), at: "sync.json")
    let state = try keys.seal(Data(snapshot.bookmarkText().utf8), scopeTag: "local", fileId: "state")
    try files.insert(Data(state.base64EncodedString().utf8), at: LegacySyncRecovery.stateName)
    let old = "sync-state-d-local-2-abcd-1.nns"
    let recent = "sync-state-d-local-3-abcd-1.nns"
    let other = "sync-state-d-other-2-abcd-1.nns"
    let names = [old, recent, other]
    for name in names {
      let id = try #require(LegacySyncDeltaName.parse(name))
      let bytes = try keys.seal(Data("{}".utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: id.part))
      try Data(bytes.base64EncodedString().utf8).write(to: directory.appending(path: name))
    }
    let anchor = Mutex(false)
    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys, pruningIsAnchored: { anchor.withLock { $0 } })
    let live = try await storage.admitLive(sealedPasswords: false, now: 1)
    let checkpoint = try await live.checkpoint.save(document: live.recovery.document)
    #expect(checkpoint.number == 5)
    await #expect(throws: NativeSyncCheckpointStorage.Failure.refused) {
      try await storage.removeObsoleteDeltas(recovery: live.recovery, checkpoint: checkpoint)
    }
    #expect(try files.readEvidence(old) != nil)
    anchor.withLock { $0 = true }
    try await storage.removeObsoleteDeltas(recovery: live.recovery, checkpoint: checkpoint)
    #expect(try files.readEvidence(old) == nil)
    #expect(try files.readEvidence(recent) != nil)
    #expect(try files.readEvidence(other) != nil)
  }

  private func writeNightlyCheckpoint(
    _ edits: [NativeSyncCheckpoint.Edit], interruptedAt step: NativeSyncCheckpointStorage.Step, directory: URL
  ) throws {
    func replacement(_ name: String) throws -> [String: Any] {
      let edit = try #require(edits.first { $0.name == name })
      let after = try #require(edit.contents)
      var fields: [String: Any] = ["name": name, "after": Data(after.utf8)]
      if case .contents(let before) = edit.expected {
        fields["before"] = Data(SHA256.hash(data: Data(before.utf8)))
      }
      return fields
    }
    let state = try replacement(LegacySyncRecovery.stateName)
    let metadata = try replacement("sync.json")
    let payload = try PropertyListSerialization.data(fromPropertyList: ["state": state, "metadata": metadata], format: .binary, options: 0)
    let marker = "sync-checkpoint.nns"
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    try files.insert(keys.seal(payload, scopeTag: "local", fileId: marker), at: marker)
    if step == .stateWritten || step == .metadataWritten {
      try files.replace(try #require(state["after"] as? Data), at: LegacySyncRecovery.stateName)
    }
    if step == .metadataWritten {
      try files.replace(try #require(metadata["after"] as? Data), at: "sync.json")
    }
  }

  private func checkRestart(_ files: [String: String], fixture: JournalFixture) throws {
    let meta = try #require(files["sync.json"])
    let boot: JSONValue = ["metadata": .string(BookmarkString.encode(meta))]
    let after = try recover(boot, files: files, fixture: fixture)
    let recorded = try recover(fixture.after, files: documents(fixture.after, sealed: fixture.sealed), fixture: fixture)
    #expect(after.recordsKnown)
    let actual = ScopeState(json: try #require(after.document["scopes"]?[fixture.scope]))
    let expected = ScopeState(json: try #require(recorded.document["scopes"]?[fixture.scope]))
    #expect(writtenSeq(actual) == writtenSeq(expected))
    #expect(actual.journal == nil)
    for op in fixture.batch.ops {
      let matchesRecording = actual.records[op.k] == expected.records[op.k]
      #expect(matchesRecording)
    }
  }

  @Test func journalAndFolderConflictsPreserveEvidenceAndKeepTheCursor() async throws {
    let fixture = try #require(try fixtures().first)
    var files = try documents(fixture.before, sealed: fixture.sealed)
    files[fixture.batchName] = try seal(fixture.staged, sealed: fixture.sealed)
    let disk = JournalDisk(files)
    let recovery = try recover(fixture.before, files: files, fixture: fixture)
    let scope = try #require(recovery.document["scopes"]?[fixture.scope])
    let transport = JournalFolder()
    let state = ScopeState(json: scope)
    let cursor = writtenSeq(state)
    var options = ScopeOptions()
    try makeJournal(recovery, disk).configure(&options)
    await disk.replace(fixture.batchName, with: "invalid ciphertext")
    await #expect(throws: NativeSyncJournal.Failure.conflictingBatch) {
      try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time, options)
    }
    #expect(await disk.read(fixture.batchName) == .contents("invalid ciphertext"))
    #expect(await transport.writeCount == 0)
    #expect(writtenSeq(state) == cursor)

    await disk.replace(fixture.batchName, with: files[fixture.batchName])
    await transport.reportPending()
    await #expect(throws: NativeSyncJournal.Failure.inconclusiveListing) {
      try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time, options)
    }
    #expect(await transport.writeCount == 0)
    #expect(writtenSeq(state) == cursor)
    var conflicting = fixture.batch
    conflicting.ops = []
    await transport.replaceListing(conflicting.json.bookmarkText())
    await #expect(throws: NativeSyncJournal.Failure.conflictingBatch) {
      try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time, options)
    }
    #expect(await transport.writeCount == 0)
    #expect(writtenSeq(state) == cursor)
  }

  @Test func aCoveringSnapshotSettlesARecoveredBatchAndRemainsAvailableToPull() async throws {
    let fixture = try #require(try fixtures().first)
    var files = try documents(fixture.before, sealed: fixture.sealed)
    files[fixture.batchName] = try seal(fixture.staged, sealed: fixture.sealed)
    let disk = JournalDisk(files)
    let recovery = try recover(fixture.before, files: files, fixture: fixture)
    let state = ScopeState(json: try #require(recovery.document["scopes"]?[fixture.scope]))
    var options = ScopeOptions()
    try makeJournal(recovery, disk).configure(&options)
    let transport = JournalFolder()
    let snapshot = SnapshotFile(
      device: "peer", at: fixture.time, vv: [fixture.batch.device: fixture.batch.seq], seen: [:], records: [:])
    await transport.replaceListing(snapshot.json.bookmarkText())

    try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time, options)
    #expect(writtenSeq(state) == fixture.batch.seq)
    #expect(await transport.writeCount == 0)
    #expect(state.files["existing"] == nil)
    _ = try await pull(state, transport, fixture.scope, Clock(device: fixture.batch.device, now: { fixture.time }), fixture.time, options)
    #expect(state.files["existing"]?.k == .snapshot)
  }

  @Test func aRecoveredBatchRetriesPastExpiredDamage() async throws {
    let fixture = try #require(try fixtures().first)
    var files = try documents(fixture.before, sealed: fixture.sealed)
    files[fixture.batchName] = try seal(fixture.staged, sealed: fixture.sealed)
    let disk = JournalDisk(files)
    let recovery = try recover(fixture.before, files: files, fixture: fixture)
    let state = ScopeState(json: try #require(recovery.document["scopes"]?[fixture.scope]))
    var options = ScopeOptions()
    try makeJournal(recovery, disk).configure(&options)
    let transport = JournalFolder()
    await transport.replaceListing("not json")
    await transport.reportDamage(age: options.damagedGiveUp + 1)

    await #expect(throws: NativeSyncJournal.Failure.inconclusiveListing) {
      try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time, options)
    }
    #expect(await transport.writeCount == 0)
    try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time + options.damagedGiveUp + 1, options)
    #expect(writtenSeq(state) == fixture.batch.seq)
    #expect(await transport.writeCount == 1)
  }

  @Test func anUnrepresentableWireKeyIsRecordedOnceAcrossCheckpoints() async throws {
    let fixture = try #require(try fixtures().first)
    let disk = JournalDisk(try documents(fixture.before, sealed: fixture.sealed))
    let recovery = try recover(fixture.before, files: await disk.files, fixture: fixture)
    var options = ScopeOptions()
    try makeJournal(recovery, disk).configure(&options)
    let folder = JournalFolder()
    let key = "dev:" + BookmarkString.encode(units: [0xD800])
    let profile = "prof:" + BookmarkString.encode(units: [0xD800])
    let unclaimed = "future:" + BookmarkString.encode(units: [0xD800])
    let device = LegacyNamesAdapter(NativeStringAdapter(DeviceAdapter(deviceId: fixture.batch.device, name: { "" }, retired: true)))
    let profiles = ProfilesAdapter(store: Store(), links: { [:] })
    let state = ScopeState()
    state.records[key] = SyncRecord(h: "1", v: ["n": "fixture"], o: Origin("peer", 1))
    state.records[profile] = SyncRecord(h: "1", v: ["n": "profile fixture"], o: Origin("peer", 1))
    state.records[unclaimed] = SyncRecord(h: "1", v: true, o: Origin("peer", 1))
    state.unapplied = [key, profile, unclaimed]
    for _ in 0..<2 {
      let restored = ScopeState(json: try JSONValue.parseBookmark(state.json.bookmarkText(), strictSyntax: true))
      _ = try await syncScope(scope: fixture.scope, state: restored, transport: folder, adapters: [device, profiles],
        clock: Clock(device: fixture.batch.device, now: { fixture.time }), device: fixture.batch.device,
        now: { fixture.time }, options: options)
      #expect(restored.unapplied.map(JSKey.init) == [JSKey(unclaimed)])
      #expect(restored.unknown["wireRefusals"] == JSONValue([key, profile]))
      state.unapplied = restored.unapplied + [key, profile]
      state.unknown = restored.unknown
    }
  }

  @Test(arguments: [false, true])
  func nativeBookmarkApplyPreservesLoneSurrogateKey(_ previouslyRefused: Bool) async throws {
    let fixture = try #require(try fixtures().first)
    let disk = JournalDisk(try documents(fixture.before, sealed: fixture.sealed))
    let recovery = try recover(fixture.before, files: await disk.files, fixture: fixture)
    var options = ScopeOptions()
    try makeJournal(recovery, disk).configure(&options)
    let folder = JournalFolder()
    let key = "bm:" + BookmarkString.encode(units: [0xD800])
    let replacement = "bm:" + BookmarkString.encode("\u{FFFD}")
    let state = ScopeState()
    let bookmark: JSONValue = ["k": "u", "p": "bar", "t": "surrogate", "u": "https://fixture.invalid"]
    state.records[replacement] = SyncRecord(h: "1", v: ["k": "u", "p": "bar", "t": "replacement", "u": "https://fixture.invalid"], o: Origin("peer", 1))
    state.vv["peer"] = 1
    if previouslyRefused {
      state.vv["peer"] = 2
      state.records[key] = SyncRecord(h: "2", v: bookmark, o: Origin("peer", 2))
      state.unknown["wireRefusals"] = JSONValue([key])
    } else {
      let batch = LogFile(device: "peer", seq: 2, at: fixture.time, ops: [Op(k: key, h: "2", v: bookmark)])
      await folder.replaceListing(batch.json.bookmarkText())
    }
    let host = WireBookmarkHost()
    let adapter = LegacyNamesAdapter(try HostedBookmarksAdapter(host: host, profile: "default", device: fixture.batch.device))
    _ = try await syncScope(scope: fixture.scope, state: state, transport: folder, adapters: [adapter],
      clock: Clock(device: fixture.batch.device, now: { fixture.time }), device: fixture.batch.device,
      now: { fixture.time }, options: options)

    let nodes = try #require(host.document["nodes"]?.object)
    let surrogateID = bookmarkUuidFor(key.jsSlice(3), wireEncoded: true)
    let replacementID = bookmarkUuidFor(replacement.jsSlice(3), wireEncoded: true)
    #expect(nodes[surrogateID]?["title"] == "surrogate")
    #expect(nodes[replacementID]?["title"] == "replacement")
    #expect(nodes[surrogateID]?["syncKey"]?.string.map(JSKey.init) == JSKey(key.jsSlice(3)))
    #expect(state.base[key] != nil)
    #expect(state.unapplied.isEmpty)
    #expect(state.unknown["wireRefusals"] == nil)
  }

  @Test func coveringSnapshotPrunesOnlyWireRefusalsForMissingRecords() async throws {
    let fixture = try #require(try fixtures().first)
    let disk = JournalDisk(try documents(fixture.before, sealed: fixture.sealed))
    let recovery = try recover(fixture.before, files: await disk.files, fixture: fixture)
    var options = ScopeOptions()
    try makeJournal(recovery, disk).configure(&options)
    let folder = JournalFolder()
    let gone = "dev:" + BookmarkString.encode(units: [0xD800])
    let kept = "dev:" + BookmarkString.encode(units: [0xD801])
    let peer = Origin("peer", 1)
    let record = SyncRecord(h: "1", v: ["n": "fixture"], o: peer)
    let state = ScopeState()
    state.records[gone] = record
    state.records[kept] = record
    state.unknown["wireRefusals"] = JSONValue([gone, kept])
    let snapshot = SnapshotFile(device: "peer", at: fixture.time, vv: ["peer": 1], seen: [:], records: [kept: record])
    await folder.replaceListing(snapshot.json.bookmarkText())
    let adapter = NativeStringAdapter(DeviceAdapter(deviceId: fixture.batch.device, name: { "" }, retired: true))
    _ = try await syncScope(scope: fixture.scope, state: state, transport: folder, adapters: [adapter],
      clock: Clock(device: fixture.batch.device, now: { fixture.time }), device: fixture.batch.device,
      now: { fixture.time }, options: options)

    #expect(!state.records.contains(gone))
    #expect(state.unknown["wireRefusals"] == JSONValue([kept]))
    #expect(state.unapplied.isEmpty)
  }

  @Test func aFreshBatchPublishesWithoutAnExtraFolderDownload() async throws {
    let fixture = try #require(try fixtures().first)
    let files = try documents(fixture.before, sealed: fixture.sealed)
    let recovery = try recover(fixture.before, files: files, fixture: fixture)
    let state = ScopeState(json: try #require(recovery.document["scopes"]?[fixture.scope]))
    state.outbox = fixture.batch.ops
    var options = ScopeOptions()
    try makeJournal(recovery, JournalDisk(files)).configure(&options)
    let transport = JournalFolder()

    try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time, options)
    #expect(await transport.readCount == 0)
    #expect(await transport.writeCount == 1)
  }

  @Test func incompletePullCannotDiscardKnownFiles() async throws {
    let fixture = try #require(try fixtures().first)
    let files = try documents(fixture.before, sealed: fixture.sealed)
    let recovery = try recover(fixture.before, files: files, fixture: fixture)
    let state = ScopeState(json: try #require(recovery.document["scopes"]?[fixture.scope]))
    var options = ScopeOptions()
    try makeJournal(recovery, JournalDisk(files)).configure(&options)
    let before = state.json
    let folder = JournalFolder()
    await folder.omitPayload()
    let clock = Clock(device: fixture.batch.device, now: { fixture.time })
    await #expect(throws: NativeSyncJournal.Failure.inconclusiveListing) {
      _ = try await pull(state, folder, fixture.scope, clock, fixture.time, options)
    }
    let unchanged = state.json == before
    #expect(unchanged)
  }

  @Test func pairedJournalUsesTheAdmittedTransactionNamespace() async throws {
    let fixture = try #require(try fixtures().first)
    let cases = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Cases/legacySync.json")
    let recording = try JSONValue.parseBookmark(String(contentsOf: cases, encoding: .utf8), strictSyntax: true)
    let document = try #require(recording["cases"]?.array?.compactMap { $0["loaded"]?["document"]?.object }.first {
      $0["v"] == 2 && $0["bootstrap"]?["phase"] == "ready"
    })
    let recovery = try LegacySyncRecovery.load(document: document, deltas: [], batches: [], sealedPasswords: true, now: fixture.time) {
      name, _, _ in name == LegacySyncRecovery.stateName ? .opened(["app": ScopeState().json]) : .missing
    }
    let disk = JournalDisk([:])
    let journal = try makeJournal(recovery, disk)
    try await journal.persist(scope: fixture.scope, batches: [fixture.batch])
    let transaction = try nativeText(document["joinTransaction"])
    let actualNames = await disk.files.keys.sorted()
    #expect(actualNames == ["sync-pairing-\(transaction)-\(fixture.batchName)"])

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let metadata = JSONValue.object(document).bookmarkText()
    try Data(metadata.utf8).write(to: directory.appending(path: "sync.json"))
    let stateName = "sync-pairing-\(transaction)-\(LegacySyncRecovery.stateName)"
    let state = try LocalDocuments.seal(JSONValue.object(["app": ScopeState().json]).bookmarkText(), .state, keys: keys)
    try Data(state.base64EncodedString().utf8).write(to: directory.appending(path: stateName))
    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys)
    let prior = try await storage.read(stateName)
    let checkpoint = try #require(try NativeSyncCheckpoint(
      recovery: recovery, keys: keys, metadata: .contents(metadata), state: prior, storage: storage, enabled: true))
    var legacy = recovery.document
    legacy["checkpointFormat"] = 1
    try await checkpoint.save(document: legacy)
    let legacyMetadata = try #require(try await storage.read("sync.json").contentsForTest)
    #expect(try JSONValue.parseBookmark(legacyMetadata, strictSyntax: true)["v"] == 2)
    #expect(try JSONValue.parseBookmark(legacyMetadata, strictSyntax: true)["checkpointFormat"] == nil)
    try Data(metadata.utf8).write(to: directory.appending(path: "sync.json"))
    let pairedWritten = try await storage.read(stateName) != prior
    let unpairedMissing = try await storage.read(LegacySyncRecovery.stateName) == .missing
    #expect(pairedWritten)
    #expect(unpairedMissing)
    let paired = try await storage.admitLive(sealedPasswords: true, now: fixture.time)
    try await paired.checkpoint.save(document: paired.recovery.document)
    let raw = try #require(try await storage.read("sync.json").contentsForTest)
    #expect(try JSONValue.parseBookmark(raw, strictSyntax: true)["v"] == 4)
    let reloaded = try await storage.admitLive(sealedPasswords: true, now: fixture.time)
    #expect(reloaded.recovery.recordsKnown)
    #expect(reloaded.recovery.document["joinTransaction"] == document["joinTransaction"])
    let listing = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(listing.contains { NativeSyncCheckpointParts.isPart($0, stateName: stateName) })
    #expect(!listing.contains { NativeSyncCheckpointParts.isPart($0, stateName: LegacySyncRecovery.stateName) })
    let nextTransaction = String(repeating: transaction.first == "a" ? "b" : "a", count: 64)
    let nextMetadata = metadata.replacingOccurrences(of: transaction, with: nextTransaction)
    let nextName = "sync-pairing-\(nextTransaction)-\(LegacySyncRecovery.stateName)"
    try Data(nextMetadata.utf8).write(to: directory.appending(path: "sync.json"))
    try Data(state.base64EncodedString().utf8).write(to: directory.appending(path: nextName))
    let next = try await storage.admitLive(sealedPasswords: true, now: fixture.time)
    try await next.checkpoint.save(document: next.recovery.document)
    let after = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(after.contains { NativeSyncCheckpointParts.isPart($0, stateName: stateName) })
    #expect(after.contains { NativeSyncCheckpointParts.isPart($0, stateName: nextName) })
  }

  @Test func stoppedPairingClearsOnlyItsOwnCheckpoint() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let transaction = String(repeating: "a", count: 64)
    let installation: JSONValue = ["transaction": .string(transaction), "cid": .string(String(repeating: "b", count: 32)),
      "folder": "/fixture", "folderIdentity": "fixture", "deviceId": "local", "account": "local", "priorState": "fixture",
      "generation": 1, "stopGeneration": 0, "phase": "key-saved", "route": "settings"]
    let stopped: JSONValue = ["v": 2, "enabled": false, "joining": false, "deviceId": "local", "folder": "/fixture",
      "joinTransaction": .string(transaction), "installation": installation, "stopGeneration": 1,
      "bootstrap": ["phase": "stopped", "transaction": .string(transaction), "generation": 1]]
    let text = stopped.bookmarkText()
    let state = "sync-pairing-\(transaction)-sync-state.nns"
    let otherState = "sync-pairing-\(String(repeating: "c", count: 64))-sync-state.nns"
    let id = String(repeating: "x", count: 26)
    let part = NativeSyncCheckpointParts.name(id, stateName: state)
    let unrelated = [otherState, NativeSyncCheckpointParts.name(id, stateName: otherState),
      NativeSyncCheckpointParts.name(id, stateName: LegacySyncRecovery.stateName)]
    for name in [state, part] + unrelated {
      try Data("synthetic checkpoint".utf8).write(to: directory.appending(path: name))
    }
    try Data(text.utf8).write(to: directory.appending(path: "sync.json"))
    #expect(try !NativeSyncCheckpointStorage.clearInactiveCheckpoint(directory: directory, expected: "{}", stopped: true, admitted: { true }))
    #expect(try NativeSyncCheckpointStorage.clearInactiveCheckpoint(directory: directory, expected: text, stopped: true, admitted: { true }))
    let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(Set(remaining) == Set(unrelated + ["sync.json"]))
  }

  @Test func startingAgainCanDiscardAStoppedCheckpointMarker() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appending(path: "sync-checkpoint.nns")
    let stage = directory.appending(path: "sync-checkpoint-state.nns")
    let metadata = directory.appending(path: "sync.json")
    let stopped = "{\"v\":1,\"enabled\":false}"
    let active = "{\"v\":1,\"enabled\":true,\"deviceId\":\"fixture\"}"
    for file in [marker, stage] { try Data("old checkpoint".utf8).write(to: file) }
    try Data(active.utf8).write(to: metadata)
    #expect(try !NativeSyncCheckpointStorage.clearInactiveCheckpoint(directory: directory, expected: active,
      stopped: true, discardRetiredMarker: true, admitted: { true }))
    try Data(stopped.utf8).write(to: metadata)
    #expect(try !NativeSyncCheckpointStorage.clearInactiveCheckpoint(directory: directory, expected: stopped,
      stopped: true, admitted: { true }))
    #expect(FileManager.default.fileExists(atPath: marker.path))
    #expect(try NativeSyncCheckpointStorage.clearInactiveCheckpoint(directory: directory, expected: stopped,
      stopped: true, discardRetiredMarker: true, admitted: { true }))
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    #expect(!FileManager.default.fileExists(atPath: stage.path))
  }

  @Test(arguments: [false, true], [false, true])
  func interruptedMigrationReusesAuthenticatedParts(sealed: Bool, corrupt: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let name = LegacySyncRecovery.stateName
    let metadata: JSONValue = ["v": 1, "enabled": true, "deviceId": "local"]
    let original = metadata.bookmarkText()
    try Data(original.utf8).write(to: directory.appending(path: "sync.json"))
    let replica = ScopeState()
    replica.records["fixture"] = SyncRecord(h: "000000001.0000.local", v: ["v": true], o: Origin("local", 1))
    let body = Data(JSONValue.object(["app": replica.json]).bookmarkText().utf8)
    let prior = try keys.seal(body, scopeTag: "local", fileId: "state").base64EncodedString()
    try Data(prior.utf8).write(to: directory.appending(path: name))
    let allowed = Mutex(true)
    let firstPart = Mutex<String?>(nil)
    let interrupted = try NativeSyncCheckpointStorage(directory: directory, keys: keys,
      admitted: { allowed.withLock { $0 } }, boundary: { event in
        if NativeSyncCheckpointParts.isPart(event, stateName: name) {
          firstPart.withLock { $0 = event }
          allowed.withLock { $0 = false }
        }
      })
    let first = try await interrupted.admitLive(sealedPasswords: sealed, now: 2)
    await #expect(throws: NativeSyncCheckpoint.Failure.refusedCheckpoint) {
      try await first.checkpoint.save(document: first.recovery.document)
    }
    let part = directory.appending(path: try #require(firstPart.withLock { $0 }))
    let ciphertext = try Data(contentsOf: part)
    let staged = corrupt ? Data("corrupt staged part".utf8) : ciphertext
    if corrupt { try staged.write(to: part) }
    let retry = try NativeSyncCheckpointStorage(directory: directory, keys: keys)
    let next = try await retry.admitLive(sealedPasswords: sealed, now: 3)
    #expect(try await retry.read(name) == .contents(prior))
    #expect(try Data(contentsOf: part) == staged)
    try await next.checkpoint.save(document: next.recovery.document)
    #expect((try Data(contentsOf: part) == staged) == !corrupt)
    #expect(try await retry.admitLive(sealedPasswords: sealed, now: 4).recovery.recordsKnown)
  }

  @Test func preferencesCannotChangeAnInstallation() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let before: JSONObject = ["v": 1, "enabled": true, "deviceId": "local", "folder": "/fixture"]
    let expected = JSONValue.object(before).bookmarkText()
    let url = directory.appending(path: "sync.json")
    let changes: [(String, JSONValue)] = [
      ("folder", "/wrong"), ("stopGeneration", 2), ("bootstrap", ["phase": "ready"]),
      ("installation", ["stopGeneration": 2]), ("setupAt", 2),
    ]
    for (field, value) in changes {
      try Data(expected.utf8).write(to: url)
      var after = before
      after[field] = value
      #expect(try !NativeSyncCheckpointStorage.savePreferences(directory: directory, expected: expected,
        contents: JSONValue.object(after).bookmarkText(), admitted: { true }))
    }
  }

  @Test func preferenceWriterWaitsForCheckpointCommit() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let before = "{\"v\":1,\"enabled\":true,\"deviceId\":\"local\"}"
    let after = "{\"v\":1,\"enabled\":true,\"deviceId\":\"local\",\"lastSyncedAt\":1}"
    let preference = "{\"v\":1,\"enabled\":true,\"deviceId\":\"local\",\"lastSyncedAt\":1,\"types\":{\"history\":false}}"
    try Data(before.utf8).write(to: directory.appending(path: "sync.json"))
    let writing = DispatchSemaphore(value: 0)
    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys)
    async let preferenceSaved: Bool = withCheckedThrowingContinuation { result in
      DispatchQueue.global(qos: .utility).async {
        guard writing.wait(timeout: .now() + 5) == .success else { return result.resume(returning: false) }
        result.resume(with: Result {
          try NativeSyncCheckpointStorage.savePreferences(directory: directory, expected: after, contents: preference, admitted: { true })
        })
      }
    }
    let committed = try await storage.compareAndCommit([
      .init(name: "sync.json", expected: .contents(before), contents: after),
      .init(name: LegacySyncRecovery.stateName, expected: .missing, contents: "fixture"),
    ]) { step in
      if step == .metadataWritten {
        writing.signal()
        Thread.sleep(forTimeInterval: 0.15)
      }
    }
    #expect(committed)
    #expect(try await preferenceSaved)
    #expect(try await storage.read("sync.json") == .contents(preference))
  }

  private func makeJournal(_ recovery: LegacySyncRecovery, _ disk: JournalDisk) throws -> NativeSyncJournal {
    let journal = try NativeSyncJournal(
      recovery: recovery, keys: keys, enabled: true, read: { await disk.read($0) }, insertDurablyIfAbsent: { await disk.insert($0, $1) })
    return try #require(journal)
  }

  private func recover(_ boot: JSONValue, files: [String: String], fixture: JournalFixture) throws -> LegacySyncRecovery {
    let metadata = try nativeText(boot["metadata"])
    guard case .admitted(let document) = LegacySyncMetadata(.contents(metadata)) else { throw FixtureError.metadata }
    return try LegacySyncRecovery.load(
      document: document,
      deltas: files.keys.filter { $0.hasPrefix(LegacySyncRecovery.deltaPrefix) },
      batches: files.keys.filter { $0.hasPrefix(LegacySyncRecovery.batchPrefix) },
      sealedPasswords: fixture.sealed, now: fixture.time
    ) { name, kind, part in
      LegacySyncLocalRead(files[name].map(DocumentRead.contents) ?? .missing, kind: kind, part: part, sealedPasswords: fixture.sealed, keys: keys)
    }
  }

  private func checkJournal(on disk: JournalDisk, fixture: JournalFixture, publication: LogFile? = nil) async throws {
    let read = await disk.read(fixture.batchName)
    let opened = LegacySyncLocalRead(read, kind: .journal, part: fixture.staged["part"]?.string, sealedPasswords: fixture.sealed, keys: keys)
    let expected: JSONValue = try publication.map { ["journal": [fixture.scope: [$0.json]]] }
      ?? JSONValue.parseBookmark(nativeText(fixture.staged["body"]), strictSyntax: true)
    let matches = opened == .opened(expected)
    #expect(matches)
  }

  private func documents(_ boot: JSONValue, sealed: Bool) throws -> [String: String] {
    let files = try #require(boot["files"]?.object)
    return try Dictionary(uniqueKeysWithValues: files.map { (try nativeText(.string($0.key)), try seal($0.value, sealed: sealed, kind: .state)) })
  }

  private func seal(_ file: JSONValue, sealed: Bool, kind: LocalDocuments.Kind = .journal) throws -> String {
    let body = try nativeText(file["body"])
    let part = file["part"]?.string.flatMap(NativeWireKeys.decode)
    if sealed { return try LocalDocuments.seal(body, kind, part: part, keys: keys).base64EncodedString() }
    return try keys.seal(Data(body.utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: part)).base64EncodedString()
  }

  private func fixtures() throws -> [JournalFixture] {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Cases/native-journal.json")
    let json = try JSONValue.parseBookmark(String(contentsOf: file, encoding: .utf8), strictSyntax: true)
    let values = try #require(json.array)
    #expect(values.count == 2)
    return try values.map { value in
      let publication = try #require(value["publication"])
      let payload = try nativeText(publication["payload"])
      let staged = try #require(value["staged"])
      return JournalFixture(
        before: try #require(value["before"]), after: try #require(value["after"]), staged: staged,
        batchName: try nativeText(staged["name"]), scope: try #require(publication["scope"]?.string),
        time: try #require(value["time"]?.number), sealed: value["cohort"] == "sealed", payload: payload,
        batch: LogFile(json: try JSONValue.parseBookmark(payload, strictSyntax: true)))
    }
  }

  private func nativeText(_ value: JSONValue?) throws -> String {
    guard let wire = value?.string, let native = NativeWireKeys.decode(wire) else { throw FixtureError.text }
    return native
  }

  private enum FixtureError: Error { case metadata, text }
}

private struct JournalFixture {
  let before: JSONValue
  let after: JSONValue
  let staged: JSONValue
  let batchName: String
  let scope: String
  let time: Double
  let sealed: Bool
  let payload: String
  let batch: LogFile
}

private actor JournalDisk {
  private(set) var files: [String: String]
  private var refused = false
  private var refusedCheckpoint = false
  private var refusedPrune = false
  private var lostCheckpointAcknowledgement: Bool?

  init(_ files: [String: String]) { self.files = files }
  func read(_ name: String) -> DocumentRead { files[name].map(DocumentRead.contents) ?? .missing }
  func refuseNextInsert() { refused = true }
  func refuseNextCheckpoint() { refusedCheckpoint = true }
  func refuseNextPrune() { refusedPrune = true }
  func loseNextCheckpointAcknowledgement(throwsError: Bool) { lostCheckpointAcknowledgement = throwsError }

  func commit(_ edits: [NativeSyncCheckpoint.Edit]) throws -> Bool {
    let pruning = edits.contains { $0.contents == nil }
    if pruning && refusedPrune {
      refusedPrune = false
      return false
    }
    if !pruning && refusedCheckpoint {
      refusedCheckpoint = false
      return false
    }
    guard edits.allSatisfy({ read($0.name) == $0.expected }) else { return false }
    for edit in edits { files[edit.name] = edit.contents }
    if !pruning, let throwsError = lostCheckpointAcknowledgement {
      lostCheckpointAcknowledgement = nil
      if throwsError { throw NativeSyncCheckpoint.Failure.refusedCheckpoint }
      return false
    }
    return true
  }
  func replace(_ name: String, with value: String?) { files[name] = value }

  func insert(_ name: String, _ text: String) -> Bool {
    if refused { refused = false; return false }
    guard files[name] == nil else { return false }
    files[name] = text
    return true
  }
}

private final class WireBookmarkHost: BookmarkSyncHost {
  private let binding = BookmarkSyncBinding(engine: "", generation: 1, link: "fixture")
  private(set) var document = ensureBookmarkRoots([:], "default", "").0

  func snapshot(for profile: String) -> BookmarkSyncSnapshot? {
    .init(binding: binding, revision: 1, ready: true, document: document, wireDocument: document)
  }

  func syncLink(for profile: String) -> String? { binding.link }

  func applyDurably(_ write: BookmarkSyncWrite, profile: String, binding: BookmarkSyncBinding) async throws -> Bool {
    if case .replace(let document, _, _) = write { self.document = document }
    return true
  }
}

private actor JournalFolder: SyncTransport {
  private var files: [String: String] = [:]
  private var pending: [String] = []
  private var omitted: [String] = []
  private var damaged: [(id: String, age: Double)] = []
  private var lostReceipt = false
  private(set) var readCount = 0
  private(set) var writeCount = 0

  func omitPayload() { omitted = ["omitted-fixture"] }
  func reportDamage(age: Double) { damaged = [("damaged-fixture", age)] }

  func read(_ scope: String, _ known: [String]) -> Listing {
    readCount += 1
    return Listing(files: files.filter { !known.contains($0.key) }.map { ($0.key, $0.value) },
      pending: pending, damaged: damaged, present: Array(files.keys) + pending + omitted + damaged.map(\.id))
  }

  func write(_ scope: String, _ payload: String) -> String {
    writeCount += 1
    let id = "f\(writeCount)"
    files[id] = payload
    if lostReceipt { lostReceipt = false; return "" }
    return id
  }

  func remove(_ scope: String, _ ids: [String]) {}
  func onlyPayload() -> String? { files.count == 1 ? files.values.first : nil }
  func reportPending() { pending = ["pending"] }
  func loseNextReceipt() { lostReceipt = true }
  func replaceListing(_ payload: String) { pending = []; files = ["existing": payload] }
}

extension NativeSyncJournalTests {
  private func freshJournal() async throws -> (ScopeState, ScopeOptions, JournalFixture, JournalDisk) {
    let fixture = try #require(try fixtures().first)
    let files = try documents(fixture.before, sealed: fixture.sealed)
    let recovery = try recover(fixture.before, files: files, fixture: fixture)
    let state = ScopeState(json: try #require(recovery.document["scopes"]?[fixture.scope]))
    state.outbox = fixture.batch.ops
    var options = ScopeOptions()
    let disk = JournalDisk(files)
    try makeJournal(recovery, disk).configure(&options)
    return (state, options, fixture, disk)
  }

  @Test func aLostReceiptInSessionDoesNotDuplicate() async throws {
    let (state, options, fixture, _) = try await freshJournal()
    let folder = JournalFolder()
    await folder.loseNextReceipt()
    await #expect(throws: (any Error).self) {
      try await flush(state, folder, fixture.scope, fixture.batch.device, fixture.time, options)
    }
    try await flush(state, folder, fixture.scope, fixture.batch.device, fixture.time, options)
    #expect(await folder.writeCount == 1)
    #expect(writtenSeq(state) == fixture.batch.seq)
  }

  @Test func aFreshBatchPublishesPastFreshDamage() async throws {
    let (state, options, fixture, _) = try await freshJournal()
    let folder = JournalFolder()
    await folder.reportDamage(age: 0)
    try await flush(state, folder, fixture.scope, fixture.batch.device, fixture.time, options)
    #expect(await folder.writeCount == 1)
    #expect(writtenSeq(state) == fixture.batch.seq)
  }

  @Test func aRealFolderClassifiesPartialAndIgnoresStagingLeftovers() async throws {
    let temp = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
    let folder = temp.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    for fixture in try fixtures() {
      let vault = SyncVault(folder: folder, keys: keys)
      try vault.createChain()
      let transport = NativeSyncFolderTransport(folder: folder, keys: keys, sealedPasswords: fixture.sealed)
      let first = try await transport.write(fixture.scope, fixture.payload)
      let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)!
      let written = try #require(enumerator.compactMap { $0 as? URL }.first { $0.lastPathComponent == "\(first).nns" })
      let dir = written.deletingLastPathComponent()
      var chars = Array(first)
      chars[chars.count - 2] = chars[chars.count - 2] == "a" ? "b" : "a"
      let partialID = String(chars)
      let full = try Data(contentsOf: written)
      try full.prefix(full.count / 2).write(to: dir.appendingPathComponent("\(partialID).nns"))
      try Data("x".utf8).write(to: dir.appendingPathComponent(".pending-leftover"))
      let listing = try await transport.read(fixture.scope, [])
      let partialDamaged = listing.damaged.contains { $0.id == partialID }
      #expect(partialDamaged)
      #expect(listing.files.count == 1)
      #expect(!listing.present.contains(".pending-leftover"))
      let (state, options, _, _) = try await freshJournalFor(fixture)
      try await flush(state, transport, fixture.scope, fixture.batch.device, fixture.time, options)
      #expect(writtenSeq(state) == fixture.batch.seq)
      let target = try #require(try vault.deleteTarget())
      #expect(try target.delete() == .deleted)
    }
  }

  private func freshJournalFor(_ fixture: JournalFixture) async throws -> (ScopeState, ScopeOptions, JournalFixture, JournalDisk) {
    let files = try documents(fixture.before, sealed: fixture.sealed)
    let recovery = try recover(fixture.before, files: files, fixture: fixture)
    let state = ScopeState(json: try #require(recovery.document["scopes"]?[fixture.scope]))
    state.outbox = fixture.batch.ops
    var options = ScopeOptions()
    let disk = JournalDisk(files)
    try makeJournal(recovery, disk).configure(&options)
    return (state, options, fixture, disk)
  }
}

private extension DocumentRead {
  var contentsForTest: String? {
    if case .contents(let text) = self { return text }
    return nil
  }
}

extension NativeSyncJournalTests {
  @Test func recoveredPinDepartureStaysLocalAcrossALostReceipt() async throws {
    let (state, options, fixture, disk) = try await freshJournal()
    let key = "pin:t:departed"
    state.outbox = [Op(k: key, h: try #require(fixture.batch.ops.first?.h), v: .null)]
    state.unknown["pinDepartures"] = [key: 123]
    let folder = JournalFolder()
    await folder.loseNextReceipt()
    await #expect(throws: NativeSyncJournal.Failure.refusedPublication) {
      try await flush(state, folder, fixture.scope, fixture.batch.device, fixture.time, options)
    }
    let payload = try #require(await folder.onlyPayload())
    let wire = try JSONValue.parseBookmark(payload)
    #expect(wire["pinDepartures"] == nil)
    let recovery = try recover(fixture.before, files: await disk.files, fixture: fixture)
    let resumed = ScopeState(json: try #require(recovery.document["scopes"]?[fixture.scope]))
    #expect(resumed.unknown["pinDepartures"]?[key] == 123)
    var replay = ScopeOptions()
    try makeJournal(recovery, disk).configure(&replay)
    try await flush(resumed, folder, fixture.scope, fixture.batch.device, fixture.time, replay)
    #expect(await folder.writeCount == 1)
    #expect(writtenSeq(resumed) == fixture.batch.seq)
  }
}

extension NativeSyncJournalTests {
  @Test func receiptWrittenByDowngradedMacIsStillRecognized() async throws {
    let (state, options, fixture, disk) = try await freshJournal()
    let key = "pin:t:departed"
    state.outbox = [Op(k: key, h: try #require(fixture.batch.ops.first?.h), v: .null)]
    state.unknown["pinDepartures"] = [key: 123]
    let folder = JournalFolder()
    await folder.loseNextReceipt()
    await #expect(throws: NativeSyncJournal.Failure.refusedPublication) {
      try await flush(state, folder, fixture.scope, fixture.batch.device, fixture.time, options)
    }
    let recovery = try recover(fixture.before, files: await disk.files, fixture: fixture)
    let resumed = ScopeState(json: try #require(recovery.document["scopes"]?[fixture.scope]))
    let batch = try #require(resumed.journal?.first)
    await folder.replaceListing(batch.json.bookmarkText())
    var replay = ScopeOptions()
    try makeJournal(recovery, disk).configure(&replay)
    try await flush(resumed, folder, fixture.scope, fixture.batch.device, fixture.time, replay)
    #expect(await folder.writeCount == 1)
    #expect(writtenSeq(resumed) == fixture.batch.seq)
  }
}
