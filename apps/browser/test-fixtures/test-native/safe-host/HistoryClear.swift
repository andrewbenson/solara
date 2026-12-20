import Foundation
import Synchronization

final class HistoryClient {
  var dispatched: (() -> Void)?
  func clearBrowsingData(engineProfile: String, types: [String], since: Double, completion: @escaping (Bool) -> Void) {
    dispatched?()
    completion(true)
  }
}

enum NativeHistoryCatalog {
  static let client = HistoryClient()
  static let catalog = Catalog()
  static func ensureEngine(_ engine: String) async throws {}
  struct Catalog { var favicons: Favicons? }
  struct Favicons { func invalidate(engineProfile: String) {} }
}

enum NativeLegacyHistory {
  static func withMutation<T>(engine: String, isCurrent: () -> Bool, _ work: () async throws -> T) async throws -> T {
    guard isCurrent() else { throw CancellationError() }
    return try await work()
  }

  static func fence(store: (state: State, unused: Bool), engine: String, urls: Set<String>?, since: Double?) throws {}
}

enum SolaraCoreServices {
  static func forgetHistoryPictures(profile: String, windowIds: [String]) {}
}

enum SolaraCoreSettingsBridge {
  static func clearWebKitBrowsingData(profile: String, types: [String], since: Double, completion: () -> Void) { completion() }
}

struct Window { var incognito: Bool; var id: String; var profileId: String }
struct State {
  var windows: [String: Window] = [:]
  func engineProfile(_ id: String) -> String { id }
}

__PRODUCTION__

let target = ClearTarget()
var isCurrent = false
var dispatched = 0
NativeHistoryCatalog.client.dispatched = {
  dispatched += 1
  isCurrent = false
}
let before = await target.clear(kinds: [.history], since: nil) { isCurrent }
isCurrent = true
let during = await target.clear(kinds: [.history], since: nil) { isCurrent }
let result: [String: Any] = ["before": before == .stale, "during": during == .completed, "dispatched": dispatched]
print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
