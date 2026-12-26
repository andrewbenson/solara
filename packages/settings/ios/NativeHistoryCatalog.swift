import AppKit
import SolaraCore
import Foundation
import ImageIO
import SolaraEngine
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI
import Synchronization

@MainActor
final class SolaraHistoryClient: EngineClient {
  enum Failure: Error {
    case invalidReply
    case profileNotLoaded
    case engine(String)
  }

  private var observing = false
  private var historyHandler: (@MainActor @Sendable (HistoryChange) -> Void)?

  func observeHistory(_ handler: @escaping @MainActor @Sendable (HistoryChange) -> Void) {
    historyHandler = handler
    installHistoryObserver()
  }

  private func installHistoryObserver() {
    guard !observing else { return }
    observing = true
    SolaraCoreEngineBridge.observe("history.changed") { [weak self] payload in
      nonisolated(unsafe) let payload = payload
      let deliver: @MainActor @Sendable () -> Void = {
        MainActor.assumeIsolated {
          guard let profile = payload["profile"] as? String else { return }
          let changes = payload["kind"] as? String == "batch" ? payload["changes"] as? [[String: Any]] ?? [] : [payload]
          for change in changes {
            guard let kind = change["kind"] as? String else { continue }
            switch kind {
            case "visit":
              guard let url = change["u"] as? String, let title = change["t"] as? String,
                let visits = change["n"] as? Int, let at = change["at"] as? Double else { continue }
              self?.historyHandler?(.visit(profile: profile, url: url, title: title, visits: visits, at: at))
            case "modified":
              let rows = (change["rows"] as? [[String: Any]] ?? []).compactMap { row -> HistoryModifiedRow? in
                guard let url = row["u"] as? String, let title = row["t"] as? String,
                  let visits = row["n"] as? Int else { return nil }
                return HistoryModifiedRow(url: url, title: title, visits: visits)
              }
              self?.historyHandler?(.modified(profile: profile, rows: rows))
            case "deleted":
              let all = change["all"] as? Bool ?? false
              let urls = change["urls"] as? [String] ?? []
              self?.historyHandler?(.deleted(profile: profile, all: all, urls: urls))
            default:
              break
            }
          }
        }
      }
      if Thread.isMainThread { MainActor.assumeIsolated { deliver() } } else { DispatchQueue.main.async(execute: deliver) }
    }
  }

  func observeBookmarks(_ handler: @escaping @MainActor @Sendable (String) -> Void) {
    SolaraCoreEngineBridge.observe("bookmarks.changed") { payload in
      nonisolated(unsafe) let payload = payload
      let deliver: @MainActor @Sendable () -> Void = {
        MainActor.assumeIsolated {
          if let profile = payload["profile"] as? String { handler(profile) }
        }
      }
      if Thread.isMainThread { MainActor.assumeIsolated { deliver() } } else { DispatchQueue.main.async(execute: deliver) }
    }
  }

  func deleteHistory(urls: [String], engineProfile: String) async throws {
    guard let store = NativeStoreHandle.store else { throw LibraryCommandError.historyUnavailable }
    let generation = NativeStoreHandle.ownershipGeneration
    let current: @MainActor @Sendable () -> Bool = {
      guard NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen, NativeStoreHandle.store === store,
        NativeStoreHandle.ownershipGeneration == generation, NativeProfileLoading.isLoaded(engineProfile) else { return false }
      let state = store.state
      return state.profiles.keys.contains { !Ids.isIncognitoProfile($0) && state.engineProfile($0).jsEquals(engineProfile) }
    }
    try await NativeLegacyHistory.withMutation(engine: engineProfile, isCurrent: current) {
      try NativeLegacyHistory.fence(store: store, engine: engineProfile, urls: Set(urls), since: nil)
      try await removeLibraryHistory(urls: urls, engineProfile: engineProfile, isCurrent: current)
    }
  }

  func removeLibraryHistory(urls: [String], engineProfile: String, isCurrent: () -> Bool) async throws {
    try await HistoryRemovalReceipt.remove(isCurrent: isCurrent) {
      _ = try await call("ac_history_delete_urls", profile: engineProfile, args: ["urls": urls])
    } awaitBackend: {
      try await historyBackendBarrier(engineProfile: engineProfile)
    }
  }

  func historyBackendBarrier(engineProfile: String) async throws {
    _ = try await queryHistoryPage(engineProfile: engineProfile, query: "", cursor: nil, after: nil, limit: 1)
  }

