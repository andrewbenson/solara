import AppKit
#if !SOLARA_NATIVE_ONLY
import ExpoModulesCore
#endif
import Foundation
import SolaraModel
import SolaraStore
import SolaraUI

enum OmniboxLaunch {
  static func install() {
    DispatchQueue.global(qos: .utility).async { URLPrefixWidths.warm(size: Double(OmniboxBarMetrics.panelTextSize)) }
  }
}

#if !SOLARA_NATIVE_ONLY
public class OmniboxModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraOmniboxBar")

    OnCreate { NativeLaunchSetup.runNow("omnibox") }

    Function("available") { () -> Bool in
      NativeSettingsHandle.active
    }

    #if DEBUG
    AsyncFunction("devDelayCommandFocus") { (windowId: String, milliseconds: Double) -> Bool in
      MainActor.assumeIsolated {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SOLARA_BACKGROUND"] == "1", environment["SOLARA_DATA_DIR"]?.isEmpty == false,
          milliseconds.isFinite, milliseconds >= 0, milliseconds <= 200 else { return false }
        NativeCommandBarFocus.presentationDelays[windowId] = milliseconds / 1000
        return true
      }
    }.runOnQueue(.main)

    AsyncFunction("devRetireDeveloperURL") { (windowId: String, tabId: String, nextId: String, text: String) -> String in
      MainActor.assumeIsolated {
        NativeSplitChrome.devRetireDeveloperURL(windowId: windowId, from: tabId, to: nextId, text: text)
      }
    }.runOnQueue(.main)

    AsyncFunction("devAddressPress") { (windowId: String, tabId: String) -> Bool in
      MainActor.assumeIsolated {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SOLARA_BACKGROUND"] == "1", environment["SOLARA_DATA_DIR"]?.isEmpty == false else { return false }
        let view: NSView? = NativeStoreHandle.store?.state.settings.string("addressBar") == "sidebar"
          ? SidebarAddressBars.shared.existing(windowId) : ToolbarLookup.toolbar(windowId: windowId, tabId: tabId)
        return NativeOmniboxActions.addressClick(ToolbarClick(id: "url", kind: .press), windowId: windowId, tabId: tabId, view: view)
      }
    }.runOnQueue(.main)
    #endif

    View(NativeOmniboxDriverView.self) {
      Events(NativeOmniboxDriverView.events)

      Prop("windowId") { (view: NativeOmniboxDriverView, value: String) in MainActor.assumeIsolated { view.windowId = value } }
      Prop("offline") { (view: NativeOmniboxDriverView, value: Bool?) in MainActor.assumeIsolated { view.offline = value == true } }
      Prop("driven") { (view: NativeOmniboxDriverView, value: Bool?) in MainActor.assumeIsolated { view.driven = value == true } }

      OnViewDidUpdateProps { (view: NativeOmniboxDriverView) in MainActor.assumeIsolated { view.connect() } }

      AsyncFunction("claimFocus") { (view: NativeOmniboxDriverView, generation: Int) -> Bool in
        MainActor.assumeIsolated { view.claimFocus(generation) }
      }.runOnQueue(.main)

      AsyncFunction("focus") { (view: NativeOmniboxDriverView) in MainActor.assumeIsolated { view.activeBar?.focusBar() } }.runOnQueue(.main)

      AsyncFunction("applyMenu") { (view: NativeOmniboxDriverView, choice: String) in
        MainActor.assumeIsolated { if let c = HeroMenuChoice(rawValue: choice) { view.activeBar?.model?.apply(c) } }
      }.runOnQueue(.main)

      AsyncFunction("type") { (view: NativeOmniboxDriverView, text: String) in
        MainActor.assumeIsolated { view.activeBar?.model?.driverType(text) }
      }.runOnQueue(.main)

      AsyncFunction("clear") { (view: NativeOmniboxDriverView) in MainActor.assumeIsolated { view.activeBar?.model?.reset() } }.runOnQueue(.main)

      AsyncFunction("key") { (view: NativeOmniboxDriverView, key: String, mods: [String: Bool]?) in
        MainActor.assumeIsolated { _ = view.activeBar?.model?.driverKey(key, mods ?? [:]) }
      }.runOnQueue(.main)

      AsyncFunction("select") { (view: NativeOmniboxDriverView, start: Int, end: Int) in
        MainActor.assumeIsolated { view.activeBar?.model?.selectionChanged(TextSelection(start: start, end: end)) }
      }.runOnQueue(.main)

      AsyncFunction("submit") { (view: NativeOmniboxDriverView) in MainActor.assumeIsolated { view.activeBar?.model?.submit() } }.runOnQueue(.main)

      AsyncFunction("driverState") { (view: NativeOmniboxDriverView) -> String in MainActor.assumeIsolated { view.target?.driverStateJSON() ?? "{}" } }.runOnQueue(.main)

      AsyncFunction("measure") { (view: NativeOmniboxDriverView) -> [String: Double] in MainActor.assumeIsolated { view.target?.measure() ?? [:] } }.runOnQueue(.main)
    }
  }
}
#endif
