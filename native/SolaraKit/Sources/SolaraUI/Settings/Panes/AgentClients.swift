import Foundation
import SolaraModel

enum AgentApp: String, CaseIterable {
  case desktop = "Claude Desktop", code = "Claude Code", codex = "Codex", cursor = "Cursor", vscode = "VS Code"

  var relativePath: String {
    switch self {
    case .desktop: "Library/Application Support/Claude/claude_desktop_config.json"
    case .code: ".claude.json"
    case .codex: ".codex/config.toml"
    case .cursor: ".cursor/mcp.json"
    case .vscode: "Library/Application Support/Code/User/mcp.json"
    }
  }

  var section: String { self == .vscode ? "servers" : "mcpServers" }

  func detected(_ home: URL) -> Bool {
    let bundle: String? = switch self {
    case .desktop: "Claude"
    case .code: nil
    case .codex: "Codex"
    case .cursor: "Cursor"
    case .vscode: "Visual Studio Code"
    }
    let files = FileManager.default
    if let bundle, [home.path, ""].contains(where: { files.fileExists(atPath: $0 + "/Applications/" + bundle + ".app") }) { return true }
    if self == .code || self == .codex {
      let tool = self == .code ? "claude" : "codex"
      if [home.path + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"].contains(where: {
        files.isExecutableFile(atPath: $0 + "/" + tool)
      }) { return true }
    }
    var info = stat()
    return lstat(home.appending(path: relativePath).path, &info) == 0
  }
}

struct AgentEdit {
  let file: URL
  let original: Data?
  let updated: Data
  let snippet: String
  let replacing: Bool
  var backup: URL? { original == nil ? nil : backupFile }
  private let backupFile: URL

  init(file: URL, original: Data?, updated: Data, snippet: String, replacing: Bool) {
    self.file = file
    self.original = original
    self.updated = updated
    self.snippet = snippet
    self.replacing = replacing
    backupFile = file.appendingPathExtension("solara-backup-" + UUID().uuidString)
  }

  #if DEBUG
  var beforeSwap: () -> Void = {}
  #endif
  private static let limit = 4194304

  static func directory(_ file: URL, create: Bool) throws -> Int32 {
    var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    for name in file.deletingLastPathComponent().pathComponents.dropFirst() {
      let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      var next = openat(fd, name, flags)
      if next < 0, errno == ENOENT, create {
        if mkdirat(fd, name, 0o700) == 0 || errno == EEXIST { next = openat(fd, name, flags) }
      }
      let missing = next < 0 && errno == ENOENT
      close(fd)
      if missing && !create { return -1 }
      guard next >= 0 else { throw CocoaError(.fileReadNoPermission) }
      fd = next
    }
    return fd
  }

  static func read(_ file: URL) throws -> Data? {
    let parent = try directory(file, create: false)
    guard parent >= 0 else { return nil }
    defer { close(parent) }
    return try read(file, in: parent)
  }

  private static func read(_ file: URL, in parent: Int32) throws -> Data? {
    let fd = openat(parent, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0, errno == ENOENT { return nil }
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var s = stat()
    guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1, s.st_uid == getuid(),
      s.st_size <= limit else { throw CocoaError(.fileReadNoPermission) }
    let data = try handle.read(upToCount: limit + 1) ?? Data()
    guard data.count == s.st_size else { throw CocoaError(.fileReadUnknown) }
    return data
  }

  private func write(_ data: Data, to name: String, in parent: Int32) throws {
    let fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    do {
      try handle.write(contentsOf: data)
      try handle.synchronize()
    } catch {
      unlinkat(parent, name, 0)
      throw error
    }
  }

  func apply() throws {
    guard updated.count <= Self.limit else { throw CocoaError(.fileWriteUnknown) }
    let parent = try Self.directory(file, create: original == nil)
    guard parent >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(parent) }
    try publish(updated, replacing: original, in: parent, backup: backup)
  }

