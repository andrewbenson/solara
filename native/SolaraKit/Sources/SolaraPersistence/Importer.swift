import Foundation
import SolaraModel
import SolaraStore

public struct ImportResult: Sendable {
  public var state: BrowserState
  public var memory: StoreMemory
  public var persisted: PersistedState
  public var meta: [String: String]
  public var notes: [String]
  public var refusal: String?
}

public struct ImportRefused: Error, CustomStringConvertible {
  public let reason: String
  public var description: String { "the native store refused to import: \(reason)" }
}

public struct LoadContext: Sendable {
  public var env: WebAddressing
  public var config: StoreConfig
  public var memory: StoreMemory
  public var now: Double

  public init(env: WebAddressing = PlainWebAddressing(), config: StoreConfig = StoreConfig(), memory: StoreMemory, now: Double) {
    self.env = env
    self.config = config
    self.memory = memory
    self.now = now
  }

  func session() -> Session {
    Session(state: BrowserState(), memory: memory, env: env, config: config, now: now)
  }
}

public enum Importer {
  static func keepLaunchBackdrop(_ state: inout BrowserState, from session: JSONValue?) {
    if let stored = session?["launchBackdrop"], state.caches.launchBackdrop.isNull { state.caches.launchBackdrop = stored }
  }

  static func counts(_ session: JSONValue?) -> [String: Int] {
    let object = session?.object ?? [:]
    func count(_ key: String) -> Int { object[key]?.array?.count ?? object[key]?.object?.count ?? 0 }
    return [
      "profiles": count("profiles"), "windows": count("windows"), "tabs": count("tabs"), "groups": count("groups"), "splits": count("splits"),
      "closedTabs": count("closedTabs"), "closedWindows": count("closedWindows"), "closedGroups": count("closedGroups"),
      "deletedGroups": count("deletedGroups"), "cleanedTabs": count("cleanedTabs"), "parkedPins": count("parkedPins"),
    ]
  }

  static func counts(_ state: BrowserState, _ doc: SessionDocument) -> [String: Int] {
    [
      "profiles": doc.profiles.count, "windows": doc.windows.count, "tabs": doc.tabs.count, "groups": doc.groups.count, "splits": doc.splits.count,
      "closedTabs": doc.closedTabs.count, "closedWindows": doc.closedWindows.count, "closedGroups": doc.closedGroups.count,
      "deletedGroups": doc.deletedGroups.count, "cleanedTabs": doc.cleanedTabs.count, "parkedPins": doc.parkedPins.count,
    ]
  }

  static func ids(_ session: JSONValue?, _ key: String) -> [String] {
    guard let value = session?[key] else { return [] }
    if let list = value.array { return list.compactMap { $0["id"]?.string } }
    return value.object?.keys ?? []
  }

  static let checkedCounts = ["profiles", "windows", "tabs", "groups", "splits", "closedTabs", "closedWindows", "closedGroups", "deletedGroups", "cleanedTabs"]

  static func readableCounts(_ session: JSONValue?) -> [String: Int] {
    var out: [String: Int] = [:]
    for key in checkedCounts {
      let value = session?[key]
      let items = value?.array ?? value?.object?.values ?? []
      out[key] = items.filter { $0.object != nil }.count
    }
    return out
  }

  static func sessionIdentifierFailure(_ session: JSONValue?) -> String? {
    func hasNull(_ text: String) -> Bool { text.utf8.contains(0) }
    let keyed = ["settings", "profiles", "windows", "tabs", "groups", "splits", "parkedPins", "pinChoices", "pinSync"]
    if keyed.contains(where: { session?[$0]?.object?.keys.contains(where: hasNull) == true }) {
      return "session.json has an identifier containing a null code unit"
    }
    let records = ["profiles", "windows", "tabs", "groups", "splits"] + WorkspaceRows.archiveKinds
    for kind in records {
      let items = session?[kind]?.array ?? session?[kind]?.object?.values ?? []
      if items.contains(where: { item in
        ["id", "profileId", "windowId"].contains { item[$0]?.string.map(hasNull) == true }
      }) {
        return "session.json has an identifier containing a null code unit"
      }
    }
    return nil
  }

  static let unrepresentableIdentifier = "session.json has an unpaired UTF-16 surrogate in an identifier"
  static let unrepresentableKey = "session.json has an unpaired UTF-16 surrogate in an object key"

