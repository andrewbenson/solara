#if DEBUG && SOLARA_PROBES
import AppKit
import CoreFoundation
import Foundation
import os
import SolaraCore
import SolaraModel
import SolaraProbes
import SolaraSettingsAdapter
import SolaraShell
import SolaraStore
import SolaraStoreAdapter
import SolaraUI

@MainActor
enum ProbeHostA {
  private static var pageTrace: (id: String, frames: [[String: Any]])?
  private static var gestureRunning = false
  private static var lastGesture: [String: Any]?

  private static func gesturePage(_ receipt: [String: Any], index: Int) -> [String: Any]? {
    let events = receipt["events"] as? [[String: Any]] ?? []
    let acks = receipt["acks"] as? [[String: Any]] ?? []
    let count = max(1, (max(events.count, acks.count) + 7) / 8)
    guard (0..<count).contains(index) else { return nil }
    var page = receipt
    page["pageCount"] = count
    page["events"] = Array(events.dropFirst(index * 8).prefix(8))
    page["acks"] = Array(acks.dropFirst(index * 8).prefix(8))
    return page
  }

  private static var selections = [String]()
  private static var profileWatch: (Store, Int)?
  private static var simulatedUpdateMode: String?
  private static var stripObservation: (Store, Int)?
  private static var stripCommits = 0
  private static var dragObservation: (store: Store, listener: Int)?
  private static var dragObservationID: UUID?
  private static var dragSwitches: [[String: Any]] = []
  private static var panelExtensionIds: Set<String> = []

