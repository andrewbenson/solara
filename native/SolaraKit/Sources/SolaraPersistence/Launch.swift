import CryptoKit
import Foundation
import GRDB
import SolaraModel
import SolaraStore
import Synchronization

public struct DataFolder: Sendable {
  public let url: URL

  public init(url: URL) {
    self.url = url
  }

  public var database: URL { url.appending(path: "solara.sqlite") }
  public var importing: URL { url.appending(path: "solara.sqlite.importing") }
  public var session: URL { url.appending(path: "session.json") }
  public var downloads: URL { url.appending(path: "downloads.json") }
  public var importLog: URL { url.appending(path: "import.log") }
  public var preNativeSession: URL { url.appending(path: "session.json.pre-native") }
  public var preNativeDownloads: URL { url.appending(path: "downloads.json.pre-native") }

  enum Contents {
    case missing
    case data(Data)
    case unreadable(String)
  }

  func contents(_ file: URL) -> Contents {
    FileReads.record(file)
    do {
      return .data(try Data(contentsOf: file))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return .missing
    } catch {
      return .unreadable("\(file.lastPathComponent) exists but could not be read")
    }
  }

  func read(_ file: URL) -> Data? {
    contents(file).data
  }
}

extension DataFolder.Contents {
  var data: Data? { if case .data(let data) = self { data } else { nil } }
  var failure: String? { if case .unreadable(let failure) = self { failure } else { nil } }
}

final class FileReads: Sendable {
  @TaskLocal static var current: FileReads?

  let names = Mutex<[String]>([])

  func count(_ name: String) -> Int { names.withLock { $0.filter { $0 == name }.count } }

  static func record(_ file: URL) {
    current?.names.withLock { $0.append(file.lastPathComponent) }
  }
}

struct LaunchFile {
  let contents: DataFolder.Contents
  private let decoded: Result<(JSONValue, Int), any Error>?

  init(_ contents: DataFolder.Contents, preserveOpaqueUTF16: Bool = false) {
    self.contents = contents
    decoded = contents.data.map { data in
      Result {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let json = data.starts(with: bom) ? data.dropFirst(bom.count) : data
        do {
          let document = try JSONValue.parse(json, strictSyntax: true, preserveOpaqueUTF16: preserveOpaqueUTF16)
          return try preserveOpaqueUTF16 ? Importer.sessionText(document) : (document, 0)
        } catch let error as JSONParseError where preserveOpaqueUTF16 && error.reason == "unpaired UTF-16 surrogate in object key" {
          throw ImportRefused(reason: Importer.unrepresentableKey)
        }
      }
    }
  }

  var data: Data? { contents.data }
  var parsed: Result<JSONValue, any Error>? { decoded?.map { $0.0 } }
  var document: JSONValue? { try? decoded?.get().0 }
  var repairedDisplayStrings: Int { (try? decoded?.get().1) ?? 0 }

  var sessionFailure: String? {
    if let failure = contents.failure { return failure }
    guard let parsed else { return nil }
    if case .failure(let error as ImportRefused) = parsed { return error.reason }
    guard let document else { return "session.json could not be parsed" }
    guard document["version"] == .number(2) else { return "session.json has an unsupported version" }
    if let settings = document["settings"], !settings.isNull, settings.object == nil {
      return "session.json's settings aren't an object"
    }
    return Importer.sessionIdentifierFailure(document) ?? Importer.unreadableContainers(document)
      ?? Importer.refusal(before: Importer.counts(document), readable: Importer.readableCounts(document))
  }

  var downloadsFailure: String? {
    if let failure = contents.failure { return failure }
    guard parsed != nil else { return nil }
    guard let document else { return "downloads.json could not be parsed" }
    if document.object == nil { return "downloads.json is not an object" }
    if document["downloads"]?.array?.allSatisfy({ $0.object != nil }) != true {
      return "downloads.json has unreadable entries"
    }
    return nil
  }