  static func sessionText(_ session: JSONValue) throws -> (JSONValue, Int) {
    guard session.containsOpaqueUTF16, var document = session.object else { return (session, 0) }
    var repaired = 0

    func checkIdentifiers(_ values: JSONObject, _ keys: [String]) throws {
      guard !keys.contains(where: { values[$0]?.containsOpaqueUTF16 == true }) else {
        throw ImportRefused(reason: unrepresentableIdentifier)
      }
    }

    func record(_ value: JSONValue, as kind: String) throws -> JSONValue {
      guard value.containsOpaqueUTF16, var fields = value.object else { return value }
      let identifiers: [String]
      let display: [String]
      switch kind {
      case "profiles": identifiers = ["id", "dataId"]; display = ["name"]
      case "windows": identifiers = ["id", "profileId", "originalProfileId", "chromeWindow", "tabIds", "activeTabIds"]; display = []
      case "tabs", "snapshots":
        identifiers = ["id", "windowId", "profileId", "tabId", "groupId", "restoreFrom", "adoptId", "openerId", "wakeAdoptId", "pinKey", "pageIn",
          "url", "pinnedUrl", "engine"]
        display = ["title", "customTitle"]
      case "groups":
        identifiers = ["id", "windowId", "profileId", "parentId", "tabIds", "pinnedOpenerId", "pinKey"]
        display = ["name"]
      case "splits": identifiers = ["id", "windowId", "tabIds", "ids"]; display = []
      case "closedTabs", "cleanedTabs": identifiers = ["id", "tabId", "restoreFrom", "windowId"]; display = []
      case "closedWindows": identifiers = ["id"]; display = []
      case "closedGroups", "deletedGroups": identifiers = ["id", "windowId", "tabIds"]; display = []
      case "tileFolder": identifiers = ["id"]; display = ["name"]
      case "navigation": identifiers = ["url"]; display = []
      default: identifiers = []; display = []
      }
      try checkIdentifiers(fields, identifiers)
      for key in display {
        if case .opaqueUTF16(let units) = fields[key] {
          fields[key] = .string(String(decoding: units, as: UTF16.self))
          repaired += 1
        }
      }
      switch kind {
      case "tabs", "snapshots":
        try child("tileFolder", as: "tileFolder", in: &fields)
        if kind == "tabs" { try child("navigation", as: "navigation", in: &fields) }
      case "closedTabs", "cleanedTabs":
        try child("tab", as: "snapshots", in: &fields)
        try child("group", as: "groups", in: &fields)
        try children("parents", as: "groups", in: &fields)
      case "closedWindows", "closedGroups", "deletedGroups", "parkedPins":
        try children("tabs", as: "snapshots", in: &fields)
        if kind == "closedWindows" {
          try child("window", as: "windows", in: &fields)
          try children("groups", as: "groups", in: &fields)
        } else if kind == "parkedPins" {
          try children("groups", as: "groups", in: &fields)
          try children("splits", as: "splits", in: &fields)
        } else {
          try child("group", as: "groups", in: &fields)
          try children("nested", as: "groups", in: &fields)
        }
      default: break
      }
      return .object(fields)
    }

    func child(_ key: String, as kind: String, in fields: inout JSONObject) throws {
      if let value = fields[key] { fields[key] = try record(value, as: kind) }
    }

    func children(_ key: String, as kind: String, in fields: inout JSONObject) throws {
      if let items = fields[key]?.array {
        fields[key] = .array(try items.map { try record($0, as: kind) })
      } else if let items = fields[key]?.object {
        var mapped = items
        for (id, item) in items { mapped[id] = try record(item, as: kind) }
        fields[key] = .object(mapped)
      }
    }

    try checkIdentifiers(document, ["profileOrder", "orphanedProfileData", "windowOrder", "focusedWindowId", "lastProfileId", "linkProfile"])
    if let settings = document["settings"]?.object {
      try checkIdentifiers(settings, ["defaultProfileId", "chosen", "inferred", "searchEngine", "pageEngine"])
    }
    for kind in ["profiles", "windows", "tabs", "groups", "splits", "parkedPins"] + WorkspaceRows.archiveKinds {
      try children(kind, as: kind, in: &document)
    }
    return (.object(document), repaired)
  }

