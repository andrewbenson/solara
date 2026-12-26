import AppKit
import SwiftUI

struct PasswordStepView: View {
  let model: OnboardingModel
  @State private var icons: [PasswordManager: NSImage] = [:]

  var body: some View {
    let manager = model.passwordManager
    OnboardingStepLayout(model: model, text: model.pageText(.passwords)) {
      LazyVGrid(columns: Array(repeating: GridItem(.fixed(OnboardingMetrics.tile), spacing: 8), count: 4), spacing: 8) {
        ForEach(PasswordManager.ordered(found: Set(icons.keys)), id: \.self) { app in
          SourceTile(title: app.rawValue, icon: app == .solara ? model.appIcon : icons[app],
            symbol: "key.fill", selected: manager == app) {
            if manager != app { model.chooseManager(app) }
          }
        }
      }
    } actions: {
      OnboardingStepActions(model: model, disabled: manager == nil) {
        Task { await model.continuePasswords() }
      }
    } preview: {
      if let manager, let services = model.services.passwordServices, let profile = model.services.passwordProfile {
        if manager == .solara {
          VStack(spacing: 18) {
            OnboardingAppIconImage(model: model, size: 80)
            Text("Continue to turn on password saving and filling for this profile.")
              .multilineTextAlignment(.center).frame(maxWidth: 260)
          }
        } else {
          ScrollView {
            PasswordManagerGuide(setup: .init(manager, profile: profile, services: services, keep: model.keepPasswordAutofill),
              icon: icons[manager], keepChanged: { model.chooseManager(manager, keep: $0) })
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(26)
          }
          .id(manager.rawValue + ":" + profile)
        }
      } else {
        VStack(spacing: 16) {
          Image(systemName: "key.fill").font(.system(size: 42))
          Text(model.services.passwordProfile == nil ? "Set up passwords in a regular window." : "Your saved passwords stay where they are.")
        }
      }
    }
    .onAppear {
      if let services = model.services.passwordServices { icons = PasswordManager.icons(services) }
    }
  }
}
