import AppKit
import SolaraShell
import SolaraEngine
import Foundation
import SolaraModel
import SolaraStore
import SolaraUI
import SwiftUI

@MainActor
final class OnboardingAdapter: OnboardingServices {
  let privacyServices: PrivacyServices? = PrivacyAdapter()
  static let document = "onboarding.json"
  private static let joinedWriter = OnboardingJoinedWriter()
  var onboardingJoinedWriter: OnboardingJoinedWriter? { Self.joinedWriter }

  let windowId: String
  let settings: SettingsModel
  var onWindowChange: (() -> Void)?
  private weak var observedStore: Store?
  private weak var sessionStore: Store?
  private var disposed = false
  private var storeObserver: Int?
  private var lifecycleObserver: Int?
  private var historyObserver: Task<Void, Never>?
  private var historyEngine: String?
  private var facts: WindowFacts?
  private var publishedPins: Set<String> = []
  private var identity: WindowIdentity?

  private struct WindowIdentity: Equatable {
    let createdAt: Double
    let profileId: String
    let incognito: Bool
  }

  private struct WindowFacts: Equatable {
    let identity: WindowIdentity
    let layout: String
    let color: ProfileColorValue?
    let engine: String?
  }
  private let previewWrites = OnboardingPreviewQueue()
  private var recoverySheet: NSWindow?
  private var recoveryGeneration = 0
  var onRecoveryPhraseConnected: ((Int) -> Void)?
  var onboardingSession: (() -> Int?)?
  var onboardingWindow: (() -> NSWindow?)?
  private let discovery: OnboardingDiscoveryAdapter = {
    let discovery = OnboardingDiscoveryAdapter(folder: OnboardingAdapter.defaultSyncFolder)
    discovery.resolveDefault = {
      await SyncAdapter().onboardingFolderInfo() ?? (OnboardingAdapter.defaultSyncFolder, "iCloud Drive › Solara Sync")
    }
    return discovery
  }()

  static var defaultSyncFolder: URL {
    if let path = ProcessInfo.processInfo.environment["SOLARA_SYNC_DEFAULT_FOLDER"] {
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    let name = Bundle.main.productName
    if let path = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"] {
      return URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("\(name) Sync", isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/\(name) Sync", isDirectory: true)
  }

  var onboardingDiscovery: OnboardingDiscovering? { discovery }
  var onboardingSyncFolder: String? {
    if let label = discovery.folderLabel { return label }
    let cloud = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    if discovery.folder.deletingLastPathComponent().standardizedFileURL == cloud.standardizedFileURL {
      return "iCloud Drive › \(discovery.folder.lastPathComponent)"
    }
    return discovery.folder.path
  }
  var pairingJoining: PairingJoining? { OnboardingPairingServices.joining?(discovery.folder.path) }
  var committedOnboardingJoinToken: String? { OnboardingPairingServices.committedJoinToken?() }

  func writeJoinedOnboardingDocument(_ json: String) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      do {
        let complete: @Sendable (Error?) -> Void = { error in
          if let error {
            continuation.resume(throwing: error)
          } else {
            continuation.resume()
          }
        }
        try DocumentStore.write(Self.document, json, done: complete)
      } catch {
        continuation.resume(throwing: error)
      }
    }
  }

  func drainOnboardingPreviews() async throws {
    try await previewWrites.drain()
  }

  private func writePreview(_ command: Command, in store: Store) {
    do {
      _ = try store.dispatch(command, origin: .native)
    } catch {
      previewWrites.enqueue { throw error }
    }
  }

  func chooseOnboardingFolder(beforeChange: @MainActor () -> Bool) async -> Bool {
    guard let path = await SyncAdapter().chooseSyncFolder(), !Task.isCancelled else { return false }
    guard beforeChange() else { return false }
    discovery.resolveDefault = nil
    discovery.folderLabel = path
    discovery.folder = URL(fileURLWithPath: path, isDirectory: true)
    return true
  }

  func openOnboardingICloudSettings() { SyncAdapter().openICloudSettings() }