  func clearBrowsingData(engineProfile: String, types: [String], since: Double, completion: @escaping (Bool) -> Void) {
    guard NativeProfileLoading.isLoaded(engineProfile),
      let data = try? JSONSerialization.data(withJSONObject: ["types": types, "since": since]) else { return completion(false) }
    SolaraCoreEngineBridge.call("ac_browsing_data_clear", profile: engineProfile, args: String(decoding: data, as: UTF8.self)) { json in
      let receipt = try? JSONValue.parse(json)
      completion(receipt?["ok"] == .bool(true))
    }
  }

  func importHistory(rows: [HistoryImportRow], engineProfile: String) async throws {
    let values: [[String: Any]] = rows.map { ["u": $0.url, "t": $0.title, "n": $0.visits, "l": $0.lastVisit] }
    _ = try await call("ac_history_import", profile: engineProfile, args: ["rows": values])
  }

  func addHistoryVisits(pages: [HistoryVisitPage], toleranceMs: Double, engineProfile: String) async throws -> Int {
    let values: [[String: Any]] = pages.map { ["u": $0.url, "t": $0.title, "v": $0.visitTimes] }
    let data = try await call("ac_history_add", profile: engineProfile, args: ["pages": values, "toleranceMs": toleranceMs])
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], let added = object["added"] as? Int else { throw Failure.invalidReply }
    return added
  }

  func applyBookmarks(ops: [BookmarkOperation], engineProfile: String) async throws -> BookmarkApplyResult {
    #if DEBUG
      try await NativeBookmarkFaults.beforeApply(engine: engineProfile, ops: ops)
    #endif
    if NativeBookmarkOwner.current != nil {
      let values = try JSONValue.parse(JSONEncoder().encode(ops))
      let projected = (values.array ?? []).map { value -> JSONValue in
        var operation = value.object ?? [:]
        for key in ["t", "u", "key"] {
          if let text = operation[key]?.string { operation[key] = .string(BookmarkString.display(text)) }
        }
        return .object(operation)
      }
      let args: JSONValue = ["ops": .array(projected)]
      let reply = try await bookmarkCall("ac_bookmarks_apply", profile: engineProfile, args: args.text())
      let result = try JSONDecoder().decode(BookmarkApplyResult.self, from: Data(reply.text().utf8))
      #if DEBUG
        NativeBookmarkFaults.afterApply(engine: engineProfile, result: result)
      #endif
      return result
    }
    let values = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ops))
    let data = try await call("ac_bookmarks_apply", profile: engineProfile, args: ["ops": values])
    return try JSONDecoder().decode(BookmarkApplyResult.self, from: data)
  }

  func watchBookmarks(engineProfile: String) async throws {
    _ = try await call("ac_bookmarks_watch", profile: engineProfile)
  }

  func readBookmarks(engineProfile: String) async throws -> EngineBookmarkTree {
    #if DEBUG
      try await NativeBookmarkFaults.beforeRead(engine: engineProfile)
    #endif
    if NativeBookmarkOwner.current != nil {
      let reply = try await bookmarkCall("ac_bookmarks_tree", profile: engineProfile)
      return try JSONDecoder().decode(EngineBookmarkTree.self, from: Data(reply.text().utf8))
    }
    let data = try await call("ac_bookmarks_tree", profile: engineProfile)
    return try JSONDecoder().decode(EngineBookmarkTree.self, from: data)
  }

  func watchHistory(engineProfile: String) async throws {
    _ = try await call("ac_history_watch", profile: engineProfile)
  }

  func queryHistory(engineProfile: String, maxUrls: Int, maxVisits: Int) async throws -> [EngineHistoryRow] {
    let data = try await call("ac_history_query", profile: engineProfile, args: ["maxUrls": maxUrls, "maxVisits": maxVisits])
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let rows = object["entries"] as? [[String: Any]] else { throw Failure.invalidReply }
    return try rows.map { row in
      guard let url = row["u"] as? String, let title = row["t"] as? String,
        let visits = row["n"] as? Int, let times = row["v"] as? [Double] else { throw Failure.invalidReply }
      return EngineHistoryRow(url: url, title: title, visits: visits, visitTimes: times)
    }
  }

  var supportsHistoryPages: Bool { SolaraCoreEngineBridge.exports("ac_history_page") }

  func queryHistoryPage(engineProfile: String, query: String, cursor: String?, after: String?, limit: Int) async throws -> HistoryQueryPage {
    var args: [String: Any] = ["query": query, "limit": limit]
    if let cursor { args["cursor"] = cursor }
    if let after { args["after"] = after }
    let data = try await call("ac_history_page", profile: engineProfile, args: args)
    return try JSONDecoder().decode(HistoryQueryPage.self, from: data)
  }

  func queryImportedVisits(_ rows: [HistoryImportRow], engineProfile: String,
                           phase: HistoryImportLookup.Phase) async throws -> [HistoryQueryRow] {
    try await HistoryImportLookup.rows(rows, phase: phase) { cursor, after in
      try await queryHistoryPage(engineProfile: engineProfile, query: "", cursor: cursor, after: after, limit: 100)
    }
  }

  func storedFavicon(page: String, engineProfile: String) async throws -> Data? {
    let data = try await call("ac_favicons_get", profile: engineProfile, args: ["pages": [page], "size": 32])
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let pages = object["pages"] as? [String: [String: String]], let png = pages[page]?["png"] else { return nil }
    return Data(base64Encoded: png)
  }

  func fetchFavicon(page: String, source: String, engineProfile: String) async -> Data? {
    if source.hasPrefix("data:"), let comma = source.firstIndex(of: ",") {
      return validImageData(Data(base64Encoded: String(source[source.index(after: comma)...])))
    }
    if source.hasPrefix("file:"), let url = URL(string: source), url.isFileURL { return validImageData(try? Data(contentsOf: url)) }
    if source.hasPrefix("/") { return validImageData(try? Data(contentsOf: URL(fileURLWithPath: source))) }
    guard NativeProfileLoading.isLoaded(engineProfile), source.hasPrefix("https://") || source.hasPrefix("http://") else { return nil }
    return await withCheckedContinuation { continuation in
      SolaraCoreFavicons.fetch(source, page: page, profile: engineProfile, name: nil) { result in
        guard let uri = result?["uri"] as? String, let comma = uri.firstIndex(of: ",") else {
          continuation.resume(returning: nil)
          return
        }
        continuation.resume(returning: Data(base64Encoded: String(uri[uri.index(after: comma)...])))
      }
    }
  }

  private func validImageData(_ data: Data?) -> Data? {
    guard let data, ImageDecoding.isImage(data) else { return nil }
    return data
  }

  func bundledFavicon(page: String, dark: Bool) async -> Data? {
    guard let name = BundledSiteIcons.name(for: page, dark: dark),
      let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "site-icons") else { return nil }
    return try? Data(contentsOf: url)
  }

  func storeFavicon(page: String, source: String, data: Data, engineProfile: String) async throws {
    _ = try await call("ac_favicons_set", profile: engineProfile, args: ["page": page, "icon": source, "png": data.base64EncodedString()])
  }

  private func bookmarkCall(_ name: String, profile: String, args: String = "{}") async throws -> JSONValue {
    guard NativeProfileLoading.isLoaded(profile) else { throw Failure.profileNotLoaded }
    return try await withCheckedThrowingContinuation { continuation in
      SolaraCoreEngineBridge.call(name, profile: profile, args: args) { json in
        do {
          let reply = try JSONValue.parseBookmark(json)
          guard reply.object != nil else { throw Failure.invalidReply }
          if let error = reply["error"]?.string { throw Failure.engine(BookmarkString.display(error)) }
          continuation.resume(returning: reply)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  private func call(_ name: String, profile: String, args: [String: Any] = [:]) async throws -> Data {
    guard NativeProfileLoading.isLoaded(profile) else { throw Failure.profileNotLoaded }
    let body = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
    return try await withCheckedThrowingContinuation { continuation in
      SolaraCoreEngineBridge.call(name, profile: profile, args: body) { json in
        let data = Data(json.utf8)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
          continuation.resume(throwing: Failure.invalidReply)
          return
        }
        if let error = object["error"] as? String {
          continuation.resume(throwing: Failure.engine(error))
        } else {
          continuation.resume(returning: data)
        }
      }
    }
  }
}

@MainActor
enum NativeHistoryCatalog {
  static let client = SolaraHistoryClient()
  static let catalog: LibraryCatalog = makeCatalog()

  private static func makeCatalog() -> LibraryCatalog {
    NativeBookmarkLaunch.select()
    return LibraryCatalog(client: client, bookmarkAdmission: { try await NativeBookmarkLaunch.ensureReady() }, engineAdmission: { NativeProfileLoading.isLoaded($0) })
  }
  private static var lifecycle: Int?
  private static weak var boundStore: Store?
  private static var profileLifetimes: HistoryProfileLifetimes?

  private static func bindProfileLifetimes() {
    guard lifecycle == nil else { return }
    lifecycle = NativeStoreHandle.subscribeLifecycle {
      let store = WorkspaceWrites.store
      guard boundStore !== store || (store == nil && profileLifetimes != nil) else { return }
      profileLifetimes?.stop()
      profileLifetimes = nil
      boundStore = store
      if let store { profileLifetimes = HistoryProfileLifetimes(catalog: catalog, store: store) }
    }
  }

  static func favicon(page: String, source: String? = nil, profileId: String, dark: Bool) async -> NSImage? {
    if let state = NativeStoreHandle.store?.displayState, state.profiles[profileId] != nil, !Ids.isIncognitoProfile(profileId) {
      let engine = state.engineProfile(profileId)
      if !NativeProfileLoading.isLoaded(engine), let image = await NativeLaunchFavicons.image(page: page, source: source, engine: engine),
        let current = NativeStoreHandle.store?.displayState, current.profiles[profileId] != nil,
        current.engineProfile(profileId).utf16.elementsEqual(engine.utf16), !NativeProfileLoading.isLoaded(engine) { return image }
    }
    let profile = NativeStoreHandle.store?.displayState.engineProfile(profileId) ?? (profileId == "default" ? "" : profileId)
    guard let result = await catalog.favicons?.favicon(page: page, source: source, engineProfile: profile, appearance: dark) else { return nil }
    return await ImageDecoding.decoded(result.data)
  }

  static func faviconURI(page: String, source: String?, profileId: String, dark: Bool) async -> String? {
    guard let state = NativeStoreHandle.store?.displayState,
      state.profiles[profileId] != nil || state.windows.values.contains(where: { $0.profileId == profileId && $0.incognito }) else { return nil }
    let profile = state.engineProfile(profileId)
    let loaded = NativeProfileLoading.isLoaded(profile)
    if !loaded, let seeded = await launchFaviconURI(page: page, source: source, profileId: profileId, engine: profile) {
      return seeded
    }
    if let result = await catalog.favicons?.favicon(page: page, source: source, engineProfile: profile, appearance: dark) {
      return "data:image/png;base64," + result.data.base64EncodedString()
    }
    return await launchFaviconURI(page: page, source: source, profileId: profileId, engine: profile)
  }

  private static func launchFaviconURI(page: String, source: String?, profileId: String, engine: String) async -> String? {
    guard !Ids.isIncognitoProfile(profileId), let store = NativeStoreHandle.store,
      let uri = await NativeLaunchFavicons.uri(page: page, source: source, engine: engine),
      NativeStoreHandle.store === store, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen else { return nil }
    let current = store.displayState
    guard current.profiles[profileId] != nil, current.engineProfile(profileId).jsEquals(engine) else { return nil }
    return uri
  }

  static func cachedFaviconURIs(_ tabs: [Tab], state: BrowserState) -> [String: String] {
    guard let icons = catalog.favicons else { return [:] }
    var bytes = 0
    var uris: [String: String] = [:]
    var appearances: [String: Bool] = [:]
    for tab in tabs.prefix(LaunchPageTheme.iconLimit) {
      guard !Ids.isIncognitoProfile(tab.profileId) else { continue }
      let profile = state.engineProfile(tab.profileId)
      let dark = appearances[tab.profileId] ?? NativeLayoutAppearance(state: state, profileId: tab.profileId, incognito: false).dark
      appearances[tab.profileId] = dark
      guard let icon = icons.cachedFavicon(page: tab.url, source: tab.favicon, engineProfile: profile, appearance: dark),
        icon.data.count <= 12_000, bytes + icon.data.count <= 720_000,
        icon.data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { continue }
      bytes += icon.data.count
      uris[tab.id] = "data:image/png;base64," + icon.data.base64EncodedString()
    }
    return uris
  }

  static func devFaviconLookup(page: String, engineProfile: String) async -> [String: Any] {
    let result = await catalog.favicons?.favicon(page: page, engineProfile: engineProfile, appearance: false)
    return ["bytes": result?.data.count ?? 0, "source": result?.source ?? "missing"]
  }

  static func start(engineProfiles: [String]) async {
    guard let store = WorkspaceWrites.store else { return }
    NewTabSources.shared.asynchronous = true
    do { try await NativeBookmarkLaunch.ensureReady() } catch {
      guard NativeBookmarkOwner.bookmarksSelected else { return }
    }
    guard WorkspaceWrites.store === store else { return }
    bindProfileLifetimes()
    NativeHistoryHints.start(catalog: catalog)
    NewTabSources.shared.useHistoryCatalog(catalog)
    NewTabSources.shared.useBookmarkCatalog(catalog)
    let admitted: [String]
    if let state = NativeStoreHandle.store?.state {
      let live = state.profiles.keys.map { state.engineProfile($0) }
      admitted = engineProfiles.filter { engine in live.contains { $0.utf16.elementsEqual(engine.utf16) } }
    } else { admitted = engineProfiles }
    await catalog.start(engineProfiles: admitted)
  }

  static func command(kind: String, engineProfile: String, payload: [String: Any]) async throws -> Any {
    guard !engineProfile.hasPrefix("incognito:") else { throw SolaraHistoryClient.Failure.invalidReply }
    let data = try JSONSerialization.data(withJSONObject: payload)
    switch kind {
    case "deleteHistory":
      guard let urls = payload["urls"] as? [String] else { throw SolaraHistoryClient.Failure.invalidReply }
      guard !urls.isEmpty else { return NSNull() }
      try await ensureEngine(engineProfile)
      try await catalog.deleteHistory(urls: urls, engineProfile: engineProfile)
      return NSNull()
    case "importHistory":
      let rows = try JSONDecoder().decode(HistoryRowsPayload.self, from: data).rows
      guard !rows.isEmpty else { return NSNull() }
      try await ensureEngine(engineProfile)
      try await catalog.importHistory(rows: rows, engineProfile: engineProfile)
      return NSNull()
    case "addHistoryVisits":
      let input = try JSONDecoder().decode(HistoryVisitsPayload.self, from: data)
      guard !input.pages.isEmpty else { return 0 }
      try await ensureEngine(engineProfile)
      return try await catalog.addHistoryVisits(pages: input.pages, toleranceMs: input.toleranceMs, engineProfile: engineProfile)
    case "applyBookmarks":
      throw BookmarkCoordinatorError.ownershipUnavailable
    case "storeFavicon":
      guard let page = payload["page"] as? String, let source = payload["icon"] as? String,
        let png = payload["png"] as? String, let bytes = Data(base64Encoded: png) else { throw SolaraHistoryClient.Failure.invalidReply }
      guard NativeProfileLoading.isLoaded(engineProfile) else { return ["stored": false] }
      try await catalog.storeFavicon(page: page, source: source, data: bytes, engineProfile: engineProfile)
      return ["stored": true]
    default:
      throw SolaraHistoryClient.Failure.invalidReply
    }
  }

  static func ensureEngine(_ engine: String) async throws {
    let loaded = await withCheckedContinuation { continuation in
      SolaraCoreHost.ensureProfile(engine) { continuation.resume(returning: $0) }
    }
    guard loaded else { throw SolaraHistoryClient.Failure.profileNotLoaded }
  }

  private struct HistoryRowsPayload: Decodable { var rows: [HistoryImportRow] }
  private struct HistoryVisitsPayload: Decodable { var pages: [HistoryVisitPage]; var toleranceMs: Double }
  private struct BookmarkOpsPayload: Decodable { var ops: [BookmarkOperation] }

  static func bookmarksSnapshot(engineProfile: String) -> [String: Any] {
    let bookmarks = catalog.bookmarks(engineProfile: engineProfile)
    return ["count": bookmarks.urlCount, "ready": bookmarks.ready, "revision": bookmarks.revision]
  }

  static func snapshot(engineProfile: String) -> [String: Any] {
    let history = catalog.history(engineProfile: engineProfile)
    return [
      "count": history.entries.count,
      "ready": history.ready,
      "floor": history.floor.isFinite ? history.floor as Any : "-Infinity",
      "revision": history.revision,
    ]
  }
}



@MainActor
final class NativeLibraryWindowAdmission {
  private let store: Store
  private let workspaceWindow: String?
  private let focus: Int
  private let selection: Int
  private final class Lifetime: Sendable {
    let retired = Mutex(false)
  }

  private let lifetime = Lifetime()
  nonisolated(unsafe) private let observations: [any NSObjectProtocol]

  init(window: NSWindow, store: Store, workspaceWindow: String? = nil) {
    self.store = store
    self.workspaceWindow = workspaceWindow
    let stamp = store.workspaceActivationStamp(workspaceWindow ?? "")
    focus = stamp.focus
    selection = stamp.selection
    let lifetime = self.lifetime
    let center = NotificationCenter.default
    observations = [
      center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil) { [weak window] note in
        nonisolated(unsafe) let notedWindow = note.object as? NSWindow
        MainActor.assumeIsolated {
          guard let window, var next = notedWindow else { return }
          while let parent = next.sheetParent { next = parent }
          if next !== window { lifetime.retired.withLock { $0 = true } }
        }
      },
      center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { _ in
        lifetime.retired.withLock { $0 = true }
      },
      center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in
        lifetime.retired.withLock { $0 = true }
      },
    ]
  }

  deinit { observations.forEach(NotificationCenter.default.removeObserver) }

  var current: Bool {
    let stamp = store.workspaceActivationStamp(workspaceWindow ?? "")
    return !lifetime.retired.withLock { $0 } && focus == stamp.focus && selection == stamp.selection
  }
}

