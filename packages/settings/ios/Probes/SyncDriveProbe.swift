#if DEBUG
import Foundation
import SolaraCore
import SolaraModel
import SolaraStore
import SolaraSyncAdapter
import SolaraUI

@MainActor
public enum SyncDriveProbe {
  public static let actions: Set<String> = ["words", "recover", "state", "rename", "syncNow"]

  public static func run(_ action: String, _ args: [String: Any]) async -> [String: Any] {
    let env = ProcessInfo.processInfo.environment
    guard SolaraCoreHost.testBuild, env["SOLARA_BACKGROUND"] == "1", env["SOLARA_DATA_DIR"]?.isEmpty == false else {
      return ["error": "test instances only"]
    }
    switch action {
    case "words":
      return ["words": await SyncDriver.recoveryWordsFromSettings() ?? NSNull()]
    case "recover":
      guard let folder = env["SOLARA_SYNC_DEFAULT_FOLDER"], let phrase = args["phrase"] as? String else { return ["error": "invalid"] }
      let result = await SyncDriver.recoverFromSettings(folder: folder, phrase: phrase)
      return ["ok": result["ok"] as? Bool == true, "error": result["error"] ?? NSNull()]
    case "rename":
      guard let name = args["name"] as? String, let model = NativeSettingsHandle.model else { return ["error": "invalid"] }
      ProfilesAdapter(store: StoreSettingsSource(model: model)).updateProfile(Settings.defaultProfileID, ProfilePatch(name: name))
      return ["ok": true]
    case "syncNow":
      await SyncDriver.syncNowFromSettings()
      return ["ok": true]
    default:
      let presentation = SyncDriver.presentation ?? [:]
      return [
        "status": presentation["status"] ?? NSNull(), "enabled": presentation["enabled"] ?? false,
        "lastSyncedAt": presentation["lastSyncedAt"] ?? NSNull(), "devices": (presentation["devices"] as? [Any])?.count ?? 0,
        "profileName": NativeStoreHandle.store?.state.profiles[Settings.defaultProfileID]?.name ?? NSNull(),
      ]
    }
  }
}
#endif
