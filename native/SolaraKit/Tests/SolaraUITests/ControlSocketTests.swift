import Darwin
import Foundation
import JavaScriptCore
import SolaraEngine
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

  @Test func resourceListingsFollowMemoryGrants() async throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    try store.dispatch(Command("createWindow", [["url": "https://visible.test/"]]))
    let other = try #require(try store.dispatch(Command("createProfile", [["name": "Blocked"]])).result?.string)
    try store.dispatch(Command("createWindow", [["profileId": .string(other), "url": "https://blocked.test/"]]))
    try store.dispatch(Command("createWindow", [["incognito": true, "url": "https://private.test/"]]))
    let normal = try #require(store.state.profiles["default"])
    let hidden = try #require(store.state.profiles[other])
    let root = FileManager.default.temporaryDirectory.appending(path: "p\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([normal, hidden], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["app"] = AgentClient(cap: .developer, registration: UUID())
      $0.setLevel(.off, for: hidden)
    }
    let server = try ControlSocket(root: root, resources: resources, state: { store.state }, text: { _, done in done(nil) })
    defer { server.stop() }
    try server.refresh()
    let key = try server.rotate("app")
    let path = root.appending(path: "Control/v1.sock").path
    let requests: [(String, JSONValue)] = [("list_tabs", ["memory": true]), ("list_tabs", ["cpu": true]), ("power", ["seconds": 0.25])]
    for level in [AgentAccess.off, .read, .act, .developer] {
      try grants.update {
        $0.clients["app"]?.cap = level
        $0.setLevel(.developer, for: normal)
      }
      for (command, args) in requests {
        let reply = try await exchange(path, key, command, args)
        if level == .off {
          #expect(reply["error"]?["code"] == "denied")
          continue
        }
        let result = try #require(reply["result"])
        #expect(result["blockedProfiles"] == 1)
        if command == "power" {
          #expect(result["otherRenderersIncluded"] == false)
          #expect(result["otherRenderersMW"] == nil)
        }
        #expect(result.text().contains("visible.test"))
        #expect(!result.text().contains("blocked.test"))
        #expect(!result.text().contains("private.test"))
      }
    }
    try grants.update { $0.setLevel(.off, for: normal) }
    for (command, args) in requests {
      #expect(try await exchange(path, key, command, args)["error"]?["code"] == "denied")
    }
  }

  @Test func privateWindowIsAnActOnlyBlindRequest() async throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    try store.dispatch(Command("createWindow", [["url": "https://visible.test/"]]))
    let normal = try #require(store.state.profiles["default"])
    let root = FileManager.default.temporaryDirectory.appending(path: "pw\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([normal], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["raycast"] = AgentClient()
      $0.clients["terminal"] = AgentClient(cap: .act)
      $0.clients["app"] = AgentClient(cap: .developer, registration: UUID())
      $0.setLevel(.act, for: normal)
    }
    let server = try ControlSocket(root: root, resources: resources, state: { store.state }, text: { _, done in done(nil) })
    defer { server.stop() }
    server.workspace = { store }
    var focused: String?
    server.changed = { _, _, id in focused = id }
    try server.refresh()
    let path = root.appending(path: "Control/v1.sock").path
    let raycast = try server.rotate("raycast")
    let terminal = try server.rotate("terminal")
    let app = try server.rotate("app")
    let request: JSONValue = ["private": true, "focus": true]
    let initial = store.state
    for key in [raycast, app] {
      #expect(try await exchange(path, key, "new_window", request)["error"]?["code"] == "denied")
    }
    for level in [AgentAccess.read, .off] {
      try grants.update { $0.setLevel(level, for: normal) }
      #expect(try await exchange(path, terminal, "new_window", request)["error"]?["code"] == "denied")
    }
    try grants.update {
      $0.setLevel(.act, for: normal)
      $0.clients["raycast"] = AgentClient(cap: .act)
    }
    for field in ["url", "search", "profile", "window", "id"] {
      let args: JSONObject = ["private": true, field: "default"]
      #expect(try await exchange(path, raycast, "new_window", .object(args))["error"]?["code"] == "invalid_arguments")
    }
    #expect(store.state == initial)
    let listings = ["list_profiles", "list_windows", "list_tabs", "list_sidebar", "list_pins", "search_history"]
    var before = [String: JSONValue]()
    for name in listings {
      let reply = try await exchange(path, raycast, name, [:])
      #expect(reply["result"]?["blockedProfiles"] == 0)
      before[name] = reply["result"]
    }
    for key in [raycast, terminal] {
      let previous = store.state.windowOrder
      let reply = try await exchange(path, key, "new_window", request)
      #expect(reply["result"] == ["success": true])
      let id = try #require(focused)
      #expect(!previous.contains(id))
      #expect(store.state.windowOrder.count == previous.count + 1)
      let window = try #require(store.state.windows[id])
      #expect(window.incognito)
      #expect(window.originalProfileId == normal.id)
      #expect(window.tabIds.count == 1)
      let tab = try #require(window.tabIds.first)
      #expect(store.state.tabs[tab]?.url == "")
      #expect(try await exchange(path, key, "activate_tab", ["id": .string(tab)])["error"]?["code"] == "not_found")
      #expect(try await exchange(path, key, "close_window", ["id": .string(id)])["error"]?["code"] == "not_found")
      for name in listings {
        let after = try await exchange(path, raycast, name, [:])
        #expect(after["result"] == before[name])
      }
    }
    try grants.update { $0.enabled = false }
    try server.refresh()
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(server.client(for: raycast) == nil)
    #expect(store.state.windowOrder.count == initial.windowOrder.count + 2)
  }

  @Test func historyPagesMergeVisibleProfilesBeforeSkippingMatches() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let other = try #require(try store.dispatch(Command("createProfile", [["name": "Other"]])).result?.string)
    let state = store.state
    let now = Date().timeIntervalSince1970 * 1000
    var plan = ControlPlan(handler: .search_history, args: ["query": "cats", "offset": 1, "limit": 2],
      state: state, available: ["default", other], owner: false)
    guard case let .listing(ids, count) = try plan.resolve() else { Issue.record("Missing listing"); return }
    let result = try plan.listing(ids, blocked: count) { engine in
      if engine == state.engineProfile(other) {
        return [.init(url: "https://cats.test/2", title: "", visits: 1, lastVisit: now - 2, visitTimes: [])]
      }
      return [
        .init(url: "https://skip.test/", title: "Dogs", visits: 1, lastVisit: now, visitTimes: []),
        .init(url: "https://cats.test/1", title: "", visits: 1, lastVisit: now - 1, visitTimes: []),
        .init(url: "https://example.test/3", title: "Cats", visits: 1, lastVisit: now - 3, visitTimes: [])
      ]
    }
    let rows = try #require(result["history"]?.array)
    #expect(rows.compactMap { $0["profileId"]?.string } == [other, "default"])
    #expect(rows.compactMap { $0["url"]?.string } == ["https://cats.test/2", "https://example.test/3"])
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

  private func exchange(_ path: String, _ key: String, _ name: String, _ arguments: JSONValue, disconnectAfter: AsyncStream<Bool>? = nil) async throws -> JSONValue {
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
        frame.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == frame.count else { throw ControlRefusal.denied }
      if let disconnectAfter {
        guard await disconnectAfter.first(where: { _ in true }) == true else { throw ControlRefusal.timeout }
        return Data("null".utf8)
      }
      guard recv(fd, &length, 4, MSG_WAITALL) == 4, length.bigEndian < 1024 else { throw ControlRefusal.denied }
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
      var args: JSONObject = [:]
      for key in row["inputSchema"]!["required"]!.array!.compactMap(\.string) {
        switch key {
        case "tabs": args[key] = ["a", "b"]
        case "fields": args[key] = [["selector": "input", "value": "a"]]
        case "keys": args[key] = ["ArrowLeft"]
        case "action": args[key] = "move"
        case "x", "y", "width", "height": args[key] = 320
        default: args[key] = .string(key == "operation" ? "tab.pin" : key == "url" ? "https://example.test/" : "a")
        }
      }
      if name == "scroll_page" { args["edge"] = "top" }
      func request(_ args: JSONObject) -> ControlWire.Request? {
        let body: JSONValue = ["version": 1, "id": "a", "command": .string(name), "arguments": .object(args), "key": "fixture"]
        return wire.request(Data(body.text().utf8))
      }
      let disabled = name == "send_keys" || name == "send_mouse"
      if disabled { #expect(request(args)?.access == .developer) }
      #expect(request(args)?.refusal == (disabled ? .unsupported : nil), "\(name)")
      args[args["target_id"] == nil ? "target_id" : "sessionId"] = "legacy"
      #expect(request(args)?.refusal == (disabled ? .unsupported : .invalid_arguments))
    }
  }

  @Test func toolArgumentsAndEngineReplies() throws {
    let wire = try ControlWire(resources)
    func request(_ name: String, _ args: JSONValue) throws -> ControlWire.Request {
      let body: JSONValue = ["version": 1, "id": "a", "command": .string(name), "arguments": args, "key": "fixture"]
      return try #require(wire.request(Data(body.text().utf8)))
    }
    for name in ["performance", "page_memory", "heap_snapshot", "cpu_profile", "audit_page"] {
      let req = try request(name, ["target_id": "t"])
      #expect(req.refusal == nil && req.access == .developer)
      #expect(try request(name, ["target_id": "t", "output": "/tmp/foo"]).refusal == .invalid_arguments)
      #expect(throws: ControlRefusal.denied) { try wire.toolResult(#"{"summary":"ok","extra":1}"#, for: req) }
    }
    for seconds in [0, 26] {
      #expect(try request("performance", ["target_id": "t", "seconds": JSONValue(seconds)]).refusal == .invalid_arguments)
    }
    #expect(try request("performance", ["target_id": "t", "seconds": 1, "reload": true]).refusal == .invalid_arguments)
    #expect(try request("wait_tab", ["target_id": "t", "loaded": true]).access == .read)
    #expect(try request("wait_tab", ["target_id": "t", "url": "https://a.test/"]).access == .read)
    for key in ["visible", "present"] {
      #expect(try request("wait_tab", ["target_id": "t", key: "input"]).access == .developer)
      #expect(try request("wait_tab", ["target_id": "t", key: "input", "loaded": true]).refusal == .invalid_arguments)
    }
    for command in ["console", "network"] {
      #expect(try request(command, ["target_id": "t", "duration_ms": 25000]).refusal == nil)
      #expect(try request(command, ["target_id": "t", "duration_ms": 25001]).refusal == .invalid_arguments)
    }
    for name in ["capture_page", "capture_element", "print_pdf"] {
      let args: JSONValue = name == "capture_element" ? ["target_id": "t", "selector": "#q"] : ["target_id": "t"]
      let req = try request(name, args)
      #expect(req.refusal == nil && req.access == .developer)
      #expect(throws: ControlRefusal.denied) { try wire.toolResult(#"{"mimeType":"image/png","data":"!!!!"}"#, for: req) }
    }
    let picture = try request("screenshot_tab", ["id": "t"])
    #expect(picture.access == .read)
    #expect(throws: ControlRefusal.unsafe_capture) {
      try wire.toolResult(#"{"error":"unsafe_capture"}"#, for: picture)
    }
    for bad in [#"{"mimeType":"image/png","data":"YWJj"}"#, #"{"success":true}"#] {
      #expect(throws: ControlRefusal.denied) { try wire.toolResult(bad, for: picture) }
    }
    let pdf = try request("print_pdf", ["target_id": "t", "first": 2, "last": 21])
    #expect(try wire.toolResult(#"{"mimeType":"application/pdf","data":"JVBERi0="}"#, for: pdf)["data"] == "JVBERi0=")
    #expect(try request("print_pdf", ["target_id": "t", "last": 21]).refusal == .invalid_arguments)
    let console = try request("console", ["target_id": "t"])
    let sample: JSONValue = ["coverageMs": 1000, "overflow": 0, "incomplete": 0,
      "messages": [["level": "log", "args": ["ok"], "sequence": 1]]]
    #expect(try wire.toolResult(sample.text(), for: console) == sample)
    for change in [("1000", "999"), (#""sequence":1"#, #""sequence":2"#)] {
      #expect(throws: ControlRefusal.denied) {
        try wire.toolResult(sample.text().replacingOccurrences(of: change.0, with: change.1), for: console)
      }
    }
    let basic = try request("network", ["target_id": "t"])
    let detail = try request("network", ["target_id": "t", "include_bodies": true])
    #expect(basic.access == .read)
    #expect(detail.access == .developer)
    let raw = #"{"coverageMs":1000,"overflow":0,"incomplete":0,"requests":[{"sequence":1,"method":"GET","url":"https://test.org/?q=[redacted]","resourceType":"Fetch","startMs":1,"responseBody":"ok"}]}"#
    #expect(throws: ControlRefusal.denied) { try wire.toolResult(raw, for: basic) }
    #expect(try wire.toolResult(raw, for: detail)["requests"]?.array?.count == 1)
    #expect(throws: ControlRefusal.denied) { try wire.toolResult(raw.replacingOccurrences(of: "[redacted]", with: "secret"), for: detail) }
    let type = try request("type_text", ["target_id": "t", "selector": "#q", "text": "hé"])
    #expect(type.access == .act)
    let append = try request("type_text", ["target_id": "t", "selector": "#q", "text": "hé", "append": true])
    #expect(append.access == .developer)
    #expect(try request("type_text", ["target_id": "t", "selector": "#q", "text": "x", "position": "end"]).refusal == .invalid_arguments)
    #expect(throws: ControlRefusal.invalid_arguments) { try wire.toolResult(#"{"error":"invalid_arguments"}"#, for: type) }
    for expression in ["(()=>{throw Error()})()", "Promise.reject(42)"] {
      let evaluation = try request("evaluate", ["target_id": "t", "expression": .string(expression)])
      #expect(throws: ControlRefusal.page_error) { try wire.toolResult(#"{"error":"invalid_arguments"}"#, for: evaluation) }
      #expect(throws: ControlRefusal.busy) { try wire.toolResult(#"{"error":"busy"}"#, for: evaluation) }
    }
    for name in ["click", "type_text", "capture_element", "fill_form", "wait_tab"] {
      var args: JSONValue = ["target_id": "t", "selector": "@abc"]
      if name == "type_text" { args = ["target_id": "t", "selector": "label=Name", "text": "cat"] }
      if name == "fill_form" { args = ["target_id": "t", "fields": [["selector": "@abc", "value": "cat"]]] }
      if name == "wait_tab" { args = ["target_id": "t", "present": "text=Save"] }
      #expect(try request(name, args).refusal == .unsupported)
      let current = try request("elements." + name, args)
      #expect(current.command == name && current.refusal == nil)
    }
    let elements = try request("list_elements", ["target_id": "t"])
    #expect(elements.access == .read && elements.refusal == nil)
    #expect(throws: ControlRefusal.denied) {
      try wire.toolResult(#"{"untrusted":true,"elements":[{"ref":"@1","role":"textbox","name":"Password","state":"password","value":"hidden"}],"truncated":false}"#, for: elements)
    }
    let invalidScroll: [JSONValue] = [["target_id": "t"], ["target_id": "t", "by": 0], ["target_id": "t", "by": 1, "edge": "top"]]
    for args in invalidScroll {
      #expect(try request("scroll_page", args).refusal == .invalid_arguments)
    }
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

  @Test func appendIgnoresSelectionAndRespectsFieldRestrictions() throws {
    let context = try #require(JSContext())
    context.evaluateScript("""
      class HTMLElement {}
      class HTMLInputElement extends HTMLElement {
        matches() { return this.disabled }
        setRangeText(text,start,end,mode) {
          if (mode !== 'end') throw Error()
          this.value = this.value.slice(0,start) + text + this.value.slice(end)
          this.selectionStart = start + text.length
        }
        dispatchEvent(event) { this.event = event.type }
      }
      class HTMLTextAreaElement extends HTMLInputElement {}
      class HTMLSelectElement {}
      class InputEvent { constructor(type) { this.type = type } }
      let field = Object.assign(new HTMLInputElement(), {value:'old',selectionStart:1,type:'text',maxLength:10})
      const document = {querySelector:()=>null, hasFocus:()=>false, querySelectorAll:()=>[field]}
      """)
    let source = resources.appending(path: "../../../engine/chromium/src/chrome/browser/solara/ac_agent_policy.cc")
    let code = try String(contentsOf: source, encoding: .utf8)
    let body = try #require(code.components(separatedBy: "R\"JS(((op,a)=>").dropFirst().first)
    let action = try #require(body.components(separatedBy: "})(')JS").first)
    let script = "((op,a)=>" + action + "})('type_text',{selector:'#q',text:'hé',position:'end'})"
    #expect(context.evaluateScript(script)?.toBool() == true)
    #expect(context.evaluateScript("field.value")?.toString() == "oldhé")
    #expect(context.evaluateScript("field.selectionStart")?.toInt32() == 5)
    #expect(context.evaluateScript("field.event")?.toString() == "input")
    for field in ["disabled", "readOnly"] {
      context.evaluateScript("field.\(field) = true")
      #expect(context.evaluateScript(script)?.toBool() == false)
      context.evaluateScript("field.\(field) = false")
    }
    context.evaluateScript("field.maxLength = 5")
    #expect(context.evaluateScript(script)?.toBool() == false)
    #expect(context.evaluateScript("field.value")?.toString() == "oldhé")
    #expect(context.exception == nil)
    for setup in ["field.type='email';field.selectionStart=null", "field=new HTMLTextAreaElement()", "field.selectionStart=0"] {
      context.evaluateScript(setup + ";field.value='雪🌙';field.maxLength=5;field.selectionEnd=2")
      #expect(context.evaluateScript(script)?.toBool() == true)
      #expect(context.evaluateScript("field.value")?.toString() == "雪🌙hé")
    }
    context.evaluateScript("field.selectionStart=0;field.selectionEnd=3")
    #expect(context.evaluateScript(script.replacingOccurrences(of: "position:'end'", with: "position:'selection'"))?.toBool() == true)
    #expect(context.evaluateScript("field.value")?.toString() == "héhé")
    context.evaluateScript("field.maxLength=-1")
    #expect(context.evaluateScript(script.replacingOccurrences(of: "text:'hé'", with: "text:'a'.repeat(16385)"))?.toBool() == false)
    #expect(context.evaluateScript(script.replacingOccurrences(of: "text:'hé'", with: "text:'é'.repeat(8192)"))?.toBool() == true)
    #expect(context.exception == nil)
    #expect(throws: ControlRefusal.too_large) {
      try ControlSocket.appendArguments(["selector": "#q", "text": .string(String(repeating: "é", count: 8192))])
    }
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
    for url in ["chrome://settings", "chrome-extension://abc/example"] {
      var internalState = state
      internalState.tabs[id]?.url = url
      for handler in ControlHandler.allCases where handler.pageTool {
        var plan = ControlPlan(handler: handler, args: ["target_id": .string(id)], state: internalState, available: ["default"], owner: true)
        #expect(throws: ControlRefusal.no_page) { try plan.resolve() }
      }
    }
    state.tabs[id]?.unloaded = true
    var asleep = ControlPlan(handler: .console, args: ["target_id": .string(id)], state: state, available: ["default"], owner: false)
    #expect(throws: ControlRefusal.asleep) { try asleep.resolve() }
    state.windows[window]?.incognito = true
    var hidden = ControlPlan(handler: .evaluate, args: ["target_id": .string(id)], state: state, available: ["default"], owner: false)
    #expect(throws: ControlRefusal.not_found) { try hidden.resolve() }
  }

  @Test func waitFollowsPageAndTimesOut() async throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.test/"]])).result?.string)
    let id = try #require(store.state.activeTabId(window))
    var state = store.state
    state.live[id] = PageLiveFacts(isLoading: true)
    let root = FileManager.default.temporaryDirectory.appending(path: "wait-\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile(Array(state.profiles.values), blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["terminal"] = AgentClient(cap: .read)
    }
    let server = try ControlSocket(root: root, resources: resources, state: { state }, text: { _, _ in Issue.record("Unexpected read") })
    defer { server.stop() }
    try server.refresh()
    let path = root.appending(path: "Control/v1.sock").path
    let key = try server.rotate("terminal")
    func wait(_ fields: JSONObject) async throws -> JSONValue {
      var args = fields
      args["target_id"] = .string(id)
      return try await exchange(path, key, AgentSelector.wireName("wait_tab", .object(args)), .object(args))
    }
    #expect(try await wait(["timeout_ms": 20])["error"]?["code"] == "wait_load")
    #expect(try await wait(["visible": "input"])["error"]?["code"] == "denied")
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) {
      state.tabs[id]?.url = "https://two.test/"
      state.live[id]?.isLoading = false
    }
    #expect(try await wait(["url": "https://two.test/"])["result"]?["success"] == true)
    #expect(try await wait(["loaded": true])["result"]?["success"] == true)
    let profile = try #require(state.profiles["default"])
    try grants.update {
      $0.clients["terminal"] = AgentClient(cap: .developer)
      $0.setLevel(.developer, for: profile)
    }
    var calls = 0
    server.toolTarget = { _, _, _ in
      ControlSocket.ToolTarget(current: { true }) { command, arguments, level, _, remaining, allowed, done in
        #expect(remaining <= 1500)
        #expect(command == "evaluate")
        #expect(level == .developer)
        #expect(allowed())
        #expect(arguments["expression"]?.string?.contains("querySelector") == true)
        calls += 1
        done(calls == 2 ? #"{"value":true}"# : #"{"value":false}"#)
      }
    }
    #expect(try await wait(["visible": "input"])["result"]?["success"] == true)
    #expect(calls == 2)
    #expect(try await wait(["present": "#absent", "timeout_ms": 30])["error"]?["code"] == "wait_present")
    server.toolTarget = { _, _, _ in
      ControlSocket.ToolTarget(current: { true }) { command, args, level, _, _, _, done in
        #expect(command == "probe_element" && level == .developer)
        #expect(args["selector"] == "@old" && args["visible"] == true && args["expression"] == nil)
        done(#"{"error":"stale_ref"}"#)
      }
    }
    #expect(try await wait(["visible": "@old"])["error"]?["code"] == "stale_ref")
    server.toolTarget = { _, _, _ in
      ControlSocket.ToolTarget(current: { true }) { _, _, _, _, remaining, _, done in
        #expect(remaining == 1500)
        done(#"{"error":"timeout"}"#)
      }
    }
    #expect(try await wait(["visible": "input", "timeout_ms": 25000])["error"]?["code"] == "busy")
    var late: (@MainActor (String) -> Void)?
    var cancellations = 0
    server.cancelTool = { _ in cancellations += 1 }
    server.toolTarget = { _, _, _ in
      ControlSocket.ToolTarget(current: { true }) { _, arguments, _, _, _, _, done in
        if let context = JSContext(), let expression = arguments["expression"]?.string {
          context.evaluateScript("const document={querySelectorAll:()=>[]}; Array.from=()=>({some:()=>new Promise(()=>{})})")
          #expect(context.evaluateScript(expression)?.isBoolean == true)
          #expect(context.exception == nil)
        } else { Issue.record("Missing probe") }
        late = done
      }
    }
    #expect(try await wait(["visible": "input", "timeout_ms": 250])["error"]?["code"] == "wait_visible")
    #expect(cancellations == 1)
    let callback = try #require(late)
    callback(#"{"value":true}"#)
    late = nil
    #expect(cancellations == 1)
    server.toolTarget = { _, _, _ in
      ControlSocket.ToolTarget(current: { true }) { command, arguments, _, _, _, _, done in
        #expect(command == "type_text")
        #expect(arguments["append"] == nil)
        done(#"{"success":true}"#)
      }
    }
    let plain = try await exchange(path, key, "type_text", ["target_id": .string(id), "selector": "#q", "text": "x", "append": false])
    #expect(plain["result"]?["success"] == true)
    server.toolTarget = { _, _, _ in
      ControlSocket.ToolTarget(current: { true }) { command, arguments, level, _, _, _, done in
        #expect(command == "type_text")
        #expect(level == .developer)
        #expect(arguments == ["selector": "#q", "text": "x", "position": "end"])
        done(#"{"success":true}"#)
      }
    }
    let appended = try await exchange(path, key, "type_text", ["target_id": .string(id), "selector": "#q", "text": "x", "append": true])
    #expect(appended["result"]?["success"] == true)
    for url in ["chrome://settings", "chrome-extension://abc/example"] {
      state.tabs[id]?.url = url
      #expect(try await wait([:])["error"]?["code"] == "no_page")
    }
  }

  @Test func readWaitNeverSamplesAnUnapprovedSnapshot() async throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.test/"]])).result?.string)
    let id = try #require(store.state.activeTabId(window))
    var visible = store.state
    visible.live[id] = PageLiveFacts(isLoading: true)
    var hidden = visible
    hidden.windows[window]?.incognito = true
    hidden.tabs[id]?.url = "https://hidden.test/"
    hidden.live[id]?.isLoading = false
    let root = FileManager.default.temporaryDirectory.appending(path: "sample-\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile(Array(visible.profiles.values), blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["terminal"] = AgentClient(cap: .read)
    }
    var reads = 0
    let server = try ControlSocket(root: root, resources: resources, state: {
      reads += 1
      return reads == 4 ? hidden : visible
    }, text: { _, _ in Issue.record("Unexpected read") })
    defer { server.stop() }
    try server.refresh()
    let key = try server.rotate("terminal")
    for condition in [["url": "https://hidden.test/"], ["loaded": true]] as [JSONObject] {
      reads = 0
      var args = condition
      args["target_id"] = .string(id)
      args["timeout_ms"] = 1000
      do {
        _ = try await exchange(root.appending(path: "Control/v1.sock").path, key, "wait_tab", .object(args))
        Issue.record("Unexpected reply after private transition")
      } catch ControlRefusal.denied {}
      #expect(reads == 4)
    }
  }

  @Test func restartCleansOnlyAbandonedRecordingFiles() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appending(path: "Control")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let abandoned = dir.appending(path: "recording-" + UUID().uuidString)
    let keep = dir.appending(path: "recording-other")
    let link = dir.appending(path: "recording-" + UUID().uuidString)
    for file in [abandoned, keep] {
      try #require(FileManager.default.createFile(atPath: file.path, contents: Data(), attributes: [.posixPermissions: 0o600]))
    }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: keep)
    _ = try ControlSocket(root: root, resources: resources, state: { nil }, text: { _, _ in })
    #expect(!FileManager.default.fileExists(atPath: abandoned.path))
    #expect(FileManager.default.fileExists(atPath: keep.path))
    #expect(FileManager.default.fileExists(atPath: link.path))
  }

  @Test func recordingHasNoDirectoryEntryAndTransfersOnlyAnOpenFile() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: dir) }
    var file: RecordingFile? = try RecordingFile(in: dir)
    let fd = try #require(file?.fd)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    #expect(file?.complete == false)
    #expect(write(fd, "abcd", 4) == 4)
    #expect(file?.complete == true)
    var sockets = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
    defer { sockets.forEach { _ = close($0) } }
    file?.send(Data([1]), to: sockets[0])
    shutdown(sockets[0], SHUT_RDWR)
    file = nil
    var original = stat()
    let reused = fstat(fd, &original) == 0
    var control = (cmsghdr(), Int32(-1))
    var byte: UInt8 = 0
    let received = withUnsafeMutableBytes(of: &control) { rights in
      withUnsafeMutablePointer(to: &byte) { data in
        var vector = iovec(iov_base: data, iov_len: 1)
        return withUnsafeMutablePointer(to: &vector) { pointer in
          var message = msghdr()
          message.msg_iov = pointer
          message.msg_iovlen = 1
          message.msg_control = rights.baseAddress
          message.msg_controllen = socklen_t(rights.count)
          return recvmsg(sockets[1], &message, MSG_DONTWAIT)
        }
      }
    }
    try #require(received == 1 && byte == 1 && control.0.cmsg_type == SCM_RIGHTS && control.1 >= 0)
    defer { close(control.1) }
    var info = stat()
    #expect(fstat(control.1, &info) == 0 && info.st_mode == S_IFREG | 0o600 && info.st_nlink == 0 && info.st_size == 4)
    #expect(!reused || original.st_dev != info.st_dev || original.st_ino != info.st_ino)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
    #expect(throws: ControlRefusal.recording_failed) { try RecordingFile(in: dir) }
  }

  @Test func recordingsRejectPartialFilesAndCancelOnLossOfAccess() async throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.test/"]])).result?.string)
    let tab = try #require(store.state.activeTabId(window))
    let profile = try #require(store.state.profiles["default"])
    let root = FileManager.default.temporaryDirectory.appending(path: "rec\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    var state = store.state
    let server = try ControlSocket(root: root, resources: resources, state: { state }, text: { _, _ in })
    defer { server.stop() }
    let path = root.appending(path: "Control/v1.sock").path
    for command in ["heap_snapshot", "cpu_profile"] {
      for mode in ["shared_renderer", "recording_unavailable", "too_large", "timeout", "empty", "replace", "revoke", "close", "disconnect"] {
        state = store.state
        try grants.update {
          $0.enabled = true
          $0.clients["terminal"] = AgentClient(cap: .developer)
          $0.setLevel(.developer, for: profile)
        }
        try server.refresh()
        let key = try server.rotate("terminal")
        let (started, signal) = AsyncStream<Bool>.makeStream()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { signal.finish() }
        var current = true
        var cancelled = [String]()
        var issued = [String]()
        var fd: Int32 = -1
        var identity = stat()
        server.cancelTool = { cancelled.append($0) }
        server.toolTarget = { _, _, _ in
          ControlSocket.ToolTarget(current: { current }) { name, args, level, lease, _, allowed, done in
            #expect(name == command && level == .developer && allowed())
            #expect(args["seconds"] == (command == "cpu_profile" ? 3 : nil))
            fd = Int32(args["descriptor"]?.int ?? -1)
            #expect(fstat(fd, &identity) == 0 && identity.st_nlink == 0)
            issued.append(lease)
            if mode != "empty" { #expect(write(fd, "partial", 7) == 7) }
            if mode == "disconnect" { signal.yield(true); return }
            if mode == "replace" { current = false }
            if mode == "close" { state.tabs[tab] = nil }
            if mode == "revoke" { try? grants.update { $0.setLevel(.read, for: profile) } }
            if ["empty", "close", "replace", "revoke"].contains(mode) { done(#"{"summary":"recorded"}"#) }
            else { done(JSONValue.object(["error": .string(mode)]).text()) }
          }
        }
        do {
          let answer = try await exchange(path, key, command, ["target_id": .string(tab)], disconnectAfter: mode == "disconnect" ? started : nil)
          if mode != "disconnect" {
            #expect(answer["error"]?["code"]?.string == (mode == "empty" ? "recording_failed" : mode))
          }
        } catch ControlRefusal.denied {
          #expect(["replace", "revoke", "close"].contains(mode))
        }
        for _ in 0..<100 where cancelled.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(issued.count == 1 && issued == cancelled)
        var currentFile = stat()
        #expect(fstat(fd, &currentFile) == -1 || currentFile.st_dev != identity.st_dev || currentFile.st_ino != identity.st_ino)
      }
    }
  }

  @Test func diagnosticMemoryReading() throws {
    let reading = try PageDiagnostics.memory(#"{"value":{"elements":5,"listeners":9}}"#, bytes: 110, baseline: 150)
    #expect(reading["elements"] == 5 && reading["listeners"] == 9)
    #expect(reading["summary"]?.string?.contains("change -40 bytes") == true)
    #expect(reading["detached"] == nil && reading["artifact"] == nil)
    let unavailable = try PageDiagnostics.memory(#"{"value":{"elements":5}}"#, bytes: nil, baseline: 10)
    #expect(unavailable["listeners"] == nil && unavailable["bytes"] == nil)
    #expect(throws: ControlRefusal.page_error) {
      try PageDiagnostics.memory(#"{"value":{"elements":-1}}"#, bytes: 110, baseline: nil)
    }
  }

  @Test func auditFlagsMissingMetadataAndSlowLoads() throws {
    let context = try #require(JSContext())
    context.evaluateScript("""
      const document={documentElement:{lang:""},title:"",compatMode:"BackCompat",querySelectorAll:()=>[],
        querySelector:s=>s.startsWith("img")?{}:s.includes("robots")?{content:"noindex"}:null}
      const location={protocol:"http:"}
      const PerformanceObserver={supportedEntryTypes:[]}
      const performance={getEntriesByType:t=>t==="navigation"?[{responseStart:1200,loadEventEnd:2000}]:
        [{name:"http://local.test",renderBlockingStatus:"blocking"}]}
      """)
    let req = ControlWire.Request(id: "fixture", key: "", command: "audit_page",
      arguments: [:], access: .developer, refusal: nil)
    let report = try #require(context.evaluateScript(PageDiagnostics.expression(req)))
    let summary = try #require(report.forProperty("summary")?.toString())
    for part in ["FAIL document language", "FAIL image alt", "FAIL HTTPS", "FAIL standards mode",
      "FAIL description", "FAIL no robots", "FAIL first byte", "1 render blocking", "LCP unavailable"] {
      #expect(summary.contains(part))
    }
  }

  @Test func diagnosticMetricsUseOnlyTheSelectedInterval() throws {
    let context = try #require(JSContext())
    context.evaluateScript("""
      const records = {
        "largest-contentful-paint":[{startTime:700,url:"hero"}],
        "layout-shift":[{startTime:40,value:1},{startTime:1200,value:.125},{startTime:1500,value:.5,hadRecentInput:true}],
        "first-input":[{startTime:1300,processingStart:1340}],
        longtask:[{startTime:1400,duration:85}],
        "long-animation-frame":[{startTime:1400,scripts:[{startTime:1410,duration:60,sourceURL:"work.js"}]}]
      }
      const nav={type:"reload",startTime:0,responseStart:100,loadEventEnd:800}
      const requests=[{name:"hero",startTime:200,responseEnd:500,duration:300},{name:"slow",startTime:1500,duration:250}]
      const performance={now:()=>2000,getEntries:()=>[nav,...requests],getEntriesByType:t=>t==="resource"?requests:[nav]}
      let active=0
      class PerformanceObserver {
        observe({type}) {this.type=type;active++}
        takeRecords() {return records[this.type]}
        disconnect() {active--}
      }
      PerformanceObserver.supportedEntryTypes=Object.keys(records)
      for (const row of [nav,...requests,...Object.values(records).flat(),...records["long-animation-frame"][0].scripts])
        row.toJSON=()=>({})
      """)
    let req = ControlWire.Request(id: "fixture", key: "", command: "performance",
      arguments: ["seconds": 1, "artifact": true], access: .developer, refusal: nil)
    let value = try #require(context.evaluateScript(PageDiagnostics.expression(req)))
    let summary = try #require(value.forProperty("summary")?.toString())
    for part in ["LCP 700 ms", "resource wait 100 ms", "fetch 300 ms", "render 200 ms", "CLS 0.125",
      "input delay 40 ms", "Long tasks 1 totaling 85 ms", "60 ms work.js", "250 ms slow"] {
      #expect(summary.contains(part))
    }
    #expect(!summary.contains("hero"))
    #expect(context.evaluateScript("active")?.toInt32() == 0)
    #expect(value.forProperty("artifact")?.forProperty("traceEvents")?.toArray().count == 8)
  }

  @Test func diagnosticLeaseAndScope() async throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.test/"]])).result?.string)
    let id = try #require(store.state.activeTabId(window))
    let profile = try #require(store.state.profiles["default"])
    let root = FileManager.default.temporaryDirectory.appending(path: "d\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    var state = store.state
    let server = try ControlSocket(root: root, resources: resources, state: { state }, text: { _, _ in })
    defer { server.stop() }
    let path = root.appending(path: "Control/v1.sock").path
    let args: JSONValue = ["target_id": .string(id)]
    for mode in ["client", "profile", "private", "close", "revoke", "replace", "ok"] {
      state = store.state
      try grants.update {
        $0.enabled = true
        $0.clients["terminal"] = AgentClient(cap: mode == "client" ? .act : .developer)
        $0.setLevel(mode == "profile" ? .act : .developer, for: profile)
      }
      try server.refresh()
      var current = true
      var started = [String]()
      var stopped = [String]()
      server.cancelTool = { stopped.append($0) }
      server.toolTarget = { tab, host, owner in
        #expect(tab == id && host == window && owner.id == profile.id)
        return ControlSocket.ToolTarget(current: { current }) { command, probe, level, lease, remaining, allowed, done in
          #expect(command == "evaluate" && level == .developer && allowed())
          #expect(remaining > 0 && remaining <= 30000)
          #expect((probe["expression"]?.string?.utf8.count ?? 99999) <= 16384)
          started.append(lease)
          if mode == "close" { state.tabs[id] = nil }
          if mode == "revoke" { try? grants.update { $0.setLevel(.read, for: profile) } }
          if mode == "replace" { current = false }
          done(#"{"value":{"summary":"ok"}}"#)
        }
      }
      let key = try server.rotate("terminal")
      if mode == "private" { state.windows[window]?.incognito = true }
      if ["client", "profile", "private"].contains(mode) {
        for name in ["performance", "page_memory", "heap_snapshot", "cpu_profile", "audit_page"] {
          let response = try await exchange(path, key, name, args)
          #expect(response["error"] != nil && started.isEmpty)
        }
      } else if mode == "ok" {
        #expect(try await exchange(path, key, "audit_page", args)["result"]?["summary"] == "ok")
      } else {
        do {
          _ = try await exchange(path, key, "audit_page", args)
          Issue.record("Stale diagnostic escaped")
        } catch ControlRefusal.denied {}
        #expect(started.count == 1)
      }
      #expect(started == stopped)
      if mode == "ok" {
        let (bound, signal) = AsyncStream<Bool>.makeStream()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { signal.finish() }
        server.toolTarget = { _, _, _ in
          ControlSocket.ToolTarget(current: { signal.yield(true); return true }) { _, _, _, lease, _, _, _ in
            started.append(lease)
          }
        }
        _ = try await exchange(path, key, "performance", ["target_id": .string(id), "seconds": 1], disconnectAfter: bound)
        for _ in 0..<50 where stopped.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(stopped.count == 2)
        try await Task.sleep(for: .milliseconds(1100))
        #expect(started.count == 1)
      }
    }
  }

  @Test func pendingWaitStopsOnCloseOrDowngrade() async throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.test/"]])).result?.string)
    let id = try #require(store.state.activeTabId(window))
    let profile = try #require(store.state.profiles["default"])
    let root = FileManager.default.temporaryDirectory.appending(path: "cancel-\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    var state = store.state
    let server = try ControlSocket(root: root, resources: resources, state: { state }, text: { _, _ in })
    defer { server.stop() }
    for close in [false, true] {
      try grants.update {
        $0.enabled = true
        $0.clients["terminal"] = AgentClient(cap: .developer)
        $0.setLevel(.developer, for: profile)
      }
      try server.refresh()
      var cancelled = false
      server.cancelTool = { _ in cancelled = true }
      server.toolTarget = { _, _, _ in
        ControlSocket.ToolTarget(current: { true }) { _, _, _, _, _, _, done in
          if close { state.tabs[id] = nil }
          else { try? grants.update { $0.setLevel(.read, for: profile) } }
          done(#"{"value":true}"#)
        }
      }
      let key = try server.rotate("terminal")
      do {
        _ = try await exchange(root.appending(path: "Control/v1.sock").path, key, "wait_tab", ["target_id": .string(id), "present": "a"])
        Issue.record("Stale result delivered")
      } catch ControlRefusal.denied {}
      #expect(cancelled)
    }
  }

  @Test func listingAddressesRespectTheCallerBeforeTruncationAndSearch() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow")).result?.string)
    let tab = try #require(store.state.activeTabId(window))
    try store.dispatch(Command("pinTabs", [JSONValue([tab]), true]))
    var state = store.state
    let raw = "https://user:p%40ss@example.test/a?q=1#here"
    state.tabs[tab]?.url = raw
    state.tabs[tab]?.pinnedUrl = "file:///private/report"
    state.tabs[tab]?.customTitle = "Keep me"
    for owner in [false, true] {
      let plan = ControlPlan(handler: .list_tabs, args: [:], state: state, available: ["default"], owner: owner)
      let result = try plan.listing(["default"], blocked: 0) { _ in [] }
      let row = try #require(result["tabs"]?.array?.first)
      #expect(row["url"]?.string == (owner ? raw : "https://example.test/a?q=1#here"))
      #expect(row["homeUrl"]?.string == (owner ? "file:///private/report" : "file:"))
      #expect(row["title"] == "Keep me")
      let find = ControlPlan(handler: .find, args: ["query": "user"], state: state, available: ["default"], owner: owner)
      let matches = try find.listing(["default"], blocked: 0) { _ in [] }
      #expect(matches["matches"]?.array?.isEmpty == !owner)
    }
    for scheme in ["file", "data", "javascript", "blob"] {
      #expect(controlAddress(scheme + ":private", owner: false) == scheme + ":")
    }
    state.tabs[tab]?.url = "https://" + String(repeating: "a", count: 9000) + "@example.test/"
    let inventory = try state.controlInventory(["default"])
    #expect(inventory["tabs"]?.array?.first?["url"] == "https://example.test/")
  }

  @Test func pinHomesAndParkedProfiles() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://home.test/"]])).result?.string)
    let tab = try #require(store.state.activeTabId(window))
    try store.dispatch(Command("pinTabs", [JSONValue([tab]), true]))
    let other = try #require(try store.dispatch(Command("createProfile", [["name": "Other"]])).result?.string)
    let second = try #require(try store.dispatch(Command("createWindow", [["profileId": .string(other), "url": "https://park.test/"]])).result?.string)
    let parked = try #require(store.state.activeTabId(second))
    try store.dispatch(Command("pinTabs", [JSONValue([parked]), true]))
    try store.dispatch(Command("closeWindow", [.string(second)]))
    var state = store.state
    state.tabs[tab]?.url = "https://away.test/"
    for handler in [ControlHandler.list_pins, .list_sidebar] {
      for allowed: Set<String> in [["default"], ["default", other]] {
        var plan = ControlPlan(handler: handler, args: [:], state: state, available: allowed, owner: false)
        guard case let .listing(ids, count) = try plan.resolve() else { Issue.record("Missing listing"); return }
        let result = try plan.listing(ids, blocked: count) { _ in [] }
        let live = try #require(result[handler == .list_pins ? "pins" : "tabs"]?.array?.first { $0["id"]?.string == tab })
        #expect(live["url"] == "https://away.test/")
        #expect(live["homeUrl"] == "https://home.test/")
        #expect(live["parked"] == false)
        let rows = result[handler == .list_pins ? "pins" : "parkedPins"]?.array ?? []
        let saved = rows.filter { $0["parked"] == true }
        #expect(saved.count == (allowed.contains(other) ? 1 : 0))
        if allowed.contains(other) {
          #expect(saved.first?["homeUrl"] == "https://park.test/")
          #expect(saved.first?["id"] == nil)
        } else {
          #expect(count == 1)
          #expect(!result.text().contains("park.test"))
        }
      }
    }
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

  @Test func downloadOpeningRequiresTerminalOrRaycastAndAct() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "dl\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "report")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data().write(to: file)
    var state = BrowserState(settings: Settings.hydrated(from: nil))
    state.downloads = [Download(json: ["id": "saved", "profile": "", "path": .string(file.path),
      "filename": "report", "state": "finished"])]
    let store = Store(state: state)
    let normal = try #require(store.state.profiles["default"])
    let grants = AgentGrants(root: root)
    try grants.reconcile([normal], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.setLevel(.developer, for: normal)
      $0.clients["terminal"] = AgentClient(cap: .act)
      $0.clients["raycast"] = AgentClient(cap: .act)
      $0.clients["agent"] = AgentClient(cap: .act)
      $0.clients["editor"] = AgentClient(cap: .act, registration: UUID())
      $0.clients["app"] = AgentClient(cap: .developer, registration: UUID())
    }
    let server = try ControlSocket(root: root, resources: resources, state: { store.state }, text: { _, done in done(nil) })
    defer { server.stop() }
    server.workspace = { store }
    var calls = [DownloadAction]()
    server.downloadFile = { action, item in
      calls.append(action)
      return item.id == "saved"
    }
    try server.refresh()
    let path = root.appending(path: "Control/v1.sock").path
    let args: JSONValue = ["id": "saved"]
    for client in ["terminal", "raycast", "agent", "editor", "app"] {
      let key = try server.rotate(client)
      let local = client == "terminal" || client == "raycast"
      let list = try await exchange(path, key, "list_downloads", [:])
      let actions: JSONValue = local ? ["open", "reveal"] : ["reveal"]
      #expect(list["result"]?["downloads"]?.array?.first?["actions"] == actions)
      calls.removeAll()
      let opened = try await exchange(path, key, "open_download", args)
      if local {
        #expect(opened["result"]?["success"] == true)
      } else {
        #expect(opened["error"]?["code"] == "denied")
      }
      #expect(try await exchange(path, key, "reveal_download", args)["result"]?["success"] == true)
      #expect(calls == (local ? [.open, .reveal] : [.reveal]))
      if client == "app" || client == "editor" {
        let tools = try await exchange(path, key, "_mcp_tools", [:])
        let names = try #require(tools["result"]?["tools"]?.array)
        #expect(!names.contains("open_download"))
        #expect(names.contains("reveal_download"))
      }
      try grants.update { $0.clients[client]?.cap = .read }
      calls.removeAll()
      for command in ["open_download", "reveal_download"] {
        #expect(try await exchange(path, key, command, args)["error"]?["code"] == "denied")
      }
      #expect(calls.isEmpty)
    }
  }

  @Test func downloadFilesUseOnlyFinishedVisibleIDs() throws {
    let wire = try ControlWire(resources)
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try Data().write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    var state = BrowserState(settings: Settings.hydrated(from: nil))
    let finished = Download(json: ["id": "saved-1", "profile": "", "path": .string(file.path),
      "filename": "report", "state": "finished", "url": "https://example.test/file"])
    let pending = Download(json: ["id": "wk-download-1", "profile": "", "state": "downloading",
      "dangerous": true, "received": 7, "total": 12, "url": "file:///secret"])
    state.downloads = [pending, finished]
    var listing = ControlPlan(handler: .list_downloads, args: [:], state: state, available: ["default"], owner: false)
    _ = try listing.resolve()
    let rows = try #require(listing.downloads(canOpen: true)["downloads"]?.array)
    #expect(rows.count == 2)
    #expect(rows.first?["actions"] == ["cancel"])
    #expect(rows.first?["received"] == 7)
    #expect(rows.first?["total"] == 12)
    #expect(rows.first?["url"] == "file:")
    #expect(!rows.contains { $0.text().contains("/secret") })
    #expect(rows.last?["actions"] == ["open", "reveal"])
    #expect(rows.last?["url"] == "https://example.test/file")
    #expect(rows.last?["path"] == nil)
    let readOnly = listing.downloads(readOnlyEngines: [""], canOpen: true)
    #expect(readOnly["downloads"]?.array?.last?["actions"]?.array == [])
    for handler in [ControlHandler.open_download, .reveal_download] {
      let invalid: JSONValue = ["version": 1, "id": "a", "key": "fixture", "command": .string(handler.rawValue),
        "arguments": ["id": "saved-1", "path": .string(file.path)]]
      #expect(wire.request(Data(invalid.text().utf8))?.refusal == .invalid_arguments)
      #expect(handler.minimum == .act)
      var plan = ControlPlan(handler: handler, args: ["id": "saved-1"], state: state, available: ["default"], owner: false)
      guard case .download(let action, let item) = try plan.resolve() else { Issue.record("Missing download"); return }
      #expect(action == (handler == .open_download ? .open : .reveal))
      #expect(item == finished)
      var blocked = ControlPlan(handler: handler, args: ["id": "saved-1"], state: state, available: [], owner: false)
      #expect(throws: ControlRefusal.not_found) { try blocked.resolve() }
      var unsafe = ControlPlan(handler: handler, args: ["id": "wk-download-1"], state: state, available: ["default"], owner: false)
      #expect(throws: ControlRefusal.denied) { try unsafe.resolve() }
    }
    try FileManager.default.removeItem(at: file)
    #expect(!finished.allowsControl(.open))
    #expect(!finished.allowsControl(.reveal))
  }

  @Test func cleanupRequiresTheReviewedTabs() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.test/"]])).result?.string)
    let first = try #require(store.state.activeTabId(window))
    try store.dispatch(Command("newTab", [.string(window), ["url": "https://one.test/"]]))
    var state = store.state
    state.tabs[first]?.lastActiveAt = 0
    state.live[first] = PageLiveFacts()
    for handler in [ControlHandler.close_duplicates, .sleep_idle] {
      var preview = ControlPlan(handler: handler, args: [:], state: state, available: ["default"], owner: false)
      guard case .preview = try preview.resolve() else { Issue.record("Expected preview"); return }
      #expect(preview.receipt["ids"] == JSONValue([first]))
      #expect(preview.receipt["tabs"]?.array?.first?["id"]?.string == first)
      let args: JSONObject = ["dry_run": false, "preview": try #require(preview.receipt["preview"])]
      var apply = ControlPlan(handler: handler, args: args, state: state, available: ["default"], owner: false)
      _ = try apply.resolve()
      #expect(apply.receipt["dryRun"] == false)
      var changed = state
      changed.tabs[first]?.url = "https://changed.test/"
      var stale = ControlPlan(handler: handler, args: args, state: changed, available: ["default"], owner: false)
      guard case .preview = try stale.resolve() else { Issue.record("Applied stale preview"); return }
      #expect(stale.receipt["dryRun"] == true)
      #expect(stale.receipt["preview"] != args["preview"])
      changed = state
      changed.tabs[first]?.pinned = true
      var pinned = ControlPlan(handler: handler, args: args, state: changed, available: ["default"], owner: false)
      guard case .preview = try pinned.resolve() else { Issue.record("Applied to a pin"); return }
      #expect(pinned.receipt["ids"]?.array == [])
    }
  }

  @Test func groupPreviewCountsMembersAndGuardsDeletion() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [])).result?.string)
    let tab = try #require(store.state.activeTabId(window))
    let group = try #require(try store.dispatch(Command("createGroup", [JSONValue([tab]), ["name": "Work"]])).result?.string)
    let inventory = try store.state.controlInventory(["default"], groupsOnly: true)
    #expect(inventory["groups"]?.array?.first?["tabCount"] == 1)
    #expect(inventory["groups"]?.array?.first?["tabIds"] == JSONValue([tab]))
    var preview = ControlPlan(handler: .delete_group, args: ["id": .string(group)], state: store.state, available: ["default"], owner: false)
    guard case .sidebar(let request) = try preview.resolve() else { Issue.record("Missing deletion"); return }
    #expect(request["dryRun"] == true)
    #expect(preview.receipt["tabCount"] == 1)
    let args: JSONObject = ["id": .string(group), "dry_run": false, "preview": try #require(preview.receipt["preview"])]
    var state = store.state
    state.tabs[tab]?.url = "https://changed.test/"
    var stale = ControlPlan(handler: .delete_group, args: args, state: state, available: ["default"], owner: false)
    guard case .sidebar(let refreshed) = try stale.resolve() else { Issue.record("Missing preview"); return }
    #expect(refreshed["dryRun"] == true)
    var apply = ControlPlan(handler: .delete_group, args: args, state: store.state, available: ["default"], owner: false)
    guard case .sidebar(let confirmed) = try apply.resolve() else { Issue.record("Missing apply"); return }
    #expect(confirmed["dryRun"] == false)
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
    for offset in [0, 1, 10_000_000] {
      var history = ControlPlan(handler: .search_history, args: ["offset": JSONValue(offset), "limit": 1],
        state: state, available: ["default"], owner: false)
      guard case let .listing(ids, count) = try history.resolve() else { Issue.record("Missing listing"); return }
      let result = try history.listing(ids, blocked: count) { _ in
        Issue.record("Read a shared engine with a blocked alias")
        return []
      }
      #expect(result["history"]?.array == [])
      #expect(result["blockedProfiles"] == 1)
    }
    for handler in [ControlHandler.pause_download, .cancel_download, .resume_download, .open_download, .reveal_download] {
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

extension ControlSocketTests {
  @Test func workspaceActions() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://one.test"]])).result?.string)
    let a = try #require(store.state.activeTabId(window))
    let b = try #require(try store.dispatch(Command("newTab", [.string(window), ["url": "https://two.test"]])).result?.string)
    func apply(_ handler: ControlHandler, _ args: JSONObject, state: BrowserState? = nil) throws {
      var plan = ControlPlan(handler: handler, args: args, state: state ?? store.state, available: ["default"], owner: false)
      guard case .commands(let commands, _) = try plan.resolve() else { throw ControlRefusal.unsupported }
      #expect(plan.focus == nil)
      #expect(plan.profiles == ["default"])
      try store.dispatch(commands)
    }
    try apply(.split_tabs, ["tabs": JSONValue([a, b])])
    #expect(Splits.splitOf(store.state, a)?.tabIds == [a, b])
    try apply(.split_tabs, ["tabs": JSONValue([b]), "separate": true])
    #expect(Splits.splitOf(store.state, a) == nil)
    #expect(throws: ControlRefusal.invalid_arguments) { try apply(.split_tabs, ["tabs": JSONValue([a, a])]) }
    var asleep = store.state
    asleep.tabs[a]?.unloaded = true
    let sleeping = Store(state: asleep)
    var wake = ControlPlan(handler: .wake_tab, args: ["id": .string(a)], state: asleep, available: ["default"], owner: true)
    guard case .commands(let commands, _) = try wake.resolve() else { throw ControlRefusal.unsupported }
    try sleeping.dispatch(commands)
    #expect(sleeping.state.tabs[a]?.unloaded != true)
    #expect(sleeping.state.activeTabId(window) == b)
    try store.dispatch(Command("closeTab", [.string(a)]))
    var before = store.state
    var hidden = try #require(before.closedTabs.last)
    hidden.id = "blocked"
    hidden.tab.profileId = "blocked"
    before.closedTabs.append(hidden)
    hidden.id = "private"
    hidden.tab.profileId = Ids.incognitoProfileId(windowId: "private", originalProfileId: "default")
    before.closedTabs.append(hidden)
    try apply(.reopen_tabs, ["count": 3], state: before)
    #expect(store.state.closedTabs.isEmpty)
    #expect(store.state.tabs.values.contains { $0.url == "https://one.test" })
    before.closedTabs.removeFirst()
    #expect(throws: ControlRefusal.not_found) { try apply(.reopen_tabs, [:], state: before) }
    try apply(.little_window, ["url": "https://little.test"])
    #expect(store.state.windows.values.contains { $0.isSmall })
    #expect(store.state.ui.focusedWindowId == window)
    #expect(throws: ControlRefusal.invalid_arguments) { try apply(.little_window, ["url": "file:///bad"]) }
    for handler in [ControlHandler.run_command, .reopen_tabs, .wake_tab, .split_tabs, .little_window] {
      #expect(handler.minimum == .act)
      for isPrivate in [false, true] {
        var denied = asleep
        denied.windows[window]?.incognito = isPrivate
        if !isPrivate { denied.windows[window]?.profileId = "blocked" }
        var plan = ControlPlan(handler: handler, args: ["list": true, "id": .string(a), "tabs": JSONValue([a, b]), "url": "https://little.test"],
          state: denied, available: ["default"], owner: true)
        #expect(throws: ControlRefusal.not_found) { try plan.resolve() }
      }
    }
  }
}

extension ControlSocketTests {
  @Test func menuClassificationAndResolution() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let w = try #require(try store.dispatch(Command("createWindow", [])).result?.string)
    let rows = ControlMenuPolicy.rules.keys.map {
      ControlMenuItem(name: $0, title: $0 == "newTab" ? "New Tab" : $0, shortcut: "⌘T", available: true)
    }
    func run(_ args: JSONObject) throws -> ControlPlan {
      var plan = ControlPlan(handler: .run_command, args: args, state: store.state, available: ["default"], owner: false)
      plan.menu = { window in
        #expect(window == w)
        return rows + [ControlMenuItem(name: "newWindow:secret", title: "Secret", shortcut: "", available: true)]
      }
      _ = try plan.resolve()
      return plan
    }
    let list = try #require(try run(["list": true]).receipt["commands"]?.array)
    let names = Set(list.compactMap { $0["name"]?.string })
    #expect(!names.contains("newWindow:secret"))
    for id in ["std:checkForUpdates:", "std:installPendingUpdate:"] {
      #expect(!ControlSocket.recognizesMenuName(id))
      #expect(throws: ControlMenuError.self) { try run(["name": .string(id)]) }
    }
    #expect(list.first { $0["name"] == "reopenClosedTab" }?["available"] == false)
    for (key, rule) in ControlMenuPolicy.rules {
      switch rule {
      case .allow(let level, let requirement, let choices):
        #expect(level >= .act)
        if choices.isEmpty && requirement != .profile(0) { #expect(names.contains(key)) }
        if level == .developer || requirement == .settings {
          #expect(!list.contains { $0["name"] == .string(key) && $0["available"] == true })
        }
      case .exclude(let reason):
        #expect(!reason.isEmpty && !names.contains(key))
        do {
          _ = try run(["name": .string(key)])
          Issue.record("Ran an excluded command")
        } catch let error as ControlMenuError {
          #expect(error.code == .unsupported && error.reason == "\(key) is excluded. \(reason)" && error.names.isEmpty)
        }
      }
    }
    #expect(try run(["name": "New Tab"]).receipt["name"] == "newTab")
    #expect(try run(["name": "duplicateTab", "focus": true]).focus == w)
    let ambiguous = ["one", "two"].map { ControlMenuItem(name: $0, title: "Same", shortcut: "", available: true) }
    do {
      _ = try ControlMenuItem.match("Same", in: ambiguous)
      Issue.record("Accepted an ambiguous title")
    } catch let error as ControlMenuError {
      #expect(error.code == .ambiguous && error.names == ["one", "two"])
    }
    do {
      _ = try run(["name": "newTa"])
      Issue.record("Accepted a prefix")
    } catch let error as ControlMenuError {
      #expect(error.code == .no_match && error.names.first == "newTab")
    }
  }
}

extension ControlSocketTests {
  @Test func menuPermissionsAndDestinations() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let window = try #require(try store.dispatch(Command("createWindow", [["url": "https://example.test"]])).result?.string)
    let tab = try #require(store.state.activeTabId(window))
    let other = try #require(try store.dispatch(Command("createProfile", [["name": "Hidden"]])).result?.string)
    let settings = ["toggleSidebarIconsOnly", "toggleTabLayout", "toggleAddressBar", "toggleBookmarksBar", "toggleFullUrl",
      "toggleMute", "setAppearance:dark", "setBookmarksBar:always", "setSidebarPosition:right"]
    let developer = ["devTools", "toggleDevTools", "inspectElements", "javaScriptConsole"]
    let views = ["toggleSidebar", "downloads", "showHistory", "manageBookmarks", "keyboardShortcuts", "focusCommandBar", "openSplitPane"]
    let switches = ["nextProfile", "previousProfile", "switchProfile:" + other]
    let find = ["findNext", "findPrevious"]
    let names = settings + developer + views + switches + find + ["taskManager"]
    func resolve(_ name: String? = nil, owner: Bool = false, dev: Bool = false, grant: Bool = false) throws -> ControlPlan {
      let args: JSONObject = name.map { ["name": .string($0)] } ?? ["list": true]
      var plan = ControlPlan(handler: .run_command, args: args, state: store.state,
        available: grant ? ["default", other] : ["default"], owner: owner)
      if dev { plan.developerProfiles = ["default"] }
      plan.menu = { _ in names.map { ControlMenuItem(name: $0, title: $0.hasPrefix("switchProfile:") ? "Hidden" : $0, shortcut: "", available: true) } }
      let work = try plan.resolve()
      if let name, switches.contains(name) {
        guard case .commands(let commands, _) = work else { Issue.record("Missing profile switch"); return plan }
        #expect(commands == [Command("switchProfile", [.string(window), .string(other)])])
      }
      return plan
    }
    let list = try #require(try resolve().receipt["commands"]?.array)
    #expect(!JSONValue.array(list).text().contains(other) && !JSONValue.array(list).text().contains("Hidden"))
    for name in views {
      #expect(try resolve(name).receipt["name"] == .string(name))
      #expect(list.contains { $0["name"] == .string(name) && $0["available"] == true })
    }
    for name in settings + developer + find + switches.prefix(2) + ["taskManager"] {
      #expect(list.contains { $0["name"] == .string(name) && $0["available"] == false })
    }
    for name in settings {
      #expect(throws: ControlMenuError.self) { try resolve(name, dev: true) }
      #expect(try resolve(name, owner: true, grant: true).receipt["success"] == true)
    }
    for name in developer {
      #expect(throws: ControlMenuError.self) { try resolve(name, owner: true) }
      #expect(try resolve(name, dev: true).menuAccess == .developer)
    }
    for name in switches {
      #expect(throws: ControlRefusal.not_found) { try resolve(name) }
      #expect(try resolve(name, grant: true).profiles == ["default", other])
    }
    #expect(throws: ControlRefusal.not_found) { try resolve("taskManager") }
    #expect(try resolve("taskManager", grant: true).profiles.contains(other))
    for name in ["setAppearance", "setSidebarPosition", "setBookmarksBar", "switchProfile"] {
      #expect(throws: ControlMenuError.self) { try resolve(name, owner: true, grant: true) }
    }
    for name in ["setAppearance:purple", "setSidebarPosition:top", "setBookmarksBar:other", "toggleMute:any"] {
      #expect(ControlMenuPolicy.rule(name) == nil)
    }
    do {
      _ = try resolve("switchProfil", grant: true)
      Issue.record("Accepted a partial command")
    } catch let error as ControlMenuError {
      #expect(error.code == .no_match && !error.names.joined().contains(other))
    }
    let enabled = try #require(try resolve(owner: true, dev: true, grant: true).receipt["commands"]?.array)
    for name in settings + developer + switches {
      #expect(enabled.contains { $0["name"] == .string(name) && $0["available"] == true })
    }
    for name in find { #expect(throws: ControlMenuError.self) { try resolve(name) } }
    _ = try store.dispatch(Command("setFind", [.string(tab), ["query": "example"]]))
    for name in find { #expect(try resolve(name).receipt["success"] == true) }
  }

  @Test func siteMuteChecksEveryAffectedWindow() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let w = try #require(try store.dispatch(Command("createWindow", [["url": "https://example.test"]])).result?.string)
    let second = try #require(try store.dispatch(Command("createWindow", [["url": "https://www.example.test/path"]])).result?.string)
    let other = try #require(try store.dispatch(Command("createProfile", [["name": "Other"]])).result?.string)
    _ = try store.dispatch(Command("switchProfile", [.string(second), .string(other)]))
    _ = try store.dispatch(Command("setFocusedWindow", [.string(w)]))
    func plan(_ args: JSONObject, _ allowed: Set<String>) throws -> ControlPlan {
      var result = ControlPlan(handler: .run_command, args: args, state: store.state, available: allowed, owner: true)
      result.menu = { _ in [ControlMenuItem(name: "toggleMute", title: "Mute Site", shortcut: "", available: true)] }
      _ = try result.resolve()
      return result
    }
    let list = try plan(["list": true], ["default"])
    #expect(list.receipt["commands"]?.array?.first?["available"] == false)
    #expect(throws: ControlRefusal.not_found) { try plan(["name": "Mute Site"], ["default"]) }
    #expect(try plan(["name": "toggleMute"], ["default", other]).profiles.contains(other))
  }

  @Test func menuChecksOtherWindowsAndSharedCollections() throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let w = try #require(try store.dispatch(Command("createWindow", [])).result?.string)
    let privateWindow = try #require(try store.dispatch(Command("createWindow", [["incognito": true]])).result?.string)
    var state = store.state
    state.ui.focusedWindowId = w
    state.profiles["shared"] = Profile(id: "shared", name: "Shared", color: "blue", icon: nil, createdAt: 2, dataId: "default")
    func resolve(_ name: String, focus: Bool = false) throws -> ControlPlan {
      var plan = ControlPlan(handler: .run_command, args: ["window": .string(w), "name": .string(name), "focus": .bool(focus)],
        state: state, available: ["default"], owner: true)
      plan.menuWindowIsKey = { _ in false }
      plan.menu = { _ in [ControlMenuItem(name: name, title: name, shortcut: "", available: true)] }
      _ = try plan.resolve()
      return plan
    }
    for name in ["toggleSidebarIconsOnly", "toggleTabLayout", "setSidebarPosition:left", "taskManager",
      "downloads", "showHistory", "manageBookmarks", "focusCommandBar"] {
      #expect(throws: ControlRefusal.not_found) { try resolve(name) }
    }
    #expect(try resolve("toggleSidebar").receipt["success"] == true)
    #expect(try resolve("focusCommandBar", focus: true).focus == w)
    state.ui.focusedWindowId = privateWindow
    #expect(throws: ControlMenuError.self) { try resolve("toggleFullUrl") }
  }

  @Test func workspaceSocketRequiresBothGrantsAndExplicitFocus() async throws {
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    let w = try #require(try store.dispatch(Command("createWindow", [["url": "https://first.test/"]])).result?.string)
    let a = try #require(store.state.activeTabId(w))
    let b = try #require(try store.dispatch(Command("newTab", [.string(w), ["url": "https://second.test/"]])).result?.string)
    let profile = try #require(store.state.profiles["default"])
    let root = FileManager.default.temporaryDirectory.appending(path: "ws\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["terminal"] = AgentClient(cap: .read)
      $0.setLevel(.act, for: profile)
    }
    let server = try ControlSocket(root: root, resources: resources, state: { store.state }, text: { _, done in done(nil) })
    defer { server.stop() }
    server.workspace = { store }
    var focused = [String]()
    server.changed = { _, _, id in if let id { focused.append(id) } }
    var calls = 0
    server.menuRows = { _ in [("reload", "Refresh", "⌘R", true)] }
    server.performMenu = { _, _ in calls += 1; return true }
    try server.refresh()
    let path = root.appending(path: "Control/v1.sock").path
    let key = try server.rotate("terminal")
    let inputs: [(String, JSONValue)] = [
      ("run_command", ["list": true]), ("run_command", ["name": "reload"]), ("reopen_tabs", [:]),
      ("wake_tab", ["id": .string(a)]), ("split_tabs", ["tabs": JSONValue([a, b])]), ("little_window", ["url": "https://little.test/"])
    ]
    let initial = store.state
    for (name, args) in inputs {
      #expect(try await exchange(path, key, name, args)["error"]?["code"] == "denied")
    }
    try grants.update {
      $0.clients["terminal"] = AgentClient(cap: .act)
      $0.setLevel(.off, for: profile)
    }
    for (name, args) in inputs {
      #expect(try await exchange(path, key, name, args)["error"]?["code"] == "not_found")
    }
    #expect(calls == 0 && focused.isEmpty && store.state == initial)
    try grants.update { $0.setLevel(.act, for: profile) }
    for focus in [false, true] {
      let result = try await exchange(path, key, "run_command", ["name": "reload", "window": .string(w), "focus": .bool(focus)])
      #expect(result["result"]?["success"] == true)
      #expect(focused == (focus ? [w] : []))
    }
    #expect(calls == 2)
    server.menuRows = { _ in [("toggleDevTools", "Toggle Developer Tools", "", true)] }
    for (cap, level) in [(AgentAccess.act, AgentAccess.developer), (.developer, .act), (.developer, .developer)] {
      try grants.update {
        $0.clients["terminal"] = AgentClient(cap: cap)
        $0.setLevel(level, for: profile)
      }
      let allowed = cap == .developer && level == .developer
      let list = try await exchange(path, key, "run_command", ["list": true])
      #expect(list["result"]?["commands"]?.array?.first?["available"] == .bool(allowed))
      let result = try await exchange(path, key, "run_command", ["name": "Toggle Developer Tools"])
      if allowed {
        #expect(result["result"]?["success"] == true)
      } else {
        #expect(result["error"]?["code"] == "denied" && result["error"]?["reason"]?.string?.contains("Developer") == true)
      }
    }
    #expect(calls == 3)
    let little = try await exchange(path, key, "little_window", ["url": "https://little.test/", "focus": true])
    let created = try #require(little["result"]?["id"]?.string)
    #expect(focused == [w, created] && store.state.windows[created]?.isSmall == true)
  }
}
