import Foundation
import SolaraModel
import SolaraStore

enum ControlRefusal: String, Error, CaseIterable {
  case wait_url, wait_load, wait_present, wait_visible
  case stale_ref, ambiguous, no_match, not_checkable, no_option, no_back, no_forward, no_scroll
  case page_error, shared_renderer, recording_unavailable, recording_failed
  case unsafe_capture, busy, timeout, denied, unauthorized, unsupported, invalid_arguments, no_page, too_large, not_found, asleep
}

struct AmbiguousElements: Error {
  let matches: JSONValue
}

struct ControlPage {
  let id: String
  let profile: Profile
  let url: String
  let window: String
  let navigation: Navigation?

  init(_ state: BrowserState, tabID: String? = nil) throws {
    guard let window = tabID.flatMap({ state.tabs[$0]?.windowId }) ?? state.ui.focusedWindowId, let current = state.windows[window] else { throw ControlRefusal.no_page }
    guard !current.incognito, !Ids.isIncognitoProfile(current.profileId) else { throw ControlRefusal.denied }
    guard let id = tabID ?? state.peeks[window]?.tabId ?? state.activeTabId(window), let tab = state.tabs[id] else { throw ControlRefusal.no_page }
    guard tab.windowId == window, (tabID != nil || tab.profileId == current.profileId), let profile = state.profiles[tab.profileId],
      !Ids.isIncognitoProfile(profile.id) else { throw ControlRefusal.denied }
    if tabID != nil && (tab.unloaded == true || state.live[id]?.discarded == true) { throw ControlRefusal.asleep }
    guard hasLoadedPage(tab), tab.unloaded != true, state.live[id]?.discarded != true, tab.engine != "webkit",
      let scheme = URL(string: tab.url)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else { throw ControlRefusal.no_page }
    self.id = id
    self.window = window
    self.profile = profile
    url = tab.url
    navigation = tab.navigation
  }

  func sharesTab(_ other: ControlPage) -> Bool {
    id == other.id && profile.id == other.profile.id && profile.createdAt == other.profile.createdAt && window == other.window
  }

  func matches(_ other: ControlPage) -> Bool {
    sharesTab(other) && url.utf8.elementsEqual(other.url.utf8) && navigation == other.navigation
  }
}

struct ControlWire {
  struct Request {
    let id: String
    let key: String
    let command: String
    let arguments: JSONObject
    let access: AgentAccess
    let refusal: ControlRefusal?

    var tabID: String? { arguments["target_id"]?.string ?? arguments["id"]?.string }
  }

  static let appCommands: [String: AgentAccess] = [
    "quit": .act, "restart": .act, "update_check": .read, "update_status": .read, "update": .act, "update_restart": .act,
  ]

  static func allowsAppCommand(_ name: String, client: String, cap: AgentAccess) -> Bool {
    guard let minimum = appCommands[name] else { return false }
    return client == "terminal" && cap >= minimum
  }

  let requestLimit: Int
  let responseLimit: Int
  let timeout: Int
  private let fields: Set<String>
  private let handlers: [String: JSONValue]