@MainActor
enum NativeLegacyHistory {
  private static let mutations = HistoryMutationAdmission()

  private static func document(_ engine: String) -> String {
    "history-removals-" + HistoryImportReceipts.identity(Data(engine.utf8)) + ".json"
  }

  private static func exclusions(_ engine: String) throws -> (String?, Set<String>) {
    let result = DocumentStore.readResult(document(engine))
    if result["failure"] != nil { throw LibraryCommandError.historyUnavailable }
    guard let text = result["contents"] else { return (nil, []) }
    return (text, Set(try JSONDecoder().decode([String].self, from: Data(text.utf8))))
  }

  static func read(_ name: String) throws -> String? {
    let result = DocumentStore.readResult(name)
    if result["failure"] != nil { throw LibraryCommandError.historyUnavailable }
    return result["contents"]
  }

  static func withMutation<T>(engine: String, migrating: Bool = false, isCurrent: @MainActor () -> Bool,
                              _ work: @MainActor () async throws -> T) async throws -> T {
    try await mutations.withMutation(engine: engine, migrating: migrating, isCurrent: isCurrent, work)
  }

  static func fence(store: Store, engine: String, urls: Set<String>?, since: Double?) throws {
    guard let contents = try read(LegacyHistoryMigration.sourceName) else { return }
    let canonical: (String) -> String? = { try? SolaraCoreEngineBridge.canonicalBookmarkURL($0) }
    let state = store.state
    let engineForProfile: (String) -> String? = { id in
      guard state.profiles[id] != nil, !Ids.isIncognitoProfile(id) else { return nil }
      return state.engineProfile(id)
    }
    if SolaraCoreHost.safeMode || store.config.safeMode {
      guard !LegacyHistoryDeletion.refuses(contents, engineProfile: engine, engineForProfile: engineForProfile,
        urls: urls, since: since, canonicalURL: canonical) else { throw LibraryCommandError.historyUnavailable }
      return
    }
    let keys = try LegacyHistoryDeletion.replayKeys(contents, engineProfile: engine, engineForProfile: engineForProfile,
      canonicalURL: canonical, urls: urls.map { Set($0.compactMap(canonical)) }, since: since)
    guard !keys.isEmpty else { return }
    let (old, excluded) = try exclusions(engine)
    guard !keys.isSubset(of: excluded) else { return }
    let next = try JSONEncoder().encode(keys.union(excluded).sorted())
    guard try DocumentStore.compareAndWrite(document(engine), expected: old.map { Data($0.utf8) },
      contents: String(decoding: next, as: UTF8.self), admitted: { true }) else {
      throw LibraryCommandError.historyUnavailable
    }
  }

