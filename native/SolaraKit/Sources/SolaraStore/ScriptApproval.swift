import CoreFoundation
import CryptoKit
import Darwin
import Foundation

public struct ScriptApproval: Sendable {
  public static let refusal = "Scripts aren't approved or have changed. Install them again with solara scripts install FILE."
  private let root: URL
  private var scripts: URL { root.appendingPathComponent("Scripts") }
  private var record: PrivateAgentFile { PrivateAgentFile(file: root.appendingPathComponent("ScriptApproval.json")) }
  private var engine: URL { scripts.appendingPathComponent("extension") }
  private var published: URL { scripts.appendingPathComponent("published") }

  public init(root: URL) { self.root = root.resolvingSymlinksInPath() }

  fileprivate struct Entry: Codable, Equatable, Sendable {
    let path: String
    let hash: Data
    let rules: Data
  }

  public struct Change: Sendable {
    fileprivate let previous: String?
    fileprivate let next: Approval
  }

  fileprivate struct Approval: Codable, Sendable {
    fileprivate var generation = 0
    fileprivate var digest = ""
    fileprivate var entries: [Entry] = []
  }

  private struct Snapshot {
    var files: [String: Data] = [:]
    var approval = Approval()

    init() {}

    init(_ folder: URL) throws {
      let fd = try directory(folder)
      defer { close(fd) }
      guard try names(fd) == ["manifest.json", "generation", "js"] else { throw Invalid() }
      let marker = try file(fd, "generation", 32)
      guard marker.last == 10, let generation = Int(String(decoding: marker.dropLast(), as: UTF8.self)),
        generation > 0, marker == Data("\(generation)\n".utf8) else { throw Invalid() }
      try read(fd, generation: generation, marker: marker)
    }

