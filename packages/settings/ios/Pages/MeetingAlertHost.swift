import AppKit
import SolaraLive
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
enum MeetingAlertHost {
  private static var snapshot: LiveSnapshot?
  private static var frame: MeetingAlertFrameView?
  private static var selection: MeetingAlertPresentation?
  private static var tick: Task<Void, Never>?
  private static var processing = false
  #if DEBUG
  private static var fixture: CalendarEvent?
  #endif

  static var calendar: CalendarData { snapshot?.calendar ?? CalendarData() }
  static var hasPresentedAlert: Bool { frame != nil }

  static func receive(_ next: LiveSnapshot) {
    guard snapshot.map({ next.revision > $0.revision }) ?? true else { return }
    snapshot = next
    refresh()
  }

  static func layoutChanged(_ windowId: String) {
    if let frame, let selection, selection.windowId == windowId, frame.superview != nil {
      place(frame, selection)
    } else if WorkspaceWrites.store?.state.ui.focusedWindowId == windowId, frame == nil, event(in: snapshot) != nil {
      refresh()
    }
  }

  static func windowEnded(_ windowId: String, in overlay: NSView) {
    guard selection?.windowId == windowId, frame?.superview === overlay else { return }
    hide()
  }

  static func refresh() {
    let now = SystemLiveClock().now()
    guard !processing, let store = WorkspaceWrites.store,
      let presentation = select(in: store, using: snapshot, now: now),
      let overlay = NativeWindowShell.overlay(presentation.windowId) ?? ShellDrag.window(presentation.windowId)?.contentView,
      let window = overlay.window, !window.isMiniaturized, let profileId = store.state.windows[presentation.windowId]?.profileId else {
      hide()
      return
    }

    if selection?.windowId != presentation.windowId || selection?.event.occurrence != presentation.event.occurrence || frame?.superview !== overlay {
      hide()
    }
    let view = frame ?? MeetingAlertFrameView(frame: .zero)
    if frame == nil {
      frame = view
      overlay.addSubview(view, positioned: .above, relativeTo: nil)
      let occurrence = presentation.event.occurrence
      let windowId = presentation.windowId
      view.onEvent = { [weak view, weak store] intent in
        guard let view, frame === view, let store else { return }
        act(intent, occurrence: occurrence, windowId: windowId, store: store)
      }
      view.onHeight = { [weak view] _ in
        if let view, frame === view, let selection { place(view, selection) }
      }
    }
    selection = presentation
    let dark = NativeLayoutAppearance(state: store.state, profileId: profileId, incognito: false).dark
    place(view, presentation)
    view.apply(presentation.card(calendar: calendar, dark: dark, now: now))
    if tick == nil {
      let updateAt = now < presentation.event.start ? min(presentation.event.start, Meetings.alertEnd(presentation.event)) : Meetings.alertEnd(presentation.event)
      let delay = max(1, min(15_000, updateAt - now))
      tick = Task {
        try? await Task.sleep(for: .milliseconds(delay))
        guard !Task.isCancelled else { return }
        tick = nil
        refresh()
      }
    }
  }

  private static func place(_ view: MeetingAlertFrameView, _ presentation: MeetingAlertPresentation) {
    guard let overlay = view.superview else { return }
    var anchor: CGRect?
    if presentation.sidebarOpen, let tabId = presentation.calendarTabId,
      let row = NativeSidebar.rowFrame(windowId: presentation.windowId, key: tabId),
      let x = row["x"], let y = row["y"], let width = row["width"], let height = row["height"] {
      anchor = CGRect(x: x, y: y, width: width, height: height)
    }
    let origin = MeetingAlertPresentation.origin(windowWidth: overlay.bounds.width, anchor: anchor)
    let y = overlay.isFlipped ? origin.y : overlay.bounds.height - origin.y - view.height
    let next = CGRect(x: origin.x, y: y, width: MeetingAlertFrameMetrics.width, height: view.height)
    if view.frame != next { view.frame = next }
  }

  private static func event(in snapshot: LiveSnapshot?) -> CalendarEvent? {
    #if DEBUG
    if let fixture { return fixture }
    #endif
    return snapshot?.meetingAlert
  }

  private static func select(in store: Store, using snapshot: LiveSnapshot?, now: Double) -> MeetingAlertPresentation? {
    MeetingAlertPresentation.select(event(in: snapshot), in: store.state, closing: store.memory.closingWindows, now: now)
  }

  private static func act(_ intent: LiveCardEvent, occurrence: String, windowId: String, store: Store) {
    guard !processing, WorkspaceWrites.store === store,
      let current = select(in: store, using: snapshot, now: SystemLiveClock().now()),
      current.windowId == windowId, current.event.occurrence == occurrence,
      let action = current.action(intent) else { return }
    if case .view(let tabId) = action {
      guard (try? store.dispatch(Command("activate", [.string(tabId)]))) != nil else { return }
    }
    processing = true
    hide()
    Task {
      let live = NativeLiveEngine.shared
      defer {
        processing = false
        refresh()
      }
      if case .join(let openAll) = action {
        let joined = await live.joinMeeting(current.event, windowId: windowId, openAll: openAll) { store, latest in
          let candidate = select(in: store, using: latest, now: SystemLiveClock().now())
          return candidate?.windowId == windowId && candidate?.event.occurrence == occurrence
        }
        guard joined else { return }
      }
      #if DEBUG
      if fixture?.occurrence == occurrence { fixture = nil }
      #endif
      _ = try? await live.perform(.dismissAlert(.object(["occurrence": .string(occurrence)])))
      receive(await live.engine.snapshot)
    }
  }

  private static func hide() {
    tick?.cancel()
    tick = nil
    frame?.removeFromSuperview()
    frame = nil
    selection = nil
  }

  #if DEBUG
  static func showFixture(_ id: String) -> Bool {
    guard !processing, calendar.access == .fixture, var event = calendar.events.first(where: { $0.id == id }) else { return false }
    let now = SystemLiveClock().now()
    if now >= Meetings.alertEnd(event) {
      event.end = now + (event.end - event.start)
      event.start = now
    }
    fixture = event
    refresh()
    if hasPresentedAlert { return true }
    fixture = nil
    refresh()
    return false
  }
  #endif
}
