import Foundation
import SolaraModel
import SolaraSyncCore
import Testing
@testable import SolaraSync

struct NativeSyncSelectionTests {
  @Test func everyBuildSelectsSwiftSyncUnlessTheFallbackIsSet() {
    #expect(NativeSyncSelection.resolve(override: nil))
    #expect(NativeSyncSelection.resolve(override: "1"))
    #expect(NativeSyncSelection.resolve(override: ""))
    #expect(NativeSyncSelection.resolve(override: "true"))
    #expect(NativeSyncSelection.resolve(override: "off"))
    #expect(!NativeSyncSelection.resolve(override: "0"))
  }

  @Test func pairingCanReadTheEnginePreferenceWithoutFixingTheLaunchChoice() {
    let candidate = NativeSyncLatch(override: nil)
    #expect(!candidate.usesJavaScript)
    #expect(candidate.decided == nil)
    #expect(candidate.repairWithJavaScript())
    #expect(candidate.usesJavaScript)

    let fallback = NativeSyncLatch(override: "0")
    #expect(fallback.usesJavaScript)
    #expect(fallback.decided == nil)
    #expect(fallback.engine == .fallback)
  }

  @Test func theFirstReadFixesTheEngineForTheLaunch() {
    let latch = NativeSyncLatch(override: nil)
    #expect(latch.decided == nil)
    #expect(latch.undecidedSwift)
    #expect(latch.engine == .swift)
    #expect(!latch.repairWithJavaScript())
    #expect(latch.engine == .swift)
    #expect(!latch.undecidedSwift)
  }

  @Test func aRepairDecidedFirstHoldsForTheLaunch() {
    let latch = NativeSyncLatch(override: nil)
    #expect(latch.repairWithJavaScript())
    #expect(latch.engine == .repair)
    #expect(!latch.repairWithJavaScript())
    #expect(latch.decided == .repair)
  }

  @Test func theFallbackNeverBecomesARepair() {
    let latch = NativeSyncLatch(override: "0")
    #expect(!latch.undecidedSwift)
    #expect(!latch.repairWithJavaScript())
    #expect(latch.engine == .fallback)
  }
}

struct NativeSyncTakeoverVerdictTests {
  private let keys = SyncKeys(entropy: Data(repeating: 42, count: 32))

  private func installation(enabled: Bool = true) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let files = try LocalDocuments.CheckpointFiles(directory: directory)
    let metadata: JSONObject = ["v": 1, "enabled": .bool(enabled), "deviceId": "fixture", "folder": "/fixture", "profiles": [:], "seqs": ["app": 0]]
    try files.insert(Data(JSONValue.object(metadata).text().utf8), at: "sync.json")
    let state = try LocalDocuments.seal(JSONValue.object(["app": ScopeState().json]).bookmarkText(), .state, keys: keys)
    try Data(state.base64EncodedString().utf8).write(to: directory.appending(path: LegacySyncRecovery.stateName))
    return directory
  }

  private func verdict(_ directory: URL) async throws -> NativeSyncCheckpointStorage.TakeoverVerdict {
    try await NativeSyncCheckpointStorage(directory: directory, keys: keys).takeoverVerdict(now: 100)
  }

  @Test func aHealthyInstallationIsAdmissible() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(try await verdict(directory) == .admissible)
  }

  @Test(arguments: ["garbage", ""])
  func anUnreadableBatchIsDamaged(_ contents: String) async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data(contents.utf8).write(to: directory.appending(path: "\(LegacySyncRecovery.batchPrefix)0061-7.nns"))
    #expect(try await verdict(directory) == .damaged)
  }

  @Test func anUnreadableStateIsDamaged() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data("not sealed".utf8).write(to: directory.appending(path: LegacySyncRecovery.stateName))
    #expect(try await verdict(directory) == .damaged)
  }

  @Test func aPendingCheckpointOrSyncOffDecidesNothing() async throws {
    let pending = try installation()
    defer { try? FileManager.default.removeItem(at: pending) }
    try Data("pending".utf8).write(to: pending.appending(path: "sync-checkpoint.nns"))
    try Data("garbage".utf8).write(to: pending.appending(path: "\(LegacySyncRecovery.batchPrefix)0061-7.nns"))
    #expect(try await verdict(pending) == .indeterminate)

    let off = try installation(enabled: false)
    defer { try? FileManager.default.removeItem(at: off) }
    try Data("garbage".utf8).write(to: off.appending(path: "\(LegacySyncRecovery.batchPrefix)0061-7.nns"))
    #expect(try await verdict(off) == .indeterminate)
  }

  @Test func aRevokedAdmissionDecidesNothing() async throws {
    let directory = try installation()
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data("garbage".utf8).write(to: directory.appending(path: "\(LegacySyncRecovery.batchPrefix)0061-7.nns"))
    let storage = try NativeSyncCheckpointStorage(directory: directory, keys: keys, admitted: { false })
    #expect(await storage.takeoverVerdict(now: 100) == .indeterminate)
  }
}
