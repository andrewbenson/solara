import Foundation
import SolaraModel
import Synchronization

public enum LaunchPageTheme {
  public static let documentLimit = 1100 * 1024
  public static let themeLimit = 200
  public typealias Schedule = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

  public static let documentName = "launch-look.json"
  public static let iconLimit = 240
  public static let uriLimit = 16 * 1024
  private static let faviconLimit = 1024 * 1024

  private static func savedTabs(_ state: BrowserState) -> [Tab] {
    var visited = Set<String>()
    return (state.ui.focusOrder + state.windowOrder).flatMap { id -> [Tab] in
      guard visited.insert(id).inserted, let window = state.windows[id], !window.incognito, !window.isSmall else { return [] }
      return window.tabIds.compactMap { id in
        guard let tab = state.tabs[id], !tab.url.isEmpty, !Ids.isIncognitoProfile(tab.profileId),
          state.peeks[tab.windowId]?.tabId != id else { return nil }
        return tab
      }
    }
  }

  public static func seededFavicon(_ seed: JSONValue?, engine: String, key: String, source: Bool) -> (uri: String, theme: JSONValue?)? {
    guard !Ids.isIncognitoProfile(engine), key.utf16.count <= uriLimit,
      let entry = seed?["profiles"]?[engine]?[source ? "srcs" : "pages"],
      let images = seed?["images"]?.array, images.count <= iconLimit + 1,
      let rawIndex = entry[key]?.number, rawIndex >= 0, rawIndex < Double(images.count),
      let index = Int(exactly: rawIndex), let uri = images[index].string,
      uri.utf8.count <= uriLimit, uri.hasPrefix("data:image/png;base64,") else { return nil }
    return (uri, seed?["themes"]?[String(index)])
  }

  public static func document(state: BrowserState, seed: JSONValue?, cachedFavicons: ([Tab]) -> [String: String]) -> String {
    let tabs = savedTabs(state)
    let cached = cachedFavicons(tabs)
    let empty: JSONValue = ["images": [], "themes": [:], "profiles": [:]]
    var themes: [JSONValue] = []
    func document(_ favicons: JSONValue) -> String {
      let look: JSONValue = ["version": 2, "themes": .array(themes), "favicons": favicons]
      return look.text()
    }
    var documentBytes = document(empty).utf8.count
    for tab in tabs {
      guard themes.count < themeLimit else { break }
      guard let color = state.live[tab.id]?.themeColor, !color.isEmpty, color.utf16.count <= 64 else { continue }
      let theme: JSONValue = ["tab": .string(tab.id), "page": .string(TabPageModel.pageKey(tab.url)), "color": .string(color)]
      let cost = theme.text().utf8.count + 1
      guard documentBytes + cost <= documentLimit else { continue }
      documentBytes += cost
      themes.append(theme)
    }

    var images: [JSONValue] = []
    var indices: [String: Int] = [:]
    var palettes = JSONObject()
    var profiles = JSONObject()
    var bytes = 0
    let budget = min(faviconLimit - empty.text().utf8.count, documentLimit - documentBytes)

    func add(_ uri: String, theme: JSONValue?) -> JSONValue {
      if let index = indices[uri] { return .number(Double(index)) }
      let index = images.count
      images.append(.string(uri))
      indices[uri] = index
      palettes[String(index)] = theme
      return .number(Double(index))
    }

    for tab in tabs {
      let engine = state.engineProfile(tab.profileId)
      let page = TabPageModel.pageKey(tab.url)
      var pages = profiles[engine]?["pages"]?.object ?? JSONObject()
      var sources = profiles[engine]?["srcs"]?.object ?? JSONObject()
      guard page.utf16.count <= uriLimit, pages[page] == nil else { continue }
      let fromPage = seededFavicon(seed, engine: engine, key: page, source: false)
      let source = tab.favicon.flatMap { $0.utf16.count <= uriLimit && sources[$0] == nil ? $0 : nil }
      let fromSource = source.flatMap { seededFavicon(seed, engine: engine, key: $0, source: true) }
      let current = cached[tab.id]
      guard let uri = current ?? fromPage?.uri, uri.utf8.count <= uriLimit else { continue }
      let src = source == nil ? nil : current ?? fromSource?.uri
      let pageTheme = fromPage?.uri == uri ? fromPage?.theme : nil
      let sourceTheme = fromSource?.uri == src ? fromSource?.theme : nil
      let newPageImage = indices[uri] == nil
      let newSourceImage = src.map { $0 != uri && indices[$0] == nil } ?? false
      guard images.count + (newPageImage ? 1 : 0) + (newSourceImage ? 1 : 0) <= iconLimit else { continue }
      let sourceBytes = src.map { image in
        newSourceImage ? JSONValue.string(image).text().utf8.count + 9 + (sourceTheme?.text().utf8.count ?? 0) : 0
      } ?? 0
      let cost = (profiles[engine] == nil ? JSONValue.string(engine).text().utf8.count + 30 : 0)
        + JSONValue.string(page).text().utf8.count + 6
        + (src == nil ? 0 : JSONValue.string(source ?? "").text().utf8.count + 6)
        + (newPageImage ? JSONValue.string(uri).text().utf8.count + 9 + (pageTheme?.text().utf8.count ?? 0) : 0)
        + sourceBytes
      guard bytes + cost <= budget else { continue }
      bytes += cost
      pages[page] = add(uri, theme: pageTheme)
      if let source, let src { sources[source] = add(src, theme: sourceTheme) }
      profiles[engine] = ["pages": .object(pages), "srcs": .object(sources)]
    }
    let encoded = document(["images": .array(images), "profiles": .object(profiles), "themes": .object(palettes)])
    return encoded.utf8.count <= documentLimit ? encoded : document(empty)
  }

