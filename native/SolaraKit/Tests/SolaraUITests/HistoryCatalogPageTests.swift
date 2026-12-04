import Foundation
import SolaraEngine
import Testing
@testable import SolaraUI

@MainActor
struct HistoryCatalogPageTests {
  @Test func snapshotReadinessAndSelectionFollowTheCatalog() {
    let model = HistoryPageModel()
    let first = HistoryEntry(url: "https://a.example/", title: "A", visits: 2, lastVisit: 20, visitTimes: [10, 20])
    let second = HistoryEntry(url: "https://b.example/", title: "B", visits: 1, lastVisit: 10, visitTimes: [10])
    model.apply(snapshot: HistorySnapshot(entries: [first], ready: false))
    #expect(model.entries.isEmpty)
    model.apply(snapshot: HistorySnapshot(entries: [first, second], ready: true))
    #expect(model.shown == ["https://a.example/", "https://b.example/"])
    #expect(model.entries.first?.title == "A")
    #expect(model.entries.first?.favicon == nil)
    model.selected = [first.url, second.url]
    model.apply(snapshot: HistorySnapshot(entries: [second], ready: true))
    #expect(model.shown == [second.url])
    #expect(model.selected == [second.url])
  }

  @Test func sparseSearchKeepsItsContinuationDuringContinuousVisits() async throws {
    let engine = PagedHistoryTestClient()
    let catalog = LibraryCatalog(client: engine)
    await catalog.start(engineProfiles: ["one"])
    let model = HistoryPageModel(catalog: catalog)
    defer { engine.finishPending() }
    let match = "https://old.example/target"
    model.setScope(profileId: "one", engineProfile: "one", profileName: nil, query: "target", theme: .fallbackLight, pageID: "page")
    try await engine.waitForRequests(1)
    engine.reply(0, next: "512:1", first: "1024:1", examined: 512)
    try await engine.waitForRequests(2)
    let stream = Task {
      for i in 0..<100 {
        engine.emitVisit(i)
        try? await Task.sleep(for: .milliseconds(10))
        if Task.isCancelled { return }
      }
    }
    defer { stream.cancel() }
    try await Task.sleep(for: .milliseconds(180))
    #expect(engine.requests.map(\.cursor) == [nil, "512:1"])
    engine.reply(1, next: "128:1", examined: 512)
    try await engine.waitForRequests(3)
    try #require(engine.requests[2].cursor == "128:1")
    engine.reply(2, urls: [match], next: "100:1")
    try await engine.waitUntil { model.shown.contains(match) }
    #expect(engine.visitsEmitted > 1 && engine.visitsEmitted < 100)
    #expect(model.nextCursor == "100:1")
    try await engine.waitForRequests(4)
    #expect(engine.requests[3].cursor == nil)
    #expect(engine.requests[3].after == "1024:1")
    let fresh = "https://new.example/target"
    engine.reply(3, urls: [fresh], next: "1500:1", first: "2000:1")
    try await engine.waitForRequests(5)
    #expect(engine.requests[4].cursor == "1500:1")
    #expect(engine.requests[4].after == "1024:1")
    engine.reply(4)
    try await engine.waitUntil { model.shown == [fresh, match] }
    #expect(model.nextCursor == "100:1")
    model.loadMoreHistory()
    try await engine.waitForRequests(6)
    #expect(engine.requests[5].cursor == "100:1")
    #expect(engine.requests[5].after == nil)
    engine.reply(5)
    try await engine.waitUntil { model.nextCursor == nil }
    model.leaveScope()
  }

