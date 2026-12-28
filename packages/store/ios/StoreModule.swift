import AppKit
import Foundation
import SolaraCore
internal import SolaraBridgeCore
internal import SolaraModel
internal import SolaraStore
internal import SolaraUI
internal import SolaraSyncAdapter

public enum StoreLaunch {
  nonisolated(unsafe) private static var installed = false

  public static func install() {
    guard !installed else { return }
    installed = true
    PairingServices.shared.registerStore(healthy: {
      NativeStore.shared != nil && NativeStore.ownsWorkspace && !NativeStore.safeMode && NativeStore.refusedSession == nil && NativeStore.unavailableReason == nil
    }, revision: { NativeStore.pairingRevision() }, projection: { operation, links in
      try NativeStore.pairingCheckpoint(operation: operation, links: links)
    })
  }
}

#if DEBUG
@MainActor
public enum QuitDriver {
  public static func holdPageReports(tabId: String, milliseconds: Int) -> Bool {
    devHoldQuitReports(tabId, milliseconds: milliseconds)
  }
}

@MainActor private func devHoldQuitReports(_ tab: String, milliseconds: Int) -> Bool {
  guard SolaraCoreTestHooksAllowed(), devTabSleepScratchData(), (501...3000).contains(milliseconds),
    let native = NativeStore.shared, let url = native.bridge.store.state.tabs[tab]?.url,
    let window = NSApp.windows.first(where: { $0.isVisible }), let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window.windowNumber, context: nil, characters: "q", charactersIgnoringModifiers: "q",
      isARepeat: false, keyCode: 12
    ) else { return false }
  let store = native.bridge.store
  let hold: @Sendable () -> Bool = {
    let entered = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
      store.sequence {
        store.enqueuePageReport(id: tab, report: ["type": "restore", "themes": [
          ["tab": .string(tab), "page": .string(TabPageModel.pageKey(url)), "color": "#123abc"],
        ]])
        entered.signal()
        Thread.sleep(forTimeInterval: Double(milliseconds) / 1000)
      }
      store.sequence {}
    }
    return entered.wait(timeout: .now() + 1) == .success
  }
  let observer = NotificationCenter.default.addObserver(forName: Notification.Name("SolaraWillQuit"), object: nil, queue: nil) { _ in
    native.quitReportHold.withLock { $0 = hold }
  }
  defer { NotificationCenter.default.removeObserver(observer) }
  return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
}
#endif

private func devTabSleepScratchData() -> Bool {
  #if DEBUG
  guard let path = ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"], path.hasPrefix("/"), path != "/" else { return false }
  let marker = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().appendingPathComponent(".solara-probe-scratch")
  guard let values = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
  return values.isRegularFile == true && values.isSymbolicLink != true
  #else
  return false
  #endif
}

#if DEBUG

func debugSnapshotFailure() -> String? {
  let environment = ProcessInfo.processInfo.environment
  guard let folder = environment["SOLARA_DATA_DIR"], !folder.isEmpty else { return nil }
  let failure = environment["SOLARA_TEST_STORE_SNAPSHOT_FAIL"]
  return failure == "null" || failure == "invalid" ? failure : nil
}
#endif