    private mutating func read(_ fd: Int32, generation: Int, marker: Data) throws {
      let data = try file(fd, "manifest.json", 1 << 20)
      guard let manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        Set(manifest.keys) == ["manifest_version", "name", "version", "description", "content_scripts"],
        manifest["manifest_version"] as? Int == 3, manifest["name"] is String, manifest["description"] is String,
        manifest["version"] as? String == "1.\(generation / 65536 % 65536).\(generation % 65536)",
        let entries = manifest["content_scripts"] as? [[String: Any]], (1...256).contains(entries.count)
      else { throw Invalid() }
      files = ["manifest.json": data, "generation": marker]
      let js = openat(fd, "js", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard js >= 0 else { throw Invalid() }
      defer { close(js) }
      var expected = Set<String>()
      var size = 0
      for entry in entries {
        guard Set(entry.keys) == ["matches", "exclude_matches", "include_globs", "exclude_globs", "js", "run_at", "all_frames", "world"],
          ["matches", "exclude_matches", "include_globs", "exclude_globs"].allSatisfy({ entry[$0] is [String] }),
          let flag = entry["all_frames"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
          let timing = entry["run_at"] as? String, ["document_start", "document_end", "document_idle"].contains(timing),
          let world = entry["world"] as? String, ["MAIN", "ISOLATED"].contains(world),
          let paths = entry["js"] as? [String], paths.count == 1, let path = paths.first,
          path.wholeMatch(of: #/js/[a-z0-9-]{1,64}\.js/#) != nil else { throw Invalid() }
        let name = String(path.dropFirst(3))
        if expected.insert(name).inserted {
          let bytes = try file(js, name, 64 << 20)
          size += bytes.count
          guard size <= 256 << 20 else { throw Invalid() }
          files[path] = bytes
        }
        let rules = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
        approval.entries.append(Entry(path: path, hash: Data(SHA256.hash(data: files[path]!)), rules: rules))
      }
      guard try names(js) == expected else { throw Invalid() }
      approval.generation = generation
      approval.digest = digest
    }

    var digest: String {
      var hash = SHA256()
      for path in files.keys.sorted() {
        hash.update(data: Data((path + "\0").utf8))
        hash.update(data: Data(SHA256.hash(data: files[path]!)))
      }
      return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
  }

  private struct Invalid: Error {}

  private static func directory(_ url: URL) throws -> Int32 {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
    guard fd >= 0 else { throw Invalid() }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_uid == getuid() else {
      close(fd)
      throw Invalid()
    }
    return fd
  }

  private static func names(_ fd: Int32) throws -> Set<String> {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == getuid(), let stream = fdopendir(dup(fd)) else { throw Invalid() }
    defer { closedir(stream) }
    var result = Set<String>()
    while true {
      errno = 0
      guard let item = readdir(stream) else {
        guard errno == 0 else { throw Invalid() }
        return result
      }
      let name = withUnsafeBytes(of: item.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
      if name != "." && name != ".." { result.insert(name) }
    }
  }

  private static func file(_ fd: Int32, _ name: String, _ limit: Int) throws -> Data {
    let node = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
    guard node >= 0 else { throw Invalid() }
    let handle = FileHandle(fileDescriptor: node, closeOnDealloc: true)
    var st = stat()
    guard fstat(node, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_uid == getuid(),
      st.st_size <= limit else { throw Invalid() }
    let bytes = try handle.read(upToCount: limit + 1) ?? Data()
    guard bytes.count == st.st_size else { throw Invalid() }
    return bytes
  }

  public func check(stage: String, generation: Int, digest: String, removing: Bool) throws -> Change {
    guard generation > 0 else { throw Invalid() }
    let previous = try? record.load(Approval.self)
    if stage.isEmpty {
      guard removing, digest == Snapshot().digest else { throw Invalid() }
      return Change(previous: previous?.digest, next: Approval(generation: generation, digest: digest))
    }
    guard stage.wholeMatch(of: /\.extension-[a-f0-9]{12}/) != nil else { throw Invalid() }
    let next = try Snapshot(scripts.appendingPathComponent(stage)).approval
    guard next.generation == generation, next.digest == digest else { throw Invalid() }
    if removing {
      guard let old = previous else { throw Invalid() }
      let kept = Set(next.entries.map(\.path))
      let removed = Set(old.entries.map(\.path)).subtracting(kept)
      guard generation > old.generation, removed.count == 1,
        old.entries.filter({ kept.contains($0.path) }) == next.entries else { throw Invalid() }
    }
    return Change(previous: previous?.digest, next: next)
  }

  public func save(_ change: Change) throws {
    guard (try? record.load(Approval.self))?.digest == change.previous else { throw Invalid() }
    try record.save(change.next)
  }

  private func exists(_ url: URL) -> Bool {
    var st = stat()
    return lstat(url.path, &st) == 0
  }

  private func verified() throws -> Snapshot {
    let approved = try record.load(Approval.self)
    let snapshot = try Snapshot(published)
    guard snapshot.approval.generation == approved.generation, snapshot.approval.digest == approved.digest else { throw Invalid() }
    return snapshot
  }

  public var approvedIDs: [String] {
    let entries = (try? record.load(Approval.self))?.entries ?? []
    return Set(entries.map { String($0.path.dropFirst(3).dropLast(3)) }).sorted()
  }

  public var hasScripts: Bool {
    (try? record.load(Approval.self))?.entries.isEmpty == false
  }

  public func needsInstall() -> Bool {
    if exists(published) { return (try? verified()) == nil }
    if exists(engine) || hasScripts { return true }
    guard let fd = try? Self.directory(scripts.appendingPathComponent("scripts")) else { return false }
    defer { close(fd) }
    return (try? Self.names(fd).contains { !$0.hasPrefix(".") }) ?? true
  }

  public func prepare(legacy: Bool) throws {
    let first = !exists(record.file)
    if first {
      var approval = Approval()
      if legacy, !exists(published), let old = try? Snapshot(engine),
        let fd = try? Self.directory(scripts) {
        defer { close(fd) }
        if let data = try? Self.file(fd, "status.json", 1 << 20),
          let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          status["generation"] as? Int == old.approval.generation,
          let profiles = status["profiles"] as? [String: [String: Any]],
          profiles.values.contains(where: { $0["ok"] as? Bool == true || $0["disabled"] as? Bool == true }) {
          approval = old.approval
        }
      }
      try record.save(approval)
    }
    guard exists(scripts), let fd = try? Self.directory(scripts) else { return }
    defer { close(fd) }
    if first && exists(engine) {
      if exists(published) { try retire() }
      else { try FileManager.default.moveItem(at: engine, to: published) }
    }
    _ = try reconcile()
  }

  public func stop() { try? retire() }

  private func retire() throws {
    guard exists(engine) else { return }
    let saved = scripts.appendingPathComponent(".unapproved-" + UUID().uuidString)
    try FileManager.default.moveItem(at: engine, to: saved)
  }

  public func reconcile() throws -> [String: Any] {
    let path = engine.path
    let fd = try Self.directory(scripts)
    defer { close(fd) }
    let marker = try? Self.file(fd, "generation", 32)
    let written = marker.flatMap { Int(String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    guard exists(published) else {
      try retire()
      if hasScripts { return ["state": "invalid", "generation": written, "path": path, "error": Self.refusal] }
      return written > 0 ? ["state": "absent", "generation": written, "path": path] : ["state": "empty"]
    }
    guard let snapshot = try? verified(), snapshot.approval.generation >= written,
      marker != nil || !exists(scripts.appendingPathComponent("generation")) else {
      try retire()
      return ["state": "invalid", "generation": written, "path": path, "error": Self.refusal]
    }
    if (try? Snapshot(engine).approval.digest) != snapshot.approval.digest || !readOnly(snapshot) {
      try materialize(snapshot, in: fd)
    }
    return ["state": "ready", "generation": snapshot.approval.generation, "path": path, "token": snapshot.approval.digest]
  }

  private func readOnly(_ snapshot: Snapshot) -> Bool {
    for name in snapshot.files.keys {
      var st = stat()
      guard lstat(engine.appendingPathComponent(name).path, &st) == 0, st.st_mode & 0o777 == 0o400 else { return false }
    }
    for folder in [engine, engine.appendingPathComponent("js")] {
      var st = stat()
      guard lstat(folder.path, &st) == 0, st.st_mode & 0o777 == 0o500 else { return false }
    }
    return true
  }

  private func materialize(_ snapshot: Snapshot, in fd: Int32) throws {
    let stage = scripts.appendingPathComponent(".scripts-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer {
      for folder in [stage, stage.appendingPathComponent("js")] {
        if let node = try? Self.directory(folder) {
          _ = fchmod(node, 0o700)
          close(node)
        }
      }
      try? FileManager.default.removeItem(at: stage)
    }
    try FileManager.default.createDirectory(at: stage.appendingPathComponent("js"), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    for (name, bytes) in snapshot.files {
      let file = stage.appendingPathComponent(name)
      try bytes.write(to: file, options: .withoutOverwriting)
      guard chmod(file.path, 0o400) == 0 else { throw Invalid() }
    }
    guard try Snapshot(stage).approval.digest == snapshot.approval.digest,
      chmod(stage.appendingPathComponent("js").path, 0o500) == 0, chmod(stage.path, 0o500) == 0 else { throw Invalid() }
    if exists(engine) {
      guard renameatx_np(AT_FDCWD, stage.path, fd, "extension", UInt32(RENAME_SWAP)) == 0 else { throw Invalid() }
    } else {
      try FileManager.default.moveItem(at: stage, to: engine)
    }
  }
}
