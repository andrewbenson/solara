import AppKit
import SolaraModel
import SolaraStore
import SwiftUI
import Testing
@testable import SolaraUI

@MainActor
private final class AgentFixture: AgentSettings {
  let agentProfiles = [
    Profile(id: "default", name: "Personal", color: "blue", icon: nil, createdAt: 0),
    Profile(id: "p-work-1", name: "Work", color: "green", icon: nil, createdAt: 1),
  ]
  let root = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
  var agentRoot: URL? { root }
  var grants: AgentGrants { AgentGrants(root: root) }
  var agentPolicy: AgentPolicy? { try? grants.load() }
  var writes = 0
  var rotations = [String]()
  func rotateAgentCredential(_ client: String) throws { rotations.append(client) }

  init() throws { try resetAgentGrants() }

  func updateAgentGrants(_ change: (inout AgentPolicy) -> Void) throws {
    try grants.update(change)
    writes += 1
  }

  func resetAgentGrants() throws { try grants.reset(agentProfiles) }
  func clean() { try? FileManager.default.removeItem(at: root) }
}

@MainActor
struct AgentsPaneTests {
  @Test func levelsExplainLocalCommandAccess() {
    #expect(AgentsPaneModel.accessDescription.contains("limits what Solara offers an app"))
    #expect(AgentsPaneModel.accessDescription.contains("run commands on this Mac can access more"))
  }

