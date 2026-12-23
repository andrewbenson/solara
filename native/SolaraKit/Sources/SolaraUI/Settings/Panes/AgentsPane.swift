import Observation
import SolaraModel
import SwiftUI

@MainActor
public protocol AgentSettings: AnyObject {
  var agentRoot: URL? { get }
  var agentPolicy: AgentPolicy? { get }
  var agentProfiles: [Profile] { get }
  func updateAgentGrants(_ change: (inout AgentPolicy) -> Void) throws
  func rotateAgentCredential(_ client: String) throws
  func resetAgentGrants() throws
}

@MainActor
@Observable
public final class AgentsPaneModel: SettingsPaneProvider {
  enum Target {
    case profile(Profile)
    case client(String)

    var name: String {
      switch self {
      case .profile(let profile): profile.name
      case .client("terminal"): "Terminal"
      case .client("raycast"): "Raycast"
      case .client(let id): id
      }
    }

    func level(in policy: AgentPolicy) -> AgentAccess {
      switch self {
      case .profile(let profile): policy.level(for: profile)
      case .client(let id): policy.clients[id]?.cap ?? .off
      }
    }
  }

  let service: AgentSettings
  var pending: Target?
  var saveFailed = false
  var review: AgentReview?
  var appNote: String?
  var skillReview: SkillReview?
  var skillNote: String?
  var skill = AgentSkill.bundled

  var skillApps: [AgentApp] {
    let current = policy
    guard current.enabled, let terminal = current.clients["terminal"], terminal.cap != .off, let skill else { return [] }
    return AgentApp.allCases.filter { skill.folder($0, home: home) != nil && $0.detected(home) }
  }

  func applySkill(_ review: SkillReview) {
    skillReview = nil
    guard skillApps.contains(review.app), let skill, skill.folder(review.app, home: home) == review.folder else {
      skillNote = "Access or the app changed. Check Terminal access and try again."
      return
    }
    do {
      try skill.apply(review.folder, expected: review.state, remove: review.remove)
      skillNote = "Restart \(review.app.rawValue) to pick up the change."
    } catch {
      skillNote = "Couldn’t safely change the skill. Check \(review.folder.path)."
    }
  }
  let home: URL
  let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/solara-mcp").path

  public init(_ service: AgentSettings, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
    self.service = service
    self.home = home
  }

  public func isLoaded(_ place: SettingsPlace) -> Bool { true }
  public func prepare(_ place: SettingsPlace) async {}
  public func view(_ place: SettingsPlace) -> AnyView { AnyView(AgentsPane(model: self)) }

  var unavailable: Bool { service.agentPolicy == nil }
  var policy: AgentPolicy { service.agentPolicy ?? AgentPolicy() }

  private func update(master: Bool = false, _ change: (inout AgentPolicy) -> Void) {
    guard let saved = service.agentPolicy, master || saved.enabled else { return }
    do {
      try service.updateAgentGrants { current in
        if master || current.enabled { change(&current) }
      }
      saveFailed = false
    } catch {
      saveFailed = true
    }
  }

  func rotate(_ id: String) {
    guard policy.enabled, policy.clients[id] != nil else { return }
    do {
      try service.rotateAgentCredential(id)
      saveFailed = false
    } catch {
      saveFailed = true
    }
  }

  func reset() {
    do {
      try service.resetAgentGrants()
      saveFailed = false
    } catch {
      saveFailed = true
    }
  }

  func enable(_ on: Bool) { update(master: true) { $0.enabled = on } }

  func terminal(_ on: Bool) {
    update {
      $0.clients["terminal"] = on ? AgentClient() : nil
      $0.ownerExecEnabled = false
    }
  }

  var raycastInstalled: Bool {
    [home.path, ""].contains { FileManager.default.fileExists(atPath: $0 + "/Applications/Raycast.app") }
  }

  func addRaycast() {
    guard raycastInstalled else { return }
    update {
      if $0.clients["raycast"] == nil { $0.clients["raycast"] = AgentClient() }
    }
  }

  func exec(_ on: Bool) {
    update {
      if $0.clients["terminal"] != nil { $0.ownerExecEnabled = on }
    }
  }

  func remove(_ id: String) {
    let registration = policy.clients[id]?.registration
    update(master: true) { $0.clients[id] = nil }
    guard !saveFailed, let registration else { return }
    guard let app = AgentApp(rawValue: id), let editor = editor(app) else {
      appNote = "Access removed. Delete the snippet from your app."
      return
    }
    do {
      try editor.remove(registration)
      appNote = "Restart \(id) to finish removing Solara."
    } catch {
      appNote = "Access removed. Check \(id)’s configuration and remove the Solara entry there."
    }
  }

