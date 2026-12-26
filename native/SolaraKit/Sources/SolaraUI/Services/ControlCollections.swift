import Foundation
import SolaraEngine
import SolaraModel
import SolaraStore

extension ControlPlan {
  var blockedCount: Int {
    state.profiles.keys.filter { !Ids.isIncognitoProfile($0) && !available.contains($0) }.count
  }

  func implicitProfile() throws -> String {
    if let focused = state.ui.focusedWindowId { return try window(focused).profileId }
    return state.settings.defaultProfileId
  }

  var usesEngineProfiles: Bool {
    switch handler {
    case .list_bookmarks, .add_bookmark, .move_bookmark, .rename_bookmark, .remove_bookmark,
      .list_downloads, .open_download, .reveal_download, .pause_download, .resume_download, .cancel_download: true
    default: false
    }
  }

  var authorizedProfiles: Set<String> {
    guard usesEngineProfiles else { return profiles }
    let engines = Set(profiles.map(state.engineProfile))
    return Set(state.profiles.keys.filter { engines.contains(state.engineProfile($0)) })
  }

  func accessibleEngine(_ engine: String) -> Bool {
    let aliases = state.profiles.keys.filter { state.engineProfile($0) == engine }
    return !aliases.isEmpty && aliases.allSatisfy(available.contains)
  }

  func downloads(readOnlyEngines: Set<String> = [], canOpen: Bool = false) -> JSONValue {
    var owners = [String: String]()
    for profile in state.profileOrder where profiles.contains(profile) {
      let engine = state.engineProfile(profile)
      if owners[engine] == nil { owners[engine] = profile }
    }
    let counts = Dictionary(grouping: state.downloads, by: \.id).mapValues(\.count)
    let rows: [JSONValue] = state.downloads.compactMap { item in
      guard counts[item.id] == 1, !item.isPrivate, let engine = item.profile, let profile = owners[engine],
        !item.id.isEmpty, !item.id.contains("/"), !item.id.contains("\\") else { return nil }
      let name = item.filename.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
      let actions: [DownloadAction] = [.open, .reveal, .pause, .resume, .cancel]
      let allowed = readOnlyEngines.contains(engine) ? [] : actions.filter { (canOpen || $0 != .open) && item.allowsControl($0) }.map(\.rawValue)
      let address = owner && (try? validateURL(item.url)) == nil ? "" : controlAddress(item.url, owner: owner)
      return ["actions": JSONValue(allowed), "url": .string(address),
        "received": item.json["received"] ?? 0, "total": item.json["total"] ?? 0,
        "id": .string(item.id), "profileId": .string(profile), "filename": .string(name),
        "state": .string(item.state ?? "unknown"), "paused": .bool(item.paused)]
    }
    return ["downloads": .array(rows), "blockedProfiles": JSONValue(blockedCount)]
  }

