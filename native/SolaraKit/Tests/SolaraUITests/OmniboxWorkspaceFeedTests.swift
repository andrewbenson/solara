import Foundation
import SolaraModel
import SolaraOmnibox
import SolaraStore
import Testing
@testable import SolaraUI

@Suite(.serialized)
@MainActor
struct OmniboxWorkspaceFeedTests {
  private func state(_ title: String = "Initial", profileId: String = "default", windowId: String = "window") -> BrowserState {
    var state = BrowserState()
    var window = BrowserWindow(id: windowId, profileId: profileId, incognito: profileId.hasPrefix("incognito:"), frame: nil, createdAt: 0)
    window.tabIds = ["tab"]
    window.activeTabIds[profileId] = "tab"
    state.windows[windowId] = window
    var tab = Tab(id: "tab", windowId: windowId, profileId: profileId, url: "https://example.com/", now: 0)
    tab.title = title
    state.tabs[tab.id] = tab
    return state
  }

  @Test func subscribesBeforeAtomicInitialReadAndRejectsQueuedOlderCommit() async throws {
    let sources = NewTabSources()
    let store = Store(state: state(), checksInvariants: false)
    let feed = OmniboxWorkspaceFeed(sources: sources, ownsWorkspace: { true }, resolve: { store })
    feed.didSubscribe = { store in
      _ = try! store.dispatch(Command("updateTab", [.string("tab"), .object(["title": .string("During subscribe")])]))
    }
    feed.reconcile()
    #expect(sources.tabs("default").map(\.title) == ["During subscribe"])
    #expect(sources.omniboxBenchSnapshot(profileId: "default")["sourceMode"] as? String == "native-store")
    feed.receive(state: state("Stale"), revision: 0, generation: feed.generation)
    await Task.yield()
    #expect(sources.tabs("default").map(\.title) == ["During subscribe"])
    feed.stop()
  }

  @Test func subscribedCommitsApplyAndDetectOwnershipLossBeforePolling() async throws {
    let sources = NewTabSources()
    let store = Store(state: state(), checksInvariants: false)
    var owned = true
    let feed = OmniboxWorkspaceFeed(sources: sources, ownsWorkspace: { owned }, resolve: { store })
    feed.reconcile()
    _ = try store.dispatch(Command("updateTab", [.string("tab"), .object(["title": .string("Committed")])]))
    for _ in 0..<20 {
      if sources.tabs("default").first?.title == "Committed" { break }
      await Task.yield()
    }
    #expect(sources.tabs("default").map(\.title) == ["Committed"])
    owned = false
    _ = try store.dispatch(Command("updateTab", [.string("tab"), .object(["title": .string("Closed ownership")])]))
    for _ in 0..<20 {
      if sources.tabs("default").isEmpty { break }
      await Task.yield()
    }
    #expect(sources.tabs("default").isEmpty)
    feed.stop()
  }

  @Test func outOfOrderSnapshotsAndUnrelatedCommitsDoNotRegressOrRepublish() {
    let sources = NewTabSources()
    let store = Store(state: state(), checksInvariants: false)
    let feed = OmniboxWorkspaceFeed(sources: sources, ownsWorkspace: { true }, resolve: { store })
    feed.reconcile()
    let ticket = feed.generation
    feed.receive(state: state("Latest"), revision: 8, generation: ticket)
    let sourceRevision = sources.revision
    feed.receive(state: state("Old"), revision: 4, generation: ticket)
    feed.receive(state: state("Latest"), revision: 9, generation: ticket)
    #expect(sources.tabs("default").map(\.title) == ["Latest"])
    #expect(sources.revision == sourceRevision)
    feed.stop()
  }

  @Test func ownershipLossClearsOpenTabsAndFencesQueuedOldSnapshots() {
    let sources = NewTabSources()
    let store = Store(state: state(), checksInvariants: false)
    var owned = true
    let feed = OmniboxWorkspaceFeed(sources: sources, ownsWorkspace: { owned }, resolve: { store })
    feed.reconcile()
    let oldGeneration = feed.generation
    #expect(sources.tabs("default").count == 1)
    #expect(sources.openTabs(windowId: "window", profileId: "default", excluding: nil).count == 1)
    owned = false
    feed.reconcile()
    #expect(sources.openTabs(windowId: "window", profileId: "default", excluding: nil).isEmpty)
    owned = true
    feed.reconcile()
    let revision = sources.revision
    feed.receive(state: state("Obsolete"), revision: 99, generation: oldGeneration)
    #expect(sources.revision == revision)
    #expect(sources.tabs("default").map(\.title) == ["Initial"])
    feed.stop()
  }

  @Test func searchSettingsInvalidateSourcesAndRejectOlderSettingsSnapshots() {
    let sources = NewTabSources()
    let initial = state()
    let store = Store(state: initial, checksInvariants: false)
    let feed = OmniboxWorkspaceFeed(sources: sources, ownsWorkspace: { true }, resolve: { store })
    feed.reconcile()
    let initialRevision = sources.revision
    var changed = initial
    changed.settings.values["commandBarPreference"] = "search"
    changed.settings.values["searchSuggestions"] = false
    feed.receive(state: changed, revision: 2, generation: feed.generation)
    #expect(sources.revision > initialRevision)
    let revision = sources.revision
    feed.receive(state: initial, revision: 1, generation: feed.generation)
    #expect(sources.revision == revision)
    feed.stop()
  }

