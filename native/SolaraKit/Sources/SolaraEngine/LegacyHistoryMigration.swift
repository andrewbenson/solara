import Foundation
import SolaraModel

struct LegacyHistorySource {
  var document: JSONObject
  var history: JSONObject

  init(_ text: String) throws {
    guard let document = try JSONValue.parse(Data(text.utf8), strictSyntax: true, preserveOpaqueUTF16: true).object else {
      throw LibraryCommandError.historyUnavailable
    }
    self.document = document
    if let history = document["history"], !history.isNull {
      guard let rows = history.object else { throw LibraryCommandError.historyUnavailable }
      self.history = rows
    } else {
      self.history = [:]
    }
  }

  func text(keeping keep: (String) -> Bool) -> String {
    var document = document
    document["history"] = .object(history.filter { id, _ in keep(id) })
    return JSONValue.object(document).text()
  }

  static func page(_ row: JSONValue) -> HistoryVisitPage? {
    guard let url = row["url"]?.string else { return nil }
    let visits = row["visitTimes"]?.array ?? []
    let times = (visits.isEmpty ? [row["lastVisit"] ?? .null] : visits).compactMap(\.number).filter(\.isFinite)
    guard !times.isEmpty else { return nil }
    return HistoryVisitPage(url: url, title: row["title"]?.string ?? "", visitTimes: times)
  }
}

@MainActor
public final class LegacyHistoryMigration {
  public static let sourceName = "history.json"
  public static let tombstonesName = "profile-data-tombstones.json"
  public static let toleranceMs: Double = 60_000

  public struct Cleanup: Equatable {
    public let expected: Data
    public let replacement: String?
    fileprivate let bindings: JSMap<JSKey>
  }

  public struct Report {
    public var evaluated: Set<JSKey>
    public var ready: Set<JSKey> = []
    public var cleanup: Cleanup?
    public var retry = false
  }

  private enum ReadError: Error {
    case malformedDocument
  }

  private struct Retired: Decodable {
    var aliases: [String]
    var engines: [String]

    init(from decoder: Decoder) throws {
      if var legacy = try? decoder.unkeyedContainer() {
        aliases = []
        engines = []
        while !legacy.isAtEnd { engines.append(try legacy.decode(String.self)) }
      } else {
        let keyed = try decoder.container(keyedBy: Keys.self)
        aliases = try keyed.decodeIfPresent([String].self, forKey: .aliases) ?? []
        engines = try keyed.decodeIfPresent([String].self, forKey: .deleted) ?? []
      }
    }

    private enum Keys: String, CodingKey { case aliases, deleted }
  }

  private struct Completion: Equatable {
    let engine: JSKey
    let rows: JSONValue
  }

  public typealias Admission = @MainActor () throws -> Bool
  public typealias Add = @MainActor (String, [HistoryVisitPage], Admission) async throws -> Bool

  private let isCurrent: @MainActor () -> Bool
  private let safeMode: () -> Bool
  private let profiles: () -> JSMap<String>
  private let loaded: (String) -> Bool
  private let read: (String) throws -> String?
  private let replace: (Data, String?) throws -> Bool
  private let add: Add
  private var completed: [JSKey: Completion] = [:]
  private var confirmedReady = Set<JSKey>()

  public init(isCurrent: @escaping @MainActor () -> Bool, safeMode: @escaping () -> Bool,
              profiles: @escaping () -> JSMap<String>, loaded: @escaping (String) -> Bool,
              read: @escaping (String) throws -> String?, replace: @escaping (Data, String?) throws -> Bool,
              add: @escaping Add) {
    self.isCurrent = isCurrent
    self.safeMode = safeMode
    self.profiles = profiles
    self.loaded = loaded
    self.read = read
    self.replace = replace
    self.add = add
  }

  private var writable: Bool { isCurrent() && !safeMode() }

  private func decodeSource(_ text: String) throws -> LegacyHistorySource {
    guard let source = try? LegacyHistorySource(text) else { throw ReadError.malformedDocument }
    return source
  }

  private func retirement() throws -> (aliases: Set<JSKey>, engines: Set<JSKey>) {
    guard let text = try read(Self.tombstonesName) else { return ([], []) }
    guard let retired = try? JSONDecoder().decode(Retired.self, from: Data(text.utf8)) else {
      throw ReadError.malformedDocument
    }
    return (Set(retired.aliases.map(JSKey.init)), Set(retired.engines.map(JSKey.init)))
  }

  private func redacted(_ text: String, source: LegacyHistorySource) throws -> String {
    let retired = try retirement()
    let live = profiles()
    let removed = Set(source.history.keys.filter { id in
      retired.aliases.contains(JSKey(id)) || (live[id] == nil &&
        (retired.engines.contains(JSKey(id)) || (id == "default" && retired.engines.contains(JSKey("")))))
    }.map(JSKey.init))
    guard !removed.isEmpty else { return text }
    return source.text { !removed.contains(JSKey($0)) }
  }

  public func run(importLoaded: Bool, redactOnly: Bool = false) async -> Report {
    let engines = Set(profiles().values.filter(loaded).map(JSKey.init))
    var report = await evaluate(engines: engines, importLoaded: importLoaded, redactOnly: redactOnly)
    let loadedNow = Set(profiles().values.filter(loaded).map(JSKey.init))
    confirmedReady.formUnion(report.ready)
    confirmedReady.formIntersection(writable ? loadedNow : [])
    report.ready = confirmedReady
    return report
  }

