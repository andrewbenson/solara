import AppKit
import Foundation
import SolaraCore
import SolaraEngine
import SolaraModel
import SolaraStore
import SolaraShell
import SolaraUI
import SolaraSyncAdapter

@MainActor
enum SettingsLaunch {

  static func prepare() {
    NativeBookmarkLaunch.select()
    _ = NativeLiveEngine.shared
  }

  static func install() {
    NativeBookmarkLaunch.start()
    PictureInPictureAdapter.install()
    NativeMediaPreferences.start()
    NativeExtensionSearchEngines.start()
    NativeExtensionCatalog.start()
    NativeExtensionTabs.install()
    NativeExtensionSheets.install()
    NativeEngineCommands.backChanged = {
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          NativeToolbarPresenter.refreshContributions()
          NativePaneOverlays.navigationChanged()
        }
      }
    }
    NativeEngineCommands.start()
    NativePageOpens.start()
    NativePeek.start()
    NativeSelectionTools.start()
    NativeSettingsWindow.install()
    NativeConfigNotifier.install()
    NativeTabPictures.install()
  }
}
