import Darwin
import Foundation
import os

public final class SyncVault {
  enum ChainIdentityFailure: Error { case waitingForDownload }

  public static let fileExtension = "nns"
  private static let stagingPrefix = ".pending-"
  private static let stagingLifetime: TimeInterval = 7 * 86_400

  public let folder: URL
  let keys: SyncKeys
  let fileManager = FileManager.default

  public final class Operation: Sendable {
    public struct Unavailable: Error { public init() {} }

    public struct Location: Equatable, Sendable {
      let root: String
      let chain: String

      init?(_ folder: URL, _ cid: URL) {
        var info = stat()
        guard stat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        root = "\(info.st_dev):\(info.st_ino)"
        guard lstat(cid.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        chain = "\(info.st_dev):\(info.st_ino)"
      }
    }

    private let folder: URL
    let cid: URL
    private struct Observation: Sendable {
      let location: Location
      let marker: String?
    }

    private let observed: OSAllocatedUnfairLock<Observation?>
    public var location: Location? { observed.withLock { $0?.location } }
    private let invalid = OSAllocatedUnfairLock(initialState: false)
    private let trusted = OSAllocatedUnfairLock<DeleteTarget?>(initialState: nil)

    public var invalidated: Bool { invalid.withLock { $0 } }

    private let verifyOwner: @Sendable () throws -> Void

    public init(folder: URL, keys: SyncKeys, verifyOwner: @escaping @Sendable () throws -> Void = {}) {
      self.verifyOwner = verifyOwner
      self.folder = folder
      cid = folder.appendingPathComponent(keys.chainTag, isDirectory: true)
      observed = OSAllocatedUnfairLock(initialState: Location(folder, cid).map { Observation(location: $0, marker: nil) })
    }

    public var current: Bool {
      guard !invalid.withLock({ $0 }) else { return false }
      let named = Location(folder, cid)
      let prior = observed.withLock { $0 }
      guard let prior else {
        guard let named else { return false }
        let marker = try? SyncVault.availableChainIdentity(at: cid)
        return observed.withLock {
          if $0 == nil { $0 = Observation(location: named, marker: marker) }
          return $0?.location == named
        }
      }
      if named == prior.location { return true }
      if named == nil, let marker = prior.marker, trusted.withLock({ $0 == nil }),
        !FileManager.default.fileExists(atPath: cid.path),
        (try? SyncVault.chainIdentity(at: folder, name: ".deleted-\(cid.lastPathComponent)-\(marker).complete.marker")) == marker {
        observed.withLock { $0 = nil }
      } else {
        invalid.withLock { $0 = true }
      }
      return false
    }

    fileprivate func trust(_ target: DeleteTarget) {
      trusted.withLock { $0 = target }
    }

    public func verify() throws {
      try verifyOwner()
      guard current else { throw Unavailable() }
      if let target = trusted.withLock({ $0 }) {
        guard (try? SyncVault.matches(target, at: cid)) == true, current else {
          invalid.withLock { $0 = true }
          throw Unavailable()
        }
      }
    }
  }

  private static func matches(_ target: DeleteTarget, at chain: URL) throws -> Bool {
    if let canonical = try chainIdentity(at: chain, name: chainIdentityName) {
      return target.identities.contains(canonical)
    }
    for id in target.identities where Base32.isTag(id) {
      if (try? chainIdentity(at: chain, name: legacyIdentityPrefix + id)) == id { return true }
    }
    return false
  }

  private func matchesInstallation(_ target: DeleteTarget, folder original: String) throws -> Bool {
    guard target.tag == keys.chainTag else { return false }
    if target.folder == original { return true }
    guard target.folder == folder.path else { return false }
    let locations = SyncFolderLocations(legacy: URL(fileURLWithPath: original, isDirectory: true), container: folder)
    return try SyncFolderMove(locations: locations, keys: keys).hasMarker("ready", in: folder)
  }

  public func verifyChain(previous: DeleteTarget?, folder: String, requireApp: Bool, admitted: () -> Bool) throws {
    try operation.verify()
    guard admitted(), chainExists() else { throw Operation.Unavailable() }
    if let previous {
      guard try matchesInstallation(previous, folder: folder),
        previous.identity.map(Base32.isTag) == true else { throw Operation.Unavailable() }
      operation.trust(previous)
      try operation.verify()
    }
    if requireApp || previous?.folder != folder {
      let entries = try entriesFromExistingChain("app")
      var pending: [URL] = []
      var authenticated = false
      for entry in entries {
        guard admitted(), operation.current else { throw Operation.Unavailable() }
        switch readEntry(entry, scope: "app", requestDownload: false) {
        case .payload: authenticated = true
        case .notDownloaded: pending.append(fileURL(scope: "app", id: entry.id))
        default: continue
        }
        if authenticated { break }
      }
      guard authenticated else {
        if admitted(), operation.current { Self.requestProof(pending, key: scopeURL("app").path) }
        throw Operation.Unavailable()
      }
    }
    if previous == nil {
      try adoptLegacyChainIdentity(admitted: { admitted() && self.operation.current })
      guard let target = try deleteTarget() else { throw Operation.Unavailable() }
      operation.trust(target)
    }
    try operation.verify()
  }

  public private(set) var operation: Operation

  public init(folder: URL, keys: SyncKeys, operation: Operation? = nil) {
    self.folder = folder
    self.keys = keys
    self.operation = operation ?? Operation(folder: folder, keys: keys)
  }

  public var chainURL: URL { folder.appendingPathComponent(keys.chainTag, isDirectory: true) }
  func scopeURL(_ scope: String) -> URL { chainURL.appendingPathComponent(keys.scopeTag(scope), isDirectory: true) }