  static func unreadableContainers(_ session: JSONValue?) -> String? {
    for key in ["windows", "tabs", "profiles", "groups", "splits"] {
      guard let value = session?[key], !value.isNull else { continue }
      if value.array == nil && value.object == nil { return "session.json's \(key) is neither a list nor an object" }
    }
    let windows = session?["windows"]
    let listedWindows = windows?.array ?? windows?.object?.values ?? []
    let badWindows = listedWindows.filter { $0.object == nil || $0["tabIds"]?.array == nil }.count
    if badWindows > 0 {
      let held = session?["tabs"]?.array?.count ?? session?["tabs"]?.object?.count ?? 0
      return "session.json lists \(badWindows) unreadable window\(badWindows == 1 ? "" : "s") among \(held) tabs"
    }
    let profiles = session?["profiles"]?.object?.values ?? session?["profiles"]?.array ?? []
    let badProfiles = profiles.filter { $0.object == nil }.count
    if badProfiles > 0 { return "session.json lists \(badProfiles) unreadable profile\(badProfiles == 1 ? "" : "s")" }
    let tabs = session?["tabs"]?.array ?? session?["tabs"]?.object?.values ?? []
    if tabs.contains(where: { $0.isNull }) { return "session.json lists a null tab" }
    return nil
  }

  static func refusal(before: [String: Int], readable: [String: Int]) -> String? {
    let lost = checkedCounts.filter { key in
      let had = before[key] ?? 0
      let kept = readable[key] ?? 0
      let leastLost = ["profiles", "windows", "tabs"].contains(key) ? 1 : 2
      return had - kept >= leastLost && kept * 2 < had
    }
    if lost.isEmpty { return nil }
    return "session.json holds far fewer readable " + lost.map { "\($0) (\(readable[$0] ?? 0) of \(before[$0] ?? 0))" }.joined(separator: ", ")
      + " than it lists"
  }

  public static func read(
    _ folder: DataFolder, carrying carried: PersistedState?, settings owned: JSONObject? = nil, downloads ownedDownloads: [Download]? = nil,
    context: LoadContext, originalsFallback: Bool = true
  ) -> ImportResult {
    read(folder, carrying: carried, settings: owned, downloads: ownedDownloads, context: context, originalsFallback: originalsFallback, files: nil)
  }

