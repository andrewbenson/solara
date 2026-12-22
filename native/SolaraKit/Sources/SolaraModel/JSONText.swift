import Foundation

public struct JSONParseError: Error, CustomStringConvertible {
  public let offset: Int
  public let reason: String
  public var description: String { "JSON parse error at \(offset): \(reason)" }
}

public extension JSONValue {
  static func parse(_ text: String) throws -> JSONValue {
    var text = text
    return try text.withUTF8 { try parse(bytes: $0) }
  }

  static func parse(_ data: Data) throws -> JSONValue {
    try parse(data, strictSyntax: false)
  }

  static func parse(_ data: Data, strictSyntax: Bool, preserveOpaqueUTF16: Bool = false) throws -> JSONValue {
    try data.withUnsafeBytes { raw in
      let bytes = UnsafeBufferPointer(start: raw.baseAddress?.assumingMemoryBound(to: UInt8.self), count: raw.count)
      return try parse(bytes: bytes, strictSyntax: strictSyntax, preserveOpaqueUTF16: preserveOpaqueUTF16)
    }
  }

  package static func parseUnique(_ data: Data) throws -> JSONValue {
    try data.withUnsafeBytes { raw in
      var parser = JSONParser(bytes: raw.bindMemory(to: UInt8.self), strictSyntax: true)
      parser.uniqueMembers = true
      let value = try parser.value()
      parser.skipSpace()
      guard parser.at == raw.count else { throw parser.error("trailing characters") }
      return value
    }
  }

  static func parse(bytes: UnsafeBufferPointer<UInt8>) throws -> JSONValue {
    try parse(bytes: bytes, strictSyntax: false)
  }

  private static func parse(bytes: UnsafeBufferPointer<UInt8>, strictSyntax: Bool, preserveOpaqueUTF16: Bool = false) throws -> JSONValue {
    var parser = JSONParser(bytes: bytes, strictSyntax: strictSyntax, preserveOpaqueUTF16: preserveOpaqueUTF16)
    parser.skipSpace()
    let value = try parser.value()
    parser.skipSpace()
    if parser.at < bytes.count { throw parser.error("trailing characters") }
    return value
  }

  func text(sortedKeys: Bool = false) -> String {
    var out = ""
    out.reserveCapacity(256)
    JSONWriter.write(self, sortedKeys: sortedKeys, into: &out)
    return out
  }

  static func parseBookmark(_ text: String) throws -> JSONValue {
    try parseBookmark(Data(text.utf8))
  }

  static func parseBookmark(_ text: String, strictSyntax: Bool) throws -> JSONValue {
    try parseBookmark(Data(text.utf8), strictSyntax: strictSyntax)
  }

  static func parseBookmark(_ data: Data) throws -> JSONValue {
    try parseBookmark(data, strictSyntax: false)
  }

  static func parseBookmark(_ data: Data, strictSyntax: Bool) throws -> JSONValue {
    try data.withUnsafeBytes { raw in
      let bytes = UnsafeBufferPointer(start: raw.baseAddress?.assumingMemoryBound(to: UInt8.self), count: raw.count)
      var parser = JSONParser(bytes: bytes, bookmarkStrings: true, strictSyntax: strictSyntax)
      parser.skipSpace()
      let value = try parser.value()
      parser.skipSpace()
      if parser.at < bytes.count { throw parser.error("trailing characters") }
      return value
    }
  }

  func bookmarkText(sortedKeys: Bool = false) -> String {
    var out = ""
    out.reserveCapacity(256)
    JSONWriter.write(self, sortedKeys: sortedKeys, bookmarkStrings: true, into: &out)
    return out
  }

  var isValidBookmarkJSON: Bool {
    var pending: [(value: JSONValue, depth: Int)] = [(self, 0)]
    while let (value, depth) = pending.popLast() {
      guard depth < 512 else { return false }
      switch value {
      case .null, .bool: break
      case .opaqueUTF16: return false
      case .number(let number):
        guard number.isFinite else { return false }
      case .string(let text):
        guard BookmarkString.roundTrips(text) else { return false }
      case .array(let values):
        for child in values { pending.append((child, depth + 1)) }
      case .object(let values):
        for (key, child) in values {
          guard BookmarkString.roundTrips(key) else { return false }
          pending.append((child, depth + 1))
        }
      }
    }
    return true
  }

