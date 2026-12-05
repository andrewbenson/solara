import CryptoKit
import Foundation

enum SolaraCoreHost {
  static let dataDirectory = NSTemporaryDirectory() + "Chromium"
}

__PRODUCTION__

let data = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
let engine = "work"
func receipts(_ profile: String) -> [String] {
  let digest = HistoryImportReceipts.identity(Data(profile.utf8))
  return ["history-import-\(digest)-a.json", "history-import-\(digest)-b.json", "history-removals-\(digest).json"]
}
let other = receipts("other")
let named = receipts(engine)
let defaultFiles = receipts("")
let unrelated = ["history.json", "history-import-\(HistoryImportReceipts.identity(Data(engine.utf8))).backup"]
let files = other + named + defaultFiles + unrelated
for file in files { try Data().write(to: data.appendingPathComponent(file)) }
try ReceiptCleanup.removeHistoryReceipts(engine: engine)
let afterNamed = files.filter { FileManager.default.fileExists(atPath: data.appendingPathComponent($0).path) }
try ReceiptCleanup.removeHistoryReceipts(engine: "")
let afterDefault = files.filter { FileManager.default.fileExists(atPath: data.appendingPathComponent($0).path) }

let result = [afterNamed == other + defaultFiles + unrelated, afterDefault == other + unrelated]
print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
