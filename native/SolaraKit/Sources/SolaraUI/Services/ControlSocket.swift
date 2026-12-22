import Darwin
import Foundation
import SolaraModel
import SolaraStore

@MainActor
public final class ControlSocket {
  public typealias TextReader = @MainActor (String, @escaping @MainActor (String?) -> Void) -> Void
  public static let textLimit = 524288
  private let grants: AgentGrants
  private let wire: ControlWire
  private let directory: URL
  private var path: String { directory.appending(path: "v1.sock").path }
  private var terminal: String { directory.appending(path: "cli.key").path }
  private let state: @MainActor () -> BrowserState?
  private let text: TextReader
  private var keys = [String: String]()
  private var listener: DispatchSourceRead?
  private var monitor: DispatchSourceFileSystemObject?
  private var connections = [Int32: Connection]()
  private var inode: ino_t?

  public init(root: URL, resources: URL, state: @escaping @MainActor () -> BrowserState?, text: @escaping TextReader) throws {
    grants = AgentGrants(root: root)
    directory = root.appending(path: "Control")
    wire = try ControlWire(resources)
    self.state = state
    self.text = text
  }

  public func refresh() throws {
    do {
      let policy = grants.read()
      guard policy.enabled else { stop(); return }
      if listener == nil { try start() }
      try watch()
      let live = grants.read()
      guard live.enabled else { stop(); return }
      for client in keys.keys where live.clients[client] == nil {
        keys[client] = nil
        if client == "terminal" { unlink(terminal) }
      }
      if live.clients["terminal"] != nil && keys["terminal"] == nil { _ = try rotate("terminal") }
      for connection in connections.values where !connection.allowed() { closeConnection(connection) }
    } catch {
      stop()
      throw error
    }
  }