  @Test func resolverReplacementRejectsPreviousStoreGeneration() {
    let sources = NewTabSources()
    let first = Store(state: state("First"), checksInvariants: false)
    let second = Store(state: state("Second"), checksInvariants: false)
    var current = first
    let feed = OmniboxWorkspaceFeed(sources: sources, ownsWorkspace: { true }, resolve: { current })
    feed.reconcile()
    let ticket = feed.generation
    current = second
    feed.reconcile()
    feed.receive(state: state("Obsolete"), revision: 100, generation: ticket)
    #expect(sources.tabs("default").map(\.title) == ["Second"])
    feed.stop()
  }

  @Test func privateWindowCloseReleasesRowsAndCatalogState() {
    let profileId = "incognito:window@default"
    let sources = NewTabSources()
    let store = Store(state: state("Private", profileId: profileId), checksInvariants: false)
    let feed = OmniboxWorkspaceFeed(sources: sources, ownsWorkspace: { true }, resolve: { store })
    feed.reconcile()
    #expect(sources.tabs(profileId).count == 1)
    feed.receive(state: BrowserState(), revision: 1, generation: feed.generation)
    #expect(sources.tabs(profileId).isEmpty)
    #expect(sources.omniboxBenchSnapshot(profileId: profileId)["sourceMode"] as? String == "unpublished")
    feed.stop()
  }

  @Test func stableStoreDoesNotPollWithoutCommits() async throws {
    let sources = NewTabSources()
    let store = Store(state: state(), checksInvariants: false)
    var resolutions = 0
    let feed = OmniboxWorkspaceFeed(
      sources: sources, ownsWorkspace: { true }, resolve: { resolutions += 1; return store })
    feed.start()
    defer { feed.stop() }
    let initial = resolutions
    let revision = sources.revision
    try await Task.sleep(for: .milliseconds(1200))
    #expect(resolutions == initial)
    #expect(sources.revision == revision)
  }

  @Test func lifecycleNotifiesLateResolutionWithoutPolling() async throws {
    let previousResolver = NativeStoreHandle.resolve
    let previousOwnership = NativeStoreHandle.ownsWorkspace
    NativeStoreHandle.resolve = nil
    NativeStoreHandle.ownsWorkspace = true
    let sources = NewTabSources()
    let feed = OmniboxWorkspaceFeed(
      sources: sources, ownsWorkspace: { NativeStoreHandle.ownsWorkspace }, resolve: { NativeStoreHandle.store })
    defer {
      feed.stop()
      NativeStoreHandle.resolve = previousResolver
      NativeStoreHandle.ownsWorkspace = previousOwnership
    }
    feed.start()
    #expect(sources.tabs("default").isEmpty)
    let store = Store(state: state("Late lifecycle"), checksInvariants: false)
    NativeStoreHandle.resolve = { store }
    #expect(sources.tabs("default").map(\.title) == ["Late lifecycle"])
  }

  @Test func lifecycleNotifiesReplacementImmediatelyWithoutCommits() {
    let previousResolver = NativeStoreHandle.resolve
    let previousOwnership = NativeStoreHandle.ownsWorkspace
    let first = Store(state: state("First lifecycle"), checksInvariants: false)
    let second = Store(state: state("Second lifecycle"), checksInvariants: false)
    NativeStoreHandle.resolve = { first }
    NativeStoreHandle.ownsWorkspace = true
    let sources = NewTabSources()
    let feed = OmniboxWorkspaceFeed(
      sources: sources, ownsWorkspace: { NativeStoreHandle.ownsWorkspace }, resolve: { NativeStoreHandle.store })
    defer {
      feed.stop()
      NativeStoreHandle.resolve = previousResolver
      NativeStoreHandle.ownsWorkspace = previousOwnership
    }
    feed.start()
    #expect(sources.tabs("default").map(\.title) == ["First lifecycle"])
    let ticket = feed.generation
    NativeStoreHandle.resolve = { second }
    #expect(sources.tabs("default").map(\.title) == ["Second lifecycle"])
    feed.receive(state: state("Obsolete lifecycle"), revision: 100, generation: ticket)
    #expect(sources.tabs("default").map(\.title) == ["Second lifecycle"])
  }

  @Test func lifecycleNotifiesOwnershipLossImmediatelyWithoutCommits() {
    let previousResolver = NativeStoreHandle.resolve
    let previousOwnership = NativeStoreHandle.ownsWorkspace
    let store = Store(state: state("Owned lifecycle"), checksInvariants: false)
    NativeStoreHandle.resolve = { store }
    NativeStoreHandle.ownsWorkspace = true
    let sources = NewTabSources()
    let feed = OmniboxWorkspaceFeed(
      sources: sources, ownsWorkspace: { NativeStoreHandle.ownsWorkspace }, resolve: { NativeStoreHandle.store })
    defer {
      feed.stop()
      NativeStoreHandle.resolve = previousResolver
      NativeStoreHandle.ownsWorkspace = previousOwnership
    }
    feed.start()
    NativeStoreHandle.ownsWorkspace = false
    #expect(sources.tabs("default").isEmpty)
    NativeStoreHandle.ownsWorkspace = true
    #expect(sources.tabs("default").map(\.title) == ["Owned lifecycle"])
  }

  @Test func stoppedDuringInitialReplayRemainsStopped() async throws {
    let previousResolver = NativeStoreHandle.resolve
    let store = Store(state: state(), checksInvariants: false)
    var resolutions = 0
    let feed = OmniboxWorkspaceFeed(
      sources: NewTabSources(), ownsWorkspace: { true }, resolve: { resolutions += 1; return store })
    feed.didSubscribe = { [weak feed] _ in feed?.stop() }
    defer {
      feed.stop()
      NativeStoreHandle.resolve = previousResolver
    }
    feed.start()
    let initial = resolutions
    NativeStoreHandle.resolve = { store }
    try await Task.sleep(for: .milliseconds(600))
    #expect(resolutions == initial)
  }
}
