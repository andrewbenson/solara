import SolaraModel
@testable import SolaraSync
import Testing

@Suite struct ReviewSealedReplaceTests {
  let records = ApplyRecords(known: { _ in true }, now: ledgerT, horizon: 0, joined: true)
  let key = LedgerTestHost.key(ledgerSite, "user7")
  let target = ledgerValue("user7", "peer")

  @Test func editDuringReplacementSurvives() async throws {
    let (host, adapter, _) = heldWorld(held: [])
    let gate = host.gate("saveSealed")
    let key = key, target = target
    let task = Task {
      try await adapter.applyKeys([(key, target.json)], [key], { _ in nil },
        ApplyRecords(known: { _ in true }, now: ledgerT, horizon: 0, joined: true))
    }
    await gate.waitReached()
    let edit = LocalLogin(value: ledgerValue("user7", "local"), modified: 700)
    host.state.withLock { $0.logins[key] = edit }
    gate.open()
    #expect(try await task.value == .written([]))
    #expect(host.state.withLock { $0.logins[key] } == edit)
    #expect(host.count("deletePassword") == 0)
    #expect(host.count("writeMark") == 0)
    #expect(host.count("sleep") == 0)
  }

  @Test func editAfterExtractionSurvivesApply() async throws {
    let (host, adapter, _) = heldWorld(held: [])
    let extraction = try await adapter.extract(ledgerContext(records: [key: target]))
    #expect(extraction?.reapply.contains(key) == true)
    let edit = LocalLogin(value: ledgerValue("user7", "local"), modified: 700)
    host.state.withLock { $0.logins[key] = edit }
    let result = try await adapter.applyKeys([(key, target.json)], [key], { _ in nil }, records)
    #expect(result == .written([]))
    #expect(host.state.withLock { $0.logins[key] } == edit)
    #expect(host.count("saveSealed") == 0)
  }

  @Test func cancellationBeforeChangeKeepsTheLogin() async throws {
    let (host, adapter, _) = heldWorld(held: [])
    let gate = host.gate("saveSealed")
    let key = key, target = target
    let task = Task {
      try await adapter.applyKeys([(key, target.json)], [key], { _ in nil },
        ApplyRecords(known: { _ in true }, now: ledgerT, horizon: 0, joined: true))
    }
    await gate.waitReached()
    task.cancel()
    gate.open()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(host.state.withLock { $0.logins[key]?.value } == ledgerValue("user7"))
    #expect(host.count("deletePassword") == 0)
    #expect(host.count("writeMark") == 0)
  }

  @Test(arguments: [true, false])
  func onlyFailedKeyRetries(throwing: Bool) async throws {
    let (host, adapter, _) = heldWorld(held: [])
    let added = LedgerTestHost.key(ledgerSite, "new")
    let other = LedgerTestHost.key(ledgerSite, "other")
    host.state.withLock {
      $0.throwReplacement = throwing
      $0.failReplacement = !throwing
    }
    let batch = [(added, ledgerValue("new").json), (key, target.json), (other, ledgerValue("other").json)]
    let first = try await adapter.applyKeys(batch, [added, key, other], { _ in nil }, records)
    #expect(first == .written([added, other]))
    #expect(host.count("saveSealed") == 3)
    #expect(host.count("sleep") == 0)
    #expect(adapter.memory.quietUntil == 0)
    #expect(host.count("writeMark") == 1)
    #expect(host.count("writeLedgerDocument") == 1)
    #expect(host.state.withLock { $0.logins[key]?.value } == ledgerValue("user7"))
    host.state.withLock {
      $0.throwReplacement = false
      $0.failReplacement = false
    }
    let retry = try await adapter.applyKeys([(key, target.json)], [key], { _ in nil }, records)
    #expect(retry == .written([key]))
    #expect(host.state.withLock { $0.logins[key]?.value } == target)
    #expect(host.count("deletePassword") == 0)
    #expect(host.count("writeMark") == 2)
  }

  @Test func uncertainWriteRereadsWithoutAcknowledgingIt() async throws {
    let (host, adapter, _) = heldWorld(held: [])
    let other = LedgerTestHost.key(ledgerSite, "other")
    host.state.withLock { $0.uncertainReplacement = true }
    let batch = [(key, target.json), (other, ledgerValue("other").json)]
    let result = try await adapter.applyKeys(batch, [key, other], { _ in nil }, records)
    #expect(result == .written([other]))
    #expect(host.count("readMarked") == 2)
    #expect(host.state.withLock { $0.logins[key]?.value } == target)
    #expect(host.count("sleep") == 0)
    let retry = try await adapter.applyKeys([(key, target.json)], [key], { _ in nil }, records)
    #expect(retry == .written([key]))
    #expect(host.count("saveSealed") == 2)
  }

