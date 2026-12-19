import AppKit
import CryptoKit
import os
import SolaraCore
import SolaraShell
#if !SOLARA_NATIVE_ONLY
import ExpoModulesCore
#endif
import SolaraImportAdapter
import SolaraModel
import SolaraStore
import SolaraSync
import SolaraSyncCore

private struct SyncAccessError: LocalizedError, CustomStringConvertible {
  let name: String
  let description: String
  var errorDescription: String? { description }
}

public final class SyncDriver {
  private init() {}

  public static var nativeInstallationEnabled: Bool { NativeSyncSelection.enabled }

  @MainActor fileprivate private(set) static var driverOwner: SyncDriver?
  @MainActor private static var driverStoreObserver: Int?
  @MainActor private static var driverClaimed: Bool?
  @MainActor private static var driverWaiters: [CheckedContinuation<Bool, Never>] = []
  @MainActor private var isDriver: Bool { Self.driverOwner === self }
  private let state = KeyState.shared
  private static let owner = DeviceOwnerCheck()
  private let creation = SyncCreationAdmission.shared
  static let work = DispatchQueue(label: "solara.sync", qos: .utility)
  fileprivate static let stopWork = DispatchQueue(label: "solara.sync.stop", qos: .utility)
  fileprivate static let sealed = SealedPasswords()
  @MainActor private static var pairingAdmission: UUID?
  static let events = ModuleEvents()
  @MainActor private static var prepared = false

  @MainActor public static func prepareAtLaunch() {
    guard !prepared, ReactNativeLaunch.startsThisLaunch || driverOwner != nil else { return }
    prepared = true
    let pairing = PairingServices.shared
    let events = events
    pairing.onRequest = {
      events.send("pairingInstallationReady", [:])
      Task { @MainActor in await driverOwner?.resumeDriver() }
    }
    pairing.onKeyAvailable = { account, entropy in KeyState.shared.set(entropy, account: account) }
    pairing.bootstrap(dataDirectory: pairingDataDirectory, defaultFolder: legacySyncFolder, keys: pairingKeyStore,
                      safeMode: { SolaraCoreHost.safeMode }, legacyAcknowledgements: false,
                      pairingFolder: { path in
                        let locations = syncLocations()
                        let selected = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
                        if let container = locations.container, selected.path == container.path,
                          !locations.discoverableMovedChains.isEmpty {
                          return locations.legacy
                        }
                        return selected
                      }, containerForLegacy: { folder, cid in
                        let locations = syncLocations()
                        guard locations.isLegacy(folder), locations.discoverableMovedChains.contains(cid) else { return nil }
                        return locations.container
                      }, movedFolder: { path, entropy in
                        let locations = syncLocations()
                        guard locations.isLegacy(URL(fileURLWithPath: path)),
                          (try? makeFolderMove(locations, entropy: entropy).route()) == .container else { return nil }
                        return locations.container
                      })
    work.async { removeTemporaryKits() }
  }

  @MainActor public static func installAtLaunch() {
    if ReactNativeLaunch.startsThisLaunch { installPairingAdmission() }
    startNativeSync()
  }

  @MainActor private static func installPairingAdmission() {
    let pairing = PairingServices.shared
    if pairingAdmission == nil { pairingAdmission = LaunchAdmission.observe { pairing.setPeriodicAdmitted($0) } }
  }

  @MainActor fileprivate private(set) var syncSession: SyncSession?
  @MainActor private var nativePreferencePermit: NativeSyncPermit?
  @MainActor private var nativeLifecyclePermit: NativeSyncPermit?
  @MainActor private var nativeLifecycleBusy: Bool { nativeLifecyclePermit != nil }
  @MainActor private var settingsStopping = false
  private let stopTeardown = DispatchGroup()
  @MainActor private var nativeReadyTransaction: String?
  @MainActor private static var activeSyncSession: SyncSession?
  private static let deletionQueue = DispatchQueue(label: "solara.sync.delete", qos: .utility, attributes: .concurrent)
  @MainActor private static var deletingNotices: [String: NativeSyncPermit] = [:]
  @MainActor private static var checkedLegacyNotices = Set<String>()
  private static let recordingDeleteTargets = OSAllocatedUnfairLock(initialState: Set<String>())
  @MainActor private static var syncStoreAvailable: () -> Bool = { false }
  @MainActor private static var syncStoreFence: () -> (@Sendable () -> Bool)? = { nil }
  @MainActor private static var nativeSyncStore: () -> Store? = { nil }
  @MainActor private static var nativeSyncServices: NativeSyncServices?
  @MainActor private static weak var presentationOwner: SyncDriver?
  @MainActor private static var presentationStreams: [UUID: AsyncStream<String>.Continuation] = [:]
  @MainActor private static var presentationJSON = "{}"
  @MainActor public private(set) static var presentation: [String: Any]?
  @MainActor public static var nativeDriverAttached: Bool { driverOwner != nil }
  @MainActor public private(set) static var damagedStateRepair: NativeSyncDamagedStateRepair = .none
  @MainActor private var presentedInstallation = UUID().uuidString
  @MainActor private var presentedDevice: String?
  @MainActor private var presentedGeneration: Int?

  @MainActor public static func settingsInstallation(_ id: String) -> (generation: Int, device: String)? {
    guard let owner = presentationOwner, presentation?["enabled"] as? Bool == true,
          presentation?["installation"] as? String == id, let generation = owner.presentedGeneration,
          let device = owner.presentedDevice, id == owner.presentedInstallation else { return nil }
    return (generation, device)
  }

  @MainActor public static func presentationUpdates() -> AsyncStream<String> {
    let id = UUID()
    let (stream, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
    presentationStreams[id] = continuation
    continuation.yield(presentationJSON)
    continuation.onTermination = { _ in
      Task { @MainActor in presentationStreams[id] = nil }
    }
    return stream
  }

  @MainActor private static func publishPresentation(_ fields: [String: Any]?) {
    var fields = fields
    let notices = fields == nil ? [] : currentDeleteNotices()
    fields?["syncDeleteNotices"] = notices.map { notice -> [String: Any] in
      var row: [String: Any] = ["id": notice.id, "folder": notice.target.folder, "deleting": (deletingNotices[notice.id] != nil)]
      row["error"] = deleteReceipt(notice.id)?["error"]
      row["attempted"] = notice.legacy || deleteReceipt(notice.id) != nil
      return row
    }
    for notice in notices where notice.legacy { verifyLegacyDeletion(notice) }
    guard let encoded = try? JSONSerialization.data(withJSONObject: fields ?? [:], options: [.sortedKeys]),
          let json = String(data: encoded, encoding: .utf8), json != presentationJSON else { return }
    presentation = fields
    presentationJSON = json
    for continuation in presentationStreams.values { continuation.yield(json) }
  }

  @MainActor fileprivate static func publishPresentation(_ json: String, from source: AnyObject) {
    guard let owner = presentationOwner, owner === source,
          var fields = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
          let generation = fields.removeValue(forKey: "generation") as? Int else { return }
    let device = fields.removeValue(forKey: "deviceId") as? String
    if device != owner.presentedDevice || generation != owner.presentedGeneration {
      owner.presentedInstallation = UUID().uuidString
      owner.presentedDevice = device
      owner.presentedGeneration = generation
    }
    fields["installation"] = owner.presentedInstallation
    Self.publishPresentation(fields)
  }

  @MainActor private static var syncWorkspaceCheckpoint: () -> (@Sendable () -> Bool)? = { nil }

  @MainActor public static func bindSyncStore(
    available: @escaping () -> Bool, storeFence: @escaping () -> (@Sendable () -> Bool)?,
    checkpoint: @escaping () -> (@Sendable () -> Bool)?
  ) {
    syncStoreAvailable = available
    syncStoreFence = storeFence
    syncWorkspaceCheckpoint = checkpoint
  }

  @MainActor public static func bindNativeSyncAdapters(
    store: @escaping () -> Store?, history: NativeSyncHistoryServices,
    engineLoaded: @escaping @MainActor @Sendable (String) -> Bool,
    refreshExtensions: @escaping @MainActor @Sendable (String) -> Void
  ) {
    nativeSyncStore = store
    nativeSyncServices = NativeSyncServices(history: history, engineLoaded: engineLoaded, refreshExtensions: refreshExtensions)
  }

  @MainActor func makeNativeCycleHost(
    device: String, ledgerPrefix: String, forced: Bool, memory: NativeSyncAdapterMemory,
    intents: NativeExtensionIntents, ownerAdmitted: @escaping @Sendable () -> Bool, durableApply: any SyncDurableApply
  ) -> NativeSyncCycleHost? {
    guard Self.nativeInstallationEnabled, isDriver,
      let session = syncSession, Self.activeSyncSession === session, session.ownsSync, Self.syncStoreAvailable(),
      let store = Self.nativeSyncStore(), let services = Self.nativeSyncServices, let storeFence = Self.syncStoreFence(),
      let installation = state.admittedKey(for: device),
      let directory = try? PairingDurableStore.canonical(DocumentStore.directoryURL()) else { return nil }
    let sealedPasswords = Self.sealed.latched
    return NativeSyncCycleHost(
      store: store, services: services, directory: directory, keys: SyncKeys(entropy: installation.entropy), sealedPasswords: sealedPasswords,
      forced: forced, ledgerPrefix: ledgerPrefix, memory: memory, intents: intents,
      admitted: { storeFence() && installation.admitted() && Self.sealed.latched == sealedPasswords && ownerAdmitted() },
      durableApply: durableApply, checkpointWorkspace: { Self.syncWorkspaceCheckpoint()?() == true })
  }

  fileprivate static func disclose<T>(on queue: DispatchQueue, complete: @escaping (Result<T?, Error>) -> Void,
                                  _ reveal: @escaping ([String]) throws -> T?) {
    guard !SolaraCoreHost.safeMode, KeyState.shared.entropy != nil else { return complete(.success(nil)) }
    Self.owner.disclose(reason: "show your sync recovery phrase", current: { KeyState.shared.entropy }) { entropy in
      queue.async {
        guard let entropy, KeyState.shared.entropy == entropy else { return complete(.success(nil)) }
        complete(Result { try reveal(RecoveryPhrase.words(for: entropy)) })
      }
    }
  }

  public static func folderDetails(_ path: String?, joining: Bool = false) -> [String: Any] {
    let locations = syncLocations()
    let defaultFolder = locations.defaultFolder
    let url = path.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL } ?? (joining ? locations.joiningFolder : defaultFolder)
    let container = locations.container?.path == url.path
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    return [
      "path": url.path,
      "defaultPath": defaultFolder.path,
      "iCloudAvailable": Self.testFolder != nil || locations.container != nil || (Self.dataDirectory == nil && SyncFolder.iCloudDriveAvailable),
      "inICloud": container || (Self.dataDirectory == nil && SyncFolder.isInICloudDrive(url)),
      "container": container,
      "containerUnsupported": Self.dataDirectory == nil && Self.testFolder == nil && Self.syncContainerIdentifier == nil,
      "exists": exists,
      "writable": exists && FileManager.default.isWritableFile(atPath: url.path),
      "hasSyncData": container ? !locations.discoverableContainerChains.isEmpty :
        exists && (SyncFolder.hasSyncData(url) || (locations.isLegacy(url) && !locations.discoverableMovedChains.isEmpty)),
    ]
  }

  public static func folderDetailsForSettings(_ path: String?, joining: Bool = false) async -> [String: Any] {
    await withCheckedContinuation { continuation in
      work.async { continuation.resume(returning: folderDetails(path, joining: joining)) }
    }
  }

