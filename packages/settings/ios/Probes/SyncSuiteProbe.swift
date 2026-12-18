#if DEBUG
import AppKit
import CryptoKit
import Foundation
import SolaraCore
import SolaraModel
import SolaraStore
import SolaraSyncAdapter

@MainActor
public enum SyncSuiteProbe {
  private static let extensions = Set(["hkgfoiooedgoejojocmhlaklaeopbecg", "aapbdbdomjkkjkaonfhkkikfgjllcleb"])
  private static let workspace = Set(["newTab", "closeTab", "settleNewTab", "pinTabs", "placeTabs", "groupTabs",
    "updateGroup", "createProfile", "updateProfile", "updateSettings", "createWindow", "moveTabsToWindow", "closeWindow",
    "windowOffers", "openSyncedWindow", "foldSyncedWindow", "setWindowSync", "renameSyncedWindow", "reopenClosedWindow", "setWindowSidebar"])
  private static let bookmarks = Set(["addBookmark", "addBookmarkFolder", "removeBookmark", "updateBookmark", "moveBookmark"])

  public static func run(_ action: String, _ args: [String: Any]) async throws -> [String: Any] {
    let env = ProcessInfo.processInfo.environment
    guard SolaraCoreTestHooksAllowed(), env["SOLARA_BACKGROUND"] == "1",
      let folder = env["SOLARA_SYNC_DEFAULT_FOLDER"], env["SOLARA_DATA_DIR"]?.isEmpty == false,
      let store = NativeStoreHandle.store else { return ["error": "notReady"] }
    let profile = Settings.defaultProfileID
    switch action {
    case "create":
      let error = await SyncModule.createFromSettings(folder: folder, inspectionID: nil)
      return ["ok": error == nil, "error": error as Any? ?? NSNull()]
    case "reviewFolderMove":
      let review = try await SyncModule.reviewSyncFolderMove()
      return ["eligible": review != nil, "devices": (review?.devices ?? []).map {
        ["id": $0.id, "name": $0.name, "version": $0.version as Any? ?? NSNull()]
      }]
    case "moveFolder":
      guard env["SOLARA_SYNC_CONTAINER_DOCUMENTS"] != nil,
        let review = try await SyncModule.reviewSyncFolderMove() else { return ["ok": false] }
      let error = await SyncModule.moveSyncFolder(installation: review.installation)
      return ["ok": error == nil, "error": error as Any? ?? NSNull()]
    case "stop":
      guard let installation = SyncModule.presentation?["installation"] as? String, let deleteData = args["deleteData"] as? Bool else { return ["ok": false] }
      return ["ok": await SyncModule.stopFromSettings(deleteData: deleteData, installation: installation)]
    case "workspace":
      guard let method = args["method"] as? String, workspace.contains(method),
        let raw = args["parameters"] as? [Any] else { return ["error": "invalid command"] }
      let input = try JSONValue.parse(String(decoding: JSONSerialization.data(withJSONObject: raw), as: UTF8.self)).array ?? []
      let before = store.state
      let outcome = try store.dispatch(Command(method, input), origin: .native)
      if ["createWindow", "openSyncedWindow", "foldSyncedWindow", "closeWindow", "reopenClosedWindow"].contains(method) {
        NativeWorkspaceCommands.materializeChanges(before: before, after: store.state)
      }
      return ["result": project(outcome.result)]
    case "bookmarks":
      guard let method = args["method"] as? String, bookmarks.contains(method),
        let raw = args["parameters"] as? [Any] else { return ["error": "invalid bookmark command"] }
      let input = try JSONValue.parse(String(decoding: JSONSerialization.data(withJSONObject: raw), as: UTF8.self))
      let binding = try NativeBookmarkWriter.binding(profile: profile)
      guard let engine = binding["engine"] as? String, let generation = binding["generation"] as? String else { return ["error": "bookmarks not ready"] }
      let mutations: JSONValue = [["method": .string(method), "args": input]]
      let result = try await NativeBookmarkWriter.submit(profile: profile, mutationsJSON: mutations.text(), engine: engine,
        generation: generation, requestID: UUID().uuidString, includeDocument: false)
      return result
    case "view":
      let state = store.state
      let bookmark = try? NativeBookmarkWriter.snapshot(profile: profile)
      let presentation = SyncModule.presentation ?? [:]
      let tabRows: [[String: Any]] = state.tabs.values.map {
        ["id": $0.id, "url": $0.url, "pinnedUrl": $0.pinnedUrl as Any? ?? NSNull(), "pinned": $0.pinned,
         "row": $0.pinnedAsRow == true, "unloaded": $0.unloaded == true]
      }
      let groups: [[String: Any]] = state.groups.values.filter(\.pinned).map { ["id": $0.id, "name": $0.name,
        "urls": $0.tabIds.compactMap { state.tabs[$0]?.url }] }
      let settings = state.settings.json
      let settingNames = ["appearance", "searchEngine", "showFullUrl", "cleanUpInactiveTabsAfterHours", "syncedWindowClose"]
      let syncNames = ["status", "enabled", "error", "pending", "types", "devices", "remoteTabRecords", "deviceId", "folder"]
      return ["bookmarks": bookmark?["document"] ?? NSNull(), "bookmarksReady": bookmark?["ready"] ?? false,
        "window": state.windowOrder.first as Any? ?? NSNull(), "windowIds": state.windowOrder,
        "active": state.windowOrder.first.flatMap { state.activeTabId($0) } as Any? ?? NSNull(),
        "tabs": tabRows, "groups": groups, "profile": project(state.profiles[profile].map { .object($0.json) }),
        "settings": Dictionary(uniqueKeysWithValues: settingNames.map { ($0, project(settings[$0])) }),
        "sync": presentation.filter { syncNames.contains($0.key) }]
    case "closeSheet":
      guard let window = args["windowId"] as? String, let button = args["button"] as? Int else { return ["ok": false] }
      return await NativeWorkspaceCommands.devSyncedCloseSheet(window, button: button, suppress: args["suppress"] as? Bool == true)
    case "closeAlertSnapshots":
      guard let root = env["SOLARA_DATA_DIR"] else { return ["ok": false] }
      return ["ok": NativeSyncedWindows.closeAlertSnapshot(store: store, directory: URL(fileURLWithPath: root, isDirectory: true))]
    case "windowOfferSnapshots":
      guard let root = env["SOLARA_DATA_DIR"] else { return ["ok": false] }
      return ["ok": NativeSyncedWindows.snapshot(store: store, directory: URL(fileURLWithPath: root, isDirectory: true))]
    case "menu":
      guard let id = store.state.windowOrder.first else { return [:] }
      return ["menu": project(NativeSidebarMenus.devSyncedDevicesMenu(id))]
    case "deleteHistory":
      guard let url = args["url"] as? String, URL(string: url)?.host == "127.0.0.1" else { return ["error": "invalid history fixture"] }
      try await SolaraHistoryClient().deleteHistory(urls: [url], engineProfile: "")
      return ["ok": true]
    case "history":
      let text: String = await withCheckedContinuation { reply in
        SolaraCoreEngineBridge.call("ac_history_query", profile: "", args: nil) { reply.resume(returning: $0) }
      }
      let document = try JSONValue.parse(text)
      return ["entries": project(document["entries"] ?? .array([]))]
    case "extensions":
      let name = args["method"] as? String ?? ""
      let id = args["id"] as? String ?? ""
      guard name == "state" || extensions.contains(id) else { return ["error": "unknown extension fixture"] }
      if ["state", "apply"].contains(name) {
        let payload: [String: Any]? = name == "state" ? nil : ["id": id, "record": ["on": true, "inc": false, "pin": false]]
        let serialized = try payload.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        let operation = name == "state" ? "ac_extensions_sync_state" : "ac_extensions_sync_apply"
        let text: String = await withCheckedContinuation { reply in
          SolaraCoreEngineBridge.call(operation, profile: "", args: serialized) { reply.resume(returning: $0) }
        }
        return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
      }
      if name == "accept" {
        guard let receipt = NativeExtensionSheets.dev("read", nil, nil)?["requestId"] as? String else { return ["accepted": false] }
        return ["accepted": NativeExtensionSheets.dev("accept", receipt, nil)?["answered"] as? Bool == true]
      }
      let ok: Bool = await withCheckedContinuation { reply in
        switch name {
        case "enabled":
          SolaraCoreServices.setExtension(id, enabled: args["value"] as? Bool == true, profile: "") { reply.resume(returning: $0["ok"] as? Bool == true) }
        case "pinned":
          SolaraCoreServices.configureExtension(id, profile: "", options: ["pinned": args["value"] as? Bool == true]) { reply.resume(returning: $0["ok"] as? Bool == true) }
        case "uninstall":
          SolaraCoreServices.uninstallExtension(id, profile: "") { reply.resume(returning: $0["ok"] as? Bool == true) }
        default: reply.resume(returning: false)
        }
      }
      return ["ok": ok]
    case "passwords", "savePassword", "deletePassword":
      return await passwordFixture(action, args)
    case "folderEvidence":
      return try await SyncModule.driverFolderEvidence(args["scope"] as? String ?? "")
    default:
      return ["error": "unknown sync suite action"]
    }
  }

