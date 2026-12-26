import Darwin
import Foundation
#if SWIFT_PACKAGE
import SolaraModel
#endif

struct ControlClient {
  enum Failure: Error { case excluded(String), closed, unavailable, invalid, refused(String), ambiguous(JSONValue), menu(String, JSONValue) }

  let directory: URL
  let registration: UUID
  let descriptor: JSONValue

  private func check(_ path: String, _ mode: mode_t) throws {
    var s = stat()
    guard lstat(path, &s) == 0, s.st_uid == getuid(), s.st_mode == mode else { throw Failure.unavailable }
  }

  private func key() throws -> String {
    let path = directory.appending(path: registration.uuidString + ".key").path
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw Failure.unavailable }
    defer { close(fd) }
    var s = stat()
    var bytes = [UInt8](repeating: 0, count: 1025)
    guard fstat(fd, &s) == 0, s.st_mode == S_IFREG | 0o600, s.st_uid == getuid(), s.st_nlink == 1,
      (16...1024).contains(s.st_size), read(fd, &bytes, bytes.count) == s.st_size,
      bytes.prefix(Int(s.st_size)).allSatisfy({ (33...126).contains($0) }) else { throw Failure.unavailable }
    return String(decoding: bytes.prefix(Int(s.st_size)), as: UTF8.self)
  }

  func call(_ name: String, _ arguments: JSONValue = [:]) throws -> JSONValue {
    let path = directory.appending(path: "v1.sock").path
    guard access(path, F_OK) == 0 || errno != ENOENT else { throw Failure.closed }
    try check(directory.path, S_IFDIR | 0o700)
    try check(path, S_IFSOCK | 0o600)
    let id = UUID().uuidString
    let request: JSONValue = ["version": 1, "id": .string(id), "key": .string(try key()),
      "command": .string(AgentSelector.wireName(name, arguments)), "arguments": arguments]
    let body = Data(request.text().utf8)
    guard body.count <= descriptor["maxRequestBytes"]?.int ?? 0 else { throw Failure.refused("too_large") }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.invalid }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8CString.map { UInt8(bitPattern: $0) }) }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Failure.unavailable }
    defer { close(fd) }
    let deadline = DispatchTime.now() + .seconds(descriptor["timeoutSeconds"]?.int ?? 0)
    func wait(_ event: Int32) throws {
      var item = pollfd(fd: fd, events: Int16(event), revents: 0)
      let now = DispatchTime.now().uptimeNanoseconds
      guard now < deadline.uptimeNanoseconds,
        poll(&item, 1, Int32((deadline.uptimeNanoseconds - now) / 1_000_000)) > 0 else { throw Failure.unavailable }
    }
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.unavailable }
    let connected = withUnsafePointer(to: &address) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 || errno == EINPROGRESS else { throw errno == ECONNREFUSED ? Failure.closed : Failure.unavailable }
    try wait(POLLOUT)
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { throw Failure.unavailable }
    var frame = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body
    while !frame.isEmpty {
      try wait(POLLOUT)
      let n = frame.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
      guard n > 0 else { throw Failure.unavailable }
      frame.removeFirst(n)
    }
    func receive(_ size: Int) throws -> Data {
      var data = Data(count: size)
      var offset = 0
      while offset < size {
        try wait(POLLIN)
        let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress?.advanced(by: offset), size - offset) }
        guard n > 0 else { throw Failure.unavailable }
        offset += n
      }
      return data
    }
    let size = try receive(4).reduce(0) { $0 * 256 + Int($1) }
    guard size > 0, size <= descriptor["maxResponseBytes"]?.int ?? 0 else { throw Failure.invalid }
    let response = try JSONValue.parseUnique(receive(size))
    guard response["version"] == 1, response["id"]?.string == id, response.object?.count == 3 else { throw Failure.invalid }
    if let code = response["error"]?["code"]?.string, descriptor["errors"]?[code]?.string != nil {
      if name == "run_command", code == "unsupported" || code == "denied", let reason = response["error"]?["reason"]?.string {
        throw Failure.excluded(reason)
      }
      if name == "run_command", let commands = response["error"]?["commands"] { throw Failure.menu(code, commands) }
      if code == "ambiguous", let matches = response["error"]?["matches"] { throw Failure.ambiguous(matches) }
      throw Failure.refused(code)
    }
    guard let result = response["result"], result.object != nil else { throw Failure.unavailable }
    return result
  }
}