  static func add(engine: String, pages: [HistoryVisitPage], admitted: LegacyHistoryMigration.Admission) async throws -> Bool {
    try await withMutation(engine: engine, migrating: true, isCurrent: { !Task.isCancelled }) {
      guard try admitted() else { return false }
      let (_, excluded) = try exclusions(engine)
      let filtered = LegacyHistoryDeletion.withoutDeletedVisits(pages, excluding: excluded) {
        try? SolaraCoreEngineBridge.canonicalBookmarkURL($0)
      }
      guard try admitted() else { return false }
      guard !filtered.isEmpty else { return true }
      let added = try await NativeHistoryCatalog.catalog.addHistoryVisits(pages: filtered,
        toleranceMs: LegacyHistoryMigration.toleranceMs, engineProfile: engine)
      if added > 0 { try await NativeHistoryCatalog.client.historyBackendBarrier(engineProfile: engine) }
      return true
    }
  }
}

@MainActor
struct NativeLibraryTarget {
  let store: Store
  let profile: String
  let engine: String
  private let owner: Int
  private let activationEpoch: Int

  init?(profile: String) {
    guard NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen, let store = NativeStoreHandle.store,
      let activationEpoch = WindowHost.workspaceActivationEpoch, store.state.profiles[profile] != nil,
      !Ids.isIncognitoProfile(profile) else { return nil }
    self.activationEpoch = activationEpoch
    let engine = store.state.engineProfile(profile)
    guard !Ids.isIncognitoProfile(engine) else { return nil }
    self.store = store
    self.profile = profile
    self.engine = engine
    owner = NativeStoreHandle.ownershipGeneration
  }

