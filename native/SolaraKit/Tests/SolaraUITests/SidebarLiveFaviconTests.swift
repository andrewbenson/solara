import AppKit
import SolaraEngine
import SolaraModel
import Testing
@testable import SolaraUI

@MainActor
@Suite(.serialized)
struct SidebarLiveFaviconTests {
  private let page = "https://late.test/article"
  private let source = "https://late.test/icon.png"

  private func row(_ icons: SidebarFavicons, _ url: String, profile: String = "p", source: String? = nil) -> TabIconView {
    let view = TabIconView()
    view.favicons = icons
    view.set(TabIconSpec(url: url, favicon: source, profileId: profile),
      palette: SidebarPalette(SidebarHostState(profileId: profile, dark: false)))
    return view
  }

  private func showsImage(_ view: TabIconView) -> Bool {
    view.layer?.sublayers?.contains { $0 is PictureLayer && !$0.isHidden && $0.contents != nil } == true
  }

  private struct Timeout: Error {}

  private func until(_ ready: () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(3)
    while !ready() {
      if ContinuousClock.now >= end { throw Timeout() }
      try await Task.sleep(for: .milliseconds(1))
    }
  }

  @Test func iconlessDestinationKeepsAPinnedRowsHomeIcon() throws {
    var state = try SidebarViewportTests.state(1)
    state.tabs["t0"]?.pinned = true
    state.tabs["t0"]?.pinnedAsRow = true
    state.tabs["t0"]?.pinnedUrl = page
    let context = SidebarContext(state: state, host: SidebarHostState(profileId: "p"), windowId: "w", favicons: SidebarFavicons())
    let tab = try #require(state.tabs["t0"])
    #expect(context.iconSpec(tab).url == page)
  }

