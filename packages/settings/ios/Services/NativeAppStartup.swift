import AppKit
import SolaraShell
import Foundation
import SolaraModel
import SolaraStore
import SolaraStoreAdapter
import SolaraUI

@MainActor
final class NativeAppStartup {
  static let shared = NativeAppStartup()
  private var installed = false
  private var started = false
  private var firstWindowCleanup: (@MainActor () -> Void)?
  private static var development: Bool {
    #if DEBUG
    true
    #else
    false
    #endif
  }
  private init() {}

  func install() {
    guard !installed else { return }
    installed = true
    for command in ["showOnboarding", "toolTour", "videoTour", "releaseNotes"] {
      NativeMenuCommands.handlers[command] = { windowId in _ = Self.shared.perform(command, windowId: windowId) }
    }
  }

  func start(safeMode: Bool) {
    guard !started, workspace != nil else { return }
    started = true
    if NativeStore.safeModeAfterFailedLaunches, let id = presentationWindow(nil, regular: true) {
      NativeSplitChrome.showSafeModeToast(windowId: id)
    }
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    let hasSession = OnboardingAdapter.hadSessionAtLaunch
    let tracked = AppStartupPolicy.version(
      current: version, saved: read(NativeNewTabNotices.releaseDocument), hasSession: hasSession, refused: false,
      safeMode: safeMode, development: Self.development, forcePostcard: Self.debugEnvironment("SOLARA_WHATS_NEW"),
      now: Self.now, knownVersions: NewTabNoticeCatalog.versions)
    if let document = tracked.document { save(NativeNewTabNotices.releaseDocument, document) }
    NativeNewTabNotices.shared.start(version: version, pending: tracked.pending, refused: false)
    let saved = read(OnboardingAdapter.document)
    let committedJoin = OnboardingPairingServices.committedJoinToken?()
    let onboarding = AppStartupPolicy.onboarding(
      saved: saved, hasSession: hasSession, refused: false, safeMode: safeMode,
      hosted: NativeOnboarding.enabled, development: Self.development, force: Self.debugEnvironment("SOLARA_ONBOARDING"),
      committedJoinToken: committedJoin)
    switch onboarding {
    case .none:
      if !safeMode, NativeOnboarding.enabled, committedJoin != nil { NativeOnboarding.resumeCommittedJoinAtLaunch() }
    case .start, .resume:
      if !NativeOnboarding.isActive, let id = presentationWindow(nil) {
        NativeOnboarding.present(windowId: id, replay: false)
      }
    case .complete:
      save(OnboardingAdapter.document, AppStartupPolicy.onboardingDocument(saved: saved, patch: ["completedAt": .number(Self.now)]))
    }
    if AppStartupPolicy.opensReleaseNotes(updated: tracked.updated, development: Self.development,
      isolated: Self.isolated, force: ProcessInfo.processInfo.environment["SOLARA_RELEASE_NOTES"] == "1") {
      _ = perform("releaseNotes", windowId: nil)
    }
  }

  func scheduleFirstWindow(isCurrent: @escaping OwnedStoreStartup.IsCurrent) {
    guard !Self.isolated else { return }
    let token = NativeLaunchWork.afterFirstWindow("native.defaultBrowserOffer") { [weak self] in
      guard isCurrent(), let self else { return }
      self.firstWindowCleanup = nil
      Task { @MainActor in
        do { try await self.firstWindow(isCurrent: isCurrent) }
        catch { NSLog("[defaultBrowserOffer] %@", String(describing: error)) }
      }
    }
    firstWindowCleanup = { NativeLaunchWork.cancel(token) }
  }

  func cancelFirstWindow() {
    firstWindowCleanup?()
    firstWindowCleanup = nil
  }

  func reset() {
    cancelFirstWindow()
    NativeOnboarding.end()
    started = false
  }

  func perform(_ command: String, windowId: String?) -> Bool {
    switch command {
    case "showOnboarding":
      if let id = presentationWindow(windowId) { NativeOnboarding.present(windowId: id, replay: true) }
    case "toolTour":
      if let id = presentationWindow(windowId) { NativeToolTour.start(windowId: id) }
    case "endToolTour":
      NativeToolTour.end()
    case "videoTour":
      if let url = AppStartupPolicy.videoURL(page: AppEnvironment.systemInfo["videoTourURL"] as? String) { open(url, windowId: windowId) }
    case "releaseNotes":
      if let url = AppStartupPolicy.releaseNotesURL(
        page: AppEnvironment.systemInfo["releaseNotesURL"] as? String, version: AppEnvironment.systemInfo["appVersion"] as? String ?? "")
      { open(url, windowId: windowId) }
    default: return false
    }
    return true
  }

