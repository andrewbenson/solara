#if DEBUG
import AppKit
import Foundation
import SolaraModel
import SolaraCore
import SolaraStore

@MainActor
public enum PageInspectionProbe {
  private static var installedID: String?

  public static func extensionSearch(_ action: String, directory: String) async throws -> [String: Any] {
    guard NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen, let store = NativeStoreHandle.store else { return ["ready": false] }
    switch action {
    case "state":
      let raw = store.state.settings["extensionSearchEngines"] ?? []
      let rows = try JSONSerialization.jsonObject(with: Data(raw.text().utf8))
      return ["ready": true, "rows": rows]
    case "install":
      guard installedID == nil else { return ["error": "fixture already installed"] }
      let result = await EngineCalls.result({ done in
        SolaraCoreServices.installExtension(path: directory, profile: "") { done($0) }
      }) { (id: $0["id"] as? String, error: $0["error"] as? String) }
      installedID = result.id
      return ["id": result.id as Any? ?? NSNull(), "error": result.error as Any? ?? NSNull()]
    case "list":
      let ok = await EngineCalls.result({ done in
        SolaraCoreServices.listExtensions(profile: "") { done($0) }
      }) { $0["error"] == nil }
      return ["ok": ok]
    case "enable", "disable", "uninstall":
      guard let id = installedID else { return ["ok": false] }
      let ok = await EngineCalls.result({ done in
        if action == "uninstall" {
          SolaraCoreServices.uninstallExtension(id, profile: "") { done($0) }
        } else {
          SolaraCoreServices.setExtension(id, enabled: action == "enable", profile: "") { done($0) }
        }
      }) { $0["error"] == nil }
      if action == "uninstall", ok { installedID = nil }
      return ["ok": ok]
    default:
      return ["error": "unknown extension search fixture action"]
    }
  }

  public static func anchors(_ windowId: String) -> [String: Any] {
    NativeWindowShell.host(windowId)?.anchorPayload()?["anchors"] as? [String: Any] ?? [:]
  }

  public static func fullscreen(_ tabId: String, _ entered: Bool) -> Bool {
    TabPoolHost.shared.devPageEvent(tabId, "onFullscreen", ["fullscreen": entered])
  }

  public static func downloads(_ windowId: String) -> [String: Any]? {
    NativeDownloadsPanel.read(windowId)
  }

  public static func downloadHoverShifts() throws -> [String: Any] {
    (try JSONSerialization.jsonObject(with: Data(DownloadsHoverShifts.check().utf8))) as? [String: Any] ?? [:]
  }

  public static func hoverSweep(_ windowId: String, area: String) throws -> [String: Any]? {
    let raw = area == "sidebar" ? NativeSidebar.hoverShifts(windowId: windowId)
      : NativeTopStrip.hoverShifts(windowId: windowId)
    guard let raw else { return nil }
    return try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
  }

  public static func tour(_ windowId: String) -> Bool {
    NativeWorkspaceCommands.perform("toolTour", windowId: windowId)
  }
}
#endif
