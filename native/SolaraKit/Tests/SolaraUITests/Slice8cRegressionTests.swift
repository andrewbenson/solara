import Foundation
import SolaraModel
import Testing
@testable import SolaraUI

@MainActor
@Suite struct Slice8cRegressionTests {
  @Test(arguments: [PageHost.reactNative, .pooled])
  func delayedPresentationCannotCrossACommittedDocument(host: PageHost) throws {
    let fixture = try IssuerFixture(host: host, fromNewTab: true)
    let issuer = fixture.issuer
    let binding = fixture.binding
    let a = "https://page.example/"
    let b = "https://current.example/"
    var flags: JSONObject = ["url": .string(b), "title": "Fixture", "isLoading": false, "canGoBack": false, "canGoForward": true]
    _ = issuer.reserveEvent(binding, name: "onNavigationChange", payload: .object(flags))
    try #require(issuer.presentForwardOverlay(tabId: fixture.id, showing: true, first: (a, "A")))
    flags["url"] = .string(a)
    let report = JSONValue.object(flags)
    let sequence = try #require(issuer.reserveEvent(binding, name: "onNavigationChange", payload: report))
    try #require(issuer.navigationPresentationCrashed(binding, eventSeq: sequence) == false)
    let revision = binding.documentRevision
    _ = issuer.reserveEvent(binding, name: "onDocumentCommitted", payload: [:])
    #expect(binding.documentRevision == revision + 1)
    #expect(issuer.navigationPresentationCrashed(binding, eventSeq: sequence) == nil)
  }

  @Test(arguments: [PageHost.reactNative, .pooled])
  func lateStartCannotReauthorizeOldProgressOnTheSameRequest(host: PageHost) throws {
    let fixture = try IssuerFixture(host: host)
    let issuer = fixture.issuer
    let binding = fixture.binding
    let request = try #require(fixture.store.state.tabs[fixture.id]?.navigation)
    let revision = fixture.store.pageNavigationRevision(fixture.id)
    let old = UUID()
    let current = UUID()
    var memory = PageExecutionMemory(initial: .init(seq: Int(request.seq), url: request.url), revision: revision)
    memory.constructorCaptured(url: request.url)
    issuer.noteExecuted(binding, execution: memory.execution(url: request.url, constructor: true), loadId: old, retry: false)
    func start(_ id: UUID) {
      _ = issuer.reserveEvent(binding, name: "onPageLoadStarted", payload: ["loadId": .string(id.uuidString)])
    }
    func progress(_ id: UUID, _ value: Double) {
      _ = issuer.reserveEvent(binding, name: "onProgress", payload: ["loadId": .string(id.uuidString), "progress": .number(value)])
    }
    start(current)
    progress(current, 0.35)
    try #require(issuer.runtimeState(tabId: fixture.id)?.loadProgress == 0.35)
    progress(old, 0.8)
    try #require(issuer.runtimeState(tabId: fixture.id)?.loadProgress == 0.35)
    start(old)
    progress(old, 0.9)
    #expect(issuer.runtimeState(tabId: fixture.id)?.loadProgress == 0.35)
  }
}

extension Slice8cRegressionTests {
  @Test(arguments: [PageHost.reactNative, .pooled], [false, true])
  func oldRetirementAndDelayedPresentationLeaveReplacementDecisionAlone(host: PageHost, retireFirst: Bool) throws {
    let fixture = try IssuerFixture(host: host, fromNewTab: true)
    let issuer = fixture.issuer
    let store = fixture.store
    let a = "https://page.example/"
    let b = "https://current.example/"
    let c = "https://next.example/"
    func report(_ url: String) -> JSONValue {
      ["url": .string(url), "title": .string(url), "isLoading": false, "canGoBack": true, "canGoForward": true]
    }
    _ = issuer.reserveEvent(fixture.binding, name: "onNavigationChange", payload: report(b))
    try #require(issuer.presentForwardOverlay(tabId: fixture.id, showing: true, first: (a, "A")))
    let delayed = try #require(issuer.reserveEvent(fixture.binding, name: "onNavigationChange", payload: report(a)))
    if retireFirst { issuer.retire(fixture.binding) }
    let producer = IssuerProducer()
    let tab = try #require(store.state.tabs[fixture.id])
    let replacement = try #require(issuer.attach(tabId: fixture.id, engine: .chromium, host: host, owner: producer,
      context: issuer.initialContext(for: tab), perform: producer.perform))
    let page = NSObject()
    issuer.associateNativePage(replacement, page: page)
    _ = issuer.reserveEvent(replacement, name: "onNavigationChange", payload: report(a))
    try #require(store.forwardOverlay(fixture.id)?.url == a)
    _ = issuer.reserveEvent(replacement, name: "onNavigationChange", payload: report(c))
    try #require(issuer.presentForwardOverlay(tabId: fixture.id, showing: true))
    if !retireFirst {
      store.enqueuePageReport(id: fixture.id, report: ["type": "gone", "generation": .string(fixture.binding.sessionGeneration)])
      store.sequence {}
    }
    #expect(issuer.navigationPresentationCrashed(fixture.binding, eventSeq: delayed) == nil)
    #expect(store.forwardOverlay(fixture.id)?.url == c)
    #expect(issuer.runtimeState(tabId: fixture.id)?.newTabShown == true)
    #expect(store.state.tabs[fixture.id]?.url == "")
    #expect(issuer.presentForwardOverlay(tabId: fixture.id, showing: false))
    #expect(store.state.tabs[fixture.id]?.url == c)
  }
}
