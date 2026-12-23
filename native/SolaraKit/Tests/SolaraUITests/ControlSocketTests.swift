import Darwin
import Foundation
import SolaraModel
import SolaraStore
import Testing
@testable import SolaraUI

@MainActor
struct ControlSocketTests {
  private let profile = Profile(id: "default", name: "A", color: "blue", icon: nil, createdAt: 1)
  private var resources: URL {
    URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../apps/cli/solara_cli").standardizedFileURL
  }

  @Test func textCannotStartAfterCancellationOrReplacement() {
    let read = ControlSocket.TextRequest(tabId: "t") { true }
    #expect(read.canIssue())
    read.documentCurrent = { false }
    #expect(!read.canIssue())
    read.documentCurrent = { true }
    read.cancel()
    #expect(!read.canIssue())
    let revoked = ControlSocket.TextRequest(tabId: "t") { false }
    #expect(!revoked.canIssue())
  }

  @Test func updateRequiresOwnerEvenAtDeveloper() {
    for name in ["update_check", "update", "update_status", "update_restart", "quit", "restart"] {
      for client in ["agent", "raycast"] {
        #expect(!ControlWire.allowsAppCommand(name, client: client, cap: .developer))
      }
      #expect(ControlWire.allowsAppCommand(name, client: "terminal", cap: .act))
      #expect(ControlWire.allowsAppCommand(name, client: "terminal", cap: .read) == ["update_check", "update_status"].contains(name))
    }
  }