  init(_ resources: URL) throws {
    func load(_ name: String) throws -> JSONValue {
      try JSONValue.parseUnique(Data(contentsOf: resources.appending(path: name)))
    }
    let descriptor = try load("control.json")
    guard descriptor["version"] == 1, descriptor["directory"] == "Control", descriptor["socket"] == "v1.sock",
      descriptor["credential"] == "cli.key", descriptor["framing"] == "uint32be-utf8-json",
      let request = descriptor["maxRequestBytes"]?.int, request == 262144,
      let response = descriptor["maxResponseBytes"]?.int, response == 4194304,
      let seconds = descriptor["timeoutSeconds"]?.int, seconds == 30,
      descriptor["requestFields"] == ["version", "id", "key", "command", "arguments"],
      descriptor["successFields"] == ["version", "id", "result"], descriptor["failureFields"] == ["version", "id", "error"],
      ControlRefusal.allCases.allSatisfy({ descriptor["errors"]?[$0.rawValue]?.string?.isEmpty == false }),
      let rows = try load("commands.json").array else { throw ControlRefusal.unsupported }
    requestLimit = request
    responseLimit = response
    timeout = seconds
    fields = Set(descriptor["requestFields"]?.array?.compactMap(\.string) ?? [])
    var catalog = [String: JSONValue]()
    for row in rows {
      guard let name = row["name"]?.string, !name.isEmpty, catalog[name] == nil,
        let access = row["access"]?.string, AgentAccess(rawValue: access) != nil,
        row["inputSchema"]?["type"] == "object", row["inputSchema"]?["additionalProperties"] == false
      else { throw ControlRefusal.unsupported }
      catalog[name] = row
    }
    for (name, access) in Self.appCommands {
      let kind = name == "quit" || name == "restart" ? "lifecycle" : "update"
      guard let row = catalog[name], row["ownerOnly"] == true, row["access"]?.string == access.rawValue,
        row["result"]?.string == kind, row["socket"] == true else { throw ControlRefusal.unsupported }
    }
    handlers = catalog.filter { ControlHandler(rawValue: $0.key) != nil || Self.appCommands[$0.key] != nil }
    for handler in ControlHandler.allCases {
      guard let row = handlers[handler.rawValue], row["socket"] == true || (handler.pageTool && row["socket"] == false), row["ownerOnly"] == (handler.ownerOnly ? true : nil),
        row["localOnly"] == (handler.localOnly ? true : nil), row["access"]?.string == handler.minimum.rawValue else { throw ControlRefusal.unsupported }
    }
    for name in ["current_url", "current_text"] {
      guard let row = catalog[name], row["access"] == "read", row["ownerOnly"] == nil,
        row["result"]?.string == String(name.dropFirst(8)),
        row["inputSchema"]?["properties"]?.object?.isEmpty == true, row["inputSchema"]?["required"] == []
      else { throw ControlRefusal.unsupported }
    }
  }

  func enabled(_ handler: ControlHandler) -> Bool { handlers[handler.rawValue]?["socket"] == true }

  private func integerVersion(_ data: Data) -> Bool {
    guard let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let version = values["version"] as? NSNumber else { return false }
    return !CFNumberIsFloatType(version)
  }

  private func valid(_ value: JSONValue, _ schema: JSONValue) -> Bool {
    if let limit = schema["x-maxJsonBytes"]?.int { return value.text().utf8.count <= limit }
    switch schema["type"]?.string {
    case "object":
      guard let object = value.object, let properties = schema["properties"]?.object,
        let required = schema["required"]?.array else { return false }
      return required.allSatisfy { object[$0.string ?? ""] != nil } && object.allSatisfy { key, item in
        properties[key].map { valid(item, $0) } ?? false
      }
    case "array":
      guard let array = value.array, let items = schema["items"],
        array.count >= schema["minItems"]?.int ?? 0, array.count <= schema["maxItems"]?.int ?? 500 else { return false }
      guard array.allSatisfy({ valid($0, items) }) else { return false }
      if let limit = schema["x-maxTotalUtf8Bytes"]?.int {
        return array.reduce(0) { $0 + ($1.string?.utf8.count ?? 0) } <= limit
      }
      return true
    case "string":
      guard let string = value.string else { return false }
      if let limit = schema["x-maxUtf8Bytes"]?.int, string.utf8.count > limit { return false }
      let count = string.unicodeScalars.count
      return count >= (schema["minLength"]?.int ?? 0) && count <= (schema["maxLength"]?.int ?? 8192)
        && schema["enum"]?.array?.contains(value) != false
    case "boolean": return value.bool != nil && schema["enum"]?.array?.contains(value) != false
    case "number", "integer":
      guard let number = value.number, number.isFinite, schema["type"] != "integer" || value.int != nil else { return false }
      return number >= (schema["minimum"]?.number ?? -.infinity) && number <= (schema["maximum"]?.number ?? .infinity)
        && number > (schema["exclusiveMinimum"]?.number ?? -.infinity)
    default: return false
    }
  }