  fileprivate static func pickFolder(_ current: String?, complete: @escaping (String?) -> Void) {
    PairingServices.shared.invalidate("folder")
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Use Folder"
    panel.message = "Choose a folder that syncs between your Macs, like one in iCloud Drive or Dropbox, or on a NAS or USB drive."
    if let current { panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true) }
    panel.begin { response in
      complete(response == .OK ? panel.url?.path : nil)
    }
  }

  @MainActor public static func chooseSyncFolder() async -> String? {
    guard let current = settingsOwner, let admitted = current.nativeInstallationFence() else { return nil }
    let before = try? NativeSyncInstallationDocument()
    guard let before else { return nil }
    let picked = await withCheckedContinuation { continuation in
      pickFolder(before.folder) { continuation.resume(returning: $0) }
    }
    guard let picked, settingsOwner === current, admitted(), !current.nativeLifecycleBusy,
          !Task.isCancelled else { return nil }
    do {
      var document = try NativeSyncInstallationDocument()
      guard before.device == document.device, before.enabled == document.enabled, before.folder == document.folder else { return nil }
      if !document.enabled {
        if document.fields.isEmpty { document.fields = NativeSyncInstallationDocument.fresh(types: nil) }
        document.fields["folder"] = .string(picked)
        document.fields["stopCleanupPrior"] = nil
        document.fields["customSyncFolder"] = true
        try document.save(admitted: admitted)
        current.installationChanged()
      }
      PairingServices.shared.selectFolder(picked)
      return picked
    } catch { return nil }
  }

  @MainActor public static func inspectSyncCreation(_ folder: String) async -> (id: String, folder: String, candidates: [String], completeness: String) {
    return await withCheckedContinuation { continuation in
      work.async {
        SyncCreationAdmission.shared.discover(folder: URL(fileURLWithPath: folder, isDirectory: true)) { result in
          continuation.resume(returning: (result.id, result.folder, result.candidates, result.completeness))
        }
      }
    }
  }

  @MainActor public static func recoveryWordsFromSettings() async -> [String]? {
    await withCheckedContinuation { continuation in
      disclose(on: work, complete: { continuation.resume(returning: try? $0.get()) }) { $0 }
    }
  }

  @MainActor public static func recoveryQRFromSettings() async -> Data? {
    await withCheckedContinuation { continuation in
      disclose(on: work, complete: { continuation.resume(returning: try? $0.get()) }, recoveryPNG)
    }
  }

  fileprivate static func recoveryPNG(_ words: [String]) -> Data? {
    RecoveryKit.qrCode(words: words).flatMap(RecoveryKit.png)
  }

  @MainActor public static func phraseUnavailableFromSettings() -> String? { DeviceOwnerCheck.unavailable()?.rawValue }

  @MainActor public static func recoveryPreviewFromSettings(width: Double) -> Data? {
    guard (try? words()) != nil else { return nil }
    return preview(width: CGFloat(width))
  }

  @MainActor public static func saveRecoveryKitFromSettings(_ format: String) async -> String? {
    await withCheckedContinuation { continuation in
      saveKit(format) { continuation.resume(returning: try? $0.get()) }
    }
  }

  @MainActor public static func copyRecoveryKitFromSettings() { copyKit { _ in } }
  @MainActor public static func shareRecoveryKitFromSettings() { shareKit { _ in } }
  @MainActor public static func copyRecoveryPhraseFromSettings() { copyPhrase { _ in } }

  fileprivate static func saveKit(_ format: String, complete: @escaping (Result<String?, Error>) -> Void) {
    guard !SolaraCoreHost.safeMode else { return complete(.success(nil)) }
    guard (try? Self.words()) != nil else { return complete(.success(nil)) }
    let panel = NSSavePanel()
    let text = format == "text"
    panel.nameFieldStringValue = text ? RecoveryKit.textName : RecoveryKit.pdfName
    panel.allowedContentTypes = [text ? .plainText : .pdf]
    panel.canCreateDirectories = true
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return complete(.success(nil)) }
      Self.disclose(on: .main, complete: complete) { words -> String? in
        try Self.kit(words, text: text).write(to: url, options: [.atomic])
        return url.path
      }
    }
  }

  fileprivate static func copyKit(complete: @escaping (Result<Bool?, Error>) -> Void) {
    Self.disclose(on: .main, complete: complete) { words -> Bool in
      let url = try Self.temporaryKit(words)
      NSPasteboard.general.clearContents()
      NSPasteboard.general.writeObjects([url as NSURL])
      return true
    }
  }

  fileprivate static func shareKit(complete: @escaping (Result<Bool?, Error>) -> Void) {
    Self.disclose(on: .main, complete: complete) { words -> Bool in
      let presenting = NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && $0.attachedSheet != nil }?.attachedSheet
        ?? NSApp.windows.first { $0.isVisible && $0.title == "Settings" } ?? NSApp.windows.first(where: \.isVisible)
      guard let window = presenting, let view = window.contentView else { return false }
      let url = try Self.temporaryKit(words)
      let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
      NSSharingServicePicker(items: [url]).show(relativeTo: NSRect(origin: point, size: .zero), of: view, preferredEdge: .minY)
      return true
    }
  }

  fileprivate static func copyPhrase(complete: @escaping (Result<Bool?, Error>) -> Void) {
    Self.disclose(on: .main, complete: complete) { words -> Bool in
      let pasteboard = NSPasteboard.general
      pasteboard.clearContents()
      pasteboard.declareTypes([.string, NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")], owner: nil)
      pasteboard.setString(words.joined(separator: " "), forType: .string)
      pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
      return true
    }
  }

  public static func revealSyncFolder(_ path: String) {
    if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" { return NSLog("[sync] background instance, not revealing %@", path) }
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: true)])
  }

  static func readLogins(_ engineProfile: String, decryptor: SolaraCorePasswordSyncDecryptor) -> ChromiumSecrets.SyncRead? {
    do {
      let read = try ChromiumSecrets.loginsForSync(profile: profileDirectory(engineProfile), decrypt: decryptor.decrypt)
      if read.undecryptable > 0 {
        NSLog("[sync] %d saved passwords didn't decrypt; not syncing passwords now", read.undecryptable)
        return nil
      }
      return read
    } catch ImportError.notFound(_) {
      return .empty
    } catch {
      NSLog("[sync] unable to read saved passwords")
      return nil
    }
  }

  fileprivate static func cycleFolder(_ folder: String) throws -> (status: String, folder: String) {
    let source = try vault(folder, followMove: false)
    let locations = Self.syncLocations()
    let doc = try? NativeSyncInstallationDocument()
    let move = Self.makeFolderMove(locations, keys: source.keys)
    var selected = source
    if locations.isLegacy(source.folder) {
      let canAdopt = SyncFolderMove.canAdopt(custom: doc?.fields["customSyncFolder"]?.bool,
        confirmed: false, adopted: doc?.fields["icloudMovedFolder"] != nil)
      let permit = doc?.device.flatMap { KeyState.shared.admittedKey(for: $0) }
      let route = canAdopt && permit != nil
        ? try move.advance(authorized: false, admitted: { permit?.admitted() == true })
        : try move.route()
      if route == .deleted { return ("missing", folder) }
      if route == .waiting { return ("unavailable", folder) }
      if route == .container, let container = locations.container {
        if canAdopt { selected = SyncVault(folder: container, keys: source.keys) }
        else if !source.chainExists() { return ("unavailable", folder) }
      }
    } else if source.folder.standardizedFileURL.path == locations.container?.path {
      let permit = doc?.device.flatMap { KeyState.shared.admittedKey(for: $0) }
      if try move.deleted(preferContainer: true) {
        if permit != nil { try? move.finishRequestedRetirement(in: source.folder, admitted: { permit?.admitted() == true }) }
        return ("missing", folder)
      }
      try move.hydrateChain(in: source.folder)
      if (try? move.standalone(in: source.folder)) != true {
        let adopted = doc?.fields["icloudMovedFolder"]?.string == source.folder.path || doc?.folder == source.folder.path
        guard adopted || (try? move.targetReady(in: source.folder)) == true else { return ("unavailable", folder) }
        if permit != nil { _ = try move.advance(authorized: false, admitted: { permit?.admitted() == true }, alreadyAdopted: true) }
      }
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: selected.folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
      return ("unavailable", folder)
    }
    guard selected.chainExists() else { return ("missing", folder) }
    if let account = doc?.device { Self.recordDeleteTargetAfterUse(selected, account: account, folder: folder) }
    return ("ok", selected.folder.path)
  }

  fileprivate static func vault(_ folder: String, followMove: Bool = true) throws -> SyncVault {
    guard !SolaraCoreHost.safeMode else { throw SyncAccessError(name: "safe mode", description: "Sync is paused in safe mode.") }
    guard let keys = KeyState.shared.keys else { throw SyncAccessError(name: "locked", description: "Sync isn't set up on this Mac.") }
    let url = URL(fileURLWithPath: folder, isDirectory: true)
    guard followMove, url.standardizedFileURL.path == Self.legacySyncFolder.standardizedFileURL.path else {
      return SyncVault(folder: url, keys: keys)
    }
    let locations = Self.syncLocations()
    let move = Self.makeFolderMove(locations, keys: keys)
    let doc = try? NativeSyncInstallationDocument()
    switch try move.route() {
    case .legacy:
      return SyncVault(folder: url, keys: keys)
    case .container:
      if let container = locations.container,
        SyncFolderMove.canAdopt(custom: doc?.fields["customSyncFolder"]?.bool, confirmed: false,
                               adopted: doc?.fields["icloudMovedFolder"] != nil),
        (try? move.readyUploaded(in: container)) == true { return SyncVault(folder: container, keys: keys) }
      return SyncVault(folder: url, keys: keys)
    case .waiting, .deleted:
      throw SyncFolderMove.Failure.unavailable
    }
  }

  fileprivate static func words() throws -> [String] {
    guard let entropy = KeyState.shared.entropy else { throw SyncAccessError(name: "locked", description: "Sync isn't set up on this Mac.") }
    return RecoveryPhrase.words(for: entropy)
  }

  private static func kit(_ words: [String], text: Bool) -> Data {
    let device = Host.current().localizedName ?? "this Mac"
    return text ? Data(RecoveryKit.text(words: words, created: Date(), device: device).utf8)
      : RecoveryKit.pdf(words: words, created: Date(), device: device)
  }

  private static let temporaryKitFolder = FileManager.default.temporaryDirectory.appendingPathComponent(RecoveryKit.title, isDirectory: true)

  private static func removeTemporaryKits() {
    try? FileManager.default.removeItem(at: temporaryKitFolder)
  }

  private static func temporaryKit(_ words: [String]) throws -> URL {
    let dir = temporaryKitFolder
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let url = dir.appendingPathComponent(RecoveryKit.pdfName)
    try kit(words, text: false).write(to: url, options: [.atomic])
    return url
  }

  private static let hiddenWords = Array(repeating: "••••••", count: 24)

  fileprivate static func preview(width: CGFloat) -> Data? {
    guard width.isFinite, width >= 1, width <= 2048 else { return nil }
    let pdf = kit(hiddenWords, text: false)
    guard let page = NSImage(data: pdf) else { return nil }
    let scale = (NSScreen.main?.backingScaleFactor ?? 2)
    let size = NSSize(width: width, height: width * page.size.height / page.size.width)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    page.draw(in: NSRect(origin: .zero, size: size))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
  }

  fileprivate static func createSync(folder: String, inspectionID: String?, beforeSave: (String, Data, SyncCreationAdmission.Recovery) throws -> Void = { _, _, _ in }) throws -> String? {
      guard !SolaraCoreHost.safeMode else { return nil }
      let url = URL(fileURLWithPath: folder, isDirectory: true)
      let finish = try SyncCreationAdmission.shared.admit(folder: url, inspectionID: inspectionID)
      defer { finish() }
      let account = SyncKeys.newFileId()
      let entropy = RecoveryPhrase.generateEntropy()
      try beforeSave(account, entropy, finish.recovery)
      guard Self.keyStore.save(entropy, account: account) else { return nil }
      if Self.nativeInstallationEnabled { Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationKey") }
      do {
        try SyncCreationAdmission.shared.commit(folder: url, reservation: finish) {
          let vault = SyncVault(folder: url, keys: SyncKeys(entropy: entropy))
          guard !vault.chainExists() else { throw SyncCreationAdmission.Failure.changed }
          try vault.createChain()
          let locations = Self.syncLocations()
          if locations.container?.path == url.standardizedFileURL.path {
            try Self.makeFolderMove(locations, entropy: entropy).publishStandalone(in: url)
          }
          Self.rememberDeleteTarget(vault, account: account)
          if Self.nativeInstallationEnabled { Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationChain") }
        }
      } catch {
        Self.keyStore.delete(account: account)
        throw SyncCreationAdmission.Failure.changed
      }
      Self.owner.revoke()
      KeyState.shared.set(entropy, account: account)
      PairingServices.shared.keyActivated()
      return account
  }

  fileprivate static func enterPhrase(account: String, text: String, folder: String, beforeSave: (String, Data) throws -> Void = { _, _ in }) throws -> [String: Any] {
      guard !SolaraCoreHost.safeMode else { return ["error": "safe mode"] }
      let entropy: Data
      do {
        entropy = try RecoveryPhrase.entropy(from: text)
      } catch let problem as RecoveryPhrase.Problem {
        switch problem {
        case .wordCount(let n): return ["error": "wordCount", "count": n]
        case .unknownWord(let word): return ["error": "unknownWord", "word": word]
        case .checksum: return ["error": "checksum"]
        }
      }
      let folderURL = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL
    let keys = SyncKeys(entropy: entropy)
    let locations = Self.syncLocations()
    let move = Self.makeFolderMove(locations, keys: keys)
    var vault = SyncVault(folder: folderURL, keys: keys)
    if locations.isLegacy(folderURL) {
      let route = try move.route()
      if route == .deleted { return ["error": "noData"] }
      if !vault.chainExists(), route == .container, let container = locations.container {
        vault = SyncVault(folder: container, keys: keys)
      }
    } else if locations.container?.path == folderURL.path {
      guard try !move.deleted(preferContainer: true),
        try move.standalone(in: folderURL) || move.targetReady(in: folderURL) else { return ["error": "noData"] }
    }
    if !vault.chainExists() {
      return ["error": SyncFolder.hasSyncData(folderURL) ? "mismatch" : "noData"]
    }
    Self.rememberDeleteTarget(vault, account: account)
      try beforeSave(account, entropy)
      guard Self.keyStore.save(entropy, account: account) else { return ["error": "keychain"] }
      if Self.nativeInstallationEnabled { Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationKey") }
      Self.owner.revoke()
      KeyState.shared.set(entropy, account: account)
      PairingServices.shared.keyActivated()
      return ["ok": true]
  }

  @MainActor private static var settingsOwner: SyncDriver? {
    guard let owner = presentationOwner, owner.nativeInstallationFence()?() == true else { return nil }
    return owner
  }

  @MainActor fileprivate func installationChanged() {
    guard isDriver else { return }
    publishDriverPresentation()
    Self.events.send("nativeSyncInstallationChanged", [:])
    Task { await resumeDriver() }
  }

  @MainActor private func notify(_ event: String, _ body: [String: Any]) {
    guard isDriver else { return }
    Self.events.send(event, body)
    if event == "nativeSyncThemeAcknowledged" { Task { await syncSession?.schedule(3_000) } }
  }

  @MainActor public static func prepareOnboardingPairing() async {
    guard syncStoreAvailable() else { return }
    prepareAtLaunch()
    startNativeSync()
    _ = await nativeSyncStarted()
    await PairingServices.shared.waitForInitialRefresh()
  }

  @MainActor public static func startNativeSync() {
    guard driverOwner == nil, !SolaraCoreHost.safeMode else { return }
    guard syncStoreAvailable() else {
      if driverStoreObserver == nil {
        driverStoreObserver = NativeStoreHandle.subscribeLifecycle(deliverInitial: false) { startNativeSync() }
      }
      return
    }
    if let observer = driverStoreObserver {
      NativeStoreHandle.unsubscribeLifecycle(observer)
      driverStoreObserver = nil
    }
    attachNativeSync()
  }

  @MainActor private static func settleDriverStart(_ claimed: Bool) {
    driverClaimed = claimed
    let waiters = driverWaiters
    driverWaiters.removeAll()
    for waiter in waiters { waiter.resume(returning: claimed) }
  }

  @MainActor fileprivate static func nativeSyncStarted() async -> Bool {
    if let driverClaimed { return driverClaimed }
    return await withCheckedContinuation { driverWaiters.append($0) }
  }

  @MainActor private static func attachNativeSync() {
    if LaunchSwitches.shared.isOn(.syncRedesign, defaultOn: false) { sealed.latch() }
    let owner = SyncDriver()
    driverOwner = owner
    if presentationOwner !== owner { Self.owner.revoke() }
    presentationOwner = owner
    prepareAtLaunch()
    if !ReactNativeLaunch.startsThisLaunch { PairingServices.shared.moduleAttached() }
    installPairingAdmission()
    let session = SyncSession(eligible: syncStoreAvailable) { [weak owner] event, body in
      guard let owner else { return }
      if event == "nativeSyncCycle", let ticket = body["ticket"] as? String {
        let forced = body["forcePasswords"] as? Bool == true
        Task { await owner.runDriverCycle(ticket: ticket, forced: forced) }
      } else if event == "nativeSyncStalled" {
        owner.publishDriverPresentation(status: "stalled", error: "The native sync cycle ended before it completed.")
        Self.events.send("nativeSyncStalled", body)
      }
    }
    owner.syncSession = session
    activeSyncSession = session
    var storeWasAvailable = true
    driverStoreObserver = NativeStoreHandle.subscribeLifecycle(deliverInitial: false) { [weak owner] in
      let available = syncStoreAvailable()
      defer { storeWasAvailable = available }
      guard available, !storeWasAvailable else { return }
      Task { await owner?.resumeDriver() }
    }
    SolaraCoreEventTaps.observers.append { [weak owner] name, payload in
      guard name == "profileLoaded", let engine = payload["profile"] as? String else { return }
      owner?.engineLoaded(engine)
    }
    Task {
      if ShellApp.quitGeneration > 0 { await session.setQuitting(true) }
      let claimed = (try? await session.claim(legacyDrained: true)) == true
      if claimed {
        NativeSyncDiagnostic.swiftClaimed.log()
      } else {
        NativeSyncDiagnostic.swiftClaimRefused.log(type: .error)
      }
      settleDriverStart(claimed)
      guard claimed else { return }
      await PairingServices.shared.waitForInitialRefresh()
      await owner.resumeDriver()
    }
  }

  @MainActor private func engineLoaded(_ engine: String) {
    guard driverWaitingEngines.remove(engine) != nil else { return }
    Task { await syncSession?.schedule(500) }
  }

  @MainActor private func resumeDriver() async {
    guard isDriver, syncSession?.admitsSettings == true else { return }
    let result = await refreshNativeInstallation()
    switch result {
    case "off":
      driverProjection = nil
      publishDriverPresentation(status: "off")
    case "ready", "pairing":
      publishDriverPresentation()
      await syncSession?.schedule(0)
    case "locked":
      publishDriverPresentation(status: "locked", error: "Enter your recovery phrase to keep syncing on this Mac.")
    case "unavailable":
      publishDriverPresentation(status: "unavailable", error: Self.pairingRecoveryMessage)
    case "local-recovery-refused":
      Self.damagedStateRepair = .refused
      publishDriverPresentation(status: "unavailable", error: Self.localRecoveryMessage)
    default:
      break
    }
  }

  @MainActor private var driverProjection: JSONValue?
  @MainActor private var driverSetup: Double?
  @MainActor private var examinedSealingInstallation: String?
  @MainActor private var driverGeneration = 0
  @MainActor private var driverWaitingEngines = Set<String>()

  private static let localRecoveryMessage = "Solara couldn’t read this Mac’s saved sync data. Sync is paused and the original data is still on this Mac."

  private static let pairingRecoveryMessage = "Sync needs recovery in a version of Solara that supports this joining transaction. Nothing has been sent."

  @MainActor fileprivate func publishDriverPresentation(status: String? = nil, error: String? = nil) {
    guard isDriver else { return }
    let doc = try? NativeSyncInstallationDocument()
    let enabled = doc?.enabled == true
    let setup = doc?.fields["setupAt"]?.number
    if driverSetup != setup || presentedDevice != doc?.device {
      driverSetup = setup
      driverGeneration += 1
      driverProjection = nil
    }
    let projection = driverProjection
    let scope = syncSession?.replica.removalScope.map(ScopeState.init(json:))
    var fields = NativeSyncSettingsProjection.fields(doc: doc, projection: projection, scope: scope, store: Self.nativeSyncStore())
    if let moved = doc?.fields["icloudMovedFolder"]?.string { fields["folder"] = .string(moved) }
    fields["status"] = .string(status ?? (doc == nil ? "unavailable" : !enabled ? "off" : projection == nil ? "starting" : "updated"))
    fields["generation"] = .number(Double(driverGeneration))
    let wireError = fields["status"] == "updated" && projection?["wireRefused"] == true
      ? "Solara skipped synced items with identifiers this Mac can’t read. Other items are still syncing." : nil
    fields["error"] = (error ?? wireError).map(JSONValue.string)
    Self.publishPresentation(JSONValue.object(fields).text(), from: self)
    Self.events.send("nativeSyncPresentation", ["status": fields["status"]?.string ?? "unavailable", "error": fields["error"]?.string ?? NSNull()])
  }

  @MainActor private func runDriverCycle(ticket: String, forced: Bool) async {
    guard let session = syncSession, session.accept(ticket) else {
      syncSession?.finish(ticket, outcome: "idle", busy: 0)
      return
    }
    var outcome = "idle"
    defer { session.finish(ticket, outcome: outcome, busy: 0) }
    guard !nativeLifecycleBusy else { outcome = "retry"; return }
    guard let doc = try? NativeSyncInstallationDocument(), doc.enabled,
          doc.paired || doc.device.flatMap({ state.admittedKey(for: $0) }) != nil else { return }
    let result = await computeNativeSyncCycle(ticket: ticket, forced: forced, redesign: Self.sealed.latched)
    guard session.allowsIO(ticket), Self.activeSyncSession === session, Self.syncStoreAvailable() else { outcome = "interrupted"; return }
    let projection = result.flatMap { try? JSONValue.parseBookmark($0, strictSyntax: true) }.flatMap(NativeWireKeys.decodeValue)
    if let result { Self.events.send("nativeSyncProjection", ["projection": result]) }
    switch projection?["status"]?.string {
    case "updated":
      driverProjection = projection
      driverWaitingEngines = Set((projection?["waiting"]?.array ?? []).compactMap(\.string))
      publishDriverPresentation()
      outcome = "ok"
    case "pairing-ready":
      publishDriverPresentation(status: "starting")
      await session.schedule(0)
      outcome = "ok"
    case "local-recovery-refused":
      Self.damagedStateRepair = .refused
      publishDriverPresentation(status: "unavailable", error: Self.localRecoveryMessage)
      outcome = "retry"
    case "unavailable":
      publishDriverPresentation(status: "offline")
      outcome = "retry"
    case "pairing-offline":
      publishDriverPresentation(status: "offline", error: "Waiting for the synced default profile and its required data.")
      outcome = "retry"
    case "missing":
      publishDriverPresentation(status: "stalled", error: Self.pairingRecoveryMessage)
    case "reset":
      publishDriverPresentation(status: "reset", error: "This device is out of sync. Sync may have been reset from another device.")
    case "pairing-stalled":
      publishDriverPresentation(status: "stalled", error: Self.pairingRecoveryMessage)
      outcome = "retry"
    default:
      publishDriverPresentation(status: "stalled", error: "Solara couldn't complete the Swift sync cycle.")
      outcome = "retry"
    }
  }

  @MainActor private static func startedSettingsOwner() async -> SyncDriver? {
    if driverOwner != nil, driverClaimed == nil { _ = await nativeSyncStarted() }
    return settingsOwner
  }

  @MainActor public static func createFromSettings(folder: String, inspectionID: String?) async -> String? {
    guard let owner = await startedSettingsOwner() else { return "Sync storage is unavailable." }
    let result = await owner.createNativeInstallation(folder: folder, inspectionID: inspectionID)
    guard settingsOwner === owner else { return "Sync changed while the folder was checked. Try again." }
    guard result["ok"] as? Bool == true else { return result["error"] as? String ?? "Sync could not be turned on." }
    owner.installationChanged()
    return nil
  }

  @MainActor public static func recoverFromSettings(folder: String, phrase: String) async -> [String: Any] {
    guard let owner = await startedSettingsOwner() else { return ["error": "unavailable"] }
    let result = await owner.recoverNativeInstallation(folder: folder, phrase: phrase)
    guard settingsOwner === owner else { return ["error": "interrupted"] }
    if result["ok"] as? Bool == true { owner.installationChanged() }
    return result
  }

  @MainActor public static func addFromSettings(_ id: String) async -> Bool {
    guard let owner = settingsOwner, let session = owner.syncSession, let store = nativeSyncStore() else { return false }
    return await owner.changeSettingsMetadata { doc, admitted in
      var links = doc.fields["profiles"]?.object ?? [:]
      guard let scope = session.replica.removalScope.map(ScopeState.init(json:)),
            NativeSyncSettingsProjection.record("prof:\(id)", in: scope) != nil,
            !links.contains(where: { key, link in
              link["syncId"]?.string?.jsEquals(id) == true && link["retire"] != true && store.state.profiles[key] != nil
            }) else { return false }
      let chain = NativeSyncSettingsProjection.shareChain(id, scope: scope, links: links, store: store)
      guard !chain.waiting else { return false }
      let records = chain.ids.compactMap { remote in
        NativeSyncSettingsProjection.record("prof:\(remote)", in: scope).map { (remote, $0) }
      }
      guard records.count == chain.ids.count else { return false }
      let added = Set(chain.ids.map(JSKey.init))
      let removals = (doc.fields["removing"]?.array ?? []).filter {
        !($0["ids"]?.array ?? []).compactMap(\.string).contains { added.contains(JSKey($0)) }
      }
      try store.transact(origin: .sync, durable: true, fromSync: true) { transaction in
        try transaction.transaction {
          var sharesWith = chain.local
          for (remote, profile) in records.reversed() {
            let entry = try RemoteProfileAdmission.add(remote, record: profile,
              theme: NativeSyncSettingsProjection.record("pth:\(remote)", in: scope),
              angles: NativeSyncSettingsProjection.record("pth:\(remote):angle", in: scope),
              shareWith: sharesWith, in: transaction)
            links[entry.id] = .object(entry.link)
            sharesWith = entry.id
          }
          doc.fields["profiles"] = .object(links)
          doc.fields["removing"] = removals.isEmpty ? nil : .array(removals)
          try doc.save(admitted: admitted)
        }
      }
      return true
    }
  }

  @MainActor public static func removeFromSettings(_ id: String, token: String, installation: String) -> Bool {
    guard let confirmed = settingsInstallation(installation), let owner = settingsOwner,
          owner.removeNativeRemoteProfile(id, token: token, expectedDevice: confirmed.device) else { return false }
    owner.installationChanged()
    return true
  }

  public enum StopResult: String, Sendable {
    case stopped, deletionRefusedDuringPairing, refused
  }

  @MainActor public static func stopFromSettings(deleteData: Bool, installation: String) async -> Bool {
    await stopFromSettingsResult(deleteData: deleteData, installation: installation) != .refused
  }

  @MainActor public static func stopFromSettingsResult(deleteData: Bool, installation: String) async -> StopResult {
    guard let confirmed = settingsInstallation(installation), let owner = settingsOwner, !owner.settingsStopping,
          let admitted = owner.nativeInstallationFence(),
          let before = try? NativeSyncInstallationDocument(), before.enabled, before.device == confirmed.device else { return .refused }
    owner.settingsStopping = true
    defer { owner.settingsStopping = false }
    guard admitted() else { return .refused }
    let stopped = await owner.stopNativeInstallation(deleteData: deleteData, expectedDevice: confirmed.device)
    if stopped != .refused { owner.installationChanged() }
    else { owner.publishDriverPresentation() }
    return stopped
  }

  @MainActor public static func acknowledgeProfileTheme(_ profile: String) -> Bool {
    profileThemeAcknowledgement(profile, afterPlacement: false)?() == true
  }

  @MainActor private static func profileThemeAcknowledgement(_ profile: String, afterPlacement: Bool) -> (@MainActor @Sendable () -> Bool)? {
    guard ReactNativeLaunch.startsThisLaunch || driverOwner != nil,
          !SolaraCoreHost.safeMode, syncStoreAvailable(), let fence = syncStoreFence(),
          let store = nativeSyncStore(), store.state.profiles[profile] != nil,
          !Ids.isIncognitoProfile(profile) else { return nil }
    guard let doc = try? NativeSyncInstallationDocument() else {
      if afterPlacement { return nil }
      return { fence() }
    }
    guard let link = doc.fields["profiles"]?[profile], link["themeAdopting"] == true else { return { fence() } }
    let owner = presentationOwner
    guard profileThemeInstallationReady(doc, owner: owner) else { return nil }
    let admitted: @Sendable () -> Bool
    if nativeInstallationEnabled {
      guard let owner, let session = owner.syncSession, session.admitsSettings, !session.hasReplicaOperation,
            !owner.nativeLifecycleBusy, let nativeFence = owner.nativeInstallationFence(),
            !FileManager.default.fileExists(atPath: pairingDataDirectory.appendingPathComponent("sync-checkpoint.nns").path) else { return nil }
      admitted = nativeFence
    } else {
      admitted = fence
    }
    return {
      guard admitted(), presentationOwner === owner else { return false }
      var current = doc
      if afterPlacement {
        guard let checkpoint = syncWorkspaceCheckpoint(), checkpoint(),
              let fresh = try? NativeSyncInstallationDocument(),
              fresh.device == doc.device, fresh.enabled == doc.enabled,
              fresh.fields["joinTransaction"] == doc.fields["joinTransaction"],
              fresh.fields["stopGeneration"] == doc.fields["stopGeneration"],
              profileThemeInstallationReady(fresh, owner: owner) else { return false }
        current = fresh
      }
      let links = current.fields["profiles"]?.object
      guard let currentLink = links?[profile], currentLink["syncId"] == link["syncId"] else { return false }
      return ProfileThemeAdoption.acknowledge(profile, links: links, admitted: admitted) { links in
        current.fields["profiles"] = .object(links)
        try current.save(admitted: admitted)
        if let id = currentLink["syncId"]?.string, let device = current.device {
          owner?.notify("nativeSyncThemeAcknowledged", ["profile": profile, "syncId": id, "deviceId": device])
        }
        return true
      }
    }
  }

  @MainActor private static func profileThemeInstallationReady(_ doc: NativeSyncInstallationDocument, owner: SyncDriver?) -> Bool {
    guard doc.paired && doc.phase != "stopped" else { return true }
    if nativeInstallationEnabled {
      guard let transaction = doc.fields["joinTransaction"]?.string else { return false }
      return owner?.nativeReadyTransaction == transaction
    }
    return doc.phase == "ready" || doc.phase == "onboarding-completed"
  }

  @MainActor public static func prepareImportedProfileThemeAcknowledgement(_ profile: String) async -> (@MainActor @Sendable () -> Bool)? {
    guard let fence = syncStoreFence(), fence() else { return nil }
    let owner = presentationOwner
    let deadline = ContinuousClock.now + .seconds(8)
    while nativeInstallationEnabled && owner?.syncSession?.hasReplicaOperation == true {
      guard presentationOwner === owner, fence(), ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
      try? await Task.sleep(for: .milliseconds(25))
    }
    guard presentationOwner === owner, fence(), !Task.isCancelled else { return nil }
    return profileThemeAcknowledgement(profile, afterPlacement: true)
  }

  @MainActor private func changeSettingsMetadata(_ edit: (inout NativeSyncInstallationDocument, @Sendable () -> Bool) throws -> Bool) async -> Bool {
    guard let admitted = nativeInstallationFence(), let session = syncSession, session.admitsSettings,
          !nativeLifecycleBusy, let before = try? NativeSyncInstallationDocument(), before.enabled else { return false }
    let deadline = ContinuousClock.now + .seconds(4)
    while session.hasReplicaOperation {
      guard ContinuousClock.now < deadline, session.admitsSettings, admitted(), !Task.isCancelled else { return false }
      try? await Task.sleep(for: .milliseconds(25))
    }
    do {
      var doc = try NativeSyncInstallationDocument()
      guard session.admitsSettings, !nativeLifecycleBusy, admitted(), !Task.isCancelled,
            !FileManager.default.fileExists(atPath: Self.pairingDataDirectory.appendingPathComponent("sync-checkpoint.nns").path),
            doc.enabled, doc.device == before.device, doc.folder == before.folder,
            !doc.paired || nativeReadyTransaction == doc.fields["joinTransaction"]?.string,
            let device = doc.device, let key = state.admittedKey(for: device) else { return false }
      guard try edit(&doc, { admitted() && key.admitted() }) else { return false }
      installationChanged()
      return true
    } catch { return false }
  }

  @MainActor fileprivate func setTypeFromOwner(_ rawType: String, enabled: Bool) async -> Bool {
    guard let type = SyncDataType(rawValue: rawType) else { return false }
    return await changeSettingsMetadata { doc, admitted in
      var types = doc.fields["types"]?.object ?? [:]
      types[type.rawValue] = .bool(enabled)
      doc.fields["types"] = .object(types)
      try doc.save(admitted: admitted)
      return true
    }
  }

  @MainActor fileprivate func setProfileFromOwner(_ id: String, enabled: Bool) async -> Bool {
    guard !Ids.isIncognitoProfile(id) else { return false }
    return await changeSettingsMetadata { doc, admitted in
      guard Self.nativeSyncStore()?.state.profiles[id] != nil,
            var links = doc.fields["profiles"]?.object, var link = links[id]?.object else { return false }
      link["enabled"] = .bool(enabled)
      link["retire"] = enabled ? nil : true
      links[id] = .object(link)
      doc.fields["profiles"] = .object(links)
      try doc.save(admitted: admitted)
      return true
    }
  }

  @MainActor public static func setTypeFromSettings(_ type: String, enabled: Bool) async -> Bool {
    await settingsOwner?.setTypeFromOwner(type, enabled: enabled) ?? false
  }

  @MainActor public static func setProfileFromSettings(_ id: String, enabled: Bool) async -> Bool {
    await settingsOwner?.setProfileFromOwner(id, enabled: enabled) ?? false
  }

  @MainActor public static func syncNowFromSettings() async {
    guard let owner = settingsOwner else { return }
    await owner.syncSession?.syncNow()
  }

  @MainActor public static func resolveHeldFromSettings(_ profile: String, restore: Bool) async {
    guard let owner = settingsOwner, let doc = try? NativeSyncInstallationDocument(), doc.enabled,
          doc.fields["types"]?["passwords"] == true, doc.fields["profiles"]?[profile]?["enabled"] == true,
          !doc.paired || owner.nativeReadyTransaction == doc.fields["joinTransaction"]?.string else { return }
    _ = await owner.syncSession?.resolveHeldPasswords(profile, choice: restore ? .restore : .confirm)
  }

  @MainActor private func nativeInstallationFence() -> (@Sendable () -> Bool)? {
    guard Self.nativeInstallationEnabled, !SolaraCoreHost.safeMode, Self.syncStoreAvailable(),
      let session = syncSession, Self.activeSyncSession === session, session.ownsSync,
      let fence = Self.syncStoreFence() else { return nil }
    let ownership = session.ownershipPermit
    return { ownership.admitted && fence() }
  }

  @MainActor private func beginNativeLifecycle(allowSegmentedFallback: Bool = false) -> (@Sendable () -> Bool)? {
    let fallback = allowSegmentedFallback && !Self.nativeInstallationEnabled && !SolaraCoreHost.safeMode
      && Self.hasSegmentedInstallation() ? Self.syncStoreFence() : nil
    guard !nativeLifecycleBusy, ShellApp.quitGeneration <= 0, let fence = nativeInstallationFence() ?? fallback else { return nil }
    nativePreferencePermit?.revoke()
    nativePreferencePermit = nil
    let permit = NativeSyncPermit()
    nativeLifecyclePermit = permit
    return { fence() && permit.admitted }
  }

  @MainActor fileprivate func refreshNativeInstallation() async -> String {
    guard let admitted = beginNativeLifecycle() else { return "busy" }
    defer { nativeLifecyclePermit = nil }
    var doc: NativeSyncInstallationDocument
    do {
      if FileManager.default.fileExists(atPath: Self.pairingDataDirectory.appendingPathComponent("sync-checkpoint.nns").path),
        try NativeSyncInstallationDocument().enabled {
        guard await Self.recoverSyncCheckpoint() else { return "local-recovery-refused" }
      }
      try await recoverNativeLifecycle(admitted: admitted)
      doc = try NativeSyncInstallationDocument()
    } catch {
      return "local-recovery-refused"
    }
    do {
      let host = PairingServices.shared.installationHost
      if !doc.enabled {
        await finishLocalStop(doc, admitted: admitted)
      }
      if !doc.enabled, let host,
        let installed = try await NativeSyncPairing.onWorker({
          try requireNativeSync(admitted)
          return try host.recoverInstallation().map(NativeSyncPairing.value)
        })
      {
        doc = try NativeSyncInstallationDocument()
        let prior = doc.fields["stopCleanupPrior"]?.string ?? PairingInstallationHost.priorState(doc.text ?? "")
        guard installed["priorState"] == .string(prior),
          (installed["stopGeneration"]?.number ?? -1) >= (doc.fields["stopGeneration"]?.number ?? 0)
        else { return "unavailable" }
        let wasCustom = doc.fields["customSyncFolder"] == true && doc.folder == installed["folder"]?.string
        let installedFolder = installed["folder"]?.string
        let inContainer = !wasCustom && installedFolder != nil
          ? try await NativeSyncPairing.onWorker { Self.syncLocations().container?.path == installedFolder }
          : false
        let notices = doc.fields["syncDeleteNotices"]
        doc.fields = doc.joining(installed, now: Self.installationTime)
        doc.fields["syncDeleteNotices"] = notices
        doc.fields["customSyncFolder"] = .bool(wasCustom)
        if inContainer { doc.fields["icloudContainerFolder"] = true }
        try doc.save(admitted: admitted)
        if let device = doc.device, let folder = doc.folder, let key = state.admittedKey(for: device) {
          try await NativeSyncPairing.onWorker {
            let vault = SyncVault(folder: URL(fileURLWithPath: folder, isDirectory: true), keys: SyncKeys(entropy: key.entropy))
            Self.recordLiveIdentities(vault, account: device, folder: folder, admitted: { admitted() && key.admitted() })
          }
        }
        Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("pairingInitialized")
      }
      guard doc.enabled else { return "off" }
      guard let device = doc.device, !device.isEmpty, doc.folder?.isEmpty == false,
            doc.fields["profiles"]?.object != nil
      else { return "local-recovery-refused" }
      if doc.paired && !["ready", "onboarding-completed"].contains(doc.phase ?? "") { return "pairing" }
      if state.admittedKey(for: device) == nil {
        guard let key = try await NativeSyncPairing.onWorker({ Self.keyStore.load(account: device) }),
          key.count == 32 else { return "locked" }
        try requireNativeSync(admitted)
        guard doc.current else { return "busy" }
        state.set(key, account: device)
      }
      if doc.paired && nativeReadyTransaction != doc.fields["joinTransaction"]?.string { return "pairing" }
      return "ready"
    } catch {
      return "unavailable"
    }
  }

  private static var installationTime: Double {
    (Date().timeIntervalSince1970 * 1000).rounded(.down)
  }

  @MainActor private func nativePairing(_ doc: NativeSyncInstallationDocument, permit: NativeSyncPermit? = nil) async throws -> NativeSyncPairing {
    guard let fence = nativeInstallationFence(), let store = Self.nativeSyncStore(), let device = doc.device,
      let host = PairingServices.shared.installationHost
    else { throw PairingInstallationHost.Failure.unavailable }
    if state.admittedKey(for: device) == nil, let descriptor = doc.fields["installation"] {
      try await NativeSyncPairing.onWorker {
        try requireNativeSync { fence() && (permit?.admitted ?? true) }
        _ = try host.readInstallation(NativeSyncPairing.dto(descriptor))
      }
    }
    guard let key = state.admittedKey(for: device) else { throw PairingInstallationHost.Failure.unavailable }
    return NativeSyncPairing(host: host, store: store, entropy: key.entropy, sealed: Self.sealed.latched,
      admitted: { fence() && key.admitted() && (permit?.admitted ?? true) },
      boundary: Self.nativeSyncBoundary(directory: Self.pairingDataDirectory))
  }

  @MainActor fileprivate func completeNativePairing(_ transaction: String) async -> Bool {
    guard nativeReadyTransaction == transaction, let admitted = beginNativeLifecycle() else { return false }
    defer { nativeLifecyclePermit = nil }
    do {
      try requireNativeSync(admitted)
      let doc = try NativeSyncInstallationDocument()
      guard doc.fields["joinTransaction"] == .string(transaction), doc.fields["installation"]?["route"] == "onboarding",
        let generation = doc.fields["bootstrap"]?["generation"]?.number, doc.phase == "ready" || doc.phase == "onboarding-completed"
      else { return false }
      let pairing = try await nativePairing(doc)
      try requireNativeSync(admitted)
      try pairing.complete(doc, transaction: transaction, generation: generation)
      return true
    } catch { return false }
  }

  @MainActor private func beginNativeJoin() async -> (@Sendable () -> Bool)? {
    guard !settingsStopping, let session = syncSession, let fence = nativeInstallationFence() else { return nil }
    func busy() -> Bool {
      nativeLifecycleBusy || session.hasPendingSyncWork || stopTeardown.wait(timeout: .now()) == .timedOut
    }
    guard busy() else { return beginNativeLifecycle() }
    guard let stopped = try? NativeSyncInstallationDocument() else { return nil }
    guard !stopped.enabled else { return beginNativeLifecycle() }
    let epoch = session.pauseEpoch
    return await NativeRejoin.acquire(busy: busy, valid: {
      !self.settingsStopping && self.syncSession === session && session.pauseEpoch == epoch
        && session.admitsSettings && ShellApp.quitGeneration <= 0 && fence()
    }) {
      guard stopped.current else { return nil }
      return self.beginNativeLifecycle()
    }
  }

  @MainActor fileprivate func createNativeInstallation(folder: String, inspectionID: String?) async -> [String: Any] {
    guard !settingsStopping else { return ["error": "Finish stopping sync before starting again."] }
    guard let admitted = await beginNativeJoin() else { return ["error": "Sync storage is unavailable."] }
    defer { nativeLifecyclePermit = nil }
    do {
      try await recoverNativeLifecycle(admitted: admitted)
      let before = try NativeSyncInstallationDocument()
      guard !before.enabled else { return ["error": "Sync is already on."] }
      await finishLocalStop(before, admitted: admitted)
      let doc = try NativeSyncInstallationDocument()
      guard !doc.enabled, !doc.paired || doc.phase == "stopped" else { return ["error": "Sync is already on or requires recovery."] }
      PairingServices.shared.invalidate("rekey")
      let account = try await NativeSyncPairing.onWorker {
        try Self.createSync(folder: folder, inspectionID: inspectionID) { account, entropy, recovery in
          let container = folder != Self.legacySyncFolder.path && Self.syncLocations().container?.path == folder
          try self.stageNativeInstall(doc: doc, account: account, folder: folder, joining: false, entropy: entropy,
                                      container: container, recovery: recovery, admitted: admitted)
        }
      }
      guard account != nil else {
        try await recoverNativeLifecycle(admitted: admitted)
        return ["error": "Couldn’t save the sync key in your Keychain."]
      }
      try await recoverNativeLifecycle(admitted: admitted)
      guard try NativeSyncInstallationDocument().device == account else { return ["error": "Sync installation was interrupted."] }
      return ["ok": true]
    } catch {
      return ["error": "The sync folder changed or couldn't be checked. Check it again before starting a separate sync."]
    }
  }

  @MainActor fileprivate func recoverNativeInstallation(folder: String, phrase: String) async -> [String: Any] {
    guard let admitted = await beginNativeJoin() else { return ["error": "unavailable"] }
    defer { nativeLifecyclePermit = nil }
    do {
      try await recoverNativeLifecycle(admitted: admitted)
      let before = try NativeSyncInstallationDocument()
      if !before.enabled {
        await finishLocalStop(before, admitted: admitted)
      }
      let doc = try NativeSyncInstallationDocument()
      guard !doc.paired || doc.phase == "stopped" || (doc.enabled && nativeReadyTransaction == doc.fields["joinTransaction"]?.string) else { return ["error": "unavailable"] }
      let account: String
      if doc.enabled {
        guard let device = doc.device, state.admittedKey(for: device) == nil else { return ["error": "unavailable"] }
        account = device
      } else {
        account = SyncKeys.newFileId()
      }
      PairingServices.shared.invalidate("rekey")
      let target = doc.enabled ? doc.fields["icloudMovedFolder"]?.string ?? doc.folder ?? folder : folder
      let result = try await NativeSyncPairing.onWorker {
        try Self.enterPhrase(account: account, text: phrase, folder: target) { _, entropy in
          try requireNativeSync(admitted)
          if !doc.enabled {
            let container = target != Self.legacySyncFolder.path && Self.syncLocations().container?.path == target
            try self.stageNativeInstall(doc: doc, account: account, folder: target, joining: true, entropy: entropy,
                                        container: container, admitted: admitted)
          }
        }
      }
      if result["ok"] as? Bool == true && !doc.enabled {
        try await recoverNativeLifecycle(admitted: admitted)
        guard try NativeSyncInstallationDocument().device == account else { return ["error": "interrupted"] }
      }
      return result
    } catch { return ["error": "unavailable"] }
  }

  private func stageNativeInstall(doc: NativeSyncInstallationDocument, account: String, folder: String, joining: Bool, entropy: Data,
                                  container: Bool, recovery: SyncCreationAdmission.Recovery? = nil, admitted: @Sendable () -> Bool) throws {
    var next = NativeSyncInstallationDocument.fresh(types: doc.fields["types"])
    next["enabled"] = true
    next["deviceId"] = .string(account)
    next["folder"] = .string(folder)
    let wasCustom = doc.folder == folder && doc.fields["customSyncFolder"] == true
    next["customSyncFolder"] = .bool(wasCustom)
    if container { next["icloudContainerFolder"] = true }
    next["joining"] = .bool(joining)
    next["setupAt"] = .number(Self.installationTime)
    next["stopGeneration"] = doc.fields["stopGeneration"]
    next["stopCleanupFolder"] = doc.fields["stopCleanupFolder"]
    next["syncDeleteNotices"] = doc.fields["syncDeleteNotices"]
    var intent: JSONObject = ["kind": "install", "prior": .string(Self.nativeLifecyclePrior(doc.text)),
      "cid": .string(SyncKeys(entropy: entropy).chainTag), "after": .object(next)]
    if let recovery { intent["creation"] = try JSONValue.parse(JSONEncoder().encode(recovery)) }
    try writeNativeLifecycle(.object(intent), admitted: admitted)
  }

  private static func nativeLifecyclePrior(_ text: String?) -> String {
    let bytes = Data(text?.utf8 ?? "".utf8)
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }

  private func writeNativeLifecycle(_ intent: JSONValue, admitted: @Sendable () -> Bool) throws {
    let read = DocumentStore.readResult("sync-install.json")
    guard read["failure"] == nil, (read["contents"] ?? "").isEmpty,
      try DocumentStore.compareAndWrite("sync-install.json", expected: read["contents"].map { Data($0.utf8) },
        contents: intent.text(), admitted: admitted)
    else { throw PairingInstallationHost.Failure.unavailable }
    Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationIntent")
  }

  @MainActor fileprivate func removeNativeRemoteProfile(_ id: String, token: String?, expectedDevice: String? = nil) -> Bool {
    guard !nativeLifecycleBusy, let admitted = nativeInstallationFence(), let session = syncSession, !session.hasReplicaOperation,
      let scope = session.replica.removalScope else { return false }
    do {
      var doc = try NativeSyncInstallationDocument()
      guard doc.enabled, expectedDevice == nil || doc.device == expectedDevice,
        doc.fields["joining"] == false, doc.device.flatMap({ state.admittedKey(for: $0) }) != nil,
        let links = doc.fields["profiles"]?.object,
        let removal = SyncProfileRemoval.offer(root: id, app: ScopeState(json: scope), links: links),
        token == nil || removal.token.jsEquals(token!) else { return false }
      let removals = doc.fields["removing"]?.array ?? []
      let ids = Set(removal.ids.map(JSKey.init))
      guard !removals.contains(where: { entry in
        (entry["ids"]?.array ?? []).compactMap(\.string).contains { ids.contains(JSKey($0)) }
      }) else { return false }
      let encoded = NativeSyncReplica.writeRemoval(removal)
      guard let request = NativeWireKeys.decodeValue(encoded) else { return false }
      doc.fields["removing"] = .array(removals + [request])
      try doc.save(admitted: admitted)
      Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationRemoval")
      return true
    } catch { return false }
  }

  @MainActor fileprivate func stopNativeInstallation(deleteData: Bool, expectedDevice: String? = nil) async -> StopResult {
    let fallback = expectedDevice == nil && !Self.nativeInstallationEnabled && !SolaraCoreHost.safeMode
      && Self.hasSegmentedInstallation() ? Self.syncStoreFence() : nil
    guard ShellApp.quitGeneration <= 0, let fence = nativeInstallationFence() ?? fallback else { return .refused }
    let admitted: @Sendable () -> Bool = { fence() && ShellApp.quitGeneration <= 0 }
    nativeLifecyclePermit?.revoke()
    nativePreferencePermit?.revoke()
    nativePreferencePermit = nil
    let session = syncSession
    session?.interruptForStop()
    do {
      let files = try LocalDocuments.CheckpointFiles(directory: DocumentStore.directoryURL())
      let (prior, stopped, committed, deletionRefused, notice) = try files.withExclusiveAccess(wait: true) {
        try requireNativeSync(admitted)
        var doc = try NativeSyncInstallationDocument()
        guard doc.enabled, expectedDevice == nil || doc.device == expectedDevice else { throw CancellationError() }
        let prior = doc
        let deletionRefused = deleteData && doc.paired
          && (doc.fields["joining"] != false || doc.fields["joinTransaction"]?.string == nil
            || nativeReadyTransaction != doc.fields["joinTransaction"]?.string)
        let notice = deleteData && !deletionRefused ? Self.newDeleteNotice(doc) : nil
        let committed = try saveLocalStop(&doc, notice: notice, admitted: admitted)
        return (prior, doc, committed, deletionRefused, notice)
      }
      let entropy = prior.device.flatMap { state.admittedKey(for: $0)?.entropy }
      nativeReadyTransaction = nil
      _ = try? Self.nativeSyncStore()?.dispatch(Command("primaryTabSyncStopped", []), origin: .sync, fromSync: true)
      let teardown = stopTeardown
      teardown.enter()
      Task { @MainActor in
        await self.finishLocalStop(stopped, admitted: admitted)
        teardown.leave()
        if committed, let notice { _ = await Self.attemptSyncDeletion(id: notice.id) }
      }
      if !deleteData, let entropy {
        teardown.enter()
        Task { @MainActor in
          defer { teardown.leave() }
          #if DEBUG
          if let session, session.holdRetirement {
            session.holdRetirement = false
            session.retirementHeld = true
            try? await Task.sleep(for: .milliseconds(6500))
            session.retirementHeld = false
          }
          #endif
          Self.retireStoppedDevice(prior, stopped: stopped, entropy: entropy, teardown: teardown, admitted: admitted)
        }
      }
      return deletionRefused ? .deletionRefusedDuringPairing : .stopped
    } catch { return .refused }
  }

  private static func retireStoppedDevice(_ prior: NativeSyncInstallationDocument, stopped: NativeSyncInstallationDocument,
    entropy: Data, teardown: DispatchGroup, admitted: @escaping @Sendable () -> Bool) {
    guard let device = prior.device, let folder = prior.fields["icloudMovedFolder"]?.string ?? prior.folder else { return }
    work.async(group: teardown) {
      let current: @Sendable () -> Bool = { admitted() && stopped.current }
      guard current() else { return }
      let keys = SyncKeys(entropy: entropy)
      let locations = syncLocations()
      let move = makeFolderMove(locations, keys: keys)
      let url = URL(fileURLWithPath: folder, isDirectory: true)
      let selected = locations.isLegacy(url) && prior.fields["customSyncFolder"] != true && (try? move.route()) == .container
        ? locations.container ?? url : url
      let vault = SyncVault(folder: selected, keys: keys)
      let publisher = SyncKeys.newFileId()
      let at = Date().timeIntervalSince1970 * 1000
      let clock = Clock(device: publisher, last: prior.fields["clock"]?.string, now: { at })
      let profiles = prior.fields["profiles"]?.object?.values.compactMap { $0["syncId"]?.string } ?? []
      let records = [("app", "dev:" + device)] + profiles.map { ("p:" + $0, "tabs:" + device) }
      for (scope, record) in records {
        guard current() else { return }
        let payload: JSONValue = ["v": 1, "kind": "log", "device": .string(publisher), "seq": 1, "at": .number(at),
          "ops": [["k": .string(BookmarkString.encode(record)), "h": .string(clock.tick()), "v": .null]]]
        _ = try? vault.writeToExistingChain(scope: scope, payload: Data(payload.text().utf8), admitted: current)
      }
    }
  }

  @discardableResult private func saveLocalStop(
    _ doc: inout NativeSyncInstallationDocument, notice: DeleteNotice?, admitted: @Sendable () -> Bool
  ) throws -> Bool {
    let device = doc.device
    var after = doc.paired ? doc.fields : NativeSyncInstallationDocument.fresh(types: doc.fields["types"])
    after["folder"] = doc.fields["folder"] ?? .null
    after["customSyncFolder"] = doc.fields["customSyncFolder"]
    after["syncDeleteNotices"] = doc.fields["syncDeleteNotices"]
    after["stopCleanupFolder"] = doc.fields["stopCleanupFolder"]
    if let notice { Self.appendDeleteNotice(notice, to: &after) }
    let stop = max(doc.fields["stopGeneration"]?.number ?? 0, doc.fields["installation"]?["stopGeneration"]?.number ?? 0,
                   doc.fields["installation"]?["generation"]?.number ?? 0) + 1
    after["stopGeneration"] = .number(stop)
    after["stoppedDevice"] = device.map(JSONValue.string)
    after["enabled"] = false
    after["joining"] = false
    after["removing"] = nil
    after["pendingStop"] = nil
    if doc.paired {
      after["bootstrap"] = ["phase": "stopped", "transaction": after["joinTransaction"] ?? .null,
                            "generation": doc.fields["bootstrap"]?["generation"] ?? 0]
    }
    doc.fields = after
    let committed: Bool
    Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("stopBeforeDocument")
    do {
      try doc.save(admitted: admitted)
      committed = true
    } catch {
      guard let actual = try? NativeSyncInstallationDocument(), !actual.enabled,
        actual.fields["stopGeneration"] == after["stopGeneration"], actual.fields["stoppedDevice"] == after["stoppedDevice"],
        actual.fields["syncDeleteNotices"] == after["syncDeleteNotices"] else { throw error }
      doc = actual
      committed = false
    }
    Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationDocument")
    return committed
  }

  @MainActor private func finishLocalStop(_ doc: NativeSyncInstallationDocument, admitted: @escaping @Sendable () -> Bool) async {
    guard !doc.enabled, let text = doc.text else { return }
    let device = doc.fields["stoppedDevice"]?.string ?? (doc.paired ? doc.device : nil)
    if let device {
      let boundary = Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        Self.stopWork.async {
          defer { continuation.resume() }
          guard admitted(), doc.current else { return }
          Self.forgetActiveKey(account: device)
          _ = Self.deleteStopKey(account: device)
          boundary("installationKeyForgotten")
          if let generation = doc.fields["stopGeneration"]?.number,
            let stop = try? Self.pairingGeneration(generation), stop > 0,
            let prior = try? PairingInstallationHost.durableStopGeneration(dataDirectory: Self.pairingDataDirectory) {
            if prior < stop {
              PairingServices.shared.invalidateForNativeStop()
              try? PairingServices.shared.stopInstallation(nil, stopGeneration: stop)
            }
            if let durable = try? PairingInstallationHost.durableStopGeneration(dataDirectory: Self.pairingDataDirectory), durable >= stop {
              boundary("installationStopGeneration")
            }
          }
        }
      }
    }
    _ = await Self.clearInactiveCheckpoint(expected: text, stopped: true, discardRetiredMarker: true, admitted: admitted)
  }

  @MainActor private func recoverNativeLifecycle(
    admitted: @escaping @Sendable () -> Bool
  ) async throws {
    let install = DocumentStore.readResult("sync-install.json")
    guard install["failure"] == nil else { throw PairingInstallationHost.Failure.unavailable }
    let marker = install["contents"]?.isEmpty == false ? "sync-install.json" : "sync-lifecycle.json"
    let read = marker == "sync-install.json" ? install : DocumentStore.readResult(marker)
    guard read["failure"] == nil else { throw PairingInstallationHost.Failure.unavailable }
    var doc = try NativeSyncInstallationDocument()
    let pending = doc.fields["pendingStop"]
    try migrateLegacyDelete(&doc, pending: pending, admitted: admitted)
    guard let text = read["contents"], !text.isEmpty else { return }
    let bytes = Data(text.utf8)
    let intent = try JSONValue.parse(bytes, strictSyntax: true)
    guard let after = intent["after"]?.object, !syncDocIsNewer(.object(after)),
      let kind = intent["kind"]?.string,
      kind == "install" ? after["enabled"] == true && after["v"] == 1
        : marker == "sync-lifecycle.json" && kind == "stop" && after["enabled"] == false
          && after["stopGeneration"] == intent["stopGeneration"]
    else { throw PairingInstallationHost.Failure.invalid }
    let existing = doc.fields
    let priorMatches = intent["prior"] == .string(Self.nativeLifecyclePrior(doc.text))
    if intent["kind"] == "stop" {
      guard let generation = intent["stopGeneration"]?.number, try Self.pairingGeneration(generation) > 0,
        let current = (existing["stopGeneration"] ?? 0).number,
        generation == current + (doc.enabled ? 1 : 0),
        !doc.enabled || intent["prior"] == nil || priorMatches
      else { throw PairingInstallationHost.Failure.invalid }
      let matches = doc.enabled && intent["device"]?.string == doc.device && doc.device != nil
        && after["folder"] == existing["folder"] && after["v"] == existing["v"]
        && after["joinTransaction"] == existing["joinTransaction"]
      guard !doc.enabled || matches else { throw PairingInstallationHost.Failure.invalid }
      var old = after["pendingStop"]?.object ?? [:]
      old["deleteData"] = .bool(old["deleteData"] == true || intent["deleteData"] == true)
      old["device"] = old["device"] ?? intent["device"]
      old["folder"] = old["folder"] ?? after["folder"]
      let notice = Self.legacyDeleteNotice(doc, pending: .object(old), installation: after["installation"])
      if matches {
        try saveLocalStop(&doc, notice: notice, admitted: admitted)
        await finishLocalStop(doc, admitted: admitted)
      } else {
        let wasStopped = !doc.enabled && after["folder"] == existing["folder"]
          && after["v"] == existing["v"] && after["joinTransaction"] == existing["joinTransaction"]
          && intent["stopGeneration"] == existing["stopGeneration"]
        if wasStopped, doc.fields["stoppedDevice"] == nil, let device = old["device"]?.string {
          doc.fields["stoppedDevice"] = .string(device)
        }
        if let notice, !(doc.fields["syncDeleteNotices"]?.array ?? []).contains(where: { $0["id"]?.string == notice.id }) {
          Self.appendDeleteNotice(notice, to: &doc.fields)
        }
        if doc.fields != existing {
          if !doc.enabled { doc.fields["stopCleanupPrior"] = doc.fields["stopCleanupPrior"] ?? .string(PairingInstallationHost.priorState(doc.text ?? "")) }
          try doc.save(admitted: admitted)
        }
      }
      try? clearNativeLifecycle(marker, bytes, admitted: admitted)
      return
    }
    let same = existing["enabled"] == after["enabled"] && existing["deviceId"] == after["deviceId"]
      && existing["v"] == after["v"] && existing["setupAt"] == after["setupAt"] && existing["folder"] == after["folder"]
    guard same || priorMatches else { throw PairingInstallationHost.Failure.invalid }
    if intent["kind"] == "install" {
      guard let device = after["deviceId"]?.string, let folder = after["folder"]?.string else { throw PairingInstallationHost.Failure.invalid }
      switch Self.pairingKeyStore.pairingLookup(account: device) {
      case .found(let entropy):
        guard entropy.count == 32 else { throw PairingInstallationHost.Failure.invalid }
        let keys = SyncKeys(entropy: entropy)
        guard keys.chainTag == intent["cid"]?.string else { throw PairingInstallationHost.Failure.invalid }
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        let recovery = try intent["creation"].map {
          try JSONDecoder().decode(SyncCreationAdmission.Recovery.self, from: Data($0.text().utf8))
        }
        if !same {
          try await NativeSyncPairing.onWorker {
            try requireNativeSync(admitted)
            let locations = Self.syncLocations()
            let move = Self.makeFolderMove(locations, keys: keys)
            var vault = SyncVault(folder: url, keys: keys)
            if recovery == nil, locations.isLegacy(url), !vault.chainExists(),
              try move.route() == .container, let container = locations.container {
              vault = SyncVault(folder: container, keys: keys)
            }
            if vault.chainExists() {
              if let recovery {
                guard recovery.matchesCreatedFolder(url) else { throw SyncCreationAdmission.Failure.changed }
                try vault.createChain()
              }
            } else {
              guard let recovery else { throw PairingInstallationHost.Failure.unavailable }
              try self.creation.commitRecovered(folder: url, recovery: recovery) {
                try requireNativeSync(admitted)
                try vault.createChain()
              }
            }
            if recovery != nil, after["icloudContainerFolder"] == true {
              try Self.makeFolderMove(Self.syncLocations(), keys: keys).publishStandalone(in: url)
            }
            Self.rememberDeleteTarget(vault, account: device, folder: folder)
          }
          try clearNativeInstallationState(admitted: admitted)
          doc.fields = after
          try doc.save(admitted: admitted)
          Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationDocument")
        }
        guard let text = doc.text, await Self.clearInactiveCheckpoint(expected: text, stopped: false, admitted: admitted)
        else { throw PairingInstallationHost.Failure.unavailable }
        state.set(entropy, account: device)
      case .absent:
        guard !same else { throw PairingInstallationHost.Failure.unavailable }
      case .failure:
        throw PairingInstallationHost.Failure.unavailable
      }
    } else { throw PairingInstallationHost.Failure.invalid }
    try clearNativeLifecycle(marker, bytes, admitted: admitted)
    PairingServices.shared.refresh()
  }

  private func clearNativeLifecycle(_ name: String, _ bytes: Data, admitted: @Sendable () -> Bool) throws {
    guard try DocumentStore.compareAndWrite(name, expected: bytes, contents: "", admitted: admitted)
    else { throw PairingInstallationHost.Failure.unavailable }
  }

  fileprivate static func forgetActiveKey(account: String) {
    if KeyState.shared.clear(account: account, revoke: Self.owner.revoke) {
      Self.removeTemporaryKits()
      PairingServices.shared.refresh()
    }
  }

  private struct DeleteNotice: Sendable {
    let id: String
    let target: SyncVault.DeleteTarget
    let legacy: Bool
    let container: String?

    init(id: String, target: SyncVault.DeleteTarget, legacy: Bool = false, container: String? = nil) {
      self.id = id
      self.target = target
      self.legacy = legacy
      self.container = container
    }

    var value: JSONValue {
      var fields: JSONObject = ["id": .string(id), "folder": .string(target.folder)]
      fields["tag"] = target.tag.map(JSONValue.string)
      fields["identity"] = target.identity.map(JSONValue.string)
      fields["container"] = container.map(JSONValue.string)
      if legacy { fields["legacy"] = true }
      return .object(fields)
    }
  }

  private static func validSyncAccount(_ account: String) -> Bool {
    !account.isEmpty && account.utf8.count <= 128
      && account.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
  }

  private static func deleteRecordFile(account: String) -> URL? {
    guard validSyncAccount(account) else { return nil }
    return (try? PairingDurableStore.canonical(DocumentStore.directoryURL()))?.appendingPathComponent("sync-chain-\(account).json")
  }

  private static func recordedDeleteTarget(account: String) -> SyncVault.DeleteTarget? {
    guard let file = deleteRecordFile(account: account), let data = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(SyncVault.DeleteTarget.self, from: data)
  }

  private static func rememberDeleteTarget(_ vault: SyncVault, account: String, folder: String? = nil) {
    guard let file = deleteRecordFile(account: account), !FileManager.default.fileExists(atPath: file.path),
      let found = try? vault.deleteTarget() else { return }
    let target = SyncVault.DeleteTarget(folder: folder ?? found.folder, tag: found.tag, identity: found.identity)
    do { try PairingPOSIXDurableIO().createExclusive(JSONEncoder().encode(target), at: file) }
    catch { NativeSyncDiagnostic.identitySaveFailed.log(type: .error) }
  }

  static func recordLiveIdentities(_ vault: SyncVault, account: String, folder: String, admitted: () -> Bool) {
    let previous = recordedDeleteTarget(account: account)
    vault.recordIdentities(previous: previous, folder: folder, admitted: admitted, save: { target in
      guard let file = deleteRecordFile(account: account) else { throw CocoaError(.fileWriteUnknown) }
      let data = try JSONEncoder().encode(target)
      let io = PairingPOSIXDurableIO()
      if previous == nil { try io.createExclusive(data, at: file) }
      else { try io.replace(data, at: file) }
    }, failed: { NativeSyncDiagnostic.identitySaveFailed.log(type: .error) })
  }

  private static func recordDeleteTargetAfterUse(_ vault: SyncVault, account: String, folder: String) {
    guard recordedDeleteTarget(account: account) == nil,
      recordingDeleteTargets.withLock({ $0.insert(account).inserted }) else { return }
    let transportFolder = vault.folder
    let keys = vault.keys
    deletionQueue.async {
      defer { recordingDeleteTargets.withLock { _ = $0.remove(account) } }
      let admitted = {
        guard let text = DocumentStore.readResult("sync.json")["contents"],
          case .admitted(let fields) = LegacySyncMetadata(.contents(text)) else { return false }
        return fields["enabled"] == true && fields["deviceId"]?.string.flatMap(NativeWireKeys.decode) == account
      }
      guard admitted() else { return }
      let source = SyncVault(folder: URL(fileURLWithPath: folder, isDirectory: true), keys: keys)
      if recordedDeleteTarget(account: account) == nil { try? source.adoptLegacyChainIdentity(admitted: admitted) }
      recordLiveIdentities(source, account: account, folder: folder, admitted: admitted)
      if transportFolder.path != source.folder.path {
        recordLiveIdentities(SyncVault(folder: transportFolder, keys: keys), account: account, folder: folder, admitted: admitted)
      }
    }
  }

  private static func appendDeleteNotice(_ notice: DeleteNotice, to fields: inout JSONObject) {
    let previous = fields["syncDeleteNotices"]?.array ?? []
    guard !previous.contains(where: { $0["id"]?.string == notice.id }) else { return }
    fields["syncDeleteNotices"] = .array(previous + [notice.value])
  }

  private static func deleteContainer(_ doc: NativeSyncInstallationDocument) -> String? {
    doc.fields["icloudMovedFolder"]?.string ?? (doc.fields["icloudContainerFolder"] == true ? doc.folder : nil)
  }

  private static func newDeleteNotice(_ doc: NativeSyncInstallationDocument) -> DeleteNotice? {
    guard let folder = doc.folder else { return nil }
    let recorded = doc.device.flatMap(recordedDeleteTarget(account:))
    let target = recorded.flatMap { $0.folder == folder ? $0 : nil } ?? .init(folder: folder, tag: nil, identity: nil)
    return DeleteNotice(id: SyncKeys.newFileId(), target: target, container: deleteContainer(doc))
  }

  private static func legacyDeleteNotice(
    _ doc: NativeSyncInstallationDocument, pending: JSONValue, installation: JSONValue?
  ) -> DeleteNotice? {
    guard pending["deleteData"] == true else { return nil }
    let folder = pending["folder"]?.string ?? doc.folder ?? "Unknown sync folder"
    let account = pending["device"]?.string
    let recorded = account.flatMap(recordedDeleteTarget(account:))
    let target: SyncVault.DeleteTarget
    if let recorded, recorded.folder == folder {
      target = recorded
    } else if let cid = installation?["cid"]?.string,
      cid.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }), let tag = PairingMailbox.id(cid[...]) {
      target = .legacy(folder: folder, cid: tag)
    } else if let account, validSyncAccount(account), let entropy = keyStore.load(account: account) {
      target = SyncVault.DeleteTarget(folder: folder, tag: SyncKeys(entropy: entropy).chainTag, identity: nil)
    } else {
      target = .legacy(folder: folder, cid: nil)
    }
    let id = "legacy-" + nativeLifecyclePrior(JSONValue.array([.string(folder), account.map(JSONValue.string) ?? .null]).text())
    return DeleteNotice(id: id, target: target, legacy: true)
  }

  private func migrateLegacyDelete(
    _ doc: inout NativeSyncInstallationDocument, pending: JSONValue?, admitted: @Sendable () -> Bool
  ) throws {
    guard let pending, !doc.enabled else { return }
    if let notice = Self.legacyDeleteNotice(doc, pending: pending, installation: doc.fields["installation"]) {
      Self.appendDeleteNotice(notice, to: &doc.fields)
    }
    doc.fields["stopCleanupPrior"] = doc.fields["stopCleanupPrior"] ?? .string(PairingInstallationHost.priorState(doc.text ?? ""))
    if let device = pending["device"]?.string { doc.fields["stoppedDevice"] = .string(device) }
    doc.fields["pendingStop"] = nil
    try doc.save(admitted: admitted)
  }

  @MainActor private static func currentDeleteNotices() -> [DeleteNotice] {
    guard let text = DocumentStore.readResult("sync.json")["contents"],
      case .admitted(let fields) = LegacySyncMetadata(.contents(text)) else { return [] }
    var notices = (fields["syncDeleteNotices"]?.array ?? []).compactMap { value -> DeleteNotice? in
      guard let id = value["id"]?.string, let folder = value["folder"]?.string else { return nil }
      return DeleteNotice(id: id, target: .init(folder: folder, tag: value["tag"]?.string, identity: value["identity"]?.string),
                          legacy: value["legacy"] == true, container: value["container"]?.string)
    }
    if let folder = fields["stopCleanupFolder"]?.string {
      notices.insert(DeleteNotice(id: "legacy-folder", target: .init(folder: folder, tag: nil, identity: nil)), at: 0)
    }
    return notices.filter { deleteReceipt($0.id)?["dismissed"] as? Bool != true }
  }

  @MainActor private static func verifyLegacyDeletion(_ notice: DeleteNotice) {
    guard notice.target.tag != nil, checkedLegacyNotices.insert(notice.id).inserted,
      let fence = syncStoreFence(), !SolaraCoreHost.safeMode else { return }
    Task { @MainActor in
      let gone: Bool = await withCheckedContinuation { continuation in
        deletionQueue.async { continuation.resume(returning: (try? notice.target.isGone()) == true) }
      }
      if gone, fence(), currentDeleteNotices().contains(where: { $0.id == notice.id }), deletingNotices[notice.id] == nil {
        saveDeleteReceipt(notice.id, dismissed: true)
      }
    }
  }

  private static func deleteReceipt(_ id: String) -> [String: Any]? {
    guard let text = DocumentStore.readResult("sync-delete-status.json")["contents"],
      let all = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: [String: Any]] else { return nil }
    return all[id]
  }

  @MainActor private static func saveDeleteReceipt(_ id: String, dismissed: Bool, error: String? = nil) {
    defer { publishPresentation(presentation) }
    let read = DocumentStore.readResult("sync-delete-status.json")
    guard read["failure"] == nil else { return }
    let prior = read["contents"].map { Data($0.utf8) }
    var receipts = prior.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: [String: Any]] } ?? [:]
    var receipt: [String: Any] = ["dismissed": dismissed]
    receipt["error"] = error
    receipts[id] = receipt
    if let data = try? JSONSerialization.data(withJSONObject: receipts), let text = String(data: data, encoding: .utf8) {
      _ = try? DocumentStore.compareAndWrite("sync-delete-status.json", expected: prior, contents: text) { true }
    }
  }

  @MainActor public static func dismissSyncDeletion(id: String) {
    guard currentDeleteNotices().contains(where: { $0.id == id }), !SolaraCoreHost.safeMode else { return }
    deletingNotices.removeValue(forKey: id)?.revoke()
    saveDeleteReceipt(id, dismissed: true)
  }

  @MainActor public static func revealSyncDeletion(id: String) async {
    guard let notice = currentDeleteNotices().first(where: { $0.id == id }) else { return }
    let target = notice.target
    let path: String? = await withCheckedContinuation { continuation in
      deletionQueue.async {
        if let path = try? target.leftoverPath() {
          continuation.resume(returning: path)
          return
        }
        let copies = try? SyncFolderMove.deletionCopies(target: target, locations: syncLocations(), expectedContainer: notice.container)
        continuation.resume(returning: copies?.lazy.compactMap { try? $0.leftoverPath() }.first)
      }
    }
    if let path {
      guard ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] != "1" else { return }
      NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    } else {
      revealSyncFolder(target.folder)
    }
  }

  @MainActor public static func retrySyncDeletion(id: String) async {
    _ = await attemptSyncDeletion(id: id)
  }

  @MainActor fileprivate static func attemptSyncDeletion(id: String) async -> Bool {
    guard deletingNotices[id] == nil, let notice = currentDeleteNotices().first(where: { $0.id == id }),
      !SolaraCoreHost.safeMode, let fence = syncStoreFence() else { return false }
    let permit = NativeSyncPermit()
    deletingNotices[id] = permit
    publishPresentation(presentation)
    let result: SyncVault.DeleteTarget.Outcome = await withCheckedContinuation { continuation in
      let boundary = nativeSyncBoundary(directory: pairingDataDirectory)
      deletionQueue.async {
        let admitted = { permit.admitted && fence() && ShellApp.quitGeneration <= 0 }
        let locations = syncLocations()
        let deadline = ProcessInfo.processInfo.systemUptime + 25
        let result = try? SyncFolderMove.deleteData(target: notice.target, locations: locations,
          expectedContainer: notice.container, admitted: admitted, mayRetireLiveChain: {
            guard let text = DocumentStore.readResult("sync.json")["contents"],
              case .admitted(let fields) = LegacySyncMetadata(.contents(text)) else { return false }
            if let active = KeyState.shared.keys, active.chainTag == notice.target.tag { return false }
            guard fields["enabled"] == true, let folder = fields["folder"]?.string.flatMap(NativeWireKeys.decode) else { return true }
            let active = URL(fileURLWithPath: folder, isDirectory: true).resolvingSymlinksInPath()
            let old = URL(fileURLWithPath: notice.target.folder, isDirectory: true).resolvingSymlinksInPath()
            let sharesMove = (locations.isLegacy(active) || active.path == locations.container?.path)
              && (locations.isLegacy(old) || old.path == locations.container?.path)
            if active.path != old.path, !sharesMove { return true }
            guard let account = fields["deviceId"]?.string.flatMap(NativeWireKeys.decode),
              let tag = recordedDeleteTarget(account: account)?.tag else { return false }
            return tag != notice.target.tag
          }, waitForUpload: dataDirectory == nil ? { url in
            if SyncFolder.isInICloudDrive(url) || locations.container.map({ url.path.hasPrefix($0.path + "/") }) == true {
              let remaining = deadline - ProcessInfo.processInfo.systemUptime
              guard remaining > 0 else { throw SyncFolderMove.Failure.waitingForUpload }
              try SyncVault.DeleteTarget.waitUntilUploaded(url, timeout: remaining, admitted: admitted)
            }
          } : nil, boundary: boundary)
        continuation.resume(returning: result ?? .unverified)
      }
    }
    guard deletingNotices[id] === permit else { return false }
    deletingNotices.removeValue(forKey: id)
    if currentDeleteNotices().contains(where: { $0.id == id }) {
      let error: String?
      if result == .replaced { error = "A different sync chain is at this location. Its data was kept." }
      else if notice.target.identity == nil { error = "Solara couldn’t verify the identity of the old sync data." }
      else if result == .unverified { error = "Solara couldn’t verify that the old sync data was deleted. Try again later." }
      else { error = nil }
      saveDeleteReceipt(id, dismissed: result == .deleted, error: error)
    }
    return result == .deleted
  }

  fileprivate static func deleteStopKey(account: String) -> Bool {
    guard validSyncAccount(account) else { return false }
    if let directory = dataDirectory { return FileKeyStore(directory: directory.resolvingSymlinksInPath()).deleteChecked(account: account) }
    return KeychainKeyStore(service: KeychainKeyStore.service(info: Bundle.main.infoDictionary)).deleteChecked(account: account)
  }

  private func clearNativeInstallationState(admitted: @Sendable () -> Bool) throws {
    let names = ["sync-state.nns", "sync-journal.nns"]
      + DocumentStore.list(LegacySyncRecovery.deltaPrefix) + DocumentStore.list(LegacySyncRecovery.batchPrefix)
    let directory = try DocumentStore.directoryURL()
    let io = PairingPOSIXDurableIO()
    for name in names {
      try requireNativeSync(admitted)
      try io.removeDurably(directory.appendingPathComponent(name))
    }
  }

  private static func clearInactiveCheckpoint(
    expected: String, stopped: Bool, discardRetiredMarker: Bool = false, admitted: @escaping @Sendable () -> Bool
  ) async -> Bool {
    await withCheckedContinuation { continuation in
      let queue = stopped ? stopWork : work
      queue.async {
        let cleared = try? NativeSyncCheckpointStorage.clearInactiveCheckpoint(
          directory: DocumentStore.directoryURL(), expected: expected, stopped: stopped, discardRetiredMarker: discardRetiredMarker
        ) { admitted() && ShellApp.quitGeneration <= 0 }
        continuation.resume(returning: cleared == true)
      }
    }
  }

  #if DEBUG
  @MainActor fileprivate func holdNativeSyncRetirement() {
    guard ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"]?.isEmpty == false else { return }
    syncSession?.holdRetirement = true
  }
  #endif

  @MainActor fileprivate func retireNativeSync(redesign: Bool) async -> Bool {
    guard let session = syncSession else {
      NativeSyncDiagnostic.retirementRefused.log(type: .error)
      return false
    }
    let retired = await session.retire { permit in
      await self.runNativeReplica(session: session, permit: permit, ticket: nil, forced: false, redesign: redesign, retiring: true) != nil
    }
    if !retired { NativeSyncDiagnostic.retirementRefused.log(type: .error) }
    return retired
  }

  private static func confirmedDeletion(_ doc: NativeSyncInstallationDocument, entropy: Data) throws -> SyncVault.DeletionEvidence? {
    guard let device = doc.device, let folder = doc.folder else { return nil }
    let targetFolder = Self.deleteContainer(doc) ?? folder
    let keys = SyncKeys(entropy: entropy)
    let locations = Self.syncLocations()
    let move = Self.makeFolderMove(locations, keys: keys)
    let active = URL(fileURLWithPath: targetFolder, isDirectory: true)
    let vault = SyncVault(folder: active, keys: keys)
    guard let target = Self.recordedDeleteTarget(account: device), target.tag == keys.chainTag else { return nil }
    if Self.needsFolderMoveResolution(doc) {
      guard try move.deleted(preferContainer: Self.deleteContainer(doc) != nil) else { return nil }
      for location in [locations.container, locations.legacy, move.frozen].compactMap({ $0 }) {
        if let evidence = try SyncVault(folder: location, keys: keys).deletionEvidence(for: target, active: active) {
          return evidence
        }
      }
      return nil
    }
    guard try vault.deletionInProgress() else { return nil }
    return try vault.deletionEvidence(for: target)
  }

  @MainActor private func computeNativeSyncCycle(ticket: String, forced: Bool, redesign: Bool) async -> String? {
    guard !nativeLifecycleBusy, let session = syncSession, let permit = session.beginReplica(ticket) else {
      NativeSyncDiagnostic.cycleAdmissionRefused.log(type: .error)
      return nil
    }
    #if DEBUG
    if session.holdFolderStatus {
      session.holdFolderStatus = false
      session.folderStatusHeld = true
      do {
        defer { session.folderStatusHeld = false }
        try? await Task.sleep(for: .milliseconds(6500))
      }
      guard permit.admitted else { return nil }
    }
    #endif
    for marker in ["sync-install.json", "sync-lifecycle.json"] {
      let read = DocumentStore.readResult(marker)
      guard read["failure"] == nil, read["contents"]?.isEmpty != false else {
        return JSONValue.object(["status": "local-recovery-refused"]).text()
      }
    }
    var installation = try? NativeSyncInstallationDocument()
    var deleted = false
    var pendingStopKey: (entropy: Data, admitted: @Sendable () -> Bool)?
    if let doc = installation, doc.enabled, doc.paired, doc.fields["joining"] == true,
      let device = doc.device, let fence = nativeInstallationFence(),
      let entropy = try? await NativeSyncPairing.onWorker({ () -> Data? in
        guard fence(), permit.admitted, let bytes = Self.keyStore.load(account: device), bytes.count == 32,
          try Self.confirmedDeletion(doc, entropy: bytes) != nil else { return nil }
        return bytes
      }) {
      guard doc.current, fence(), permit.admitted else { return nil }
      pendingStopKey = (entropy, fence)
      deleted = true
    }
    if !deleted, let doc = installation, doc.enabled, Self.needsFolderMoveResolution(doc),
      let fence = nativeInstallationFence() {
      do {
        let resolved = try await session.withOperation(ticket: ticket) {
          if doc.paired, doc.device.flatMap({ self.state.admittedKey(for: $0) }) == nil {
            _ = try await self.nativePairing(doc, permit: permit)
          }
          return try await self.resolveFolderMove(doc, authorized: false, admitted: { permit.admitted && fence() })
        }
        guard resolved != .waiting else {
          return JSONValue.object(["status": "unavailable"]).text()
        }
        deleted = resolved == .deleted
        installation = try? NativeSyncInstallationDocument()
      } catch {
        return JSONValue.object(["status": "unavailable"]).text()
      }
    }
    if !deleted, let doc = installation, doc.enabled, doc.paired,
      nativeReadyTransaction != doc.fields["joinTransaction"]?.string
    {
      do {
        let status = try await session.withOperation(ticket: ticket) {
          let pairing = try await self.nativePairing(doc, permit: permit)
          return try await pairing.run(doc)
        }
        if status == "ready" { nativeReadyTransaction = doc.fields["joinTransaction"]?.string }
        return JSONValue.object(["status": .string("pairing-\(status)")]).text()
      } catch {
        NativeSyncDiagnostic.replicaFailed.log(type: .error)
        return JSONValue.object(["status": "pairing-stalled"]).text()
      }
    }
    let result: String?
    if deleted { result = nil }
    else { result = await runNativeReplica(session: session, permit: permit, ticket: ticket, forced: forced, redesign: redesign, retiring: false) }
    guard deleted || result.flatMap({ try? JSONValue.parse(Data($0.utf8))["status"] }) == "missing",
      !nativeLifecycleBusy, let doc = try? NativeSyncInstallationDocument(), deleted || !doc.paired,
      let storeFence = beginNativeLifecycle()
    else { return result }
    defer { nativeLifecyclePermit = nil }
    let admitted: @Sendable () -> Bool = { storeFence() && permit.admitted }
    do {
      guard let device = doc.device, let key = state.admittedKey(for: device) ?? pendingStopKey,
        let directory = try? DocumentStore.directoryURL() else { return nil }
      let entropy = key.entropy
      let confirmed = try await NativeSyncPairing.onWorker { try Self.confirmedDeletion(doc, entropy: entropy) }
      guard let confirmed else { return JSONValue.object(["status": "unavailable"]).text() }
      let ledger = NativeSyncPasswords.readLedgerDocument(directory.appendingPathComponent("sync-pw-ledger.json"))
      let ledgerState = SolaraSync.readLedgerDocument(ledger)
      guard ledgerState != .unreadable, ledgerState != .newer else {
        return JSONValue.object(["status": "local-recovery-refused"]).text()
      }
      if doc.paired, doc.fields["joining"] == true {
        guard (try? NativeSyncPairing.validateBootstrapForStop(doc, directory: directory, entropy: entropy)) != nil else {
          return JSONValue.object(["status": "local-recovery-refused"]).text()
        }
      } else {
        let probe = try NativeSyncCheckpointStorage(directory: directory, entropy: entropy, admitted: admitted)
        guard await probe.takeoverVerdict(now: Self.installationTime) == .admissible else {
          return JSONValue.object(["status": "local-recovery-refused"]).text()
        }
      }
      guard doc.current, key.admitted() else { return nil }
      if deleted {
        try await NativeSyncPairing.onWorker {
          let locations = Self.syncLocations()
          if let container = locations.container {
            try? Self.makeFolderMove(locations, entropy: entropy).finishRetirement(confirmed, in: container, admitted: admitted)
          }
        }
      }
      guard doc.current, key.admitted() else { return nil }
      var stopped = doc
      try saveLocalStop(&stopped, notice: nil, admitted: admitted)
      await finishLocalStop(stopped, admitted: admitted)
      return JSONValue.object(["status": "reset"]).text()
    } catch { return nil }
  }

  @MainActor fileprivate static func authorizeFolderMove(device: String, generation: Int) async -> String? {
    guard !Self.nativeInstallationEnabled, !SolaraCoreHost.safeMode, let owner = Self.presentationOwner,
      owner.presentedDevice == device, owner.presentedGeneration == generation, let fence = Self.syncStoreFence(),
      let key = owner.state.admittedKey(for: device), let doc = try? NativeSyncInstallationDocument(),
      doc.enabled, doc.device == device, doc.fields["customSyncFolder"] == false,
      let folder = doc.folder else { return "Sync changed. Open Settings and try again." }
    do {
      return try await NativeSyncPairing.onWorker {
        let locations = Self.syncLocations()
        guard locations.canMove(URL(fileURLWithPath: folder), custom: false) else { return "The Solara folder is unavailable." }
        let route = try Self.makeFolderMove(locations, entropy: key.entropy)
          .advance(authorized: true, admitted: { fence() && key.admitted() && doc.current })
        return route == .container ? nil : "Waiting for iCloud Drive. Solara will retry the move automatically."
      }
    } catch {
      return folderMoveErrorMessage(error)
    }
  }

  private struct FolderMoveReviewError: LocalizedError {
    let errorDescription: String?
  }

  private static let folderMoveLog = Logger(subsystem: "network.benson.solara", category: "native-sync")

  private static func folderMoveErrorMessage(_ error: Error, reviewing: Bool = false) -> String {
    let reason: String
    let message: String
    switch error {
    case let failure as SyncFolderMove.Failure:
      reason = "SyncFolderMove.Failure.\(failure.rawValue)"
      switch failure {
      case .waitingForUpload:
        message = "Waiting for iCloud Drive to upload the copied files. Solara will resume automatically."
      case .waitingForDownload:
        message = "Waiting for iCloud Drive to download sync files. Try again once the files are available."
      case .unexpectedContents:
        message = "Solara couldn’t read a sync file. Its contents may be damaged."
      case .collision:
        message = "A conflicting sync file is already in the folder. Let iCloud Drive finish syncing, then try again."
      case .unavailable:
        message = "A sync file or folder became unavailable. Let iCloud Drive finish syncing, then try again."
      }
    case SyncVault.ChainIdentityFailure.waitingForDownload:
      reason = "SyncVault.ChainIdentityFailure.waitingForDownload"
      message = "Waiting for iCloud Drive to download the sync folder’s identity. Try again once the files are available."
    case is CancellationError:
      reason = "CancellationError"
      message = "Sync changed while Solara was working. Open Sync Settings and try again."
    case let failure as PairingDurableStore.Failure:
      reason = "PairingDurableStore.Failure.\(failure)"
      message = "Solara couldn’t safely save a file for the move. Check iCloud Drive and try again."
    case let failure as PairingInstallationHost.Failure:
      reason = "PairingInstallationHost.Failure.\(failure)"
      message = "Solara couldn’t save its sync settings. Open Sync Settings and try again."
    case let failure as NativeSyncCheckpointStorage.Failure:
      reason = "NativeSyncCheckpointStorage.Failure.\(failure)"
      message = "Solara couldn’t recover its local sync state. Try syncing again before moving the folder."
    case let failure as LocalDocuments.CheckpointFiles.Failure:
      reason = "LocalDocuments.CheckpointFiles.Failure.\(failure)"
      message = "Solara couldn’t access its local sync files. Try syncing again before moving the folder."
    case let failure as SyncKeys.Failure:
      reason = "SyncKeys.Failure.\(failure)"
      message = "Solara couldn’t decrypt its local sync state. Try syncing again before moving the folder."
    case let failure as CocoaError:
      reason = "CocoaError.\(failure.code.rawValue)"
      switch failure.code {
      case .userCancelled:
        message = "The file operation was cancelled. Try the move again."
      case .fileWriteOutOfSpace:
        message = "There isn’t enough space to save the sync files."
      case .fileReadNoPermission, .fileWriteNoPermission, .fileWriteVolumeReadOnly:
        message = "Solara doesn’t have permission to access a sync file or folder."
      case .fileWriteFileExists:
        message = "A conflicting file or folder already exists. Let iCloud Drive finish syncing, then try again."
      case .fileReadNoSuchFile, .fileNoSuchFile:
        message = "A sync file or folder is missing. Let iCloud Drive finish syncing, then try again."
      case .fileReadUnknown, .fileReadCorruptFile, .fileReadInvalidFileName, .fileReadTooLarge:
        message = "Solara couldn’t read a sync file or folder. Check iCloud Drive and try again."
      case .fileWriteUnknown, .fileWriteInvalidFileName:
        message = "Solara couldn’t save a file for the move. Check iCloud Drive and try again."
      default:
        message = "A file operation failed. Check iCloud Drive and try again."
      }
    case let failure as POSIXError:
      reason = "POSIXError.\(failure.code.rawValue)"
      message = "A file operation failed. Check iCloud Drive and try again."
    default:
      reason = String(reflecting: type(of: error))
      message = reviewing
        ? "Solara couldn’t read the list of devices. Check iCloud Drive and try again."
        : "Solara couldn’t move the folder. Check iCloud Drive and try again."
    }
    if let failure = error as? SyncFolderMove.Failure, failure == .waitingForUpload || failure == .waitingForDownload {
      folderMoveLog.notice("Sync folder move: \(reason, privacy: .public)")
    } else {
      folderMoveLog.error("Sync folder move: \(reason, privacy: .public)")
    }
    return message
  }

  @MainActor private func runNativeReplica(
    session: SyncSession, permit: NativeSyncPermit, ticket: String?, forced: Bool, redesign: Bool, retiring: Bool
  ) async -> String? {
    guard permit.admitted,
      let storeFence = Self.syncStoreFence(), let services = Self.nativeSyncServices,
      DocumentStore.flush(),
      let directory = try? DocumentStore.directoryURL(), let text = DocumentStore.readDurable("sync.json"),
      case .admitted(let initialMetadata) = LegacySyncMetadata(.contents(text)),
      let device = initialMetadata["deviceId"]?.string.flatMap(NativeWireKeys.decode),
      let folder = initialMetadata["folder"]?.string.flatMap(NativeWireKeys.decode),
      let installation = state.admittedKey(for: device)
    else {
      NativeSyncDiagnostic.cycleAdmissionRefused.log(type: .error)
      return nil
    }

    let installationAdmitted: @Sendable () -> Bool = {
      permit.admitted && storeFence() && installation.admitted()
    }
    let keys = SolaraSyncCore.SyncKeys(entropy: installation.entropy)
    var failure = NativeSyncDiagnostic.chainFailed
    do {
      return try await session.withOperation(ticket: ticket) {
        #if DEBUG
        if retiring && session.holdRetirement {
          session.retirementHeld = true
          defer { session.retirementHeld = false }
          try await Task.sleep(for: .milliseconds(6500))
        }
        #endif
        if !retiring, initialMetadata["icloudMovedFolder"] == nil, initialMetadata["icloudContainerFolder"] != true {
          try await NativeSyncPairing.onWorker {
            let vault = SyncVault(folder: URL(fileURLWithPath: folder, isDirectory: true), keys: SyncKeys(entropy: installation.entropy))
            if Self.recordedDeleteTarget(account: device) == nil { try? vault.adoptLegacyChainIdentity(admitted: installationAdmitted) }
            Self.recordLiveIdentities(vault, account: device, folder: folder, admitted: installationAdmitted)
          }
        }
        failure = .recoveryFailed
        let ledger = NativeSyncPasswords.readLedgerDocument(directory.appendingPathComponent("sync-pw-ledger.json"))
        let ledgerState = SolaraSync.readLedgerDocument(ledger)
        guard ledgerState != .unreadable, ledgerState != .newer else {
          NativeSyncDiagnostic.ledgerFailed.log(type: .error)
          return JSONValue.object(["status": "local-recovery-refused"]).text()
        }
        if !Self.sealed.latched {
          let probe = try NativeSyncCheckpointStorage(directory: directory, keys: keys, admitted: installationAdmitted)
          try await probe.recoverReplicaSealing(latched: Self.sealed.latched, latch: { Self.sealed.latch() })
          let setup = Self.installationIdentity(initialMetadata)
          if !Self.sealed.latched, examinedSealingInstallation != setup {
            let evidence = try await probe.hasSealedLocalEvidence()
            try requireNativeSync(installationAdmitted)
            if evidence || (ledger != .missing && ledgerState != .older) { Self.sealed.latch() }
            examinedSealingInstallation = setup
          }
        }
        try requireNativeSync(installationAdmitted)
        guard let text = DocumentStore.readDurable("sync.json"),
          case .admitted(let metadata) = LegacySyncMetadata(.contents(text)),
          Self.installationIdentity(metadata) == Self.installationIdentity(initialMetadata),
          metadata["folder"] == initialMetadata["folder"]
        else { throw SyncSession.Failure.interrupted }

        let sealed = Self.sealed.latched
        let admitted: @Sendable () -> Bool = { installationAdmitted() && Self.sealed.latched == sealed }
        let anchor = OSAllocatedUnfairLock<(@Sendable () -> Bool)?>(initialState: nil)
        let setupAt = metadata["setupAt"]?.number ?? 0
        let prefix = "\(folder)\n\(device)@\(JSONValue.number(setupAt).text())\n"
        let replica = session.replica
        replica.bind(prefix)
        let transportFolder = metadata["icloudMovedFolder"]?.string.flatMap(NativeWireKeys.decode) ?? folder
        replica.bindTransport(transportFolder)
        let watchdog = SyncSession.replicaWatchdogMilliseconds
        let transport = NativeSyncFolderTransport(
          folder: URL(fileURLWithPath: transportFolder, isDirectory: true), keys: keys, sealedPasswords: sealed, admitted: admitted,
          scanBudget: retiring ? nil : .milliseconds(min(8_000, watchdog / 8)),
          cycleDeadline: retiring ? nil : ContinuousClock.now.advanced(by: .milliseconds(watchdog / 2)),
          scanMemory: replica.scans)
        let durable = NativeSyncApplyFence(admitted: admitted)
        guard let host = makeNativeCycleHost(
          device: device, ledgerPrefix: prefix, forced: forced, memory: replica.adapters, intents: replica.intents,
          ownerAdmitted: admitted, durableApply: durable)
        else {
          failure = .cycleHostRefused
          throw SyncSession.Failure.interrupted
        }

        let storage = try NativeSyncCheckpointStorage(
          directory: directory, keys: keys, admitted: admitted,
          pruningIsAnchored: { anchor.withLock { $0?() == true } },
          boundary: Self.nativeSyncBoundary(directory: directory))
        let now = (Date().timeIntervalSince1970 * 1000).rounded(.down)
        failure = .recoveryFailed
        let admission = try await storage.admitReplica(
          sealedPasswords: sealed, now: now, repairing: true, expectedMetadata: text, requireAuthenticatedManifest: true)
        try requireNativeSync(admitted)
        let recovery = admission.recovery
        let rebuiltMissingState = recovery.stateRead == .missing && !recovery.recordsKnown
          && metadata["seqs"]?.object?.values.contains(where: { ($0.number ?? 0) > 0 }) == true
        let repairing = recovery.repairing || rebuiltMissingState
        if repairing {
          Self.damagedStateRepair = .pending
          NativeSyncDiagnostic.repairInSwift.log(type: .error)
        }
        var document = recovery.document
        guard document["deviceId"] == metadata["deviceId"], document["folder"] == metadata["folder"],
          document["icloudMovedFolder"] == metadata["icloudMovedFolder"],
          let wireLinks = document["profiles"]?.object, let scopes = document["scopes"]?.object
        else { throw SyncSession.Failure.interrupted }
        let links = try JSONObject(wireLinks.map { id, link in
          guard let profile = NativeWireKeys.decode(id), let syncID = link["syncId"]?.string.flatMap(NativeWireKeys.decode), var fields = link.object
          else { throw SyncSession.Failure.interrupted }
          fields["syncId"] = .string(syncID)
          return (profile, .object(fields))
        })
        let retired = try JSMap<Double>((document["retired"]?.object ?? [:]).map { scope, value in
          guard let decoded = NativeWireKeys.decode(scope), let sequence = value.number else { throw SyncSession.Failure.interrupted }
          return (decoded, sequence)
        })
        let removals = try (document["removing"]?.array ?? []).map(NativeSyncReplica.readRemoval)
        failure = .ledgerFailed
        let ledgerPause = !retiring && document["types"]?["passwords"] == true
          ? try await host.migrateLedger(recovery, metadata: text, keys: keys) : nil
        try requireNativeSync(admitted)
        if ledgerPause == "unreadable" || ledgerPause == "newer" {
          return JSONValue.object(["status": "local-recovery-refused"]).text()
        }
        failure = .chainFailed
        let status = try await transport.chainStatus()
        try requireNativeSync(admitted)
        guard status == "ok" else {
          NativeSyncDiagnostic.chainRefused.log()
          return JSONValue.object(["status": .string(status)]).text()
        }
        if !retiring, transportFolder != folder || metadata["icloudContainerFolder"] == true {
          try await NativeSyncPairing.onWorker {
            let vault = SyncVault(folder: URL(fileURLWithPath: transportFolder, isDirectory: true), keys: SyncKeys(entropy: installation.entropy))
            Self.recordLiveIdentities(vault, account: device, folder: folder, admitted: admitted)
          }
        }
        let local = host.store.state
        let profiles = local.profiles.values.filter { !Ids.isIncognitoProfile($0.id) }
        let engines = Set(profiles.map { local.engineProfile($0.id) }.filter { services.engineLoaded($0) }.map(JSKey.init))
        let newIDs = JSMap(profiles.map { profile in
          let identity = JSONValue.array([.string(device), .string(profile.id), .number(profile.createdAt)]).text()
          let id = SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
          return (profile.id, id)
        })
        let snapshot = SyncCycleSnapshot(
          device: device, deviceName: Host.current().localizedName ?? "This Mac", now: now,
          deviceVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
          clock: document["clock"]?.string, joining: document["joining"] == true, retiring: retiring, redesign: redesign || sealed, nativeWorkspace: true,
          types: Set(SyncDataType.allCases.filter { document["types"]?[$0.rawValue]?.truthy == true }),
          links: links, scopes: scopes, retired: retired, loadedEngines: engines, newProfileIDs: newIDs, listings: [:],
          scopeRuntime: replica.scopeRuntime, tileFolders: replica.tileFolders, profileRemovals: removals,
          bookmarkLinkPrefix: prefix, bookmarkLinkCheckpoint: replica.bookmarkLinks)
        let memory = try replica.recovery ?? NativeSyncRecoveryMemory(recovery, now: now)
        failure = .replicaFailed
        let result = try await host.run(snapshot, transport: transport, journal: admission.journal, recoveryMemory: memory)
        try requireNativeSync(admitted)
        guard result.completed else { throw NativeSyncScheduler.Failure.retry }
        document["clock"] = .string(result.clock)
        document["joining"] = .bool(result.joining)
        document["scopes"] = .object(result.scopes)
        document["profiles"] = .object(JSONObject(result.links.map { id, link in
          var fields = link.object ?? [:]
          fields["syncId"] = link["syncId"]?.string.map { .string(BookmarkString.encode($0)) }
          return (BookmarkString.encode(id), .object(fields))
        }))
        document["retired"] = .object(JSONObject(result.retired.map { (BookmarkString.encode($0.key), .number($0.value)) }))
        document["removing"] = result.profileRemovals.isEmpty ? nil : .array(result.profileRemovals.map(NativeSyncReplica.writeRemoval))
        document["lastSyncedAt"] = .number(now)

        failure = .anchorFailed
        guard let fence = Self.syncWorkspaceCheckpoint() else { throw SyncSession.Failure.interrupted }
        anchor.withLock { $0 = fence }
        let pruning = recovery.journal.filter { scope, _ in result.recoveryMemory?.canPrune(scope: scope) == true }
        failure = .checkpointFailed
        let generation = try await admission.checkpoint.save(document: document, pruning: pruning)
        try requireNativeSync(admitted)
        _ = try? await storage.removeObsoleteDeltas(recovery: recovery, checkpoint: generation)
        try requireNativeSync(admitted)
        let refused = result.scopes.values.reduce(0) { $0 + ($1["wireRefusals"]?.array?.count ?? 0) }
        if refused > 0 { NativeSyncDiagnostic.wireRefused.log(count: refused) }
        replica.update(result)
        transport.scanCheckpointSaved()
        session.checkpointSaved()
        if repairing {
          Self.damagedStateRepair = .repaired
          if (try? await storage.removeSupersededDeltas(sealedPasswords: sealed, generation: generation.number)) != nil {
            NativeSyncDiagnostic.repairedInSwift.log()
          } else {
            NativeSyncDiagnostic.repairUnfinished.log(type: .error)
          }
        }
        guard let text = DocumentStore.readDurable("sync.json"), case .admitted(let saved) = LegacySyncMetadata(.contents(text)) else {
          throw NativeSyncCheckpointStorage.Failure.refused
        }
        return NativeSyncReplica.projection(saved: .object(saved), lastSyncedAt: now, result: result, heldPasswords: replica.adapters.heldPasswords, ledgerPause: ledgerPause)
      }
    } catch {
      failure.log(type: .error)
      if installationAdmitted(), !Task.isCancelled, failure == .recoveryFailed {
        return JSONValue.object(["status": "local-recovery-refused"]).text()
      }
      return nil
    }
  }

  private static func nativeSyncBoundary(directory: URL) -> @Sendable (String) -> Void {
    #if DEBUG
    if dataDirectory != nil, let point = environment["SOLARA_SYNC_TEST_BOUNDARY"] {
      let arm = directory.appendingPathComponent("sync-test-arm")
      let reached = directory.appendingPathComponent("sync-test-reached")
      return { step in
        guard step == point, FileManager.default.fileExists(atPath: arm.path) else { return }
        do {
          try FileManager.default.removeItem(at: arm)
          try Data(step.utf8).write(to: reached, options: .atomic)
          raise(SIGSTOP)
        } catch {}
      }
    }
    #endif
    return { _ in }
  }

  private static func hasSegmentedInstallation() -> Bool {
    guard let text = DocumentStore.readDurable("sync.json"),
      case .admitted(let fields) = LegacySyncMetadata(.contents(text))
    else { return false }
    return fields["enabled"] == true && fields["checkpointFormat"] == 1
  }

  private static func installationIdentity(_ metadata: JSONObject) -> String {
    JSONValue.array([metadata["deviceId"] ?? .null, metadata["joinTransaction"] ?? .null, metadata["setupAt"] ?? .null]).text()
  }

  @MainActor fileprivate static func recoverSyncCheckpoint() async -> Bool {
    var recovered = false
    defer {
      if recovered {
        NativeSyncDiagnostic.checkpointRecovered.log()
      } else {
        NativeSyncDiagnostic.checkpointRecoveryRefused.log(type: .error)
      }
    }
    guard Self.syncStoreAvailable(), !SolaraCoreHost.safeMode, let storeFence = Self.syncStoreFence(),
      let metadata = DocumentStore.readDurable("sync.json"),
      case .admitted(let document) = LegacySyncMetadata(.contents(metadata)),
      let wireDevice = document["deviceId"]?.string,
      let device = NativeWireKeys.decode(wireDevice),
      let entropy = Self.keyStore.load(account: device), entropy.count == 32
    else { return false }
    do {
      let storage = try NativeSyncCheckpointStorage(directory: DocumentStore.directoryURL(), entropy: entropy, admitted: storeFence)
      try await storage.recover()
      recovered = storeFence()
      return recovered
    } catch { return false }
  }

  @MainActor public static func pauseForApplicationQuit() async {
    guard !Task.isCancelled, ShellApp.quitGeneration > 0 else { return }
    presentationOwner?.nativeLifecyclePermit?.revoke()
    await activeSyncSession?.setQuitting(true)
  }

  @MainActor public static func resumeAfterApplicationQuit() {
    let generation = ShellApp.quitGeneration
    Task { @MainActor in
      guard ShellApp.quitGeneration == generation else { return }
      await activeSyncSession?.setQuitting(false)
    }
  }

  @MainActor fileprivate func pauseSyncSession(interrupt: Bool) async {
    if interrupt { nativeLifecyclePermit?.revoke() }
    if let session = syncSession {
      await session.pause(interrupt: interrupt)
    } else if interrupt {
      await Self.activeSyncSession?.pause(interrupt: true)
    }
  }

  fileprivate static func pairingGeneration(_ value: Double) throws -> UInt64 {
    guard value.isFinite, value >= 0, value <= 9007199254740991, value.rounded() == value else { throw PairingInstallationHost.Failure.invalid }
    return UInt64(value)
  }

  private static var pairingKeyStore: PairingInstallationKeyStoring {
    if let dataDirectory { return FileKeyStore(directory: dataDirectory) }
    return KeychainKeyStore(service: KeychainKeyStore.service(info: Bundle.main.infoDictionary))
  }

  fileprivate static var pairingDataDirectory: URL {
    dataDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(Bundle.main.bundleIdentifier ?? "Solara", isDirectory: true)
  }

  fileprivate static let environment = ProcessInfo.processInfo.environment
  fileprivate static let dataDirectory = environment["SOLARA_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
  private static let testFolder = environment["SOLARA_SYNC_DEFAULT_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) }

  private static let productName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Solara"

  private static var legacySyncFolder: URL {
    if let testFolder { return testFolder }
    if let dataDirectory { return dataDirectory.appendingPathComponent("\(productName) Sync", isDirectory: true) }
    return SyncFolder.iCloudDrive.appendingPathComponent("\(productName) Sync", isDirectory: true)
  }

  private static let syncContainerIdentifier: String? = {
    guard dataDirectory == nil, testFolder == nil,
      let id = Bundle.main.object(forInfoDictionaryKey: "ACiCloudContainerIdentifier") as? String,
      let containers = Bundle.main.object(forInfoDictionaryKey: "NSUbiquitousContainers") as? [String: Any],
      containers[id] != nil
    else { return nil }
    return id
  }()

  #if DEBUG
  private static let testContainerPath: String? = {
    guard dataDirectory != nil, let path = environment["SOLARA_SYNC_CONTAINER_DOCUMENTS"], !path.isEmpty else { return nil }
    return path
  }()
  #endif

  private static func needsFolderMoveResolution(_ document: NativeSyncInstallationDocument) -> Bool {
    if document.fields["icloudMovedFolder"] != nil || document.fields["icloudContainerFolder"] == true { return true }
    guard let folder = document.folder else { return false }
    return URL(fileURLWithPath: folder).standardizedFileURL.path == legacySyncFolder.standardizedFileURL.path
  }

  private static func syncLocations() -> SyncFolderLocations {
    let legacy = legacySyncFolder
    #if DEBUG
    if let dataDirectory, let path = testContainerPath {
      let url = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
      let root = dataDirectory.resolvingSymlinksInPath().deletingLastPathComponent().path
      let container = root != "/" && url.path.hasPrefix(root + "/") ? url : nil
      return SyncFolderLocations(legacy: legacy, container: container)
    }
    #endif
    let container = syncContainerIdentifier.flatMap { FileManager.default.url(forUbiquityContainerIdentifier: $0) }?
      .appendingPathComponent("Documents", isDirectory: true)
    return SyncFolderLocations(legacy: legacy, container: container)
  }

  private static func makeFolderMove(_ locations: SyncFolderLocations, keys: SyncKeys) -> SyncFolderMove {
    let requireUpload = dataDirectory == nil && (locations.container != nil || SyncFolder.iCloudDriveAvailable)
    return SyncFolderMove(locations: locations, keys: keys, requireUpload: requireUpload)
  }

  private static func makeFolderMove(_ locations: SyncFolderLocations, entropy: Data) -> SyncFolderMove {
    makeFolderMove(locations, keys: SyncKeys(entropy: entropy))
  }

  @MainActor private func resolveFolderMove(_ document: NativeSyncInstallationDocument, authorized: Bool,
    admitted: @escaping @Sendable () -> Bool) async throws -> SyncFolderMove.Route {
    guard let folder = document.folder else { return authorized ? .waiting : .legacy }
    if document.fields["icloudContainerFolder"] == true {
      guard let key = document.device.flatMap({ state.admittedKey(for: $0) }) else { return .waiting }
      return try await NativeSyncPairing.onWorker {
        let locations = Self.syncLocations()
        guard locations.container?.path == folder else { return .waiting }
        let move = Self.makeFolderMove(locations, entropy: key.entropy)
        guard let container = locations.container else { return .waiting }
        if try move.deleted(preferContainer: true) {
          return .deleted
        }
        try move.hydrateChain(in: container)
        guard SyncVault(folder: container, keys: SyncKeys(entropy: key.entropy)).chainExists() else { return .waiting }
        if (try? move.standalone(in: container)) == true { return .container }
        return try move.advance(authorized: false, admitted: { admitted() && key.admitted() }, alreadyAdopted: true, retireDeleted: false)
      }
    }
    guard URL(fileURLWithPath: folder).standardizedFileURL.path == Self.legacySyncFolder.standardizedFileURL.path
    else { return .legacy }
    let moved = document.fields["icloudMovedFolder"]?.string
    let custom = document.fields["customSyncFolder"]?.bool
    let canAdopt = SyncFolderMove.canAdopt(custom: custom, confirmed: authorized, adopted: moved != nil)
    guard let device = document.device, let key = state.admittedKey(for: device) else {
      return !authorized && moved == nil ? .legacy : .waiting
    }
    let admit: @Sendable () -> Bool = { admitted() && key.admitted() }
    let result = try await NativeSyncPairing.onWorker { () -> (SyncFolderMove.Route, String?) in
      let locations = Self.syncLocations()
      let move = Self.makeFolderMove(locations, entropy: key.entropy)
      guard let container = locations.container else {
        let route = try move.advance(authorized: false, admitted: admit, alreadyAdopted: moved != nil, retireDeleted: false)
        if route == .deleted { return (.deleted, nil) }
        return (moved == nil && !authorized ? route : .waiting, nil)
      }
      if let moved, moved != container.path { return (.waiting, nil) }
      if !canAdopt {
        let route = try move.route()
        if route == .deleted { return (.deleted, nil) }
        let source = SyncVault(folder: locations.legacy, keys: SyncKeys(entropy: key.entropy))
        return (route == .container && !source.chainExists() ? .waiting : .legacy, nil)
      }
      if moved != nil, try !move.deleted(preferContainer: true), !SyncVault(folder: container, keys: SyncKeys(entropy: key.entropy)).chainExists() {
        try move.hydrateChain(in: container)
        return (.waiting, nil)
      }
      let route = try move.advance(authorized: authorized, admitted: admit, alreadyAdopted: moved != nil, retireDeleted: false)
      if !canAdopt, route == .container { return (.waiting, nil) }
      return (route, route == .container && moved == nil ? container.path : nil)
    }
    guard admit(), document.current else { throw CancellationError() }
    if let target = result.1 {
      let directory = try DocumentStore.directoryURL()
      if FileManager.default.fileExists(atPath: directory.appendingPathComponent("sync-checkpoint.nns").path) {
        let storage = try NativeSyncCheckpointStorage(directory: directory, entropy: key.entropy, admitted: admit)
        try await storage.recover()
      }
      var fields = document.fields
      fields["icloudMovedFolder"] = .string(target)
      let contents = JSONValue.object(LegacySyncMetadata.diskDocument(fields)).text()
      let saved = try await NativeSyncPairing.onWorker {
        try NativeSyncCheckpointStorage.savePreferences(directory: directory, expected: document.text, contents: contents, admitted: admit)
      }
      guard saved, admit() else { throw CancellationError() }
      PairingServices.shared.invalidate("folder")
      PairingServices.shared.refresh()
      publishDriverPresentation()
    }
    return result.0
  }

  @MainActor public static func canMoveSyncFolder() async -> Bool {
    await moveFolderContext() != nil
  }

  @MainActor private static func moveFolderContext() async -> (folder: URL, entropy: Data, installation: String)? {
    guard let owner = presentationOwner, !SolaraCoreHost.safeMode, !owner.nativeLifecycleBusy,
      let fence = syncStoreFence(), fence(), let doc = try? NativeSyncInstallationDocument(),
      doc.enabled, doc.fields["icloudMovedFolder"] == nil,
      let path = doc.folder, let device = doc.device,
      let key = owner.state.admittedKey(for: device)
    else { return nil }
    let folder = URL(fileURLWithPath: path, isDirectory: true)
    let installation = owner.presentedInstallation
    let allowed = try? await NativeSyncPairing.onWorker {
      let locations = syncLocations()
      return locations.canMove(folder, custom: false) && (try? makeFolderMove(locations, entropy: key.entropy).deleted()) == false
    }
    guard allowed == true, doc.current, fence(), key.admitted(), presentationOwner === owner else { return nil }
    return (folder, key.entropy, installation)
  }

  @MainActor public static func reviewSyncFolderMove() async throws -> (installation: String, devices: [SyncFolderMove.Device])? {
    guard let context = await moveFolderContext() else { return nil }
    let devices: [SyncFolderMove.Device]
    do {
      devices = try await NativeSyncPairing.onWorker {
        try Self.makeFolderMove(Self.syncLocations(), entropy: context.entropy).devices()
      }
    } catch {
      throw FolderMoveReviewError(errorDescription: folderMoveErrorMessage(error, reviewing: true))
    }
    return (context.installation, devices.map {
      .init(id: $0.id, name: NativeWireKeys.decode($0.name) ?? $0.name, version: $0.version.flatMap(NativeWireKeys.decode))
    })
  }

  @MainActor public static func moveSyncFolder(installation: String) async -> String? {
    guard let context = await moveFolderContext(), context.installation == installation,
      settingsInstallation(installation) != nil, let owner = settingsOwner, let session = owner.syncSession,
      session.admitsSettings, let admitted = owner.beginNativeLifecycle() else { return "Sync is busy. Try again." }
    let epoch = session.pauseEpoch + 1
    await session.pause(interrupt: false)
    var message: String?
    do {
      guard session.pauseEpoch == epoch, settingsInstallation(installation) != nil,
        let before = try? NativeSyncInstallationDocument(), before.enabled
      else { throw CancellationError() }
      var doc = before
      if doc.fields["customSyncFolder"] != false {
        if FileManager.default.fileExists(atPath: pairingDataDirectory.appendingPathComponent("sync-checkpoint.nns").path) {
          guard await Self.recoverSyncCheckpoint() else { throw CancellationError() }
          doc = try NativeSyncInstallationDocument()
        }
        guard doc.enabled, doc.device == before.device, doc.folder == before.folder
        else { throw CancellationError() }
        doc.fields["customSyncFolder"] = false
        try doc.save(admitted: admitted)
      }
      PairingServices.shared.invalidate("folder")
      if try await owner.resolveFolderMove(doc, authorized: true, admitted: admitted) != .container {
        message = "Waiting for iCloud Drive. Solara will retry the move automatically."
      }
    } catch {
      message = folderMoveErrorMessage(error)
    }
    owner.nativeLifecyclePermit?.revoke()
    owner.nativeLifecyclePermit = nil
    if session.pauseEpoch == epoch {
      await session.resume()
      await session.schedule(0)
    }
    return message
  }

  static let keyStore: SyncKeyStore = dataDirectory.map { FileKeyStore(directory: $0) } ?? KeychainKeyStore(service: KeychainKeyStore.service(info: Bundle.main.infoDictionary))

  static func profileDirectory(_ engineProfile: String) -> URL {
    let root = dataDirectory?.appendingPathComponent("Chromium", isDirectory: true)
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(Bundle.main.bundleIdentifier ?? "network.benson.solara.unbundled", isDirectory: true)
      .appendingPathComponent("Chromium", isDirectory: true)
    return root.appendingPathComponent(engineProfile.isEmpty ? "Default" : "Profile \(engineProfile)", isDirectory: true)
  }

}

private final class KeyState: @unchecked Sendable {
  static let shared = KeyState()
  private var account: String?
  private var generation: UInt64 = 0
  private let lock = NSLock()
  private var _entropy: Data?
  private var _keys: SyncKeys?

  func set(_ entropy: Data?, account: String? = nil) {
    lock.lock()
    let changed = _entropy != entropy || self.account.map(JSKey.init) != account.map(JSKey.init)
    lock.unlock()
    if changed { PairingServices.shared.invalidate("key") }
    lock.lock()
    if _entropy != entropy || self.account.map(JSKey.init) != account.map(JSKey.init) {
      generation &+= 1
    }
    self.account = account
    _entropy = entropy
    _keys = entropy.map(SyncKeys.init(entropy:))
    lock.unlock()
    if changed { PairingServices.shared.refresh() }
  }

  func clear(account: String, revoke: () -> Void) -> Bool {
    lock.withLock {
      guard self.account.map(JSKey.init) == JSKey(account) else { return false }
      revoke()
      generation &+= 1
      self.account = nil
      _entropy = nil
      _keys = nil
      return true
    }
  }

  func admittedKey(for device: String) -> (entropy: Data, admitted: @Sendable () -> Bool)? {
    lock.withLock {
      guard let entropy = _entropy, account.map(JSKey.init) == JSKey(device) else { return nil }
      let captured = generation
      return (entropy, { self.lock.withLock { self.generation == captured } })
    }
  }

  var currentAccount: String? { lock.withLock { account } }

  var entropy: Data? {
    lock.lock()
    defer { lock.unlock() }
    return _entropy
  }

  var keys: SyncKeys? {
    lock.lock()
    defer { lock.unlock() }
    return _keys
  }
}

private enum NativeSyncSettingsProjection {
  static func record(_ key: String, in scope: ScopeState) -> JSONValue? {
    guard let value = scope.records[BookmarkString.encode(key)]?.v, !value.isNull else { return nil }
    return NativeWireKeys.decodeValue(value)
  }

  static func shareChain(_ id: String, scope: ScopeState, links: JSONObject, store: Store?) -> (ids: [String], local: String?, waiting: Bool) {
    var ids = [id]
    var current = id
    while let owner = record("share:\(current)", in: scope)?["o"]?.string, !owner.isEmpty, !owner.jsEquals(current) {
      if let local = links.first(where: { key, value in
        value["syncId"]?.string?.jsEquals(owner) == true && value["retire"] != true && store?.state.profiles[key] != nil
      })?.key { return (ids, local, false) }
      guard record("prof:\(owner)", in: scope) != nil else { return (ids, nil, true) }
      if let cycle = ids.firstIndex(where: { $0.jsEquals(owner) }) {
        let first = Array(ids[cycle...]).jsSortedStrings()[0]
        let end = ids.firstIndex(where: { $0.jsEquals(first) }) ?? cycle
        return (Array(ids[...end]), nil, false)
      }
      ids.append(owner)
      current = owner
    }
    return (ids, nil, false)
  }

  static func fields(doc: NativeSyncInstallationDocument?, projection: JSONValue?, scope: ScopeState?, store: Store?) -> JSONObject {
    guard let doc else { return ["enabled": false] }
    let links = doc.fields["profiles"]?.object ?? [:]
    var fields: JSONObject = [
      "enabled": .bool(doc.enabled), "folder": doc.fields["folder"] ?? .null,
      "types": doc.fields["types"] ?? [:], "lastSyncedAt": doc.fields["lastSyncedAt"] ?? .null,
      "profileFlags": .object(links.mapValues { $0["enabled"] ?? false }),
    ]
    fields["deviceId"] = doc.fields["deviceId"]
    guard doc.enabled, let scope, let projection else { return fields }
    fields["pending"] = projection["pending"]
    if doc.fields["types"]?["passwords"] != false {
      fields["heldPasswords"] = .array((projection["heldPasswords"]?.object ?? [:]).map { id, count in
        ["profileId": .string(id), "count": count]
      })
      fields["passwordsError"] = projection["ledgerPause"]?.string.map { reason in
        switch reason {
        case "older": return "Passwords aren't syncing: this Mac's password sync records need updating and the update didn't finish."
        case "newer": return "Passwords aren't syncing: a newer version of Solara saved this Mac's password records. Update Solara to sync passwords again."
        default: return "Passwords aren't syncing: Solara can't read this Mac's password sync records. Everything else keeps syncing."
        }
      }.map(JSONValue.string)
    }
    let scopes = projection["document"]?["scopes"]?.object ?? [:]
    fields["remoteTabRecords"] = .object(JSONObject(links.compactMap { id, link -> (String, JSONValue)? in
      guard link["enabled"] == true, let syncId = link["syncId"]?.string,
            let records = scopes["p:\(syncId)"]?["records"]?.object else { return nil }
      return (id, .array(records.compactMap { key, record -> JSONValue? in
        guard key.jsStartsWith("tabs:"), let value = record["v"], !value.isNull else { return nil }
        return ["deviceId": .string(key.jsSlice(5)), "name": value["n"] ?? .null, "tabs": value["tabs"] ?? .array([])]
      }))
    }))
    var seen = JSMap<Double>()
    for (_, scope) in scopes {
      for (id, value) in scope["seen"]?.object ?? [:] {
        if let time = value.number { seen[id] = max(seen[id] ?? 0, time) }
      }
    }
    let devices: [(id: String, name: String, current: Bool, seen: Double?, version: String?)] = scope.records.compactMap { key, record in
      guard key.jsStartsWith("dev:"), let id = NativeWireKeys.decode(key.jsSlice(4)),
            let name = record.v["n"]?.string.flatMap(NativeWireKeys.decode) else { return nil }
      let version = record.v["version"]?.string.flatMap(NativeWireKeys.decode)
      return (id, name, doc.device?.jsEquals(id) == true, seen[id], version)
    }
    fields["devices"] = .array(devices.sorted {
      $0.current == $1.current ? ($0.seen ?? 0) > ($1.seen ?? 0) : $0.current
    }.map { device in
      var row: JSONObject = ["id": .string(device.id), "name": .string(device.name), "current": .bool(device.current),
                            "lastSeen": device.seen.map(JSONValue.number) ?? .null]
      row["version"] = device.version.map(JSONValue.string)
      return .object(row)
    })

    let linked = Set(links.values.compactMap { $0["syncId"]?.string }.map(JSKey.init))
    let removing = Set((doc.fields["removing"]?.array ?? []).flatMap { $0["ids"]?.array ?? [] }.compactMap(\.string).map(JSKey.init))
    fields["remoteProfiles"] = .array(scope.records.compactMap { key, entry in
      guard key.jsStartsWith("prof:"), let id = NativeWireKeys.decode(key.jsSlice(5)),
            !linked.contains(JSKey(id)), !removing.contains(JSKey(id)),
            !entry.v.isNull, let record = NativeWireKeys.decodeValue(entry.v) else { return nil }
      let chain = shareChain(id, scope: scope, links: links, store: store)
      var profile: JSONObject = ["syncId": .string(id), "waiting": .bool(chain.waiting)]
      profile["name"] = record["n"]
      profile["color"] = record["c"]
      profile["icon"] = record["i"]
      if chain.ids.count > 1, let name = Self.record("prof:\(chain.ids[1])", in: scope)?["n"] {
        profile["sharesWith"] = ["name": name, "added": true]
      } else if let local = chain.local, let name = store?.state.profiles[local]?.name {
        profile["sharesWith"] = ["name": .string(name), "added": false]
      }
      if let removal = SyncProfileRemoval.offer(root: id, app: scope, links: links) {
        let names = removal.ids.compactMap { Self.record("prof:\($0)", in: scope)?["n"] }
        profile["removal"] = ["ids": .array(removal.ids.map(JSONValue.string)), "names": .array(names), "token": .string(removal.token)]
      }
      return .object(profile)
    })
    return fields
  }
}

#if DEBUG
extension SyncDriver {
  @MainActor public static func runSyncDriver(_ action: String, _ arguments: [String: Any]) async throws -> [String: Any] {
    guard SolaraCoreTestHooksAllowed(),
      let folder = environment["SOLARA_SYNC_DEFAULT_FOLDER"], dataDirectory != nil else { return [:] }
    let owner = await startedSettingsOwner()
    switch action {
    case "ownership":
      var status = owner?.syncSession?.status() ?? [:]
      status["pairingReady"] = owner?.nativeReadyTransaction != nil
      return status
    case "sealed":
      return ["sealed": sealed.latched]
    case "sleep":
      guard owner?.syncSession != nil, let sleeping = arguments["sleeping"] as? Bool else { return [:] }
      NSWorkspace.shared.notificationCenter.post(
        name: sleeping ? NSWorkspace.willSleepNotification : NSWorkspace.didWakeNotification, object: nil)
      return ["ok": true]
    case "create":
      let error = await createFromSettings(folder: folder, inspectionID: nil)
      return ["ok": error == nil, "error": error as Any? ?? NSNull()]
    case "state":
      let fields = ["status", "enabled", "installation", "lastSyncedAt", "profiles", "remoteProfiles", "devices",
        "heldPasswords", "passwordsError", "error", "pending", "syncDeleteNotices"]
      return (presentation ?? [:]).filter { fields.contains($0.key) }
    case "stop":
      guard let installation = presentation?["installation"] as? String else { return ["ok": false] }
      let result = await stopFromSettingsResult(deleteData: arguments["deleteData"] as? Bool == true, installation: installation)
      return ["ok": result != .refused, "result": result.rawValue]
    case "retryDelete":
      guard let id = arguments["id"] as? String else { return ["ok": false] }
      return ["ok": await attemptSyncDeletion(id: id)]
    case "dismissDelete":
      guard let id = arguments["id"] as? String else { return ["ok": false] }
      dismissSyncDeletion(id: id)
      return ["ok": !currentDeleteNotices().contains(where: { $0.id == id })]
    case "profileRecord":
      guard let id = arguments["id"] as? String, let raw = owner?.syncSession?.replica.removalScope else { return [:] }
      let scope = ScopeState(json: raw)
      let key = "prof:\(id)"
      guard let record = scope.records[BookmarkString.encode(key)]?.v else { return ["found": false] }
      return ["found": true, "deleted": record.isNull,
        "name": NativeSyncSettingsProjection.record(key, in: scope)?["n"]?.string as Any? ?? NSNull()]
    case "removeProfile":
      guard let id = arguments["id"] as? String, let token = arguments["token"] as? String,
        let installation = presentation?["installation"] as? String else { return ["ok": false] }
      return ["ok": removeFromSettings(id, token: token, installation: installation)]
    case "setProfile":
      guard let id = arguments["id"] as? String, let enabled = arguments["enabled"] as? Bool else { return [:] }
      return ["ok": await setProfileFromSettings(id, enabled: enabled)]
    case "setType":
      guard let type = arguments["type"] as? String, let enabled = arguments["enabled"] as? Bool else { return [:] }
      return ["ok": await setTypeFromSettings(type, enabled: enabled)]
    case "completePairing":
      guard let owner, let doc = try? NativeSyncInstallationDocument(),
        let transaction = doc.fields["joinTransaction"]?.string else { return ["ok": false] }
      return ["ok": await owner.completeNativePairing(transaction)]
    case "retire":
      guard let owner else { return ["ok": false] }
      return ["ok": await owner.retireNativeSync(redesign: sealed.latched)]
    case "holdRetirement":
      owner?.holdNativeSyncRetirement()
      return ["ok": owner != nil]
    case "holdFolderStatus":
      guard let session = owner?.syncSession, ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"]?.isEmpty == false else {
        return ["ok": false]
      }
      session.holdFolderStatus = true
      return ["ok": true]
    case "resolveHeld":
      guard let restore = arguments["restore"] as? Bool else { return [:] }
      await resolveHeldFromSettings(Settings.defaultProfileID, restore: restore)
      return ["ok": true]
    case "passwords":
      let user = arguments["username"] as? String
      let secret = arguments["secret"] as? String
      let result: (String?, Bool)? = try await nativeSyncReply { receive in
        SolaraCoreEngineBridge.passwordSyncDecryptor { decryptor in
          work.async {
            guard let decryptor, let value = readLogins("", decryptor: decryptor) else { return receive(nil) }
            receive((value.mark, value.logins.contains {
              $0.credential.username == user && $0.credential.password == secret
            }))
          }
        }
      }
      return ["readable": result != nil, "mark": result?.0 as Any? ?? NSNull(), "matches": result?.1 ?? false]
    case "folderEvidence":
      guard owner != nil, let doc = try? NativeSyncInstallationDocument(),
        doc.fields["folder"]?.string == folder, let source = arguments["scope"] as? String else { return [:] }
      let scope: String
      switch source {
      case "app": scope = source
      case "default":
        guard let profile = doc.fields["profiles"]?[Settings.defaultProfileID]?["syncId"]?.string else { return [:] }
        scope = "p:\(profile)"
      default: return [:]
      }
      let vault = try Self.vault(folder)
      let raw = vault.read(scope: scope, skipping: [])
      let listing = sealed.latched ? SealedPasswords.folderListing(raw, keys: vault.keys) : raw
      let files: [[String: Any]] = listing.files.compactMap { entry in
        guard let payload = try? JSONValue.parse(entry.payload) else { return nil }
        let operations: [[String: Any]] = (payload["ops"]?.array ?? []).compactMap { operation in
          guard let key = operation["k"]?.string else { return nil }
          return ["key": key, "deleted": operation["v"] == .null,
            "title": key.hasPrefix("bm:") ? (operation["v"]?["t"]?.string as Any? ?? NSNull()) : NSNull()]
        }
        return ["id": entry.id, "operations": operations, "recordKeys": payload["records"]?.object?.keys ?? [],
          "device": payload["device"]?.string as Any? ?? NSNull(), "publication": payload["publication"]?.int as Any? ?? NSNull()]
      }
      return ["files": files, "pending": listing.pending.count, "damaged": listing.damaged.count]
    default:
      return [:]
    }
  }

  @MainActor public static func rekeyFixtureDigests(_ profile: String) async -> [String]? {
    guard SolaraCoreTestHooksAllowed(), environment["SOLARA_REKEY_FIXTURE"] == "1" else { return nil }
    return await withCheckedContinuation { reply in
      SolaraCoreEngineBridge.passwordSyncDecryptor { decryptor in
        Self.work.async {
          guard let decryptor, !Self.sealed.latched, let read = Self.readLogins(profile, decryptor: decryptor) else {
            reply.resume(returning: nil)
            return
          }
          reply.resume(returning: read.logins.map { login in
            let digest = SHA256.hash(data: Data(login.credential.password.utf8)).map { String(format: "%02x", $0) }.joined()
            return login.credential.username + "=" + digest
          }.sorted())
        }
      }
    }
  }

  @MainActor public static func driverFolderEvidence(_ scope: String) async throws -> [String: Any] {
    guard SolaraCoreTestHooksAllowed(), await startedSettingsOwner() != nil,
      let folder = ProcessInfo.processInfo.environment["SOLARA_SYNC_DEFAULT_FOLDER"],
      let doc = try? NativeSyncInstallationDocument(), doc.fields["folder"]?.string == folder
    else { return ["batches": []] }
    let key: String
    switch scope {
    case "app": key = scope
    case "default":
      guard let profile = doc.fields["profiles"]?[Settings.defaultProfileID]?["syncId"]?.string else { return ["batches": []] }
      key = "p:\(profile)"
    default: return ["batches": []]
    }
    let vault = try Self.vault(folder)
    let raw = vault.read(scope: key, skipping: [])
    let read = sealed.latched ? SealedPasswords.folderListing(raw, keys: vault.keys) : raw
    let batches: [[String: Any]] = read.files.compactMap { entry in
      guard let batch = try? JSONValue.parse(entry.payload), let ops = batch["ops"]?.array else { return nil }
      let operations: [[String: Any]] = ops.compactMap { op in
        guard let name = op["k"]?.string,
          ["bm:", "prof:", "ext:"].contains(where: { name.hasPrefix($0) }) else { return nil }
        let value: [String: Any]? = op["v"]?.object.map { fields in
          Dictionary(uniqueKeysWithValues: ["t", "u", "n", "removed"].compactMap { key -> (String, Any)? in
            guard let field = fields[key],
              let value = try? JSONSerialization.jsonObject(with: Data(field.text().utf8), options: .fragmentsAllowed)
            else { return nil }
            return (key, value)
          })
        }
        return ["key": name, "value": value as Any? ?? NSNull()]
      }
      let digest = SHA256.hash(data: Data(JSONValue.array(ops).text().utf8))
        .map { String(format: "%02x", $0) }.joined()
      return ["scope": key, "device": batch["device"]?.string as Any? ?? NSNull(),
        "seq": batch["seq"]?.int as Any? ?? NSNull(), "digest": digest, "operations": operations]
    }
    return ["batches": batches]
  }
}
#endif

