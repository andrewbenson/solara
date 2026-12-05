import AppKit
import ExpoModulesCore
import Foundation
import React
import SolaraCore
import SolaraEngine
import SolaraModel
import SolaraStore
import SolaraShell
import SolaraUI
import SolaraSyncAdapter

public class SettingsModule: Module {
  private let bookmarkProjectionFeed = NativeBookmarkProjectionFeed()
  private var bookmarkProjectionObserver: NSObjectProtocol?
  private var historyMigrationObserver: NSObjectProtocol?
  private var faviconObserver: NSObjectProtocol?
  private var bookmarkStateTask: Task<Void, Never>?
  public func definition() -> ModuleDefinition {
    Name("SolaraSettings")

    AsyncFunction("benchmarkImportBookmarks") { (path: String, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        guard !LaunchSwitches.shared.distribution, NativeImportWindow.drivable, ProcessInfo.processInfo.environment["AC_BENCH_BOOKMARKS"] == "1" else { return reply.resolve(0) }
        Task { @MainActor in reply.resolve(await NativeImportWindow.benchmarkImportBookmarks(path)) }
      }
    }.runOnQueue(.main)

    Events("onEngineBackChanged", "onPanePopoversChanged", "onPopupCountsChanged", "onPaneOverlayAnchorsChanged", "onBookmarkProjectionChanged", "onAppIntegrationPresentation", "onSettingsCall", "onBookmarkWriterState", "onFaviconInvalidated", "onHistoryMigrationEvaluated")

    OnCreate {
      NativeBookmarkLaunch.select()
      let projectionSink = SettingsEventSink(module: self)
      self.bookmarkProjectionObserver = NotificationCenter.default.addObserver(forName: NativeBookmarkOwner.projectionChanged, object: nil, queue: nil) { _ in
        projectionSink.module?.sendEvent("onBookmarkProjectionChanged", [:])
      }
      self.faviconObserver = NotificationCenter.default.addObserver(forName: FaviconLibrary.didInvalidate, object: nil, queue: nil) { _ in
        projectionSink.module?.sendEvent("onFaviconInvalidated", [:])
      }
      self.historyMigrationObserver = NotificationCenter.default.addObserver(forName: NativeLegacyHistoryMigration.didEvaluate, object: nil, queue: .main) { _ in
        projectionSink.module?.sendEvent("onHistoryMigrationEvaluated", [:])
      }
      _ = NativeLiveEngine.shared
      DispatchQueue.main.async { MainActor.assumeIsolated {
        NativeBookmarkLaunch.start()
        PairingAdapter.install()
        PictureInPictureAdapter.install()
        NativeMediaPreferences.start()
        NativeExtensionSearchEngines.start()
        NativeExtensionCatalog.start()
        NativeExtensionTabs.install()
        NativeExtensionSheets.install()
        NativeSelectionTools.popoversChanged = { values in
          projectionSink.module?.sendEvent("onPanePopoversChanged", ["values": values])
        }
        NativePaneOverlays.anchorDemandChanged = { values in
          projectionSink.module?.sendEvent("onPaneOverlayAnchorsChanged", ["values": values])
        }
        PanePrompts.popupCountsChanged = { counts in
          DispatchQueue.main.async { projectionSink.module?.sendEvent("onPopupCountsChanged", ["values": counts]) }
        }
        NativeEngineCommands.backChanged = {
          DispatchQueue.main.async {
            MainActor.assumeIsolated {
              NativeToolbarPresenter.refreshContributions()
              NativePaneOverlays.navigationChanged()
            }
            projectionSink.module?.sendEvent("onEngineBackChanged", [:])
          }
        }
        NativeEngineCommands.start()
        NativePageOpens.start()
        NativePeek.start()
        NativeSelectionTools.start()
        NativeSettingsWindow.install()
        NativeConfigNotifier.install()
        NativeTabPictures.install()
      } }
    }

    OnDestroy {
      if let observer = self.bookmarkProjectionObserver { NotificationCenter.default.removeObserver(observer) }
      self.bookmarkProjectionObserver = nil
      if let observer = self.faviconObserver { NotificationCenter.default.removeObserver(observer) }
      self.faviconObserver = nil
      if let observer = self.historyMigrationObserver { NotificationCenter.default.removeObserver(observer) }
      self.historyMigrationObserver = nil
    }

    AsyncFunction("faviconURI") { (page: String, source: String?, profileId: String, dark: Bool) async -> String? in
      await NativeHistoryCatalog.faviconURI(page: page, source: source, profileId: profileId, dark: dark)
    }

    Function("cachedFaviconURIs") { (tabIds: [String]) -> [String: String] in
      if Thread.isMainThread { return MainActor.assumeIsolated { NativeHistoryCatalog.cachedFaviconURIs(tabIds) } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { NativeHistoryCatalog.cachedFaviconURIs(tabIds) } }
    }


    Function("available") { () -> Bool in
      NativeSettingsWindow.enabled
    }

    AsyncFunction("engineCommand") { (tabId: String, action: String, options: String, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        let value = (try? JSONValue.parse(options))?.object ?? [:]
        NativeEngineCommands.request(tabId: tabId, action: action, options: value) { reply.resolve($0) }
      }
    }.runOnQueue(.main)

    Function("engineBackAvailable") { (tabId: String) -> Bool in
      guard NativeEngineCommands.mayHaveBack(tabId) else { return false }
      if Thread.isMainThread { return MainActor.assumeIsolated { NativeEngineCommands.hasBack(tabId) } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { NativeEngineCommands.hasBack(tabId) } }
    }

    Function("pageCommandReceipt") { (tabId: String) -> String? in
      onPageCommandMain {
        guard !NativeStoreHandle.frozen, let issuer = PageIssuer.shared,
          issuer.store === NativeStoreHandle.store else { return nil }
        return issuer.commandReceipt(tabId: tabId).map { "\(NativeStoreHandle.ownershipGeneration):\($0)" }
      }
    }

    AsyncFunction("pageNavigationEntries") { (tabId: String) async -> String in
      await readPageNavigationEntries(tabId)
    }

    #if DEBUG
    Function("pageTransferReceipt") { (tabId: String) -> String? in
      onPageCommandMain { () -> String? in
        guard !NativeStoreHandle.frozen, let issuer = PageIssuer.shared,
          issuer.store === NativeStoreHandle.store else { return nil }
        return issuer.transferReceipt(tabId: tabId).map { "\(NativeStoreHandle.ownershipGeneration):\($0)" }
      }
    }

    Function("pageMountReady") { (tabId: String, windowId: String, tag: Int?, transfer: String) -> Bool in
      onPageCommandMain {
        guard !NativeStoreHandle.frozen, let issuer = PageIssuer.shared, issuer.store === NativeStoreHandle.store,
          let window = WindowHost.contentView(windowId)?.window else { return false }
        return issuer.store.sequenceIfNeeded {
          guard issuer.store.state.tabs[tabId]?.windowId == windowId,
            issuer.store.state.activeTabId(windowId) == tabId,
            let binding = issuer.binding(tabId: tabId), issuer.isCurrent(binding),
            let receipt = issuer.transferReceipt(tabId: tabId), "\(NativeStoreHandle.ownershipGeneration):\(receipt)" == transfer,
            issuer.store.pageFacts(tabId)?.ready != nil,
            let physical = issuer.nativePage(binding) as? NSView, physical.window === window else { return false }
          if binding.host == .reactNative {
            guard let tag, (binding.owner as? NSView)?.reactTag?.intValue == tag else { return false }
          } else if tag != binding.nativeTag { return false }
          return issuer.isPlaced(binding, in: windowId, pooledWindow: TabPoolHost.shared.placedWindow(for: binding))
        }
      }
    }
    #endif

    Function("workspaceCommand") { (command: String, arg: String?, windowId: String?) -> Bool in
      if Thread.isMainThread { return MainActor.assumeIsolated { NativeWorkspaceCommands.perform(command, arg: arg, windowId: windowId) } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { NativeWorkspaceCommands.perform(command, arg: arg, windowId: windowId) } }
    }

    AsyncFunction("startWorkspaceWindows") { (focusedFirst: Bool) in
      MainActor.assumeIsolated {
        NativeLaunchScheduler.acceptWorkspaceLaunch()
        NativeWorkspaceWindows.start(focusedFirst: focusedFirst)
      }
    }.runOnQueue(.main)

    AsyncFunction("closeWorkspaceTab") { (tabId: String, successor: String?) -> Bool in
      MainActor.assumeIsolated { NativeWorkspaceCommands.closeWorkspaceTab(tabId, successor: successor) }
    }.runOnQueue(.main)

    AsyncFunction("requestProfileCreation") { (windowId: String?, name: String?, shareWith: String?, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        guard let store = WorkspaceWrites.store, let target = windowId ?? store.state.resolveWindowId(nil, excluding: store.memory.closingWindows)
        else { return reply.resolve(NSNull()) }
        NativeSidebarMenus.requestProfileCreation(windowId: target, store: store, presetName: name, presetShareWith: shareWith) { id in
          reply.resolve(id as Any? ?? NSNull())
        }
      }
    }.runOnQueue(.main)

    Function("openSplitPane") { (windowId: String, json: String) -> String? in
      guard let options = (try? JSONValue.parse(json))?.object else { return nil }
      if Thread.isMainThread { return MainActor.assumeIsolated { NativeSplitChrome.openPane(windowId: windowId, options: options) } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { NativeSplitChrome.openPane(windowId: windowId, options: options) } }
    }

    Function("openLinkInSplit") { (sourceTabId: String, url: String, adoptId: String?) in
      if Thread.isMainThread { return MainActor.assumeIsolated { NativeSplitChrome.openLink(sourceTabId: sourceTabId, url: url, adoptId: adoptId) } }
      DispatchQueue.main.sync { MainActor.assumeIsolated { NativeSplitChrome.openLink(sourceTabId: sourceTabId, url: url, adoptId: adoptId) } }
    }

    Function("presentStoreUnavailable") { (detail: String) -> Bool in
      if Thread.isMainThread { return MainActor.assumeIsolated { StoreUnavailableWindow.presentForInertJS(detail: detail) } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { StoreUnavailableWindow.presentForInertJS(detail: detail) } }
    }

    Function("setPreferredImportSource") { (browserId: String?) in
      ImportPreferredSource.shared.set(browserId)
    }

    Function("popupCounts") { () -> [String: Int] in
      PanePrompts.popupCounts()
    }

    Function("paneOverlayAnchors") { () -> [String: [String: [String]]] in
      NativePaneOverlays.anchorDemandSnapshot()
    }

    Function("panePopovers") { () -> [String: String] in
      if Thread.isMainThread { return MainActor.assumeIsolated { NativeSelectionTools.popoverSnapshot() } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { NativeSelectionTools.popoverSnapshot() } }
    }

    Function("setPanePopover") { (tabId: String, value: String?) -> [String: String] in
      if Thread.isMainThread { return MainActor.assumeIsolated { NativeSelectionTools.setPopover(tabId, value: value) } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { NativeSelectionTools.setPopover(tabId, value: value) } }
    }

    Function("servicesActive") { () -> Bool in
      NativeCliControl.active
    }

    AsyncFunction("replacePageField") { (tabId: String, query: String, replacement: String, all: Bool, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        guard let issuer = PageIssuer.shared, let binding = issuer.binding(tabId: tabId), issuer.isCurrent(binding) else {
          reply.resolve(["field": false, "count": 0]); return
        }
        issuer.issue(tabId: tabId, identity: binding.identity, command: .evaluate(FindEditingScript.replace(query: query, replacement: replacement, all: all))) { result in
          if case .success(let value) = result { reply.resolve(value.foundation) }
          else { reply.resolve(["field": false, "count": 0]) }
        }
      }
    }.runOnQueue(.main)

    AsyncFunction("startAppStartup") { (optionsJSON: String, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      let sink = SettingsEventSink(module: self)
      MainActor.assumeIsolated {
        guard let data = optionsJSON.data(using: .utf8),
          let options = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return reply.reject("ERR_APP_STARTUP", "invalid startup options") }
        if options["persistenceRefused"] as? Bool == false, options["safeMode"] as? Bool == false {
          NativeLiveEngine.shared.start()
        }
        reply.resolve(NativeAppStartup.shared.start(options) { event in
          sink.module?.sendEvent("onAppIntegrationPresentation", event)
        })
      }
    }.runOnQueue(.main)

    AsyncFunction("completeAppStartup") {
      MainActor.assumeIsolated { NativeAppStartup.shared.complete() }
    }.runOnQueue(.main)

    AsyncFunction("closeNewTabReleaseNotes") {
      MainActor.assumeIsolated { NativeNewTabNotices.shared.closePage() }
    }.runOnQueue(.main)

    AsyncFunction("cancelOnboardingReplay") { (requestId: String) in
      MainActor.assumeIsolated { NativeAppStartup.shared.cancelOnboardingReplay(requestId) }
    }.runOnQueue(.main)

    AsyncFunction("installCli") { (reason: String, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        guard NativeCliControl.active else { return reply.reject("ERR_SERVICES_OFF", "native services are off") }
        NativeCliControl.shared.install(reason: reason) { result in
          nonisolated(unsafe) let result = result
          reply.resolve(result)
        }
      }
    }.runOnQueue(.main)

    AsyncFunction("historyMigrationStatus") { () async -> [String: [String]] in
      await NativeLegacyHistoryMigration.status
    }

    AsyncFunction("startHistoryCatalog") { (profiles: [String], promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        Task { @MainActor in
          await NativeHistoryCatalog.start(engineProfiles: profiles)
          reply.resolve(nil)
        }
      }
    }.runOnQueue(.main)

    AsyncFunction("libraryCommand") { (kind: String, engineProfile: String, payload: [String: Any], promise: Promise) in
      nonisolated(unsafe) let reply = promise
      nonisolated(unsafe) let body = payload
      MainActor.assumeIsolated {
        Task { @MainActor in
          do {
            reply.resolve(try await NativeHistoryCatalog.command(kind: kind, engineProfile: engineProfile, payload: body))
          } catch {
            reply.reject("ERR_LIBRARY_COMMAND", String(describing: error))
          }
        }
      }
    }.runOnQueue(.main)

    #if DEBUG
    AsyncFunction("devFaviconLookup") { (page: String, engineProfile: String, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        Task { @MainActor in reply.resolve(await NativeHistoryCatalog.devFaviconLookup(page: page, engineProfile: engineProfile)) }
      }
    }.runOnQueue(.main)
    #endif

    #if DEBUG
    AsyncFunction("devBookmarksSnapshot") { (profile: String, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated { reply.resolve(NativeHistoryCatalog.bookmarksSnapshot(engineProfile: profile)) }
    }.runOnQueue(.main)
    #endif

    #if DEBUG
    AsyncFunction("devHistorySnapshot") { (profile: String, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated { reply.resolve(NativeHistoryCatalog.snapshot(engineProfile: profile)) }
    }.runOnQueue(.main)
    #endif

    AsyncFunction("navigate") { (pane: String?, profileId: String?, detail: String?) in
      MainActor.assumeIsolated { NativeSettingsWindow.navigate(pane: pane, profileId: profileId, detail: detail) }
    }.runOnQueue(.main)

    AsyncFunction("devImport") { (action: String, argument: String?, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        Task { @MainActor in
          let result = await NativeImportWindow.drive(action, argument)
          nonisolated(unsafe) let sendable = result
          reply.resolve(sendable)
        }
      }
    }.runOnQueue(.main)

    #if DEBUG
    AsyncFunction("devOnboarding") { (action: String, argument: String?) -> String in
      MainActor.assumeIsolated { NativeOnboarding.drive(action, argument) }
    }.runOnQueue(.main)

    AsyncFunction("devSettings") { (action: String, argument: String?) -> String in
      MainActor.assumeIsolated { SettingsDev.drive(action, argument) }
    }.runOnQueue(.main)

    AsyncFunction("devWindowCloseEcho") { (tabId: String) -> Bool in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed(), let issuer = PageIssuer.shared,
          let binding = issuer.binding(tabId: tabId), issuer.isCurrent(binding) else { return false }
        _ = issuer.reserveEvent(binding, name: "onWindowClose", payload: ["withWindow": false])
        return true
      }
    }.runOnQueue(.main)

    AsyncFunction("devCloseWarning") { (windowId: String, action: String) -> String? in
      MainActor.assumeIsolated { NativeWorkspaceCommands.devCloseWarning(windowId, action: action) }
    }.runOnQueue(.main)

    AsyncFunction("devBookmarkConfirmation") { (cancel: Bool) -> [[String: String]] in
      MainActor.assumeIsolated {
        NativeBookmarkCommands.cancelConfirmation = cancel
        return NativeBookmarkCommands.confirmations
      }
    }.runOnQueue(.main)
    #endif

    #if DEBUG
    AsyncFunction("devPausePinnedPageArrival") { (tabId: String, paused: Bool) -> Bool in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed() else { return false }
        NativePinnedPageCommands.pauseArrival(tabId, paused: paused)
        return true
      }
    }.runOnQueue(.main)

    AsyncFunction("devDelayPinnedPagePaint") { (windowId: String, milliseconds: Double) -> Bool in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed(), milliseconds.isFinite, (0...1_000).contains(milliseconds) else { return false }
        NativePinnedPageCommands.paintDelays[windowId] = milliseconds / 1_000
        return true
      }
    }.runOnQueue(.main)

