import AppKit
import Observation
import SwiftUI

enum PasswordManager: String, CaseIterable, Hashable {
  case onePassword = "1Password"
  case bitwarden = "Bitwarden"
  case keepass = "KeePassXC"
  case proton = "Proton Pass"
  case solara = "Solara"

  var extensionID: String? {
    switch self {
    case .onePassword: "aeblfdkhhhdcdjpifhhbdiojplfjncoa"
    case .bitwarden: "nngceckbapebfimnlniiiahkandclblb"
    case .keepass: "oboonakemofpalcgghocfoadofidjkkk"
    case .proton: "ghmbeldphafepmbegfdlkpapadhbakde"
    case .solara: nil
    }
  }

  static func ordered(found: Set<Self>) -> [Self] {
    let apps = allCases.filter { $0 != .solara }
    return apps.filter(found.contains) + apps.filter { !found.contains($0) } + [.solara]
  }

  @MainActor
  static func icons(_ services: PasswordsServices) -> [Self: NSImage] {
    var icons: [Self: NSImage] = [:]
    for app in allCases where app != .solara { icons[app] = services.managerIcon(app.rawValue) }
    return icons
  }

  @MainActor
  func connectionStep(installed: Bool, inApplications: Bool?) -> String {
    if self == .onePassword && inApplications == false {
      return PasswordsText.managerAppsNote(appName: "Solara", inApplicationsFolder: false)
    }
    guard self != .solara else { return "" }
    guard installed else { return "Install the \(rawValue) Mac app to connect it." }
    switch self {
    case .onePassword: return PasswordsText.managerAppsNote(appName: "Solara", inApplicationsFolder: inApplications)
    case .bitwarden: return "Sign in to Bitwarden and enable browser integration in the Mac app. Check the connection in the extension."
    case .keepass: return "Enable browser integration in KeePassXC, unlock your database, then connect from the extension."
    case .proton: return "Sign in to Proton Pass on this Mac and check the connection in the extension."
    case .solara: return ""
    }
  }
}

@MainActor
@Observable
final class PasswordManagerSetup {
  enum Status: String {
    case checking = "Checking extension…"
    case absent = "Not installed"
    case disabled = "Installed but disabled"
    case otherSource = "Installed outside the Chrome Web Store"
    case installed = "Installed"
    case pinned = "Installed and pinned"
    case unavailable = "Couldn’t check the extension"
    case failed = "Couldn’t finish setup"
  }

  let manager: PasswordManager
  let profile: String
  let services: PasswordsServices
  private let extensions: ExtensionsServices
  private let generation: Int?
  private(set) var status = Status.checking
  private(set) var pending = false
  private(set) var applied = false
  private(set) var busy = false
  var keep: Bool

  init(_ manager: PasswordManager, profile: String, services: PasswordsServices, keep: Bool = false) {
    self.manager = manager
    self.profile = profile
    self.services = services
    self.keep = keep
    extensions = services.managerExtensions
    generation = extensions.ownershipGeneration
  }

  private var current: Bool {
    !Task.isCancelled && generation != nil && generation == extensions.ownershipGeneration
  }

  func openStore() {
    guard current, status == .absent, let id = manager.extensionID else { return }
    pending = true
    extensions.openWebStoreDetail(ExtensionWebStore.detailURL(id), profile: profile)
  }

  func watch(use: Bool = false) async {
    let changes = extensions.extensionChanges()
    await refresh(use: use)
    for await change in changes {
      guard current else { return }
      if change.profile == profile && change.id == manager.extensionID {
        await refresh()
      }
    }
  }

