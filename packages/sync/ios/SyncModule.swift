import AppKit
import CryptoKit
import os
import SolaraCore
import SolaraShell
import ExpoModulesCore
import SolaraImportAdapter
import SolaraModel
import SolaraStore
import SolaraSync
import SolaraSyncCore

public class SyncModule: Module {
  private let state = KeyState.shared
  private let owner = DeviceOwnerCheck()
  private let creation = SyncCreationAdmission.shared
  static let work = DispatchQueue(label: "solara.sync", qos: .utility)
  private static let sealed = SealedPasswords()
  @MainActor private static var pairingAdmission: UUID?
  private static let pairingWork = DispatchQueue(label: "solara.sync.pairing.bridge", qos: .utility)

  @MainActor private var syncSession: SyncSession?
  @MainActor private static weak var syncSessionRuntime: ExpoRuntime?
  @MainActor private static var activeSyncSession: SyncSession?
  @MainActor private static var syncStoreAvailable: () -> Bool = { false }
  @MainActor private static var syncStoreFence: () -> (@Sendable () -> Bool)? = { nil }
  @MainActor private static var nativeSyncStore: () -> Store? = { nil }
  @MainActor private static var nativeSyncServices: NativeSyncServices?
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
    guard SyncSession.enabled else { return }
    nativeSyncStore = store
    nativeSyncServices = NativeSyncServices(history: history, engineLoaded: engineLoaded, refreshExtensions: refreshExtensions)
  }

  @MainActor func makeNativeCycleHost(
    device: String, ledgerPrefix: String, forced: Bool, memory: NativeSyncAdapterMemory,
    intents: NativeExtensionIntents, ownerAdmitted: @escaping @Sendable () -> Bool, durableApply: any SyncDurableApply
  ) -> NativeSyncCycleHost? {
    guard SyncSession.enabled, let runtime = appContext?._runtime, Self.syncSessionRuntime === runtime,
      let session = syncSession, Self.activeSyncSession === session, session.ownsSync, Self.syncStoreAvailable(),
      let store = Self.nativeSyncStore(), let services = Self.nativeSyncServices, let storeFence = Self.syncStoreFence(),
      let installation = state.admittedKey(for: device),
      let directory = try? PairingDurableStore.canonical(DocumentStore.directoryURL()) else { return nil }
    let sealedPasswords = Self.sealed.latched
    return NativeSyncCycleHost(
      store: store, services: services, directory: directory, keys: SyncKeys(entropy: installation.entropy), sealedPasswords: sealedPasswords,
      forced: forced, ledgerPrefix: ledgerPrefix, memory: memory, intents: intents,
      admitted: { storeFence() && installation.admitted() && Self.sealed.latched == sealedPasswords && ownerAdmitted() },
      durableApply: durableApply)
  }

  public func definition() -> ModuleDefinition {
    Name("SolaraSyncAdapter")

    Events("pairingInstallationReady", "nativeSyncCycle", "nativeSyncStalled")

    Function("nativeSyncEnabled") { SyncSession.enabled }

    AsyncFunction("prepareNativeSync") { () async -> Bool in
      let prepared = await self.prepareSyncSession()
      if !prepared && SyncSession.enabled { NativeSyncDiagnostic.swiftClaimRefused.log(type: .error) }
      return prepared
    }

    AsyncFunction("claimNativeSync") { (drained: Bool) async -> Bool in
      await self.claimSyncSession(drained)
    }

    AsyncFunction("scheduleNativeSync") { (delay: Int) async in
      await self.syncSession?.schedule(delay)
    }

    AsyncFunction("runNativeSync") { () async in
      await self.syncSession?.syncNow()
    }

    AsyncFunction("pauseNativeSync") { (interrupt: Bool) async in
      await self.pauseSyncSession(interrupt: interrupt)
    }

    AsyncFunction("resumeNativeSync") { () async in
      await self.syncSession?.resume()
    }

    AsyncFunction("computeNativeSyncCycle") { (ticket: String, forced: Bool, redesign: Bool) async -> String? in
      await self.computeNativeSyncCycle(ticket: ticket, forced: forced, redesign: redesign)
    }

    AsyncFunction("resolveNativeHeldPasswords") { (profile: String, restore: Bool) async -> Bool in
      await self.syncSession?.resolveHeldPasswords(profile, choice: restore ? .restore : .confirm) ?? false
    }

    AsyncFunction("retireNativeSync") { (redesign: Bool) async -> Bool in
      await self.retireNativeSync(redesign: redesign)
    }

    AsyncFunction("acceptNativeSyncCycle") { (ticket: String) async -> Bool in
      await self.syncSession?.accept(ticket) ?? false
    }

    AsyncFunction("finishNativeSyncCycle") { (ticket: String, outcome: String, busy: Double) async in
      await self.syncSession?.finish(ticket, outcome: outcome, busy: busy)
    }

    Function("nativeSyncMetadataAdmitted") {
      let read = DocumentStore.readResult("sync.json")
      let admitted = read["contents"].map { LegacySyncMetadata(.contents($0)) != .refused } ?? (read["failure"] == nil)
      if !admitted { NativeSyncDiagnostic.cycleAdmissionRefused.log(type: .error) }
      return admitted
    }

    Function("nativeCheckpointPending") {
      FileManager.default.fileExists(atPath: Self.pairingDataDirectory.appendingPathComponent("sync-checkpoint.nns").path)
    }

    AsyncFunction("recoverNativeCheckpoint") { () async -> Bool in
      await self.recoverSyncCheckpoint()
    }

    #if DEBUG
    Function("nativeSyncTestSealed") {
      SyncSession.enabled && Self.dataDirectory != nil && Self.environment["SOLARA_SYNC_TEST_SEALED"] == "1"
    }

    AsyncFunction("simulateNativeSyncSleep") { (asleep: Bool) async in
      await MainActor.run {
        guard Self.dataDirectory != nil, self.syncSession != nil else { return }
        NSWorkspace.shared.notificationCenter.post(
          name: asleep ? NSWorkspace.willSleepNotification : NSWorkspace.didWakeNotification, object: nil)
      }
    }

    AsyncFunction("holdNativeSyncRetirement") { () async in
      await self.holdNativeSyncRetirement()
    }

    AsyncFunction("nativeSyncOwnership") { () async -> [String: Any] in
      await self.syncSession?.status() ?? ["claimed": 0, "cycles": 0, "completed": 0, "checkpoints": 0, "inFlight": false]
    }
    #endif

    OnDestroy {
      Task { @MainActor in await self.syncSession?.close() }
    }

    OnCreate {
      let pairing = PairingServices.shared
      pairing.onRequest = { [weak self] in self?.sendEvent("pairingInstallationReady", [:]) }
      pairing.onKeyAvailable = { account, entropy in KeyState.shared.set(entropy, account: account) }
      pairing.bootstrap(dataDirectory: Self.pairingDataDirectory, defaultFolder: Self.defaultFolder, keys: Self.pairingKeyStore, safeMode: { SolaraCoreHost.safeMode })
      pairing.moduleAttached()
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          if Self.pairingAdmission == nil { Self.pairingAdmission = LaunchAdmission.observe { pairing.setPeriodicAdmitted($0) } }
        }
      }
      Self.work.async { Self.removeTemporaryKits() }
    }

    Function("invalidatePairing") { (reason: String) in PairingServices.shared.invalidate(reason) }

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
      PairingServices.shared.invalidate("stop")
      Self.pairingWork.async {
        do {
          guard generation.isFinite, generation >= 0, generation <= 9007199254740991, generation.rounded() == generation else { throw PairingInstallationHost.Failure.invalid }
          try PairingServices.shared.stopInstallation(dto, stopGeneration: UInt64(generation))
          promise.resolve(nil)
        } catch { promise.reject("ERR_PAIRING", "unavailable") }
      }
    }.runOnQueue(.main)

    AsyncFunction("acknowledgePairingInitialization") { (transaction: String, generation: Double) throws in
      try PairingBridgeFailure.perform { try Self.pairingHost().acknowledgeInitialization(transaction: transaction, generation: Self.pairingGeneration(generation)) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("acknowledgePairingReady") { (transaction: String, generation: Double) throws in
      try PairingBridgeFailure.perform { try Self.pairingHost().acknowledgeReady(transaction: transaction, generation: Self.pairingGeneration(generation)) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("reconcilePairingApplied") { (operation: [String: Any]) throws -> [String: Any]? in
      try PairingBridgeFailure.perform { try Self.pairingHost().reconcileApplied(operation) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("checkpointPairingApplied") { (operation: [String: Any]) throws -> [String: Any] in
      try PairingBridgeFailure.perform { try Self.pairingHost().checkpointApplied(operation) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("folderInfo") { (path: String?) -> [String: Any] in
      let url = path.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultFolder
      var isDirectory: ObjCBool = false
      let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
      return [
        "path": url.path,
        "defaultPath": Self.defaultFolder.path,
        "iCloudAvailable": Self.testFolder != nil || SyncFolder.iCloudDriveAvailable,
        "inICloud": SyncFolder.isInICloudDrive(url),
        "exists": exists,
        "writable": exists && FileManager.default.isWritableFile(atPath: url.path),
        "hasSyncData": exists && SyncFolder.hasSyncData(url),
      ]
    }.runOnQueue(Self.work)

    AsyncFunction("chooseFolder") { (current: String?, promise: Promise) in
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
        if response == .OK, let path = panel.url?.path { PairingServices.shared.selectFolder(path); promise.resolve(path) }
        else { promise.resolve(nil) }
      }
    }.runOnQueue(.main)

    Function("newDeviceId") { SyncKeys.newFileId() }

    Function("deviceName") { Host.current().localizedName ?? "This Mac" }

    AsyncFunction("inspectCreation") { (folder: String, promise: Promise) in
      self.creation.discover(folder: URL(fileURLWithPath: folder, isDirectory: true)) { inspection in
        promise.resolve(["id": inspection.id, "folder": inspection.folder, "candidates": inspection.candidates, "completeness": inspection.completeness])
      }
    }.runOnQueue(Self.work)

    AsyncFunction("createSync") { (folder: String, inspectionID: String?, promise: Promise) in
      PairingServices.shared.invalidate("rekey")
      Self.work.async {
        do { promise.resolve(try self.createSync(folder: folder, inspectionID: inspectionID)) }
        catch { promise.reject("ERR_SYNC_CREATION", "folderUnavailable") }
      }
    }.runOnQueue(.main)

    AsyncFunction("createPhrase") { (_: String) -> Bool in false }.runOnQueue(Self.work)

    AsyncFunction("enterPhrase") { (account: String, text: String, folder: String, promise: Promise) in
      PairingServices.shared.invalidate("rekey")
      Self.work.async {
        do { promise.resolve(try self.enterPhrase(account: account, text: text, folder: folder)) }
        catch { promise.resolve(["error": "interrupted"]) }
      }
    }.runOnQueue(.main)

    AsyncFunction("unlock") { (account: String, promise: Promise) in
      PairingServices.shared.invalidate("key")
      Self.work.async {
        guard let entropy = Self.keyStore.load(account: account), entropy.count == 32 else { promise.resolve(false); return }
        self.state.set(entropy, account: account)
        PairingServices.shared.refresh()
        promise.resolve(true)
      }
    }.runOnQueue(.main)

    AsyncFunction("forget") { (account: String, promise: Promise) in
      PairingServices.shared.invalidate("forget")
      Self.work.async {
        guard !SolaraCoreHost.safeMode else { promise.resolve(nil); return }
        Self.keyStore.delete(account: account)
        self.state.set(nil)
        self.owner.revoke()
        Self.removeTemporaryKits()
        promise.resolve(nil)
      }
    }.runOnQueue(.main)

    AsyncFunction("phraseUnavailable") { () -> String? in DeviceOwnerCheck.unavailable()?.rawValue }.runOnQueue(.main)

    AsyncFunction("chainStatus") { (folder: String) throws -> String in
      let vault = try self.vault(folder)
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else { return "unavailable" }
      return vault.chainExists() ? "ok" : "missing"
    }.runOnQueue(Self.work)

    AsyncFunction("createChain") { (_: String) throws -> Void in
      throw SyncCreationAdmission.Failure.invalidPermit
    }.runOnQueue(Self.work)

    AsyncFunction("write") { (folder: String, scope: String, payload: String) throws -> String in
      let vault = try self.vault(folder)
      guard Self.sealed.latched else { return try vault.write(scope: scope, payload: Data(payload.utf8)) }
      return try vault.write(scope: scope, payload: Data(try Self.refusing { try SealedPasswords.folderPayload(payload, keys: vault.keys) }.utf8))
    }.runOnQueue(Self.work)

    AsyncFunction("read") { (folder: String, scope: String, known: [String]) throws -> [String: Any] in
      let vault = try self.vault(folder)
      let read = vault.read(scope: scope, skipping: Set(known))
      let listing = Self.sealed.latched ? SealedPasswords.folderListing(read, keys: vault.keys) : read
      return [
        "files": listing.files.map { ["id": $0.id, "payload": String(decoding: $0.payload, as: UTF8.self)] },
        "pending": listing.pending,
        "damaged": listing.damaged.map { ["id": $0.id, "age": $0.age * 1000] },
        "present": listing.present,
      ]
    }.runOnQueue(Self.work)

    AsyncFunction("remove") { (folder: String, scope: String, ids: [String]) throws in
      try self.vault(folder).remove(scope: scope, ids: ids)
    }.runOnQueue(Self.work)

    AsyncFunction("deleteChain") { (folder: String, promise: Promise) in
      PairingServices.shared.invalidate("stop")
      Self.work.async {
        do { try self.vault(folder).deleteChain(); promise.resolve(nil) }
        catch { promise.reject("ERR_SYNC_DELETE", "folderUnavailable") }
      }
    }.runOnQueue(.main)

    AsyncFunction("sealLocal") { (text: String, kind: String?, part: String?) throws -> String in
      guard let keys = self.state.keys else { throw Exception(name: "locked", description: "Sync isn't set up on this Mac.") }
      guard Self.sealed.latched else {
        return try keys.seal(Data(text.utf8), scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: part)).base64EncodedString()
      }
      guard let kind = kind.flatMap(LocalDocuments.Kind.init(rawValue:)) else { throw Self.refusal("the local document's kind is needed once passwords are sealed") }
      return try Self.refusing { try LocalDocuments.seal(text, kind, part: part, keys: keys) }.base64EncodedString()
    }.runOnQueue(Self.work)

    AsyncFunction("openLocal") { (sealed: String, kind: String?, part: String?) -> String? in
      guard let keys = self.state.keys, let data = Data(base64Encoded: sealed) else { return nil }
      guard Self.sealed.latched else {
        return (try? keys.open(data, scopeTag: "local", fileId: LocalDocuments.legacyFileId(part: part))).map { String(decoding: $0, as: UTF8.self) }
      }
      guard let kind = kind.flatMap(LocalDocuments.Kind.init(rawValue:)) else { return nil }
      return LocalDocuments.open(data, kind, part: part, keys: keys)
    }.runOnQueue(Self.work)

    Function("useSealedPasswords") { Self.sealed.latch() }

    AsyncFunction("checkSealed") { (values: [[String: Any]]) -> [Bool] in
      guard let keys = self.state.keys else { return values.map { _ in false } }
      return values.map { SealedPasswords.opens($0, keys: keys) }
    }.runOnQueue(Self.work)

    AsyncFunction("saveSealedPassword") { (engineProfile: String, origin: String, username: String, sealed: String, replacing: Bool, promise: Promise) in
      guard Self.sealed.latched, let keys = self.state.keys, let password = try? keys.openPassword(sealed, origin: origin, username: username) else {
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
    }.runOnQueue(Self.work)

    AsyncFunction("migrateLedger") { (ledger: String, scopes: [String: String], state: String, promise: Promise) in
      guard LedgerMigration.needsMigration(ledger) else { return promise.resolve(nil) }
      Self.withPasswordSyncDecryptor(promise) { decryptor -> String? in
        guard Self.sealed.latched, let keys = self.state.keys else { return nil }
        do {
          return try LedgerMigration.migrate(ledger, keys: keys) { engineProfile in
            let logins = Self.readLogins(engineProfile, decryptor: decryptor)?.logins.map { login in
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
    }.runOnQueue(Self.work)

    AsyncFunction("recoveryWords") { (promise: Promise) in
      self.disclose(promise, on: Self.work) { words in words }
    }.runOnQueue(Self.work)

    AsyncFunction("qrCode") { (promise: Promise) in
      self.disclose(promise, on: Self.work) { words -> String? in
        guard let image = RecoveryKit.qrCode(words: words), let png = RecoveryKit.png(image) else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
      }
    }.runOnQueue(Self.work)

    AsyncFunction("recoveryKitPreview") { (width: Double) throws -> String? in
      _ = try self.words()
      return Self.preview(width: CGFloat(width))
    }.runOnQueue(.main)

    AsyncFunction("saveRecoveryKit") { (format: String, promise: Promise) in
      guard !SolaraCoreHost.safeMode else { return promise.reject("safe mode", "Sync is paused in safe mode.") }
      guard (try? self.words()) != nil else { return promise.reject("locked", "Sync isn't set up on this Mac.") }
      let panel = NSSavePanel()
      let text = format == "text"
      panel.nameFieldStringValue = text ? RecoveryKit.textName : RecoveryKit.pdfName
      panel.allowedContentTypes = [text ? .plainText : .pdf]
      panel.canCreateDirectories = true
      panel.begin { response in
        guard response == .OK, let url = panel.url else { return promise.resolve(nil) }
        self.disclose(promise, on: .main) { words -> String? in
          try Self.kit(words, text: text).write(to: url, options: [.atomic])
          return url.path
        }
      }
    }.runOnQueue(.main)

    AsyncFunction("copyRecoveryKit") { (promise: Promise) in
      self.disclose(promise, on: .main) { words -> Bool in
        let url = try Self.temporaryKit(words)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
        return true
      }
    }.runOnQueue(.main)

    AsyncFunction("shareRecoveryKit") { (promise: Promise) in
      self.disclose(promise, on: .main) { words -> Bool in
        let presenting = NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && $0.attachedSheet != nil }?.attachedSheet
          ?? NSApp.windows.first { $0.isVisible && $0.title == "Settings" } ?? NSApp.windows.first(where: \.isVisible)
        guard let window = presenting, let view = window.contentView else { return false }
        let url = try Self.temporaryKit(words)
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        NSSharingServicePicker(items: [url]).show(relativeTo: NSRect(origin: point, size: .zero), of: view, preferredEdge: .minY)
        return true
      }
    }.runOnQueue(.main)

    AsyncFunction("copyRecoveryPhrase") { (promise: Promise) in
      self.disclose(promise, on: .main) { words -> Bool in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")], owner: nil)
        pasteboard.setString(words.joined(separator: " "), forType: .string)
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        return true
      }
    }.runOnQueue(.main)

    AsyncFunction("revealFolder") { (path: String) in
      if ProcessInfo.processInfo.environment["SOLARA_BACKGROUND"] == "1" { return NSLog("[sync] background instance, not revealing %@", path) }
      NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: true)])
    }.runOnQueue(.main)

    AsyncFunction("readPasswordsWithMark") { (engineProfile: String, promise: Promise) in
      Self.withPasswordSyncDecryptor(promise) { decryptor -> [String: Any]? in
        let sealing = Self.sealed.latched
        let keys = self.state.keys
        if sealing && keys == nil { return nil }
        guard let read = Self.readLogins(engineProfile, decryptor: decryptor) else { return nil }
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
    }.runOnQueue(Self.work)

    AsyncFunction("readPasswords") { (engineProfile: String, promise: Promise) in
      Self.withPasswordSyncDecryptor(promise) { decryptor -> [[String: Any]]? in
        guard !Self.sealed.latched, let read = Self.readLogins(engineProfile, decryptor: decryptor) else { return nil }
        return read.logins.map { login in
          let c = login.credential
          return ["origin": c.realm ?? c.url, "url": c.url, "username": c.username, "password": c.password, "created": c.created ?? 0]
        }
      }
    }.runOnQueue(Self.work)
  }

  private func disclose<T>(_ promise: Promise, on queue: DispatchQueue, _ reveal: @escaping ([String]) throws -> T?) {
    guard state.entropy != nil else { return promise.reject("locked", "Sync isn't set up on this Mac.") }
    owner.disclose(reason: "show your sync recovery phrase", current: { self.state.entropy }) { entropy in
      queue.async {
        guard let entropy, self.state.entropy == entropy else { return promise.resolve(nil) }
        do {
          promise.resolve(try reveal(RecoveryPhrase.words(for: entropy)))
        } catch {
          promise.reject(error)
        }
      }
    }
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
        Self.work.async {
          guard let decryptor else { return promise.resolve(nil) }
          promise.resolve(read(decryptor))
        }
      }
    }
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

  private func vault(_ folder: String) throws -> SyncVault {
    guard !SolaraCoreHost.safeMode else { throw Exception(name: "safe mode", description: "Sync is paused in safe mode.") }
    guard let keys = state.keys else { throw Exception(name: "locked", description: "Sync isn't set up on this Mac.") }
    return SyncVault(folder: URL(fileURLWithPath: folder, isDirectory: true), keys: keys)
  }

  private func words() throws -> [String] {
    guard let entropy = state.entropy else { throw Exception(name: "locked", description: "Sync isn't set up on this Mac.") }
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

  private static func preview(width: CGFloat) -> String? {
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
    guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
    return "data:image/png;base64," + png.base64EncodedString()
  }

  private func createSync(folder: String, inspectionID: String?) throws -> String? {
      guard !SolaraCoreHost.safeMode else { return nil }
      let url = URL(fileURLWithPath: folder, isDirectory: true)
      let finish = try self.creation.admit(folder: url, inspectionID: inspectionID)
      defer { finish() }
      let account = SyncKeys.newFileId()
      let entropy = RecoveryPhrase.generateEntropy()
      guard Self.keyStore.save(entropy, account: account) else { return nil }
      do {
        try self.creation.commit(folder: url, reservation: finish) {
          let vault = SyncVault(folder: url, keys: SyncKeys(entropy: entropy))
          guard !vault.chainExists() else { throw SyncCreationAdmission.Failure.changed }
          try vault.createChain()
        }
      } catch {
        Self.keyStore.delete(account: account)
        throw SyncCreationAdmission.Failure.changed
      }
      self.owner.revoke()
      self.state.set(entropy, account: account)
      PairingServices.shared.keyActivated()
      return account
  }

  private func enterPhrase(account: String, text: String, folder: String) throws -> [String: Any] {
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
      let folderURL = URL(fileURLWithPath: folder, isDirectory: true)
      if !SyncVault(folder: folderURL, keys: SyncKeys(entropy: entropy)).chainExists() {
        return ["error": SyncFolder.hasSyncData(folderURL) ? "mismatch" : "noData"]
      }
      guard Self.keyStore.save(entropy, account: account) else { return ["error": "keychain"] }
      self.owner.revoke()
      self.state.set(entropy, account: account)
      PairingServices.shared.keyActivated()
      return ["ok": true]
  }

  private static func pairingHost() throws -> PairingInstallationHost {
    guard let host = PairingServices.shared.installationHost else { throw PairingInstallationHost.Failure.unavailable }
    return host
  }

  #if DEBUG
  @MainActor private func holdNativeSyncRetirement() {
    guard ProcessInfo.processInfo.environment["SOLARA_DATA_DIR"]?.isEmpty == false else { return }
    syncSession?.holdRetirement = true
  }
  #endif

  @MainActor private func retireNativeSync(redesign: Bool) async -> Bool {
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

  @MainActor private func computeNativeSyncCycle(ticket: String, forced: Bool, redesign: Bool) async -> String? {
    guard let session = syncSession, let permit = session.beginReplica(ticket) else {
      NativeSyncDiagnostic.cycleAdmissionRefused.log(type: .error)
      return nil
    }
    return await runNativeReplica(session: session, permit: permit, ticket: ticket, forced: forced, redesign: redesign, retiring: false)
  }

  @MainActor private func runNativeReplica(
    session: SyncSession, permit: NativeSyncPermit, ticket: String?, forced: Bool, redesign: Bool, retiring: Bool
  ) async -> String? {
    guard permit.admitted,
      let storeFence = Self.syncStoreFence(), let services = Self.nativeSyncServices,
      DocumentStore.flush(),
      let directory = try? DocumentStore.directoryURL(), let text = DocumentStore.readDurable("sync.json"),
      case .admitted(let metadata) = LegacySyncMetadata(.contents(text)),
      let device = metadata["deviceId"]?.string.flatMap(NativeWireKeys.decode),
      let folder = metadata["folder"]?.string.flatMap(NativeWireKeys.decode),
      let installation = state.admittedKey(for: device)
    else {
      NativeSyncDiagnostic.cycleAdmissionRefused.log(type: .error)
      return nil
    }

    let sealed = Self.sealed.latched
    let admitted: @Sendable () -> Bool = {
      permit.admitted && storeFence() && installation.admitted() && Self.sealed.latched == sealed
    }
    let keys = SolaraSyncCore.SyncKeys(entropy: installation.entropy)
    let transport = NativeSyncFolderTransport(
      folder: URL(fileURLWithPath: folder, isDirectory: true), keys: keys, sealedPasswords: sealed, admitted: admitted)
    let anchor = OSAllocatedUnfairLock<(@Sendable () -> Bool)?>(initialState: nil)
    let setupAt = metadata["setupAt"]?.number ?? 0
    let prefix = "\(folder)\n\(device)@\(JSONValue.number(setupAt).text())\n"
    let replica = session.replica
    replica.bind(prefix)
    let durable = NativeSyncApplyFence(admitted: admitted)
    guard let host = makeNativeCycleHost(
      device: device, ledgerPrefix: prefix, forced: forced, memory: replica.adapters, intents: replica.intents,
      ownerAdmitted: admitted, durableApply: durable)
    else {
      NativeSyncDiagnostic.cycleHostRefused.log(type: .error)
      return nil
    }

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
        let status = try await transport.chainStatus()
        try requireNativeSync(admitted)
        guard status == "ok" else {
          NativeSyncDiagnostic.chainRefused.log()
          return JSONValue.object(["status": .string(status)]).text()
        }
        let storage = try NativeSyncCheckpointStorage(
          directory: directory, keys: keys, admitted: admitted,
          pruningIsAnchored: { anchor.withLock { $0?() == true } },
          boundary: Self.nativeSyncBoundary(directory: directory))
        let now = (Date().timeIntervalSince1970 * 1000).rounded(.down)
        failure = .recoveryFailed
        let admission = try await storage.admitLive(sealedPasswords: sealed, now: now)
        try requireNativeSync(admitted)
        let recovery = admission.recovery
        var document = recovery.document
        guard document["deviceId"] == metadata["deviceId"], document["folder"] == metadata["folder"],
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
          clock: document["clock"]?.string, joining: document["joining"] == true, retiring: retiring, redesign: redesign, nativeWorkspace: true,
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
        try await admission.checkpoint.save(document: document, pruning: pruning)
        try requireNativeSync(admitted)
        let refused = result.scopes.values.reduce(0) { $0 + ($1["wireRefusals"]?.array?.count ?? 0) }
        if refused > 0 { NativeSyncDiagnostic.wireRefused.log(count: refused) }
        replica.update(result)
        session.checkpointSaved()
        let saved = try JSONValue.parseBookmark(DocumentStore.readDurable("sync.json") ?? "", strictSyntax: true)
        return NativeSyncReplica.projection(saved: saved, result: result, heldPasswords: replica.adapters.heldPasswords, ledgerPause: ledgerPause)
      }
    } catch {
      failure.log(type: .error)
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

  @MainActor private func recoverSyncCheckpoint() async -> Bool {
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

  @MainActor private func pauseSyncSession(interrupt: Bool) async {
    if let session = syncSession {
      await session.pause(interrupt: interrupt)
    } else if interrupt {
      await Self.activeSyncSession?.pause(interrupt: true)
    }
  }

  @MainActor private func prepareSyncSession() async -> Bool {
    guard SyncSession.enabled, Self.syncStoreAvailable(), !SolaraCoreHost.safeMode,
      let runtime = appContext?._runtime, Self.syncSessionRuntime !== runtime
    else { return false }
    await Self.activeSyncSession?.close()
    return appContext?._runtime === runtime && Self.syncSessionRuntime !== runtime
  }

  @MainActor private func claimSyncSession(_ drained: Bool) async -> Bool {
    guard await prepareSyncSession(), let runtime = appContext?._runtime, Self.syncSessionRuntime !== runtime else {
      if SyncSession.enabled { NativeSyncDiagnostic.swiftClaimRefused.log(type: .error) }
      return false
    }
    Self.syncSessionRuntime = runtime
    let session = SyncSession(eligible: Self.syncStoreAvailable) { [weak self] event, body in
      self?.sendEvent(event, body)
    }
    syncSession = session
    Self.activeSyncSession = session
    let claimed = (try? await session.claim(legacyDrained: drained)) == true
    if claimed {
      NativeSyncDiagnostic.swiftClaimed.log()
    } else {
      NativeSyncDiagnostic.swiftClaimRefused.log(type: .error)
    }
    return claimed
  }

  private static func pairingGeneration(_ value: Double) throws -> UInt64 {
    guard value.isFinite, value >= 0, value <= 9007199254740991, value.rounded() == value else { throw PairingInstallationHost.Failure.invalid }
    return UInt64(value)
  }

  private static var pairingKeyStore: PairingInstallationKeyStoring {
    if let dataDirectory { return FileKeyStore(directory: dataDirectory) }
    return KeychainKeyStore(service: KeychainKeyStore.service(info: Bundle.main.infoDictionary))
  }

  private static var pairingDataDirectory: URL {
    dataDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(Bundle.main.bundleIdentifier ?? "Solara", isDirectory: true)
  }

  private static let environment = ProcessInfo.processInfo.environment
  private static let dataDirectory = environment["SOLARA_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
  private static let testFolder = environment["SOLARA_SYNC_DEFAULT_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) }

  private static let productName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Solara"

  static var defaultFolder: URL {
    if let testFolder { return testFolder }
    if let dataDirectory { return dataDirectory.appendingPathComponent("\(productName) Sync", isDirectory: true) }
    return SyncFolder.iCloudDrive.appendingPathComponent("\(productName) Sync", isDirectory: true)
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

  func admittedKey(for device: String) -> (entropy: Data, admitted: @Sendable () -> Bool)? {
    lock.withLock {
      guard let entropy = _entropy, account.map(JSKey.init) == JSKey(device) else { return nil }
      let captured = generation
      return (entropy, { self.lock.withLock { self.generation == captured } })
    }
  }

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
