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
  private var initialPresentation: String?
  private var started = false
  private var safeMode = false
  private var presentationOwner: ObjectIdentifier?
  private var completed = false
  private var firstWindowCleanup: (@MainActor () -> Void)?
  private var updated = false
  private static var development: Bool {
    #if DEBUG
    true
    #else
    false
    #endif
  }
  private var presentation: (([String: Any]) -> Void)?
  private var pending: [[String: Any]] = []
  private var onboardingRequestId: String?
  private var onboardingExpiry: Task<Void, Never>?

  private init() {}

  func install() {
    guard !installed else { return }
    installed = true
    for command in ["showOnboarding", "toolTour", "videoTour", "releaseNotes"] {
      NativeMenuCommands.handlers[command] = { windowId in _ = Self.shared.perform(command, windowId: windowId) }
    }
  }

  private func onboardingSaved() -> JSONValue? {
    let saved = read("onboarding.json")
    guard let token = OnboardingPairingServices.committedJoinToken?() else { return saved }
    if saved?["joinedEnteredBrowser"]?.bool == true, saved?["joinedCompletionToken"]?.string == nil { return saved }
    guard saved?["joinedCompletionToken"]?.string != token || saved?["joinedEnteredBrowser"]?.bool != true else { return saved }
    return .object(AppStartupPolicy.onboardingDocument(saved: saved, patch: [
      "startedAt": saved?["startedAt"] ?? .number(Self.now),
      "joinedCompletionToken": .string(token),
      "joinedEnteredBrowser": false,
    ]))
  }

  func start(safeMode: Bool) {
    guard !started, workspace != nil else { return }
    started = true
    self.safeMode = safeMode
    let safeModeNotice: String?
    if NativeStore.safeModeAfterFailedLaunches, let state = workspace?.state {
      safeModeNotice = (state.ui.focusOrder + state.windowOrder).first {
        guard let window = state.windows[$0] else { return false }
        return !window.incognito && !window.isSmall
      }
    } else {
      safeModeNotice = nil
    }
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    let hasSession = OnboardingAdapter.hadSessionAtLaunch
    let hosted = NativeOnboarding.enabled
    if !safeMode, hosted { NativeOnboarding.resumeCommittedJoinAtLaunch() }
    if !hosted { NSLog("[appIntegration] automatic onboarding unavailable: native onboarding host is off") }
    let tracked = AppStartupPolicy.version(
      current: version, saved: read(NativeNewTabNotices.releaseDocument), hasSession: hasSession, refused: false,
      safeMode: safeMode, development: Self.development, forcePostcard: Self.debugEnvironment("SOLARA_WHATS_NEW"),
      now: Self.now, knownVersions: NewTabNoticeCatalog.versions)
    updated = tracked.updated
    if let document = tracked.document { save(NativeNewTabNotices.releaseDocument, document) }
    NativeNewTabNotices.shared.start(version: version, pending: tracked.pending, refused: false)
    let saved = onboardingSaved()
    let onboarding = AppStartupPolicy.onboarding(
      saved: saved, hasSession: hasSession, refused: false, safeMode: safeMode,
      hosted: hosted,
      development: Self.development, force: Self.debugEnvironment("SOLARA_ONBOARDING"),
        committedJoinToken: OnboardingPairingServices.committedJoinToken?())
    var action = "none"
    switch onboarding {
    case .none: break
    case .start:
      save("onboarding.json", AppStartupPolicy.onboardingDocument(saved: saved, patch: ["startedAt": .number(Self.now)]))
      action = "start"
    case .resume: action = "resume"
    case .complete:
      save("onboarding.json", AppStartupPolicy.onboardingDocument(saved: saved, patch: ["completedAt": .number(Self.now)]))
    }
    let payload: JSONObject = [
      "onboarding": .string(action), "savedJSON": saved.map { .string($0.text()) } ?? .null,
      "windowId": JSONValue(presentationWindow(nil)), "safeModeNotice": JSONValue(safeModeNotice),
    ]
    initialPresentation = JSONValue.object(payload).text()
  }

  func attach(owner: ObjectIdentifier, presentation: @escaping ([String: Any]) -> Void) -> String {
    presentationOwner = owner
    self.presentation = presentation
    if let initialPresentation { return initialPresentation }
    let saved = started ? onboardingSaved() : nil
    let decision = AppStartupPolicy.onboarding(
      saved: saved, hasSession: OnboardingAdapter.hadSessionAtLaunch, refused: workspace == nil, safeMode: safeMode,
      hosted: NativeOnboarding.enabled, development: Self.development, force: Self.debugEnvironment("SOLARA_ONBOARDING"),
      committedJoinToken: OnboardingPairingServices.committedJoinToken?())
    return JSONValue.object([
      "onboarding": .string(started && decision == .resume ? "resume" : "none"),
      "windowId": JSONValue(presentationWindow(nil)),
      "savedJSON": saved.map { .string($0.text()) } ?? .null,
    ]).text()
  }

  func complete(owner: ObjectIdentifier) {
    guard presentationOwner == owner else { return }
    initialPresentation = nil
    let first = !completed
    completed = true
    let waiting = pending
    pending = []
    for event in waiting { emit(event) }
    guard first, AppStartupPolicy.opensReleaseNotes(
      updated: updated, development: Self.development, isolated: Self.isolated, force: ProcessInfo.processInfo.environment["SOLARA_RELEASE_NOTES"] == "1")
    else { return }
    _ = perform("releaseNotes", windowId: nil)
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

  func disconnect(owner: ObjectIdentifier) {
    guard presentationOwner == owner else { return }
    presentationOwner = nil
    presentation = nil
    if let onboardingRequestId { cancelOnboardingReplay(onboardingRequestId) }
  }

  func reset() {
    cancelFirstWindow()
    if let presentationOwner { disconnect(owner: presentationOwner) }
    else if let onboardingRequestId { cancelOnboardingReplay(onboardingRequestId) }
    pending.removeAll()
    initialPresentation = nil
    started = false
    completed = false
    updated = false
  }

  func cancelOnboardingReplay(_ requestId: String) {
    guard onboardingRequestId == requestId else { return }
    onboardingRequestId = nil
    onboardingExpiry?.cancel()
    onboardingExpiry = nil
    pending.removeAll { $0["requestId"] as? String == requestId }
  }

  func takeOnboardingReplay(_ requestId: String?) -> Bool {
    guard let requestId, onboardingRequestId == requestId else { return false }
    cancelOnboardingReplay(requestId)
    return true
  }

  func perform(_ command: String, windowId: String?) -> Bool {
    switch command {
    case "showOnboarding":
      if let onboardingRequestId { cancelOnboardingReplay(onboardingRequestId) }
      let requestId = UUID().uuidString
      onboardingRequestId = requestId
      onboardingExpiry = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(60)) } catch { return }
        self?.cancelOnboardingReplay(requestId)
      }
      emit(["action": command, "windowId": windowId as Any? ?? NSNull(), "requestId": requestId])
    case "toolTour":
      if let id = presentationWindow(windowId) { NativeToolTour.start(windowId: id) }
    case "endToolTour":
      NativeToolTour.end()
    case "videoTour":
      if let url = AppStartupPolicy.videoURL(page: AppModule.systemInfo["videoTourURL"] as? String) { open(url, windowId: windowId) }
    case "releaseNotes":
      if let url = AppStartupPolicy.releaseNotesURL(
        page: AppModule.systemInfo["releaseNotesURL"] as? String, version: AppModule.systemInfo["appVersion"] as? String ?? "")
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
    guard let store = workspace else {
      unavailable("opening help URL through JS")
      return emit(["action": "openURL", "url": url, "windowId": windowId as Any? ?? NSNull()])
    }
    do {
      let state = store.state
      if let target = state.resolveWindowId(windowId), state.windows[target]?.incognito != true {
        _ = try store.dispatch(Command("newTab", [.string(target), ["url": .string(url)]]), origin: .native)
      } else {
        _ = try store.dispatch(Command("createWindow", [["url": .string(url)]]), origin: .native)
      }
    } catch {
      NSLog("[appIntegration] opening help URL failed: %@", String(describing: error))
    }
  }

  private func unavailable(_ action: String) {
    let reason = NativeSettingsHandle.unavailable?.detail ?? (NativeStoreHandle.opened ? "workspace is not owned or available" : "store is not open")
    NSLog("[appIntegration] %@: %@", action, reason)
  }

  private func emit(_ event: [String: Any]) {
    let requestId = event["requestId"] as? String
    if event["action"] as? String == "showOnboarding", requestId == nil || requestId != onboardingRequestId { return }
    guard completed, let presentation else {
      guard pending.count < 50 else {
        if let requestId { cancelOnboardingReplay(requestId) }
        return NSLog("[appIntegration] JS presentation unavailable; action queue is full")
      }
      pending.append(event)
      NSLog("[appIntegration] waiting for JS presentation: %@", event["action"] as? String ?? "unknown")
      return
    }
    if event["action"] as? String == "showOnboarding" {
      var resolved = event
      resolved["windowId"] = presentationWindow(event["windowId"] as? String) as Any? ?? NSNull()
      presentation(resolved)
    } else {
      presentation(event)
    }
  }

  private func presentationWindow(_ requested: String?) -> String? {
    guard let store = workspace else { return nil }
    return store.sequence {
      store.state.resolveWindowId(requested, excluding: store.memory.closingWindows)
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
  private static var isolated: Bool { AppModule.systemInfo["isolatedInstance"] as? Bool != false }

  private static func debugEnvironment(_ name: String) -> Bool {
    #if DEBUG
    ProcessInfo.processInfo.environment[name] == "1"
    #else
    false
    #endif
  }
}