  public func chainExists() -> Bool {
    var isDirectory: ObjCBool = false
    guard fileManager.fileExists(atPath: chainURL.path, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
    return (try? deletionInProgress()) == false
  }

  public func createChain() throws {
    try fileManager.createDirectory(at: chainURL, withIntermediateDirectories: true)
    try? initializeChainIdentity(at: chainURL)
    if operation.location == nil { operation = Operation(folder: folder, keys: keys) }
  }

  private func initializeChainIdentity(at chain: URL) throws {
    guard try Self.availableChainIdentity(at: chain) == nil else { return }
    try installChainIdentity(SyncKeys.newFileId(), at: chain)
  }

  private func installChainIdentity(_ value: String, at chain: URL, name: String = SyncVault.chainIdentityName) throws {
    guard try Self.chainIdentity(at: chain, name: name) == nil else { return }
    let identity = chain.resolvingSymlinksInPath().appendingPathComponent(name)
    try PairingPOSIXDurableIO().createExclusive(Data(value.utf8), at: identity, existing: {
      guard try Self.chainIdentity(at: chain, name: name) != nil else { throw CocoaError(.fileWriteUnknown) }
    })
  }

  func copyChainIdentities(to target: SyncVault, admitted: () -> Bool) throws {
    guard try chainIsPresent() else { return }
    let source = try coordinate(reading: chainURL) { try Self.chainIdentities(at: $0) }
    guard !source.isEmpty else { return }
    try target.coordinate(writing: target.chainURL, options: []) { chain in
      let existing = try Self.chainIdentities(at: chain)
      guard existing.isEmpty || !Set(existing.values).isDisjoint(with: source.values) else { throw CocoaError(.fileWriteFileExists) }
      for (name, identity) in source {
        guard admitted() else { throw CancellationError() }
        try target.installChainIdentity(identity, at: chain, name: name)
      }
    }
  }

  func chainIdentityFiles() throws -> [URL] {
    try Self.chainIdentities(at: chainURL).keys.sorted().map { chainURL.appendingPathComponent($0) }
  }

  private func authenticatedApp(at chain: URL, admitted: () -> Bool) throws -> Bool {
    let scope = keys.scopeTag("app")
    let directory = chain.appendingPathComponent(scope, isDirectory: true)
    let names = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
    return names.lazy.filter { $0.pathExtension == Self.fileExtension }.contains { file in
      let id = file.deletingPathExtension().lastPathComponent
      guard admitted(), Base32.isTag(id), Self.isDownloaded(file), Self.version(at: file) != nil,
        let bytes = try? Data(contentsOf: file) else { return false }
      return (try? keys.open(bytes, scopeTag: scope, fileId: id)) != nil
    }
  }

  func adoptLegacyChainIdentity(admitted: () -> Bool) throws {
    guard admitted(), chainExists() else { return }
    try coordinate(writing: chainURL, options: []) { chain in
      guard admitted(), try Self.availableChainIdentity(at: chain) == nil,
        try Self.chainIdentity(at: chain, name: Self.deletedMarkerName) == nil else { return }
      if try authenticatedApp(at: chain, admitted: admitted), admitted() {
        let identity = SyncKeys.newFileId()
        try installChainIdentity(identity, at: chain, name: Self.legacyIdentityPrefix + identity)
      }
    }
  }

  @discardableResult
  public func write(scope: String, payload: Data) throws -> String {
    try write(scope: scope, payload: payload, requireChain: false)
  }

  public func writeToExistingChain(scope: String, payload: Data, admitted: () -> Bool = { true }) throws -> String {
    try write(scope: scope, payload: payload, requireChain: true, admitted: admitted)
  }

  private func write(scope: String, payload: Data, requireChain: Bool, admitted: () -> Bool = { true }) throws -> String {
    guard admitted() else { throw CancellationError() }
    let id = SyncKeys.newFileId()
    let scopeTag = keys.scopeTag(scope)
    let sealed = try keys.seal(payload, scopeTag: scopeTag, fileId: id)
    let directory = scopeURL(scope)
    if requireChain {
      guard chainExists() else { throw CocoaError(.fileNoSuchFile) }
      try operation.verify()
      do {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
      } catch let error as CocoaError where error.code == .fileWriteFileExists {
        guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw error }
      }
    } else {
      try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let destination = directory.appendingPathComponent("\(id).\(Self.fileExtension)")
    let temporary: URL
    let cleanup: URL
    if requireChain {
      temporary = directory.appendingPathComponent(Self.stagingPrefix + id)
      cleanup = temporary
    } else {
      let staging = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: directory, create: true)
      temporary = staging.appendingPathComponent(id)
      cleanup = staging
    }
    var ownsStaging = !requireChain
    defer { if ownsStaging && (!requireChain || operation.current) { try? fileManager.removeItem(at: cleanup) } }
    if requireChain {
      try operation.verify()
      try sealed.write(to: temporary, options: .withoutOverwriting)
      ownsStaging = true
      try syncDurably(temporary, flags: O_RDWR | O_NOFOLLOW)
    } else {
      try sealed.write(to: temporary)
    }
    try coordinate(writing: destination, options: .forReplacing) { url in
      guard admitted(), !requireChain || self.chainExists() else { throw CancellationError() }
      if requireChain { try self.operation.verify() }
      try self.fileManager.moveItem(at: temporary, to: url)
      if requireChain {
        try self.syncDurably(url.deletingLastPathComponent(), flags: O_RDONLY | O_DIRECTORY)
        try self.syncDurably(self.chainURL, flags: O_RDONLY | O_DIRECTORY)
      }
    }
    if requireChain {
      try operation.verify()
      sweepStaging(in: directory, now: Date())
      try operation.verify()
    }
    return id
  }

  private func syncDurably(_ url: URL, flags: Int32) throws {
    try Self.flush(url, flags: flags)
  }

  private static func flush(_ url: URL, flags: Int32) throws {
    let descriptor = open(url.path, flags | O_CLOEXEC)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(descriptor) }
    if fcntl(descriptor, F_FULLFSYNC) != 0 {
      guard errno == ENOTSUP || errno == EINVAL || errno == ENOTTY else { throw CocoaError(.fileWriteUnknown) }
      guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
  }

  private func sweepStaging(in directory: URL, now: Date) {
    guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
    let cutoff = now.addingTimeInterval(-Self.stagingLifetime)
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
    func expired(_ candidate: URL) -> Bool {
      var url = candidate
      url.removeAllCachedResourceValues()
      guard let stat = try? url.resourceValues(forKeys: keys), stat.isRegularFile == true, stat.isSymbolicLink == false,
        let modified = stat.contentModificationDate
      else { return false }
      return modified < cutoff
    }
    for name in names where name.hasPrefix(Self.stagingPrefix) {
      guard Base32.isTag(String(name.dropFirst(Self.stagingPrefix.count))) else { continue }
      let item = directory.appendingPathComponent(name)
      guard expired(item) else { continue }
      try? coordinate(writing: item, options: .forDeleting) { url in
        if expired(url), (try? self.operation.verify()) != nil { try self.fileManager.removeItem(at: url) }
      }
    }
  }

