import AppKit
import SolaraModel
import SolaraShaders
import SolaraUI

@MainActor
final class NativeNewTabPage: NSView {
  let host = NativeNewTabHost(frame: .zero)
  private let windowId: String
  private let tabId: String
  private var notices: [HostedMount] = []
  private var noticeState = ""
  private var projection: ThemeScopeProjection?
  private var intro: NSView?

  override var isFlipped: Bool { true }

  init(windowId: String, tabId: String) {
    self.windowId = windowId
    self.tabId = tabId
    super.init(frame: .zero)
    host.windowId = windowId
    host.tabId = tabId
    host.onEvent = { [weak self] name, _ in
      if name == "onIntro" { self?.showIntro() }
    }
    host.hero.onBarLayout = { [weak self] _, _ in self?.updateIntroHalo() }
    host.autoresizingMask = [.width, .height]
    addSubview(host)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  func project(_ state: BrowserState, window model: BrowserWindow, under: CGFloat, in slot: NSView) {
    if frame != slot.bounds { frame = slot.bounds }
    autoresizingMask = [.width, .height]
    let theme = ThemeScopeProjection.project(state, windowId: windowId)
    let appearance = NativeLayoutAppearance(state: state, profileId: model.profileId, incognito: model.incognito)
    var tokens = appearance.tokens
    tokens["panelShadowOpacity"] = theme.dark ? "0.5" : "0.18"
    tokens["goButton"] = theme.dark ? "#DCCBD8" : "#0F182C"
    tokens["goButtonText"] = theme.dark ? "#1A1418" : "#FFFFFF"
    let onboarding = NativeOnboarding.isActive(in: windowId)
    host.dark = theme.dark
    host.themeTokens = tokens
    host.hero.under = under
    host.hero.onboarding = onboarding
    host.marks = NewTabBundleAssets.marks(color: theme.profileColor, retina: (slot.window?.backingScaleFactor ?? 2) > 1)
    projection = theme
    host.propsDidUpdate()
    if superview !== slot { slot.addSubview(self) }
    if let window, notices.isEmpty {
      for kind in [HostedCheckInBanner.kind, HostedPersonalize.kind, HostedPostcard.postcardKind, HostedPostcard.pageKind] {
        guard let content = HostedViews.make(kind, windowId: windowId) else { continue }
        let mount = HostedMount(content: content, in: self, window: window)
        if kind == HostedCheckInBanner.kind {
          content.view.autoresizingMask = []
          content.view.frame = CGRect(x: 0, y: 0, width: 282, height: 69)
        }
        notices.append(mount)
      }
    }
    let icon = Bundle.main.url(forResource: "app-icon-solara", withExtension: "png")?.absoluteString ?? ""
    let payload: JSONValue = ["tabId": .string(tabId), "onboarding": .bool(onboarding), "dark": .bool(theme.dark),
      "tokens": .object(JSONObject(tokens.map { ($0.key, JSONValue.string($0.value)) })), "icon": .string(icon), "iconUri": .string(icon)]
    let encoded = payload.text(sortedKeys: true)
    guard !notices.isEmpty, encoded != noticeState else { return }
    noticeState = encoded
    for notice in notices { notice.content.onState?(encoded) }
  }

  func stop() {
    for notice in notices.reversed() { notice.end() }
    notices.removeAll()
    removeFromSuperview()
  }

  private func showIntro() {
    guard !NewTabHeroView.reduceMotion, let projection else { return }
    let view = PowerUpViews.make(palette: projection.powerUpPalette, speed: 1, origin: 0.5,
      cornerRadius: NewTabLayout.barRadius, halo: nil)
    view.frame = bounds
    view.autoresizingMask = [.width, .height]
    addSubview(view, positioned: .below, relativeTo: host)
    intro = view
    updateIntroHalo()
  }

  override func layout() {
    super.layout()
    host.hero.layoutSubtreeIfNeeded()
    updateIntroHalo()
  }

  private func updateIntroHalo() {
    guard let intro, !host.hero.barFrame.isEmpty else { return }
    PowerUpViews.setHalo(host.hero.convert(host.hero.barFrame, to: self), on: intro)
  }
}

@MainActor
private enum NewTabBundleAssets {
  static let colors: Set<String> = ["plum", "blue", "purple", "pink", "red", "orange", "yellow", "neutral"]

  static func marks(color: String, retina: Bool) -> [String: String] {
    let swatch = color == "incognito" ? "neutral" : color
    let prefix = colors.contains(swatch) ? "ntp-mark-\(swatch)" : "ntp-mark"
    let scale = retina ? "@2x" : ""
    return Dictionary(uniqueKeysWithValues: MarkLayer.Name.allCases.compactMap { name in
      Bundle.main.url(forResource: "\(prefix)-\(name.rawValue)\(scale)", withExtension: "png", subdirectory: "solara")
        .map { (name.rawValue, $0.absoluteString) }
    })
  }
}
