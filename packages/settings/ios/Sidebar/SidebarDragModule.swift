import AppKit
import SolaraShell
import SolaraModel
import SolaraStore
import SolaraUI

@MainActor
enum SidebarDragLaunch {
  static func install() {
    SidebarDragHub.bridge = NativeSidebarDrag.shared
    SidebarFileDrop.handle = { windowId, phase, point, count, items in
      let placement = NativeSidebarDrag.external(windowId: windowId, phase: phase, at: point, count: count)
      guard phase == "drop" else { return true }
      guard !items.isEmpty else { return false }
      return NativeSidebarShell.dropped(windowId, items: items, placement: placement)
    }
    ShellDragEscape.swallows = { SidebarDragHub.escapeCaptureSwallows($0, cancel: $1) }
  }
}

@MainActor
final class NativeSidebarDrag: SidebarDragBridge {
  static let shared = NativeSidebarDrag()

  private var drag: NativeTabDrag { .shared }
  private var pointer = CGPoint.zero

  private var profileSnapshot: JSONValue?
  private var profileOrigin: NativeDragCarry.Origin?
  private weak var source: SidebarDragController?
  private weak var destination: SidebarDragController?
  private var targetId: String?
  private var spring = SidebarProfileSpring()
  private var timer: DispatchWorkItem?
  private var inputMonitor: Any?