  @Test func navigationDoesNotAssociateTheOldSourceWithTheDestination() async throws {
    let icons = SidebarFavicons()
    let mark = try #require(icons.newTabMark)
    var requests: [SidebarFaviconRequest] = []
    var replacement: CheckedContinuation<NSImage?, Never>?
    icons.loader = { request in
      requests.append(request)
      if request.favicon == self.source { return mark }
      if request.favicon != nil { return await withCheckedContinuation { replacement = $0 } }
      return nil
    }
    var state = try SidebarViewportTests.state(1)
    state.tabs["t0"]?.url = page
    state.tabs["t0"]?.favicon = source
    let view = TabIconView()
    view.favicons = icons
    var context: SidebarContext?
    var boundURL = ""
    func bind() throws {
      let next = SidebarContext(state: state, host: SidebarHostState(profileId: "p", dark: false),
        windowId: "w", favicons: icons, previous: context, ownsWorkspace: true)
      context = next
      let spec = next.iconSpec(try #require(state.tabs["t0"]))
      boundURL = spec.url
      view.set(spec, palette: next.palette)
      view.layout()
    }
    try bind()
    try await until { showsImage(view) }
    state.live["t0"] = PageLiveFacts(isLoading: true)
    state.tabs["t0"]?.url = "https://other.test/"
    try bind()
    try bind()
    #expect(boundURL == page)
    #expect(showsImage(view))
    state.tabs["t0"]?.favicon = "https://cdn.test/new.png"
    try bind()
    try await until { replacement != nil }
    #expect(showsImage(view))
    replacement?.resume(returning: mark)
    try await until { icons.cached(SidebarFaviconRequest(url: "https://other.test/", favicon: "https://cdn.test/new.png", profileId: "p", dark: false)) != nil }
    #expect(showsImage(view))
    state.tabs["t0"]?.url = "https://empty.test/"
    try bind()
    #expect(boundURL == "https://other.test/")
    state.tabs["t0"]?.favicon = nil
    state.live["t0"] = PageLiveFacts()
    try bind()
    try await until { !showsImage(view) }
    #expect(view.subviews.contains { $0 is DrawnLetterView && !$0.isHidden })
    #expect(requests.map(\.url) == [page, "https://other.test/", "https://empty.test/"])
  }

  @Test func liveReportReplacesLettersOnlyForCurrentRowsInTheReportingProfile() async throws {
    let library = FaviconLibrary(client: HeldUIFaviconClient())
    let icons = SidebarFavicons()
    var loads = 0
    icons.loader = { request in
      loads += 1
      guard let result = await library.favicon(page: request.url, engineProfile: request.profileId, appearance: request.dark) else { return nil }
      return await ImageDecoding.decoded(result.data)
    }
    let first = row(icons, page)
    let other = row(icons, page, profile: "q")
    let away = row(icons, page)
    let request = SidebarFaviconRequest(url: page, profileId: "p", dark: false)
    var missed = false
    icons.load(request) { missed = $0 == nil }
    try await until { missed && loads == 2 }
    let second = row(icons, page)
    #expect(!showsImage(first) && !showsImage(second))
    away.set(TabIconSpec(url: page + "/next", profileId: "p"), palette: SidebarPalette(SidebarHostState(profileId: "p", dark: false)))
    try await until { loads == 3 }
    let bytes = try #require(icons.newTabMark?.tiffRepresentation)
    await library.notePageIcon(page: page + "#section", source: source, engineProfile: "p", dark: false) { bytes }
    try await until { showsImage(first) && showsImage(second) }
    #expect(!showsImage(other) && !showsImage(away))
    #expect(loads == 3)
  }

  @Test func visitingAnotherPageDoesNotEvictAnIconOrStartAnotherLoad() async throws {
    let icons = SidebarFavicons()
    let library = FaviconLibrary(client: HeldUIFaviconClient())
    let image = try #require(icons.newTabMark)
    var loads = 0
    icons.loader = { _ in loads += 1; return image }
    let first = row(icons, page, profile: "default", source: source)
    try await until { showsImage(first) }
    let next = page + "/next"
    _ = await library.favicon(page: next, engineProfile: "", appearance: false)
    library.forgetMisses(engineProfile: "", pages: [next])
    first.layout()
    #expect(showsImage(first))
    #expect(loads == 1)
  }

  @Test func twoPagesWithOneSourceUpdateIndependentlyInTheDefaultProfile() async throws {
    let icons = SidebarFavicons()
    let library = FaviconLibrary(client: HeldUIFaviconClient())
    var loads = 0
    icons.loader = { _ in loads += 1; return nil }
    let next = page + "/next"
    let first = row(icons, page, profile: "default", source: source)
    let second = row(icons, next, profile: "default", source: source)
    try await until { loads == 2 }
    let bytes = try #require(icons.newTabMark?.tiffRepresentation)
    await library.notePageIcon(page: page, source: source, engineProfile: "", dark: false, profileId: "default") { bytes }
    try await until { showsImage(first) }
    #expect(!showsImage(second))
    await library.notePageIcon(page: next, source: source, engineProfile: "", dark: false, profileId: "default") { bytes }
    try await until { showsImage(second) }
    first.layout()
    #expect(showsImage(first))
    #expect(loads == 2)
  }

  @Test func reportSupersedesAnOutstandingSourceLookup() async throws {
    let client = HeldUIFaviconClient()
    let library = FaviconLibrary(client: client)
    let icons = SidebarFavicons()
    icons.loader = { request in
      _ = await client.fetchFavicon(source: request.favicon ?? "", engineProfile: request.profileId)
      return nil
    }
    let view = row(icons, page, source: source)
    defer { client.finish(nil) }
    try await client.waitForFetch()
    let bytes = try #require(icons.newTabMark?.tiffRepresentation)
    await library.notePageIcon(page: page, source: source, engineProfile: "p", dark: false) { bytes }
    try await until { showsImage(view) }
    client.finish(nil)
    await Task.yield()
    view.layout()
    #expect(showsImage(view))
  }

  @Test func aMissIsSharedAndDoesNotRetryOnLayoutOrUnrelatedReports() async throws {
    let icons = SidebarFavicons()
    let library = FaviconLibrary(client: HeldUIFaviconClient())
    var loads = 0
    icons.loader = { _ in loads += 1; return nil }
    let first = row(icons, page)
    let request = SidebarFaviconRequest(url: page, profileId: "p", dark: false)
    try await until { icons.cached(request) != nil }
    let second = row(icons, page)
    await library.notePageIcon(page: page + "/other", source: source, engineProfile: "p", dark: false) { Data([1]) }
    for _ in 0..<5 {
      first.layout()
      second.layout()
      await Task.yield()
    }
    #expect(loads == 1)
    #expect(!showsImage(first) && !showsImage(second))
  }

  @Test func layoutKeepsThePictureWhileAReplacementDecodes() async throws {
    let icons = SidebarFavicons()
    let library = FaviconLibrary(client: HeldUIFaviconClient())
    let mark = try #require(icons.newTabMark)
    icons.loader = { _ in mark }
    let view = row(icons, page)
    try await until { showsImage(view) }
    let request = SidebarFaviconRequest(url: page, profileId: "p", dark: false)
    await library.notePageIcon(page: page, source: source, engineProfile: "p", dark: false) { Data([1]) }
    view.layout()
    #expect(showsImage(view))
    try await until { icons.cached(request) != nil }
    view.layout()
    #expect(showsImage(view))
    let bytes = try #require(mark.tiffRepresentation)
    await library.notePageIcon(page: page, source: source, engineProfile: "p", dark: false) { bytes }
    view.layout()
    #expect(showsImage(view))
    try await until { icons.cached(request) != nil }
    let replacement = try #require(icons.cached(request) ?? nil)
    #expect(replacement !== mark)
  }

  @Test func privateSessionEndDoesNotStrandANormalRowOnALetter() async throws {
    let library = FaviconLibrary(client: HeldUIFaviconClient())
    let icons = SidebarFavicons()
    let mark = try #require(icons.newTabMark)
    var loads = 0
    icons.loader = { _ in loads += 1; return mark }
    let view = row(icons, page)
    try await until { showsImage(view) }
    library.endPrivateSession(engineProfiles: ["incognito:w@p"])
    view.layout()
    #expect(showsImage(view))
    try await until { loads == 2 }
    for _ in 0..<5 { view.layout(); await Task.yield() }
    #expect(showsImage(view))
    #expect(loads == 2)
  }

  @Test func aThrownErrorDoesNotBecomeACachedMiss() async throws {
    let icons = SidebarFavicons()
    var calls = 0
    icons.loader = { _ in calls += 1; throw Timeout() }
    let request = SidebarFaviconRequest(url: page, profileId: "p", dark: false)
    var finished = false
    icons.load(request) { _ in finished = true }
    try await until { finished }
    #expect(icons.cached(request) == nil)
    icons.load(request) { _ in }
    try await until { calls == 2 }
  }
}
