import Foundation

@MainActor
public enum SyncDriver {
  @MainActor public static func canMoveSyncFolder() async -> Bool { false }

  @MainActor public static func reviewSyncFolderMove() async throws -> (installation: String, devices: [SyncFolderMove.Device])? { nil }

  @MainActor public static func moveSyncFolder(installation: String) async -> String? { "The sync folder is unavailable." }

  public static let nativeInstallationEnabled = false
  public static let presentation: [String: Any]? = nil
  public static var onCall: (() -> Void)?
  public static var pending: CheckedContinuation<Void, Never>?
  public static func hold() async {
    onCall?()
    await withCheckedContinuation { pending = $0 }
  }
  private static let unexpectedCall = "Unexpected Settings dispatch"

  @MainActor public static func passwordConflictSites(profile: String, installation: String?) -> [String] { [] }

  public static func settingsInstallation(_ id: String) -> (generation: Int, device: String)? {
    id == "fixture" ? (1, "fixture-device") : nil
  }

  public static func presentationUpdates() -> AsyncStream<String> { AsyncStream { $0.finish() } }
  public static func chooseSyncFolder() async -> String? { await hold(); return nil }
  public static func createFromSettings(folder: String, inspectionID: String?) async -> String? { await hold(); return nil }
  public static func inspectSyncCreation(_ folder: String) async -> (id: String, folder: String, candidates: [String], completeness: String) { preconditionFailure(unexpectedCall) }
  public static func recoverFromSettings(folder: String, phrase: String) async -> [String: Any] { await hold(); return [:] }
  public enum StopResult: String { case stopped, deletionRefusedDuringPairing, refused }
  public static func stopFromSettingsResult(deleteData: Bool, installation: String) async -> StopResult { await hold(); return .refused }
  public static func revealSyncDeletion(id: String) async { preconditionFailure(unexpectedCall) }
  public static func retrySyncDeletion(id: String) async { preconditionFailure(unexpectedCall) }
  public static func dismissSyncDeletion(id: String) { preconditionFailure(unexpectedCall) }
  public static func syncNowFromSettings() async { preconditionFailure(unexpectedCall) }
  public static func setTypeFromSettings(_ type: String, enabled: Bool) async -> Bool { preconditionFailure(unexpectedCall) }
  public static func setProfileFromSettings(_ id: String, enabled: Bool) async -> Bool { preconditionFailure(unexpectedCall) }
  public static func addFromSettings(_ id: String) async -> Bool { preconditionFailure(unexpectedCall) }
  public static func removeFromSettings(_ id: String, token: String, installation: String) -> Bool { preconditionFailure(unexpectedCall) }
  public static func resolveHeldFromSettings(_ profile: String, restore: Bool) async { preconditionFailure(unexpectedCall) }
  public static func folderDetailsForSettings(_ path: String?, joining: Bool = false) async -> [String: Any] { preconditionFailure(unexpectedCall) }
  public static func recoveryWordsFromSettings() async -> [String]? { preconditionFailure(unexpectedCall) }
  public static func phraseUnavailableFromSettings() -> String? { preconditionFailure(unexpectedCall) }
  public static func recoveryQRFromSettings() async -> Data? { preconditionFailure(unexpectedCall) }
  public static func recoveryPreviewFromSettings(width: Double) -> Data? { preconditionFailure(unexpectedCall) }
  public static func saveRecoveryKitFromSettings(_ format: String) async -> String? { preconditionFailure(unexpectedCall) }
  public static func copyRecoveryKitFromSettings() { preconditionFailure(unexpectedCall) }
  public static func shareRecoveryKitFromSettings() { preconditionFailure(unexpectedCall) }
  public static func copyRecoveryPhraseFromSettings() { preconditionFailure(unexpectedCall) }
  public static func revealSyncFolder(_ path: String) { preconditionFailure(unexpectedCall) }
}
