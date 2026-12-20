import Foundation

enum SolaraCoreHost {
  static var safeMode = false
}
final class Services {
  var calls: [[String]] = []
  func clearSiteData(profile: String, origin: String) async -> ClearSiteDataResult {
    calls.append(["site", profile, origin])
    return ClearSiteDataResult(cookies: 2, storage: true)
  }
}
__PRODUCTION__

var results: [[String: Any]] = []
for safe in [true, false] {
  SolaraCoreHost.safeMode = safe
  let services = Services()
  let privacy = Privacy(services: services)
  await privacy.clearData()
  results.append(["safe": safe, "calls": services.calls, "status": privacy.status])
}
let data = try JSONSerialization.data(withJSONObject: results)
print(String(data: data, encoding: .utf8)!)
