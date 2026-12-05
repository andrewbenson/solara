import Foundation
import SolaraEngine
import SolaraModel
import Testing
@testable import SolaraUI

@MainActor
final class FakeImportEngine: ImportEngine {
  var safeMode = false
  var unlocked: Set<String> = []
  var reads: [String: Result<ImportRead, ImportReadFailure>] = [:]
  var holdRead = false
  var cancelLeavesReadHeld = false
  private var heldRead: CheckedContinuation<Void, Never>?
  var readStarted: (() -> Void)?
  var profileList: [ImportTarget] = [ImportTarget(id: "default", name: "Personal"), ImportTarget(id: "work", name: "Work")]
  var askAnswer: Bool? = true
  var beforeAnswer: (() -> Void)?
  var onSave: ((Int) -> Void)?
  var nativeResult: ImportNativeWritten? = ImportNativeWritten(cookies: 5, addresses: 1, cards: 1, cookiesFailed: false, autofillFailed: false)
  var listed: [ImportedExtension] = [ImportedExtension(id: "ext", name: "Ext", webStoreUrl: "https://chromewebstore.google.com/detail/ext")]
  var calls: [String] = []
  var saved: [(String, String, String)] = []
  var discarded: [String] = []
  var written: [(String, String, [String])] = []
  var published: [ImportProgressUpdate] = []
  var logs: [String] = []
  var forgets = 0
  var created: [(String, String?)] = []
  var createdOptions: [(String?, String?)] = []
  var readSpaceIds: [Set<String>?] = []
  var createFails = false
  var parents: ImportBookmarkParents? = ImportBookmarkParents(bar: "bar", other: "other", barEmpty: true, otherEmpty: false)
  var rootsAppearOnSubmit = false
  var bookmarkSubmits: [[BookmarkMutation]] = []
  var conditionFailures = 0
  var bookmarkFails = false
  var bookmarkReports = 0
  var onBookmarkSubmit: (() -> Void)?
  var workspaces: [(String, [JSONValue])] = []
  var workspaceResult: Int? = 2
  var workspaceSkipped = 0
  var themeAnswer = true
  var themeCommitAnswer = true
  var themeThrows = false
  var themeAdoptions: [String] = []
  var onThemeAdopt: (() async -> Void)?
  var onThemeCommit: (() -> Void)?
  var workspaceThemes: [JSONValue?] = []
  var liveImports: [(String, String)] = []
  var onLive: (() async -> Void)?
  var onFaviconAdopt: (() async -> Void)?
  var missingProfiles: Set<String> = []
  var steps: [String] = []
  var historyReceipt: Int? = 3
  var onHistoryWrite: (() -> Void)?
  var historyWrites: [(String, [ImportHistoryRow])] = []
  var holdHistoryWrite = false
  var historyWriteSuspensions = 0
  var faviconAdoptionSuspensions = 0
  var faviconsAdopted = false
  var faviconsAdoptedAtBookmarks: [Bool] = []
  var historyWriteReleased = false
  private var heldHistoryWrite: CheckedContinuation<Void, Never>?
  var faviconAdoptions: [(String, [ImportFaviconRow])] = []
  var faviconStores: [(String, [ImportFaviconRow])] = []
  var readCount = 0
  var onRead: ((Int) -> Void)?
  var chosenFile: String? = "/fixtures/bookmarks.html"
  var onChoose: (() async -> Void)?
  var fileRoots: [String: ImportBookmarkNode] = ["/fixtures/bookmarks.html": FakeImportEngine.tree]
  var safariRead: Result<ImportRead, ImportSafariReadFailure> = .success(FakeImportEngine.read(bookmarks: FakeImportEngine.tree,
    tabs: [ImportTabRow(url: "https://s.test/", title: "S", pinned: false, customTitle: nil)], history: FakeImportEngine.historyRows))
  var safariCancelled = false
  var onWriteNative: (() async -> Void)?

  func transientImportRefused() { calls.append("refused") }
  func isUnlocked(_ browserId: String) -> Bool { unlocked.contains(browserId) }

  func unlock(_ browserId: String) async -> Bool {
    calls.append("unlock:\(browserId)")
    unlocked.insert(browserId)
    return true
  }

  func read(jobId: String, browserId: String, profileId: String, kinds: [ImportKind], spaceIds: Set<String>?, progress: @escaping @MainActor (ImportKind, Bool) -> Void) async throws -> ImportRead {
    calls.append("read:\(profileId)")
    readSpaceIds.append(spaceIds)
    readCount += 1
    onRead?(readCount)
    readStarted?()
    if holdRead { await withCheckedContinuation { heldRead = $0 } }
    for kind in kinds {
      progress(kind, false)
      progress(kind, true)
    }
    switch reads[profileId] ?? .success(Self.read()) {
    case .success(let read): return read
    case .failure(let failure): throw failure
    }
  }

  func releaseRead() {
    heldRead?.resume()
    heldRead = nil
  }

  func cancelRead(jobId: String) {
    calls.append("cancelRead")
    guard heldRead != nil else { return }
    safariCancelled = true
    reads = reads.mapValues { _ in .failure(.cancelled) }
    reads["Default"] = .failure(.cancelled)
    reads["Profile 1"] = .failure(.cancelled)
    if !cancelLeavesReadHeld { releaseRead() }
  }

  func discard(token: String) { discarded.append(token) }

  func writeNative(token: String, engineProfile: String, kinds: [String]) async -> ImportNativeWritten? {
    steps.append("native")
    written.append((token, engineProfile, kinds))
    await onWriteNative?()
    return nativeResult
  }

  func savePassword(engineProfile: String, origin: String, username: String, password: String) async -> Bool {
    steps.append("save")
    saved.append((engineProfile, origin, username))
    onSave?(saved.count)
    return true
  }

  func bookmarkParents(_ profile: String) -> ImportBookmarkParents? { parents }

  func submitBookmarks(profile: String, mutations: [BookmarkMutation]) async throws {
    steps.append("bookmarks")
    faviconsAdoptedAtBookmarks.append(faviconsAdopted)
    bookmarkSubmits.append(mutations)
    onBookmarkSubmit?()
    await Task.yield()
    if bookmarkFails { throw ImportBookmarkWriteFailure.failed }
    if conditionFailures > 0 {
      conditionFailures -= 1
      throw ImportBookmarkWriteFailure.conditionFailed
    }
    if rootsAppearOnSubmit, parents == nil { parents = ImportBookmarkParents(bar: "bar", other: "other", barEmpty: true, otherEmpty: true) }
  }

  func reportBookmarkFailure() { bookmarkReports += 1 }

  func chooseImportFile(_ kind: ImportFileKind) async -> String? {
    calls.append("choose:\(kind.rawValue)")
    await onChoose?()
    return chosenFile
  }

  func readBookmarksFile(path: String) async -> ImportBookmarkNode? {
    calls.append("readFile:\(path)")
    return fileRoots[path]
  }

  func readSafari(jobId: String, from source: ImportSafariSource) async throws -> ImportRead {
    if case .export(let path) = source { calls.append("readSafari:export:\(path)") } else { calls.append("readSafari:direct") }
    readStarted?()
    if holdRead { await withCheckedContinuation { heldRead = $0 } }
    if safariCancelled { throw ImportSafariReadFailure.cancelled }
    return try safariRead.get()
  }

  func importWorkspace(profile: String, windows: [JSONValue]) -> Int? {
    steps.append("workspace")
    workspaces.append((profile, windows))
    return workspaceResult
  }

  func importHistory(profile: String, rows: [ImportHistoryRow]) async -> Int? {
    steps.append("history")
    onHistoryWrite?()
    for _ in 0..<historyWriteSuspensions { await Task.yield() }
    if holdHistoryWrite && !historyWriteReleased { await withCheckedContinuation { heldHistoryWrite = $0 } }
    historyWrites.append((engineProfile(profile), rows))
    return historyReceipt
  }

  func releaseHistoryWrite() {
    historyWriteReleased = true
    heldHistoryWrite?.resume()
    heldHistoryWrite = nil
  }

  func adoptFavicons(profile: String, favicons: [ImportFaviconRow]) async {
    steps.append("adoptFavicons")
    faviconAdoptions.append((profile, favicons))
    for _ in 0..<faviconAdoptionSuspensions { await Task.yield() }
    await onFaviconAdopt?()
    faviconsAdopted = true
  }

  func storeFavicons(profile: String, engineProfile: String, favicons: [ImportFaviconRow]) async {
    faviconStores.append((engineProfile, favicons))
  }

  func prepareProfileThemeAdoption(profile: String) async throws -> (@MainActor @Sendable () -> Bool)? {
    await onThemeAdopt?()
    if themeThrows { throw ImportReadFailure.failed }
    guard themeAnswer else { return nil }
    return {
      self.themeAdoptions.append(profile)
      self.onThemeCommit?()
      return self.themeCommitAnswer
    }
  }

