public enum LegacyNames {
  private static let urls = [
    ("netnyahoo://yahu", "solara://game"),
    ("chrome://yahu", "chrome://game"),
    ("netnyahoo://", "solara://"),
  ]

  private static let members: JSMap<String> = [
    "openLinksInSmallYahu": "openLinksInLittleSolara",
    "smallYahuSize": "littleSolaraSize",
  ]

  private static let shortcutIds: JSMap<String> = [
    "newSmallYahu": "newLittleSolara",
    "toggleOpenLinksInSmallYahu": "toggleOpenLinksInLittleSolara",
  ]

  public static func settingName(_ key: String) -> String { members[key] ?? key }

  public static func url(_ value: String) -> String {
    let prefixLength = "view-source:netnyahoo://yahu".utf16.count
    let lower = String(decoding: value.utf16.prefix(prefixLength), as: UTF16.self).lowercased()
    for prefix in ["", "view-source:"] {
      for (old, current) in urls {
        guard lower.jsStartsWith(prefix + old) else { continue }
        let rest = value.jsSlice(prefix.jsLength + old.jsLength)
        if !old.hasSuffix("://"), let first = rest.utf16.first, ![0x2F, 0x3F, 0x23].contains(first) { continue }
        return value.jsSlice(0, prefix.jsLength) + current + rest
      }
    }
    return value
  }

  public static func settings(_ source: JSONObject) -> JSONObject {
    var result = renamed(source, by: members)
    for key in ["shortcuts", "shortcutPrecedence"] {
      if let map = result[key]?.object { result[key] = .object(renamed(map, by: shortcutIds)) }
    }
    for key in ["chosen", "inferred"] {
      guard let entries = result[key]?.array else { continue }
      result[key] = .array(entries.map { entry in
        guard let name = entry.string, let current = members[name] else { return entry }
        return .string(current)
      })
    }
    return result
  }

  public static func syncRecord(_ value: JSONValue) -> JSONValue {
    switch value {
    case .object(let source):
      var result = JSONObject()
      for (key, entry) in source {
        let name = members[key] ?? shortcutIds[key] ?? key
        if !name.jsEquals(key), source.contains(name) { continue }
        result[name] = syncRecord(entry)
      }
      return .object(result)
    case .array(let items): return .array(items.map(syncRecord))
    case .string(let string): return .string(url(string))
    default: return value
    }
  }

  private static func renamed(_ source: JSONObject, by names: JSMap<String>) -> JSONObject {
    var result = JSONObject()
    for (key, value) in source {
      let name = names[key] ?? key
      guard names[key] == nil || !source.contains(name) else { continue }
      result[name] = value
    }
    return result
  }
}
