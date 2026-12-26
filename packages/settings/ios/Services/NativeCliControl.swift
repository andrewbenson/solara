import AppKit
import SolaraCore
import SolaraShell
import Foundation
import Observation
import SolaraModel
import SolaraStore
import SolaraUI

@MainActor
@Observable
final class NativeCliControl: AgentSettings {
  static let shared = NativeCliControl()
  static let document = "solara-cli.json"
  static let upgradeDelay: TimeInterval = 8

  nonisolated static var active: Bool { NativeSettingsHandle.active }

  private(set) var installing: String?
  private(set) var step: String?
  private(set) var installedVersion: String?
  private(set) var binPath: String?
  private(set) var error: String?
  var topic: [String: Any] {
    var out: [String: Any] = ["installing": installing != nil]
    if let step { out["step"] = step }
    if let installedVersion { out["installedVersion"] = installedVersion }
    if let binPath { out["binPath"] = binPath }
    if let error { out["error"] = error }
    return out
  }

  @ObservationIgnored private var agents: ControlSocket?
  @ObservationIgnored private var agentGrants: AgentGrants?
  private(set) var agentPolicyUnavailable = false
  private var grantRevision = 0

  var agentRoot: URL? { agentGrants?.file.deletingLastPathComponent() }

  var agentPolicy: AgentPolicy? {
    _ = grantRevision
    guard !agentPolicyUnavailable, agents != nil else { return nil }
    return try? agentGrants?.load()
  }

  var agentProfiles: [Profile] {
    _ = grantRevision
    guard let state = store?.state else { return [] }
    return state.profileOrder.compactMap { state.profiles[$0] }.filter { ProfileDataCleanup.validProfileId($0.id) }
  }

  @ObservationIgnored private weak var store: Store?
  @ObservationIgnored private var subscription: Int?
  @ObservationIgnored private var ownership: UUID?
  @ObservationIgnored private var installed = false
  @ObservationIgnored private var running: [([String: Any]) -> Void] = []

  private init() {
    let saved = Self.readSaved()
    installedVersion = CliTool.installedVersion()
    binPath = saved["binPath"] as? String
    error = saved["error"] as? String
  }