  func placeWorkspace(profile: String, windows: [JSONValue], theme: JSONValue?) -> ImportWorkspaceWritten? {
    workspaceThemes.append(theme)
    return importWorkspace(profile: profile, windows: windows).map { ImportWorkspaceWritten(tabs: $0, skipped: workspaceSkipped) }
  }

  func importPullRequestsFolder(profile: String, source: String) async {
    liveImports.append((profile, source))
    await onLive?()
  }

  func extensions(browserId: String, profileId: String) async -> [ImportedExtension] { listed }
  func forget() { forgets += 1 }
  func profiles() -> [ImportTarget] { profileList }
  func profileExists(_ id: String) -> Bool { !missingProfiles.contains(id) && (profileList.contains { $0.id == id } || created.contains { "new-\($0.0)" == id }) }
  func isPrivateProfile(_ id: String) -> Bool { id.hasPrefix("incognito:") }
  func engineProfile(_ id: String) -> String { "engine-\(id)" }

  func askImportAsNewProfile() async -> Bool? {
    calls.append("ask")
    beforeAnswer?()
    return askAnswer
  }

  func dismissImportAsNewProfile() { calls.append("dismiss") }

  func createProfile(name: String, color: String?, icon: String?, shareWith: String?) -> String? {
    created.append((name, color))
    createdOptions.append((icon, shareWith))
    return createFails ? nil : "new-\(name)"
  }

  func publish(_ progress: ImportProgressUpdate) { published.append(progress) }
  func log(_ line: String) { logs.append(line) }

  static func read(token: String? = "vault-1", name: String? = nil, failed: [ImportKind] = [], warnings: [ImportReadWarning] = [], credentials: [ImportCredential] = credentials(3),
                   bookmarks: ImportBookmarkNode? = nil, tabs: [ImportTabRow] = [], favorites: [ImportTabRow] = [], spaces: [ImportSpaceRow] = [],
                   history: [ImportHistoryRow] = [], favicons: [ImportFaviconRow] = []) -> ImportRead {
    ImportRead(vaultToken: token, profileName: name, profileColor: nil, failed: failed, warnings: warnings, credentials: credentials,
               bookmarks: bookmarks, tabs: tabs, favorites: favorites, spaces: spaces, history: history, favicons: favicons)
  }

  static let recently = Date().timeIntervalSince1970 * 1000 - 3_600_000
  static let historyRows = [
    ImportHistoryRow(url: "https://h1.test/", title: "H1", visits: 3, lastVisit: recently - 10),
    ImportHistoryRow(url: "ftp://h2.test/", title: "H2", visits: 1, lastVisit: recently - 9),
    ImportHistoryRow(url: "HTTPS://h3.test/", title: "H3", visits: 0, lastVisit: recently - 8),
    ImportHistoryRow(url: "https://h1.test/", title: "H1 again", visits: 1, lastVisit: recently - 7),
    ImportHistoryRow(url: "file:///tmp/x.html", title: "X", visits: 1, lastVisit: recently - 6),
  ]

  static let icons = [
    ImportFaviconRow(page: "https://a.test/#top", icon: "https://a.test/favicon.ico", png: "AAA"),
    ImportFaviconRow(page: "https://t.test/", icon: "https://t.test/favicon.ico", png: "BBB"),
    ImportFaviconRow(page: "https://elsewhere.test/", icon: "https://elsewhere.test/favicon.ico", png: "CCC"),
    ImportFaviconRow(page: "https://a.test/", icon: "https://a.test/new.ico", png: "DDD"),
  ]

  static func link(_ title: String, _ url: String?, added: Double? = nil) -> ImportBookmarkNode {
    ImportBookmarkNode(isFolder: false, title: title, url: url, dateAdded: added, role: nil, pageTitle: nil, children: nil)
  }

  static func folder(_ title: String, _ children: [ImportBookmarkNode], role: String? = nil) -> ImportBookmarkNode {
    ImportBookmarkNode(isFolder: true, title: title, url: nil, dateAdded: nil, role: role, pageTitle: nil, children: children)
  }

  static let tree = folder("", [
    folder("Bookmarks Bar", [link("A", "https://a.test/"), folder("F", [link("B", "https://b.test/")])], role: "toolbar"),
    folder("Other Bookmarks", [link("", "https://c.test/", added: 5)], role: "other"),
    link("Loose", "https://d.test/"),
  ])

  static func credentials(_ n: Int) -> [ImportCredential] {
    (1...max(n, 1)).prefix(n).map { ImportCredential(url: "https://site\($0).test/login", username: "user\($0)", password: "secret\($0)", realm: nil) }
  }
}

@MainActor
struct ImportRunTests {
  static let firefox = ImportBrowser(id: "firefox", name: "Firefox", family: .firefox, profiles: [ImportSourceProfile(id: "Default", name: "default-release", isDefault: true, available: [.bookmarks, .passwords])])
  static let zen = ImportBrowser(id: "zen", name: "Zen", family: .firefox, profiles: [ImportSourceProfile(id: "Default", name: "Default", isDefault: true, available: [.passwords])], sidebar: .zen)

