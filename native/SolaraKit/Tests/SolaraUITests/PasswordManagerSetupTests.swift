import SolaraModel
import Testing
@testable import SolaraUI

@MainActor
struct PasswordManagerSetupTests {
  @Test func detectedAppsLeadInStableOrder() {
    #expect(PasswordManager.ordered(found: []) == [.onePassword, .bitwarden, .keepass, .proton, .solara])
    #expect(PasswordManager.ordered(found: [.proton, .bitwarden, .solara]) == [.bitwarden, .proton, .onePassword, .keepass, .solara])
    #expect(PasswordManager.solara.extensionID == nil)
    let ids = PasswordManager.allCases.compactMap(\.extensionID)
    #expect(Set(ids).count == 4)
    for id in ids { #expect(ExtensionWebStore.extensionId(ExtensionWebStore.detailURL(id)) == id) }
  }

  @Test func skipBackAndRelaunchKeepOnlyDraft() throws {
    let (model, services, store) = OnboardingFixture.make()
    let passwords = try #require(services.passwordServices as? FakePasswordsServices)
    model.maybeStart()
    model.go(.source)
    model.chooseSource(.arc)
    model.next()
    model.chooseManager(.proton, keep: true)
    model.skip()
    #expect(model.step == .layout)
    #expect(store.patches.isEmpty)
    #expect(passwords.autofillWrites.isEmpty && passwords.extensions.calls.isEmpty)
    model.back()
    #expect(model.step == .passwords && model.passwordManager == .proton)
    model.back()
    #expect(model.step == .source && model.source == .arc)
    model.next()
    let (resumed, nextServices, _) = OnboardingFixture.make()
    nextServices.document = services.document
    resumed.maybeStart()
    #expect(resumed.step == .passwords && resumed.passwordManager == .proton)
    #expect(resumed.keepPasswordAutofill)
    #expect(resumed.preset == .arc)
  }

  @Test func oldDocumentsDoNotMoveOrWritePreferences() throws {
    let (model, services, _) = OnboardingFixture.make()
    services.document = #"{"version":1,"startedAt":1,"step":"layout","sub":1,"source":"arc"}"#
    model.maybeStart()
    #expect(model.step == .layout && model.sub == 1)
    model.back()
    model.back()
    #expect(model.step == .passwords && model.passwordManager == nil)
    #expect(!model.keepPasswordAutofill)
    let passwords = try #require(services.passwordServices as? FakePasswordsServices)
    #expect(passwords.autofillWrites.isEmpty)
  }

  @Test func solaraRequiresContinueInARegularProfile() async throws {
    let (model, services, _) = OnboardingFixture.make()
    let passwords = try #require(services.passwordServices as? FakePasswordsServices)
    services.passwordProfile = "work"
    model.start(step: .passwords)
    model.chooseManager(.solara)
    model.skip()
    #expect(passwords.autofillWrites.isEmpty)
    model.back()
    await model.continuePasswords()
    #expect(model.step == .layout)
    #expect(passwords.autofillWrites == ["work=true"])
    model.back()
    services.passwordProfile = nil
    await model.continuePasswords()
    #expect(passwords.autofillWrites == ["work=true"])
  }

  @Test func installThenPinOnlyInRequestedProfile() async throws {
    let services = FakePasswordsServices()
    let extensions = services.extensions
    let id = try #require(PasswordManager.onePassword.extensionID)
    let item = InstalledExtension(id: id, name: "1Password", version: "1")
    extensions.lists = ["default": [], "work": [item]]
    let setup = PasswordManagerSetup(.onePassword, profile: "default", services: services)
    #expect(setup.status == .checking)
    await setup.refresh()
    #expect(setup.status == .absent)
    setup.openStore()
    #expect(extensions.calls.last == "store https://chromewebstore.google.com/detail/\(id) default")
    await setup.refresh()
    #expect(services.autofillWrites.isEmpty && setup.pending)
    #expect(!extensions.calls.contains { $0.hasPrefix("configure") })
    extensions.onConfigure = { [weak extensions] profile, installedID, options in
      #expect(services.autofillWrites.isEmpty)
      #expect(profile == "default" && installedID == id && options.pinned == true)
      extensions?.lists[profile]?[0].pinned = true
    }
    extensions.lists["default"] = [item]
    await setup.refresh()
    extensions.onConfigure = nil
    #expect(Array(extensions.calls.suffix(3)) == ["list default", "configure \(id) default pinned=true incognito=- siteAccess=-", "list default"])
    #expect(setup.status == .pinned && setup.applied && !setup.pending)
    #expect(services.autofillWrites == ["default=false"])
    #expect(services.autofill["work"] == false)
    #expect(services.deletes.isEmpty && services.savedPasswords.isEmpty && services.passwordCalls.isEmpty)
    await setup.refresh()
    #expect(services.autofillWrites.count == 1)
  }

  @Test func disappearingDuringPinDoesNotChangeSaving() async throws {
    let services = FakePasswordsServices()
    let extensions = services.extensions
    let id = try #require(PasswordManager.bitwarden.extensionID)
    extensions.lists["work"] = [.init(id: id, name: "Bitwarden", version: "1")]
    extensions.onConfigure = { [weak extensions] profile, _, _ in extensions?.lists[profile] = [] }
    let setup = PasswordManagerSetup(.bitwarden, profile: "work", services: services, keep: true)
    await setup.refresh(use: true)
    #expect(setup.status == .failed)
    #expect(services.autofillWrites.isEmpty)
  }

  @Test func matchingRegistryChangeCompletesSetup() async throws {
    let services = FakePasswordsServices()
    let extensions = services.extensions
    let id = try #require(PasswordManager.proton.extensionID)
    let setup = PasswordManagerSetup(.proton, profile: "work", services: services, keep: true)
    await setup.refresh()
    setup.openStore()
    var reads = 0
    extensions.onList = {
      reads += 1
      if reads == 1 {
        extensions.changes?.yield(.init(profile: "default", id: id, event: .registry))
        extensions.changes?.yield(.init(profile: "work", id: "another", event: .registry))
        extensions.changes?.yield(.init(profile: "work", id: id, event: .registry))
        extensions.changes?.finish()
      } else {
        extensions.lists["work"] = [.init(id: id, name: "Proton Pass", version: "1", pinned: true)]
      }
    }
    await setup.watch()
    extensions.onList = nil
    #expect(reads == 2)
    #expect(services.autofillWrites == ["work=true"])
    #expect(!extensions.calls.contains { $0.hasPrefix("configure") })
  }

  @Test func existingDisabledUntrustedAndFailedInstall() async throws {
    let services = FakePasswordsServices()
    let extensions = services.extensions
    let id = try #require(PasswordManager.keepass.extensionID)
    let setup = PasswordManagerSetup(.keepass, profile: "work", services: services)
    var item = InstalledExtension(id: id, name: "KeePassXC", version: "1", enabled: false)
    extensions.lists["work"] = [item]
    await setup.refresh(use: true)
    #expect(setup.status == .disabled)
    item.enabled = true
    item.fromWebStore = false
    extensions.lists["work"] = [item]
    await setup.refresh(use: true)
    #expect(setup.status == .otherSource)
    item.fromWebStore = true
    extensions.lists["work"] = [item]
    await setup.refresh()
    #expect(setup.status == .installed && !setup.applied)
    extensions.configureError = ExtensionServiceError("failed")
    await setup.refresh(use: true)
    #expect(setup.status == .failed)
    extensions.ownershipGeneration = 2
    await setup.refresh(use: true)
    #expect(setup.status == .unavailable)
    #expect(services.autofillWrites.isEmpty)
  }

  @Test func connectionGuidanceNeverClaimsTrust() {
    for app in PasswordManager.allCases where app != .solara {
      #expect(app.connectionStep(installed: false, inApplications: true).contains("Install"))
      let step = app.connectionStep(installed: true, inApplications: true)
      #expect(!step.isEmpty && !step.contains("Connected"))
      if app == .onePassword {
        #expect(step.contains("Add Browser"))
        #expect(app.connectionStep(installed: true, inApplications: false).contains("reopen"))
      } else {
        #expect(step == app.connectionStep(installed: true, inApplications: false))
      }
    }
  }
}
