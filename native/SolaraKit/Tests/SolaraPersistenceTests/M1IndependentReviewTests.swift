import Foundation
import GRDB
import SolaraModel
@testable import SolaraPersistence
import SolaraStore
import Testing

@Suite(.serialized) struct M1IndependentReviewTests {
  @Test func retainedWindowSurvivesTheSecondOpenWithRestoreSessionOff() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write("""
      {"version":2,"settings":{"restoreSession":false},"windows":[
        {"id":"retained","profileId":"default","tabIds":["t"],"activeTabIds":{"default":"t"},"keptOnClose":true}
      ],"tabs":[{"id":"t","windowId":"retained","profileId":"default","url":"https://retained.example/"}]}
      """, to: folder.session)
    let first = try open(folder)
    try #require(first.state.windows["retained"] != nil)
    #expect(first.state.closedWindows.isEmpty)
    let store = store(for: first)
    let writer = PersistenceWriter(store: store, database: first.database, folder: folder, persisted: first.persisted)
    try store.dispatch(Command("updateSettings", [["appearance": "dark"]]))
    let native = try store.dispatch(Command("createWindow", [["url": "https://native.example/"]])).result?.string
    let nativeId = try #require(native)
    try #require(writer.flush(timeout: 10) == .saved)
    writer.freeze()
    try first.database.close()
    let second = try open(folder)
    defer { try? second.database.close() }
    #expect(second.report.source == .database)
    #expect(second.state.windows["retained"] != nil)
    #expect(second.state.tabs["t"]?.url == "https://retained.example/")
    #expect(second.state.windows[nativeId] == nil)
    #expect(second.state.closedWindows.flatMap(\.tabs).map(\.snapshot.url) == ["https://native.example/"])
  }

  @Test func downloadsSurviveWhenAnOldSessionIsMissing() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let source = Data(#"{"version":2,"downloads":[{"id":"d","filename":"existing.txt","state":"finished"}]}"#.utf8)
    try source.write(to: folder.downloads)
    let launch = try open(folder)
    defer { try? launch.database.close() }
    #expect(launch.state.downloads.map(\.filename) == ["existing.txt"])
    let store = store(for: launch)
    let writer = PersistenceWriter(store: store, database: launch.database, folder: folder, persisted: launch.persisted)
    try store.dispatch(Command("updateSettings", [["appearance": "dark"]]))
    try #require(writer.flush(timeout: 10) == .saved)
    if try launch.database.load().downloads.isEmpty {
      #expect(try Data(contentsOf: folder.downloads) == source)
    }
    #expect(try Data(contentsOf: folder.preNativeDownloads) == source)
  }

  @Test func reimportWithMissingDownloadsKeepsDatabaseOnlyRecords() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write(#"{"version":2,"settings":{"appearance":"light"}}"#, to: folder.session)
    try write(#"{"version":2,"downloads":[{"id":"d","filename":"existing.txt","state":"finished"}]}"#, to: folder.downloads)
    let first = try open(folder)
    try #require(try first.database.load().downloads.map(\.filename) == ["existing.txt"])
    try first.database.close()

    try FileManager.default.removeItem(at: folder.downloads)
    try write(#"{"version":2,"settings":{"appearance":"dark"}}"#, to: folder.session)
    let reimported = try open(folder)
    defer { try? reimported.database.close() }
    #expect(reimported.state.settings["appearance"] == "dark")
    #expect(reimported.state.downloads.map(\.filename) == ["existing.txt"])
    #expect(try reimported.database.load().downloads.map(\.filename) == ["existing.txt"])
  }

  @Test func nullDefaultProfileFallsBackToTheFirstLegacyProfile() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write("""
      {"version":2,"profiles":{"default":{"id":"default","name":"Personal"},"work":{"id":"work","name":"Work"}},
      "profileOrder":["work","default"],"settings":{"defaultProfileId":null}}
      """, to: folder.session)
    let launch = try open(folder)
    defer { try? launch.database.close() }
    #expect(launch.state.profileOrder == ["work", "default"])
    #expect(launch.state.settings.defaultProfileId == "work")
    #expect(try launch.database.load().settings?["defaultProfileId"] == "work")
  }

  @Test func aSingleUnreadableTabDoesNotReplaceItsLegacySource() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let source = Data("""
      {"version":2,"windows":[{"id":"w","profileId":"default","tabIds":["valid","broken"],"activeTabIds":{}}],
      "tabs":[{"id":"valid","windowId":"w","profileId":"default","url":"https://retained.example/"},null]}
      """.utf8)
    try source.write(to: folder.session)
    let launch: Launch
    do {
      launch = try open(folder)
    } catch is ImportRefused {
      #expect(try Data(contentsOf: folder.session) == source)
      return
    }
    defer { try? launch.database.close() }
    #expect(launch.state.tabs["valid"] != nil)
    let store = store(for: launch)
    let writer = PersistenceWriter(store: store, database: launch.database, folder: folder, persisted: launch.persisted)
    try store.dispatch(Command("updateSettings", [["appearance": "dark"]]))
    try #require(writer.flush(timeout: 10) == .saved)
    #expect(try Data(contentsOf: folder.session) == source)
  }

  @Test(arguments: ["before-wal", "after-wal", "after-main"])
  func newerDatabaseIsStillRefusedAfterInterruptionMovingItsWAL(boundary: String) throws {
    let origin = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: origin.url) }
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let original = try open(origin)
    defer { try? original.database.close() }
    func sidecar(_ url: URL) -> URL { URL(fileURLWithPath: url.path + "-wal") }
    try original.database.pool.writeWithoutTransaction { db in
      try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
      try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
      try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v999')")
    }
    let main = try Data(contentsOf: origin.database)
    let wal = try Data(contentsOf: sidecar(origin.database))
    try main.write(to: folder.database)
    try wal.write(to: sidecar(folder.database))
    #expect(throws: OpenFailure.newerSchema) { _ = try SolaraDatabase(url: folder.database) }
    let rejected = folder.url.appending(path: Launcher.uniqueAsideName(folder.database, label: "newer", now: now))
    let marker = Launcher.quarantineMarker(folder)
    try Importer.writeDurably(Data(rejected.lastPathComponent.utf8), to: marker)
    if boundary != "before-wal" {
      try FileManager.default.moveItem(at: sidecar(folder.database), to: sidecar(rejected))
    }
    if boundary == "after-main" { try FileManager.default.moveItem(at: folder.database, to: rejected) }
    let safe = try Launcher.openSafe(folder, appVersion: "1.0", now: now, context: context())
    #expect(safe.database == nil)
    let relaunched = try open(folder)
    defer { try? relaunched.database.close() }
    #expect(relaunched.report.movedAside == [rejected.lastPathComponent])
    #expect(contents(rejected) == main)
    #expect(contents(sidecar(rejected)) == wal)
    #expect(contents(marker) == nil)
    #expect(throws: OpenFailure.newerSchema) { _ = try SolaraDatabase(url: rejected) }
  }

  @Test func opaqueLegacyFieldRoundTripsWithoutLosingTheSession() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let source = Data(#"{"version":2,"settings":{"appearance":"dark","opaque":"\ud800"},"windows":[{"id":"w","profileId":"default","tabIds":["t"],"activeTabIds":{}}],"tabs":[{"id":"t","windowId":"w","profileId":"default","url":"https://retained.example/"}]}"#.utf8)
    try source.write(to: folder.session)
    let first = try open(folder)
    #expect(first.state.tabs["t"]?.url == "https://retained.example/")
    #expect(first.state.settings["appearance"] == "dark")
    #expect(first.state.settings["opaque"] == .opaqueUTF16([0xD800]))
    #expect(contents(folder.session) == source)
    #expect(contents(folder.preNativeSession) == source)
    let store = store(for: first)
    let writer = PersistenceWriter(store: store, database: first.database, folder: folder, persisted: first.persisted)
    try store.dispatch(Command("updateSettings", [["appearance": "light"]]))
    try #require(writer.flush(timeout: 10) == .saved)
    let shadow = try Data(contentsOf: folder.session)
    let exported = try JSONValue.parse(shadow, strictSyntax: true, preserveOpaqueUTF16: true)
    #expect(exported["settings"]?["opaque"] == .opaqueUTF16([0xD800]))
    try first.database.close()
    let second = try open(folder)
    defer { try? second.database.close() }
    #expect(second.report.source == .database)
    #expect(second.state.tabs["t"]?.url == "https://retained.example/")
    #expect(second.state.settings["appearance"] == "light")
    #expect(second.state.settings["opaque"] == .opaqueUTF16([0xD800]))
    #expect(contents(folder.preNativeSession) == source)
  }
}

