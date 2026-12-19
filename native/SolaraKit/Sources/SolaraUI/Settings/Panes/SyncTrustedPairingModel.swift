import AppKit
import CryptoKit
import Observation

@MainActor
@Observable
public final class SyncTrustedPairingModel {
  public private(set) var phase: TrustedPhase = .idle
  public private(set) var indicator: TrustedIndicator = .none
  public private(set) var requests: [TrustedRequest] = []
  public private(set) var comparison: TrustedComparison?
  public var presentedComparison: TrustedComparison? { phase == .comparing ? comparison : nil }
  public private(set) var renderGeneration: UInt64 = 0
  public private(set) var actionGeneration: UInt64 = 0
  public private(set) var presentationGeneration: UInt64 = 0
  public private(set) var isPresented = false
  public private(set) var eligible = false
  public private(set) var arm: TrustedArm?
  public private(set) var matched = false
  public var requiresExplicitPresentation: Bool { arm != nil && delivery == nil && !presentationAdmitted }
  public var canDismissUnexpected: Bool { markerVerified && isPresented && arm != nil }
  public var canAllow: Bool {
    eligible && markerVerified && foreground && presentationAdmitted && phase == .comparing && matched &&
      authorization != nil && comparison?.arm === arm && arm.map { now() < $0.deadline } == true
  }
  @ObservationIgnored public let service: any TrustedPairingService
  @ObservationIgnored private let now: () -> TimeInterval
  @ObservationIgnored private weak var window: NSWindow?
  @ObservationIgnored private weak var lastWindow: NSWindow?
  @ObservationIgnored private var surface: TrustedSurface?
  @ObservationIgnored private var subscription: TrustedSubscription?
  @ObservationIgnored private var observerGeneration: UInt64 = 0
  @ObservationIgnored private var revision: UInt64 = 0
  @ObservationIgnored private var markerVerified = false
  @ObservationIgnored private var foreground = false
  @ObservationIgnored private var presentationAdmitted = false
  @ObservationIgnored private var authorization: TrustedAuthorization?
  @ObservationIgnored private var consumed = Set<UUID>()
  @ObservationIgnored private var selected = false
  @ObservationIgnored private var delivery: TrustedPhase?
  @ObservationIgnored private var pendingSnapshot: TrustedSnapshot?
  @ObservationIgnored private var arming = false
  @ObservationIgnored private var expiry: Task<Void, Never>?
  @ObservationIgnored private var endedExpiry: Task<Void, Never>?
  @ObservationIgnored private var requestDeadline: TimeInterval?
  @ObservationIgnored private var endedDeadline: TimeInterval?
  @ObservationIgnored private var endedFeedbackUntil: TimeInterval?
  @ObservationIgnored private var peerNameDigest: SHA256.Digest?
  @ObservationIgnored private var devices: [SyncDevice] = []
  @ObservationIgnored private var dismissedUnboundEnd = false
  private static let endFeedbackDuration: TimeInterval = 5
  #if DEBUG
  @ObservationIgnored var pendingAction: Task<Void, Never>?
  #endif

  public init(service: any TrustedPairingService, now: @escaping () -> TimeInterval = { TrustedPairingClock.now() }) {
    self.service = service
    self.now = now
    observe(on: nil)
  }

  private func observe(on surface: TrustedSurface?) {
    subscription?.cancel()
    observerGeneration &+= 1
    let generation = observerGeneration
    revision = 0
    subscription = service.observe(on: surface) { [weak self] snapshot in
      guard let self, generation == self.observerGeneration else { return }
      if self.arming { self.pendingSnapshot = snapshot; return }
      self.apply(snapshot)
    }
  }

  public func attach(to settingsWindow: NSWindow) {
    if window === settingsWindow, surface != nil { return }
    if surface != nil { teardown() }
    window = settingsWindow
    lastWindow = settingsWindow
    surface = service.attach(to: settingsWindow)
    observe(on: surface)
  }

  public func resumeObservation() {
    if let lastWindow { attach(to: lastWindow) }
  }

  public func connect(reviewing: TrustedRequest? = nil, options: TrustedArmOptions = TrustedArmOptions()) {
    if surface == nil { resumeObservation() }
    guard eligible, arm == nil, let surface else { return }
    if let reviewing, !requests.contains(where: { $0 === reviewing }) { return }
    clearComparison()
    delivery = nil
    clearEndedRequest()
    dismissedUnboundEnd = false
    requestDeadline = reviewing?.deadline
    arming = true
    defer {
      arming = false
      if let snapshot = pendingSnapshot { pendingSnapshot = nil; apply(snapshot) }
    }
    do {
      arm = try service.arm(on: surface, reviewing: reviewing, options: options)
      selected = reviewing != nil
      presentationAdmitted = true
      phase = .preparing
      startExpiry()
    } catch TrustedPairingFailure.refused(let reason) {
      arm = nil
      showEnd(reason)
    } catch {
      arm = nil
      showEnd(.verificationFailed)
    }
  }