  private func firstWindow(isCurrent: OwnedStoreStartup.IsCurrent) async throws {
    guard isCurrent() else { return }
    let saved = read("default-browser-offer.json")
    guard AppStartupPolicy.defaultOffer(saved: saved, testInstance: Self.isolated) == .eligible, let saved else { return }
    let onboarding = !(read("onboarding.json")?["completedAt"]?.truthy ?? false) || NativeOnboarding.isActive
    let isDefault = onboarding ? false : SystemServices.isDefaultBrowser()
    let offer = AppStartupPolicy.completeDefaultOffer(saved: saved, onboarding: onboarding, isDefault: isDefault, now: Self.now)
    try await saveDurably("default-browser-offer.json", offer.document)
    if offer.requestDefault, isCurrent() { _ = await SettingsAdapters.setAsDefaultBrowser() }
  }

  func notification(action: String, tabId: String?, windowId: String?) {
    guard action == "click" else { return }
    guard let store = workspace else { return unavailable("notification click") }
    let writer = StoreWorkspaceWriter(store: store, showWindow: ShellScripting.showWindow)
    switch AppStartupPolicy.notificationTarget(
      state: store.state, action: action, tabId: tabId, windowId: windowId, closing: store.memory.closingWindows
    ) {
    case .none: break
    case .tab(let id):
      let window = store.state.tabs[id]?.windowId
      writer.activate(id)
      if let window, window != store.state.ui.focusedWindowId { writer.focusWindow(window) }
    case .window(let id): writer.focusWindow(id)
    }
  }

  private var workspace: Store? {
    guard NativeStoreHandle.opened, NativeStoreHandle.ownedWorkspaceAtLaunch, NativeStoreHandle.ownsWorkspace else { return nil }
    return NativeStoreHandle.store
  }

  private func open(_ url: String, windowId: String?) {
    guard let store = workspace else { return unavailable("opening help URL") }
    do {
      let before = store.state
      if let target = before.resolveWindowId(windowId, excluding: store.memory.closingWindows),
        before.windows[target]?.incognito != true {
        _ = try store.dispatch(Command("newTab", [.string(target), ["url": .string(url)]]), origin: .native)
      } else {
        _ = try store.dispatch(Command("createWindow", [["url": .string(url)]]), origin: .native)
      }
      NativeWorkspaceWindows.materializeChanges(before: before, after: store.state)
    } catch {
      NSLog("[appIntegration] opening help URL failed: %@", String(describing: error))
    }
  }

  private func unavailable(_ action: String) {
    let reason = NativeSettingsHandle.unavailable?.detail ?? (NativeStoreHandle.opened ? "workspace is not owned or available" : "store is not open")
    NSLog("[appIntegration] %@: %@", action, reason)
  }

  private func presentationWindow(_ requested: String?, regular: Bool = false) -> String? {
    guard let store = workspace else { return nil }
    return store.sequence {
      let state = store.state
      var excluded = store.memory.closingWindows
      if regular { excluded.formUnion(state.windows.values.lazy.filter { $0.incognito || $0.isSmall }.map(\.id)) }
      return state.resolveWindowId(requested, excluding: excluded)
    }
  }

  private func read(_ name: String) -> JSONValue? {
    let text = name == OnboardingAdapter.document ? OnboardingAdapter.readSavedDocument() : DocumentStore.read(name)
    return text.flatMap { try? JSONValue.parse($0) }
  }

  private func save(_ name: String, _ document: JSONObject) {
    do { try DocumentStore.write(name, JSONValue.object(document).text()) }
    catch { NSLog("[appIntegration] couldn't save %@: %@", name, String(describing: error)) }
  }

  private func saveDurably(_ name: String, _ document: JSONObject) async throws {
    let text = JSONValue.object(document).text()
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      do {
        try DocumentStore.write(name, text) { error in
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
      } catch { continuation.resume(throwing: error) }
    }
  }

  private static var now: Double { floor(Date().timeIntervalSince1970 * 1000) }
  private static var isolated: Bool { AppEnvironment.systemInfo["isolatedInstance"] as? Bool != false }

  private static func debugEnvironment(_ name: String) -> Bool {
    #if DEBUG
    ProcessInfo.processInfo.environment[name] == "1"
    #else
    false
    #endif
  }
}
