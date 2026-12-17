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
  public static var nativeInstallationEnabled: Bool {
    if ReactNativeLaunch.startsThisLaunch { return NativeSyncSelection.enabled }
    return NativeSyncSelection.latch.decided == .swift
  }
  @MainActor private static var driverOwner: SyncModule?
  @MainActor private static weak var expoInstance: SyncModule?
  @MainActor private static var driverStoreObserver: Int?
  @MainActor private static var driverStartPending = false
  @MainActor private static var driverDeclined = false
  @MainActor private static var driverClaimed: Bool?
  @MainActor private static var driverWaiters: [CheckedContinuation<Bool, Never>] = []
  @MainActor private var isDriver: Bool { Self.driverOwner === self }
  @MainActor private var driver: SyncModule { Self.driverOwner ?? self }
  private let state = KeyState.shared
  private static let owner = DeviceOwnerCheck()
  private let creation = SyncCreationAdmission.shared
  static let work = DispatchQueue(label: "solara.sync", qos: .utility)
  private static let sealed = SealedPasswords()
  @MainActor private static var pairingAdmission: UUID?
  static let events = ModuleEvents()
  @MainActor private static var prepared = false

  @MainActor public static func prepareAtLaunch() {
    guard !prepared, ReactNativeLaunch.startsThisLaunch || driverOwner != nil else { return }
    prepared = true
    if Self.hasSegmentedInstallation() { NativeSyncSelection.latch.requireSwift() }
    let pairing = PairingServices.shared
    let events = events
    pairing.onRequest = {
      events.send("pairingInstallationReady", [:])
      Task { @MainActor in await driverOwner?.resumeDriver() }
    }
    pairing.onKeyAvailable = { account, entropy in KeyState.shared.set(entropy, account: account) }
    pairing.bootstrap(dataDirectory: pairingDataDirectory, defaultFolder: defaultFolder, keys: pairingKeyStore,
                      safeMode: { SolaraCoreHost.safeMode }, legacyAcknowledgements: NativeSyncSelection.latch.usesJavaScript)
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
  private static let pairingWork = DispatchQueue(label: "solara.sync.pairing.bridge", qos: .utility)

  @MainActor private var syncSession: SyncSession?
  @MainActor private var nativeLifecyclePermit: NativeSyncPermit?
  @MainActor private var nativeLifecycleBusy: Bool { nativeLifecyclePermit != nil }
  @MainActor private var nativeReadyTransaction: String?
  @MainActor private static var activeSyncSession: SyncSession?
  @MainActor private static var legacyLifecycleRecovery: Task<Bool, Never>?
  @MainActor private static var syncStoreAvailable: () -> Bool = { false }
  @MainActor private static var syncStoreFence: () -> (@Sendable () -> Bool)? = { nil }
  @MainActor private static var nativeSyncStore: () -> Store? = { nil }
  @MainActor private static var nativeSyncServices: NativeSyncServices?
  @MainActor private static weak var presentationOwner: SyncModule?
  @MainActor private static var presentationStreams: [UUID: AsyncStream<String>.Continuation] = [:]
  @MainActor private static var presentationJSON = "{}"
  @MainActor public private(set) static var presentation: [String: Any]?
  @MainActor public private(set) static var damagedStateRepair: NativeSyncDamagedStateRepair = .none
  @MainActor private static var damagedInstallation: String?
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
    guard let encoded = try? JSONSerialization.data(withJSONObject: fields ?? [:], options: [.sortedKeys]),
          let json = String(data: encoded, encoding: .utf8), json != presentationJSON else { return }
    presentation = fields
    presentationJSON = json
    for continuation in presentationStreams.values { continuation.yield(json) }
  }

  @MainActor private func publishPresentation(_ json: String) {
    guard Self.presentationOwner === self,
          var fields = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
          let generation = fields.removeValue(forKey: "generation") as? Int else { return }
    let device = fields.removeValue(forKey: "deviceId") as? String
    if device != presentedDevice || generation != presentedGeneration {
      presentedInstallation = UUID().uuidString
      presentedDevice = device
      presentedGeneration = generation
    }
    fields["installation"] = presentedInstallation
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

  public func definition() -> ModuleDefinition {
    Name("SolaraSyncAdapter")

    Events("pairingInstallationReady", "nativeSyncProjection", "nativeSyncPresentation", "nativeSyncStalled", "nativeSyncInstallationChanged", "nativeSyncThemeAcknowledged")

    AsyncFunction("decideSyncEngine") { () async -> String in
      await Self.decideSyncEngine()
    }

    Function("nativeSyncEnabled") { SyncSession.enabled }

    Function("publishPresentation") { (json: String) in
      DispatchQueue.main.async { self.publishPresentation(json) }
    }

    AsyncFunction("nativeSyncStarted") { () async -> Bool in
      await Self.nativeSyncStarted()
    }

    Function("nativeSyncPresentation") { () -> [String: Any]? in
      let read = { @MainActor in Self.driverOwner == nil ? nil : Self.presentation.map { ["status": $0["status"] ?? NSNull(), "error": $0["error"] ?? NSNull()] } }
      if Thread.isMainThread { return MainActor.assumeIsolated { read() } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { read() } }
    }

    AsyncFunction("addNativeRemoteProfile") { (id: String) async -> Bool in
      await Self.addFromSettings(id)
    }

    AsyncFunction("runNativeSync") { () async in
      await self.driver.syncSession?.syncNow()
    }

    AsyncFunction("pauseNativeSync") { (interrupt: Bool) async in
      await self.driver.pauseSyncSession(interrupt: interrupt)
    }

    AsyncFunction("resumeNativeSync") { () async in
      await self.driver.syncSession?.resume()
    }

    AsyncFunction("resolveNativeHeldPasswords") { (profile: String, restore: Bool) async -> Bool in
      await self.driver.syncSession?.resolveHeldPasswords(profile, choice: restore ? .restore : .confirm) ?? false
    }

    AsyncFunction("setNativeTypeSynced") { (type: String, enabled: Bool) async -> Bool in
      await self.driver.setTypeFromOwner(type, enabled: enabled)
    }

    AsyncFunction("setNativeProfileSynced") { (profile: String, enabled: Bool) async -> Bool in
      await self.driver.setProfileFromOwner(profile, enabled: enabled)
    }

    AsyncFunction("refreshNativeInstallation") { () async -> String in
      await self.driver.refreshNativeInstallation()
    }

    AsyncFunction("createNativeInstallation") { (folder: String, inspectionID: String?) async -> [String: Any] in
      let owner = await self.driver
      let result = await owner.createNativeInstallation(folder: folder, inspectionID: inspectionID)
      if result["ok"] as? Bool == true { await owner.installationChanged() }
      return result
    }

    AsyncFunction("recoverNativeInstallation") { (folder: String, phrase: String) async -> [String: Any] in
      let owner = await self.driver
      let result = await owner.recoverNativeInstallation(folder: folder, phrase: phrase)
      if result["ok"] as? Bool == true { await owner.installationChanged() }
      return result
    }

    Function("removeNativeRemoteProfile") { (id: String, token: String?) -> Bool in
      let remove = { @MainActor in
        let owner = self.driver
        guard owner.removeNativeRemoteProfile(id, token: token) else { return false }
        owner.installationChanged()
        return true
      }
      if Thread.isMainThread { return MainActor.assumeIsolated { remove() } }
      return DispatchQueue.main.sync { MainActor.assumeIsolated { remove() } }
    }

    AsyncFunction("stopNativeInstallation") { (deleteData: Bool, redesign: Bool) async -> Bool in
      let owner = await self.driver
      let stopped = await owner.stopNativeInstallation(deleteData: deleteData, redesign: redesign)
      if stopped { await owner.installationChanged() }
      return stopped
    }

    AsyncFunction("completeNativePairing") { (transaction: String) async -> Bool in
      let owner = await self.driver
      let complete = await owner.completeNativePairing(transaction)
      if complete { await owner.installationChanged() }
      return complete
    }

    AsyncFunction("retireNativeSync") { (redesign: Bool) async -> Bool in
      await self.driver.retireNativeSync(redesign: redesign)
    }

    Function("nativeSyncMetadataAdmitted") {
      let read = DocumentStore.readResult("sync.json")
      let admitted = read["contents"].map { LegacySyncMetadata(.contents($0)) != .refused } ?? (read["failure"] == nil)
      if !admitted { NativeSyncDiagnostic.cycleAdmissionRefused.log(type: .error) }
      return admitted
    }

    Function("nativeLifecyclePending") {
      let read = DocumentStore.readResult("sync-lifecycle.json")
      return read["failure"] != nil || read["contents"]?.isEmpty == false
    }

    AsyncFunction("recoverNativeLifecycleForLegacy") { () async -> Bool in
      await self.recoverNativeLifecycleForLegacy()
    }

    Function("nativeCheckpointPending") {
      FileManager.default.fileExists(atPath: Self.pairingDataDirectory.appendingPathComponent("sync-checkpoint.nns").path)
    }

    AsyncFunction("writeNativeSyncPreferences") { (expected: String?, contents: String) async -> Bool in
      let fence = await MainActor.run { () -> (@Sendable () -> Bool)? in
        guard Self.nativeInstallationEnabled, ShellApp.quitGeneration <= 0, !self.driver.nativeLifecycleBusy else { return nil }
        return Self.syncStoreFence()
      }
      guard let fence else { return false }
      return (try? await NativeSyncPairing.onWorker {
        try NativeSyncCheckpointStorage.savePreferences(directory: DocumentStore.directoryURL(), expected: expected, contents: contents) {
          fence() && ShellApp.quitGeneration <= 0
        }
      }) == true
    }

    AsyncFunction("clearStoppedNativeCheckpoint") { (expected: String) async -> Bool in
      let fence = await MainActor.run { Self.syncStoreFence() }
      guard let fence, !SolaraCoreHost.safeMode else { return false }
      return await Self.clearInactiveCheckpoint(expected: expected, stopped: true, admitted: fence)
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
        guard Self.dataDirectory != nil, self.driver.syncSession != nil else { return }
        NSWorkspace.shared.notificationCenter.post(
          name: asleep ? NSWorkspace.willSleepNotification : NSWorkspace.didWakeNotification, object: nil)
      }
    }

    AsyncFunction("holdNativeSyncRetirement") { () async in
      await self.driver.holdNativeSyncRetirement()
    }

    AsyncFunction("nativeSyncOwnership") { () async -> [String: Any] in
      await self.driver.syncSession?.status() ?? ["claimed": 0, "cycles": 0, "completed": 0, "checkpoints": 0, "inFlight": false]
    }
    #endif

    OnDestroy {
      Task { @MainActor in
        self.nativeLifecyclePermit?.revoke()
        if Self.presentationOwner === self {
          Self.owner.revoke()
          Self.presentationOwner = nil
          Self.publishPresentation(nil)
        }
        await self.syncSession?.close()
      }
    }

    OnCreate {
      Self.events.attach(self)
      MainActor.assumeIsolated { Self.prepareAtLaunch() }
      PairingServices.shared.moduleAttached()
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          Self.expoInstance = self
          if Self.driverDeclined {
            if Self.presentationOwner !== self { Self.owner.revoke() }
            Self.presentationOwner = self
            Self.publishPresentation(nil)
          }
          Self.installAtLaunch()
        }
      }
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

    AsyncFunction("reconcilePairingAppliedJSON") { (operation: String) throws -> [String: Any]? in
      try PairingBridgeFailure.perform { try Self.pairingHost().reconcileApplied(Self.decodePairingOperation(operation)) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("checkpointPairingAppliedJSON") { (operation: String) throws -> [String: Any] in
      try PairingBridgeFailure.perform { try Self.pairingHost().checkpointApplied(Self.decodePairingOperation(operation)) }
    }.runOnQueue(Self.pairingWork)

    AsyncFunction("folderInfo") { (path: String?) -> [String: Any] in
      Self.folderDetails(path)
    }.runOnQueue(Self.work)

    AsyncFunction("chooseFolder") { (current: String?, promise: Promise) in
      Self.pickFolder(current) { path in
        if let path { PairingServices.shared.selectFolder(path) }
        promise.resolve(path)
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
        Self.owner.revoke()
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
      Self.disclose(on: Self.work, complete: { Self.resolve($0, promise: promise) }) { $0 }
    }.runOnQueue(Self.work)

    AsyncFunction("qrCode") { (promise: Promise) in
      Self.disclose(on: Self.work, complete: { Self.resolve($0, promise: promise) }) { words -> String? in
        Self.recoveryPNG(words).map { "data:image/png;base64," + $0.base64EncodedString() }
      }
    }.runOnQueue(Self.work)

    AsyncFunction("recoveryKitPreview") { (width: Double) throws -> String? in
      _ = try Self.words()
      return Self.preview(width: CGFloat(width)).map { "data:image/png;base64," + $0.base64EncodedString() }
    }.runOnQueue(.main)

    AsyncFunction("saveRecoveryKit") { (format: String, promise: Promise) in
      Self.saveKit(format) { Self.resolve($0, promise: promise) }
    }.runOnQueue(.main)

    AsyncFunction("copyRecoveryKit") { (promise: Promise) in
      Self.copyKit { Self.resolve($0, promise: promise) }
    }.runOnQueue(.main)

    AsyncFunction("shareRecoveryKit") { (promise: Promise) in
      Self.shareKit { Self.resolve($0, promise: promise) }
    }.runOnQueue(.main)

    AsyncFunction("copyRecoveryPhrase") { (promise: Promise) in
      Self.copyPhrase { Self.resolve($0, promise: promise) }
    }.runOnQueue(.main)

    AsyncFunction("revealFolder") { (path: String) in Self.revealSyncFolder(path) }.runOnQueue(.main)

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

  private static func resolve<T>(_ result: Result<T?, Error>, promise: Promise) {
    switch result {
    case .success(let value): promise.resolve(value)
    case .failure(let error): promise.reject(error)
    }
  }

  private static func disclose<T>(on queue: DispatchQueue, complete: @escaping (Result<T?, Error>) -> Void,
                                  _ reveal: @escaping ([String]) throws -> T?) {
    guard !SolaraCoreHost.safeMode, KeyState.shared.entropy != nil else { return complete(.success(nil)) }
    Self.owner.disclose(reason: "show your sync recovery phrase", current: { KeyState.shared.entropy }) { entropy in
      queue.async {
        guard let entropy, KeyState.shared.entropy == entropy else { return complete(.success(nil)) }
        complete(Result { try reveal(RecoveryPhrase.words(for: entropy)) })
      }
    }
  }

  public static func folderDetails(_ path: String?) -> [String: Any] {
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
  }

  public static func folderDetailsForSettings(_ path: String?) async -> [String: Any] {
    await withCheckedContinuation { continuation in
      work.async { continuation.resume(returning: folderDetails(path)) }
    }
  }

  private static func pickFolder(_ current: String?, complete: @escaping (String?) -> Void) {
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
    guard let picked, settingsOwner === current, admitted(), !Task.isCancelled else { return nil }
    do {
      var document = try NativeSyncInstallationDocument()
      guard before.device == document.device, before.enabled == document.enabled, before.folder == document.folder else { return nil }
      if !document.enabled {
        if document.fields.isEmpty { document.fields = NativeSyncInstallationDocument.fresh(types: nil) }
        document.fields["folder"] = .string(picked)
        try document.save(admitted: admitted)
        current.installationChanged()
      }
      PairingServices.shared.selectFolder(picked)
      return picked
    } catch { return nil }
  }

  public static func inspectSyncCreation(_ folder: String) async -> (id: String, folder: String, candidates: [String], completeness: String) {
    await withCheckedContinuation { continuation in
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

  private static func recoveryPNG(_ words: [String]) -> Data? {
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

  private static func saveKit(_ format: String, complete: @escaping (Result<String?, Error>) -> Void) {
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

  private static func copyKit(complete: @escaping (Result<Bool?, Error>) -> Void) {
    Self.disclose(on: .main, complete: complete) { words -> Bool in
      let url = try Self.temporaryKit(words)
      NSPasteboard.general.clearContents()
      NSPasteboard.general.writeObjects([url as NSURL])
      return true
    }
  }

  private static func shareKit(complete: @escaping (Result<Bool?, Error>) -> Void) {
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

  private static func copyPhrase(complete: @escaping (Result<Bool?, Error>) -> Void) {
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

  private static func words() throws -> [String] {
    guard let entropy = KeyState.shared.entropy else { throw Exception(name: "locked", description: "Sync isn't set up on this Mac.") }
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

  private static func preview(width: CGFloat) -> Data? {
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

  private func createSync(folder: String, inspectionID: String?, beforeSave: (String, Data, SyncCreationAdmission.Recovery) throws -> Void = { _, _, _ in }) throws -> String? {
      guard !SolaraCoreHost.safeMode else { return nil }
      let url = URL(fileURLWithPath: folder, isDirectory: true)
      let finish = try self.creation.admit(folder: url, inspectionID: inspectionID)
      defer { finish() }
      let account = SyncKeys.newFileId()
      let entropy = RecoveryPhrase.generateEntropy()
      try beforeSave(account, entropy, finish.recovery)
      guard Self.keyStore.save(entropy, account: account) else { return nil }
      if Self.nativeInstallationEnabled { Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationKey") }
      do {
        try self.creation.commit(folder: url, reservation: finish) {
          let vault = SyncVault(folder: url, keys: SyncKeys(entropy: entropy))
          guard !vault.chainExists() else { throw SyncCreationAdmission.Failure.changed }
          try vault.createChain()
          if Self.nativeInstallationEnabled { Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationChain") }
        }
      } catch {
        Self.keyStore.delete(account: account)
        throw SyncCreationAdmission.Failure.changed
      }
      Self.owner.revoke()
      self.state.set(entropy, account: account)
      PairingServices.shared.keyActivated()
      return account
  }

  private func enterPhrase(account: String, text: String, folder: String, beforeSave: (String, Data) throws -> Void = { _, _ in }) throws -> [String: Any] {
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
      try beforeSave(account, entropy)
      guard Self.keyStore.save(entropy, account: account) else { return ["error": "keychain"] }
      if Self.nativeInstallationEnabled { Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationKey") }
      Self.owner.revoke()
      self.state.set(entropy, account: account)
      PairingServices.shared.keyActivated()
      return ["ok": true]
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

  @MainActor private static var settingsOwner: SyncModule? {
    guard let owner = presentationOwner, owner.nativeInstallationFence()?() == true else { return nil }
    return owner
  }

  @MainActor private func installationChanged() {
    guard isDriver else { return sendEvent("nativeSyncInstallationChanged", [:]) }
    publishDriverPresentation()
    Self.events.send("nativeSyncInstallationChanged", [:])
    Task { await resumeDriver() }
  }

  @MainActor private func notify(_ event: String, _ body: [String: Any]) {
    guard isDriver else { return sendEvent(event, body) }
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
    guard driverOwner == nil, !driverStartPending, !driverDeclined else { return }
    let latch = NativeSyncSelection.latch
    if latch.undecidedSwift || latch.decided == .swift {
      guard syncStoreAvailable() else {
        if driverStoreObserver == nil {
          driverStoreObserver = NativeStoreHandle.subscribeLifecycle(deliverInitial: false) { startNativeSync() }
        }
        return
      }
    }
    if let observer = driverStoreObserver {
      NativeStoreHandle.unsubscribeLifecycle(observer)
      driverStoreObserver = nil
    }
    driverStartPending = true
    Task { @MainActor in
      let engine = await decideSyncEngine()
      driverStartPending = false
      guard engine == NativeSyncEngine.swift.rawValue else { return declineNativeSync(engine) }
      guard syncStoreAvailable() else { return startNativeSync() }
      attachNativeSync()
    }
  }

  @MainActor private static func declineNativeSync(_ engine: String) {
    driverDeclined = true
    settleDriverStart(false)
    if ReactNativeLaunch.startsThisLaunch {
      if let instance = expoInstance, presentationOwner !== instance {
        owner.revoke()
        presentationOwner = instance
      }
      return
    }
    NSLog("[sync] sync needs React Native this launch")
    publishPresentation(["enabled": false, "status": "unavailable", "error": engine == NativeSyncEngine.repair.rawValue
      ? "This Mac's sync data needs a repair that runs only with React Native on. Sync is paused until then."
      : "Sync is set to the JavaScript engine, which needs React Native. Sync is paused this launch."])
  }

  @MainActor private static func settleDriverStart(_ claimed: Bool) {
    driverClaimed = claimed
    let waiters = driverWaiters
    driverWaiters.removeAll()
    for waiter in waiters { waiter.resume(returning: claimed) }
  }

  @MainActor private static func nativeSyncStarted() async -> Bool {
    if let driverClaimed { return driverClaimed }
    return await withCheckedContinuation { driverWaiters.append($0) }
  }

  @MainActor private static func attachNativeSync() {
    if LaunchSwitches.shared.isOn(.syncRedesign, defaultOn: false) { sealed.latch() }
    let owner = SyncModule(appContext: AppContext())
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
    default:
      break
    }
  }

  @MainActor private var driverProjection: JSONValue?
  @MainActor private var driverSetup: Double?
  @MainActor private var driverGeneration = 0
  @MainActor private var driverWaitingEngines = Set<String>()

  private static let pairingRecoveryMessage = "Sync needs recovery in a version of Solara that supports this joining transaction. Nothing has been sent."

  @MainActor private func publishDriverPresentation(status: String? = nil, error: String? = nil) {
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
    fields["status"] = .string(status ?? (doc == nil ? "unavailable" : !enabled ? "off" : projection == nil ? "starting" : "updated"))
    fields["generation"] = .number(Double(driverGeneration))
    let wireError = fields["status"] == "updated" && projection?["wireRefused"] == true
      ? "Solara skipped synced items with identifiers this Mac can’t read. Other items are still syncing." : nil
    fields["error"] = (error ?? wireError).map(JSONValue.string)
    publishPresentation(JSONValue.object(fields).text())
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

  @MainActor private static func startedSettingsOwner() async -> SyncModule? {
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

  @MainActor public static func stopFromSettings(deleteData: Bool, installation: String) async -> Bool {
    guard let confirmed = settingsInstallation(installation), let owner = settingsOwner,
          let session = owner.syncSession, session.admitsSettings, let admitted = owner.nativeInstallationFence(),
          let before = try? NativeSyncInstallationDocument(), before.enabled, before.device == confirmed.device else { return false }
    let epoch = session.pauseEpoch + 1
    let pendingPairing = before.paired && owner.nativeReadyTransaction != before.fields["joinTransaction"]?.string
    await session.pause(interrupt: pendingPairing)
    let current = try? NativeSyncInstallationDocument()
    let stopped: Bool
    if settingsOwner === owner, settingsInstallation(installation) != nil, admitted(), epoch == session.pauseEpoch,
       current?.enabled == true, current?.device == confirmed.device {
      stopped = await owner.stopNativeInstallation(deleteData: deleteData, redesign: Self.sealed.latched, expectedDevice: confirmed.device)
    } else {
      stopped = false
    }
    if settingsOwner === owner, admitted(), epoch == session.pauseEpoch {
      await session.resume()
      guard settingsOwner === owner, admitted() else { return false }
      if stopped { owner.installationChanged() }
      return stopped
    }
    return false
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

  @MainActor private static func profileThemeInstallationReady(_ doc: NativeSyncInstallationDocument, owner: SyncModule?) -> Bool {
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

  @MainActor private func setTypeFromOwner(_ rawType: String, enabled: Bool) async -> Bool {
    guard let type = SyncDataType(rawValue: rawType) else { return false }
    return await changeSettingsMetadata { doc, admitted in
      var types = doc.fields["types"]?.object ?? [:]
      types[type.rawValue] = .bool(enabled)
      doc.fields["types"] = .object(types)
      try doc.save(admitted: admitted)
      return true
    }
  }

  @MainActor private func setProfileFromOwner(_ id: String, enabled: Bool) async -> Bool {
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
    let permit = NativeSyncPermit()
    nativeLifecyclePermit = permit
    return { fence() && permit.admitted }
  }

  @MainActor private func refreshNativeInstallation() async -> String {
    guard let admitted = beginNativeLifecycle() else { return "busy" }
    defer { nativeLifecyclePermit = nil }
    do {
      try await recoverNativeLifecycle(admitted: admitted)
      var doc = try NativeSyncInstallationDocument()
      if !doc.enabled, let host = PairingServices.shared.installationHost,
        let installed = try await NativeSyncPairing.onWorker({
          try requireNativeSync(admitted)
          return try host.recoverInstallation().map(NativeSyncPairing.value)
        })
      {
        guard installed["priorState"] == .string(PairingInstallationHost.priorState(doc.text ?? "")),
          (installed["stopGeneration"]?.number ?? -1) >= (doc.fields["stopGeneration"]?.number ?? 0)
        else { return "unavailable" }
        doc.fields = doc.joining(installed, now: Self.installationTime)
        try doc.save(admitted: admitted)
        Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("pairingInitialized")
      }
      guard doc.enabled, let device = doc.device else { return "off" }
      if doc.paired { return nativeReadyTransaction == doc.fields["joinTransaction"]?.string ? "ready" : "pairing" }
      if state.admittedKey(for: device) == nil {
        guard let key = try await NativeSyncPairing.onWorker({ Self.keyStore.load(account: device) }),
          key.count == 32 else { return "locked" }
        try requireNativeSync(admitted)
        guard doc.current else { return "busy" }
        state.set(key, account: device)
      }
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

  @MainActor private func completeNativePairing(_ transaction: String) async -> Bool {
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

  @MainActor private func createNativeInstallation(folder: String, inspectionID: String?) async -> [String: Any] {
    guard let admitted = beginNativeLifecycle() else { return ["error": "Sync storage is unavailable."] }
    defer { nativeLifecyclePermit = nil }
    do {
      try await recoverNativeLifecycle(admitted: admitted)
      let doc = try NativeSyncInstallationDocument()
      guard !doc.enabled, !doc.paired else { return ["error": "Sync is already on or requires recovery."] }
      PairingServices.shared.invalidate("rekey")
      let account = try await NativeSyncPairing.onWorker {
        try self.createSync(folder: folder, inspectionID: inspectionID) { account, entropy, recovery in
          try self.stageNativeInstall(doc: doc, account: account, folder: folder, joining: false, entropy: entropy,
                                      recovery: recovery, admitted: admitted)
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

  @MainActor private func recoverNativeInstallation(folder: String, phrase: String) async -> [String: Any] {
    guard let admitted = beginNativeLifecycle() else { return ["error": "unavailable"] }
    defer { nativeLifecyclePermit = nil }
    do {
      try await recoverNativeLifecycle(admitted: admitted)
      let doc = try NativeSyncInstallationDocument()
      guard !doc.paired || (doc.enabled && nativeReadyTransaction == doc.fields["joinTransaction"]?.string) else { return ["error": "unavailable"] }
      let account: String
      if doc.enabled {
        guard let device = doc.device, state.admittedKey(for: device) == nil else { return ["error": "unavailable"] }
        account = device
      } else {
        account = SyncKeys.newFileId()
      }
      PairingServices.shared.invalidate("rekey")
      let target = doc.enabled ? doc.folder ?? folder : folder
      let result = try await NativeSyncPairing.onWorker {
        try self.enterPhrase(account: account, text: phrase, folder: target) { _, entropy in
          try requireNativeSync(admitted)
          if !doc.enabled {
            try self.stageNativeInstall(doc: doc, account: account, folder: target, joining: true, entropy: entropy, admitted: admitted)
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
                                  recovery: SyncCreationAdmission.Recovery? = nil, admitted: @Sendable () -> Bool) throws {
    var next = NativeSyncInstallationDocument.fresh(types: doc.fields["types"])
    next["enabled"] = true
    next["deviceId"] = .string(account)
    next["folder"] = .string(folder)
    next["joining"] = .bool(joining)
    next["setupAt"] = .number(Self.installationTime)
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
    let read = DocumentStore.readResult("sync-lifecycle.json")
    guard read["failure"] == nil, (read["contents"] ?? "").isEmpty,
      try DocumentStore.compareAndWrite("sync-lifecycle.json", expected: read["contents"].map { Data($0.utf8) },
        contents: intent.text(), admitted: admitted)
    else { throw PairingInstallationHost.Failure.unavailable }
    Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationIntent")
  }

  @MainActor private func removeNativeRemoteProfile(_ id: String, token: String?, expectedDevice: String? = nil) -> Bool {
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

  @MainActor private func stopNativeInstallation(deleteData: Bool, redesign: Bool, expectedDevice: String? = nil) async -> Bool {
    guard let admitted = beginNativeLifecycle(allowSegmentedFallback: expectedDevice == nil) else { return false }
    defer { nativeLifecyclePermit = nil }
    do {
      try await recoverNativeLifecycle(admitted: admitted)
      var doc = try NativeSyncInstallationDocument()
      guard expectedDevice == nil || (doc.enabled && doc.device == expectedDevice) else { return false }
      if doc.enabled, state.admittedKey(for: doc.device ?? "") != nil,
        !doc.paired || nativeReadyTransaction == doc.fields["joinTransaction"]?.string {
        _ = await retireNativeSync(redesign: redesign)
        if FileManager.default.fileExists(atPath: Self.pairingDataDirectory.appendingPathComponent("sync-checkpoint.nns").path) {
          guard await recoverSyncCheckpoint() else { return false }
        }
        doc = try NativeSyncInstallationDocument()
      }
      try requireNativeSync(admitted)
      guard expectedDevice == nil || (doc.enabled && doc.device == expectedDevice) else { return false }
      let mayDeleteChain = deleteData && (!doc.paired || nativeReadyTransaction == doc.fields["joinTransaction"]?.string)
      try stageNativeStop(doc, deleteData: mayDeleteChain, admitted: admitted)
      try await recoverNativeLifecycle(admitted: admitted)
      nativeReadyTransaction = nil
      _ = try? Self.nativeSyncStore()?.dispatch(Command("primaryTabSyncStopped", []), origin: .sync, fromSync: true)
      return true
    } catch { return false }
  }

  private func stageNativeStop(_ doc: NativeSyncInstallationDocument, deleteData: Bool, admitted: @Sendable () -> Bool) throws {
    var after = NativeSyncInstallationDocument.fresh(types: doc.fields["types"])
    after["folder"] = doc.fields["folder"] ?? .null
    let stop = max(doc.fields["stopGeneration"]?.number ?? 0, doc.fields["installation"]?["stopGeneration"]?.number ?? 0) + 1
    after["stopGeneration"] = .number(stop)
    if doc.paired {
      after = doc.fields
      after["enabled"] = false
      after["joining"] = false
      after["removing"] = nil
      after["stopGeneration"] = .number(stop)
      after["bootstrap"] = ["phase": "stopped", "transaction": after["joinTransaction"] ?? .null,
                            "generation": doc.fields["bootstrap"]?["generation"] ?? 0]
    }
    after["scopes"] = nil
    try writeNativeLifecycle(["kind": "stop", "prior": .string(Self.nativeLifecyclePrior(doc.text)),
      "deleteData": .bool(deleteData && doc.enabled && doc.device.flatMap({ state.admittedKey(for: $0) }) != nil && (!doc.paired || doc.fields["joining"] == false)),
      "device": doc.fields["deviceId"] ?? .null, "stopGeneration": .number(stop), "after": .object(after)], admitted: admitted)
  }

  @MainActor private func recoverNativeLifecycleForLegacy() async -> Bool {
    guard !NativeSyncSelection.enabled, !SolaraCoreHost.safeMode,
      Self.syncStoreAvailable(), let fence = Self.syncStoreFence() else { return false }
    if let recovery = Self.legacyLifecycleRecovery { return await recovery.value }
    let recovery = Task {
      do {
        try await recoverNativeLifecycle(admitted: fence)
        return fence()
      } catch { return false }
    }
    Self.legacyLifecycleRecovery = recovery
    defer { Self.legacyLifecycleRecovery = nil }
    return await recovery.value
  }

  @MainActor private func recoverNativeLifecycle(admitted: @escaping @Sendable () -> Bool) async throws {
    let read = DocumentStore.readResult("sync-lifecycle.json")
    guard read["failure"] == nil else { throw PairingInstallationHost.Failure.unavailable }
    guard let text = read["contents"], !text.isEmpty else { return }
    let intent = try JSONValue.parse(Data(text.utf8), strictSyntax: true)
    guard let after = intent["after"]?.object else { throw PairingInstallationHost.Failure.invalid }
    var doc = try NativeSyncInstallationDocument()
    let existing = doc.fields
    let sameDevice = existing["enabled"] == after["enabled"] && existing["deviceId"] == after["deviceId"]
      && existing["folder"] == after["folder"] && existing["v"] == after["v"]
    let same = sameDevice && (intent["kind"] == "install" ? existing["setupAt"] == after["setupAt"]
      : (existing["stopGeneration"]?.number ?? 0) >= (after["stopGeneration"]?.number ?? .infinity))
    guard same || intent["prior"] == .string(Self.nativeLifecyclePrior(doc.text)) else {
      throw PairingInstallationHost.Failure.invalid
    }
    if intent["kind"] == "install" {
      guard let device = after["deviceId"]?.string, let folder = after["folder"]?.string else { throw PairingInstallationHost.Failure.invalid }
      switch Self.pairingKeyStore.pairingLookup(account: device) {
      case .found(let entropy):
        let keys = SyncKeys(entropy: entropy)
        guard keys.chainTag == intent["cid"]?.string else { throw PairingInstallationHost.Failure.invalid }
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        let recovery = try intent["creation"].map {
          try JSONDecoder().decode(SyncCreationAdmission.Recovery.self, from: Data($0.text().utf8))
        }
        if !same {
          try await NativeSyncPairing.onWorker {
            try requireNativeSync(admitted)
            let vault = SyncVault(folder: url, keys: keys)
            if vault.chainExists() {
              if let recovery, !recovery.matchesCreatedFolder(url) { throw SyncCreationAdmission.Failure.changed }
            } else {
              guard let recovery else { throw PairingInstallationHost.Failure.unavailable }
              try self.creation.commitRecovered(folder: url, recovery: recovery) {
                try requireNativeSync(admitted)
                try vault.createChain()
              }
            }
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
    } else if intent["kind"] == "stop" {
      try requireNativeSync(admitted)
      if !same {
        PairingServices.shared.invalidateForNativeStop()
        let stop = try Self.pairingGeneration(intent["stopGeneration"]?.number ?? 0)
        let descriptor = try doc.fields["installation"].map(NativeSyncPairing.dto)
        let durableStop = try await NativeSyncPairing.onWorker {
          try PairingServices.shared.stopInstallation(descriptor, stopGeneration: stop)
          return try PairingInstallationHost.durableStopGeneration(dataDirectory: Self.pairingDataDirectory)
        }
        try requireNativeSync(admitted)
        Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationStopGeneration")
        if intent["deleteData"] == true, let folder = doc.folder, let device = intent["device"]?.string,
          let entropy = Self.keyStore.load(account: device)
        {
          try? await NativeSyncPairing.onWorker {
            try requireNativeSync(admitted)
            try SyncVault(folder: URL(fileURLWithPath: folder), keys: SyncKeys(entropy: entropy)).deleteChain()
          }
        }
        try requireNativeSync(admitted)
        if !doc.paired { try clearNativeInstallationState(admitted: admitted) }
        doc.fields = after
        doc.fields["stopGeneration"] = .number(Double(durableStop))
        try doc.save(admitted: admitted)
        Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationDocument")
      }
      guard let text = doc.text, await Self.clearInactiveCheckpoint(expected: text, stopped: true, admitted: admitted)
      else { throw PairingInstallationHost.Failure.unavailable }
      if let device = intent["device"]?.string {
        Self.keyStore.delete(account: device)
        if state.admittedKey(for: device) != nil { state.set(nil) }
        Self.nativeSyncBoundary(directory: Self.pairingDataDirectory)("installationKeyForgotten")
      }
    } else { throw PairingInstallationHost.Failure.invalid }
    guard try DocumentStore.compareAndWrite("sync-lifecycle.json", expected: Data(text.utf8), contents: "", admitted: admitted)
    else { throw PairingInstallationHost.Failure.unavailable }
    PairingServices.shared.refresh()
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
    expected: String, stopped: Bool, admitted: @escaping @Sendable () -> Bool
  ) async -> Bool {
    (try? await NativeSyncPairing.onWorker {
      try NativeSyncCheckpointStorage.clearInactiveCheckpoint(directory: DocumentStore.directoryURL(), expected: expected, stopped: stopped) {
        admitted() && ShellApp.quitGeneration <= 0
      }
    }) == true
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
    guard !nativeLifecycleBusy, let session = syncSession, let permit = session.beginReplica(ticket) else {
      NativeSyncDiagnostic.cycleAdmissionRefused.log(type: .error)
      return nil
    }
    if let doc = try? NativeSyncInstallationDocument(), doc.enabled, doc.paired,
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
    let result = await runNativeReplica(session: session, permit: permit, ticket: ticket, forced: forced, redesign: redesign, retiring: false)
    guard result.flatMap({ try? JSONValue.parse(Data($0.utf8))["status"] }) == "missing",
      !nativeLifecycleBusy, let doc = try? NativeSyncInstallationDocument(), !doc.paired,
      let storeFence = beginNativeLifecycle()
    else { return result }
    defer { nativeLifecyclePermit = nil }
    let admitted: @Sendable () -> Bool = { storeFence() && permit.admitted }
    do {
      try stageNativeStop(doc, deleteData: false, admitted: admitted)
      try await recoverNativeLifecycle(admitted: admitted)
      return JSONValue.object(["status": "reset"]).text()
    } catch { return nil }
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
    let anchor = OSAllocatedUnfairLock<(@Sendable () -> Bool)?>(initialState: nil)
    let setupAt = metadata["setupAt"]?.number ?? 0
    let prefix = "\(folder)\n\(device)@\(JSONValue.number(setupAt).text())\n"
    let replica = session.replica
    replica.bind(prefix)
    let watchdog = SyncSession.replicaWatchdogMilliseconds
    let transport = NativeSyncFolderTransport(
      folder: URL(fileURLWithPath: folder, isDirectory: true), keys: keys, sealedPasswords: sealed, admitted: admitted,
      scanBudget: retiring ? nil : .milliseconds(min(8_000, watchdog / 8)),
      cycleDeadline: retiring ? nil : ContinuousClock.now.advanced(by: .milliseconds(watchdog / 2)),
      scanMemory: replica.scans)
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
        let admission = try await storage.admitLive(
          sealedPasswords: sealed, now: now,
          repairing: Self.damagedStateRepair == .pending && Self.damagedInstallation == Self.installationIdentity(metadata))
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
        let generation = try await admission.checkpoint.save(document: document, pruning: pruning)
        try requireNativeSync(admitted)
        _ = try? await storage.removeObsoleteDeltas(recovery: recovery, checkpoint: generation)
        try requireNativeSync(admitted)
        let refused = result.scopes.values.reduce(0) { $0 + ($1["wireRefusals"]?.array?.count ?? 0) }
        if refused > 0 { NativeSyncDiagnostic.wireRefused.log(count: refused) }
        replica.update(result)
        transport.scanCheckpointSaved()
        session.checkpointSaved()
        if Self.damagedStateRepair == .pending {
          Self.damagedStateRepair = .repaired
          if Self.damagedInstallation == Self.installationIdentity(metadata),
            (try? await storage.removeSupersededDeltas(sealedPasswords: sealed, generation: generation.number)) != nil {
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

  @MainActor private static var engineDecision: Task<String, Never>?

  static func decideSyncEngine() async -> String {
    let decision = await MainActor.run { () -> Task<String, Never> in
      if let engineDecision { return engineDecision }
      let task = Task.detached { await decideSyncEngineOnce() }
      engineDecision = task
      return task
    }
    return await decision.value
  }

  private static func decideSyncEngineOnce() async -> String {
    let latch = NativeSyncSelection.latch
    let segmented = hasSegmentedInstallation()
    if segmented { latch.requireSwift() }
    let redesign = LaunchSwitches.shared.isOn(.syncRedesign, defaultOn: false)
    if latch.undecidedSwift || latch.decided == .swift, (segmented || !redesign),
      case let (storage, installation)? = await takeoverStorage() {
      if segmented, await storage.checkpointUsesSealedPasswords() { sealed.latch() }
      let now = (Date().timeIntervalSince1970 * 1000).rounded(.down)
      if await storage.takeoverVerdict(now: now) == .damaged {
        if await storage.repairable(sealedPasswords: redesign || sealed.latched, now: now), latch.engine == .swift {
          await MainActor.run {
            damagedInstallation = installation
            damagedStateRepair = .pending
          }
          NativeSyncDiagnostic.repairInSwift.log(type: .error)
        } else if !segmented, latch.repairWithJavaScript() {
          NativeSyncDiagnostic.repairWithJavaScript.log(type: .error)
        } else {
          NativeSyncDiagnostic.repairTooLate.log(type: .error)
        }
      }
    }
    return latch.engine.rawValue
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

  private static func takeoverStorage() async -> (NativeSyncCheckpointStorage, String)? {
    await withCheckedContinuation { done in
      work.async {
        guard !SolaraCoreHost.safeMode, let metadata = DocumentStore.readDurable("sync.json"),
          case .admitted(let document) = LegacySyncMetadata(.contents(metadata)), document["enabled"] == true,
          let wireDevice = document["deviceId"]?.string, let device = NativeWireKeys.decode(wireDevice),
          let entropy = keyStore.load(account: device), entropy.count == 32,
          let directory = try? DocumentStore.directoryURL()
        else { return done.resume(returning: nil) }
        done.resume(returning: (try? NativeSyncCheckpointStorage(directory: directory, entropy: entropy)).map { ($0, installationIdentity(document)) })
      }
    }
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

  @MainActor private func pauseSyncSession(interrupt: Bool) async {
    if interrupt { nativeLifecyclePermit?.revoke() }
    if let session = syncSession {
      await session.pause(interrupt: interrupt)
    } else if interrupt {
      await Self.activeSyncSession?.pause(interrupt: true)
    }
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
    let devices: [(id: String, name: String, current: Bool, seen: Double?)] = scope.records.compactMap { key, record in
      guard key.jsStartsWith("dev:"), let id = NativeWireKeys.decode(key.jsSlice(4)),
            let name = record.v["n"]?.string.flatMap(NativeWireKeys.decode) else { return nil }
      return (id, name, doc.device?.jsEquals(id) == true, seen[id])
    }
    fields["devices"] = .array(devices.sorted {
      $0.current == $1.current ? ($0.seen ?? 0) > ($1.seen ?? 0) : $0.current
    }.map { ["id": .string($0.id), "name": .string($0.name), "current": .bool($0.current), "lastSeen": $0.seen.map(JSONValue.number) ?? .null] })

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
extension SyncModule {
  @MainActor public static func runSyncDriver(_ action: String, _ arguments: [String: Any]) async throws -> [String: Any] {
    guard SolaraCoreTestHooksAllowed(),
      let folder = environment["SOLARA_SYNC_DEFAULT_FOLDER"], dataDirectory != nil else { return [:] }
    let owner = await startedSettingsOwner()
    switch action {
    case "ownership":
      return owner?.syncSession?.status() ?? [:]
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
        "heldPasswords", "passwordsError", "error", "pending"]
      return (presentation ?? [:]).filter { fields.contains($0.key) }
    case "stop":
      guard let installation = presentation?["installation"] as? String else { return ["ok": false] }
      return ["ok": await stopFromSettings(deleteData: false, installation: installation)]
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
      guard let owner, let doc = try? NativeSyncInstallationDocument(),
        doc.fields["folder"]?.string == folder, let source = arguments["scope"] as? String else { return [:] }
      let scope: String
      switch source {
      case "app": scope = source
      case "default":
        guard let profile = doc.fields["profiles"]?[Settings.defaultProfileID]?["syncId"]?.string else { return [:] }
        scope = "p:\(profile)"
      default: return [:]
      }
      let vault = try owner.vault(folder)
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

  @MainActor public static func driverFolderEvidence(_ scope: String) async throws -> [String: Any] {
    guard SolaraCoreTestHooksAllowed(), let owner = await startedSettingsOwner(),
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
    let vault = try owner.vault(folder)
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
