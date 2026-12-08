import AppKit
import SolaraUI

@MainActor
enum NativeSelectionTools {
  private static var selections: [String: PaneSelection] = [:]
  private(set) static var searchedTabs: [String] = []

  static func select(_ tabId: String, top: Int?) {
    selections[tabId] = top.flatMap {
      PaneSelection(["text": "example", "rect": ["x": 250, "y": $0, "width": 100, "height": 12]])
    }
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
    var failures: [String] = []
    func expect(_ value: @autoclosure () -> Bool, _ message: String) {
      if !value() { failures.append(message) }
    }

    let overlays = NativeSelectionOverlays()
    let first = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
    let other = NSView(frame: first.frame)
    let dark: [String: Any] = ["dark": true, "icon": "#ffffff", "textPrimary": "#ffffff"]
    let light: [String: Any] = ["dark": false, "icon": "#000000", "textPrimary": "#000000"]
    NativeSelectionTools.select("a", top: 100)
    NativeSelectionTools.select("other", top: 140)
    overlays.update("a", shown: true, theme: dark, slot: first)
    overlays.update("other", shown: true, theme: light, slot: other)
    let bar = first.subviews.first as! SelectionBarView
    let second = other.subviews.first as! SelectionBarView
    expect(bar.state?.dark == true && bar.state?.top == 100 && bar.state?.label == "Search Local", "selection state must reach the native view")
    expect(bar.frame == first.bounds && bar.barFrame?.minY == 62 && bar.above, "selection geometry must remain page-local")
    expect(second.state?.top == 140 && second.state?.dark == false, "another pane must retain its own state")

    func button(_ view: NSView) -> NSView? {
      if view.accessibilityRole() == .button { return view }
      return view.subviews.lazy.compactMap { button($0) }.first
    }

    expect(button(bar)?.accessibilityLabel() == "Search Local", "the native search button must retain its accessibility label")
    bar.update(nil)
    failures += await verifyControlInput(bar, labels: ["Search Local"], present: {
      overlays.update("a", shown: true, theme: dark, slot: bar.superview!)
    }, count: { NativeSelectionTools.searchedTabs.count })
    overlays.update("a", shown: true, theme: dark, slot: first)
    let beforePress = NativeSelectionTools.searchedTabs.count
    expect(button(bar)?.accessibilityPerformPress() == true, "the native search button must accept AX press")
    expect(NativeSelectionTools.searchedTabs.count == beforePress + 1 && NativeSelectionTools.searchedTabs.last == "a",
      "search actions must retain their tab")

    NativeSelectionTools.select("a", top: 20)
    overlays.update("a", shown: true, theme: light, slot: first)
    expect(first.subviews.first === bar && bar.state?.dark == false && !bar.above && bar.barFrame?.minY == 38,
      "updating the existing bar must apply the new theme and relayout below a selection near the top")
    NativeSelectionTools.select("b", top: 100)
    overlays.retainOnly(["b", "other"])
    overlays.update("b", shown: true, theme: dark, slot: first)
    expect(bar.superview == nil && overlays.bars["a"] == nil, "replacing a pane must remove its retired selection and inspection state")
    let replacement = first.subviews.first as! SelectionBarView
    expect(button(replacement)?.accessibilityPerformPress() == true && NativeSelectionTools.searchedTabs.last == "b",
      "a replacement must act on its own tab")
    NativeSelectionTools.select("b", top: nil)
    overlays.update("b", shown: true, theme: dark, slot: first)
    expect(first.subviews.isEmpty && overlays.bars["b"] == nil, "clearing selection must remove its pixels and hit target")

    NativeSelectionTools.select("b", top: 100)
    overlays.update("b", shown: true, theme: dark, slot: first)
    overlays.update("b", shown: false, theme: dark, slot: first)
    expect(first.subviews.isEmpty && overlays.bars["b"] == nil, "hiding a selection must remove its hit target")
    expect(other.subviews.first === second, "replacement and dismissal must leave the other pane alone")
    overlays.retainOnly([])
    expect(other.subviews.isEmpty && overlays.bars.isEmpty, "unmount must remove remaining views and inspection state")

    if failures.isEmpty { print("PASS selection host mapping, actions, keyboard traversal, Space/Return/Enter, AX press, inactive first click, page focus, replacement and cleanup") }
    else { failures.forEach { print("FAIL \($0)") }; exit(1) }
  }
}
