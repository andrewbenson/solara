#if DEBUG
import AppKit
import Foundation
import SolaraCore
import SolaraModel
import SolaraStore
import SolaraUI

@MainActor
public enum WindowFixtureProbe {
  public static func presentation(_ windowId: String) -> [String: Any]? {
    NativeWindowShell.describe(windowId)
  }

  public static func pageRegistrations() -> [[String: Any]] {
    TabPoolHost.shared.livePages().map { page in
      page.filter { ["tabId", "sessionGeneration", "registrationGeneration", "ready"].contains($0.key) }
    }
  }

  public static func generation(_ windowId: String) -> UInt64 {
    NativeWindowShell.nativeLayoutGeneration(windowId)
  }

  public static func stripPeek(_ windowId: String, visible: Bool) {
    guard let peek = TopStripPeekHost.hosts[windowId]?.view.peek else { return }
    if visible { peek.show() } else { peek.hide() }
  }

  public static func focusPage(_ tabId: String) -> Bool {
    guard let issuer = PageIssuer.shared else { return false }
    return issuer.store.sequence {
      guard let binding = issuer.binding(tabId: tabId), issuer.ensurePageEstablished(binding),
        issuer.isCurrent(binding) else { return false }
      issuer.issueInScope(tabId: tabId, identity: binding.identity, command: .focus) { _ in }
      return true
    }
  }

  public static func openProfileForm(_ windowId: String, store: Store, name: String = "B3 Work", shareWith: String = "default") {
    NativeSidebarMenus.requestProfileCreation(windowId: windowId, store: store, presetName: name,
      presetShareWith: shareWith, finished: { _ in })
  }

  public static func chromiumSecurity(_ tabId: String) async -> String? {
    guard let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: tabId) else { return nil }
    return await withCheckedContinuation { reply in
      issuer.issue(tabId: tabId, identity: binding.identity, command: .getSecurityInfo) { result in
        let value = (try? result.get())?.foundation as? [String: Any]
        reply.resume(returning: value?["chromium"] as? String)
      }
    }
  }

  public static func scheduler(_ task: String, options: [String: Any]) throws -> [String: Any] {
    let result = NativeLaunchWork.dev(task, NativeLaunchWorkOptions(options))
    return (try JSONSerialization.jsonObject(with: Data(result.utf8))) as? [String: Any] ?? [:]
  }

  public static func materialize(before: BrowserState, after: BrowserState) {
    NativeWorkspaceCommands.materializeChanges(before: before, after: after)
  }

  public static func favicon(_ url: String) async -> String? {
    await NativeHistoryCatalog.faviconURI(page: url, source: nil, profileId: Settings.defaultProfileID, dark: false)
  }

  public static func mountToolbarBackdrop(windowId: String, tabId: String, dark: Bool, window: NSWindow) -> Bool {
    HostedToolbarBackdrop.mountDriverFixture(windowId: windowId, tabId: tabId, dark: dark, window: window)
  }

  public static func backdrops(_ windowId: String) -> [[String: Any]] {
    HostedToolbarBackdrop.describe(windowId)
  }
}
#endif
