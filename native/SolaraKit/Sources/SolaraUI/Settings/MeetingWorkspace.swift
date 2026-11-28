import Foundation
import SolaraLive
import SolaraModel
import SolaraStore

public enum MeetingWorkspace {
  public struct TabChange: Sendable {
    public let tabId: String
    public let url: String
    public let call: Bool
    public let inheritsOpener: Bool
    public let calendarPin: Bool
  }

  public static func changes(from before: BrowserState, to after: BrowserState, tabIds: [String]) -> [TabChange] {
    tabIds.sorted().compactMap { id in
      guard let tab = after.tabs[id], after.windows[tab.windowId] != nil else { return nil }
      let old = before.tabs[id]
      guard old?.url != tab.url || old?.pinned != tab.pinned else { return nil }
      let call = !tab.pinned && after.settings.bool("autoGroupMeetingTabs")
        && Meetings.isMeetingUrl(tab.url) && !Meetings.isMeetingUrl(old?.url ?? "")
      let inheritsOpener = old == nil && !tab.pinned && tab.openerId != nil
      let calendarPin = tab.pinned && old?.pinned != true && Meetings.isCalendarUrl(tab.url)
      guard call || inheritsOpener || calendarPin else { return nil }
      return TabChange(tabId: id, url: tab.url, call: call, inheritsOpener: inheritsOpener, calendarPin: calendarPin)
    }
  }

  public static func groupCall(_ id: String, in store: Store, known: [MeetingGroup], events: [CalendarEvent], now: Double) throws -> MeetingGroup? {
    var group: MeetingGroup?
    try store.transact { session in
      group = groupCall(id, in: session, known: known, events: events, now: now)
    }
    return group
  }

  private static func groupCall(_ id: String, in session: Session, known: [MeetingGroup], events: [CalendarEvent], now: Double) -> MeetingGroup? {
    let state = session.state
    guard let tab = state.tabs[id], !tab.pinned, state.windows[tab.windowId] != nil,
      Meetings.isMeetingUrl(tab.url), Groups.innermostGroupOf(state.groups, id) == nil else { return nil }
    let match = Meetings.eventForCall(events, url: tab.url, now: now)
    let candidates = known.filter { state.groups[$0.groupId]?.profileId == tab.profileId }
    let browser = snapshot(state, groups: candidates)
    if let same = MeetingGroups.sameMeeting(candidates, browser: browser, windowId: tab.windowId, callUrl: tab.url, occurrence: match?.occurrence) {
      session.addTabsToGroup(same.groupId, [id])
      return nil
    }
    let title = match.flatMap { $0.title.isEmpty ? nil : $0.title } ?? MeetingGroups.fallbackTitle
    let groupId = session.createGroup([id], name: title, icon: nil, color: nil)
    guard !groupId.isEmpty else { return nil }
    return MeetingGroups.newGroup(groupId: groupId, callTabId: id, event: match)
  }

  public static func inheritOpener(_ id: String, in store: Store, known: [MeetingGroup]) throws {
    try store.transact { session in
      inheritOpener(id, in: session, known: known)
    }
  }

  private static func inheritOpener(_ id: String, in session: Session, known: [MeetingGroup]) {
    let state = session.state
    guard let tab = state.tabs[id], !tab.pinned, state.windows[tab.windowId] != nil,
      let opener = tab.openerId, Groups.innermostGroupOf(state.groups, id) == nil,
      let group = Groups.innermostGroupOf(state.groups, opener), canManage(group, in: state),
      group.windowId == tab.windowId, group.profileId == tab.profileId,
      known.contains(where: { $0.groupId == group.id && $0.endedAt == nil }) else { return }
    session.addTabsToGroup(group.id, [id])
  }

  public struct Join {
    public let tabId: String
    public let group: MeetingGroup?
  }

  public static func join(_ event: CalendarEvent, windowId: String?, openAll: Bool, in store: Store, known: [MeetingGroup], now: Double) throws -> Join? {
    guard let link = Meetings.joinLink(event) else { return nil }
    var joined: Join?
    try store.transact { session in
      let state = session.state
      let target = windowId ?? ([state.ui.focusedWindowId].compactMap { $0 } + state.windowOrder)
        .first { id in state.windows[id]?.incognito == false }
      guard let target, state.windows[target] != nil else { return }
      var options = NewTabOptions()
      options.url = link.url
      let id = session.newTab(target, options)
      guard !id.isEmpty else { return }
      let group = state.settings.bool("autoGroupMeetingTabs")
        ? groupCall(id, in: session, known: known, events: [event], now: now) : nil
      if openAll {
        let activeGroups = group.map { known + [$0] } ?? known
        options.background = true
        options.openerId = id
        for url in Meetings.relatedLinks(event) {
          options.url = url
          let child = session.newTab(target, options)
          inheritOpener(child, in: session, known: activeGroups)
        }
      }
      session.activate(id)
      joined = Join(tabId: id, group: group)
    }
    return joined
  }

  private static func canManage(_ group: TabGroup, in state: BrowserState) -> Bool {
    !group.pinned && Groups.rootOf(state.groups, group.id)?.pinned != true
  }

  static func snapshot(_ state: BrowserState, groups: [MeetingGroup], owner: UUID? = nil) -> MeetingBrowserSnapshot {
    var projection = MeetingBrowserSnapshot(groups: [:], tabs: [:], activeTabByWindow: [:], owner: owner)
    for meeting in groups {
      guard let group = state.groups[meeting.groupId], canManage(group, in: state), state.windows[group.windowId] != nil else { continue }
      projection.groups[group.id] = .init(id: group.id, windowId: group.windowId, tabIds: group.tabIds)
      projection.activeTabByWindow[group.windowId] = state.activeTabId(group.windowId)
      for id in group.tabIds + [meeting.callTabId] {
        guard let tab = state.tabs[id] else { continue }
        projection.tabs[id] = .init(id: id, url: tab.url, lastActiveAt: tab.lastActiveAt, playingAudio: state.live[id]?.playingAudio == true)
      }
    }
    return projection
  }
}

@MainActor
public final class MeetingWorkspaceHost: LiveMeetingHost {
  private let currentStore: () -> Store?
  private weak var boundStore: Store?
  private var owner = UUID()

  public init(store: @escaping () -> Store?) {
    currentStore = store
  }

  public func bind(_ store: Store?) {
    boundStore = store
    owner = UUID()
  }

  public func meetingSnapshot(for groups: [String: MeetingGroup]) async -> MeetingBrowserSnapshot? {
    guard let store = boundStore, currentStore() === store else { return nil }
    return MeetingWorkspace.snapshot(store.state, groups: Array(groups.values), owner: owner)
  }

  public func closeMeetingGroup(_ meeting: MeetingGroup, observed: MeetingBrowserSnapshot, now: Double) async -> Bool {
    guard observed.owner == owner, let store = boundStore, currentStore() === store else { return false }
    let id = meeting.groupId
    do {
      return try store.sequence {
        let state = store.state
        guard state.groups[id] != nil else { return true }
        let groups = [id: meeting]
        let current = MeetingWorkspace.snapshot(state, groups: [meeting], owner: owner)
        guard current.groups[id] == observed.groups[id],
          MeetingGroups.tick(groups, browser: current, now: now).close.contains(id) else { return false }
        try store.dispatch(Command("closeGroup", [.string(id)]))
        return store.state.groups[id] == nil
      }
    } catch {
      return false
    }
  }
}
