import AppKit
import ExpoModulesCore
import Foundation
import SolaraModel
import SolaraCore
import SolaraUI

public class SitePanelModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraSitePanel")

    #if DEBUG
    Function("devPanels") { (windowId: String) -> String in
      guard SolaraCoreTestHooksAllowed() else { return "[]" }
      if Thread.isMainThread { return MainActor.assumeIsolated { NativeSiteControls.shared.describe(windowId: windowId) } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { NativeSiteControls.shared.describe(windowId: windowId) } }
    }
    #endif

  }
}
