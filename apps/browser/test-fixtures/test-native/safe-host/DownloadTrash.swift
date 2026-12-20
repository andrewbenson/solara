import Foundation

enum SolaraCoreHost { static var safeMode = false }
enum DocumentStore { static var safeMode: Bool { SolaraCoreHost.safeMode } }
final class FileManager {
  static let `default` = FileManager()
  var outcome = "success"
  var trashed: [String] = []
  func fileExists(atPath path: String) -> Bool { outcome != "missing" }
  func trashItem(at url: URL, resultingItemURL: Any?) throws {
    trashed.append(url.path)
    if outcome == "failure" { throw NSError(domain: "fixture", code: 1) }
  }
}
struct Download {
  let path = "/fixture/download.txt"
  let state = "finished"
  let isDownloading = false
  let dangerous = false
  let paused = false
  let url = ""
}
final class Target {
  let download: Download? = Download()
  var removed = false
}
func remove(_ target: Target) { target.removed = true }

__PRODUCTION__

var results: [[String: Any]] = []
for safe in [true, false] {
  SolaraCoreHost.safeMode = safe
  for outcome in ["success", "missing", "failure"] {
    FileManager.default.outcome = outcome
    FileManager.default.trashed = []
    let target = Target()
    Actions.perform(.trash, target: target)
    let result = target.removed
    results.append(["safe": safe, "outcome": outcome, "result": result, "trashed": FileManager.default.trashed])
  }
}
let data = try JSONSerialization.data(withJSONObject: results)
print(String(data: data, encoding: .utf8)!)
