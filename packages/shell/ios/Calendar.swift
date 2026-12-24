import AppKit
import EventKit

public enum LiveCalendar {
  @MainActor private static var liveStore = EKEventStore()

  @concurrent public static func liveAuthorization() async -> String { status() }

  @MainActor public static func liveRequestAccess() async -> Bool {
    if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" { return false }
    return await withCheckedContinuation { continuation in
      liveStore.requestFullAccessToEvents { granted, _ in
        Task { @MainActor in
          if granted { liveStore = EKEventStore() }
          continuation.resume(returning: granted)
        }
      }
    }
  }

  @MainActor public static func liveCalendars() -> [[String: Any]] {
    guard status() == "fullAccess" else { return [] }
    return liveStore.calendars(for: .event).map { cal in
      [
        "id": cal.calendarIdentifier,
        "title": cal.title,
        "color": hex(cal.color),
        "account": cal.source?.title ?? "",
        "accountType": sourceType(cal.source?.sourceType),
        "owned": cal.allowsContentModifications && cal.type != .subscription && cal.type != .birthday,
      ]
    }
  }

  @MainActor public static func liveEvents(start: Double, end: Double, calendarIds: [String]) -> [[String: Any]] {
    guard status() == "fullAccess" else { return [] }
    let all = liveStore.calendars(for: .event)
    let calendars = calendarIds.isEmpty ? all : all.filter { calendarIds.contains($0.calendarIdentifier) }
    guard !calendars.isEmpty else { return [] }
    let predicate = liveStore.predicateForEvents(
      withStart: Date(timeIntervalSince1970: start / 1000),
      end: Date(timeIntervalSince1970: end / 1000),
      calendars: calendars
    )
    return liveStore.events(matching: predicate).map { event in
      var value = serialize(event)
      if event.organizer == nil { value["organizer"] = NSNull() }
      return value
    }
  }

  @MainActor public static func observeLiveChanges(_ changed: @escaping @Sendable () -> Void) -> NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { _ in changed() }
  }

  fileprivate static func status() -> String {
    switch EKEventStore.authorizationStatus(for: .event) {
    case .fullAccess: return "fullAccess"
    case .writeOnly: return "writeOnly"
    case .denied: return "denied"
    case .restricted: return "restricted"
    default: return "notDetermined"
    }
  }

  fileprivate static func serialize(_ event: EKEvent) -> [String: Any] {
    let me = event.attendees?.first(where: { $0.isCurrentUser })
    return [
      "id": event.calendarItemIdentifier,
      "occurrence": "\(event.calendarItemIdentifier)@\(Int(event.startDate.timeIntervalSince1970))",
      "calendarId": event.calendar?.calendarIdentifier ?? "",
      "color": hex(event.calendar?.color),
      "title": event.title ?? "",
      "start": event.startDate.timeIntervalSince1970 * 1000,
      "end": event.endDate.timeIntervalSince1970 * 1000,
      "allDay": event.isAllDay,
      "location": event.location ?? "",
      "notes": event.notes ?? "",
      "url": event.url?.absoluteString ?? "",
      "cancelled": event.status == .canceled,
      "declined": me?.participantStatus == .declined,
      "organizer": event.organizer.map(participant) as Any,
      "attendees": (event.attendees ?? []).filter { $0.participantType != .room && $0.participantType != .resource }.map(participant),
    ]
  }

  private static func participant(_ p: EKParticipant) -> [String: Any] {
    let email = p.url.absoluteString.hasPrefix("mailto:") ? String(p.url.absoluteString.dropFirst(7)) : ""
    let status: String
    switch p.participantStatus {
    case .accepted: status = "accepted"
    case .declined: status = "declined"
    case .tentative: status = "tentative"
    default: status = "pending"
    }
    return ["name": p.name ?? "", "email": email, "status": status, "me": p.isCurrentUser]
  }

  fileprivate static func sourceType(_ type: EKSourceType?) -> String {
    switch type {
    case .local: return "local"
    case .exchange: return "exchange"
    case .calDAV: return "calDAV"
    case .subscribed: return "subscribed"
    case .birthdays: return "birthdays"
    default: return "other"
    }
  }

  fileprivate static func hex(_ color: NSColor?) -> String {
    guard let c = color?.usingColorSpace(.sRGB) else { return "#8E8E93" }
    return String(format: "#%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
  }
}
