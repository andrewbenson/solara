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

      Prop("windowId") { (view: NativeNewTabView, v: String) in MainActor.assumeIsolated { view.windowId = v } }
      Prop("tabId") { (view: NativeNewTabView, v: String) in MainActor.assumeIsolated { view.tabId = v } }
      Prop("onboarding") { (view: NativeNewTabView, v: Bool?) in MainActor.assumeIsolated { view.hero.onboarding = v ?? false } }
      Prop("under") { (view: NativeNewTabView, v: Double?) in MainActor.assumeIsolated { view.hero.under = v ?? 0 } }
      Prop("dark") { (view: NativeNewTabView, v: Bool?) in MainActor.assumeIsolated { view.dark = v ?? false } }
      Prop("theme") { (view: NativeNewTabView, v: [String: String]?) in MainActor.assumeIsolated { view.themeTokens = v ?? [:] } }
      Prop("offline") { (view: NativeNewTabView, v: Bool?) in MainActor.assumeIsolated { view.hero.fetcher = v == true ? nil : NewTabNetwork.fetcher } }
      Prop("driven") { (view: NativeNewTabView, v: Bool?) in MainActor.assumeIsolated { view.driven = v ?? false } }
      Prop("marks") { (view: NativeNewTabView, v: [String: String]?) in MainActor.assumeIsolated { view.marks = v ?? [:] } }

      OnViewDidUpdateProps { (view: NativeNewTabView) in MainActor.assumeIsolated { view.propsDidUpdate() } }

      AsyncFunction("focus") { (view: NativeNewTabView) in MainActor.assumeIsolated { view.focusHero() } }.runOnQueue(.main)

      AsyncFunction("applyMenu") { (view: NativeNewTabView, choice: String) in
        MainActor.assumeIsolated { if let c = HeroMenuChoice(rawValue: choice) { view.hero.model?.apply(c) } }
      }.runOnQueue(.main)

      AsyncFunction("type") { (view: NativeNewTabView, text: String) in
        MainActor.assumeIsolated { view.hero.model?.driverType(text) }
      }.runOnQueue(.main)

      AsyncFunction("clear") { (view: NativeNewTabView) in MainActor.assumeIsolated { view.hero.model?.reset() } }.runOnQueue(.main)

      AsyncFunction("key") { (view: NativeNewTabView, key: String, mods: [String: Bool]?) in
        MainActor.assumeIsolated { _ = view.hero.model?.driverKey(key, mods ?? [:]) }
      }.runOnQueue(.main)

      AsyncFunction("select") { (view: NativeNewTabView, start: Int, end: Int) in
        MainActor.assumeIsolated { view.hero.model?.selectionChanged(TextSelection(start: start, end: end)) }
      }.runOnQueue(.main)

      AsyncFunction("submit") { (view: NativeNewTabView) in MainActor.assumeIsolated { view.hero.model?.submit() } }.runOnQueue(.main)

      AsyncFunction("driverState") { (view: NativeNewTabView) -> String in
        MainActor.assumeIsolated { view.driverStateJSON() }
      }.runOnQueue(.main)

      AsyncFunction("measure") { (view: NativeNewTabView) -> [String: Double] in MainActor.assumeIsolated { view.measure() } }.runOnQueue(.main)
    }
  }
}

#if SOLARA_PROBES
public enum NewTabRead {
  public static var available: Bool { NativeSettingsHandle.active }
}
#endif