  private func editor(_ app: AgentApp) -> AgentEditor? {
    guard let root = service.agentRoot else { return nil }
    return AgentEditor(file: home.appending(path: app.relativePath), app: app, helper: helper, root: root.path)
  }

  func prepareApp(_ app: AgentApp?) {
    guard let editor = editor(app ?? .desktop) else { return }
    let id = UUID()
    var name = app?.rawValue ?? "Other app"
    var index = 1
    while app == nil && policy.clients[name] != nil { index += 1; name = "Other app \(index)" }
    appNote = nil
    do {
      let edit = try app.map { _ in try editor.preview(id) }
      review = AgentReview(id: id, name: name, snippet: editor.snippet(id), edit: edit)
    } catch {
      review = AgentReview(id: id, name: name, snippet: editor.snippet(id), edit: nil)
    }
  }

  func add(_ item: AgentReview) {
    review = nil
    guard policy.enabled, policy.clients[item.name] == nil else { return }
    do {
      try service.updateAgentGrants {
        if $0.enabled && $0.clients[item.name] == nil { $0.clients[item.name] = AgentClient(registration: item.id) }
      }
      guard policy.clients[item.name]?.registration == item.id else { throw CocoaError(.fileWriteUnknown) }
    } catch {
      appNote = "Couldn’t add \(item.name). Try again."
      return
    }
    guard let edit = item.edit else {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(item.snippet, forType: .string)
      appNote = "Snippet copied. Paste it into your app’s MCP settings and restart the app."
      return
    }
    do {
      try edit.apply()
      appNote = "Restart \(item.name) to use Solara."
    } catch {
      update { $0.clients[item.name] = nil }
      review = AgentReview(id: item.id, name: item.name, snippet: item.snippet, edit: nil)
    }
  }

  func restrict(_ id: String, to ids: Set<String>?) {
    update { $0.clients[id]?.scope = ids.map(AgentClient.Scope.only) ?? .all }
  }

  func choose(_ level: AgentAccess, for target: Target) {
    guard policy.enabled, level != target.level(in: policy) else { return }
    if level == .developer {
      pending = target
    } else {
      apply(level, to: target)
    }
  }

  func confirm(_ target: Target) {
    self.pending = nil
    apply(.developer, to: target)
  }

  private func apply(_ level: AgentAccess, to target: Target) {
    update {
      switch target {
      case .profile(let profile): $0.setLevel(level, for: profile)
      case .client(let id): $0.clients[id]?.cap = level
      }
    }
  }
}

private struct AgentsPane: View {
  @Environment(\.settingsContext) private var context
  let model: AgentsPaneModel
  private let levels: [AgentAccess] = [.off, .read, .act, .developer]

