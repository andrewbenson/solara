import Foundation

public enum LiveDestination {
  public static func checked(_ text: String) -> URL? {
    guard !text.contains("\\"), text.rangeOfCharacter(from: .controlCharacters) == nil,
      let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
      parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
      let host = parts.percentEncodedHost, !host.isEmpty, !host.contains("%"),
      let url = parts.url, url.host?.isEmpty == false else { return nil }
    return url
  }
}
