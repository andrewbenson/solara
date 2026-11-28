import Foundation
import SolaraLive
import SolaraModel
import SolaraStore
import Testing
@testable import SolaraUI

@MainActor
@Suite struct MeetingWorkspaceTests {
  private let url = "https://meet.google.com/abc-defg-hij"
  private let now = 1_000.0

  private func fixture() throws -> (Store, String) {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)), memory: StoreMemory(ids: IdSource(launch: "meeting")), checksInvariants: true, clock: { 1_000 })
    let window = try #require(try store.dispatch(Command("createWindow", [[:]])).result?.string)
    return (store, window)
  }

  private func tab(_ url: String, in store: Store, window: String, opener: String? = nil) throws -> String {
    var options: JSONObject = ["url": .string(url), "background": true]
    if let opener { options["openerId"] = .string(opener) }
    return try #require(try store.dispatch(Command("newTab", [.string(window), .object(options)])).result?.string)
  }

  private func event(_ occurrence: String, start: Double, url: String? = nil, notes: String = "") -> CalendarEvent {
    CalendarEvent(id: "event", occurrence: occurrence, calendarId: "work", title: "Standup", start: start, end: start + 600,
      notes: notes, url: url ?? self.url)
  }

  @Test func matchesNearestOccurrenceAndReusesGroupsByOccurrenceOrCall() throws {
    let (store, window) = try fixture()
    let first = try tab(url, in: store, window: window)
    let nearest = event("event@900", start: 900)
    let created = try #require(try MeetingWorkspace.groupCall(first, in: store, known: [], events: [
      event("event@0", start: 0), nearest, event("event@2000", start: 2000),
    ], now: now))
    #expect(created.occurrence == nearest.occurrence)
    #expect(store.state.groups[created.groupId]?.name == "Standup")

    let otherURL = "https://zoom.us/j/456"
    let sameOccurrence = try tab(otherURL, in: store, window: window)
    let reusedOccurrence = try MeetingWorkspace.groupCall(sameOccurrence, in: store, known: [created],
      events: [event(nearest.occurrence, start: 900, url: otherURL)], now: now)
    #expect(reusedOccurrence == nil)
    let sameCall = try tab(url + "?source=calendar", in: store, window: window)
    let reusedCall = try MeetingWorkspace.groupCall(sameCall, in: store, known: [created], events: [], now: now)
    #expect(reusedCall == nil)
    #expect(Set(store.state.groups[created.groupId]?.tabIds ?? []) == [first, sameOccurrence, sameCall])
  }

  @Test func preservesManualGroupsAndPinnedTabsAndIgnoresPinnedMeetingGroups() throws {
    let (store, window) = try fixture()
    let manual = try tab(url, in: store, window: window)
    let manualGroup = try #require(try store.dispatch(Command("createGroup", [JSONValue([manual])])).result?.string)
    #expect(try MeetingWorkspace.groupCall(manual, in: store, known: [], events: [], now: now) == nil)
    #expect(store.state.groups[manualGroup]?.tabIds == [manual])

    let pinned = try tab(url, in: store, window: window)
    try store.dispatch(Command("togglePin", [.string(pinned)]))
    #expect(try MeetingWorkspace.groupCall(pinned, in: store, known: [], events: [], now: now) == nil)

    let tracked = MeetingGroups.newGroup(groupId: manualGroup, callTabId: manual, event: nil)
    try store.dispatch(Command("updateGroup", [.string(manualGroup), ["pinned": true]]))
    #expect(store.state.groups[manualGroup]?.pinned == true)
    let next = try tab(url, in: store, window: window)
    let newGroup = try #require(try MeetingWorkspace.groupCall(next, in: store, known: [tracked], events: [], now: now))
    #expect(newGroup.groupId != manualGroup)
  }

  @Test func joinOpensRelatedLinksInTheGroupAndOpenerInheritanceStopsWhenEnded() throws {
    let (store, window) = try fixture()
    let meeting = event("event@900", start: 900, notes: "https://docs.example.test/a, https://docs.example.test/a https://support.google.com/help")
    let joined = try #require(try MeetingWorkspace.join(meeting, windowId: window, openAll: true, in: store, known: [], now: now))
    let group = try #require(joined.group)
    let call = try #require(store.state.tabs[group.callTabId])
    #expect(store.state.activeTabId(window) == call.id)
    let related = try #require(store.state.groups[group.groupId]?.tabIds.compactMap { store.state.tabs[$0] }.first { $0.id != call.id })
    #expect(related.url == "https://docs.example.test/a")
    #expect(related.openerId == call.id)
    #expect(store.state.groups[group.groupId]?.tabIds.count == 2)

    let child = try tab("https://docs.example.test/b", in: store, window: window)
    try store.dispatch(Command("updateTab", [.string(child), ["openerId": .string(call.id)]]))
    try MeetingWorkspace.inheritOpener(child, in: store, known: [group])
    #expect(store.state.groups[group.groupId]?.tabIds.contains(child) == true)
    var ended = group
    ended.endedAt = now
    let late = try tab("https://docs.example.test/late", in: store, window: window)
    try store.dispatch(Command("updateTab", [.string(late), ["openerId": .string(call.id)]]))
    try MeetingWorkspace.inheritOpener(late, in: store, known: [ended])
    #expect(store.state.groups[group.groupId]?.tabIds.contains(late) == false)
  }

  @Test func calendarOfferOnlyFollowsANewPinAndGroupingCanBeDisabled() throws {
    let (store, window) = try fixture()
    let calendar = try tab("https://calendar.google.com/calendar/u/0/r", in: store, window: window)
    let beforePin = store.state
    try store.dispatch(Command("togglePin", [.string(calendar)]))
    let pinned = store.state
    #expect(MeetingWorkspace.changes(from: beforePin, to: pinned, tabIds: [calendar]).map(\.calendarPin) == [true])
    #expect(MeetingWorkspace.changes(from: pinned, to: pinned, tabIds: [calendar]).isEmpty)

    try store.dispatch(Command("updateSettings", [["autoGroupMeetingTabs": false]]))
    let beforeJoin = store.state
    let joined = try #require(try MeetingWorkspace.join(event("event@900", start: 900, notes: "https://docs.example.test/a"),
      windowId: window, openAll: true, in: store, known: [], now: now))
    #expect(joined.group == nil)
    #expect(store.state.activeTabId(window) == joined.tabId)
    #expect(!store.state.groups.values.contains { $0.name == "Standup" })
    #expect(store.state.tabs.values.contains { $0.openerId == joined.tabId && $0.url == "https://docs.example.test/a" })
    #expect(MeetingWorkspace.changes(from: beforeJoin, to: store.state, tabIds: [joined.tabId]).isEmpty)
  }

  @Test func closeRechecksActivityAndRejectsAReplacedWorkspaceOwner() async throws {
    let (store, window) = try fixture()
    let call = try tab(url, in: store, window: window)
    var meeting = try #require(try MeetingWorkspace.groupCall(call, in: store, known: [], events: [], now: now))
    meeting.endedAt = now
    let groups = [meeting.groupId: meeting]
    let host = MeetingWorkspaceHost(store: { store })
    host.bind(store)
    let observed = try #require(await host.meetingSnapshot(for: groups))
    let closeTime = now + MeetingGroups.cleanupIdleMs
    try store.dispatch(Command("activate", [.string(call)]))
    #expect(await !host.closeMeetingGroup(meeting, observed: observed, now: closeTime))
    let other = try tab("https://example.test", in: store, window: window)
    try store.dispatch(Command("activate", [.string(other)]))
    try store.transact { $0.update { $0.live[call] = PageLiveFacts(playingAudio: true) } }
    #expect(await !host.closeMeetingGroup(meeting, observed: observed, now: closeTime))
    try store.transact { $0.update { $0.live[call] = PageLiveFacts() } }
    host.bind(nil)
    host.bind(store)
    #expect(await !host.closeMeetingGroup(meeting, observed: observed, now: closeTime))
    let current = try #require(await host.meetingSnapshot(for: groups))
    #expect(await host.closeMeetingGroup(meeting, observed: current, now: closeTime))
    #expect(store.state.groups[meeting.groupId] == nil)
    #expect(store.state.tabs[other] != nil)
  }
}
