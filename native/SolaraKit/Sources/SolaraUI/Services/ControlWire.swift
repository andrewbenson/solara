import Foundation
import SolaraModel
import SolaraStore

enum ControlRefusal: String, Error, CaseIterable {
  case denied, unauthorized, unsupported, invalid_arguments, no_page, too_large
}

struct ControlPage {
  let id: String
  let profile: Profile
  let url: String
  let window: String
  let navigation: Navigation?

  init(_ state: BrowserState) throws {
    guard let window = state.ui.focusedWindowId, let current = state.windows[window] else { throw ControlRefusal.no_page }
    guard !current.incognito, !Ids.isIncognitoProfile(current.profileId) else { throw ControlRefusal.denied }
    guard let id = state.peeks[window]?.tabId ?? state.activeTabId(window), let tab = state.tabs[id] else { throw ControlRefusal.no_page }
    guard tab.windowId == window, tab.profileId == current.profileId, let profile = state.profiles[tab.profileId],
      !Ids.isIncognitoProfile(profile.id) else { throw ControlRefusal.denied }
    guard hasLoadedPage(tab), tab.unloaded != true, state.live[id]?.discarded != true, tab.engine != "webkit",
      let scheme = URL(string: tab.url)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else { throw ControlRefusal.no_page }
    self.id = id
    self.window = window
    self.profile = profile
    url = tab.url
    navigation = tab.navigation
  }

  func matches(_ other: ControlPage) -> Bool {
    id == other.id && profile.id == other.profile.id && profile.createdAt == other.profile.createdAt &&
      window == other.window && url.utf8.elementsEqual(other.url.utf8) && navigation == other.navigation
  }
}

struct ControlWire {
  struct Request {
    let id: String
    let key: String
    let command: String
    let refusal: ControlRefusal?
  }

  let requestLimit: Int
  let responseLimit: Int
  let timeout: Int
  private let fields: Set<String>
  private let handlers: Set<String>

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
    handlers = ["current_url", "current_text"]
    for name in handlers {
      guard let row = catalog[name], row["access"] == "read", row["ownerOnly"] == nil, row["requiresExec"] == nil,
        row["result"]?.string == String(name.dropFirst(8)),
        row["inputSchema"]?["properties"]?.object?.isEmpty == true, row["inputSchema"]?["required"] == []
      else { throw ControlRefusal.unsupported }
    }
  }

  private func integerVersion(_ data: Data) -> Bool {
    guard let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let version = values["version"] as? NSNumber else { return false }
    return !CFNumberIsFloatType(version)
  }

  func request(_ data: Data) -> Request? {
    guard let body = try? JSONValue.parseUnique(data).object, let id = body["id"]?.string, !id.isEmpty else { return nil }
    let key = body["key"]?.string ?? ""
    let command = body["command"]?.string ?? ""
    let refusal: ControlRefusal?
    if Set(body.keys) != fields || body["arguments"]?.object?.isEmpty != true || body["command"]?.string == nil || body["key"]?.string == nil {
      refusal = .invalid_arguments
    } else if body["version"] != 1 || !integerVersion(data) || !handlers.contains(command) {
      refusal = .unsupported
    } else {
      refusal = nil
    }
    return Request(id: id, key: key, command: command, refusal: refusal)
  }
}
