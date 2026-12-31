#if DEBUG
import AppKit
import SolaraCore
import SolaraShell
import SolaraSyncAdapter
import Carbon
import CryptoKit
import SwiftUI
import SolaraModel
import SolaraStore
import SolaraUI

#if SOLARA_PROBES
@MainActor
public enum SettingsActionProbe {
  public static func run(_ action: String) async -> [String: Bool] {
    guard NativeStoreHandle.ownsWorkspace,
          SolaraCoreTestHooksAllowed(),
          let root = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"], !root.isEmpty else { return ["admitted": false] }
    let profile = ""
    let origin = "https://settings-fixture.example"
    if action != "sync", action != "memory" {
      do { try await NativeHistoryCatalog.ensureEngine(profile) }
      catch { return ["profileReady": false] }
    }
    switch action {
    case "privacy":
      let services = PrivacyAdapter()
      guard let blocker = await services.contentBlocker() else { return ["blocker": false] }
      var flags: [String: Bool] = [:]
      do {
        try await services.setContentBlockerEnabled(!blocker.enabled)
        flags["blocker"] = await services.contentBlocker()?.enabled == !blocker.enabled
        try await services.setContentBlockerEnabled(blocker.enabled)
        if let list = blocker.lists.first {
          try await services.setFilterListEnabled(list.id, enabled: !list.enabled)
          flags["filter"] = await services.contentBlocker()?.lists.first { $0.id == list.id }?.enabled == !list.enabled
          try await services.setFilterListEnabled(list.id, enabled: list.enabled)
        }
        try await services.setContentBlockerAllowed(host: "settings-fixture.example", allowed: true)
        flags["allowlist"] = await services.contentBlocker()?.allowedHosts.contains("settings-fixture.example") == true
        try await services.setContentBlockerAllowed(host: "settings-fixture.example", allowed: false)
      } catch { return ["blockerMutation": false] }
      await services.setSiteSetting(profile: profile, origin: origin, type: .notifications, value: .block)
      flags["siteSetting"] = await services.siteSettings(profile: profile, origin: origin)?[.notifications]?.value == .block
      flags["siteOrigins"] = await services.siteSettingsOrigins(profile: profile).contains(origin)
      await services.resetSiteSettings(profile: profile, origin: origin)
      flags["siteReset"] = await services.siteSettings(profile: profile, origin: origin)?[.notifications]?.isDefault == true
      let cleared = await services.clearSiteData(profile: profile, origin: origin)
      flags["siteClear"] = cleared.cookies != nil && cleared.storage
      await services.removeExternalAppAllowance(profile: profile, origin: origin, scheme: "fixture")
      flags["appAllowances"] = await services.externalAppAllowances(profile: profile).isEmpty
      await services.setZoom(profile: profile, host: "settings-fixture.example", zoom: 1.25)
      flags["zoom"] = await services.zoomLevels(profile: profile)["settings-fixture.example"].map { abs($0 - 1.25) < 0.001 } == true
      await services.setZoom(profile: profile, host: "settings-fixture.example", zoom: 1)
      if let target = NativeLibraryTarget(profile: Settings.defaultProfileID) {
        flags["browsingData"] = await target.clear(kinds: [.history, .siteData, .cache], since: nil) { true } == .completed
      } else {
        flags["browsingData"] = false
      }
      return flags
    case "autofill":
      let services = AutofillAdapter()
      let before = await services.autofillSettings(profile: profile)
      await services.setAutofillSettings(addresses: !before.addresses, cards: !before.cards, profile: profile)
      let after = await services.autofillSettings(profile: profile)
      await services.setAutofillSettings(addresses: before.addresses, cards: before.cards, profile: profile)
      let number = "4111111111111111"
      guard let address = await services.saveAddress(AddressInput(name: "Fixture", street: "100 Test Road", city: "Test", state: "CA", postalCode: "94001", country: "US"), profile: profile),
            let card = await services.saveCard(CardInput(name: "Fixture", expMonth: 12, expYear: 2040), number: number, profile: profile) else {
        return ["savedEntries": false]
      }
      let addressFound = await services.addresses(profile: profile).contains { $0.id == address }
      let cardFound = await services.cards(profile: profile).contains { $0.id == card && $0.last4 == "1111" }
      let revealed = await services.revealCardNumber(card, profile: profile) == number
      await services.deleteAutofillEntry(address, profile: profile)
      await services.deleteAutofillEntry(card, profile: profile)
      let addressRemoved = await !services.addresses(profile: profile).contains { $0.id == address }
      let cardRemoved = await !services.cards(profile: profile).contains { $0.id == card }
      return ["preferences": before.addresses != after.addresses && before.cards != after.cards,
              "address": addressFound && addressRemoved, "card": cardFound && cardRemoved && revealed]
    case "passwords":
      let services = PasswordsAdapter()
      let input = URL(fileURLWithPath: root).appendingPathComponent("passwords-input.csv")
      let output = URL(fileURLWithPath: root).appendingPathComponent("passwords-output.csv")
      guard services.passwordsImportAvailable, await services.choosePasswordsCSV() == input.path else { return ["picker": false] }
      do {
        let entries = try await services.importPasswordsCSV(path: input.path)
        guard entries.count == 1, let entry = entries.first, entry.url.hasPrefix(origin) else { return ["imported": false] }
        let saved = await services.savePassword(profile: profile, origin: entry.url, username: entry.username, password: entry.password)
        let unlocked = await services.unlockPasswords(profile: profile)
        let listed = await services.listPasswords(profile: profile).contains { $0.username == entry.username }
        let revealed = await services.password(profile: profile, origin: entry.url, username: entry.username) == entry.password
        try Data((output.path + "\n").utf8).write(to: URL(fileURLWithPath: root).appendingPathComponent("file-chooser.txt"))
        let exported = await services.exportPasswords(profile: profile)
        await services.deletePassword(profile: profile, origin: entry.url, username: entry.username)
        let deleted = await !services.listPasswords(profile: profile).contains { $0.username == entry.username }
        return ["imported": saved, "unlocked": unlocked, "listed": listed, "revealed": revealed,
                "exported": exported.status == .succeeded && exported.path == output.path, "deleted": deleted]
      } catch { return ["imported": false] }
    case "sync":
      let services = SyncAdapter()
      let initial = await services.currentSyncState()
      guard let folder = await services.chooseSyncFolder(),
            folder == URL(fileURLWithPath: root).appendingPathComponent("sync-fixture").path else { return ["folder": false] }
      let wrongPhrase = await services.enterRecoveryPhrase(folder: folder, text: "fixture")
      let inspection = await services.inspectSyncCreation(folder: folder)
      guard await services.createSync(folder: folder, inspectionID: inspection.id) == nil else { return ["created": false] }
      await services.syncNow()
      guard let installed = await waitForSync(services, { $0.enabled && $0.lastSyncedAt != nil }),
            let installation = installed.installation else { return ["synced": false] }
      services.setTypeSynced(.history, false)
      let type = await waitForSync(services, { $0.types[.history] == false }) != nil
      services.setProfileSynced(Settings.defaultProfileID, false)
      let profile = await waitForSync(services, {
        $0.localProfiles.first(where: { $0.id == Settings.defaultProfileID })?.synced == false
      }) != nil
      services.resolveHeldPasswords(Settings.defaultProfileID, restore: false)
      let stopped = await services.stopSync(deleteData: false, installation: installation)
      let off = await waitForSync(services, { !$0.enabled }) != nil
      return ["initial": !initial.enabled, "folder": true, "phrase": wrongPhrase == .wordCount(1),
              "type": type, "profile": profile, "stop": stopped == .stopped && off]
    case "memory":
      let trimmed = await withCheckedContinuation { continuation in
        NativeMemoryTrim.shared.trim { ok in continuation.resume(returning: ok) }
      }
      return ["reclaimed": trimmed]
    default:
      return ["action": false]
    }
  }