  private func startPaging(_ windowId: String, ids: [String]) {
    guard let state = WorkspaceWrites.store?.state, let window = state.windows[windowId],
      !window.incognito, state.profileOrder.count > 1, let page = Self.page(windowId),
      let controller = SidebarDragController.existing(page), controller.profileBounds != nil,
      ids.allSatisfy({ state.tabs[$0]?.profileId == window.profileId && Splits.splitOf(state, $0) == nil }),
      let origin = NativeDragCarry.origin(windowId) else { return }
    let selected = Set(state.selection[windowId]?.ids ?? [])
    guard selected.isDisjoint(with: ids) || selected == Set(ids) else { return }
    source = controller
    profileOrigin = origin
    profileSnapshot = state.profileDragSnapshot(ids)
    targetId = window.profileId
    inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
      let consumed = MainActor.assumeIsolated { self?.profileInput(event) == true }
      return consumed ? nil : event
    }
  }

  private func profileInput(_ event: NSEvent) -> Bool {
    guard let origin = profileOrigin, let window = origin.window,
      event.windowNumber == 0 || event.windowNumber == window.windowNumber,
      let state = WorkspaceWrites.store?.state else { return false }
    let shortcut = NativeDragCarry.shortcut(event)
    let hints = ShortcutsAdapter.hints
    if let command = ["nextProfile", "previousProfile"].first(where: { hints[JSKey($0)] == shortcut }) {
      return event.type == .keyUp || profileCommand(windowId: origin.windowId, command: command, arg: "")
    }
    if let id = state.profileOrder.first(where: { hints[JSKey("switchProfile:\($0)")] == shortcut }) {
      return event.type == .keyUp || profileCommand(windowId: origin.windowId, command: "switchProfile", arg: id)
    }
    return false
  }

  func profileCommand(windowId: String, command: String, arg: String) -> Bool {
    guard escaping, ["nextProfile", "previousProfile", "switchProfile"].contains(command) else { return false }
    guard let origin = profileOrigin else { return SidebarDragHub.controller(windowId: windowId)?.active == true }
    guard origin.windowId == windowId else { return false }
    guard let state = WorkspaceWrites.store?.state, let current = targetId,
      let index = state.profileOrder.firstIndex(of: current) else { return true }
    if command == "switchProfile" {
      turn(to: arg)
    } else {
      let next = index + (command == "nextProfile" ? 1 : -1)
      if state.profileOrder.indices.contains(next) { turn(to: state.profileOrder[next]) }
    }
    return true
  }

  private func cancelTimer() {
    timer?.cancel()
    timer = nil
    spring.cancel()
  }

  private func updateEdge() {
    guard let origin = profileOrigin, let state = WorkspaceWrites.store?.state, let current = targetId,
      let bounds = source?.profileBounds else { return cancelTimer() }
    let id = TabDragSession.current?.outside == false
      ? SidebarProfileSpring.target(at: pointer, in: bounds, order: state.profileOrder, current: current) : nil
    let now = ProcessInfo.processInfo.systemUptime
    let previous = spring.deadline
    if let id = spring.update(id, now: now) {
      turn(to: id)
      return
    }
    guard spring.deadline != previous || timer == nil else { return }
    timer?.cancel()
    timer = nil
    guard let deadline = spring.deadline, origin.ownership == NativeStoreHandle.ownershipGeneration else { return }
    let item = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        self?.timer = nil
        self?.updateEdge()
      }
    }
    timer = item
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - now), execute: item)
  }

  private func turn(to id: String) {
    guard let origin = profileOrigin, let source, source.active, id != targetId,
      let store = WorkspaceWrites.store, store.state.windows[origin.windowId]?.profileId == targetId,
      let session = TabDragSession.current, session.sourceWindow == origin.windowId,
      session.tabIds.allSatisfy({ store.state.tabs[$0]?.profileId == origin.profileId && Splits.splitOf(store.state, $0) == nil }),
      store.state.profiles[id] != nil else { return }
    cancelTimer()
    _ = destination?.finishExternal(commit: false)
    destination = nil
    source.prepareForProfileSwitch()
    guard NativeDragCarry.activate(.profile(id), from: origin, animated: true),
      let page = NativeSidebar.hosts[origin.windowId]?.view.profileDragPage(id),
      store.state.windows[origin.windowId]?.profileId == id else {
      _ = SidebarDragHub.cancel(windowId: origin.windowId)
      return
    }
    targetId = id
    if id == origin.profileId {
      source.resumeAtHome()
    } else {
      let controller = SidebarDragController.of(page)
      destination = controller
      controller.beginExternal(count: session.tabIds.count, at: pointer, profileDrag: true)
    }
    if store.state.settings.bool("tabReorderHaptics") { haptic() }
    updateEdge()
  }

  private func finishPaging(commit: Bool, done: @escaping @MainActor (Bool) -> Void) -> Bool {
    cancelTimer()
    if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
    inputMonitor = nil
    defer {
      source = nil
      destination = nil
      profileOrigin = nil
      profileSnapshot = nil
      targetId = nil
    }
    guard let origin = profileOrigin, let targetId, targetId != origin.profileId else { return false }
    let session = TabDragSession.current
    let inside = session?.outside == false && session?.aim == nil
    let drop = destination?.finishProfileDrop(commit: commit && inside)
    drag.end(windowId: origin.windowId, commit: false) { _ in done(true) }
    guard let drop, let session, let profileSnapshot, origin.ownership == NativeStoreHandle.ownershipGeneration,
      WorkspaceWrites.store?.state.windows[origin.windowId]?.profileId == targetId else {
      NativeDragCarry.restore(origin)
      return true
    }
    NativeWorkspaceCommands.dropTabsToProfile(windowId: origin.windowId, ids: session.tabIds, snapshot: profileSnapshot, drop: drop,
      source: origin.profileId, target: targetId) { moved in
      if !moved { NativeDragCarry.restore(origin) }
    }
    return true
  }

  private func send(_ name: String, _ args: [Any]) { drag.send(name, args) }

  func dragBegan(windowId: String, tabId: String?, tabIds: [String]) {
    startPaging(windowId, ids: tabIds)
    drag.begin(windowId: windowId, tabId: tabId, tabIds: tabIds) { [weak self] in
      if SidebarDragHub.cancel(windowId: windowId) { return true }
      self?.escapeCapture(false)
      return false
    }
  }

  func dragPicture(windowId: String, size: CGSize, grab: CGPoint) {
    drag.picture(windowId: windowId, chip: { [weak self] in
      guard let self else { return .zero }
      return NSRect(x: self.pointer.x - grab.x, y: self.pointer.y - grab.y, width: size.width, height: size.height)
    }, grab: grab)
  }

  func dragMoved(windowId: String, x: CGFloat, y: CGFloat) {
    pointer = CGPoint(x: x, y: y)
    drag.move(windowId: windowId, at: pointer)
    destination?.moveExternal(pointer)
    if profileOrigin != nil { updateEdge() }
  }

  func dragEnded(windowId: String, commit: Bool, done: @escaping @MainActor (Bool) -> Void) {
    guard !finishPaging(commit: commit, done: done) else { return }
    drag.end(windowId: windowId, commit: commit, done: done)
  }

  func drop(windowId: String, ids: [String], drop: JSONValue, sequence: [String]?) {
    guard let store = WorkspaceWrites.store else { return }
    guard (try? store.dispatch(Command("dropTabs", [JSONValue(ids), drop]), origin: .native)) != nil else { return }
    FrameUpdates.flush()
    if let sequence, sequence.contains(where: { $0.hasPrefix(SidebarLive.prefix) }), let live = SidebarLiveFeed.shared.live {
      NativeSidebarLive.arrange(live.placements(sequence, browser: store.state, windowId: windowId))
    }
  }

  private(set) var escaping = false

  func escapeCapture(_ on: Bool) {
    escaping = on
    send("sidebar.drag.escape", [on])
  }

  func haptic() { ShellHaptics.tick() }

  func closeFolderPanel(windowId: String) {
    if NativeTileFolders.owned {
      DispatchQueue.main.async { MainActor.assumeIsolated { _ = NativeTileFolders.close() } }
    } else {
      NSLog("[sidebar] closePanel refused: native store unavailable")
    }
  }

  func changed(windowId: String) {
    if SidebarDragHub.probing { Self.refreshSoon(windowId) }
  }

  nonisolated(unsafe) private static let lock = NSLock()
  nonisolated(unsafe) private static var snapshots: [String: String] = [:]

  nonisolated static func cached(_ windowId: String) -> String {
    lock.withLock { snapshots[windowId] ?? "null" }
  }

  static func page(_ windowId: String) -> SidebarView? {
    NativeSidebar.hosts[windowId]?.view.current
  }

  static func startProbe(_ windowId: String) -> String {
    SidebarDragHub.probing = true
    return refresh(windowId)
  }

  private static var pendingRefresh: Set<String> = []

  static func refreshSoon(_ windowId: String) {
    if let page = page(windowId), SidebarDragController.existing(page)?.active == true {
      refresh(windowId)
      return
    }
    guard pendingRefresh.insert(windowId).inserted else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) {
      MainActor.assumeIsolated {
        pendingRefresh.remove(windowId)
        refresh(windowId)
      }
    }
  }

  @discardableResult
  static func refresh(_ windowId: String) -> String {
    guard let page = page(windowId) else { return "null" }
    let controller = SidebarDragController.of(page)
    var probe = controller.probe()
    probe["folderPanel"] = controller.foreignFolder
    probe["escaping"] = shared.escaping
    probe["lastDrop"] = NativeTabDrag.shared.lastDrop
    #if DEBUG
    probe["windowTicks"] = NativeTabDrag.shared.windowTicks
    probe["transferStartedAt"] = NativeTabDrag.shared.transferStartedAt
    #endif
    let json = (try? JSONSerialization.data(withJSONObject: probe)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    lock.withLock { snapshots[windowId] = json }
    return json
  }

  static func external(windowId: String, phase: String, at: CGPoint, count: Int) -> String? {
    guard let page = page(windowId) else { return nil }
    let controller = SidebarDragController.of(page)
    defer { if SidebarDragHub.probing { refresh(windowId) } }
    switch phase {
    case "enter":
      controller.beginExternal(count: count, at: at)
    case "move":
      controller.moveExternal(at)
    case "leave":
      _ = controller.finishExternal(commit: false)
    case "drop":
      controller.moveExternal(at)
      guard let placement = controller.finishExternal(commit: true) else { return nil }
      return placement.dragText
    default:
      break
    }
    return nil
  }

}

#if SOLARA_PROBES
@MainActor
public enum SidebarDragRead {
  public static func snapshot(windowId: String) -> [String: Any]? {
    guard let page = NativeSidebarDrag.page(windowId), let controller = SidebarDragController.existing(page) else { return nil }
    var result = controller.probe()
    result["folderPanel"] = controller.foreignFolder
    result["escaping"] = NativeSidebarDrag.shared.escaping
    result["lastDrop"] = NativeTabDrag.shared.lastDrop
    return result
  }
}
#endif
