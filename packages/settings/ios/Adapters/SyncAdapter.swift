import AppKit
import Foundation
import SolaraStore
import SolaraUI
import SolaraSyncAdapter

@MainActor
final class SyncAdapter: SyncServices, SyncCreationServices {
  static var nativeInstallationEnabled: Bool { SyncModule.nativeInstallationEnabled }
  private static let unavailable = SyncState(status: .unavailable, enabled: false, folder: nil)

  func invalidatePairing(_ reason: String) { PairingServices.shared.invalidateForSyncSettings(reason) }

  func currentSyncState() async -> SyncState {
    Self.state(SyncModule.presentation) ?? Self.unavailable
  }

  func syncStateUpdates() -> AsyncStream<SyncState> {
    let updates = SyncModule.presentationUpdates()
    let (stream, continuation) = AsyncStream<SyncState>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let ownership = OwnedStoreStartup()
    ownership.install { store, isCurrent in
      let subscription = store.subscribe { commit in
        guard !commit.changes.profiles.isEmpty || commit.changes.lists.contains("profileOrder") else { return }
        Task { @MainActor in
          guard isCurrent() else { return }
          continuation.yield(Self.state(SyncModule.presentation) ?? Self.unavailable)
        }
      }
      continuation.yield(Self.state(SyncModule.presentation) ?? Self.unavailable)
      return {
        store.unsubscribe(subscription)
        continuation.yield(Self.state(SyncModule.presentation) ?? Self.unavailable)
      }
    }
    let task = Task {
      for await json in updates {
        let value = try? JSONSerialization.jsonObject(with: Data(json.utf8))
        continuation.yield(Self.state(value) ?? Self.unavailable)
      }
      continuation.finish()
    }
    continuation.onTermination = { _ in
      task.cancel()
      Task { @MainActor in ownership.stop() }
    }
    return stream
  }

