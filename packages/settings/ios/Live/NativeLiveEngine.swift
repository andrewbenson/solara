import AppKit
import SolaraShell
import Foundation
import SolaraLive
import SolaraModel
import SolaraStore
import SolaraUI

private struct NativeLiveDocuments: LiveDocumentStore {
  func read(_ name: String) -> String? { DocumentStore.read(name) }
  func readStatus(_ name: String) -> LiveDocumentRead {
    let result = DocumentStore.readResult(name)
    if let text = result["contents"] { return .contents(text) }
    if let failure = result["failure"] { return .failure(failure) }
    return .missing
  }
  func write(_ name: String, _ text: String) throws { try DocumentStore.write(name, text) }
}

final class NativeLiveQuitDocument: @unchecked Sendable {
  private let lock = NSLock()
  private var persistedText: String?

  init(text: String?) {
    persistedText = text
  }

  func setPersistedText(_ text: String) {
    lock.lock()
    persistedText = text
    lock.unlock()
  }

  func flushAtQuit() {
    guard !DocumentStore.safeMode else { return }
    lock.lock()
    let text = persistedText
    lock.unlock()
    if let text, DocumentStore.read("live.json") != text {
      try? DocumentStore.write("live.json", text)
    }
  }
}

private struct NativeLiveAuth: LiveAuthPresenter {
  @MainActor func authorize(url: String, redirectPrefix: String) async throws -> String {
    let presenter = LiveBrowserAuth(store: { WorkspaceWrites.store }, focus: ShellDrag.focus)
    return try await presenter.authorize(url: url, redirectPrefix: redirectPrefix)
  }
}

final class NativeLiveEngine: @unchecked Sendable {
  static let shared = NativeLiveEngine()

  let engine: LiveEngine
  @MainActor private lazy var meetingHost = MeetingWorkspaceHost(store: { WorkspaceWrites.store })
  @MainActor private var meetingWork: Task<Bool, Never>?
  @MainActor private var workspaceGeneration = 0
  private let calendarProvider: NativeLiveCalendar
  @MainActor private var calendarObserver: NSObjectProtocol?
  @MainActor private var workspaceListener: Int?
  @MainActor private var storeListener: Int?
  @MainActor private weak var store: Store?
  @MainActor private var workspace: (rev: Int, state: BrowserState)?
  @MainActor private var folderIds: Set<String>?
  @MainActor private var appObservers: [NSObjectProtocol] = []

  private init() {
    let result = DocumentStore.readResult("live.json")
    let quitDocument = NativeLiveQuitDocument(text: result["contents"])
    #if DEBUG
    let mockBase = ProcessInfo.processInfo.environment["SOLARA_LIVE_MOCK"]
    let fixture = ProcessInfo.processInfo.environment["SOLARA_CALENDAR_FIXTURE"] == "1"
    let separate = ProcessInfo.processInfo.environment["SOLARA_SLOW_TIMERS"] == "separate"
    #else
    let mockBase: String? = nil
    let fixture = false
    let separate = false
    #endif
    let isolated = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"] != nil
    calendarProvider = NativeLiveCalendar(fixture: fixture, launchedAt: SystemLiveClock().now())
    engine = LiveEngine(effects: LiveEffects(
      http: NativeLiveHTTP(followsRedirects: !isolated), secrets: NativeLiveSecrets(), clock: SystemLiveClock(), calendar: calendarProvider,
      auth: NativeLiveAuth(), notifier: NativeLiveNotifier(), documents: NativeLiveDocuments(),
      environment: LiveEnvironment(mockBase: mockBase, calendarFixture: fixture, isolatedDataDirectory: isolated, separateSlowTimers: separate, safeMode: DocumentStore.safeMode),
      closeFolderTabs: { id in
        try await MainActor.run {
          guard let store = WorkspaceWrites.store else {
            throw LiveError(.other, "Live Folders are paused because this session saves nothing")
          }
          try LiveWorkspace.closeFolderTabs(id, in: store)
        }
      }))
    DocumentStore.registerBeforeQuitFlush { quitDocument.flushAtQuit() }
    Task {
      await engine.setPersistedTextSink { quitDocument.setPersistedText($0) }
      for await snapshot in await engine.changes() {
        await self.receive(snapshot)
      }
    }
  }