  var canonical: String { text(sortedKeys: true) }
}

public func jsKeyPrecedes(_ a: String, _ b: String) -> Bool {
  a.utf16.lexicographicallyPrecedes(b.utf16)
}

public func jsNumberText(_ value: Double) -> String {
  JSONWriter.number(value)
}

enum JSONWriter {
  static func write(_ value: JSONValue, sortedKeys: Bool, bookmarkStrings: Bool = false, into out: inout String) {
    switch value {
    case .null: out += "null"
    case .bool(let b): out += b ? "true" : "false"
    case .number(let n): out += number(n)
    case .string(let s):
      if bookmarkStrings { BookmarkString.write(s, into: &out) } else { string(s, into: &out) }
    case .opaqueUTF16(let units):
      BookmarkString.write(BookmarkString.encode(units: units), into: &out)
    case .array(let items):
      out += "["
      var first = true
      for item in items {
        if !first { out += "," }
        first = false
        write(item, sortedKeys: sortedKeys, bookmarkStrings: bookmarkStrings, into: &out)
      }
      out += "]"
    case .object(let object):
      out += "{"
      var first = true
      let keys = object.keys
      let orderedKeys: [String]
      if !sortedKeys {
        orderedKeys = keys
      } else if keys.allSatisfy(isASCII) {
        orderedKeys = keys.sorted()
      } else {
        orderedKeys = keys.sorted(by: bookmarkStrings ? BookmarkString.precedes : jsKeyPrecedes)
      }
      for key in orderedKeys {
        if !first { out += "," }
        first = false
        if bookmarkStrings { BookmarkString.write(key, into: &out) } else { string(key, into: &out) }
        out += ":"
        write(object[key]!, sortedKeys: sortedKeys, bookmarkStrings: bookmarkStrings, into: &out)
      }
      out += "}"
    }
  }

  private static func isASCII(_ key: String) -> Bool { key.utf8.count == key.utf16.count }

  private static let escapedBytes: String =
    "\"\\\u{01}\u{02}\u{03}\u{04}\u{05}\u{06}\u{07}\u{08}\u{09}\u{0a}\u{0b}\u{0c}\u{0d}\u{0e}\u{0f}" +
    "\u{10}\u{11}\u{12}\u{13}\u{14}\u{15}\u{16}\u{17}\u{18}\u{19}\u{1a}\u{1b}\u{1c}\u{1d}\u{1e}\u{1f}"

  static func string(_ s: String, into out: inout String) {
    out += "\""
    let bytes = s.utf8
    let escapeStart = s.withCString { bytes in escapedBytes.withCString { strcspn(bytes, $0) } }
    if escapeStart == bytes.count {
      out += s
      out += "\""
      return
    }
    var plainStart = bytes.startIndex
    var index = bytes.index(plainStart, offsetBy: escapeStart)
    while index < bytes.endIndex {
      let byte = bytes[index]
      let escape: String?
      switch byte {
      case 0x22: escape = "\\\""
      case 0x5C: escape = "\\\\"
      case 0x08: escape = "\\b"
      case 0x0C: escape = "\\f"
      case 0x0A: escape = "\\n"
      case 0x0D: escape = "\\r"
      case 0x09: escape = "\\t"
      case 0..<0x20:
        let hex = String(byte, radix: 16)
        escape = "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
      default: escape = nil
      }
      let next = bytes.index(after: index)
      if let escape {
        out += s[plainStart..<index]
        out += escape
        plainStart = next
      }
      index = next
    }
    out += s[plainStart..<bytes.endIndex]
    out += "\""
  }