  var body: some View {
    let saved = model.service.agentPolicy
    let policy = saved ?? AgentPolicy()
    let profiles = model.service.agentProfiles
    SettingsForm {
      SettingsSection {
        SettingRow("agents.enabled") {
          accessSwitch("agents.enabled", id: "agent-master", on: policy.enabled, set: model.enable)
            .disabled(saved == nil)
        }
        if saved == nil {
          SettingRow(title: "Access is off", description: .text("Solara couldn’t read your access settings. Reset removes all permissions on this Mac.")) {
            Button("Reset", role: .destructive) { model.reset() }
              .accessibilityLabel("Reset agent access")
          }
        }
        if model.saveFailed {
          Text("Solara couldn’t save your access settings.").foregroundStyle(.red)
        }
      }

      SettingsSection("Profile access", description: "Off blocks access.\nRead lets agents see tabs, page content, console previews and network summaries.\nAct also lets them change tabs and interact with pages.\nDeveloper also lets them read network headers and bodies, emulate viewports and run JavaScript on pages.", anchor: "agents.profiles") {
        ForEach(profiles, id: \.id) { profile in
          SettingRow(title: profile.name) {
            picker(.profile(profile), policy)
              .accessibilityIdentifier("agent-profile-\(profile.id)")
          }
        }
      }
      .disabled(!policy.enabled)

      SettingsSection("Apps", description: "New apps start at Read. Restart the app after changing its access level or a profile’s level.") {
        ForEach(AgentApp.allCases.filter { policy.clients[$0.rawValue] == nil && $0.detected(model.home) }, id: \.self) { app in
          SettingRow(title: app.rawValue) {
            Button("Add…") { model.prepareApp(app) }
              .accessibilityLabel("Add \(app.rawValue)")
              .disabled(!policy.enabled)
          }
        }
        if policy.clients["raycast"] != nil || model.raycastInstalled {
          SettingRow(title: "Raycast", description: .text("Uses the installed Solara command with separate access.")) {
            if policy.clients["raycast"] != nil {
              HStack {
                picker(.client("raycast"), policy).disabled(!policy.enabled)
                Button("Remove", role: .destructive) { model.remove("raycast") }
                  .accessibilityLabel("Remove Raycast")
              }
            } else {
              Button("Add") { model.addRaycast() }
                .accessibilityLabel("Add Raycast")
                .disabled(!policy.enabled)
            }
          }
        }
        SettingRow(title: "Other app", description: .text("Use a separate snippet for each app.")) {
          Button("Copy Snippet…") { model.prepareApp(nil) }.disabled(!policy.enabled)
        }
        if let note = model.appNote { Text(note).foregroundStyle(.secondary).textSelection(.enabled) }
      }

      ForEach(policy.clients.keys.filter { $0 != "terminal" && $0 != "raycast" }.sorted(), id: \.self) { id in
        if let client = policy.clients[id] {
          app(id, client, policy, profiles)
        }
      }

      SettingsSection("Terminal") {
        Group {
          let connected = policy.clients["terminal"] != nil
          SettingRow("agents.terminal") {
            accessSwitch("agents.terminal", id: "agent-terminal", on: connected, set: model.terminal)
          }
          if connected {
            SettingRow(title: "Access limit", description: .text(effective("terminal", policy, profiles))) {
              picker(.client("terminal"), policy)
            }
          }
        }
        .disabled(!policy.enabled)
        if let skill = model.skill {
          ForEach(model.skillApps, id: \.self) { app in
            if let folder = skill.folder(app, home: model.home) {
              skillRow(app, folder, skill.state(folder))
            }
          }
          if let note = model.skillNote { Text(note).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        if let advanced = context?.panes[.advanced] as? AdvancedPaneModel {
          let services = advanced.services
          let store = advanced.store
          let install = services.cliInstall
          SettingsAnchor("agents.cliInstall") {
            LabeledContent {
              Button(install.installing ? "Installing…" : install.installedVersion != nil ? "Reinstall" : "Install") { services.installCli() }
                .disabled(install.installing)
            } label: {
              Text(context?.index.entry("agents.cliInstall")?.title ?? "")
              Text(AdvancedPaneModel.describeInstall(install))
                .foregroundStyle(install.error != nil && !install.installing ? Color.red : Color.secondary)
                .textSelection(.enabled)
            }
          }
          let on = store.bool("cliControl")
          SettingRow("agents.exec", description: .text("Legacy DevTools access for Python and the old MCP server bypasses agent limits. " + AdvancedPaneModel.serverNote(on: on, server: services.cliServer))) {
            Toggle("", isOn: store.toggle("cliControl"))
              .labelsHidden()
              .toggleStyle(.settingsSwitch)
          }
        }
      }
    }
    .alert("Allow Developer access for \(model.pending?.name ?? "")?", isPresented: Binding(
      get: { model.pending != nil }, set: { if !$0 { model.pending = nil } }
    ), presenting: model.pending) { target in
      Button("Cancel", role: .cancel) {}
      Button("Allow Developer Access", role: .destructive) { model.confirm(target) }
    } message: { _ in
      Text("This agent can read and change anything on the page, including passwords. Only allow this for an app you trust.")
    }
    .sheet(item: Binding(get: { model.review }, set: { model.review = $0 })) { item in
      VStack(alignment: .leading, spacing: 14) {
        Text(item.edit == nil ? "Connect \(item.name)" : "Add Solara to \(item.name)?").font(.headline)
        if let edit = item.edit {
          Text(edit.file.path).textSelection(.enabled)
          if edit.replacing { Text("Replace the existing solara mcp command with this entry.") }
          if edit.backup != nil { Text("Solara will back up the file before saving.") }
        }
        if item.edit == nil, let app = AgentApp(rawValue: item.name) {
          Text("Solara couldn’t safely edit this file. Check for an existing Solara entry before merging the snippet by hand.")
          Text(model.home.appending(path: app.relativePath).path).textSelection(.enabled)
        }
        Text(item.snippet).font(.system(.body, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        Text("Restart the app to use Solara. Access starts at Read.").foregroundStyle(.secondary)
        HStack {
          Spacer()
          Button("Cancel") { model.review = nil }.keyboardShortcut(.cancelAction)
          Button(item.edit == nil ? "Copy Snippet" : item.edit?.replacing == true ? "Replace" : "Add") { model.add(item) }
            .keyboardShortcut(.defaultAction)
        }
      }.padding(24).frame(width: 480)
    }
    .sheet(item: Binding(get: { model.skillReview }, set: { model.skillReview = $0 })) { review in
      VStack(alignment: .leading, spacing: 14) {
        Text("\(review.action) the Solara skill for \(review.app.rawValue)?").font(.headline)
        Text(review.folder.path).textSelection(.enabled)
        if review.remove {
          Text("Remove this entire skill folder and its contents. Terminal permissions stay the same.")
        } else if let skill = model.skill {
          if review.state == .older { Text("This replaces the entire skill folder, including local edits.") }
          ScrollView {
            VStack(alignment: .leading, spacing: 10) {
              ForEach(skill.files.keys.sorted(), id: \.self) { name in
                Text(name).bold()
                Text(verbatim: skill.files[name] ?? "").font(.system(.body, design: .monospaced)).textSelection(.enabled)
              }
            }
          }.frame(height: 330)
        }
        HStack {
          Spacer()
          Button("Cancel") { model.skillReview = nil }.keyboardShortcut(.cancelAction)
          Button(review.action, role: review.remove ? .destructive : nil) { model.applySkill(review) }
        }
      }.padding(24).frame(width: 550)
    }
    .onDisappear { model.pending = nil; model.review = nil; model.skillReview = nil }
  }

  private func skillRow(_ app: AgentApp, _ folder: URL, _ state: AgentSkill.State) -> some View {
    let description = switch state {
    case .missing: "Not installed"
    case .installed: "Installed"
    case .older: "Older or modified copy"
    case .foreign: "Another folder is in the way. Solara will leave it alone."
    }
    func review(_ remove: Bool) {
      model.skillReview = SkillReview(app: app, folder: folder, state: state, remove: remove)
    }
    return SettingRow(title: "Solara skill for \(app.rawValue)", description: .text(description)) {
      HStack {
        if state == .missing || state == .older {
          Button(state == .missing ? "Install…" : "Update…") { review(false) }
        }
        if state == .installed || state == .older {
          Button("Remove…", role: .destructive) { review(true) }
        }
        if state == .foreign { Text(folder.path).textSelection(.enabled) }
      }
    }
  }

  private func accessSwitch(_ anchor: String, id: String, on: Bool, set: @escaping (Bool) -> Void) -> some View {
    let title = context?.index[anchor].title ?? ""
    return Toggle(title, isOn: Binding(get: { on }, set: { set($0) }))
      .labelsHidden()
      .toggleStyle(.settingsSwitch)
      .accessibilityLabel(title)
      .accessibilityIdentifier(id)
      .liveSettingsControl(anchor)
  }

  private func picker(_ target: AgentsPaneModel.Target, _ policy: AgentPolicy) -> some View {
    HStack {
      if case .client(let id) = target {
        Button("Rotate Key") { model.rotate(id) }
          .accessibilityLabel("Rotate key for \(target.name)")
          .help("End pending calls and replace the local access key.")
      }
      SettingsPopUp(levels.map { SettingsPopUpItem($0, $0.rawValue.capitalized) }, selection: Binding(
        get: { target.level(in: policy) }, set: { model.choose($0, for: target) }
      ))
      .accessibilityLabel("Access for \(target.name)")
    }
  }

  private func effective(_ id: String, _ policy: AgentPolicy, _ profiles: [Profile]) -> String {
    profiles.map { profile in
      let level = policy.level(client: id, profile: profile, incognito: false)
      return "\(profile.name): \(level.rawValue.capitalized)"
    }.joined(separator: " · ")
  }

  private func app(_ id: String, _ client: AgentClient, _ policy: AgentPolicy, _ profiles: [Profile]) -> some View {
    let selected: Set<String>? = if case .only(let ids) = client.scope { ids } else { nil }
    return SettingsSection(id, description: "The lower of the app and profile limits applies.") {
      Button("Remove", role: .destructive) { model.remove(id) }
        .accessibilityLabel("Remove \(id)")
    } content: {
      SettingRow(title: "Access limit", description: .text(effective(id, policy, profiles))) {
        picker(.client(id), policy).disabled(!policy.enabled)
      }
      SettingRow(title: "Only selected profiles") {
        Toggle("", isOn: Binding(get: { selected != nil }, set: { model.restrict(id, to: $0 ? [] : nil) }))
          .labelsHidden()
          .toggleStyle(.settingsSwitch)
          .disabled(!policy.enabled)
          .accessibilityLabel("Limit \(id) to selected profiles")
      }
      if let selected {
        ForEach(profiles, id: \.id) { profile in
          Toggle(profile.name, isOn: Binding(get: { selected.contains(profile.id) }, set: { on in
            model.restrict(id, to: on ? selected.union([profile.id]) : selected.subtracting([profile.id]))
          }))
          .toggleStyle(.checkbox)
          .disabled(!policy.enabled)
          .accessibilityLabel("Allow \(id) to use \(profile.name)")
        }
      }
    }
  }
}
