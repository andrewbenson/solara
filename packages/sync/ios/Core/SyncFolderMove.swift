import Darwin
import Foundation

public struct SyncFolderLocations: Sendable {
  public let legacy: URL
  public let container: URL?

  public init(legacy: URL, container: URL?) {
    self.legacy = legacy.standardizedFileURL
    self.container = container?.standardizedFileURL
  }

  public var defaultFolder: URL { legacy }

  public var joiningFolder: URL {
    guard let container, !Self.isPlaceholder(legacy), !SyncFolder.hasSyncData(legacy) else { return legacy }
    let tags = discoverableContainerChains
    if !tags.isEmpty, legacyIsAbsent { return container }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: legacy.path)) ?? []
    if tags.contains(where: { names.contains(SyncFolderMove.markerName($0, "ready")) ||
      names.contains(SyncFolderMove.markerName($0, "intent")) }) { return legacy }
    return tags.contains(where: { !Self.hasMoveMarker($0, in: container) }) ? container : legacy
  }

  var legacyIsAbsent: Bool {
    var info = stat()
    return lstat(legacy.path, &info) != 0 && errno == ENOENT && !Self.isPlaceholder(legacy)
  }

  func pairingFolder(for selected: URL) -> URL {
    let selected = selected.standardizedFileURL
    guard let container, selected.path == container.path || isLegacy(selected),
      !discoverableMovedChains.isEmpty else { return selected }
    return legacyIsAbsent ? container : legacy
  }

  var discoverableMovedChains: [String] {
    guard let container else { return [] }
    return discoverableContainerChains.filter { Self.hasMoveMarker($0, in: container) }
  }

  var discoverableContainerChains: [String] {
    guard let container, let names = try? FileManager.default.contentsOfDirectory(atPath: container.path) else { return [] }
    return names.filter { tag in
      guard Base32.isTag(tag) else { return false }
      guard (try? SyncVault.deletionInProgress(tag: tag, folder: container)) == false else { return false }
      if names.contains(SyncFolderMove.markerName(tag, "standalone")) { return true }
      if (try? SyncVault.deletionApplies(tag: tag, from: legacy, to: container)) == true { return false }
      let chain = container.appendingPathComponent(tag, isDirectory: true)
      return names.contains(SyncFolderMove.markerName(tag, "ready")) &&
        SyncFolderMove.hasCompleteInventory(in: chain)
    }
  }

  static func hasMoveMarker(_ tag: String, in folder: URL) -> Bool {
    ["intent", "ready"].contains { kind in
      let url = folder.appendingPathComponent(SyncFolderMove.markerName(tag, kind))
      return FileManager.default.fileExists(atPath: url.path) || isPlaceholder(url)
    }
  }

  public func isLegacy(_ folder: URL) -> Bool { folder.standardizedFileURL.path == legacy.path }

  public func canMove(_ folder: URL, custom: Bool) -> Bool { container != nil && isLegacy(folder) }

  static func isPlaceholder(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.deletingLastPathComponent()
      .appendingPathComponent(".\(url.lastPathComponent).icloud").path)
  }
}

public struct SyncFolderMove: Sendable {
  private enum ItemKind { case directory, regular, unknown }
  private struct ReplicaVersion {
    let receipt: String
    let source: String
    let target: String
    let checkedUpload: Bool
  }

  private final class ReplicaVersions {
    let files: [URL: ReplicaVersion]

    init(_ files: [URL: ReplicaVersion]) { self.files = files }
  }

  private static let verifiedReplicas: NSCache<NSURL, ReplicaVersions> = {
    let cache = NSCache<NSURL, ReplicaVersions>()
    cache.countLimit = 4
    return cache
  }()

  public struct Device: Equatable, Sendable {
    public let id: String
    public let name: String
    public let version: String?

    public init(id: String, name: String, version: String?) {
      self.id = id
      self.name = name
      self.version = version
    }
  }