  static func read(
    _ folder: DataFolder, carrying carried: PersistedState?, settings owned: JSONObject? = nil, downloads ownedDownloads: [Download]? = nil,
    context: LoadContext, originalsFallback: Bool = true, files: LaunchFiles?, ownedDownloadRemovals: Set<String> = []
  ) -> ImportResult {
    var notes: [String] = []
    var refusal: String? = nil
    var meta: [String: String] = ["imported_from": "session.json"]
    func source(_ live: LaunchFile, original: URL, preserveOpaqueUTF16: Bool = false) -> LaunchFile {
      if case .missing = live.contents, originalsFallback {
        return LaunchFile(folder.contents(original), preserveOpaqueUTF16: preserveOpaqueUTF16)
      }
      return live
    }
    let files = files ?? LaunchFiles(folder)
    let sessionSource = source(files.session, original: folder.preNativeSession, preserveOpaqueUTF16: true)
    let downloadsSource = source(files.downloads, original: folder.preNativeDownloads)
    let sessionData = sessionSource.data
    let downloadsData = downloadsSource.data
    if let failure = sessionSource.contents.failure {
      refusal = failure
      notes.append(failure)
    }
    let downloadsFailure = downloadsSource.downloadsFailure
    if let downloadsFailure, ownedDownloads == nil { notes.append(downloadsFailure) }
    var session: JSONValue? = nil
    var usesCarriedWorkspace = false
    if let sessionData, let parsedSession = sessionSource.parsed {
      meta["source_session_sha256"] = Launcher.sha256(sessionData)
      meta["source_session_size"] = String(sessionData.count)
      do {
        let parsed = try parsedSession.get()
        if sessionSource.repairedDisplayStrings > 0 {
          let count = sessionSource.repairedDisplayStrings
          notes.append("repaired \(count) display \(count == 1 ? "string" : "strings") with unpaired UTF-16 surrogates")
        }
        let version = switch parsed["version"] {
        case .none: "none"
        case .some(.number(let value)) where value.isFinite: jsNumberText(value)
        default: "invalid"
        }
        meta["source_session_version"] = version
        if parsed["version"] == .number(2) {
          session = parsed
        } else {
          refusal = "session.json has version \(version)"
          notes.append("session.json has version \(version), so it was not read")
        }
      } catch let error as ImportRefused {
        refusal = error.reason
        notes.append(error.reason)
      } catch {
        refusal = "session.json could not be parsed"
        notes.append("session.json could not be parsed: \(error)")
      }
    } else if case .missing = sessionSource.contents {
      notes.append("no session.json")
      session = carried?.sessionJSON()
      usesCarriedWorkspace = session != nil
      if session == nil, let settings = carried?.settings { session = ["version": 2, "settings": .object(settings)] }
    }
    if var object = session?.object {
      if let settings = object["settings"], !settings.isNull, settings.object == nil {
        refusal = "session.json's settings aren't an object"
      } else if let owned {
        object["settings"] = .object(owned)
      } else if let carriedSettings = carried?.settings {
        let source = LegacyNames.settings(object["settings"]?.object ?? JSONObject())
        var settings = Settings.migrateSaved(source) ?? source
        let missing = LegacyNames.settings(carriedSettings).filter { key, _ in
          !source.contains(key) && !Settings.bookkeepingKeys.contains(key) && key != "migrations"
            && (!settings.contains(key) || key == "hideToolbarWhileScrolling" || key == "showSelectionSearch")
        }
        for (key, value) in missing { settings[key] = value }
        if !missing.isEmpty { notes.append("kept \(missing.count) settings only the database had") }
        object["settings"] = .object(settings)
      }
      session = .object(object)
    }
    var downloads: JSONValue? = nil
    if let ownedDownloads {
      downloads = PersistedState.downloadsDocument(ownedDownloads, removed: ownedDownloadRemovals)
    } else if let downloadsData {
      meta["source_downloads_sha256"] = Launcher.sha256(downloadsData)
      meta["source_downloads_size"] = String(downloadsData.count)
      if downloadsFailure == nil {
        downloads = downloadsSource.document
        let all = downloads?["downloads"]?.array ?? []
        let privateCount = all.filter { $0.object.map { Download(json: $0).isPrivate } ?? false }.count
        if privateCount > 0 { notes.append("dropped \(privateCount) private downloads") }
      }
    }
    if downloads == nil, let carried {
      downloads = carried.downloadsJSON
    }
    if let carried, !carried.removedDownloadIDs.isEmpty, var document = downloads?.object {
      let removed = Set(document["removedDownloadIDs"]?.array?.compactMap(\.string) ?? [])
      document["removedDownloadIDs"] = JSONValue(removed.union(carried.removedDownloadIDs).sorted())
      downloads = .object(document)
    }
    let loader = context.session()
    let loaded = DecodeLog.collecting {
      loader.loadSession(session ?? ["version": 2], downloads: downloads, importingLegacy: !usesCarriedWorkspace && sessionSource.marker == nil)
    }
    var state = loaded.0
    notes += loaded.1
    keepLaunchBackdrop(&state, from: session)
    if session == nil, let owned { state.settings = Settings.hydrated(from: .object(owned)) }
    let doc = loader.sessionDocument(state)
    let before = counts(session)
    let after = counts(state, doc)
    for (key, value) in before.sorted(by: { $0.key < $1.key }) {
      meta["count_\(key)_before"] = String(value)
      meta["count_\(key)_after"] = String(after[key] ?? 0)
    }
    for key in ["windows", "tabs", "groups", "splits", "profiles"] {
      let kept: Set<JSKey>
      switch key {
      case "windows": kept = Set(doc.windows.keys.map(JSKey.init))
      case "tabs": kept = Set(doc.tabs.keys.map(JSKey.init))
      case "groups": kept = Set(doc.groups.keys.map(JSKey.init))
      case "splits": kept = Set(doc.splits.keys.map(JSKey.init))
      default: kept = Set(doc.profiles.keys.map(JSKey.init))
      }
      let dropped = OrderedSet(ids(session, key).filter { !kept.contains(JSKey($0)) }).elements
      if !dropped.isEmpty { notes.append("loading dropped \(dropped.count) \(key)") }
    }
    if refusal == nil {
      refusal = sessionIdentifierFailure(session) ?? unreadableContainers(session)
    }
    if refusal == nil {
      refusal = Self.refusal(before: before, readable: readableCounts(session))
    }
    meta["count_settings"] = String(state.settings.values.count)
    meta["count_downloads"] = String(state.downloads.count)
    var persisted = PersistedState(
      settings: state.settings.values, downloads: state.downloads.filter { !$0.isPrivate }.map { $0.persisted() }, workspace: WorkspaceRows(doc),
      documents: carried?.documents ?? JSMap(), syncAnchor: carried?.syncAnchor, removedDownloadIDs: state.removedDownloadIDs)
    persisted.keepsDownloadsFile = files.downloads.downloadsFailure != nil
    return ImportResult(state: state, memory: loader.memory, persisted: persisted, meta: meta, notes: notes, refusal: refusal)
  }

  @discardableResult
  public static func settingsAndDownloads(of state: BrowserState) -> BrowserState {
    var only = BrowserState(settings: state.settings, downloads: state.downloads)
    only.removedDownloadIDs = state.removedDownloadIDs
    only.caches = state.caches
    return only
  }