  public func captureSelection(_ request: TrustedRequest) -> () -> Void {
    let originalArm = arm
    let generation = observerGeneration
    let presentation = presentationGeneration
    return { [weak self, weak originalArm] in
      guard let self, let originalArm, self.arm === originalArm, self.observerGeneration == generation, self.presentationGeneration == presentation else { return }
      let task = Task { [weak self, weak originalArm] in
        guard let self, let originalArm, self.arm === originalArm, self.observerGeneration == generation, self.presentationGeneration == presentation else { return }
        await self.select(request)
      }
      #if DEBUG
      self.pendingAction = task
      #else
      _ = task
      #endif
    }
  }

  public func capturePresentation() -> () -> Void {
    let originalArm = arm
    let generation = observerGeneration
    let presentation = presentationGeneration
    return { [weak self, weak originalArm] in
      guard let self, let originalArm, self.arm === originalArm, self.observerGeneration == generation, self.presentationGeneration == presentation else { return }
      self.present()
    }
  }

  public func captureEnd(_ disposition: TrustedEnd, then next: (() -> Void)? = nil) -> () -> Void {
    let originalArm = arm
    let generation = observerGeneration
    let presentation = presentationGeneration
    return { [weak self, weak originalArm] in
      guard let self, let originalArm, self.arm === originalArm, self.observerGeneration == generation, self.presentationGeneration == presentation else { return }
      self.end(disposition)
      next?()
    }
  }

  public func captureSurfaceChange() -> (TrustedSurfaceEvent) -> Void {
    let originalArm = arm
    let generation = observerGeneration
    let presentation = presentationGeneration
    return { [weak self, weak originalArm] event in
      guard let self, let originalArm, self.arm === originalArm, self.observerGeneration == generation, self.presentationGeneration == presentation else { return }
      self.surfaceChanged(event)
    }
  }

  public func select(_ request: TrustedRequest) async {
    guard eligible, markerVerified, isPresented, presentationAdmitted, !selected,
          phase == .choosing, requests.contains(where: { $0 === request }),
          let arm, now() < arm.deadline, now() < request.deadline else { return }
    selected = true
    requestDeadline = request.deadline
    phase = .preparing
    do { try await service.select(request, in: arm) }
    catch { if self.arm === arm { end(.cancel, reason: .verificationFailed) } }
  }

  public func present() {
    guard eligible, markerVerified, let arm, let surface, now() < arm.deadline else { return }
    clearComparison()
    presentationAdmitted = true
    do { try service.present(arm, on: surface) }
    catch { presentationAdmitted = false }
  }

  public func setMatched(_ matched: Bool, comparison: TrustedComparison, render: UInt64) {
    guard self.comparison === comparison, render == renderGeneration, eligible, markerVerified,
          foreground, presentationAdmitted, phase == .comparing, let surface,
          let arm, now() < arm.deadline else { return }
    actionGeneration &+= 1
    authorization = service.acknowledge(comparison, matched: matched, on: surface)
    self.matched = matched && authorization != nil
  }

  public func captureToggle() -> (Bool) -> Void {
    let comparison = comparison
    let render = renderGeneration
    let action = actionGeneration
    return { [weak self, weak comparison] matched in
      guard let self, let comparison, action == self.actionGeneration else { return }
      self.setMatched(matched, comparison: comparison, render: render)
    }
  }

  public func captureAllow() -> () -> Void {
    let authorization = authorization
    let comparison = comparison
    let render = renderGeneration
    let action = actionGeneration
    return { [weak self, weak authorization, weak comparison] in
      guard let self, let authorization, let comparison, self.canAllow,
            self.authorization === authorization, self.comparison === comparison,
            self.renderGeneration == render, self.actionGeneration == action,
            let surface = self.surface else { return }
      self.phase = .authenticating
      self.matched = false
      self.authorization = nil
      let task = Task { [weak self] in
        guard let self, self.phase == .authenticating, self.comparison === comparison,
              self.renderGeneration == render, self.actionGeneration == action,
              self.arm === comparison.arm, self.foreground, self.presentationAdmitted, self.eligible, self.now() < comparison.arm.deadline else { return }
        do { try await self.service.allow(authorization, on: surface) }
        catch {
          guard self.arm === comparison.arm, self.renderGeneration == render else { return }
          self.end(.cancel, reason: .authorizationFailed)
        }
      }
      #if DEBUG
      self.pendingAction = task
      #else
      _ = task
      #endif
    }
  }