  @Test func raycastRequiresOptInAndHasItsOwnLevel() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service, home: service.root)
    try FileManager.default.createDirectory(at: service.root.appending(path: "Applications/Raycast.app"), withIntermediateDirectories: true)
    #expect(model.raycastInstalled)
    model.addRaycast()
    #expect(service.writes == 0)
    model.enable(true)
    model.terminal(true)
    #expect(model.policy.clients["raycast"] == nil)
    model.addRaycast()
    #expect(model.policy.clients["raycast"]?.cap == .read)
    #expect(model.policy.clients["raycast"]?.registration == nil)
    model.choose(.act, for: .client("raycast"))
    #expect(model.policy.clients["raycast"]?.cap == .act)
    #expect(model.policy.clients["terminal"]?.cap == .read)
    model.remove("raycast")
    #expect(model.policy.clients["raycast"] == nil)
    #expect(model.policy.clients["terminal"]?.cap == .read)
  }

  @Test func terminalAndMasterRequireSeparateChoices() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service, home: service.root)
    #expect(!model.policy.enabled)
    model.terminal(true)
    #expect(service.writes == 0)
    model.enable(true)
    #expect(model.policy.clients.isEmpty)
    model.terminal(true)
    #expect(model.policy.clients["terminal"]?.cap == .read)
    model.terminal(false)
    #expect(model.policy.clients.isEmpty)
  }

  @Test func developerWaitsForConsentAndScopeCanBeEmpty() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service, home: service.root)
    let profile = service.agentProfiles[0]
    try service.updateAgentGrants {
      $0.enabled = true
      $0.clients["Editor"] = AgentClient()
    }
    model.rotate("Editor")
    model.rotate("unknown")
    #expect(service.rotations == ["Editor"])
    #expect(model.policy.clients["Editor"]?.cap == .read)
    model.choose(.developer, for: .profile(profile))
    #expect(model.pending != nil)
    #expect(model.policy.level(for: profile) == .read)
    model.pending = nil
    model.choose(.act, for: .profile(profile))
    model.choose(.developer, for: .client("Editor"))
    #expect(model.policy.clients["Editor"]?.cap == .read)
    model.confirm(try #require(model.pending))
    #expect(model.policy.clients["Editor"]?.cap == .developer)
    #expect(model.pending == nil)
    #expect(model.policy.level(client: "Editor", profile: profile, incognito: false) == .act)
    model.choose(.developer, for: .profile(profile))
    model.confirm(try #require(model.pending))
    #expect(model.policy.level(for: profile) == .developer)
    model.restrict("Editor", to: [])
    #expect(model.policy.level(client: "Editor", profile: profile, incognito: false) == .off)
    model.restrict("Editor", to: [profile.id])
    #expect(model.policy.level(client: "Editor", profile: profile, incognito: false) == .developer)
    #expect(model.policy.level(client: "Editor", profile: service.agentProfiles[1], incognito: false) == .off)
    model.remove("Editor")
    #expect(service.grants.read().clients.isEmpty)
  }

  @Test func unreadableRequiresExplicitReset() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service, home: service.root)
    model.enable(true)
    try Data("broken".utf8).write(to: service.grants.file)
    #expect(model.unavailable)
    #expect(!model.policy.enabled)
    model.enable(true)
    #expect(model.unavailable)
    model.reset()
    #expect(!model.unavailable)
    #expect(!model.policy.enabled)
    #expect(model.policy.clients.isEmpty)
  }

  @Test func aFailedSaveLeavesNoAccessAndOffersTheSnippet() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service, home: service.root)
    model.enable(true)
    model.prepareApp(.codex)
    let review = try #require(model.review)
    let file = try #require(review.edit?.file)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("model = \"x\"\n".utf8).write(to: file)
    model.add(review)
    #expect(model.policy.clients.isEmpty)
    #expect(try Data(contentsOf: file) == Data("model = \"x\"\n".utf8))
    #expect(model.review?.edit == nil)
    #expect(model.review?.snippet.contains("[mcp_servers.solara]") == true)
  }

  @Test func appReviewAndRemoval() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service, home: service.root)
    model.enable(true)
    model.prepareApp(.cursor)
    let review = try #require(model.review)
    let file = try #require(review.edit?.file)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(model.policy.clients.isEmpty)
    model.add(review)
    #expect(model.policy.clients["Cursor"]?.cap == .read)
    #expect(model.policy.clients["Cursor"]?.registration == review.id)
    #expect(model.policy.clients["terminal"] == nil)
    try Data("changed".utf8).write(to: file)
    model.remove("Cursor")
    #expect(model.policy.clients.isEmpty)
    #expect(try Data(contentsOf: file) == Data("changed".utf8))
  }

  @Test(.enabled(if: Snapshot.directory != nil))
  func rendersAgents() async throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let (context, _) = await SettingsFixture.loaded()
    context.panes[.agents] = AgentsPaneModel(service, home: service.root)
    try await Self.render(context, .advanced, "advanced")
    try await Self.render(context, .tabs, "tabs")
    try await Self.render(context, .agents, "agents-off")
    try service.updateAgentGrants {
      $0.enabled = true
      $0.setLevel(.act, for: service.agentProfiles[0])
      $0.clients["Editor"] = AgentClient(cap: .read, scope: .only(["default"]))
      $0.clients["terminal"] = AgentClient(cap: .act)
    }
    for app in AgentApp.allCases {
      let file = service.root.appending(path: app.relativePath)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data((app == .codex ? "" : "{}").utf8).write(to: file)
    }
    try await Self.render(context, .agents, "agents")
  }

  private static func host(_ context: SettingsContext) -> (NSPanel, NSView) {
    _ = NSApplication.shared
    let window = NSPanel(contentRect: NSRect(x: -10000, y: -10000, width: 606, height: 890),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    let place = context.navigation.place
    let root = context.panes[place.pane]!.view(place)
      .environment(\.settingsContext, context)
      .environment(\.controlActiveState, .key)
      .background(Color(nsColor: .windowBackgroundColor))
    let host = NSHostingView(rootView: root)
    host.wantsLayer = true
    window.contentView = host
    window.orderFront(nil)
    return (window, host)
  }

  private static func render(_ context: SettingsContext, _ pane: SettingsPane, _ name: String) async throws {
    let directory = try #require(Snapshot.directory)
    context.navigation.go(pane)
    context.syncShown()
    for dark in [false, true] {
      let (window, host) = host(context)
      defer { window.close() }
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      try await SettingsRevealTests.settle(host)
      let frame = host
      let bitmap = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
      let graphics = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
      let layer = try #require(frame.layer)
      graphics.cgContext.translateBy(x: 0, y: frame.bounds.height)
      graphics.cgContext.scaleBy(x: 1, y: -1)
      layer.render(in: graphics.cgContext)
      let png = try #require(bitmap.representation(using: .png, properties: [:]))
      try png.write(to: directory.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
    }
  }
}

#if DEBUG
extension AgentsPaneTests {
  @Test func controlsHaveAccessibleNamesAndMasterGatesThePane() async throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let (context, _) = await SettingsFixture.loaded()
    context.panes[.agents] = AgentsPaneModel(service, home: service.root)
    context.navigation.go(.agents)
    context.syncShown()
    await configurePairingTestApplication()
    let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    let previous = NSApp.accessibilityAttributeValue(attribute)
    NSApp.accessibilitySetValue(true, forAttribute: attribute)
    defer { NSApp.accessibilitySetValue(previous ?? false, forAttribute: attribute) }
    let (window, host) = Self.host(context)
    defer { window.close() }
    try await SettingsRevealTests.settle(host)
    var controls = [String: AnyObject]()
    var visited = Set<ObjectIdentifier>()
    func walk(_ object: NSObject) {
      guard visited.insert(ObjectIdentifier(object)).inserted else { return }
      if let id = (object as AnyObject).accessibilityIdentifier?(), id.hasPrefix("agent-") {
        controls[id] = object
      }
      for name in ["accessibilityChildren", "accessibilityChildrenInNavigationOrder"] {
        let selector = NSSelectorFromString(name)
        if object.responds(to: selector), let children = object.perform(selector)?.takeUnretainedValue() as? [Any] {
          for case let child as NSObject in children { walk(child) }
        }
      }
    }
    walk(window)
    #expect(controls["agent-exec"] == nil)
    for id in ["agent-master", "agent-terminal", "agent-profile-default"] {
      let control = try #require(controls[id])
      #expect(control.accessibilityLabel?()?.isEmpty == false)
      #expect(control.isAccessibilityEnabled?() == (id == "agent-master"))
    }
    let master = try #require(controls["agent-master"])
    #expect(master.accessibilityPerformPress?() == true)
    try await SettingsRevealTests.settle(host)
    #expect(service.grants.read().enabled)
  }
}
#endif