  func openOnboardingRecoveryPhrase() -> Bool {
    if recoverySheet != nil { return true }
    guard let parent = onboardingWindow?(), let session = onboardingSession?() else { return false }
    recoveryGeneration += 1
    let generation = recoveryGeneration
    let content = OnboardingRecoveryPhraseView(services: SyncAdapter(), folder: discovery.folder.path, onCancel: { [weak self] in
      guard let self, recoveryGeneration == generation else { return }
      recoveryGeneration += 1
      if let sheet = recoverySheet { parent.endSheet(sheet) }
    }) { [weak self] in
      guard let self, recoveryGeneration == generation, recoverySheet != nil else { return }
      recoveryGeneration += 1
      if let sheet = recoverySheet { parent.endSheet(sheet) }
      onRecoveryPhraseConnected?(session)
    }
    let sheet = NSWindow(contentViewController: NSHostingController(rootView: content))
    recoverySheet = sheet
    parent.beginSheet(sheet) { [weak self] _ in
      guard let self else { return }
      recoverySheet = nil
      recoveryGeneration += 1
    }
    return true
  }

  init(windowId: String, settings: SettingsModel) {
    self.windowId = windowId
    self.settings = settings
    lifecycleObserver = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.bindStore() }
  }

  private var workspace: Store? {
    guard !disposed, NativeStoreHandle.opened, NativeStoreHandle.ownedWorkspaceAtLaunch, NativeStoreHandle.ownsWorkspace,
      !NativeStoreHandle.frozen, let store = NativeStoreHandle.store, !store.config.safeMode else { return nil }
    return store
  }

  private func bindStore() {
    let store = workspace
    if observedStore !== store {
      if let storeObserver { observedStore?.unsubscribe(storeObserver) }
      observedStore = store
      storeObserver = store?.subscribe { [weak self] commit in
        let changes = commit.changes
        guard !changes.windows.isEmpty || !changes.profiles.isEmpty || !changes.tabs.isEmpty ||
          !changes.groups.isEmpty || !changes.parkedPins.isEmpty ||
          changes.settingsChanged.contains("tabLayout") || changes.settingsRemoved.contains("tabLayout") else { return }
        Task { @MainActor in self?.refreshWindow() }
      }
    }
    refreshWindow()
  }

  private func currentWindow(in store: Store, state: BrowserState) -> (BrowserWindow, WindowIdentity)? {
    guard let window = state.windows[windowId] else { return nil }
    guard window.incognito || state.profiles[window.profileId] != nil else { return nil }
    let current = WindowIdentity(createdAt: window.createdAt, profileId: window.profileId, incognito: window.incognito)
    if let identity, sessionStore !== store || identity != current { return nil }
    return (window, current)
  }

  var passwordProfile: String? { readFacts()?.engine }
  lazy var passwordServices: PasswordsServices? = makePasswordServices()

  private func readFacts() -> WindowFacts? {
    guard let store = workspace else { return nil }
    let state = store.displayState
    guard let (window, identity) = currentWindow(in: store, state: state) else { return nil }
    let profile = window.profileId
    let privateWindow = window.incognito || Ids.isIncognitoProfile(profile)
    return WindowFacts(identity: identity, layout: window.tabLayout ?? state.settings.string("tabLayout") ?? "sidebar",
      color: state.profiles[profile].flatMap { ProfileColorValue(rawValue: $0.color) },
      engine: privateWindow ? nil : state.engineProfile(profile))
  }

  private func pinnedHosts(in state: BrowserState, profile: String) -> Set<String> {
    let grouped = Set(state.groups.values.filter { $0.profileId == profile && $0.pinned }.flatMap(\.tabIds))
    let pinned = state.tabs.values.filter { $0.profileId == profile && ($0.pinned || grouped.contains($0.id)) }
    let parked = state.parkedPins[profile]?.tabs.map(\.snapshot) ?? []
    let urls = pinned.map { Self.pinAddress($0.pinnedUrl, $0.url) } + parked.map { Self.pinAddress($0.pinnedUrl, $0.url) }
    return Set(urls.map(PinnableSite.host).filter { !$0.isEmpty })
  }

  private static func pinAddress(_ pinned: String?, _ url: String) -> String {
    pinned.flatMap { $0.isEmpty ? nil : $0 } ?? url
  }

  private func refreshWindow() {
    let next = readFacts()
    if let next, identity == nil {
      sessionStore = observedStore
      identity = next.identity
    }
    if historyEngine != next?.engine {
      historyObserver?.cancel()
      historyEngine = next?.engine
      historyObserver = next?.engine.map { engine in
        Task { [weak self] in
          for await _ in NativeHistoryCatalog.catalog.observe(engineProfile: engine) {
            guard !Task.isCancelled, let self, self.readFacts()?.engine == engine else { return }
            self.onWindowChange?()
          }
        }
      }
    }
    let pins = pinnedHosts(windowId)
    guard facts != next || publishedPins != pins else { return }
    facts = next
    publishedPins = pins
    onWindowChange?()
  }

  func dispose() {
    disposed = true
    if let lifecycleObserver { NativeStoreHandle.unsubscribeLifecycle(lifecycleObserver) }
    lifecycleObserver = nil
    if let storeObserver { observedStore?.unsubscribe(storeObserver) }
    storeObserver = nil
    observedStore = nil
    historyObserver?.cancel()
    historyObserver = nil
    onWindowChange = nil
    onRecoveryPhraseConnected = nil
    onboardingSession = nil
    recoveryGeneration += 1
    onboardingWindow = nil
    if let sheet = recoverySheet { sheet.sheetParent?.endSheet(sheet) }
    recoverySheet = nil
  }

  var savedDocument: [String: Any]? {
    guard let text = readDurableOnboardingDocument(), let data = text.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  static func readSavedDocument() -> String? { DocumentStore.readDurable(document) }

  func readDurableOnboardingDocument() -> String? { Self.readSavedDocument() }

  func readOnboardingDocument() -> String? { DocumentStore.read(Self.document) }

  func writeOnboardingDocument(_ json: String) {
    do {
      try DocumentStore.write(Self.document, json)
      NativeNewTabNotices.shared.onboardingChanged(json)
    } catch {
      NSLog("[onboarding] couldn't save onboarding state: %@", String(describing: error))
    }
  }

  static var hadSessionAtLaunch: Bool {
    NativeStoreHandle.hadSessionAtLaunch ?? !(DocumentStore.read("session.json") ?? "").isEmpty
  }

  func hasSessionDocument() -> Bool { Self.hadSessionAtLaunch }

  var startsOnFirstLaunch: Bool {
    #if DEBUG
    return ProcessInfo.processInfo.environment["SOLARA_ONBOARDING"] == "1"
    #else
    return true
    #endif
  }

  func now() -> Double { (Date().timeIntervalSince1970 * 1000).rounded() }

  func resolveWindowId(_ windowId: String?) -> String? {
    guard windowId == nil || windowId == self.windowId, readFacts() != nil else { return nil }
    return self.windowId
  }

  func windowTabLayout(_ windowId: String?) -> String {
    if windowId == nil || windowId == self.windowId, let layout = readFacts()?.layout { return layout }
    return settings.value("tabLayout")?.string ?? "sidebar"
  }

  func setWindowTabLayout(_ windowId: String, _ layout: String) {
    guard windowId == self.windowId, let store = workspace,
      currentWindow(in: store, state: store.displayState) != nil else { return }
    let follows = layout == (store.displayState.settings.string("tabLayout") ?? "sidebar")
    writePreview(Command("setWindowLayout", [.string(windowId), follows ? .null : .string(layout)]), in: store)
  }

  func previewSettings(_ patch: JSONObject) { settings.update(patch, fromSync: true) }

  func profileColor(_ windowId: String) -> ProfileColorValue? {
    guard windowId == self.windowId else { return nil }
    return readFacts()?.color
  }

  func isIncognito(_ windowId: String) -> Bool {
    guard windowId == self.windowId else { return true }
    return readFacts()?.engine == nil
  }

  func setProfileColor(_ windowId: String, _ color: ProfileColorValue) {
    guard windowId == self.windowId, let store = workspace,
      let (window, _) = currentWindow(in: store, state: store.displayState), !window.incognito,
      !Ids.isIncognitoProfile(window.profileId) else { return }
    writePreview(Command("updateProfile", [.string(window.profileId), ["color": .string(color.rawValue)]]), in: store)
  }

  func endToolTour() { NativeToolTour.end() }

  func startToolTour(_ windowId: String) { NativeToolTour.start(windowId: windowId) }

  func playIntroMusic(_ cues: IntroMusicCues, muted: Bool) {
    let arg: [String: Double] = [
      "icon": cues.icon, "letters": cues.letters, "letterStep": cues.letterStep, "letterCount": Double(cues.letterCount),
      "tagline": cues.tagline, "exit": cues.exit, "end": cues.end,
    ]
    SystemServices.playIntroMusic(cues: arg, muted: muted)
  }

  func setIntroMusicMuted(_ muted: Bool) { SystemServices.setIntroMusicMuted(muted) }

  func stopIntroMusic(fade: Double) { SystemServices.stopIntroMusic(fade: fade) }

  func fileExists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

  func fileIcon(_ path: String, size: Int) async -> NSImage? {
    let icon = FileManager.default.fileExists(atPath: path)
      ? NSWorkspace.shared.icon(forFile: path)
      : NSWorkspace.shared.icon(for: .init(filenameExtension: (path as NSString).pathExtension) ?? .data)
    icon.size = NSSize(width: size, height: size)
    return icon
  }

  var importAvailable: Bool {
    readFacts()?.engine != nil && NativeImportWindow.available
  }

  func openImport(_ browserId: String) -> Bool {
    guard importAvailable, NativeImportWindow.current == nil else { return false }
    NativeImportWindow.open(preferredSource: browserId)
    return true
  }

  func cancelOnboardingImport() {
    NativeImportWindow.current?.dispose()
    ImportAdapter().close()
    let drain = NativeBookmarkHolderRestoration.beginDrain()
    let settlement = Task {
      await ImportAdapter.drainSwift()
      await drain()
    }
    previewWrites.enqueue { await settlement.value }
  }

  var backgroundInstance: Bool { ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" }

  func isDefaultBrowser() async -> Bool { SystemServices.isDefaultBrowser() }

  func isInDock() async -> Bool { SystemServices.isInDock }

  func loginItemStatus() async -> LoginItemStatus {
    SettingsAdapters.loginItemStatus()
  }

  func setAsDefaultBrowser() async -> Bool { await SettingsAdapters.setAsDefaultBrowser() }

  func setLaunchAtLogin(_ on: Bool) async { SettingsAdapters.setLaunchAtLogin(on) }

  func addToDock() async { SystemServices.addToDock() }

  func appIcons(size: Int) async -> [OnboardingAppIcon] {
    SystemServices.appIconChoices.map { OnboardingAppIcon(id: $0.id, name: $0.name, preview: SystemServices.appIconPreview($0.id, size: CGFloat(size))) }
  }

  func currentAppIcon() async -> String? { SystemServices.currentAppIcon }

  func setAppIcon(_ id: String) async { SystemServices.setAppIcon(id) }

  func pinnedHosts(_ windowId: String) -> Set<String> {
    guard windowId == self.windowId, let store = workspace else { return [] }
    let state = store.displayState
    guard let (window, _) = currentWindow(in: store, state: state) else { return [] }
    return pinnedHosts(in: state, profile: window.profileId)
  }

  func history(_ windowId: String) -> [OnboardingHistoryVisit] {
    guard windowId == self.windowId, let engine = readFacts()?.engine else { return [] }
    let sites = PinnableSite.all
    var visits = Dictionary(uniqueKeysWithValues: sites.map { (PinnableSite.host($0.url), 0) })
    for entry in NativeHistoryCatalog.catalog.history(engineProfile: engine).entries {
      let host = PinnableSite.host(entry.url)
      if let count = visits[host] { visits[host] = count + entry.visits }
    }
    return sites.map { OnboardingHistoryVisit(url: $0.url, visits: visits[PinnableSite.host($0.url)] ?? 0) }
  }

  func openPinnedTabs(_ windowId: String, _ sites: [PinnableSite]) {
    guard windowId == self.windowId, let store = workspace,
      let (window, _) = currentWindow(in: store, state: store.displayState) else { return }
    var pinned = pinnedHosts(in: store.displayState, profile: window.profileId)
    let commands = sites.compactMap { site -> Command? in
      guard pinned.insert(PinnableSite.host(site.url)).inserted else { return nil }
      return Command("newTab", [.string(windowId), [
        "url": .string(site.url), "pinned": true, "background": true, "snapshot": ["title": .string(site.title)],
      ]])
    }
    guard !commands.isEmpty else { return }
    do {
      _ = try store.dispatch(commands, origin: .native)
    } catch {
      NSLog("[onboarding] pinning sites failed: %@", String(describing: error))
    }
  }

  func favicon(_ url: String) async -> NSImage? {
    guard let facts = readFacts(), facts.engine != nil else { return nil }
    let image = await NativeHistoryCatalog.favicon(page: url, profileId: facts.identity.profileId,
      dark: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    guard let current = readFacts(), current.identity == facts.identity, current.engine == facts.engine else { return nil }
    return image
  }

}