  func perform(_ command: LiveCommand) async throws -> LiveCommandResult {
    let before = DocumentStore.safeMode ? try await engine.persistedDocumentJSON() : nil
    let result = try await engine.perform(command)
    let dirty = await engine.documentDirty
    if let before, before != (try await engine.persistedDocumentJSON()) || dirty {
      let saved = try await engine.persistedDocumentJSON()
      try await engine.flush()
      guard DocumentStore.flush() else { throw LiveError(.other, "Cannot save Live and calendar changes to disk") }
      await engine.acknowledgeDocumentSave(saved)
    }
    return result
  }

  @MainActor func start() {
    guard workspaceListener == nil, !DocumentStore.safeMode, !NativeStoreHandle.frozen else { return }
    workspaceListener = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.bindWorkspace() }
    calendarObserver = calendarProvider.observeChanges { [engine] in Task { await engine.calendarChanged() } }
    let center = NotificationCenter.default
    appObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
      guard let window = note.object as? NSWindow else { return }
      MainActor.assumeIsolated {
        guard let self, ShellDrag.windowId(of: window) != nil,
          !NativeStoreHandle.frozen else { return }
        Task { await self.engine.windowFocused() }
      }
    })
    appObservers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
      guard let self else { return }
      Task { await self.engine.appResignedActive() }
    })
    Task {
      if !NSApp.isActive { await engine.appResignedActive() }
      await engine.start(jobs: Set(LiveJob.allCases), meetingHost: meetingHost)
    }
  }

  @MainActor private func receive(_ snapshot: LiveSnapshot) {
    let ids = Set(snapshot.live.folders.keys)
    if folderIds != ids {
      folderIds = ids
      if let store = WorkspaceWrites.store, store === self.store {
        try? LiveWorkspace.detachItemLinks(in: store, knownFolders: ids)
      }
    }
    NativeSidebarLive.receive(snapshot.live, calendar: snapshot.calendar, revision: snapshot.revision)
    MeetingAlertHost.receive(snapshot)
  }

  @MainActor private func bindWorkspace() {
    let next = WorkspaceWrites.store
    guard next !== store else { return }
    if let storeListener { store?.unsubscribe(storeListener) }
    store = next
    meetingHost.bind(next)
    workspaceGeneration += 1
    meetingWork?.cancel()
    meetingWork = nil
    storeListener = nil
    workspace = nil
    MeetingAlertHost.refresh()
    guard let next else { return }
    storeListener = next.subscribe { [weak self, weak next] commit in
      let changes = commit.changes
      guard !changes.tabs.isEmpty || !changes.windows.isEmpty || !changes.profiles.isEmpty || changes.lists.contains("ui") else { return }
      DispatchQueue.main.async { [weak self, weak next] in
        guard let self, let next else { return }
        self.workspaceChanged(commit, in: next)
      }
    }
    workspace = next.snapshot
    try? LiveWorkspace.detachItemLinks(in: next, knownFolders: folderIds)
  }

  @MainActor private func workspaceChanged(_ commit: Commit, in store: Store) {
    guard WorkspaceWrites.store === store, self.store === store, let previous = workspace, commit.rev > previous.rev else { return }
    workspace = (commit.rev, commit.state)
    MeetingAlertHost.refresh()
    if !commit.changes.tabs.upserted.isEmpty {
      try? LiveWorkspace.detachItemLinks(in: store, knownFolders: nil, tabIds: commit.changes.tabs.upserted)
      let changes = MeetingWorkspace.changes(from: previous.state, to: commit.state, tabIds: commit.changes.tabs.upserted)
      if !changes.isEmpty { meetingsChanged(changes, in: store) }
    }
    let deactivated = commit.changes.windows.isEmpty ? [] : LiveWorkspace.deactivatedFolders(from: previous.state, to: commit.state)
    let profilesChanged = !commit.changes.profiles.isEmpty
    guard profilesChanged || !deactivated.isEmpty else { return }
    Task { [weak store] in
      guard let store, WorkspaceWrites.store === store else { return }
      if profilesChanged { await engine.profilesChanged(existing: Set(store.state.profiles.keys)) }
      for id in deactivated.sorted() {
        guard WorkspaceWrites.store === store else { break }
        await engine.liveTabDeactivated(folderId: id)
      }
    }
  }

  @MainActor private func meetingsChanged(_ changes: [MeetingWorkspace.TabChange], in store: Store) {
    enqueueMeetingWork(in: store) { [self] store, snapshot in
      let now = engine.effects.clock.now()
      var known = snapshot.live.meetingGroups.values.sorted { $0.groupId < $1.groupId }
      var created: [MeetingGroup] = []
      if store.state.settings.bool("autoGroupMeetingTabs") {
        for change in changes where change.call && store.state.tabs[change.tabId]?.url == change.url {
          if let group = try? MeetingWorkspace.groupCall(change.tabId, in: store, known: known, events: snapshot.calendar.events, now: now) {
            known.append(group)
            created.append(group)
          }
        }
      }
      for change in changes {
        if change.inheritsOpener { try? MeetingWorkspace.inheritOpener(change.tabId, in: store, known: known) }
        if change.calendarPin, !snapshot.live.calendar.prompted {
          Task { await offerCalendarAlerts(change.tabId, url: change.url, in: store) }
        }
      }
      await engine.rememberMeetingGroups(created)
      return true
    }
  }

  @MainActor func joinMeeting(_ event: CalendarEvent, windowId: String, openAll: Bool, isCurrent: @escaping @MainActor (Store, LiveSnapshot) -> Bool) async -> Bool {
    guard workspaceListener != nil, let store = WorkspaceWrites.store else { return false }
    return await enqueueMeetingWork(in: store) { [engine] store, snapshot in
      guard isCurrent(store, snapshot) else { return false }
      let known = snapshot.live.meetingGroups.values.sorted { $0.groupId < $1.groupId }
      guard let joined = try? MeetingWorkspace.join(event, windowId: windowId, openAll: openAll, in: store, known: known, now: engine.effects.clock.now())
      else { return false }
      if let group = joined.group { await engine.rememberMeetingGroups([group]) }
      return true
    }.value
  }

  @MainActor @discardableResult
  private func enqueueMeetingWork(in store: Store, _ operation: @escaping @MainActor (Store, LiveSnapshot) async -> Bool) -> Task<Bool, Never> {
    let previous = meetingWork
    let generation = workspaceGeneration
    let task = Task { [engine, weak store] in
      _ = await previous?.value
      let snapshot = await engine.snapshot
      guard !Task.isCancelled, self.workspaceGeneration == generation, let store, WorkspaceWrites.store === store else { return false }
      return await operation(store, snapshot)
    }
    meetingWork = task
    return task
  }

  @MainActor private func offerCalendarAlerts(_ tabId: String, url: String, in store: Store) async {
    guard WorkspaceWrites.store === store, let tab = store.state.tabs[tabId], tab.pinned, tab.url == url,
      let window = ShellDrag.window(tab.windowId) else { return }
    let generation = workspaceGeneration
    let offered = try? await perform(.offerAlertsForPinnedTab(.object(["url": .string(url)])))
    guard offered?.boolean == true, WorkspaceWrites.store === store, workspaceGeneration == generation,
      ShellDrag.window(tab.windowId) === window else { return }
    let alert = NSAlert()
    alert.messageText = "Would you like to see meeting alerts for this calendar?"
    alert.informativeText = "\(Bundle.main.productName) can alert you when a new meeting is about to begin. You can hide these alerts or manage how close to a meeting start they show up."
    alert.addButton(withTitle: "Show Alerts")
    alert.addButton(withTitle: "Don't Show These Alerts")
    let response = await alert.beginSheetModal(for: window)
    guard WorkspaceWrites.store === store, workspaceGeneration == generation,
      ShellDrag.window(tab.windowId) === window else { return }
    _ = try? await perform(.answerAlertOffer(.object(["confirmed": .bool(response == .alertFirstButtonReturn)])))
  }
}