  func bind(store: Store, isCurrent: @escaping OwnedStoreStartup.IsCurrent) {
    installObservers()
    self.store = store
    let owner = UUID()
    ownership = owner
    bindAgents(store, isCurrent: isCurrent)
    subscription = store.subscribe { [weak self] commit in
      DispatchQueue.main.async {
        guard let self, isCurrent(), self.ownership == owner else { return }
        if !commit.changes.profiles.isEmpty || commit.changes.lists.contains("profileOrder") { self.reconcileAgents(commit.state.profiles.values) }
        if !commit.changes.tabs.isEmpty || !commit.changes.windows.isEmpty { self.agents?.recheckPages() }
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.upgradeDelay) { [weak self] in
      guard isCurrent(), let self, self.ownership == owner else { return }
      self.upgradeIfBehind()
    }
  }

  func unbind() {
    defer { grantRevision += 1 }
    guard ownership != nil else { return }
    agents?.stop()
    agents = nil
    agentGrants = nil
    ownership = nil
    if let subscription { store?.unsubscribe(subscription) }
    subscription = nil
    store = nil
  }

  private func bindAgents(_ store: Store, isCurrent: @escaping OwnedStoreStartup.IsCurrent) {
    defer { grantRevision += 1 }
    agents?.stop()
    agents = nil
    agentGrants = nil
    guard !SolaraCoreHost.safeMode, let resources = Bundle.main.resourceURL else { return }
    let root = URL(fileURLWithPath: SolaraCoreHost.dataDirectory, isDirectory: true).deletingLastPathComponent()
    let grants = AgentGrants(root: root)
    agentGrants = grants
    do {
      agents = try ControlSocket(root: root, resources: resources, state: { [weak store] in
        guard isCurrent(), let store, WorkspaceWrites.store === store else { return nil }
        return store.state
      }, text: Self.readControlText)
      agents?.toolTarget = Self.resolveAgentTool
      agents?.cancelTool = { SolaraCoreWebView.cancelAgentTool($0) }
      agents?.update = { command, build in
        AppUpdater.shared.terminalUpdate(command, build: build).reduce(into: JSONObject()) { result, field in
          switch field.value {
          case let text as String: result[field.key] = .string(text)
          case let list as [String]: result[field.key] = .array(list.map(JSONValue.string))
          case let number as NSNumber: result[field.key] = .number(number.doubleValue)
          default: break
          }
        }
      }
      agents?.interruptions = { [weak store] done in
        guard let store else { return done([:]) }
        NativeWorkspaceCommands.scanCloseWork(Array(store.state.tabs.keys), store: store) { dirty in
          let counts = [
            "downloads": NativeMenuCommands.quitFacts?().downloadsInProgress ?? 0,
            "calls or camera/microphone use": NativePageOverlays.shared.activeCaptureCount,
            "private windows": store.state.windows.values.filter(\.incognito).count,
            "pages with possible unsaved input": dirty.count,
          ]
          done(counts.reduce(into: JSONObject()) { $0[$1.key] = .number(Double($1.value)) })
        }
      }
      agents?.workspace = { [weak store] in
        guard isCurrent(), let store, WorkspaceWrites.store === store else { return nil }
        return store
      }
      agents?.changed = { before, after, focus in
        NativeWorkspaceCommands.materializeChanges(before: before, after: after)
        if let focus, let window = WindowHost.window(id: focus) {
          window.makeKeyAndOrderFront(nil)
          NSApp.activate(ignoringOtherApps: true)
        }
      }
      agents?.history = { NativeHistoryCatalog.catalog.history(engineProfile: $0).entries }
      agents?.cpu = { ids, done in NativeHeavyTabs.sample(ids, false) { done($0?.cpu ?? [:]) } }
      agents?.renderers = {
        guard let store = NativeStoreHandle.store else { return [:] }
        var result = [String: Int32]()
        for (id, live) in store.state.live where !live.discarded {
          guard let browser = store.pageFacts(id)?.ready?.browserId, let bridge = Int32(exactly: browser) else { continue }
          let pid = SolaraCoreHost.rendererPID(browserId: bridge)
          if pid > 0 { result[id] = pid }
        }
        return result
      }
      agents?.memory = { ids, done in NativeHeavyTabs.sample(ids, true) { done($0?.memoryBytes ?? [:]) } }
      agents?.developerPicture = Self.readControlPicture
      agents?.bugURL = { NativeBugReport.shared.url(windowId: $0) }
      agents?.downloadFile = { NativeDownloadActions.performFile($0, download: $1) }
      agents?.download = { action, id in NativeDownloadEngine.command(action.rawValue, id: id) }
      agents?.menuWindowIsKey = { WindowHost.window(id: $0)?.isKeyWindow == true }
      agents?.menuRows = { window in
        let hints = Dictionary(ShellMenus.shortcutHints.map { ($0[0], $0[1]) }, uniquingKeysWith: { first, _ in first })
        return ShellMenus.menuShortcuts().compactMap { row in
          guard let name = row["id"] as? String, ControlSocket.recognizesMenuName(name), let title = row["title"] as? String else { return nil }
          let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
          guard let command = parts.first, NativeMenuCommands.argumentHandlers[command] != nil || NativeMenuCommands.handlers[command] != nil else { return nil }
          let arg = parts.count == 2 ? parts[1] : nil
          let browser = NativeMenuCommands.browserRow?(command, arg, window)
          let enabled = NativeMenuCommands.enabled(command, arg: arg, windowId: window, browserEnabled: browser?.enabled)
          return (name, browser?.title ?? title, hints[name] ?? "", enabled)
        }
      }
      agents?.performMenu = { name, window in
        let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
        if parts.count == 1, let handler = NativeMenuCommands.handlers[name], NativeMenuCommands.argumentHandlers[name] == nil {
          handler(window)
          return true
        }
        return NativeMenuCommands.argumentHandlers[parts[0]]?(parts.count == 2 ? parts[1] : nil, window) == true
      }
      agents?.reload = { id, bypass in
        guard let issuer = PageIssuer.shared, issuer.store === WorkspaceWrites.store else { return false }
        return issuer.store.sequence {
          guard let binding = issuer.binding(tabId: id), issuer.isCurrent(binding) else { return false }
          issuer.issueInScope(tabId: id, identity: binding.identity, command: bypass ? .forceReload : .reload) { _ in }
          return true
        }
      }
      try grants.reconcile(store.state.profiles.values, blocked: [])
      #if DEBUG
      let env = ProcessInfo.processInfo.environment
      if env["SOLARA_TEST_AGENTS"] == "1", env["SOLARA_BACKGROUND"] == "1",
        env["SOLARA_DATA_DIR"] == root.path, FileManager.default.fileExists(atPath: root.appending(path: ".solara-probe-scratch").path) {
        try grants.update {
          $0.enabled = true
          $0.clients["terminal"] = AgentClient()
        }
      }
      #endif
      try agents?.refresh()
      agentPolicyUnavailable = false
    } catch {
      agentPolicyUnavailable = true
    }
  }

  private func reconcileAgents(_ profiles: [Profile]) {
    defer { grantRevision += 1 }
    guard let agentGrants, !agentPolicyUnavailable else { return }
    do {
      try agentGrants.reconcile(profiles, blocked: [])
      try agents?.refresh()
    } catch {
      agents?.stop()
      agentPolicyUnavailable = true
    }
  }

  func resetAgentGrants() throws {
    defer { grantRevision += 1 }
    guard let agentGrants, let store, WorkspaceWrites.store === store else { throw CocoaError(.fileWriteNoPermission) }
    agents?.stop()
    try agentGrants.reset(store.state.profiles.values)
    agentPolicyUnavailable = false
  }

  func updateAgentGrants(_ change: (inout AgentPolicy) -> Void) throws {
    defer { grantRevision += 1 }
    guard let agentGrants, let store, WorkspaceWrites.store === store, !agentPolicyUnavailable, let agents else {
      throw CocoaError(.fileWriteNoPermission)
    }
    do {
      try agentGrants.update(change)
      try agents.refresh()
    } catch {
      agents.stop()
      agentPolicyUnavailable = true
      throw error
    }
  }

  func rotateAgentCredential(_ client: String) throws {
    guard let agents else { throw CocoaError(.fileWriteNoPermission) }
    _ = try agents.rotate(client)
  }

  private static func resolveAgentTool(_ id: String, window: String, profile: Profile) -> ControlSocket.ToolTarget? {
    guard let issuer = PageIssuer.shared, issuer.store === WorkspaceWrites.store else { return nil }
    return issuer.store.sequenceIfNeeded {
      guard let binding = issuer.binding(tabId: id), binding.engine == .chromium, issuer.isCurrent(binding),
        issuer.isPlaced(binding, in: window, pooledWindow: TabPoolHost.shared.placedWindow(for: binding, allowKeeper: true)),
        let snapshot = try? issuer.store.pageHostSnapshotInScope(id, generation: binding.sessionGeneration),
        snapshot.producerCurrent, let session = snapshot.facts?.ready?.tabId, session > 0,
        snapshot.state.tabs[id]?.windowId == window, snapshot.state.tabs[id]?.profileId == profile.id,
        snapshot.state.profiles[profile.id]?.createdAt == profile.createdAt else { return nil }
      let identity = binding.identity
      let revision = binding.documentRevision
      let placement = issuer.store.pagePlacementRevision(id)
      let engine = snapshot.state.engineProfile(profile.id)
      guard let document = SolaraCoreWebView.agentDocument(tab: id, profile: engine, sessionId: session),
        !document.isEmpty else { return nil }
      return ControlSocket.ToolTarget(current: { [weak issuer, weak binding] in
        guard let issuer, let binding, issuer === PageIssuer.shared, issuer.store === WorkspaceWrites.store else { return false }
        return issuer.store.sequenceIfNeeded {
          guard issuer.isCurrent(binding), binding.identity == identity, binding.documentRevision == revision,
            issuer.store.pagePlacementRevision(id) == placement,
            issuer.isPlaced(binding, in: window, pooledWindow: TabPoolHost.shared.placedWindow(for: binding, allowKeeper: true)),
            let live = try? issuer.store.pageHostSnapshotInScope(id, generation: binding.sessionGeneration),
            live.producerCurrent, live.facts?.ready?.tabId == session, live.state.engineProfile(profile.id) == engine,
            live.state.tabs[id]?.windowId == window, live.state.tabs[id]?.profileId == profile.id,
            live.state.profiles[profile.id]?.createdAt == profile.createdAt else { return false }
          return SolaraCoreWebView.agentDocument(tab: id, profile: engine, sessionId: session) == document
        }
      }, run: { command, arguments, level, lease, remaining, permitted, done in
        guard let values = try? JSONSerialization.jsonObject(with: Data(JSONValue.object(arguments).text().utf8)) as? [String: Any],
          permitted() else { done(#"{"error":"denied"}"#); return }
        SolaraCoreWebView.runAgentTool(command, window: window, profileId: profile.id, createdAt: profile.createdAt,
          tab: id, profile: engine, sessionId: session, document: document, lease: lease, level: level.rawValue,
          remainingMillis: remaining, arguments: values, current: { w, p, birth, key in
            MainActor.assumeIsolated {
              w == window && p == profile.id && birth == profile.createdAt && key == id && permitted()
            }
          }, completion: { raw in MainActor.assumeIsolated { done(raw) } })
      })
    }
  }

  private static func readControlPicture(_ id: String, done: @escaping @MainActor (Data?) -> Void) {
    guard let issuer = PageIssuer.shared, issuer.store === WorkspaceWrites.store else { done(nil); return }
    issuer.store.sequence {
      guard let binding = issuer.binding(tabId: id), binding.engine == .chromium, issuer.isCurrent(binding) else { done(nil); return }
      let identity = binding.identity
      let revision = binding.documentRevision
      issuer.issueInScope(tabId: id, identity: identity, command: .capturePicture(1)) { [weak issuer, weak binding] result in
        guard let issuer, let binding, issuer.isCurrent(binding), binding.identity == identity, binding.documentRevision == revision,
          case .success(let value) = result, let encoded = value.json["data"]?.string,
          let data = Data(base64Encoded: encoded), let bitmap = NSBitmapImageRep(data: data) else { done(nil); return }
        done(bitmap.representation(using: .png, properties: [:]))
      }
    }
  }

  private static func readControlText(_ request: ControlSocket.TextRequest, done: @escaping @MainActor (String?) -> Void) {
    let id = request.tabId
    guard let issuer = PageIssuer.shared, issuer.store === WorkspaceWrites.store,
      let binding = issuer.binding(tabId: id), binding.engine == .chromium, issuer.isCurrent(binding) else { done(nil); return }
    let identity = binding.identity
    let revision = binding.documentRevision
    let placement = issuer.store.pagePlacementRevision(id)
    request.documentCurrent = { [weak issuer, weak binding] in
      guard let issuer, let binding, issuer === PageIssuer.shared, issuer.store === WorkspaceWrites.store else { return false }
      return issuer.isCurrent(binding) && binding.identity == identity && binding.documentRevision == revision &&
        issuer.store.pagePlacementRevision(id) == placement
    }
    issuer.store.sequenceIfNeeded {
      let script = """
      (() => { const body = document.body;
      const privateText = 'input,textarea,select,:is(:enabled,:disabled):not(button,fieldset,option,optgroup),' +
        '[autocomplete]:not([autocomplete=on i],[autocomplete=off i])';
      const parts = [];
      if (body && !body.closest(privateText)) {
        const pending = [body];
        while (pending.length) {
          const node = pending.pop();
          if (node.nodeType === 3) {
            const range = document.createRange();
            range.selectNodeContents(node);
            if (range.getClientRects().length && getComputedStyle(node.parentElement).visibility === "visible")
              parts.push(node.data);
          } else if (node instanceof HTMLElement && !node.matches(privateText)) {
            if (!node.querySelector(privateText)) {
              if (node.getClientRects().length) parts.push(node.innerText);
            } else {
              for (let child = node.lastChild; child; child = child.previousSibling) pending.push(child);
            }
          }
        }
      }
      const s = parts.join("\\n"); let n = \(ControlSocket.textLimit + 1);
      if (s.charCodeAt(n - 1) >= 0xd800 && s.charCodeAt(n - 1) <= 0xdbff) n++;
      post("result", JSON.stringify(s.slice(0, n))); })()
      """
      guard request.canIssue() else { done(nil); return }
      issuer.issueInScope(tabId: id, identity: identity, command: .evaluate(script)) { [weak issuer, weak binding] result in
        guard let issuer, let binding, issuer.isCurrent(binding), binding.identity == identity, binding.documentRevision == revision,
          case .success(let value) = result, case .string(let text)? = CopyLinkCommand.posted(value) else { done(nil); return }
        done(text)
      }
    }
  }

  private func installObservers() {
    guard !installed else { return }
    installed = true
    _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { NativeCliControl.shared.agents?.stop() }
    }
  }

  func install(reason: String, done: (([String: Any]) -> Void)? = nil) {
    if reason == "upgrade", SolaraCoreHost.safeMode {
      done?(["ok": false, "appVersion": CliTool.appVersion, "error": "Automatic CLI upgrades are paused in safe mode.", "lines": [String]()])
      return
    }
    if let done { running.append(done) }
    guard installing == nil else { return }
    installing = reason
    step = nil
    CliTool.install(
      onLine: { @Sendable line in
        guard line.hasPrefix("step "), let step = line.dropFirst(5).split(separator: " ").first else { return }
        Task { @MainActor in NativeCliControl.shared.step = String(step) }
      },
      done: { @Sendable result in
        nonisolated(unsafe) let result = result
        Task { @MainActor in NativeCliControl.shared.installed(result) }
      })
  }

  private func installed(_ result: [String: Any]) {
    let version = CliTool.installedVersion()
    if result["ok"] as? Bool == true {
      let path = result["binPath"] as? String
      Self.save(["binPath": path ?? NSNull(), "version": (result["version"] as? String) ?? version ?? NSNull(), "error": NSNull()])
      binPath = path
      error = nil
    } else {
      let message = (result["error"] as? String) ?? "The installer stopped."
      Self.save(["error": message])
      error = message
    }
    installing = nil
    step = nil
    installedVersion = version
    let waiting = running
    running = []
    for done in waiting { done(result) }
  }

  private func upgradeIfBehind() {
    guard !SolaraCoreHost.safeMode else { return }
    let installed = CliTool.installedVersion()
    installedVersion = installed
    let app = CliTool.appVersion
    guard let installed, !app.isEmpty, installed != app else { return }
    install(reason: "upgrade")
  }

  private static func readSaved() -> [String: Any] {
    guard let json = DocumentStore.read(document), let data = json.data(using: .utf8),
      let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return [:] }
    return saved
  }

  private static func save(_ patch: [String: Any]) {
    var saved = readSaved()
    for (key, value) in patch { saved[key] = value }
    saved["at"] = (Date().timeIntervalSince1970 * 1000).rounded()
    guard let data = try? JSONSerialization.data(withJSONObject: saved), let json = String(data: data, encoding: .utf8) else { return }
    do { try DocumentStore.write(document, json) } catch { NSLog("[cli] couldn't save the install status: %@", String(describing: error)) }
  }
}
