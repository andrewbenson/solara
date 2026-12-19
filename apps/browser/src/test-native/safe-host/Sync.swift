import Foundation

enum SolaraCoreHost { static var safeMode = false }
final class KeyState {
  static let shared = KeyState()
  var locked = false
  var reads = 0
  var keys: Int? { reads += 1; return locked ? nil : 7 }
}
final class SyncVault {
  static var calls = 0
  init(folder: URL, keys: Int) {
    Self.calls += 1
    try! Data("vault opened".utf8).write(to: folder.appendingPathComponent("marker"))
  }
}
struct NativeSyncInstallationDocument {
  struct Field { var bool: Bool? }
  let fields: [String: Field] = [:]
  init() throws { fatalError("Unexpected installation read") }
}
struct SyncFolderMove {
  enum Route { case legacy, container, waiting, deleted }
  enum Failure: Error { case unavailable }
  func route() throws -> Route { fatalError("Unexpected folder lookup") }
  func readyUploaded(in folder: URL) throws -> Bool { fatalError("Unexpected upload check") }
  static func canAdopt(custom: Bool?, confirmed: Bool, adopted: Bool) -> Bool { fatalError("Unexpected adoption") }
}
final class Probe {
  struct Locations { var container: URL? }
  static let legacySyncFolder = URL(fileURLWithPath: "/legacy-fixture")
  static func syncLocations() -> Locations { fatalError("Unexpected location lookup") }
  static func makeFolderMove(_ locations: Locations, keys: Int) -> SyncFolderMove { fatalError("Unexpected move") }
  __PRODUCTION__
  static func run(_ folder: String) -> [String: Any] {
    var problem = ""
    var message = ""
    do { _ = try vault(folder) } catch let error as SyncAccessError {
      problem = error.name
      message = error.description
    } catch { problem = "unexpected" }
    return ["error": problem, "message": message, "keyReads": KeyState.shared.reads, "vaultCalls": SyncVault.calls]
  }
}
var results: [[String: Any]] = []
let folder = ProcessInfo.processInfo.environment["TMPDIR"]!
let marker = URL(fileURLWithPath: folder).appendingPathComponent("marker")
for (safe, locked) in [(true, true), (false, true), (false, false)] {
  KeyState.shared.reads = 0
  KeyState.shared.locked = locked
  SolaraCoreHost.safeMode = safe
  SyncVault.calls = 0
  try Data("preserved".utf8).write(to: marker)
  var result = Probe.run(folder)
  result["safe"] = safe
  result["marker"] = String(data: try Data(contentsOf: marker), encoding: .utf8)!
  results.append(result)
}
let data = try JSONSerialization.data(withJSONObject: results)
print(String(data: data, encoding: .utf8)!)