  private func publish(_ data: Data, replacing expected: Data?, in parent: Int32, backup: URL?) throws {
    guard try Self.read(file, in: parent) == expected else { throw CocoaError(.fileWriteUnknown) }
    let temp = backup?.lastPathComponent ?? UUID().uuidString
    try write(data, to: temp, in: parent)
    #if DEBUG
    beforeSwap()
    #endif
    guard renameatx_np(parent, temp, parent, file.lastPathComponent, UInt32(expected == nil ? RENAME_EXCL : RENAME_SWAP)) == 0 else {
      unlinkat(parent, temp, 0)
      throw CocoaError(.fileWriteUnknown)
    }
    guard let backup, let expected, (try? Self.read(backup, in: parent)) != expected else { return }
    if renameatx_np(parent, temp, parent, file.lastPathComponent, UInt32(RENAME_SWAP)) == 0,
      (try? Self.read(backup, in: parent)) == data { unlinkat(parent, temp, 0) }
    throw CocoaError(.fileWriteUnknown)
  }

  func checked() throws -> Self {
    guard updated.count <= Self.limit else { throw CocoaError(.fileWriteUnknown) }
    return self
  }
}

struct AgentEditor {
  let file: URL
  let app: AgentApp
  let helper: String
  let root: String
  private var invalid: CocoaError { CocoaError(.fileReadCorruptFile) }

  func preview(_ id: UUID) throws -> AgentEdit { try edit(id, removing: false) }

  func remove(_ id: UUID) throws {
    if try AgentEdit.read(file) != nil { try edit(id, removing: true).apply() }
  }

  func snippet(_ id: UUID) -> String {
    let args = JSONValue([root, id.uuidString])
    if app == .codex {
      return "[mcp_servers.solara]\ncommand = \(JSONValue.string(helper).text())\nargs = \(args.text())\n"
    }
    var entry: JSONObject = ["command": .string(helper), "args": args]
    if app == .vscode { entry["type"] = "stdio" }
    let config: JSONValue = [app.section: ["solara": .object(entry)]]
    return config.text()
  }

  private func validate(_ existing: JSONObject?, _ id: UUID, _ removing: Bool) throws {
    guard let existing else {
      if removing { throw invalid }
      return
    }
    guard Set(existing.keys).isSubset(of: ["type", "command", "args"]),
      existing["type"] == nil || existing["type"] == "stdio" else { throw invalid }
    if removing {
      guard existing["command"] == .string(helper), existing["args"] == JSONValue([root, id.uuidString]) else { throw invalid }
    } else {
      guard existing["command"] == "solara", existing["args"] == ["mcp"] else { throw invalid }
    }
  }

  private func edit(_ id: UUID, removing: Bool) throws -> AgentEdit {
    let original = try AgentEdit.read(file)
    let addition = snippet(id)
    if app == .codex {
      let toml = try AgentTOML(original ?? Data())
      try validate(toml.entry, id, removing)
      let updated = toml.updating(removing ? "" : addition)
      _ = try AgentTOML(updated)
      return try AgentEdit(file: file, original: original, updated: updated, snippet: addition, replacing: toml.entry != nil).checked()
    }
    let data = original ?? Data("{}".utf8)
    guard let config = try JSONValue.parseUnique(data).object,
      config[app.section] == nil || config[app.section]?.object != nil else { throw invalid }
    let existing = config[app.section]?["solara"]
    if existing != nil && existing?.object == nil { throw invalid }
    try validate(existing?.object, id, removing)
    let entry = try JSONValue.parse(addition)[app.section]?["solara"]
    let updated = try JSONMembers(data).changing(section: app.section, value: removing ? nil : entry)
    _ = try JSONValue.parseUnique(updated)
    return try AgentEdit(file: file, original: original, updated: updated, snippet: addition, replacing: existing != nil).checked()
  }
}

private struct JSONMembers {
  let bytes: [UInt8]
  init(_ data: Data) { bytes = Array(data) }

  func changing(section: String, value: JSONValue?) throws -> Data {
    var result = bytes
    var start = 0
    for key in [section, "solara"] {
      let members = try ranges(start)
      if let index = members.firstIndex(where: { $0.key == key }) {
        let item = members[index]
        if key == section { start = item.value.lowerBound; continue }
        if let value { result.replaceSubrange(item.value, with: value.text().utf8) }
        else {
          let lower = index == 0 ? item.start : members[index - 1].value.upperBound
          let upper = index == 0 && members.count > 1 ? members[1].start : item.value.upperBound
          result.removeSubrange(lower..<upper)
        }
      } else if let value, let brace = bytes[start...].firstIndex(of: 123) {
        let field: JSONValue = key == section ? ["solara": value] : value
        let addition = "\"\(key)\":" + field.text() + (members.isEmpty ? "" : ",")
        result.insert(contentsOf: addition.utf8, at: brace + 1)
      }
      break
    }
    return Data(result)
  }