  @Test func boundedSearchContinuesThroughEmptyPagesAndDiscardsSupersededReplies() async throws {
    let engine = PagedHistoryTestClient()
    let model = HistoryPageModel(catalog: LibraryCatalog(client: engine))
    defer { engine.finishPending() }

    func scope(_ page: String, _ profile: String = "one", query: String) {
      model.setScope(profileId: profile, engineProfile: profile, profileName: nil, query: query, theme: .fallbackLight, pageID: page)
    }

    scope("page-a", query: "old")
    try await engine.waitForRequests(1)
    scope("page-a", query: "older target")
    try await engine.waitForRequests(2)
    engine.reply(1, next: "512:1", examined: 512)
    try await engine.waitForRequests(3)
    #expect(engine.requests[2] == .init(profile: "one", query: "older target", cursor: "512:1", limit: 100))
    engine.reply(2, urls: ["https://match.example/"], next: "128:1")
    try await engine.waitUntil { !model.loadingHistory }
    engine.reply(0, urls: ["https://stale-query.example/"])
    try await engine.waitUntil { engine.resumed == 3 }
    #expect(model.shown == ["https://match.example/"])

    model.loadMoreHistory()
    try await engine.waitForRequests(4)
    #expect(engine.requests[3].cursor == "128:1")
    engine.reply(3, urls: ["https://match.example/", "https://older.example/"])
    try await engine.waitUntil { !model.loadingHistory }
    #expect(model.shown == ["https://match.example/", "https://older.example/"])

    model.query = "leave"
    try await engine.waitForRequests(5)
    scope("page-b", query: "next")
    try await engine.waitForRequests(6)
    scope("page-b", "two", query: "next")
    try await engine.waitForRequests(7)
    engine.reply(6, urls: ["https://current.example/"])
    try await engine.waitUntil { !model.loadingHistory }
    engine.reply(5, urls: ["https://stale-profile.example/"])
    engine.reply(4, urls: ["https://stale-page.example/"])
    try await engine.waitUntil { engine.resumed == 7 }
    #expect(model.shown == ["https://current.example/"])
    model.query = "closing"
    try await engine.waitForRequests(8)
    model.leaveScope()
    engine.reply(7, urls: ["https://closed.example/"])
    try await engine.waitUntil { engine.resumed == 8 }
    #expect(model.shown.isEmpty)
  }
}

@MainActor
private final class PagedHistoryTestClient: EngineClient {
  struct Request: Equatable {
    let profile: String
    let query: String
    let cursor: String?
    var after: String? = nil
    let limit: Int
  }

  private(set) var requests: [Request] = []
  private(set) var resumed = 0
  private var pending: [Int: CheckedContinuation<HistoryQueryPage, Never>] = [:]
  let supportsHistoryPages = true
  private var historyHandler: (@MainActor @Sendable (HistoryChange) -> Void)?
  private(set) var visitsEmitted = 0

  func emitVisit(_ index: Int) {
    visitsEmitted += 1
    historyHandler?(.visit(profile: "one", url: "https://new.example/\(index)", title: "New", visits: 1, at: Double(2000 + index)))
  }

  func queryHistoryPage(engineProfile: String, query: String, cursor: String?, after: String?, limit: Int) async throws -> HistoryQueryPage {
    let index = requests.count
    requests.append(.init(profile: engineProfile, query: query, cursor: cursor, after: after, limit: limit))
    let response = await withCheckedContinuation { pending[index] = $0 }
    resumed += 1
    return response
  }

  func reply(_ index: Int, urls: [String] = [], next: String? = nil, first: String? = nil, examined: Int? = nil) {
    let rows = urls.enumerated().map { offset, url in
      HistoryQueryRow(url: url, title: url, lastVisit: Double(1000 - offset))
    }
    pending.removeValue(forKey: index)?.resume(returning: .init(rows: rows, next: next, first: first, examined: examined ?? rows.count))
  }

  func finishPending() { for index in Array(pending.keys) { reply(index) } }

  func waitForRequests(_ count: Int) async throws { try await waitUntil { requests.count >= count } }

  func waitUntil(_ ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !ready() && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(ready())
  }

  func observeHistory(_ handler: @escaping @MainActor @Sendable (HistoryChange) -> Void) { historyHandler = handler }
  func watchHistory(engineProfile: String) async throws {}
  func queryHistory(engineProfile: String, maxUrls: Int, maxVisits: Int) async throws -> [EngineHistoryRow] { [] }
  func observeBookmarks(_ handler: @escaping @MainActor @Sendable (String) -> Void) {}
  func watchBookmarks(engineProfile: String) async throws {}
  func readBookmarks(engineProfile: String) async throws -> EngineBookmarkTree { throw HistoryQueryFailure.unavailable }
  func storedFavicon(page: String, engineProfile: String) async throws -> Data? { nil }
  func fetchFavicon(source: String, engineProfile: String) async -> Data? { nil }
  func bundledFavicon(page: String, dark: Bool) async -> Data? { nil }
  func storeFavicon(page: String, source: String, data: Data, engineProfile: String) async throws {}
}