  public enum Boundary: String, CaseIterable {
    case authorized, copiedFile, copied, verified, activated, fenced
  }
  public enum Route: Equatable, Sendable { case legacy, waiting, container, deleted }
  public enum Failure: String, Error { case waitingForDownload, waitingForUpload, unexpectedContents, collision, unavailable }
  public let locations: SyncFolderLocations
  private let keys: SyncKeys
  private let requireUpload: Bool
  private let folderNotDownloaded: @Sendable (URL) -> Bool?
  private let uploaded: @Sendable (URL) throws -> Bool
  private let download: @Sendable (URL) -> Void
  private var io: PairingPOSIXDurableIO { PairingPOSIXDurableIO() }
  private var fm: FileManager { .default }

  public init(locations: SyncFolderLocations, keys: SyncKeys, requireUpload: Bool = false,
    folderNotDownloaded: @escaping @Sendable (URL) -> Bool? = {
      let status = try? $0.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
      return status.map { $0 == .notDownloaded }
    },
    uploaded: @escaping @Sendable (URL) throws -> Bool = {
      try $0.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey]).ubiquitousItemIsUploaded == true
    },
    download: @escaping @Sendable (URL) -> Void = { try? FileManager.default.startDownloadingUbiquitousItem(at: $0) }) {
    self.locations = locations
    self.keys = keys
    self.requireUpload = requireUpload
    self.folderNotDownloaded = folderNotDownloaded
    self.uploaded = uploaded
    self.download = download
  }

  var frozen: URL {
    locations.legacy.deletingLastPathComponent()
      .appendingPathComponent(locations.legacy.lastPathComponent + " (Moved)", isDirectory: true)
  }

  static func markerName(_ chain: String, _ name: String) -> String {
    "Solara Move \(chain) \(name).nns"
  }

  private func marker(_ name: String, in folder: URL) -> URL {
    folder.appendingPathComponent(Self.markerName(keys.chainTag, name))
  }

  private func chain(in folder: URL) -> URL {
    folder.appendingPathComponent(keys.chainTag, isDirectory: true)
  }

  public static func canAdopt(custom: Bool?, confirmed: Bool, adopted: Bool) -> Bool {
    custom != true || confirmed || adopted
  }

  public func route() throws -> Route {
    let deletion = Result { try deleted() }
    if (try? deletion.get()) == true { return .deleted }
    let legacy = Result {
      try checkDownloaded(locations.legacy, inspectFolderStatus: false)
      let root = chain(in: locations.legacy)
      try checkDownloaded(root, inspectFolderStatus: false)
      return kind(root) == .directory
    }
    if let container = locations.container {
      do {
        if try targetReady(in: container) {
          return try deleted(preferContainer: true) ? .deleted : .container
        }
      } catch {
        if (try? legacy.get()) != true { throw error }
      }
    }
    _ = try deletion.get()
    if try legacy.get() { return .legacy }
    if try fenced() { return .waiting }
    return .legacy
  }

  public func targetReady(in container: URL) throws -> Bool {
    guard try hasMarker("ready", in: container), try directory(chain(in: container)),
      try SyncVault(folder: container, keys: keys).deleteTarget() != nil else { return false }
    for inventory in try inventories(in: chain(in: container), keys: keys) {
      var complete = true
      for path in inventory {
        do {
          let bytes = try read(chain(in: container).appendingPathComponent(path))
          let parts = path.split(separator: "/")
          if (try? keys.open(bytes, scopeTag: String(parts[0]), fileId: String(parts[1].dropLast(4)))) == nil { complete = false }
        } catch {
          complete = false
        }
      }
      if complete { return true }
    }
    return false
  }

  public func readyUploaded(in container: URL) throws -> Bool {
    do { try checkUploaded(marker("ready", in: container)); return true }
    catch Failure.waitingForUpload { return false }
  }

  public func deleted(preferContainer: Bool = false) throws -> Bool {
    let legacy = SyncVault(folder: locations.legacy, keys: keys)
    let container = locations.container.map { SyncVault(folder: $0, keys: keys) }
    let active = preferContainer ? container : legacy
    if try active?.deletionInProgress() == true { return true }
    for vault in [legacy, SyncVault(folder: frozen, keys: keys)] + [container].compactMap({ $0 }) {
      guard vault.folder != active?.folder else { continue }
      do {
        if try SyncVault.deletionApplies(tag: keys.chainTag, from: vault.folder, to: active?.folder) { return true }
      } catch {
        if preferContainer && vault.folder == container?.folder { throw error }
      }
    }
    return false
  }

  public func fenced() throws -> Bool {
    try checkDownloaded(locations.legacy, inspectFolderStatus: false)
    return try hasMarker("ready", in: locations.legacy)
  }

  public func devices() throws -> [Device] {
    let folder: URL
    if try directory(locations.legacy), try directory(chain(in: locations.legacy)) { folder = locations.legacy }
    else if let container = locations.container, try targetReady(in: container), try !deleted(preferContainer: true) { folder = container }
    else { throw Failure.unavailable }
    let vault = SyncVault(folder: folder, keys: keys)
    var latest: [String: (clock: String, device: Device?)] = [:]
    func record(_ key: String, _ fields: [String: Any]) {
      guard key.hasPrefix("dev:"), let clock = fields["h"] as? String,
        latest[key].map({ $0.clock < clock }) ?? true else { return }
      let value = fields["v"] as? [String: Any]
      let device = (value?["n"] as? String).map {
        Device(id: String(key.dropFirst(4)), name: $0, version: value?["version"] as? String)
      }
      latest[key] = (clock, device)
    }

    for entry in try vault.entriesFromExistingChain("app") {
      let bytes: Data
      switch vault.readEntry(entry, scope: "app", requestDownload: true) {
      case .payload(let payload): bytes = payload
      case .notDownloaded: throw Failure.waitingForDownload
      case .pending: throw Failure.unavailable
      case .damaged: throw Failure.unexpectedContents
      }
      guard let file = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
        throw Failure.unexpectedContents
      }
      for op in file["ops"] as? [[String: Any]] ?? [] {
        if let key = op["k"] as? String { record(key, op) }
      }
      for (key, value) in file["records"] as? [String: [String: Any]] ?? [:] { record(key, value) }
    }
    return latest.values.compactMap(\.device).sorted { ($0.name, $0.id) < ($1.name, $1.id) }
  }

  private func markerBytes(_ name: String) -> Data {
    Data(keys.tag("icloud-move/\(name)").utf8)
  }

  private func hasMarker(_ name: String, in folder: URL) throws -> Bool {
    let url = marker(name, in: folder)
    if kind(url) == nil && !SyncFolderLocations.isPlaceholder(url) { return false }
    guard try read(url) == markerBytes(name) else { throw Failure.collision }
    return true
  }

  private func writeMarker(_ name: String, in folder: URL) throws {
    try copy(markerBytes(name), to: marker(name, in: folder))
  }

  public func advance(authorized: Bool, admitted: () -> Bool = { true },
    alreadyAdopted: Bool = false, retireDeleted: Bool = true, boundary: (Boundary) throws -> Void = { _ in }) throws -> Route {
    try admit(admitted)
    let route = alreadyAdopted ? (try deleted(preferContainer: true) ? .deleted : .container) : try route()
    if route == .deleted {
      if retireDeleted, let container = locations.container { try? finishRequestedRetirement(in: container, admitted: admitted) }
      return .deleted
    }
    guard let container = locations.container else { return route }
    if route == .container {
      if !alreadyAdopted, kind(chain(in: locations.legacy)) == .directory,
        (try? fenced()) != true, (try? readyUploaded(in: container)) != true { return .legacy }
      try hydrateChain(in: container)
      guard try directory(chain(in: container)) else { return .waiting }
      try? copyChainIdentity(into: container, admitted: admitted)
      _ = try? sweep(into: container, activated: true, admitted: admitted, boundary: boundary)
      if (try? publishFence(admitted: admitted)) == true { try boundary(.fenced) }
      return try deleted(preferContainer: true) ? .deleted : .container
    }

    let legacyChain = chain(in: locations.legacy)
    do {
      let started = try hasMarker("intent", in: locations.legacy) || fenced()
      guard authorized || started else { return route }
      let source = try directory(legacyChain) ? locations.legacy : frozen
      guard try directory(chain(in: source)) else {
        if started { return .waiting }
        return route
      }
      let sourceVault = SyncVault(folder: source, keys: keys)
      try sourceVault.adoptLegacyChainIdentity(admitted: admitted)
      guard try !sourceVault.chainIdentityFiles().isEmpty else { throw Failure.waitingForDownload }
      if !started {
        try writeMarker("intent", in: locations.legacy)
        try boundary(.authorized)
      }
      try checkUploaded(marker("intent", in: locations.legacy))
      try admit(admitted)
      try hydrateChain(in: container)
      try writeMarker("intent", in: container)
      try checkUploaded(marker("intent", in: container))
      guard try !deleted() else { return .deleted }
      let prepared = try coordinate(container, options: []) { root in
        try admit(admitted)
        guard try !SyncVault.deletionInProgress(tag: keys.chainTag, folder: root) else { return false }
        try fm.createDirectory(at: chain(in: root), withIntermediateDirectories: true)
        return true
      }
      guard prepared else { return .deleted }
      try copyChainIdentity(into: container, admitted: admitted)
      let target = SyncVault(folder: container, keys: keys)
      let identities = try target.chainIdentityFiles()
      guard !identities.isEmpty else { throw Failure.waitingForDownload }
      for identity in identities { try checkUploaded(identity) }
      let inventory = try sweep(into: container, activated: false, admitted: admitted, boundary: boundary)
      try boundary(.copied)
      try admit(admitted)
      try boundary(.verified)
      guard try !deleted() else { return .deleted }
      guard try directory(legacyChain) || directory(chain(in: frozen)) else { return .waiting }
      let bytes = Data(inventory.sorted().joined(separator: "\n").utf8)
      let proof = chain(in: container).appendingPathComponent(".move-inventories")
        .appendingPathComponent(keys.tag("icloud-inventory/" + String(decoding: bytes, as: UTF8.self)))
      try copy(bytes, to: proof, createParents: false)
      try checkUploaded(proof)
      try writeMarker("ready", in: container)
      try boundary(.activated)
      if try publishFence(admitted: admitted) { try boundary(.fenced) }
      return try deleted(preferContainer: true) ? .deleted : .container
    } catch SyncVault.ChainIdentityFailure.waitingForDownload {
      if !authorized && route == .legacy && kind(legacyChain) == .directory { return .legacy }
      throw Failure.waitingForDownload
    } catch is Failure where !authorized && route == .legacy && kind(legacyChain) == .directory {
      return .legacy
    } catch let error as CocoaError where !authorized && error.code != .userCancelled && route == .legacy && kind(legacyChain) == .directory {
      return .legacy
    }
  }

  func finishRequestedRetirement(in container: URL, admitted: () -> Bool) throws {
    let vault = SyncVault(folder: container, keys: keys)
    guard let evidence = try vault.deletionRequest() else { return }
    try finishRetirement(evidence, in: container, admitted: admitted)
  }

  func finishRetirement(_ evidence: SyncVault.DeletionEvidence, in container: URL, admitted: () -> Bool) throws {
    if let marker = try evidence.retire(in: container, admitted: admitted) { try checkUploaded(marker) }
  }

  func publishStandalone(in folder: URL) throws {
    try writeMarker("standalone", in: folder)
  }

  func standalone(in folder: URL) throws -> Bool {
    try hasMarker("standalone", in: folder)
  }

  private func copyChainIdentity(into container: URL, admitted: () -> Bool) throws {
    let source = try directory(chain(in: locations.legacy)) ? locations.legacy : frozen
    try SyncVault(folder: source, keys: keys).copyChainIdentities(
      to: SyncVault(folder: container, keys: keys), admitted: admitted)
  }

  static func deletionCopies(target: SyncVault.DeleteTarget, locations: SyncFolderLocations,
                             expectedContainer: String?) throws -> [SyncVault.DeleteTarget] {
    guard target.folder.hasPrefix("/"), let tag = target.tag, Base32.isTag(tag) else { return [target] }
    if let expectedContainer, locations.container?.path != expectedContainer { throw Failure.unavailable }
    let fm = FileManager.default
    let folder = URL(fileURLWithPath: target.folder, isDirectory: true).standardizedFileURL
    let legacy = locations.legacy
    let container = locations.container
    let frozen = legacy.deletingLastPathComponent().appendingPathComponent(legacy.lastPathComponent + " (Moved)", isDirectory: true)
    let usesLegacy = locations.isLegacy(folder)
    guard usesLegacy || container?.path == folder.path else { return [target] }
    var roots = [legacy]
    if fm.fileExists(atPath: frozen.path) || SyncFolderLocations.isPlaceholder(frozen) { roots.append(frozen) }
    let moveObserved = expectedContainer != nil || [legacy, frozen].contains { SyncFolderLocations.hasMoveMarker(tag, in: $0) }
    if let container {
      if !usesLegacy || moveObserved || SyncFolderLocations.hasMoveMarker(tag, in: container) ||
        SyncFolderLocations.isPlaceholder(container) {
        roots.append(container)
      } else {
        do {
          let retired = ".deleted-" + tag
          let names = try fm.contentsOfDirectory(atPath: container.path)
          if names.contains(where: { name in
            let item = name.hasPrefix(".") && name.hasSuffix(".icloud") ? String(name.dropFirst().dropLast(7)) : name
            return item == tag || item == markerName(tag, "standalone") || item == retired ||
              (item.hasPrefix(retired + "-") && !item.hasSuffix(".request.marker"))
          }) { roots.append(container) }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { }
      }
    } else if moveObserved || SyncFolder.isInICloudDrive(legacy) {
      throw Failure.unavailable
    }
    return roots.map { SyncVault.DeleteTarget(folder: $0.path, tag: tag, identity: target.identity) }
  }

  public static func deleteData(target: SyncVault.DeleteTarget, locations: SyncFolderLocations,
    expectedContainer: String? = nil, admitted: () -> Bool = { true }, mayRetireLiveChain: () -> Bool = { true },
    waitForUpload: ((URL) throws -> Void)? = nil,
    boundary: (String) throws -> Void = { _ in }) throws -> SyncVault.DeleteTarget.Outcome {
    guard target.folder.hasPrefix("/"), let tag = target.tag, Base32.isTag(tag),
      let identity = target.identity, Base32.isTag(identity), admitted() else { return .unverified }
    let copies = try deletionCopies(target: target, locations: locations, expectedContainer: expectedContainer)
    let folder = URL(fileURLWithPath: target.folder, isDirectory: true).standardizedFileURL
    if !locations.isLegacy(folder) && folder.path != locations.container?.path {
      return try target.delete(admitted: admitted, mayRetireLiveChain: mayRetireLiveChain,
                               waitForUpload: waitForUpload, boundary: boundary)
    }
    let fm = FileManager.default
    for copy in copies {
      let root = URL(fileURLWithPath: copy.folder, isDirectory: true)
      guard !SyncFolderLocations.isPlaceholder(root) else { throw Failure.waitingForDownload }
      if !fm.fileExists(atPath: root.path), root.path == locations.container?.path {
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
      }
      if !fm.fileExists(atPath: root.path), root.path == locations.legacy.path {
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
      }
      if let refusal = try copy.deletionRefusal() { return refusal }
    }
    var pending = false
    var requests: [URL] = []
    var prepared: [SyncVault.DeleteTarget] = []
    for copy in copies {
      let requiresObservation = waitForUpload != nil && copy.folder == locations.container?.path
      let result = try copy.deleteCopy(admitted: admitted, mayRetireLiveChain: mayRetireLiveChain,
                                       requireObservation: requiresObservation, prepareOnly: true, boundary: boundary)
      if result == .replaced { return result }
      if result == .deleted { prepared.append(copy) }
      else {
        let request = copy.evidence("request.marker")
        if fm.fileExists(atPath: request.path) { requests.append(request) }
        pending = true
      }
    }
    for request in requests { try waitForUpload?(request) }
    for copy in prepared { try waitForUpload?(copy.evidence("marker")) }
    for copy in prepared {
      let result = try copy.deleteCopy(admitted: admitted, mayRetireLiveChain: mayRetireLiveChain, boundary: boundary)
      guard result == .deleted else { return result }
    }
    guard !pending else { return .unverified }
    for copy in prepared { try waitForUpload?(copy.evidence("complete.marker")) }
    if let container = locations.container, !copies.contains(where: { $0.folder == container.path }),
      try deletionCopies(target: target, locations: locations, expectedContainer: expectedContainer)
        .contains(where: { $0.folder == container.path }) { return .unverified }
    for copy in copies {
      let root = URL(fileURLWithPath: copy.folder, isDirectory: true)
      var failure: NSError?
      var result: Result<Void, Error> = .failure(Failure.unavailable)
      NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: root, options: [], error: &failure) { url in
        result = Result {
          guard admitted(), mayRetireLiveChain(), !fm.fileExists(atPath: url.appendingPathComponent(tag).path),
            !SyncFolderLocations.isPlaceholder(url.appendingPathComponent(tag)) else { throw Failure.unavailable }
          let retiredPrefix = ".deleted-" + tag
          let leftover = try fm.contentsOfDirectory(atPath: url.path).contains { name in
            let item = name.hasSuffix(".icloud") && name.hasPrefix(".") ? String(name.dropFirst().dropLast(7)) : name
            return !item.hasSuffix(".marker") && (item == retiredPrefix || item.hasPrefix(retiredPrefix + "-"))
          }
          guard !leftover else { throw Failure.unavailable }
          let names = [url.appendingPathComponent(PairingMailbox.namespace).appendingPathComponent(tag)]
            + ["intent", "ready", "standalone"].map { url.appendingPathComponent(markerName(tag, $0)) }
          for item in names {
            do { try fm.removeItem(at: item) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { continue }
          }
        }
      }
      if let failure { throw failure }
      try result.get()
    }
    return .deleted
  }

  private func admit(_ admitted: () -> Bool) throws {
    guard admitted() else { throw CancellationError() }
  }

  private func publishFence(admitted: () -> Bool) throws -> Bool {
    try admit(admitted)
    guard try !deleted(), try directory(locations.legacy), try !hasMarker("ready", in: locations.legacy),
      let container = locations.container else { return false }
    try checkUploaded(marker("ready", in: container))
    try admit(admitted)
    try writeMarker("ready", in: locations.legacy)
    return true
  }

  @discardableResult
  private func copy(_ bytes: Data, to destination: URL, createParents: Bool = true) throws -> String {
    let parent = destination.deletingLastPathComponent()
    if createParents {
      try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    } else if kind(parent) == nil {
      do { try fm.createDirectory(at: parent, withIntermediateDirectories: false) }
      catch let error as CocoaError where error.code == .fileWriteFileExists { }
    }
    return try coordinate(destination, options: .forReplacing) { url in
      if kind(url) == nil && !SyncFolderLocations.isPlaceholder(url) {
        try io.createExclusive(bytes, at: url, existing: {
          guard try read(url) == bytes else { throw Failure.collision }
        })
      }
      let existing = try readVersioned(url)
      guard existing.bytes == bytes else { throw Failure.collision }
      return existing.fingerprint
    }
  }

  private func sweep(into container: URL, activated: Bool, admitted: () -> Bool,
    boundary: (Boundary) throws -> Void) throws -> Set<String> {
    var inventory = Set<String>()
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    let targetChain = chain(in: container)
    let receiptFolder = targetChain.appendingPathComponent(".move-receipts", isDirectory: true)
    let receipts = Set((try? names(in: receiptFolder)) ?? [])
    let prior = Self.verifiedReplicas.object(forKey: targetChain as NSURL)?.files ?? [:]
    var verified: [URL: ReplicaVersion] = [:]
    defer { Self.verifiedReplicas.setObject(ReplicaVersions(verified), forKey: targetChain as NSURL) }
    var pending: Failure?
    func attempt(_ work: () throws -> Void) throws {
      do { try work() }
      catch Failure.waitingForDownload { pending = .waitingForDownload }
      catch Failure.waitingForUpload { pending = .waitingForUpload }
    }
    for source in [locations.legacy, frozen] {
      try attempt {
        let root = chain(in: source)
        guard try directory(source), try directory(root) else { return }
        for scope in try names(in: root) where Base32.isTag(scope) {
          try attempt {
            let directoryURL = root.appendingPathComponent(scope, isDirectory: true)
            guard try directory(directoryURL) else { return }
            for name in try names(in: directoryURL) where name.hasSuffix(".nns") && Base32.isTag(String(name.dropLast(4))) {
              try attempt {
                try admit(admitted)
                let source = directoryURL.appendingPathComponent(name)
                if let version = try copyReplicaFile(source, scope: scope, into: container,
                  activated: activated, receiptFolder: receiptFolder, receipts: receipts, prior: prior[source],
                  deadline: deadline, boundary: boundary) {
                  if !activated { inventory.insert("\(scope)/\(name)") }
                  verified[source] = version
                }
              }
            }
          }
        }
      }
    }
    if let pending { throw pending }
    return inventory
  }

  private func copyReplicaFile(_ source: URL, scope: String, into container: URL, activated: Bool,
    receiptFolder: URL, receipts: Set<String>, prior: ReplicaVersion?, deadline: TimeInterval,
    boundary: (Boundary) throws -> Void) throws -> ReplicaVersion? {
    let name = source.lastPathComponent
    let path = "\(keys.chainTag)/\(scope)/\(name)"
    let receipt = prior?.receipt ?? keys.tag("icloud-file/\(path)")
    let target = container.appendingPathComponent(path)
    let copied = receipts.contains(Self.markerName(keys.chainTag, receipt))
    if copied, let prior, !requireUpload || prior.checkedUpload,
      SyncVault.version(at: source)?.fingerprint == prior.source,
      SyncVault.version(at: target)?.fingerprint == prior.target {
      return prior
    }
    if ProcessInfo.processInfo.systemUptime >= deadline { throw Failure.waitingForUpload }
    let input = try readVersioned(source)
    let bytes = input.bytes
    let fileID = String(name.dropLast(4))
    guard let payload = try? keys.open(bytes, scopeTag: scope, fileId: fileID) else { return nil }
    if copied, let existing = try? readVersioned(target),
      existing.bytes == bytes || (try? keys.open(existing.bytes, scopeTag: scope, fileId: fileID)) == payload {
      try checkUploaded(target)
      return ReplicaVersion(receipt: receipt, source: input.fingerprint, target: existing.fingerprint, checkedUpload: requireUpload)
    }
    guard try !deleted(preferContainer: activated) else { throw CancellationError() }
    let fingerprint: String
    do {
      fingerprint = try copy(bytes, to: target, createParents: false)
    } catch Failure.collision {
      fingerprint = try coordinate(target, options: .forReplacing) { url in
        let existing = try readVersioned(url)
        if existing.bytes == bytes { return existing.fingerprint }
        if let decoded = try? keys.open(existing.bytes, scopeTag: scope, fileId: fileID) {
          guard decoded == payload else { throw Failure.collision }
          return existing.fingerprint
        }
        try io.replace(bytes, at: url)
        let replaced = try readVersioned(url)
        guard replaced.bytes == bytes else { throw Failure.collision }
        return replaced.fingerprint
      }
    }
    try boundary(.copiedFile)
    try checkUploaded(target)
    try copy(markerBytes(receipt), to: marker(receipt, in: receiptFolder), createParents: false)
    return ReplicaVersion(receipt: receipt, source: input.fingerprint, target: fingerprint, checkedUpload: requireUpload)
  }

  private static func inventoryPaths(_ bytes: Data) -> [String]? {
    guard let text = String(data: bytes, encoding: .utf8) else { return nil }
    let paths = text.split(separator: "\n").map(String.init)
    guard paths.allSatisfy({ path in
      let parts = path.split(separator: "/", omittingEmptySubsequences: false)
      return parts.count == 2 && Base32.isTag(String(parts[0])) && parts[1].hasSuffix(".nns") &&
        Base32.isTag(String(parts[1].dropLast(4)))
    }) else { return nil }
    return paths
  }

  private func inventories(in chain: URL, keys: SyncKeys) throws -> [[String]] {
    let folder = chain.appendingPathComponent(".move-inventories")
    guard try directory(folder) else { return [] }
    return try names(in: folder).compactMap { name in
      guard Base32.isTag(name), let bytes = try? read(folder.appendingPathComponent(name)),
        keys.tag("icloud-inventory/" + String(decoding: bytes, as: UTF8.self)) == name else { return nil }
      return Self.inventoryPaths(bytes)
    }
  }

  static func hasCompleteInventory(in chain: URL) -> Bool {
    let folder = chain.appendingPathComponent(".move-inventories")
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return false }
    return items.contains { item in
      guard Base32.isTag(item.lastPathComponent), SyncVault.isDownloaded(item),
        let bytes = try? Data(contentsOf: item), let paths = inventoryPaths(bytes) else { return false }
      return paths.allSatisfy { path in
        let url = chain.appendingPathComponent(path)
        return fm.fileExists(atPath: url.path) && SyncVault.isDownloaded(url)
      }
    }
  }

  static func preservesReplicaFile(in chain: URL, scope: String, id: String, keys: SyncKeys) -> Bool {
    let receipts = chain.appendingPathComponent(".move-receipts")
    let receipt = keys.tag("icloud-file/\(keys.chainTag)/\(scope)/\(id).nns")
    let marker = receipts.appendingPathComponent(markerName(keys.chainTag, receipt))
    if FileManager.default.fileExists(atPath: marker.path) || SyncFolderLocations.isPlaceholder(marker) ||
      SyncFolderLocations.isPlaceholder(receipts) { return true }
    let inventory = chain.appendingPathComponent(".move-inventories")
    if SyncFolderLocations.isPlaceholder(inventory) { return true }
    guard FileManager.default.fileExists(atPath: inventory.path) else {
      return false
    }
    guard let items = try? FileManager.default.contentsOfDirectory(at: inventory, includingPropertiesForKeys: nil) else { return true }
    let path = "\(scope)/\(id).nns"
    return items.contains { item in
      guard SyncVault.isDownloaded(item), let bytes = try? Data(contentsOf: item),
        let paths = inventoryPaths(bytes) else { return true }
      return paths.contains(path)
    }
  }

  public func hydrateChain(in folder: URL) throws {
    try checkDownloaded(folder)
    try checkDownloaded(chain(in: folder))
  }

  private func directory(_ url: URL) throws -> Bool {
    try checkDownloaded(url)
    return kind(url) == .directory
  }

  private func names(in folder: URL) throws -> [String] {
    let names = try fm.contentsOfDirectory(atPath: folder.path)
    return Set(names.map { name in
      name.hasPrefix(".") && name.hasSuffix(".icloud") ? String(name.dropFirst().dropLast(".icloud".count)) : name
    }).sorted()
  }

  private func kind(_ url: URL) -> ItemKind? {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return nil }
    if info.st_mode & S_IFMT == S_IFDIR { return .directory }
    if info.st_mode & S_IFMT == S_IFREG { return .regular }
    return .unknown
  }

  private func checkDownloaded(_ url: URL, inspectFolderStatus: Bool = true) throws {
    var info = stat()
    let dataless = lstat(url.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    if dataless || SyncFolderLocations.isPlaceholder(url) || (kind(url) == .directory ? inspectFolderStatus && folderNotDownloaded(url) == true : kind(url) == .regular && !SyncVault.isDownloaded(url)) {
      download(url)
      throw Failure.waitingForDownload
    }
  }

  private func read(_ url: URL) throws -> Data {
    try readVersioned(url).bytes
  }

  private func readVersioned(_ url: URL) throws -> (bytes: Data, fingerprint: String) {
    try checkDownloaded(url)
    guard kind(url) == .regular, let before = SyncVault.version(at: url)?.fingerprint else { throw Failure.unavailable }
    let bytes = try Data(contentsOf: url)
    guard SyncVault.version(at: url)?.fingerprint == before else { throw Failure.unavailable }
    return (bytes, before)
  }

  private func checkUploaded(_ url: URL) throws {
    if requireUpload, try !uploaded(url) {
      throw Failure.waitingForUpload
    }
  }

  private func coordinate<T>(_ url: URL, options: NSFileCoordinator.WritingOptions, _ work: (URL) throws -> T) throws -> T {
    var error: NSError?
    var result: Result<T, Error> = .failure(Failure.unavailable)
    NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: options, error: &error) {
      url in result = Result { try work(url) }
    }
    if let error { throw error }
    return try result.get()
  }
}