  @Test func idleReadsDoNotWrite() async throws {
    let (host, adapter, values) = heldWorld(held: [])
    host.state.withLock { s in
      for (key, value) in values { s.logins[key] = LocalLogin(value: value, modified: 500) }
    }
    for _ in 0..<5 {
      let extraction = try #require(try await adapter.extract(ledgerContext(records: values)))
      #expect(extraction.values.isEmpty)
      #expect(extraction.remove.isEmpty)
    }
    #expect(await adapter.finishWrites())
    #expect(host.count("saveSealed") == 0)
    #expect(host.count("deletePassword") == 0)
    #expect(host.count("writeMark") == 0)
    #expect(host.count("writeLedgerDocument") == 0)
  }

  @Test(arguments: [true, false])
  func newerTargetDuringReadThrottleProtectsOnlyUnagreedEdits(edited: Bool) async throws {
    let (host, first, _) = heldWorld(held: [])
    _ = try await first.extract(ledgerContext(records: [key: target]))
    host.state.withLock { $0.failReplacement = edited }
    let initial = try await first.applyKeys([(key, target.json)], [key], { _ in nil }, records)
    #expect(initial == .written(edited ? [] : [key]))
    let edit = ledgerValue("user7", "local")
    host.state.withLock {
      $0.failReplacement = false
      if edited { $0.logins[key] = LocalLogin(value: edit, modified: 1200) }
    }
    let next = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { false }, ledgerScope: { "s" },
      now: { ledgerT + 15000 }, memory: first.memory)
    let newer = ledgerValue("user7", "newer")
    let scan = try await next.extract(ledgerContext(records: [key: newer]))
    #expect(scan == nil)
    let result = try await next.applyKeys([(key, newer.json)], [key], { _ in nil }, records)
    #expect(result == .written(edited ? [] : [key]))
    #expect(host.state.withLock { $0.logins[key]?.value } == (edited ? edit : newer))
    #expect(host.count("writeMark") == (edited ? 0 : 2))
  }

  @Test(arguments: [true, false])
  func siblingReadbackPublishesOnlyAnIndependentChange(peerAlreadyChanged: Bool) async throws {
    let host = LedgerTestHost()
    let adapter = LedgerPasswordsAdapter(host: host, profileId: "A", forced: { true }, ledgerScope: { "s" }, now: { 3000 })
    let origin = "https://www.site.example"
    let sibling = LedgerTestHost.key(origin, "user7")
    let old = LedgerValue(o: origin, u: "user7", s: "sealed-old-www")
    let new = LedgerValue(o: origin, u: "user7", s: "sealed-new-www")
    let state = ScopeState()
    state.joined = true
    let clock = Clock(device: "local", now: { 3000 })
    for (k, v) in [(key, ledgerValue("user7")), (sibling, old)] {
      state.records[k] = SyncRecord(h: formatHLC(500, 0, "peer"), v: v.json, o: Origin("peer", 1))
      state.base[k] = syncCanonical(v.json)
      host.state.withLock { $0.logins[k] = LocalLogin(value: v, modified: 500) }
    }
    let seed = try await publishAdapter(state, adapter, clock, "local", 3000)
    #expect(seed.isEmpty)
    state.records[key] = SyncRecord(h: formatHLC(1000, 0, "peer"), v: target.json, o: Origin("peer", 2))
    if peerAlreadyChanged {
      state.records[sibling] = SyncRecord(h: formatHLC(1000, 0, "peer"), v: new.json, o: Origin("peer", 2))
    }
    let applied = try await adapter.applyKeys([(key, target.json)], [key], { _ in nil }, records)
    #expect(applied == .written([key]))
    host.state.withLock { $0.logins[sibling] = LocalLogin(value: new, modified: 2000) }
    let published = try await publishAdapter(state, adapter, clock, "local", 3000)
    #expect(published.elements == (peerAlreadyChanged ? [] : [sibling]))
    #expect(state.outbox.map(\.k) == published.elements)
    #expect(state.records[sibling]?.v == new.json)
    #expect(await adapter.finishWrites())
  }
}
