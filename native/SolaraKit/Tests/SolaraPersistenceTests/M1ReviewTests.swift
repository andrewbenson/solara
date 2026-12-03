import Foundation
import GRDB
import SolaraModel
@testable import SolaraPersistence
import SolaraStore
import Testing

@Suite(.serialized) struct M1ReviewTests {
  @Test func malformedDownloadsStayByteIdenticalAfterSettingsCommit() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let source = Data(#"{"version":2,"downloads":[{"id":"old","state":"complete","bytes":01}]}"#.utf8)
    try source.write(to: folder.downloads)
    let launch = try open(folder)
    defer { try? launch.database.close() }
    let store = store(for: launch)
    let writer = PersistenceWriter(store: store, database: launch.database, folder: folder, persisted: launch.persisted)
    try store.dispatch(Command("updateSettings", [["appearance": "dark"]]))
    try #require(writer.flush(timeout: 10) == .saved)
    #expect(try Data(contentsOf: folder.downloads) == source)
    #expect(try Data(contentsOf: folder.preNativeDownloads) == source)
  }

  @Test func legacySettingsPreserveOpaqueValues() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write(#"{"version":2,"settings":{"openLinksInSmallYahu":true,"extensionState":{"label":"netnyahoo://history","smallYahuSize":"opaque"}}}"#, to: folder.session)
    let launch = try open(folder)
    defer { try? launch.database.close() }
    let saved = try launch.database.load().settings
    #expect(saved?["openLinksInLittleSolara"] == true)
    #expect(saved?["extensionState"]?["label"] == "netnyahoo://history")
    #expect(saved?["extensionState"]?["smallYahuSize"] == "opaque")
  }

  @Test func survivingSettingsMigrationMarkersMatchJavaScriptIncludes() {
    let settings = Settings.hydrated(from: [
      "migrations": "toolbarStaysOnScroll,selectionSearchOff",
      "chosen": [],
      "hideToolbarWhileScrolling": true,
      "showSelectionSearch": true,
    ])
    #expect(settings["hideToolbarWhileScrolling"] == true)
    #expect(settings["showSelectionSearch"] == true)
    #expect(settings["migrations"] == "toolbarStaysOnScroll,selectionSearchOff")
  }

