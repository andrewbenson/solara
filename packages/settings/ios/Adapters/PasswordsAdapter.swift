import AppKit
import SolaraCore
import Foundation
import SolaraImportAdapter
import SolaraOmnibox
import SolaraStore
import SolaraUI

struct PasswordsImportError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

extension OnboardingAdapter {
  func makePasswordServices() -> PasswordsServices? { PasswordsAdapter() }
}

@MainActor
final class PasswordsAdapter: PasswordsServices {
  lazy var managerExtensions: ExtensionsServices = ExtensionsAdapter(separateStoreWindow: true)

  private func application(_ name: String) -> URL? {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    for root in ["/Applications", home + "/Applications"] {
      let url = URL(fileURLWithPath: root).appendingPathComponent(name + ".app")
      if Bundle(url: url)?.executableURL != nil { return url }
    }
    return nil
  }

  func managerIcon(_ name: String) -> NSImage? {
    guard let url = application(name) else { return nil }
    return NSWorkspace.shared.icon(forFile: url.path)
  }

  func openOnePassword() {
    guard let url = application("1Password") else { return }
    NSWorkspace.shared.openApplication(at: url, configuration: .init(), completionHandler: nil)
  }

  let inApplicationsFolder: Bool?

  init() {
    let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
    let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
    inApplicationsFolder = path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/")
  }

  func passwordAutofill(profile: String) async -> Bool {
    SolaraCoreServices.boolPreference("credentials_enable_service", profile: profile)
  }

  func setPasswordAutofill(_ on: Bool, profile: String) async {
    SolaraCoreServices.setBoolPreference("credentials_enable_service", value: on, profile: profile)
  }

  func unlockPasswords(profile: String) async -> Bool {
    await EngineCalls.result({ done in SolaraCoreServices.unlockPasswords(profile: profile) { done($0) } }) {
      EngineCalls.failed($0, "unlockPasswords") ? false : $0["unlocked"] as? Bool ?? false
    }
  }

  func listPasswords(profile: String) async -> [SavedPassword] {
    await EngineCalls.result({ done in SolaraCoreServices.listPasswords(profile: profile) { done($0) } }) {
      EngineCalls.failed($0, "listPasswords") ? [] : Self.passwords($0.list("passwords"))
    }
  }

  nonisolated static func passwords(_ list: [[String: Any]]) -> [SavedPassword] {
    list.compactMap { entry in
      guard let origin = entry.string("origin") else { return nil }
      return SavedPassword(origin: origin, username: entry.string("username") ?? "")
    }
  }

  func neverSaveOrigins(profile: String) async -> [String]? {
    await EngineCalls.result({ done in SolaraCoreServices.neverSaveOrigins(profile: profile) { done($0) } }) {
      EngineCalls.failed($0, "neverSaveOrigins") ? [] : $0.strings("origins")
    }
  }

  func password(profile: String, origin: String, username: String) async -> String? {
    await EngineCalls.result({ done in SolaraCoreServices.password(profile: profile, origin: origin, username: username) { done($0) } }) {
      EngineCalls.failed($0, "password") ? nil : $0.string("password")
    }
  }

  func savePassword(profile: String, origin: String, username: String, password: String) async -> Bool {
    await EngineCalls.result({ done in
      SolaraCoreServices.savePassword(profile: profile, origin: origin, username: username, password: password) { done($0) }
    }) { !EngineCalls.failed($0, "savePassword") }
  }

  func updatePassword(profile: String, origin: String, username: String, newUsername: String?, newPassword: String?) async -> Bool {
    await EngineCalls.result({ done in
      SolaraCoreServices.updatePassword(profile: profile, origin: origin, username: username, newUsername: newUsername, newPassword: newPassword) {
        done($0)
      }
    }) { !EngineCalls.failed($0, "updatePassword") }
  }

  func deletePassword(profile: String, origin: String, username: String) async {
    await EngineCalls.result({ done in SolaraCoreServices.deletePassword(profile: profile, origin: origin, username: username) { done($0) } }) {
      _ = EngineCalls.failed($0, "deletePassword")
    }
  }

  func allowSavingPasswords(profile: String, origin: String) async {
    await EngineCalls.result({ done in SolaraCoreServices.allowSaving(profile: profile, origin: origin) { done($0) } }) {
      _ = EngineCalls.failed($0, "allowSaving")
    }
  }

  func exportPasswords(profile: String) async -> PasswordExportResult {
    await EngineCalls.result({ done in SolaraCoreServices.exportPasswords(profile: profile, path: nil) { done($0) } }) {
      if EngineCalls.failed($0, "exportPasswords") { return PasswordExportResult(status: .writeFailed, path: nil) }
      let status = $0.string("status").flatMap(PasswordExportStatus.init(rawValue:)) ?? .writeFailed
      return PasswordExportResult(status: status, path: $0.string("path"))
    }
  }

  var passwordsImportAvailable: Bool { true }

  func choosePasswordsCSV() async -> String? {
    await ImportService.chooseFile("passwordsCSV")
  }

  func importPasswordsCSV(path: String) async throws -> [ImportedCredential] {
    do {
      return try await ImportService.readPasswordsCSV(path).map {
        ImportedCredential(url: $0.url, username: $0.username, password: $0.password)
      }
    } catch let error as SolaraImportAdapter.ImportError {
      throw PasswordsImportError(message: error.description)
    } catch {
      throw PasswordsImportError(message: error.localizedDescription)
    }
  }

  func copy(_ text: String) { SettingsAdapters.copyText(text) }
  func copySecret(_ text: String) { SecretClipboard.copySecret(text) }

  func hostLabel(_ url: String) -> String {
    if let app = SolaraOmnibox.appUrlOrigin(url) { return app }
    guard let match = url.firstMatch(of: /^[a-zA-Z][a-zA-Z0-9+.\-]*:\/\/([^\/?#:]+)/) else { return url }
    let host = SolaraOmnibox.displayHost(String(match.1).lowercased())
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
  }

  func searchText(_ fields: [String]) -> String {
    fields.map { $0.range(of: "xn--", options: .caseInsensitive) != nil ? "\($0) \(SolaraOmnibox.urlForDisplay($0))" : $0 }
      .joined(separator: " ")
      .lowercased()
  }
}
