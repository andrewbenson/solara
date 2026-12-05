import CryptoKit
import Foundation
import SolaraModel

public struct HistoryVisitPage: Codable, Sendable, Equatable {
  public var url: String
  public var title: String
  public var visitTimes: [Double]

  public init(url: String, title: String, visitTimes: [Double]) {
    self.url = url
    self.title = title
    self.visitTimes = visitTimes
  }
}

public struct HistoryImportRow: Codable, Sendable, Equatable {
  public var url: String
  public var title: String
  public var visits: Int
  public var lastVisit: Double

  public init(url: String, title: String, visits: Int, lastVisit: Double) {
    self.url = url
    self.title = title
    self.visits = visits
    self.lastVisit = lastVisit
  }
}

public struct BookmarkOperation: Codable, Sendable, Equatable {
  public var op: String
  public var id: String
  public var kind: String?
  public var title: String?
  public var url: String?
  public var addedAt: Double?
  public var syncKey: String?
  public var parent: String?
  public var index: Int?
  public var ifAbsent: Bool?

  enum CodingKeys: String, CodingKey {
    case op, id, parent, index, ifAbsent
    case kind = "k"
    case title = "t"
    case url = "u"
    case addedAt = "a"
    case syncKey = "key"
  }

  public init(op: String, id: String, kind: String? = nil, title: String? = nil, url: String? = nil, addedAt: Double? = nil, syncKey: String? = nil, parent: String? = nil, index: Int? = nil, ifAbsent: Bool? = nil) {
    self.op = op
    self.id = id
    self.kind = kind
    self.title = title
    self.url = url
    self.addedAt = addedAt
    self.syncKey = syncKey
    self.parent = parent
    self.index = index
    self.ifAbsent = ifAbsent
  }
}

public struct BookmarkApplyResult: Codable, Sendable, Equatable {
  public var applied: Int
  public var skipped: Int
  public var invalid: [String]

  public init(applied: Int, skipped: Int, invalid: [String]) {
    self.applied = applied
    self.skipped = skipped
    self.invalid = invalid
  }
}

@MainActor
public final class HistoryImportReceipts {
  public struct Receipt: Codable {
    public let count: Int
    public let completed: Bool
    public let newURLs: [String]
  }

  private struct Visit: Hashable {
    let url: JSKey
    let at: Double

    init(_ url: String, _ at: Double) {
      self.url = JSKey(url)
      self.at = at.rounded(.down)
    }
  }

  private var writing: Set<String> = []

  public init() {}

  public nonisolated static func identity(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  public func run(engine: String, rows: [HistoryImportRow], isCurrent: () -> Bool,
                  readReceipt: (String) throws -> Receipt?,
                  saveReceipt: (String, Receipt?, Receipt) throws -> Void,
                  query: ([HistoryImportRow], HistoryImportLookup.Phase) async throws -> [HistoryQueryRow],
                  write: ([HistoryImportRow]) async throws -> Void) async throws -> Int {
    let engineKey = Self.identity(Data(engine.utf8))
    guard writing.insert(engineKey).inserted else { throw LibraryCommandError.historyUnavailable }
    defer { writing.remove(engineKey) }

    let sorted = rows.sorted {
      ($0.url, $0.lastVisit, $0.visits, $0.title) < ($1.url, $1.lastVisit, $1.visits, $1.title)
    }
    var selected: Set<Visit> = []
    let unique = sorted.reversed().filter { selected.insert(Visit($0.url, $0.lastVisit)).inserted }
    let json = JSONEncoder()
    json.outputFormatting = [.sortedKeys]
    let request = engineKey + "-" + Self.identity(try json.encode(unique))
    try Self.check(isCurrent)
    let stored = try readReceipt(request)
    let before = try await query(unique, .beforeWrite)
    try Self.check(isCurrent)
    let existing = Set(before.map { Visit($0.url, $0.lastVisit) })
    let missing = unique.filter { !existing.contains(Visit($0.url, $0.lastVisit)) }

    var count = 0
    var previous = stored
    if !missing.isEmpty {
      let pending = Receipt(count: 0, completed: false, newURLs: [])
      try saveReceipt(request, stored, pending)
      previous = pending
      try Self.check(isCurrent)
      try await write(missing)
      let after = try await query(missing, .afterWrite)
      try Self.check(isCurrent)
      let requested = Set(missing.map { Visit($0.url, $0.lastVisit) })
      let writtenURLs = Set(after.compactMap { row in
        requested.contains(Visit(row.url, row.lastVisit)) ? JSKey(row.url) : nil
      })
      count = writtenURLs.subtracting(before.map { JSKey($0.url) }).count
    }

    if previous?.completed != true || previous?.count != count {
      try saveReceipt(request, previous, Receipt(count: count, completed: true, newURLs: []))
    }
    return count
  }

  private static func check(_ isCurrent: () -> Bool) throws {
    guard isCurrent() else { throw CancellationError() }
  }
}

@MainActor
public enum HistoryRemovalReceipt {
  public static func remove(isCurrent: () -> Bool, schedule: () async throws -> Void,
                            awaitBackend: () async throws -> Void) async throws {
    guard isCurrent() else { throw CancellationError() }
    try await schedule()
    try await awaitBackend()
    guard isCurrent() else { throw CancellationError() }
  }
}

public enum LegacyHistoryDeletion {
  public static func refuses(_ contents: String, engineProfile: String, engineForProfile: (String) -> String,
                             urls: Set<String>?, since: Double?) -> Bool {
    guard let document = try? JSONSerialization.jsonObject(with: Data(contents.utf8)) as? [String: Any] else { return true }
    guard let history = document["history"], !(history is NSNull) else { return false }
    guard let profiles = history as? [String: Any] else { return true }
    for (profile, rawRows) in profiles where engineForProfile(profile).utf16.elementsEqual(engineProfile.utf16) {
      guard let rows = rawRows as? [[String: Any]] else { return true }
      for row in rows {
        if let urls {
          guard let url = row["url"] as? String else { return true }
          if !urls.contains(url) { continue }
        }
        guard let since else { return true }
        let times = row["visitTimes"] as? [Double] ?? []
        if !times.isEmpty {
          if times.contains(where: { $0 >= since }) { return true }
        } else if let at = row["lastVisit"] as? Double {
          if at >= since { return true }
        } else {
          return true
        }
      }
    }
    return false
  }