  private func ranges(_ start: Int) throws -> [(key: String, start: Int, value: Range<Int>)] {
    var fields = [(String, Int, Range<Int>)]()
    var depth = 0, quoted = false, escaped = false, begin = start, colon = start
    for i in start..<bytes.count {
      let byte = bytes[i]
      if escaped { escaped = false; continue }
      if quoted && byte == 92 { escaped = true; continue }
      if byte == 34 { quoted.toggle(); continue }
      if quoted { continue }
      if depth == 1 {
        if byte == 58 { colon = i }
        if byte == 44 || byte == 125 {
          if colon > begin, let key = try JSONValue.parse(Data(bytes[begin..<colon])).string {
            fields.append((key, begin, (colon + 1)..<i))
          }
          if byte == 125 { break }
          begin = i + 1
        }
      }
      if byte == 123 || byte == 91 {
        if depth == 0 { begin = i + 1 }
        depth += 1
      }
      if byte == 125 || byte == 93 { depth -= 1 }
    }
    return fields
  }
}

struct AgentReview: Identifiable {
  let id: UUID
  let name: String
  let snippet: String
  let edit: AgentEdit?
}

struct AgentSkill: Decodable {
  let header: String
  let folders: [String: String]
  let files: [String: String]

  static let bundled: AgentSkill? = {
    guard let url = Bundle.main.url(forResource: "solara-skill", withExtension: "json"),
      let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(Self.self, from: data)
  }()

  func folder(_ app: AgentApp, home: URL) -> URL? {
    let target: String
    switch app {
    case .code: target = "claude-code"
    case .codex: target = "codex"
    case .cursor: target = "cursor"
    default: return nil
    }
    return folders[target].map { home.appending(path: $0) }
  }

  enum State: Equatable {
    case missing, installed, older, foreign
  }

  func state(_ folder: URL) -> State {
    do {
      let parent = try AgentEdit.directory(folder, create: false)
      guard parent >= 0 else { return .missing }
      defer { close(parent) }
      var info = stat()
      guard fstatat(parent, folder.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
        return errno == ENOENT ? .missing : .foreign
      }
      guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
        let data = try AgentEdit.read(folder.appending(path: "SKILL.md")),
        let text = String(data: data, encoding: .utf8),
        text.replacingOccurrences(of: "\r\n", with: "\n").hasPrefix(header) else { return .foreign }
      for (name, source) in files {
        if try AgentEdit.read(folder.appending(path: name)) != Data(source.utf8) { return .older }
      }
      return .installed
    } catch { return .foreign }
  }

  func apply(_ folder: URL, expected: State, remove: Bool) throws {
    let error = CocoaError(.fileWriteUnknown)
    guard expected != .foreign, !remove || expected != .missing, state(folder) == expected else { throw error }
    let fd = try AgentEdit.directory(folder, create: !remove)
    guard fd >= 0 else { throw error }
    defer { close(fd) }
    let manager = FileManager.default
    let temp = folder.deletingLastPathComponent().appending(path: ".solara-skill-" + UUID().uuidString)
    let name = folder.lastPathComponent
    let stage = temp.lastPathComponent
    if !remove {
      guard mkdirat(fd, stage, 0o700) == 0 else { throw error }
      do {
        for (path, text) in files {
          let file = temp.appending(path: path)
          try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
          try Data(text.utf8).write(to: file, options: .withoutOverwriting)
        }
        guard state(temp) == .installed, state(folder) == expected else { throw error }
        let mode = expected == .missing ? RENAME_EXCL : RENAME_SWAP
        guard renameatx_np(fd, stage, fd, name, UInt32(mode)) == 0 else { throw error }
      } catch {
        try? manager.removeItem(at: temp)
        throw error
      }
      if expected == .missing { return }
    } else {
      guard renameatx_np(fd, name, fd, stage, UInt32(RENAME_EXCL)) == 0 else { throw error }
    }
    guard state(temp) == expected else {
      _ = renameatx_np(fd, stage, fd, name, UInt32(remove ? RENAME_EXCL : RENAME_SWAP))
      throw error
    }
    try manager.removeItem(at: temp)
  }
}

struct SkillReview: Identifiable {
  let id = UUID()
  let app: AgentApp
  let folder: URL
  let state: AgentSkill.State
  let remove: Bool
  var action: String { remove ? "Remove" : state == .older ? "Update" : "Install" }
}