extension M1IndependentReviewTests {
  @Test(arguments: [false, true])
  func reviewInterruptedPruneLeftoverDoesNotQuarantineTheLiveDatabase(withNewerCopies: Bool) throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write("""
      {"version":2,"windows":[{"id":"w","profileId":"default","tabIds":["t"],"activeTabIds":{"default":"t"}}],
      "tabs":[{"id":"t","windowId":"w","profileId":"default","url":"https://live.example/"}]}
      """, to: folder.session)
    let first = try open(folder)
    let store = store(for: first)
    let writer = PersistenceWriter(store: store, database: first.database, folder: folder, persisted: first.persisted)
    try store.dispatch(Command("updateSettings", [["appearance": "dark"]]))
    try #require(writer.flush(timeout: 10) == .saved)
    writer.freeze()
    try first.database.close()
    let fm = FileManager.default
    let base = folder.database.lastPathComponent
    if withNewerCopies {
      for day in 1...4 { try Data("old".utf8).write(to: folder.url.appending(path: "\(base).newer-2026-01-0\(day)T000000")) }
    }
    try Data("stale".utf8).write(to: folder.url.appending(path: "\(base).newer-2025-01-01T000000-shm"))
    let second = try open(folder)
    defer { try? second.database.close() }
    let names = (try? fm.contentsOfDirectory(atPath: folder.url.path)) ?? []
    print("REVIEW m1prune copies=\(withNewerCopies) source=\(second.report.source) appearance=\(String(describing: second.state.settings["appearance"])) tab=\(second.state.tabs["t"]?.url ?? "nil") movedLive=\(names.contains("\(base).newer-2025-01-01T000000"))")
    #expect(second.report.source == .database)
    #expect(second.state.settings["appearance"] == "dark")
  }
}

