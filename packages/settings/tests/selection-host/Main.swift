import AppKit
import Foundation
import SolaraUI

@MainActor
enum NativeSelectionTools {
  private static var selections: [String: PaneSelection] = [:]
  private static var observers: [UUID: () -> Void] = [:]
  private(set) static var searchedTabs: [String] = []
  static var observerCount: Int { observers.count }

  static func observe(_ action: @escaping () -> Void) -> UUID {
    let id = UUID()
    observers[id] = action
    return id
  }

  static func stopObserving(_ id: UUID) {
    observers[id] = nil
  }

  static func select(_ tabId: String, top: Int?) {
    selections[tabId] = top.flatMap {
      PaneSelection(["text": "example", "rect": ["x": 250, "y": $0, "width": 100, "height": 12]])
    }
    for action in observers.values { action() }
  }

  static func state(_ tabId: String, theme: [String: Any]) -> SelectionBarState? {
    guard let selection = selections[tabId] else { return nil }
    return PanePromptSpecs.selectionBar(selection, zoom: 1, engine: "Local",
      dark: theme["dark"] as? Bool ?? false, icon: theme["icon"] as? String ?? "",
      textPrimary: theme["textPrimary"] as? String ?? "")
  }

  static func search(_ tabId: String, click: [String: Bool]) {
    searchedTabs.append(tabId)
  }
}

@main
struct SelectionHostTests {
  @MainActor
  static func main() async {
    NSApplication.shared.setActivationPolicy(.prohibited)
    HostedSelectionBar.register()
    var failures: [String] = []
    func expect(_ value: @autoclosure () -> Bool, _ message: String) {
      if !value() { failures.append(message) }
    }
    let first = HostedViews.make("selectionBar", windowId: "small")!
    let other = HostedViews.make("selectionBar", windowId: "other")!
    let bar = first.view as! SelectionBarView
    let second = other.view as! SelectionBarView
    bar.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
    expect(!first.takesFocus, "selection hosting must preserve page focus")
    first.onState?(state("a", dark: true))
    NativeSelectionTools.select("a", top: 100)
    expect(bar.state?.dark == true && bar.state?.top == 100 && bar.state?.label == "Search Local", "state must reach the existing native view")
    expect(bar.barFrame?.minY == 62 && bar.above, "host geometry must remain page-local")
    expect(second.state == nil, "another window must retain its own state")
    func button(_ view: NSView) -> NSView? {
      if view.accessibilityRole() == .button { return view }
      return view.subviews.lazy.compactMap { button($0) }.first
    }
    func press() {
      expect(button(bar)?.accessibilityPerformPress() == true, "the native search button must accept AX press")
    }
    expect(button(bar)?.accessibilityLabel() == "Search Local", "the native search button must retain its accessibility label")
    NativeSelectionTools.select("a", top: nil)
    failures += await verifyControlInput(bar, labels: ["Search Local"],
      present: { NativeSelectionTools.select("a", top: 100) }, count: { NativeSelectionTools.searchedTabs.count })
    let beforePress = NativeSelectionTools.searchedTabs.count
    press()
    expect(NativeSelectionTools.searchedTabs.count == beforePress + 1 && NativeSelectionTools.searchedTabs.last == "a",
      "search actions must retain their tab")
    NativeSelectionTools.select("b", top: 20)
    first.onState?(state("b", dark: false))
    expect(bar.state?.dark == false && !bar.above && bar.barFrame?.minY == 38,
      "replacement state must apply the new theme and relayout below a selection near the top")
    press()
    expect(NativeSelectionTools.searchedTabs.last == "b", "a reused host must act on its current tab")
    NativeSelectionTools.select("b", top: nil)
    expect(bar.state == nil && bar.barFrame == nil, "clearing selection must remove its pixels and hit target")
    NativeSelectionTools.select("b", top: 100)
    first.onState?("invalid")
    expect(bar.state == nil, "invalid state must clear a previously shown selection")
    first.onUnmount?()
    first.onState?(state("a", dark: true))
    expect(bar.state == nil, "an ended host must ignore stale state updates")
    other.onUnmount?()
    expect(NativeSelectionTools.observerCount == 0, "unmount must unsubscribe both views")
    expect(HostedSelectionBar.describe("small") == nil && HostedSelectionBar.describe("other") == nil, "unmount must release inspection state")
    if failures.isEmpty { print("PASS selection host mapping, actions, keyboard traversal, Space/Return/Enter, AX press, inactive first click, page focus, replacement and cleanup") }
    else { failures.forEach { print("FAIL \($0)") }; exit(1) }
  }

  static func state(_ tabId: String, dark: Bool) -> String {
    "{\"tabId\":\"\(tabId)\",\"dark\":\(dark),\"icon\":\"#ffffff\",\"textPrimary\":\"#ffffff\"}"
  }
}
