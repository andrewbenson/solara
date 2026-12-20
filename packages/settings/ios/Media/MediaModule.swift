import AppKit
import SolaraCore
import SolaraShell
import SolaraUI

@MainActor
enum MediaLaunch {
  static func install() {
    NativeMedia.register()
    NativeCast.start()
    NativeDisplayCapture.start()
    NativeLittleSolara.install()
    NativePaneOverlays.start()
  }
}
