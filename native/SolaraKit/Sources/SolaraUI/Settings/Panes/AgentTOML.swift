import Foundation
import SolaraModel

struct AgentTOML {
  private var kept = ""
  private(set) var entry: JSONObject?

  init(_ data: Data) throws {
    guard let text = String(data: data, encoding: .utf8),
      text.utf8.allSatisfy({ $0 == 9 || $0 == 10 || $0 == 13 || ($0 >= 32 && $0 != 127) }),
      !text.replacingOccurrences(of: "\r\n", with: "").contains("\r") else { throw TOMLReader.invalid }
    var reader = TOMLReader(rest: text[...])
    var tables = Set<[String]>()
    var parents = Set<[String]>()
    var fields = Set<[String]>()
    var table = [String]()
    let server = ["mcp_servers", "solara"]
    while !reader.rest.isEmpty {
      let start = reader.rest.startIndex
      reader.space()
      var owned = false
      if reader.take("[") {
        table = [try reader.key()]
        while reader.take(".") {
          guard table.count < 64 else { throw TOMLReader.invalid }
          table.append(try reader.key())
        }
        guard reader.take("]"), tables.insert(table).inserted,
          table == server || !table.starts(with: server) else { throw TOMLReader.invalid }
        for i in 1...table.count {
          let prefix = Array(table.prefix(i))
          guard !fields.contains(prefix) else { throw TOMLReader.invalid }
          parents.insert(prefix)
        }
        if table == server { entry = [:]; owned = true }
      } else if !reader.atEndOfLine {
        let key = try reader.key()
        let path = table + [key]
        guard reader.take("="), fields.insert(path).inserted, !parents.contains(path),
          !server.starts(with: path) else { throw TOMLReader.invalid }
        let value = try reader.value(depth: 0)
        if table == server {
          guard !reader.arrayHasComment else { throw TOMLReader.invalid }
          entry?[key] = value
          owned = true
        }
        reader.arrayHasComment = false
      }
      reader.space()
      let comment = reader.rest.startIndex
      let hasComment = reader.comment()
      guard reader.rest.isEmpty || reader.newline() else { throw TOMLReader.invalid }
      if !owned || hasComment { kept += text[(owned ? comment : start)..<reader.rest.startIndex] }
    }
  }

  func updating(_ addition: String) -> Data {
    let separator = kept.isEmpty || kept.utf8.last == 10 || addition.isEmpty ? "" : "\n"
    return Data((kept + separator + addition).utf8)
  }
}

private struct TOMLReader {
  static let invalid = CocoaError(.fileReadCorruptFile)
  var rest: Substring
  var arrayHasComment = false

  mutating func take(_ char: Character) -> Bool {
    guard rest.first == char else { return false }
    rest.removeFirst()
    return true
  }

  mutating func space() {
    while take(" ") || take("\t") {}
  }

  var atEndOfLine: Bool {
    rest.isEmpty || rest.first == "#" || rest.first == "\n" || rest.first == "\r\n"
  }

  mutating func newline() -> Bool { take("\n") || take("\r\n") }

  mutating func comment() -> Bool {
    guard take("#") else { return false }
    rest = rest.drop(while: { $0 != "\n" && $0 != "\r\n" })
    return true
  }

  mutating func arraySpace() {
    repeat {
      space()
      if comment() { arrayHasComment = true }
    } while newline()
  }

  mutating func key() throws -> String {
    space()
    defer { space() }
    if let token = rest.prefixMatch(of: /[A-Za-z0-9_-]+/) {
      rest = rest[token.range.upperBound...]
      return String(token.output)
    }
    return try string()
  }

  mutating func string() throws -> String {
    if take("'") {
      let body = rest.prefix { $0 != "'" && $0 != "\n" && $0 != "\r\n" }
      rest = rest[body.endIndex...]
      guard take("'") else { throw Self.invalid }
      return String(body)
    }
    let start = rest.startIndex
    guard take("\"") else { throw Self.invalid }
    while !rest.isEmpty {
      if take("\"") {
        let raw = rest.base[start..<rest.startIndex]
        guard let result = try JSONValue.parseUnique(Data(raw.utf8)).string else { throw Self.invalid }
        return result
      }
      if take("\\") {
        guard let next = rest.first, "\"\\btnfr".contains(next) else { throw Self.invalid }
      }
      rest.removeFirst()
    }
    throw Self.invalid
  }

  mutating func value(depth: Int) throws -> JSONValue {
    guard depth < 64 else { throw Self.invalid }
    space()
    if rest.first == "'" || rest.first == "\"" { return .string(try string()) }
    if take("[") {
      var values = [JSONValue]()
      arraySpace()
      while !take("]") {
        values.append(try value(depth: depth + 1))
        arraySpace()
        if take("]") { break }
        guard take(",") else { throw Self.invalid }
        arraySpace()
      }
      return .array(values)
    }
    if take("{") {
      var keys = Set<String>()
      space()
      if take("}") { return .null }
      repeat {
        let name = try key()
        guard keys.insert(name).inserted, take("=") else { throw Self.invalid }
        _ = try value(depth: depth + 1)
        space()
      } while take(",")
      guard take("}") else { throw Self.invalid }
      return .null
    }
    let token = rest.prefix { !" \t\n\r,]}#".contains($0) }
    rest = rest[token.endIndex...]
    if token == "true" || token == "false" { return .null }
    if token.wholeMatch(of: /[+-]?(?:0|[1-9](?:_?[0-9])*)(?:\.[0-9](?:_?[0-9])*)?(?:[eE][+-]?[0-9](?:_?[0-9])*)?/) != nil {
      let number = token.replacingOccurrences(of: "_", with: "")
      guard number.contains(where: { ".eE".contains($0) }) ? Double(number)?.isFinite == true : Int64(number) != nil else { throw Self.invalid }
      return .null
    }
    guard let date = token.wholeMatch(of: /([0-9]{4})-([0-9]{2})-([0-9]{2})(?:[Tt](?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:[Zz]|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])?)?/),
      let year = Int(date.1), let month = Int(date.2), let day = Int(date.3),
      DateComponents(year: year, month: month, day: day).isValidDate(in: Calendar(identifier: .gregorian))
    else { throw Self.invalid }
    return .null
  }
}
