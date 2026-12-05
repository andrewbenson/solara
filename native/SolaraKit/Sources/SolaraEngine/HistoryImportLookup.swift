import Foundation
import SolaraModel

@MainActor
public enum HistoryImportLookup {
  public enum Phase: Sendable {
    case beforeWrite
    case afterWrite
  }

  public static func rows(_ rows: [HistoryImportRow], phase: Phase,
                          page: @MainActor (_ cursor: String?, _ after: String?) async throws -> HistoryQueryPage) async throws -> [HistoryQueryRow] {
    let times = rows.map(\.lastVisit)
    guard let earliest = times.min(), let latest = times.max() else { return [] }
    let start = try chromiumTime(earliest)
    let end = try chromiumTime(latest) + 1000
    var missing: [JSKey: Set<Double>] = [:]
    for row in rows { missing[JSKey(row.url), default: []].insert(row.lastVisit) }
    var missingCount = missing.values.reduce(0) { $0 + $1.count }
    var newest: [JSKey: HistoryQueryRow] = [:]
    var found: [HistoryQueryRow] = []

    func record(_ row: HistoryQueryRow) {
      let key = JSKey(row.url)
      guard missing[key] != nil else { return }
      if newest[key] == nil { newest[key] = row }
      guard let times = missing[key], times.contains(row.lastVisit) else { return }
      found.append(row)
      if case .afterWrite = phase {
        missing[key] = []
        missingCount -= times.count
      } else {
        missing[key]?.remove(row.lastVisit)
        missingCount -= 1
      }
    }

    @MainActor
    func scan(cursor initial: String?, after: String?, needed: () -> Bool, receive: (HistoryQueryRow) -> Void) async throws {
      var cursor = initial
      while needed() {
        try Task.checkCancellation()
        let result = try await page(cursor, after)
        for row in result.rows { receive(row) }
        guard let next = result.next else { return }
        guard next != cursor else { throw HistoryQueryFailure.invalidPage }
        cursor = next
      }
    }

    try await scan(cursor: "\(end):1", after: "\(start - 1):\(Int64.max)", needed: { missingCount > 0 }, receive: record)

    var ambiguous: [Double: Set<JSKey>] = [:]
    for (url, times) in missing {
      guard let latest = newest[url]?.lastVisit else { continue }
      for time in times where time < latest { ambiguous[time, default: []].insert(url) }
    }
    for (time, urls) in ambiguous {
      let at = try chromiumTime(time)
      var unresolved = Set(urls.filter { missing[$0]?.contains(time) == true })
      try await scan(cursor: "\(at + 1000):1", after: "\(at - 1):\(Int64.max)", needed: { !unresolved.isEmpty }) { row in
        if unresolved.remove(JSKey(row.url)) != nil { record(row) }
      }
    }

    if case .beforeWrite = phase {
      let matched = Set(found.map { JSKey($0.url) })
      found += newest.compactMap { matched.contains($0.key) ? nil : $0.value }
      var unseen = Set(missing.keys).subtracting(newest.keys)
      func recordExisting(_ row: HistoryQueryRow) {
        if unseen.remove(JSKey(row.url)) != nil { found.append(row) }
      }
      try await scan(cursor: nil, after: "\(end - 1):\(Int64.max)", needed: { !unseen.isEmpty }, receive: recordExisting)
      try await scan(cursor: "\(start):1", after: nil, needed: { !unseen.isEmpty }, receive: recordExisting)
    }
    return found
  }

  private static func chromiumTime(_ milliseconds: Double) throws -> Int64 {
    let unixEpoch: Int64 = 11_644_473_600_000_000
    guard let offset = Int64(exactly: milliseconds * 1000), offset >= 0,
      offset <= Int64.max - unixEpoch - 1000 else { throw HistoryQueryFailure.invalidPage }
    return unixEpoch + offset
  }
}
