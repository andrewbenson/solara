import EventKit
import Foundation

@main
struct CalendarAuthorizationTest {
  @MainActor static func main() async {
    let selector = #selector(EKEventStore.authorizationStatus(for:))
    guard let method = class_getClassMethod(EKEventStore.self, selector) else { exit(2) }
    let original = method_getImplementation(method)
    for (status, expected) in [(EKAuthorizationStatus.fullAccess, "fullAccess"), (.writeOnly, "writeOnly"),
                               (.restricted, "restricted"), (.denied, "denied"), (.notDetermined, "notDetermined")] {
      let lookup: @convention(block) (AnyObject, Int) -> Int = { _, entity in
        guard entity == EKEntityType.event.rawValue else { exit(3) }
        if Thread.isMainThread {
          print("Calendar authorization blocked the main thread")
          exit(1)
        }
        return status.rawValue
      }
      let replacement = imp_implementationWithBlock(lookup)
      method_setImplementation(method, replacement)
      let result = await LiveCalendar.liveAuthorization()
      method_setImplementation(method, original)
      imp_removeBlock(replacement)
      guard result == expected else { exit(4) }
    }
    print("All five calendar authorization states resolved off the main thread")
  }
}