#if SOLARA_NATIVE_ONLY
public typealias SyncModule = SyncDriver
#endif

#if !SOLARA_NATIVE_ONLY
extension SyncDriver {
  @MainActor fileprivate static var installationBusy: Bool {
    driverOwner?.settingsStopping == true || driverOwner?.nativeLifecycleBusy == true
  }

  fileprivate static func writeNativeSyncPreferences(expected: String?, contents: String, module: SyncModule) async -> Bool {
    let fence = await MainActor.run { () -> (@Sendable () -> Bool)? in
      guard Self.nativeInstallationEnabled, ShellApp.quitGeneration <= 0, Self.driverOwner?.nativeLifecycleBusy != true else { return nil }
      guard let fence = Self.syncStoreFence() else { return nil }
      let permit: NativeSyncPermit
      if let owner = Self.driverOwner {
        permit = owner.nativePreferencePermit ?? NativeSyncPermit()
        owner.nativePreferencePermit = permit
      } else {
        permit = module.pendingPreferencePermit ?? NativeSyncPermit()
        module.pendingPreferencePermit = permit
      }
      return { fence() && permit.admitted && ShellApp.quitGeneration <= 0 }
    }
    guard let fence else { return false }
    return (try? await NativeSyncPairing.onWorker {
      try NativeSyncCheckpointStorage.savePreferences(directory: DocumentStore.directoryURL(), expected: expected, contents: contents, admitted: fence)
    }) == true
  }

