import SolaraModel

public struct RemoteTabsPresentation {
  public struct Device: Equatable {
    public var name: String
    public var tabs: [Tab]
  }

  public struct Tab: Equatable {
    public var url: String
    public var title: String
  }

  private let profiles: JSONObject
  private let names: [String: String]
  private let current: String?

  public init(records: JSONObject, names: [String: String], current: String?) {
    profiles = records
    self.names = names
    self.current = current
  }

  public func devices(for profile: String) -> [Device] {
    (profiles[profile]?.array ?? []).compactMap { item in
      guard let id = item["deviceId"]?.string, id != current, let recordedName = names[id],
        let entries = item["tabs"]?.array, !entries.isEmpty else { return nil }
      let name = [recordedName, item["name"]?.string ?? ""].first { !$0.isEmpty } ?? "Unknown Device"
      let tabs = entries.compactMap { tab -> Tab? in
        guard let url = tab["u"]?.string else { return nil }
        return Tab(url: url, title: tab["t"]?.string ?? url)
      }
      return tabs.isEmpty ? nil : Device(name: name, tabs: tabs)
    }
  }
}