  var marker: JSONObject? { document?[Launcher.markerKey]?.object }
  var markerScope: String? {
    marker.map { $0["scope"]?.string ?? PersistenceScope.settingsAndDownloads.markerName }
  }
}

struct LaunchFiles {
  let session: LaunchFile
  let downloads: LaunchFile

  init(_ folder: DataFolder) {
    session = LaunchFile(folder.contents(folder.session), preserveOpaqueUTF16: true)
    downloads = LaunchFile(folder.contents(folder.downloads))
  }
}

public struct LaunchReport: Sendable, Equatable {
  public enum Source: Sendable, Equatable {
    case database
    case imported(reason: String)
  }

  public var source: Source
  public var movedAside: [String] = []
  public var notes: [String] = []
}

public enum PersistenceScope: Sendable, Equatable {
  case settingsAndDownloads
  case everything

  public var markerName: String { self == .everything ? "everything" : "settingsAndDownloads" }
}

public struct Launch: Sendable {
  public let database: SolaraDatabase
  public let state: BrowserState
  public let memory: StoreMemory
  public var persisted: PersistedState
  public var report: LaunchReport

  public var rows: WorkspaceRows { persisted.workspace ?? WorkspaceRows() }
}

public struct SafeLaunch: Sendable {
  public let database: SolaraDatabase?
  public let state: BrowserState
  public let memory: StoreMemory
  public let persisted: PersistedState
  public let report: LaunchReport

  public init(_ launch: Launch) {
    self.init(database: launch.database, state: launch.state, memory: launch.memory, persisted: launch.persisted, report: launch.report)
  }

  init(database: SolaraDatabase?, state: BrowserState, memory: StoreMemory, persisted: PersistedState, report: LaunchReport) {
    self.database = database
    self.state = state
    self.memory = memory
    self.persisted = persisted
    self.report = report
  }
}

public enum Launcher {
  public static let markerKey = "nativeExport"
  public static let keptAsideCopies = 3

  public static func open(
    _ folder: DataFolder, appVersion: String, now: Date = Date(), context: LoadContext, scope: PersistenceScope = .everything
  ) throws -> Launch {
    let fm = FileManager.default
    try fm.createDirectory(at: folder.url, withIntermediateDirectories: true)
    let recovered = try pendingQuarantine(folder).map { try quarantine(folder, as: $0, resuming: true) }
    let files = LaunchFiles(folder)
    if let failure = files.session.contents.failure {
      Importer.log(["refused the launch: \(failure)"], to: folder, now: now)
      throw ImportRefused(reason: failure)
    }
    try preserveOriginals(folder, files)
    var launch = try openUnpruned(folder, appVersion: appVersion, now: now, context: context, scope: scope, files: files, recovered: recovered)
    if let failure = files.session.sessionFailure {
      launch.persisted.keepsSessionFile = true
      if !launch.report.notes.contains(failure) {
        launch.report.notes.append(failure)
        Importer.log([failure], to: folder, now: now)
      }
    }
    if let failure = files.downloads.downloadsFailure {
      launch.persisted.keepsDownloadsFile = true
      if !launch.report.notes.contains(failure) {
        launch.report.notes.append(failure)
        Importer.log([failure], to: folder, now: now)
      }
    }
    pruneMovedAside(folder)
    return launch
  }

