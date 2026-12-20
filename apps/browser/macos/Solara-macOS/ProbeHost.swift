#if SOLARA_PROBES
import AppKit
import CoreFoundation
#if DEBUG
import CryptoKit
import SolaraShaders
import SolaraModel
#endif
import SolaraCore
import Foundation
import SolaraProbes
import SolaraStore
import SolaraShell
import SolaraSync
import SolaraSyncAdapter
import SolaraSettingsAdapter
import SolaraStoreAdapter
import SolaraUI

@_cdecl("SolaraProbeHostMarker")
public func SolaraProbeHostMarker() -> Int32 { 1 }

@MainActor
final class ProbeHost {
  private static var active: ProbeHost?
  private let files: ProbeFiles
  private var seen = ProbeSeenIds()
  private var timer: Timer?
  private let snapshotRequests = ProbeAsyncRequest()
  private var pending: [String: Timer] = [:]
  private var snapshotTasks: [String: Task<Void, Never>] = [:]
  private var cancellations: [String: () -> Void] = [:]
  private var swipeInFlight = false
  #if DEBUG
  private var sidebarHoverInFlight = false
  #endif
  private var polling = false

  static func start() {
    guard SolaraProbeHostMarker() == 1 else { return }
    let environment = ProcessInfo.processInfo.environment
    guard Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true,
      environment["SOLARA_BACKGROUND"] == "1",
      SolaraCoreTestHooksAllowed(),
      let path = environment["SOLARA_DATA_DIR"], !path.isEmpty else {
      NSLog("[solara-probe] gate: identity, background, or hooks denied")
      return
    }
    do {
      let files = try ProbeFiles.open(dataPath: path, defaultPath: SolaraCoreHost.installedDataDirectory, homePath: NSHomeDirectory())
      files.clearStale()
      let host = ProbeHost(files: files)
      active = host
      #if !SOLARA_NATIVE_ONLY
      ReactNativeDelegate.observeScriptLoads()
      #endif
      host.timer = Timer(timeInterval: 0.05, repeats: true) { [weak host] _ in
        MainActor.assumeIsolated { host?.poll() }
      }
      if let timer = host.timer { RunLoop.main.add(timer, forMode: .common) }
    } catch {
      NSLog("[solara-probe] gate: %@", String(describing: error))
    }
  }

  private init(files: ProbeFiles) { self.files = files }