#if SOLARA_PROBES
@MainActor
public enum LiveFolderProbes {
  private struct Fixture: Decodable {
    struct Seed: Decodable {
      let profileId: String
      let kind: LiveFolderKind
      let sources: [LiveSourceId]
      let items: [LiveItem]
      let collapsed: Bool
    }

    struct Open: Decodable {
      let windowId: String
      let folderId: String
      let itemId: String
      let background: Bool
    }

    let seed: Seed?
    let open: Open?
  }

  public static func apply(_ data: Data) async throws -> [String: Any] {
    let fixture = try LiveJSON.decode(Fixture.self, from: data)
    let native = NativeLiveEngine.shared
    guard !DocumentStore.safeMode, let store = WorkspaceWrites.store else {
      throw LiveError(.other, "Live workspace unavailable")
    }
    try Task.checkCancellation()
    switch (fixture.seed, fixture.open) {
    case (let seed?, nil):
      guard store.state.profiles[seed.profileId] != nil else { throw LiveError(.other, "Unknown fixture profile") }
      let created = try await native.perform(.createFolder(.object([
        "profileId": .string(seed.profileId), "kind": .string(seed.kind.rawValue),
        "sources": .array(seed.sources.map { .string($0.rawValue) }),
      ])))
      guard let folderId = created.folderId else { throw LiveError(.other, "Fixture folder creation failed") }
      await native.engine.updateFolder(folderId, FolderPatch(collapsed: seed.collapsed))
      await native.engine.applyFetch(folderId, seed.items, gone: [:])
      return ["folderId": folderId]
    case (nil, let open?):
      let state = await native.engine.snapshot.live
      try Task.checkCancellation()
      guard let folder = state.folders[open.folderId],
        let item = state.items[folder.id]?.first(where: { $0.id == open.itemId }),
        let tabId = NativeSidebarLive.open(item, folder: folder, windowId: open.windowId, background: open.background, store: store)
      else { throw LiveError(.other, "Fixture item could not be opened") }
      return ["tabId": tabId]
    default:
      throw LiveError(.other, "Expected one Live Folder fixture action")
    }
  }

