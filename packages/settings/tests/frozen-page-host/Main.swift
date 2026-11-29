import AppKit
import Foundation
import SolaraUI

@MainActor
enum NativePinnedPageCommands {
  static let changed = Notification.Name("NativePinnedPageCommands.changed")
  static var presentations: [String: [String: Any]] = [:]
  private(set) static var paints: [(windowId: String, tabId: String, copyId: String, token: Int)] = []
  private(set) static var requests: [(command: String, tabId: String)] = []

  static func presentation(windowId: String, tabId: String) -> [String: Any]? {
    guard windowId == "w" else { return nil }
    return presentations[tabId]
  }

  static func didPaint(windowId: String, tabId: String, copyId: String, token: Int) {
    paints.append((windowId, tabId, copyId, token))
  }

  static func request(_ command: String, tabId: String) {
    requests.append((command, tabId))
  }
}

@main
struct FrozenPageHostTests {
  @MainActor
  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    HostedFrozenPage.register()
    var failures: [String] = []
    func expect(_ value: @autoclosure () -> Bool, _ message: String) {
      if !value() { failures.append(message) }
    }
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let uri = "data:image/png;base64," + bitmap.representation(using: .png, properties: [:])!.base64EncodedString()
    func present(_ token: Int, copyId: String = "copy", uri: String?) {
      NativePinnedPageCommands.presentations["copy"] = ["token": token, "copyId": copyId, "uri": uri.map { $0 as Any } ?? NSNull()]
      NotificationCenter.default.post(name: NativePinnedPageCommands.changed, object: nil)
    }
    func state(_ tabId: String) -> String {
      "{\"tabId\":\"\(tabId)\"}"
    }
    let content = HostedViews.make("frozenPage", windowId: "w")!
    let view = content.view as! FrozenPageView
    view.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
    expect(!content.takesFocus, "the frozen cover must preserve page focus")
    expect(view.acceptsFirstMouse(for: nil), "a frozen page in the inactive source window must accept its pullback click")
    view.appearance = NSAppearance(named: .aqua)
    present(1, uri: uri)
    content.onState?(state("copy"))
    let firstImage = view.image
    expect(firstImage != nil && !view.isHidden, "the captured data URI must reach the existing native picture")
    expect(view.washColor == NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.4), "light wash must match the React surface")
    expect(NativePinnedPageCommands.paints.count == 1 && NativePinnedPageCommands.paints.last?.token == 1,
      "first decoded image must acknowledge its receipt exactly once")
    view.appearance = NSAppearance(named: .darkAqua)
    content.onState?(state("copy"))
    expect(view.image === firstImage && NativePinnedPageCommands.paints.count == 1, "theme updates must retain the bitmap and avoid repeated acknowledgements")
    expect(view.washColor == NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.25), "dark wash must match the React surface")
    present(2, uri: uri)
    let receipt = NativePinnedPageCommands.paints.last
    expect(view.image === firstImage && NativePinnedPageCommands.paints.count == 2 && receipt?.token == 2,
      "a new bridge using the installed bitmap must acknowledge its latest receipt once")
    expect(receipt?.windowId == "w" && receipt?.tabId == "copy" && receipt?.copyId == "copy", "paint must retain the window and copy identity")
    _ = view.accessibilityPerformPress()
    expect(NativePinnedPageCommands.requests.count == 1 && NativePinnedPageCommands.requests.last?.command == "handOffPin"
      && NativePinnedPageCommands.requests.last?.tabId == "copy", "press must request handoff for the frozen copy")
    present(3, copyId: "replacement", uri: uri)
    expect(view.image !== firstImage && NativePinnedPageCommands.paints.count == 3, "a different copy must establish its own picture identity even with identical bytes")
    expect(NativePinnedPageCommands.paints.last?.copyId == "replacement", "replacement painting must never acknowledge the previous copy")
    _ = view.accessibilityPerformPress()
    expect(NativePinnedPageCommands.requests.count == 1, "the bridge in the source tab must not request handoff")
    present(4, uri: nil)
    expect(view.image == nil && !view.isHidden, "a frozen page with no capture must retain its native wash and hit surface")
    present(5, uri: "https://example.invalid/image.png")
    expect(view.image == nil && NativePinnedPageCommands.paints.count == 3, "the host must not load network images or acknowledge an undecoded capture")
    content.onState?("invalid")
    _ = view.accessibilityPerformPress()
    expect(view.isHidden && NativePinnedPageCommands.requests.count == 1, "invalid state must hide and disarm the cover")
    present(6, uri: uri)
    content.onState?(state("copy"))
    let replacement = HostedViews.make("frozenPage", windowId: "w")!
    replacement.onState?(state("copy"))
    content.onUnmount?()
    let beforeEnded = NativePinnedPageCommands.paints.count
    present(7, uri: uri)
    content.onState?(state("copy"))
    _ = view.accessibilityPerformPress()
    expect(view.image == nil && NativePinnedPageCommands.paints.count == beforeEnded + 1
      && NativePinnedPageCommands.requests.count == 1, "only the mounted cover may acknowledge the new receipt or act on it")
    expect(HostedFrozenPage.describe("w") != nil, "a stale unmount must preserve another mounted cover")
    replacement.onUnmount?()
    expect(HostedFrozenPage.describe("w") == nil, "unmount must release inspection entries")
    if failures.isEmpty { print("PASS frozen host snapshot, wash, receipt, replacement and cleanup") }
    else { failures.forEach { print("FAIL \($0)") }; exit(1) }
  }
}