  public func remove(scope: String, ids: [String]) {
    let directory = scopeURL(scope)
    for id in ids where !SyncFolderMove.preservesReplicaFile(in: chainURL, scope: keys.scopeTag(scope), id: id, keys: keys) {
      let url = directory.appendingPathComponent("\(id).\(Self.fileExtension)")
      try? coordinate(writing: url, options: .forDeleting) { url in try self.fileManager.removeItem(at: url) }
      try? fileManager.removeItem(at: directory.appendingPathComponent(".\(id).\(Self.fileExtension).icloud"))
    }
  }

  public func removeFromExistingChain(scope: String, ids: [String], admitted: () -> Bool) throws {
    let directory = scopeURL(scope)
    for id in ids where !SyncFolderMove.preservesReplicaFile(in: chainURL, scope: keys.scopeTag(scope), id: id, keys: keys) {
      guard Base32.isTag(id), chainExists(), admitted() else { throw CocoaError(.fileWriteUnknown) }
      for name in ["\(id).\(Self.fileExtension)", ".\(id).\(Self.fileExtension).icloud"] {
        let item = directory.appendingPathComponent(name)
        do {
          try coordinate(writing: item, options: .forDeleting) { url in
            guard admitted() else { throw CancellationError() }
            try self.operation.verify()
            try self.fileManager.removeItem(at: url)
          }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
          continue
        }
      }
    }
  }

  private static let chainIdentityName = ".chain-id"
  private static let legacyIdentityPrefix = ".chain-id-"
  private static let deletedMarkerName = ".sync-data-deleted"

  public struct DeleteTarget: Codable, Sendable, Equatable {
    public let folder: String
    public let tag: String?
    public let identity: String?
    public let aliases: [String]?

    var identities: Set<String> {
      Set((aliases ?? []) + [identity].compactMap { $0 })
    }

    public init(folder: String, tag: String?, identity: String?, aliases: [String]? = nil) {
      self.folder = folder
      self.tag = tag
      self.identity = identity
      self.aliases = aliases
    }

    public enum Outcome: String, Equatable, Sendable {
      case deleted, replaced, unverified
    }

    public static func legacy(folder: String, cid: Data?) -> Self {
      Self(folder: folder, tag: cid.flatMap { $0.count == 16 ? Base32.encode($0) : nil }, identity: nil)
    }

    public func isGone() throws -> Bool {
      guard folder.hasPrefix("/"), let tag, Base32.isTag(tag) else { return false }
      let parent = URL(fileURLWithPath: folder, isDirectory: true)
      guard !SyncFolder.isInICloudDrive(parent.resolvingSymlinksInPath()),
        !parent.path.contains("/Library/CloudStorage/") else { return false }
      var error: NSError?
      var result: Result<Bool, Error> = .success(false)
      NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: parent, options: [.withoutChanges], error: &error) { directory in
        result = Result {
          guard directory.resolvingSymlinksInPath().path == parent.resolvingSymlinksInPath().path else { return false }
          let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
          let prefix = ".deleted-" + tag
          return !names.contains(tag) && !names.contains(".\(tag).icloud") && !names.contains { name in
            let item = name.hasSuffix(".icloud") && name.hasPrefix(".") ? String(name.dropFirst().dropLast(7)) : name
            return !item.hasSuffix(".marker") && (item == prefix || item.hasPrefix(prefix + "-"))
          }
        }
      }
      if let error { throw error }
      return try result.get()
    }

    public func leftoverPath() throws -> String? {
      guard folder.hasPrefix("/"), let tag, Base32.isTag(tag) else { return nil }
      let directory = URL(fileURLWithPath: folder, isDirectory: true)
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      return try ownedAside(in: directory, names: names)?.path
    }

    fileprivate func ownedAside(in directory: URL, names: [String]) throws -> URL? {
      guard let tag, let identity, Base32.isTag(identity) else { return nil }
      let legacy = ".deleted-" + tag
      let current = legacy + "-" + identity
      for name in [current, legacy] where names.contains(name) {
        let aside = directory.appendingPathComponent(name, isDirectory: true)
        guard (try? SyncVault.requireDirectory(aside)) != nil else { continue }
        if let marked = try? SyncVault.chainIdentity(at: aside, name: SyncVault.deletedMarkerName) {
          if marked == identity { return aside }
          continue
        }
        if let matches = try? matchesIdentity(at: aside, identity: identity), matches { return aside }
        if name == current, try SyncVault.chainIdentity(at: directory, name: name + ".marker") == identity { return aside }
      }
      return nil
    }