extension AgentsPaneTests {
  @Test(arguments: AgentApp.allCases)
  func linkedConfigOffersNamedSnippet(app: AgentApp) throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service, home: service.root)
    model.enable(true)
    let file = service.root.appending(path: app.relativePath)
    let target = service.root.appending(path: "dotfile")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("untouched".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
    model.prepareApp(app)
    let item = try #require(model.review)
    #expect(item.name == app.rawValue)
    #expect(item.edit == nil)
    #expect(item.snippet.contains(item.id.uuidString))
    #expect(item.snippet.contains(app == .codex ? "[mcp_servers.solara]" : app.section))
    #expect(model.policy.clients.isEmpty)
    #expect(try Data(contentsOf: target) == Data("untouched".utf8))
  }
}

extension AgentsPaneTests {
  @Test func changedDuringReviewOffersCopyWithoutWriting() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service, home: service.root)
    model.enable(true)
    model.prepareApp(.code)
    let original = try #require(model.review)
    let file = try #require(original.edit?.file)
    let changed = Data("{\"other\":true}".utf8)
    try changed.write(to: file)
    model.add(original)
    let copy = try #require(model.review)
    #expect(copy.edit == nil)
    #expect(copy.snippet == original.snippet)
    #expect(model.policy.clients.isEmpty)
    #expect(try Data(contentsOf: file) == changed)
  }
}

extension AgentsPaneTests {
  @Test func skillOfferAndReviewRequireTerminal() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service, home: service.root)
    let skill = AgentSkill(header: "---\nname: solara\n",
      folders: ["claude-code": ".claude/skills/solara", "codex": ".agents/skills/solara", "cursor": ".cursor/skills/solara"],
      files: ["SKILL.md": "---\nname: solara\n---\nNew", "references/legacy.md": "Reference"])
    model.skill = skill
    for app in AgentApp.allCases {
      let config = service.root.appending(path: app.relativePath)
      try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data().write(to: config)
    }
    #expect(model.skillApps.isEmpty)
    model.enable(true)
    #expect(model.skillApps.isEmpty)
    model.terminal(true)
    #expect(model.skillApps == [.code, .codex, .cursor])
    #expect(skill.folder(.desktop, home: service.root) == nil)
    #expect(skill.folder(.vscode, home: service.root) == nil)
    let folder = try #require(skill.folder(.code, home: service.root))
    let file = folder.appending(path: "SKILL.md")
    let review = SkillReview(app: .code, folder: folder, state: .missing, remove: false)
    model.skillReview = review
    #expect(skill.state(folder) == .missing)
    model.enable(false)
    model.applySkill(review)
    #expect(skill.state(folder) == .missing)
    model.enable(true)
    model.applySkill(review)
    #expect(skill.state(folder) == .installed)
    try Data((skill.header + "old").utf8).write(to: file)
    #expect(skill.state(folder) == .older)
    try skill.apply(folder, expected: .older, remove: false)
    #expect(skill.state(folder) == .installed)
    try Data("unrelated".utf8).write(to: file)
    #expect(skill.state(folder) == .foreign)
    for remove in [true, false] {
      #expect(throws: Error.self) { try skill.apply(folder, expected: .installed, remove: remove) }
      #expect(try Data(contentsOf: file) == Data("unrelated".utf8))
    }
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: folder.appending(path: "references/legacy.md"))
    #expect(skill.state(folder) == .foreign)
    try FileManager.default.removeItem(at: file)
    try Data(skill.header.utf8).write(to: file)
    try skill.apply(folder, expected: .older, remove: true)
    #expect(skill.state(folder) == .missing)
    model.choose(.off, for: .client("terminal"))
    #expect(model.skillApps.isEmpty)
  }
}
