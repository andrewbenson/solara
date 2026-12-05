import SolaraModel

public struct AppPreferenceProjection {
  private var appearance: String?
  private var thinScrollBars: Bool?

  public init() {}

  public mutating func adopt(_ settings: Settings) -> (appearance: String?, thinScrollBars: Bool?) {
    let mode = settings.string("appearance") ?? "auto"
    let thin = settings.string("pageScrollBars") == "thin"
    let changes = (appearance == mode ? nil : mode, thinScrollBars == thin ? nil : thin)
    appearance = mode
    thinScrollBars = thin
    return changes
  }
}
