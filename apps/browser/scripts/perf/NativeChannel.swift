import AppKit
import CoreServices
import Darwin
import os

private struct Request: Decodable {
  let id: String
  let action: String
  let expires: Double
  let url: String?
  let window: String?
  let tab: String?
}

private struct Refusal: Error, CustomStringConvertible {
  let description: String
  init(_ message: String) { description = message }
}

private func code(_ text: String) -> UInt32 {
  text.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
}

private final class NativeChannel {
  private let directory: URL
  private let source: DispatchSourceFileSystemObject
  private let log = OSLog(subsystem: "com.solara.bench", category: .pointsOfInterest)

  static func now() -> Double { Date().timeIntervalSince1970 * 1000 }

  init?(directory: URL) {
    let fd = open(directory.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
      close(fd)
      return nil
    }
    self.directory = directory
    source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write,
      queue: DispatchQueue(label: "solara.bench.commands"))
    source.setCancelHandler { close(fd) }
    source.setEventHandler { self.receive() }
    source.resume()
  }

  private func receive() {
    let requestFile = directory.appendingPathComponent("request.json")
    let processing = directory.appendingPathComponent("processing.json")
    guard rename(requestFile.path, processing.path) == 0 else { return }
    defer { try? FileManager.default.removeItem(at: processing) }
    let fd = open(processing.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 8192,
      let input = try? file.read(upToCount: 8192), let request = try? JSONDecoder().decode(Request.self, from: input),
      request.expires > Self.now() else { return }
    var reply: [String: Any] = ["id": request.id]
    do {
      reply["result"] = try handle(request)
    } catch {
      reply["error"] = String(describing: error)
    }
    if let output = try? JSONSerialization.data(withJSONObject: reply) {
      try? output.write(to: directory.appendingPathComponent("reply.json"), options: .atomic)
    }
  }

  @MainActor private func scriptWindows() throws -> [NSObject] {
    guard let delegate = NSApp?.delegate as? NSObject, delegate.responds(to: NSSelectorFromString("appleScriptWindows")) else {
      throw Refusal("native scripting is unavailable")
    }
    return delegate.value(forKey: "appleScriptWindows") as? [NSObject] ?? []
  }

  @MainActor private func scriptTabs(_ window: NSObject) -> [NSObject] {
    window.value(forKey: "appleScriptTabs") as? [NSObject] ?? []
  }

  @MainActor private func snapshot() throws -> [String: Any] {
    let windows = try scriptWindows().compactMap { window -> [String: Any]? in
      guard let id = window.value(forKey: "uniqueID") as? String else { return nil }
      let tabs = scriptTabs(window).compactMap { tab -> [String: String]? in
        guard let id = tab.value(forKey: "uniqueID") as? String, let url = tab.value(forKey: "URL") as? String else { return nil }
        return ["id": id, "url": url]
      }
      let active = (window.value(forKey: "activeTab") as? NSObject)?.value(forKey: "uniqueID")
      return ["id": id, "tabs": tabs, "active": active ?? NSNull()]
    }
    return ["windows": windows]
  }

  @MainActor private func make(_ request: Request) throws {
    let event = NSAppleEventDescriptor(eventClass: code("core"), eventID: code("crel"),
      targetDescriptor: .currentProcess(), returnID: -1, transactionID: 0)
    event.setParam(NSAppleEventDescriptor(typeCode: code(request.action == "newTab" ? "DiaT" : "cwin")), forKeyword: code("kocl"))
    if let url = request.url {
      let properties = NSAppleEventDescriptor.record()
      properties.setDescriptor(NSAppleEventDescriptor(string: url), forKeyword: code("URL "))
      event.setParam(properties, forKeyword: code("prdt"))
    }
    guard let descriptor = event.aeDesc else { throw Refusal("could not encode the workspace command") }
    let status = AESendMessage(descriptor, nil, AESendMode(kAENoReply | kAENeverInteract), 0)
    guard status == noErr || status == errAETimeout else {
      throw Refusal("workspace command delivery failed (\(status))")
    }
  }

  @MainActor private func invoke(_ name: String, on receiver: NSObject, suite: String, event: String) throws {
    let selector = NSSelectorFromString(name)
    guard receiver.responds(to: selector),
      let description = NSScriptSuiteRegistry.shared().commandDescription(withAppleEventClass: code(suite), andAppleEventCode: code(event)) else {
      throw Refusal("native scripting command is unavailable")
    }
    let command = description.createCommandInstance()
    _ = receiver.perform(selector, with: command)
    if command.scriptErrorNumber != 0 { throw Refusal(command.scriptErrorString ?? "workspace command failed") }
  }

  @MainActor private func mutation(_ request: Request) throws -> () throws -> Void {
    if request.action == "newTab" || request.action == "newWindow" { return { try self.make(request) } }
    guard let windowId = request.window,
      let window = try scriptWindows().first(where: { ($0.value(forKey: "uniqueID") as? String) == windowId }) else {
      throw Refusal("workspace window is unavailable")
    }
    if request.action == "closeWindow" {
      return { try self.invoke("handleCloseScriptCommand:", on: window, suite: "core", event: "clos") }
    }
    guard let tabId = request.tab,
      let tab = scriptTabs(window).first(where: { ($0.value(forKey: "uniqueID") as? String) == tabId }) else {
      throw Refusal("workspace tab is unavailable")
    }
    switch request.action {
    case "activate":
      return { try self.invoke("handleFocusScriptCommand:", on: tab, suite: "DiaT", event: "abFc") }
    case "closeTab":
      return { try self.invoke("handleCloseScriptCommand:", on: tab, suite: "core", event: "clos") }
    case "navigate":
      guard let url = request.url else { throw Refusal("navigation requires a URL") }
      return { tab.setValue(url, forKey: "URL") }
    default:
      throw Refusal("unknown native bench action")
    }
  }

  private func handle(_ request: Request) throws -> [String: Any] {
    try DispatchQueue.main.sync {
      guard request.expires > Self.now() else { throw Refusal("native command expired") }
      switch request.action {
      case "ping": return ["at": Self.now()]
      case "scriptingReady":
        let windows = try scriptWindows()
        return ["ready": !windows.isEmpty]
      case "snapshot": return try snapshot()
      default:
        let perform = try mutation(request)
        let marker = OSSignpostID(log: log)
        let at = Self.now()
        os_signpost(.begin, log: log, name: "WorkspaceCommand", signpostID: marker, "%{public}@", request.action as NSString)
        defer { os_signpost(.end, log: log, name: "WorkspaceCommand", signpostID: marker) }
        try perform()
        return ["at": at]
      }
    }
  }
}

@_cdecl("SolaraNativeBenchStart")
func SolaraNativeBenchStart() {
  let environment = ProcessInfo.processInfo.environment
  guard environment["SOLARA_NATIVE_BENCH"] == "1", environment["SOLARA_BACKGROUND"] == "1",
    let data = environment["SOLARA_DATA_DIR"], data.hasPrefix("/"),
    let identifier = Bundle.main.bundleIdentifier, identifier.hasSuffix(".dev") || identifier.hasSuffix(".perf"),
    !Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
  unsetenv("DYLD_INSERT_LIBRARIES")
  _ = NativeChannel(directory: URL(fileURLWithPath: data).appendingPathComponent("native-bench", isDirectory: true))
}