    AsyncFunction("devEngineCommands") { (choice: String) -> Int in
      MainActor.assumeIsolated {
        NativeEngineCommands.consent = choice == "cancel" ? false : choice == "confirm" ? true : nil
        return NativeEngineCommands.confirmations
      }
    }.runOnQueue(.main)

    AsyncFunction("devBrowserServiceCommands") { (action: String, urls: [String]) -> [String] in
      MainActor.assumeIsolated { NativeBrowserServiceCommands.probe(action, urls: urls) }
    }.runOnQueue(.main)
    #endif

    #if DEBUG
    AsyncFunction("devLinkCommands") { (action: String) -> [String] in
      MainActor.assumeIsolated { NativeLinkCommands.probe(action) }
    }.runOnQueue(.main)
    #endif

    AsyncFunction("devPageCommands") { () -> [String: Any] in
      #if DEBUG
      let external = MainActor.assumeIsolated { NativeWorkspaceCommands.lastExternal }
      let delays = MainActor.assumeIsolated { NativeWorkspaceCommands.findFocusDelays }
      let expiries = MainActor.assumeIsolated { NativeWorkspaceCommands.findFocusExpiries }
      return ["debug": true, "lastExternal": external ?? NSNull(), "findFocusDelays": delays, "findFocusExpiries": expiries]
      #else
      return [:]
      #endif
    }.runOnQueue(.main)

