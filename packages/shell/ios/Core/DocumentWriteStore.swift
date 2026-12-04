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
    let key = url.lastPathComponent
    lock.lock()
    if closed {
      lock.unlock()
      done?(CocoaError(.fileWriteNoPermission))
      return
    }
    generation += 1
    let mine = generation
    let superseded = Self.requiresDurability(key) ? staged[key]?.waiters ?? [] : []
    let retained = Self.requiresDurability(key) ? [] : staged[key]?.waiters ?? []
    staged[key] = Staged(url: url, generation: mine, contents: contents, waiters: retained + (done.map { [$0] } ?? []))
    lock.unlock()
    for waiter in superseded { waiter(POSIXError(.ECANCELED)) }
    lane(key).async { self.land(key, mine, attempt: 0) }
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
      try DurableDocument.write(contents, to: url)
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
    lock.lock()
    closed = false
    lock.unlock()
  }

  @discardableResult
  func flush() -> Bool {
    queue.sync {
      lock.lock()
      let keys = staged.keys.filter { $0 != "history.json" }
      lock.unlock()
      for key in keys {
        lock.lock()
        let generation = staged[key]?.generation
        lock.unlock()
        if let generation { land(key, generation, attempt: 99) }
      }
    }
    lock.lock()
    defer { lock.unlock() }
    return staged.keys.allSatisfy { $0 == "history.json" }
  }
}
