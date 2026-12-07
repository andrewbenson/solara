import ApplicationServices
import Foundation

let args = CommandLine.arguments
guard args.count == 4, ["find", "press"].contains(args[1]), let pid = Int32(args[2]), pid > 1 else {
  print("usage: smoke-ui find|press <pid> <label>")
  exit(2)
}
guard AXIsProcessTrusted() else {
  print("Accessibility access is required for the smoke UI checks")
  exit(2)
}

typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
let setWindowLocation = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation").map { unsafeBitCast($0, to: SetWindowLocation.self) }
func click(at point: CGPoint, window: Int64, origin: CGPoint) {
  for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
    guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { exit(2) }
    event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: window)
    event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: window)
    event.setIntegerValueField(.mouseEventClickState, value: 1)
    event.setIntegerValueField(CGEventField(rawValue: 51)!, value: window)
    setWindowLocation?(event, CGPoint(x: point.x - origin.x, y: point.y - origin.y))
    event.postToPid(pid)
    usleep(20_000)
  }
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func point(_ element: AXUIElement) -> CGPoint? {
  guard let p = attribute(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
    let s = attribute(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID()
  else { return nil }
  var position = CGPoint.zero, size = CGSize.zero
  guard AXValueGetValue(p as! AXValue, .cgPoint, &position), AXValueGetValue(s as! AXValue, .cgSize, &size),
    size.width > 0, size.height > 0 else { return nil }
  return CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
}

let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 0.3)
var pending = (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).map { ($0, 0) }
var seen = 0
while let (element, depth) = pending.popLast(), seen < 2500 {
  seen += 1
  let titles = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
    .compactMap { attribute(element, $0) as? String }
  if let title = titles.first(where: { $0 == args[3] || $0.hasPrefix(args[3] + ": ") }) {
    if args[1] == "find" {
      print(title)
      exit(0)
    }
    if AXUIElementPerformAction(element, kAXPressAction as CFString) == .success {
      print(title)
      exit(0)
    }
    if let at = point(element),
      let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
      let owner = windows.first(where: {
        guard $0[kCGWindowOwnerPID as String] as? Int32 == pid,
          let bounds = $0[kCGWindowBounds as String] as? NSDictionary,
          let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
        return frame.contains(at)
      }),
      let id = owner[kCGWindowNumber as String] as? Int64, let bounds = owner[kCGWindowBounds as String] as? NSDictionary,
      let frame = CGRect(dictionaryRepresentation: bounds)
    {
      click(at: at, window: id, origin: frame.origin)
      print(title)
      exit(0)
    }
  }
  if depth < 16, let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
    pending.append(contentsOf: children.reversed().map { ($0, depth + 1) })
  }
}
exit(1)