  static func dispatch(
    _ request: ProbeRequest,
    dataPath: String,
    checkGate: @escaping () throws -> Void,
    checkAction: (NSWindow) throws -> Void,
    begin: () -> Void,
    finish: @escaping ([String: Any]) -> Void,
    reply: ([String: Any]) -> Void
  ) throws -> Bool {
    func response(_ result: Any) -> [String: Any] {
      ["id": request.id, "protocol": 1, "result": result]
    }
    switch request.command {
    case "strip.fixture":
      try checkGate()
      let args = request.args
      guard let id = args["windowId"] as? String, let action = args["action"] as? String,
        let store = NativeStoreHandle.store, store.state.windows[id] != nil, let window = WindowHost.window(id: id)
      else { throw ProbeFailure.windowGone }
      try checkAction(window)
      let keys = Set(args.keys).subtracting(["windowId", "action"])
      switch action {
      case "stack":
        guard keys == ["source"], let source = args["source"] as? String, source != id,
          let from = WindowHost.window(id: source), from.isVisible, window.isVisible,
          ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" else { throw ProbeFailure.invalidArgument }
        try checkAction(from)
        from.order(.above, relativeTo: 0)
        window.order(.above, relativeTo: from.windowNumber)
        let order = NSApp.orderedWindows.filter { $0 === from || $0 === window }
        reply(response(["value": order.count == 2 && order.first === window]))
      case "reverseDock":
        guard keys == ["fps"], let fps = args["fps"] as? Int, [30, 60, 120].contains(fps) else { throw ProbeFailure.invalidArgument }
        let toggle = Command("toggleSidebar", [.string(id)])
        _ = try store.dispatch(toggle, origin: .native)
        begin()
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(6000 / fps)) { [weak window] in
          do {
            try checkGate()
            guard let window, WindowHost.window(id: id) === window else { throw ProbeFailure.windowGone }
            _ = try store.dispatch(toggle, origin: .native)
            finish(response(["value": true]))
          } catch {
            finish(["id": request.id, "protocol": 1, "error": ["code": (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code]])
          }
        }
      case "drag", "watchDrag":
        let duration = args["duration"] as? Int
        guard (action == "drag" && keys == ["points", "delay"]) ||
          (action == "watchDrag" && keys == ["points", "delay", "duration"] && (200...2000).contains(duration ?? 0)),
          let points = args["points"] as? [[Double]], (2...40).contains(points.count),
          let delay = args["delay"] as? Int, (0...5000).contains(delay),
          points.allSatisfy({ $0.count == 2 && $0.allSatisfy({ abs($0) <= 8192 }) }) else { throw ProbeFailure.invalidArgument }
        var events: [(String, Double, Double)] = [("down", points[0][0], points[0][1])]
        for (a, b) in zip(points, points.dropFirst()) {
          for i in 1...12 {
            let t = Double(i) / 12
            events.append(("dragged", a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t))
          }
        }
        if let last = points.last { events.append(("up", last[0], last[1])) }
        for (index, event) in events.enumerated() {
          let ms = index == 0 ? 0 : 150 + index * 16 + (event.0 == "up" ? delay : 0)
          DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak window] in
            guard let window, WindowHost.window(id: id) === window else { return }
            _ = ACChromeWindowHost.devAction("mouse:\(event.0):\(event.1),\(event.2)", window: window)
          }
        }
        if let duration {
          begin()
          var samples: [[String: Any]] = []
          for ms in stride(from: 0, to: duration, by: 25) {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) {
              guard (try? checkGate()) != nil else { return }
              samples.append(DragPreviewRead.snapshot)
            }
          }
          DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(duration)) {
            do {
              try checkGate()
              samples.append(DragPreviewRead.snapshot)
              finish(response(["value": samples]))
            } catch {
              finish(["id": request.id, "protocol": 1, "error": ["code": (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code]])
            }
          }
        } else {
          reply(response(["value": "\(events.count) events posted"]))
        }
      case "scan":
        guard keys == ["kind", "xs", "y"], let kind = args["kind"] as? String, ["tip", "ax", "hit"].contains(kind),
          let y = number(args["y"]), let xs = args["xs"] as? [Double], xs.count <= 256,
          y >= 0, y <= window.frame.height, xs.allSatisfy({ $0 >= 0 && $0 <= window.frame.width }) else { throw ProbeFailure.invalidArgument }
        reply(response(["value": xs.map { ACChromeWindowHost.devAction("\(kind):\($0),\(y)", window: window) ?? "" }]))
      case "download":
        let path = dataPath + "/drops/downloaded.pdf"
        guard keys.isEmpty, isPageFixtureFile(path, inside: dataPath) else { throw ProbeFailure.invalidArgument }
        _ = try store.dispatch(Command("upsertDownload", [[
          "id": "dl-drop", "url": "https://example.com/downloaded.pdf", "filename": "downloaded.pdf", "path": .string(path),
          "state": "finished", "paused": false, "received": 10, "total": 10, "speed": 0, "mimeType": "application/pdf"
        ]]), origin: .native)
        reply(response(["value": true]))
      case "file":
        guard keys == ["phase", "x", "y", "payload"], let phase = args["phase"] as? String,
          ["move", "drop", "cancel", "end"].contains(phase), let x = number(args["x"]), let y = number(args["y"]),
          x >= 0, y >= 0, x <= window.frame.width, y <= window.frame.height,
          let payload = args["payload"] as? [String: Any], payload.count <= 1 else { throw ProbeFailure.invalidArgument }
        let fixtureURL = URL(fileURLWithPath: dataPath + "/drops/drop.png").absoluteString
        for (key, input) in payload {
          switch key {
          case "text":
            guard let text = input as? String, ["javascript:alert(1)", "example.com/typed", fixtureURL].contains(text) else { throw ProbeFailure.invalidArgument }
          case "publicURLs":
            guard input as? [String] == [fixtureURL] else { throw ProbeFailure.invalidArgument }
          case "files":
            guard let files = input as? [String], files.allSatisfy({ isPageFixtureFile($0, inside: dataPath) }) else { throw ProbeFailure.invalidArgument }
          case "urls":
            guard let urls = input as? [String], urls.allSatisfy({ url in
              if ["data:text/html,<h1>x", "javascript:alert(1)"].contains(url) { return true }
              guard let u = URL(string: url), let host = u.host, u.scheme == "https" else { return false }
              return host.hasSuffix(".example") || host == "example.com" || host.hasSuffix(".test")
            }) else { throw ProbeFailure.invalidArgument }
          default: throw ProbeFailure.invalidArgument
          }
        }
        reply(response(["value": FileDragRead.perform(windowId: id, action: phase, x: x, y: y, payload: payload)]))
      case "commands", "startCommands", "endCommands":
        guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
        if action == "startCommands" {
          if let watch = stripObservation { watch.0.unsubscribe(watch.1) }
          stripCommits = 0
          let token = store.subscribe { commit in
            if !commit.changes.windows.isEmpty { Task { @MainActor in stripCommits += 1 } }
          }
          stripObservation = (store, token)
        }
        if action == "endCommands", let watch = stripObservation { watch.0.unsubscribe(watch.1); stripObservation = nil }
        var result = StripDriver.commands
        result["windows"] = stripCommits
        reply(response(["value": result]))
      default:
        guard keys == ["item", "x", "y"], let item = args["item"] as? String, item.utf8.count < 256,
          let x = number(args["x"]), let y = number(args["y"]),
          let value = WindowFixtureProbe.strip(id, action: action, item: item, x: x, y: y) else { throw ProbeFailure.invalidArgument }
        reply(response(["value": value]))
      }
    case "prompt.fixture":
      try checkGate()
      let input = request.args
      let arity = ["state": 0, "overlays": 1, "answer": 4, "matches": 2, "hold": 1, "capture": 2, "held": 0, "outcomes": 0,
        "fixture": 1, "consent": 0, "release": 0, "replay": 1, "revoke": 1, "race": 0, "routeLeak": 0, "routeRekey": 0,
        "prunes": 0, "addresses": 2, "loginCount": 0, "events": 0, "reload": 0, "goBack": 0, "entries": 0, "chooser": 1,
        "popover": 0, "holdNavigation": 1, "navigationHeld": 0, "releaseNavigation": 0, "kept": 0, "togglePageEngine": 0, "forward": 0]
      guard Set(input.keys) == ["action", "tabId", "args", "payload"], let action = input["action"] as? String,
        let tab = input["tabId"] as? String, let args = input["args"] as? [String], arity[action] == args.count,
        let payload = input["payload"] as? [String: Any], action == "fixture" || payload.isEmpty,
        args.allSatisfy({ $0.utf8.count <= 512 }), let store = NativeStoreHandle.store,
        let window = store.state.windowOrder.compactMap({ WindowHost.window(id: $0) }).first, SolaraCoreTestHooksAllowed()
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      func result(_ v: Any) -> [String: Any] { response(["value": v]) }
      switch action {
      case "release", "replay":
        begin()
        WindowFixtureProbe.resolvePrompt(args.first) { finish(result($0)) }
      case "revoke":
        SolaraCoreCredentialGate.setDevRevokeBeforeApply(args[0] == "true")
        reply(result(true))
      case "race":
        begin()
        SolaraCoreCredentialGate.devNoteRace("solara-race-fixture", stale: "stale", current: "current", window: "w") { finish(result($0)) }
      case "routeLeak": reply(result(SolaraCoreWebView.devCredentialRouteLeak()))
      case "routeRekey": reply(result(SolaraCoreWebView.devCredentialRouteRekey()))
      case "prunes": reply(result(SolaraCoreCredentialGate.devPrunesRemovedTab()))
      case "addresses":
        guard args[0].isEmpty || store.state.profiles.values.contains(where: { $0.dataId == args[0] }) else { throw ProbeFailure.invalidArgument }
        begin()
        SolaraCoreServices.addresses(profile: args[0]) { record in
          let rows = record["addresses"] as? [[String: Any]] ?? []
          finish(result(["count": rows.count, "found": rows.contains { $0["city"] as? String == args[1] }]))
        }
      case "loginCount":
        begin()
        SolaraCoreServices.listPasswords(profile: "") { record in finish(result((record["passwords"] as? [Any])?.count ?? 0)) }
      case "events":
        guard let entry = WindowFixtureProbe.pageRegistrations().first(where: { $0["tabId"] as? String == tab }),
          let browser = (entry["ready"] as? [String: Any])?["browserId"] as? NSNumber else { throw ProbeFailure.tabGone }
        reply(result(SolaraCoreWebView.devEvents(browserId: browser.int32Value).filter { $0["name"] as? String == "passwordPrompt" }))
      case "holdNavigation":
        guard let issuer = PageIssuer.shared, URL(string: args[0])?.host == "127.0.0.1" else { throw ProbeFailure.invalidArgument }
        issuer.holdNavigation(tab: tab, url: args[0])
        reply(result(true))
      case "navigationHeld", "releaseNavigation":
        reply(result(PageIssuer.shared?.navigationHeld(release: action == "releaseNavigation") == true))
      case "kept":
        reply(result(store.forwardOverlay(tab)?.url as Any? ?? NSNull()))
      case "entries":
        guard let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: tab) else { throw ProbeFailure.tabGone }
        begin()
        issuer.issue(tabId: tab, identity: binding.identity, command: .navigationEntries) { outcome in
          guard case .success(let v) = outcome, let rows = v.foundation as? [[String: Any]] else { finish(result([])); return }
          finish(result(rows.map { ["url": $0["url"] ?? "", "current": $0["current"] ?? false] }))
        }
      case "chooser":
        guard let entry = WindowFixtureProbe.pageRegistrations().first(where: { $0["tabId"] as? String == tab }),
          let browser = (entry["ready"] as? [String: Any])?["browserId"] as? NSNumber else { throw ProbeFailure.tabGone }
        reply(result(SolaraCoreHost.devShowBluetoothChooser(browserId: browser.int32Value, unauthorized: args[0] == "true")))
      case "reload", "goBack":
        guard let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: tab) else { throw ProbeFailure.tabGone }
        issuer.issue(tabId: tab, identity: binding.identity, command: action == "goBack" ? .goBack : .reload) { _ in }
        reply(result(true))
      case "togglePageEngine", "forward":
        reply(result(WindowDriver.dispatchMenu(action, argument: action == "forward" ? #"{"tabId":"a"}"# : nil, windowId: "w1")))
      default:
        guard let value = WindowFixtureProbe.promptAction(action, tabId: tab, args: args, payload: payload) else { throw ProbeFailure.invalidArgument }
        reply(result(value))
      }
    case "peek.fixture":
      try checkGate()
      let args = request.args
      guard let id = args["windowId"] as? String, let action = args["action"] as? String,
        let window = WindowHost.window(id: id), let state = NativeStoreHandle.store?.state, state.windows[id] != nil
      else { throw ProbeFailure.windowGone }
      let keys = Set(args.keys).subtracting(["windowId", "action"])
      try checkAction(window)
      switch action {
      case "click", "magnify":
        guard let x = number(args["x"]), let y = number(args["y"]), let bounds = window.contentView?.bounds,
          x >= 0, y >= 0, x < bounds.width, y < bounds.height else { throw ProbeFailure.invalidArgument }
        if action == "click" {
          guard keys == ["x", "y"] else { throw ProbeFailure.invalidArgument }
          begin()
          WindowDriver.immediateClick(id, x: x, y: y) { finish(response($0)) }
        } else {
          guard keys == ["x", "y", "scale", "cancel"], let scale = number(args["scale"]), abs(scale) <= 1,
            let cancel = args["cancel"] as? Bool else { throw ProbeFailure.invalidArgument }
          reply(response(["claimed": WindowMagnify.simulate(window, x: x, y: y, scale: scale, cancel: cancel)]))
        }
      case "mouseUp":
        guard keys == ["keys"], let modifiers = args["keys"] as? String, ["", "⌘"].contains(modifiers),
          state.windows[id]?.tabIds.contains("pin") == true else { throw ProbeFailure.invalidArgument }
        reply(response(["posted": SolaraCoreWebView.devPostPeekMouseUp(modifiers, over: "pin")]))
      case "sample", "frames", "remount", "closeTab", "holdLittle", "releaseLittle", "replacePeekURL", "reuseLittleID":
        guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
        reply(response(WindowFixtureProbe.peek(id, action: action, tabId: "", number: window.windowNumber)))
      case "expand", "split", "dismiss", "stopLoading":
        guard keys == ["tabId"], let tab = args["tabId"] as? String, state.peeks[id]?.tabId == tab else { throw ProbeFailure.tabGone }
        if action == "stopLoading" {
          guard let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: tab) else { throw ProbeFailure.notReady }
          issuer.issue(tabId: tab, identity: binding.identity, command: .stopLoading) { _ in }
          reply(response(["issued": true]))
        } else {
          reply(response(WindowFixtureProbe.peek(id, action: action, tabId: tab, number: window.windowNumber)))
        }
      default: throw ProbeFailure.invalidArgument
      }
    case "window.tracePages":
      try checkGate()
      let batch = 24
      if Set(request.args.keys) == ["trace", "offset"], let id = request.args["trace"] as? String,
        let offset = request.args["offset"] as? Int, let trace = pageTrace, id == trace.id, trace.frames.indices.contains(offset) {
        reply(response(["frames": Array(trace.frames.dropFirst(offset).prefix(batch))]))
        return true
      }
      guard Set(request.args.keys) == ["windowId", "seconds", "closing"], let id = request.args["windowId"] as? String,
        let host = WindowHost.window(id: id), let seconds = number(request.args["seconds"]), (0.05...5).contains(seconds),
        let closing = request.args["closing"] as? String else { throw ProbeFailure.invalidArgument }
      try checkAction(host)
      let other = WindowHost.window(id: closing)
      guard closing.isEmpty || other != nil else { throw ProbeFailure.windowGone }
      begin()
      WindowDriver.tracePages(host, closing: other, seconds: seconds) { frames in
        let token = UUID().uuidString
        pageTrace = (token, frames)
        finish(response(["trace": token, "count": frames.count, "frames": Array(frames.prefix(batch))]))
      }
    case "gesture.history", "gesture.hosts":
      try checkGate()
      guard Set(request.args.keys) == ["windowId", "tabId"], let id = request.args["windowId"] as? String,
        let tabId = request.args["tabId"] as? String, let window = WindowHost.window(id: id),
        NativeStoreHandle.store?.state.windows[id]?.tabIds.contains(tabId) == true else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      if request.command == "gesture.hosts" {
        reply(response(["hosts": PaneOverlayRead.swipeHosts(windowId: id, tabId: tabId)]))
        return true
      }
      begin()
      if !PaneOverlayRead.backTitles(windowId: id, tabId: tabId, completion: { titles in finish(response(["titles": titles])) }) {
        finish(response(["titles": []]))
      }
    case "gesture.receipt":
      try checkGate()
      guard Set(request.args.keys) == ["startNs", "page"],
        let start = request.args["startNs"] as? String, let page = request.args["page"] as? Int,
        let receipt = lastGesture, receipt["startNs"] as? String == start,
        let result = gesturePage(receipt, index: page) else { throw ProbeFailure.invalidArgument }
      reply(response(result))
    case "gesture.fixture":
      try checkGate()
      let args = request.args
      guard Set(args.keys) == ["windowId", "x", "y", "steps", "interrupt"], let id = args["windowId"] as? String,
        let window = WindowHost.window(id: id), let store = NativeStoreHandle.store, store.state.windows[id] != nil,
        let x = number(args["x"]), let y = number(args["y"]), x >= 0, y >= 0, x <= window.frame.width, y <= window.frame.height,
        let steps = args["steps"] as? [[String: Any]], (1...128).contains(steps.count),
        let interrupt = args["interrupt"] as? String, ["none", "switch", "reorder", "stall"].contains(interrupt)
      else { throw ProbeFailure.invalidArgument }
      for step in steps {
        guard Set(step.keys).isSubset(of: ["phase", "dx", "dy", "atMs", "timestampMs", "wrongRendererHit", "legacyHitRouting", "dispatch"]),
          step["dispatch"] == nil || step["dispatch"] as? String == "app",
          let phase = step["phase"] as? String, ["began", "changed", "ended", "cancelled", "swipe", "momentumBegan", "momentum", "momentumEnded"].contains(phase),
          ["dx", "dy"].allSatisfy({ key in step[key] == nil || number(step[key]).map { abs($0) <= 1000 } == true }),
          ["atMs", "timestampMs"].allSatisfy({ key in step[key] == nil || number(step[key]).map { (0...5000).contains($0) } == true }),
          ["wrongRendererHit", "legacyHitRouting"].allSatisfy({ step[$0] == nil || step[$0] is Bool })
        else { throw ProbeFailure.invalidArgument }
      }
      try checkAction(window)
      guard !gestureRunning else { throw ProbeFailure.notReady }
      gestureRunning = true
      begin()
      var stall: [[Double]] = []
      let pager = ACPager.existing(id)
      if interrupt == "stall" {
        let page = WindowFixtureProbe.movingPage(id)
        pager?.probeAfterRelease = {
          guard stall.isEmpty, let page else { return }
          let start = CACurrentMediaTime()
          for i in 0...5 {
            if i > 0 { Thread.sleep(forTimeInterval: 0.030) }
            CATransaction.flush()
            stall.append([CACurrentMediaTime() - start, page.presentation()?.frame.minX ?? 1e9, page.frame.width])
          }
        }
      } else if interrupt != "none" {
        Task { @MainActor in
          try await Task.sleep(for: .milliseconds(interrupt == "switch" ? 40 : 200))
          try checkGate()
          guard store.state.profileOrder == ["default", "work"] else { return }
          if interrupt == "switch" {
            _ = try store.dispatch(Command("switchProfile", [.string(id), "work"]), origin: .native)
            try await Task.sleep(for: .milliseconds(16))
            try checkGate()
            _ = try store.dispatch(Command("switchProfile", [.string(id), "default"]), origin: .native)
          } else {
            _ = try store.dispatch(Command("reorderProfiles", [["work", "default"]]), origin: .native)
          }
        }
      }
      _ = SwipeInput.perform(windowNumber: window.windowNumber, x: x, y: y, steps: steps, ignorePreference: true, detailed: true,
        shouldContinue: { (try? checkGate()) != nil && WindowHost.window(id: id) === window }) { result in
          gestureRunning = false
          pager?.probeAfterRelease = nil
          var result = result
          if interrupt == "stall" { result["stall"] = stall }
          lastGesture = result
          finish(response(gesturePage(result, index: 0) ?? result))
        }
    case "pager.fixture":
      try checkGate()
      let args = request.args
      guard let id = args["windowId"] as? String, let action = args["action"] as? String,
        Set(args.keys) == ["action", "windowId"], let window = WindowHost.window(id: id),
        let store = NativeStoreHandle.store, let model = store.state.windows[id] else { throw ProbeFailure.invalidArgument }
      if action != "read" { try checkAction(window) }
      switch action {
      case "read":
        reply(response(try WindowFixtureProbe.pager(id)))
      case "trace", "finish":
        reply(response(try WindowFixtureProbe.pagerTrace(id, enabled: action == "trace")))
      case "default", "work":
        guard store.state.profiles[action] != nil else { throw ProbeFailure.invalidArgument }
        WindowFixtureProbe.selectProfile(id, profile: action)
        reply(response(["applied": true]))
      case "threeShortcuts":
        for _ in 0..<3 { _ = WindowDriver.dispatchMenu("nextProfile", argument: nil, windowId: id) }
        reply(response(["applied": true]))
      case "observe":
        if let watch = profileWatch { watch.0.unsubscribe(watch.1) }
        selections = [model.profileId]
        let token = store.subscribe { commit in
          guard let current = commit.state.windows[id]?.profileId else { return }
          Task { @MainActor in
            if selections.last != current && selections.count < 128 { selections.append(current) }
          }
        }
        profileWatch = (store, token)
        reply(response(["applied": true]))
      case "observed":
        if let watch = profileWatch { watch.0.unsubscribe(watch.1) }
        profileWatch = nil
        reply(response(Array(selections.dropFirst())))
      default: throw ProbeFailure.invalidArgument
      }
    case "tabs.menuDriver":
      try checkGate()
      reply(response(try menuDriver(request, checkAction: checkAction)))
    case "profiles.fixture":
      try checkGate()
      let args = request.args
      guard let store = NativeStoreHandle.store, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen,
        let action = args["action"] as? String, let profile = args["profile"] as? String,
        let model = store.state.profiles[profile], Set(args.keys).isSubset(of: ["action", "profile", "url", "icon"])
      else { throw ProbeFailure.invalidArgument }
      let dataId = model.dataId ?? profile
      let engine = dataId == "default" ? "" : dataId
      if action == "install" {
        let path = dataPath + "/lazy-extension"
        guard ProbeFiles.realPath(path) == path, isPageFixtureFile(path + "/manifest.json", inside: dataPath)
        else { throw ProbeFailure.invalidArgument }
      }
      if ["switch", "install", "mark", "seedIcon", "syncNow"].contains(action) {
        guard let window = store.state.windowOrder.compactMap({ WindowHost.window(id: $0) }).first else { throw ProbeFailure.windowGone }
        try checkAction(window)
      }
      begin()
      Task { @MainActor in
        do {
          try checkGate()
          let result = try await SettingsDriverProbe.profileFixture(action, profile: profile, engine: engine,
            store: store, arguments: args, dataPath: dataPath)
          finish(response(result))
        } catch {
          finish(["id": request.id, "protocol": 1, "error": ["code": ProbeFailure.notReady.code]])
        }
      }
    case "sidebar.card":
      try checkGate()
      let args = request.args
      guard let window = WindowHost.window(id: "w1"), let action = args["action"] as? String else { throw ProbeFailure.notReady }
      let fields = Set(args.keys).subtracting(["action"])
      if action == "state" && fields.isEmpty {
        reply(response(["id": value(SidebarDriverProbe.hoverId()), "card": try SidebarDriverProbe.hoverCard()]))
        break
      }
      try checkAction(window)
      switch action {
      case "scrollSample" where fields.isEmpty:
        let start = ProcessInfo.processInfo.systemUptime
        guard SidebarDriverProbe.scroll("w1", y: 120) else { throw ProbeFailure.notReady }
        begin()
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) {
          guard (try? checkGate()) != nil, let card = try? SidebarDriverProbe.hoverCard() else {
            finish(["id": request.id, "protocol": 1, "error": ["code": "notReady"]])
            return
          }
          finish(response(["ms": (ProcessInfo.processInfo.systemUptime - start) * 1000,
            "hover": value(SidebarDriverProbe.hoverId()), "card": card]))
        }
      case "memory":
        guard fields == ["spec"], let spec = args["spec"] as? String, ["disabled", "327155712", "2147483648", "none", "off"].contains(spec)
        else { throw ProbeFailure.invalidArgument }
        SidebarDriverProbe.memory(spec)
        reply(response(["applied": true]))
      case "search", "enter":
        guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
        _ = ACChromeWindowHost.devAction(action == "search" ? "type:Anker" : "keys:0:\r:36", window: window)
        reply(response(["applied": true]))
      case "playing":
        guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
        reply(response(try SidebarDriverProbe.playing()))
      case "trace":
        guard fields == ["sample", "x", "y", "phase"], let sample = args["sample"] as? [Double], sample.count == 6,
          sample.allSatisfy({ $0.isFinite && abs($0) < 10000 }), sample[2] > 0, sample[2] <= sample[3], sample[4] > 0, sample[4] <= sample[5],
          let x = number(args["x"]), let y = number(args["y"]), x >= 0, y >= 0, x < window.frame.width, y < window.frame.height,
          let phase = args["phase"] as? String, ["in", "out"].contains(phase),
          SidebarDriverProbe.pointer(window, x: x, y: y) else { throw ProbeFailure.invalidArgument }
        begin()
        SidebarDriverProbe.hoverTrace(sample, entering: phase == "in") { finish(response($0)) }
      default: throw ProbeFailure.invalidArgument
      }
    case "pane.placement":
      try checkGate()
      guard Set(request.args.keys) == ["action"], let action = request.args["action"] as? String,
        let window = WindowHost.window(id: "w1") else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      switch action {
      case "layers":
        reply(response(WindowDriver.pageLayers(window)))
      case "status", "clear", "down":
        reply(response(["accepted": WindowFixtureProbe.placementEvent(action)]))
      case "cards":
        reply(response(WindowFixtureProbe.siteCards()))
      case "reveal", "peek":
        let peek = action == "peek"
        begin()
        if peek { SidebarEdgeDriverRead.pointer(window: window, point: NSPoint(x: 2, y: 300)) }
        else { _ = WindowFixtureProbe.placementEvent("up") }
        var samples = [[Double]]()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { timer in
          MainActor.assumeIsolated {
            if peek {
              let cards = WindowFixtureProbe.siteCards()
              samples.append([Double(cards.count), cards.first?.first ?? 0])
            } else {
              samples.append(WindowFixtureProbe.statusPlacement())
            }
            if samples.count == (peek ? 90 : 40) {
              timer.invalidate()
              if peek { SidebarEdgeDriverRead.pointer(window: window, point: nil) }
              finish(response(samples))
            }
          }
        }
        RunLoop.main.add(timer, forMode: .common)
      default: throw ProbeFailure.invalidArgument
      }
    case "sidebar.groupFixture":
      try checkGate()
      reply(response(try groupFixture(request, checkAction: checkAction)))
    case "window.hiddenPane":
      try checkGate()
      reply(response(try hiddenPane(request, checkAction: checkAction)))
    case "pane.recovery":
      try checkGate()
      reply(response(try recovery(request, checkAction: checkAction)))
    case "shell.hover":
      let args = request.args
      guard let action = args["action"] as? String, let id = args["windowId"] as? String,
        let window = WindowHost.window(id: id) else { throw ProbeFailure.windowGone }
      try checkAction(window)
      let fields = Set(args.keys).subtracting(["action", "windowId"])
      func inside(_ x: Double, _ y: Double) -> Bool {
        x >= 0 && x < window.frame.width && y >= 0 && y < window.frame.height
      }
      switch action {
      case "cover":
        let rect = args["rect"] as? [Double]
        let hidden = args["hidden"] as? Bool
        guard fields == ["rect", "hidden"], args["hidden"] is NSNull || hidden != nil,
          args["rect"] is NSNull || (rect?.count == 4 && rect?.allSatisfy({ abs($0) <= 4096 }) == true)
        else { throw ProbeFailure.invalidArgument }
        reply(response(["installed": ShellHoverDriver.devCover(id, rect: rect, hidden: hidden)]))
      case "stream":
        guard fields == ["points"], let points = args["points"] as? [[Double]], points.count == 240,
          points.allSatisfy({ $0.count == 2 && inside($0[0], $0[1]) }) else { throw ProbeFailure.invalidArgument }
        begin()
        ShellHoverDriver.devPointerStream(id, points: points, hz: 120) { finish(response($0)) }
      case "cost", "latency":
        guard fields == ["x", "y"], let x = number(args["x"]), let y = number(args["y"]),
          inside(x, y) || (x == -1 && y == -1 && action == "latency") else { throw ProbeFailure.invalidArgument }
        if action == "cost" {
          reply(response(ShellHoverDriver.devHitCost(id, x: x, y: y)))
        } else {
          begin()
          ShellHoverDriver.devPointerLatency(id, x: x, y: y) { finish(response($0)) }
        }
      default: throw ProbeFailure.invalidArgument
      }
    case "tabs.hints", "tabs.picker":
      try checkGate()
      let result = try tabControls(request, checkAction: checkAction)
      if request.command == "tabs.picker", request.args["action"] as? String == "tabSwitcher", let id = request.args["windowId"] as? String {
        begin()
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) {
          do {
            try checkGate()
            finish(response(try SidebarDriverProbe.tabPickers(id)))
          } catch {
            finish(["id": request.id, "protocol": 1, "error": ["code": (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code]])
          }
        }
      } else {
        reply(response(result))
      }
    case "window.handoff":
      try checkGate()
      reply(response(try handoff(request, checkAction: checkAction)))
    case "window.notifications":
      guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
      try checkGate()
      begin()
      SolaraCoreNotifications.debugSnapshot { snapshot in
        let hub = snapshot["hub"] as? [String: Any]
        let rows = (hub?["delivered"] as? [[String: Any]] ?? []).map { row in
          row.filter { ["title", "sound", "profile"].contains($0.key) }
        }
        finish(response(["mode": value(hub?["mode"]), "delivered": rows]))
      }
    case "window.closeDriver":
      try checkGate()
      reply(response(try closeDriver(request, checkAction: checkAction)))
    case "page.inspect":
      try checkGate()
      reply(response(try pageInspection(request, dataPath: dataPath, checkAction: checkAction)))
    case "sidebar.driver":
      try checkGate()
      reply(response(try sidebarDriver(request, checkAction: checkAction)))
    case "update.fixture":
      try checkGate()
      reply(response(try updateFixture(request, checkGate: checkGate, checkAction: checkAction)))
    case "workspace.commands":
      try checkGate()
      reply(response(try workspaceCommands(request, checkAction: checkAction)))
    case "quit.fixture":
      try checkGate()
      reply(response(try quitFixture(request, checkGate: checkGate)))
    case "layout.fixture":
      try checkGate()
      reply(response(try layoutFixture(request, checkAction: checkAction)))
    case "settings.fixtureClick":
      let args = request.args
      guard Set(args.keys) == ["x", "y"], let x = number(args["x"]), let y = number(args["y"]),
        SettingsRead.snapshot() != nil, let window = WindowHost.window(id: "settings"),
        let bounds = window.contentView?.bounds, x >= 0, y >= 0, x < bounds.width, y < bounds.height
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      begin()
      ShortcutRead.click(windowId: "settings", x: x, y: y, queued: true) { finish(response($0)) }
    case "dragCarry.fixture":
      try checkGate()
      reply(response(try dragCarryFixture(request)))
    case "sidePanel.fixture":
      try checkGate()
      reply(response(try sidePanelFixture(request, checkAction: checkAction)))
    case "sidePanel.extension":
      try checkGate()
      begin()
      Task { @MainActor in
        do {
          try checkGate()
          let result = try await sidePanelExtension(request, dataPath: dataPath)
          finish(response(result))
        } catch {
          finish(["id": request.id, "protocol": 1,
            "error": ["code": (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code]])
        }
      }
    case "extension.searchFixture":
      guard Set(request.args.keys) == ["action"], let action = request.args["action"] as? String,
        ["state", "install", "list", "enable", "disable", "uninstall"].contains(action)
      else { throw ProbeFailure.invalidArgument }
      try checkGate()
      let directory = dataPath + "/extension"
      if action == "install" {
        guard ProbeFiles.realPath(directory) == directory,
          isPageFixtureFile(directory + "/manifest.json", inside: dataPath)
        else { throw ProbeFailure.invalidArgument }
      }
      begin()
      Task { @MainActor in
        do {
          try checkGate()
          let result = try await PageInspectionProbe.extensionSearch(action, directory: directory)
          finish(response(result))
        } catch {
          let code = (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code
          finish(["id": request.id, "protocol": 1, "error": ["code": code]])
        }
      }
    default:
      return false
    }
    return true
  }

  private static var menuObservation: (store: Store, token: Int, patches: OSAllocatedUnfairLock<[Patch]>)?
  private static var checkpoints: [String: JSONValue] = [:]

  private static func menuDriver(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> [String: Any] {
    let args = request.args
    guard let store = NativeStoreHandle.store, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen,
      let window = WindowHost.window(id: "w1"), let action = args["action"] as? String else { throw ProbeFailure.notReady }
    let fields = Set(args.keys).subtracting(["action"])
    let before = store.state
    switch action {
    case "read" where fields.isEmpty:
      return ["rev": store.snapshot.rev, "count": SidebarDriverProbe.menuCount]
    case "changes" where fields == ["rev"]:
      guard let rev = args["rev"] as? Int, let observation = menuObservation, observation.store === store else { throw ProbeFailure.invalidArgument }
      store.unsubscribe(observation.token)
      menuObservation = nil
      let patches = observation.patches.withLock { $0.filter { $0.rev > rev } }
      guard patches.count == store.snapshot.rev - rev else { throw ProbeFailure.notReady }
      return ["patches": try JSONSerialization.jsonObject(with: Data(JSONValue.array(patches.map(\.json)).text().utf8))]
    default: break
    }
    try checkAction(window)
    switch action {
    case "clearFolder" where fields.isEmpty:
      SidebarDriverProbe.folderPrompt(nil)
      return ["cleared": true]
    case "observe" where fields.isEmpty:
      if let previous = menuObservation { previous.store.unsubscribe(previous.token) }
      let patches = OSAllocatedUnfairLock(initialState: [Patch]())
      let token = store.subscribe { commit in
        if !commit.changes.isEmpty { patches.withLock { if $0.count < 128 { $0.append(commit.patch) } } }
      }
      menuObservation = (store, token, patches)
      return ["rev": store.snapshot.rev]
    case "capture" where fields.isEmpty:
      guard checkpoints.count < 32 else { throw ProbeFailure.notReady }
      let id = UUID().uuidString
      let keys = Set(["tabs", "windows", "groups", "splits", "windowOrder", "closedTabs", "closedWindows", "closedGroups",
        "deletedGroups", "cleanedTabs", "parkedPins", "pinChoices", "pinSync", "peeks", "ui"])
      checkpoints[id] = .object(JSONObject(before.stateJSON.compactMap { keys.contains($0.key) ? ($0.key, $0.value) : nil }))
      return ["id": id]
    case "restore" where fields == ["id"]:
      guard let id = args["id"] as? String, let state = checkpoints.removeValue(forKey: id) else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("applyState", [state]), origin: .native)
      WindowFixtureProbe.materialize(before: before, after: store.state)
      return ["applied": true]
    case "menu" where fields == ["tabId", "choice"]:
      guard let tab = args["tabId"] as? String, before.tabs[tab]?.windowId == "w1" else { throw ProbeFailure.tabGone }
      let choice = args["choice"] as? String
      if let choice {
        guard ["pin", "pinTile", "pinRow", "unpinMember", "newGroup", "ungroupTab", "profile:work", "window:w2", "window:new",
          "pinRows", "duplicate", "ungroup", "copy", "copyMd", "close", "bar"].contains(choice) ||
          (choice.utf8.count <= 160 && (choice.hasPrefix("folder:") || choice.hasPrefix("group:"))) else { throw ProbeFailure.invalidArgument }
      }
      if choice == "folder:new" { SidebarDriverProbe.folderPrompt("w1") }
      guard let result = TabMenuProbe.capture(windowId: "w1", tabId: tab, choice: choice) else { throw ProbeFailure.notReady }
      return result
    case "strip" where fields == ["x"]:
      guard let x = args["x"] as? Int, x >= 0, CGFloat(x) < window.frame.width,
        let menu = ContextMenuProbe.capture(choice: "pin", open: {
          let point = NSPoint(x: CGFloat(x), y: window.frame.height - 20)
          for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
              context: nil, eventNumber: 0, clickCount: 1, pressure: type == .rightMouseDown ? 1 : 0)
            else { return false }
            window.sendEvent(event)
          }
          return true
        }) else { throw ProbeFailure.notReady }
      return menu
    case "begin", "copied", "end":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return ["texts": SidebarDriverProbe.linkTexts(action)]
    default: throw ProbeFailure.invalidArgument
    }
  }

  private static func groupFixture(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String, let id = args["windowId"] as? String,
      let store = NativeStoreHandle.store, store.state.windows[id] != nil, let window = WindowHost.window(id: id)
    else { throw ProbeFailure.windowGone }
    let fields = Set(args.keys).subtracting(["action", "windowId"])
    let sheet = window.attachedSheet
    func target() throws -> NSWindow {
      if args["sheetWindow"] is NSNull { return window }
      guard let sheet, args["sheetWindow"] as? Int == sheet.windowNumber else { throw ProbeFailure.notReady }
      return sheet
    }
    func point(_ target: NSWindow) throws -> (Int, Int) {
      guard let x = args["x"] as? Int, let y = args["y"] as? Int,
        x >= 0, x < Int(target.frame.width), y >= 0, y < Int(target.frame.height) else { throw ProbeFailure.invalidArgument }
      return (x, y)
    }
    if sheet == nil { try checkAction(window) }
    else if !["sheet", "escape", "confirm", "mouse", "hits", "point", "ungroup", "sibling", "beginRename", "editing"].contains(action) {
      throw ProbeFailure.notReady
    }
    switch action {
    case "editing" where fields.isEmpty:
      return ["id": value(SidebarRefusalProbe.renaming(windowId: id))]
    case "beginRename":
      guard fields == ["kind", "id"], let kind = args["kind"] as? String, let item = args["id"] as? String,
        (kind == "tab" && store.state.tabs[item]?.windowId == id) || (kind == "group" && store.state.groups[item]?.windowId == id)
      else { throw ProbeFailure.invalidArgument }
      return ["accepted": SidebarDriverProbe.rename(id, tabId: item, group: kind == "group")]
    case "renameMenu", "windowMenu":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return WindowDriver.dispatchMenu(action == "renameMenu" ? "renameTab" : "closeWindow", argument: nil, windowId: id)
    case "renameKey":
      guard fields == ["key"], let key = args["key"] as? String, key.count == 1, key == "\r" || key == "\u{1b}" || key.first?.isLetter == true || key == " "
      else { throw ProbeFailure.invalidArgument }
      for type in [NSEvent.EventType.keyDown, .keyUp] {
        guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)
        else { throw ProbeFailure.notReady }
        if type == .keyDown { window.firstResponder?.keyDown(with: event) } else { window.firstResponder?.keyUp(with: event) }
      }
    case "sibling" where fields.isEmpty && sheet != nil && store.state.windows[id]?.tabIds == ["solo"]:
      let commit = try store.dispatch(Command("newTab", [.string(id)]), origin: .native)
      return ["id": value(commit.result?.string)]
    case "prepare" where fields.isEmpty:
      _ = ACChromeWindowHost.devAction("fakeActiveClicks", window: window)
    case "enableSheets" where fields.isEmpty:
      return ["enabled": ACChromeWindowHost.devAction("alertSheets:1", window: window) == "1"]
    case "toast" where fields.isEmpty:
      guard let toast = PaneOverlayRead.toast(windowId: id) else { return ["toast": NSNull()] }
      return ["toast": toast.filter { ["title", "action"].contains($0.key) }]
    case "undoToast" where fields.isEmpty:
      guard SidebarDriverProbe.undoToast(id) else { throw ProbeFailure.notReady }
    case "moveWork" where fields.isEmpty && store.state.profiles["work"] != nil:
      return WindowDriver.dispatchMenu("moveTabToProfile", argument: "work", windowId: id)
    case "sheet" where fields.isEmpty:
      let raw = ACChromeWindowHost.devAction("winfo", window: window) ?? "{}"
      let info = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
      return ["sheet": info?["sheet"] ?? "", "sheetWindow": info?["sheetWindow"] ?? 0, "sheetText": info?["sheetText"] ?? []]
    case "escape", "confirm":
      guard fields == ["sheetWindow"], let sheet, try target() === sheet else { throw ProbeFailure.invalidArgument }
      _ = ACChromeWindowHost.devAction(action == "escape" ? "keys:0:\u{1b}:53" : "keys:0:\r:36", window: sheet)
    case "littleClick" where fields == ["x", "y"] && store.state.windows[id]?.kind == "small":
      let (x, y) = try point(window)
      guard SidebarDriverProbe.pointer(window, x: Double(x), y: Double(y)) else { throw ProbeFailure.notReady }
      _ = ACChromeWindowHost.devAction("mouse:moved:\(x),\(y)", window: window)
      for (phase, delay) in [("down", 60), ("up", 120)] {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak window] in
          guard let window, WindowHost.window(id: id) === window else { return }
          _ = ACChromeWindowHost.devAction("mouse:\(phase):\(x),\(y)", window: window)
        }
      }
    case "point" where fields == ["x", "y"]:
      let (x, y) = try point(window)
      guard SidebarDriverProbe.pointer(window, x: Double(x), y: Double(y)) else { throw ProbeFailure.notReady }
    case "mouse":
      let count = args["count"] as? Int ?? 1
      guard (1...2).contains(count), fields.subtracting(["count"]) == ["x", "y", "event", "sheetWindow"], let event = args["event"] as? String,
        ["down", "up", "otherdown", "otherup", "moved"].contains(event) else { throw ProbeFailure.invalidArgument }
      let host = try target()
      let (x, y) = try point(host)
      _ = ACChromeWindowHost.devAction("mouse:\(event):\(x),\(y),\(count)", window: host)
    case "hits":
      let host = try target()
      guard fields == ["xs", "ys", "sheetWindow"], let xs = args["xs"] as? [Int], let ys = args["ys"] as? [Int],
        xs.count * ys.count <= 1024, xs.allSatisfy({ (0..<Int(host.frame.width)).contains($0) }),
        ys.allSatisfy({ (0..<Int(host.frame.height)).contains($0) }) else { throw ProbeFailure.invalidArgument }
      var hits: [[Any]] = []
      for x in xs {
        for y in ys { hits.append([x, y, ACChromeWindowHost.devAction("hit:\(x),\(y)", window: host) ?? ""]) }
      }
      return ["hits": hits]
    case "rightClick" where fields == ["x", "y"]:
      let (x, y) = try point(window)
      _ = ACChromeWindowHost.devAction("click:\(x),\(y),right", window: window)
    case "arm":
      let choice = args["choice"] as? String
      guard fields == ["choice", "delayMs"], let delay = args["delayMs"] as? Int, [0, 1500].contains(delay),
        args["choice"] is NSNull || choice.map(["color:red", "color:", "color:blue", "collapse", "pin", "duplicate",
          "newTab", "nest", "ungroup", "delete", "bookmarkBar"].contains) == true else { throw ProbeFailure.invalidArgument }
      return ContextMenuProbe.groupMenu(choice: choice, delay: Double(delay))
    case "read" where fields.isEmpty:
      return ContextMenuProbe.groupMenu(choice: nil, delay: nil)
    case "held" where fields.isEmpty:
      return ["held": value(SidebarDriverProbe.revealHeld(id))]
    case "ungroup", "collapse", "pin":
      guard fields == ["groupId"], let group = args["groupId"] as? String, store.state.groups[group]?.windowId == id
      else { throw ProbeFailure.invalidArgument }
      let command = action == "ungroup" ? Command("ungroup", [.string(group)])
        : Command("updateGroup", [.string(group), action == "pin" ? ["pinned": true] : ["collapsed": true]])
      _ = try store.dispatch(command, origin: .native)
    case "restoreWarning" where fields.isEmpty:
      _ = try store.dispatch(Command("updateSettings", [["warnBeforeClosingTabGroup": true]]), origin: .native)
    case "private" where fields.isEmpty:
      let before = store.state
      let result = try store.dispatch(Command("createWindow", [["incognito": true, "frame": [240, 140, 900, 600],
        "url": "data:text/html,<title>p1</title>p1"]]), origin: .native)
      guard let newId = result.result?.string else { throw ProbeFailure.notReady }
      _ = try store.dispatch(Command("newTab", [.string(newId),
        ["url": "data:text/html,<title>p2</title>p2", "background": true]]), origin: .native)
      WindowFixtureProbe.materialize(before: before, after: store.state)
      return ["id": newId]
    case "profile" where fields.isEmpty:
      let result = try store.dispatch(Command("createProfile", [["name": "Other", "color": "blue"]]), origin: .native)
      return ["id": value(result.result?.string)]
    case "background":
      guard fields == ["profileId"], let profile = args["profileId"] as? String, store.state.profiles[profile] != nil
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("newTab", [.string(id),
        ["url": "data:text/html,<title>o1</title>o1", "profileId": .string(profile), "background": true]]), origin: .native)
    default: throw ProbeFailure.invalidArgument
    }
    return ["applied": true]
  }

  private static func hiddenPane(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store,
      let model = store.state.windows["w1"], let window = WindowHost.window(id: "w1") else { throw ProbeFailure.notReady }
    let fields = Set(args.keys)
    if action == "expected", fields == ["action"] {
      let ids = model.tabIds.filter { store.state.tabs[$0]?.navigation != nil || store.state.tabs[$0]?.adoptId != nil }
      return ["expected": ids.sorted()]
    }
    try checkAction(window)
    guard model.tabIds.contains("b") else { throw ProbeFailure.tabGone }
    switch action {
    case "zoomFind" where fields == ["action"]:
      _ = try store.dispatch(Command("updateTab", ["b", ["zoom": 1.5]]), origin: .native)
      _ = try store.dispatch(Command("setFind", ["b", ["open": true, "query": "findme"]]), origin: .native)
    case "open" where fields == ["action"]:
      let result = try store.dispatch(Command("newTab", ["w1",
        ["url": "data:text/html,<title>Tab-e</title><p>Tab-e-findme</p>", "background": true]]), origin: .native)
      return ["tabId": value(result.result?.string)]
    case "retitle":
      guard fields == ["action", "tabId"], let id = args["tabId"] as? String, model.tabIds.contains(id) else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("updateTab", [.string(id), ["title": "Retitled"]]), origin: .native)
    default: throw ProbeFailure.invalidArgument
    }
    return ["applied": true]
  }

  private static func recovery(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> [String: Any] {
    let args = request.args
    guard Set(args.keys) == ["action", "tabId"], let action = args["action"] as? String,
      let tabId = args["tabId"] as? String, let store = NativeStoreHandle.store,
      let tab = store.state.tabs[tabId], let window = WindowHost.window(id: tab.windowId) else { throw ProbeFailure.invalidArgument }
    if action == "state" { return RecoveryDriver.state(tabId) }
    try checkAction(window)
    guard let port = URLComponents(string: tab.url)?.port, tab.url == "http://127.0.0.1:\(port)/a" else { throw ProbeFailure.invalidArgument }
    switch action {
    case "move":
      let before = store.state
      _ = try store.dispatch(Command("newTab", [.string(tab.windowId)]), origin: .native)
      let moved = try store.dispatch(Command("moveTabsToWindow", [[.string(tabId)], .null]), origin: .native)
      WindowFixtureProbe.materialize(before: before, after: store.state)
      return ["to": value(moved.result?.string)]
    case "crash", "reload", "zoom", "dismiss", "crashed", "unresponsive":
      guard RecoveryDriver.perform(tabId, action: action) else { throw ProbeFailure.notReady }
    default: throw ProbeFailure.invalidArgument
    }
    return ["applied": true]
  }

  private static func tabControls(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String, let id = args["windowId"] as? String,
      let store = NativeStoreHandle.store, store.state.windows[id] != nil,
      let window = WindowHost.window(id: id), let root = window.contentView else { throw ProbeFailure.windowGone }
    let fields = Set(args.keys).subtracting(["action", "windowId"])
    try checkAction(window)
    if request.command == "tabs.picker" {
      switch action {
      case "state" where fields.isEmpty:
        return try SidebarDriverProbe.tabPickers(id)
      case "searchTabs", "tabSwitcher":
        guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
        return WindowDriver.dispatchMenu(action, argument: nil, windowId: id)
      case "key":
        guard fields == ["key", "keyCode"], let key = args["key"] as? String, key.count == 1,
          let code = args["keyCode"] as? Int, [0, 125, 36, 53].contains(code), key != ":" else { throw ProbeFailure.invalidArgument }
        _ = ACChromeWindowHost.devAction("keys:0:\(key):\(code)", window: window)
      case "click":
        guard fields == ["x", "y", "gap"], let x = args["x"] as? Int, let y = args["y"] as? Int,
          let gap = args["gap"] as? Int, [0, 60, 80].contains(gap), (0..<Int(root.bounds.width)).contains(x),
          (0..<Int(root.bounds.height)).contains(y) else { throw ProbeFailure.invalidArgument }
        _ = ACChromeWindowHost.devAction("mouse:down:\(x),\(y)", window: window)
        if gap == 0 {
          _ = ACChromeWindowHost.devAction("mouse:up:\(x),\(y)", window: window)
        } else {
          DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(gap)) { [weak window] in
            guard let window, window === WindowHost.window(id: id) else { return }
            _ = ACChromeWindowHost.devAction("mouse:up:\(x),\(y)", window: window)
          }
        }
      default: throw ProbeFailure.invalidArgument
      }
      return ["delivered": true]
    }
    switch action {
    case "views", "sample":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return ["rows": TabNumberHintInspection.views(in: root),
        "state": TabNumberHintMonitor.shared.devInput(windowId: id, action: "state", modifiers: 0)]
    case "settings":
      guard fields == ["settings"], let raw = args["settings"] as? [String: Any],
        Set(raw.keys).isSubset(of: ["appearance", "shortcuts", "sidebarIconsOnly", "tabLayout", "showTabNumberHints"])
      else { throw ProbeFailure.invalidArgument }
      let settings = try JSONValue.parse(String(decoding: JSONSerialization.data(withJSONObject: raw), as: UTF8.self))
      _ = try store.dispatch(Command("updateSettings", [settings]), origin: .native)
      return ["applied": true]
    default:
      guard fields == ["modifiers"], let modifiers = args["modifiers"] as? UInt, modifiers <= 0x1fffff,
        ["begin", "end", "state", "flags", "key", "click", "tabKey", "deactivate", "resignKey", "capsLock",
          "queuedCancellation"].contains(action) else { throw ProbeFailure.invalidArgument }
      return TabNumberHintMonitor.shared.devInput(windowId: id, action: action, modifiers: modifiers)
    }
  }

  private static func handoff(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store,
      let source = WindowHost.window(id: "w1") else { throw ProbeFailure.notReady }
    let before = store.state
    let fields = Set(args.keys).subtracting(["action"])
    try checkAction(source)
    if action == "open", fields.isEmpty {
      let result = try store.dispatch(Command("createWindow", [["url": "about:blank"]]), origin: .native)
      WindowFixtureProbe.materialize(before: before, after: store.state)
      return ["id": value(result.result?.string)]
    }
    if action == "replace" {
      guard fields == ["windowId", "third", "copy"], let id = args["windowId"] as? String,
        let third = args["third"] as? String, let copy = args["copy"] as? String,
        before.tabs[third]?.windowId == id, before.tabs[copy]?.windowId == id, let window = WindowHost.window(id: id)
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      _ = try store.dispatch(Command("replaceSplitPane", [.string(third), .string(copy)]), origin: .native)
      return ["applied": true]
    }
    guard let url = args["url"] as? String, let port = URLComponents(string: url)?.port, (1...65535).contains(port),
      url == "http://127.0.0.1:\(port)/pin" else { throw ProbeFailure.invalidArgument }
    func add(_ id: String, _ name: String) throws -> String {
      let result = try store.dispatch(Command("newTab", [.string(id), ["url": .string(url + name), "background": true]]), origin: .native)
      guard let tab = result.result?.string else { throw ProbeFailure.notReady }
      return tab
    }
    if action == "group", fields == ["url"] {
      for tab in ["previous", "source"] {
        guard before.tabs[tab]?.windowId == "w1" else { throw ProbeFailure.tabGone }
        _ = try store.dispatch(Command("activate", [.string(tab)]), origin: .native)
      }
      let result = try store.dispatch(Command("createWindow", [["url": .string(url + "/anchor")]]), origin: .native)
      guard let id = result.result?.string, let first = store.state.activeTabId(id) else { throw ProbeFailure.notReady }
      let second = try add(id, "/first")
      _ = try store.dispatch(Command("groupTabs", [JSONValue([first, second]), ["pinned": true, "name": "Pin"]]), origin: .native)
      WindowFixtureProbe.materialize(before: before, after: store.state)
      return ["windowId": id, "second": second]
    }
    guard action == "split", fields == ["url", "windowId", "second"], let id = args["windowId"] as? String,
      let second = args["second"] as? String, before.tabs[second]?.windowId == id else { throw ProbeFailure.invalidArgument }
    let third = try add(id, "/second")
    _ = try store.dispatch(Command("createSplit", [JSONValue([second, third])]), origin: .native)
    return ["third": third]
  }

  private static func closeDriver(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let fields = Set(args.keys).subtracting(["action"])
    let state = store.state
    switch action {
    case "dock", "activation", "quitState":
      guard fields == ["foreground"], let foreground = args["foreground"] as? Bool else { throw ProbeFailure.invalidArgument }
      return WindowDriver.lifecycle(action, foregroundPolicy: foreground)
    case "retentionWatch", "retentionRead":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return ["warning": value(WindowFixtureProbe.retentionWarning(action == "retentionWatch")),
        "requests": WindowDriver.retentionRequests(reset: action == "retentionWatch")]
    case "strips":
      guard fields.isEmpty, let strips = SolaraCoreTabStrip.allStrips["strips"] as? [[String: Any]] else { throw ProbeFailure.invalidArgument }
      return ["strips": strips]
    case "dragState":
      guard fields == ["windowId"], let id = args["windowId"] as? String, state.windows[id] != nil else { throw ProbeFailure.windowGone }
      return ["state": try SidebarDriverProbe.dragState(id)]
    case "devTools":
      guard fields == ["tabId"], let tab = args["tabId"] as? String, let issuer = PageIssuer.shared,
        let binding = issuer.binding(tabId: tab), let window = state.windows.values.first(where: { $0.tabIds.contains(tab) }),
        let host = WindowHost.window(id: window.id) else { throw ProbeFailure.tabGone }
      try checkAction(host)
      issuer.issue(tabId: tab, identity: binding.identity, command: .showDevTools(nil)) { _ in }
      return ["issued": true]
    case "popupEvents":
      guard fields == ["browserId"], let browser = args["browserId"] as? Int32,
        WindowFixtureProbe.pageRegistrations().contains(where: { (($0["ready"] as? [String: Any])?["browserId"] as? NSNumber)?.int32Value == browser })
      else { throw ProbeFailure.tabGone }
      return ["events": SolaraCoreWebView.devEvents(browserId: browser).filter { $0["name"] as? String == "activateRequest" },
        "number": SolaraCoreWebView.devWindowNumber(browserId: browser)]
    case "newKey", "quitKey", "fileClose", "closeKey":
      guard fields.isEmpty, let window = WindowHost.window(id: "w1") else { throw ProbeFailure.windowGone }
      try checkAction(window)
      if action == "fileClose" || action == "closeKey" {
        window.makeKey()
        window.makeFirstResponder(nil)
      }
      if action == "fileClose" {
        guard let menu = NSApp.mainMenu?.item(withTitle: "File")?.submenu, let item = menu.item(withTitle: "Close Window")
        else { throw ProbeFailure.notReady }
        menu.performActionForItem(at: menu.index(of: item))
        return ["performed": true]
      }
      let key = action == "newKey" ? "n" : action == "closeKey" ? "W" : "q"
      guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: key == "W" ? [.command, .shift] : .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: key == "n" ? 45 : key == "W" ? 13 : 12)
      else { throw ProbeFailure.notReady }
      return ["performed": NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false]
    case "workWindow", "profileWindow", "allowNotifications", "mute":
      guard let window = WindowHost.window(id: "w1") else { throw ProbeFailure.windowGone }
      try checkAction(window)
      if action == "mute" {
        guard fields == ["tabId"], let tab = args["tabId"] as? String, state.tabs[tab]?.windowId == "w1"
        else { throw ProbeFailure.invalidArgument }
        _ = try store.dispatch(Command("setSiteMuted", [.string(tab), true]), origin: .native)
        return ["applied": true]
      }
      let options: JSONValue
      if action == "profileWindow" {
        guard fields == ["profileId"], let profile = args["profileId"] as? String, state.profiles[profile] != nil
        else { throw ProbeFailure.invalidArgument }
        options = ["profileId": .string(profile)]
      } else {
        guard fields == ["origin"], let origin = args["origin"] as? String, let port = URLComponents(string: origin)?.port,
          (1...65535).contains(port), origin == "http://127.0.0.1:\(port)" else { throw ProbeFailure.invalidArgument }
        if action == "allowNotifications" {
          SolaraCoreServices.setSiteSetting("allow", profile: "", origin: origin, type: "notifications")
          return ["applied": true]
        }
        let result = try store.dispatch(Command("createProfile", [["name": "Work"]]), origin: .native)
        guard let profile = result.result?.string else { throw ProbeFailure.notReady }
        options = ["profileId": .string(profile), "url": .string(origin + "/work")]
      }
      let result = try store.dispatch(Command("createWindow", [options]), origin: .native)
      WindowFixtureProbe.materialize(before: state, after: store.state)
      return ["id": value(result.result?.string)]
    case "inventory", "closeObservation", "cancelQuit":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      if action == "cancelQuit" {
        guard let window = WindowHost.window(id: "closing") else { throw ProbeFailure.windowGone }
        try checkAction(window)
      }
      return WindowDriver.lifecycle(action)
    case "littleHotKey", "littleMenuPin":
      guard fields == ["windowId"], let id = args["windowId"] as? String, state.windows[id] != nil else { throw ProbeFailure.invalidArgument }
      WindowFixtureProbe.littleAction(action, id: id)
      return ["ok": true]
    case "little":
      guard fields == ["windowId"], let id = args["windowId"] as? String, !id.isEmpty, id.utf8.count <= 128
      else { throw ProbeFailure.invalidArgument }
      return try WindowFixtureProbe.little(id)
    case "earlyLink":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return SolaraCoreHost.engineInfo.filter { ["earlyLinkWindow", "unclaimedEarlyLinkWindows"].contains($0.key) }
    case "holders":
      guard fields == ["tabId"], let tab = args["tabId"] as? String, state.tabs[tab] != nil,
        let strips = SolaraCoreTabStrip.allStrips["strips"] as? [[String: Any]] else { throw ProbeFailure.invalidArgument }
      let holders = strips.filter { strip in
        (strip["tabs"] as? [[String: Any]])?.contains { $0["key"] as? String == tab } == true
      }
      let owners: [Any] = holders.map { strip in
        guard let number = strip["window"] as? Int else { return NSNull() }
        return value(state.windows.keys.first { WindowHost.window(id: $0)?.windowNumber == number })
      }
      return ["windows": owners]
    case "preview":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return ["preview": DragPreviewRead.snapshot]
    case "filePaths":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return ["paths": (FileDragRead.urls + DownloadDragRead.urls).compactMap { URL(string: $0)?.path }]
    case "chrome":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return ["windows": SolaraCoreHost.chromeWindows]
    case "state":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return ["ids": value(state.windows["closing"]?.tabIds), "successor": value(state.ui.focusedWindowId),
        "undo": state.closedWindows.count, "closedTabs": state.closedTabs.count, "remaining": value(state.windows["successor"]?.tabIds)]
    case "warning":
      guard fields == ["choice"], let choice = args["choice"] as? String, ["hold", "read", "detail", "confirm"].contains(choice)
      else { throw ProbeFailure.invalidArgument }
      return ["value": value(WindowFixtureProbe.closeWarning(choice))]
    case "receipt":
      guard fields == ["tabId"], let tab = args["tabId"] as? String, ["a", "b"].contains(tab) else { throw ProbeFailure.invalidArgument }
      return ["value": value(WindowFixtureProbe.closeReceipt(tab))]
    case "echo":
      guard fields.isEmpty, let window = WindowHost.window(id: "closing") else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      return ["echo": WindowFixtureProbe.closeEcho()]
    case "event":
      guard fields == ["number", "event"], let number = args["number"] as? Int, let event = args["event"] as? String,
        let window = state.windows.keys.compactMap({ WindowHost.window(id: $0) }).first(where: { $0.windowNumber == number })
      else { throw ProbeFailure.invalidArgument }
      if event.hasPrefix("click:") {
        let pair = event.dropFirst(6).split(separator: ",")
        guard pair.count == 2, let x = Double(pair[0]), let y = Double(pair[1]),
          x >= 0, y >= 0, x <= window.frame.width, y <= window.frame.height else { throw ProbeFailure.invalidArgument }
      } else if event.hasPrefix("mouse:") || event.hasPrefix("drag:") {
        let parts = event.split(separator: ":", omittingEmptySubsequences: false)
        let mouse = parts[0] == "mouse"
        guard mouse ? parts.count == 3 && ["down", "up", "dragged", "moved", "otherdown", "otherup"].contains(String(parts[1])) : parts.count == 2,
          let path = parts.last, !path.isEmpty else { throw ProbeFailure.invalidArgument }
        let points = path.split(separator: ";", omittingEmptySubsequences: false)
        guard points.count <= (mouse ? 1 : 128) else { throw ProbeFailure.invalidArgument }
        for point in points {
          let pair = point.split(separator: ",", omittingEmptySubsequences: false)
          guard pair.count == 2 || (mouse && pair.count == 3 && ["1", "2"].contains(String(pair[2]))), pair.allSatisfy({ Double($0).map { abs($0) <= 8192 } == true }) else { throw ProbeFailure.invalidArgument }
        }
      } else if event.hasPrefix("hit:") {
        let point = event.dropFirst(4).split(separator: ",").compactMap { Int($0) }
        guard point.count == 2, event == "hit:\(point[0]),\(point[1])",
          window.frame.size.width > CGFloat(point[0]), window.frame.size.height > CGFloat(point[1]), point.min()! >= 0
        else { throw ProbeFailure.invalidArgument }
      } else {
        guard ["windowDrags", "sendKey:\u{1b}:53", "fakeAppActive:0", "fakeAppActive:1", "winfo", "close-button", "fullScreen", "fakeFullScreen:1", "fakeFullScreen:0", "fakeFullScreen:1:0", "fakeFullScreen:0:0", "ns:front", "fakeFullScreenMs:1200",
          "fakeFullScreenMs:3000", "fakeFullScreenMs:16000"].contains(event) else { throw ProbeFailure.invalidArgument }
      }
      try checkAction(window)
      return ["value": ACChromeWindowHost.devAction(event, window: window) ?? ""]
    case let watch where watch.hasPrefix("watchClose:"):
      let id = String(watch.dropFirst("watchClose:".count))
      guard fields.isEmpty, state.windows[id] != nil else { throw ProbeFailure.invalidArgument }
      return WindowDriver.lifecycle(action)
    default:
      break
    }
    guard let id = args["windowId"] as? String, state.windows[id] != nil,
      let window = WindowHost.window(id: id) else { throw ProbeFailure.windowGone }
    try checkAction(window)
    if action == "privateCloseRow", fields == ["windowId", "tabId"], let tabId = args["tabId"] as? String,
      let model = state.windows[id], model.incognito, model.tabIds == [tabId] {
      return ["frame": SidebarRefusalProbe.row(windowId: id, id: tabId) as Any? ?? NSNull()]
    }
    if action == "selectTab", fields == ["windowId", "position"], let position = args["position"] as? Int, (1...2).contains(position) {
      return WindowDriver.dispatchMenu(action, argument: String(position), windowId: id)
    }
    guard fields == ["windowId"] else { throw ProbeFailure.invalidArgument }
    switch action {
    case "focus":
      _ = try store.dispatch(Command("setFocusedWindow", [.string(id)]), origin: .native)
      return ["applied": true]
    case "newIncognitoWindow", "newWindow", "newLittleSolara", "closeTab":
      return WindowDriver.dispatchMenu(action, argument: nil, windowId: id)
    case "postClose", "postModifiers":
      let close = action == "postClose"
      let types: [NSEvent.EventType] = close ? [.keyDown, .keyUp] : [.flagsChanged]
      for type in types {
        guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: close ? .command : [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
          characters: close ? "w" : "", charactersIgnoringModifiers: close ? "w" : "", isARepeat: false, keyCode: close ? 13 : 59)
        else { throw ProbeFailure.notReady }
        NSApp.postEvent(event, atStart: false)
      }
      return ["posted": true]
    default: throw ProbeFailure.invalidArgument
    }
  }

  private static func updateFixture(
    _ request: ProbeRequest,
    checkGate: @escaping () throws -> Void,
    checkAction: (NSWindow) throws -> Void
  ) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String, let window = WindowHost.window(id: "w1") else {
      throw ProbeFailure.notReady
    }
    let fields = Set(args.keys)
    let updater = AppUpdater.shared
    switch action {
    case "checkMenu", "backgroundCheck":
      guard fields == ["action"], let feed = ProcessInfo.processInfo.environment["SOLARA_UPDATE_FEED_URL"],
        URL(string: feed)?.host == "127.0.0.1",
        let menu = NSApp.mainMenu?.items.first?.submenu,
        let index = menu.items.firstIndex(where: { $0.action == #selector(AppUpdater.checkForUpdates(_:)) && !$0.isHidden })
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      if action == "backgroundCheck" {
        updater.devCheckInBackground()
        return ["started": updater.state["sessionInProgress"] as? Bool == true]
      }
      let stage: String
      switch updater.transfer {
      case .downloading: stage = updater.percent == nil ? "automatic" : "downloading"
      case .failed: stage = "failed"
      default: stage = updater.pendingUpdate == nil ? "other" : "ready"
      }
      menu.performActionForItem(at: index)
      return ["settings": WindowHost.window(id: "settings") != nil, "stage": stage]
    case "state":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      return ["menu": value(WindowDriver.restartToUpdateShown), "count": updater.simulatedInstallRequests,
        "unavailableItems": WindowDriver.unavailableUpdateItemCount,
        "busy": updater.state["sessionInProgress"] as? Bool == true]
    case "frame":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      return PagesRead.viewFrame(windowNumber: window.windowNumber, needle: "SidebarUpdatePill")
    case "simulate":
      guard fields == ["action", "mode"], let mode = args["mode"] as? String,
        ["count", "quit", "clear"].contains(mode) else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      simulatedUpdateMode = mode == "clear" ? nil : mode
      updater.devSimulatePendingUpdate(version: simulatedUpdateMode == nil ? nil : "9.9.9", onInstall: mode)
      return ["applied": true]
    case "quitForUpdate":
      guard fields == ["action"], simulatedUpdateMode == "quit", updater.pendingUpdate?.version == "9.9.9"
      else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      Task { @MainActor in
        try await Task.sleep(for: .milliseconds(200))
        try checkGate()
        guard simulatedUpdateMode == "quit", updater.pendingUpdate?.version == "9.9.9" else { return }
        updater.installPendingUpdate(nil)
      }
      return ["queued": true]
    default:
      throw ProbeFailure.unsupported
    }
  }

  private static func dragCarryFixture(_ request: ProbeRequest) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String, args["windowId"] as? String == "w1",
      let store = NativeStoreHandle.store, let window = WindowHost.window(id: "w1")
    else { throw ProbeFailure.notReady }
    let keys = Set(args.keys)
    let command: String
    if action == "native" {
      guard keys == ["action", "windowId", "body"], let body = args["body"] as? String, body.utf8.count <= 1024
      else { throw ProbeFailure.invalidArgument }
      command = "dragCarry:native:" + body
    } else {
      guard keys == ["action", "windowId"], ["start", "read", "stop"].contains(action)
      else { throw ProbeFailure.invalidArgument }
      command = "dragCarry:" + action
    }
    if action == "start" || action == "stop" {
      if let observation = dragObservation { observation.store.unsubscribe(observation.listener) }
      dragObservation = nil
      dragObservationID = nil
    }
    if action == "start" {
      dragSwitches = []
      let observationID = UUID()
      dragObservationID = observationID
      let listener = store.subscribe { commit in
        guard let profile = commit.state.windows["w1"]?.profileId, let active = commit.state.activeTabId("w1") else { return }
        let time = Date().timeIntervalSince1970 * 1000
        Task { @MainActor in
          guard dragObservationID == observationID, dragSwitches.count < 256,
            dragSwitches.last?["profile"] as? String != profile || dragSwitches.last?["active"] as? String != active
          else { return }
          dragSwitches.append(["time": time, "profile": profile, "active": active])
        }
      }
      dragObservation = (store, listener)
    }
    let result = ACChromeWindowHost.devAction(command, window: window) ?? ""
    return ["result": result, "switches": action == "read" ? dragSwitches : []]
  }

  private static func sidePanelFixture(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> Any {
    let args = request.args
    guard Set(args.keys) == ["action", "windowId", "extensionId"], let action = args["action"] as? String,
      ["open", "close", "toggle", "read"].contains(action), let windowId = args["windowId"] as? String,
      let window = WindowHost.window(id: windowId) else { throw ProbeFailure.invalidArgument }
    let id = args["extensionId"] as? String
    if let id {
      guard panelExtensionIds.contains(id) || NativeStore.safeMode && id.range(of: "^[a-p]{32}$", options: .regularExpression) != nil
      else { throw ProbeFailure.invalidArgument }
    } else if ["open", "toggle"].contains(action) || !(args["extensionId"] is NSNull) {
      throw ProbeFailure.invalidArgument
    }
    if action != "read" { try checkAction(window) }
    return value(SidePanelRead.driverAction(action, windowId: windowId, extensionId: id))
  }

  private static func sidePanelExtension(_ request: ProbeRequest, dataPath: String) async throws -> Any {
    let args = request.args
    let keys = Set(args.keys)
    switch args["action"] as? String {
    case "install":
      guard keys == ["action", "fixture"], let fixture = args["fixture"] as? String,
        ["ext-a", "ext-b", "ext-c"].contains(fixture) else { throw ProbeFailure.invalidArgument }
      let directory = dataPath + "/" + fixture
      guard ProbeFiles.realPath(directory) == directory,
        isPageFixtureFile(directory + "/manifest.json", inside: dataPath) else { throw ProbeFailure.invalidArgument }
      let result = await SidePanelRead.installFixture(directory)
      if let id = result["id"] as? String { panelExtensionIds.insert(id) }
      return result
    case "refresh":
      guard keys == ["action"] else { throw ProbeFailure.invalidArgument }
      return ["ok": await SidePanelRead.refreshFixtures()]
    case "enable":
      guard keys == ["action", "id", "enabled"], let id = args["id"] as? String, panelExtensionIds.contains(id),
        let enabled = args["enabled"] as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID()
      else { throw ProbeFailure.invalidArgument }
      return ["ok": await SidePanelRead.enableFixture(id, enabled: enabled.boolValue)]
    default:
      throw ProbeFailure.unsupported
    }
  }

  private static func workspaceCommands(
    _ request: ProbeRequest,
    checkAction: (NSWindow) throws -> Void
  ) throws -> Any {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let fields = Set(args.keys)
    switch action {
    case "state":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      let state = store.state.stateJSON
      let names = ["windows", "tabs", "groups", "profiles", "profileOrder", "splits", "ui", "windowUi", "selection", "live", "closedWindows", "windowOrder", "parkedPins", "closedTabs", "downloads", "peeks"]
      var view = JSONObject(names.compactMap { name in state[name].map { (name, $0) } })
      let settings = store.state.settings.values
      let keys = ["newTabOpens", "newTabPosition", "showFullUrl", "openLinksInLittleSolara", "allowJavaScriptFromAppleEvents", "appearance",
        "addressBar", "bookmarksBar", "hideToolbarWhileScrolling", "tabLayout", "showSelectionSearch", "warnBeforeClosingTabGroup", "extensionSidePanelWidth"]
      view["settings"] = .object(JSONObject(keys.compactMap { name in settings[name].map { (name, $0) } }))
      view["safeMode"] = .bool(NativeStore.safeMode)
      return try JSONSerialization.jsonObject(with: Data(JSONValue.object(view).text().utf8))
    case "dispatch":
      guard fields == ["action", "method", "args"], let method = args["method"] as? String,
        ["removeTabFromSplit", "moveTab", "placeTabs", "updateProfile", "setDownloadsOpen", "openPeek", "closePeek", "peekToTab", "updateTab", "setSelection", "activate", "closeTab", "updateSettings", "newTab", "createSplit", "separateSplit", "setFind", "updateSplit", "toggleSidebar",
          "togglePin", "switchProfile", "createGroup", "updateGroup", "navigate", "pinTabs", "newTileFolder", "closeTabs", "openPanel", "closePanel", "createWindow", "toggleTabLayout", "closeWindow", "deleteProfile", "createProfile",
          "moveTabsToWindow", "moveTabToProfile", "groupTabs", "setFocusedWindow", "reorderProfiles"].contains(method),
        let raw = args["args"] as? [Any], raw.count <= 4,
        let input = try JSONValue.parse(String(decoding: JSONSerialization.data(withJSONObject: raw), as: UTF8.self)).array,
        let window = store.state.windowOrder.compactMap({ WindowHost.window(id: $0) }).first else { throw ProbeFailure.invalidArgument }
      try checkAction(window)
      if method == "updateSettings" {
        guard let settings = input.first?.object, settings.keys.allSatisfy({ ["littleSolaraGestures", "littleSolaraGlobalShortcut", "shortcuts", "extendWebsiteColor", "newTabOpens", "newTabPosition", "warnBeforeQuitting", "pinnedLinkTarget", "warnBeforeClosingWindow", "restoreSession", "warnBeforeClosingLastTab", "warnBeforeMovingTabsToProfile", "appearance", "hideToolbarWhileScrolling", "sidebarIconsOnly", "addressBar", "sidebarMediaControls", "openLinksInLittleSolara", "loadAllProfilesAtLaunch", "tabLayout"].contains($0) })
        else { throw ProbeFailure.invalidArgument }
      }
      let before = store.state
      let result = try store.dispatch(Command(method, input), origin: .native)
      if before.windowOrder != store.state.windowOrder { WindowFixtureProbe.materialize(before: before, after: store.state) }
      return ["result": try JSONSerialization.jsonObject(with: Data((result.result ?? .null).text().utf8), options: .fragmentsAllowed)]
    case "menuRows":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      guard let menu = NSApp.mainMenu?.items.first(where: { $0.title == "View" })?.submenu else { throw ProbeFailure.notReady }
      func rows(_ menu: NSMenu) -> [[String: Any]] {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        return menu.items.map { item in
          var row: [String: Any] = ["title": item.title, "checked": item.state == .on]
          if let submenu = item.submenu { row["items"] = rows(submenu) }
          return row
        }
      }
      return rows(menu)
    case "menu":
      let commands = ["toggleFullUrl", "toggleOpenLinksInLittleSolara", "toggleJavaScriptFromAppleEvents", "setAppearance",
        "toggleAddressBar", "toggleBookmarksBar", "setBookmarksBar", "downloads", "toggleTabLayout", "toggleSidebar",
        "focusNextPane", "focusPreviousPane", "closeWindow", "bookmarkAllTabs", "showOnboarding"]
      let argument = args["argument"] as? String
      guard fields == ["action", "command", "windowId", "argument"], let command = args["command"] as? String,
        commands.contains(command), let id = args["windowId"] as? String,
        args["argument"] is NSNull || argument.map({ $0.utf8.count <= 32 }) == true
      else { throw ProbeFailure.invalidArgument }
      if !id.isEmpty && id != "settings" {
        guard store.state.windows[id] != nil, let window = WindowHost.window(id: id) else { throw ProbeFailure.windowGone }
        try checkAction(window)
      } else if let id = store.state.ui.focusedWindowId, let window = WindowHost.window(id: id) {
        try checkAction(window)
      }
      return WindowDriver.dispatchMenu(command, argument: argument, windowId: id)
    default:
      throw ProbeFailure.unsupported
    }
  }

  private static func quitFixture(_ request: ProbeRequest, checkGate: @escaping () throws -> Void) throws -> Any {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let fields = Set(args.keys)
    switch action {
    case "state":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      let state = store.state.stateJSON
      let view: JSONObject = ["downloads": state["downloads"] ?? [], "tabs": state["tabs"] ?? [:],
        "live": state["live"] ?? [:], "settings": ["searchEngine": store.state.settings["searchEngine"] ?? .null]]
      return try JSONSerialization.jsonObject(with: Data(JSONValue.object(view).text().utf8))
    case "cancelQuit", "cancelDownloadQuit", "approveDownloadQuit", "holdQuitSaveRecovery", "quitState":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      return WindowDriver.lifecycle(action)
    case "holdReports":
      guard fields == ["action"], store.state.tabs["a"] != nil else { throw ProbeFailure.invalidArgument }
      return ["requested": QuitDriver.holdPageReports(tabId: "a", milliseconds: 1500)]
    case "request":
      guard fields == ["action", "source"], let source = args["source"] as? String, ["menu", "key"].contains(source),
        let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { menu in
          menu.items.contains { $0.action.map(NSStringFromSelector) == "quit:" }
        }),
        let index = menu.items.firstIndex(where: { $0.action.map(NSStringFromSelector) == "quit:" }),
        let window = WindowHost.window(id: "w1") else { throw ProbeFailure.invalidArgument }
      let item = menu.items[index]
      let key = item.keyEquivalent
      guard key == "q" else { throw ProbeFailure.notReady }
      if source == "menu" {
        menu.performActionForItem(at: index)
        return ["requested": true, "key": key]
      }
      guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 12)
      else { throw ProbeFailure.notReady }
      return ["requested": NSApp.mainMenu?.performKeyEquivalent(with: event) == true]
    case "blockSaveFixture":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("updateSettings", [["searchEngine": "duckduckgo"]]), origin: .native)
      return ["applied": true]
    case "writeDocuments":
      guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
      try DocumentStore.write("sync.json", #"{"quitTest":"sync"}"#)
      try DocumentStore.write("history.json", #"{"quitTest":"history"}"#)
      return ["applied": true]
    case "waitForQuitSave", "discardQuitSave":
      let download: JSONValue?
      if action == "discardQuitSave" {
        guard fields == ["action", "id", "url", "startTime"], let id = args["id"] as? String,
          UUID(uuidString: id) != nil, let url = args["url"] as? String, let address = URLComponents(string: url),
          address.scheme == "http", address.host == "127.0.0.1", address.port != nil, address.path == "/",
          address.user == nil, address.password == nil, let start = number(args["startTime"])
        else { throw ProbeFailure.invalidArgument }
        download = ["id": .string(id), "state": "finished", "url": .string(url), "profile": "", "startTime": .number(start)]
      } else {
        guard fields == ["action"] else { throw ProbeFailure.invalidArgument }
        download = nil
      }
      Task { @MainActor in
        try await Task.sleep(for: .milliseconds(100))
        try checkGate()
        if let download {
          _ = try store.dispatch([Command("updateSettings", [["searchEngine": "brave"]]),
            Command("upsertDownload", [download])], origin: .native)
        }
        _ = WindowDriver.lifecycle(action == "waitForQuitSave" ? action : "quitWithoutSaving")
      }
      return ["queued": true]
    default:
      throw ProbeFailure.unsupported
    }
  }

  private static func layoutFixture(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> Any {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let fields = Set(args.keys).subtracting(["action"])
    switch action {
    case "registrations":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return WindowFixtureProbe.pageRegistrations()
    case "resetNativeWork":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      NativeWorkCounters.reset()
      return NativeWorkCounters.snapshot()
    case "nativeWork":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return NativeWorkCounters.snapshot()
    case "inventory":
      guard fields.isEmpty else { throw ProbeFailure.invalidArgument }
      return WindowDriver.lifecycle("inventory")
    default:
      break
    }
    guard let id = args["windowId"] as? String, !id.isEmpty, id.utf8.count <= 128 else { throw ProbeFailure.invalidArgument }
    let keys = fields.subtracting(["windowId"])
    if action == "generation" {
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      return ["generation": WindowFixtureProbe.generation(id), "present": store.state.windows[id] != nil]
    }
    guard let model = store.state.windows[id], let window = WindowHost.window(id: id) else { throw ProbeFailure.windowGone }
    if action == "describe" {
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      guard let layout = WindowFixtureProbe.presentation(id) else { throw ProbeFailure.notReady }
      return layout
    }
    if action == "confirmSheet" {
      guard keys == ["sheetWindow"], let sheet = window.attachedSheet,
        args["sheetWindow"] as? Int == sheet.windowNumber else { throw ProbeFailure.notReady }
      _ = ACChromeWindowHost.devAction("keys:0:\u{d}:36", window: sheet)
      return ["delivered": true]
    }
    try checkAction(window)
    switch action {
    case "toolbarScroll", "toolbarNavigation", "stripHost":
      guard keys == ["tabId"], let tabId = args["tabId"] as? String, ["a", "b", "c"].contains(tabId),
        let tab = store.state.tabs[tabId], tab.windowId == id else { throw ProbeFailure.invalidArgument }
      if action == "stripHost" { return ["host": value(WindowFixtureProbe.stripHost(id, tabId: tabId))] }
      return ["accepted": WindowFixtureProbe.toolbarEvent(tabId, scroll: action == "toolbarScroll",
        url: tabId == "c" ? "https://example.net/c" : tab.url, title: tab.title)]
    case "profileForm":
      if keys.isEmpty {
        WindowFixtureProbe.openProfileForm(id, store: store)
      } else {
        guard keys == ["staleShare"], args["staleShare"] as? Bool == true,
          store.state.profiles["p-retired"] != nil else { throw ProbeFailure.invalidArgument }
        WindowFixtureProbe.openProfileForm(id, store: store, name: "Shared After Delete", shareWith: "p-retired")
      }
    case "splitGeometry":
      guard keys == ["splitId", "sizes"], let splitId = args["splitId"] as? String,
        let split = store.state.splits[splitId], split.tabIds.allSatisfy(model.tabIds.contains),
        let raw = args["sizes"] as? [Any], raw.count == 2,
        let first = number(raw[0]), let second = number(raw[1]), first > 0, second > 0, abs(first + second - 1) < 0.0001
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch([Command("updateSplit", [.string(splitId), ["sizes": .array([.number(first), .number(second)])]]),
        Command("toggleSplitOrientation", [.string(splitId)])], origin: .native)
    case "settings":
      guard keys == ["settings"], let raw = args["settings"] as? [String: Any], !raw.isEmpty,
        Set(raw.keys).isSubset(of: ["sidebarIconsOnly", "tabLayout", "addressBar", "hideToolbarWhileScrolling", "bookmarksBar", "extensionSidePanelWidth"])
      else { throw ProbeFailure.invalidArgument }
      let settings = try JSONValue.parse(String(decoding: JSONSerialization.data(withJSONObject: raw), as: UTF8.self))
      for key in ["sidebarIconsOnly", "hideToolbarWhileScrolling"] where raw[key] != nil {
        guard settings[key]?.bool != nil else { throw ProbeFailure.invalidArgument }
      }
      if raw["tabLayout"] != nil, !["sidebar", "top"].contains(settings["tabLayout"]?.string ?? "") { throw ProbeFailure.invalidArgument }
      if raw["addressBar"] != nil, !["sidebar", "toolbar"].contains(settings["addressBar"]?.string ?? "") { throw ProbeFailure.invalidArgument }
      if raw["bookmarksBar"] != nil, settings["bookmarksBar"]?.string != "always" { throw ProbeFailure.invalidArgument }
      if raw["extensionSidePanelWidth"] != nil, settings["extensionSidePanelWidth"]?.number != 360 { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("updateSettings", [settings]), origin: .native)
    case "toggleSidebar":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("toggleSidebar", [.string(id)]), origin: .native)
    case "stripPeek":
      guard keys == ["visible"], let visible = args["visible"] as? NSNumber,
        CFGetTypeID(visible) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      WindowFixtureProbe.stripPeek(id, visible: visible.boolValue)
    case "focusPage":
      guard keys == ["tabId"], let tabId = args["tabId"] as? String,
        store.state.activeTabId(id) == tabId || store.state.peeks[id]?.tabId == tabId
      else { throw ProbeFailure.invalidArgument }
      return ["focused": WindowFixtureProbe.focusPage(tabId)]
    case "fullscreenState":
      guard keys.isEmpty, let state = ACChromeWindowHost.devAction("fullScreen", window: window)
      else { throw ProbeFailure.notReady }
      return try JSONSerialization.jsonObject(with: Data(state.utf8))
    case "simulateSpaces":
      guard keys == ["entered"], let entered = args["entered"] as? NSNumber,
        CFGetTypeID(entered) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      _ = ACChromeWindowHost.devAction("fakeFullScreen:\(entered.boolValue ? 1 : 0):1200", window: window)
    case "resize":
      guard keys == ["wide"], let wide = args["wide"] as? NSNumber,
        CFGetTypeID(wide) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      let width = wide.boolValue ? 1280 : 1140
      _ = try store.dispatch(Command("setWindowFrame", [.string(id), [80, 80, .number(Double(width)), 780]]), origin: .native)
    case "openPeek":
      guard keys == ["tabId", "url"], let tabId = args["tabId"] as? String, model.tabIds.contains(tabId),
        let url = args["url"] as? String, let address = URLComponents(string: url), address.scheme == "http",
        address.host == "127.0.0.1", address.port != nil, address.path == "/peek", address.user == nil, address.password == nil
      else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("openPeek", [.string(tabId), .string(url)]), origin: .native)
      return ["id": value(result.result?.string)]
    case "closePeek":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("closePeek", [.string(id)]), origin: .native)
    case "openPanel", "closePanel":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command(action, [.string(id)]), origin: .native)
    case "closeFields":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      let find = model.tabIds.map { Command("setFind", [.string($0), ["open": false]]) }
      _ = try store.dispatch([Command("closePanel", [.string(id)])] + find, origin: .native)
    case "closeButton":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      _ = ACChromeWindowHost.devAction("close-button", window: window)
    case "reopen":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      return WindowDriver.lifecycle("dock", foregroundPolicy: true)
    case "create":
      guard keys.isEmpty, store.state.windows.count == 1 else { throw ProbeFailure.invalidArgument }
      let previous = store.state
      let created = try store.dispatch(Command("createWindow", [["background": true, "url": "about:blank"]]), origin: .native)
      WindowFixtureProbe.materialize(before: previous, after: store.state)
      return ["id": value(created.result?.string)]
    case "createPanelRefusalWindow":
      guard keys == ["kind", "url"], let kind = args["kind"] as? String, ["private", "little"].contains(kind),
        let url = args["url"] as? String, let address = URLComponents(string: url),
        address.scheme == "http", address.host == "127.0.0.1", address.port != nil, address.path == "/" + kind,
        address.user == nil, address.password == nil else { throw ProbeFailure.invalidArgument }
      let previous = store.state
      let options: JSONValue = ["incognito": .bool(kind == "private"), "small": .bool(kind == "little"), "url": .string(url)]
      let created = try store.dispatch(Command("createWindow", [options]), origin: .native)
      WindowFixtureProbe.materialize(before: previous, after: store.state)
      return ["id": value(created.result?.string)]
    default:
      throw ProbeFailure.unsupported
    }
    return ["applied": true]
  }

  private static func pageInspection(_ request: ProbeRequest, dataPath: String, checkAction: (NSWindow) throws -> Void) throws -> Any {
    let args = request.args
    guard let action = args["action"] as? String else { throw ProbeFailure.invalidArgument }
    let keys = Set(args.keys).subtracting(["action"])
    if action == "popups" || action == "popup" {
      if action == "popups" {
        guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
        let native = NSApp.windows.compactMap { window -> Int? in
          guard window.windowNumber > 0,
            ACChromeWindowHost.devAction("popupPage", window: window)?.hasPrefix("{") == true
          else { return nil }
          return window.windowNumber
        }
        return ["windows": native]
      }
      guard keys == ["number"], let number = args["number"] as? Int, number > 0,
        let window = NSApp.window(withWindowNumber: number),
        let page = ACChromeWindowHost.devAction("popupPage", window: window), page.hasPrefix("{")
      else { throw ProbeFailure.windowGone }
      try checkAction(window)
      let pixels = ACChromeWindowHost.devAction("popupPixels", window: window) ?? "{}"
      return ["page": try JSONSerialization.jsonObject(with: Data(page.utf8)),
        "pixels": try JSONSerialization.jsonObject(with: Data(pixels.utf8))]
    }
    let required: [String: Set<String>] = [
      "anchors": [], "split": ["tabs"], "separate": [], "fullscreen": ["tabId", "entered"],
      "downloads": [], "downloadHover": [], "hoverSweep": ["area"], "seedDownloads": [], "downloadsOpen": ["open"],
      "addressBar": ["placement"], "rightClick": ["x", "y"], "tour": [],
    ]
    guard required[action] == keys.subtracting(["windowId"]),
      let id = args["windowId"] as? String, let store = NativeStoreHandle.store,
      let model = store.state.windows[id], let window = WindowHost.window(id: id)
    else { throw ProbeFailure.invalidArgument }
    switch action {
    case "anchors": return PageInspectionProbe.anchors(id)
    case "downloads": return Self.value(PageInspectionProbe.downloads(id))
    default: try checkAction(window)
    }
    switch action {
    case "split":
      guard let tabs = args["tabs"] as? [String], tabs.count == 2, Set(tabs).count == 2,
        tabs.allSatisfy(model.tabIds.contains) else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("createSplit", [JSONValue(tabs)]), origin: .native)
      _ = try store.dispatch(Command("activate", [.string(tabs[0])]), origin: .native)
      return ["id": Self.value(result.result?.string)]
    case "separate":
      guard let split = Splits.splitOf(store.state, store.state.activeTabId(id)) else { throw ProbeFailure.notReady }
      _ = try store.dispatch(Command("separateSplit", [.string(split.id)]), origin: .native)
      return ["separated": true]
    case "fullscreen":
      guard let tabId = args["tabId"] as? String, model.tabIds.contains(tabId), let entered = args["entered"] as? NSNumber,
        CFGetTypeID(entered) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      return ["accepted": PageInspectionProbe.fullscreen(tabId, entered.boolValue)]
    case "downloadHover": return try PageInspectionProbe.downloadHoverShifts()
    case "hoverSweep":
      guard let area = args["area"] as? String, ["sidebar", "topStrip"].contains(area)
      else { throw ProbeFailure.invalidArgument }
      guard let result = try PageInspectionProbe.hoverSweep(id, area: area) else { throw ProbeFailure.notReady }
      return result
    case "seedDownloads":
      for (index, name) in ["one.zip", "two.pdf"].enumerated() {
        let path = dataPath + "/" + name
        guard Self.isPageFixtureFile(path, inside: dataPath) else { throw ProbeFailure.invalidArgument }
        let record: JSONValue = ["id": .string("dl-\(index)"), "url": .string("https://example.com/\(index)"),
          "filename": .string(name), "path": .string(path), "state": "finished", "paused": false,
          "received": 10, "total": 10, "speed": 0, "mimeType": "application/zip"]
        _ = try store.dispatch(Command("upsertDownload", [record]), origin: .native)
      }
      return ["seeded": true]
    case "downloadsOpen":
      guard let open = args["open"] as? NSNumber, CFGetTypeID(open) == CFBooleanGetTypeID()
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("setDownloadsOpen", [.string(id), .bool(open.boolValue)]), origin: .native)
      return ["applied": true]
    case "addressBar":
      guard let placement = args["placement"] as? String, ["toolbar", "sidebar"].contains(placement)
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("updateSettings", [["addressBar": .string(placement)]]), origin: .native)
      return ["applied": true]
    case "rightClick":
      guard let x = Self.number(args["x"]), let y = Self.number(args["y"]), let bounds = window.contentView?.superview?.bounds,
        x >= 0, y >= 0, x < bounds.width, y < bounds.height else { throw ProbeFailure.invalidArgument }
      let response = ACChromeWindowHost.devAction("click:\(x),\(y),right", window: window) ?? ""
      return ["delivered": !response.isEmpty]
    case "tour": return ["started": PageInspectionProbe.tour(id)]
    default: throw ProbeFailure.unsupported
    }
  }

  private static func isPageFixtureFile(_ path: String, inside root: String) -> Bool {
    ProbeFiles.realPath(path) == path && path.hasPrefix(root + "/") &&
      (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeRegular
  }


  private static var sidebarSample: (id: String, window: String, data: Data)?

  private static func sidebarDriver(_ request: ProbeRequest, checkAction: (NSWindow) throws -> Void) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String else { throw ProbeFailure.invalidArgument }
    let fields: [String: Set<String>] = [
      "railState": [], "railHits": ["number"], "railDrag": ["number", "y"],
      "scroll": ["y"], "escapeDrag": [], "rename": ["tabId"], "renameState": [], "typeRename": [], "rowState": [],
      "pressRow": ["tabId"], "collapseFixture": ["collapsed"], "pinRows": ["tabIds", "pinned"], "unpinRow": ["tabId"], "dragPath": ["steps"],
      "pickerState": [], "pickerOpen": ["kind", "id"], "pickerInput": ["input"], "pickerGroup": [],
      "realization": [], "samplePage": ["sample", "offset"], "motion": [], "startDragProbe": [], "bulk": ["operation"], "pointer": ["x", "y"],
      "group": ["name"], "card": ["groupId"], "select": ["active", "selection"],
      "pinTile": ["tabId"], "pins": [], "pinPalette": [], "edge": ["x", "y"], "edgeActive": ["active"],
      "createWindow": [], "closeWindow": [], "closeSidebar": [], "edgeStats": ["reset"],
      "simulateActiveClicks": [], "hit": ["x", "y"], "firstMouse": ["x", "y"], "accessibility": ["x", "y"], "mouse": ["x", "y", "event", "count"],
      "fileDrag": ["x", "y", "phase", "url"], "contextMenu": ["x", "y", "choice"],
      "groupCounters": [], "createGroup": ["name", "tabIds"], "folderFixture": ["batch"], "openFixtureTab": ["name"],
    ]
    let keys = Set(args.keys).subtracting(["action", "windowId"])
    guard fields[action] == keys, let id = args["windowId"] as? String,
      let store = NativeStoreHandle.store else { throw ProbeFailure.invalidArgument }
    let before = store.state
    if action == "edgeStats" {
      guard let flag = args["reset"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      return SidebarEdgeDriverRead.stats(reset: flag.boolValue)
    }
    guard let model = before.windows[id], let window = WindowHost.window(id: id) else { throw ProbeFailure.windowGone }
    func tab(_ candidate: Any?) throws -> String {
      guard let tabId = candidate as? String, model.tabIds.contains(tabId) else { throw ProbeFailure.tabGone }
      return tabId
    }
    func page(_ sample: String, _ data: Data, _ offset: Int) -> [String: Any] {
      let bytes = data.dropFirst(offset).prefix(42000)
      return ["sample": sample, "length": data.count, "bytes": bytes.base64EncodedString()]
    }
    func sample(_ result: [String: Any]) throws -> [String: Any] {
      let data = try JSONSerialization.data(withJSONObject: result)
      guard data.count > 60000 else { return result }
      guard data.count <= 4_194_304 else { throw ProbeFailure.oversized }
      let token = UUID().uuidString
      sidebarSample = (token, id, data)
      return page(token, data, 0)
    }
    switch action {
    case "railState":
      let popovers = NSApp.windows.filter { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }
      return ["iconsOnly": model.effectiveSidebarIconsOnly(before.settings),
        "width": value(before.settings["sidebarWidth"]?.number), "ids": model.tabIds,
        "closed": before.closedTabs.map(\.id), "popovers": popovers.map(\.windowNumber)]
    case "samplePage":
      guard let current = sidebarSample, current.window == id, args["sample"] as? String == current.id,
        let offset = args["offset"] as? Int, current.data.indices.contains(offset) else { throw ProbeFailure.invalidArgument }
      return page(current.id, current.data, offset)
    case "rowState":
      let tabs: [[String: String]] = model.tabIds.compactMap { tabId in
        guard let tab = before.tabs[tabId] else { return nil }
        return ["id": tabId, "label": tab.customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? tab.title, "profileId": tab.profileId]
      }
      return try sample(["tabs": tabs, "active": value(before.activeTabId(id)), "selection": before.selection[id]?.ids ?? []])
    case "renameState":
      guard let tab = before.tabs["t1"], tab.windowId == id else { throw ProbeFailure.tabGone }
      return ["rev": store.snapshot.rev, "active": NativeStoreHandle.ownsWorkspace, "frozen": NativeStoreHandle.frozen,
        "editing": value(SidebarRefusalProbe.renaming(windowId: id)), "id": tab.id, "customTitle": value(tab.customTitle)]
    case "pickerState":
      return try SidebarDriverProbe.pickerState(id)
    case "realization":
      guard let data = SidebarDriverProbe.realization(id) else { throw ProbeFailure.notReady }
      return try sample(data)
    case "motion":
      guard let data = try SidebarDriverProbe.motion(id) else { throw ProbeFailure.notReady }
      let list = model.tabIds
      let rows = list.map { ["id": $0, "f": Self.value(SidebarRefusalProbe.row(windowId: id, id: $0))] }
      return ["list": list, "rows": rows, "motion": data]
    case "pins":
      return ["rows": model.tabIds.filter { before.tabs[$0]?.pinned == true && before.tabs[$0]?.pinnedAsRow == true },
        "pinned": model.tabIds.filter { before.tabs[$0]?.pinned == true },
        "list": model.tabIds.filter { before.tabs[$0]?.pinned == false },
        "group": Self.value(before.groups["g"]?.tabIds), "active": Self.value(before.activeTabId(id)),
        "selection": before.selection[id]?.ids ?? []]
    case "groupCounters":
      return ["actions": SidebarDriverProbe.groupActions, "menus": SidebarDriverProbe.groupMenus]
    default: try checkAction(window)
    }
    switch action {
    case "railHits", "railDrag":
      guard let number = args["number"] as? Int, let popover = NSApp.window(withWindowNumber: number), popover.isVisible,
        String(describing: type(of: popover)).contains("Popover") else { throw ProbeFailure.windowGone }
      if action == "railHits" {
        return ["hits": stride(from: 0, to: 300, by: 2).map { ACChromeWindowHost.devAction("hit:80,\($0)", window: popover) ?? "" }]
      }
      guard let y = args["y"] as? Int, (0..<300).contains(y) else { throw ProbeFailure.invalidArgument }
      for step in ["down:80", "dragged:72", "dragged:60"] {
        _ = ACChromeWindowHost.devAction("mouse:\(step),\(y)", window: popover)
      }
    case "scroll":
      guard let y = number(args["y"]), (0...1000000).contains(y), SidebarDriverProbe.scroll(id, y: y)
      else { throw ProbeFailure.invalidArgument }
    case "escapeDrag":
      SidebarDriverProbe.escapeDrag()
    case "rename":
      return ["accepted": SidebarDriverProbe.rename(id, tabId: try tab(args["tabId"]))]
    case "typeRename":
      guard SidebarRefusalProbe.renaming(windowId: id) == "t1" else { throw ProbeFailure.notReady }
      _ = ACChromeWindowHost.devAction("type:Recycled rename", window: window)
    case "pressRow":
      return ["performed": SidebarDriverProbe.pressRow(id, tabId: try tab(args["tabId"]))]
    case "collapseFixture":
      guard let collapsed = args["collapsed"] as? Bool, before.groups["g1"]?.windowId == id else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("updateGroup", ["g1", ["collapsed": .bool(collapsed)]]), origin: .native)
    case "pinRows":
      guard let ids = args["tabIds"] as? [String], (1...32).contains(ids.count), ids.allSatisfy(model.tabIds.contains),
        let pinned = args["pinned"] as? Bool else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("pinTabs", [JSONValue(ids), .bool(pinned)]), origin: .native)
    case "unpinRow":
      let item = try tab(args["tabId"])
      _ = try store.dispatch(Command("placeTabs", [[.string(item)], ["pinned": false, "beforeId": .null]]), origin: .native)
    case "dragPath":
      guard let steps = args["steps"] as? [[Int]], (2...32).contains(steps.count),
        steps.allSatisfy({ $0.count == 2 && (0..<Int(window.frame.width)).contains($0[0]) && (0..<Int(window.frame.height)).contains($0[1]) })
      else { throw ProbeFailure.invalidArgument }
      let path = steps.map { "\($0[0]),\($0[1])" }.joined(separator: ";")
      _ = ACChromeWindowHost.devAction("drag:" + path, window: window)
    case "pickerOpen":
      guard let kind = args["kind"] as? String, let item = args["id"] as? String,
        (kind == "tab" && model.tabIds.contains(item)) || (kind == "group" && before.groups[item]?.windowId == id)
      else { throw ProbeFailure.invalidArgument }
      SidebarDriverProbe.pickerOpen(id, kind: kind, id: item)
    case "pickerInput":
      guard let input = args["input"] as? String, input.utf8.count <= 128,
        ["down", "right", "return", "escape"].contains(input) || input.hasPrefix("section:") || input.hasPrefix("type:")
      else { throw ProbeFailure.invalidArgument }
      SidebarDriverProbe.pickerInput(id, input: input)
    case "pickerGroup":
      guard ["t5", "t6"].allSatisfy(model.tabIds.contains) else { throw ProbeFailure.tabGone }
      let result = try store.dispatch(Command("groupTabs", [["t5", "t6"]]), origin: .native)
      return ["id": value(result.result?.string)]
    case "simulateActiveClicks":
      _ = ACChromeWindowHost.devAction("fakeActiveClicks", window: window)
    case "startDragProbe":
      guard SidebarDriverProbe.startDragProbe(id) else { throw ProbeFailure.notReady }
    case "hit", "firstMouse", "accessibility", "mouse", "fileDrag", "contextMenu":
      guard let x = Self.number(args["x"]), let y = Self.number(args["y"]), let bounds = window.contentView?.superview?.bounds,
        x >= 0, y >= 0, x < bounds.width, y < bounds.height else { throw ProbeFailure.invalidArgument }
      switch action {
      case "hit":
        return ["hit": ACChromeWindowHost.devAction("hit:\(x),\(y)", window: window) ?? ""]
      case "firstMouse":
        guard Set(args.keys) == ["action", "windowId", "x", "y"] else { throw ProbeFailure.invalidArgument }
        return ["result": ACChromeWindowHost.devAction("firstMouse:\(x),\(y)", window: window) ?? ""]
      case "accessibility":
        return ["label": ACChromeWindowHost.devAction("ax:\(x),\(y)", window: window) ?? ""]
      case "mouse":
        guard let event = args["event"] as? String, ["moved", "down", "dragged", "up"].contains(event),
          let count = args["count"] as? Int, (1...2).contains(count) else { throw ProbeFailure.invalidArgument }
        return ["result": ACChromeWindowHost.devAction("mouse:\(event):\(x),\(y),\(count)", window: window) ?? ""]
      case "fileDrag":
        guard let phase = args["phase"] as? String, ["move", "drop"].contains(phase),
          args["url"] is NSNull || ["https://example.com/refused-drop", "https://example.com/safe-mode-drop"].contains(args["url"] as? String ?? "")
        else { throw ProbeFailure.invalidArgument }
        let payload = (args["url"] as? String).map { ["urls": [$0]] } ?? [:]
        return ["result": FileDragRead.perform(windowId: id, action: phase, x: x, y: y, payload: payload)]
      default:
        let choice = args["choice"] as? String
        guard args["choice"] is NSNull || choice.map(["collapse", "ungroup"].contains) == true
        else { throw ProbeFailure.invalidArgument }
        let result = ContextMenuProbe.capture(choice: choice) {
          let point = NSPoint(x: x, y: bounds.height - y)
          for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
              context: nil, eventNumber: 0, clickCount: 1, pressure: type == .rightMouseDown ? 1 : 0)
            else { return false }
            window.sendEvent(event)
          }
          return true
        }
        return result ?? [:]
      }
    case "folderFixture":
      guard Set(args.keys) == ["action", "windowId", "batch"],
        let batch = args["batch"] as? String, ["first", "second"].contains(batch),
        NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen else { throw ProbeFailure.invalidArgument }
      var ids: [String] = []
      for name in (batch == "first" ? ["one", "two", "three"] : ["four", "five", "six"]) {
        let url = "data:text/html,<title>\(name)</title>\(name)"
        let tab = try store.dispatch(Command("newTab", [.string(id), ["url": .string(url), "background": true]]), origin: .native)
        guard let tabId = tab.result?.string else { throw ProbeFailure.notReady }
        ids.append(tabId)
      }
      _ = try store.dispatch(Command("pinTabs", [JSONValue(ids), true]), origin: .native)
      let result = try store.dispatch(Command("newTileFolder", [JSONValue(ids)]), origin: .native)
      guard let folderId = result.result?.string else { throw ProbeFailure.notReady }
      return ["ids": ids, "folderId": folderId]
    case "openFixtureTab":
      guard let name = args["name"] as? String, ["a", "b", "c", "d"].contains(name),
        NativeStore.safeMode else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("newTab", [.string(id),
        ["url": .string("data:text/html,<title>\(name)</title>\(name)"), "background": true]]), origin: .native)
      return ["id": value(result.result?.string)]
    case "createGroup":
      guard let name = args["name"] as? String, ["Work", "Menu", "Gone", "Solo", "Private", "Pinned",
        "Strip", "Loose", "Doomed", "Marked"].contains(name),
        let ids = args["tabIds"] as? [String], (1...2).contains(ids.count), Set(ids).count == ids.count,
        ids.allSatisfy(model.tabIds.contains) else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("createGroup", [JSONValue(ids), ["name": .string(name)]]), origin: .native)
      return ["id": value(result.result?.string)]
    case "bulk":
      let commands: [Command]
      switch args["operation"] as? String {
      case "duplicate":
        commands = model.tabIds.dropFirst(2).prefix(8).map { Command("duplicateTab", [.string($0)]) }
      case "open":
        commands = (0..<8).map { index in
          Command("newTab", [.string(id), ["url": .string("https://example.com/?new\(index)"), "background": true]])
        }
      case "close":
        commands = model.tabIds.dropFirst(3).prefix(12).enumerated().compactMap { index, tab in
          index % 2 == 0 ? Command("closeTab", [.string(tab)]) : nil
        }
      default: throw ProbeFailure.invalidArgument
      }
      _ = try store.dispatch(commands, origin: .native)
    case "pointer", "edge":
      if action == "edge", args["x"] is NSNull, args["y"] is NSNull {
        SidebarEdgeDriverRead.pointer(window: window, point: nil)
        break
      }
      guard let x = Self.number(args["x"]), let y = Self.number(args["y"]),
        x >= -24, x <= window.frame.width + 24, y >= 0, y < window.frame.height else { throw ProbeFailure.invalidArgument }
      if action == "edge" {
        SidebarEdgeDriverRead.pointer(window: window, point: NSPoint(x: x, y: y))
      } else if !SidebarDriverProbe.pointer(window, x: x, y: y) {
        throw ProbeFailure.notReady
      }
    case "edgeActive":
      if args["active"] is NSNull {
        SidebarEdgeDriverRead.active(nil)
      } else {
        guard let flag = args["active"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID()
        else { throw ProbeFailure.invalidArgument }
        SidebarEdgeDriverRead.active(flag.boolValue)
      }
    case "group":
      guard let name = args["name"] as? String, ["Group", "Another group"].contains(name),
        ["a", "b", "c"].allSatisfy(model.tabIds.contains) else { throw ProbeFailure.invalidArgument }
      SidebarDriverProbe.groupCard(id, group: nil)
      let result = try store.dispatch(Command("createGroup", [["a", "b", "c"], ["name": .string(name)]]), origin: .native)
      guard let group = result.result?.string, !group.isEmpty else { throw ProbeFailure.notReady }
      _ = try store.dispatch(Command("updateGroup", [.string(group), ["collapsed": true]]), origin: .native)
      return ["id": group]
    case "card":
      guard let group = args["groupId"] as? String, before.groups[group]?.windowId == id else { throw ProbeFailure.invalidArgument }
      SidebarDriverProbe.groupCard(id, group: group)
    case "select":
      let active = try tab(args["active"])
      guard let members = args["selection"] as? [String], members.allSatisfy(model.tabIds.contains)
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch([Command("activate", [.string(active)]), Command("setSelection", [.string(id), JSONValue(members)])], origin: .native)
    case "pinTile":
      let member = try tab(args["tabId"])
      _ = try store.dispatch(Command("pinTabs", [[.string(member)], true]), origin: .native)
    case "pinPalette": return ["handled": SidebarDriverProbe.pinFromPalette(id)]
    case "closeSidebar":
      if model.sidebarOpen { _ = try store.dispatch(Command("toggleSidebar", [.string(id)]), origin: .native) }
    case "createWindow":
      guard before.windows.count == 1 else { throw ProbeFailure.invalidArgument }
      let result = try store.dispatch(Command("createWindow", [["frame": [160, 120, 1000, 700], "background": true]]), origin: .native)
      SidebarDriverProbe.materialize(before: before, after: store.state)
      return ["id": Self.value(result.result?.string)]
    case "closeWindow":
      guard before.windows.count >= 2 else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("closeWindow", [.string(id)]), origin: .native)
      SidebarDriverProbe.materialize(before: before, after: store.state)
    default: throw ProbeFailure.unsupported
    }
    return ["applied": true]
  }


  private static func value(_ optional: Any?) -> Any { optional ?? NSNull() }

  private static func number(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
    return number.doubleValue
  }
}
#endif
