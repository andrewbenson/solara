import Foundation
import GRDB
import SolaraModel
@testable import SolaraPersistence
import SolaraStore
import Testing

@Suite struct LegacyLaunchTests {
  private let settingsKeys = [
    "defaultProfileId", "openLinksInLittleSolara", "littleSolaraSize", "shortcuts", "shortcutPrecedence",
    "chosen", "inferred", "migrations", "newTabButtonPosition", "hideToolbarWhileScrolling",
    "showSelectionSearch", "batterySaverWhen", "restoreSession", "allowJavaScriptFromAppleEvents", "extensionState",
  ]

  private func oldSession() throws -> Data {
    try Data(contentsOf: fixtures.deletingLastPathComponent().appending(path: "legacy-launch/session.json"))
  }

  private func oracle() throws -> JSONValue {
    let path = fixtures.deletingLastPathComponent().appending(path: "legacy-launch/javascript.json")
    return try JSONValue.parseBookmark(Data(contentsOf: path), strictSyntax: true)
  }

  private func settingsProjection(_ settings: Settings) -> JSONValue {
    .object(settings.values.filter { key, _ in settingsKeys.contains(key) })
  }

  @Test func opensOldSessionTwiceWithNormalizedRowsAndOriginalEvidence() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let source = try oldSession()
    try source.write(to: folder.session)
    let first = try open(folder)
    guard case .imported = first.report.source else {
      Issue.record("expected an import")
      try first.database.close()
      return
    }
    let firstDocument = document(first.state)
    let hash = Launcher.sha256(source)
    #expect(try first.database.meta("source_session_sha256") == hash)
    #expect(try first.database.meta("workspace_source_sha256") == hash)
    #expect(try first.database.meta("source_session_size") == String(source.count))
    #expect(try first.database.meta("count_tabs_before") == "2")
    #expect(try first.database.meta("count_tabs_after") == "2")
    let storedImportTime = try first.database.meta("imported_at")
    let importedAt = try #require(storedImportTime)
    let persisted = try first.database.load()
    #expect(persisted.settings?["openLinksInSmallYahu"] == nil)
    #expect(persisted.settings?["openLinksInLittleSolara"] == false)
    #expect(persisted.settings?["littleSolaraSize"] == [812, 610])
    #expect(persisted.settings?["shortcuts"]?["newLittleSolara"] == ["n", "command"])
    #expect(persisted.settings?["shortcutPrecedence"]?["newLittleSolara"] == 9)
    #expect(first.state.settings.chosen?.contains("openLinksInLittleSolara") == true)
    #expect(first.state.settings.chosen?.contains("openLinksInSmallYahu") == false)
    #expect(first.state.settings["showSelectionSearch"] == false)
    #expect(first.state.settings["batterySaverWhen"] == "never")
    #expect(first.state.settings["allowJavaScriptFromAppleEvents"] == false)
    #expect(first.state.settings.defaultProfileId == "work")
    #expect(first.state.windows["w"]?.profileId == "work")
    #expect(first.state.windows["w"]?.activeTabIds["work"] == "a")
    #expect(first.state.ui.lastProfileId == "work")
    #expect(first.state.tabs["a"]?.url == "solara://game/?level=2")
    #expect(first.state.tabs["a"]?.pinnedUrl == "chrome://game#saved")
    #expect(first.state.tabs["b"]?.url == "View-Source:solara://history?q=a")
    #expect(first.state.closedTabs.first?.tab.url == "solara://downloads")
    #expect(persisted.sessionJSON()?["lastProfileId"] == "work")
    try first.database.close()