  var current: Bool {
    NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen && NativeStoreHandle.store === store
      && WindowHost.workspaceActivationEpoch == activationEpoch
      && NativeStoreHandle.ownershipGeneration == owner && store.state.profiles[profile] != nil
      && store.state.engineProfile(profile).utf16.elementsEqual(engine.utf16)
  }

  func remove(urls: [String], isCurrent: () -> Bool) async -> BrowsingDataResult {
    guard !urls.isEmpty, current, isCurrent() else { return .stale }
    let selected = Set(urls)
    if refusesLegacyHistory(urls: selected, since: nil) { return .legacyHistory }
    do {
      try await NativeHistoryCatalog.ensureEngine(engine)
      guard current, isCurrent() else { return .stale }
      return try await NativeLegacyHistory.withMutation(engine: engine, isCurrent: { current && isCurrent() }) {
        if refusesLegacyHistory(urls: selected, since: nil) { return .legacyHistory }
        try NativeLegacyHistory.fence(store: store, engine: engine, urls: selected, since: nil)
        try await NativeHistoryCatalog.client.removeLibraryHistory(urls: urls, engineProfile: engine) {
          current && isCurrent()
        }
        NativeHistoryCatalog.catalog.favicons?.invalidate(engineProfile: engine, pages: urls)
        return current && isCurrent() ? .completed : .stale
      }
    } catch {
      return current && isCurrent() ? .failed : .stale
    }
  }