  public static func safeMode(of state: BrowserState) -> BrowserState {
    var safe = settingsAndDownloads(of: state)
    if !state.profiles.isEmpty {
      safe.profiles = state.profiles
      safe.profileOrder = state.profileOrder
      safe.orphanedProfileData = state.orphanedProfileData
    }
    safe.ui.lastProfileId = state.ui.lastProfileId
    return safe
  }

  public static func importFolder(
    _ folder: DataFolder, carrying carried: PersistedState?, appVersion: String, now: Date, context: LoadContext, scope: PersistenceScope = .everything,
    originalsFallback: Bool = true
  ) throws -> ImportResult {
    try importFolder(folder, carrying: carried, appVersion: appVersion, now: now, context: context, scope: scope, originalsFallback: originalsFallback, files: nil)
  }

  static func importFolder(
    _ folder: DataFolder, carrying carried: PersistedState?, appVersion: String, now: Date, context: LoadContext, scope: PersistenceScope = .everything,
    originalsFallback: Bool = true, files: LaunchFiles?
  ) throws -> ImportResult {
    var result = read(folder, carrying: carried, context: context, originalsFallback: originalsFallback, files: files)
    if scope == .settingsAndDownloads {
      result.state = settingsAndDownloads(of: result.state)
      result.persisted.workspace = nil
    } else if let source = result.meta["source_session_sha256"] {
      result.meta["workspace_source_sha256"] = source
    }
    if let refusal = result.refusal {
      log(result.notes + ["refused the import: \(refusal)"], to: folder, now: now)
      throw ImportRefused(reason: refusal)
    }
    result.meta["sync_anchor"] = result.persisted.syncAnchor
    result.meta["app_version"] = appVersion
    result.meta["imported_at"] = String(Int64(now.timeIntervalSince1970 * 1000))
    let fm = FileManager.default
    for suffix in ["", "-journal", "-wal", "-shm"] {
      let path = folder.importing.path + suffix
      if fm.fileExists(atPath: path) { try fm.removeItem(atPath: path) }
    }
    try SolaraDatabase.create(at: folder.importing, writing: result.persisted, meta: result.meta)
    try fullSync(folder.importing)
    let replacing = fm.fileExists(atPath: folder.database.path)
    let sidecars = SolaraDatabase.sidecarSuffixes.map { ($0, URL(fileURLWithPath: folder.database.path + $0)) }
      .filter { fm.fileExists(atPath: $0.1.path) }
    if replacing {
      for (suffix, sidecar) in sidecars where suffix != "-shm" {
        let bytes = try sidecar.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard suffix == "-wal", bytes == 0 else { throw ImportRefused(reason: "solara.sqlite still has an active journal") }
      }
    }
    for (suffix, sidecar) in sidecars {
      if replacing {
        try fm.removeItem(at: sidecar)
      } else {
        let name = try Launcher.moveAside(sidecar, label: "orphan", now: now)
        result.notes.append("moved an orphaned \(suffix) aside to \(name)")
      }
    }
    guard rename(folder.importing.path, folder.database.path) == 0 else {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: folder.database.path])
    }
    try fullSync(folder.url)
    log(result.notes, to: folder, now: now)
    return result
  }

  static func log(_ notes: [String], to folder: DataFolder, now: Date) {
    if notes.isEmpty { return }
    let stamp = ISO8601DateFormatter().string(from: now)
    let lines = notes.map { "\(stamp) \($0)\n" }.joined()
    if let handle = try? FileHandle(forWritingTo: folder.importLog) {
      handle.seekToEndOfFile()
      handle.write(Data(lines.utf8))
      try? handle.close()
    } else {
      try? Data(lines.utf8).write(to: folder.importLog)
    }
  }

  static func fullSync(_ url: URL) throws {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    if fcntl(fd, F_FULLFSYNC) == 0 { return }
    guard Darwin.fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  }

  static func barrierSync(_ url: URL) throws {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    if fcntl(fd, F_BARRIERFSYNC) == 0 { return }
    guard Darwin.fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  }

  static func copyDurably(_ source: URL, to target: URL) throws {
    try FileManager.default.copyItem(at: source, to: target)
    try fullSync(target)
    try fullSync(target.deletingLastPathComponent())
  }

  static func writeDurably(_ data: Data, to url: URL) throws {
    let temporary = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).writing")
    try data.write(to: temporary)
    try barrierSync(temporary)
    guard rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    try barrierSync(url.deletingLastPathComponent())
  }
}
