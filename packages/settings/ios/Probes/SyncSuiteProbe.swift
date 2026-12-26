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
    if action == "rekey", env["SOLARA_REKEY_FIXTURE"] == "1", env["SOLARA_TEST_REAUTH"] == "granted",
      let root = env["SOLARA_DATA_DIR"] {
      return try await rekey(args, store: store, root: root)
    }
    let profile = Settings.defaultProfileID
    switch action {
    case "create":
      let error = await SyncDriver.createFromSettings(folder: folder, inspectionID: nil)
      return ["ok": error == nil, "error": error as Any? ?? NSNull()]
    case "reviewFolderMove":
      let review = try await SyncDriver.reviewSyncFolderMove()
      return ["eligible": review != nil, "devices": (review?.devices ?? []).map {
        ["id": $0.id, "name": $0.name, "version": $0.version as Any? ?? NSNull()]
      }]
    case "moveFolder":
      guard env["SOLARA_SYNC_CONTAINER_DOCUMENTS"] != nil,
        let review = try await SyncDriver.reviewSyncFolderMove() else { return ["ok": false] }
      let error = await SyncDriver.moveSyncFolder(installation: review.installation)
      return ["ok": error == nil, "error": error as Any? ?? NSNull()]
    case "stop":
      guard let installation = SyncDriver.presentation?["installation"] as? String, let deleteData = args["deleteData"] as? Bool else { return ["ok": false] }
      return ["ok": await SyncDriver.stopFromSettings(deleteData: deleteData, installation: installation)]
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
      let presentation = SyncDriver.presentation ?? [:]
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
      guard name == "state" || name == "offers" || extensions.contains(id) else { return ["error": "unknown extension fixture"] }
      if name == "offers" { return ["ids": NativeExtensionOffers.shared.list("", store: store)] }
      if name == "dismiss" {
        NativeExtensionOffers.shared.dismiss(id, engine: "", store: store)
        return ["ok": true]
      }
      if ["state", "apply"].contains(name) {
        let payload: [String: Any]? = name == "state" ? nil : ["id": id, "record": ["on": true, "inc": false, "pin": false]]
        let serialized = try payload.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        let operation = name == "state" ? "ac_extensions_sync_state" : "ac_extensions_sync_apply"
        let text: String = await withCheckedContinuation { reply in
          SolaraCoreEngineBridge.call(operation, profile: "", args: serialized) { reply.resume(returning: $0) }
        }
        return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
      }
      if name == "accept" || name == "cancel" {
        guard let receipt = NativeExtensionSheets.dev("read", nil, nil)?["requestId"] as? String else { return ["accepted": false] }
        return ["accepted": NativeExtensionSheets.dev(name, receipt, nil)?["answered"] as? Bool == true]
      }
      let ok: Bool = await withCheckedContinuation { reply in
        switch name {
        case "enabled":
          SolaraCoreServices.setExtension(id, enabled: args["value"] as? Bool == true, profile: "") { reply.resume(returning: $0["ok"] as? Bool == true) }
        case "pinned", "incognito":
          SolaraCoreServices.configureExtension(id, profile: "", options: [name: args["value"] as? Bool == true]) { reply.resume(returning: $0["ok"] as? Bool == true) }
        case "uninstall":
          SolaraCoreServices.uninstallExtension(id, profile: "") { reply.resume(returning: $0["ok"] as? Bool == true) }
        default: reply.resume(returning: false)
        }
      }
      return ["ok": ok]
    case "passwords", "savePassword", "replacePassword", "deletePassword":
      return await passwordFixture(action, args)
    case "folderEvidence":
      return try await SyncDriver.driverFolderEvidence(args["scope"] as? String ?? "")
    default:
      return ["error": "unknown sync suite action"]
    }
  }

  private static func rekey(_ args: [String: Any], store: Store, root: String) async throws -> [String: Any] {
    guard let window = store.state.windowOrder.first else { return ["error": "notReady"] }
    let profiles = store.state.profileOrder.map { ["id": $0, "name": store.state.profiles[$0]?.name ?? ""] }
    if args["method"] as? String == "view" { return ["window": window, "profiles": profiles] }
    guard let id = args["profile"] as? String, store.state.profiles[id] != nil else { return ["error": "unknown profile"] }
    let profile = id == "default" ? "" : id
    let passwords = PasswordsAdapter()
    let autofill = AutofillAdapter()
    func digest(_ value: String) -> String {
      SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func engine(_ start: (@escaping @Sendable ([String: Any]) -> Void) -> Void) async throws -> [String: Any] {
      let data = await EngineCalls.result(start) { try? JSONSerialization.data(withJSONObject: $0) }
      guard let data, let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
      return result
    }
    switch args["method"] as? String {
    case "open":
      guard let url = args["url"] as? String, URL(string: url)?.host == "127.0.0.1" else { return ["error": "invalid page"] }
      _ = try store.dispatch(Command("switchProfile", [.string(window), .string(id)]), origin: .native)
      let tab = try store.dispatch(Command("newTab", [.string(window), ["url": .string(url), "profileId": .string(id)]]), origin: .native)
      guard let selected = tab.result?.string else { return ["error": "no tab"] }
      _ = try store.dispatch(Command("activate", [.string(selected)]), origin: .native)
      return ["ok": true]
    case "plant":
      guard let origin = args["origin"] as? String, URL(string: origin)?.host == "127.0.0.1",
        let entries = args["passwords"] as? [[String: String]], let cards = args["cards"] as? [[String: String]] else { return ["error": "invalid fixture"] }
      for entry in entries {
        guard let user = entry["username"], let value = entry["password"],
          await passwords.savePassword(profile: profile, origin: origin, username: user, password: value) else { return ["error": "save password"] }
      }
      for var card in cards {
        let number = card.removeValue(forKey: "number")
        let saved = try await engine { done in SolaraCoreServices.saveCard(card, number: number, profile: profile) { done($0) } }
        guard saved["id"] != nil else { return ["error": "save card"] }
      }
      if args["disableExtension"] as? Bool == true {
        let directory = URL(fileURLWithPath: root).appendingPathComponent("extension")
        guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path else { return ["error": "invalid extension path"] }
        _ = try await engine { done in SolaraCoreServices.installExtension(path: directory.path, profile: profile) { done($0) } }
        let listed = try await engine { done in SolaraCoreServices.listExtensions(profile: profile) { done($0) } }
        guard let items = listed["extensions"] as? [[String: Any]],
          let ext = items.first(where: { $0["name"] as? String == "SolaraCore spike extension" })?["id"] as? String else { return ["error": "install extension"] }
        let changed = try await engine { done in SolaraCoreServices.setExtension(ext, enabled: false, profile: profile) { done($0) } }
        guard changed["ok"] as? Bool == true else { return ["error": "disable extension"] }
        return ["extensionId": ext]
      }
      return ["ok": true]
    case "syncRead":
      return ["items": await SyncDriver.rekeyFixtureDigests(profile) as Any? ?? NSNull()]
    case "read":
      _ = await passwords.unlockPasswords(profile: profile)
      var logins: [[String: String]] = []
      for entry in await passwords.listPasswords(profile: profile) {
        guard URL(string: entry.origin)?.host == "127.0.0.1" else { return ["error": "unexpected credential origin"] }
        let value = await passwords.password(profile: profile, origin: entry.origin, username: entry.username)
        logins.append(["username": entry.username, "digest": value.map(digest) ?? ""])
      }
      var cards: [[String: String]] = []
      for card in await autofill.cards(profile: profile) {
        let number = await autofill.revealCardNumber(card.id, profile: profile)
        cards.append(["name": card.name ?? "", "digest": number.map(digest) ?? ""])
      }
      let engines = try await engine { done in SolaraCoreServices.searchEngineList(profile: profile) { done($0) } }
      let listed = try await engine { done in SolaraCoreServices.listExtensions(profile: profile) { done($0) } }
      let items = (listed["extensions"] as? [[String: Any]] ?? []).map { ["id": $0["id"] ?? "", "enabled": $0["enabled"] ?? false] }
      let text: String = await withCheckedContinuation { reply in
        SolaraCoreEngineBridge.call("ac_history_query", profile: profile, args: #"{"maxUrls":200,"maxVisits":5}"#) { reply.resume(returning: $0) }
      }
      let history = try JSONValue.parse(text)["entries"]?.array?.compactMap { $0["u"]?.string } ?? []
      return ["passwords": logins, "cards": cards, "extensions": items, "engines": engines, "history": history]
    default: return ["error": "invalid fixture action"]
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
        } else if action == "replacePassword" {
          guard let expected = args["expected"] as? String, let secret = args["secret"] as? String else {
            return reply.resume(returning: ["ok": false])
          }
          SolaraCoreServices.replaceSyncedPassword(profile: "", origin: origin, username: username, expected: expected, replacement: secret) {
            reply.resume(returning: ["ok": $0["ok"] as? Bool == true])
          }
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