  fileprivate static func recordedSyncDeleteTarget(account: String, folder: String) -> [String: String]? {
    guard let doc = try? NativeSyncInstallationDocument(), doc.enabled,
      doc.device == account, doc.folder == folder else { return nil }
    let target = Self.recordedDeleteTarget(account: account)
    var result: [String: String] = [:]
    if target?.folder == folder {
      result["tag"] = target?.tag
      result["identity"] = target?.identity
    }
    result["container"] = Self.deleteContainer(doc)
    return result
  }

  fileprivate static func clearStoppedNativeCheckpoint(expected: String) async -> Bool {
    let fence = await MainActor.run { Self.syncStoreFence() }
    guard let fence, !SolaraCoreHost.safeMode else { return false }
    return await Self.clearInactiveCheckpoint(expected: expected, stopped: true, discardRetiredMarker: true, admitted: fence)
  }

  fileprivate static func writeStoppedSyncMetadata(expected: String, contents: String, module: SyncModule) async -> Bool {
    let fence = await MainActor.run { () -> (@Sendable () -> Bool)? in
      guard !SolaraCoreHost.safeMode, ShellApp.quitGeneration <= 0 else { return nil }
      Self.driverOwner?.nativeLifecyclePermit?.revoke()
      if let owner = Self.driverOwner { owner.nativePreferencePermit?.revoke() }
      else { module.pendingPreferencePermit?.revoke() }
      return Self.syncStoreFence()
    }
    guard let fence,
      case .admitted(let prior) = LegacySyncMetadata(.contents(expected)),
      prior["v"] == 1, prior["enabled"] == true, prior["checkpointFormat"] != 1,
      case .admitted(let next) = LegacySyncMetadata(.contents(contents)),
      next["v"] == 1, next["enabled"] == false, next["deviceId"] == .null, next["checkpointFormat"] == nil
    else { return false }
    guard next["stoppedDevice"] == prior["deviceId"] || prior["deviceId"] == .null else { return false }
    let result = await withCheckedContinuation { continuation in
      Self.stopWork.async {
        let saved = try? LocalDocuments.CheckpointFiles(directory: DocumentStore.directoryURL()).withExclusiveAccess(wait: true) {
          try DocumentStore.compareAndWrite("sync.json", expected: Data(expected.utf8), contents: contents) {
            fence() && ShellApp.quitGeneration <= 0
          }
        }
        continuation.resume(returning: saved == true)
      }
    }
    return result
  }
}

