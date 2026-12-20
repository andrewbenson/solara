import AppKit
import WebKit

public enum WebKitStartup {
  @MainActor public static func removeDownloadStaging(_ path: String, uuid: String, folder: String) -> Bool {
    WebKitDownloads.removeStaging(path, uuid: uuid, folder: folder)
  }

  @MainActor public static func prepareContentBlocker() { WebKitHub.shared.contentBlocker.start() }
}

@MainActor
public enum NativeDownloadEngine {
  public static func setStoreReceiver(_ receiver: @escaping ([String: Any]) -> Void) {
    SolaraCoreServices.workspaceDownloadsHandler = receiver
    WebKitHub.shared.downloadReceiver = receiver
  }

  public static func command(_ action: String, id: String) {
    if id.hasPrefix("wk-download-") {
      if action != "keep" { WebKitHub.shared.downloads.command(action, id: id) }
    } else {
      SolaraCoreServices.downloadCommand(action, id: id)
    }
  }
}
