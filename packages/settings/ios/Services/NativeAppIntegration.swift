import AppKit
import SolaraCore
import SolaraShell
import Foundation
import SolaraModel
import SolaraStore
import SolaraUI

@MainActor
final class NativeAppIntegration {
  static let shared = NativeAppIntegration()
  static var active: Bool { shared.isCurrent?() == true }
  static let handoffDelay: TimeInterval = 0.25
  static let firstHandoffDelay: TimeInterval = 1

  private var handoff = HandoffTracker()
  private var handoffWindows = Set<String>()
  private var handoffQueued = false
  private var store: Store?
  private var observer: Int?
  private var isCurrent: OwnedStoreStartup.IsCurrent?
  private var scriptRev = -1
  private var preferences = AppPreferenceProjection()

  private static let notificationOwner = UUID().uuidString
  private static let notifications = NotificationDeliveryQueue<[String: Any]> { event, next in
    SolaraCoreNotifications.consume(event) { result in
      if result["ok"] as? Bool != true, let error = result["error"] as? String, error != "stale notification envelope" {
        NSLog("[notifications] envelope rejected: %@", error)
      }
      next()
    }
  }

  static func startNotificationTransport() {
    SolaraCoreNotifications.setEventHandler({ notifications.enqueue($0) }, owner: notificationOwner)
    SolaraCoreNotifications.watch { result in
      if result["ok"] as? Bool != true { NSLog("[notifications] watch failed: %@", result["error"] as? String ?? "unavailable") }
    }
  }

  private static var storeStatus: AppIntegrationStoreStatus {
    AppIntegrationPolicy.storeStatus(
      opened: NativeStoreHandle.opened, storeAvailable: NativeStoreHandle.store != nil, failureReason: NativeSettingsHandle.unavailable?.detail)
  }

  private init() {
    FocusMoves.preparePageFocus = Self.preparePageFocus
    ShellScripting.availabilityError = {
      MainActor.assumeIsolated {
        AppIntegrationPolicy.scriptError(
          storeStatus: Self.storeStatus, handlerAvailable: ShellScripting.nativeCommand != nil, productName: Bundle.main.productName)
      }
    }
    for action in AppIntegrationMenuAction.allCases {
      NativeMenuCommands.handlers[action.rawValue] = { windowId in _ = NativeAppIntegration.shared.perform(action.rawValue, windowId: windowId) }
    }
  }

  static func preparePageFocus(_ page: NSView) -> FocusMoves.PageFocus? {
    guard NativeStoreHandle.opened else { return { _ in false } }
    guard NativeStoreHandle.ownedWorkspaceAtLaunch, let page = page as? SolaraCoreWebView else { return nil }
    guard NativeStoreHandle.ownsWorkspace else { return { _ in false } }
    guard let tabId = page.transferKey, !tabId.isEmpty else {
      if page.standalone { return nil }
      return { _ in false }
    }
    guard let issuer = PageIssuer.shared else { return { _ in false } }
    let ownershipGeneration = NativeStoreHandle.ownershipGeneration
    let identity = issuer.store.sequence { () -> PageIdentity? in
      guard let binding = issuer.binding(tabId: tabId), issuer.ensurePageEstablished(binding),
        matches(page, binding: binding), issuer.isCurrent(binding) else { return nil }
      return binding.identity
    }
    guard let identity else { return { _ in false } }
    return { [weak page] current in
      issuer.store.sequence {
        guard PageIssuer.shared === issuer, NativeStoreHandle.ownsWorkspace,
          NativeStoreHandle.ownershipGeneration == ownershipGeneration,
          let page, let binding = issuer.binding(identity: identity), issuer.ensurePageEstablished(binding),
          matches(page, binding: binding), issuer.isCurrent(binding), current() else { return false }
        issuer.issueInScope(tabId: tabId, identity: identity, command: .focus) { _ in }
        return true
      }
    }
  }

  private static func matches(_ page: NSView, binding: PageHostBinding) -> Bool {
    if binding.host == .pooled { return TabPoolHost.shared.pageView(binding.tabId) === page }
    guard let owner = binding.owner as? NSView else { return false }
    return page === owner || page.isDescendant(of: owner)
  }

