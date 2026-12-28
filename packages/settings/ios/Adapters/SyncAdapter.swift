import AppKit
import Foundation
import SolaraStore
import SolaraUI
import SolaraSyncAdapter

@MainActor
final class SyncAdapter: SyncServices, SyncCreationServices {
  static var nativeInstallationEnabled: Bool { SyncDriver.nativeInstallationEnabled }
  private static let unavailable = SyncState(status: .unavailable, enabled: false, folder: nil)

  func invalidatePairing(_ reason: String) { PairingServices.shared.invalidateForSyncSettings(reason) }

  func currentSyncState() async -> SyncState {
    Self.state(SyncDriver.presentation) ?? Self.unavailable
  }

  func syncStateUpdates() -> AsyncStream<SyncState> {
    let updates = SyncDriver.presentationUpdates()
    let (stream, continuation) = AsyncStream<SyncState>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let ownership = OwnedStoreStartup()
    ownership.install { store, isCurrent in
      let subscription = store.subscribe { commit in
        guard !commit.changes.profiles.isEmpty || commit.changes.lists.contains("profileOrder") ||
          ExtensionPresentation.focusedProfileChange(commit, from: nil) != nil else { return }
        Task { @MainActor in
          guard isCurrent() else { return }
          continuation.yield(Self.state(SyncDriver.presentation) ?? Self.unavailable)
        }
      }
      continuation.yield(Self.state(SyncDriver.presentation) ?? Self.unavailable)
      return {
        store.unsubscribe(subscription)
        continuation.yield(Self.state(SyncDriver.presentation) ?? Self.unavailable)
      }
    }
    let task = Task {
      for await _ in updates {
        continuation.yield(Self.state(SyncDriver.presentation) ?? Self.unavailable)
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
    return await SyncDriver.chooseSyncFolder()
  }

  func turnOnSync(folder: String) async -> String? {
    PairingServices.shared.invalidate("rekey")
    return await SyncDriver.createFromSettings(folder: folder, inspectionID: nil)
  }

  func inspectSyncCreation(folder: String) async -> SyncCreationInspection {
    let result = await SyncDriver.inspectSyncCreation(folder)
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
    return await SyncDriver.createFromSettings(folder: folder, inspectionID: inspectionID)
  }

  func enterRecoveryPhrase(folder: String, text: String) async -> SyncPhraseResult {
    PairingServices.shared.invalidate("rekey")
    return Self.phraseResult(await SyncDriver.recoverFromSettings(folder: folder, phrase: text))
  }

  func stopSync(deleteData: Bool, installation: String) async -> SyncStopResult {
    guard SyncDriver.settingsInstallation(installation) != nil else { return .refused }
    PairingServices.shared.invalidateForSyncSettings("stop")
    let result = await SyncDriver.stopFromSettingsResult(deleteData: deleteData, installation: installation)
    return SyncStopResult(rawValue: result.rawValue) ?? .refused
  }

  func revealSyncDeletion(_ notice: SyncDeleteNotice) async {
    await SyncDriver.revealSyncDeletion(id: notice.id)
  }

  func dismissSyncDeletion(id: String) {
    SyncDriver.dismissSyncDeletion(id: id)
  }

  func retrySyncDeletion(id: String) async {
    await SyncDriver.retrySyncDeletion(id: id)
  }

  func syncNow() async {
    await SyncDriver.syncNowFromSettings()
  }

  func setTypeSynced(_ type: SyncDataType, _ on: Bool) {
    Task { _ = await SyncDriver.setTypeFromSettings(type.rawValue, enabled: on) }
  }

  func setProfileSynced(_ profileId: String, _ on: Bool) {
    Task { _ = await SyncDriver.setProfileFromSettings(profileId, enabled: on) }
  }

  func addRemoteProfile(_ syncId: String) {
    Task { _ = await SyncDriver.addFromSettings(syncId) }
  }
  func removeRemoteProfile(_ syncId: String, token: String, installation: String?) async -> Bool {
    guard let installation, SyncDriver.settingsInstallation(installation) != nil else { return false }
    return SyncDriver.removeFromSettings(syncId, token: token, installation: installation)
  }

  func resolveHeldPasswords(_ profileId: String, restore: Bool) {
    Task { await SyncDriver.resolveHeldFromSettings(profileId, restore: restore) }
  }

  func folderInfo(path: String?) async -> SyncFolderInfo? {
    let info = await SyncDriver.folderDetailsForSettings(path)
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
    let info = await SyncDriver.folderDetailsForSettings(nil, joining: true)
    guard let path = info.string("path") else { return nil }
    let label = info.bool("container") == true ? "iCloud Drive › Solara" :
      info.bool("inICloud") == true ? "iCloud Drive › Solara Sync" : path
    return (URL(fileURLWithPath: path, isDirectory: true), label)
  }

  func canMoveSyncFolder() async -> Bool { await SyncDriver.canMoveSyncFolder() }

  func reviewSyncFolderMove() async throws -> SyncFolderMoveReview? {
    guard let review = try await SyncDriver.reviewSyncFolderMove() else { return nil }
    return SyncFolderMoveReview(installation: review.installation, devices: review.devices.map {
      .init(id: $0.id, name: $0.name, version: $0.version)
    })
  }

  func moveSyncFolder(installation: String) async -> String? {
    return await SyncDriver.moveSyncFolder(installation: installation)
  }

  func recoveryWords() async -> [String]? { await SyncDriver.recoveryWordsFromSettings() }

  func phraseUnavailable() async -> String? { SyncDriver.phraseUnavailableFromSettings() }

  func recoveryQRCode() async -> Data? { await SyncDriver.recoveryQRFromSettings() }

  func recoveryKitPreview(width: Double) async -> Data? { SyncDriver.recoveryPreviewFromSettings(width: width) }

  func saveRecoveryKit(_ format: SyncKitFormat) async -> String? { await SyncDriver.saveRecoveryKitFromSettings(format.rawValue) }

  func copyRecoveryKit() async { SyncDriver.copyRecoveryKitFromSettings() }

  func shareRecoveryKit() async { SyncDriver.shareRecoveryKitFromSettings() }

  func copyRecoveryPhrase() async { SyncDriver.copyRecoveryPhraseFromSettings() }

  func revealFolder(_ path: String) async { SyncDriver.revealSyncFolder(path) }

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
    var result = SyncState(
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
    if let store = WorkspaceWrites.store {
      let profile = ExtensionPresentation.focusedProfile(in: store.state)
      result.showPasswordConflicts(for: profile) { SyncDriver.passwordConflictSites(profile: profile, installation: $0) }
    }
    return result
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