extension M1IndependentReviewTests {
  @Test func reviewLoneSurrogateTabTitleStillOpensTheWorkspace() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write(#"""
      {"version":2,"windows":[{"id":"w","profileId":"default","tabIds":["t"],"activeTabIds":{"default":"t"}}],
      "tabs":[{"id":"t","windowId":"w","profileId":"default","url":"https://live.example/","title":"cut \ud83d"}]}
      """#, to: folder.session)
    var opened: Launch?
    var failure = ""
    do { opened = try open(folder) } catch { failure = "\(error)" }
    defer { try? opened?.database.close() }
    print("REVIEW m1lone opened=\(opened != nil) source=\(String(describing: opened?.report.source)) tab=\(opened?.state.tabs["t"]?.url ?? "nil") failure=\(failure.prefix(120))")
    #expect(opened?.state.tabs["t"]?.url == "https://live.example/")
  }
}

extension M1IndependentReviewTests {
  @Test(arguments: ["-shm", "-wal", "-journal"], [false, true])
  func detachedBackupSidecarLeavesThePrimaryInPlace(suffix: String, withLiveSidecars: Bool) throws {
    let folder = try scratchFolder()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder.url) }
    let first = try open(folder)
    try first.database.pool.write { db in
      try db.execute(sql: "INSERT INTO meta (key, value) VALUES ('test_database_identity', 'primary')")
    }
    try first.database.checkpointForReplacement()
    try first.database.close()

    let aside = folder.url.appending(path: "solara.sqlite.newer-2025-01-01T000000")
    let detached = URL(fileURLWithPath: aside.path + suffix)
    let stale = Data("detached backup sidecar".utf8)
    try stale.write(to: detached)
    for day in 1...4 {
      try Data("old".utf8).write(to: folder.url.appending(path: "solara.sqlite.newer-2026-01-0\(day)T000000"))
    }
    for suffix in SolaraDatabase.sidecarSuffixes {
      let path = folder.database.path + suffix
      if fm.fileExists(atPath: path) { try fm.removeItem(atPath: path) }
    }
    let incumbent = withLiveSidecars ? try SolaraDatabase(url: folder.database) : nil
    if let incumbent {
      try incumbent.pool.write { db in
        try db.execute(sql: "INSERT INTO meta (key, value) VALUES ('test_wal_identity', 'live')")
      }
      #expect(fm.fileExists(atPath: folder.database.path + "-wal"))
      #expect(fm.fileExists(atPath: folder.database.path + "-shm"))
    }
    defer { try? incumbent?.close() }
    let safe = try Launcher.openSafe(folder, appVersion: "1.0", now: now, context: context())
    #expect(try safe.database?.meta("test_database_identity") == "primary")
    try safe.database?.close()

    let second = try open(folder)
    defer { try? second.database.close() }
    #expect(second.report.source == .database)
    #expect(second.report.movedAside.isEmpty)
    #expect(try second.database.meta("test_database_identity") == "primary")
    if withLiveSidecars { #expect(try second.database.meta("test_wal_identity") == "live") }
    #expect(contents(detached) == stale)
    #expect(contents(aside) == nil)
    #expect(contents(Launcher.quarantineMarker(folder)) == nil)
  }

  @Test func displayRepairPreservesOpaqueFieldsAndArchiveBytes() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let source = Data(#"""
      {"version":2,
       "profiles":{"p":{"id":"p","name":"profile \ud800","color":"plum","createdAt":1}},
       "settings":{"defaultProfileId":"p","migrations":"toolbarStaysOnScroll selectionSearchOff \ud800"},
       "windows":[{"id":"w","profileId":"p","tabIds":["t"],"activeTabIds":{"p":"t"}}],
       "tabs":[{"id":"t","windowId":"w","profileId":"p","url":"https://live.example/","title":"cut \ud83d",
        "extraField":{"title":"\ud800","id":"\ud801"}}],
       "closedTabs":[{"id":"ct","windowId":"w","tab":{"url":"https://closed.example/","title":"closed \udfff","profileId":"p",
         "tileFolder":{"id":"folder","name":"folder \ud83d"}}}]}
      """#.utf8)
    try source.write(to: folder.session)
    let first = try open(folder)
    #expect(first.report.notes.contains("repaired 4 display strings with unpaired UTF-16 surrogates"))
    try first.database.close()

    let second = try open(folder)
    defer { try? second.database.close() }
    #expect(second.report.source == .database)
    #expect(second.state.profiles["p"]?.name == "profile �")
    #expect(second.state.tabs["t"]?.title == "cut �")
    #expect(second.state.closedTabs.first?.tab.title == "closed �")
    #expect(second.state.closedTabs.first?.tab.tileFolder?.name == "folder �")
    #expect(second.state.tabs["t"]?.json["extraField"]?["title"] == .opaqueUTF16([0xD800]))
    #expect(second.state.tabs["t"]?.json["extraField"]?["id"] == .opaqueUTF16([0xD801]))
    #expect(second.state.settings["migrations"] == .opaqueUTF16(Array("toolbarStaysOnScroll selectionSearchOff ".utf16) + [0xD800]))
    #expect(contents(folder.preNativeSession) == source)
    let log = String(decoding: try Data(contentsOf: folder.importLog), as: UTF8.self)
    #expect(log.contains("repaired 4 display strings"))
    #expect(!log.contains("https://"))
    #expect(!log.contains("could not be parsed"))
  }

  @Test func repairingAMarkedWorkspaceArchivesItsOwnBytes() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let original = Data(#"{"version":2,"settings":{"appearance":"light"}}"#.utf8)
    try original.write(to: folder.session)
    try open(folder).database.close()
    let replacement = Data(#"""
      {"version":2,"nativeExport":{"rev":2,"at":2,"scope":"settingsAndDownloads"},
       "windows":[{"id":"w","profileId":"default","tabIds":["t"],"activeTabIds":{"default":"t"}}],
       "tabs":[{"id":"t","windowId":"w","profileId":"default","url":"https://replacement.example/","title":"cut \ud83d"}]}
      """#.utf8)
    try replacement.write(to: folder.session)
    let second = try open(folder)
    defer { try? second.database.close() }
    #expect(second.state.tabs["t"]?.title == "cut �")
    let archive = try #require(names(in: folder).first { $0.hasPrefix("session.json.pre-reimport-") })
    #expect(contents(folder.url.appending(path: archive)) == replacement)
    #expect(contents(folder.preNativeSession) == original)
  }

  @Test func anUnpairedTabIdentifierDoesNotAliasAReplacementCharacter() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let source = Data(#"""
      {"version":2,"windows":[{"id":"w","profileId":"default","tabIds":["\ud83d","�"]}],
       "tabs":[{"id":"\ud83d","windowId":"w","profileId":"default","title":"cut \ud83d"},
               {"id":"�","windowId":"w","profileId":"default","title":"other"}]}
      """#.utf8)
    try source.write(to: folder.session)
    #expect(throws: ImportRefused.self) { try open(folder) }
    #expect(contents(folder.preNativeSession) == source)
    #expect(contents(folder.session) == source)
    #expect(contents(folder.database) == nil)
    let log = String(decoding: try Data(contentsOf: folder.importLog), as: UTF8.self)
    #expect(log.contains(Importer.unrepresentableIdentifier))
    #expect(!log.contains("could not be parsed"))
    #expect(!log.contains("other"))
  }
}

extension M1IndependentReviewTests {
  @Test func aNewQuarantineDoesNotReuseAnOccupiedBackupSidecarName() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let first = try open(folder)
    try first.database.pool.write { db in
      try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v999')")
    }
    try first.database.checkpointForReplacement()
    try first.database.close()

    let candidate = Launcher.uniqueAsideName(folder.database, label: "newer", now: now)
    let stale = folder.url.appending(path: candidate + "-shm")
    try write("detached", to: stale)
    let second = try open(folder)
    defer { try? second.database.close() }
    let rejected = try #require(second.report.movedAside.first)
    #expect(rejected != candidate)
    #expect(contents(stale) == Data("detached".utf8))
    #expect(contents(folder.url.appending(path: candidate)) == nil)
    #expect(contents(Launcher.quarantineMarker(folder)) == nil)
    #expect(throws: OpenFailure.newerSchema) {
      _ = try SolaraDatabase(url: folder.url.appending(path: rejected))
    }
  }
}