  static func number(_ value: Double) -> String {
    guard value.isFinite else { return "null" }
    if value == 0 { return "0" }
    if value.rounded() == value, abs(value) < 1e15 { return String(Int64(value)) }
    let negative = value < 0
    let description = abs(value).description
    var digits: [UInt8] = []
    var pointPosition: Int? = nil
    var exponent = 0
    var sawExponent = false
    var exponentText = ""
    for byte in description.utf8 {
      if sawExponent {
        exponentText.unicodeScalars.append(UnicodeScalar(byte))
      } else if byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E") {
        sawExponent = true
      } else if byte == UInt8(ascii: ".") {
        pointPosition = digits.count
      } else {
        digits.append(byte)
      }
    }
    if sawExponent { exponent = Int(exponentText) ?? 0 }
    var n = (pointPosition ?? digits.count) + exponent
    while let first = digits.first, first == UInt8(ascii: "0"), digits.count > 1 {
      digits.removeFirst()
      n -= 1
    }
    while let last = digits.last, last == UInt8(ascii: "0"), digits.count > 1 {
      digits.removeLast()
    }
    let k = digits.count
    let s = String(decoding: digits, as: UTF8.self)
    var out = negative ? "-" : ""
    if k <= n && n <= 21 {
      out += s + String(repeating: "0", count: n - k)
    } else if 0 < n && n <= 21 {
      out += String(s.prefix(n)) + "." + String(s.dropFirst(n))
    } else if -6 < n && n <= 0 {
      out += "0." + String(repeating: "0", count: -n) + s
    } else {
      let e = n - 1
      let sign = e < 0 ? "-" : "+"
      if k == 1 {
        out += s + "e" + sign + String(abs(e))
      } else {
        out += String(s.prefix(1)) + "." + String(s.dropFirst(1)) + "e" + sign + String(abs(e))
      }
    }
    return out
  }
}

struct JSONParser {
  let bytes: UnsafeBufferPointer<UInt8>
  var at = 0
  var uniqueMembers = false
  let bookmarkStrings: Bool
  let strictSyntax: Bool
  let preserveOpaqueUTF16: Bool

  private enum Container {
    case object(JSONObject, key: String)
    case array([JSONValue])
  }

  init(bytes: UnsafeBufferPointer<UInt8>, bookmarkStrings: Bool = false, strictSyntax: Bool = false, preserveOpaqueUTF16: Bool = false) {
    self.bytes = bytes
    self.bookmarkStrings = bookmarkStrings
    self.strictSyntax = strictSyntax
    self.preserveOpaqueUTF16 = preserveOpaqueUTF16
  }

  func error(_ reason: String) -> JSONParseError {
    JSONParseError(offset: at, reason: reason)
  }

  mutating func skipSpace() {
    while at < bytes.count {
      switch bytes[at] {
      case 0x20, 0x09, 0x0A, 0x0D: at += 1
      default: return
      }
    }
  }

  mutating func value() throws -> JSONValue {
    var containers: [Container] = []
    while true {
      guard (strictSyntax && bookmarkStrings) || containers.count < 512 else { throw error("too deep") }
      skipSpace()
      guard at < bytes.count else { throw error("unexpected end") }
      var item: JSONValue
      switch bytes[at] {
      case UInt8(ascii: "{"):
        at += 1
        skipSpace()
        if !take(UInt8(ascii: "}")) {
          containers.append(.object(JSONObject(), key: try propertyName()))
          continue
        }
        item = .object(JSONObject())
      case UInt8(ascii: "["):
        at += 1
        skipSpace()
        if !take(UInt8(ascii: "]")) {
          containers.append(.array([]))
          continue
        }
        item = .array([])
      case UInt8(ascii: "\""):
        item = try string()
      case UInt8(ascii: "t"):
        try literal("true")
        item = .bool(true)
      case UInt8(ascii: "f"):
        try literal("false")
        item = .bool(false)
      case UInt8(ascii: "n"):
        try literal("null")
        item = .null
      default:
        item = .number(try number())
      }

      while let container = containers.popLast() {
        skipSpace()
        switch consume container {
        case .object(var object, let key):
          if uniqueMembers && object[key] != nil { throw error("duplicate member") }
          object[key] = item
          if take(UInt8(ascii: ",")) {
            containers.append(.object(object, key: try propertyName()))
            break
          }
          guard take(UInt8(ascii: "}")) else { throw error("expected , or }") }
          item = .object(object)
          continue
        case .array(var array):
          array.append(item)
          if take(UInt8(ascii: ",")) {
            containers.append(.array(array))
            break
          }
          guard take(UInt8(ascii: "]")) else { throw error("expected , or ]") }
          item = .array(array)
          continue
        }
        break
      }
      if containers.isEmpty { return item }
    }
  }

