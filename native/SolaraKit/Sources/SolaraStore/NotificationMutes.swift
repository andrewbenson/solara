import Foundation
import SolaraModel
import SolaraOmnibox

extension Store {
  @MainActor public static func notificationSubtitle(
    directory: String, origin: String, extensionName: @MainActor (String, String) async -> String?
  ) async -> String {
    guard let url = URL(string: origin), let scheme = url.scheme?.lowercased(),
      let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return "" }
    if scheme == "chrome-extension" {
      guard let profile = engineProfileName(directory: directory) else { return "" }
      return await extensionName(profile, host) ?? ""
    }
    guard scheme == "https" || scheme == "http" else { return "" }
    let shown = breadcrumb(url.absoluteString).host
    guard shown.count > 32, let domain = PinnedLinkPolicy.registrableDomain(url.absoluteString) else { return shown }
    let labels = shown.split(separator: ".")
    let count = domain.split(separator: ".").count
    guard labels.count > count else { return shown }
    return "…." + labels.suffix(count).joined(separator: ".")
  }

  public func silencesNotifications(profileDirectory: String, origin: String) -> Bool {
    guard let engine = Self.engineProfileName(directory: profileDirectory) else { return false }
    let host = Self.siteHost(origin, env)
    guard !host.isEmpty else { return false }
    let s = state
    let profiles = Set(s.profileOrder.filter { s.profiles[$0] != nil && !Ids.isIncognitoProfile($0) && s.engineProfile($0) == engine })
    guard !profiles.isEmpty else { return false }
    if (s.settings.strings("mutedSites") ?? []).contains(host) { return true }
    return s.tabs.values.contains { profiles.contains($0.profileId) && $0.muted && Self.siteHost($0.url, env) == host }
  }

  static func engineProfileName(directory: String) -> String? {
    let name = URL(fileURLWithPath: directory).lastPathComponent
    if name == "Default" { return "" }
    let prefix = "Profile "
    guard name.hasPrefix(prefix), name.count > prefix.count else { return nil }
    return String(name.dropFirst(prefix.count))
  }

  static func siteHost(_ url: String, _ env: WebAddressing) -> String {
    guard let host = env.parseURL(url)?.hostname else { return "" }
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
  }
}
