import AppKit
import SolaraShell
import SolaraModel
import SolaraStore
import SolaraUI
import Synchronization

@MainActor
enum NativePaneRoots {
  nonisolated static var enabled: Bool {
    NativeWindowShell.enabled && LaunchSwitches.shared.isOn(.shellPanes)
  }

}