  @Test func nonOwnerKeysCannotReachUpdater() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "u\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["agent"] = AgentClient(cap: .developer)
      $0.clients["raycast"] = AgentClient(cap: .developer)
    }
    let server = try ControlSocket(root: root, resources: resources, state: {
      BrowserState(settings: Settings.hydrated(from: nil))
    }, text: { _, done in done(nil) })
    defer { server.stop() }
    server.update = { _, _ in Issue.record("Unexpected updater call"); return [:] }
    try server.refresh()
    let path = root.appending(path: "Control/v1.sock").path
    for client in ["agent", "raycast"] {
      let key = try server.rotate(client)
      for name in Array(ControlWire.appCommands.keys) + ["config_get", "config_set", "config_list", "bug", "_mcp_tools",
        "scripts_install", "scripts_test", "scripts_list", "scripts_uninstall"] {
        let arguments: JSONValue = switch name {
        case "update_restart": ["build": "2"]
        case "scripts_test": ["url": "https://example.test/"]
        case "config_get": ["key": "appearance"]
        case "config_set": ["key": "showFullUrl", "value": "true"]
        default: [:]
        }
        let reply = try await exchange(path, key, name, arguments)
        #expect(reply["error"]?["code"] == "denied")
      }
    }
  }

  @Test func quitNeedsThePreviewingInstance() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "q\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["terminal"] = AgentClient(cap: .act)
    }
    let server = try ControlSocket(root: root, resources: resources, state: {
      BrowserState(settings: Settings.hydrated(from: nil))
    }, text: { _, done in done(nil) })
    defer { server.stop() }
    var calls = [String]()
    server.update = { name, _ in calls.append(name); return ["status": "quitting"] }
    server.interruptions = { $0(["downloads": 2]) }
    try server.refresh()
    let path = root.appending(path: "Control/v1.sock").path
    let key = try server.rotate("terminal")
    let preview = try await exchange(path, key, "restart", [:])
    #expect(preview["result"]?["interruptions"]?["downloads"] == 2)
    #expect(preview["result"]?["pid"]?.int == Int(getpid()))
    let instance = try #require(preview["result"]?["instance"]?.string)
    let stale = try await exchange(path, key, "restart", ["instance": "other"])
    #expect(stale["error"]?["code"] == "not_found")
    #expect(calls.isEmpty)
    let accepted = try await exchange(path, key, "restart", ["instance": .string(instance)])
    #expect(accepted["result"]?["status"] == "quitting")
    #expect(calls == ["restart"])
  }

  private func exchange(_ path: String, _ key: String, _ name: String, _ arguments: JSONValue) async throws -> JSONValue {
    let body: JSONValue = ["version": 1, "id": "a", "command": .string(name), "arguments": arguments, "key": .string(key)]
    let data = Data(body.text().utf8)
    let reply = try await Task.detached {
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      guard fd >= 0 else { throw ControlRefusal.denied }
      defer { close(fd) }
      var timeout = timeval(tv_sec: 5, tv_usec: 0)
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8CString.map { UInt8(bitPattern: $0) }) }
      let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
      }
      let frame = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data
      var length: UInt32 = 0
      guard connected == 0, setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
        frame.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == frame.count,
        recv(fd, &length, 4, MSG_WAITALL) == 4, length.bigEndian < 1024 else { throw ControlRefusal.denied }
      let size = Int(length.bigEndian)
      var result = Data(count: size)
      guard result.withUnsafeMutableBytes({ recv(fd, $0.baseAddress, size, MSG_WAITALL) }) == size else { throw ControlRefusal.denied }
      return result
    }.value
    return try JSONValue.parse(reply)
  }

  @Test func handlerSchemas() throws {
    let wire = try ControlWire(resources)
    let rows = try JSONValue.parse(Data(contentsOf: resources.appending(path: "commands.json"))).array ?? []
    for row in rows {
      let name = row["name"]!.string!
      if name == "exec" { continue }
      var args: JSONObject = [:]
      for key in row["inputSchema"]!["required"]!.array!.compactMap(\.string) {
        switch key {
        case "fields": args[key] = [["selector": "input", "value": "a"]]
        case "width", "height": args[key] = 320
        default: args[key] = .string(key == "operation" ? "tab.pin" : key == "url" ? "https://example.test/" : "a")
        }
      }
      func request(_ args: JSONObject) -> ControlWire.Request? {
        let body: JSONValue = ["version": 1, "id": "a", "command": .string(name), "arguments": .object(args), "key": "fixture"]
        return wire.request(Data(body.text().utf8))
      }
      #expect(request(args)?.refusal == nil, "\(name)")
      args[args["target_id"] == nil ? "target_id" : "sessionId"] = "legacy"
      #expect(request(args)?.refusal == .invalid_arguments)
    }
  }

  @Test func toolArgumentsAndEngineReplies() throws {
    let wire = try ControlWire(resources)
    func request(_ name: String, _ args: JSONValue) throws -> ControlWire.Request {
      let body: JSONValue = ["version": 1, "id": "a", "command": .string(name), "arguments": args, "key": "fixture"]
      return try #require(wire.request(Data(body.text().utf8)))
    }
    let basic = try request("network", ["target_id": "t"])
    let detail = try request("network", ["target_id": "t", "include_bodies": true])
    #expect(basic.access == .read)
    #expect(detail.access == .developer)
    let raw = #"{"requests":[{"method":"GET","url":"https://test.org/?q=[redacted]","resourceType":"Fetch","startMs":1,"responseBody":"ok"}]}"#
    #expect(throws: ControlRefusal.denied) { try wire.toolResult(raw, for: basic) }
    #expect(try wire.toolResult(raw, for: detail)["requests"]?.array?.count == 1)
    #expect(throws: ControlRefusal.denied) { try wire.toolResult(raw.replacingOccurrences(of: "[redacted]", with: "secret"), for: detail) }
    let click = try request("click", ["target_id": "t", "selector": "button"])
    #expect(click.access == .act)
    #expect(throws: ControlRefusal.busy) { try wire.toolResult(#"{"error":"busy"}"#, for: click) }
    for invalid in ["{}", #"{"success":true,"value":"leak"}"#, #"{"success":true,"success":false}"#, #"{"error":"unexpected"}"#] {
      #expect(throws: ControlRefusal.denied) { try wire.toolResult(invalid, for: click) }
    }
    #expect(try request("evaluate", ["target_id": "t", "expression": .string(String(repeating: "é", count: 8193))]).refusal == .invalid_arguments)
    #expect(try request("network", ["target_id": "t", "duration_ms": 99]).refusal == .invalid_arguments)
    #expect(try request("fill_form", ["target_id": "t", "fields": [["selector": "a", "value": "b", "read": true]]]).refusal == .invalid_arguments)
  }

  @Test func pageToolsRequireAnExplicitPermittedTab() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.test/"]])).result?.string)
    let id = try #require(store.state.activeTabId(window))
    var state = store.state
    for handler in ControlHandler.allCases where handler.pageTool {
      var plan = ControlPlan(handler: handler, args: ["target_id": .string(id)], state: state, available: [], owner: false)
      #expect(throws: ControlRefusal.not_found) { try plan.resolve() }
      plan.readable = ["default"]
      #expect(throws: ControlRefusal.denied) { try plan.resolve() }
      var missing = ControlPlan(handler: handler, args: [:], state: state, available: ["default"], owner: false)
      #expect(throws: ControlRefusal.invalid_arguments) { try missing.resolve() }
    }
    state.tabs[id]?.unloaded = true
    var asleep = ControlPlan(handler: .console, args: ["target_id": .string(id)], state: state, available: ["default"], owner: false)
    #expect(throws: ControlRefusal.asleep) { try asleep.resolve() }
    state.windows[window]?.incognito = true
    var hidden = ControlPlan(handler: .evaluate, args: ["target_id": .string(id)], state: state, available: ["default"], owner: false)
    #expect(throws: ControlRefusal.not_found) { try hidden.resolve() }
  }

  @Test func movesCheckBothProfilesAndPreviewByClient() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let first = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.test/"]])).result?.string)
    let tab = try #require(store.state.activeTabId(first))
    let other = try #require(try store.dispatch(Command("createProfile", [["name": "Other"]])).result?.string)
    let second = try #require(try store.dispatch(Command("createWindow", [["profileId": .string(other)]])).result?.string)
    let before = store.state
    for owner in [false, true] {
      for explicit in [nil, true, false] as [Bool?] {
        var args: JSONObject = ["id": .string(tab), "window": .string(second)]
        args["dry_run"] = explicit.map(JSONValue.bool)
        var plan = ControlPlan(handler: .move_tab, args: args, state: before, available: ["default", other], owner: owner)
        guard case .sidebar(let edit) = try plan.resolve() else { Issue.record("Missing sidebar plan"); return }
        #expect(plan.profiles == ["default", other])
        #expect(edit["dryRun"]?.bool == (explicit ?? !owner))
        #expect(store.state == before)
      }
    }
    var hidden = ControlPlan(handler: .list_sidebar, args: [:], state: before, available: ["default"], owner: false)
    guard case let .listing(allowed, count) = try hidden.resolve() else { Issue.record("Missing listing"); return }
    let result = try hidden.listing(allowed, blocked: count) { _ in [] }
    #expect(count == 1)
    #expect(!result.text().contains(other))
    #expect(!result.text().contains(second))
  }

  @Test func openBlankOrSearchWithDestinationEngine() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [])).result?.string)
    var state = store.state
    let engine = state.engineProfile("default")
    state.settings["extensionSearchEngines"] = [
      ["profile": "other-engine", "extensionId": "other", "url": "https://other.test/?q=%s", "isDefault": true],
      ["profile": .string(engine), "extensionId": "mine", "name": "Mine", "keyword": "mine", "url": "https://mine.test/?q=%s", "isDefault": true]
    ]
    func options(_ args: JSONObject) throws -> JSONValue {
      var plan = ControlPlan(handler: .open_tab, args: args, state: state, available: ["default"], owner: false)
      guard case .commands(let commands, _) = try plan.resolve() else { throw ControlRefusal.unsupported }
      #expect(plan.profiles == ["default"])
      #expect(commands.first?.args.first == .string(window))
      return try #require(commands.first?.args.last)
    }
    #expect(try options([:]) == ["background": true])
    #expect(try options(["search": "a & b"])["url"] == "https://mine.test/?q=a%20%26%20b")
    #expect(throws: ControlRefusal.invalid_arguments) { try options(["url": "https://a.test", "search": "x"]) }
    #expect(throws: ControlRefusal.invalid_arguments) { try options(["search": "  "]) }
  }

  @Test func invalidActionsAndImplicitPrivateTargetsAreRefused() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    try store.dispatch(Command("createWindow", [["incognito": true]]))
    let before = store.state
    for url in ["file:///tmp/x", "https://user@example.test/", "https://example.test:99999/"] {
      var open = ControlPlan(handler: .open_tab, args: ["url": .string(url)], state: before, available: ["default"], owner: true)
      #expect(throws: ControlRefusal.invalid_arguments) { try open.resolve() }
    }
    var create = ControlPlan(handler: .new_window, args: [:], state: before, available: ["default"], owner: true)
    #expect(throws: ControlRefusal.not_found) { try create.resolve() }
    #expect(store.state == before)
  }

  @Test func restrictedSettingsAndDownloads() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    try store.dispatch(Command("createWindow", []))
    var state = store.state
    for handler in [ControlHandler.config_get, .config_list, .config_set, .bug] {
      var plan = ControlPlan(handler: handler, args: ["key": "appearance"], state: state, available: ["default"], owner: false)
      #expect(throws: ControlRefusal.denied) { try plan.resolve() }
    }
    state.downloads = [
      Download(json: ["id": "A", "profile": "", "filename": "/secret/file.txt", "state": "downloading"]),
      Download(json: ["id": "B", "profile": "", "offTheRecord": true, "filename": "secret"]),
      Download(json: ["id": "C", "profile": "unknown", "filename": "secret"]),
    ]
    var plan = ControlPlan(handler: .list_downloads, args: [:], state: state, available: ["default"], owner: false)
    _ = try plan.resolve()
    let result = plan.downloads()
    #expect(result["downloads"]?.array?.count == 1)
    #expect(result["downloads"]?.array?.first?["filename"] == "file.txt")
    #expect(!result.text().contains("secret"))
    for id in ["B", "C", "missing"] {
      var cancel = ControlPlan(handler: .cancel_download, args: ["id": .string(id)], state: state, available: ["default"], owner: true)
      #expect(throws: ControlRefusal.not_found) { try cancel.resolve() }
    }
  }

  @Test func sharedCollectionsRequireEveryAlias() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    var state = store.state
    state.profiles["shared"] = Profile(id: "shared", name: "Shared", color: "blue", icon: nil, createdAt: 2, dataId: "default")
    state.profileOrder.append("shared")
    state.downloads = [Download(json: ["id": "A", "profile": "", "state": "downloading"])]
    for handler in [ControlHandler.list_bookmarks, .list_downloads] {
      var read = ControlPlan(handler: handler, args: [:], state: state, available: ["default"], owner: true)
      _ = try read.resolve()
      #expect(read.profiles.isEmpty)
    }
    for handler in [ControlHandler.pause_download, .cancel_download, .resume_download] {
      var edit = ControlPlan(handler: handler, args: ["id": "A"], state: state, available: ["default"], owner: true)
      #expect(throws: ControlRefusal.not_found) { try edit.resolve() }
    }
    var add = ControlPlan(handler: .add_bookmark, args: ["profile": "default", "url": "https://example.test/"],
      state: state, available: ["default"], owner: true)
    #expect(throws: ControlRefusal.not_found) { try add.resolve() }
    var allowed = ControlPlan(handler: .list_bookmarks, args: ["profile": "default"], state: state,
      available: ["default", "shared"], owner: true)
    _ = try allowed.resolve()
    #expect(allowed.authorizedProfiles == ["default", "shared"])
  }

  @Test func fileSettingsAndSensitiveKeys() throws {
    var state = BrowserState(settings: Settings.hydrated(from: nil))
    state.settings = state.settings.applyingFile(SettingsFileLayer(source: "/secret/config.json", values: ["appearance": "light"]))
    let before = state.settings.ownValues
    for key in ["agents", "hooks.command", "exec", "cliControl", "sync", "passwords", "safeStorage", "unknown"] {
      for handler in [ControlHandler.config_get, .config_set] {
        var plan = ControlPlan(handler: handler, args: ["key": .string(key), "value": "true"], state: state, available: ["default"], owner: true)
        #expect(throws: ControlRefusal.denied) { try plan.resolve() }
      }
    }
    var set = ControlPlan(handler: .config_set, args: ["key": "appearance", "value": "\"dark\""], state: state, available: ["default"], owner: true)
    guard case .preview = try set.resolve() else { Issue.record("File override would write"); return }
    #expect(set.receipt == ["success": false, "source": "config.json"])
    #expect(state.settings.ownValues == before)
    for invalid in ["139", "601", "null", "true", "{}", "200 201"] {
      var plan = ControlPlan(handler: .config_set, args: ["key": "sidebarWidth", "value": .string(invalid)], state: state, available: ["default"], owner: true)
      #expect(throws: ControlRefusal.invalid_arguments) { try plan.resolve() }
    }
  }

  @Test func strictWire() throws {
    let wire = try ControlWire(resources)
    let valid = #"{"version":1,"id":"a","command":"current_url","arguments":{},"key":"synthetic-fixture-only"}"#
    #expect(wire.request(Data(valid.utf8))?.id == "a")
    #expect(wire.request(Data(valid.replacingOccurrences(of: "1,", with: "1.0,").utf8))?.refusal == .unsupported)
    for invalid in [valid + ",", "\u{feff}" + valid, valid.replacingOccurrences(of: "{}", with: #"{"x":1,"\u0078":2}"#),
      valid.replacingOccurrences(of: "{}", with: #"{"x":1e999}"#), valid.replacingOccurrences(of: "{}", with: "{,}"),
      valid.replacingOccurrences(of: "a\"", with: #"\ud800""#), valid.replacingOccurrences(of: "1,", with: #"1,"version":1,"#)] {
      #expect(wire.request(Data(invalid.utf8)) == nil)
    }
  }

  @Test func incompleteDescriptor() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: resources.appending(path: "commands.json"), to: root.appending(path: "commands.json"))
    let descriptor = try String(contentsOf: resources.appending(path: "control.json"), encoding: .utf8)
    try Data(descriptor.replacingOccurrences(of: "denied", with: "unknown").utf8).write(to: root.appending(path: "control.json"))
    #expect(throws: (any Error).self) { try ControlWire(root) }
  }

  @Test func missingResourcesAndCorruptPolicy() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(throws: (any Error).self) { try ControlWire(root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    try grants.update { $0.enabled = true }
    try Data("broken".utf8).write(to: grants.file)
    #expect(throws: (any Error).self) { try grants.reconcile([profile], blocked: []) }
    #expect(!grants.read().enabled)
    try grants.reset([profile])
    try grants.update { $0.enabled = true }
    #expect(grants.read().clients.isEmpty)
  }

  @Test func raycastKeyIsPrivateAndIndependentlyRevocable() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "r\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["terminal"] = AgentClient()
    }
    let server = try ControlSocket(root: root, resources: resources, state: { nil }, text: { _, done in done(nil) })
    defer { server.stop() }
    let file = root.appending(path: "Control/raycast.key")
    try server.refresh()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    let owner = try String(contentsOf: root.appending(path: "Control/cli.key"), encoding: .utf8)
    try grants.update { $0.clients["raycast"] = AgentClient() }
    try server.refresh()
    var info = stat()
    #expect(lstat(file.path, &info) == 0)
    #expect(info.st_mode == (S_IFREG | 0o600))
    #expect(info.st_uid == getuid())
    #expect(info.st_nlink == 1)
    let first = try String(contentsOf: file, encoding: .utf8)
    #expect(server.client(for: first) == "raycast")
    let second = try server.rotate("raycast")
    #expect(server.client(for: first) == nil)
    #expect(server.client(for: second) == "raycast")
    try grants.update { $0.clients["raycast"] = nil }
    try server.refresh()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(server.client(for: second) == nil)
    #expect(server.client(for: owner) == "terminal")
    try grants.update { $0.clients["raycast"] = AgentClient(registration: UUID()) }
    #expect(throws: ControlRefusal.denied) { try server.refresh() }
    #expect(!FileManager.default.fileExists(atPath: file.path))
    let wire = try ControlWire(resources)
    let body: JSONValue = ["version": 1, "id": "a", "command": "exec", "arguments": [:], "key": "fixture"]
    #expect(wire.request(Data(body.text().utf8))?.refusal == .unsupported)
  }

  @Test func independentRotationAndStop() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "c\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    let server = try ControlSocket(root: root, resources: resources, state: { nil }, text: { _, done in done(nil) })
    defer { server.stop() }
    try server.refresh()
    let path = root.appending(path: "Control/v1.sock")
    #expect(!FileManager.default.fileExists(atPath: path.path))
    try grants.update {
      $0.enabled = true
      $0.clients["terminal"] = AgentClient()
      $0.clients["other"] = AgentClient()
    }
    try server.refresh()
    let owner = try String(contentsOf: root.appending(path: "Control/cli.key"), encoding: .utf8)
    let other = try server.rotate("other")
    #expect(server.client(for: owner) == "terminal")
    #expect(server.client(for: other) == "other")
    _ = try server.rotate("terminal")
    #expect(server.client(for: owner) == nil)
    #expect(server.client(for: other) == "other")
    _ = try server.rotate("other")
    #expect(server.client(for: other) == nil)
    server.stop()
    #expect(!FileManager.default.fileExists(atPath: path.path))
    try server.refresh()
    #expect(FileManager.default.fileExists(atPath: path.path))
    try grants.update { $0.enabled = false }
    try server.refresh()
    #expect(!FileManager.default.fileExists(atPath: path.path))
  }
}

