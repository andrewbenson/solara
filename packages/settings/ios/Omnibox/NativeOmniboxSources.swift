import Foundation
import SolaraStore
import SolaraUI

@MainActor
enum NativeOmniboxSources {
  static let shared = OmniboxWorkspaceFeed(
    sources: .shared,
    ownsWorkspace: { NativeStoreHandle.ownsWorkspace },
    resolve: { NativeStoreHandle.store },
    bookmarked: { NativeBookmarkCommands.isBookmarked($0, windowId: $1) },
    commandShortcuts: { CommandShortcutSnapshot(resolvedHints: ShortcutsAdapter.hints) })
}