  func toolResult(_ raw: String, for request: Request, evaluating: Bool = false) throws -> JSONValue {
    guard raw.utf8.count <= responseLimit else { throw ControlRefusal.too_large }
    guard let result = try? JSONValue.parseUnique(Data(raw.utf8)), let object = result.object else { throw ControlRefusal.denied }
    if request.command != "screenshot_tab", let matches = result["matches"], object.count == 1,
      let schema = handlers["list_elements"]?["outputSchema"], valid(matches, schema),
      let elements = matches["elements"]?.array, elements.count > 1 {
      throw AmbiguousElements(matches: matches)
    }
    if let error = result["error"]?.string, object.count == 1 {
      if request.command == "evaluate" && error == "invalid_arguments" { throw ControlRefusal.page_error }
      throw ControlRefusal(rawValue: error) ?? .denied
    }
    let output = request.command == "screenshot_tab" ? "capture_page" : request.command
    guard let schema = handlers[evaluating ? "evaluate" : output]?["outputSchema"], valid(result, schema),
      result["success"] != false else { throw ControlRefusal.denied }
    if ["capture_page", "capture_element", "print_pdf"].contains(output) {
      let magic: [UInt8] = request.command == "print_pdf" ? Array("%PDF-".utf8) : [137, 80, 78, 71, 13, 10, 26, 10]
      guard let encoded = result["data"]?.string, let data = Data(base64Encoded: encoded),
        data.count <= 2097152, data.starts(with: magic) else { throw ControlRefusal.denied }
    }
    if request.command == "console" || request.command == "network" {
      guard result["coverageMs"]?.int == (request.arguments["duration_ms"]?.int ?? 1000),
        let rows = result[request.command == "console" ? "messages" : "requests"]?.array,
        let overflow = result["overflow"]?.int else { throw ControlRefusal.denied }
      var previous = 0
      for row in rows {
        guard let sequence = row["sequence"]?.int, sequence > previous else { throw ControlRefusal.denied }
        previous = sequence
      }
      guard previous - rows.count <= overflow else { throw ControlRefusal.denied }
    }
    for row in result["requests"]?.array ?? [] {
      guard let url = row["url"]?.string,
        url.range(of: #"^https?://(?:[a-zA-Z0-9._-]+|\[[0-9a-fA-F:]+\])(?::[0-9]{1,5})?/[^\s#?]*(?:\?[^#&=\s]*=\[redacted\](?:&[^#&=\s]*=\[redacted\])*)?\z"#, options: .regularExpression) != nil
      else { throw ControlRefusal.denied }
      for key in ["requestHeaders", "responseHeaders", "requestBody", "responseBody"] where row[key] != nil {
        guard request.access == .developer, request.arguments["include_bodies"] == true,
          (row[key]?.string?.utf8.count ?? 0) <= 262144 else { throw ControlRefusal.denied }
      }
    }
    return result
  }

  func request(_ data: Data) -> Request? {
    guard let body = try? JSONValue.parseUnique(data).object, let id = body["id"]?.string, !id.isEmpty else { return nil }
    let key = body["key"]?.string ?? ""
    let wireName = body["command"]?.string ?? ""
    let command = AgentSelector.canonicalName(wireName)
    let refusal: ControlRefusal?
    let arguments = body["arguments"] ?? .null
    let row = handlers[command]
    if Set(body.keys) != fields || arguments.object == nil || body["command"]?.string == nil || body["key"]?.string == nil {
      refusal = .invalid_arguments
    } else if body["version"] != 1 || !integerVersion(data) {
      refusal = .unsupported
    } else if wireName != AgentSelector.wireName(command, arguments) {
      refusal = .unsupported
    } else if command == "_mcp_tools" {
      refusal = arguments.object?.isEmpty == true ? nil : .invalid_arguments
    } else if row?["socket"] != true {
      refusal = .unsupported
    } else if command == "wait_tab", ["url", "loaded", "present", "visible"].filter({ arguments[$0] != nil && arguments[$0] != false }).count > 1 {
      refusal = .invalid_arguments
    } else if !valid(arguments, row?["inputSchema"] ?? .null) {
      refusal = .invalid_arguments
    } else if command == "performance", arguments["reload"] == true && arguments["seconds"] != nil {
      refusal = .invalid_arguments
    } else if command == "scroll_page", arguments.object?.count != 2 || arguments["by"] == 0 {
      refusal = .invalid_arguments
    } else if command == "print_pdf", !(0..<20).contains((arguments["last"]?.int ?? 20) - (arguments["first"]?.int ?? 1)) {
      refusal = .invalid_arguments
    } else {
      refusal = nil
    }
    let developer = (command == "network" && arguments["include_bodies"] == true)
      || (command == "type_text" && arguments["append"] == true)
      || (command == "wait_tab" && (arguments["present"] != nil || arguments["visible"] != nil))
    return Request(id: id, key: key, command: command, arguments: arguments.object ?? [:],
      access: developer ? .developer : AgentAccess(rawValue: row?["access"]?.string ?? "") ?? .off, refusal: refusal)
  }
}
