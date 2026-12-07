import Foundation

@MainActor
public enum SyncModule {
  public static let nativeInstallationEnabled = false
  public static let presentation: [String: Any]? = nil
  private static let unexpectedCall = "Expected a Settings dispatch to the held JS transport"

  public static func settingsInstallation(_ id: String) -> (generation: Int, device: String)? {
    id == "fixture" ? (1, "fixture-device") : nil
  }

  public static func presentationUpdates() -> AsyncStream<String> { AsyncStream { $0.finish() } }
  public static func chooseSyncFolder() async -> String? { preconditionFailure(unexpectedCall) }
  public static func createFromSettings(folder: String, inspectionID: String?) async -> String? { preconditionFailure(unexpectedCall) }
  public static func inspectSyncCreation(_ folder: String) async -> (id: String, folder: String, candidates: [String], completeness: String) { preconditionFailure(unexpectedCall) }
  public static func recoverFromSettings(folder: String, phrase: String) async -> [String: Any] { preconditionFailure(unexpectedCall) }
  public static func stopFromSettings(deleteData: Bool, installation: String) async -> Bool { preconditionFailure(unexpectedCall) }
  public static func syncNowFromSettings() async { preconditionFailure(unexpectedCall) }
  public static func setTypeFromSettings(_ type: String, enabled: Bool) async -> Bool { preconditionFailure(unexpectedCall) }
  public static func setProfileFromSettings(_ id: String, enabled: Bool) async -> Bool { preconditionFailure(unexpectedCall) }
  public static func addFromSettings(_ id: String) async -> Bool { preconditionFailure(unexpectedCall) }
  public static func removeFromSettings(_ id: String, token: String, installation: String) -> Bool { preconditionFailure(unexpectedCall) }
  public static func resolveHeldFromSettings(_ profile: String, restore: Bool) async { preconditionFailure(unexpectedCall) }
  public static func folderDetailsForSettings(_ path: String?) async -> [String: Any] { preconditionFailure(unexpectedCall) }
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