  private func poll() {
    guard !polling else { return }
    polling = true
    defer { polling = false }
    FrameUpdates.flush()
    var budget = ProbePollBudget()
    guard Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true,
      ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1",
      SolaraCoreTestHooksAllowed(), (try? files.recheck()) != nil else { return }
    for (id, data, readError) in files.claim() {
      var response: [String: Any]
      var expiresAtMs: Int64?
      do {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true,
          ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1",
          SolaraCoreTestHooksAllowed() else { throw ProbeFailure.testHooksDenied }
        try files.recheck()
        if let readError { throw readError }
        guard let data else { throw ProbeFailure.invalidEnvelope }
        let request = try ProbeRequest.decode(data, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
        expiresAtMs = request.expiresAtMs
        guard request.id.caseInsensitiveCompare(id) == .orderedSame else { throw ProbeFailure.invalidEnvelope }
        guard seen.insert(id.lowercased()) else { throw ProbeFailure.duplicate }
        switch request.command {
        case "probe.hello":
          guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
          var capabilities = ["probe.hello", "state.snapshot", "onboarding.next", "onboarding.control", "input.swipe", "input.hover", "view.capture", "onboarding.sync", "sync.enable", "sync.status", "pairing.trusted.arm", "pairing.trusted.select", "pairing.trusted.state", "pairing.trusted.decide", "storeUnavailable.state", "storeUnavailable.press", "earlyWindow.decision", "live.snapshot", "live.fixture", "live.meetingFixture"]
          #if DEBUG
          capabilities.append("storeUnavailable.fixture")
          capabilities += ["workspace.refusalSnapshot", "workspace.freeze", "sidebar.row", "input.click", "input.key", "settings.actions", "pane.controls", "sync.drive", "sync.suite", "newTab.armChip", "history.menu", "window.caption", "window.captionReveal", "window.fullscreen", "window.appearance", "window.fixture", "onboarding.fixture", "tab.menu", "sidebar.badges", "sidebar.badgeStats", "sidebar.placement", "sidebar.hoverClick", "input.switchThenKey",
            "settings.ui", "settings.write", "settings.import", "settings.library", "settings.seedArcHolder", "settings.shortcuts", "settings.workspace", "page.driver", "media.pipWindows", "media.pipAction", "media.pipTabs", "media.upscaling", "media.upscalingConditions", "media.windowConditions", "sync.driver"]
          #endif
          response = ["id": id, "protocol": 1, "result": ["protocol": 1, "capabilities": capabilities, "pid": getpid()]]
        #if DEBUG
        case "input.click" where request.args["asKey"] as? Bool == true:
          guard Set(request.args.keys) == ["windowId", "x", "y", "asKey"],
            let windowId = request.args["windowId"] as? String, !windowId.isEmpty, windowId.utf8.count <= 128,
            let x = Self.number(request.args["x"]), let y = Self.number(request.args["y"])
          else { throw ProbeFailure.invalidArgument }
          guard NativeStoreHandle.store?.state.windows[windowId] != nil, let window = WindowHost.window(id: windowId),
            let bounds = window.contentView?.bounds else { throw ProbeFailure.windowGone }
          guard x >= 0, y >= 0, x < bounds.width, y < bounds.height else { throw ProbeFailure.invalidArgument }
          try checkAction(request, window: window)
          let expires = request.expiresAtMs
          ShortcutRead.click(windowId: windowId, x: x, y: y) { result in
            self.reply(["id": id, "protocol": 1, "result": result], id: id, expiresAtMs: expires)
          }
          continue
        case "workspace.refusalSnapshot", "workspace.freeze", "sidebar.row", "input.click", "pane.controls", "newTab.armChip":
          let result = try workspaceProbe(request)
          response = ["id": id, "protocol": 1, "result": result]
        case "window.fixture":
          try checkGate(request)
          begin(request)
          Task { @MainActor in
            guard self.pending[id] != nil else { return }
            do {
              try self.checkGate(request)
              let result = try await self.windowFixture(request)
              self.finish(request, response: ["id": id, "protocol": 1, "result": result])
            } catch {
              let code = (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code
              self.finish(request, response: ["id": id, "protocol": 1, "error": ["code": code]])
            }
          }
          continue
        case "onboarding.fixture":
          let args = request.args
          guard Set(args.keys) == ["windowId", "action"], let windowId = args["windowId"] as? String,
            let action = args["action"] as? String, ["home", "finish", "newWindow"].contains(action),
            let store = NativeStoreHandle.store, let window = WindowHost.window(id: windowId)
          else { throw ProbeFailure.invalidArgument }
          try checkAction(request, window: window)
          let result: [String: Any]
          if action == "newWindow" {
            let before = store.state
            let onboarding = OnboardingRead.snapshot()["state"] as? [String: Any]
            guard before.windows.count == 1, before.windows[windowId] != nil,
              onboarding?["active"] as? Bool == true, onboarding?["windowId"] as? String == windowId
            else { throw ProbeFailure.invalidArgument }
            let created = try store.dispatch(Command("createWindow", [["frame": [80, 100, 800, 580]]]), origin: .native)
            WindowFixtureProbe.materialize(before: before, after: store.state)
            result = ["id": Self.value(created.result?.string)]
          } else {
            result = OnboardingRead.fixture(windowId: windowId, action: action)
          }
          response = ["id": id, "protocol": 1, "result": result]
        case "window.caption", "window.captionReveal", "window.fullscreen", "window.appearance":
          response = ["id": id, "protocol": 1, "result": try captionProbe(request)]
        case "tab.menu":
          let keys = Set(request.args.keys)
          guard keys == ["windowId", "tabId"] || keys == ["windowId", "tabId", "profileId"],
            let windowId = request.args["windowId"] as? String, !windowId.isEmpty, windowId.utf8.count <= 128,
            let tabId = request.args["tabId"] as? String, !tabId.isEmpty, tabId.utf8.count <= 128
          else { throw ProbeFailure.invalidArgument }
          guard let store = NativeStoreHandle.store, store.state.windows[windowId] != nil,
            let window = WindowHost.window(id: windowId) else { throw ProbeFailure.windowGone }
          guard store.state.tabs[tabId]?.windowId == windowId else { throw ProbeFailure.tabGone }
          let profileId = request.args["profileId"] as? String
          if keys.contains("profileId") {
            guard let profileId, !profileId.isEmpty, profileId.utf8.count <= 128, store.state.profiles[profileId] != nil
            else { throw ProbeFailure.invalidArgument }
          }
          try checkAction(request, window: window)
          guard let result = TabMenuProbe.capture(windowId: windowId, tabId: tabId, choice: profileId.map({ "profile:" + $0 }))
          else { throw ProbeFailure.notReady }
          response = ["id": id, "protocol": 1, "result": result]
        case "history.menu":
          let keys = Set(request.args.keys)
          guard keys == ["windowId"] || keys == ["windowId", "item"],
            let windowId = request.args["windowId"] as? String, !windowId.isEmpty, windowId.utf8.count <= 128
          else { throw ProbeFailure.invalidArgument }
          let item = request.args["item"] as? String
          guard !keys.contains("item") || item.map({ !$0.isEmpty && $0.utf8.count <= 512 }) == true
          else { throw ProbeFailure.invalidArgument }
          guard let window = WindowHost.window(id: windowId), NativeStoreHandle.store?.state.windows[windowId] != nil
          else { throw ProbeFailure.windowGone }
          try checkAction(request, window: window)
          let result = ShortcutRead.historyMenu(window: window, restoreTitle: item)
          guard !result.isEmpty else { throw ProbeFailure.notReady }
          response = ["id": id, "protocol": 1, "result": result]
        case "sidebar.placement":
          guard Set(request.args.keys) == ["windowId"], let windowId = request.args["windowId"] as? String,
            !windowId.isEmpty, windowId.utf8.count <= 128 else { throw ProbeFailure.invalidArgument }
          guard let result = WindowShellRead.sidebarPlacement(windowId: windowId) else { throw ProbeFailure.notReady }
          response = ["id": id, "protocol": 1, "result": result]
        case "sidebar.hoverClick":
          try sidebarHoverClick(request)
          continue
        case "sidebar.badges":
          response = ["id": id, "protocol": 1, "result": try sidebarBadgeProbe(request)]
        case "sidebar.badgeStats":
          guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
          Task {
            let result = await UnreadBadges.diagnostics()
            self.reply(["id": id, "protocol": 1, "result": result], id: id, expiresAtMs: request.expiresAtMs)
          }
          continue
        case "media.pipWindows", "media.pipAction", "media.pipTabs", "media.upscaling", "media.upscalingConditions", "media.windowConditions":
          response = ["id": id, "protocol": 1, "result": try mediaDriver(request)]
        case "page.driver":
          response = ["id": id, "protocol": 1, "result": try pageDriver(request)]
        case "sync.driver":
          begin(request)
          Task { @MainActor in
            guard self.pending[id] != nil else { return }
            do {
              let result = try await self.syncDriver(request)
              self.finish(request, response: ["id": id, "protocol": 1, "result": result])
            } catch {
              let code = (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code
              self.finish(request, response: ["id": id, "protocol": 1, "error": ["code": code]])
            }
          }
          continue
        case "sync.suite":
          let args = request.args
          guard let action = args["action"] as? String else { throw ProbeFailure.invalidArgument }
          begin(request)
          Task { @MainActor in
            guard self.pending[id] != nil else { return }
            do {
              try self.checkGate(request)
              let result = try await SyncSuiteProbe.run(action, args)
              self.finish(request, response: ["id": id, "protocol": 1, "result": result])
            } catch {
              let code = (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code
              self.finish(request, response: ["id": id, "protocol": 1, "error": ["code": code]])
            }
          }
          continue
        case "sync.drive":
          guard let action = request.args["action"] as? String, SyncDriveProbe.actions.contains(action) else { throw ProbeFailure.invalidArgument }
          let args = request.args
          Task {
            let result = await SyncDriveProbe.run(action, args)
            self.reply(["id": id, "protocol": 1, "result": result], id: id, expiresAtMs: request.expiresAtMs)
          }
          continue
        case "settings.ui", "settings.write", "settings.import", "settings.library", "settings.seedArcHolder", "settings.shortcuts":
          begin(request)
          snapshotTasks[id] = Task { @MainActor in
            defer { self.snapshotTasks[id] = nil }
            do {
              let result = try await self.settingsDriver(request)
              self.finish(request, response: ["id": id, "protocol": 1, "result": result])
            } catch {
              let code = (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code
              self.finish(request, response: ["id": id, "protocol": 1, "error": ["code": code]])
            }
          }
          continue
        case "settings.workspace":
          response = ["id": id, "protocol": 1, "result": try settingsWorkspace(request)]
        case "settings.actions":
          guard request.args.keys.count == 1, let action = request.args["action"] as? String,
                ["privacy", "autofill", "passwords", "sync", "memory"].contains(action) else { throw ProbeFailure.invalidArgument }
          Task {
            let result = await SettingsActionProbe.run(action)
            self.reply(["id": id, "protocol": 1, "result": result], id: id, expiresAtMs: request.expiresAtMs)
          }
          continue
        case "input.switchThenKey":
          try switchThenKey(request)
          continue
        case "input.key":
          let keys = Set(request.args.keys)
          guard keys.isSuperset(of: ["windowId", "key", "modifiers", "keyCode"]),
            keys.isSubset(of: ["windowId", "key", "modifiers", "keyCode", "focus", "send", "responder"]),
            let windowId = request.args["windowId"] as? String, !windowId.isEmpty, windowId.utf8.count <= 128,
            let key = request.args["key"] as? String, (1...8).contains(key.utf8.count),
            let modifiers = request.args["modifiers"] as? [String], modifiers.count <= 4,
            modifiers.allSatisfy({ ["command", "shift", "option", "control"].contains($0) }),
            let keyCode = Self.number(request.args["keyCode"]), keyCode >= 0, keyCode < 128, keyCode.rounded() == keyCode
          else { throw ProbeFailure.invalidArgument }
          let focus = request.args["focus"] as? String
          guard focus == nil || focus == "page" || focus == "window", keys.contains("focus") == (focus != nil) else { throw ProbeFailure.invalidArgument }
          let send = request.args["send"] as? NSNumber
          guard !keys.contains("send") || (send.map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false) else { throw ProbeFailure.invalidArgument }
          guard (windowId == "settings" ? SettingsRead.snapshot() != nil : NativeStoreHandle.store?.state.windows[windowId] != nil),
            let window = WindowHost.window(id: windowId) else { throw ProbeFailure.windowGone }
          try checkAction(request, window: window)
          if keys.contains("responder") {
            guard let direct = request.args["responder"] as? NSNumber, CFGetTypeID(direct) == CFBooleanGetTypeID(),
              direct.boolValue, modifiers.isEmpty, focus == nil, send == nil,
              let responder = window.firstResponder,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: UInt16(keyCode))
            else { throw ProbeFailure.invalidArgument }
            NSApp.postEvent(event, atStart: true)
            responder.keyDown(with: NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true) ?? event)
            response = ["id": id, "protocol": 1, "result": ["handledBy": "responder"]]
            break
          }
          let expires = request.expiresAtMs
          ShortcutRead.press(windowId: windowId, key: key, modifiers: modifiers, keyCode: Int(keyCode), focus: focus, send: send?.boolValue ?? false) { handledBy in
            self.reply(["id": id, "protocol": 1, "result": ["handledBy": handledBy as Any? ?? NSNull()]], id: id, expiresAtMs: expires)
          }
          continue
        case "driver.b": ProbeHostB.dispatch(request, checkGate: { try self.checkGate(request) }, checkAction: { try self.checkAction(request, window: $0) }, reply: { self.reply($0, id: id, expiresAtMs: request.expiresAtMs) }); continue
        #endif
        case "earlyWindow.decision":
          guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
          response = ["id": id, "protocol": 1, "result": SolaraCoreHost.devEarlyWindowDecision]
        case "input.swipe":
          try swipe(request)
          continue
        case "state.snapshot":
          if budget.takeSynchronousSnapshot(hasSavedLogin: request.args["savedLogin"] != nil) {
            _ = try validateSnapshot(request)
            let snapshot = try snapshot(request, savedLogin: nil)
            try checkGate(request)
            response = snapshot
            break
          }
          try snapshotRequests.start(id: request.id, expiresAtMs: request.expiresAtMs, checkGate: {
            try self.checkGate()
          }, lookup: {
            try await self.lookupSavedLogin(request)
          }, after: { savedLogin in
            try self.snapshot(request, savedLogin: savedLogin)
          }, reply: { result in
            switch result {
            case .success(let response):
              self.reply(response, id: id, expiresAtMs: request.expiresAtMs)
            case .failure(let error):
              self.reply(["id": id, "protocol": 1, "error": ["code": (error as? ProbeFailure)?.code ?? ProbeFailure.invalidEnvelope.code]], id: id, expiresAtMs: request.expiresAtMs)
            }
          })
          continue
        case "live.meetingFixture":
          guard Set(request.args.keys) == ["eventId"], let eventId = request.args["eventId"] as? String,
            !eventId.isEmpty, eventId.utf8.count <= 256 else { throw ProbeFailure.invalidArgument }
          try checkGate(request)
          response = ["id": id, "protocol": 1, "result": PageCalendarRead.showMeetingFixture(eventId)]
        case "live.snapshot", "live.fixture":
          let fixture: Data?
          if request.command == "live.fixture" {
            let keys = Set(request.args.keys)
            guard keys == ["seed"] || keys == ["open"] else { throw ProbeFailure.invalidArgument }
            fixture = try JSONSerialization.data(withJSONObject: request.args)
          } else {
            guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
            fixture = nil
          }
          try checkGate(request)
          begin(request)
          snapshotTasks[id] = Task { @MainActor in
            defer { self.snapshotTasks[id] = nil }
            do {
              let data: [String: Any]
              if let fixture { data = try await LiveFolderProbes.apply(fixture) }
              else { data = await LiveFolderProbes.snapshot() }
              self.finish(request, response: ["id": id, "protocol": 1, "result": data])
            } catch {
              NSLog("[solara-probe] Live fixture refused: %@", String(describing: error))
              self.finish(request, response: ["id": id, "protocol": 1, "error": ["code": ProbeFailure.invalidArgument.code]])
            }
          }
          continue
        case "view.capture":
          let keys = Set(request.args.keys)
          guard keys == ["windowId"] || (keys == ["windowId", "target"] && request.args["target"] as? String == "sidebarAddress"),
            let windowId = request.args["windowId"] as? String, !windowId.isEmpty, windowId.utf8.count <= 128 else { throw ProbeFailure.invalidArgument }
          guard NativeStoreHandle.store?.state.windows[windowId] != nil,
            let window = WindowHost.window(id: windowId), let content = window.contentView else { throw ProbeFailure.windowGone }
          let view: NSView
          if request.args["target"] != nil {
            guard let sidebar = SidebarAddressBars.shared.existing(windowId), sidebar.window === window,
              !sidebar.isHiddenOrHasHiddenAncestor else { throw ProbeFailure.notReady }
            view = sidebar
          } else {
            view = content
          }
          let artifact = ".solara-probe-window-\(UUID().uuidString.lowercased()).png"
          try files.checkArtifactBudget()
          try checkAction(request, window: window)
          let dragBefore = Self.tabDrag(TabDragRead.snapshot)
          let sequenceBefore = DragPreviewRead.snapshot["sequence"] as? Int
          guard let png = try ProbeCapture.shared.withPreparedWindow(window, render: { WindowCaptureRead.png(view: view) })
          else { throw ProbeFailure.notReady }
          let dragAfter = Self.tabDrag(TabDragRead.snapshot)
          let consistent = NSDictionary(dictionary: dragBefore).isEqual(to: dragAfter)
            && sequenceBefore == DragPreviewRead.snapshot["sequence"] as? Int
          try files.writeArtifact(name: artifact, data: png, beforePublication: {
            try self.checkAction(request, window: window)
          })
          let scale = window.backingScaleFactor
          response = ["id": id, "protocol": 1, "result": ["artifact": artifact,
            "width": Int(view.bounds.width * scale), "height": Int(view.bounds.height * scale), "scale": scale,
            "tabDrag": dragBefore, "consistent": consistent]]
        case "onboarding.next":
          guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
          response = ["id": id, "protocol": 1, "result": OnboardingRead.advance()]
        case "onboarding.control":
          guard Set(request.args.keys) == ["label"], let label = request.args["label"] as? String,
            !label.isEmpty, label.utf8.count <= 64 else { throw ProbeFailure.invalidArgument }
          response = ["id": id, "protocol": 1, "result": OnboardingRead.control(label)]
        case "onboarding.sync":
          let keys = Set(request.args.keys)
          guard keys == ["action"] || keys == ["action", "cid"],
            let action = request.args["action"] as? String, !action.isEmpty, action.utf8.count <= 32 else { throw ProbeFailure.invalidArgument }
          let cid = request.args["cid"] as? String
          if keys.contains("cid") { guard let cid, cid.utf8.count == 26 else { throw ProbeFailure.invalidArgument } }
          guard let route = OnboardingRead.sync(action: action, cid: cid) else { throw ProbeFailure.notReady }
          response = ["id": id, "protocol": 1, "result": ["ok": true, "syncRoute": route]]
        case "sync.status":
          guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
          response = ["id": id, "protocol": 1, "result": ["engine": SyncModule.nativeDriverAttached ? "swift" : "undecided",
            "swiftRepair": SyncModule.damagedStateRepair.rawValue,
            "status": SyncModule.presentation?["status"] as? String ?? "unavailable"]]
        case "sync.enable":
          guard request.args.isEmpty, let folder = ProcessInfo.processInfo.environment["SOLARA_SYNC_DEFAULT_FOLDER"], !folder.isEmpty else { throw ProbeFailure.invalidArgument }
          let probeId = id
          let expires = request.expiresAtMs
          Task { @MainActor in
            let result = await PairingProbe.enableSync(folder: folder)
            self.reply(["id": probeId, "protocol": 1, "result": result], id: probeId, expiresAtMs: expires)
          }
          continue
        case "pairing.trusted.arm", "pairing.trusted.select", "pairing.trusted.state", "pairing.trusted.decide":
          let result: [String: Any]
          do {
            switch request.command {
            case "pairing.trusted.arm":
              guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
              result = try PairingProbe.armTrusted()
            case "pairing.trusted.select":
              guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
              result = try PairingProbe.selectTrusted()
            case "pairing.trusted.state":
              guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
              result = PairingProbe.trustedState()
            default:
              guard Set(request.args.keys) == ["decision"], let decision = request.args["decision"] as? String else { throw ProbeFailure.invalidArgument }
              result = try PairingProbe.decideTrusted(decision)
            }
          } catch PairingProbe.Refusal.invalid {
            throw ProbeFailure.invalidArgument
          } catch PairingProbe.Refusal.unsupported {
            throw ProbeFailure.unsupported
          } catch let failure as ProbeFailure {
            throw failure
          } catch {
            throw ProbeFailure.notReady
          }
          response = ["id": id, "protocol": 1, "result": result]
        #if DEBUG
        case "storeUnavailable.fixture":
          guard Set(request.args.keys) == ["action"], let action = request.args["action"] as? String,
            let host = NativeStore.shared, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
          try checkGate(request)
          let count = store.state.tabs.count
          switch action {
          case "freeze":
            host.freeze()
            guard StoreUnavailableWindow.presentForInertJS(detail: "Synthetic writer refusal") else { throw ProbeFailure.notReady }
          case "seed", "mutate":
            guard let window = store.state.windowOrder.first, (action == "mutate") == NativeStoreHandle.frozen else { throw ProbeFailure.notReady }
            _ = try? store.dispatch(Command("newTab", [.string(window), ["url": "data:text/html,<title>early</title>early"]]), origin: .native)
            if action == "mutate" {
              let appearance = store.state.settings["appearance"] == "dark" ? "light" : "dark"
              _ = try? store.dispatch(Command("updateSettings", [["appearance": .string(appearance)]]), origin: .native)
            }
          default: throw ProbeFailure.invalidArgument
          }
          let result = ["added": store.state.tabs.count > count, "frozen": NativeStoreHandle.frozen, "owns": NativeStore.ownsWorkspace]
          response = ["id": id, "protocol": 1, "result": result]
        #endif
        case "storeUnavailable.state":
          guard request.args.isEmpty else { throw ProbeFailure.invalidArgument }
          try checkGate(request)
          response = ["id": id, "protocol": 1, "result": Self.storeUnavailableState()]
        case "storeUnavailable.press":
          guard Set(request.args.keys) == ["button"], let button = request.args["button"] as? String,
            StoreUnavailableView.Choice(rawValue: button) != nil else { throw ProbeFailure.invalidArgument }
          guard StoreUnavailableWindow.shown else { throw ProbeFailure.notReady }
          guard (Self.storeUnavailableState()["buttons"] as? [String] ?? []).contains(button) else { throw ProbeFailure.invalidArgument }
          try checkGate(request)
          let ends = button == "quit" || button == "safeMode"
          if !ends {
            _ = StoreUnavailableWindow.press(button)
            response = ["id": id, "protocol": 1, "result": Self.storeUnavailableState()]
            break
          }
          reply(["id": id, "protocol": 1, "result": ["pressed": button, "pid": getpid()]], id: id, expiresAtMs: request.expiresAtMs)
          DispatchQueue.main.async { MainActor.assumeIsolated { _ = StoreUnavailableWindow.press(button) } }
          continue
        case "input.hover":
          guard Set(request.args.keys) == ["windowId", "area", "target", "on"],
            let windowId = request.args["windowId"] as? String, !windowId.isEmpty, windowId.utf8.count <= 128,
            let area = request.args["area"] as? String, ["sidebar", "topStrip", "downloads"].contains(area),
            let target = request.args["target"] as? String, !target.isEmpty, target.utf8.count <= 512,
            let on = request.args["on"] as? NSNumber, CFGetTypeID(on) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
          guard NativeStoreHandle.store?.state.windows[windowId] != nil,
            let window = WindowHost.window(id: windowId) else { throw ProbeFailure.windowGone }
          try checkAction(request, window: window)
          guard let sample = HoverLayoutRead.snapshot(windowId: windowId, area: area),
            let targets = sample["targets"] as? [String], targets.count <= 128, targets.contains(target) else { throw ProbeFailure.invalidArgument }
          try checkAction(request, window: window)
          response = ["id": id, "protocol": 1, "result": ["delivered": HoverLayoutInput.perform(windowId: windowId, area: area, target: target, on: on.boolValue)]]
        default:
          #if DEBUG
          if try ProbeHostA.dispatch(request, dataPath: files.dataPath, checkGate: { try self.checkGate(request) }, checkAction: { try self.checkAction(request, window: $0) }, begin: { self.begin(request) }, finish: { self.finish(request, response: $0) }, reply: { self.reply($0, id: id, expiresAtMs: request.expiresAtMs) }) { continue }
          #endif
          throw ProbeFailure.unsupported
        }
      } catch {
        let code = (error as? ProbeFailure)?.code ?? ProbeFailure.invalidEnvelope.code
        response = ["id": id, "protocol": 1, "error": ["code": code]]
      }
      reply(response, id: id, expiresAtMs: expiresAtMs)
    }
  }

  #if DEBUG
  private func settingsDriver(_ request: ProbeRequest) async throws -> Any {
    let args = request.args
    let action = args["action"] as? String ?? ""
    let argument = args["argument"] as? String
    guard action.utf8.count <= 64, argument.map({ $0.utf8.count <= 4096 }) ?? true else { throw ProbeFailure.invalidArgument }
    try checkGate(request)
    switch request.command {
    case "settings.ui":
      let keys = Set(args.keys)
      guard keys.contains("action"), keys.isSubset(of: ["action", "argument", "pane", "profileId"]),
        !keys.contains("argument") || argument != nil, SettingsDriverProbe.uiActions.contains(action)
      else { throw ProbeFailure.invalidArgument }
      if action == "pairingFixture", let argument {
        guard let fixture = try JSONSerialization.jsonObject(with: Data(argument.utf8)) as? [String: Any]
        else { throw ProbeFailure.invalidArgument }
        if fixture["action"] as? String == "snapshot" {
          guard let file = fixture["argument"] as? String,
            let directory = ProbeFiles.realPath((file as NSString).deletingLastPathComponent),
            directory.hasPrefix(files.dataPath + "/"), file.hasSuffix(".png"),
            !FileManager.default.fileExists(atPath: file)
          else { throw ProbeFailure.invalidArgument }
        }
      }
      if action == "type", let window = WindowHost.window(id: "settings") { try checkAction(request, window: window) }
      return try await SettingsDriverProbe.ui(action, args)
    case "settings.write":
      guard Set(args.keys) == ["action", "arguments"], let arguments = args["arguments"] as? [String: Any],
        SettingsDriverProbe.writeActions.contains(action) else { throw ProbeFailure.invalidArgument }
      if action == "installCli", arguments["viaJS"] as? Bool != true {
        guard let script = ProcessInfo.processInfo.environment["SOLARA_CLI_INSTALL_SCRIPT"], isDriverFile(script)
        else { throw ProbeFailure.invalidArgument }
      }
      return try await SettingsDriverProbe.write(action, arguments)
    case "settings.import":
      guard Set(args.keys).isSubset(of: ["action", "argument"]), SettingsDriverProbe.importActions.contains(action),
        args["argument"] == nil || argument != nil else { throw ProbeFailure.invalidArgument }
      if ["html", "safariExport"].contains(action) {
        guard let argument, isDriverFile(argument) else { throw ProbeFailure.invalidArgument }
      }
      return await SettingsDriverProbe.importAction(action, argument)
    case "settings.library":
      guard args.isEmpty else { throw ProbeFailure.invalidArgument }
      return try SettingsDriverProbe.importLibrary()
    case "settings.seedArcHolder":
      guard args.isEmpty else { throw ProbeFailure.invalidArgument }
      return try await SettingsDriverProbe.seedArcHolder()
    case "settings.shortcuts":
      guard args.isEmpty else { throw ProbeFailure.invalidArgument }
      return ShellMenus.menuShortcuts()
    default:
      throw ProbeFailure.unsupported
    }
  }

  private func isDriverFile(_ path: String) -> Bool {
    guard let canonical = ProbeFiles.realPath(path) else { return false }
    return canonical == path && canonical.hasPrefix(files.dataPath + "/")
  }

  private func settingsWorkspace(_ request: ProbeRequest) throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String,
      let host = NativeStore.shared, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let keys = Set(args.keys)
    let before = store.state
    try checkGate(request)
    switch action {
    case "state":
      guard keys == ["action"] else { throw ProbeFailure.invalidArgument }
      let state = before.stateJSON
      var fields: JSONObject = [:]
      for key in ["windows", "windowOrder", "tabs", "groups", "profiles", "profileOrder", "orphanedProfileData", "closedTabs", "live", "find", "splits", "peeks", "ui", "windowUi"] { fields[key] = state[key] }
      fields["focusedWindowId"] = state["ui"]?["focusedWindowId"]
      let settings = before.settings.values
      fields["settings"] = .object(JSONObject(["tabLayout", "defaultProfileId", "showFullUrl", "sidebarWidth", "appearance", "shortcuts",
        "warnBeforeQuitting", "newTabPosition", "newTabButtonPosition", "bookmarksBar", "hideBookmarksBarImport"].compactMap { key in settings[key].map { (key, $0) } }))
      let response = try JSONSerialization.jsonObject(with: Data(JSONValue.object(fields).text().utf8))
      return response as? [String: Any] ?? [:]
    case "setConfigFallback":
      guard keys == ["action"] else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("updateSettings", [["showFullUrl": false, "warnBeforeQuitting": false]]), origin: .native)
      return ["applied": true]
    case "siteFixtures":
      guard keys == ["action"] else { throw ProbeFailure.invalidArgument }
      SolaraCoreServices.setZoom(1.25, profile: "", host: "example.com")
      SolaraCoreServices.setSiteSetting("block", profile: "", origin: "https://example.com", type: "notifications")
      return ["applied": true]
    case "switchProfile":
      guard keys == ["action", "windowId", "profileId"], let id = args["windowId"] as? String,
        let profile = args["profileId"] as? String, before.windows[id] != nil, before.profiles[profile] != nil
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("switchProfile", [.string(id), .string(profile)]))
      return ["applied": true]
    case "layoutFixtures":
      guard keys == ["action"], before.windows.count == 1 else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("updateSettings", [["tabLayout": "sidebar"]]))
      let specs: [(String, JSONValue, String?)] = [
        ("explicitTop", [:], "top"), ("privateWindow", ["incognito": true], nil),
        ("little", ["small": true, "url": "data:text/plain,little"], nil),
        ("explicitSidebar", [:], "sidebar"), ("lastInherited", [:], nil),
      ]
      var ids: [String: String] = [:]
      for (name, options, layout) in specs {
        let previous = store.state
        guard let id = try store.dispatch(Command("createWindow", [options])).result?.string else { throw ProbeFailure.notReady }
        ids[name] = id
        SettingsDriverProbe.materialize(before: previous, after: store.state)
        if let layout { _ = try store.dispatch(Command("setWindowLayout", [.string(id), .string(layout)])) }
      }
      return ids
    case "liveGroup":
      guard keys == ["action", "windowId", "tabId", "url"], let windowId = args["windowId"] as? String,
        let tabId = args["tabId"] as? String, before.tabs[tabId]?.windowId == windowId,
        let url = args["url"] as? String, let address = URL(string: url), address.scheme == "http",
        address.host == "127.0.0.1", address.path == "/keep", address.port != nil
      else { throw ProbeFailure.invalidArgument }
      guard let keep = try store.dispatch(Command("newTab", [.string(windowId), ["url": .string(url)]])).result?.string,
        let group = try store.dispatch(Command("groupTabs", [[.string(tabId), .string(keep)], ["pinned": false, "name": "Live group"]])).result?.string
      else { throw ProbeFailure.notReady }
      return ["keep": keep, "group": group]
    case "flush":
      guard keys == ["action"] else { throw ProbeFailure.invalidArgument }
      return ["result": String(describing: host.flush(timeout: 2))]
    default:
      throw ProbeFailure.unsupported
    }
  }

  private func syncDriver(_ request: ProbeRequest) async throws -> [String: Any] {
    guard let action = request.args["action"] as? String,
      let folder = ProcessInfo.processInfo.environment["SOLARA_SYNC_DEFAULT_FOLDER"],
      URL(fileURLWithPath: folder).standardizedFileURL.path == folder
    else { throw ProbeFailure.invalidArgument }
    let args = request.args.filter { $0.key != "action" }
    let fields: [String: Set<String>] = [
      "state": [], "ownership": [], "sealed": [], "sleep": ["sleeping"], "create": [], "stop": ["deleteData"],
      "retryDelete": ["id"], "dismissDelete": ["id"],
      "removeProfile": ["id", "token"], "profileRecord": ["id"], "setProfile": ["id", "enabled"], "setType": ["type", "enabled"],
      "holdFolderStatus": [], "holdRetirement": [], "retire": [], "resolveHeld": ["restore"], "passwords": ["username", "secret"], "folderEvidence": ["scope"],
      "bookmark": ["url", "title"], "bookmarkCount": ["title"], "passwordCount": [], "savePassword": ["origin", "username", "secret"],
      "passwordEvidence": [], "deletePassword": ["origin", "username"], "matchPassword": ["origin", "username", "secret"],
      "deleteProfile": ["id"], "createProfiles": [], "createProfile": ["name"], "completePairing": [], "profileNames": [], "openSettings": [],
    ]
    guard fields[action] == Set(args.keys) || (action == "stop" && args.isEmpty), args.values.allSatisfy({ value in
      if let string = value as? String { return !string.isEmpty && string.utf8.count <= 1024 }
      return (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
    }) else { throw ProbeFailure.invalidArgument }
    if let origin = args["origin"] as? String {
      guard let address = URLComponents(string: origin), address.scheme == "https", let domain = address.host,
        (domain.hasSuffix(".invalid") || domain.hasSuffix(".example")), address.user == nil, address.password == nil
      else { throw ProbeFailure.invalidArgument }
    }
    try checkGate(request)
    switch action {
    case "bookmark", "bookmarkCount", "passwordCount", "passwordEvidence", "savePassword", "deletePassword", "matchPassword", "deleteProfile", "openSettings":
      return try await SyncFixtureProbe.run(action, args)
    case "createProfile":
      guard let store = NativeStoreHandle.store, let name = args["name"] as? String else { throw ProbeFailure.notReady }
      let result = try store.dispatch(Command("createProfile", [["name": .string(name)]]))
      return ["id": result.result?.string as Any? ?? NSNull()]
    case "createProfiles":
      guard let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
      _ = try store.dispatch(Command("createProfile", [["name": "RFS Work"]]))
      guard let home = try store.dispatch(Command("createProfile", [["name": "RFS Home"]])).result?.string else { throw ProbeFailure.notReady }
      _ = try store.dispatch(Command("createProfile", [["name": "RFS Kids", "shareWith": .string(home)]]))
      return ["ok": true]
    case "profileNames":
      guard let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
      return ["profiles": store.state.profileOrder.compactMap { id in
        store.state.profiles[id].map { ["id": id, "name": $0.name] }
      }]
    default:
      return try await SyncModule.runSyncDriver(action, args)
    }
  }

  private func mediaDriver(_ request: ProbeRequest) throws -> Any {
    let args = request.args
    let keys = Set(args.keys)
    switch request.command {
    case "media.pipWindows":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      return SolaraCoreWebView.devPictureInPicture()
    case "media.pipAction":
      guard keys == ["action"], let action = args["action"] as? String, action.utf8.count <= 128,
        action.range(of: #"^(zoom:(video|document)|placement:(video|document)|swipeFocus(:[0-9]{1,8})?|frame:\{\{[-0-9., ]+\}, \{[0-9., ]+\}\}|swipe:48,24,24,window|throw|skipBack|skipForward|chrome(?::(?:light|dark|reduced|rest|hover|press:(?:backToTab|close|minimize|mute|playPause|skipBack|skipForward)|scrub:(?:0(?:\.[0-9]{1,4})?|1)(?:,(?:0(?:\.[0-9]{1,4})?|1))?))?|snapshot:(?:glass-(?:light|dark|reduced)|captions-(?:native|youtube|netflix)|chrome-(?:420|320|260)-(?:light|reduced))|drag:72,36,9,8,0)$"#,
          options: .regularExpression) != nil else { throw ProbeFailure.invalidArgument }
      return SolaraCoreWebView.devPictureInPictureAction(action)
    case "media.pipTabs":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      return MediaRead.pictureInPicture
    case "media.upscaling":
      guard keys.isEmpty else { throw ProbeFailure.invalidArgument }
      return VideoUpscalingRead.snapshot()
    case "media.upscalingConditions":
      guard keys == ["conditions"], let conditions = args["conditions"] as? [String: NSNumber],
        Set(conditions.keys).isSubset(of: ["lowPower", "thermalPressure"]),
        conditions.values.allSatisfy({ CFGetTypeID($0) == CFBooleanGetTypeID() })
      else { throw ProbeFailure.invalidArgument }
      SolaraCoreWebView.setVideoUpscalingTestConditions(conditions)
      return ["ok": true]
    case "media.windowConditions":
      guard keys == ["tabId", "condition"], let tabId = args["tabId"] as? String,
        let condition = args["condition"] as? String, let tab = NativeStoreHandle.store?.state.tabs[tabId],
        let window = WindowHost.window(id: tab.windowId),
        ["fakeOcclusion:visible", "fakeOcclusion:occluded", "fakeAppActive:0", "fakeAppActive:1"].contains(condition)
      else { throw ProbeFailure.invalidArgument }
      try checkAction(request, window: window)
      return ACChromeWindowHost.devAction(condition, window: window) ?? ""
    default:
      throw ProbeFailure.unsupported
    }
  }

  private func pageDriver(_ request: ProbeRequest) throws -> Any {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let keys = Set(args.keys).subtracting(["action"])
    let fields: [String: Set<String>] = [
      "openTab": ["windowId", "url"], "openNewTab": ["windowId"], "activate": ["windowId", "tabId"],
      "navigate": ["tabId", "url"], "openLittle": ["url"], "openPrivate": [], "closeWindow": ["windowId"],
      "closeTab": ["windowId", "tabId"], "setting": ["name", "value"], "personalize": ["windowId", "mode", "argument"],
      "personalizeState": ["windowId"], "magnet": ["windowId"], "downloads": [], "downloadsOpen": ["windowId"],
      "removeDownload": ["id"], "notice": ["windowId", "kind", "mode", "argument"],
      "noticeState": ["mode", "argument"], "hero": ["windowId"], "switchProfile": ["windowId", "profileId"],
      "captureShaders": ["directory"], "markFixture": ["windowId", "url"], "zoom": ["windowId", "tabId"],
      "zoomClick": ["windowId", "tabId"], "closedPageViews": [],
    ]
    guard fields[action] == keys else { throw ProbeFailure.invalidArgument }
    if keys.contains("windowId") {
      guard let id = args["windowId"] as? String, let window = WindowHost.window(id: id),
        store.state.windows[id] != nil else { throw ProbeFailure.windowGone }
      if !["downloadsOpen", "magnet", "personalizeState", "hero", "zoom"].contains(action) { try checkAction(request, window: window) }
    }
    if keys.contains("tabId") {
      guard let id = args["tabId"] as? String, let tab = store.state.tabs[id],
        args["windowId"] == nil || tab.windowId == args["windowId"] as? String else { throw ProbeFailure.tabGone }
    }
    if keys.contains("url") {
      guard let url = args["url"] as? String, url.utf8.count <= 2048,
        url == "about:blank" || Self.loopbackDocument(url) else { throw ProbeFailure.invalidArgument }
    }
    if action == "zoomClick" {
      guard let windowId = args["windowId"] as? String, let tabId = args["tabId"] as? String,
        let window = WindowHost.window(id: windowId),
        let controls = PaneOverlayRead.zoom(windowId: windowId, tabId: tabId)?["controls"] as? [String: [Any]],
        let frame = controls["Zoom In (⌘+)"], frame.count == 4,
        let x = Self.number(frame[0]), let y = Self.number(frame[1]),
        let width = Self.number(frame[2]), let height = Self.number(frame[3])
      else { throw ProbeFailure.notReady }
      let point = "\(x + width / 2),\(y + height / 2)"
      Task {
        do {
          for event in ["moved", "down", "up"] {
            try self.checkAction(request, window: window)
            _ = ACChromeWindowHost.devAction("mouse:\(event):" + point, window: window)
            try await Task.sleep(for: .milliseconds(60))
          }
        } catch {}
      }
      return ["queued": true]
    }
    if action == "setting" {
      guard let name = args["name"] as? String, let value = args["value"] else { throw ProbeFailure.invalidArgument }
      switch name {
      case "appearance":
        guard ["light", "dark"].contains(value as? String ?? "") else { throw ProbeFailure.invalidArgument }
      case "littleSolaraKeepsNewTabLinks", "videoUpscaling":
        guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      default: throw ProbeFailure.invalidArgument
      }
    }
    if ["personalize", "notice", "noticeState"].contains(action) {
      guard let mode = args["mode"] as? String, ["state", "key", "press", "close", "focus", "find", "hover", "fixture", "open", "queue"].contains(mode),
        args["argument"] is NSNull || ((args["argument"] as? String)?.utf8.count ?? 257) <= 256
      else { throw ProbeFailure.invalidArgument }
    }
    if action == "switchProfile" {
      guard let id = args["profileId"] as? String, store.state.profiles[id] != nil else { throw ProbeFailure.invalidArgument }
    }
    if action == "captureShaders" {
      guard let dir = args["directory"] as? String, ProbeFiles.realPath(dir) == dir,
        dir.hasPrefix(files.dataPath + "/"), let listing = try? FileManager.default.contentsOfDirectory(atPath: dir), listing.isEmpty
      else { throw ProbeFailure.invalidArgument }
      return ShaderCapture.driverCapture(dir)
    }
    if action == "removeDownload" {
      guard let id = args["id"] as? String, store.state.downloads.contains(where: { $0.id == id })
      else { throw ProbeFailure.invalidArgument }
    }
    if action == "closedPageViews" { return ["alive": SolaraCoreWebView.devLiveClosedPageViews()] }
    return try PageDriverProbe.perform(action, args: args, store: store)
  }

  private static func loopbackDocument(_ value: String) -> Bool {
    guard let url = URLComponents(string: value), url.scheme == "http", url.port != nil,
      url.user == nil, url.password == nil else { return false }
    return url.host == "127.0.0.1" || url.host == "localhost"
  }

  private func switchThenKey(_ request: ProbeRequest) throws {
    let args = request.args
    guard Set(args.keys) == ["windowId", "tabId", "delay", "key"],
      let windowId = args["windowId"] as? String, !windowId.isEmpty, windowId.utf8.count <= 128,
      let tabId = args["tabId"] as? String, !tabId.isEmpty, tabId.utf8.count <= 128,
      let delay = Self.number(args["delay"]), [0, 30, 80].contains(delay),
      let control = args["key"] as? String, ["address", "find"].contains(control)
    else { throw ProbeFailure.invalidArgument }
    guard let store = NativeStoreHandle.store, store.state.windows[windowId] != nil,
      let window = WindowHost.window(id: windowId) else { throw ProbeFailure.windowGone }
    guard store.state.tabs[tabId]?.windowId == windowId, store.state.activeTabId(windowId) != tabId else { throw ProbeFailure.tabGone }
    try checkAction(request, window: window)
    _ = try store.dispatch(Command("activate", [.string(tabId)]), origin: .native)
    let started = ProcessInfo.processInfo.systemUptime
    let id = request.id
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(delay))) {
      do {
        try self.checkAction(request, window: window)
        guard WindowHost.window(id: windowId) === window else { throw ProbeFailure.windowGone }
        guard store.state.activeTabId(windowId) == tabId else { throw ProbeFailure.tabGone }
        let postedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
        ShortcutRead.press(windowId: windowId, key: control == "address" ? "l" : "f",
          modifiers: ["command"], keyCode: control == "address" ? 37 : 3, focus: nil, send: false, wait: 450) { handledBy in
          self.reply(["id": id, "protocol": 1, "result": ["handledBy": Self.value(handledBy), "postedMs": postedMs]],
            id: id, expiresAtMs: request.expiresAtMs)
        }
      } catch {
        let code = (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code
        self.reply(["id": id, "protocol": 1, "error": ["code": code]], id: id, expiresAtMs: request.expiresAtMs)
      }
    }
  }

  private func windowFixture(_ request: ProbeRequest) async throws -> [String: Any] {
    let args = request.args
    guard let action = args["action"] as? String, let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let keys = Set(args.keys).subtracting(["action"])
    if action == "favicon" {
      guard keys == ["url"], let url = args["url"] as? String, windowFixtureLoopback(url) else { throw ProbeFailure.invalidArgument }
      return ["uri": Self.value(await WindowFixtureProbe.favicon(url))]
    }
    if action == "scheduler" {
      let fields: [String: Set<String>] = [
        "snapshot": [], "input": ["holdMs"], "queue": ["id", "chunks", "milliseconds", "windowId"],
        "promote": ["id"], "cancel": ["id"],
      ]
      guard keys == ["task", "options"], let task = args["task"] as? String, let allowed = fields[task],
        let options = args["options"] as? [String: Any], Set(options.keys).isSubset(of: allowed)
      else { throw ProbeFailure.invalidArgument }
      if ["queue", "promote", "cancel"].contains(task) {
        guard let name = options["id"] as? String, !name.isEmpty, name.utf8.count <= 64 else { throw ProbeFailure.invalidArgument }
      }
      if let windowId = options["windowId"] as? String, store.state.windows[windowId] == nil {
        throw ProbeFailure.windowGone
      }
      return try WindowFixtureProbe.scheduler(task, options: options)
    }
    guard let id = args["windowId"] as? String, let model = store.state.windows[id],
      let window = WindowHost.window(id: id) else { throw ProbeFailure.windowGone }
    let fields: [String: Set<String>] = [
      "view": [], "layout": [], "open": ["options"], "activate": ["tabId"], "navigate": ["tabId", "url"],
      "select": ["tabIds"], "settings": ["settings"], "toolbarBackdrop": ["tabId", "dark"], "sheet": [], "enableSheets": [],
      "inspectClose": [], "escapeSheet": ["sheetWindow"], "closeWindow": [], "reopenWindow": [],
      "developerSecurity": [], "developerType": ["text"],
    ]
    guard fields[action] == keys.subtracting(["windowId"]) else { throw ProbeFailure.invalidArgument }

    switch action {
    case "view":
      let state = store.state
      let tabs: [(String, [String: String])] = model.tabIds.compactMap { tabId in
        state.tabs[tabId].map { (tabId, ["title": $0.title, "url": $0.url]) }
      }
      let live: [(String, [String: Any])] = model.tabIds.compactMap { tabId in
        state.live[tabId].map { (tabId, ["isLoading": $0.isLoading, "canGoBack": $0.canGoBack, "themeColor": Self.value($0.themeColor)]) }
      }
      return ["tabIds": model.tabIds, "tabs": Dictionary(uniqueKeysWithValues: tabs),
        "active": Self.value(state.activeTabId(id)), "live": Dictionary(uniqueKeysWithValues: live),
        "selection": state.selection[id]?.ids ?? [], "closed": state.closedTabs.filter { $0.windowId == id }.map { Self.value($0.tabId) },
        "backdrops": WindowFixtureProbe.backdrops(id)]
    case "layout":
      guard var layout = WindowShellRead.driverLayout(windowId: id) else { throw ProbeFailure.notReady }
      layout["testFacilities"] = ProcessInfo.processInfo.environment["SOLARA_RELEASE_LAUNCH"] != "1"
      return layout
    case "sheet":
      let raw = ACChromeWindowHost.devAction("winfo", window: window) ?? "{}"
      let view = (try JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
      return ["sheet": window.attachedSheet != nil, "sheetWindow": view["sheetWindow"] ?? 0, "sheetText": view["sheetText"] ?? []]
    case "escapeSheet":
      guard let sheet = window.attachedSheet, request.args["sheetWindow"] as? Int == sheet.windowNumber else { throw ProbeFailure.notReady }
      try checkGate(request)
      _ = ACChromeWindowHost.devAction("keys:0:\u{1b}:53", window: sheet)
      return ["delivered": true]
    default:
      try checkAction(request, window: window)
    }

    func fixtureURL(_ url: String) -> Bool { url == "about:blank" || windowFixtureLoopback(url) }
    func tab(_ value: Any?) throws -> String {
      guard let tabId = value as? String, model.tabIds.contains(tabId) else { throw ProbeFailure.tabGone }
      return tabId
    }
    switch action {
    case "open":
      guard let raw = args["options"] as? [String: Any], Set(raw.keys).isSubset(of: ["url", "openerId", "background"])
      else { throw ProbeFailure.invalidArgument }
      if raw["url"] != nil {
        guard let url = raw["url"] as? String, fixtureURL(url) else { throw ProbeFailure.invalidArgument }
      }
      if raw["openerId"] != nil { _ = try tab(raw["openerId"]) }
      if raw["background"] != nil {
        guard let flag = raw["background"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
      }
      let options = try JSONValue.parse(String(decoding: JSONSerialization.data(withJSONObject: raw), as: UTF8.self))
      let result = try store.dispatch(Command("newTab", [.string(id), options]), origin: .native)
      guard let tabId = result.result?.string, !tabId.isEmpty else { throw ProbeFailure.notReady }
      return ["tabId": tabId]
    case "activate":
      _ = try store.dispatch(Command("activate", [.string(tab(args["tabId"]))]), origin: .native)
    case "navigate":
      guard let url = args["url"] as? String, fixtureURL(url) else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("navigate", [.string(tab(args["tabId"])), .string(url)]), origin: .native)
    case "select":
      guard let tabs = args["tabIds"] as? [String], tabs.count <= 32, tabs.allSatisfy(model.tabIds.contains)
      else { throw ProbeFailure.invalidArgument }
      _ = try store.dispatch(Command("setSelection", [.string(id), JSONValue(tabs)]), origin: .native)
    case "settings":
      guard let raw = args["settings"] as? [String: Any], !raw.isEmpty,
        Set(raw.keys).isSubset(of: ["tabLayout", "warnBeforeClosingLastTab", "appearance", "developerMode"])
      else { throw ProbeFailure.invalidArgument }
      let settings = try JSONValue.parse(String(decoding: JSONSerialization.data(withJSONObject: raw), as: UTF8.self))
      if raw["tabLayout"] != nil, !["sidebar", "top"].contains(settings["tabLayout"]?.string ?? "") { throw ProbeFailure.invalidArgument }
      if raw["appearance"] != nil, !["light", "dark"].contains(settings["appearance"]?.string ?? "") { throw ProbeFailure.invalidArgument }
      if raw["warnBeforeClosingLastTab"] != nil, settings["warnBeforeClosingLastTab"]?.bool == nil { throw ProbeFailure.invalidArgument }
      if let mode = raw["developerMode"] {
        guard let profiles = mode as? [String: [String: Any]], Set(profiles.keys) == [model.profileId],
          let scope = profiles[model.profileId], Set(scope.keys) == ["on", "off", "reload"], scope["reload"] as? String == "reload",
          let on = scope["on"] as? [String], let off = scope["off"] as? [String], on + off == ["127.0.0.1"]
        else { throw ProbeFailure.invalidArgument }
      }
      _ = try store.dispatch(Command("updateSettings", [settings]), origin: .native)
    case "closeWindow", "reopenWindow":
      let before = store.state
      guard before.windows.count >= (action == "closeWindow" ? 2 : 1) else { throw ProbeFailure.invalidArgument }
      let command = action == "closeWindow" ? Command("closeWindow", [.string(id)]) : Command("reopenClosedWindow")
      _ = try store.dispatch(command, origin: .native)
      WindowFixtureProbe.materialize(before: before, after: store.state)
      return ["tabWindow": Self.value(store.state.windowOrder.first { before.windows[$0] == nil })]
    case "developerSecurity", "developerType":
      guard let tabId = store.state.activeTabId(id), let url = store.state.tabs[tabId]?.url,
        windowFixtureLoopback(url) else { throw ProbeFailure.invalidArgument }
      if action == "developerSecurity" {
        return ["chromium": Self.value(await WindowFixtureProbe.chromiumSecurity(tabId))]
      }
      guard let text = args["text"] as? String,
        text == "junk" || (windowFixtureLoopback(text) && URLComponents(string: text)?.path == "/other"),
        window.firstResponder is NSTextView || window.firstResponder is NSTextField
      else { throw ProbeFailure.invalidArgument }
      _ = ACChromeWindowHost.devAction("type:" + text, window: window)
      return ["delivered": true]
    case "toolbarBackdrop":
      guard let active = store.state.activeTabId(id), active == (try tab(args["tabId"])),
        let dark = args["dark"] as? NSNumber, CFGetTypeID(dark) == CFBooleanGetTypeID()
      else { throw ProbeFailure.invalidArgument }
      return ["mounted": WindowFixtureProbe.mountToolbarBackdrop(windowId: id, tabId: active, dark: dark.boolValue, window: window)]
    case "enableSheets":
      return ["enabled": ACChromeWindowHost.devAction("alertSheets:1", window: window) == "1"]
    case "inspectClose":
      let title: String? = await withCheckedContinuation { reply in
        ShortcutRead.inspectClose(windowId: id) { reply.resume(returning: $0) }
      }
      return ["title": Self.value(title)]
    default:
      throw ProbeFailure.unsupported
    }
    return ["applied": true]
  }

  private func windowFixtureLoopback(_ url: String) -> Bool {
    guard url.utf8.count <= 2048, let parsed = URL(string: url), parsed.scheme == "http",
      parsed.host == "127.0.0.1", parsed.port != nil, parsed.user == nil, parsed.password == nil
    else { return false }
    return true
  }

  private func captionProbe(_ request: ProbeRequest) throws -> [String: Any] {
    guard let id = request.args["windowId"] as? String, !id.isEmpty, id.utf8.count <= 128 else { throw ProbeFailure.invalidArgument }
    guard let store = NativeStoreHandle.store, store.state.windows[id] != nil, let window = WindowHost.window(id: id)
    else { throw ProbeFailure.windowGone }
    let keys = Set(request.args.keys)
    switch request.command {
    case "window.caption":
      guard keys == ["windowId"] else { throw ProbeFailure.invalidArgument }
      guard let caption = WindowShellRead.caption(windowId: id) else { throw ProbeFailure.notReady }
      return caption
    case "window.captionReveal":
      guard keys == ["windowId", "progress"], let progress = Self.number(request.args["progress"]),
        (0...1).contains(progress) else { throw ProbeFailure.invalidArgument }
      try checkAction(request, window: window)
      guard let caption = WindowShellRead.revealCaption(windowId: id, progress: progress) else { throw ProbeFailure.notReady }
      return caption
    case "window.fullscreen":
      guard keys == ["windowId", "enabled"],
        let enabled = request.args["enabled"] as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID()
      else { throw ProbeFailure.invalidArgument }
      try checkAction(request, window: window)
      guard let raw = ACChromeWindowHost.devAction("fakeFullScreen:\(enabled.boolValue ? 1 : 0):0", window: window),
        let response = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
        let fullscreen = response["fullScreen"] as? Bool else { throw ProbeFailure.notReady }
      return ["handled": fullscreen == enabled.boolValue]
    case "window.appearance":
      guard keys == ["windowId", "appearance"], let appearance = request.args["appearance"] as? String,
        ["light", "dark"].contains(appearance) else { throw ProbeFailure.invalidArgument }
      try checkAction(request, window: window)
      _ = try store.dispatch(Command("updateSettings", [["appearance": .string(appearance)]]), origin: .native)
      return ["appearance": appearance]
    default:
      throw ProbeFailure.unsupported
    }
  }

  private func sidebarHoverClick(_ request: ProbeRequest) throws {
    let args = request.args
    guard Set(args.keys) == ["windowId", "hoverId", "clickId"],
      let windowId = args["windowId"] as? String, let hoverId = args["hoverId"] as? String,
      let clickId = args["clickId"] as? String,
      [windowId, hoverId, clickId].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 })
    else { throw ProbeFailure.invalidArgument }
    guard let store = NativeStoreHandle.store, store.state.windows[windowId] != nil,
      let window = WindowHost.window(id: windowId), let content = window.contentView
    else { throw ProbeFailure.windowGone }
    func point(_ id: String) -> CGPoint? {
      guard store.state.tabs[id]?.windowId == windowId, let frame = SidebarRefusalProbe.row(windowId: windowId, id: id),
        let x = frame["x"], let y = frame["y"], let width = frame["width"], let height = frame["height"],
        width > 0, height > 0 else { return nil }
      return CGPoint(x: x + min(width / 2, 60), y: y + height / 2)
    }
    guard !sidebarHoverInFlight, let hover = point(hoverId) else { throw ProbeFailure.notReady }
    try checkAction(request, window: window)
    sidebarHoverInFlight = true
    let initial = store.state.activeTabId(windowId)
    func pointer(_ point: CGPoint?) {
      let screen = point.map { point in
        let local = CGPoint(x: point.x, y: content.isFlipped ? point.y : content.bounds.height - point.y)
        return NSValue(point: window.convertPoint(toScreen: content.convert(local, to: nil)))
      }
      NotificationCenter.default.post(name: DevPointer.changed, object: screen)
    }
    begin(request)
    snapshotTasks[request.id] = Task { @MainActor in
      defer {
        pointer(nil)
        sidebarHoverInFlight = false
        snapshotTasks[request.id] = nil
      }
      do {
        pointer(nil)
        try await Task.sleep(for: .milliseconds(400))
        try checkAction(request, window: window)
        pointer(hover)
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        while ProcessInfo.processInfo.systemUptime < deadline {
          try await Task.sleep(for: .milliseconds(8))
          try checkAction(request, window: window)
          guard WindowHost.window(id: windowId) === window else { throw ProbeFailure.windowGone }
          let card = SidebarHoverCardRead.snapshot(windowId: windowId)
          guard card?["target"] as? String == hoverId, card?["phase"] as? String == "entering" else { continue }
          guard let click = point(clickId) else { throw ProbeFailure.notReady }
          let p = "\(click.x),\(click.y)"
          _ = ACChromeWindowHost.devAction("fakeActiveClicks", window: window)
          let down = ACChromeWindowHost.devAction("mouse:down:" + p, window: window)
          let ended: Void? = try? await Task.sleep(for: .milliseconds(70))
          if WindowHost.window(id: windowId) === window {
            _ = ACChromeWindowHost.devAction("mouse:up:" + p, window: window)
          }
          if ended == nil { return }
          let result: [String: Any] = ["card": hoverId, "before": Self.value(initial), "fading": true,
            "hit": Self.value(down)]
          finish(request, response: ["id": request.id, "protocol": 1, "result": result])
          return
        }
        finish(request, response: ["id": request.id, "protocol": 1, "result": ["fading": false]])
      } catch {
        let code = (error as? ProbeFailure)?.code ?? ProbeFailure.notReady.code
        finish(request, response: ["id": request.id, "protocol": 1, "error": ["code": code]])
      }
    }
  }

  private func sidebarBadgeProbe(_ request: ProbeRequest) throws -> [String: Any] {
    let args = request.args
    guard let id = args["windowId"] as? String, !id.isEmpty, id.utf8.count <= 128,
      let action = args["action"] as? String else { throw ProbeFailure.invalidArgument }
    guard let store = NativeStoreHandle.store, store.state.windows[id] != nil, let window = WindowHost.window(id: id)
    else { throw ProbeFailure.windowGone }
    let command: Command
    switch action {
    case "activate", "pinToTile":
      guard Set(args.keys) == ["windowId", "action", "tabId"],
        let tabId = args["tabId"] as? String, !tabId.isEmpty, tabId.utf8.count <= 128 else { throw ProbeFailure.invalidArgument }
      guard store.state.tabs[tabId]?.windowId == id else { throw ProbeFailure.tabGone }
      command = action == "activate" ? Command("activate", [.string(tabId)])
        : Command("pinTabs", [[.string(tabId)], true, false])
    case "setEnabled":
      guard Set(args.keys) == ["windowId", "action", "enabled"],
        let enabled = args["enabled"] as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID()
      else { throw ProbeFailure.invalidArgument }
      command = Command("updateSettings", [["showUnreadBadges": .bool(enabled.boolValue)]])
    default:
      throw ProbeFailure.invalidArgument
    }
    try checkAction(request, window: window)
    _ = try store.dispatch(command, origin: .native)
    return ["applied": true]
  }

  private func workspaceProbe(_ request: ProbeRequest) throws -> [String: Any] {
    guard let windowId = request.args["windowId"] as? String, !windowId.isEmpty, windowId.utf8.count <= 128,
      let host = NativeStore.shared, let store = NativeStoreHandle.store else { throw ProbeFailure.invalidArgument }
    guard let model = store.state.windows[windowId], !model.incognito,
      let window = WindowHost.window(id: windowId) else { throw ProbeFailure.windowGone }
    try checkGate(request)
    switch request.command {
    case "workspace.refusalSnapshot":
      guard Set(request.args.keys) == ["windowId"],
        store.state.windows.count == 1, store.state.tabs.count <= 32,
        store.state.tabs.values.allSatisfy({ $0.windowId == windowId }) else { throw ProbeFailure.invalidArgument }
      let captured = store.snapshot
      let state = captured.state.stateJSON
      let fields = ["tabs", "windows", "groups", "splits", "windowOrder", "selection", "selectionAnchors",
        "closedTabs", "closedGroups", "closedWindows", "parkedPins"]
      let fingerprints = Dictionary(uniqueKeysWithValues: fields.compactMap { field in
        state[field].map { value in
          let bytes = Data(value.text(sortedKeys: true).utf8)
          return (field, SHA256.hash(data: bytes).description)
        }
      })
      return ["revision": captured.rev, "frozen": NativeStoreHandle.frozen, "fingerprints": fingerprints,
        "renaming": SidebarRefusalProbe.renaming(windowId: windowId) as Any? ?? NSNull(),
        "sheet": window.attachedSheet != nil]
    case "workspace.freeze":
      guard Set(request.args.keys) == ["windowId"] else { throw ProbeFailure.invalidArgument }
      try checkAction(request, window: window)
      host.freeze()
      FrameUpdates.flush()
      return ["frozen": NativeStoreHandle.frozen]
    case "sidebar.row":
      guard Set(request.args.keys) == ["windowId", "id"], let id = request.args["id"] as? String,
        !id.isEmpty, id.utf8.count <= 128 else { throw ProbeFailure.invalidArgument }
      return ["frame": SidebarRefusalProbe.row(windowId: windowId, id: id) as Any? ?? NSNull()]
    case "newTab.armChip":
      guard Set(request.args.keys) == ["windowId", "tabId"], let targetId = request.args["tabId"] as? String,
        !targetId.isEmpty, targetId.utf8.count <= 128, let tabId = store.state.activeTabId(windowId),
        store.state.tabs[targetId]?.windowId == windowId else { throw ProbeFailure.invalidArgument }
      try checkAction(request, window: window)
      return ["armed": NewTabRead.armChipSelection(windowId: windowId, tabId: tabId, targetId: targetId)]
    case "pane.controls":
      guard Set(request.args.keys) == ["windowId", "kind"], let kind = request.args["kind"] as? String,
        ["siteControls", "zoom", "historyBack", "historyForward", "cliIndicatorOn", "cliIndicatorOff"].contains(kind),
        let tabId = store.state.activeTabId(windowId)
      else { throw ProbeFailure.invalidArgument }
      try checkAction(request, window: window)
      if kind.hasPrefix("cliIndicator") {
        PaneOverlayRead.setCliIndicator(shown: kind == "cliIndicatorOn")
        return ["opened": true]
      }
      if kind.hasPrefix("history") {
        return ["opened": PaneOverlayRead.openHistory(windowId: windowId, tabId: tabId, back: kind == "historyBack")]
      }
      return ["opened": PaneOverlayRead.openControls(tabId: tabId, kind: kind)]
    case "input.click":
      guard Set(request.args.keys) == ["windowId", "x", "y"],
        let x = Self.number(request.args["x"]), let y = Self.number(request.args["y"]),
        let frame = window.contentView?.superview?.bounds,
        x >= 0, y >= 0, x < frame.width, y < frame.height else { throw ProbeFailure.invalidArgument }
      try checkAction(request, window: window)
      let point = "\(x),\(y)"
      _ = ACChromeWindowHost.devAction("fakeActiveClicks", window: window)
      let target = ACChromeWindowHost.devAction("click:" + point, window: window) ?? ""
      return ["delivered": !target.isEmpty]
    default:
      throw ProbeFailure.unsupported
    }
  }
  #endif

  #if !SOLARA_NATIVE_ONLY
  static func recordReactNativeAtQuit() {
    guard let active, (try? active.files.recheck()) != nil else { return }
    let counts = ReactNativeDelegate.probeState(factory: (NSApp.delegate as? AppDelegate)?.factory)
    if let json = try? JSONSerialization.data(withJSONObject: counts, options: .sortedKeys),
      let line = String(data: json, encoding: .utf8) {
      NSLog("[react-native-probe] quit %@", line)
    }
  }
  #endif

  private static func storeUnavailableState() -> [String: Any] {
    var state = StoreUnavailableWindow.probeState()
    state["pid"] = getpid()
    state["handedOff"] = NativeStore.handedOff
    state["safeMode"] = NativeStore.safeMode
    let reason = NativeStore.safeModeRequestedAfterFailedOpen ? "requested" : NativeStore.safeModeAfterFailedLaunches ? "failedLaunches" : "option"
    state["safeModeReason"] = NativeStore.safeMode ? reason : NSNull()
    state["engineSafeMode"] = SolaraCoreHost.safeMode
    state["chromeWindows"] = SolaraCoreHost.chromeWindows.count
    #if !SOLARA_NATIVE_ONLY
    let factory = (NSApp.delegate as? AppDelegate)?.factory
    state["reactNativeStarted"] = factory != nil
    state["reactNative"] = ReactNativeDelegate.probeState(factory: factory)
    #else
    state["nativeOnly"] = true
    #endif
    state["nativeSetup"] = NativeLaunchSetup.probeFacts.merging([
      "downloadsHandler": SolaraCoreServices.downloadsHandler != nil, "engineEvents": SolaraCoreHost.eventHandler != nil,
      "chromeUI": SolaraCoreHost.chromeUIHandler != nil, "extensions": SolaraCoreServices.extensionsHandler != nil,
      "updaterStarts": AppUpdater.shared.startRequests, "updaterStarted": AppUpdater.shared.didStart, "tabPool": TabPoolRead.started, "steps": NativeLaunchSetup.probeSteps,
    ] as [String: Any]) { _, new in new }
    state["bundlePath"] = Bundle.main.bundleURL.path
    return state
  }

  private func reply(_ response: [String: Any], id: String, expiresAtMs: Int64?) {
    do {
      try ProbeReply.publish(response, id: id, expiresAtMs: expiresAtMs, checkGate: { try self.checkGate() }, write: { data, beforePublication in
        try self.files.reply(id: id, data: data, beforePublication: beforePublication)
      })
    } catch {
      NSLog("[solara-probe] reply: %@", String(describing: error))
    }
  }

  private func checkAction(_ request: ProbeRequest, window: NSWindow) throws {
    try checkGate(request)
    let windows = NSApp.windows
    try ProbeActionAdmission.check(mode: RunLoop.current.currentMode,
      hasModalWindow: NSApp.modalWindow != nil,
      hasAttachedSheet: window.attachedSheet != nil || windows.contains { $0.attachedSheet != nil },
      hasSheetParent: window.sheetParent != nil || windows.contains { $0.sheetParent != nil })
    try checkGate(request)
  }

  private func checkGate(_ request: ProbeRequest? = nil) throws {
    guard Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true,
      ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1",
      SolaraCoreTestHooksAllowed() else { throw ProbeFailure.testHooksDenied }
    try files.recheck()
    if let request, Int64(Date().timeIntervalSince1970 * 1000) >= request.expiresAtMs { throw ProbeFailure.timeout }
  }

  private func checkSnapshot(_ request: ProbeRequest) throws {
    if request.args["savedLogin"] == nil {
      try checkGate(request)
    } else {
      try snapshotRequests.check(id: request.id, expiresAtMs: request.expiresAtMs) { try self.checkGate() }
    }
  }

  private func begin(_ request: ProbeRequest) {
    let seconds = max(0, Double(request.expiresAtMs) / 1000 - Date().timeIntervalSince1970)
    pending[request.id] = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.snapshotTasks[request.id]?.cancel()
        self.cancellations.removeValue(forKey: request.id)?()
        self.finish(request, response: ["id": request.id, "protocol": 1, "error": ["code": ProbeFailure.timeout.code]])
      }
    }
  }

  private func finish(_ request: ProbeRequest, response: [String: Any]) {
    guard let timer = pending.removeValue(forKey: request.id) else { return }
    timer.invalidate()
    let cancel = cancellations.removeValue(forKey: request.id)
    do {
      try checkGate(request)
      reply(response, id: request.id, expiresAtMs: request.expiresAtMs)
    } catch {
      cancel?()
      reply(["id": request.id, "protocol": 1, "error": ["code": (error as? ProbeFailure)?.code ?? ProbeFailure.testHooksDenied.code]],
        id: request.id, expiresAtMs: request.expiresAtMs)
    }
  }

  private static func number(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
    return number.doubleValue
  }

  private func swipe(_ request: ProbeRequest) throws {
    let args = request.args
    guard Set(args.keys) == Set(["windowId", "x", "y", "steps", "ignorePreference"]),
      let windowId = args["windowId"] as? String, !windowId.isEmpty, windowId.utf8.count <= 256,
      let x = Self.number(args["x"]), let y = Self.number(args["y"]),
      x >= 0, y >= 0, x <= 32768, y <= 32768,
      let ignore = args["ignorePreference"] as? NSNumber, CFGetTypeID(ignore) == CFBooleanGetTypeID(),
      let steps = args["steps"] as? [[String: Any]], steps.count <= 128 else { throw ProbeFailure.invalidArgument }
    guard NativeStoreHandle.store?.state.windows[windowId] != nil,
      let window = WindowHost.window(id: windowId) else { throw ProbeFailure.windowGone }
    guard let content = window.contentView, x <= content.bounds.width, y <= content.bounds.height else { throw ProbeFailure.invalidArgument }
    var previousTime = 0.0
    for (index, step) in steps.enumerated() {
      guard Set(step.keys).isSubset(of: ["phase", "dx", "dy", "atMs", "timestampMs"]),
        let phase = step["phase"] as? String, ["began", "changed", "ended", "cancelled", "swipe"].contains(phase),
        let dx = Self.number(step["dx"]), abs(dx) <= 1000,
        let at = Self.number(step["atMs"]), at >= previousTime, at <= 5000,
        index != 0 || at == 0,
        step["dy"] == nil || Self.number(step["dy"]).map({ abs($0) <= 1000 }) == true,
        step["timestampMs"] == nil || Self.number(step["timestampMs"]) == at else { throw ProbeFailure.invalidArgument }
      previousTime = at
    }
    if let first = steps.first, let last = steps.last {
      if first["phase"] as? String == "swipe" {
        guard steps.count == 1 else { throw ProbeFailure.invalidArgument }
      } else {
        guard steps.count >= 2, first["phase"] as? String == "began",
          ["ended", "cancelled"].contains(last["phase"] as? String ?? ""),
          steps.dropFirst().dropLast().allSatisfy({ $0["phase"] as? String == "changed" }) else { throw ProbeFailure.invalidArgument }
      }
    }
    guard Int64(Date().timeIntervalSince1970 * 1000) + Int64(previousTime) + 250 < request.expiresAtMs else { throw ProbeFailure.invalidArgument }
    guard !swipeInFlight else { throw ProbeFailure.notReady }
    try checkAction(request, window: window)
    swipeInFlight = true
    begin(request)
    var failure: ProbeFailure?
    let cancel = SwipeInput.perform(windowNumber: window.windowNumber, x: x, y: y, steps: steps, ignorePreference: ignore.boolValue, shouldContinue: { [weak self] in
      guard let self else { return false }
      do {
        try checkAction(request, window: window)
        guard pending[request.id] != nil else { throw ProbeFailure.timeout }
        return true
      } catch {
        failure = (error as? ProbeFailure) ?? .testHooksDenied
        return false
      }
    }) { [weak self] result in
      guard let self else { return }
      swipeInFlight = false
      if let failure {
        finish(request, response: ["id": request.id, "protocol": 1, "error": ["code": failure.code]])
      } else {
        finish(request, response: ["id": request.id, "protocol": 1, "result": result])
      }
    }
    if pending[request.id] != nil { cancellations[request.id] = { failure = .timeout; cancel() } }
  }

  private func validateSnapshot(_ request: ProbeRequest) throws -> (origin: String, username: String)? {
    try checkSnapshot(request)
    guard Set(request.args.keys).isSubset(of: ["windowId", "dropTargets", "viewFrames", "hitPoint", "reactBlockerStep", "savedLogin", "hoverPresentation", "hoverArea", "textFields", "shortcuts", "shortcutTable", "shortcutTrace", "fields", "swipeTracePage", "swipeTraceStartNs", "swipeTraceSequence", "pages", "stripPoints", "topStrip", "stripTrace", "stripLabels", "dragPoints", "tabDrag", "fileDropAfter"]),
      request.args["windowId"] == nil || request.args["windowId"] is String else { throw ProbeFailure.invalidArgument }
    if let raw = request.args["dragPoints"] {
      guard let points = raw as? [[String: Any]], points.count <= 16,
        request.args["windowId"] is String else { throw ProbeFailure.invalidArgument }
      for point in points {
        guard Set(point.keys) == Set(["x", "y"]), let x = Self.number(point["x"]), let y = Self.number(point["y"]),
          x >= 0, y >= 0, x <= 32768, y <= 32768 else { throw ProbeFailure.invalidArgument }
      }
    }
    if let fields = request.args["fields"] {
      guard let fields = fields as? [String], fields.count <= 128,
        fields.allSatisfy({ field in
          let parts = field.split(separator: ".", omittingEmptySubsequences: false)
          return field.utf8.count <= 80 && parts.count == 2 && ["root", "windows", "tabs"].contains(String(parts[0])) &&
            !parts[1].isEmpty && parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) &&
            !(parts[0] == "root" && ["windows", "tabs"].contains(String(parts[1])))
        }) else { throw ProbeFailure.invalidArgument }
    }
    if let titles = request.args["shortcutTable"] {
      guard let titles = titles as? [String], titles.count <= 16,
        titles.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 }) else { throw ProbeFailure.invalidArgument }
    }
    if let trace = request.args["shortcutTrace"] {
      guard let trace = trace as? NSNumber, CFGetTypeID(trace) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
    }
    if let shortcuts = request.args["shortcuts"] {
      guard let shortcuts = shortcuts as? NSNumber, CFGetTypeID(shortcuts) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
    }
    if let value = request.args["tabDrag"] {
      guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
    }
    if let value = request.args["fileDropAfter"] {
      guard let after = Self.number(value), after >= 0, after <= 9007199254740991,
        after.rounded(.down) == after, request.args["tabDrag"] as? Bool == true else { throw ProbeFailure.invalidArgument }
    }
    if let value = request.args["stripLabels"] {
      guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
    }
    if let value = request.args["stripTrace"] {
      guard let trace = value as? String, ["group", "slot", "glow", "peek", "dock"].contains(trace),
        request.args["topStrip"] as? Bool == true, request.args["windowId"] is String else { throw ProbeFailure.invalidArgument }
    }
    if let value = request.args["topStrip"] {
      guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
    }
    if let value = request.args["stripPoints"] {
      guard let points = value as? [[NSNumber]], points.count <= 4, request.args["windowId"] is String,
        points.allSatisfy({ $0.count == 2 && $0.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite && $0.doubleValue >= 0 && $0.doubleValue <= 32768 }) }) else { throw ProbeFailure.invalidArgument }
    }
    if let value = request.args["pages"] {
      guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
    }
    if let value = request.args["swipeTracePage"] {
      guard let page = Self.number(value), page.rounded(.down) == page, page >= 0, page < 32 else { throw ProbeFailure.invalidArgument }
    }
    if let value = request.args["swipeTraceStartNs"] {
      guard let startNs = value as? String, !startNs.isEmpty, startNs.utf8.count <= 32,
        startNs.utf8.allSatisfy({ (48...57).contains($0) }) else { throw ProbeFailure.invalidArgument }
    }
    if let value = request.args["swipeTraceSequence"] {
      guard request.args["swipeTraceStartNs"] is String, let sequence = Self.number(value),
        sequence >= 1, sequence <= 9007199254740991, sequence.rounded(.down) == sequence else { throw ProbeFailure.invalidArgument }
    }
    if let textFields = request.args["textFields"] {
      guard let textFields = textFields as? NSNumber, CFGetTypeID(textFields) == CFBooleanGetTypeID() else { throw ProbeFailure.invalidArgument }
    }
    let dropTargets = request.args["dropTargets"] as? [[String: Any]] ?? []
    let viewFrames = request.args["viewFrames"] as? [String] ?? []
    let hitPoint = request.args["hitPoint"] as? [Double]
    let blockerStep = request.args["reactBlockerStep"] as? Double
    let hoverPresentation = request.args["hoverPresentation"] as? [Double]
    let hoverArea = request.args["hoverArea"] as? String
    let dropTypes = Set(["public.file-url", "public.url", "public.utf8-plain-text"])
    guard request.args["dropTargets"] == nil || request.args["dropTargets"] is [[String: Any]],
      request.args["viewFrames"] == nil || request.args["viewFrames"] is [String],
      request.args["hitPoint"] == nil || hitPoint?.count == 2,
      request.args["reactBlockerStep"] == nil || (blockerStep != nil && blockerStep! >= 8 && blockerStep! <= 64),
      request.args["hoverPresentation"] == nil || ((request.args["hoverPresentation"] as? [NSNumber])?.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() }) == true && hoverPresentation?.count == 6 && hoverPresentation!.allSatisfy({ $0.isFinite && abs($0) <= 10000 }) && hoverPresentation![2] > 0 && hoverPresentation![2] <= hoverPresentation![3] && hoverPresentation![4] > 0 && hoverPresentation![4] <= hoverPresentation![5]),
      request.args["hoverArea"] == nil || hoverArea.map({ ["sidebar", "topStrip", "downloads"].contains($0) }) == true,
      dropTargets.count <= 12, viewFrames.count <= 4,
      viewFrames.allSatisfy({ ["PopoverView", "SidebarTabCardView", "SidebarFolderPanelView", "FolderPanelRow#0", "FolderPanelRow#1", "FolderPanelRow#2", "SplitChromeView", "MeetingAlertFrameView", "NativeDeviceChooserView", "NativePromptView", "NativePromptView^3", "PromptPressable#0", "PromptPressable#1", "PromptPressable#2", "PromptPressable#3", "PromptPressable#4", "PromptPressable#5"].contains($0) }),
      dropTargets.allSatisfy({ sample in
        sample.count == 3 && (sample["x"] as? Double)?.isFinite == true &&
          (sample["y"] as? Double)?.isFinite == true &&
          (sample["type"] as? String).map(dropTypes.contains) == true
      }) else { throw ProbeFailure.invalidArgument }
    if let query = request.args["savedLogin"] {
      guard let query = query as? [String: Any], Set(query.keys) == Set(["origin", "username"]),
        let origin = query["origin"] as? String, origin.utf8.count <= 2048,
        let username = query["username"] as? String, username.utf8.count <= 256,
        !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
        let components = URLComponents(string: origin), let scheme = components.scheme, ["http", "https"].contains(scheme),
        let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
        components.path.isEmpty || components.path == "/", components.query == nil, components.fragment == nil,
        let url = components.url else { throw ProbeFailure.invalidArgument }
      let canonical = url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      return (canonical, username)
    }
    return nil
  }

  private func lookupSavedLogin(_ request: ProbeRequest) async throws -> [String: Any]? {
    guard let query = try validateSnapshot(request) else { return nil }
    let exists = await SavedLoginRead.exists(origin: query.origin, username: query.username)
    return ["exists": exists]
  }

  private func snapshot(_ request: ProbeRequest, savedLogin: [String: Any]?) throws -> [String: Any] {
    let dragPoints = request.args["dragPoints"] as? [[String: Any]] ?? []
    let shortcuts = request.args["shortcuts"] as? Bool ?? false
    let shortcutTitles = request.args["shortcutTable"] as? [String]
    let shortcutTrace = request.args["shortcutTrace"] as? Bool ?? false
    let tabDrag = request.args["tabDrag"] as? Bool ?? false
    let fileDropAfter = Self.number(request.args["fileDropAfter"])
    let topStrip = request.args["topStrip"] as? Bool ?? false
    let stripTrace = request.args["stripTrace"] as? String
    let stripLabels = request.args["stripLabels"] as? Bool ?? false
    let readPages = request.args["pages"] as? Bool ?? false
    let swipeTracePage = Self.number(request.args["swipeTracePage"]).map { Int($0) }
    let swipeTraceStartNs = request.args["swipeTraceStartNs"] as? String
    let swipeTraceSequence = Self.number(request.args["swipeTraceSequence"]).map { Int($0) }
    let textFields = request.args["textFields"] as? Bool ?? false
    let dropTargets = request.args["dropTargets"] as? [[String: Any]] ?? []
    let viewFrames = request.args["viewFrames"] as? [String] ?? []
    let hitPoint = request.args["hitPoint"] as? [Double]
    let blockerStep = request.args["reactBlockerStep"] as? Double
    let hoverPresentation = request.args["hoverPresentation"] as? [Double]
    let hoverArea = request.args["hoverArea"] as? String
    guard let store = NativeStoreHandle.store else { throw ProbeFailure.notReady }
    let wanted = request.args["windowId"] as? String
    if let wanted, wanted != "settings", store.state.windows[wanted] == nil { throw ProbeFailure.windowGone }
    var initial = store.snapshot
    var final = initial
    for attempt in 0..<2 {
      let state = initial.state
      let ids = wanted == "settings" ? [] : wanted.map { [$0] } ?? state.windowOrder
      let engineWindows = SolaraCoreHost.chromeWindows
      var windows: [[String: Any]] = try ids.compactMap { id in
        guard let model = state.windows[id] else { return nil }
        let window = WindowHost.window(id: id)
        let exactChrome = window.flatMap { window in
          engineWindows.first { ($0["window"] as? Int) == window.windowNumber }
        }
        let chrome = exactChrome ?? engineWindows.first { entry in
          guard entry["hasRoot"] as? Bool == true, let text = entry["frame"] as? String else { return false }
          let frame = NSRectFromString(text)
          if let window { return abs(frame.minX - window.frame.minX) < 2 && abs(frame.width - window.frame.width) < 2 }
          guard let saved = model.frame, saved.count == 4 else { return false }
          return abs(frame.minX - CGFloat(saved[0])) < 2 && abs(frame.width - CGFloat(saved[2])) < 2
        }
        let chromeNumber = chrome?["window"] as? Int
        let chromeWindow = chromeNumber.flatMap { NSApp.window(withWindowNumber: $0) }
        let frame = (chromeWindow ?? window).map { NSRect(origin: .zero, size: $0.frame.size) }
        let selections: [[String: Any]] = model.tabIds.compactMap { tabId in
          guard let selection = PaneOverlayRead.selection(windowId: id, tabId: tabId) else { return nil }
          return ["id": "selection.\(tabId)", "kind": "selection", "tabId": tabId,
            "visible": !(selection["hidden"] as? Bool ?? true),
            "opacity": selection["opacity"] ?? NSNull(),
            "frame": Self.rect(selection["bar"]),
            "controls": [["id": "search", "frame": Self.rect(selection["button"])]],
            "area": Self.rect(selection["area"]), "above": selection["above"] ?? NSNull()]
        }
        var overlays = selections
        for tabId in model.tabIds {
          if let zoom = PaneOverlayRead.zoom(windowId: id, tabId: tabId) { overlays.append(Self.popover(zoom, kind: "zoom", tabId: tabId)) }
          if let find = PaneOverlayRead.find(windowId: id, tabId: tabId) { overlays.append(Self.popover(find, kind: "find", tabId: tabId)) }
          if let site = PaneOverlayRead.site(windowId: id, tabId: tabId) { overlays.append(Self.popover(site, kind: "siteControls", tabId: tabId)) }
          if let history = PaneOverlayRead.history(windowId: id, tabId: tabId) { overlays.append(Self.popover(history, kind: "history", tabId: tabId)) }
          if let sadTab = PaneOverlayRead.sadTab(windowId: id, tabId: tabId) { overlays.append(Self.sadTabOverlay(sadTab, tabId: tabId)) }
          if let bubble = PaneOverlayRead.statusBubble(windowId: id, tabId: tabId), bubble["mounted"] as? Bool == true {
            overlays.append(Self.statusBubbleOverlay(bubble, tabId: tabId, text: safeURL(bubble["text"] as? String ?? "")))
          }
          if let swipe = PaneOverlayRead.swipe(windowId: id, tabId: tabId), swipe["shown"] as? Bool == true {
            overlays.append(["id": "swipe.\(tabId)", "kind": "swipe", "tabId": tabId, "visible": true,
              "confirmed": swipe["confirmed"] ?? NSNull(), "direction": swipe["direction"] ?? NSNull(),
              "items": (swipe["items"] as? [String])?.count ?? 0, "list": swipe["list"] ?? NSNull(),
              "frame": Self.rect(swipe["frame"]), "area": Self.rect(swipe["area"])])
          }
          if let pill = PaneOverlayRead.cliPill(windowId: id, tabId: tabId) {
            overlays.append(["id": "cliPill.\(tabId)", "kind": "cliPill", "tabId": tabId, "visible": pill["shown"] as? Bool == true,
              "progress": pill["progress"] ?? NSNull(), "frame": Self.rect(pill["pill"]), "area": Self.rect(pill["frame"])])
          }
        }
        if let toast = PaneOverlayRead.toast(windowId: id) {
          overlays.append(["id": "toast", "kind": "toast", "visible": true, "title": toast["title"] ?? NSNull(),
            "appear": toast["appear"] ?? NSNull(), "frame": Self.rect(toast["frame"])])
        }
        if let downloads = DownloadsPanelRead.panel(windowId: id) { overlays.append(Self.downloadsOverlay(downloads)) }
        let focusedURL = OmniboxRead.focusedURL(windowId: id).map { source -> [String: Any] in
          ["field": source["field"] ?? NSNull(), "value": safeURL(source["value"] as? String ?? ""),
            "selection": source["selection"] ?? NSNull()]
        }
        let omnibox = OmniboxRead.bar(windowId: id).map { source -> [String: Any] in
          let items = source["items"] as? [[String: Any]] ?? []
          var rows: [[String: Any]] = []
          for item in items.prefix(shortcuts ? 0 : 64) {
            let title = (item["title"] as? String).map { String($0.prefix(512)) }
            rows.append(["kind": Self.value(item["kind"] as? String),
              "url": safeURL(item["url"] as? String ?? ""), "title": Self.value(title),
              "tabId": Self.value(item["tabId"] as? String)])
          }
          var snapshot: [String: Any] = ["variant": Self.value(source["variant"] as? String), "source": Self.value(source["source"] as? String),
            "open": Self.value(source["mounted"] as? Bool), "focused": Self.value(source["focused"] as? Bool),
            "typed": omniboxText(source["typed"] as? String), "value": omniboxText(source["value"] as? String),
            "completion": omniboxText(source["completion"] as? String),
            "selectedIndex": Self.value(source["selected"] as? Int), "rows": rows]
          #if DEBUG
          snapshot["fieldSelection"] = source["fieldSelection"] ?? NSNull()
          snapshot["frame"] = source["frame"] ?? NSNull()
          #endif
          return snapshot
        }
        var dropSamples: [[String: Any]] = []
        var frames: [String: Any] = [:]
        if let chromeNumber {
          for sample in dropTargets {
            let x = sample["x"] as! Double
            let y = sample["y"] as! Double
            let type = sample["type"] as! String
            let target = PagesRead.dropTarget(windowNumber: chromeNumber, x: x, y: y, type: type)
            dropSamples.append(["x": x, "y": y, "type": type, "view": target["view"] ?? NSNull(), "chain": target["chain"] ?? []])
          }
          for needle in viewFrames { frames[needle] = PagesRead.viewFrame(windowNumber: chromeNumber, needle: needle) }
        }
        var toolbarStates: [String: Any] = [:]
        for tabId in model.tabIds {
          if let toolbar = ToolbarStateRead.snapshot(windowId: id, tabId: tabId) { toolbarStates[tabId] = toolbar }
        }
        var media: [String: Any] = [:]
        for kind in ["media.sidebarPlayer", "media.hoverPlayer", "media.cliPill", "media.castPicker", "media.sharePicker", "media.shareBar", "littleSolara.bar"] {
          media[kind] = MediaRead.rows(kind: kind, windowId: id)
        }
        let hitSlot = hitPoint.flatMap { WindowShellRead.hitSlot(windowId: id, x: $0[0], y: $0[1]) }
        let hitView = hitPoint.flatMap { WindowShellRead.hitView(windowId: id, x: $0[0], y: $0[1]) }
        var dragPointSamples: [[String: Any]] = []
        if let chromeNumber {
          for point in dragPoints {
            let x = point["x"] as! Double, y = point["y"] as! Double
            dragPointSamples.append(["x": x, "y": y, "hit": Self.dragString(DragPointRead.hit(windowNumber: chromeNumber, x: x, y: y), limit: 4096)])
          }
        }
        var shortcutFields: [[String: Any]] = []
        if shortcuts, let chromeNumber {
          for field in WindowAccessibilityRead.shortcutFields(windowNumber: chromeNumber) {
            shortcutFields.append(["role": field["role"] ?? NSNull(), "label": field["label"] ?? NSNull(),
              "value": omniboxText(field["value"] as? String)])
          }
        }
        var stripPoints: [[String: Any]] = []
        if let points = request.args["stripPoints"] as? [[Double]], let chromeNumber,
          let frameView = (chromeWindow ?? window)?.contentView?.superview {
          guard points.allSatisfy({ $0[0] <= frameView.bounds.width && $0[1] <= frameView.bounds.height }) else { throw ProbeFailure.invalidArgument }
          for source in WindowPointRead.samples(windowNumber: chromeNumber, points: points, labels: stripLabels) {
            var row = source
            for key in ["tip", "ax"] {
              if let text = source[key] as? String { row[key] = labelText(text) }
            }
            stripPoints.append(row)
          }
        }
        let responder = (chromeWindow ?? window)?.firstResponder.map { NSStringFromClass(type(of: $0)) }
        let textFieldCount = textFields ? chromeNumber.flatMap { WindowAccessibilityRead.textFieldCount(windowNumber: $0) } : nil
        return ["id": id, "kind": model.fields.kind ?? "browser", "profileId": model.profileId,
          "incognito": model.incognito, "order": state.windowOrder.firstIndex(of: id) ?? 0,
          "key": window?.isKeyWindow ?? false, "visible": window?.isVisible ?? false,
          "occluded": NSNull(), "frame": Self.value(frame.map(Self.rectFromWindow)),
          "accessibilityLayers": Self.value(WindowShellRead.accessibilityReach(windowId: id)),
          "split": Self.value(SplitChromeRead.snapshot(windowId: id)),
          "tour": Self.value(ToolTourRead.snapshot(windowId: id)),
          "folderPanel": Self.value(FolderPanelRead.snapshot(windowId: id)),
          "iconPicker": Self.value(SidebarIconPickerRead.snapshot(windowId: id)),
          "shell": Self.value(WindowShellRead.snapshot(windowId: id)),
          "shellHover": Self.value(WindowShellRead.hoverMeasurements(windowId: id)),
          "sidebarShell": Self.value(SidebarShellRead.snapshot(windowId: id)),
          "sidebarChromeMetrics": Self.value(SidebarChromeRead.snapshot(windowId: id)),
          "sidebarAddressBar": Self.value(SidebarAddressBarRead.snapshot(windowId: id)),
          "toolbarHosts": ToolbarRead.snapshot(windowId: id),
          "topStrip": topStrip ? Self.value(TopStripRead.snapshot(windowId: id, trace: stripTrace)) : NSNull(), "stripPoints": stripPoints,
          "sidePanel": Self.value(SidePanelRead.snapshot(windowId: id)),
          "sheet": Self.value(SheetRead.snapshot(windowId: id)),
          "hoverCard": Self.value(SidebarHoverCardRead.snapshot(windowId: id)),
          "hoverPresentation": Self.value(hoverPresentation.flatMap { SidebarHoverCardRead.presentation(windowId: id, sample: $0) }),
          "hoverPresentationTrace": SidebarHoverCardRead.trace(windowId: id),
          "hoverLayout": Self.value(hoverArea.flatMap { HoverLayoutRead.snapshot(windowId: id, area: $0) }),
          "reactBlockers": Self.value(blockerStep.flatMap { WindowShellRead.reactBlockers(windowId: id, step: $0) }),
          "dropTargets": dropSamples, "viewFrames": frames, "hitSlot": Self.value(hitSlot), "hitView": Self.value(hitView),
          "firstResponder": Self.value(responder),
          "newTab": Self.value(model.activeTabIds[model.profileId].flatMap { NewTabRead.snapshot(windowId: id, tabId: $0) }),
          "shortcuts": shortcuts || shortcutTrace ? ShortcutRead.snapshot(windowId: id, focusTrace: shortcutTrace) as Any : NSNull(),
          "shortcutTable": shortcutTitles.map { ShortcutRead.table(titles: $0) } ?? [], "shortcutFields": shortcutFields,
          "sidebarDrag": tabDrag ? Self.value(SidebarDragRead.snapshot(windowId: id).map(Self.sidebarDrag)) : NSNull(), "dragPoints": dragPointSamples,
          "savedFrame": Self.dragNumbers(model.frame, count: 4),
          "screenFrame": Self.dragNumbers((chromeWindow ?? window).map { [$0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height] }, count: 4),
          "panelOpen": state.windowUi[id]?.panelOpen ?? false, "sidebarOpen": model.sidebarOpen,
          "activeTabIds": Dictionary(uniqueKeysWithValues: model.activeTabIds.map { ($0.key, $0.value) }),
          "textFieldCount": Self.value(textFieldCount),
          "media": media, "mediaKinds": MediaRead.kinds,
          "paneOverlays": Self.value(PaneOverlayRead.snapshot(windowId: id)),
          "toolbarStates": toolbarStates, "bookmarks": readPages ? pageBookmarks(windowId: id) as Any : NSNull(),
          "pager": Self.value(SwipeRead.pager(windowId: id)), "profilePager": Self.value(ProfilePagerRead.snapshot(windowId: id)),
          "contentFrame": Self.value(window?.contentView.map { Self.rectFromWindow($0.bounds) }),
          "chromeWindowNumber": Self.value(chromeNumber),
          "selectedTabId": Self.value(model.activeTabIds[model.profileId]),
          "selectedTabIds": NSNull(), "tabIds": model.tabIds,
          "spaces": NSNull(), "panes": NSNull(), "focus": NSNull(), "focusedURL": Self.value(focusedURL),
          "omnibox": Self.value(omnibox), "overlays": overlays,
          "views": NSNull()]
      }
      if wanted == nil || wanted == "settings", let settingsWindow = WindowHost.window(id: "settings"),
        let settings = SettingsRead.snapshot() {
        windows.append(["id": "settings", "kind": "settings", "visible": settingsWindow.isVisible,
          "frame": Self.rectFromWindow(NSRect(origin: .zero, size: settingsWindow.frame.size)),
          "omnibox": Self.value(nil), "overlays": [], "settings": settings])
      }
      let allowedIds = Set(ids)
      let tabs: [[String: Any]] = state.tabs.keys.sorted().compactMap { id in
        guard let tab = state.tabs[id], allowedIds.contains(tab.windowId) else { return nil }
        return ["id": id, "windowId": tab.windowId, "profileId": tab.profileId,
          "url": safeURL(tab.url), "title": String(tab.title.prefix(512)),
          "customTitle": Self.value(tab.customTitle.map { String($0.prefix(512)) }),
          "customIcon": Self.value(tab.customIcon),
          "pinned": tab.pinned, "newTabPlaceholder": tab.newTabPlaceholder == true, "tileFolderId": Self.dragString(tab.tileFolder?.id), "pinnedAsRow": tab.pinnedAsRow ?? false, "loading": NSNull(), "live": Self.value(TabPoolRead.live(id)),
          "visible": NSNull(), "zoom": tab.zoom,
          "find": ["open": state.find[id]?.json["open"]?.truthy ?? false,
            "query": String((state.find[id]?.json["query"]?.string ?? "").prefix(512)),
            "count": Self.value(state.find[id]?.json["count"]?.int), "active": state.find[id]?.json["active"]?.int ?? 0]]
      }
      var groups: [[String: Any]] = []
      for id in tabDrag ? state.groups.keys.sorted() : [] {
        guard let group = state.groups[id], allowedIds.contains(group.windowId) else { continue }
        groups.append(["id": Self.dragString(id), "windowId": Self.dragString(group.windowId),
          "tabIds": Self.dragStrings(group.tabIds), "pinned": group.pinned])
        if groups.count == 60 { break }
      }
      var splits: [[String: Any]] = []
      for id in tabDrag ? state.splits.keys.sorted() : [] {
        guard let split = state.splits[id], allowedIds.contains(split.windowId) else { continue }
        splits.append(["id": Self.dragString(id), "windowId": Self.dragString(split.windowId),
          "tabIds": Self.dragStrings(split.tabIds)])
        if splits.count == 60 { break }
      }
      var fileDragURLs: [Any] = []
      for url in tabDrag ? Array(FileDragRead.urls.prefix(16)) : [] { fileDragURLs.append(safeURL(url)) }
      for url in tabDrag ? Array(DownloadDragRead.urls.prefix(16)) : [] { fileDragURLs.append(safeURL(url)) }
      var fileDropResults: [[String: Any]] = []
      if tabDrag, let fileDropAfter {
        for row in FileDragRead.results.suffix(32) {
          guard let sequence = Self.dragSequence(row["sequence"]), sequence > fileDropAfter,
            let windowId = row["windowId"] as? String, allowedIds.contains(windowId) else { continue }
          fileDropResults.append(["sequence": sequence, "windowId": String(windowId.prefix(128)),
            "phase": Self.dragString(row["phase"], limit: 32), "result": Self.dragString(row["result"], limit: 512)])
        }
      }
      var profiles: [[String: Any]] = []
      for id in state.profileOrder {
        guard let profile = state.profiles[id] else { continue }
        profiles.append(["id": id, "name": String(profile.name.prefix(512)), "dataId": profile.dataId ?? id])
      }
      let pages = readPages ? pageSnapshots() : [:]
      var chromeWindows: [[String: Any]] = []
      for source in SolaraCoreHost.chromeWindows {
        var row: [String: Any] = [:]
        for key in ["window", "hasRoot", "profile", "group", "visible"] {
          if let value = source[key] { row[key] = value }
        }
        chromeWindows.append(row)
      }
      let upscaling = VideoUpscalingRead.snapshot()
      let upscalingTabs: [[String: Any]] = (upscaling["tabs"] as? [[String: Any]] ?? []).map { entry in
        ["tabId": entry["tabId"] ?? NSNull(), "url": safeURL(entry["url"] as? String ?? ""),
          "allowed": entry["allowed"] ?? NSNull()]
      }
      let upscalingWindows: [[String: Any]] = (upscaling["windows"] as? [[String: Any]] ?? []).map { entry in
        ["key": entry["key"] ?? NSNull(), "visible": entry["visible"] ?? NSNull(),
          "miniaturized": entry["miniaturized"] ?? NSNull(), "occlusionVisible": entry["occlusionVisible"] ?? NSNull(),
          "littleSolara": entry["littleSolara"] ?? NSNull(), "internal": entry["internal"] ?? NSNull(),
          "focusedTab": safeURL(entry["focusedTab"] as? String ?? "")]
      }
      let videoUpscaling: [String: Any] = ["tabs": upscalingTabs, "windows": upscalingWindows,
        "enabled": upscaling["enabled"] ?? NSNull(), "lowPower": upscaling["lowPower"] ?? NSNull(),
        "thermalPressure": upscaling["thermalPressure"] ?? NSNull(), "appActive": upscaling["appActive"] ?? NSNull()]
      final = store.snapshot
      if final.rev == initial.rev || attempt == 1 {
        try checkSnapshot(request)
        let windowDragCount = WindowDragRead.count
        let swipeHaptics = SwipeRead.haptics
        let shellHaptics = ShellHapticRead.snapshot
        let swipePerformed = swipeHaptics["performed"] as? Int ?? 0
        let swipeSuppressed = swipeHaptics["suppressed"] as? Int ?? 0
        let shellPerformed = shellHaptics["performed"] as? Int ?? 0
        let shellSuppressed = shellHaptics["suppressed"] as? Int ?? 0
        let haptics: [String: Any] = ["performed": swipePerformed + shellPerformed, "suppressed": swipeSuppressed + shellSuppressed,
          "swipe": swipeHaptics, "shell": shellHaptics]
        try checkSnapshot(request)
        let result: [String: Any] = ["schema": 1,
          "storeRevision": initial.rev, "endRevision": final.rev, "capturedAtNs": DispatchTime.now().uptimeNanoseconds,
          "consistent": final.rev == initial.rev,
          "coordinateSpace": ["origin": "windowContentTopLeft", "unit": "point", "displayScale": windowScale(ids)],
          "focusedWindowId": Self.value(state.ui.focusedWindowId), "poolAvailable": TabPoolRead.available,
          "hostedKinds": HostedRead.kinds, "sidePanelLiveViews": SidePanelRead.liveViews,
          "settings": ["extensionSidePanelWidth": state.settings["extensionSidePanelWidth"]?.number ?? 360],
          "windowDragCount": windowDragCount, "onboarding": OnboardingRead.snapshot(), "newTabAvailable": NewTabRead.available, "swipeSimulation": SwipeRead.snapshot(tracePage: swipeTracePage, traceStartNs: swipeTraceStartNs, traceSequence: swipeTraceSequence), "haptics": haptics,
          "videoUpscaling": videoUpscaling, "savedLogin": Self.value(savedLogin),
          "groups": groups, "splits": splits, "dragPreview": tabDrag ? Self.dragPreview(DragPreviewRead.snapshot) : [:], "tabDrag": tabDrag ? Self.tabDrag(TabDragRead.snapshot) : [:],
          "fileDragURLs": fileDragURLs, "fileDropResults": fileDropResults,
          "fileDropSequence": Self.dragSequence(FileDragRead.results.last?["sequence"]) ?? 0,
          "calendar": readPages ? PageCalendarRead.snapshot() as Any : NSNull(), "hoverStats": HoverStatsRead.snapshot(), "hoverStatsLive": HoverStatsRead.current(),
          "windows": windows, "tabs": tabs, "closedTabIds": state.closedTabs.map(\.id), "downloads": ["count": state.downloads.count, "finished": state.downloads.filter { $0.state == "finished" }.count, "ids": state.downloads.map(\.id)], "profiles": profiles, "profileOrder": state.profileOrder, "pages": pages["pages"] ?? NSNull(), "pageFrames": pages["frames"] ?? NSNull(), "chromeWindows": chromeWindows,
          "capabilities": ["available": ["windows.frame", "windows.chromeWindowNumber", "windows.accessibilityLayers", "windows.focusedURL", "windows.omnibox", "windows.split", "windows.tour", "windows.folderPanel", "windows.iconPicker", "windows.shell", "windows.sidebarShell", "windows.sidebarChromeMetrics", "windows.sidebarAddressBar", "windows.hoverCard", "windows.reactBlockers", "windows.dropTargets", "windows.viewFrames", "windows.hitSlot", "windows.hitView", "windows.firstResponder", "windows.textFieldCount", "windows.media", "windows.media.labels", "windows.mediaKinds", "windows.paneOverlays", "poolAvailable", "onboarding", "newTabAvailable", "windowDragCount", "swipeSimulation", "haptics", "videoUpscaling", "savedLogin", "tabs.url", "tabs.title", "tabs.customTitle", "tabs.customIcon", "tabs.zoom", "windows.overlays.selection", "windows.overlays.zoom", "windows.overlays.find", "windows.overlays.siteControls", "windows.overlays.history", "windows.overlays.downloads", "windows.overlays.sadTab", "downloads.count", "downloads.finished", "windows.settings.layout", "windows.settings.search", "windows.toolbarStates", "hostedKinds", "windows.hoverPresentation", "windows.hoverPresentationTrace", "windows.hoverLayout", "tabs.pinned", "tabs.pinnedAsRow", "windows.shellHover", "hoverStats", "hoverStatsLive", "windows.toolbarHosts", "windows.shortcuts", "windows.shortcutTable", "windows.shortcuts.focusTrace", "snapshot.fields", "windows.shortcutFields", "windows.omnibox.value", "windows.panelOpen", "windows.sidebarOpen", "windows.activeTabIds", "tabs.find", "windows.sidePanel", "windows.sheet", "sidePanelLiveViews", "settings.extensionSidePanelWidth", "profileOrder", "chromeWindows", "windows.pager", "windows.profilePager", "swipeSimulation.trace", "swipeSimulation.completedTraces", "pages", "calendar", "windows.bookmarks", "downloads.ids", "profiles", "pageFrames", "windows.topStrip", "windows.stripPoints", "windows.sidebarDrag", "windows.savedFrame", "windows.screenFrame", "tabs.tileFolderId", "groups", "splits", "dragPreview", "tabDrag", "fileDragURLs", "fileDropResults", "windows.dragPoints", "fileDropSequence"],
            "partial": ["tabs.live"], "unavailable": ["windows.occluded", "windows.selectedTabIds", "windows.spaces", "windows.panes", "windows.focus", "windows.views", "tabs.loading", "tabs.visible"]]]
        return ["id": request.id, "protocol": 1, "result": Self.project(result, fields: request.args["fields"] as? [String])]
      }
      initial = final
    }
    throw ProbeFailure.timeout
  }

  private static func dragString(_ source: Any?, limit: Int = 128) -> Any {
    guard let source = source as? String else { return NSNull() }
    return String(source.prefix(limit))
  }

  private static func dragStrings(_ source: Any?, limit: Int = 60) -> [String] {
    Array((source as? [String] ?? []).prefix(limit)).map { String($0.prefix(128)) }
  }

  private static func dragNumber(_ source: Any?) -> Double? {
    guard let value = number(source), abs(value) <= 9_007_199_254_740_991 else { return nil }
    return value
  }

  private static func dragInteger(_ source: Any?) -> Double? {
    guard let value = dragNumber(source), value.rounded(.towardZero) == value else { return nil }
    return value
  }

  private static func dragSequence(_ source: Any?) -> Double? {
    guard let value = dragInteger(source), value >= 0 else { return nil }
    return value
  }

  private static func dragNumbers(_ source: Any?, count: Int) -> Any {
    guard let source = source as? [Any], source.count == count else { return NSNull() }
    let values = source.compactMap(dragNumber)
    return values.count == count ? values : NSNull()
  }

  private static func dragFields(_ source: [String: Any], strings: [String] = [], numbers: [String] = [], integers: [String] = [], counts: [String] = [], flags: [String] = []) -> [String: Any] {
    var result: [String: Any] = [:]
    for key in strings { result[key] = dragString(source[key]) }
    for key in numbers { result[key] = value(dragNumber(source[key])) }
    for key in integers { result[key] = value(dragInteger(source[key])) }
    for key in counts { result[key] = value(dragSequence(source[key])) }
    for key in flags { result[key] = value(source[key] as? Bool) }
    return result
  }

  private static func dragDrop(_ source: Any?) -> [String: Any] {
    guard let source = source as? [String: Any], !source.isEmpty else { return [:] }
    var result = dragFields(source, strings: ["over"], flags: ["outside", "zonePage", "owned"])
    result["screen"] = dragNumbers(source["screen"], count: 2)
    result["source"] = dragNumbers(source["source"], count: 4)
    return result
  }

  private static func tabDrag(_ source: [String: Any]) -> [String: Any] {
    var result = dragFields(source, strings: ["sourceWindow", "overWindow"], numbers: ["x", "y"], flags: ["outside", "onPage", "insert", "lifted"])
    result["tabIds"] = dragStrings(source["tabIds"])
    if let target = source["target"] as? [String: Any] {
      var clean: [String: Any] = [:]
      for key in ["tabId", "side", "beforeId", "kind"] where target[key] != nil { clean[key] = dragString(target[key]) }
      result["target"] = clean
    } else { result["target"] = NSNull() }
    result["lastDrop"] = dragDrop(source["lastDrop"])
    return result
  }

  private static func dragPreview(_ source: [String: Any]) -> [String: Any] {
    var result = dragFields(source, strings: ["shape"], numbers: ["alpha"], integers: ["level"], flags: ["visible", "page", "placeholder", "key", "ignoresMouse", "activeApp"])
    result["frame"] = dragNumbers(source["frame"], count: 4)
    result["shapes"] = dragStrings(source["shapes"], limit: 128)
    result["sequence"] = value(dragSequence(source["sequence"]))
    if let growth = source["growth"] as? [String: Any] {
      result["growth"] = dragFields(growth, numbers: ["width", "height", "targetWidth", "targetHeight"], counts: ["sequence"], flags: ["visible"])
    } else { result["growth"] = NSNull() }
    return result
  }

  private static func sidebarDrag(_ source: [String: Any]) -> [String: Any] {
    var result = dragFields(source, strings: ["gapKey"], numbers: ["scrollY", "pitch"], counts: ["external"], flags: ["active", "escaping"])
    for key in ["viewport", "folderPanel"] {
      if let frame = source[key] as? [String: Any] { result[key] = dragFields(frame, numbers: ["x", "y", "w", "h"]) }
      else { result[key] = NSNull() }
    }
    if let landed = source["landed"] as? [String: Any] { result["landed"] = dragFields(landed, strings: ["key"], numbers: ["x", "y"]) }
    else { result["landed"] = NSNull() }
    let marks = source["marks"] as? [String: Any] ?? [:]
    var cleanMarks = dragFields(marks, strings: ["dropInto", "onto", "landing", "pinBefore", "folded", "folderTarget"], counts: ["pinCount"], flags: ["pins", "folderAway"])
    cleanMarks["sources"] = dragStrings(marks["sources"])
    result["marks"] = cleanMarks
    var items: [[String: Any]] = []
    for item in (source["items"] as? [[String: Any]] ?? []).prefix(60) {
      var clean = dragFields(item, strings: ["key", "kind", "section", "parentGroup", "groupId", "folderId"], numbers: ["x", "y", "w", "h"])
      clean["tabIds"] = dragStrings(item["tabIds"])
      items.append(clean)
    }
    result["items"] = items
    let regions = source["regions"] as? [String: Any] ?? [:]
    var cleanRegions: [String: Any] = [:]
    for key in regions.keys.sorted().prefix(16) {
      if let frame = regions[key] as? [String: Any] { cleanRegions[String(key.prefix(128))] = dragFields(frame, numbers: ["x", "y", "w", "h"]) }
    }
    result["regions"] = cleanRegions
    result["lastDrop"] = dragDrop(source["lastDrop"])
    return result
  }

  private static func project(_ source: [String: Any], fields: [String]?) -> [String: Any] {
    guard let fields else { return source }
    let wanted = Set(fields)
    let metadata: Set<String> = ["schema", "storeRevision", "endRevision", "capturedAtNs", "consistent", "coordinateSpace", "capabilities"]
    var result: [String: Any] = [:]
    for (key, value) in source where metadata.contains(key) || wanted.contains("root." + key) {
      result[key] = value
    }
    for area in ["windows", "tabs"] {
      guard fields.contains(where: { $0.hasPrefix(area + ".") }) else { continue }
      var rows: [[String: Any]] = []
      for sourceRow in source[area] as? [[String: Any]] ?? [] {
        var row: [String: Any] = [:]
        for (key, value) in sourceRow where key == "id" || wanted.contains(area + "." + key) {
          row[key] = value
        }
        rows.append(row)
      }
      result[area] = rows
    }
    return result
  }

  private static func popover(_ source: [String: Any], kind: String, tabId: String) -> [String: Any] {
    let controls = source["controls"] as? [String: [Double]] ?? [:]
    let labels = kind == "zoom" ? ["Zoom In (⌘+)"] : controls.keys.filter { $0 != "Show Full History" }.sorted()
    return ["id": "\(kind).\(tabId)", "kind": kind, "tabId": tabId,
      "visible": !(source["hidden"] as? Bool ?? true), "opacity": source["opacity"] ?? NSNull(),
      "permissions": source["permissions"] ?? [], "visiblePermissions": source["visiblePermissions"] ?? [],
      "frame": rect(source["card"]), "area": rect(source["frame"]),
      "controls": labels.compactMap { label in controls[label].map { ["id": label, "frame": rect($0)] } }]
  }

  private static func sadTabOverlay(_ source: [String: Any], tabId: String) -> [String: Any] {
    let controls = source["controls"] as? [String: [Double]] ?? [:]
    return ["id": "sadTab.\(tabId)", "kind": "sadTab", "tabId": tabId,
      "visible": !(source["hidden"] as? Bool ?? true), "mode": source["mode"] ?? NSNull(),
      "frame": rect(source["frame"]),
      "controls": controls.keys.sorted().map { ["id": $0, "frame": rect(controls[$0])] }]
  }

  private static func statusBubbleOverlay(_ source: [String: Any], tabId: String, text: Any) -> [String: Any] {
    ["id": "statusBubble.\(tabId)", "kind": "statusBubble", "tabId": tabId, "visible": !(source["hidden"] as? Bool ?? true),
      "text": text, "frame": rect(source["bubble"]), "area": rect(source["area"]),
      "pinnedTrailing": source["pinnedTrailing"] ?? NSNull(), "expanded": source["expanded"] ?? NSNull()]
  }

  private static func downloadsOverlay(_ source: [String: Any]) -> [String: Any] {
    let controls = source["controls"] as? [String: [Double]] ?? [:]
    return ["id": "downloads", "kind": "downloads", "visible": true,
      "opacity": source["opacity"] ?? NSNull(), "frame": rect(source["card"]),
      "list": rect(source["list"]),
      "controls": controls.keys.sorted().map { ["id": $0, "frame": rect(controls[$0])] }]
  }

  private func labelText(_ raw: String) -> String {
    let ancestors = raw.components(separatedBy: " < ").map { ancestor in
      ancestor.components(separatedBy: "\n").map { line in
        line.components(separatedBy: "|").map { part in
          if part.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) != nil {
            return safeURL(part) as? String ?? ""
          }
          return part
        }.joined(separator: "|")
      }.joined(separator: "\n")
    }
    return String(ancestors.joined(separator: " < ").prefix(512))
  }

  private func pageBookmarks(windowId: String) -> [[String: Any]] {
    var result: [[String: Any]] = []
    for var node in PageLibraryRead.bookmarks(windowId: windowId) {
      node["url"] = safeURL(node["url"] as? String ?? "")
      result.append(node)
    }
    return result
  }

  private func pageSnapshots() -> [String: Any] {
    var result: [[String: Any]] = []
    var sharedFrames: [[String: Any]] = []
    for var page in PagesRead.snapshot() {
      if page["url"] != nil { page["url"] = safeURL(page["url"] as? String ?? "") }
      if page["kind"] as? String == "history" {
        for key in ["shown", "selected"] {
          if let urls = page[key] as? [String] { page[key] = urls.map { safeURL($0) } }
        }
      }
      if sharedFrames.isEmpty, let frames = page["frames"] as? [[String: Any]] {
        var rows: [[String: Any]] = []
        for var frame in frames.prefix(256) {
          if let label = frame["label"] as? String {
            if label.hasPrefix("row:") {
              frame["label"] = "row:" + (safeURL(String(label.dropFirst(4))) as? String ?? "")
            } else {
              frame["label"] = String(label.prefix(512))
            }
          }
          rows.append(frame)
        }
        sharedFrames = rows
      }
      page.removeValue(forKey: "frames")
      result.append(page)
    }
    return ["pages": result, "frames": sharedFrames]
  }

  private func omniboxText(_ raw: String?) -> Any {
    guard let raw else { return Self.value(nil) }
    if raw.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) != nil {
      let sanitized = safeURL(raw) as? String
      return Self.value(sanitized.map { String($0.prefix(512)) })
    }
    return String(raw.prefix(512))
  }

  private func safeURL(_ raw: String) -> Any {
    guard var components = URLComponents(string: raw), let scheme = components.scheme?.lowercased() else { return NSNull() }
    guard ["http", "https", "about", "chrome", "file", "solara", "solara"].contains(scheme) else { return "\(scheme):" }
    if scheme == "file" {
      let path = components.url.flatMap { ProbeFiles.realPath($0.path) } ?? ""
      guard path == files.dataPath || path.hasPrefix(files.dataPath + "/") else { return NSNull() }
    }
    components.user = nil
    components.password = nil
    return String((components.string ?? raw).prefix(2048))
  }

  private static func value(_ optional: Any?) -> Any { optional ?? NSNull() }

  private static func rect(_ value: Any?) -> Any {
    guard let list = value as? [Double], list.count == 4 else { return NSNull() }
    return ["x": list[0], "y": list[1], "width": list[2], "height": list[3]]
  }

  private static func rectFromWindow(_ value: NSRect) -> [String: Double] {
    ["x": value.minX, "y": value.minY, "width": value.width, "height": value.height]
  }

  private func windowScale(_ ids: [String]) -> Double {
    Double(ids.compactMap { WindowHost.window(id: $0)?.backingScaleFactor }.first ?? 1)
  }
}
#endif
