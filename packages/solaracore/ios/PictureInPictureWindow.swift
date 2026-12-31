import AppKit
import ObjectiveC

struct PictureInPictureDisplay: Equatable {
  let id: UInt32
  let frame: NSRect
  let visibleFrame: NSRect

  @MainActor static var connected: [PictureInPictureDisplay] {
    NSScreen.screens.compactMap { screen in
      guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
      return PictureInPictureDisplay(id: number.uint32Value, frame: screen.frame, visibleFrame: screen.visibleFrame)
    }
  }
}

struct PictureInPicturePlacement {
  let frame: NSRect
  let display: PictureInPictureDisplay

  static func display(for frame: NSRect, displays: [PictureInPictureDisplay]) -> PictureInPictureDisplay? {
    displays.max { a, b in
      let aOverlap = frame.intersection(a.frame)
      let bOverlap = frame.intersection(b.frame)
      let aArea = aOverlap.isNull ? 0 : aOverlap.width * aOverlap.height
      let bArea = bOverlap.isNull ? 0 : bOverlap.width * bOverlap.height
      if aArea != bArea { return aArea < bArea }
      let aDistance = pow(frame.midX - a.frame.midX, 2) + pow(frame.midY - a.frame.midY, 2)
      let bDistance = pow(frame.midX - b.frame.midX, 2) + pow(frame.midY - b.frame.midY, 2)
      return aDistance == bDistance ? a.id > b.id : aDistance > bDistance
    }
  }

  func reconciled(displays: [PictureInPictureDisplay]) -> NSRect {
    let retained = displays.first { $0.id == display.id }
    guard let target = retained ?? Self.display(for: frame, displays: displays) else { return frame }
    if target.id == display.id && target.frame == display.frame { return frame }
    var next = frame
    if retained != nil {
      next.origin.x += target.frame.minX - display.frame.minX
      next.origin.y += target.frame.minY - display.frame.minY
    }
    next.origin.x = min(max(next.minX, target.visibleFrame.minX), max(target.visibleFrame.minX, target.visibleFrame.maxX - next.width))
    next.origin.y = min(max(next.minY, target.visibleFrame.minY), max(target.visibleFrame.minY, target.visibleFrame.maxY - next.height))
    return next
  }
}

private final class PictureInPictureObservations: @unchecked Sendable {
  var values: [(NotificationCenter, NSObjectProtocol)] = []

  deinit {
    for (center, token) in values { center.removeObserver(token) }
  }
}

@MainActor @objc(SolaraPictureInPictureWindow)
public final class SolaraPictureInPictureWindow: NSObject {
  private static var associationKey: UInt8 = 0
  private weak var window: NSWindow?
  private let observations = PictureInPictureObservations()
  private var displays: [PictureInPictureDisplay]
  private var placement: PictureInPicturePlacement?
  private var reconciling = false
  private var refreshingScreen = false
  private var membershipCheck = 0
  private var displayID: NSNumber?

  @objc(configure:)
  public static func configure(_ window: NSWindow) {
    if let policy = objc_getAssociatedObject(window, &associationKey) as? SolaraPictureInPictureWindow {
      policy.configureForShow()
      return
    }
    let policy = SolaraPictureInPictureWindow(window: window)
    objc_setAssociatedObject(window, &associationKey, policy, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
  }

  @objc(reconcileDisplay:)
  public static func reconcileDisplay(_ window: NSWindow) {
    (objc_getAssociatedObject(window, &associationKey) as? SolaraPictureInPictureWindow)?.screensChanged()
  }

  private init(window: NSWindow) {
    self.window = window
    displays = PictureInPictureDisplay.connected
    super.init()
    rememberFrame()
    displayID = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    configureForShow()
    for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
      observe(NotificationCenter.default, name: name, object: window) { $0.rememberFrame() }
    }
    observe(NotificationCenter.default, name: NSWindow.didChangeScreenNotification, object: window) { $0.displayChanged() }
    observe(NotificationCenter.default, name: NSWindow.willCloseNotification, object: window) { policy in
      guard let window = policy.window else { return }
      objc_setAssociatedObject(window, &Self.associationKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    observe(NotificationCenter.default, name: NSApplication.didChangeScreenParametersNotification, object: nil) { $0.screensChanged() }
    observe(NotificationCenter.default, name: NSApplication.didBecomeActiveNotification, object: nil) { $0.applySettings() }
    observe(NSWorkspace.shared.notificationCenter, name: NSWorkspace.activeSpaceDidChangeNotification, object: nil) { $0.checkMembership() }
  }

  private func observe(_ center: NotificationCenter, name: Notification.Name, object: AnyObject?, action: @escaping @MainActor (SolaraPictureInPictureWindow) -> Void) {
    let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        if let self { action(self) }
      }
    }
    observations.values.append((center, token))
  }

