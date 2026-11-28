import Foundation
import SolaraLive
import SolaraModel
import SolaraStore
import Testing
@testable import SolaraUI

struct MeetingAlertPresentationTests {
  private let now = 100_000.0

  private func event(url: String = "", notes: String = "") -> CalendarEvent {
    CalendarEvent(id: "event", occurrence: "event@100000", calendarId: "work", title: "Standup",
      start: now, end: now + 60_000, notes: notes, url: url)
  }

  @Test func followsTheFocusedBrowserAndExpires() throws {
    let store = Store(state: BrowserState())
    let first = try #require(try store.dispatch(Command("createWindow", [[:]])).result?.string)
    let second = try #require(try store.dispatch(Command("createWindow", [[:]])).result?.string)
    let meeting = event()
    try store.dispatch(Command("setFocusedWindow", [.string(first)]))
    #expect(MeetingAlertPresentation.select(meeting, in: store.state, closing: [], now: now)?.windowId == first)
    try store.dispatch(Command("setFocusedWindow", [.string(second)]))
    #expect(MeetingAlertPresentation.select(meeting, in: store.state, closing: [], now: now)?.windowId == second)
    #expect(MeetingAlertPresentation.select(meeting, in: store.state, closing: [second], now: now) == nil)
    #expect(MeetingAlertPresentation.select(meeting, in: store.state, closing: [], now: meeting.end) == nil)
    var longMeeting = meeting
    longMeeting.end = now + 3_600_000
    #expect(MeetingAlertPresentation.select(longMeeting, in: store.state, closing: [], now: now + 300_000) == nil)
    let privateWindow = try #require(try store.dispatch(Command("createWindow", [["incognito": true]])).result?.string)
    try store.dispatch(Command("setFocusedWindow", [.string(privateWindow)]))
    #expect(MeetingAlertPresentation.select(meeting, in: store.state, closing: [], now: now) == nil)
  }

  @Test func placesTheFrameBesideTheCalendarOrInTheWindowCorner() {
    #expect(MeetingAlertPresentation.origin(windowWidth: 1000, anchor: nil) == CGPoint(x: 686, y: 52))
    #expect(MeetingAlertPresentation.origin(windowWidth: 300, anchor: nil) == CGPoint(x: 8, y: 52))
    let row = CGRect(x: 16, y: 80, width: 172, height: 24)
    #expect(MeetingAlertPresentation.origin(windowWidth: 1000, anchor: row) == CGPoint(x: 196, y: 76))
  }

  @Test func resolvesJoinOpenAllCalendarAndIgnore() throws {
    let store = Store(state: BrowserState())
    let window = try #require(try store.dispatch(Command("createWindow", [[:]])).result?.string)
    let calendar = try #require(try store.dispatch(Command("newTab", [.string(window),
      ["url": "https://calendar.google.com/calendar/u/0/r", "pinned": true]])).result?.string)
    let meeting = event(url: "https://zoom.us/j/123", notes: "https://example.com/notes")
    let join = try #require(MeetingAlertPresentation.select(meeting, in: store.state, closing: [], now: now))
    #expect(join.action(.join(meeting.occurrence, all: false)) == .join(openAll: false))
    #expect(join.action(.join(meeting.occurrence, all: true)) == .join(openAll: true))
    #expect(join.action(.join("old", all: false)) == nil)
    #expect(join.action(.view) == nil)
    #expect(join.action(.dismiss) == .dismiss)
    let direct = try #require(MeetingAlertPresentation.select(event(url: meeting.url), in: store.state, closing: [], now: now))
    #expect(direct.action(.join(meeting.occurrence, all: true)) == nil)
    let view = try #require(MeetingAlertPresentation.select(event(), in: store.state, closing: [], now: now))
    #expect(view.action(.view) == .view(calendar))
    #expect(view.action(.join(meeting.occurrence, all: false)) == nil)
    try store.dispatch(Command("togglePin", [.string(calendar)]))
    #expect(MeetingAlertPresentation.select(event(), in: store.state, closing: [], now: now)?.action(.view) == nil)
  }
}
