import Foundation

enum BlockingLevel: String, CaseIterable {
  case standard = "Standard"
  case strict = "Strict"

  static let additions = ContentBlockerState.strictAdditions
}

extension ContentBlockerState {
  public static let strictAdditions: Set<String> = [
    "adguard-generic", "adguard-spyware-url", "adguard-popup-overlays", "easylist-chat", "easylist-newsletters",
  ]

  private var comparableLists: [FilterList] {
    lists.filter { $0.category != .regional && $0.category != .cookies }
  }

  var level: BlockingLevel? {
    guard enabled, lists.contains(where: \.enabled) else { return nil }
    let active = Set(comparableLists.filter(\.enabled).map(\.id))
    let defaults = Set(comparableLists.filter(\.defaultOn).map(\.id))
    guard !defaults.isEmpty else { return nil }
    if active == defaults { return .standard }
    return active == defaults.union(BlockingLevel.additions) ? .strict : nil
  }

  var levelTitle: String {
    level?.rawValue ?? (enabled && lists.contains(where: \.enabled) ? "Custom" : "Off")
  }

  var webKitNote: String {
    let names = lists.filter { unsupportedLists.contains($0.id) && Self.strictAdditions.contains($0.id) }.map(\.title)
    return names.isEmpty ? "WebKit tabs use a more limited set of rules." :
      "WebKit uses fewer rules. Strict lists unavailable there: " + names.joined(separator: ", ") + "."
  }

  @MainActor
  func changes(level: BlockingLevel?, cookies: Bool?) throws -> [String: Bool] {
    var result: [String: Bool] = [:]
    if let level {
      guard comparableLists.contains(where: \.defaultOn) else { throw BlockingUpdateError.unavailable }
      if level == .strict && !BlockingLevel.additions.isSubset(of: comparableLists.map(\.id)) {
        throw BlockingUpdateError.unavailable
      }
      for list in comparableLists where list.defaultOn || BlockingLevel.additions.contains(list.id) {
        let target = list.defaultOn || level == .strict
        if list.enabled != target { result[list.id] = target }
      }
    }
    if let cookies {
      let ids = PrivacyPaneModel.categoryChanges(self, .cookies, on: cookies).lists
      if cookies && ids.isEmpty { throw BlockingUpdateError.unavailable }
      for id in ids { result[id] = cookies }
    }
    return result
  }
}

enum BlockingUpdateError: Error {
  case unavailable
  case incomplete
}

extension PrivacyServices {
  func applyBlocking(level: BlockingLevel?, cookies: Bool? = nil) async throws -> ContentBlockerState {
    guard let before = await contentBlocker() else { throw BlockingUpdateError.unavailable }
    let edits = try before.changes(level: level, cookies: cookies)
    let enable = level != nil || cookies == true
    if !edits.isEmpty || !enable || before.enabled { try await setFilterLists(edits) }
    if enable && !before.enabled { try await setContentBlockerEnabled(true) }
    guard let after = await contentBlocker(), !enable || after.enabled,
          edits.allSatisfy({ id, on in after.lists.contains { $0.id == id && $0.enabled == on } })
    else { throw BlockingUpdateError.incomplete }
    return after
  }
}