  private mutating func propertyName() throws -> String {
    skipSpace()
    guard at < bytes.count, bytes[at] == UInt8(ascii: "\"") else { throw error("expected key") }
    guard let key = try string().string else { throw error("unpaired UTF-16 surrogate in object key") }
    skipSpace()
    guard take(UInt8(ascii: ":")) else { throw error("expected colon") }
    return key
  }

  private mutating func take(_ byte: UInt8) -> Bool {
    guard at < bytes.count, bytes[at] == byte else { return false }
    at += 1
    return true
  }

  mutating func literal(_ word: StaticString) throws {
    let count = word.utf8CodeUnitCount
    guard at + count <= bytes.count else { throw error("unexpected end") }
    for i in 0..<count where bytes[at + i] != word.utf8Start[i] { throw error("bad literal") }
    at += count
  }

  mutating func number() throws -> Double {
    let start = at
    if strictSyntax {
      _ = take(UInt8(ascii: "-"))
      if !take(UInt8(ascii: "0")) { try digits() }
      if take(UInt8(ascii: ".")) { try digits() }
      if take(UInt8(ascii: "e")) || take(UInt8(ascii: "E")) {
        if !take(UInt8(ascii: "+")) { _ = take(UInt8(ascii: "-")) }
        try digits()
      }
      return try number(startingAt: start)
    }
    if at < bytes.count, bytes[at] == UInt8(ascii: "-") { at += 1 }
    var sawDigit = false
    while at < bytes.count {
      let b = bytes[at]
      if b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") {
        sawDigit = true
        at += 1
      } else if b == UInt8(ascii: ".") || b == UInt8(ascii: "e") || b == UInt8(ascii: "E") || b == UInt8(ascii: "+") || b == UInt8(ascii: "-") {
        at += 1
      } else {
        break
      }
    }
    guard sawDigit else { throw error("bad number") }
    return try number(startingAt: start)
  }

  private mutating func digits() throws {
    let start = at
    while at < bytes.count, (48...57).contains(bytes[at]) { at += 1 }
    guard at > start else { throw error("bad number") }
  }

  private func number(startingAt start: Int) throws -> Double {
    let text = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<at]), as: UTF8.self)
    guard let value = Double(text), !uniqueMembers || value.isFinite else { throw error("bad number") }
    return value
  }

  mutating func hex4() throws -> UInt32 {
    guard at + 4 <= bytes.count else { throw error("bad escape") }
    var value: UInt32 = 0
    for _ in 0..<4 {
      let b = bytes[at]
      let digit: UInt32
      switch b {
      case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(b - UInt8(ascii: "0"))
      case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(b - UInt8(ascii: "a") + 10)
      case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(b - UInt8(ascii: "A") + 10)
      default: throw error("bad escape")
      }
      value = value * 16 + digit
      at += 1
    }
    return value
  }

  private func decodedString(_ range: Range<Int>) throws -> String {
    let raw = UnsafeBufferPointer(rebasing: bytes[range])
    if !strictSyntax { return String(decoding: raw, as: UTF8.self) }
    guard let decoded = String(validating: raw, as: UTF8.self) else { throw error("invalid UTF-8") }
    return decoded
  }

  mutating func escapedWireString(start: Int) throws -> JSONValue {
    var units: [UInt16] = []
    var start = start
    while at < bytes.count {
      let byte = bytes[at]
      if strictSyntax && byte < 0x20 { throw error("unescaped control character") }
      if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") {
        units.append(contentsOf: try decodedString(start..<at).utf16)
        at += 1
        if byte == UInt8(ascii: "\"") {
          if bookmarkStrings { return .string(BookmarkString.encode(units: units)) }
          let native = String(decoding: units, as: UTF16.self)
          if native.utf16.elementsEqual(units) { return .string(native) }
          if preserveOpaqueUTF16 { return .opaqueUTF16(units) }
          throw error("unpaired UTF-16 surrogate")
        }
        guard at < bytes.count else { throw error("bad escape") }
        let escaped = bytes[at]
        at += 1
        switch escaped {
        case UInt8(ascii: "\""): units.append(0x22)
        case UInt8(ascii: "\\"): units.append(0x5C)
        case UInt8(ascii: "/"): units.append(0x2F)
        case UInt8(ascii: "b"): units.append(0x08)
        case UInt8(ascii: "f"): units.append(0x0C)
        case UInt8(ascii: "n"): units.append(0x0A)
        case UInt8(ascii: "r"): units.append(0x0D)
        case UInt8(ascii: "t"): units.append(0x09)
        case UInt8(ascii: "u"): units.append(UInt16(try hex4()))
        default: throw error("bad escape")
        }
        start = at
      } else {
        at += 1
      }
    }
    throw error("unterminated string")
  }

  mutating func string() throws -> JSONValue {
    at += 1
    let start = at
    while at < bytes.count {
      let b = bytes[at]
      if strictSyntax && b < 0x20 { throw error("unescaped control character") }
      if b == UInt8(ascii: "\"") {
        let s = try decodedString(start..<at)
        at += 1
        return .string(bookmarkStrings ? BookmarkString.encode(s) : s)
      }
      if b == UInt8(ascii: "\\") { break }
      at += 1
    }
    if bookmarkStrings || strictSyntax || preserveOpaqueUTF16 { return try escapedWireString(start: start) }
    var scalars = String.UnicodeScalarView()
    scalars.append(contentsOf: try decodedString(start..<at).unicodeScalars)
    var segmentStart = at
    while at < bytes.count {
      let b = bytes[at]
      if strictSyntax && b < 0x20 { throw error("unescaped control character") }
      if b == UInt8(ascii: "\"") {
        scalars.append(contentsOf: try decodedString(segmentStart..<at).unicodeScalars)
        at += 1
        return .string(String(scalars))
      }
      if b == UInt8(ascii: "\\") {
        scalars.append(contentsOf: try decodedString(segmentStart..<at).unicodeScalars)
        at += 1
        guard at < bytes.count else { throw error("bad escape") }
        let e = bytes[at]
        at += 1
        switch e {
        case UInt8(ascii: "\""): scalars.append("\"")
        case UInt8(ascii: "\\"): scalars.append("\\")
        case UInt8(ascii: "/"): scalars.append("/")
        case UInt8(ascii: "b"): scalars.append("\u{08}")
        case UInt8(ascii: "f"): scalars.append("\u{0C}")
        case UInt8(ascii: "n"): scalars.append("\n")
        case UInt8(ascii: "r"): scalars.append("\r")
        case UInt8(ascii: "t"): scalars.append("\t")
        case UInt8(ascii: "u"):
          let unit = try hex4()
          if unit >= 0xD800 && unit < 0xDC00, at + 6 <= bytes.count, bytes[at] == UInt8(ascii: "\\"), bytes[at + 1] == UInt8(ascii: "u") {
            let save = at
            at += 2
            let low = try hex4()
            if low >= 0xDC00 && low < 0xE000 {
              scalars.append(UnicodeScalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00))!)
            } else {
              at = save
              scalars.append("\u{FFFD}")
            }
          } else if let scalar = UnicodeScalar(unit) {
            scalars.append(scalar)
          } else {
            scalars.append("\u{FFFD}")
          }
        default: throw error("bad escape")
        }
        segmentStart = at
        continue
      }
      at += 1
    }
    throw error("unterminated string")
  }
}
