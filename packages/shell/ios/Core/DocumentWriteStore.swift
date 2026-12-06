import Foundation

final class DocumentWriteStore: @unchecked Sendable {
  typealias Done = (Error?) -> Void
  private struct Staged {
    let url: URL
    let generation: UInt64
    let contents: String
    var waiters: [Done]
  }

  private struct Removal: @unchecked Sendable {
    let url: URL
    let waiters: [Done]
  }

  private let queue = DispatchQueue(label: "solara.documents", qos: .utility)
  private let historyQueue = DispatchQueue(label: "solara.documents.history", qos: .utility)
  private let lock = NSLock()
  private let writer: @Sendable (String, URL) throws -> Void
  private var staged: [String: Staged] = [:]
  private var removing: [String: Int] = [:]
  private var generation: UInt64 = 0
  private var closed = false

  init(writer: @escaping @Sendable (String, URL) throws -> Void = { contents, url in
    if url.lastPathComponent == "history.json" || DocumentWriteStore.requiresDurability(url.lastPathComponent) {
      try DurableDocument.write(contents, to: url)
    } else {
      try contents.write(to: url, atomically: true, encoding: .utf8)
    }
  }) {
    self.writer = writer
  }

  static func requiresDurability(_ name: String) -> Bool {
    name == "sync.json" || name.hasPrefix("sync-bootstrap-") || name.hasPrefix("sync-pairing-")
  }

  func pendingContents(for url: URL) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return staged[url.lastPathComponent]?.contents
  }

  func pendingNames() -> DocumentListing.Pending {
    lock.lock()
    defer { lock.unlock() }
    return DocumentListing.Pending(staged: Set(staged.keys), removing: Set(removing.keys))
  }

  func write(_ url: URL, contents: String, done: Done? = nil) {
    _ = try? stage(url, contents: contents, done: done)
  }

  func writeIfCurrent(_ url: URL, expected: String?, contents: String, done: Done? = nil) throws -> Bool {
    try lane(url.lastPathComponent).sync {
      try stage(url, contents: contents, done: done, expected: .some(expected))
    }
  }

  private func stage(_ url: URL, contents: String, done: Done? = nil, expected: String?? = nil) throws -> Bool {
    let key = url.lastPathComponent
    let next: (generation: UInt64, superseded: [Done])? = try lock.withLock {
      guard !closed else { return nil }
      if let expected {
        guard removing[key] == nil else { return nil }
        let current: String?
        if let pending = staged[key] { current = pending.contents }
        else {
          do { current = try String(contentsOf: url, encoding: .utf8) }
          catch let error as CocoaError where error.code == .fileReadNoSuchFile { current = nil }
        }
        guard current.map({ Data($0.utf8) }) == expected.map({ Data($0.utf8) }) else { return nil }
      }
      generation += 1
      let previous = staged[key]?.waiters ?? []
      let durable = Self.requiresDurability(key)
      staged[key] = Staged(url: url, generation: generation, contents: contents,
        waiters: (durable ? [] : previous) + (done.map { [$0] } ?? []))
      return (generation, durable ? previous : [])
    }
    guard let next else {
      if expected == nil { done?(CocoaError(.fileWriteNoPermission)) }
      return false
    }
    for waiter in next.superseded { waiter(POSIXError(.ECANCELED)) }
    let mine = next.generation
    lane(key).async { self.land(key, mine, attempt: 0) }
    return true
  }

  func remove(_ url: URL) {
    lock.lock()
    if closed { return lock.unlock() }
    generation += 1
    let key = url.lastPathComponent
    let removal = Removal(url: url, waiters: staged.removeValue(forKey: key)?.waiters ?? [])
    removing[key, default: 0] += 1
    lock.unlock()
    lane(key).async {
      try? FileManager.default.removeItem(at: removal.url)
      self.lock.lock()
      self.removing[key] = self.removing[key].flatMap { $0 > 1 ? $0 - 1 : nil }
      self.lock.unlock()
      for waiter in removal.waiters { waiter(nil) }
    }
  }

  func compareAndWrite(_ url: URL, expected: Data?, contents: String, admitted: () -> Bool) throws -> Bool {
    try compareAndReplace(url, expected: expected, contents: contents, admitted: admitted)
  }

  func compareAndReplace(_ url: URL, expected: Data?, contents: String?, admitted: () -> Bool) throws -> Bool {
    let key = url.lastPathComponent
    return try lane(key).sync {
      lock.lock()
      let available = !closed && staged[key] == nil && removing[key] == nil
      lock.unlock()
      guard available, admitted() else { return false }
      let current: Data?
      do { current = try Data(contentsOf: url) }
      catch let error as CocoaError where error.code == .fileReadNoSuchFile { current = nil }
      guard current == expected, admitted() else { return false }
      if let contents { try DurableDocument.write(contents, to: url) }
      else { try FileManager.default.removeItem(at: url) }
      return true
    }
  }

  private func lane(_ key: String) -> DispatchQueue {
    key == "history.json" ? historyQueue : queue
  }

  private func land(_ key: String, _ generation: UInt64, attempt: Int) {
    lock.lock()
    guard let save = staged[key], save.generation == generation else { return lock.unlock() }
    lock.unlock()
    var failure: Error?
    do {
      try writer(save.contents, save.url)
    } catch {
      failure = error
    }
    lock.lock()
    var waiters: [Done] = []
    if staged[key]?.generation == generation {
      waiters = staged[key]!.waiters
      if failure == nil { staged[key] = nil } else { staged[key]!.waiters = [] }
    }
    lock.unlock()
    for waiter in waiters { waiter(failure) }
    guard let failure else { return }
    if Self.requiresDurability(key) { NSLog("Saving pairing document failed") }
    else { NSLog("Saving \(key) failed (try \(attempt + 1)): \(failure.localizedDescription)") }
    let delay = min(60.0, 2.0 * pow(2.0, Double(min(attempt, 5))))
    lane(key).asyncAfter(deadline: .now() + delay) { self.land(key, generation, attempt: attempt + 1) }
  }

  func close() {
    lock.lock()
    closed = true
    lock.unlock()
  }

  func reopen() {
    lock.withLock { closed = false }
  }

  private func flushStaged(history: Bool) {
    let generations = lock.withLock {
      staged.filter { ($0.key == "history.json") == history }.mapValues(\.generation)
    }
    for (key, generation) in generations {
      land(key, generation, attempt: 99)
    }
  }

  @discardableResult
  func flush(includingHistory: Bool = false) -> Bool {
    queue.sync { flushStaged(history: false) }
    if includingHistory { historyQueue.sync { flushStaged(history: true) } }
    return lock.withLock { staged.keys.allSatisfy { !includingHistory && $0 == "history.json" } }
  }
}
