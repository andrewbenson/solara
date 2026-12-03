import AppKit
import Network
import QuartzCore
import SolaraModel
import Synchronization
import Testing
@testable import SolaraUI

@MainActor
struct PeekSlice9ReviewTests {
  @Test func closeDuringGrowthStartsAtTheVisibleScale() throws {
    let view = PeekOverlayView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
    let slot = try #require(view.subviews.last?.layer)
    var state = PeekOverlayViewTests.state()
    state.reduceMotion = false
    view.apply(state)
    let opening = try #require(slot.animation(forKey: "peek") as? CAKeyframeAnimation)
    let openingStart = try #require((opening.values?.first as? NSValue)?.caTransform3DValue)
    view.close()
    let closing = try #require(slot.animation(forKey: "peek") as? CAKeyframeAnimation)
    let closingStart = try #require((closing.values?.first as? NSValue)?.caTransform3DValue)
    #expect(openingStart.m11 == PeekMetrics.startScale)
    #expect(closingStart.m11 == openingStart.m11)
    #expect(closingStart.m41 == openingStart.m41)
    #expect(closing.duration == 0.15)
  }

  @Test func compatibilityPeekRetainsTheDisplayedOrigin() throws {
    let state = try BrowserState(stateJSON: JSONValue.parse("""
      {"windows":{"w":{"id":"w","profileId":"default","tabIds":["source"],"activeTabIds":{"default":"source"}}},"tabs":{"source":{"id":"source","windowId":"w","profileId":"default","url":"https://source.test/"},"peek":{"id":"peek","windowId":"w","profileId":"default","url":"https://www.example.test:8443/page"}},"peeks":{"w":{"tabId":"peek","sourceId":"source","sourcePage":"https://source.test/"}}}
      """).object ?? [:])
    let peek = try #require(PeekState.native(state: state, windowId: "w", card: CGRect(x: 0, y: 0, width: 800, height: 600), tokens: [:], dark: false))
    #expect(peek.host == "example.test:8443")
  }

  @Test func theAccessibleBackdropDismissesThePeek() throws {
    let view = PeekOverlayView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    view.apply(PeekOverlayViewTests.state())
    let backdrop = try #require(view.subviews.first as? PeekDimView)
    var events: [PeekEvent] = []
    view.onEvent = { events.append($0) }
    #expect(backdrop.accessibilityPerformPress())
    #expect(events == [.dismiss])
  }

  @Test func aSecondOutsideClickStaysOffTheSourceDuringDismissal() {
    let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
    let root = NSView(frame: frame)
    let source = NSView(frame: frame)
    let view = PeekOverlayView(frame: frame)
    root.addSubview(source)
    root.addSubview(view)
    view.apply(PeekOverlayViewTests.state())
    let outside = CGPoint(x: 8, y: 8)
    #expect(root.hitTest(outside) is PeekDimView)
    view.close()
    #expect(root.hitTest(outside) !== source)
  }

  @Test func peekToolbarDoesNotRefetchAProfileFavicon() throws {
    let requests = Mutex(0)
    let ready = DispatchSemaphore(value: 0)
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let queue = DispatchQueue(label: "solara.peek-favicon-fixture")
    listener.stateUpdateHandler = { state in
      if case .ready = state { ready.signal() }
    }
    listener.newConnectionHandler = { connection in
      connection.start(queue: queue)
      connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
        requests.withLock { $0 += 1 }
        let response = Data("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
      }
    }
    listener.start(queue: queue)
    defer { listener.cancel() }
    try #require(ready.wait(timeout: .now() + 2) == .success)
    let port = try #require(listener.port?.rawValue)
    var state = PeekOverlayViewTests.state()
    state.favicon = "http://127.0.0.1:\(port)/favicon.ico"
    let view = PeekOverlayView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    view.apply(state)
    state.loading = 0.5
    view.apply(state)
    #expect(requests.withLock { $0 } == 0)
  }
}