  func clear(kinds: [BrowsingDataKind], since: Date?, isCurrent: () -> Bool) async -> BrowsingDataResult {
    guard !kinds.isEmpty, current, isCurrent() else { return .stale }
    let history = kinds.contains(.history)
    if history && refusesLegacyHistory(urls: nil, since: since) { return .legacyHistory }
    do {
      try await NativeHistoryCatalog.ensureEngine(engine)
      if history {
        return try await NativeLegacyHistory.withMutation(engine: engine, isCurrent: { current && isCurrent() }) {
          if refusesLegacyHistory(urls: nil, since: since) { return .legacyHistory }
          try NativeLegacyHistory.fence(store: store, engine: engine, urls: nil, since: since.map { ($0.timeIntervalSince1970 * 1000).rounded() })
          return await performClear(kinds: kinds, since: since)
        }
      }
    } catch { return current && isCurrent() ? .failed : .stale }
    guard current, isCurrent() else { return .stale }
    return await performClear(kinds: kinds, since: since)
  }

  private func performClear(kinds: [BrowsingDataKind], since: Date?) async -> BrowsingDataResult {
    let history = kinds.contains(.history)
    let types = kinds.map(\.rawValue)
    let from = since.map { ($0.timeIntervalSince1970 * 1000).rounded() } ?? 0
    let state = store.state
    let windowIds = history ? state.windows.values.compactMap { window in
      !window.incognito && state.engineProfile(window.profileId).utf16.elementsEqual(engine.utf16) ? window.id : nil
    } : []
    let cleared = await withCheckedContinuation { (receipt: CheckedContinuation<Bool, Never>) in
      let work = DispatchGroup()
      let chromiumCleared = Mutex(false)
      work.enter()
      NativeHistoryCatalog.client.clearBrowsingData(engineProfile: engine, types: types, since: from) { ok in
        chromiumCleared.withLock { $0 = ok }
        work.leave()
      }
      if kinds.contains(.siteData) || kinds.contains(.cache) {
        work.enter()
        SolaraCoreSettingsBridge.clearWebKitBrowsingData(profile: engine, types: types, since: from) { work.leave() }
      }
      work.notify(queue: .main) { receipt.resume(returning: chromiumCleared.withLock { $0 }) }
    }
    if history && cleared {
      NativeHistoryCatalog.catalog.favicons?.invalidate(engineProfile: engine)
      SolaraCoreServices.forgetHistoryPictures(profile: engine, windowIds: windowIds)
      NotificationCenter.default.post(name: Notification.Name("SolaraHistoryCleared"), object: nil)
    }
    return cleared ? .completed : .failed
  }