  func start(store: Store, isCurrent: @escaping OwnedStoreStartup.IsCurrent) {
    self.store = store
    self.isCurrent = isCurrent
    NativeBugReport.shared.checkAtLaunch()
    let writer = StoreWorkspaceWriter(store: store, showWindow: ShellScripting.showWindow)
    let pages = PoolScriptPages(
      page: { tabId -> PageIdentity? in
        guard isCurrent(), let issuer = PageIssuer.shared, issuer.store === store else { return nil }
        return issuer.store.sequence {
          guard let binding = issuer.binding(tabId: tabId), binding.host == .pooled,
            issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else { return nil }
          return binding.identity
        }
      },
      invoke: { identity, method, args, done in
        guard isCurrent(), let issuer = PageIssuer.shared, issuer.store === store else { return done(nil, ScriptCommandRunner.notLoaded) }
        do {
          let command = try PageCommand.decode(method: method, args: args.map { try PageValue(any: $0) })
          issuer.issue(tabId: identity.tabId, identity: identity, command: command) { result in
            switch result {
            case .success(let value): done(value == .null ? nil : value.foundation, nil)
            case .failure(let error): done(nil, error.message)
            }
          }
        } catch let error as PageRegistryError {
          issuer.afterSequence { done(nil, error.message) }
        } catch { issuer.afterSequence { done(nil, "Invalid page arguments") } }
      })
    ShellScripting.nativeCommand = { body, done in
      MainActor.assumeIsolated {
        guard isCurrent() else {
          done(nil, ScriptCommandRunner.notLoaded)
          return true
        }
        return ScriptCommandRunner(writer: writer, pages: pages).run(body) { reply in
          switch reply {
          case .result(let result): done(result, nil)
          case .failure(let message): done(nil, message)
          }
        }
      }
    }
    ShellScripting.refresh = { MainActor.assumeIsolated { NativeAppIntegration.shared.refreshScriptState() } }
    observer = store.subscribe { [weak self] commit in
      let handoff = AppIntegrationPolicy.handoffNeedsUpdate(commit.changes)
      let settings = commit.changes.settingsChanged
      let removed = commit.changes.settingsRemoved
      let appearance = settings.contains("appearance") || removed.contains("appearance")
      let scrollBars = settings.contains("pageScrollBars") || removed.contains("pageScrollBars")
      guard handoff || appearance || scrollBars else { return }
      DispatchQueue.main.async {
        guard isCurrent(), let self else { return }
        if handoff { self.queueHandoff() }
        if appearance || scrollBars { self.applyPreferences() }
      }
    }
    applyPreferences()
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstHandoffDelay) { [weak self] in
      if isCurrent() { self?.syncHandoff() }
    }
  }

  func stop() {
    if let observer { store?.unsubscribe(observer) }
    observer = nil
    store = nil
    isCurrent = nil
    ShellScripting.nativeCommand = nil
    ShellScripting.refresh = nil
    for id in handoffWindows {
      Handoff.setActivity(windowId: id, url: nil, title: nil)
    }
    handoffWindows.removeAll()
    handoff = HandoffTracker()
    handoffQueued = false
    scriptRev = -1
    preferences = AppPreferenceProjection()
  }

  func perform(_ command: String, windowId: String?) -> Bool {
    AppIntegrationPolicy.performMenuCommand(command, storeStatus: Self.storeStatus) { action, status in
      switch action {
      case .sendFeedback: sendFeedback(windowId, storeStatus: status)
      case .copyDiagnostics: Self.copy(diagnostics(storeStatus: status))
      case .recordPerformanceIssue: recordPerformanceIssue()
      case .taskManager: SolaraCoreServices.call("ac_task_manager_open", profile: "", args: nil) { @Sendable _ in }
      case .reportBug: NativeBugReport.shared.report(windowId: windowId)
      }
    }
  }

  private func queueHandoff() {
    guard let isCurrent, isCurrent(), !handoffQueued else { return }
    handoffQueued = true
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.handoffDelay) {
      guard isCurrent() else { return }
      self.handoffQueued = false
      self.syncHandoff()
    }
  }

  private func syncHandoff() {
    guard isCurrent?() == true, let state = store?.displayState else { return }
    for change in handoff.changes(state) {
      if change.url == nil { handoffWindows.remove(change.windowId) }
      else { handoffWindows.insert(change.windowId) }
      Handoff.setActivity(windowId: change.windowId, url: change.url, title: change.title)
    }
  }

  private func refreshScriptState() {
    guard isCurrent?() == true, let store else { return }
    let (rev, state) = store.snapshot
    guard rev != scriptRev else { return }
    scriptRev = rev
    ShellScripting.setState(ScriptState.build(state))
  }

  private func applyPreferences() {
    guard isCurrent?() == true, let settings = store?.state.settings else { return }
    let changes = preferences.adopt(settings)
    if let appearance = changes.appearance { ShellScripting.setAppearance(appearance) }
    if let thin = changes.thinScrollBars { SystemServices.setThinScrollBars(thin) }
  }

  func diagnostics(storeStatus: AppIntegrationStoreStatus? = nil) -> String {
    let status = storeStatus ?? Self.storeStatus
    let state = status == .ready ? NativeStoreHandle.store?.state : nil
    return AppDiagnostics.report(
      app: AppFacts(AppEnvironment.systemInfo), engine: SolaraCoreHost.engineInfo,
      updates: UpdaterFacts(AppUpdater.shared.state), state: state, storeStatus: status)
  }

  func feedbackTarget(storeStatus: AppIntegrationStoreStatus? = nil) -> FeedbackTarget {
    AppDiagnostics.feedback(report: diagnostics(storeStatus: storeStatus), app: AppFacts(AppEnvironment.systemInfo))
  }

  func sendFeedback(_ windowId: String?, storeStatus: AppIntegrationStoreStatus? = nil) {
    switch feedbackTarget(storeStatus: storeStatus) {
    case .page(let url):
      openTab(url, in: windowId)
    case .mail(let draft, let body):
      if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" { return NSLog("[services] background instance, not opening the feedback mail draft") }
      if !(URL(string: draft).map { NSWorkspace.shared.open($0) } ?? false) { Self.copy(body) }
    }
  }

  private func openTab(_ url: String, in windowId: String?) {
    guard Self.storeStatus == .ready, let store = NativeStoreHandle.store else {
      if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" { return NSLog("[services] background instance, not opening the feedback page") }
      if let target = URL(string: url) { NSWorkspace.shared.open(target) }
      return
    }
    let state = store.state
    if let target = state.resolveWindowId(windowId), state.windows[target]?.incognito != true {
      _ = try? store.dispatch(Command("newTab", [.string(target), ["url": .string(url)]]), origin: .native)
    } else {
      _ = try? store.dispatch(Command("createWindow", [["url": .string(url)]]), origin: .native)
    }
  }

  private func recordPerformanceIssue() {
    guard !SolaraCoreHost.isTracing else { return }
    let name = AppFacts(AppEnvironment.systemInfo).appName.jsTrim()
    let product = name.isEmpty ? "Solara" : name
    guard Self.confirm(
      "Record a performance issue?",
      "\(product) records what the engine does while you reproduce the problem. The recording is saved to your Downloads folder.",
      confirm: "Start Recording")
    else { return }
    SolaraCoreHost.beginTracing { started in
      guard started else { return }
      let keep = Self.confirm("Recording…", "Reproduce the problem now, then click Stop.", confirm: "Stop", cancel: "Discard")
      SolaraCoreHost.endTracing(keep: keep) { path in
        guard let path, FileManager.default.fileExists(atPath: path) else { return }
        if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" { return NSLog("[services] recording saved to %@", path) }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
      }
    }
  }

  private static func confirm(_ title: String, _ message: String, confirm: String, cancel: String = "Cancel") -> Bool {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: confirm)
    alert.addButton(withTitle: cancel)
    return alert.runModal() == .alertFirstButtonReturn
  }

  static func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}