public class SyncModule: Module {
  private static let pairingWork = DispatchQueue(label: "solara.sync.pairing.bridge", qos: .utility)
  @MainActor fileprivate var pendingPreferencePermit: NativeSyncPermit?

  public typealias StopResult = SyncDriver.StopResult
  public static var nativeInstallationEnabled: Bool { SyncDriver.nativeInstallationEnabled }
  @MainActor public static var nativeDriverAttached: Bool { SyncDriver.nativeDriverAttached }
  @MainActor public static var presentation: [String: Any]? { SyncDriver.presentation }
  @MainActor public static var damagedStateRepair: NativeSyncDamagedStateRepair { SyncDriver.damagedStateRepair }

  @MainActor public static func prepareAtLaunch() {
    SyncDriver.prepareAtLaunch()
  }

  @MainActor public static func installAtLaunch() {
    SyncDriver.installAtLaunch()
  }

  @MainActor public static func settingsInstallation(_ id: String) -> (generation: Int, device: String)? {
    SyncDriver.settingsInstallation(id)
  }

  @MainActor public static func presentationUpdates() -> AsyncStream<String> {
    SyncDriver.presentationUpdates()
  }

  @MainActor public static func bindSyncStore(
    available: @escaping () -> Bool, storeFence: @escaping () -> (@Sendable () -> Bool)?,
    checkpoint: @escaping () -> (@Sendable () -> Bool)?
  ) {
    SyncDriver.bindSyncStore(available: available, storeFence: storeFence, checkpoint: checkpoint)
  }