  private func configureForShow() {
    guard let window else { return }
    Self.enable("setActivationIndependence:", on: window)
    Self.enable("_setPreventsActivation:", on: window)
    window.canHide = false
    if window.isVisible {
      checkMembership()
    } else {
      screenChanged()
    }
  }

  private static func enable(_ name: String, on window: NSWindow) {
    let selector = NSSelectorFromString(name)
    guard window.responds(to: selector), let method = class_getInstanceMethod(type(of: window), selector),
          method_getNumberOfArguments(method) == 3 else { return }
    let result = method_copyReturnType(method)
    let argument = method_copyArgumentType(method, 2)
    defer { free(result); free(argument) }
    guard String(cString: result) == "v", let argument else { return }
    let implementation = method_getImplementation(method)
    switch String(cString: argument) {
    case "B":
      typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
      unsafeBitCast(implementation, to: Setter.self)(window, selector, true)
    case "c":
      typealias Setter = @convention(c) (AnyObject, Selector, Int8) -> Void
      unsafeBitCast(implementation, to: Setter.self)(window, selector, 1)
    default:
      break
    }
  }

  private func checkMembership() {
    applySettings()
    membershipCheck &+= 1
    let check = membershipCheck
    guard let window, window.isVisible else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
      guard let self, self.membershipCheck == check, let window = self.window, window.isVisible,
            !window.isOnActiveSpace || !window.occlusionState.contains(.visible) else { return }
      let number = window.windowNumber
      guard number > 0 else { return }
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
              !list.isEmpty, !list.contains(where: { ($0[kCGWindowNumber as String] as? Int) == number }) else { return }
        DispatchQueue.main.async { [weak self] in
          guard let self, self.membershipCheck == check, let window = self.window, window.isVisible,
                window.windowNumber == number, !window.occlusionState.contains(.visible) else { return }
          self.screenChanged()
        }
      }
    }
  }

  private func displayChanged() {
    guard let window else { return }
    let current = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    if window.isVisible && (current == nil || current == displayID) {
      checkMembership()
      return
    }
    displayID = current
    screenChanged()
  }

  private func applySettings() {
    guard let window else { return }
    if window.level != .floating { window.level = .floating }
    var behavior = window.collectionBehavior
    behavior.subtract([.moveToActiveSpace, .managed, .transient, .participatesInCycle, .fullScreenPrimary, .fullScreenNone, .fullScreenAllowsTiling, .primary, .auxiliary, .stationary])
    behavior.formUnion([.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle, .fullScreenDisallowsTiling])
    if window.collectionBehavior != behavior { window.collectionBehavior = behavior }
    window.isExcludedFromWindowsMenu = true
    window.hidesOnDeactivate = false
    window.canHide = false
    window.setAccessibilityRole(.window)
    window.setAccessibilitySubrole(.floatingWindow)
  }

  private func screenChanged() {
    guard !refreshingScreen, let window else { return }
    refreshingScreen = true
    defer { refreshingScreen = false }
    window.collectionBehavior.subtract([.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary])
    applySettings()
    rememberFrame()
  }

  private func rememberFrame() {
    guard !reconciling, let window else { return }
    let connected = PictureInPictureDisplay.connected
    guard connected.sorted(by: { $0.id < $1.id }) == displays.sorted(by: { $0.id < $1.id }),
          let display = PictureInPicturePlacement.display(for: window.frame, displays: displays) else { return }
    placement = PictureInPicturePlacement(frame: window.frame, display: display)
  }

  private func screensChanged() {
    guard let window else { return }
    reconciling = true
    displays = PictureInPictureDisplay.connected
    if let placement {
      let frame = placement.reconciled(displays: displays)
      if window.frame != frame { window.setFrame(frame, display: false) }
    }
    reconciling = false
    rememberFrame()
    applySettings()
  }
}