  @discardableResult
  public static func restore(store: Store, folder: URL) throws -> Int {
    let file = folder.appending(path: documentName)
    guard let handle = try? FileHandle(forReadingFrom: file) else { return 0 }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: documentLimit + 1) else { return 0 }
    return try restore(store: store, data: data)
  }

  @discardableResult
  public static func restore(store: Store, data: Data) throws -> Int {
    guard data.count <= documentLimit, let look = try? JSONValue.parse(data),
      look["version"] == 2, let entries = look["themes"]?.array else { return 0 }
    let themes = entries.compactMap { entry -> JSONValue? in
      guard entry["tab"]?.string != nil, entry["page"]?.string != nil,
        let color = entry["color"]?.string, color.utf16.count <= 64 else { return nil }
      return entry
    }.prefix(themeLimit)
    var restored = 0
    for theme in themes {
      let id = theme["tab"]!.string!
      let snapshot = store.snapshot.state
      guard let tab = snapshot.tabs[id], let live = snapshot.live[id],
        live.themeColor?.isEmpty != false,
        TabPageModel.pageKey(tab.url) == theme["page"]?.string else { continue }
      let commit = try store.dispatch(Command("pageReport", [.string(id), ["type": "restore", "themes": .array([theme])]]), origin: .load)
      if commit.state.live[id]?.themeColor == theme["color"]?.string { restored += 1 }
    }
    return restored
  }
}

struct LaunchPageThemeDeadline: Sendable, Equatable {
  let generation: String
  let at: Double
}

final class LaunchPageThemeTimers: Sendable {
  struct Pending: Sendable {
    let deadline: LaunchPageThemeDeadline
    let ticket: UUID
  }

  private let pending = Mutex<[String: Pending]>([:])
  private let after: LaunchPageTheme.Schedule

  init(after: @escaping LaunchPageTheme.Schedule) { self.after = after }

  func refresh(now: Double, store: Store, capture: () -> [String: LaunchPageThemeDeadline]) {
    let additions = pending.withLock { pending -> [(String, Pending)] in
      let deadlines = capture()
      for id in Array(pending.keys) where deadlines[id] != pending[id]?.deadline { pending[id] = nil }
      var additions: [(String, Pending)] = []
      for (id, deadline) in deadlines where pending[id] == nil {
        let item = Pending(deadline: deadline, ticket: UUID())
        pending[id] = item
        additions.append((id, item))
      }
      return additions
    }
    for (id, item) in additions {
      after(max(0, item.deadline.at - now) / 1000) { [weak self, weak store] in
        guard let self, let store else { return }
        let current = self.pending.withLock { pending -> Bool in
          guard pending[id]?.ticket == item.ticket else { return false }
          pending[id] = nil
          return true
        }
        guard current else { return }
        store.enqueuePageReport(id: id, report: ["type": "advance", "generation": .string(item.deadline.generation)])
        store.sequence {}
      }
    }
  }
}