  @MainActor public static func bindNativeSyncAdapters(
    store: @escaping () -> Store?, history: NativeSyncHistoryServices,
    engineLoaded: @escaping @MainActor @Sendable (String) -> Bool,
    refreshExtensions: @escaping @MainActor @Sendable (String) -> Void
  ) {
    SyncDriver.bindNativeSyncAdapters(store: store, history: history, engineLoaded: engineLoaded, refreshExtensions: refreshExtensions)
  }

  public static func folderDetails(_ path: String?, joining: Bool = false) -> [String: Any] {
    SyncDriver.folderDetails(path, joining: joining)
  }

  public static func folderDetailsForSettings(_ path: String?, joining: Bool = false) async -> [String: Any] {
    await SyncDriver.folderDetailsForSettings(path, joining: joining)
  }

  @MainActor public static func chooseSyncFolder() async -> String? {
    await SyncDriver.chooseSyncFolder()
  }

  @MainActor public static func inspectSyncCreation(_ folder: String) async -> (id: String, folder: String, candidates: [String], completeness: String) {
    await SyncDriver.inspectSyncCreation(folder)
  }

  @MainActor public static func recoveryWordsFromSettings() async -> [String]? {
    await SyncDriver.recoveryWordsFromSettings()
  }

  @MainActor public static func recoveryQRFromSettings() async -> Data? {
    await SyncDriver.recoveryQRFromSettings()
  }