  private static func project(_ value: JSONValue?) -> Any {
    guard let value else { return NSNull() }
    return (try? JSONSerialization.jsonObject(with: Data(value.text().utf8), options: .fragmentsAllowed)) ?? NSNull()
  }

  private static func passwordFixture(_ action: String, _ args: [String: Any]) async -> [String: Any] {
    func fixture(_ value: String) -> Bool {
      guard let url = URL(string: value), url.scheme == "https", let host = url.host else { return false }
      return host.hasSuffix(".example") || host.hasSuffix(".invalid")
    }
    if action != "passwords" {
      guard let origin = args["origin"] as? String, fixture(origin), let username = args["username"] as? String else { return ["ok": false] }
      return await withCheckedContinuation { reply in
        if action == "deletePassword" {
          SolaraCoreServices.deletePassword(profile: "", origin: origin, username: username) { reply.resume(returning: ["ok": $0["ok"] as? Bool == true]) }
        } else if let secret = args["secret"] as? String {
          SolaraCoreServices.savePassword(profile: "", origin: origin, username: username, password: secret) { reply.resume(returning: ["ok": $0["ok"] as? Bool == true]) }
        } else { reply.resume(returning: ["ok": false]) }
      }
    }
    let rows: [(String?, String?)] = await withCheckedContinuation { reply in
      SolaraCoreServices.listPasswords(profile: "") {
        let values = $0["passwords"] as? [[String: Any]] ?? []
        reply.resume(returning: values.map { ($0["origin"] as? String, $0["username"] as? String) })
      }
    }
    var evidence: [[String: String]] = []
    for (candidate, user) in rows {
      guard let origin = candidate, fixture(origin), let username = user else { return ["error": "unexpected scope"] }
      let secret: String? = await withCheckedContinuation { reply in
        SolaraCoreServices.password(profile: "", origin: origin, username: username) { reply.resume(returning: $0["password"] as? String) }
      }
      let realm = origin.hasSuffix("/") ? String(origin.dropLast()) : origin
      let digest = secret.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() } ?? ""
      evidence.append(["origin": realm, "username": username, "digest": digest])
    }
    return ["items": evidence]
  }
}
#endif
