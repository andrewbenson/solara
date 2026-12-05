import SolaraModel
import SolaraOmnibox

public struct ExternalLinkDelivery: Sendable {
  private let ownership: Int
  private let settings: Settings

  public init(ownership: Int, settings: Settings) {
    self.ownership = ownership
    self.settings = settings
  }

  public func admit(_ urls: [String]) -> [String] {
    Self.filter(urls, settings: settings)
  }

  public func deliver(_ urls: [String], ownership: Int, settings: Settings) -> [String]? {
    guard self.ownership == ownership else { return nil }
    return Self.filter(admit(urls), settings: settings)
  }

  private static func filter(_ urls: [String], settings: Settings) -> [String] {
    return urls.filter { permits($0, settings: settings) }
  }

  public static func permits(_ input: String, settings: Settings) -> Bool {
    if settings.bool("allowJavaScriptFromAppleEvents") { return true }
    let resolved = resolveInput(toAppUrl(input.jsTrim()), search: searchUrlPrefix(settings))
    return ![input, resolved].contains { url in
      let trimmed = url.unicodeScalars.drop(while: { $0.value <= 32 })
      return String(String.UnicodeScalarView(trimmed.filter { ![9, 10, 13].contains($0.value) })).lowercased().hasPrefix("javascript:")
    }
  }
}