  @MainActor public static func phraseUnavailableFromSettings() -> String? {
    SyncDriver.phraseUnavailableFromSettings()
  }

  @MainActor public static func recoveryPreviewFromSettings(width: Double) -> Data? {
    SyncDriver.recoveryPreviewFromSettings(width: width)
  }

  @MainActor public static func saveRecoveryKitFromSettings(_ format: String) async -> String? {
    await SyncDriver.saveRecoveryKitFromSettings(format)
  }

  @MainActor public static func copyRecoveryKitFromSettings() {
    SyncDriver.copyRecoveryKitFromSettings()
  }

  @MainActor public static func shareRecoveryKitFromSettings() {
    SyncDriver.shareRecoveryKitFromSettings()
  }

  @MainActor public static func copyRecoveryPhraseFromSettings() {
    SyncDriver.copyRecoveryPhraseFromSettings()
  }

  public static func revealSyncFolder(_ path: String) {
    SyncDriver.revealSyncFolder(path)
  }

  @MainActor public static func prepareOnboardingPairing() async {
    await SyncDriver.prepareOnboardingPairing()
  }

  @MainActor public static func startNativeSync() {
    SyncDriver.startNativeSync()
  }

  @MainActor public static func createFromSettings(folder: String, inspectionID: String?) async -> String? {
    await SyncDriver.createFromSettings(folder: folder, inspectionID: inspectionID)
  }

  @MainActor public static func recoverFromSettings(folder: String, phrase: String) async -> [String: Any] {
    await SyncDriver.recoverFromSettings(folder: folder, phrase: phrase)
  }

  @MainActor public static func addFromSettings(_ id: String) async -> Bool {
    await SyncDriver.addFromSettings(id)
  }

  @MainActor public static func removeFromSettings(_ id: String, token: String, installation: String) -> Bool {
    SyncDriver.removeFromSettings(id, token: token, installation: installation)
  }

  @MainActor public static func stopFromSettings(deleteData: Bool, installation: String) async -> Bool {
    await SyncDriver.stopFromSettings(deleteData: deleteData, installation: installation)
  }

  @MainActor public static func stopFromSettingsResult(deleteData: Bool, installation: String) async -> StopResult {
    await SyncDriver.stopFromSettingsResult(deleteData: deleteData, installation: installation)
  }

  @MainActor public static func acknowledgeProfileTheme(_ profile: String) -> Bool {
    SyncDriver.acknowledgeProfileTheme(profile)
  }

  @MainActor public static func prepareImportedProfileThemeAcknowledgement(_ profile: String) async -> (@MainActor @Sendable () -> Bool)? {
    await SyncDriver.prepareImportedProfileThemeAcknowledgement(profile)
  }

  @MainActor public static func setTypeFromSettings(_ type: String, enabled: Bool) async -> Bool {
    await SyncDriver.setTypeFromSettings(type, enabled: enabled)
  }

  @MainActor public static func setProfileFromSettings(_ id: String, enabled: Bool) async -> Bool {
    await SyncDriver.setProfileFromSettings(id, enabled: enabled)
  }

  @MainActor public static func syncNowFromSettings() async {
    await SyncDriver.syncNowFromSettings()
  }

  @MainActor public static func resolveHeldFromSettings(_ profile: String, restore: Bool) async {
    await SyncDriver.resolveHeldFromSettings(profile, restore: restore)
  }

  @MainActor public static func dismissSyncDeletion(id: String) {
    SyncDriver.dismissSyncDeletion(id: id)
  }

  @MainActor public static func revealSyncDeletion(id: String) async {
    await SyncDriver.revealSyncDeletion(id: id)
  }

  @MainActor public static func retrySyncDeletion(id: String) async {
    await SyncDriver.retrySyncDeletion(id: id)
  }

  @MainActor public static func pauseForApplicationQuit() async {
    await SyncDriver.pauseForApplicationQuit()
  }

  @MainActor public static func resumeAfterApplicationQuit() {
    SyncDriver.resumeAfterApplicationQuit()
  }

  @MainActor public static func canMoveSyncFolder() async -> Bool {
    await SyncDriver.canMoveSyncFolder()
  }

  @MainActor public static func reviewSyncFolderMove() async throws -> (installation: String, devices: [SyncFolderMove.Device])? {
    try await SyncDriver.reviewSyncFolderMove()
  }

  @MainActor public static func moveSyncFolder(installation: String) async -> String? {
    await SyncDriver.moveSyncFolder(installation: installation)
  }

  #if DEBUG
  @MainActor public static func runSyncDriver(_ action: String, _ arguments: [String: Any]) async throws -> [String: Any] {
    try await SyncDriver.runSyncDriver(action, arguments)
  }

  @MainActor public static func rekeyFixtureDigests(_ profile: String) async -> [String]? {
    await SyncDriver.rekeyFixtureDigests(profile)
  }

  @MainActor public static func driverFolderEvidence(_ scope: String) async throws -> [String: Any] {
    try await SyncDriver.driverFolderEvidence(scope)
  }
  #endif