  public func surfaceChanged(_ event: TrustedSurfaceEvent) {
    guard let surface else { return }
    if event == .foreground { service.surfaceChanged(surface, event: event); return }
    if event == .visibilityChanged, let arm, service.toleratesSoftLoss(arm) { foreground = false; return }
    let authenticationInterrupted = phase == .authenticating
    let interruptionEndsArm = arm != nil && (authenticationInterrupted || event == .removed)
    presentationGeneration &+= 1
    clearComparison()
    foreground = false
    presentationAdmitted = false
    if interruptionEndsArm, delivery == nil { showEnd(.interrupted) }
    service.surfaceChanged(surface, event: event)
    if authenticationInterrupted && event != .removed { end(.cancel, reason: .interrupted) }
    if event == .removed {
      if let arm { consumed.insert(arm.id) }
      arm = nil
      selected = false
      isPresented = false
      if let delivery { phase = delivery }
      expiry?.cancel()
      clearStaleEnd()
      self.surface = nil
      window = nil
    }
  }

  public func end(_ disposition: TrustedEnd) {
    end(disposition, reason: phase == .ended(.interrupted) ? .interrupted : disposition == .deny ? .denied : disposition == .unexpectedRequest ? .unexpectedRequest : .cancelled)
  }

  private func end(_ disposition: TrustedEnd, reason: TrustedEndReason) {
    guard let surface else { return }
    if disposition == .unexpectedRequest, !markerVerified { return }
    guard arm != nil || disposition == .unexpectedRequest else { return }
    let endedArm = arm
    if let endedArm { consumed.insert(endedArm.id) }
    clearComparison()
    arm = nil
    isPresented = false
    foreground = false
    presentationAdmitted = false
    selected = false
    if let delivery { phase = delivery }
    else { showEnd(reason) }
    if disposition == .unexpectedRequest { indicator = .suppressed; markerVerified = false }
    expiry?.cancel()
    service.end(endedArm, on: surface, disposition: disposition)
  }

  public func teardown() {
    surfaceChanged(.removed)
    observerGeneration &+= 1
    subscription?.cancel()
    subscription = nil
    surface = nil
    window = nil
    requests = []
    eligible = false
    pendingSnapshot = nil
    expiry?.cancel()
    expiry = nil
    clearEndedRequest()
  }

  func updateSyncedDevices(_ devices: [SyncDevice]) {
    self.devices = devices
    clearStaleEnd()
  }

  private func showEnd(_ reason: TrustedEndReason) {
    if phase == .ended(reason) {
      clearStaleEnd()
      return
    }
    phase = .ended(reason)
    endedExpiry?.cancel()
    endedDeadline = nil
    endedFeedbackUntil = nil
    guard reason != .invalidLocalName, reason != .rateLimited else { return }
    let time = now()
    let feedbackUntil = time + Self.endFeedbackDuration
    let deadline = requestDeadline ?? (reason == .expired ? time : time + 300)
    let visibleDeadline = reason == .expired && deadline >= time - 1 ? max(deadline, feedbackUntil) : deadline
    endedFeedbackUntil = feedbackUntil
    endedDeadline = visibleDeadline
    clearStaleEnd()
    guard endedDeadline != nil else { return }
    endedExpiry = Task { [weak self] in
      for check in [min(feedbackUntil, visibleDeadline), visibleDeadline] {
        guard let remaining = self.map({ check - $0.now() }) else { return }
        try? await Task.sleep(for: .seconds(max(0, remaining)))
        guard !Task.isCancelled else { return }
        self?.clearStaleEnd()
      }
    }
  }

  private func clearStaleEnd() {
    guard arm == nil, case .ended(let reason) = phase, let endedFeedbackUntil, let endedDeadline else { return }
    let time = now()
    if time >= endedDeadline {
      clearEndedRequest()
      return
    }
    guard time >= endedFeedbackUntil, reason == .cancelled || reason == .expired || reason == .removed || reason == .denied,
          let peerNameDigest else { return }
    let matches = devices.filter { Self.nameDigest($0.name) == peerNameDigest }
    if matches.count == 1, let device = matches.first, !device.current, device.lastSeen != nil {
      clearEndedRequest()
    }
  }