  @MainActor func bookmarks(allowed: () -> Bool) throws -> JSONValue {
    let listing = handler == .list_bookmarks
    guard let writer = listing ? NativeBookmarkOwner.displayCurrent : NativeBookmarkOwner.writableCurrent else {
      throw ControlRefusal.denied
    }
    var seen = Set<String>()
    var rows = [JSONValue]()
    let id = args["id"]?.string ?? ""
    let query = args["query"]?.string
    var skip = args["offset"]?.int ?? 0
    let limit = args["limit"]?.int ?? (query == nil && args["offset"] == nil ? Int.max : 200)
    var target: (String, BookmarkWriterSnapshot)?
    for profile in state.profileOrder where profiles.contains(profile) {
      let engine = state.engineProfile(profile)
      guard seen.insert(engine).inserted else { continue }
      let view = try writer.snapshot(profile: profile)
      guard view.binding.engine == engine else { throw ControlRefusal.denied }
      let nodes = view.document["nodes"]?.object ?? [:]
      if listing {
        let roots = BookmarkFlat.roots(engine)
        let mapped = view.document["roots"]?[profile]
        var stack = [(mapped?["other"]?.string ?? roots.other, ""), (mapped?["bar"]?.string ?? roots.bar, "")]
        var visited = Set<String>()
        while let (key, folder) = stack.popLast() {
          guard visited.insert(key).inserted, let node = nodes[key] else { continue }
          var row: JSONObject = ["profileId": .string(profile), "id": .string(key), "title": node["title"] ?? "",
            "kind": node["kind"] ?? "", "parentId": node["parentId"] ?? .null]
          if node["kind"] == "folder" {
            let path = [folder, node["title"]?.string ?? ""].filter { !$0.isEmpty }.joined(separator: " / ")
            for child in (node["children"]?.array ?? []).reversed() {
              if let id = child.string { stack.append((id, path)) }
            }
            if query != nil { continue }
          } else {
            row["url"] = owner ? node["url"] : node["url"]?.string.map { .string(controlAddress($0, owner: false)) }
            if let query {
              guard let url = row["url"]?.string, (try? validateURL(url)) != nil,
                query.isEmpty || [node["title"]?.string ?? "", url, folder].contains(where: { $0.localizedCaseInsensitiveContains(query) })
              else { continue }
              row["folder"] = .string(folder)
            }
          }
          if skip > 0 { skip -= 1; continue }
          rows.append(.object(row))
          if rows.count == limit { return ["bookmarks": .array(rows), "blockedProfiles": JSONValue(blockedCount)] }
        }
      } else if handler == .add_bookmark || nodes[id] != nil {
        guard target == nil else { throw ControlRefusal.not_found }
        target = (profile, view)
      }
    }
    if listing { return ["bookmarks": .array(rows), "blockedProfiles": JSONValue(blockedCount)] }
    guard let (profile, view) = target else { throw ControlRefusal.not_found }
    var edits = [BookmarkMutation]()
    if handler == .add_bookmark {
      guard let url = args["url"] else { throw ControlRefusal.invalid_arguments }
      edits.append(BookmarkMutation(method: "addBookmark", args: [
        ["profileId": .string(profile), "url": url, "title": args["title"] ?? url]
      ]))
    } else {
      let nodes = view.document["nodes"]?.object ?? [:]
      guard let node = nodes[id], node["kind"] == "url", node["parentId"]?.string != nil else { throw ControlRefusal.not_found }
      var expected: JSONObject = [id: node]
      let edit: BookmarkMutation
      switch handler {
      case .move_bookmark:
        guard let parent = args["parent"]?.string, let folder = nodes[parent], folder["kind"] == "folder" else {
          throw ControlRefusal.not_found
        }
        expected[parent] = folder
        edit = BookmarkMutation(method: "moveBookmark", args: [.string(id), .string(parent)])
      case .rename_bookmark:
        guard let title = args["title"], title.string?.jsTrim().isEmpty == false else { throw ControlRefusal.invalid_arguments }
        edit = BookmarkMutation(method: "updateBookmark", args: [.string(id), ["title": title]])
      case .remove_bookmark:
        edit = BookmarkMutation(method: "removeBookmark", args: [.string(id)])
      default: throw ControlRefusal.unsupported
      }
      edits = [BookmarkMutation(method: "expectBookmarkNodes", args: [.object(expected)]), edit]
    }
    guard allowed(), NativeBookmarkOwner.writableCurrent === writer else { throw ControlRefusal.denied }
    let saved = try writer.submit(profile: profile, mutations: edits, binding: view.binding)
    return ["success": true, "id": handler == .add_bookmark ? saved.results.first ?? .null : .string(id)]
  }
}

extension Download {
  func allowsControl(_ action: DownloadAction) -> Bool {
    switch action {
    case .open, .reveal:
      return allows(action, fileExists: state == "finished" && !path.isEmpty && FileManager.default.fileExists(atPath: path))
    case .pause, .resume, .cancel:
      return (isChromiumDownload || id.hasPrefix("wk-download-")) && allows(action)
    default: return false
    }
  }
}