extension ControlSocketTests {
  @Test func scriptAccessAndTargets() throws {
    let store = Store(state: BrowserState())
    let window = try #require(try store.dispatch(Command("createWindow", [])).result?.string)
    var state = store.state
    state.ui.focusedWindowId = window
    state.profiles["shared"] = Profile(id: "shared", name: "Shared", color: "blue", icon: nil, createdAt: 2, dataId: "default")
    state.profileOrder.append("shared")
    let web: JSONObject = ["url": "https://example.test/"]
    let levels: [ControlHandler: AgentAccess] = [.scripts_test: .developer, .scripts_install: .developer, .scripts_list: .read, .scripts_uninstall: .off]
    for (handler, level) in levels {
      #expect(handler.minimum == level)
      #expect(handler.ownerOnly)
      var other = ControlPlan(handler: handler, args: [:], state: state, available: ["default", "shared"], owner: false)
      #expect(throws: ControlRefusal.denied) { try other.resolve() }
    }
    var install = ControlPlan(handler: .scripts_install, args: [:], state: state, available: ["default"], owner: true)
    #expect(throws: ControlRefusal.denied) { try install.resolve() }
    var allowed = ControlPlan(handler: .scripts_install, args: [:], state: state, available: ["default", "shared"], owner: true)
    _ = try allowed.resolve()
    #expect(allowed.profiles == ["default", "shared"])
    for handler in [ControlHandler.scripts_list, .scripts_uninstall] {
      var plan = ControlPlan(handler: handler, args: [:], state: state, available: [], owner: true)
      _ = try plan.resolve()
      #expect(plan.profiles.isEmpty)
    }
    var test = ControlPlan(handler: .scripts_test, args: web, state: state, available: ["default"], owner: true)
    guard case .commands(let commands, _) = try test.resolve() else { throw ControlRefusal.unsupported }
    #expect(commands.first?.args.last == ["background": true, "url": "https://example.test/"])
    #expect(test.profiles == ["default"])
    var blocked = ControlPlan(handler: .scripts_test, args: web, state: state, available: ["shared"], owner: true)
    #expect(throws: ControlRefusal.denied) { try blocked.resolve() }
    for url in ["chrome://settings", "chrome-extension://abc/index.html", "file:///private", "javascript:alert(1)"] {
      var invalid = ControlPlan(handler: .scripts_test, args: ["url": .string(url)], state: state, available: ["default"], owner: true)
      #expect(throws: ControlRefusal.invalid_arguments) { try invalid.resolve() }
    }
    try store.dispatch(Command("createWindow", [["incognito": true]]))
    var hidden = ControlPlan(handler: .scripts_test, args: web, state: store.state, available: ["default"], owner: true)
    #expect(throws: ControlRefusal.not_found) { try hidden.resolve() }
  }
}