  private func refusesLegacyHistory(urls: Set<String>?, since: Date?) -> Bool {
    guard SolaraCoreHost.safeMode || store.config.safeMode else { return false }
    let result = DocumentStore.readResult("history.json")
    if result["failure"] != nil { return true }
    guard let contents = result["contents"] else { return false }
    let state = store.state
    return LegacyHistoryDeletion.refuses(contents, engineProfile: engine, engineForProfile: { id in
      guard state.profiles[id] != nil, !Ids.isIncognitoProfile(id) else { return nil }
      return state.engineProfile(id)
    }, urls: urls, since: since.map { ($0.timeIntervalSince1970 * 1000).rounded() },
      canonicalURL: { try? SolaraCoreEngineBridge.canonicalBookmarkURL($0) })
  }
}

@MainActor
enum NativeLaunchFavicons {
  private static var decoded: [String: NSImage] = [:]
  static let saved = Task.detached { () -> JSONValue? in
    guard let directory = try? DocumentStore.directoryURL(),
      let file = try? FileHandle(forReadingFrom: directory.appending(path: LaunchPageTheme.documentName)) else { return nil }
    defer { try? file.close() }
    guard let data = try? file.read(upToCount: LaunchPageTheme.documentLimit + 1), data.count <= LaunchPageTheme.documentLimit,
      let look = try? JSONValue.parse(data), look["version"] == 2,
      let favicons = look["favicons"], let images = favicons["images"]?.array, images.count <= LaunchPageTheme.iconLimit + 1,
      favicons["profiles"]?.object != nil else { return nil }
    return favicons
  }

