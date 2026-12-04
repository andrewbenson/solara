import Foundation

@MainActor
public enum TabSleepPermissionFeed {
  public static let changed = Notification.Name("SolaraTabSleepPermissionFeedChanged")
  public static var pending: (@MainActor (String) -> Bool?)? { didSet { NotificationCenter.default.post(name: changed, object: nil) } }
  public static var coveredHosts: Set<PageHost> = [] { didSet { NotificationCenter.default.post(name: changed, object: nil) } }
  public static var workspaceEpoch: @MainActor () -> Int? = { 0 }
  public static var servesPages: Bool { pending != nil && !coveredHosts.isEmpty }

  public static func protects(_ page: PageDescriptor) -> Bool {
    !coveredHosts.contains(page.host) || pending?(page.tabID) != false
  }
}
