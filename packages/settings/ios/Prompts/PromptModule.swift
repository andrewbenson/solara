import AppKit
import Foundation
import SolaraUI
import SolaraStore

@MainActor
enum HistoryPanelMark {
  static func load(_ uri: String, into body: HistoryPanelView) {
    if let image = SettingsAdapters.image(uri) {
      image.isTemplate = true
      body.favicons.newTabMark = image
      return body.rebuildIcons()
    }
    guard let url = URL(string: uri) else { return }
    Task { @MainActor [weak body] in
      let image = await Task.detached { (try? Data(contentsOf: url)).flatMap(NSImage.init(data:)) }.value
      guard let body, let image else { return }
      image.isTemplate = true
      body.favicons.newTabMark = image
      body.rebuildIcons()
    }
  }
}

enum PanelPopover {
  private struct Envelope: Decodable {
    let popover: PopoverPlacement?
    let dark: Bool?
  }

  static func placement(_ data: Data) -> PopoverPlacement? { (try? JSONDecoder().decode(Envelope.self, from: data))?.popover }

  static func dark(_ data: Data) -> Bool { (try? JSONDecoder().decode(Envelope.self, from: data))?.dark ?? false }
}