  private func evaluate(engines: Set<JSKey>, importLoaded: Bool, redactOnly: Bool) async -> Report {
    var report = Report(evaluated: engines)
    guard writable else { return report }
    do {
      guard let original = try read(Self.sourceName) else {
        completed.removeAll()
        report.ready = engines
        return report
      }
      guard importLoaded || redactOnly else { return Report(evaluated: []) }
      let originalSource = try decodeSource(original)
      let text = try redacted(original, source: originalSource)
      let changed = !text.jsEquals(original)
      if changed {
        guard try replace(Data(original.utf8), text) else { throw LibraryCommandError.historyUnavailable }
      }
      guard importLoaded else { return Report(evaluated: []) }

      let source = changed ? try decodeSource(text) : originalSource
      let live = profiles()
      let expected = JSKey(text)
      for (id, rows) in source.history {
        guard let engine = live[id], let entries = rows.array, engines.contains(JSKey(engine)) else { continue }
        do {
          try await migrate(id: id, engine: engine, rows: rows, entries: entries, expected: expected)
        } catch ReadError.malformedDocument {
          throw ReadError.malformedDocument
        } catch {
          report.retry = writable
          NSLog("[history] a legacy history import will retry")
        }
      }
      guard writable, let latest = try read(Self.sourceName) else { return report }
      let latestSource = latest.jsEquals(text) ? source : try decodeSource(latest)
      let current = try redacted(latest, source: latestSource)
      if !current.jsEquals(latest) {
        guard try replace(Data(latest.utf8), current) else { throw LibraryCommandError.historyUnavailable }
      }
      guard current.jsEquals(try redacted(text, source: source)) else { return report }
      let remaining = current.jsEquals(latest) ? latestSource : try decodeSource(current)
      let retired = try retirement()
      let currentProfiles = profiles()
      let outstanding = remaining.history.compactMap { id, rows -> Completion? in
        guard let engine = currentProfiles[id], rows.array != nil, !retired.engines.contains(JSKey(engine)),
          !retired.aliases.contains(JSKey(id)) else { return nil }
        let receipt = Completion(engine: JSKey(engine), rows: rows)
        return completed[JSKey(id)] == receipt ? nil : receipt
      }
      report.ready = engines.subtracting(outstanding.map(\.engine))
      let removable = Set(remaining.history.compactMap { id, rows -> JSKey? in
        guard let engine = currentProfiles[id], completed[JSKey(id)] == Completion(engine: JSKey(engine), rows: rows) else { return nil }
        return JSKey(id)
      })
      if outstanding.isEmpty || !removable.isEmpty {
        let replacement = outstanding.isEmpty ? nil : remaining.text { !removable.contains(JSKey($0)) }
        report.cleanup = Cleanup(expected: Data(current.utf8), replacement: replacement, bindings: currentProfiles.mapValues(JSKey.init))
      }
    } catch ReadError.malformedDocument {
      report.retry = false
      NSLog("[history] keeping a malformed legacy history document")
    } catch {
      report.retry = writable
      NSLog("[history] legacy history migration will retry")
    }
    return report
  }

  private func migrate(id: String, engine: String, rows: JSONValue, entries: [JSONValue], expected: JSKey) async throws {
    let alias = JSKey(id)
    let receipt = Completion(engine: JSKey(engine), rows: rows)
    if completed[alias] == receipt { return }
    let admitted: Admission = {
      guard self.writable, self.loaded(engine), self.profiles()[id]?.jsEquals(engine) == true,
        try self.read(Self.sourceName).map(JSKey.init) == expected else { return false }
      let retired = try self.retirement()
      return !retired.aliases.contains(alias) && !retired.engines.contains(receipt.engine)
    }
    guard try admitted() else { return }
    if !completed.values.contains(receipt) {
      let pages = entries.compactMap(LegacyHistorySource.page)
      for start in stride(from: 0, to: pages.count, by: 500) {
        guard try await add(engine, Array(pages[start..<min(start + 500, pages.count)]), admitted) else { return }
        await Task.yield()
      }
    }
    if try admitted() { completed[alias] = receipt }
  }

  public func clean(_ ticket: Cleanup) throws -> Bool {
    guard writable, profiles().mapValues(JSKey.init) == ticket.bindings else { return false }
    guard try replace(ticket.expected, ticket.replacement) else { return false }
    completed.removeAll()
    return true
  }
}

@MainActor
public final class HistoryMutationAdmission {
  private var migratingEngines = Set<JSKey>()
  private var libraryWriters: [JSKey: Int] = [:]

  public init() {}

  public func withMutation<T>(engine: String, migrating: Bool = false, isCurrent: @MainActor () -> Bool,
                              _ work: @MainActor () async throws -> T) async throws -> T {
    let key = JSKey(engine)
    if !migrating { libraryWriters[key, default: 0] += 1 }
    defer {
      if !migrating { libraryWriters[key] = libraryWriters[key].flatMap { $0 > 1 ? $0 - 1 : nil } }
    }
    let deadline = ContinuousClock.now + .seconds(8)
    while migratingEngines.contains(key) || (migrating && libraryWriters[key] != nil) {
      guard isCurrent(), ContinuousClock.now < deadline else { throw CancellationError() }
      try await Task.sleep(for: .milliseconds(30))
    }
    guard isCurrent() else { throw CancellationError() }
    if migrating { migratingEngines.insert(key) }
    defer { if migrating { migratingEngines.remove(key) } }
    return try await work()
  }
}