  private func watch() throws {
    let fd = open(grants.file.path, O_EVTONLY | O_NOFOLLOW)
    guard fd >= 0 else { throw ControlRefusal.denied }
    monitor?.cancel()
    let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .attrib, .revoke], queue: .main)
    source.setCancelHandler { close(fd) }
    source.setEventHandler { [weak self] in
      guard let self, self.monitor?.handle == fd else { return }
      try? self.refresh()
    }
    monitor = source
    source.resume()
  }

  public func stop() {
    monitor?.cancel()
    monitor = nil
    listener?.cancel()
    listener = nil
    for connection in connections.values { closeConnection(connection) }
    if let inode, info(path)?.st_ino == inode { unlink(path) }
    inode = nil
    if keys["terminal"] != nil { unlink(terminal) }
    keys.removeAll()
  }

  private func info(_ path: String) -> stat? {
    var entry = stat()
    return lstat(path, &entry) == 0 ? entry : nil
  }

  public func rotate(_ client: String) throws -> String {
    guard listener != nil, !client.isEmpty, grants.read().clients[client] != nil else { throw ControlRefusal.denied }
    let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    if client == "terminal" {
      if let old = info(terminal) {
        guard old.st_uid == getuid(), old.st_mode == S_IFREG | 0o600, old.st_nlink == 1 else { throw ControlRefusal.denied }
      }
      let temp = directory.appending(path: UUID().uuidString).path
      let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { throw ControlRefusal.denied }
      defer { close(fd); unlink(temp) }
      guard key.withCString({ write(fd, $0, key.utf8.count) }) == key.utf8.count, rename(temp, terminal) == 0 else { throw ControlRefusal.denied }
    }
    keys[client] = key
    for connection in connections.values where connection.client == client { closeConnection(connection) }
    return key
  }

  func client(for key: String) -> String? {
    keys.first { $0.value.utf8.elementsEqual(key.utf8) }?.key
  }

  private func start() throws {
    guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST,
      let dir = info(directory.path), dir.st_uid == getuid(), dir.st_mode == S_IFDIR | 0o700 else { throw ControlRefusal.denied }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw ControlRefusal.denied }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8CString.map { UInt8(bitPattern: $0) }) }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw ControlRefusal.denied }
    defer { if listener == nil { close(fd) } }
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw ControlRefusal.denied }
    try withUnsafePointer(to: &address) { pointer in
      try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        if let old = info(path) {
          guard old.st_uid == getuid(), old.st_mode & S_IFMT == S_IFSOCK,
            connect(fd, addr, length) == -1, errno == ECONNREFUSED, info(path)?.st_ino == old.st_ino,
            unlink(path) == 0 else { throw ControlRefusal.denied }
        }
        guard bind(fd, addr, length) == 0 else { throw ControlRefusal.denied }
      }
    }
    inode = info(path)?.st_ino
    guard inode != nil, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else { throw ControlRefusal.denied }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    source.setCancelHandler { close(fd) }
    source.setEventHandler { [weak self] in self?.acceptPeer(fd) }
    listener = source
    source.resume()
  }

  private func acceptPeer(_ fd: Int32) {
    guard listener?.handle == UInt(fd) else { return }
    let peer = accept(fd, nil, nil)
    guard peer >= 0 else { return }
    var uid: uid_t = 0, gid: gid_t = 0, on: Int32 = 1
    guard connections.count < 8, getpeereid(peer, &uid, &gid) == 0, uid == getuid(),
      fcntl(peer, F_SETFL, O_NONBLOCK) == 0, fcntl(peer, F_SETFD, FD_CLOEXEC) == 0,
      setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0
    else { close(peer); return }
    let connection = Connection(peer, deadline: .now() + .seconds(wire.timeout))
    connections[peer] = connection
    connection.reader.setEventHandler { [weak self, weak connection] in
      guard let self, let connection else { return }
      self.readFrame(connection)
    }
    connection.reader.setCancelHandler { close(peer) }
    connection.reader.resume()
    connection.timer.schedule(deadline: connection.deadline)
    connection.timer.setEventHandler { [weak self, weak connection] in
      if let connection { self?.closeConnection(connection) }
    }
    connection.timer.resume()
  }

  @MainActor
  private final class Connection {
    let fd: Int32
    let reader: DispatchSourceRead
    let timer = DispatchSource.makeTimerSource(queue: .main)
    let deadline: DispatchTime
    var client: String?
    var allowed: @MainActor () -> Bool = { true }
    var buffer = Data()
    var length: Int?
    var dispatched = false

    init(_ fd: Int32, deadline: DispatchTime) {
      self.fd = fd
      self.deadline = deadline
      reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    }
  }

  private func closeConnection(_ connection: Connection) {
    guard connections[connection.fd] === connection else { return }
    connections[connection.fd] = nil
    connection.timer.cancel()
    connection.reader.cancel()
    shutdown(connection.fd, SHUT_RDWR)
  }

  private func readFrame(_ c: Connection) {
    guard !c.dispatched, DispatchTime.now() < c.deadline else { closeConnection(c); return }
    let remaining = (c.length ?? 4) - c.buffer.count
    var bytes = [UInt8](repeating: 0, count: min(remaining, 16384))
    let count = read(c.fd, &bytes, bytes.count)
    if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
    guard count > 0 else { closeConnection(c); return }
    c.buffer.append(contentsOf: bytes.prefix(count))
    guard count == remaining else { return }
    if c.length == nil {
      let length = c.buffer.reduce(0) { $0 * 256 + Int($1) }
      guard (1...wire.requestLimit).contains(length) else { closeConnection(c); return }
      c.length = length
      c.buffer.removeAll()
      return
    }
    c.dispatched = true
    guard let request = wire.request(c.buffer) else { closeConnection(c); return }
    c.buffer = Data()
    dispatch(request, c)
  }

  private func dispatch(_ request: ControlWire.Request, _ c: Connection) {
    func fail(_ reason: ControlRefusal) {
      reply(request.id, c, error: reason)
    }
    guard let client = client(for: request.key) else { fail(.unauthorized); return }
    c.client = client
    let policy = grants.read()
    guard policy.enabled, policy.clients[client] != nil else { fail(.unauthorized); return }
    if let reason = request.refusal { fail(reason); return }
    guard let snapshot = state() else { fail(.denied); return }
    let page: ControlPage
    do { page = try ControlPage(snapshot) }
    catch { fail(error as? ControlRefusal ?? .denied); return }
    let level = policy.level(client: client, profile: page.profile, incognito: false)
    guard level >= .read else { fail(.denied); return }
    c.allowed = { [weak self] in
      guard let self, self.keys[client] == request.key, let state = self.state(),
        let current = try? ControlPage(state), page.matches(current) else { return false }
      return self.grants.read().level(client: client, profile: current.profile, incognito: false) >= level
    }
    guard DispatchTime.now() < c.deadline, c.allowed() else { closeConnection(c); return }
    switch request.command {
    case "current_url":
      guard page.url.unicodeScalars.count <= 8192 else { fail(.too_large); return }
      reply(request.id, c, result: ["url": .string(page.url)])
    case "current_text":
      text(page.id) { [weak self, weak c] value in
        guard let self, let c else { return }
        guard let value else { self.reply(request.id, c, error: .no_page); return }
        let prefix = value.utf8.prefix(Self.textLimit)
        var end = prefix.endIndex
        while end != value.endIndex && value.utf8[end] & 0xc0 == 0x80 { end = value.utf8.index(before: end) }
        let text = String(decoding: value.utf8[..<end], as: UTF8.self)
        self.reply(request.id, c, result: ["text": .string(text), "truncated": .bool(end != value.endIndex)])
      }
    default: fail(.unsupported)
    }
  }

  private func reply(_ id: String, _ c: Connection, result: JSONValue? = nil, error: ControlRefusal? = nil) {
    var body: JSONObject = ["version": 1, "id": .string(id)]
    if let error { body["error"] = ["code": .string(error.rawValue)] }
    else { body["result"] = result }
    let data = Data(JSONValue.object(body).text().utf8)
    guard data.count <= wire.responseLimit else { closeConnection(c); return }
    c.buffer = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) }
    c.buffer.append(data)
    flush(c)
  }

  private func flush(_ c: Connection) {
    guard DispatchTime.now() < c.deadline, c.allowed() else { closeConnection(c); return }
    let n = c.buffer.withUnsafeBytes { write(c.fd, $0.baseAddress, $0.count) }
    if n > 0 { c.buffer.removeFirst(n) }
    else if errno != EAGAIN && errno != EINTR { closeConnection(c); return }
    if c.buffer.isEmpty { closeConnection(c); return }
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self, weak c] in
      if let c { self?.flush(c) }
    }
  }
}
