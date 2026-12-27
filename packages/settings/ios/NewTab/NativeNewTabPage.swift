import AppKit
import SolaraModel
import SolaraShaders
import SolaraShell
import SolaraStore
import SolaraSyncAdapter
import SwiftUI
import SolaraUI

@MainActor
final class NativeNewTabPage: NSView {
  let host = NativeNewTabHost(frame: .zero)
  private let windowId: String
  private let tabId: String
  private var notices: [HostedMount] = []
  private var noticeListener: UUID?
  private var noticeState = ""
  private var projection: ThemeScopeProjection?
  private var intro: NSView?
  private var syncMoveNotice: NSHostingView<SyncFolderMoveNotice>?
  private var syncMoveReminderTask: Task<Void, Never>?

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
    guard !host.leaving else { return nil }
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  func project(_ state: BrowserState, under: CGFloat, in slot: NSView) {
    if frame != slot.bounds { frame = slot.bounds }
    autoresizingMask = [.width, .height]
    let theme = ThemeScopeProjection.project(state, windowId: windowId)
    var tokens = NewTabTheme.standardTokens(dark: theme.dark)
    tokens["panel"] = theme.dark ? "#2A2A2A" : "#FFFFFF"
    tokens["panelBorder"] = theme.dark ? "#FFFFFF1A" : "#0000001A"
    tokens["panelShadowOpacity"] = theme.dark ? "0.5" : "0.18"
    let onboarding = NativeOnboarding.isActive(in: windowId)
    host.dark = theme.dark
    host.hero.under = under
    host.hero.onboarding = onboarding
    host.marks = NewTabBundleAssets.marks(color: theme.profileColor, retina: (slot.window?.backingScaleFactor ?? 2) > 1)
    projection = theme
    host.propsDidUpdate()
    if superview !== slot { slot.addSubview(self) }
    startSyncMoveReminder()
    if notices.isEmpty { mountNotices() }
    let icon = Bundle.main.url(forResource: "app-icon-solara", withExtension: "png")?.absoluteString ?? ""
    let payload: JSONValue = ["tabId": .string(tabId), "onboarding": .bool(onboarding), "dark": .bool(theme.dark),
      "tokens": .object(JSONObject(tokens.map { ($0.key, JSONValue.string($0.value)) })), "icon": .string(icon), "iconUri": .string(icon)]
    let encoded = payload.text(sortedKeys: true)
    guard !notices.isEmpty, encoded != noticeState else { return }
    noticeState = encoded
    for notice in notices { notice.content.onState?(encoded) }
  }

  private func mountNotices() {
    guard let window else { return }
    let source = NativeNewTabNotices.shared
    let due = source.checkInDue || source.pending != nil || source.page?.windowId == windowId
    if !due {
      guard noticeListener == nil else { return }
      noticeListener = source.subscribe { [weak self] in self?.mountNotices() }
    } else if let noticeListener {
      source.unsubscribe(noticeListener)
      self.noticeListener = nil
    }
    let initial = notices.isEmpty
    for kind in [HostedCheckInBanner.kind, HostedPersonalize.kind, HostedPostcard.postcardKind, HostedPostcard.pageKind] {
      guard kind == HostedPersonalize.kind ? initial : due,
        let content = HostedViews.make(kind, windowId: windowId) else { continue }
      let mount = HostedMount(content: content, in: self, window: window)
      if kind == HostedCheckInBanner.kind {
        content.view.autoresizingMask = []
        content.view.frame = CGRect(x: 0, y: 0, width: 282, height: 69)
        if let personalize = notices.first { addSubview(content.view, positioned: .below, relativeTo: personalize.content.view) }
        notices.insert(mount, at: 0)
      } else {
        if let syncMoveNotice { addSubview(content.view, positioned: .below, relativeTo: syncMoveNotice) }
        notices.append(mount)
      }
      if !initial { content.onState?(noticeState) }
    }
  }

  func stop() {
    if let noticeListener { NativeNewTabNotices.shared.unsubscribe(noticeListener) }
    noticeListener = nil
    syncMoveReminderTask?.cancel()
    syncMoveReminderTask = nil
    dismissSyncMoveNotice()
    for notice in notices.reversed() { notice.end() }
    notices.removeAll()
    removeFromSuperview()
  }

  private func startSyncMoveReminder() {
    guard syncMoveReminderTask == nil else { return }
    syncMoveReminderTask = Task { [weak self] in
      while !Task.isCancelled {
        await self?.updateSyncMoveReminder()
        do { try await Task.sleep(for: .seconds(20)) } catch { return }
      }
    }
  }

  private var canShowSyncMoveNotice: Bool {
    guard window?.isKeyWindow == true, !isHiddenOrHasHiddenAncestor,
      !NativeOnboarding.isActive(in: windowId),
      let store = NativeStoreHandle.store else { return false }
    return NewTabNoticeContext.resolve(store.state, windowId: windowId, tabId: tabId,
      explicitPage: false, closing: store.memory.closingWindows) != nil
  }

  private func updateSyncMoveReminder() async {
    guard canShowSyncMoveNotice else { return }
    let eligible = await SyncDriver.canMoveSyncFolder()
    guard !Task.isCancelled else { return }
    guard eligible else { dismissSyncMoveNotice(); return }
    guard canShowSyncMoveNotice, NativeNewTabNotices.shared.claimSyncFolderMoveNotice(at: Date()) else { return }
    dismissSyncMoveNotice()
    let notice = NSHostingView(rootView: SyncFolderMoveNotice(move: { [weak self] in
      self?.dismissSyncMoveNotice()
      NativeSettingsWindow.navigate(pane: "sync", profileId: nil, detail: "moveSyncFolder-\(UUID().uuidString)")
      WindowHost.openAuxiliary(id: NativeSettingsWindow.windowId, kind: "settings", title: "Settings")
    }, later: { [weak self] in self?.dismissSyncMoveNotice() }))
    let size = notice.fittingSize
    notice.frame = CGRect(x: 20, y: max(0, bounds.height - size.height - 20), width: size.width, height: size.height)
    notice.autoresizingMask = [.minYMargin, .maxXMargin]
    addSubview(notice)
    syncMoveNotice = notice
  }

  private func dismissSyncMoveNotice() {
    syncMoveNotice?.removeFromSuperview()
    syncMoveNotice = nil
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

private struct SyncFolderMoveNotice: View {
  let move: () -> Void
  let later: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Move your sync folder").font(.headline)
      Text("Move Solara Sync to the Solara folder in iCloud Drive.")
        .font(.callout)
      HStack {
        Button("Move Now", action: move)
        Button("Later", action: later)
      }
    }
    .padding(12)
    .fixedSize()
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
  }
}