  func chooseSyncFolder() async -> String? {
    PairingServices.shared.invalidate("folder")
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      return await SettingsAdapters.js("sync.chooseFolder") as? String
    }
    #endif
    return await SyncModule.chooseSyncFolder()
  }

  func turnOnSync(folder: String) async -> String? {
    PairingServices.shared.invalidate("rekey")
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      do {
        return try await SettingsAdapters.jsThrowing("sync.turnOn", folder) as? String
      } catch {
        return "Sync isn’t available in this build."
      }
    }
    #endif
    return await SyncModule.createFromSettings(folder: folder, inspectionID: nil)
  }

  func inspectSyncCreation(folder: String) async -> SyncCreationInspection {
    let result = await SyncModule.inspectSyncCreation(folder)
    return SyncCreationInspection(id: result.id, folder: result.folder, candidates: result.candidates, completeness: result.completeness)
  }

  func invalidateSyncCreation(inspectionID: String) {
    SyncCreationAdmission.shared.invalidate(inspectionID: inspectionID)
  }

  func createSync(folder: String, inspectionID: String) async -> String? {
    PairingServices.shared.invalidate("rekey")
    guard SyncCreationAdmission.shared.consent(inspectionID: inspectionID) else {
      return "The sync folder changed or couldn't be checked. Check it again before starting a separate sync."
    }
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      do {
        return try await SettingsAdapters.jsThrowing("sync.turnOn", folder, inspectionID) as? String
      } catch {
        return "Couldn't finish checking iCloud Drive."
      }
    }
    #endif
    return await SyncModule.createFromSettings(folder: folder, inspectionID: inspectionID)
  }

  func enterRecoveryPhrase(folder: String, text: String) async -> SyncPhraseResult {
    PairingServices.shared.invalidate("rekey")
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      return Self.phraseResult(await SettingsAdapters.js("sync.enterRecoveryPhrase", folder, text) as? [String: Any])
    }
    #endif
    return Self.phraseResult(await SyncModule.recoverFromSettings(folder: folder, phrase: text))
  }

  func stopSync(deleteData: Bool, installation: String) async -> SyncStopResult {
    #if !SOLARA_NATIVE_ONLY
    guard let confirmed = SyncModule.settingsInstallation(installation) else { return .refused }
    #else
    guard SyncModule.settingsInstallation(installation) != nil else { return .refused }
    #endif
    PairingServices.shared.invalidateForSyncSettings("stop")
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      let result = await SettingsAdapters.js("sync.stop", deleteData, confirmed.generation, confirmed.device) as? String
      if result == "remoteDeletionFailed" { return .stopped }
      return result.flatMap(SyncStopResult.init(rawValue:)) ?? .refused
    }
    #endif
    let result = await SyncModule.stopFromSettingsResult(deleteData: deleteData, installation: installation)
    return SyncStopResult(rawValue: result.rawValue) ?? .refused
  }

  func revealSyncDeletion(_ notice: SyncDeleteNotice) async {
    await SyncModule.revealSyncDeletion(id: notice.id)
  }

  func dismissSyncDeletion(id: String) {
    SyncModule.dismissSyncDeletion(id: id)
  }

  func retrySyncDeletion(id: String) async {
    await SyncModule.retrySyncDeletion(id: id)
  }

  func syncNow() async {
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      await SettingsAdapters.js("sync.syncNow")
      return
    }
    #endif
    await SyncModule.syncNowFromSettings()
  }

  func setTypeSynced(_ type: SyncDataType, _ on: Bool) {
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      SettingsJS.shared.fire("sync.setTypeSynced", type.rawValue, on)
      return
    }
    #endif
    Task { _ = await SyncModule.setTypeFromSettings(type.rawValue, enabled: on) }
  }

  func setProfileSynced(_ profileId: String, _ on: Bool) {
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      SettingsJS.shared.fire("sync.setProfileSynced", profileId, on)
      return
    }
    #endif
    Task { _ = await SyncModule.setProfileFromSettings(profileId, enabled: on) }
  }

  func addRemoteProfile(_ syncId: String) {
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      SettingsJS.shared.fire("sync.addRemoteProfile", syncId)
      return
    }
    #endif
    Task { _ = await SyncModule.addFromSettings(syncId) }
  }
  func removeRemoteProfile(_ syncId: String, token: String, installation: String?) async -> Bool {
    #if !SOLARA_NATIVE_ONLY
    guard let installation, let confirmed = SyncModule.settingsInstallation(installation) else { return false }
    if !Self.nativeInstallationEnabled {
      return await SettingsAdapters.js("sync.removeRemoteProfile", syncId, token, confirmed.generation, confirmed.device) as? Bool == true
    }
    #else
    guard let installation, SyncModule.settingsInstallation(installation) != nil else { return false }
    #endif
    return SyncModule.removeFromSettings(syncId, token: token, installation: installation)
  }

  func resolveHeldPasswords(_ profileId: String, restore: Bool) {
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      SettingsJS.shared.fire("sync.resolveHeldPasswords", profileId, restore)
      return
    }
    #endif
    Task { await SyncModule.resolveHeldFromSettings(profileId, restore: restore) }
  }

  func folderInfo(path: String?) async -> SyncFolderInfo? {
    let info = await SyncModule.folderDetailsForSettings(path)
    guard let path = info.string("path") else { return nil }
    return SyncFolderInfo(
      path: path,
      defaultPath: info.string("defaultPath") ?? path,
      iCloudAvailable: info.bool("iCloudAvailable") ?? false,
      inICloud: info.bool("inICloud") ?? false,
      exists: info.bool("exists") ?? false,
      writable: info.bool("writable") ?? false,
      hasSyncData: info.bool("hasSyncData") ?? false,
      container: info.bool("container") ?? false,
      containerUnsupported: info.bool("containerUnsupported") ?? false
    )
  }

  func onboardingFolderInfo() async -> (URL, String)? {
    let info = await SyncModule.folderDetailsForSettings(nil, joining: true)
    guard let path = info.string("path") else { return nil }
    let label = info.bool("container") == true ? "iCloud Drive › Solara" :
      info.bool("inICloud") == true ? "iCloud Drive › Solara Sync" : path
    return (URL(fileURLWithPath: path, isDirectory: true), label)
  }

  func canMoveSyncFolder() async -> Bool { await SyncModule.canMoveSyncFolder() }

  func reviewSyncFolderMove() async throws -> SyncFolderMoveReview? {
    guard let review = try await SyncModule.reviewSyncFolderMove() else { return nil }
    return SyncFolderMoveReview(installation: review.installation, devices: review.devices.map {
      .init(id: $0.id, name: $0.name, version: $0.version)
    })
  }

  func moveSyncFolder(installation: String) async -> String? {
    #if !SOLARA_NATIVE_ONLY
    if !Self.nativeInstallationEnabled {
      guard let confirmed = SyncModule.settingsInstallation(installation) else { return "Sync changed. Open Settings and try again." }
      return await SettingsAdapters.js("sync.moveFolder", confirmed.device, confirmed.generation) as? String
    }
    #endif
    return await SyncModule.moveSyncFolder(installation: installation)
  }

  func recoveryWords() async -> [String]? { await SyncModule.recoveryWordsFromSettings() }

  func phraseUnavailable() async -> String? { SyncModule.phraseUnavailableFromSettings() }

  func recoveryQRCode() async -> Data? { await SyncModule.recoveryQRFromSettings() }

  func recoveryKitPreview(width: Double) async -> Data? { SyncModule.recoveryPreviewFromSettings(width: width) }

  func saveRecoveryKit(_ format: SyncKitFormat) async -> String? { await SyncModule.saveRecoveryKitFromSettings(format.rawValue) }

  func copyRecoveryKit() async { SyncModule.copyRecoveryKitFromSettings() }

  func shareRecoveryKit() async { SyncModule.shareRecoveryKitFromSettings() }

  func copyRecoveryPhrase() async { SyncModule.copyRecoveryPhraseFromSettings() }

  func revealFolder(_ path: String) async { SyncModule.revealSyncFolder(path) }

  func openICloudSettings() {
    guard let url = URL(string: "x-apple.systempreferences:com.apple.preferences.AppleIDPrefPane") else { return }
    if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" { return NSLog("[settings] background instance, not opening %@", url.absoluteString) }
    NSWorkspace.shared.open(url)
  }

  static func phraseResult(_ result: [String: Any]?) -> SyncPhraseResult {
    guard let result else { return .unavailable }
    if result.bool("ok") == true { return .ok }
    switch result.string("error") {
    case "wordCount": return .wordCount(result.int("count") ?? 0)
    case "unknownWord": return .unknownWord(result.string("word") ?? "")
    case "checksum": return .checksum
    case "mismatch": return .mismatch
    case "noData": return .noData
    case "keychain": return .keychain
    case "interrupted": return .interrupted
    default: return .unavailable
    }
  }

  static func state(_ value: Any?) -> SyncState? {
    guard let dict = value as? [String: Any], let status = dict.string("status").flatMap(SyncStatus.init(rawValue:)) else { return nil }
    let typeFlags = dict.dict("types") ?? [:]
    var types: [SyncDataType: Bool] = [:]
    for type in SyncDataType.allCases { types[type] = typeFlags[type.rawValue] as? Bool ?? true }
    let profiles = WorkspaceWrites.store.map { SettingsModel.profiles($0.state).map(ProfilesAdapter.summary) } ?? []
    let flags = dict.dict("profileFlags") ?? [:]
    return SyncState(
      status: status,
      enabled: dict.bool("enabled") ?? false,
      folder: dict.string("folder"),
      types: types,
      lastSyncedAt: dict.date("lastSyncedAt"),
      error: dict.string("error"),
      pending: dict.int("pending") ?? 0,
      devices: dict.list("devices").compactMap(device),
      localProfiles: SyncState.localProfileRows(profiles, flags: flags.compactMapValues { $0 as? Bool }),
      remoteProfiles: dict.list("remoteProfiles").compactMap(remoteProfile),
      heldPasswords: dict.list("heldPasswords").compactMap { fields in
        guard var held = heldPasswords(fields) else { return nil }
        held.profileName = profiles.count > 1 ? profiles.first { $0.id == held.profileId }?.name : nil
        return held
      },
      passwordsError: dict.string("passwordsError"),
      installation: dict.string("installation"),
      syncDeleteNotices: dict.list("syncDeleteNotices").compactMap { value in
        guard let id = value.string("id"), let folder = value.string("folder") else { return nil }
        return SyncDeleteNotice(id: id, folder: folder, deleting: value.bool("deleting") ?? false,
                                attempted: value.bool("attempted") ?? false, error: value.string("error"))
      }
    )
  }

  static func badge(_ dict: [String: Any]) -> SyncProfileBadge {
    let accent = dict.string("accentHex") ?? dict.string("color").flatMap(ProfileColorValue.init(rawValue:))?.swatch ?? ProfileColorValue.plum.swatch
    return SyncProfileBadge(name: dict.string("name") ?? "", accentHex: accent, icon: dict.string("icon"))
  }

  static func heldPasswords(_ dict: [String: Any]) -> SyncHeldPasswords? {
    guard let id = dict.string("profileId"), let count = dict.int("count"), count > 0 else { return nil }
    return SyncHeldPasswords(profileId: id, count: count)
  }

  static func device(_ dict: [String: Any]) -> SyncDevice? {
    guard let id = dict.string("id") else { return nil }
    let current = dict.bool("current") ?? false
    let version = current
      ? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
      : dict.string("version")
    return SyncDevice(id: id, name: dict.string("name") ?? "", lastSeen: dict.date("lastSeen"), current: current, version: version)
  }

  static func remoteProfile(_ dict: [String: Any]) -> SyncRemoteProfile? {
    guard let syncId = dict.string("syncId") else { return nil }
    let owner = dict.dict("sharesWith").map { SyncRemoteProfile.SharedOwner(name: $0.string("name") ?? "", added: $0.bool("added") ?? false) }
    let removal = dict.dict("removal").flatMap { removal in
      removal.string("token").map { SyncRemoteProfile.Removal(ids: removal["ids"] as? [String] ?? [], names: removal["names"] as? [String] ?? [], token: $0) }
    }
    return SyncRemoteProfile(syncId: syncId, badge: badge(dict), sharesWith: owner, waiting: dict.bool("waiting") ?? false, removal: removal)
  }
}