  private func clearEndedRequest() {
    if case .ended = phase {
      phase = .idle
      dismissedUnboundEnd = true
    }
    endedExpiry?.cancel()
    endedExpiry = nil
    endedDeadline = nil
    endedFeedbackUntil = nil
    requestDeadline = nil
    peerNameDigest = nil
  }

  private static func nameDigest(_ name: String) -> SHA256.Digest {
    SHA256.hash(data: Data(name.precomposedStringWithCanonicalMapping.utf8))
  }

  private func clearComparison() {
    if let comparison, authorization != nil, let surface {
      _ = service.acknowledge(comparison, matched: false, on: surface)
    }
    comparison = nil
    authorization = nil
    matched = false
    renderGeneration &+= 1
    actionGeneration &+= 1
  }

  private func apply(_ snapshot: TrustedSnapshot) {
    guard snapshot.revision > revision else { return }
    revision = snapshot.revision
    eligible = snapshot.eligible
    markerVerified = snapshot.openMarkerVerified
    indicator = markerVerified ? snapshot.indicator : snapshot.indicator == .persistenceFailure ? .persistenceFailure : .suppressed
    requests = Array(snapshot.requests.prefix(8))
    if let arm = snapshot.arm, consumed.contains(arm.id) { return }
    guard let arm else {
      clearStaleEnd()
      switch snapshot.phase {
      case .ended(let reason) where snapshot.arm == nil && !dismissedUnboundEnd && delivery == nil && phase != .ended(.interrupted):
        showEnd(reason)
      case .idle:
        dismissedUnboundEnd = false
      default:
        break
      }
      return
    }
    let expired = now() >= deadline(for: arm)
    if phase == .authenticating {
      let continuing = snapshot.phase == .comparing || snapshot.phase == .authenticating
      let completing = snapshot.phase == .sentUnconfirmed || snapshot.phase == .confirmed
      let ended: Bool
      if case .ended = snapshot.phase { ended = true } else { ended = false }
      guard snapshot.arm === arm, eligible, markerVerified, !expired,
            ended || completing || continuing && snapshot.comparison === comparison && comparison != nil else {
        let reason: TrustedEndReason = expired ? .expired : .verificationFailed
        end(.cancel, reason: reason)
        return
      }
    }
    guard snapshot.arm === arm, !consumed.contains(arm.id), !expired,
          eligible, markerVerified else {
      clearComparison()
      isPresented = false
      if !eligible || expired { expire(arm) }
      return
    }
    if snapshot.phase == .sentUnconfirmed || snapshot.phase == .confirmed {
      delivery = snapshot.phase
      phase = snapshot.phase
      clearComparison()
      foreground = snapshot.foreground
      isPresented = true
      return
    }
    if case .ended(let reason) = snapshot.phase {
      end(.cancel, reason: phase == .ended(.interrupted) ? .interrupted : reason)
      return
    }
    guard presentationAdmitted, snapshot.foreground || phase == .authenticating else {
      clearComparison()
      foreground = false
      presentationAdmitted = false
      return
    }
    foreground = snapshot.foreground
    isPresented = true
    if phase != .authenticating || snapshot.phase != .comparing { phase = snapshot.phase }
    guard snapshot.phase == .comparing || snapshot.phase == .authenticating else {
      clearComparison()
      return
    }
    guard let incoming = snapshot.comparison else { clearComparison(); return }
    guard incoming.arm === arm, incoming.surface === surface,
          SyncPairingName.isValid(incoming.claimedName), Self.validCode(incoming.code) else {
      clearComparison()
      presentationAdmitted = false
      return
    }
    if let comparison, comparison !== incoming {
      clearComparison()
      presentationAdmitted = false
      return
    }
    if comparison == nil { peerNameDigest = Self.nameDigest(incoming.claimedName) }
    comparison = incoming
  }

  private static func validCode(_ code: String) -> Bool {
    code.utf8.count == 6 && code.utf8.allSatisfy { Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8).contains($0) }
  }

  private func deadline(for arm: TrustedArm) -> TimeInterval {
    guard delivery == nil, let requestDeadline else { return arm.deadline }
    return min(arm.deadline, requestDeadline)
  }

  private func startExpiry() {
    expiry?.cancel()
    expiry = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled, let self, let arm = self.arm else { return }
        if self.now() >= self.deadline(for: arm) { self.expire(arm); return }
      }
    }
  }

  private func expire(_ arm: TrustedArm) {
    guard self.arm === arm else { return }
    if let delivery {
      consumed.insert(arm.id)
      clearComparison()
      self.arm = nil
      phase = delivery
      isPresented = false
      foreground = false
      presentationAdmitted = false
      expiry?.cancel()
      return
    }
    end(.cancel, reason: .expired)
  }
}