  public static func replayKeys(_ contents: String, engineProfile: String, engineForProfile: (String) -> String?,
                                canonicalURL: (String) -> String?, urls: Set<String>?, since: Double?) throws -> Set<String> {
    guard let document = try JSONSerialization.jsonObject(with: Data(contents.utf8)) as? [String: Any] else {
      throw LibraryCommandError.historyUnavailable
    }
    guard let history = document["history"], !(history is NSNull) else { return [] }
    guard let profiles = history as? [String: Any] else { throw LibraryCommandError.historyUnavailable }
    var keys: Set<String> = []
    for (profile, rawRows) in profiles where engineForProfile(profile)?.utf16.elementsEqual(engineProfile.utf16) == true {
      guard let rows = rawRows as? [[String: Any]] else { throw LibraryCommandError.historyUnavailable }
      for row in rows {
        guard let url = row["url"] as? String, let canonical = canonicalURL(url),
          urls?.contains(canonical) != false else { continue }
        let times = (row["visitTimes"] as? [Double]).flatMap { $0.isEmpty ? nil : $0 }
          ?? (row["lastVisit"] as? Double).map { [$0] } ?? []
        for at in times where at.isFinite && since.map({ at >= $0 }) != false {
          keys.insert(replayKey(url: canonical, at: at))
        }
      }
    }
    return keys
  }

  public static func withoutDeletedVisits(_ pages: [HistoryVisitPage], excluding keys: Set<String>,
                                          canonicalURL: (String) -> String?) -> [HistoryVisitPage] {
    guard !keys.isEmpty else { return pages }
    return pages.compactMap { page in
      guard let canonical = canonicalURL(page.url) else { return nil }
      let times = page.visitTimes.filter { !keys.contains(replayKey(url: canonical, at: $0)) }
      return times.isEmpty ? nil : HistoryVisitPage(url: page.url, title: page.title, visitTimes: times)
    }
  }

  private static func replayKey(url: String, at: Double) -> String {
    let bytes = Data((String(at.rounded(.down)) + "\n" + url).utf8)
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }

}

public enum LibraryCommandError: Error {
  case privateProfile
  case historyUnavailable
}

public extension EngineClient {
  func deleteHistory(urls: [String], engineProfile: String) async throws { throw BookmarkReadUnavailable.unsupported }
  func importHistory(rows: [HistoryImportRow], engineProfile: String) async throws { throw BookmarkReadUnavailable.unsupported }
  func addHistoryVisits(pages: [HistoryVisitPage], toleranceMs: Double, engineProfile: String) async throws -> Int { throw BookmarkReadUnavailable.unsupported }
  func applyBookmarks(ops: [BookmarkOperation], engineProfile: String) async throws -> BookmarkApplyResult { throw BookmarkReadUnavailable.unsupported }
}

@MainActor
public extension LibraryCatalog {
  func deleteHistory(urls: [String], engineProfile: String) async throws {
    try checkWritable(engineProfile)
    guard !urls.isEmpty else { return }
    try await client.deleteHistory(urls: urls, engineProfile: engineProfile)
  }

  func importHistory(rows: [HistoryImportRow], engineProfile: String) async throws {
    try checkWritable(engineProfile)
    guard !rows.isEmpty else { return }
    try await client.importHistory(rows: rows, engineProfile: engineProfile)
  }

  func addHistoryVisits(pages: [HistoryVisitPage], toleranceMs: Double, engineProfile: String) async throws -> Int {
    try checkWritable(engineProfile)
    guard !pages.isEmpty else { return 0 }
    return try await client.addHistoryVisits(pages: pages, toleranceMs: toleranceMs, engineProfile: engineProfile)
  }

  func applyBookmarks(ops: [BookmarkOperation], engineProfile: String) async throws -> BookmarkApplyResult {
    try await bookmarkAdmission?()
    try checkWritable(engineProfile)
    throw BookmarkCoordinatorError.ownershipUnavailable
  }

  func storeFavicon(page: String, source: String, data: Data, engineProfile: String) async throws {
    try checkWritable(engineProfile)
    try await client.storeFavicon(page: page, source: source, data: data, engineProfile: engineProfile)
    favicons?.forgetMisses(engineProfile: engineProfile, pages: [page])
  }

  private func checkWritable(_ engineProfile: String) throws {
    if engineProfile.hasPrefix("incognito:") { throw LibraryCommandError.privateProfile }
  }
}
