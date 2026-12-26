import Darwin
import Foundation
import SolaraModel
import SolaraStore
import Testing
@testable import SolaraUI

@MainActor
struct MCPTests {
  @Test func stdio() async throws {
    _ = try await #require(processExitsWith: .success) {
      try await MCPTests.exerciseHelper()
    }
  }

  private static func exerciseHelper() async throws {
    let root = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath().appending(path: "m\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let kit = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardizedFileURL
    let resources = kit.appending(path: "../../apps/cli/solara_cli").standardizedFileURL
    let store = Store(state: BrowserState(settings: Settings.hydrated(from: nil)))
    _ = try store.dispatch(Command("createWindow", [["url": "https://example.org/"]]))
    let profile = try #require(store.state.profiles["default"])
    let grants = AgentGrants(root: root)
    let a = UUID(), b = UUID()
    try grants.reconcile([profile], blocked: [])
    try grants.update {
      $0.enabled = true
      $0.clients["reader"] = AgentClient(registration: a)
      $0.clients["editor"] = AgentClient(cap: .act, registration: b)
      $0.setLevel(.act, for: profile)
    }
    let fixtures = root.appending(path: "Resources")
    try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
    for file in ["commands.json", "control.json"] {
      try FileManager.default.copyItem(at: resources.appending(path: file), to: fixtures.appending(path: file))
    }
    try PropertyListEncoder().encode(["CFBundleShortVersionString": "7.3.1"]).write(to: root.appending(path: "Info.plist"))
    var arrived: AsyncStream<Void>.Continuation?
    var pending: (@MainActor (String?) -> Void)?
    var pageOverride: BrowserState?
    let server = try ControlSocket(root: root, resources: resources, state: { pageOverride ?? store.state }) { _, done in pending = done; arrived?.finish() }
    var current = true
    var invalidatePicture = false
    var started = [String]()
    var cancelled = [String]()
    var complete: (@MainActor (String) -> Void)?
    server.cancelTool = { cancelled.append($0) }
    server.toolTarget = { id, window, original in
      #expect(store.state.tabs[id]?.windowId == window)
      #expect(original.id == profile.id)
      return ControlSocket.ToolTarget(current: { current }, run: { command, args, level, lease, remaining, allowed, done in
        #expect(allowed())
        #expect(UUID(uuidString: lease) != nil)
        #expect((1...30000).contains(remaining))
        #expect(args["target_id"] == nil)
        started.append(lease)
        if command == "heap_snapshot" || command == "cpu_profile" {
          #expect(level == .developer)
          let fd = Int32(args["descriptor"]?.int ?? -1)
          #expect(write(fd, "sensitive", 9) == 9)
          done(#"{"summary":"Recording summary"}"#)
        } else if command == "evaluate" && args["expression"]?.string?.contains("PerformanceObserver") == true {
          #expect(level == .developer)
          done(#"{"value":{"summary":"Page timings"}}"#)
        } else if command == "protected_viewport" {
          #expect(level < .developer)
          #expect(args.isEmpty)
          if invalidatePicture { current = false }
          done(#"{"mimeType":"image/png","data":"iVBORw0KGgo="}"#)
        } else if command == "list_elements" {
          #expect(level == .read)
          done(#"{"untrusted":true,"elements":[{"ref":"@a","role":"button","name":"Save","state":"enabled"}],"truncated":false}"#)
        } else if command == "check_box" {
          #expect(args["selector"] == "label=Allow")
          done(#"{"matches":{"untrusted":true,"elements":[{"ref":"@a","role":"checkbox","name":"Allow","state":"checked"},{"ref":"@b","role":"checkbox","name":"Allow","state":"unchecked"}],"truncated":false}}"#)
        } else if command == "click" {
          #expect(level == .act)
          #expect(args["selector"] == "button")
          done(#"{"success":true}"#)
          done(#"{"success":false}"#)
        } else {
          complete = done
          arrived?.finish()
        }
      })
    }
    server.developerPicture = { _, done in Issue.record("Raw capture reached below Developer"); done(nil) }
    let tab = try #require(store.state.tabs.keys.first)
    defer { server.stop() }
    try server.refresh()
    func request(_ id: UUID, _ method: String, _ name: String = "", arguments: JSONValue = [:]) async throws -> JSONValue {
      let process = Process()
      process.executableURL = kit.appending(path: ".build/debug/solara-mcp")
      process.arguments = [root.path, id.uuidString]
      process.environment = ["PATH": "", "SOLARA_MCP_TEST_RESOURCES": fixtures.path]
      let input = Pipe(), output = Pipe()
      process.standardInput = input
      process.standardOutput = output
      let (exit, terminated) = AsyncStream<Void>.makeStream()
      process.terminationHandler = { _ in terminated.finish() }
      try process.run()
      let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
      DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: watchdog)
      defer { watchdog.cancel() }
      let initLine = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
      let ready = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
      let query: JSONValue = ["jsonrpc":"2.0","id":2,"method":.string(method),"params":["name":.string(name), "arguments":arguments]]
      try input.fileHandleForWriting.write(contentsOf: Data("bad\n\(initLine)\n\(ready)\n\(query.text())\n".utf8))
      try input.fileHandleForWriting.close()
      let outputData = Task.detached { output.fileHandleForReading.readDataToEndOfFile() }
      for await _ in exit {}
      #expect(process.terminationStatus == 0)
      let lines = try await outputData.value.split(separator: 10).map { try JSONValue.parseUnique(Data($0)) }
      try #require(lines.count == 3)
      #expect(lines[0]["error"]?["code"] == -32700)
      #expect(lines[1]["result"]?["instructions"]?.string?.contains("untrusted") == true)
      #expect(lines[1]["result"]?["serverInfo"]?["version"] == "7.3.1")
      return lines[2]["result"] ?? .null
    }
    let read = try await request(a, "tools/list")
    let act = try await request(b, "tools/list")
    #expect(read["tools"]?.array?.count == 18)
    #expect(act["tools"]?.array?.count == 59)
    func properties(_ list: JSONValue, _ name: String) throws -> JSONObject {
      let tool = try #require(list["tools"]?.array?.first { $0["name"] == .string(name) })
      return try #require(tool["inputSchema"]?["properties"]?.object)
    }
    for list in [read, act] {
      #expect(try properties(list, "list_tabs")["cpu"]?["type"] == "boolean")
      #expect(try properties(list, "power")["seconds"]?["type"] == "number")
      #expect(try properties(list, "power")["watch"] == nil)
      #expect(list["tools"]?.array?.first { $0["name"] == "wait_tab" }?["annotations"]?["readOnlyHint"] == true)
      let fields = try properties(list, "wait_tab")
      #expect(fields["loaded"] != nil && fields["url"] != nil)
      #expect(fields["visible"] == nil && fields["present"] == nil)
    }
    for name in ["run_command", "reopen_tabs", "wake_tab", "split_tabs", "little_window"] {
      #expect(read["tools"]?.array?.contains { $0["name"] == .string(name) } == false)
      #expect(act["tools"]?.array?.contains { $0["name"] == .string(name) } == true)
    }
    var invoked = [String]()
    server.workspace = { store }
    server.menuRows = { _ in [("reload", "Refresh", "⌘R", true), ("openSettings", "Settings", "", true), ("toggleFullUrl", "Full URL", "", true), ("devTools", "Developer Tools", "", true)] }
    server.performMenu = { name, _ in invoked.append(name); return true }
    let menu = try await request(b, "tools/call", "run_command", arguments: ["list": true])
    #expect(menu.text().contains("Refresh") && !menu.text().contains("openSettings"))
    let excluded = try await request(b, "tools/call", "run_command", arguments: ["name": "quit"])
    #expect(excluded["isError"] == true && excluded.text().contains("quit is excluded"))
    for name in ["toggleFullUrl", "devTools"] {
      let denied = try await request(b, "tools/call", "run_command", arguments: ["name": .string(name)])
      #expect(denied["isError"] == true && invoked.isEmpty)
      #expect(denied.text().contains(name == "devTools" ? "Developer" : "config set"))
    }
    let unknown = try await request(b, "tools/call", "run_command", arguments: ["name": "refres"])
    #expect(unknown["isError"] == true && unknown.text().contains("reload"))
    let readOnly = try await request(a, "tools/call", "run_command", arguments: ["name": "reload"])
    #expect(readOnly["isError"] == true && invoked.isEmpty)
    let executed = try await request(b, "tools/call", "run_command", arguments: ["name": "Refresh"])
    #expect(executed["isError"] == nil && invoked == ["reload"])
    let power = try await request(a, "tools/call", "power", arguments: ["seconds": 0.25])
    #expect(power["isError"] == nil)
    #expect(power.text().contains("screenIncluded"))
    let cpu = try await request(a, "tools/call", "list_tabs", arguments: ["cpu": true])
    #expect(cpu["isError"] == nil)
    #expect(cpu.text().contains("cpuPercent"))
    let watch = try await request(a, "tools/call", "power", arguments: ["watch": true])
    #expect(watch["isError"] == true)
    let waited = try await request(a, "tools/call", "wait_tab", arguments: ["target_id": .string(tab), "url": "https://example.org/"])
    #expect(waited["isError"] == nil)
    let refusedWait = try await request(b, "tools/call", "wait_tab", arguments: ["target_id": .string(tab), "visible": "a"])
    #expect(refusedWait.text().contains("Developer"))
    #expect(read.text().contains("current_url"))
    #expect(!read.text().contains("open_tab"))
    #expect(act.text().contains("open_tab"))
    #expect(!act.text().contains("config_get"))
    #expect(!act.text().contains("\"exec\""))
    #expect(act["tools"]?.array?.first?["annotations"] != nil)
    #expect(!act.text().contains("Work in a tab"))
    #expect(read["tools"]?.array?.first?["description"]?.string?.contains("untrusted") == true)
    #expect(act["tools"]?.array?.first { $0["name"] == "delete_folder" }?["description"]?.string?.contains("Ask") == true)
    #expect(read.text().contains("console"))
    for name in ["console", "network"] {
      #expect(try properties(read, name)["duration_ms"]?["maximum"] == 25000)
    }
    #expect(!read.text().contains("include_bodies"))
    #expect(!act.text().contains("evaluate"))
    let click: JSONValue = ["target_id": .string(tab), "selector": "button"]
    let refusedClick = try await request(a, "tools/call", "click", arguments: click)
    #expect(refusedClick["isError"] == true)
    let refusedBody = try await request(b, "tools/call", "network", arguments: ["target_id": .string(tab), "include_bodies": true])
    #expect(refusedBody.text().contains("Developer"))
    #expect(try properties(act, "type_text")["append"] == nil)
    let refusedAppend = try await request(b, "tools/call", "type_text",
      arguments: ["target_id": .string(tab), "selector": "#q", "text": "hello", "append": true])
    #expect(refusedAppend.text().contains("Developer"))
    #expect(started.isEmpty)
    let clicked = try await request(b, "tools/call", "click", arguments: click)
    #expect(clicked["isError"] == nil)
    #expect(started.count == 1)
    #expect(try properties(read, "list_elements")["target_id"] != nil)
    for name in ["back_tab", "forward_tab", "select_option", "check_box", "uncheck_box", "scroll_page"] {
      #expect(read["tools"]?.array?.contains { $0["name"] == .string(name) } == false)
      #expect(try properties(act, name)["target_id"] != nil)
    }
    let listed = try await request(a, "tools/call", "list_elements", arguments: ["target_id": .string(tab)])
    #expect(listed.text().contains("@a") && listed["_meta"]?["untrusted"] == true)
    let conflict = try await request(b, "tools/call", "check_box", arguments: ["target_id": .string(tab), "selector": "label=Allow"])
    #expect(conflict["isError"] == true && conflict.text().contains("@a") && conflict.text().contains("@b"))
    #expect(cancelled == started)
    try grants.update {
      $0.clients["editor"]?.cap = .developer
      $0.setLevel(.developer, for: profile)
    }
    try server.refresh()
    let developer = try await request(b, "tools/list")
    #expect(developer["tools"]?.array?.count == 69)
    for list in [act, developer] {
      #expect(list["tools"]?.array?.contains { $0["name"] == "open_download" } == false)
      #expect(list["tools"]?.array?.contains { $0["name"] == "reveal_download" } == true)
    }
    let refusedOpen = try await request(b, "tools/call", "open_download", arguments: ["id": "saved"])
    #expect(refusedOpen["isError"] == true)
    #expect(refusedOpen.text().contains("Update Solara and the command to matching versions."))
    let hints = try #require(developer["tools"]?.array?.first { $0["name"] == "wait_tab" }?["annotations"])
    #expect(hints["readOnlyHint"] == false && hints["destructiveHint"] == true && hints["idempotentHint"] == false)
    #expect(try properties(developer, "wait_tab")["visible"] != nil)
    #expect(try properties(developer, "wait_tab")["present"] != nil)
    #expect(try properties(developer, "type_text")["append"] != nil)
    #expect(developer.text().contains("include_bodies"))
    for name in ["performance", "page_memory", "heap_snapshot", "cpu_profile", "audit_page"] {
      #expect(developer["tools"]?.array?.contains { $0["name"]?.string == name } == true)
      #expect(act["tools"]?.array?.contains { $0["name"]?.string == name } == false)
    }
    for name in ["heap_snapshot", "cpu_profile"] {
      let response = try await request(b, "tools/call", name, arguments: ["target_id": .string(tab)])
      #expect(response["_meta"]?["untrusted"] == true)
      #expect(response.text().contains("Recording summary"))
      #expect(!response.text().contains("sensitive") && !response.text().contains(root.path))
    }
    let audit = try await request(b, "tools/call", "audit_page", arguments: ["target_id": .string(tab)])
    #expect(audit["_meta"]?["untrusted"] == true)
    #expect(audit.text().contains("Page timings"))
    #expect(cancelled == started)
    #expect(developer.text().contains("evaluate"))
    for name in ["capture_page", "capture_element", "print_pdf"] {
      #expect(!act.text().contains(name))
      #expect(developer.text().contains(name))
    }
    #expect(!developer.text().contains("send_keys"))
    #expect(!developer.text().contains("send_mouse"))
    let protectedOnly = server.developerPicture
    for lowerCap in [true, false] {
      var picture: (@MainActor (Data?) -> Void)?
      let (arrival, signal) = AsyncStream<Void>.makeStream()
      server.developerPicture = { _, done in picture = done; signal.finish() }
      let task = Task {
        defer { signal.finish() }
        return try await request(b, "tools/call", "screenshot_tab", arguments: ["id": .string(tab)])
      }
      for await _ in arrival {}
      let finish = try #require(picture)
      try grants.update {
        if lowerCap { $0.clients["editor"]?.cap = .act } else { $0.setLevel(.read, for: profile) }
      }
      finish(Data([137, 80, 78, 71, 13, 10, 26, 10]))
      let withheld = try await task.value
      #expect(withheld["isError"] == true)
      #expect(!withheld.text().contains("iVBORw0KGgo="))
      try grants.update {
        $0.clients["editor"]?.cap = .developer
        $0.setLevel(.developer, for: profile)
      }
      try server.refresh()
    }
    server.developerPicture = protectedOnly
    for replace in [true, false] {
      let (arrival, signal) = AsyncStream<Void>.makeStream()
      arrived = signal
      let task = Task {
        defer { signal.finish() }
        return try await request(a, "tools/call", "console", arguments: ["target_id": .string(tab)])
      }
      for await _ in arrival {}
      let finish = try #require(complete)
      complete = nil
      if replace {
        current = false
        server.recheckPages()
        #expect(cancelled == started)
      } else {
        try grants.update { $0.setLevel(.act, for: profile) }
        try server.refresh()
        #expect(cancelled == started)
      }
      finish(#"{"coverageMs":1000,"overflow":0,"incomplete":0,"messages":[{"sequence":1,"level":"log","args":["late"]}]}"#)
      let late = try await task.value
      #expect(late["isError"] == true)
      #expect(!late.text().contains("late"))
      #expect(cancelled == started)
      current = true
    }
    let url = try await request(a, "tools/call", "current_url")
    let text = try #require(url["content"]?.array?.last?["text"]?.string)
    #expect(try JSONValue.parseUnique(Data(text.utf8))["result"]?["url"] == "https://example.org/")
    #expect(url["structuredContent"] == nil)
    #expect(url.text().contains("untrusted"))
    #expect(url.text().components(separatedBy: "example.org").count == 2)
    pageOverride = store.state
    pageOverride?.tabs[tab]?.url = "https://reader:fixture@example.org/path"
    let filtered = try await request(a, "tools/call", "current_url")
    let filteredText = try #require(filtered["content"]?.array?.last?["text"]?.string)
    #expect(try JSONValue.parseUnique(Data(filteredText.utf8))["result"]?["url"] == "https://example.org/path")
    #expect(!filtered.text().contains("reader:fixture"))
    pageOverride = nil
    let image = try await request(a, "tools/call", "screenshot_tab", arguments: ["id": .string(tab)])
    #expect(image["_meta"]?["untrusted"] == true)
    #expect(image["content"]?.array?.last?["type"] == "image")
    #expect(image.text().components(separatedBy: "iVBORw0KGgo=").count == 2)
    invalidatePicture = true
    let changed = try await request(b, "tools/call", "screenshot_tab", arguments: ["id": .string(tab)])
    #expect(changed["isError"] == true)
    #expect(!changed.text().contains("iVBORw0KGgo="))
    current = true
    invalidatePicture = false
    let invalid = try await request(b, "tools/call", "navigate_tab")
    #expect(invalid.text().contains("Invalid command arguments."))
    for name in ["exec", "update", "open_tab"] {
      let denied = try await request(a, "tools/call", name)
      #expect(denied["isError"] == true)
    }
    let denied = try await request(a, "tools/call", "open_tab", arguments: ["url": "https://example.org/"])
    #expect(denied["isError"] == true)
    #expect(denied.text().contains("Control access denied."))
    #expect(denied.text().contains("Act"))
    #expect(denied.text().contains("Settings > Agents"))
    #expect(!denied.text().contains("example.org"))
    try grants.update { $0.clients["editor"]?.cap = .read }
    try server.refresh()
    let limited = try await request(b, "tools/list")
    #expect(limited == read)
    for revoke in [false, true] {
      try grants.update { $0.setLevel(.read, for: profile) }
      try server.refresh()
      let (arrival, signal) = AsyncStream<Void>.makeStream()
      arrived = signal
      let task = Task {
        defer { signal.finish() }
        return try await request(a, "tools/call", "current_text")
      }
      for await _ in arrival {}
      let finish = try #require(pending)
      pending = nil
      try grants.update {
        if revoke { $0.clients["reader"] = nil } else { $0.setLevel(.off, for: profile) }
      }
      try server.refresh()
      finish("late")
      let result = try await task.value
      #expect(result["isError"] == true)
      #expect(!result.text().contains("late"))
      let blocked = try await request(a, "tools/list")
      #expect(blocked["tools"] == [])
    }
    server.stop()
    let closed = try await request(b, "tools/list")
    #expect(closed == act)
    let refused = try await request(b, "tools/call", "current_url")
    #expect(refused["isError"] == true)
  }
}