  static func start() { _ = saved }

  static func uri(page: String, source: String?, engine: String) async -> String? {
    await candidates(page: page, source: source, engine: engine).first
  }

  private static func candidates(page: String, source: String?, engine: String) async -> [String] {
    guard !SolaraCoreHost.safeMode, let seed = await saved.value else { return [] }
    return [
      source.flatMap { LaunchPageTheme.seededFavicon(seed, engine: engine, key: $0, source: true)?.uri },
      LaunchPageTheme.seededFavicon(seed, engine: engine, key: TabPageModel.pageKey(page), source: false)?.uri,
    ].compactMap { $0 }
  }

  static func image(page: String, source: String?, engine: String) async -> NSImage? {
    for uri in await candidates(page: page, source: source, engine: engine) {
      if let image = decoded[uri] { return image }
      guard let data = Data(base64Encoded: String(uri.dropFirst("data:image/png;base64,".count))),
        let source = CGImageSourceCreateWithData(data as CFData, nil),
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        width > 0, width <= 256, height > 0, height <= 256,
        let image = await ImageDecoding.decoded(data, maxPixels: 256) else { continue }
      image.size = NSSize(width: CGFloat(width), height: CGFloat(height))
      if let raced = decoded[uri] { return raced }
      decoded[uri] = image
      return image
    }
    return nil
  }
}

#if SOLARA_PROBES
@MainActor
public enum PageLibraryRead {
  public static func bookmarks(windowId: String) -> [[String: Any]] {
    guard let state = NativeStoreHandle.store?.state, let window = state.windows[windowId] else { return [] }
    let snapshot = NativeHistoryCatalog.catalog.bookmarks(engineProfile: state.engineProfile(window.profileId))
    var result: [[String: Any]] = []
    for id in snapshot.nodes.keys.sorted().prefix(128) {
      guard let node = snapshot.nodes[id] else { continue }
      result.append(["id": node.id, "title": String(node.title.prefix(512)), "url": node.url ?? NSNull(),
        "parentId": node.parentId ?? NSNull(), "children": node.children ?? []])
    }
    return result
  }
}
#endif

@MainActor
public enum NativeHistorySync {
  public static func snapshot(_ engine: String) -> HistorySnapshot {
    guard NativeProfileLoading.isLoaded(engine) else { return HistorySnapshot() }
    return NativeHistoryCatalog.catalog.history(engineProfile: engine)
  }

  public static func add(_ engine: String, _ pages: [HistoryVisitPage], _ sameVisitMs: Double) async throws -> Int {
    try await NativeHistoryCatalog.catalog.addHistoryVisits(pages: pages, toleranceMs: sameVisitMs, engineProfile: engine)
  }

  public static func delete(_ engine: String, _ urls: [String]) async throws {
    try await NativeHistoryCatalog.catalog.deleteHistory(urls: urls, engineProfile: engine)
  }
}
