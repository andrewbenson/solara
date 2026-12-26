package enum AgentSelector {
  static let prefix = "elements."

  package static func extended(_ value: JSONValue?) -> Bool {
    guard let text = value?.string else { return false }
    return text.hasPrefix("@") || text.hasPrefix("label=") || text.hasPrefix("text=")
  }

  package static func wireName(_ name: String, _ args: JSONValue) -> String {
    let usesElements: Bool
    switch name {
    case "wait_tab": usesElements = extended(args["visible"]) || extended(args["present"])
    case "fill_form": usesElements = args["fields"]?.array?.contains { extended($0["selector"]) } == true
    case "click", "type_text", "capture_element": usesElements = extended(args["selector"])
    default: usesElements = false
    }
    return usesElements ? prefix + name : name
  }

  package static func canonicalName(_ name: String) -> String {
    name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : name
  }
}
