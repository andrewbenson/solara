import AppKit
import SolaraModel
import SolaraStore
import SolaraUI

@MainActor
enum PaneOverlayLook {
  private struct Tokens {
    let textPrimary: String
    let textSecondary: String
    let icon: String
    let panel: String
    let panelBorder: String
    let panelShadowOpacity: Double
    let goButton: String
    let goButtonText: String
    let toolbarHover: String
    let toolbarPressed: String
    let urlPill: String
    let rowHover: String
    let accent: String
    let control: String
    let controlBorder: String
  }

  private static let darkTokens = Tokens(
    textPrimary: "#FFFFFF", textSecondary: "#FFFFFF80", icon: "#F7F5FFC6", panel: "#2A2A2A",
    panelBorder: "rgba(255,255,255,0.1)", panelShadowOpacity: 0.5, goButton: "#DCCBD8", goButtonText: "#1A1418",
    toolbarHover: "rgba(255,255,255,0.1)", toolbarPressed: "rgba(255,255,255,0.18)", urlPill: "rgba(255,255,255,0.07)", rowHover: "rgba(255,255,255,0.07)", accent: "#0A84FF",
    control: "rgba(255,255,255,0.1)", controlBorder: "rgba(255,255,255,0.08)")

  private static let lightTokens = Tokens(
    textPrimary: "#000000", textSecondary: "#00000080", icon: "#000000C6", panel: "#FFFFFF",
    panelBorder: "rgba(0,0,0,0.1)", panelShadowOpacity: 0.18, goButton: "#0F182C", goButtonText: "#FFFFFF",
    toolbarHover: "rgba(0,0,0,0.06)", toolbarPressed: "rgba(0,0,0,0.1)", urlPill: "rgba(0,0,0,0.05)", rowHover: "rgba(15,24,44,0.05)", accent: "#007AFF",
    control: "#FFFFFF", controlBorder: "rgba(0,0,0,0.14)")

  private static var shownDark: [String: Bool] = [:]
  private static weak var observed: Store?
  private static var subscription: Int?
  private static var lifecycle: Int?

  static func dark(_ windowId: String) -> Bool? {
    guard NativeStoreHandle.ownsWorkspace, let state = NativeStoreHandle.store?.state, state.windows[windowId] != nil else { return nil }
    return ThemeScopeProjection.project(state, windowId: windowId).dark
  }

  static func theme(_ windowId: String) -> [String: Any]? {
    dark(windowId).map(theme(dark:))
  }

  static func theme(dark: Bool) -> [String: Any] {
    let t = dark ? darkTokens : lightTokens
    let prompt: [String: Any] = [
      "dark": dark,
      "theme": ["textPrimary": t.textPrimary, "textSecondary": t.textSecondary, "toolbarHover": t.toolbarHover,
        "rowHover": t.rowHover, "icon": t.icon, "accent": t.accent],
      "control": t.control, "controlBorder": t.controlBorder, "goButton": t.goButton, "goButtonText": t.goButtonText,
    ]
    return ["dark": dark, "textPrimary": t.textPrimary, "textSecondary": t.textSecondary, "icon": t.icon, "panel": t.panel,
      "panelBorder": t.panelBorder, "panelShadowOpacity": t.panelShadowOpacity, "goButton": t.goButton,
      "goButtonText": t.goButtonText, "prompt": prompt]
  }

  static func media(_ windowId: String) -> [String: Any]? {
    guard let dark = dark(windowId) else { return nil }
    let t = dark ? darkTokens : lightTokens
    return ["dark": dark, "panelShadowOpacity": t.panelShadowOpacity, "colors": [
      "panel": t.panel, "panelBorder": t.panelBorder, "textPrimary": t.textPrimary, "textSecondary": t.textSecondary,
      "icon": t.icon, "accent": t.accent, "rowHover": t.rowHover, "toolbarHover": t.toolbarHover,
      "toolbarPressed": t.toolbarPressed, "urlPill": t.urlPill, "goButton": t.goButton, "goButtonText": t.goButtonText,
    ]]
  }

  private static var onChange: ((String) -> Void)?

  static func start(_ changed: @escaping (String) -> Void) {
    guard lifecycle == nil else { return }
    onChange = changed
    lifecycle = NativeStoreHandle.subscribeLifecycle { bind() }
    bind()
  }

  private static func bind() {
    let store = NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen ? NativeStoreHandle.store : nil
    guard observed !== store else { return }
    if let subscription { observed?.unsubscribe(subscription) }
    observed = store
    shownDark = [:]
    subscription = store?.subscribe { commit in
      let changes = commit.changes
      guard !changes.windows.isEmpty || !changes.profiles.isEmpty || changes.settings || changes.lists.contains("ui") else { return }
      Task { @MainActor in recheck() }
    }
    recheck()
  }

  private static func recheck() {
    guard let state = observed?.state, NativeStoreHandle.store === observed else { return }
    var next: [String: Bool] = [:]
    for windowId in state.windows.keys { next[windowId] = ThemeScopeProjection.project(state, windowId: windowId).dark }
    let before = shownDark
    shownDark = next
    for (windowId, dark) in next where before[windowId] != nil && before[windowId] != dark { onChange?(windowId) }
  }
}
