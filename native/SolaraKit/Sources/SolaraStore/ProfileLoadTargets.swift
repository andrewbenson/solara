import SolaraModel
import SolaraOmnibox

public extension Store {
  func profilePageTargets(_ state: BrowserState, previous: BrowserState?) -> Set<String> {
    var result = Set<String>()
    for tab in state.tabs.values {
      guard tab.unloaded != true, tab.navigation?.url.isEmpty == false || tab.adoptId?.isEmpty == false,
        let engine = state.regularProfileEngine(tab.profileId) else { continue }
      if let previous, let before = previous.tabs[tab.id], before.unloaded != true,
        previous.regularProfileEngine(before.profileId) == engine,
        before.navigation?.seq == tab.navigation?.seq, before.navigation?.url == tab.navigation?.url,
        before.adoptId == tab.adoptId, before.engine == tab.engine { continue }
      if case .page? = appUrlRoute(tab.navigation?.url ?? tab.url) { continue }
      if pageEngine(tab.id, in: state) == "chromium" { result.insert(engine) }
    }
    return result
  }
}

public extension BrowserState {
  func regularProfileEngine(_ profileId: String) -> String? {
    let id = Ids.isIncognitoProfile(profileId) ? Ids.incognitoOriginal(profileId) : profileId
    return profiles[id].map { _ in engineProfile(id) }
  }

  func profileLaunchTargets(allowEager: Bool) -> [String] {
    let ids = allowEager && settings.loadAllProfilesAtLaunch
      ? profiles.keys.filter { !Ids.isIncognitoProfile($0) }
      : windows.values.map { $0.incognito ? $0.originalProfileId ?? $0.profileId : $0.profileId }
    var seen = Set<String>()
    return ids.compactMap(regularProfileEngine).filter { seen.insert($0).inserted }
  }
}
