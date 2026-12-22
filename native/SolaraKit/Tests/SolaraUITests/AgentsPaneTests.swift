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
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  var grants: AgentGrants { AgentGrants(root: root) }
  var agentPolicy: AgentPolicy? { try? grants.load() }
  var writes = 0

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
  @Test func terminalAndExecRequireSeparateChoices() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service)
    #expect(!model.policy.enabled)
    model.terminal(true)
    model.exec(true)
    #expect(service.writes == 0)
    model.enable(true)
    #expect(model.policy.clients.isEmpty)
    model.terminal(true)
    #expect(model.policy.clients["terminal"]?.cap == .read)
    #expect(!model.policy.ownerExecEnabled)
    model.exec(true)
    #expect(service.grants.read().ownerExecEnabled)
    model.terminal(false)
    #expect(model.policy.clients.isEmpty)
    #expect(!model.policy.ownerExecEnabled)
  }

  @Test func developerWaitsForConsentAndScopeCanBeEmpty() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service)
    let profile = service.agentProfiles[0]
    try service.updateAgentGrants {
      $0.enabled = true
      $0.clients["Editor"] = AgentClient()
    }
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
    #expect(!model.policy.ownerExecEnabled)
  }

  @Test func unreadableRequiresExplicitReset() throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let model = AgentsPaneModel(service)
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

  @Test(.enabled(if: Snapshot.directory != nil))
  func rendersAgents() async throws {
    let service = try AgentFixture()
    defer { service.clean() }
    let (context, _) = await SettingsFixture.loaded()
    context.panes[.agents] = AgentsPaneModel(service)
    try await Self.render(context, .advanced, "advanced")
    try await Self.render(context, .tabs, "tabs")
    try await Self.render(context, .agents, "agents-off")
    try service.updateAgentGrants {
      $0.enabled = true
      $0.setLevel(.act, for: service.agentProfiles[0])
      $0.clients["Editor"] = AgentClient(cap: .read, scope: .only(["default"]))
      $0.clients["terminal"] = AgentClient(cap: .act)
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
    context.panes[.agents] = AgentsPaneModel(service)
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