  func refresh(use: Bool = false) async {
    guard !busy, let id = manager.extensionID else { return }
    guard current else { status = .unavailable; return }
    busy = true
    defer { busy = false }
    var applying = false
    do {
      let list = try await extensions.listExtensions(profile: profile)
      guard current else { return }
      guard let item = list.first(where: { $0.id == id }) else {
        applied = false
        status = .absent
        return
      }
      guard item.fromWebStore && item.enabled else {
        applied = false
        pending = false
        status = item.fromWebStore ? .disabled : .otherSource
        return
      }
      status = item.pinned ? .pinned : .installed
      guard pending || use else { return }
      pending = false
      applying = true
      if !item.pinned {
        try await extensions.configureExtension(id, profile: profile, options: .init(pinned: true))
        guard current else { return }
        let updated = try await extensions.listExtensions(profile: profile)
        guard current else { return }
        guard updated.contains(where: { $0.id == id && $0.fromWebStore && $0.enabled && $0.pinned }) else {
          status = .failed
          return
        }
        status = .pinned
      }
      await services.setPasswordAutofill(keep, profile: profile)
      guard current else { return }
      applied = await services.passwordAutofill(profile: profile) == keep
      if !applied { status = .failed }
    } catch {
      status = applying ? .failed : .unavailable
    }
  }
}

struct PasswordManagerGuide: View {
  @State var setup: PasswordManagerSetup
  let icon: NSImage?
  var keepChanged: (Bool) -> Void = { _ in }
  @State private var request = 0
  @State private var use = false

  var body: some View {
    let manager = setup.manager
    let inApplications = setup.services.inApplicationsFolder
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        if let icon { Image(nsImage: icon).resizable().frame(width: 32, height: 32) }
        Text(manager.rawValue).font(.title2.bold())
      }
      Text(setup.status.rawValue).font(.headline)
      switch setup.status {
      case .absent:
        Text("Approve the extension in the new window, then return here. Solara will pin it to the toolbar.")
        HStack {
          Button("Open Chrome Web Store") { setup.openStore() }
          if setup.pending { Button("Check Again") { check() } }
        }
      case .disabled:
        Text("Turn it on in Settings › Extensions, then check again.")
        Button("Check Again") { check() }
      case .otherSource:
        Text("Review this extension in Settings › Extensions before installing the store version.")
      case .unavailable, .failed:
        Button("Try Again") { check(use: setup.status == .failed) }
      case .installed, .pinned:
        if !setup.applied || setup.status == .installed {
          Text("Use this extension to pin it and apply your choice below.")
          Button("Use \(manager.rawValue)") { check(use: true) }
        }
      case .checking:
        EmptyView()
      }
      Toggle("Keep saving and filling with Solara", isOn: Binding(
        get: { setup.keep },
        set: { value in
          setup.keep = value
          keepChanged(value)
          if setup.applied { check(use: true) }
        }
      )).toggleStyle(.switch)
      Text(setup.applied ? "Your saved passwords stay where they are." : "Leave this off to stop Solara from saving and filling after setup. Your saved passwords stay where they are.")
        .foregroundStyle(.secondary)
      Divider()
      Text("App connection").font(.headline)
      Text(manager.connectionStep(installed: icon != nil, inApplications: inApplications))
      if manager == .onePassword && inApplications == true && icon != nil {
        Button("Open 1Password") { setup.services.openOnePassword() }
      }
    }
    .disabled(setup.busy)
    .fixedSize(horizontal: false, vertical: true)
    .task(id: request) {
      let requested = use
      use = false
      await setup.watch(use: requested)
    }
  }

  private func check(use: Bool = false) {
    self.use = use
    request += 1
  }
}

struct PasswordManagerSheet: View {
  @Environment(\.dismiss) private var dismiss
  let services: PasswordsServices
  let profile: String
  @State private var selected: PasswordManager?
  @State private var icons: [PasswordManager: NSImage] = [:]

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("Set up your password manager").font(.title2.bold())
      Picker("Password manager", selection: $selected) {
        Text("Choose…").tag(nil as PasswordManager?)
        ForEach(PasswordManager.ordered(found: Set(icons.keys)).filter { $0 != .solara }, id: \.self) { app in
          Text(app.rawValue).tag(Optional(app))
        }
      }
      if let selected {
        PasswordManagerGuide(setup: .init(selected, profile: profile, services: services), icon: icons[selected])
          .id(selected)
      }
      HStack {
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }
    .padding(24)
    .frame(width: 460)
    .onAppear { icons = PasswordManager.icons(services) }
  }
}