  @Test func spreadingAnOpaqueMigrationMarkerKeepsCodePointsAndLoneUnits() throws {
    let settings = try #require(Settings.migrateSaved([
      "migrations": .opaqueUTF16(Array("toolbarStaysOnScroll😀".utf16) + [0xD800]),
      "hideToolbarWhileScrolling": true,
    ]))
    #expect(settings["hideToolbarWhileScrolling"] == true)
    #expect(settings["migrations"]?.array?.suffix(3) == ["😀", .opaqueUTF16([0xD800]), "selectionSearchOff"])
  }

  @Test func distinctUTF16ArchiveKeysArePreservedOrImportIsRefused() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let source = Data(#"{"version":2,"settings":{"extensionState":{"\ud800":1,"\ud801":2,"\ufffd":3}}}"#.utf8)
    try source.write(to: folder.session)
    do {
      let launch = try open(folder)
      defer { try? launch.database.close() }
      let expected = 3
      let persistedCount = try launch.database.load().settings?["extensionState"]?.object?.count
      #expect(persistedCount == expected)
    } catch is ImportRefused {
      #expect(!FileManager.default.fileExists(atPath: folder.database.path))
      #expect(try Data(contentsOf: folder.session) == source)
    }
  }

  @Test func utf8BOMFilePassesTheHistoricalDocumentReadBoundary() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let text = #"{"version":2,"settings":{"appearance":"dark"}}"#
    let source = Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
    try source.write(to: folder.session)
    #expect(try String(contentsOf: folder.session, encoding: .utf8) == text)
    let result = Importer.read(folder, carrying: nil, context: context())
    #expect(result.refusal == nil)
    #expect(result.state.settings["appearance"] == "dark")
  }

  @Test func visuallyIdenticalProfileIdentifiersKeepTheSelectedProfile() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write(#"{"version":2,"profiles":{"\u00e9":{"id":"\u00e9","name":"First"},"e\u0301":{"id":"e\u0301","name":"Second"}},"profileOrder":["\u00e9","e\u0301"],"windows":[{"id":"w","profileId":"\u00e9","tabIds":["second","first"],"activeTabIds":{}}],"tabs":[{"id":"second","windowId":"w","profileId":"e\u0301","url":"https://second.example"},{"id":"first","windowId":"w","profileId":"\u00e9","url":"https://first.example"}],"lastProfileId":"\u00e9"}"#, to: folder.session)
    let launch = try open(folder)
    defer { try? launch.database.close() }
    let window = try #require(launch.state.windows["w"])
    #expect(JSKey(window.profileId) == JSKey("\u{00E9}"))
    #expect(window.activeTabIds["\u{00E9}"] == "first")
  }

  @Test func incompleteFirstImportRestartsFromTheOriginal() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let source = Data(#"{"version":2,"settings":{"batterySaver":false,"chosen":["batterySaver"]}}"#.utf8)
    try source.write(to: folder.preNativeSession)
    try SolaraDatabase.create(at: folder.importing, writing: PersistedState(settings: ["appearance": "dark"], downloads: []), meta: [:])
    let first = try open(folder)
    #expect(first.state.settings["batterySaverWhen"] == "never")
    #expect(first.state.settings.chosen == ["batterySaverWhen"])
    let firstDocument = document(first.state)
    let importedAt = try first.database.meta("imported_at")
    try first.database.close()
    let second = try Launcher.open(folder, appVersion: "1.0", now: now.addingTimeInterval(60), context: context())
    defer { try? second.database.close() }
    #expect(second.report.source == .database)
    #expect(document(second.state) == firstDocument)
    #expect(try second.database.meta("imported_at") == importedAt)
    #expect(try Data(contentsOf: folder.preNativeSession) == source)
    #expect(!FileManager.default.fileExists(atPath: folder.importing.path))
  }

  @Test func interruptedReimportKeepsSettingsOnlyThePreviousDatabaseHad() throws {
    let reference = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: reference.url) }
    let interrupted = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: interrupted.url) }
    try write(#"{"version":2,"settings":{"smallYahuSize":[800,600]}}"#, to: reference.session)
    try open(reference).database.close()
    try write(#"{"version":2,"settings":{"appearance":"dark"}}"#, to: reference.session)
    for leaf in [reference.database.lastPathComponent, reference.session.lastPathComponent, reference.preNativeSession.lastPathComponent] {
      try FileManager.default.copyItem(at: reference.url.appending(path: leaf), to: interrupted.url.appending(path: leaf))
    }
    _ = try Launcher.copyAside(interrupted.session, label: "pre-reimport", now: now)
    _ = try Launcher.moveAside(interrupted.database, label: "superseded", now: now)
    let clean = try open(reference)
    defer { try? clean.database.close() }
    let retry = try open(interrupted)
    defer { try? retry.database.close() }
    let expected = clean.state.settings["littleSolaraSize"]
    #expect(expected == [800, 600])
    #expect(retry.state.settings["littleSolaraSize"] == expected)
  }

  @Test(arguments: [false, true]) func newerSchemaInWALPreservesFilesAndSidecars(hasStaleSidecar: Bool) throws {
    let reference = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: reference.url) }
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let first = try open(reference)
    defer { try? first.database.close() }
    func side(_ url: URL, _ suffix: String) -> URL { URL(fileURLWithPath: url.path + suffix) }
    try first.database.pool.writeWithoutTransaction { db in
      try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
      try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
    }
    let shm = hasStaleSidecar ? try Data(contentsOf: side(reference.database, "-shm")) : nil
    try first.database.pool.writeWithoutTransaction { db in
      try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v999')")
    }
    let main = try Data(contentsOf: reference.database)
    let wal = try Data(contentsOf: side(reference.database, "-wal"))
    try main.write(to: folder.database)
    try wal.write(to: side(folder.database, "-wal"))
    if let shm { try shm.write(to: side(folder.database, "-shm")) }
    try write(#"{"version":02}"#, to: folder.session)
    #expect(throws: ImportRefused.self) { try open(folder) }
    let name = try #require(names(in: folder).first { $0.hasPrefix("solara.sqlite.newer-") && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") })
    let aside = folder.url.appending(path: name)
    #expect(try Data(contentsOf: aside) == main)
    #expect(try Data(contentsOf: side(aside, "-wal")) == wal)
    let movedShm = contents(side(aside, "-shm"))
    #expect(movedShm?.count == shm?.count)
    if let shm, let movedShm {
      #expect(Launcher.sha256(movedShm) == Launcher.sha256(shm))
    }
  }

  @Test func unreadableSettingNamesAreRedactedFromImportDiagnostics() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let first = try open(folder)
    let privateKey = "migration-test-private-setting-name"
    try first.database.pool.write { db in
      try db.execute(sql: "INSERT INTO setting (key, value, position) VALUES (?, ?, 10000)", arguments: [privateKey, "{"])
    }
    try first.database.close()
    let reopened = try open(folder)
    defer { try? reopened.database.close() }
    let log = try String(contentsOf: folder.importLog, encoding: .utf8)
    #expect(!log.contains(privateKey))
  }
}