  @MainActor private static func waitForSync(_ services: SyncAdapter, _ matches: (SyncState) -> Bool) async -> SyncState? {
    let end = ContinuousClock.now + .seconds(12)
    repeat {
      let state = await services.currentSyncState()
      if matches(state) { return state }
      try? await Task.sleep(for: .milliseconds(100))
    } while ContinuousClock.now < end && !Task.isCancelled
    return nil
  }
}

#endif

@MainActor
enum SettingsDev {
  private static var awaiting: (pane: String, asked: Date, done: (String) -> Void)?
  static private(set) var lastSwitch: [String: Any]?
  private static var filterListChange: [String: Any] = [:]
  private static var pairingFixtureHost: SyncPairingFixtureHost?

  static func destroyPairingFixture() {
    pairingFixtureHost?.destroy()
    pairingFixtureHost = nil
  }

  static func paneAppeared(_ pane: String) {
    guard let waiting = awaiting, waiting.pane == pane else { return }
    awaiting = nil
    let title = NativeSettingsWindow.makeContext().flatMap { context in context.shown.map(context.title(for:)) } ?? ""
    firstFrame(showing: title, turns: 60) { first in
      let shownAfter = Date().timeIntervalSince(waiting.asked) * 1000
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
        let settled = capture()
        let firstFrames = first["frames"] as? [[Any]] ?? []
        let settledFrames = settled["frames"] as? [[Any]] ?? []
        let firstSwitches = first["switches"] as? [[Any]] ?? []
        let settledSwitches = settled["switches"] as? [[Any]] ?? []
        lastSwitch = ["pane": waiting.pane, "firstViewCount": firstFrames.count,
          "settledViewCount": settledFrames.count, "firstSwitchCount": firstSwitches.count,
          "settledSwitchCount": settledSwitches.count]
        waiting.done(json(["shownAfter": shownAfter, "first": first, "settled": settled]))
      }
    }
  }

  static func firstFrame(showing title: String, turns: Int, _ done: @escaping ([String: Any]) -> Void) {
    DispatchQueue.main.async {
      let header = NativeSettingsWindow.window?.title == title
      if turns <= 0 || header {
        NativeSettingsWindow.window?.contentView?.layoutSubtreeIfNeeded()
        return done(capture())
      }
      firstFrame(showing: title, turns: turns - 1, done)
    }
  }

    static func switchPane(_ pane: String, done: @escaping (String) -> Void) {
    guard NativeSettingsWindow.window != nil else { return done(#"{"error":"no window"}"#) }
    awaiting = (pane, Date(), done)
    NativeSettingsWindow.navigate(pane: pane, profileId: nil, detail: nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
      guard let waiting = awaiting, waiting.pane == pane else { return }
      awaiting = nil
      done(#"{"error":"the pane never appeared"}"#)
    }
  }

  static func capture() -> [String: Any] {
    guard let window = NativeSettingsWindow.window, let root = window.contentView else { return [:] }
    func sensitive(_ view: NSView?) -> Bool {
      guard let view else { return false }
      return view.identifier?.rawValue == "sync-pairing-sensitive" || view.subviews.contains { sensitive($0) }
    }
    if sensitive(root) || window.sheets.contains(where: { $0.identifier?.rawValue == "sync-pairing-sensitive" || sensitive($0.contentView) }) {
      return ["frames": [], "texts": [], "switches": [], "pairingRedacted": true]
    }
    var frames: [[Any]] = []
    var texts: [[Any]] = []
    func rounded(_ rect: NSRect) -> [Double] {
      let top = root.isFlipped ? rect.minY : root.bounds.height - rect.maxY
      return [Double(rect.minX), Double(top), Double(rect.width), Double(rect.height)].map { ($0 * 2).rounded() / 2 }
    }
    func walk(_ view: NSView, _ path: String) {
      guard !view.isHidden,
        view.identifier?.rawValue != "sync-pairing-sensitive",
        view.window?.identifier?.rawValue != "sync-pairing-sensitive" else { return }
      frames.append([path, rounded(view.convert(view.bounds, to: root))])
      if let text = view as? OnboardingTextNSView { texts.append([path, text.text]) }
      if let field = view as? NSTextField, !(field is NSSecureTextField) { texts.append([path, field.stringValue]) }
      var counts: [String: Int] = [:]
      for child in view.subviews {
        let name = String(describing: type(of: child))
        let index = counts[name, default: 0]
        counts[name] = index + 1
        walk(child, "\(path)/\(name):\(index)")
      }
    }
    walk(root, "root")
    let hosting = NativeSettingsWindow.window?.contentViewController?.view
    let switches: [[Any]] = SettingsProbe.switches.values.map { probe in
      let frame = hosting.map { root.convert($0.isFlipped ? probe.frame : NSRect(x: probe.frame.minX, y: $0.bounds.height - probe.frame.maxY, width: probe.frame.width, height: probe.frame.height), from: $0) } ?? probe.frame
      return [rounded(frame).map { String($0) }.joined(separator: ","), probe.on]
    }
    return ["frames": frames, "texts": texts, "switches": switches]
  }

  static func search() -> [String: Any] {
    guard let context = NativeSettingsWindow.makeContext() else { return [:] }
    let search = context.search
    var out: [String: Any] = [
      "query": search.query, "results": search.results.map(\.id), "selected": search.selected,
      "pane": context.navigation.pane.rawValue, "focusRequest": search.focusRequest,
    ]
    if let flash = search.flash {
      out["flash"] = flash.id
      if let frame = context.anchorFrames[flash.id] {
        out["anchor"] = [frame.minX, frame.minY, frame.width, frame.height]
        out["viewport"] = [context.viewport.minX, context.viewport.minY, context.viewport.width, context.viewport.height]
      }
    }
    return out
  }

  private static func liveControl(_ argument: String, in settings: NSWindow) -> Bool {
    let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
    guard let key = parts.first, let target = LiveSettingsControlProbe.view(for: key),
          let window = target.window, window === settings || window.sheetParent === settings,
          !target.bounds.isEmpty else { return false }
    let point = target.convert(NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { return false }
      if key.hasPrefix("agents.") {
        NSApp.postEvent(event, atStart: false)
      } else {
        window.sendEvent(event)
      }
    }
    if parts.count == 1 { return true }
    guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return false }
    editor.insertText(parts[1], replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    return true
  }

  static func configFiles(_ argument: String?, window: NSWindow?) -> [String: Any] {
    let location = ConfigDirectory.shared?.location
    var out: [String: Any] = [
      "dir": location?.url.path ?? NSNull(),
      "problems": ConfigProblems.shared.all.map { $0.summary(in: location) },
      "notifications": NativeConfigNotifier.posted,
    ]
    guard let model = NativeSettingsHandle.model else { return out }
    let layer = model.settings.fileLayer
    out["source"] = layer?.source ?? NSNull()
    out["fileKeys"] = layer?.values.keys ?? []
    out["fileShortcuts"] = layer?.shortcuts.keys ?? []
    out["fileThemes"] = Dictionary(uniqueKeysWithValues: model.profiles.compactMap { p in p.fileTheme.map { (p.id, $0.name) } })
    let source = StoreSettingsSource(model: model)
    let keys = (argument ?? "").split(separator: ",").map(String.init)
    out["uiSources"] = Dictionary(uniqueKeysWithValues: keys.map { key -> (String, Any) in
      if key.hasPrefix("shortcut:") { return (key, source.fileSource(shortcut: String(key.dropFirst(9))) ?? NSNull()) }
      if key.hasPrefix("theme:") { return (key, source.fileTheme(profile: String(key.dropFirst(6))) ?? NSNull()) }
      return (key, source.fileSource(key) ?? NSNull())
    })
    var notes: [String] = []
    func walk(_ element: Any, depth: Int) {
      guard depth < 60 else { return }
      let object = element as AnyObject
      if let identifier = object.accessibilityIdentifier?(), ["settings.fileNote", "settings.configProblems"].contains(identifier) {
        let label = object.accessibilityLabel?() ?? nil
        notes.append("\(identifier): \(label ?? "")")
      }
      for child in (object.accessibilityChildren?() ?? nil) ?? [] { walk(child, depth: depth + 1) }
    }
    if let window { walk(window, depth: 0) }
    out["settingsNotes"] = notes
    return out
  }

  static func drive(_ action: String, _ argument: String?) -> String {
    let window = NativeSettingsWindow.window
    switch action {
    case "state":
      break
    case "capture":
      return json(capture())
    case "close":
      NativeSettingsWindow.pairingSurfaceRemoved()
      window?.performClose(nil)
    case "type":
      guard let window else { return #"{"error":"no window"}"# }
      for character in argument ?? "" {
        let text = String(character)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
          let event = NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: keyCode(text))
          if let event { window.sendEvent(event) }
        }
      }
    case "search":
      return json(search())
    case "backdrop":
      return json(["views": backdrop(window?.contentView?.superview, active: argument == "active")])
    case "windows":
      let list = NSApp.windows.map { "\(type(of: $0)) #\($0.windowNumber) '\($0.title)' visible=\($0.isVisible) key=\($0.isKeyWindow)" }
      return json(["windows": list])
    case "websiteEngine":
      guard let model = NativeSettingsHandle.model else { return #"{"error":"no store"}"# }
      let parts = (argument ?? "").split(separator: " ", maxSplits: 1).map(String.init)
      EnginesAdapter(model: model).setWebsiteEngine(parts.first ?? "", parts.count > 1 ? parts[1] : nil)
    case "resetDeveloperModeSites":
      guard let model = NativeSettingsHandle.model else { return #"{"error":"no store"}"# }
      AdvancedAdapter(model: model).resetDeveloperModeSites()
    case "disableSearchExtension":
      guard let model = NativeSettingsHandle.model, let argument else { return #"{"error":"no store"}"# }
      let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
      Task { await SearchEngineAdapter(model: model).disableExtension(profile: parts.count > 1 ? parts[1] : "", extensionId: parts[0]) }
    case "diagnostics":
      return json(["active": NativeAppIntegration.active, "report": NativeAppIntegration.shared.diagnostics()])
    case "feedback":
      switch NativeAppIntegration.shared.feedbackTarget() {
      case .page(let url): return json(["page": url])
      case .mail(let draft, _): return json(["mail": draft])
      }
    case "sendFeedback":
      NativeAppIntegration.shared.sendFeedback(argument)
    case "profileStats":
      let env = ProcessInfo.processInfo.environment
      guard env["SOLARA_BACKGROUND"] == "1", env["SOLARA_DATA_DIR"]?.isEmpty == false,
            let model = NativeSettingsHandle.model, let argument else { return #"{"error":"test instance and profile required"}"# }
      let stats = ProfilesAdapter(store: StoreSettingsSource(model: model)).stats(profileId: argument)
      return json(["historyPages": stats.historyPages, "bookmarks": stats.bookmarks])
    case "liveControl":
      let env = ProcessInfo.processInfo.environment
      guard env["SOLARA_BACKGROUND"] == "1", env["SOLARA_DATA_DIR"]?.isEmpty == false,
            env["SOLARA_LIVE_MOCK"]?.isEmpty == false,
            let window, let argument else { return #"{"accepted":false}"# }
      return json(["accepted": liveControl(argument, in: window)])
    case "blockingLevel", "filterList":
      let env = ProcessInfo.processInfo.environment
      guard env["SOLARA_BACKGROUND"] == "1", env["SOLARA_DATA_DIR"]?.isEmpty == false else { return #"{"error":"test instances only"}"# }
      guard let model = NativeSettingsWindow.makeContext()?.panes[.privacy] as? PrivacyPaneModel else { return #"{"error":"no privacy model"}"# }
      if action == "blockingLevel", let argument {
        filterListChange = ["pending": true]
        Task {
          let applied = await model.devSetBlockingLevel(argument)
          filterListChange = ["pending": false, "applied": applied]
        }
        return json(filterListChange)
      }
      guard let data = argument?.data(using: .utf8),
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let id = body["id"] as? String, let on = body["on"] as? Bool
      else { return #"{"error":"invalid filter list action or no privacy model"}"# }
      filterListChange = ["id": id, "on": on, "pending": true]
      Task {
        let applied = await model.devSetFilterList(id, on: on)
        filterListChange = ["id": id, "on": on, "pending": false, "applied": applied]
      }
      return json(filterListChange)
    case "filterListResult":
      return json(filterListChange)
    case "pairingFixture":
      guard SettingsDevActionAdmission.admits(action, environment: ProcessInfo.processInfo.environment) else {
        destroyPairingFixture()
        return #"{"error":"test instances only"}"#
      }
      guard let data = argument?.data(using: .utf8),
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let command = body["action"] as? String else { return #"{"error":"invalid fixture action"}"# }
      if command == "mount" {
        guard NativeSettingsWindow.makeContext()?.panes[.sync] is SyncPairingFixturePane else {
          destroyPairingFixture()
          return #"{"error":"fixture requires an isolated Settings provider"}"#
        }
        if pairingFixtureHost == nil { pairingFixtureHost = SyncPairingFixtureHost(isolatesWindowEvents: true) }
      }
      guard let pairingFixtureHost else { return #"{"error":"no mounted fixture"}"# }
      let result = pairingFixtureHost.drive(command, argument: body["argument"] as? String, settingsWindow: window)
      if command == "destroy" { self.pairingFixtureHost = nil }
      return json(result)
    case "pairingStatus":
      return json(["registered": TrustedPairingRegistration.service != nil, "backendReady": PairingServices.shared.backendReady, "fixtureMounted": pairingFixtureHost?.isMounted == true])
    case "script":
      let env = ProcessInfo.processInfo.environment
      guard env["SOLARA_BACKGROUND"] == "1", env["SOLARA_DATA_DIR"]?.isEmpty == false else { return #"{"error":"test instances only"}"# }
      guard let data = argument?.data(using: .utf8), let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let run = ShellScripting.nativeCommand
      else { return #"{"error":"no native scripting"}"# }
      let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
      var answer: [String: Any] = ["pending": true]
      let handled = run(body) { result, error in answer = ["result": result ?? NSNull(), "error": error ?? NSNull()] }
      answer["handled"] = handled
      answer["windows"] = ShellScripting.windows.count
      answer["frontBefore"] = frontBefore
      answer["frontAfter"] = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
      answer["active"] = NSApp.isActive
      return json(answer)
    case "secureFieldProbe":
      let env = ProcessInfo.processInfo.environment
      guard env["SOLARA_BACKGROUND"] == "1", env["SOLARA_DATA_DIR"]?.isEmpty == false else { return #"{"error":"test instances only"}"# }
      return json(SecureFieldProbe.run(argument ?? "window", settings: window))
    case "focusState":
      return json(SecureFieldProbe.focusState())
    case "configFiles":
      let env = ProcessInfo.processInfo.environment
      guard env["SOLARA_BACKGROUND"] == "1", env["SOLARA_DATA_DIR"]?.isEmpty == false else { return #"{"error":"test instances only"}"# }
      return json(configFiles(argument, window: window))
    case "front":
      return json(["front": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0, "active": NSApp.isActive])
    case "scriptState":
      guard let state = NativeStoreHandle.store?.state else { return #"{"error":"no store"}"# }
      return json(ScriptState.build(state))
    case "handoff":
      let activities = NSApp.windows.compactMap { window -> [String: Any]? in
        guard let activity = window.userActivity else { return nil }
        return ["window": window.windowNumber, "url": activity.webpageURL?.absoluteString as Any, "title": activity.title as Any]
      }
      return json(["handoff": activities])
    default:
      return #"{"error":"unknown action"}"#
    }
    return json(state(window))
  }

  static func backdrop(_ view: NSView?, active: Bool) -> [[String: Any]] {
    guard let view, let window = view.window else { return [] }
    var found: [[String: Any]] = []
    let name = String(describing: type(of: view))
    let frame = view.convert(view.bounds, to: nil)
    let fill = view.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.alphaComponent } ?? 0
    if let effect = view as? NSVisualEffectView {
      if active { effect.state = .active }
      found.append([
        "view": name, "frame": "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))",
        "material": effect.material.rawValue, "blending": effect.blendingMode == .behindWindow ? "behindWindow" : "withinWindow",
        "state": effect.state.rawValue, "hidden": effect.isHiddenOrHasHiddenAncestor,
      ])
    } else if name.localizedCaseInsensitiveContains("glass") || name.localizedCaseInsensitiveContains("backdrop") || view.isOpaque || fill > 0.01 {
      found.append([
        "view": name, "frame": "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))",
        "opaque": view.isOpaque, "fill": fill, "hidden": view.isHiddenOrHasHiddenAncestor,
      ])
    }
    if view === window.contentView?.superview {
      found.append(["window": "opaque=\(window.isOpaque) background=\(window.backgroundColor.alphaComponent) titlebarTransparent=\(window.titlebarAppearsTransparent)"])
    }
    for child in view.subviews { found += backdrop(child, active: active) }
    return found
  }

  static func keyCode(_ text: String) -> UInt16 {
    switch text {
    case "\r": 36
    case "\t": 48
    case "\u{1b}": 53
    default: 0
    }
  }

  static func state(_ window: NSWindow?) -> [String: Any] {
    guard let window else { return ["window": false] }
    let context = NativeSettingsWindow.makeContext()
    return [
      "window": window.windowNumber, "visible": window.isVisible, "key": window.isKeyWindow, "canBecomeKey": window.canBecomeKey,
      "title": window.title, "toolbarItems": window.toolbar?.items.count ?? -1,
      "firstResponder": describe(window.firstResponder), "query": context?.search.query ?? "",
      "pane": context?.navigation.pane.rawValue ?? "",
    ]
  }

  static func describe(_ responder: NSResponder?) -> String {
    var parts: [String] = []
    var view = responder as? NSView
    if view == nil, let responder { return String(describing: type(of: responder)) }
    while let current = view, parts.count < 4 {
      parts.append(String(describing: type(of: current)))
      view = current.superview
    }
    return parts.joined(separator: " < ")
  }

  static func json(_ object: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object), let text = String(data: data, encoding: .utf8) else { return "{}" }
    return text
  }
}

@MainActor
enum SecureFieldProbe {
  static func holder() -> Int {
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["kCGSSessionSecureInputPID"] as? Int ?? 0
  }

  static func run(_ variant: String, settings: NSWindow?) -> [String: Any] {
    let sheet = variant.contains("sheet"), swiftUI = variant.contains("swiftui")
    if sheet && settings == nil { return ["error": "open Settings first"] }
    let probe = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
    probe.isReleasedWhenClosed = false
    let field: NSView
    if swiftUI {
      let host = NSHostingView(rootView: SecureField("", text: .constant("")).frame(width: 200))
      host.frame = NSRect(x: 20, y: 20, width: 220, height: 30)
      probe.contentView?.addSubview(host)
      host.layoutSubtreeIfNeeded()
      field = secureField(in: host) ?? host
    } else {
      let secure = NSSecureTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
      probe.contentView?.addSubview(secure)
      field = secure
    }
    let before = holder()
    if sheet { settings?.beginSheet(probe) } else { probe.makeKeyAndOrderFront(nil) }
    probe.makeKey()
    let focused = probe.makeFirstResponder(secureField(in: field) ?? field)
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    let during = holder(), enabled = IsSecureEventInputEnabled(), key = probe.isKeyWindow
    let responder = probe.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
    let trace = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"].map { URL(fileURLWithPath: $0).appendingPathComponent("secure-input.trace") }
    let offset = trace.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
    let editor = (secureField(in: field) as? NSSecureTextField)?.currentEditor()
    let editing = editor != nil && editor === probe.firstResponder && (!sheet || probe.sheetParent === settings)
    probe.makeFirstResponder(nil)
    if sheet { settings?.endSheet(probe) }
    probe.orderOut(nil)
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    return [
      "variant": variant, "pid": Int(getpid()), "fieldFound": field !== probe.contentView, "focused": focused, "responder": responder,
      "editing": editing, "traceOffset": offset ?? -1,
      "isKey": key, "appActive": NSApp.isActive, "holderBefore": before, "holderDuring": during, "enabledDuring": enabled,
      "holderAfter": holder(),
    ]
  }

  static func focusState() -> [String: Any] {
    let key = NSApp.keyWindow
    return [
      "keyWindow": key.map { String(describing: type(of: $0)) } ?? "nil", "keyWindowTitle": key?.title ?? "",
      "firstResponder": key?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil",
      "appActive": NSApp.isActive, "holder": holder(), "enabled": IsSecureEventInputEnabled(),
    ]
  }

  private static func secureField(in view: NSView) -> NSView? {
    if view is NSSecureTextField { return view }
    for child in view.subviews { if let found = secureField(in: child) { return found } }
    return nil
  }
}

#if SOLARA_PROBES

@MainActor
public enum SyncFixtureProbe {
  public static func run(_ action: String, _ args: [String: Any]) async throws -> [String: Any] {
    if action == "bookmark" || action == "bookmarkCount" {
      guard let title = args["title"] as? String else { return [:] }
      let profile = Settings.defaultProfileID
      if action == "bookmarkCount" {
        let snapshot = try NativeBookmarkWriter.snapshot(profile: profile)
        let document = try JSONValue.parseBookmark(snapshot["document"] as? String ?? "{}")
        return ["ready": snapshot["ready"] as? Bool == true,
          "count": document["nodes"]?.object?.values.filter { $0["title"]?.string == title }.count ?? 0]
      }
      guard let url = args["url"] as? String else { return [:] }
      let binding = try NativeBookmarkWriter.binding(profile: profile)
      guard let engine = binding["engine"] as? String, let generation = binding["generation"] as? String else { return [:] }
      let changes: JSONValue = [["method": "addBookmark", "args": [[
        "profileId": .string(profile), "title": .string(title), "url": .string(url),
      ]]]]
      _ = try await NativeBookmarkWriter.submit(profile: profile, mutationsJSON: changes.text(), engine: engine,
        generation: generation, requestID: UUID().uuidString, includeDocument: false)
      return ["ok": true]
    }
    if action == "openSettings" {
      NativeSettingsWindow.navigate(pane: "sync", profileId: nil, detail: nil)
      WindowHost.openAuxiliary(id: "settings", kind: "settings", title: "Settings")
      return ["number": WindowHost.window(id: "settings")?.windowNumber ?? 0]
    }
    if action == "deleteProfile" {
      guard let id = args["id"] as? String else { return [:] }
      NativeSettingsWindow.navigate(pane: "profiles", profileId: id, detail: nil)
      let data = try JSONSerialization.data(withJSONObject: ["id": id, "confirmed": true])
      let result = await SettingsWritesDev.drive("delete", String(decoding: data, as: UTF8.self))
      return try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any] ?? [:]
    }
    if action == "passwordEvidence" {
      let rows: [(String, String)]? = await withCheckedContinuation { reply in
        SolaraCoreServices.listPasswords(profile: "") { result in
          let entries = result["passwords"] as? [[String: Any]]
          reply.resume(returning: entries?.compactMap { entry in
            guard let origin = entry["origin"] as? String, let username = entry["username"] as? String else { return nil }
            return (origin, username)
          })
        }
      }
      guard let rows else { return [:] }
      var items: [[String: String]] = []
      for (origin, username) in rows {
        guard let url = URL(string: origin), url.host?.hasSuffix(".example") == true else { return [:] }
        let secret: String? = await withCheckedContinuation { reply in
          SolaraCoreServices.password(profile: "", origin: origin, username: username) { value in
            reply.resume(returning: value["password"] as? String)
          }
        }
        guard let secret else { return [:] }
        let canonical = origin.hasSuffix("/") ? String(origin.dropLast()) : origin
        let bytes = Data("\(canonical) \(username)=\(secret)".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        items.append(["origin": canonical, "username": username, "digest": digest])
      }
      return ["items": items.sorted { ($0["origin"] ?? "", $0["username"] ?? "") < ($1["origin"] ?? "", $1["username"] ?? "") }]
    }
    let origin = args["origin"] as? String ?? ""
    let username = args["username"] as? String ?? ""
    let secret = args["secret"] as? String ?? ""
    return await withCheckedContinuation { reply in
      switch action {
      case "passwordCount":
        SolaraCoreServices.listPasswords(profile: "") { value in
          reply.resume(returning: ["count": (value["passwords"] as? [Any])?.count ?? -1])
        }
      case "savePassword":
        SolaraCoreServices.savePassword(profile: "", origin: origin, username: username, password: secret) { value in
          reply.resume(returning: ["ok": value["ok"] as? Bool == true])
        }
      case "deletePassword":
        SolaraCoreServices.deletePassword(profile: "", origin: origin, username: username) { value in
          reply.resume(returning: ["ok": value["ok"] as? Bool == true])
        }
      case "matchPassword":
        SolaraCoreServices.password(profile: "", origin: origin, username: username) { value in
          reply.resume(returning: ["matches": value["password"] as? String == secret])
        }
      default: reply.resume(returning: [:])
      }
    }
  }
}

@MainActor
public enum SettingsDriverProbe {
  public static let uiActions: Set<String> = ["blockingLevel", "filterList", "filterListResult", "open", "navigate", "switch", "state", "close", "type", "search",
    "focusSearch", "timings", "configFiles", "profileStats", "liveControl", "pairingStatus", "pairingFixture", "capture", "bundledSiteIcons", "secureFieldProbe"]
  public static let writeActions: Set<String> = ["snapshot", "state", "create", "update", "delete", "reorder", "arcThemeChoices",
    "layout", "openURLs", "openInNewTab", "openInBrowser", "openInternalPage", "openImport", "clear", "installCli", "cliStatus", "manageExtensions"]
  public static let importActions: Set<String> = ["state", "select", "next", "unlock", "target", "restoreArc",
    "ackRelease", "cancelRun", "cancelRestoreArc", "kinds", "close", "traceReset", "profiles", "spaces", "html", "safariExport", "safariDirect"]

  private static func payload(_ text: String) throws -> Any {
    try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
  }

  private static func layoutComparison(_ text: String) throws -> [String: Any] {
    guard let sample = try payload(text) as? [String: Any],
      let first = sample["first"] as? [String: Any],
      let settled = sample["settled"] as? [String: Any] else {
      return try payload(text) as? [String: Any] ?? [:]
    }
    func values(_ capture: [String: Any], _ key: String) -> [String: Any] {
      (capture[key] as? [[Any]] ?? []).reduce(into: [:]) { result, row in
        guard row.count == 2, let name = row[0] as? String else { return }
        result[name] = row[1]
      }
    }
    let oldFrames = values(first, "frames")
    let newFrames = values(settled, "frames")
    let oldText = values(first, "texts")
    let newText = values(settled, "texts")
    let oldSwitches = values(first, "switches")
    let newSwitches = values(settled, "switches")
    var problems: [String] = []
    for name in oldFrames.keys.sorted() {
      guard let next = newFrames[name] else {
        problems.append("disappeared: \(name)")
        continue
      }
      if let before = oldFrames[name] as? [Double], let after = next as? [Double],
        zip(before, after).contains(where: { abs($0.0 - $0.1) > 0.5 }) {
        problems.append("moved: \(name) \(before) -> \(after)")
      }
    }
    for name in newFrames.keys.sorted() where oldFrames[name] == nil { problems.append("appeared: \(name)") }
    for name in newText.keys.sorted() {
      if let before = oldText[name] as? String, let after = newText[name] as? String, before != after {
        problems.append("text changed: \(String(reflecting: before)) -> \(String(reflecting: after))")
      }
    }
    for name in newSwitches.keys.sorted() {
      if let before = oldSwitches[name] as? Bool, let after = newSwitches[name] as? Bool, before != after {
        problems.append("switch changed: \(name) \(before) -> \(after)")
      }
    }
    return ["shownAfter": sample["shownAfter"] ?? NSNull(), "problemCount": problems.count,
      "problems": problems.prefix(15).map { String($0.prefix(1024)) },
      "firstViewCount": (first["frames"] as? [[Any]])?.count ?? 0,
      "settledViewCount": (settled["frames"] as? [[Any]])?.count ?? 0,
      "firstSwitchCount": (first["switches"] as? [[Any]])?.count ?? 0,
      "settledSwitchCount": (settled["switches"] as? [[Any]])?.count ?? 0]
  }

  public static func ui(_ action: String, _ data: [String: Any]) async throws -> Any {
    let argument = data["argument"] as? String
    switch action {
    case "open", "navigate", "switch":
      guard let pane = data["pane"] as? String, SettingsPane(rawValue: pane) != nil else { return ["error": "unknown pane"] }
      if action == "switch" {
        let text = await withCheckedContinuation { reply in SettingsDev.switchPane(pane) { reply.resume(returning: $0) } }
        return try layoutComparison(text)
      }
      let at = Date().timeIntervalSince1970 * 1000
      NativeSettingsWindow.navigate(pane: pane, profileId: data["profileId"] as? String, detail: nil)
      if action == "open" { WindowHost.openAuxiliary(id: "settings", kind: "settings", title: "Settings") }
      return ["at": at]
    case "bundledSiteIcons":
      let icons = [("github", "https://github.com", false), ("github-dark", "https://github.com", true),
                   ("notion", "https://notion.so", false), ("drive", "https://drive.google.com", false)]
      var output: [String: [String: String]] = [:]
      for (name, page, dark) in icons {
        let settings = NativeSettingsWindow.bundledSiteIcon(name)
        let bytes = await NativeHistoryCatalog.client.bundledFavicon(page: page, dark: dark)
        let history = bytes.flatMap(NSImage.init(data:))
        func rendered(_ source: NSImage?) -> String? {
          guard let source, source.isValid else { return nil }
          let size = NSSize(width: 24, height: 24)
          let image = NSImage(size: size, flipped: false) { bounds in
            source.draw(in: bounds)
            return true
          }
          return image.tiffRepresentation.map { SHA256.hash(data: $0).description }
        }
        guard let settings = rendered(settings), let history = rendered(history) else { continue }
        output[name] = ["settings": settings, "history": history]
      }
      return output
    case "focusSearch":
      NativeSettingsWindow.focusSearch()
      return true
    case "timings":
      return try payload(SettingsTimings.takeJSON())
    default:
      return try payload(SettingsDev.drive(action, argument))
    }
  }

  public static func write(_ action: String, _ arguments: [String: Any]) async throws -> Any {
    let data = try JSONSerialization.data(withJSONObject: arguments)
    return try await payload(SettingsWritesDev.drive(action, String(decoding: data, as: UTF8.self)))
  }

  private static var fixtureRun: Task<Void, Never>?

  public static func profileFixture(_ action: String, profile: String, engine: String, store: Store,
    arguments: [String: Any], dataPath: String) async throws -> [String: Any] {
    func engineRead(_ method: String, _ args: [String: Any]) async throws -> [String: Any] {
      let encoded = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
      let text: String = await withCheckedContinuation { continuation in
        SolaraCoreEngineBridge.call(method, profile: engine, args: encoded) { continuation.resume(returning: $0) }
      }
      return try payload(text) as? [String: Any] ?? [:]
    }
    switch action {
    case "cleanup": return ["mockKeychain": !SolaraCoreHost.chromeUsesRealKeychain, "pending": store.state.orphanedProfileData]
    case "loaded": return ["names": SolaraCoreHost.loadedProfileNames]
    case "warmup": return ["state": try payload(NativeProfileWarmup.shared.dev("describe"))]
    case "dots": return ["sidebar": try payload(NativeSidebarShell.describe("w1"))]
    case "blocker": return SolaraCoreSiteControlsBridge.webKitBlockerStatus(host: "127.0.0.1")
    case "switch":
      let started = ProcessInfo.processInfo.systemUptime
      _ = try store.dispatch(Command("switchProfile", ["w1", .string(profile)]), origin: .native)
      guard let model = store.state.windows["w1"] else { return [:] }
      let rows = model.tabIds.filter { store.state.tabs[$0]?.profileId == profile }.count
      return ["selected": model.profileId, "rows": rows, "commitMs": (ProcessInfo.processInfo.systemUptime - started) * 1000,
        "engineLoadedAtCommit": SolaraCoreHost.loadedProfileNames.contains(engine)]
    case "install", "extensions":
      let path = dataPath + "/lazy-extension"
      let text: String = await withCheckedContinuation { continuation in
        let complete: ([String: Any]) -> Void = { result in
          let data = try? JSONSerialization.data(withJSONObject: result)
          continuation.resume(returning: data.map { String(decoding: $0, as: UTF8.self) } ?? "{}")
        }
        if action == "install" { SolaraCoreServices.installExtension(path: path, profile: engine, completion: complete) }
        else { SolaraCoreServices.listExtensions(profile: engine, completion: complete) }
      }
      return try payload(text) as? [String: Any] ?? [:]
    case "library":
      let history = NativeHistoryCatalog.catalog.history(engineProfile: engine)
      let book = try? NativeBookmarkWriter.snapshot(profile: profile)
      let icons = NativeHistoryCatalog.cachedFaviconURIs(Array(store.state.tabs.values), state: store.state)
      return ["document": book?["document"] ?? NSNull(), "ready": book?["ready"] ?? false,
        "hasView": book?["hasView"] ?? false, "historyReady": history.ready, "history": history.entries.map(\.url), "favicons": icons.count]
    case "menuFolder":
      let binding = try NativeBookmarkWriter.binding(profile: profile)
      guard let generation = binding["generation"] as? String else { return [:] }
      let mutation: JSONValue = [["method": "addBookmarkFolder", "args": [["profileId": .string(profile), "title": "Multi menu folder"]]]]
      let result = try await NativeBookmarkWriter.submit(profile: profile, mutationsJSON: mutation.text(), engine: engine,
        generation: generation, requestID: UUID().uuidString, includeDocument: false)
      return ["results": result["results"] ?? NSNull()]
    case "mark":
      guard let url = arguments["url"] as? String, let address = URLComponents(string: url), address.scheme == "http",
        address.host == "127.0.0.1", address.port != nil, ["/mark-" + profile, "/cold-mark"].contains(address.path) else { return [:] }
      let binding = try NativeBookmarkWriter.binding(profile: profile)
      guard let generation = binding["generation"] as? String else { return [:] }
      let title = address.path == "/cold-mark" ? "Cold mark" : "Mark " + profile
      let mutation: JSONValue = [["method": "addBookmark", "args": [["profileId": .string(profile), "title": .string(title), "url": .string(url)]]]]
      let result = try await NativeBookmarkWriter.submit(profile: profile, mutationsJSON: mutation.text(), engine: engine,
        generation: generation, requestID: UUID().uuidString, includeDocument: false)
      return ["results": result["results"] ?? NSNull()]
    case "syncNow", "syncState":
      guard ProcessInfo.processInfo.environment["SOLARA_SYNC_DEFAULT_FOLDER"] != nil else { return [:] }
      if action == "syncNow" { await SyncDriver.syncNowFromSettings() }
      return (SyncDriver.presentation ?? [:]).filter { ["status", "lastSyncedAt", "error"].contains($0.key) }
    case "importStart":
      guard fixtureRun == nil, ProcessInfo.processInfo.environment["SOLARA_IMPORT_SOURCE_DIR"] != nil else { return ["started": false] }
      fixtureRun = Task { @MainActor in
        defer { fixtureRun = nil }
        let first = await NativeImportWindow.drive("next", nil)
        if first["step"] as? String == "profiles" { _ = await NativeImportWindow.drive("next", nil) }
      }
      return ["started": true]
    case "importPending": return ["pending": fixtureRun != nil]
    case "adoption":
      let raw = try JSONValue.parse(DocumentStore.read("sync.json") ?? "null")
      return ["adopting": raw["profiles"]?["default"]?["themeAdopting"]?.bool ?? false]
    case "importEvidence", "seedIcon":
      guard ProcessInfo.processInfo.environment["SOLARA_IMPORT_SOURCE_DIR"] != nil else { return [:] }
      let pages = ["https://calendar.example/", "https://today.example/", "https://later.example/", "https://mail.example.com/"]
      let loaded: Bool = await withCheckedContinuation { continuation in
        SolaraCoreHost.ensureProfile(engine) { continuation.resume(returning: $0) }
      }
      guard loaded else { return [:] }
      if action == "seedIcon" {
        guard let icon = arguments["icon"] as? [String: Any], let page = icon["page"] as? String, pages.contains(page),
          let png = icon["png"] as? String, png.utf8.count < 32768, (icon["icon"] as? String)?.hasPrefix(page) == true,
          try await engineRead("ac_favicons_set", icon)["stored"] as? Bool == true else { return [:] }
        return ["uri": await NativeHistoryCatalog.faviconURI(page: page, source: nil, profileId: profile, dark: false) as Any? ?? NSNull()]
      }
      let icons = try await engineRead("ac_favicons_get", ["pages": pages, "icons": [], "size": 32])
      let history = try await engineRead("ac_history_query", ["maxUrls": 100, "maxVisits": 100])
      var cache: [String: String] = [:]
      for page in pages { cache[page] = await NativeHistoryCatalog.faviconURI(page: page, source: nil, profileId: profile, dark: false) }
      return ["icons": icons, "history": history, "cache": cache]
    default: return [:]
    }
  }

  public static func importAction(_ action: String, _ argument: String?) async -> [String: Any] {
    await NativeImportWindow.drive(action, argument)
  }

  public static func importLibrary() throws -> [String: Any] {
    let engine = ""
    let nativeHistory = NativeHistoryCatalog.catalog.history(engineProfile: engine).entries
    let bookmarks = (try? NativeBookmarkWriter.snapshot(profile: "default")) ?? [:]
    return ["document": bookmarks["document"] ?? NSNull(), "hasView": bookmarks["hasView"] ?? false,
      "history": nativeHistory.map { ["url": $0.url, "visits": $0.visits] }]
  }

  public static func seedArcHolder() async throws -> [String: Any] {
    let profile = "default"
    let binding = try NativeBookmarkWriter.binding(profile: profile)
    guard let engine = binding["engine"] as? String, let generation = binding["generation"] as? String else { return [:] }
    func add(_ method: String, _ args: JSONValue) async throws -> String? {
      let mutation: JSONValue = [["method": .string(method), "args": [args]]]
      let result = try await NativeBookmarkWriter.submit(profile: profile, mutationsJSON: mutation.text(),
        engine: engine, generation: generation, requestID: UUID().uuidString, includeDocument: false)
      return (result["results"] as? String).flatMap { try? JSONValue.parseBookmark($0).array?.first?.string }
    }
    guard let holder = try await add("addBookmarkFolder", ["profileId": .string(profile), "title": "Fixture (Arc)"]),
      let group = try await add("addBookmarkFolder", ["profileId": .string(profile), "parentId": .string(holder), "title": "Restore Fixture"])
    else { return [:] }
    _ = try await add("addBookmark", ["profileId": .string(profile), "parentId": .string(group), "title": "Reading",
      "url": "https://restore.example/reading"])
    return ["holder": holder]
  }

  public static func materialize(before: BrowserState, after: BrowserState) {
    NativeWorkspaceCommands.materializeChanges(before: before, after: after)
  }
}

@MainActor
public enum SettingsRead {
  public static func snapshot() -> [String: Any]? {
    guard NativeSettingsWindow.window != nil else { return nil }
    let search = SettingsDev.search().filter { ["query", "results", "pane", "flash", "anchor", "viewport"].contains($0.key) }
    return ["layout": SettingsDev.lastSwitch ?? NSNull(), "search": search]
  }
}
#endif
#endif

#if DEBUG && SOLARA_PROBES
@MainActor
public enum PageDriverProbe {
  public static func perform(_ action: String, args: [String: Any], store: Store) throws -> [String: Any] {
    let previous = store.state
    let windowId = args["windowId"] as? String ?? ""
    let tabId = args["tabId"] as? String ?? ""
    let url = args["url"] as? String ?? ""
    func dispatch(_ name: String, _ arguments: [JSONValue]) throws -> JSONValue? {
      let receipt = try store.dispatch(Command(name, arguments), origin: .native)
      NativeWorkspaceCommands.materializeChanges(before: previous, after: store.state)
      return receipt.result
    }
    switch action {
    case "openTab":
      return ["id": try dispatch("newTab", [.string(windowId), ["url": .string(url)]])?.string as Any? ?? NSNull()]
    case "openNewTab":
      return ["ok": NativeWorkspaceCommands.perform("newTab", windowId: windowId)]
    case "activate":
      _ = try dispatch("activate", [.string(tabId)])
      return ["ok": true]
    case "navigate":
      _ = try dispatch("navigate", [.string(tabId), .string(url)])
      return ["ok": true]
    case "closeTab":
      NativeWorkspaceCommands.closeTabs([tabId], windowId: windowId, store: store)
      return ["ok": true]
    case "openLittle":
      return ["id": try dispatch("createWindow", [["small": true, "url": .string(url)]])?.string as Any? ?? NSNull()]
    case "openPrivate":
      return ["id": try dispatch("createWindow", [["incognito": true]])?.string as Any? ?? NSNull()]
    case "closeWindow":
      return ["ok": NativeWorkspaceCommands.perform("closeWindow", windowId: windowId)]
    case "setting":
      guard let name = args["name"] as? String, let value = args["value"] else { return [:] }
      let wrapped = try JSONSerialization.data(withJSONObject: [name: value])
      _ = try dispatch("updateSettings", [JSONValue.parse(wrapped)])
      return ["ok": true]
    case "zoom":
      return PaneOverlayRead.zoom(windowId: windowId, tabId: tabId) ?? [:]
    case "magnet":
      let text = NativeDownloadMagnet.describe(windowId)
      return (try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) as? [String: Any]) ?? [:]
    case "downloads":
      return ["items": previous.downloads.map { item in
        ["id": item.id, "state": item.state as Any? ?? NSNull(), "filename": item.filename, "path": item.path,
          "url": item.url, "offTheRecord": item.offTheRecord] as [String: Any]
      }]
    case "downloadsOpen":
      return ["open": previous.windowUi[windowId]?.downloadsOpen ?? false]
    case "removeDownload":
      guard let id = args["id"] as? String else { return [:] }
      _ = try dispatch("removeDownload", [.string(id)])
      return ["ok": true]
    case "switchProfile":
      guard let profileId = args["profileId"] as? String else { return [:] }
      _ = try dispatch("switchProfile", [.string(windowId), .string(profileId)])
      return ["ok": true]
    case "markFixture":
      guard let id = previous.activeTabId(windowId),
        let view = NativeNewTabHost.tourView(windowId: windowId, tabId: id) else { return ["ok": false] }
      view.marks = Dictionary(uniqueKeysWithValues: MarkLayer.Name.allCases.map { ($0.rawValue, url) })
      view.propsDidUpdate()
      return ["ok": true]
    case "hero":
      guard let tabId = previous.activeTabId(windowId),
        let view = NativeNewTabHost.tourView(windowId: windowId, tabId: tabId) else { return [:] }
      return view.driverState()
    case "notice":
      let mode = args["mode"] as? String ?? "state"
      let detail = args["argument"] as? String
      if args["kind"] as? String == "checkInBanner" { return HostedCheckInBanner.drive(windowId, mode, detail) }
      return HostedPostcard.drive(windowId, args["kind"] as? String ?? "", mode, detail)
    case "noticeState":
      let raw = NativeNewTabNotices.shared.drive(args["mode"] as? String ?? "state", args["argument"] as? String)
      return try JSONSerialization.jsonObject(with: Data(raw.text().utf8)) as? [String: Any] ?? [:]
    case "personalize":
      return HostedPersonalize.drive(windowId, args["mode"] as? String ?? "state", args["argument"] as? String)
    case "personalizeState":
      let state = previous.stateJSON
      let profiles = state["profiles"]?.object ?? [:]
      return ["profiles": Dictionary(uniqueKeysWithValues: profiles.map { id, profile in
        (id, profile["color"]?.string as Any? ?? NSNull())
      }),
        "layout": state["windows"]?[windowId]?["tabLayout"]?.string as Any? ?? NSNull()]
    default:
      return [:]
    }
  }
}
#endif
