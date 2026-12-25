import Foundation

struct TerminalNotes {
  let headline: String
  let highlights: [String]

  init?(_ description: String?) {
    guard let description, description.utf8.count <= 65536 else { return nil }
    let lines = description.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    guard let first = lines.first(where: { !$0.isEmpty }), first.hasSuffix("**"),
      let headline = Self.lead(first, limit: 160) else { return nil }
    self.headline = headline
    highlights = Array(lines.lazy.filter { $0.hasPrefix("- ") || $0.hasPrefix("* ") }
      .compactMap { Self.lead(String($0.dropFirst(2)), limit: 120) }.prefix(5))
  }

  private static func lead(_ text: String, limit: Int) -> String? {
    guard text.hasPrefix("**"), let end = text.dropFirst(2).range(of: "**") else { return nil }
    let source = text[text.index(text.startIndex, offsetBy: 2)..<end.lowerBound]
    guard !source.contains("<"), let parsed = try? AttributedString(markdown: String(source),
      options: .init(interpretedSyntax: .inlineOnly)) else { return nil }
    let plain = String(parsed.characters).components(separatedBy: .controlCharacters).joined()
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "[,;:]$", with: "", options: .regularExpression)
    return plain.isEmpty ? nil : String(plain.prefix(limit))
  }
}

struct TerminalProgress {
  private(set) var received: UInt64?
  var total: UInt64?
  private(set) var fraction: Double?

  var percent: Int? {
    if let fraction { return Int((fraction * 100).rounded()) }
    guard let received, let total, total > 0 else { return nil }
    return Int((Double(min(received, total)) / Double(total) * 100).rounded())
  }

  mutating func begin() {
    self = TerminalProgress(received: 0)
  }

  mutating func receive(_ count: UInt64) {
    let sum = (received ?? 0).addingReportingOverflow(count)
    received = min(total ?? .max, sum.overflow ? .max : sum.partialValue)
  }

  mutating func unpack(_ progress: Double) {
    if let total { received = total }
    if progress.isFinite { fraction = min(1, max(0, progress)) }
  }
}