    AsyncFunction("devBugReport") { (action: String, argument: String?) -> String in
      #if DEBUG
      return MainActor.assumeIsolated { NativeBugReport.shared.drive(action, argument) }
      #else
      return #"{"error":"DEV builds only"}"#
      #endif
    }.runOnQueue(.main)

    #if DEBUG
    AsyncFunction("devSettingsWrites") { (action: String, argument: String?, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        Task { @MainActor in reply.resolve(await SettingsWritesDev.drive(action, argument)) }
      }
    }.runOnQueue(.main)

    AsyncFunction("devHooks") { (action: String, argument: String?) -> String in
      MainActor.assumeIsolated {
        guard SolaraCoreHost.testBuild, ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"] != nil else { return #"{"error":"test instances only"}"# }
        let result = NativeHooks.shared.dev(action, argument)
        let data = (try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
      }
    }.runOnQueue(.main)

    AsyncFunction("devSettingsSwitch") { (pane: String, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated { SettingsDev.switchPane(pane) { reply.resolve($0) } }
    }.runOnQueue(.main)

    #endif

    AsyncFunction("devTimings") { () -> String in
      MainActor.assumeIsolated { SettingsTimings.takeJSON() }
    }.runOnQueue(.main)

    AsyncFunction("focusSearch") {
      MainActor.assumeIsolated { NativeSettingsWindow.focusSearch() }
    }.runOnQueue(.main)

    AsyncFunction("reply") { (id: Int, resultJSON: String?, error: String?) in
      MainActor.assumeIsolated { SettingsJS.shared.reply(id, resultJSON: resultJSON, error: error) }
    }.runOnQueue(.main)

    #if DEBUG
    AsyncFunction("devBookmarkFault") { (input: String, promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        Task { @MainActor in
          do { reply.resolve(try await NativeBookmarkFaults.command(input)) }
          catch { reply.reject("ERR_BOOKMARK_FAULT", String(describing: error)) }
        }
      }
    }.runOnQueue(.main)
    #endif

    Function("bookmarkWriterAPIVersion") { () -> Int in 5 }

    AsyncFunction("flushBookmarkJournal") { () async throws -> Bool in
      try await NativeBookmarkOwner.flushJournalForQuit()
      return true
    }

    Function("cancelBookmarkQuit") { () in
      NativeBookmarkOwner.cancelJournalQuit()
    }

    Function("bookmarkWriterState") { () -> [String: Any] in
      NativeBookmarkLaunch.select()
      return NativeBookmarkWriter.state()
    }

    Function("bookmarkProjection") { () throws -> String in
      try NativeBookmarkWriter.bridge { try NativeBookmarkWriter.projection() }
    }

    Function("bookmarkProjectionDelta") { [feed = bookmarkProjectionFeed] (token: String?) throws -> String in
      try NativeBookmarkWriter.bridge { try feed.read(token: token) }
    }

    AsyncFunction("reloadBookmarkProjection") { (promise: Promise) in
      nonisolated(unsafe) let reply = promise
      MainActor.assumeIsolated {
        Task { @MainActor in
          do {
            try await NativeBookmarkLaunch.ensureReady()
            guard let owner = NativeBookmarkOwner.current else { throw BookmarkWriterError.notOwned }
            let projection = try owner.projection()
            for engine in (projection["views"]?.object ?? [:]).keys {
              guard NativeBookmarkOwner.current === owner else { throw BookmarkWriterError.staleBinding }
              await NativeHistoryCatalog.catalog.reloadBookmarks(engineProfile: engine)
            }
            reply.resolve(nil)
          } catch { reply.reject("ERR_BOOKMARK_PROJECTION", String(describing: error)) }
        }
      }
    }.runOnQueue(.main)

    Function("bookmarkWriterBinding") { (profileId: String) throws -> [String: Any] in
      try NativeBookmarkWriter.bridge { try NativeBookmarkWriter.binding(profile: profileId) }
    }

    Function("bookmarkWriterSnapshot") { (profileId: String) throws -> [String: Any] in
      try NativeBookmarkWriter.bridge { try NativeBookmarkWriter.snapshot(profile: profileId) }
    }

    Function("acknowledgeBookmarkReceipt") { (profileId: String, engine: String, generation: String, requestId: String) throws -> Bool in
      try NativeBookmarkWriter.bridge { try NativeBookmarkWriter.acknowledgeReceipt(profile: profileId, engine: engine, generation: generation, requestID: requestId) }
    }

    AsyncFunction("ackBookmarkFacts") { (profileId: String, engine: String, recordsJSON: String, generation: String) async throws -> Bool in
      try await NativeBookmarkWriter.bridge { try await NativeBookmarkWriter.ackBookmarkFacts(profile: profileId, engine: engine, recordsJSON: recordsJSON, generation: generation) }
    }

    AsyncFunction("observeBookmarkRecords") { (profileId: String, engine: String, recordsJSON: String, generation: String) async throws -> Bool in
      try await NativeBookmarkWriter.bridge { try await NativeBookmarkWriter.observeBookmarkRecords(profile: profileId, engine: engine, recordsJSON: recordsJSON, generation: generation) }
    }

    AsyncFunction("ackBookmarkFactsForLink") { (profileId: String, engine: String, recordsJSON: String, link: String, generation: String) async throws -> Bool in
      try await NativeBookmarkWriter.bridge { try await NativeBookmarkWriter.ackBookmarkFacts(profile: profileId, engine: engine, recordsJSON: recordsJSON, link: link, generation: generation) }
    }

    AsyncFunction("observeBookmarkRecordsForLink") { (profileId: String, engine: String, recordsJSON: String, link: String, generation: String) async throws -> Bool in
      try await NativeBookmarkWriter.bridge { try await NativeBookmarkWriter.observeBookmarkRecords(profile: profileId, engine: engine, recordsJSON: recordsJSON, link: link, generation: generation) }
    }

    AsyncFunction("clearBookmarkFacts") { (profileId: String, engine: String, recordsJSON: String, generation: String) async throws -> Bool in
      try await NativeBookmarkWriter.bridge { try await NativeBookmarkWriter.clearBookmarkFacts(profile: profileId, engine: engine, recordsJSON: recordsJSON, generation: generation) }
    }

    AsyncFunction("setBookmarkSyncLinks") { (linksJSON: String) async throws -> Bool in
      try await NativeBookmarkWriter.bridge { try await NativeBookmarkWriter.setBookmarkSyncLinks(linksJSON: linksJSON) }
    }

    AsyncFunction("submitBookmarkCommands") { (profileId: String, mutationsJSON: String, engine: String, generation: String, requestId: String?) async throws -> [String: Any] in
      try await NativeBookmarkWriter.bridge { try await NativeBookmarkWriter.submit(profile: profileId, mutationsJSON: mutationsJSON, engine: engine, generation: generation, requestID: requestId, includeDocument: false) }
    }

    AsyncFunction("submitBookmarkMutations") { (profileId: String, mutationsJSON: String, engine: String, generation: String, requestId: String?) async throws -> [String: Any] in
      try await NativeBookmarkWriter.bridge { try await NativeBookmarkWriter.submit(profile: profileId, mutationsJSON: mutationsJSON, engine: engine, generation: generation, requestID: requestId) }
    }

    AsyncFunction("replaceBookmarkDocument") { (profileId: String, documentJSON: String, expectedRevision: String, engine: String, generation: String, requestId: String?) async throws -> [String: Any] in
      try await NativeBookmarkWriter.bridge { try await NativeBookmarkWriter.replace(profile: profileId, documentJSON: documentJSON, expectedRevision: expectedRevision, engine: engine, generation: generation, requestID: requestId) }
    }

    AsyncFunction("replaceBookmarkDocumentWithRecords") { (profileId: String, documentJSON: String, expectedRevision: String, engine: String, generation: String, requestId: String?, recordsJSON: String, link: String) async throws -> [String: Any] in
      try await NativeBookmarkWriter.bridge { try await NativeBookmarkWriter.replace(profile: profileId, documentJSON: documentJSON, expectedRevision: expectedRevision, engine: engine, generation: generation, requestID: requestId, recordsJSON: recordsJSON, link: link) }
    }

    AsyncFunction("publish") { (topic: String, json: String) in
      MainActor.assumeIsolated { SettingsJS.shared.publish(topic, json: json) }
    }.runOnQueue(.main)

    OnStartObserving {
      let sink = SettingsEventSink(module: self)
      self.bookmarkStateTask?.cancel()
      self.bookmarkStateTask = Task {
        for await _ in NativeBookmarkOwner.ownershipStates() {
          if Task.isCancelled { return }
          sink.module?.sendEvent("onBookmarkWriterState", NativeBookmarkWriter.state())
        }
      }
    }

    OnStartObserving("onSettingsCall") {
      let sink = SettingsEventSink(module: self)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          SettingsJS.shared.send = { id, name, args in
            sink.module?.sendEvent("onSettingsCall", ["id": id, "name": name, "args": args])
          }
        }
      }
    }