  public func definition() -> ModuleDefinition {
    Name("SolaraSyncAdapter")

    Events("pairingInstallationReady", "nativeSyncProjection", "nativeSyncPresentation", "nativeSyncStalled", "nativeSyncInstallationChanged", "nativeSyncThemeAcknowledged")

    Function("nativeSyncEnabled") { SyncSession.enabled }

    Function("publishPresentation") { (json: String) in
      DispatchQueue.main.async { SyncDriver.publishPresentation(json, from: self) }
    }

    AsyncFunction("nativeSyncStarted") { () async -> Bool in
      await SyncDriver.nativeSyncStarted()
    }

    Function("nativeSyncPresentation") { () -> [String: Any]? in
      let read = { @MainActor in Self.nativeDriverAttached ? Self.presentation.map { ["status": $0["status"] ?? NSNull(), "error": $0["error"] ?? NSNull()] } : nil }
      if Thread.isMainThread { return MainActor.assumeIsolated { read() } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { read() } }
    }

    AsyncFunction("addNativeRemoteProfile") { (id: String) async -> Bool in
      await Self.addFromSettings(id)
    }

    AsyncFunction("runNativeSync") { () async in
      await SyncDriver.driverOwner?.syncSession?.syncNow()
    }

    AsyncFunction("pauseNativeSync") { (interrupt: Bool) async in
      await SyncDriver.driverOwner?.pauseSyncSession(interrupt: interrupt)
    }

    AsyncFunction("resumeNativeSync") { () async in
      await SyncDriver.driverOwner?.syncSession?.resume()
    }

    AsyncFunction("resolveNativeHeldPasswords") { (profile: String, restore: Bool) async -> Bool in
      await SyncDriver.driverOwner?.syncSession?.resolveHeldPasswords(profile, choice: restore ? .restore : .confirm) ?? false
    }

    AsyncFunction("setNativeTypeSynced") { (type: String, enabled: Bool) async -> Bool in
      await SyncDriver.driverOwner?.setTypeFromOwner(type, enabled: enabled) ?? false
    }

    AsyncFunction("setNativeProfileSynced") { (profile: String, enabled: Bool) async -> Bool in
      await SyncDriver.driverOwner?.setProfileFromOwner(profile, enabled: enabled) ?? false
    }

    AsyncFunction("refreshNativeInstallation") { () async -> String in
      await SyncDriver.driverOwner?.refreshNativeInstallation() ?? "busy"
    }

    AsyncFunction("createNativeInstallation") { (folder: String, inspectionID: String?) async -> [String: Any] in
      guard let owner = await SyncDriver.driverOwner else { return ["error": "Sync storage is unavailable."] }
      let result = await owner.createNativeInstallation(folder: folder, inspectionID: inspectionID)
      if result["ok"] as? Bool == true { await owner.installationChanged() }
      return result
    }

    AsyncFunction("recoverNativeInstallation") { (folder: String, phrase: String) async -> [String: Any] in
      guard let owner = await SyncDriver.driverOwner else { return ["error": "unavailable"] }
      let result = await owner.recoverNativeInstallation(folder: folder, phrase: phrase)
      if result["ok"] as? Bool == true { await owner.installationChanged() }
      return result
    }

    Function("removeNativeRemoteProfile") { (id: String, token: String?) -> Bool in
      let remove = { @MainActor in
        guard let owner = SyncDriver.driverOwner, owner.removeNativeRemoteProfile(id, token: token) else { return false }
        owner.installationChanged()
        return true
      }
      if Thread.isMainThread { return MainActor.assumeIsolated { remove() } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { remove() } }
    }

    AsyncFunction("stopNativeInstallation") { (deleteData: Bool, _: Bool) async -> String in
      guard let owner = await SyncDriver.driverOwner else { return StopResult.refused.rawValue }
      let result = await owner.stopNativeInstallation(deleteData: deleteData)
      if result != .refused { await owner.installationChanged() }
      else { await owner.publishDriverPresentation() }
      return result.rawValue
    }

    AsyncFunction("completeNativePairing") { (transaction: String) async -> Bool in
      guard let owner = await SyncDriver.driverOwner else { return false }
      let complete = await owner.completeNativePairing(transaction)
      if complete { await owner.installationChanged() }
      return complete
    }

    AsyncFunction("retireNativeSync") { (redesign: Bool) async -> Bool in
      guard let owner = await SyncDriver.driverOwner else {
        NativeSyncDiagnostic.retirementRefused.log(type: .error)
        return false
      }
      return await owner.retireNativeSync(redesign: redesign)
    }

    Function("nativeSyncMetadataAdmitted") {
      let read = DocumentStore.readResult("sync.json")
      let admitted = read["contents"].map { LegacySyncMetadata(.contents($0)) != .refused } ?? (read["failure"] == nil)
      if !admitted { NativeSyncDiagnostic.cycleAdmissionRefused.log(type: .error) }
      return admitted
    }

    Function("nativeCheckpointPending") {
      FileManager.default.fileExists(atPath: SyncDriver.pairingDataDirectory.appendingPathComponent("sync-checkpoint.nns").path)
    }

    AsyncFunction("writeNativeSyncPreferences") { (expected: String?, contents: String) async -> Bool in
      await SyncDriver.writeNativeSyncPreferences(expected: expected, contents: contents, module: self)
    }

    Function("recordedSyncDeleteTarget") { (account: String, folder: String) -> [String: String]? in
      SyncDriver.recordedSyncDeleteTarget(account: account, folder: folder)
    }

    AsyncFunction("attemptSyncDeletion") { (id: String) async -> Bool in
      await SyncDriver.attemptSyncDeletion(id: id)
    }

    AsyncFunction("clearStoppedNativeCheckpoint") { (expected: String) async -> Bool in
      await SyncDriver.clearStoppedNativeCheckpoint(expected: expected)
    }

    AsyncFunction("writeStoppedSyncMetadata") { (expected: String, contents: String) async -> Bool in
      await SyncDriver.writeStoppedSyncMetadata(expected: expected, contents: contents, module: self)
    }

    AsyncFunction("recoverNativeCheckpoint") { () async -> Bool in
      await SyncDriver.recoverSyncCheckpoint()
    }

    #if DEBUG
    Function("nativeSyncTestSealed") {
      SyncSession.enabled && SyncDriver.dataDirectory != nil && SyncDriver.environment["SOLARA_SYNC_TEST_SEALED"] == "1"
    }

    AsyncFunction("simulateNativeSyncSleep") { (asleep: Bool) async in
      await MainActor.run {
        guard SyncDriver.dataDirectory != nil, SyncDriver.driverOwner?.syncSession != nil else { return }
        NSWorkspace.shared.notificationCenter.post(
          name: asleep ? NSWorkspace.willSleepNotification : NSWorkspace.didWakeNotification, object: nil)
      }
    }

    AsyncFunction("holdNativeSyncRetirement") { () async in
      await SyncDriver.driverOwner?.holdNativeSyncRetirement()
    }

    AsyncFunction("nativeSyncOwnership") { () async -> [String: Any] in
      await SyncDriver.driverOwner?.syncSession?.status() ?? ["claimed": 0, "cycles": 0, "completed": 0, "checkpoints": 0, "inFlight": false]
    }
    #endif

    OnCreate {
      SyncDriver.events.attach(self)
      MainActor.assumeIsolated { Self.prepareAtLaunch() }
      PairingServices.shared.moduleAttached()
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          Self.installAtLaunch()
        }
      }
    }

    Function("invalidatePairing") { (reason: String) in PairingServices.shared.invalidateForSyncSettings(reason) }

    AsyncFunction("pairingInstallationRequest") { () -> [String: Any]? in
      PairingServices.shared.installationHost?.installationRequest()
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("consumePairingInstallation") { (handle: String, priorState: String) throws -> [String: Any] in
      try PairingBridgeFailure.perform { try Self.pairingHost().consumeInstallation(handle: handle, priorState: priorState) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("savePairingInstallation") { (dto: [String: Any]) throws in
      try PairingBridgeFailure.perform { try Self.pairingHost().saveInstallation(dto) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("readPairingInstallation") { (dto: [String: Any]) throws -> [String: Any] in
      try PairingBridgeFailure.perform { try Self.pairingHost().readInstallation(dto) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("recoverPairingInstallation") { () throws -> [String: Any]? in
      try PairingBridgeFailure.perform { try Self.pairingHost().recoverInstallation() }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("stopPairingInstallation") { (dto: [String: Any]?, generation: Double, promise: Promise) in
      PairingServices.shared.invalidateForNativeStop()
      Self.pairingWork.async {
        do {
          guard generation.isFinite, generation >= 0, generation <= 9007199254740991, generation.rounded() == generation else { throw PairingInstallationHost.Failure.invalid }
          try PairingServices.shared.stopInstallation(dto, stopGeneration: UInt64(generation))
          promise.resolve(nil)
        } catch { promise.reject("ERR_PAIRING", "unavailable") }
      }
    }.runOnQueue(.main)

    AsyncFunction("acknowledgePairingInitialization") { (transaction: String, generation: Double) throws in
      try PairingBridgeFailure.perform { try Self.pairingHost().acknowledgeInitialization(transaction: transaction, generation: SyncDriver.pairingGeneration(generation)) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("acknowledgePairingReady") { (transaction: String, generation: Double) throws in
      try PairingBridgeFailure.perform { try Self.pairingHost().acknowledgeReady(transaction: transaction, generation: SyncDriver.pairingGeneration(generation)) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("reconcilePairingApplied") { (operation: [String: Any]) throws -> [String: Any]? in
      try PairingBridgeFailure.perform { try Self.pairingHost().reconcileApplied(operation) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("checkpointPairingApplied") { (operation: [String: Any]) throws -> [String: Any] in
      try PairingBridgeFailure.perform { try Self.pairingHost().checkpointApplied(operation) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("reconcilePairingAppliedJSON") { (operation: String) throws -> [String: Any]? in
      try PairingBridgeFailure.perform { try Self.pairingHost().reconcileApplied(Self.decodePairingOperation(operation)) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("checkpointPairingAppliedJSON") { (operation: String) throws -> [String: Any] in
      try PairingBridgeFailure.perform { try Self.pairingHost().checkpointApplied(Self.decodePairingOperation(operation)) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("folderInfo") { (path: String?) -> [String: Any] in
      Self.folderDetails(path)
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("chooseFolder") { (current: String?, promise: Promise) in
      SyncDriver.pickFolder(current) { path in
        if let path { PairingServices.shared.selectFolder(path) }
        promise.resolve(path)
      }
    }.runOnQueue(.main)

    Function("newDeviceId") { SyncKeys.newFileId() }

    Function("deviceName") { Host.current().localizedName ?? "This Mac" }

    AsyncFunction("inspectCreation") { (folder: String, promise: Promise) in
      SyncCreationAdmission.shared.discover(folder: URL(fileURLWithPath: folder, isDirectory: true)) { inspection in
        promise.resolve(["id": inspection.id, "folder": inspection.folder, "candidates": inspection.candidates, "completeness": inspection.completeness])
      }
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("createSync") { (folder: String, inspectionID: String?, promise: Promise) in
      guard !MainActor.assumeIsolated({ SyncDriver.installationBusy }) else { promise.resolve(nil); return }
      SyncDriver.work.async {
        PairingServices.shared.invalidate("rekey")
        do { promise.resolve(try SyncDriver.createSync(folder: folder, inspectionID: inspectionID)) }
        catch { promise.reject("ERR_SYNC_CREATION", "folderUnavailable") }
      }
    }.runOnQueue(.main)

    AsyncFunction("createPhrase") { (_: String) -> Bool in false }.runOnQueue(SyncDriver.work)

    AsyncFunction("enterPhrase") { (account: String, text: String, folder: String, promise: Promise) in
      guard !MainActor.assumeIsolated({ SyncDriver.installationBusy }) else { promise.resolve(["error": "unavailable"]); return }
      SyncDriver.work.async {
        PairingServices.shared.invalidate("rekey")
        do { promise.resolve(try SyncDriver.enterPhrase(account: account, text: text, folder: folder)) }
        catch { promise.resolve(["error": "interrupted"]) }
      }
    }.runOnQueue(.main)

    AsyncFunction("unlock") { (account: String, promise: Promise) in
      PairingServices.shared.invalidate("key")
      SyncDriver.work.async {
        guard let doc = try? NativeSyncInstallationDocument(), doc.enabled, doc.device == account,
          let entropy = SyncDriver.keyStore.load(account: account), entropy.count == 32, doc.current else { promise.resolve(false); return }
        KeyState.shared.set(entropy, account: account)
        guard let current = try? NativeSyncInstallationDocument(), current.enabled, current.device == account else {
          SyncDriver.forgetActiveKey(account: account)
          promise.resolve(false)
          return
        }
        PairingServices.shared.refresh()
        promise.resolve(true)
      }
    }.runOnQueue(.main)

    AsyncFunction("forget") { (account: String, promise: Promise) in
      SyncDriver.stopWork.async {
        guard !SolaraCoreHost.safeMode else { promise.resolve(nil); return }
        _ = SyncDriver.deleteStopKey(account: account)
        SyncDriver.forgetActiveKey(account: account)
        promise.resolve(nil)
      }
    }.runOnQueue(.main)

    AsyncFunction("phraseUnavailable") { () -> String? in DeviceOwnerCheck.unavailable()?.rawValue }.runOnQueue(.main)

    AsyncFunction("authorizeFolderMove") { (device: String, generation: Int) async -> String? in
      await SyncDriver.authorizeFolderMove(device: device, generation: generation)
    }

    AsyncFunction("chainStatus") { (folder: String) throws -> String in
      try Self.expoValue { try SyncDriver.cycleFolder(folder) }.status
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("resolveCycleFolder") { (folder: String) throws -> [String: String] in
      let route = try Self.expoValue { try SyncDriver.cycleFolder(folder) }
      return ["status": route.status, "folder": route.folder]
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("createChain") { (_: String) throws -> Void in
      throw SyncCreationAdmission.Failure.invalidPermit
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("write") { (folder: String, scope: String, payload: String) throws -> String in
      let vault = try Self.expoValue { try SyncDriver.vault(folder, followMove: false) }
      guard let account = KeyState.shared.currentAccount, let key = KeyState.shared.admittedKey(for: account) else { throw CancellationError() }
      let contents = SyncDriver.sealed.latched ? try Self.refusing { try SealedPasswords.folderPayload(payload, keys: vault.keys) } : payload
      return try vault.writeToExistingChain(scope: scope, payload: Data(contents.utf8), admitted: { key.admitted() })
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("read") { (folder: String, scope: String, known: [String]) throws -> [String: Any] in
      let vault = try Self.expoValue { try SyncDriver.vault(folder, followMove: false) }
      guard vault.chainExists() else { throw CocoaError(.fileReadNoSuchFile) }
      let read = try vault.readFromExistingChain(scope: scope, skipping: known)
      let listing = SyncDriver.sealed.latched ? SealedPasswords.folderListing(read, keys: vault.keys) : read
      return [
        "files": listing.files.map { ["id": $0.id, "payload": String(decoding: $0.payload, as: UTF8.self)] },
        "pending": listing.pending,
        "damaged": listing.damaged.map { ["id": $0.id, "age": $0.age * 1000] },
        "present": listing.present,
      ]
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("remove") { (folder: String, scope: String, ids: [String]) throws in
      let vault = try Self.expoValue { try SyncDriver.vault(folder, followMove: false) }
      guard let account = KeyState.shared.currentAccount, let key = KeyState.shared.admittedKey(for: account) else { throw CancellationError() }
      try vault.removeFromExistingChain(scope: scope, ids: ids, admitted: { key.admitted() })
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("sealLocal") { (text: String, kind: String?, part: String?) throws -> String in
      guard let keys = KeyState.shared.keys else { throw Exception(name: "locked", description: "Sync isn't set up on this Mac.") }
      guard SyncDriver.sealed.latched else {
        return try keys.seal(Data(text.utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: part)).base64EncodedString()
      }
      guard let kind = kind.flatMap(LocalDocuments.Kind.init(rawValue:)) else { throw Self.refusal("the local document's kind is needed once passwords are sealed") }
      return try Self.refusing { try LocalDocuments.seal(text, kind, part: part, keys: keys) }.base64EncodedString()
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("openLocal") { (sealed: String, kind: String?, part: String?) -> String? in
      guard let keys = KeyState.shared.keys, let data = Data(base64Encoded: sealed) else { return nil }
      guard SyncDriver.sealed.latched else {
        return (try? keys.open(data, scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: part))).map { String(decoding: $0, as: UTF8.self) }
      }
      guard let kind = kind.flatMap(LocalDocuments.Kind.init(rawValue:)) else { return nil }
      return LocalDocuments.open(data, kind, part: part, keys: keys)
    }.runOnQueue(SyncDriver.work)

    Function("useSealedPasswords") { SyncDriver.sealed.latch() }

    AsyncFunction("checkSealed") { (values: [[String: Any]]) -> [Bool] in
      guard let keys = KeyState.shared.keys else { return values.map { _ in false } }
      return values.map { SealedPasswords.opens($0, keys: keys) }
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("saveSealedPassword") { (engineProfile: String, origin: String, username: String, sealed: String, replacing: Bool, promise: Promise) in
      guard SyncDriver.sealed.latched, let keys = KeyState.shared.keys, let password = try? keys.openPassword(sealed, origin: origin, username: username) else {
        return promise.resolve(false)
      }
      let ok = { (result: [String: Any]?) in result != nil && result?["error"] == nil }
      let save = {
        SolaraCoreServices.savePassword(profile: engineProfile, origin: origin, username: username, password: password) { promise.resolve(ok($0)) }
      }
      DispatchQueue.main.async {
        guard replacing else { return save() }
        SolaraCoreServices.deletePassword(profile: engineProfile, origin: origin, username: username) { deleted in
          guard ok(deleted) else { return promise.resolve(false) }
          save()
        }
      }
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("migrateLedger") { (ledger: String, scopes: [String: String], state: String, promise: Promise) in
      guard LedgerMigration.needsMigration(ledger) else { return promise.resolve(nil) }
      Self.withPasswordSyncDecryptor(promise) { decryptor -> String? in
        guard SyncDriver.sealed.latched, let keys = KeyState.shared.keys else { return nil }
        do {
          return try LedgerMigration.migrate(ledger, keys: keys) { engineProfile in
            let logins = SyncDriver.readLogins(engineProfile, decryptor: decryptor)?.logins.map { login in
              let c = login.credential
              return (realm: c.realm ?? c.url, username: c.username, password: c.password)
            }
            return LedgerMigration.Profile(
              logins: logins.map(LedgerMigration.logins),
              records: scopes[engineProfile].map { LedgerMigration.records(fromState: state, scope: $0, keys: keys) } ?? [:])
          }
        } catch {
          NSLog("[sync] unable to migrate the password ledger")
          return nil
        }
      }
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("recoveryWords") { (promise: Promise) in
      SyncDriver.disclose(on: SyncDriver.work, complete: { Self.resolve($0, promise: promise) }) { $0 }
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("qrCode") { (promise: Promise) in
      SyncDriver.disclose(on: SyncDriver.work, complete: { Self.resolve($0, promise: promise) }) { words -> String? in
        SyncDriver.recoveryPNG(words).map { "data:image/png;base64," + $0.base64EncodedString() }
      }
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("recoveryKitPreview") { (width: Double) throws -> String? in
      _ = try Self.expoValue { try SyncDriver.words() }
      return SyncDriver.preview(width: CGFloat(width)).map { "data:image/png;base64," + $0.base64EncodedString() }
    }.runOnQueue(.main)

    AsyncFunction("saveRecoveryKit") { (format: String, promise: Promise) in
      SyncDriver.saveKit(format) { Self.resolve($0, promise: promise) }
    }.runOnQueue(.main)

    AsyncFunction("copyRecoveryKit") { (promise: Promise) in
      SyncDriver.copyKit { Self.resolve($0, promise: promise) }
    }.runOnQueue(.main)

    AsyncFunction("shareRecoveryKit") { (promise: Promise) in
      SyncDriver.shareKit { Self.resolve($0, promise: promise) }
    }.runOnQueue(.main)

    AsyncFunction("copyRecoveryPhrase") { (promise: Promise) in
      SyncDriver.copyPhrase { Self.resolve($0, promise: promise) }
    }.runOnQueue(.main)

    AsyncFunction("revealFolder") { (path: String) in Self.revealSyncFolder(path) }.runOnQueue(.main)

    AsyncFunction("readPasswordsWithMark") { (engineProfile: String, promise: Promise) in
      Self.withPasswordSyncDecryptor(promise) { decryptor -> [String: Any]? in
        let sealing = SyncDriver.sealed.latched
        let keys = KeyState.shared.keys
        if sealing && keys == nil { return nil }
        guard let read = SyncDriver.readLogins(engineProfile, decryptor: decryptor) else { return nil }
        do {
          let logins: [[String: Any]] = try read.logins.compactMap { l in
            let c = l.credential
            var login: [String: Any]
            if sealing, let keys {
              guard let origin = SealedPasswords.origin(of: c.realm ?? c.url) else { return nil }
              login = ["origin": origin, "username": c.username, "s": try keys.sealPassword(c.password, origin: origin, username: c.username), "created": c.created ?? 0]
            } else {
              login = ["origin": c.realm ?? c.url, "url": c.url, "username": c.username, "password": c.password, "created": c.created ?? 0]
            }
            if let modified = l.modified { login["modified"] = modified }
            return login
          }
          return ["logins": logins, "mark": read.mark ?? NSNull()]
        } catch {
          NSLog("[sync] unable to seal saved passwords")
          return nil
        }
      }
    }.runOnQueue(SyncDriver.work)

    AsyncFunction("readPasswords") { (engineProfile: String, promise: Promise) in
      Self.withPasswordSyncDecryptor(promise) { decryptor -> [[String: Any]]? in
        guard !SyncDriver.sealed.latched, let read = SyncDriver.readLogins(engineProfile, decryptor: decryptor) else { return nil }
        return read.logins.map { login in
          let c = login.credential
          return ["origin": c.realm ?? c.url, "url": c.url, "username": c.username, "password": c.password, "created": c.created ?? 0]
        }
      }
    }.runOnQueue(SyncDriver.work)
  }

  private static func decodePairingOperation(_ text: String) throws -> [String: Any] {
    guard text.utf8.count <= 65536,
      let operation = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    else { throw PairingInstallationHost.Failure.invalid }
    return operation
  }

  private static func pairingHost() throws -> PairingInstallationHost {
    guard let host = PairingServices.shared.installationHost else { throw PairingInstallationHost.Failure.unavailable }
    return host
  }

  private static func resolve<T>(_ result: Result<T?, Error>, promise: Promise) {
    switch result {
    case .success(let value): promise.resolve(value)
    case .failure(let error): promise.reject(error)
    }
  }

  private static func expoValue<T>(_ body: () throws -> T) throws -> T {
    do { return try body() }
    catch let error as SyncAccessError { throw Exception(name: error.name, description: error.description) }
  }

  private static func refusal(_ reason: String) -> Exception {
    Exception(name: "sealedPasswords", description: reason)
  }

  private static func refusing<T>(_ body: () throws -> T) throws -> T {
    do {
      return try body()
    } catch let refused as PasswordValues.Refused {
      throw refusal(refused.description)
    }
  }

  private static func withPasswordSyncDecryptor<T>(_ promise: Promise, read: @escaping (SolaraCorePasswordSyncDecryptor) -> T?) {
    DispatchQueue.main.async {
      SolaraCoreEngineBridge.passwordSyncDecryptor { decryptor in
        SyncDriver.work.async {
          guard let decryptor else { return promise.resolve(nil) }
          promise.resolve(read(decryptor))
        }
      }
    }
  }
}
#endif
