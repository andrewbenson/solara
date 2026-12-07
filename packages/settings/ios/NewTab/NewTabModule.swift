import AppKit
import ExpoModulesCore
import Foundation
import SolaraModel
import SolaraOmnibox
import SolaraStore
import SolaraUI

public class NewTabModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraNewTab")

    #if SOLARA_PROBES
    AsyncFunction("mainThreadTiming") { (reset: Bool) -> [String: Any] in
      nonisolated(unsafe) var result: [String: Any] = ["spans": [], "available": false]
      MainActor.assumeIsolated {
        guard ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1",
          ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"]?.isEmpty == false else { return }
        let dropped = NewTabMainThreadTiming.dropped
        let spans = NewTabMainThreadTiming.read(reset: reset).map { span -> [String: Any] in
          ["phase": span.phase, "windowId": span.windowId as Any? ?? NSNull(), "tabId": span.tabId as Any? ?? NSNull(),
            "startedMs": span.startedMs, "finishedMs": span.finishedMs, "durationMs": span.finishedMs - span.startedMs]
        }
        result = ["spans": spans, "dropped": dropped, "available": true]
      }
      return result
    }.runOnQueue(.main)
    #endif

    Function("available") { () -> Bool in
      NativeSettingsHandle.active
    }

    AsyncFunction("benchFixture") { (profileId: String, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        guard ProcessInfo.processInfo.environment["AC_BENCH_OMNIBOX"] == "1",
              ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1",
              ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"]?.isEmpty == false else { reply.resolve([:]); return }
        reply.resolve([
          "source": NewTabSources.shared.omniboxBenchSnapshot(profileId: profileId),
          "catalogs": Dictionary(uniqueKeysWithValues: ["", "work"].map { engine in
            (engine, ["history": NativeHistoryCatalog.snapshot(engineProfile: engine), "bookmarks": NativeHistoryCatalog.bookmarksSnapshot(engineProfile: engine)])
          }),
        ])
      }
    }.runOnQueue(.main)

    View(NativeNewTabView.self) {
      Events(NativeNewTabView.events)

      Prop("windowId") { (view: NativeNewTabView, v: String) in MainActor.assumeIsolated { view.host.windowId = v } }
      Prop("tabId") { (view: NativeNewTabView, v: String) in MainActor.assumeIsolated { view.host.tabId = v } }
      Prop("onboarding") { (view: NativeNewTabView, v: Bool?) in MainActor.assumeIsolated { view.host.hero.onboarding = v ?? false } }
      Prop("under") { (view: NativeNewTabView, v: Double?) in MainActor.assumeIsolated { view.host.hero.under = v ?? 0 } }
      Prop("dark") { (view: NativeNewTabView, v: Bool?) in MainActor.assumeIsolated { view.host.dark = v ?? false } }
      Prop("theme") { (view: NativeNewTabView, v: [String: String]?) in MainActor.assumeIsolated { view.host.themeTokens = v ?? [:] } }
      Prop("offline") { (view: NativeNewTabView, v: Bool?) in MainActor.assumeIsolated { view.host.hero.fetcher = v == true ? nil : NewTabNetwork.fetcher } }
      Prop("driven") { (view: NativeNewTabView, v: Bool?) in MainActor.assumeIsolated { view.host.driven = v ?? false } }
      Prop("marks") { (view: NativeNewTabView, v: [String: String]?) in MainActor.assumeIsolated { view.host.marks = v ?? [:] } }

      OnViewDidUpdateProps { (view: NativeNewTabView) in MainActor.assumeIsolated { view.host.propsDidUpdate() } }

      AsyncFunction("focus") { (view: NativeNewTabView) in MainActor.assumeIsolated { view.host.focusHero() } }.runOnQueue(.main)

      AsyncFunction("applyMenu") { (view: NativeNewTabView, choice: String) in
        MainActor.assumeIsolated { if let c = HeroMenuChoice(rawValue: choice) { view.host.hero.model?.apply(c) } }
      }.runOnQueue(.main)

      AsyncFunction("type") { (view: NativeNewTabView, text: String) in
        MainActor.assumeIsolated { view.host.hero.model?.driverType(text) }
      }.runOnQueue(.main)

      AsyncFunction("clear") { (view: NativeNewTabView) in MainActor.assumeIsolated { view.host.hero.model?.reset() } }.runOnQueue(.main)

      AsyncFunction("key") { (view: NativeNewTabView, key: String, mods: [String: Bool]?) in
        MainActor.assumeIsolated { _ = view.host.hero.model?.driverKey(key, mods ?? [:]) }
      }.runOnQueue(.main)

      AsyncFunction("select") { (view: NativeNewTabView, start: Int, end: Int) in
        MainActor.assumeIsolated { view.host.hero.model?.selectionChanged(TextSelection(start: start, end: end)) }
      }.runOnQueue(.main)

      AsyncFunction("submit") { (view: NativeNewTabView) in MainActor.assumeIsolated { view.host.hero.model?.submit() } }.runOnQueue(.main)

      AsyncFunction("driverState") { (view: NativeNewTabView) -> String in
        MainActor.assumeIsolated { view.host.driverStateJSON() }
      }.runOnQueue(.main)

      AsyncFunction("measure") { (view: NativeNewTabView) -> [String: Double] in MainActor.assumeIsolated { view.host.measure() } }.runOnQueue(.main)
    }
  }
}

#if SOLARA_PROBES
public enum NewTabRead {
  public static var available: Bool { NativeSettingsHandle.active }

  #if DEBUG
  @MainActor public static func armChipSelection(windowId: String, tabId: String, targetId: String) -> Bool {
    guard NativeNewTabHost.tourView(windowId: windowId, tabId: tabId)?.canFocusHero == true else { return false }
    NativeOmniboxActions.armChipSelection(windowId: windowId, tabId: tabId, targetId: targetId)
    return true
  }
  #endif

  @MainActor public static func snapshot(windowId: String, tabId: String) -> [String: Any]? {
    guard !ReactNativeLaunch.startsThisLaunch, let view = NativeNewTabHost.tourView(windowId: windowId, tabId: tabId),
      let model = view.hero.model else { return nil }
    var snapshot: [String: Any] = [
      "tabId": tabId, "focused": model.field?.hasFocus == true, "frame": view.measure(),
      "typed": String(model.typed.prefix(512)), "markCount": view.hero.markImages.count,
      "suggestions": model.items.prefix(20).map(NewTabJSON.suggestion),
    ]
    #if DEBUG
    snapshot["checkIn"] = HostedCheckInBanner.drive(windowId, "snapshot", nil)
    snapshot["personalize"] = HostedPersonalize.drive(windowId, "snapshot", nil)
    snapshot["postcard"] = HostedPostcard.drive(windowId, HostedPostcard.postcardKind, "snapshot", nil)
    snapshot["releaseNotes"] = HostedPostcard.drive(windowId, HostedPostcard.pageKind, "snapshot", nil)
    #endif
    return snapshot
  }
}
#endif