    let second = try Launcher.open(folder, appVersion: "1.0", now: now.addingTimeInterval(60), context: context())
    defer { try? second.database.close() }
    #expect(second.report.source == .database)
    #expect(second.report.movedAside.isEmpty)
    #expect(document(second.state) == firstDocument)
    #expect(try second.database.meta("imported_at") == importedAt)
    #expect(try second.database.meta("source_session_sha256") == hash)
    #expect(try second.database.meta("workspace_source_sha256") == hash)
    #expect(try Data(contentsOf: folder.session) == source)
    #expect(try Data(contentsOf: folder.preNativeSession) == source)
    #expect(!FileManager.default.fileExists(atPath: folder.importing.path))
  }

  @Test func reimportMergesSettingsByTheirCanonicalKeys() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write(#"{"version":2,"settings":{"openLinksInSmallYahu":null,"chosen":["openLinksInSmallYahu"]}}"#, to: folder.session)
    let carried = PersistedState(settings: [
      "openLinksInLittleSolara": true,
      "smallYahuSize": [812, 610],
      "hideToolbarWhileScrolling": true,
      "showSelectionSearch": true,
      "chosen": ["smallYahuSize", "hideToolbarWhileScrolling", "showSelectionSearch"],
      "migrations": ["toolbarStaysOnScroll", "selectionSearchOff"],
    ], downloads: [])
    let result = Importer.read(folder, carrying: carried, context: context())
    #expect(result.refusal == nil)
    #expect(result.state.settings["openLinksInLittleSolara"] == .null)
    #expect(result.state.settings["littleSolaraSize"] == [812, 610])
    #expect(result.state.settings["hideToolbarWhileScrolling"] == true)
    #expect(result.state.settings["showSelectionSearch"] == true)
    #expect(result.state.settings.chosen == ["openLinksInLittleSolara"])
  }

  @Test func malformedUTF8CannotImportOrHydrateInSafeMode() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    var invalid = Data(#"{"version":2,"settings":{"showFullUrl":true,"appearance":"d\u0061"#.utf8)
    invalid.append(0xFF)
    invalid += Data(#""}}"#.utf8)
    try invalid.write(to: folder.session)
    #expect(throws: ImportRefused.self) { try open(folder) }
    let safe = try Launcher.openSafe(folder, appVersion: "1.0", now: now, context: context())
    #expect(safe.database == nil)
    #expect(safe.state.settings["showFullUrl"] == false)
    #expect(try Data(contentsOf: folder.session) == invalid)
    #expect(try Data(contentsOf: folder.preNativeSession) == invalid)
  }

  @Test func invalidVersionDoesNotReachDiagnostics() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let privateValue = "migration-test-private-text"
    try write(#"{"version":{"text":"\#(privateValue)"}}"#, to: folder.session)
    #expect(throws: ImportRefused.self) { try open(folder) }
    let log = try String(contentsOf: folder.importLog, encoding: .utf8)
    #expect(!log.contains(privateValue))
    #expect(log.contains("session.json has version invalid"))
  }

  @Test func malformedMarkedSessionCannotReplaceNewerDatabase() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try oldSession().write(to: folder.session)
    let first = try open(folder)
    try first.database.pool.write { db in
      try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v999')")
    }
    try first.database.pool.writeWithoutTransaction { db in
      try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
    }
    try first.database.close()
    let newerBytes = try Data(contentsOf: folder.database)
    let malformed = Data(#"{"version":02,"nativeExport":{"scope":"everything"}}"#.utf8)
    try malformed.write(to: folder.session)

    #expect(throws: ImportRefused.self) { try open(folder) }
    let backup = try #require(names(in: folder).first { $0.hasPrefix("solara.sqlite.newer-") })
    let movedBytes = try Data(contentsOf: folder.url.appending(path: backup))
    #expect(movedBytes == newerBytes)
    #expect(try Data(contentsOf: folder.session) == malformed)
    #expect(try Data(contentsOf: folder.preNativeSession) == oldSession())
    #expect(!FileManager.default.fileExists(atPath: folder.database.path))
    #expect(!FileManager.default.fileExists(atPath: folder.importing.path))
    #expect(contents(folder.importLog).map { String(decoding: $0, as: UTF8.self).contains("could not be parsed") } == true)
  }

  @Test func malformedDownloadsAreExcludedAndPreservedOnImport() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try oldSession().write(to: folder.session)
    let malformed = Data(#"{"version":2,"downloads":[{"id":"bad","state":"finished","size":01}]}"#.utf8)
    try malformed.write(to: folder.downloads)
    let launch = try open(folder)
    defer { try? launch.database.close() }
    #expect(launch.state.downloads.isEmpty)
    #expect(launch.report.notes.contains { $0.contains("downloads.json could not be parsed") })
    #expect(try Data(contentsOf: folder.downloads) == malformed)
    #expect(try Data(contentsOf: folder.preNativeDownloads) == malformed)
  }

  @Test func refusedSourcesSurviveACommitAndRelaunchWithAnExistingStore() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write(#"{"version":2,"settings":{"appearance":"light"}}"#, to: folder.session)
    let original = Data(#"{"version":2,"downloads":[{"id":"saved","state":"complete"}]}"#.utf8)
    try original.write(to: folder.downloads)
    try open(folder).database.close()
    let refusedSession = Data(#"{"version":2,"settings":{"defaultProfileId":"\ud800"}}"#.utf8)
    let refusedDownloads = Data(#"{"version":2,"downloads":[{"id":"other","size":01}]}"#.utf8)
    try refusedSession.write(to: folder.session)
    try refusedDownloads.write(to: folder.downloads)

    for appearance in ["dark", "light"] {
      let launch = try open(folder)
      defer { try? launch.database.close() }
      #expect(launch.report.source == .database)
      #expect(launch.state.downloads.count == 1)
      let store = store(for: launch)
      let writer = PersistenceWriter(store: store, database: launch.database, folder: folder, persisted: launch.persisted)
      try store.dispatch(Command("updateSettings", [["appearance": .string(appearance)]]))
      #expect(writer.flush(timeout: 10) == .saved)
      #expect(try launch.database.load().settings?["appearance"] == .string(appearance))
      #expect(try Data(contentsOf: folder.session) == refusedSession)
      #expect(try Data(contentsOf: folder.downloads) == refusedDownloads)
      #expect(try Data(contentsOf: folder.preNativeDownloads) == original)
    }
  }

  @Test(arguments: [#"{"version":99,"settings":{}}"#, #"{"version":2,"settings":[true]}"#])
  func refusedReimportLeavesThePreviousStoreAtItsPrimaryPath(source: String) throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write(#"{"version":2,"settings":{"smallYahuSize":[850,610]}}"#, to: folder.session)
    try open(folder).database.close()
    try write(source, to: folder.session)
    #expect(throws: ImportRefused.self) { try open(folder) }
    let previous = try SolaraDatabase.readSnapshot(of: folder.database) { try Rows.load($0) }
    #expect(previous.settings?["littleSolaraSize"] == [850, 610])
  }

  @Test func codeUnitDistinctProfilesKeepTheirOwnRowsOnRelaunch() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try write(#"{"version":2,"profiles":{"\u00e9":{"id":"\u00e9","name":"First"},"e\u0301":{"id":"e\u0301","name":"Second"}},"profileOrder":["\u00e9"]}"#, to: folder.session)
    try open(folder).database.close()
    let reopened = try open(folder)
    defer { try? reopened.database.close() }
    #expect(reopened.state.profileOrder.map(JSKey.init) == [JSKey("\u{00E9}"), JSKey("e\u{0301}")])
    #expect(reopened.state.profiles["\u{00E9}"]?.name == "First")
    #expect(reopened.state.profiles["e\u{0301}"]?.name == "Second")
  }

  @Test func aNullCodeUnitCannotTruncateAStoredSettingKey() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let source = Data(#"{"version":2,"settings":{"opaque\u0000first":1,"opaque\u0000second":2}}"#.utf8)
    try source.write(to: folder.session)
    #expect(throws: ImportRefused.self) { try open(folder) }
    #expect(!FileManager.default.fileExists(atPath: folder.database.path))
    #expect(try Data(contentsOf: folder.session) == source)
  }

  @Test func recordedJavaScriptSessionAndSettings() throws {
    let recording = try oracle()
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder.url) }
    try oldSession().write(to: folder.session)
    let launch = try open(folder)
    defer { try? launch.database.close() }
    let state = launch.state
    let actual: JSONValue = [
      "profileOrder": JSONValue(state.profileOrder),
      "selectedProfile": JSONValue(state.windows["w"]?.profileId),
      "activeTab": JSONValue(state.windows["w"]?.activeTabIds["work"]),
      "focusedWindow": JSONValue(state.ui.focusedWindowId),
      "lastProfile": JSONValue(state.ui.lastProfileId),
      "url": JSONValue(state.tabs["a"]?.url),
      "pinnedUrl": JSONValue(state.tabs["a"]?.pinnedUrl),
      "favicon": JSONValue(state.tabs["a"]?.favicon),
      "title": JSONValue(state.tabs["a"]?.title),
      "customPayload": state.tabs["a"]?.extra["customPayload"] ?? .null,
      "sourceUrl": JSONValue(state.tabs["b"]?.url),
      "closedUrl": JSONValue(state.closedTabs.first?.tab.url),
      "settings": settingsProjection(state.settings),
    ]
    #expect(actual.canonical == recording["session"]?.canonical)
    let historical = try #require(recording["historicalSession"])
    #expect(historical["url"] == "NETNYAHOO://YAHU/?level=2")
    #expect(historical["settings"]?["extensionState"] == actual["settings"]?["extensionState"])
    #expect(historical["selectedProfile"] == actual["selectedProfile"])
    #expect(historical["activeTab"] == actual["activeTab"])
    #expect(historical["lastProfile"] == actual["lastProfile"])

    let preferences = try #require(recording["preferences"]?.array)
    #expect(!preferences.isEmpty)
    for item in preferences {
      let name = try #require(item["name"]?.string)
      let settings = Settings.hydrated(from: item["input"])
      #expect(settingsProjection(settings).canonical == item["expected"]?.canonical, "\(name)")
    }
  }

  @Test func recordedJavaScriptSessionAdmission() throws {
    let recording = try oracle()
    let cases = try #require(recording["admission"]?.array)
    #expect(!cases.isEmpty)
    for item in cases {
      let folder = try scratchFolder()
      defer { try? FileManager.default.removeItem(at: folder.url) }
      let input = try #require(item["input"]?.string)
      let expected = try #require(item["nativeExpected"]?.string)
      try write(input, to: folder.session)
      let result = Importer.read(folder, carrying: nil, context: context())
      let outcome = switch result.refusal {
      case nil: "accepted"
      case Importer.unrepresentableIdentifier, Importer.unrepresentableKey: "unrepresentable"
      case "session.json could not be parsed": "syntax"
      default: "version"
      }
      #expect(outcome == expected, "\(input)")
    }
  }
}
