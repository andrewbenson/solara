import CoreGraphics
import Foundation

let args = CommandLine.arguments
if args.count == 2 && args[1] == "--can-post" {
  print(CGPreflightPostEventAccess() ? 1 : 0)
  exit(0)
}
guard args.count >= 3, let pid = pid_t(args[1]) else {
  print("usage: keys <pid> <keyCode> [modifiers] | keys <pid> --text <text>")
  exit(1)
}
let source = CGEventSource(stateID: .privateState)
if args[2] == "--text", args.count == 4 {
  for character in args[3] {
    let units = Array(String(character).utf16)
    for down in [true, false] {
      guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { exit(1) }
      event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
      event.postToPid(pid)
    }
    usleep(15_000)
  }
  exit(0)
}
guard let code = CGKeyCode(args[2]) else { exit(1) }
var flags: CGEventFlags = []
for ch in args.count > 3 ? args[3] : "" {
  switch ch {
  case "c": flags.insert(.maskCommand)
  case "s": flags.insert(.maskShift)
  case "o": flags.insert(.maskAlternate)
  case "t": flags.insert(.maskControl)
  default: break
  }
}
for down in [true, false] {
  guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { exit(1) }
  event.flags = flags
  event.postToPid(pid)
  usleep(20_000)
}