  func settled(_ runs: ImportRuns) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now + .seconds(60)
    while runs.pendingWrites > 0 {
      if clock.now >= end { return false }
      await Task.yield()
    }
    return true
  }

  func setup(_ browsers: [ImportBrowser] = [ImportFixtures.chrome]) -> (ImportRuns, FakeImportEngine, Int) {
    let runs = ImportRuns()
    runs.browsers = browsers
    runs.writeDeadline = .seconds(300)
    runs.drainDeadline = .seconds(300)
    let session = runs.open()
    return (runs, FakeImportEngine(), session)
  }

  func request(_ kinds: [ImportKind], browser: String = "chrome", profiles: [String] = ["Default"], target: String = "default", runId: String = "r1") -> ImportRunRequest {
    ImportRunRequest(runId: runId, browserId: browser, profileIds: profiles, spaceIds: [], kinds: kinds, target: target, withoutKey: false)
  }

  static let carriedSpace = ImportSpaceRow(id: "s", name: "Space", color: "#123456", colors: ["#123456", "#ABCDEF"], emoji: "🌱", icon: "leaf", profileId: "Default", pinned: [], tabs: [], theme: "{}")

  @Test func spacesAreTheOnlySourceOfHasSpaces() {
    let empty = FakeImportEngine.read()
    let carried = FakeImportEngine.read(spaces: [Self.carriedSpace])
    #expect(!empty.hasSpaces)
    #expect(carried.hasSpaces)
    #expect(carried.spaces == [Self.carriedSpace])
  }

  @Test func readFiltersPreserveSidebarEmptyAndSelectedSetsAndOrdinaryNil() async {
    let selections = [[], ["z1"], ["unknown"]]
    for ids in selections {
      let (runs, engine, session) = setup([ImportFixtures.zen])
      let req = ImportRunRequest(runId: "r1", browserId: "zen", profileIds: ["a"], spaceIds: ids, kinds: [.bookmarks], target: "default", withoutKey: false)
      _ = await runs.run(req, session: session, engine: engine)
      #expect(engine.readSpaceIds == [Set(ids)])
    }
    let (runs, engine, session) = setup()
    _ = await runs.run(request([.bookmarks]), session: session, engine: engine)
    #expect(engine.readSpaceIds == [nil])
  }

  @Test func destinationForwardsEmojiAndSharingOnlyWhenCreating() async {
    let (runs, engine, session) = setup()
    let runner = ImportRunner(runs: runs, engine: engine, session: session)
    let first = await runner.destination("default", 0, "Original", "#0000FF", emoji: "🌱", shareWith: "work", stopped: { false })
    #expect(first == .profile("default"))
    #expect(engine.created.isEmpty)
    let next = await runner.destination("default", 1, "Garden", "#0000FF", emoji: "🌱", shareWith: "default", stopped: { false })
    #expect(next == .profile("new-Garden"))
    #expect(engine.created.first?.0 == "Garden")
    #expect(engine.created.first?.1 == "purple")
    #expect(engine.createdOptions.first?.0 == "🌱")
    #expect(engine.createdOptions.first?.1 == "default")
    engine.askAnswer = false
    let reused = await runner.destination("default", 2, "Work", nil, emoji: "🌱", shareWith: "default", stopped: { false })
    #expect(reused == .profile("work"))
    #expect(engine.created.count == 1)
    let independent = await runner.destination("default", 3, "Separate", nil, stopped: { false })
    #expect(independent == .profile("new-Separate"))
    #expect(engine.createdOptions.last?.0 == nil)
    #expect(engine.createdOptions.last?.1 == nil)
  }

  @Test func originMatchesTheJSPatternOnUTF16() {
    #expect(ImportOrigin.of(url: "https://a.test/login?x", realm: nil) == "https://a.test")
    #expect(ImportOrigin.of(url: "https://a.test/x", realm: "https://realm.test/") == "https://realm.test")
    #expect(ImportOrigin.of(url: "https://a.test/x", realm: "ftp://realm.test/") == "https://a.test")
    #expect(ImportOrigin.of(url: "https://a.test/\u{301}x", realm: nil) == "https://a.test")
    #expect(ImportOrigin.of(url: "\u{212A}ttps://a.test", realm: nil) == nil)
    #expect(ImportOrigin.of(url: "h\u{17F}tps://a.test", realm: nil) == nil)
    #expect(ImportOrigin.of(url: "https://a.test", realm: "http\u{301}s://realm.test") == nil)
    #expect(ImportOrigin.of(url: "HTTPS://A.test\n/x", realm: nil) == "HTTPS://A.test\n")
    #expect(ImportOrigin.of(url: "android://hash@com.app/", realm: nil) == "android://hash@com.app")
    #expect(ImportOrigin.of(url: "not a url", realm: nil) == nil)
  }

  @Test func profileColorMatchesTheJSHueBuckets() {
    #expect(ImportProfileColor.of("#ff0000") == "red")
    #expect(ImportProfileColor.of("00ff00") == "green")
    #expect(ImportProfileColor.of("#4285F4") == "blue")
    #expect(ImportProfileColor.of("#808080") == "neutral")
    #expect(ImportProfileColor.of("#0000ffAA") == "purple")
    #expect(ImportProfileColor.of("#zzzzzz") == nil)
    #expect(ImportProfileColor.of(nil) == nil)
  }

  @Test func profileNamesCompareLikeJSTrimAndLowercase() {
    #expect(ImportProfileName.same(" Work\u{FEFF}", "work"))
    #expect(ImportProfileName.same("WORK\u{00A0}", "work"))
    #expect(!ImportProfileName.same("caf\u{E9}", "cafe\u{301}"))
  }

  @Test func chromiumRunWritesCredentialsInSwiftAndForgetsOnce() async {
    let (runs, engine, session) = setup()
    let outcome = await runs.run(request([.passwords, .cookies, .autofill]), session: session, engine: engine)
    #expect(!outcome.cancelled)
    #expect(outcome.counts == ImportCounts(passwords: 3, cookies: 5, addresses: 1, cards: 1))
    #expect(outcome.status == [.passwords: .done, .cookies: .done, .autofill: .done])
    #expect(outcome.extensions.map(\.id) == ["ext"])
    #expect(outcome.extensionsProfile == "default")
    #expect(engine.written.map(\.0) == ["vault-1"])
    #expect(engine.written.first?.1 == "engine-default")
    #expect(engine.written.first?.2 == ["cookies", "autofill"])
    #expect(engine.saved.map(\.1) == ["https://site1.test", "https://site2.test", "https://site3.test"])
    #expect(engine.discarded.isEmpty)
    #expect(engine.forgets == 1)
    #expect(!engine.calls.contains { $0.hasPrefix("unlock") })
    #expect(engine.logs == ["[import] run r1 route=swift family=chromium"])
  }

  @Test func progressPublishesPendingThenActiveThenDone() async {
    let (runs, engine, session) = setup()
    _ = await runs.run(request([.passwords]), session: session, engine: engine)
    #expect(engine.published.map { $0.status[.passwords] } == [.pending, .active, .done])
    #expect(engine.published.allSatisfy { $0.runId == "r1" && $0.preparing == 1 })
  }

  @Test func firefoxUnlocksBeforeReadingPasswords() async {
    let (runs, engine, session) = setup([Self.firefox])
    _ = await runs.run(request([.passwords], browser: "firefox"), session: session, engine: engine)
    #expect(Array(engine.calls.prefix(2)) == ["unlock:firefox", "read:Default"])
    #expect(engine.forgets == 1)
  }

  @Test func aFailedReadMarksThatProfileAndTheNextGetsTheTarget() async {
    let (runs, engine, session) = setup()
    engine.reads["Default"] = .failure(.failed)
    let outcome = await runs.run(request([.passwords], profiles: ["Default", "Profile 1"]), session: session, engine: engine)
    #expect(outcome.failures == [ImportFailure(kind: .passwords, profiles: ["Person 1"])])
    #expect(engine.saved.allSatisfy { $0.0 == "engine-default" })
    #expect(engine.created.isEmpty)
  }

  @Test func aCancelledReadReturnsCancelledAndWritesNothing() async {
    let (runs, engine, session) = setup()
    engine.reads["Default"] = .failure(.cancelled)
    let outcome = await runs.run(request([.passwords, .cookies]), session: session, engine: engine)
    #expect(outcome.cancelled)
    #expect(engine.written.isEmpty)
    #expect(engine.saved.isEmpty)
    #expect(engine.forgets == 1)
  }

  @Test func cancellingPartwayThroughPasswordsStopsTheCount() async {
    let (runs, engine, session) = setup()
    engine.reads["Default"] = .success(FakeImportEngine.read(credentials: FakeImportEngine.credentials(5)))
    engine.onSave = { count in if count == 2 { runs.cancel(engine: engine) } }
    let outcome = await runs.run(request([.passwords, .cookies]), session: session, engine: engine)
    #expect(engine.saved.count == 2)
    #expect(outcome.counts.passwords == 2)
    #expect(outcome.counts.cookies == 5)
    #expect(outcome.notes == [ImportRunner.stoppedNote])
    #expect(!outcome.cancelled)
    #expect(engine.forgets == 1)
  }

  @Test func cancellingDuringALaterReadKeepsWhatEarlierProfilesSaved() async {
    let (runs, engine, session) = setup()
    engine.reads["Profile 1"] = .failure(.cancelled)
    engine.onRead = { count in if count == 2 { runs.cancel(engine: engine) } }
    let outcome = await runs.run(request([.passwords, .cookies], profiles: ["Default", "Profile 1"]), session: session, engine: engine)
    #expect(!outcome.cancelled)
    #expect(outcome.notes == [ImportRunner.stoppedNote])
    #expect(outcome.counts.passwords == 3)
    #expect(outcome.counts.cookies == 5)
    #expect(engine.created.isEmpty)
    #expect(engine.forgets == 1)
  }

  @Test func cancellingAfterAFailedLaterReadStopsBeforeTheNextProfile() async {
    let three = ImportBrowser(id: "chrome", name: "Google Chrome", family: .chromium, needsKeychain: true, keychainService: "Chrome Safe Storage", profiles: ImportFixtures.chrome.profiles + [ImportSourceProfile(id: "Profile 2", name: "Side", isDefault: false, available: ImportFixtures.chromeKinds)])
    let (runs, engine, session) = setup([three])
    engine.reads["Profile 1"] = .failure(.failed)
    engine.onRead = { count in if count == 2 { runs.cancel(engine: engine) } }
    let outcome = await runs.run(request([.passwords], profiles: ["Default", "Profile 1", "Profile 2"]), session: session, engine: engine)
    #expect(engine.readCount == 2)
    #expect(outcome.notes == [ImportRunner.stoppedNote])
    #expect(outcome.counts.passwords == 3)
  }

  @Test func aClashWithNoWindowToAskInFailsThatProfileAndFinishes() async {
    let (runs, engine, session) = setup()
    engine.reads["Profile 1"] = .success(FakeImportEngine.read(token: "vault-2", name: "Work"))
    engine.askAnswer = nil
    let outcome = await runs.run(request([.passwords, .cookies], profiles: ["Default", "Profile 1"]), session: session, engine: engine)
    #expect(!outcome.cancelled)
    #expect(outcome.counts.passwords == 3)
    #expect(outcome.failures.contains(ImportFailure(kind: .passwords, profiles: ["Work"])))
    #expect(outcome.status[.passwords] == .failed)
    #expect(outcome.notes == [ImportRunner.noDestinationNote("Work")])
    #expect(engine.discarded == ["vault-2"])
    #expect(engine.created.isEmpty)
  }

  @Test func aFailedNewProfileFailsThatProfileAndFinishes() async {
    let (runs, engine, session) = setup()
    engine.reads["Profile 1"] = .success(FakeImportEngine.read(token: "vault-2", name: "Side"))
    engine.createFails = true
    let outcome = await runs.run(request([.passwords, .cookies], profiles: ["Default", "Profile 1"]), session: session, engine: engine)
    #expect(!outcome.cancelled)
    #expect(outcome.counts.passwords == 3)
    #expect(outcome.failures.contains(ImportFailure(kind: .cookies, profiles: ["Work"])))
    #expect(outcome.notes == [ImportRunner.noDestinationNote("Side")])
    #expect(engine.discarded == ["vault-2"])
    #expect(engine.saved.count == 3)
  }

  @Test func cancellingBeforeTheVaultTakeDiscardsAndWritesNothing() async {
    let (runs, engine, session) = setup()
    engine.reads["Profile 1"] = .success(FakeImportEngine.read(token: "vault-2", name: "Work"))
    engine.beforeAnswer = { runs.cancel(engine: engine) }
    let outcome = await runs.run(request([.passwords, .cookies], profiles: ["Default", "Profile 1"]), session: session, engine: engine)
    #expect(outcome.notes == [ImportRunner.stoppedNote])
    #expect(engine.written.map(\.0) == ["vault-1"])
    #expect(engine.discarded == ["vault-2"])
    #expect(engine.saved.count == 3)
    #expect(engine.created.isEmpty)
  }

  @Test func aPrivateOrMissingTargetDiscardsTheVault() async {
    let (runs, engine, session) = setup()
    let outcome = await runs.run(request([.cookies], target: "incognito:w1@default"), session: session, engine: engine)
    #expect(engine.written.isEmpty)
    #expect(engine.discarded == ["vault-1"])
    #expect(outcome.counts.cookies == 0)
    let (runs2, engine2, session2) = setup()
    _ = await runs2.run(request([.cookies], target: "gone"), session: session2, engine: engine2)
    #expect(engine2.written.isEmpty)
    #expect(engine2.discarded == ["vault-1"])
  }

  @Test func aFailedNativeWriteMarksBothNativeKindsFailed() async {
    let (runs, engine, session) = setup()
    engine.nativeResult = nil
    let outcome = await runs.run(request([.cookies, .autofill]), session: session, engine: engine)
    #expect(outcome.status[.cookies] == .failed)
    #expect(outcome.status[.autofill] == .failed)
  }

  @Test func aClashAsksAndEitherCreatesOrReplaces() async {
    let (runs, engine, session) = setup()
    engine.reads["Profile 1"] = .success(FakeImportEngine.read(token: "vault-2", name: " work "))
    _ = await runs.run(request([.passwords], profiles: ["Default", "Profile 1"]), session: session, engine: engine)
    #expect(engine.calls.filter { $0 == "ask" }.count == 1)
    #expect(engine.created.map(\.0) == [" work "])

    let (runs2, engine2, session2) = setup()
    engine2.reads["Profile 1"] = .success(FakeImportEngine.read(token: "vault-2", name: "Work"))
    engine2.askAnswer = false
    _ = await runs2.run(request([.passwords], profiles: ["Default", "Profile 1"]), session: session2, engine: engine2)
    #expect(engine2.created.isEmpty)
    #expect(engine2.saved.suffix(3).allSatisfy { $0.0 == "engine-work" })
  }

  @Test func aNewProfileWithoutAClashTakesTheSourceColor() async {
    let (runs, engine, session) = setup()
    engine.reads["Profile 1"] = .success(FakeImportEngine.read(token: "vault-2", name: "Side"))
    _ = await runs.run(request([.passwords], profiles: ["Default", "Profile 1"]), session: session, engine: engine)
    #expect(engine.created.map(\.0) == ["Side"])
    #expect(engine.created.first?.1 == "green")
    #expect(!engine.calls.contains("ask"))
  }

  @Test func disposingDuringTheClashCancelsTheRunAndDiscards() async {
    let (runs, engine, session) = setup()
    engine.reads["Profile 1"] = .success(FakeImportEngine.read(token: "vault-2", name: "Work"))
    engine.askAnswer = nil
    engine.beforeAnswer = { runs.dispose(engine: engine) }
    let outcome = await runs.run(request([.passwords, .cookies], profiles: ["Default", "Profile 1"]), session: session, engine: engine)
    #expect(outcome.notes == [ImportRunner.stoppedNote])
    #expect(engine.discarded == ["vault-2"])
    #expect(engine.created.isEmpty)
    #expect(engine.calls.contains("dismiss"))
  }

  @Test func warningsBecomeNotesUnlessTheKindFailed() async {
    let (runs, engine, session) = setup()
    engine.reads["Default"] = .success(FakeImportEngine.read(failed: [.cookies], warnings: [
      ImportReadWarning(kind: .passwords, code: "skipped", message: "2 passwords were skipped"),
      ImportReadWarning(kind: .cookies, code: "undecryptable", message: "3 cookies couldn't be read"),
      ImportReadWarning(kind: .passwords, code: "other", message: "ignored"),
    ]))
    let outcome = await runs.run(request([.passwords, .cookies]), session: session, engine: engine)
    #expect(outcome.notes == ["2 passwords were skipped."])
    #expect(outcome.status[.cookies] == .failed)
  }

  @Test func safeModeRefusesSeveralProfiles() async {
    let (runs, engine, session) = setup()
    engine.safeMode = true
    let outcome = await runs.run(request([.passwords], profiles: ["Default", "Profile 1"]), session: session, engine: engine)
    #expect(outcome.notes == ["Import one source profile into an existing profile in safe mode."])
    #expect(outcome.failures == [ImportFailure(kind: .passwords, profiles: ["Person 1", "Work"])])
    #expect(engine.calls == ["refused"])
  }

  @Test func aDrainWaitsForTheSwiftRunAndRevokesTheSession() async {
    let (runs, engine, session) = setup()
    engine.holdRead = true
    engine.cancelLeavesReadHeld = true
    var started = false
    engine.readStarted = { started = true }
    let running = Task { await runs.run(request([.passwords]), session: session, engine: engine) }
    while !started { await Task.yield() }
    let draining = Task { await runs.drain(engine: engine) }
    for _ in 0..<20 { await Task.yield() }
    #expect(runs.drains == 1)
    #expect(!runs.admitted(session))
    engine.releaseRead()
    let outcome = await running.value
    await draining.value
    #expect(outcome.cancelled)
    #expect(runs.drains == 0)
    #expect(!runs.admitted(session))
    #expect(runs.admitted(runs.open()))
    #expect(engine.calls.contains("cancelRead"))
  }

  @Test func bookmarkDraftsFollowTheJSShape() {
    #expect(ImportBookmarks.draft(FakeImportEngine.link("", "https://c.test/", added: 5)) == .object(["title": "https://c.test/", "url": "https://c.test/", "addedAt": .number(5)]))
    #expect(ImportBookmarks.draft(FakeImportEngine.link("", nil)) == .object(["title": "", "url": ""]))
    #expect(ImportBookmarks.draft(FakeImportEngine.folder("F", [])) == .object(["title": "F", "children": .array([])]))
    let (toolbar, other) = ImportBookmarks.split(FakeImportEngine.tree)
    #expect(toolbar.map(\.title) == ["A", "F"])
    #expect(other.map(\.title) == ["", "Loose"])
    #expect(ImportBookmarks.linkCount(toolbar + other) == 4)
  }

  @Test func anEmptyBarTakesTheLinksAndAFullOtherGetsTheImportedFolder() {
    let parents = ImportBookmarkParents(bar: "bar", other: "other", barEmpty: true, otherEmpty: false)
    let (toolbar, other) = ImportBookmarks.split(FakeImportEngine.tree)
    let edits = ImportBookmarks.edits(profile: "default", toolbar: toolbar, other: other, parents: parents, browserName: "Google Chrome")
    #expect(edits.map(\.method) == ["expectChildren", "addBookmarkTree", "addBookmarkTree"])
    #expect(edits[0].args == [.string("default"), .string("bar"), .array([])])
    #expect(edits[1].args[2] == .string("bar"))
    #expect(edits[2].args[2] == .string("other"))
    #expect(edits[2].args[1].array?.first?["title"]?.string == "Imported from Google Chrome")
  }

  @Test func stepsRunInTheJSOrder() async {
    let (runs, engine, session) = setup()
    engine.reads["Default"] = .success(FakeImportEngine.read(bookmarks: FakeImportEngine.tree, tabs: [ImportTabRow(url: "https://t.test/", title: "T", pinned: false, customTitle: nil)],
                                                            favorites: [ImportTabRow(url: "https://f.test/", title: "F", pinned: false, customTitle: "Fav")]))
    let outcome = await runs.run(request([.bookmarks, .passwords, .cookies, .tabs, .favorites]), session: session, engine: engine)
    #expect(engine.steps == ["bookmarks", "native", "workspace", "save", "save", "save"])
    #expect(outcome.counts.bookmarks == 4)
    #expect(outcome.counts.tabs == 2)
    let windows = engine.workspaces.first?.1 ?? []
    #expect(windows.count == 2)
    #expect(windows.first?["group"]?.string == "Imported")
    #expect(windows.last?["pinnedAgainst"]?.string == "tiles")
    #expect(windows.last?["tabs"]?.array?.first?["pinned"] == .bool(true))
    #expect(windows.last?["tabs"]?.array?.first?["customTitle"]?.string == "Fav")
  }

  @Test func anArcRunWithoutSpacesRunsInSwiftAndListsExtensions() async {
    let (runs, engine, session) = setup([ImportFixtures.arc])
    engine.reads["Default"] = .success(FakeImportEngine.read(bookmarks: FakeImportEngine.tree, favorites: [ImportTabRow(url: "https://f.test/", title: "F", pinned: false, customTitle: nil)]))
    let outcome = await runs.run(request([.bookmarks, .passwords, .favorites], browser: "arc"), session: session, engine: engine)
    #expect(outcome.counts.bookmarks == 4)
    #expect(outcome.counts.passwords == 3)
    #expect(outcome.extensions.map(\.id) == ["ext"])
    let windows = engine.workspaces.first?.1 ?? []
    #expect(windows.count == 1)
    #expect(windows.first?["pinnedAgainst"]?.string == "tiles")
  }

  @Test func aSidebarSourcePicksProfilesThroughTheirSpacesLikeJS() async {
    let (runs, engine, session) = setup([ImportFixtures.zen])
    let req = ImportRunRequest(runId: "r1", browserId: "zen", profileIds: ["b"], spaceIds: ["z1"], kinds: [.bookmarks], target: "default", withoutKey: false)
    _ = await runs.run(req, session: session, engine: engine)
    #expect(engine.calls.filter { $0.hasPrefix("read:") } == ["read:a", "read:b"])
    #expect(engine.readSpaceIds == [Set(["z1"]), Set(["z1"])])
    #expect(engine.published.first?.preparing == 1)
  }

  @Test func aSidebarSourceTakesOnlyTheReadColorForANewProfile() async {
    let colored = [ImportSourceProfile(id: "a", name: "Default", color: "#5B8DEF", isDefault: true, available: [.bookmarks]), ImportSourceProfile(id: "b", name: "Spare", color: "#5B8DEF", isDefault: false, available: [.bookmarks])]
    for (sidebar, expected) in [(ImportSidebar.zen, nil as String?), (nil, ImportProfileColor.of("#5B8DEF"))] {
      let browser = ImportBrowser(id: "zen", name: "Zen", family: .firefox, profiles: colored, sidebar: sidebar)
      let (runs, engine, session) = setup([browser])
      let req = ImportRunRequest(runId: "r1", browserId: "zen", profileIds: ["a", "b"], spaceIds: [], kinds: [.bookmarks], target: "default", withoutKey: false)
      _ = await runs.run(req, session: session, engine: engine)
      #expect(engine.created.map(\.0) == ["Spare"])
      #expect(engine.created.first?.1 == expected)
    }
    #expect(ImportProfileColor.of("#5B8DEF") != nil)
  }

  @Test func tabsFromASpacesSourceAreLeftOut() async {
    let (runs, engine, session) = setup()
    engine.reads["Default"] = .success(FakeImportEngine.read(tabs: [ImportTabRow(url: "https://t.test/", title: "T", pinned: false, customTitle: nil)], spaces: [Self.carriedSpace]))
    _ = await runs.run(request([.tabs]), session: session, engine: engine)
    #expect(engine.workspaces.isEmpty)
  }

  @Test func missingRootsAreCreatedBeforeBookmarksArePlaced() async {
    let (runs, engine, session) = setup()
    engine.parents = nil
    engine.rootsAppearOnSubmit = true
    engine.reads["Default"] = .success(FakeImportEngine.read(bookmarks: FakeImportEngine.tree))
    let outcome = await runs.run(request([.bookmarks]), session: session, engine: engine)
    #expect(engine.bookmarkSubmits.first == [BookmarkMutation(method: "addBookmarkTree", args: [.string("default"), .array([])])])
    #expect(engine.bookmarkSubmits.count == 2)
    #expect(outcome.counts.bookmarks == 4)
  }

  @Test func aConditionFailureRetriesUpToThreeTimes() async {
    let (runs, engine, session) = setup()
    engine.conditionFailures = 1
    engine.reads["Default"] = .success(FakeImportEngine.read(bookmarks: FakeImportEngine.tree))
    let once = await runs.run(request([.bookmarks]), session: session, engine: engine)
    #expect(engine.bookmarkSubmits.count == 2)
    #expect(once.counts.bookmarks == 4)

    let (runs2, engine2, session2) = setup()
    engine2.conditionFailures = 3
    engine2.reads["Default"] = .success(FakeImportEngine.read(bookmarks: FakeImportEngine.tree))
    let thrice = await runs2.run(request([.bookmarks, .passwords]), session: session2, engine: engine2)
    #expect(engine2.bookmarkSubmits.count == 3)
    #expect(thrice.counts.bookmarks == 0)
    #expect(thrice.status[.bookmarks] == .failed)
    #expect(engine2.bookmarkReports == 1)
    #expect(thrice.counts.passwords == 3)
  }

  @Test func cancellingAfterBookmarksSavesNothingMore() async {
    let (runs, engine, session) = setup()
    engine.onBookmarkSubmit = { runs.cancel(engine: engine) }
    engine.reads["Default"] = .success(FakeImportEngine.read(bookmarks: FakeImportEngine.tree, tabs: [ImportTabRow(url: "https://t.test/", title: "T", pinned: false, customTitle: nil)]))
    let outcome = await runs.run(request([.bookmarks, .passwords, .cookies, .tabs]), session: session, engine: engine)
    #expect(engine.steps == ["bookmarks"])
    #expect(outcome.notes == [ImportRunner.stoppedNote])
    #expect(outcome.counts.bookmarks == 4)
    #expect(engine.discarded == ["vault-1"])
  }

  @Test func aDrainAfterBookmarksEndsAsACancelledRun() async {
    let (runs, engine, session) = setup()
    engine.onBookmarkSubmit = { Task { @MainActor in await runs.drain(engine: engine) } }
    engine.reads["Default"] = .success(FakeImportEngine.read(bookmarks: FakeImportEngine.tree))
    let outcome = await runs.run(request([.bookmarks, .passwords, .cookies]), session: session, engine: engine)
    #expect(outcome.cancelled)
    #expect(engine.steps == ["bookmarks"])
    #expect(engine.discarded == ["vault-1"])
  }

  @Test func refusedThemeReceiptKeepsCompletedSidebarStepsDone() async {
    let (runs, engine, session) = setup([ImportFixtures.arc])
    engine.themeCommitAnswer = false
    let space = ImportSidebarRunTests.space("s1", theme: ImportArcThemeTests.red)
    engine.reads["Default"] = .success(FakeImportEngine.read(spaces: [space]))
    let kinds: [ImportKind] = [.tabs, .spaces, .pinnedTabs]
    let request = ImportRunRequest(runId: "r1", browserId: "arc", profileIds: ["Default"], spaceIds: ["s1"], kinds: kinds, target: "default", withoutKey: false)
    let outcome = await runs.run(request, session: session, engine: engine)
    #expect(outcome.counts.tabs == 2)
    #expect(engine.themeAdoptions == ["default"])
    for kind in kinds { #expect(outcome.status[kind] == .done) }
    #expect(outcome.notes == ["The theme was applied, but its Sync acknowledgement could not be saved."])
  }

  @Test func tabsTheWorkspaceRefusesAreFailed() async {
    let (runs, engine, session) = setup()
    engine.workspaceResult = nil
    engine.reads["Default"] = .success(FakeImportEngine.read(tabs: [ImportTabRow(url: "https://t.test/", title: "T", pinned: false, customTitle: nil)]))
    let outcome = await runs.run(request([.tabs, .passwords]), session: session, engine: engine)
    #expect(outcome.status[.tabs] == .failed)
    #expect(outcome.counts.tabs == 0)
    #expect(outcome.counts.passwords == 3)
  }

  @Test func parentsNeedOnlyAViewNotSyncReadiness() {
    let document: JSONValue = ["nodes": ["bar@e": ["kind": "folder", "children": .array([])], "other@e": ["kind": "folder", "children": .array(["x"])]], "roots": [:]]
    let parents = ImportBookmarkWrites.parents(hasView: true, document: document, bar: "bar@e", other: "other@e")
    #expect(parents == ImportBookmarkParents(bar: "bar@e", other: "other@e", barEmpty: true, otherEmpty: false))
    #expect(ImportBookmarkWrites.parents(hasView: false, document: document, bar: "bar@e", other: "other@e") == nil)
    #expect(ImportBookmarkWrites.parents(hasView: true, document: ["nodes": [:]], bar: "bar@e", other: "other@e") == nil)
  }

  struct Stale: Error {}

  @Test func aStaleBindingIsWaitedOutWithTheSameBinding() async throws {
    var tries = 0
    var slept: [Duration] = []
    let held = try await ImportBookmarkWrites.whileEngineHolds(binding: { "engine-1/7" }, isStale: { $0 is Stale }, sleep: { slept.append($0) }) { binding in
      tries += 1
      #expect(binding == "engine-1/7")
      if tries <= 2 { throw Stale() }
    }
    #expect(held == "engine-1/7")
    #expect(tries == 3)
    #expect(slept == [.milliseconds(25), .milliseconds(50)])
  }

  @Test func aStaleBindingGivesUpWhenTheEngineChanges() async {
    var bindings = ["engine-1/7", "engine-2/8"]
    var tries = 0
    await #expect(throws: Stale.self) {
      _ = try await ImportBookmarkWrites.whileEngineHolds(binding: { bindings.removeFirst() }, isStale: { $0 is Stale }, sleep: { _ in }) { _ in
        tries += 1
        throw Stale()
      }
    }
    #expect(tries == 1)
  }

  @Test func aStaleBindingGivesUpAfterTheRetryWindow() async {
    var clock = ContinuousClock.now
    var tries = 0
    await #expect(throws: Stale.self) {
      _ = try await ImportBookmarkWrites.whileEngineHolds(binding: { "engine-1/7" }, isStale: { $0 is Stale }, sleep: { clock += $0 + .seconds(4) }, now: { clock }) { _ in
        tries += 1
        throw Stale()
      }
    }
    #expect(tries == 4)
  }

  @Test func aCancelledTaskStopsRetryingAStaleBinding() async {
    var tries = 0
    let task = Task { @MainActor in
      try await ImportBookmarkWrites.whileEngineHolds(binding: { "engine-1/7" }, isStale: { $0 is Stale }, sleep: { _ in }) { _ in
        tries += 1
        withUnsafeCurrentTask { $0?.cancel() }
        throw Stale()
      }
    }
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(tries == 1)
  }

  @Test func otherErrorsAreNotRetried() async {
    var tries = 0
    await #expect(throws: ImportBookmarkWriteFailure.self) {
      _ = try await ImportBookmarkWrites.whileEngineHolds(binding: { "engine-1/7" }, isStale: { $0 is Stale }, sleep: { _ in }) { _ in
        tries += 1
        throw ImportBookmarkWriteFailure.conditionFailed
      }
    }
    #expect(tries == 1)
  }

  @Test func faviconPagesFollowTheJSPageKey() {
    #expect(ImportFavicons.page("https://a.test/#x") == "https://a.test/")
    #expect(ImportFavicons.page("https://a.test/a#b#c") == "https://a.test/a")
    #expect(ImportFavicons.page("a#b\nc") == "a#b\nc")
    #expect(ImportFavicons.page("x\n#y") == "x\n")
    #expect(ImportFavicons.page("https://a.test/") == "https://a.test/")
  }

  @Test func faviconsAreChosenForToolbarFavoritesAndTabsWithoutSpaces() {
    let tab = ImportTabRow(url: "https://t.test/", title: "T", pinned: false, customTitle: nil)
    let read = FakeImportEngine.read(tabs: [tab], favicons: FakeImportEngine.icons)
    #expect(ImportFavicons.chosen(read).map(\.png) == ["BBB"])
    #expect(ImportFavicons.chosen(FakeImportEngine.read(bookmarks: FakeImportEngine.tree, tabs: [tab], favicons: FakeImportEngine.icons)).map(\.png) == ["AAA", "BBB", "DDD"])
    let toolbar = FakeImportEngine.folder("", [FakeImportEngine.folder("Bar", [FakeImportEngine.link("A", "https://a.test/")], role: "toolbar")])
    let withToolbar = FakeImportEngine.read(bookmarks: toolbar, tabs: [tab], spaces: [Self.carriedSpace], favicons: FakeImportEngine.icons)
    #expect(ImportFavicons.chosen(withToolbar).map(\.png) == ["AAA", "DDD"])
    #expect(ImportFavicons.byPage(ImportFavicons.chosen(withToolbar)).map { $0.page + "=" + $0.favicon.png } == ["https://a.test/=DDD"])
  }

  @Test func historyKeepsHTTPAndFileRowsCaseSensitivelyAndCountsDistinctURLs() {
    let usable = ImportHistory.usable(FakeImportEngine.historyRows)
    #expect(usable.map(\.title) == ["H1", "H1 again", "X"])
    #expect(Set(usable.map(\.url)).count == 2)
  }

  @Test func historyOfAnyAgeIsKeptAndOnlyTheSchemeIsFiltered() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let day = 86_400_000.0
    let at = now.timeIntervalSince1970 * 1000
    let rows = [
      ImportHistoryRow(url: "https://recent.test/", title: "Recent", visits: 3, lastVisit: at - 89 * day),
      ImportHistoryRow(url: "https://old.test/", title: "Old", visits: 9, lastVisit: at - 400 * day),
      ImportHistoryRow(url: "https://untitled.test/", title: "", visits: 1, lastVisit: at - 3_600_000),
      ImportHistoryRow(url: "ftp://files.test/", title: "Files", visits: 1, lastVisit: at - 3_600_000),
    ]
    #expect(ImportHistory.usable(rows).map(\.url) == ["https://recent.test/", "https://old.test/", "https://untitled.test/"])
  }

  @Test func faviconsAndHistoryRunInTheJSOrder() async {
    let (runs, engine, session) = setup()
    runs.devTrace = []
    let toolbar = FakeImportEngine.folder("", [FakeImportEngine.folder("Bar", [FakeImportEngine.link("A", "https://a.test/")], role: "toolbar")])
    let tab = ImportTabRow(url: "https://t.test/", title: "T", pinned: false, customTitle: nil)
    engine.historyReceipt = 1
    engine.reads["Default"] = .success(FakeImportEngine.read(bookmarks: toolbar, tabs: [tab], history: FakeImportEngine.historyRows, favicons: FakeImportEngine.icons))
    let outcome = await runs.run(request([.bookmarks, .history, .passwords, .cookies, .tabs]), session: session, engine: engine)
    #expect(await settled(runs))
    #expect(runs.devTrace == ["favicons", "bookmarks", "history", "native", "workspace", "passwords"])
    #expect(engine.steps == ["adoptFavicons", "bookmarks", "history", "native", "workspace", "save", "save", "save"])
    #expect(outcome.counts.history == 1)
    #expect(engine.historyWrites.first?.1.map(\.title) == ["H1", "H1 again", "X"])
    #expect(engine.historyWrites.first?.0 == "engine-default")
    #expect(engine.historyWrites.first?.1.count == 3)
    #expect(engine.faviconAdoptions.first?.1.map(\.png) == ["AAA", "BBB", "DDD"])
    #expect(engine.faviconStores.first?.0 == "engine-default")
  }

  @Test func aMissingHistoryReceiptFailsWithoutReplayingTheWrite() async {
    let (runs, engine, session) = setup()
    engine.historyReceipt = nil
    engine.reads["Default"] = .success(FakeImportEngine.read(history: FakeImportEngine.historyRows))
    let outcome = await runs.run(request([.history]), session: session, engine: engine)
    #expect(await settled(runs))
    #expect(outcome.counts.history == 0)
    #expect(outcome.status[.history] == .failed)
    #expect(engine.historyWrites.count == 1)
    #expect(!engine.logs.contains { $0.contains("h1.test") || $0.contains("tmp/x") })
  }

  @Test func delayedHistoryWriteReceivesExactlyOneImport() async {
    let (runs, engine, session) = setup()
    engine.historyWriteSuspensions = 8
    engine.reads["Default"] = .success(FakeImportEngine.read(history: FakeImportEngine.historyRows))
    let outcome = await runs.run(request([.history]), session: session, engine: engine)
    #expect(outcome.counts.history == 3)
    #expect(engine.historyWrites.map(\.0) == ["engine-default"])
    #expect(engine.historyWrites.first?.1 == ImportHistory.usable(FakeImportEngine.historyRows))
  }

  @Test func aStuckEngineWriteHoldsTheRunOnlyUntilItsDeadline() async {
    let (runs, engine, session) = setup()
    runs.writeDeadline = .milliseconds(30)
    engine.holdHistoryWrite = true
    engine.reads["Default"] = .success(FakeImportEngine.read(history: FakeImportEngine.historyRows))
    let outcome = await runs.run(request([.history]), session: session, engine: engine)
    #expect(outcome.counts.history == 0)
    #expect(outcome.status[.history] == .failed)
    #expect(engine.logs.contains("[import] history receipt unavailable"))
    #expect(engine.historyWrites.isEmpty)
    engine.releaseHistoryWrite()
    #expect(await settled(runs))
    #expect(engine.historyWrites.count == 1)
  }

  @Test func cancellingDuringTheHistoryWaitEndsTheWait() async {
    let (runs, engine, session) = setup()
    runs.writeDeadline = .seconds(300)
    engine.holdHistoryWrite = true
    engine.onHistoryWrite = { runs.cancel(engine: engine) }
    engine.reads["Default"] = .success(FakeImportEngine.read(history: FakeImportEngine.historyRows))
    let clock = ContinuousClock()
    let started = clock.now
    let outcome = await runs.run(request([.history, .cookies]), session: session, engine: engine)
    #expect(clock.now - started < .seconds(150))
    #expect(engine.historyWrites.isEmpty)
    #expect(outcome.notes == [ImportRunner.stoppedNote])
    engine.releaseHistoryWrite()
    #expect(await settled(runs))
  }

  @Test func faviconsAreAdoptedBeforeBookmarksArePlaced() async {
    let (runs, engine, session) = setup()
    engine.faviconAdoptionSuspensions = 8
    let toolbar = FakeImportEngine.folder("", [FakeImportEngine.folder("Bar", [FakeImportEngine.link("A", "https://a.test/")], role: "toolbar")])
    engine.reads["Default"] = .success(FakeImportEngine.read(bookmarks: toolbar, favicons: FakeImportEngine.icons))
    _ = await runs.run(request([.bookmarks]), session: session, engine: engine)
    #expect(engine.faviconAdoptions.count == 1)
    #expect(engine.faviconsAdoptedAtBookmarks == [true])
  }

  @Test func aDrainGivesUpOnAStuckWriteAfterItsDeadlineAndSaysSo() async {
    let (runs, engine, session) = setup()
    runs.writeDeadline = .milliseconds(10)
    runs.drainDeadline = .milliseconds(50)
    engine.holdHistoryWrite = true
    engine.reads["Default"] = .success(FakeImportEngine.read(history: FakeImportEngine.historyRows))
    _ = await runs.run(request([.history]), session: session, engine: engine)
    var drained = false
    let draining = Task { @MainActor in
      await runs.drain(engine: engine)
      drained = true
    }
    let clock = ContinuousClock()
    let bound = clock.now + .seconds(60)
    while !drained && clock.now < bound { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(drained)
    #expect(engine.logs.contains("[import] drain left 1 write running"))
    engine.releaseHistoryWrite()
    await draining.value
  }

  @Test func aPrivateDestinationTakesNoHistoryOrFavicons() async {
    let (runs, engine, session) = setup()
    let tab = ImportTabRow(url: "https://t.test/", title: "T", pinned: false, customTitle: nil)
    engine.reads["Default"] = .success(FakeImportEngine.read(tabs: [tab], history: FakeImportEngine.historyRows, favicons: FakeImportEngine.icons))
    let outcome = await runs.run(request([.history, .tabs], target: "incognito:default"), session: session, engine: engine)
    #expect(await settled(runs))
    #expect(engine.historyWrites.isEmpty)
    #expect(engine.faviconAdoptions.isEmpty)
    #expect(engine.faviconStores.isEmpty)
    #expect(outcome.counts.history == 0)
  }

  @Test func cancellingDuringHistoryStopsBeforeTheNativeWrite() async {
    let (runs, engine, session) = setup()
    engine.onHistoryWrite = { runs.cancel(engine: engine) }
    engine.reads["Default"] = .success(FakeImportEngine.read(history: FakeImportEngine.historyRows))
    let outcome = await runs.run(request([.history, .passwords, .cookies]), session: session, engine: engine)
    #expect(engine.steps == ["history"])
    #expect(outcome.notes == [ImportRunner.stoppedNote])
    #expect(engine.discarded == ["vault-1"])
  }

  @Test func aDrainWaitsForPendingHistoryWrites() async {
    let (runs, engine, session) = setup()
    runs.writeDeadline = .milliseconds(10)
    engine.holdHistoryWrite = true
    engine.reads["Default"] = .success(FakeImportEngine.read(history: FakeImportEngine.historyRows))
    _ = await runs.run(request([.history]), session: session, engine: engine)
    var drained = false
    let draining = Task { @MainActor in
      await runs.drain(engine: engine)
      drained = true
    }
    for _ in 0..<20 { await Task.yield() }
    #expect(!drained)
    #expect(runs.pendingWrites == 1)
    engine.releaseHistoryWrite()
    await draining.value
    #expect(drained)
    #expect(engine.historyWrites.count == 1)
  }

  @Test func historyAndFaviconRowsNeverPrint() {
    let row = FakeImportEngine.historyRows[0]
    let icon = FakeImportEngine.icons[0]
    #expect(!"\(row) \(String(reflecting: row)) \(icon) \(String(reflecting: icon))".contains("test"))
  }

  @Test func credentialsNeverPrint() {
    let credential = ImportCredential(url: "https://a.test", username: "me", password: "hunter2", realm: nil)
    let read = FakeImportEngine.read(credentials: [credential])
    for text in [String(describing: credential), String(reflecting: credential), "\(credential)", String(describing: read), String(reflecting: read), "\(read)"] {
      #expect(!text.contains("hunter2"))
      #expect(!text.contains("me"))
    }
  }

  @Test func aBookmarksFileIsPlacedUnderTheTargetAsImportedFromHTMLFile() async {
    let (runs, engine, session) = setup()
    engine.parents = ImportBookmarkParents(bar: "bar", other: "other", barEmpty: false, otherEmpty: false)
    let outcome = await runs.importBookmarksFile(target: "work", session: session, engine: engine)
    #expect(outcome == .imported(ImportCounts(bookmarks: 4), failed: []))
    #expect(engine.calls == ["choose:bookmarksHTML", "readFile:/fixtures/bookmarks.html"])
    #expect(engine.bookmarkSubmits.count == 1)
    let edits = engine.bookmarkSubmits.first ?? []
    #expect(edits.map(\.method) == ["addBookmarkTree", "addBookmarkTree"])
    #expect(edits.allSatisfy { $0.args.first == .string("work") })
    #expect(edits.allSatisfy { $0.args[1].array?.first?["title"]?.string == "Imported from HTML File" })
    #expect(engine.logs.contains("[import] file bookmarksHTML route=swift"))
    #expect(engine.bookmarkReports == 0)
  }

  @Test func noChosenFileIsACancelAndReadsNothing() async {
    let (runs, engine, session) = setup()
    engine.chosenFile = nil
    let outcome = await runs.importBookmarksFile(target: "default", session: session, engine: engine)
    #expect(outcome == .cancelled)
    #expect(engine.calls == ["choose:bookmarksHTML"])
    #expect(engine.bookmarkSubmits.isEmpty)
  }

  @Test func anUnreadableBookmarksFileIsInvalidAndPlacesNothing() async {
    let (runs, engine, session) = setup()
    engine.fileRoots = [:]
    let outcome = await runs.importBookmarksFile(target: "default", session: session, engine: engine)
    #expect(outcome == .failed(code: "invalid"))
    #expect(engine.bookmarkSubmits.isEmpty)
    #expect(engine.bookmarkReports == 0)
  }

  @Test func aBookmarksFileWithNoEntriesImportsNothingWithoutFailing() async {
    let (runs, engine, session) = setup()
    engine.fileRoots = ["/fixtures/bookmarks.html": FakeImportEngine.folder("", [])]
    let outcome = await runs.importBookmarksFile(target: "default", session: session, engine: engine)
    #expect(outcome == .imported(ImportCounts(), failed: []))
    #expect(engine.bookmarkSubmits.isEmpty)
  }

  @Test func aFailedBookmarksFileWriteIsReportedAndFailsBookmarks() async {
    let (runs, engine, session) = setup()
    engine.bookmarkFails = true
    let outcome = await runs.importBookmarksFile(target: "default", session: session, engine: engine)
    #expect(outcome == .imported(ImportCounts(), failed: [.bookmarks]))
    #expect(engine.bookmarkReports == 1)
  }

  @Test func aConditionFailureOnABookmarksFileRetriesLikeARun() async {
    let (runs, engine, session) = setup()
    engine.conditionFailures = 2
    let outcome = await runs.importBookmarksFile(target: "default", session: session, engine: engine)
    #expect(outcome == .imported(ImportCounts(bookmarks: 4), failed: []))
    #expect(engine.bookmarkSubmits.count == 3)
  }

  @Test func aDrainWhileTheFileIsChosenEndsCancelledBeforeReading() async {
    let (runs, engine, session) = setup()
    engine.onChoose = { await runs.drain(engine: engine) }
    let outcome = await runs.importBookmarksFile(target: "default", session: session, engine: engine)
    #expect(outcome == .cancelled)
    #expect(engine.calls.filter { $0.hasPrefix("choose") || $0.hasPrefix("readFile") } == ["choose:bookmarksHTML"])
    #expect(engine.bookmarkSubmits.isEmpty)
  }

  @Test func aDrainWaitsForTheBookmarksFileAndEndsItCancelled() async {
    let (runs, engine, session) = setup()
    var drained = false
    var draining: Task<Void, Never>?
    engine.onBookmarkSubmit = {
      draining = Task { @MainActor in
        await runs.drain(engine: engine)
        drained = true
      }
    }
    let outcome = await runs.importBookmarksFile(target: "default", session: session, engine: engine)
    #expect(!drained)
    #expect(outcome == .cancelled)
    await draining?.value
    #expect(drained)
    #expect(!runs.admitted(session))
  }

  @Test func aRevokedSessionNeverOpensTheChooser() async {
    let (runs, engine, session) = setup()
    await runs.drain(engine: engine)
    let outcome = await runs.importBookmarksFile(target: "default", session: session, engine: engine)
    #expect(outcome == .cancelled)
    #expect(!engine.calls.contains { $0.hasPrefix("choose") || $0.hasPrefix("readFile") })
  }

  func safari(_ runs: ImportRuns, _ engine: FakeImportEngine, _ session: Int, _ source: ImportSafariSource = .export(path: "/fixtures/Safari Export.zip"), target: String = "default", cookies: Bool = false) async -> ImportFileOutcome {
    await runs.importSafari(source, target: target, cookies: cookies, session: session, engine: engine)
  }

  @Test func aSafariExportAppliesInTheJSOrderWithAutofillOnly() async {
    let (runs, engine, session) = setup()
    let outcome = await safari(runs, engine, session)
    guard case let .imported(counts, failed) = outcome else { Issue.record("not imported: \(outcome)"); return }
    #expect(failed.isEmpty)
    #expect(engine.steps == ["bookmarks", "history", "native", "workspace", "save", "save", "save"])
    #expect(engine.calls.contains("readSafari:export:/fixtures/Safari Export.zip"))
    #expect(engine.written.map(\.2) == [["autofill"]])
    #expect(counts.bookmarks == 4)
    #expect(counts.history == 3)
    #expect(counts.tabs == 2)
    #expect(counts.passwords == 3)
    #expect(engine.bookmarkSubmits.first?.last?.args[1].array?.first?["title"]?.string == "Imported from Safari")
    #expect(engine.workspaces.first?.1.first?["group"]?.string == "Imported")
    #expect(engine.historyWrites.map(\.0) == ["engine-default"])
    #expect(engine.discarded.isEmpty)
    #expect(engine.logs.contains("[import] file safariExport route=swift"))
  }

  @Test func safariDirectWritesCookiesOnlyWhenAsked() async {
    for (cookies, kinds) in [(true, ["cookies", "autofill"]), (false, ["autofill"])] {
      let (runs, engine, session) = setup()
      let outcome = await safari(runs, engine, session, .direct, cookies: cookies)
      guard case .imported = outcome else { Issue.record("not imported: \(outcome)"); continue }
      #expect(engine.calls.contains("readSafari:direct"))
      #expect(engine.written.map(\.2) == [kinds])
      #expect(engine.logs.contains("[import] file safariDirect route=swift"))
    }
  }

  @Test func largeSafariHistoryWaitsForItsReceipt() async {
    let (runs, engine, session) = setup()
    runs.writeDeadline = .milliseconds(1)
    let count = 150_000
    let rows = (0..<count).map {
      ImportHistoryRow(url: "https://safari-history.test/\($0)", title: "Visit", visits: 1, lastVisit: 1)
    }
    engine.safariRead = .success(FakeImportEngine.read(token: nil, credentials: [], history: rows))
    engine.historyReceipt = count
    engine.holdHistoryWrite = true
    engine.onHistoryWrite = {
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(200))
        engine.releaseHistoryWrite()
      }
    }
    let outcome = await safari(runs, engine, session)
    #expect(await settled(runs))
    #expect(outcome == .imported(ImportCounts(history: count), failed: []))
  }

  @Test func historyWriteDeadlineHasABaseAndACap() {
    let runs = ImportRuns()
    #expect(runs.historyWriteDeadline(rowCount: 0) == .seconds(10))
    #expect(runs.historyWriteDeadline(rowCount: 50_000) == .milliseconds(25_500))
    #expect(runs.historyWriteDeadline(rowCount: 150_000) == .milliseconds(56_500))
    #expect(runs.historyWriteDeadline(rowCount: 1_000_000) == .seconds(120))
  }

  @Test func safariReadFailuresMapToTheJSCodes() async {
    let cases: [(ImportSafariSource, ImportSafariReadFailure, ImportFileOutcome)] = [
      (.export(path: "/x.zip"), .failed("unsupported"), .failed(code: "unsupported")),
      (.export(path: "/x.zip"), .failed("notFound"), .failed(code: "invalid")),
      (.export(path: "/x.zip"), .failed("unreadable"), .failed(code: "invalid")),
      (.direct, .failed("locked"), .failed(code: "locked")),
      (.direct, .failed("notFound"), .failed(code: "unreadable")),
      (.direct, .cancelled, .cancelled),
    ]
    for (source, failure, expected) in cases {
      let (runs, engine, session) = setup()
      engine.safariRead = .failure(failure)
      #expect(await safari(runs, engine, session, source) == expected)
      #expect(engine.steps.isEmpty)
      #expect(engine.discarded.isEmpty)
    }
  }

  @Test func safeModeFailsSafariTabsAndKeepsTheRest() async {
    let (runs, engine, session) = setup()
    engine.safeMode = true
    let outcome = await safari(runs, engine, session, .direct, cookies: true)
    guard case let .imported(counts, failed) = outcome else { Issue.record("not imported: \(outcome)"); return }
    #expect(failed == [.tabs])
    #expect(engine.calls.contains("refused"))
    #expect(engine.workspaces.isEmpty)
    #expect(counts.passwords == 3)
    #expect(counts.bookmarks == 4)
  }

  @Test func aSafariWriteThatFailsMarksOnlyItsKind() async {
    let (runs, engine, session) = setup()
    engine.bookmarkFails = true
    engine.workspaceResult = nil
    engine.nativeResult = nil
    let outcome = await safari(runs, engine, session, .direct, cookies: true)
    #expect(outcome == .imported(ImportCounts(history: 3, passwords: 3), failed: [.bookmarks, .cookies, .autofill, .tabs]))
    #expect(engine.bookmarkReports == 1)
  }

  @Test func aDrainAfterSafariBookmarksEndsCancelledAndDiscardsTheVault() async {
    let (runs, engine, session) = setup()
    engine.onBookmarkSubmit = { Task { @MainActor in await runs.drain(engine: engine) } }
    let outcome = await safari(runs, engine, session, .direct, cookies: true)
    #expect(outcome == .cancelled)
    #expect(engine.steps == ["bookmarks"])
    #expect(engine.discarded == ["vault-1"])
    #expect(engine.saved.isEmpty)
  }

  @Test func aDrainDuringSafariHistoryOrNativeStillFinishesTheImportLikeJS() async {
    for phase in ["history", "native"] {
      let (runs, engine, session) = setup()
      var draining: Task<Void, Never>?
      let drain = { draining = Task { @MainActor in await runs.drain(engine: engine) } }
      if phase == "history" {
        engine.onHistoryWrite = drain
        engine.historyWriteSuspensions = 20
      } else {
        engine.onWriteNative = {
          drain()
          for _ in 0..<20 { await Task.yield() }
        }
      }
      let outcome = await safari(runs, engine, session, .direct, cookies: true)
      await draining?.value
      #expect(outcome == .cancelled, Comment(rawValue: phase))
      #expect(engine.steps == ["bookmarks", "history", "native", "workspace", "save", "save", "save"], Comment(rawValue: phase))
      #expect(engine.written.count == 1, Comment(rawValue: phase))
      #expect(engine.discarded.isEmpty, Comment(rawValue: phase))
    }
  }

  @Test func cancellingADirectSafariReadEndsCancelledAndWritesNothing() async {
    let (runs, engine, session) = setup()
    engine.holdRead = true
    var started = false
    engine.readStarted = { started = true }
    let running = Task { await safari(runs, engine, session, .direct, cookies: true) }
    while !started { await Task.yield() }
    runs.cancel(engine: engine)
    #expect(await running.value == .cancelled)
    #expect(engine.calls.contains("cancelRead"))
    #expect(engine.steps.isEmpty)
  }

  @Test func aCancelAfterTheSafariReadLetsTheImportFinishLikeJS() async {
    let (runs, engine, session) = setup()
    engine.onBookmarkSubmit = { runs.cancel(engine: engine) }
    let outcome = await safari(runs, engine, session, .direct, cookies: true)
    guard case let .imported(counts, _) = outcome else { Issue.record("not imported: \(outcome)"); return }
    #expect(counts.passwords == 3)
    #expect(engine.steps.last == "save")
  }

  @Test func aPrivateSafariTargetTakesNoHistoryAndDiscardsTheVault() async {
    let (runs, engine, session) = setup()
    let outcome = await safari(runs, engine, session, .direct, target: "incognito:x", cookies: true)
    guard case let .imported(counts, _) = outcome else { Issue.record("not imported: \(outcome)"); return }
    #expect(counts.history == 0)
    #expect(engine.historyWrites.isEmpty)
    #expect(engine.discarded == ["vault-1"])
    #expect(engine.written.isEmpty)
  }

  @Test func aRevokedSessionNeverReadsSafari() async {
    let (runs, engine, session) = setup()
    await runs.drain(engine: engine)
    #expect(await safari(runs, engine, session, .direct) == .cancelled)
    #expect(!engine.calls.contains { $0.hasPrefix("readSafari") })
  }
}
