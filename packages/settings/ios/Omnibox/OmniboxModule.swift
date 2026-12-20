import AppKit
import Foundation
import SolaraModel
import SolaraStore
import SolaraUI

enum OmniboxLaunch {
  static func install() {
    DispatchQueue.global(qos: .utility).async { URLPrefixWidths.warm(size: Double(OmniboxBarMetrics.panelTextSize)) }
  }
}
