import AppKit
import SolaraCore
import SolaraModel
import SolaraStore

@MainActor
enum NativeDownloadReceiver {
  private static let launchTime = (NSRunningApplication.current.launchDate ?? Date()).timeIntervalSince1970 * 1000
  private static var lifecycle: Int?
  private static weak var observed: Store?
  private static var subscription: Int?
  private static var replays: [String: Task<Void, Never>] = [:]

  static func start() {
    guard lifecycle == nil else { return }
    _ = launchTime
    NativeDownloadEngine.setStoreReceiver { payload in changed(payload) }
    SolaraCoreEngineBridge.observe("downloads.removed") { payload in
      guard let id = payload["id"] as? String, let profile = payload["profile"] as? String else { return }
      MainActor.assumeIsolated {
        guard let store = currentStore else { return }
        _ = try? store.transact { session in
          if let row = session.state.downloads.first(where: { $0.id == id }), !(row.profile ?? "").jsEquals(profile) { return }
          session.removeDownload(id)
        }
      }
    }
    NotificationCenter.default.addObserver(forName: SolaraCoreHost.profileDidLoad, object: nil, queue: .main) { note in
      guard let profile = note.userInfo?["profile"] as? String else { return }
      MainActor.assumeIsolated {
        replays.removeValue(forKey: profile)?.cancel()
        refresh()
      }
    }
    lifecycle = NativeStoreHandle.subscribeLifecycle {
      let store = currentStore
      guard observed !== store else { return }
      if let subscription { observed?.unsubscribe(subscription) }
      for replay in replays.values { replay.cancel() }
      replays.removeAll()
      observed = store
      subscription = store?.subscribe { commit in
        guard !commit.changes.windows.isEmpty || !commit.changes.profiles.isEmpty else { return }
        DispatchQueue.main.async { refresh() }
      }
      refresh()
    }
  }

  static func cleanRestoredStaging(store: Store, isCurrent: () -> Bool) {
    let restored = store.displayState.downloads.filter { !$0.isPrivate && $0.json["stagingId"]?.string != nil }
    for download in restored {
      guard isCurrent(), currentStore === store, let staging = download.leftStaging,
        WebKitStartup.removeDownloadStaging(staging.path, uuid: staging.uuid, folder: staging.folder) else { continue }
      _ = try? store.transact { session in
        guard let current = session.state.downloads.first(where: { $0.id == download.id }), !current.isPrivate,
          let pending = current.leftStaging, pending == staging else { return }
        session.upsertDownload(current.withoutStaging(), present: false)
      }
    }
  }

  private static var currentStore: Store? {
    guard NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen else { return nil }
    return NativeStoreHandle.store
  }

  private static func activeProfiles(_ state: BrowserState) -> Set<String> {
    Set(state.windows.values.map { state.privateSession($0.profileId) ?? state.engineProfile($0.profileId) })
  }

  private static func refresh() {
    guard let store = currentStore, store === observed else { return }
    let active = activeProfiles(store.state)
    for profile in Set(replays.keys).subtracting(active) {
      replays.removeValue(forKey: profile)?.cancel()
    }
    for profile in active where replays[profile] == nil && SolaraCoreHost.isProfileLoaded(profile) {
      replays[profile] = Task { @MainActor [weak store] in
        for delay in [0, 150, 500, 1500, 4000, 10000, 25000] {
          do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
          guard let store, store === currentStore, activeProfiles(store.state).contains(profile),
            SolaraCoreHost.isProfileLoaded(profile) else { return }
          let rows: [Download] = await withCheckedContinuation { continuation in
            SolaraCoreServices.listDownloads(profile: profile) { payload in
              continuation.resume(returning: payload.compactMap(decode))
            }
          }
          guard !Task.isCancelled, store === currentStore, activeProfiles(store.state).contains(profile) else { return }
          var pending = false
          _ = try? store.transact { session in
            guard activeProfiles(session.state).contains(profile) else { return }
            pending = session.reconcileEngineDownloads(rows, profile: profile, launchTime: launchTime)
          }
          if !pending { return }
        }
      }
    }
  }

  private static func changed(_ payload: [String: Any]) {
    guard let store = currentStore, let download = decode(payload), !download.id.isEmpty else { return }
    let replay = download.startTime.map { $0 < launchTime } ?? false
    store.sequence {
      let silent = replay && !store.state.downloads.contains { $0.id == download.id }
      let commands = silent ? [] : [Command("upsertDownload", [.object(download.json)])]
      _ = try? store.transact(commands: commands) {
        $0.receiveDownload(download, replay: replay)
      }
    }
  }

  nonisolated private static func decode(_ payload: [String: Any]) -> Download? {
    guard let data = try? JSONSerialization.data(withJSONObject: payload),
      let object = (try? JSONValue.parse(data))?.object else { return nil }
    return Download(json: object)
  }
}
