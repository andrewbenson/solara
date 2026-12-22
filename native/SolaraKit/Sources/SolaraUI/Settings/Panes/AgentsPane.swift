import Observation
import SolaraModel
import SwiftUI

@MainActor
public protocol AgentSettings: AnyObject {
  var agentPolicy: AgentPolicy? { get }
  var agentProfiles: [Profile] { get }
  func updateAgentGrants(_ change: (inout AgentPolicy) -> Void) throws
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
      case .client(let id): id == "terminal" ? "Terminal" : id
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

  public init(_ service: AgentSettings) { self.service = service }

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

  func exec(_ on: Bool) {
    update {
      if $0.clients["terminal"] != nil { $0.ownerExecEnabled = on }
    }
  }

  func remove(_ id: String) { update { $0.clients[id] = nil } }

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

      SettingsSection("Profile access", description: "Off blocks access.\nRead lets agents see tabs and page content.\nAct also lets them change tabs and interact with pages.\nDeveloper also lets them inspect network requests and run JavaScript on pages.", anchor: "agents.profiles") {
        ForEach(profiles, id: \.id) { profile in
          SettingRow(title: profile.name) {
            picker(.profile(profile), policy)
              .accessibilityIdentifier("agent-profile-\(profile.id)")
          }
        }
      }
      .disabled(!policy.enabled)

      ForEach(policy.clients.keys.filter { $0 != "terminal" }.sorted(), id: \.self) { id in
        if let client = policy.clients[id] {
          app(id, client, policy, profiles)
            .disabled(!policy.enabled)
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
          SettingRow("agents.exec", description: .text("Legacy DevTools access for Python and scripts bypasses agent limits. " + AdvancedPaneModel.serverNote(on: on, server: services.cliServer))) {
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
      Text("Agents could inspect network requests and run JavaScript on pages. This can reveal private information and change page content.")
    }
    .onDisappear { model.pending = nil }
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
    SettingsPopUp(levels.map { SettingsPopUpItem($0, $0.rawValue.capitalized) }, selection: Binding(
      get: { target.level(in: policy) }, set: { model.choose($0, for: target) }
    ))
    .accessibilityLabel("Access for \(target.name)")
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
        picker(.client(id), policy)
      }
      SettingRow(title: "Only selected profiles") {
        Toggle("", isOn: Binding(get: { selected != nil }, set: { model.restrict(id, to: $0 ? [] : nil) }))
          .labelsHidden()
          .toggleStyle(.settingsSwitch)
          .accessibilityLabel("Limit \(id) to selected profiles")
      }
      if let selected {
        ForEach(profiles, id: \.id) { profile in
          Toggle(profile.name, isOn: Binding(get: { selected.contains(profile.id) }, set: { on in
            model.restrict(id, to: on ? selected.union([profile.id]) : selected.subtracting([profile.id]))
          }))
          .toggleStyle(.checkbox)
          .accessibilityLabel("Allow \(id) to use \(profile.name)")
        }
      }
    }
  }
}
