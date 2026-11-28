import Foundation
import SolaraLive
import SolaraModel
import SolaraStore

public struct MeetingAlertPresentation {
  public enum Action: Equatable {
    case dismiss
    case join(openAll: Bool)
    case view(String)
  }

  public let event: CalendarEvent
  public let windowId: String
  public let calendarTabId: String?
  public let sidebarOpen: Bool
  private let link: JoinLink?
  private let relatedCount: Int

  public static func select(_ event: CalendarEvent?, in state: BrowserState, closing: Set<String>, now: Double) -> Self? {
    guard let event, now < Meetings.alertEnd(event),
      let id = state.ui.focusedWindowId, !closing.contains(id),
      let window = state.windows[id], !window.incognito, window.kind == nil || window.kind == "browser" else { return nil }
    let calendarTabId = state.viewTabIds(id).first { id in
      guard let tab = state.tabs[id], tab.pinned else { return false }
      return Meetings.isCalendarUrl(tab.pinnedUrl ?? tab.url)
    }
    return Self(event: event, windowId: id, calendarTabId: calendarTabId, sidebarOpen: window.sidebarOpen,
      link: Meetings.joinLink(event), relatedCount: Meetings.relatedLinks(event).count)
  }

  public func action(_ intent: LiveCardEvent) -> Action? {
    switch intent {
    case .dismiss: return .dismiss
    case .join(let id, let all) where id == event.occurrence && link != nil && (!all || relatedCount > 0):
      return .join(openAll: all)
    case .view where link == nil: return calendarTabId.map(Action.view)
    default: return nil
    }
  }

  public func card(calendar: CalendarData, dark: Bool, now: Double) -> LiveCardModel.State {
    let attendees = Meetings.attendeesLabel(event.attendees)
    let running = event.start <= now
    let openAll = link != nil && relatedCount > 0
      ? "Opens \(relatedCount) \(relatedCount == 1 ? "link" : "links") from the invitation, then joins" : nil
    return LiveCardModel.State(card: "meetingAlert", dark: dark, nowColor: dark ? "#E5534B" : "#D1242F",
      alert: LiveCardEvent_Row(id: event.occurrence, title: event.title.isEmpty ? "Untitled event" : event.title,
        color: event.color, time: Meetings.timeRange(start: event.start, end: event.end),
        when: running ? "Now" : Meetings.relativeTime(event.start, now: now), running: running,
        joinTitle: link.map { Meetings.joinTitle($0.provider) },
        people: event.attendees.filter { !$0.me }.map { $0.name.isEmpty ? $0.email : $0.name }),
      calendarName: calendar.calendars.first { $0.id == event.calendarId }?.title,
      who: attendees.isEmpty ? Meetings.guestsLabel(event.attendees) : attendees,
      viewEvent: link == nil && calendarTabId != nil, openAll: openAll)
  }

  public static func origin(windowWidth: CGFloat, anchor: CGRect?) -> CGPoint {
    if let anchor { return CGPoint(x: anchor.maxX + 8, y: max(8, anchor.minY - 4)) }
    return CGPoint(x: max(8, windowWidth - MeetingAlertFrameMetrics.width - 14), y: 52)
  }
}
