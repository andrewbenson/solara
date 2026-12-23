import Foundation

public final class UserScripts: @unchecked Sendable {
  public static let shared = UserScripts()
  public static let work = DispatchQueue(label: "solara.userscripts", qos: .utility)

  private static let lockAttempts = 200
  private static let lockRetryMicroseconds: useconds_t = 50_000
  public var emit: (@Sendable () -> Void)?
  private var source: DispatchSourceFileSystemObject?
  private var lastSignature: String?

  private struct Refused: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
  }

  private var dir: URL? { try? DocumentPaths.documentURL("Scripts") }

  public func start() {
    UserScripts.work.async { self.arm() }
  }

  public func stop() {
    UserScripts.work.async {
      self.source?.cancel()
      self.source = nil
      self.lastSignature = nil
    }
  }

  private func arm() {
    guard !DocumentStore.safeMode, source == nil, let dir else { return }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let fd = open(dir.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
    guard fd >= 0 else { return }
    let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: UserScripts.work)
    watch.setEventHandler { [weak self, weak watch] in
      guard let self, let watch, self.source === watch else { return }
      if !watch.data.isDisjoint(with: [.delete, .rename]) {
        watch.cancel()
        self.source = nil
        self.arm()
        self.emit?()
        return
      }
      self.noticeChange()
    }
    watch.setCancelHandler { close(fd) }
    source = watch
    lastSignature = signature(dir)
    watch.resume()
  }

  private func noticeChange() {
    guard let dir else { return }
    let now = signature(dir)
    guard now != lastSignature else { return }
    lastSignature = now
    emit?()
  }

  private func signature(_ dir: URL) -> String {
    var st = stat()
    return ["generation", "published", "extension"].map { name in
      lstat(dir.appendingPathComponent(name).path, &st) == 0 ? "\(st.st_ino):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec)" : "-"
    }.joined(separator: "|")
  }

  public func read(_ snapshot: (URL) throws -> [String: Any] = { _ in ["state": "empty"] }) -> [String: Any] {
    guard !DocumentStore.safeMode else { return ["state": "empty", "error": "Automatic user scripts are paused in safe mode."] }
    guard let dir else { return ["state": "invalid", "error": "\(Bundle.main.productName) has no data folder"] }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let parent = open(dir.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard parent >= 0 else { return ["state": "invalid", "error": "Scripts must be a plain directory."] }
    defer { close(parent) }
    let lock = openat(parent, ".lock", O_RDONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
    guard lock >= 0 else { return ["state": "busy"] }
    defer { close(lock) }
    var locked = false
    for attempt in 0..<UserScripts.lockAttempts {
      if flock(lock, LOCK_SH | LOCK_NB) == 0 {
        locked = true
        break
      }
      if errno != EWOULDBLOCK || attempt == UserScripts.lockAttempts - 1 { break }
      usleep(UserScripts.lockRetryMicroseconds)
    }
    guard locked else { return ["state": "busy"] }
    defer { flock(lock, LOCK_UN) }

    do {
      var folder = try snapshot(dir.deletingLastPathComponent())
      folder["token"] = "\(folder["state"] ?? "")|\(folder["generation"] ?? 0)|\(folder["token"] ?? "")"
      return folder
    } catch {
      return ["state": "invalid", "error": "Cannot verify installed scripts. Install them again."]
    }
  }

  public func readStatus() -> String? {
    guard let dir, let data = try? Data(contentsOf: dir.appendingPathComponent("status.json")),
      var status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let profiles = status["profiles"] as? [String: [String: Any]] else { return nil }
    status["profiles"] = profiles.filter { $0.value["ok"] as? Bool != true }
    guard let saved = try? JSONSerialization.data(withJSONObject: status) else { return nil }
    return String(decoding: saved, as: UTF8.self)
  }

  public func writeStatus(_ json: String) throws {
    guard !DocumentStore.safeMode else { throw Refused("Automatic user scripts are paused in safe mode.") }
    guard let dir else { throw Refused("\(Bundle.main.productName) has no data folder") }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(json.utf8).write(to: dir.appendingPathComponent("status.json"), options: .atomic)
  }
}