    OnStopObserving {
      self.bookmarkStateTask?.cancel()
      self.bookmarkStateTask = nil
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          NativeAppStartup.shared.disconnect()
        }
      }
    }

    OnStopObserving("onSettingsCall") {
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          SettingsJS.shared.send = nil
          SettingsJS.shared.failAll("JS stopped listening for Settings calls")
        }
      }
    }
  }
}

extension NativeBookmarkWriter {
  static func bridge<T>(_ operation: () async throws -> T) async throws -> T {
    do { return try await operation() }
    catch let error as BookmarkWriterError {
      throw Exception(name: "BookmarkWriterError", description: error.description, code: error.code)
    }
  }

  static func bridge<T>(_ body: () throws -> T) throws -> T {
    do { return try body() }
    catch let error as BookmarkWriterError {
      throw Exception(name: "BookmarkWriterError", description: error.description, code: error.code)
    }
  }
}

final class SettingsEventSink: @unchecked Sendable {
  weak var module: SettingsModule?

  init(module: SettingsModule) {
    self.module = module
  }
}

@MainActor private func readPageNavigationEntries(_ tabId: String) async -> String {
  await withCheckedContinuation { reply in
    NativeWorkspaceCommands.readHistory(tabId) { entries in
      reply.resume(returning: JSONValue.array(entries).text())
    }
  }
}

private func onPageCommandMain<T: Sendable>(_ work: @MainActor () -> T) -> T {
  if Thread.isMainThread { return MainActor.assumeIsolated { work() } }
  return DispatchQueue.main.sync { MainActor.assumeIsolated { work() } }
}