  public static func snapshot() async -> [String: Any] {
    let state = await NativeLiveEngine.shared.engine.snapshot.live
    let folders: [[String: Any]] = state.folderOrder.compactMap { id in
      guard let folder = state.folders[id] else { return nil }
      return [
        "id": id, "profileId": folder.profileId, "kind": folder.kind.rawValue,
        "sources": folder.sources.map(\.rawValue), "collapsed": folder.collapsed,
        "items": state.items[id]?.count ?? 0,
        "hidden": state.hidden[id]?.count ?? 0,
        "completed": state.completed[id]?.count ?? 0,
        "status": state.status[id]?.state.rawValue as Any? ?? NSNull(),
      ]
    }
    let calendar = state.calendar
    return [
      "folders": folders,
      "connectedSources": state.accounts.keys.map(\.rawValue).sorted(),
      "calendar": [
        "alertLead": calendar.alertLead,
        "alertCondition": calendar.alertCondition.rawValue,
        "showPreview": calendar.showPreview,
        "showTimeToNext": calendar.showTimeToNext,
        "hiddenCalendarIds": calendar.hiddenCalendarIds,
        "prompted": calendar.prompted,
      ],
    ]
  }
}

@MainActor
public enum PageCalendarRead {
  public static func snapshot() -> [String: Any] {
    let events = MeetingAlertHost.calendar.events
    return [
      "count": events.count,
      "eventIds": events.prefix(128).map { String($0.id.prefix(256)) },
      "alertPresented": MeetingAlertHost.hasPresentedAlert,
    ]
  }

  public static func showMeetingFixture(_ eventId: String) -> Bool {
    MeetingAlertHost.showFixture(eventId)
  }
}
#endif