    public static func waitUntilUploaded(
      _ url: URL, timeout: TimeInterval = 20, admitted: () -> Bool,
      uploaded: (URL) throws -> Bool = {
        try $0.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey]).ubiquitousItemIsUploaded == true
      }
    ) throws {
      let deadline = ProcessInfo.processInfo.systemUptime + timeout
      repeat {
        guard admitted() else { throw CancellationError() }
        if try uploaded(url) { return }
        Thread.sleep(forTimeInterval: 0.2)
      } while ProcessInfo.processInfo.systemUptime < deadline
      throw CocoaError(.fileWriteUnknown)
    }

    fileprivate func liveRefusal(at chain: URL, identity: String) throws -> Outcome? {
      if let current = try SyncVault.chainIdentity(at: chain, name: SyncVault.chainIdentityName) {
        return current == identity ? nil : .replaced
      }
      if try SyncVault.chainIdentity(at: chain, name: SyncVault.legacyIdentityPrefix + identity) == identity { return nil }
      let names = try FileManager.default.contentsOfDirectory(atPath: chain.path)
      return names.contains(where: { $0.hasPrefix("." + SyncVault.legacyIdentityPrefix) && $0.hasSuffix(".icloud") })
        ? .unverified : .replaced
    }

    fileprivate func matchesIdentity(at chain: URL, identity: String) throws -> Bool {
      try liveRefusal(at: chain, identity: identity) == nil
    }

    private func retirementItems(in names: [String], tag: String, identity: String) -> Bool {
      let legacy = ".deleted-" + tag
      let current = legacy + "-" + identity
      return [legacy, current, current + ".marker", tag].contains { name in
        names.contains(name) || names.contains(".\(name).icloud")
      }
    }

    func deletionRefusal() throws -> Outcome? {
      guard folder.hasPrefix("/"), let tag, Base32.isTag(tag), let identity, Base32.isTag(identity) else { return .unverified }
      let directory = URL(fileURLWithPath: folder, isDirectory: true)
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      if names.contains(tag) { return try liveRefusal(at: directory.appendingPathComponent(tag), identity: identity) }
      if try ownedAside(in: directory, names: names) != nil { return nil }
      let proof = ".deleted-\(tag)-\(identity).marker"
      if try SyncVault.chainIdentity(at: directory, name: proof) == identity { return nil }
      return retirementItems(in: names, tag: tag, identity: identity) ? .unverified : nil
    }

    public func delete(admitted: () -> Bool = { true }, mayRetireLiveChain: () -> Bool = { true },
                       waitForUpload: ((URL) throws -> Void)? = nil,
                       boundary: (String) throws -> Void = { _ in }) throws -> Outcome {
      try delete(admitted: admitted, mayRetireLiveChain: mayRetireLiveChain, waitForUpload: waitForUpload,
                 boundary: boundary, exclusiveRename: Self.exclusiveRename)
    }

    func deleteCopy(admitted: () -> Bool, mayRetireLiveChain: () -> Bool, requireObservation: Bool = false,
                    prepareOnly: Bool = false, boundary: (String) throws -> Void) throws -> Outcome {
      try delete(admitted: admitted, mayRetireLiveChain: mayRetireLiveChain,
                 allowAbsent: true, requireObservation: requireObservation, prepareOnly: prepareOnly,
                 boundary: boundary, exclusiveRename: Self.exclusiveRename)
    }

    func evidence(_ suffix: String) -> URL {
      URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(".deleted-\(tag ?? "")-\(identity ?? "")." + suffix)
    }

    private static func exclusiveRename(_ from: URL, _ to: URL) -> Int32 {
      renameatx_np(AT_FDCWD, from.path, AT_FDCWD, to.path, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }

    private static func move(_ from: URL, _ to: URL, exclusiveRename: (URL, URL) -> Int32) throws {
      let failure = exclusiveRename(from, to)
      if failure == 0 { return }
      if failure == ENOTSUP || failure == ENOSYS || failure == EINVAL {
        var info = stat()
        if lstat(to.path, &info) != 0, errno == ENOENT, rename(from.path, to.path) == 0 { return }
      }
      throw CocoaError(.fileWriteUnknown)
    }

    func delete(admitted: () -> Bool, mayRetireLiveChain: () -> Bool = { true },
                waitForUpload: ((URL) throws -> Void)? = nil, allowAbsent: Bool = false, requireObservation: Bool = false,
                prepareOnly: Bool = false, boundary: (String) throws -> Void, exclusiveRename: (URL, URL) -> Int32) throws -> Outcome {
      guard folder.hasPrefix("/"), let tag, Base32.isTag(tag), let identity, Base32.isTag(identity) else { return .unverified }
      let manager = FileManager.default
      let parent = URL(fileURLWithPath: folder, isDirectory: true)
      let name = ".deleted-\(tag)-\(identity)"
      let proofName = name + ".marker"
      let completionName = name + ".complete.marker"

      func coordinate<T>(_ work: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: parent, options: [], error: &error) { directory in
          result = Result {
            guard directory.resolvingSymlinksInPath().path == parent.resolvingSymlinksInPath().path else { throw CancellationError() }
            return try work(directory)
          }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
      }

      let retired: Outcome = try coordinate { directory in
        guard admitted() else { return .unverified }
        let chain = directory.appendingPathComponent(tag, isDirectory: true)
        let aside = directory.appendingPathComponent(name, isDirectory: true)
        let names = try manager.contentsOfDirectory(atPath: directory.path)
        guard !names.contains(".\(tag).icloud"), !names.contains(".\(name).icloud") else { return .unverified }
        let proof = try SyncVault.chainIdentity(at: directory, name: proofName)
        if let owned = try ownedAside(in: directory, names: names) {
          if owned != aside {
            guard !names.contains(name), admitted() else { return .unverified }
            try Self.move(owned, aside, exclusiveRename: exclusiveRename)
            try SyncVault.flush(directory, flags: O_RDONLY | O_DIRECTORY)
          }
        } else if names.contains(tag) {
          guard !names.contains(name), mayRetireLiveChain() else { return .unverified }
          do {
            if let refusal = try liveRefusal(at: chain, identity: identity) { return refusal }
          } catch { return .unverified }
          try boundary("beforeMarker")
          guard admitted(), mayRetireLiveChain() else { return .unverified }
          try Self.move(chain, aside, exclusiveRename: exclusiveRename)
          try SyncVault.flush(directory, flags: O_RDONLY | O_DIRECTORY)
          try boundary("afterMarker")
        } else {
          if requireObservation, try SyncVault.chainIdentity(at: directory, name: completionName) != identity {
            guard mayRetireLiveChain() else { return .unverified }
            let requestName = name + ".request.marker"
            if try SyncVault.chainIdentity(at: directory, name: requestName) == nil {
              try SyncVault.writeIdentity(identity, to: directory.appendingPathComponent(requestName))
            }
            return .unverified
          }
          if proof != identity {
            guard allowAbsent, !retirementItems(in: names, tag: tag, identity: identity), mayRetireLiveChain()
            else { return .unverified }
          }
        }
        if proof != identity {
          guard proof == nil, admitted() else { return .unverified }
          try SyncVault.writeIdentity(identity, to: directory.appendingPathComponent(proofName))
          try boundary("markerWritten")
        }
        return .deleted
      }
      guard retired == .deleted, !prepareOnly else { return retired }
      try waitForUpload?(parent.appendingPathComponent(proofName))

      return try coordinate { directory in
        guard admitted(), try SyncVault.chainIdentity(at: directory, name: proofName) == identity else { return .unverified }
        let names = try manager.contentsOfDirectory(atPath: directory.path)
        guard !names.contains(".\(tag).icloud"), !names.contains(".\(name).icloud") else { return .unverified }
        if names.contains(tag) {
          let chain = directory.appendingPathComponent(tag)
          if try liveRefusal(at: chain, identity: identity) != .replaced { return .unverified }
        }
        if names.contains(name) {
          let aside = directory.appendingPathComponent(name, isDirectory: true)
          for child in try manager.contentsOfDirectory(at: aside, includingPropertiesForKeys: nil) {
            guard admitted() else { return .unverified }
            try manager.removeItem(at: child)
            try boundary("removedChild")
          }
          guard admitted() else { return .unverified }
          try boundary("beforeRmdir")
          guard admitted() else { return .unverified }
          guard rmdir(aside.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
          try SyncVault.flush(directory, flags: O_RDONLY | O_DIRECTORY)
          let remaining = try manager.contentsOfDirectory(atPath: directory.path)
          guard !remaining.contains(name), !remaining.contains(".\(name).icloud") else { return .unverified }
        }
        guard admitted() else { return .unverified }
        if try SyncVault.chainIdentity(at: directory, name: completionName) == nil {
          try SyncVault.writeIdentity(identity, to: directory.appendingPathComponent(completionName))
        }
        if names.contains(name) { try boundary("afterRmdir") }
        return admitted() ? .deleted : .unverified
      }
    }
  }

  private static func deletionIdentity(_ name: String, tag: String, folder: URL) throws -> String? {
    let prefix = ".deleted-" + tag + "-"
    let suffix = [".request.marker", ".complete.marker", ".marker"].first { name.hasSuffix($0) } ?? ""
    guard name.hasPrefix(prefix), !suffix.isEmpty else { return nil }
    let identity = String(name.dropFirst(prefix.count).dropLast(suffix.count))
    guard Base32.isTag(identity), try Self.chainIdentity(at: folder, name: name) == identity else { return nil }
    return identity
  }

  func deletionRequest() throws -> DeletionEvidence? {
    guard fileManager.fileExists(atPath: folder.path) else { return nil }
    for name in try fileManager.contentsOfDirectory(atPath: folder.path) where name.hasSuffix(".request.marker") {
      guard let identity = try Self.deletionIdentity(name, tag: keys.chainTag, folder: folder), fileManager.fileExists(atPath: chainURL.path) else { continue }
      let target = DeleteTarget(folder: folder.path, tag: keys.chainTag, identity: identity)
      if try target.matchesIdentity(at: chainURL, identity: identity) { return .live(target, name) }
    }
    return nil
  }

  static func deletionApplies(tag: String, from folder: URL, to active: URL?) throws -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: folder.path) else { return false }
    let names = try fm.contentsOfDirectory(atPath: folder.path)
    for name in names {
      guard let identity = try deletionIdentity(name, tag: tag, folder: folder) else { continue }
      guard let active else { return true }
      let chain = active.appendingPathComponent(tag)
      guard fm.fileExists(atPath: chain.path) else { return true }
      let target = DeleteTarget(folder: active.path, tag: tag, identity: identity)
      if try target.liveRefusal(at: chain, identity: identity) != .replaced { return true }
    }
    return false
  }

  enum DeletionEvidence: Sendable {
    case removed
    case live(DeleteTarget, String)

    func retire(in container: URL, admitted: () -> Bool) throws -> URL? {
      guard case let .live(target, marker) = self, target.folder == container.path,
        let tag = target.tag, let identity = target.identity else { return nil }
      guard try target.deleteCopy(admitted: admitted, mayRetireLiveChain: {
        admitted() && (try? SyncVault.deletionIdentity(marker, tag: tag, folder: container)) == identity
      }, boundary: { _ in }) == .deleted else { return nil }
      return target.evidence("complete.marker")
    }
  }

  func deletionEvidence(for target: DeleteTarget, active: URL? = nil) throws -> DeletionEvidence? {
    guard target.tag == keys.chainTag, let primary = target.identity, Base32.isTag(primary),
      fileManager.fileExists(atPath: folder.path) else { return nil }
    let names = try fileManager.contentsOfDirectory(atPath: folder.path)
    let activeFolder = active ?? folder
    let chain = activeFolder.appendingPathComponent(keys.chainTag)
    let live = try SyncVault(folder: activeFolder, keys: keys).chainIsPresent()
    for identity in target.identities where Base32.isTag(identity) {
      let local = DeleteTarget(folder: folder.path, tag: keys.chainTag, identity: identity)
      if live, try !local.matchesIdentity(at: chain, identity: identity) { continue }
      if !live, try local.ownedAside(in: folder, names: names) != nil { return .removed }
      for name in names where !live || identity == primary || name.hasSuffix(".request.marker") {
        guard try Self.deletionIdentity(name, tag: keys.chainTag, folder: folder) == identity else { continue }
        return live ? .live(local, name) : .removed
      }
    }
    return nil
  }

  func deletionInProgress() throws -> Bool {
    try Self.deletionInProgress(tag: keys.chainTag, folder: folder)
  }

  static func deletionInProgress(tag: String, folder: URL) throws -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: folder.path) else { return false }
    let chainURL = folder.appendingPathComponent(tag, isDirectory: true)
    let names = try fm.contentsOfDirectory(atPath: folder.path)
    let live = names.contains(tag)
    let prefix = ".deleted-" + tag
    for name in names where name == prefix || name.hasPrefix(prefix + "-") || (name.hasPrefix("." + prefix + "-") && name.hasSuffix(".icloud")) {
      let item = name.hasSuffix(".icloud") ? String(name.dropFirst().dropLast(7)) : name
      if item.hasSuffix(".marker") {
        guard let identity = try deletionIdentity(item, tag: tag, folder: folder) else { continue }
        if !live { return true }
        let target = DeleteTarget(folder: folder.path, tag: tag, identity: identity)
        if try target.liveRefusal(at: chainURL, identity: identity) != .replaced { return true }
      } else if !live {
        let aside = folder.appendingPathComponent(name, isDirectory: true)
        if name == prefix {
          if try Self.chainIdentity(at: aside, name: Self.deletedMarkerName) != nil { return true }
        } else {
          let identity = String(name.dropFirst(prefix.count + 1))
          let target = DeleteTarget(folder: folder.path, tag: tag, identity: identity)
          if Base32.isTag(identity), try target.matchesIdentity(at: aside, identity: identity) { return true }
        }
      }
    }
    return false
  }

  func recordIdentities(previous: DeleteTarget?, folder: String, admitted: () -> Bool,
    save: (DeleteTarget) throws -> Void, failed: () -> Void) {
    guard let target = try? authenticatedDeleteTarget(previous: previous, folder: folder, admitted: admitted), admitted() else { return }
    do { try save(target) } catch { failed() }
  }

  func authenticatedDeleteTarget(previous: DeleteTarget?, folder: String, admitted: () -> Bool) throws -> DeleteTarget? {
    guard admitted(), chainExists() else { return nil }
    if let previous, try !matchesInstallation(previous, folder: folder) { return nil }
    return try coordinate(reading: chainURL) { chain in
      guard try Self.chainIdentity(at: chain, name: Self.deletedMarkerName) == nil else { return nil }
      let primary: String
      let aliases: [String]
      if let canonical = try Self.chainIdentity(at: chain, name: Self.chainIdentityName) {
        guard previous == nil || previous?.identities.contains(canonical) == true else { return nil }
        primary = canonical
        aliases = []
      } else {
        let live = Set(try Self.chainIdentities(at: chain, allowPartial: previous == nil).values)
        guard let first = live.min(), previous?.identities.isDisjoint(with: live) != true else { return nil }
        primary = previous?.identity ?? first
        let known = previous?.identities ?? [primary]
        let candidates = known.subtracting([primary]).sorted() + live.subtracting(known).sorted()
        if candidates.count > 7 { NativeSyncDiagnostic.identityLimit.log(count: candidates.count - 7, type: .error) }
        aliases = candidates.prefix(7).sorted()
      }
      guard previous?.folder != folder || previous?.identity != primary || (previous?.aliases ?? []) != aliases,
        try authenticatedApp(at: chain, admitted: admitted), admitted(), try !deletionInProgress() else { return nil }
      return DeleteTarget(folder: folder, tag: keys.chainTag, identity: primary, aliases: aliases.isEmpty ? nil : aliases)
    }
  }

  public func deleteTarget() throws -> DeleteTarget? {
    guard try chainIsPresent(), try !deletionInProgress() else { return nil }
    return try coordinate(reading: chainURL) { url in
      guard let identity = try Self.availableChainIdentity(at: url) else { return nil }
      return DeleteTarget(folder: self.folder.path, tag: self.keys.chainTag, identity: identity)
    }
  }

  private func chainIsPresent() throws -> Bool {
    let tag = chainURL.lastPathComponent
    let names = try fileManager.contentsOfDirectory(atPath: folder.path)
    if names.contains(tag) { return true }
    if names.contains(".\(tag).icloud") { throw CocoaError(.fileReadNoSuchFile) }
    return false
  }

  private static func writeIdentity(_ identity: String, to file: URL) throws {
    try Data(identity.utf8).write(to: file, options: .withoutOverwriting)
    try flush(file, flags: O_RDWR | O_NOFOLLOW)
    try flush(file.deletingLastPathComponent(), flags: O_RDONLY | O_DIRECTORY)
  }

  private static func requireDirectory(_ directory: URL) throws {
    var info = stat()
    guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadUnknown) }
  }

  private static func availableChainIdentity(at directory: URL) throws -> String? {
    if let identity = try chainIdentity(at: directory, name: chainIdentityName) { return identity }
    let identities = try chainIdentities(at: directory, allowPartial: true)
    return identities[chainIdentityName] ?? identities.values.min()
  }

  private static func chainIdentities(at directory: URL, allowPartial: Bool = false) throws -> [String: String] {
    var identities: [String: String] = [:]
    identities[chainIdentityName] = try chainIdentity(at: directory, name: chainIdentityName)
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    var waiting = false
    for name in names where name.hasPrefix(legacyIdentityPrefix) {
      let identity = String(name.dropFirst(legacyIdentityPrefix.count))
      guard Base32.isTag(identity) else { continue }
      do {
        if try chainIdentity(at: directory, name: name) == identity { identities[name] = identity }
      } catch ChainIdentityFailure.waitingForDownload {
        waiting = true
      }
    }
    if names.contains(where: { $0.hasPrefix("." + legacyIdentityPrefix) && $0.hasSuffix(".icloud") }) {
      for name in names where name.hasPrefix("." + legacyIdentityPrefix) && name.hasSuffix(".icloud") {
        let item = directory.appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
        requestProof([item], key: item.path)
      }
      waiting = true
    }
    if waiting && (!allowPartial || identities.isEmpty) { throw ChainIdentityFailure.waitingForDownload }
    return identities
  }

  private static let proofRequests = OSAllocatedUnfairLock(initialState: [String: (next: ContinuousClock.Instant, index: Int)]())

  private static func requestProof(_ files: [URL], key: String) {
    guard !files.isEmpty else { return }
    let selected = proofRequests.withLock { requests -> URL? in
      let now = ContinuousClock.now
      if let last = requests[key], now < last.next { return nil }
      let index = (requests[key]?.index ?? 0) % files.count
      if requests.count >= 128 { requests = requests.filter { $0.value.next > now } }
      if requests.count >= 128, let oldest = requests.min(by: { $0.value.next < $1.value.next }) {
        requests.removeValue(forKey: oldest.key)
      }
      requests[key] = (now.advanced(by: .seconds(60)), index + 1)
      return files[index]
    }
    if let selected { try? FileManager.default.startDownloadingUbiquitousItem(at: selected) }
  }

  private static func chainIdentity(at directory: URL, name: String) throws -> String? {
    try requireDirectory(directory)
    let item = directory.appendingPathComponent(name)
    var info = stat()
    if lstat(item.path, &info) != 0 {
      guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
      var placeholder = stat()
      if lstat(directory.appendingPathComponent(".\(name).icloud").path, &placeholder) != 0 {
        guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
        return nil
      }
      requestProof([item], key: item.path)
      throw ChainIdentityFailure.waitingForDownload
    }
    guard info.st_flags & UInt32(SF_DATALESS) == 0, isDownloaded(item) else {
      requestProof([item], key: item.path)
      throw ChainIdentityFailure.waitingForDownload
    }
    guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadCorruptFile) }
    let descriptor = open(item.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
    defer { close(descriptor) }
    guard fstat(descriptor, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
    guard info.st_flags & UInt32(SF_DATALESS) == 0 else {
      requestProof([item], key: item.path)
      throw ChainIdentityFailure.waitingForDownload
    }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_size == 26 else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let bytes = try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).read(upToCount: 27) ?? Data()
    guard let identity = String(data: bytes, encoding: .utf8), Base32.isTag(identity) else { throw CocoaError(.fileReadCorruptFile) }
    return identity
  }

  public struct File {
    public let id: String
    public let payload: Data
  }

  public struct Listing {
    public var files: [File] = []
    public var pending: [String] = []
    public var damaged: [(id: String, age: TimeInterval)] = []
    public var present: [String] = []
  }

  public func read(scope: String, skipping known: Set<String>) -> Listing {
    let directory = scopeURL(scope)
    guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return Listing() }
    return read(scope: scope, names: names, skipping: known)
  }

  public func readFromExistingChain(scope: String, skipping known: [String]) throws -> Listing {
    try read(scope: scope, names: namesFromExistingChain(scope), skipping: Set(known.filter(Base32.isTag)))
  }

  private func namesFromExistingChain(_ scope: String) throws -> [String] {
    let directory = scopeURL(scope)
    do {
      return try fileManager.contentsOfDirectory(atPath: directory.path)
    } catch let error as NSError where
      (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoSuchFile.rawValue) ||
      (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)) {
      let scopeName = directory.lastPathComponent
      let scopes = try fileManager.contentsOfDirectory(atPath: chainURL.path)
      guard !scopes.contains(scopeName), !scopes.contains(".\(scopeName).icloud") else { throw error }
      return []
    }
  }

  public struct Entry: Sendable {
    public let id: String
    public let fingerprint: String?
    let modified: TimeInterval?
    public let isDownloaded: Bool
  }

  public enum EntryRead: Sendable {
    case payload(Data)
    case pending
    case notDownloaded
    case damaged(TimeInterval)
  }

  public func entriesFromExistingChain(_ scope: String) throws -> [Entry] {
    let names = try namesFromExistingChain(scope)
    let directory = scopeURL(scope).path
    let suffix = ".\(Self.fileExtension)"
    let cloudSuffix = "\(suffix).icloud"
    var entries: [String: Entry] = [:]
    for name in names {
      if name.hasSuffix(suffix) {
        let id = String(name.dropLast(suffix.count))
        guard Base32.isTag(id) else { continue }
        let version = Self.version(atPath: directory + "/" + name)
        entries[id] = Entry(id: id, fingerprint: version?.fingerprint, modified: version?.modified, isDownloaded: version?.isDownloaded ?? true)
      } else if name.hasPrefix("."), name.hasSuffix(cloudSuffix) {
        let id = String(name.dropFirst().dropLast(cloudSuffix.count))
        guard Base32.isTag(id), entries[id] == nil else { continue }
        entries[id] = Entry(id: id, fingerprint: nil, modified: nil, isDownloaded: false)
      }
    }
    return entries.values.sorted { $0.id < $1.id }
  }

  static func version(at url: URL) -> (fingerprint: String, modified: TimeInterval)? {
    guard let version = Self.version(atPath: url.path) else { return nil }
    return (version.fingerprint, version.modified)
  }

  private static func version(atPath path: String) -> (fingerprint: String, modified: TimeInterval, isDownloaded: Bool)? {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    let m = info.st_mtimespec, c = info.st_ctimespec
    return ("\(info.st_dev):\(info.st_ino):\(info.st_size):\(m.tv_sec):\(m.tv_nsec):\(c.tv_sec):\(c.tv_nsec)",
      Double(m.tv_sec) + Double(m.tv_nsec) / 1e9, info.st_flags & UInt32(SF_DATALESS) == 0 || isDownloaded(URL(fileURLWithPath: path)))
  }

  public func receiptAvailable(_ entry: Entry, scope: String) -> Bool {
    guard entry.isDownloaded, let version = entry.fingerprint else { return false }
    let url = fileURL(scope: scope, id: entry.id)
    guard let current = Self.version(atPath: url.path), current.isDownloaded, current.fingerprint == version else { return false }
    return Self.isDownloaded(url)
  }

  private func fileURL(scope: String, id: String) -> URL {
    scopeURL(scope).appendingPathComponent("\(id).\(Self.fileExtension)", isDirectory: false)
  }

  static func isDownloaded(_ url: URL) -> Bool {
    let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
    return values?.isUbiquitousItem != true || values?.ubiquitousItemDownloadingStatus == .current
  }

  public func readEntry(_ entry: Entry, scope: String, requestDownload: Bool) -> EntryRead {
    let url = fileURL(scope: scope, id: entry.id)
    if !entry.isDownloaded || !Self.isDownloaded(url) {
      if requestDownload { try? fileManager.startDownloadingUbiquitousItem(at: url) }
      return .notDownloaded
    }
    do {
      let data = try coordinate(reading: url) { url -> Data? in
        guard let fingerprint = entry.fingerprint, Self.version(at: url)?.fingerprint == fingerprint else { return nil }
        let data = try Data(contentsOf: url)
        return Self.version(at: url)?.fingerprint == fingerprint ? data : nil
      }
      guard let data else {
        return entry.fingerprint == nil ? .damaged(0) : .pending
      }
      return .payload(try keys.open(data, scopeTag: keys.scopeTag(scope), fileId: entry.id))
    } catch {
      return .damaged(max(0, Date().timeIntervalSince1970 - (entry.modified ?? Date().timeIntervalSince1970)))
    }
  }

  public func firstPruneWitness(scope: String, candidates: [(id: String, fingerprint: String)]) -> String? {
    let iCloud = SyncFolder.isInICloudDrive(folder.resolvingSymlinksInPath())
    return candidates.first {
      Base32.isTag($0.id) && Self.isPruneWitness(fileURL(scope: scope, id: $0.id), version: $0.fingerprint, iCloud: iCloud)
    }?.id
  }

  private static func isPruneWitness(_ candidate: URL, version: String, iCloud: Bool) -> Bool {
    var url = candidate
    url.removeAllCachedResourceValues()
    guard let current = Self.version(atPath: url.path), current.isDownloaded, current.fingerprint == version,
      let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemDownloadingStatusKey])
    else { return false }
    if values.isUbiquitousItem == true && values.ubiquitousItemDownloadingStatus != .current { return false }
    return !(iCloud || values.isUbiquitousItem == true) || values.ubiquitousItemIsUploaded == true
  }

  public func pruneCovered(
    scope: String, snapshot: String, version: String, targets: [(id: String, fingerprint: String)],
    modifiedBefore: TimeInterval, admitted: () -> Bool, shouldYield: () -> Bool = { false }
  ) throws -> [String] {
    guard Base32.isTag(snapshot), chainExists() else { throw CocoaError(.fileWriteUnknown) }
    let witness = fileURL(scope: scope, id: snapshot)
    let scopeTag = keys.scopeTag(scope)
    let iCloud = SyncFolder.isInICloudDrive(folder.resolvingSymlinksInPath())
    func covers(_ url: URL) -> Bool { Self.isPruneWitness(url, version: version, iCloud: iCloud) }
    guard covers(witness) else { return [] }
    var removed: [String] = []
    for target in targets where target.id != snapshot && Base32.isTag(target.id) {
      try Task.checkCancellation()
      guard admitted() else { throw CancellationError() }
      if shouldYield() { break }
      let url = fileURL(scope: scope, id: target.id)
      guard let version = Self.version(atPath: url.path), version.isDownloaded, version.fingerprint == target.fingerprint,
        version.modified <= modifiedBefore, Self.isDownloaded(url) else { continue }
      var coordinationError: NSError?
      var deleted = false
      NSFileCoordinator(filePresenter: nil).coordinate(
        readingItemAt: witness, options: [.withoutChanges], writingItemAt: url, options: [.forDeleting],
        error: &coordinationError
      ) { covering, candidate in
        var candidate = candidate
        candidate.removeAllCachedResourceValues()
        guard admitted(), covers(covering),
          !SyncFolderMove.preservesReplicaFile(in: chainURL, scope: scopeTag, id: target.id, keys: keys),
          Self.isDownloaded(candidate), let current = Self.version(at: candidate),
          current.fingerprint == target.fingerprint, current.modified <= modifiedBefore
        else { return }
        guard (try? operation.verify()) != nil else { return }
        if (try? fileManager.removeItem(at: candidate)) != nil { deleted = true }
      }
      if deleted { removed.append(target.id) }
    }
    return removed
  }

  private func read(scope: String, names: [String], skipping known: Set<String>) -> Listing {
    var listing = Listing()
    let directory = scopeURL(scope)
    let keysToRead: [URLResourceKey] = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .contentModificationDateKey]
    let suffix = ".\(Self.fileExtension)"
    let scopeTag = keys.scopeTag(scope)
    for name in names.sorted() {
      if name.hasPrefix("."), name.hasSuffix("\(suffix).icloud") {
        let id = String(name.dropFirst().dropLast(suffix.count + ".icloud".count))
        guard Base32.isTag(id), !listing.present.contains(id) else { continue }
        listing.present.append(id)
        if !known.contains(id) {
          listing.pending.append(id)
          try? fileManager.startDownloadingUbiquitousItem(at: directory.appendingPathComponent("\(id)\(suffix)"))
        }
        continue
      }
      guard name.hasSuffix(suffix) else { continue }
      let id = String(name.dropLast(suffix.count))
      guard Base32.isTag(id) else { continue }
      if !listing.present.contains(id) { listing.present.append(id) }
      if known.contains(id) { continue }
      let url = directory.appendingPathComponent(name)
      let values = try? url.resourceValues(forKeys: Set(keysToRead))
      if values?.isUbiquitousItem == true, let status = values?.ubiquitousItemDownloadingStatus, status != .current {
        listing.pending.append(id)
        try? fileManager.startDownloadingUbiquitousItem(at: url)
        continue
      }
      do {
        let data = try coordinate(reading: url) { try Data(contentsOf: $0) }
        listing.files.append(File(id: id, payload: try keys.open(data, scopeTag: scopeTag, fileId: id)))
      } catch {
        let modified = values?.contentModificationDate ?? Date()
        listing.damaged.append((id, max(0, Date().timeIntervalSince(modified))))
      }
    }
    return listing
  }

  private func coordinate(writing url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> Void) throws {
    var coordinationError: NSError?
    var result: Result<Void, Error> = .failure(CocoaError(.fileWriteUnknown))
    NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: options, error: &coordinationError) { url in
      result = Result { try body(url) }
    }
    if let coordinationError { throw coordinationError }
    try result.get()
  }

  private func coordinate<T>(reading url: URL, _ body: (URL) throws -> T) throws -> T {
    var coordinationError: NSError?
    var result: Result<T, Error> = .failure(CocoaError(.fileReadUnknown))
    NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordinationError) { url in
      result = Result { try body(url) }
    }
    if let coordinationError { throw coordinationError }
    return try result.get()
  }
}

public enum SyncFolder {
  public static var iCloudDrive: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
  }

  public static var iCloudDriveAvailable: Bool {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: iCloudDrive.path, isDirectory: &isDirectory) && isDirectory.boolValue
  }

  public static func isInICloudDrive(_ url: URL) -> Bool {
    let path = url.standardizedFileURL.path
    let drive = iCloudDrive.standardizedFileURL
    return path == drive.path || path.hasPrefix(drive.path + "/")
      || path.hasPrefix(drive.deletingLastPathComponent().path + "/iCloud~")
      || (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
  }

  public static func hasSyncData(_ folder: URL) -> Bool {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    return names.contains { Base32.isTag($0) }
  }
}