  public static func openSafe(_ folder: DataFolder, appVersion: String, now: Date = Date(), context: LoadContext) throws -> SafeLaunch {
    let files = LaunchFiles(folder)
    let snapshot = FileManager.default.temporaryDirectory.appending(path: "solara-safe-\(UUID().uuidString)")
    let reader = try? {
      guard try pendingQuarantine(folder) == nil else { throw ImportRefused(reason: "database quarantine is pending") }
      return try SolaraDatabase.snapshot(of: folder.database, in: snapshot)
    }()
    defer {
      try? reader?.close()
      try? FileManager.default.removeItem(at: snapshot)
    }
    if let reader,
      let persisted = try? reader.read({ db in
        try SolaraDatabase.checkCurrent(db)
        return try Rows.load(db)
      })
    {
      let writable = (try? reader.read { db in
        guard files.session.contents.failure == nil, files.downloads.contents.failure == nil,
          try writtenByOlderBuild(files, db: db) == nil else { return false }
        if persisted.workspace != nil,
          files.session.markerScope.map({ $0 != PersistenceScope.everything.markerName }) == true,
          files.session.data.map(sha256) != (try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'workspace_source_sha256'"))
        {
          return false
        }
        return true
      }) == true && !FileManager.default.fileExists(atPath: folder.database.path + "-journal")
      let database = writable ? (try? SolaraDatabase(existing: folder.database)) : nil
      let loader = context.session()
      var baseline = persisted
      baseline.keepsSessionFile = files.session.sessionFailure != nil
      baseline.keepsDownloadsFile = files.downloads.downloadsFailure != nil
      if let workspace = persisted.workspace { baseline.workspace = workspace.readable().rows }
      let session = baseline.sessionJSON() ?? ["version": 2, "settings": persisted.settings.map(JSONValue.object) ?? .null]
      let loaded = DecodeLog.collecting { loader.loadSession(session, downloads: persisted.downloadsJSON) }
      baseline.workspace = nil
      return SafeLaunch(
        database: database, state: Importer.safeMode(of: loaded.0), memory: loader.memory, persisted: baseline,
        report: LaunchReport(source: .database, notes: persisted.notes + loaded.1))
    }
    var notes: [String] = []
    let settings = reader.flatMap { reader in
      try? reader.read { db in try Rows.loadSettings(db, notes: &notes) ?? JSONObject() }
    } ?? files.session.document?["settings"]?.object
    let downloadsJSON = reader.flatMap { reader in
      try? reader.read { db in
        let downloads = try Rows.loadDownloads(db, notes: &notes)
        return PersistedState.downloadsDocument(downloads, removed: (try? Rows.loadDownloadRemovals(db)) ?? [])
      }
    } ?? (files.downloads.downloadsFailure == nil ? files.downloads.document : nil)
    let session: JSONValue = ["version": 2, "settings": settings.map(JSONValue.object) ?? .null]
    let loader = context.session()
    let loaded = DecodeLog.collecting { loader.loadSession(session, downloads: downloadsJSON) }
    let state = Importer.settingsAndDownloads(of: loaded.0)
    return SafeLaunch(
      database: nil, state: state, memory: loader.memory,
      persisted: PersistedState(settings: settings, downloads: state.downloads, removedDownloadIDs: state.removedDownloadIDs),
      report: LaunchReport(source: .imported(reason: "settings-only safe launch without persistence"), notes: notes + loaded.1))
  }

  static func workspaceIsCurrent(_ database: SolaraDatabase, files: LaunchFiles) throws -> Bool {
    guard try database.load().workspace != nil else { return false }
    guard files.session.markerScope.map({ $0 != PersistenceScope.everything.markerName }) == true else { return true }
    return files.session.data.map(sha256) == (try database.meta("workspace_source_sha256"))
  }

  static let unreadableCodes: [ResultCode] = [.SQLITE_ERROR, .SQLITE_CORRUPT, .SQLITE_NOTADB, .SQLITE_SCHEMA, .SQLITE_MISMATCH, .SQLITE_FORMAT, .SQLITE_RANGE]

  static func everHadDatabase(_ folder: DataFolder) -> Bool {
    let base = folder.database.lastPathComponent
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.url.path)) ?? []
    return names.contains { name in
      name == base || (name.hasPrefix(base + ".") && !name.hasPrefix(folder.importing.lastPathComponent)
        && !SolaraDatabase.sidecarSuffixes.contains(where: { name.hasSuffix($0) }))
    }
  }

  static func openUnpruned(
    _ folder: DataFolder, appVersion: String, now: Date, context: LoadContext, scope: PersistenceScope, files: LaunchFiles, recovered: String?
  ) throws -> Launch {
    let fm = FileManager.default
    let originalsFallback = !everHadDatabase(folder)
    var movedAside = recovered.map { [$0] } ?? []
    var importReason: String? = recovered.map { _ in "completed a previous database quarantine" }
    var carried: PersistedState? = nil

    if fm.fileExists(atPath: folder.database.path) {
      var opened: SolaraDatabase? = nil
      do {
        opened = try SolaraDatabase(url: folder.database)
      } catch OpenFailure.newerSchema {
        importReason = "solara.sqlite was written by a newer build"
        movedAside.append(try moveAside(folder.database, label: "newer", now: now))
      } catch is OpenFailure {
        importReason = "solara.sqlite failed its check"
        movedAside.append(try moveAside(folder.database, label: "corrupt", now: now))
      } catch let error as DatabaseError where [.SQLITE_CORRUPT, .SQLITE_NOTADB].contains(error.resultCode) {
        importReason = "solara.sqlite is damaged: \(error.resultCode)"
        movedAside.append(try moveAside(folder.database, label: "corrupt", now: now))
      }
      if let database = opened {
        do {
          if let reason = try writtenByOlderBuild(files, database: database) {
            carried = try database.load()
            try database.checkpointForReplacement()
            try database.close()
            try Importer.fullSync(folder.database)
            importReason = reason
            for file in [folder.session, folder.downloads] where fm.fileExists(atPath: file.path) {
              movedAside.append(try copyAside(file, label: "pre-reimport", now: now))
            }
            movedAside.append(try copyAside(folder.database, label: "superseded", now: now))
          } else {
            return try fromDatabase(database, folder: folder, now: now, context: context, scope: scope, files: files)
          }
        } catch let refused as ImportRefused {
          try? database.close()
          throw refused
        } catch let error as DatabaseError where !unreadableCodes.contains(error.resultCode) {
          try? database.close()
          throw error
        } catch let error where !(error is DatabaseError || error is ModelDecodeError || error is JSONParseError) {
          try? database.close()
          throw error
        } catch {
          try? database.close()
          importReason = "solara.sqlite could not be read"
          movedAside.append(try moveAside(folder.database, label: "unreadable", now: now))
        }
      }
    } else if let previous = latestSupersededDatabase(folder) {
      carried = try SolaraDatabase.readSnapshot(of: previous) { db in
        try SolaraDatabase.checkCurrent(db)
        return try Rows.load(db)
      }
      importReason = "resumed a previous re-import"
    }

    try archiveRepairedSession(folder, files.session, now: now)
    let imported = try Importer.importFolder(
      folder, carrying: carried, appVersion: appVersion, now: now, context: context, scope: scope, originalsFallback: originalsFallback, files: files)
    let database = try SolaraDatabase(url: folder.database)
    var report = LaunchReport(source: .imported(reason: importReason ?? "first launch on the native store"))
    report.movedAside = movedAside
    report.notes = imported.notes
    return Launch(database: database, state: imported.state, memory: imported.memory, persisted: imported.persisted, report: report)
  }

  static func latestSupersededDatabase(_ folder: DataFolder) -> URL? {
    let prefix = folder.database.lastPathComponent + "."
    let superseded = prefix + "superseded-"
    let labels = Set(["superseded", "newer", "corrupt", "unreadable"])
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.url.path)) ?? []
    let latest = names.compactMap { name -> (name: String, stamp: Substring)? in
      guard name.hasPrefix(prefix), !SolaraDatabase.sidecarSuffixes.contains(where: { name.hasSuffix($0) }) else { return nil }
      let parts = name.dropFirst(prefix.count).split(separator: "-", maxSplits: 1)
      guard parts.count == 2, labels.contains(String(parts[0])) else { return nil }
      return (name, parts[1])
    }.max { left, right in
      let order = left.stamp.compare(right.stamp, options: .numeric)
      if order == .orderedSame { return left.name.hasPrefix(superseded) && !right.name.hasPrefix(superseded) }
      return order == .orderedAscending
    }
    guard let latest, latest.name.hasPrefix(superseded),
      let time = latest.stamp.firstIndex(of: "T") else { return nil }
    let end = latest.stamp[time...].firstIndex(of: "-") ?? latest.stamp.endIndex
    let stamp = latest.stamp[..<end]
    let evidence = [folder.session, folder.downloads].map { "\($0.lastPathComponent).pre-reimport-\(stamp)" }
    guard names.contains(where: { name in
      evidence.contains(where: { name == $0 || name.hasPrefix($0 + "-") })
    }) else { return nil }
    return folder.url.appending(path: latest.name)
  }

  static func fromDatabase(_ database: SolaraDatabase, folder: DataFolder, now: Date, context: LoadContext, scope: PersistenceScope, files: LaunchFiles) throws -> Launch {
    let persisted = try database.load()
    if scope == .settingsAndDownloads {
      let loader = context.session()
      let session: JSONValue = ["version": 2, "settings": persisted.settings.map(JSONValue.object) ?? .null]
      let loaded = DecodeLog.collecting { loader.loadSession(session, downloads: persisted.downloadsJSON) }
      var report = LaunchReport(source: .database)
      report.notes = persisted.notes + loaded.1
      Importer.log(report.notes, to: folder, now: now)
      var baseline = persisted
      baseline.workspace = nil
      return Launch(database: database, state: Importer.settingsAndDownloads(of: loaded.0), memory: loader.memory, persisted: baseline, report: report)
    }
    let sessionHash = files.session.data.map(sha256)
    let importedFrom = try database.meta("workspace_source_sha256")
    let staleWorkspace = persisted.workspace != nil && files.session.markerScope.map { $0 != PersistenceScope.everything.markerName } == true
      && sessionHash != importedFrom
    guard let stored = persisted.workspace, !staleWorkspace else {
      var result = Importer.read(
        folder, carrying: nil, settings: persisted.settings, downloads: persisted.downloads, context: context, files: files,
        ownedDownloadRemovals: persisted.removedDownloadIDs)
      if let refusal = result.refusal {
        Importer.log(result.notes + ["refused the workspace import: \(refusal)"], to: folder, now: now)
        throw ImportRefused(reason: refusal)
      }
      try archiveRepairedSession(folder, files.session, now: now)
      result.meta["workspace_imported_at"] = String(Int64(now.timeIntervalSince1970 * 1000))
      if let sessionHash { result.meta["workspace_source_sha256"] = sessionHash }
      let rows = result.persisted.workspace!
      if staleWorkspace {
        let name = uniqueAsideName(folder.database, label: "pre-reimport", now: now)
        try database.pool.backup(to: DatabaseQueue(path: folder.url.appending(path: name).path))
        Importer.log(["kept the database as it was before the workspace re-import: \(name)"], to: folder, now: now)
      }
      try database.pool.write { db in
        if staleWorkspace { try Rows.clearWorkspace(db) }
        try Rows.writeWorkspace(db, rows, previous: nil)
        for (key, value) in result.meta.sorted(by: { $0.key < $1.key }) { try Rows.setMeta(db, key, value) }
      }
      Importer.log(persisted.notes + result.notes, to: folder, now: now)
      var report = LaunchReport(
        source: .imported(
          reason: staleWorkspace
            ? "session.json was written in the settings-and-downloads scope, so its workspace replaces the database's"
            : "the workspace moved from session.json into solara.sqlite"))
      report.notes = persisted.notes + result.notes
      var baseline = persisted
      baseline.workspace = rows
      return Launch(database: database, state: result.state, memory: result.memory, persisted: baseline, report: report)
    }
    let (rows, unreadable) = stored.readable()
    var baseline = persisted
    baseline.workspace = rows
    let loader = context.session()
    let session = baseline.sessionJSON()
    var loaded = DecodeLog.collecting { loader.loadSession(session, downloads: baseline.downloadsJSON) }
    Importer.keepLaunchBackdrop(&loaded.0, from: session)
    var report = LaunchReport(source: .database)
    report.notes = persisted.notes + loaded.1
    if !unreadable.isEmpty { report.notes.append("left \(unreadable.count) unreadable workspace rows in place") }
    Importer.log(report.notes, to: folder, now: now)
    return Launch(database: database, state: loaded.0, memory: loader.memory, persisted: baseline, report: report)
  }

  static func preserveOriginals(_ folder: DataFolder, _ files: LaunchFiles) throws {
    let fm = FileManager.default
    for (contents, copy) in [(files.session, folder.preNativeSession), (files.downloads, folder.preNativeDownloads)] {
      guard let data = contents.data, !fm.fileExists(atPath: copy.path) else { continue }
      if contents.marker != nil && contents.repairedDisplayStrings == 0 { continue }
      let temporary = copy.deletingLastPathComponent().appending(path: ".\(copy.lastPathComponent).copying")
      if fm.fileExists(atPath: temporary.path) { try fm.removeItem(at: temporary) }
      try data.write(to: temporary)
      try Importer.fullSync(temporary)
      guard rename(temporary.path, copy.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
      try Importer.fullSync(folder.url)
    }
  }

  static func archiveRepairedSession(_ folder: DataFolder, _ session: LaunchFile, now: Date) throws {
    guard session.repairedDisplayStrings > 0, let data = session.data else { return }
    let prefix = folder.session.lastPathComponent + ".pre-reimport-"
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.url.path)
    let archives = [folder.preNativeSession] + names.filter { $0.hasPrefix(prefix) }.map { folder.url.appending(path: $0) }
    if archives.contains(where: { (try? Data(contentsOf: $0)) == data }) { return }
    _ = try copyAside(folder.session, label: "pre-reimport", now: now)
  }

  static func pruneMovedAside(_ folder: DataFolder) {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: folder.url.path) else { return }
    let base = folder.database.lastPathComponent
    let prefixes = [base + ".", base + "-wal.", base + "-shm.", folder.session.lastPathComponent + ".", folder.downloads.lastPathComponent + "."]
    var byLabel: [String: [String]] = [:]
    for name in names where !name.hasSuffix(".pre-native") {
      for prefix in prefixes where name.hasPrefix(prefix) {
        let rest = name.dropFirst(prefix.count)
        guard let dash = rest.firstIndex(of: "-"), !SolaraDatabase.sidecarSuffixes.contains(where: { name.hasSuffix($0) }) else { continue }
        byLabel[prefix + rest[..<dash], default: []].append(name)
      }
    }
    for (_, copies) in byLabel {
      for name in copies.sorted().dropLast(keptAsideCopies) {
        do {
          for suffix in SolaraDatabase.sidecarSuffixes {
            do {
              try fm.removeItem(at: folder.url.appending(path: name + suffix))
            } catch let error as CocoaError where error.code == .fileNoSuchFile {}
          }
          try fm.removeItem(at: folder.url.appending(path: name))
        } catch {}
      }
    }
  }

  static func writtenByOlderBuild(_ files: LaunchFiles, database: SolaraDatabase) throws -> String? {
    try database.pool.read { db in try writtenByOlderBuild(files, db: db) }
  }

  static func writtenByOlderBuild(_ files: LaunchFiles, db: Database) throws -> String? {
    let session = files.session.data
    if let session, files.session.document?.object != nil, files.session.marker == nil {
      let importedHash = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'source_session_sha256'")
      if importedHash != sha256(session) { return "session.json was written by a build without the native store" }
    }
    let downloads = files.downloads.data
    if let downloads, files.downloads.downloadsFailure == nil, files.downloads.document?.object != nil, files.downloads.marker == nil {
      let importedHash = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'source_downloads_sha256'")
      if importedHash != sha256(downloads) { return "downloads.json was written by a build without the native store" }
    }
    return nil
  }

  static func moveAside(_ url: URL, label: String, now: Date) throws -> String {
    let name = uniqueAsideName(url, label: label, now: now)
    let directory = url.deletingLastPathComponent()
    let folder = DataFolder(url: directory)
    if url.lastPathComponent == folder.database.lastPathComponent {
      return try quarantine(folder, as: name)
    }
    try FileManager.default.moveItem(at: url, to: directory.appending(path: name))
    return name
  }

  static func quarantineMarker(_ folder: DataFolder) -> URL {
    folder.url.appending(path: "solara.sqlite.quarantine")
  }

  static func pendingQuarantine(_ folder: DataFolder) throws -> String? {
    let fm = FileManager.default
    let marker = quarantineMarker(folder)
    guard fm.fileExists(atPath: marker.path) else { return nil }
    let name = try String(contentsOf: marker, encoding: .utf8)
    guard isQuarantineName(name) else { throw ImportRefused(reason: "database quarantine marker is invalid") }
    return name
  }

  private static func isQuarantineName(_ name: String) -> Bool {
    name.range(of: #"\Asolara\.sqlite\.(newer|corrupt|unreadable|superseded)-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}(-[0-9]+)?\z"#, options: .regularExpression) != nil
  }

  private static func quarantine(_ folder: DataFolder, as name: String, resuming: Bool = false) throws -> String {
    let fm = FileManager.default
    let marker = quarantineMarker(folder)
    let entries = Set(try fm.contentsOfDirectory(atPath: folder.url.path))
    let primary = folder.database.lastPathComponent
    let hasPrimary = entries.contains(primary)
    let hasBackup = entries.contains(name)
    let suffixes = SolaraDatabase.sidecarSuffixes
    let liveSidecars = suffixes.filter { entries.contains(primary + $0) }
    let backupSidecars = suffixes.filter { entries.contains(name + $0) }
    guard hasPrimary || (resuming && hasBackup) else {
      throw ImportRefused(reason: "database quarantine is missing its database")
    }
    guard !(hasPrimary && hasBackup), hasPrimary || liveSidecars.isEmpty,
      liveSidecars.allSatisfy({ !backupSidecars.contains($0) }),
      resuming || backupSidecars.isEmpty else {
      throw ImportRefused(reason: "database quarantine has conflicting files")
    }
    if !resuming {
      try Importer.writeDurably(Data(name.utf8), to: marker)
      try Importer.fullSync(folder.url)
    }
    for suffix in liveSidecars {
      try fm.moveItem(at: folder.url.appending(path: primary + suffix), to: folder.url.appending(path: name + suffix))
    }
    if !liveSidecars.isEmpty { try Importer.fullSync(folder.url) }
    if hasPrimary {
      try fm.moveItem(at: folder.database, to: folder.url.appending(path: name))
      try Importer.fullSync(folder.url)
    }
    try fm.removeItem(at: marker)
    try Importer.fullSync(folder.url)
    return name
  }

  static func uniqueAsideName(_ url: URL, label: String, now: Date) -> String {
    let stamp = ISO8601DateFormatter.string(from: now, timeZone: .gmt, formatOptions: [.withFullDate, .withTime])
    var name = "\(url.lastPathComponent).\(label)-\(stamp)"
    var serial = 1
    let directory = url.deletingLastPathComponent()
    let names = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
    let suffixes = url.lastPathComponent == "solara.sqlite" ? [""] + SolaraDatabase.sidecarSuffixes : [""]
    while suffixes.contains(where: { names.contains(name + $0) }) {
      serial += 1
      name = "\(url.lastPathComponent).\(label)-\(stamp)-\(serial)"
    }
    return name
  }

  static func copyAside(_ url: URL, label: String, now: Date) throws -> String {
    let stamp = ISO8601DateFormatter.string(from: now, timeZone: .gmt, formatOptions: [.withFullDate, .withTime])
    var name = "\(url.lastPathComponent).\(label)-\(stamp)"
    var serial = 1
    while FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appending(path: name).path) {
      serial += 1
      name = "\(url.lastPathComponent).\(label)-\(stamp)-\(serial)"
    }
    try Importer.copyDurably(url, to: url.deletingLastPathComponent().appending(path: name))
    return name
  }

  static func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
