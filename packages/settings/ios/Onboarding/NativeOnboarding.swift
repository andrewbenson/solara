import AppKit
import SolaraShaders
import SolaraShell
import Foundation
import SolaraModel
import SolaraStore
import SolaraUI
import SwiftUI

@MainActor
enum NativeOnboarding {
  nonisolated static var enabled: Bool { NativeSettingsWindow.enabled }
  static let didChange = Notification.Name("SolaraOnboardingPresentationChanged")
  private(set) static var session: OnboardingSession?
  private static var mount: HostedMount?
  private static weak var surface: NSView?
  private static weak var modalShell: WindowShellView?
  private static var closeObservation: NSObjectProtocol?
  static var isActive: Bool { session?.model.isActive == true }
  static func isActive(in windowId: String) -> Bool { session?.model.isActive(in: windowId) == true }

  static func presentationParent(_ windowId: String) -> NSView? {
    guard let window = WindowHost.window(id: windowId) else { return nil }
    if let overlay = NativeWindowShell.overlay(windowId) { return overlay }
    #if !SOLARA_NATIVE_ONLY
    if ReactNativeLaunch.startsThisLaunch, let guest = WindowHost.embeddedContent(of: window) { return guest }
    #endif
    return window.contentView
  }

  static func present(windowId: String, replay: Bool) {
    guard enabled, let settings = NativeSettingsHandle.model,
      let parent = presentationParent(windowId), let window = parent.window else { return }
    end()
    #if DEBUG
    OnboardingProbe.enabled = ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1"
    #endif
    NativeToolTour.end()
    NativeNewTabNotices.shared.closePage()
    let current = OnboardingSession(windowId: windowId, settings: settings, replay: replay, onDismiss: { current in
      guard session === current else { return }
      end()
    })
    guard current.model.isActive else { return current.end() }
    session = current
    let layer = NSView(frame: parent.bounds)
    layer.autoresizingMask = [.width, .height]
    parent.addSubview(layer, positioned: .above, relativeTo: nil)
    surface = layer
    mount = HostedMount(content: HostedContent(view: current.view), in: layer, window: window)
    let shell = NativeWindowShell.host(windowId)?.shell
    modalShell = shell
    shell?.setModal("onboarding", shown: true)
    shell?.coverChanged()
    closeObservation = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
      MainActor.assumeIsolated { end() }
    }
    changed(windowId)
  }

  static func end() {
    guard let current = session else { return }
    session = nil
    if let closeObservation { NotificationCenter.default.removeObserver(closeObservation) }
    closeObservation = nil
    mount?.end()
    mount = nil
    surface?.removeFromSuperview()
    modalShell?.setModal("onboarding", shown: false)
    modalShell?.coverChanged()
    modalShell = nil
    current.end()
    changed(current.windowId)
  }

  private static func changed(_ windowId: String) {
    NativeNewTabHost.onboardingChanged(windowId)
    NotificationCenter.default.post(name: didChange, object: windowId)
  }

  static func resumeCommittedJoinAtLaunch() {
    guard let settings = NativeSettingsHandle.model else { return }
    let adapter = OnboardingAdapter(windowId: "", settings: settings)
    let model = OnboardingModel(services: adapter, store: StoreSettingsSource(model: settings), appName: Bundle.main.productName)
    _ = model.resumeCommittedJoin()
    adapter.dispose()
  }

  #if DEBUG
  static func drive(_ action: String, _ argument: String?) -> String {
    guard enabled else { return #"{"error":"native onboarding is off"}"# }
    guard let model = session?.model else { return #"{"active":false}"# }
    switch action {
    case "go":
      let parts = (argument ?? "").split(separator: ":").map(String.init)
      guard let step = parts.first.flatMap(OnboardingStep.init(rawValue:)) else { return #"{"error":"unknown step"}"# }
      model.go(step, sub: parts.count > 1 ? Int(parts[1]) ?? 0 : 0)
    case "next": model.next()
    case "back": model.back()
    case "skip": model.skip()
    case "finish": model.finish()
    case "state": break
    case "control":
      guard let host = session?.view, let content = host.window?.contentView,
        let control = OnboardingProbe.control(argument ?? "", in: host) else { return #"{"found":false}"# }
      let frame = content.convert(control.bounds, from: control)
      let top = content.isFlipped ? frame.minY : content.bounds.height - frame.maxY
      return json(["found": true, "frame": [frame.minX, top, frame.width, frame.height]])
    case "find":
      guard let view = session?.view, let window = view.window, let content = window.contentView else { return #"{"error":"no window"}"# }
      guard let row = OnboardingProbe.rows[argument ?? ""] else { return #"{"found":false}"# }
      let local = view.isFlipped ? row.frame : NSRect(x: row.frame.minX, y: view.bounds.height - row.frame.maxY, width: row.frame.width, height: row.frame.height)
      let inContent = content.convert(view.convert(local, to: nil), from: nil)
      let top = content.isFlipped ? inContent.minY : content.bounds.height - inContent.maxY
      return json(["found": true, "value": row.on ? "1" : "0", "enabled": !row.disabled, "frame": [inContent.minX, top, inContent.width, inContent.height]])
    default: return #"{"error":"unknown action"}"#
    }
    let visible = session?.view.window?.isVisible == true && session?.view.isHiddenOrHasHiddenAncestor == false
    return json(["active": model.isActive, "visible": visible, "step": model.step.rawValue, "sub": model.sub, "windowId": session?.windowId ?? ""])
  }

  #endif

  #if SOLARA_PROBES
  static var probeSync: [String: Any] {
    guard enabled, let model = session?.model else { return [:] }
    var read: [String: Any] = ["probeSyncRoute": routeName(model.syncRoute), "probeSyncCandidates": model.candidates.count]
    if case .joining(.comparing(let code, _)) = model.syncRoute { read["probeSyncCode"] = code }
    return read
  }

  static func probeSyncAction(_ action: String, cid: String?) -> String? {
    guard enabled, let model = session?.model else { return nil }
    switch action {
    case "choose":
      guard let cid, model.candidates.contains(where: { $0.cid == cid }) else { return nil }
      model.selectSync(cid: cid)
    case "pair": model.pairWithAnotherMac()
    case "cancel": model.cancelPairing()
    case "startAgain": model.startPairingAgain()
    case "recovery": model.useRecoveryPhrase()
    case "keepWaiting": model.keepWaitingForSync()
    case "continueBrowser": model.finishJoined()
    default: return nil
    }
    return routeName(model.syncRoute)
  }

  static func routeName(_ route: OnboardingSyncRoute) -> String {
    switch route {
    case .setup: "setup"
    case .discovering: "discovering"
    case .found: "found"
    case .discoveryIssue(let result): "discoveryIssue.\(discoveryName(result))"
    case .setupIssue(let issue):
      switch issue {
      case .previewRestoration: "setupIssue.previewRestoration"
      case .recoveryUnavailable: "setupIssue.recoveryUnavailable"
      }
    case .joining(let state): "joining.\(joinName(state))"
    case .downloading: "downloading"
    case .joined: "joined"
    case .savingFailed: "savingFailed"
    }
  }

  static func discoveryName(_ result: OnboardingDiscoveryResult) -> String {
    switch result {
    case .found: "found"
    case .empty: "empty"
    case .needsHydration: "needsHydration"
    case .unavailable: "unavailable"
    case .permissionDenied: "permissionDenied"
    case .timedOut: "timedOut"
    }
  }

  static func joinName(_ state: PairingJoinState) -> String {
    switch state {
    case .preparing: "preparing"
    case .waiting: "waiting"
    case .comparing: "comparing"
    case .approved: "approved"
    case .installed: "installed"
    case .failed(let failure):
      switch failure {
      case .expired: "failed.expired"
      case .denied: "failed.denied"
      case .mismatch: "failed.mismatch"
      case .folderUnavailable: "failed.folderUnavailable"
      case .invalidPeer: "failed.invalidPeer"
      case .cancelled: "failed.cancelled"
      }
    }
  }
  #endif

  #if DEBUG
  private static func json(_ object: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object), let text = String(data: data, encoding: .utf8) else { return "{}" }
    return text
  }
  #endif
}

@MainActor
final class OnboardingSession {
  let windowId: String
  let adapter: OnboardingAdapter
  let model: OnboardingModel
  private(set) var view: NSView = NSView()
  private var ended = false
  private var started = false
  private var didDismiss = false
  private let replay: Bool
  private let onDismiss: ((OnboardingSession) -> Void)?

  init(windowId: String, settings: SettingsModel, replay: Bool = false, onDismiss: ((OnboardingSession) -> Void)? = nil) {
    self.windowId = windowId
    self.replay = replay
    self.onDismiss = onDismiss
    adapter = OnboardingAdapter(windowId: windowId, settings: settings)
    model = OnboardingModel(
      services: adapter, store: StoreSettingsSource(model: settings),
      appName: Bundle.main.productName, appIcon: NSApp.applicationIconImage)
    model.powerUpView = { spec in AnyView(OnboardingPowerUp(spec: spec)) }
    adapter.onWindowChange = { [weak self] in self?.refreshWindow() }
    let hosting = NSHostingView(rootView: OnboardingHostedRoot(model: model, windowId: windowId) { [weak self] in self?.dismissed() })
    hosting.safeAreaRegions = []
    view = hosting
    adapter.onboardingWindow = { [weak self] in self?.view.window }
    refreshWindow()
  }

  func refreshWindow() {
    guard !ended else { return }
    guard adapter.resolveWindowId(windowId) != nil else {
      if started { dismissed(); end() }
      return
    }
    model.refreshSettings()
    guard !started else { return }
    started = true
    begin(replayRequested: replay)
  }

  private func begin(replayRequested: Bool) {
    adapter.onboardingSession = { [weak model] in model?.session }
    adapter.onRecoveryPhraseConnected = { [weak model] session in
      guard let model, model.isActive, model.session == session else { return }
      model.finish()
    }
    let saved = adapter.savedDocument
    let token = saved?.string("joinedCompletionToken")
    let committed = adapter.committedOnboardingJoinToken
    let entered = saved?["joinedEnteredBrowser"] as? Bool == true
    let step = saved?.string("step").flatMap(OnboardingStep.init(rawValue:))
    let finishedJoin = token != nil && entered && committed == token
    if replayRequested, (finishedJoin || committed == nil), saved?["completedAt"] is NSNumber {
      model.start(windowId: windowId, step: .intro)
    } else if replayRequested, committed == nil {
      model.start(windowId: windowId, isFirstRunOnboarding: saved?["startedAt"] is NSNumber || !adapter.hasSessionDocument())
      model.discoverSync()
    } else if model.startCommittedJoin(windowId: windowId) {
      return
    } else if saved?["completedAt"] is NSNumber, committed == nil {
      model.start(windowId: windowId, step: step ?? .intro)
    } else if committed != nil {
      model.maybeStart(windowId: windowId)
    } else if saved?["startedAt"] == nil {
      model.maybeStart(windowId: windowId)
    } else if step == nil || step == .intro {
      let firstRun = saved?["startedAt"] is NSNumber || !adapter.hasSessionDocument()
      model.start(windowId: windowId, step: .intro, isFirstRunOnboarding: firstRun)
      model.discoverSync()
    } else {
      model.maybeStart(windowId: windowId)
    }
  }

  private func dismissed() {
    guard !ended, !didDismiss else { return }
    didDismiss = true
    onDismiss?(self)
  }

  func end() {
    guard !ended else { return }
    ended = true
    guard started else { return adapter.dispose() }
    model.leaveSetup()
    adapter.stopIntroMusic(fade: 0.2)
    adapter.dispose()
  }
}

struct OnboardingHostedRoot: View {
  let model: OnboardingModel
  let windowId: String
  let onDismiss: () -> Void

  var body: some View {
    OnboardingOverlayView(model: model, windowId: windowId)
      .ignoresSafeArea()
      .onChange(of: model.isActive(in: windowId)) { was, now in
        if was && !now { onDismiss() }
      }
  }
}

struct OnboardingPowerUp: NSViewRepresentable {
  let spec: PowerUpSpec

  func makeNSView(context: Context) -> NSView {
    PowerUpViews.make(palette: spec.palette, speed: spec.speed, origin: spec.origin, cornerRadius: spec.cornerRadius, halo: spec.halo)
  }

  func updateNSView(_ view: NSView, context: Context) {}
}

#if SOLARA_PROBES
@MainActor
public enum OnboardingRead {
  public static func snapshot() -> [String: Any] {
    let label = "Set \(Bundle.main.productName) as default browser"
    return ["state": object(NativeOnboarding.drive("state", nil)),
      "defaultBrowserRow": object(NativeOnboarding.drive("find", label))].merging(NativeOnboarding.probeSync) { current, _ in current }
  }

  #if DEBUG
  public static func fixture(windowId: String, action: String) -> [String: Any] {
    guard ["home", "finish"].contains(action),
      object(NativeOnboarding.drive("state", nil))["windowId"] as? String == windowId else { return ["active": false] }
    return object(action == "home" ? NativeOnboarding.drive("go", "home:0") : NativeOnboarding.drive("finish", nil))
  }

  #endif

  public static func advance() -> [String: Any] { object(NativeOnboarding.drive("next", nil)) }

  public static func control(_ label: String) -> [String: Any] { object(NativeOnboarding.drive("control", label)) }

  private static func object(_ raw: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
  }

  public static func sync(action: String, cid: String?) -> String? {
    NativeOnboarding.probeSyncAction(action, cid: cid)
  }
}
#endif
