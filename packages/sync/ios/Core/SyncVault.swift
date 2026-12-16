import Darwin
import Foundation

public final class SyncVault {
  public static let fileExtension = "nns"
  private static let stagingPrefix = ".pending-"
  private static let stagingLifetime: TimeInterval = 7 * 86_400

  public let folder: URL
  let keys: SyncKeys
  let fileManager = FileManager.default

  public init(folder: URL, keys: SyncKeys) {
    self.folder = folder
    self.keys = keys
  }

  public var chainURL: URL { folder.appendingPathComponent(keys.chainTag, isDirectory: true) }
  func scopeURL(_ scope: String) -> URL { chainURL.appendingPathComponent(keys.scopeTag(scope), isDirectory: true) }

  public func chainExists() -> Bool {
    var isDirectory: ObjCBool = false
    return fileManager.fileExists(atPath: chainURL.path, isDirectory: &isDirectory) && isDirectory.boolValue
  }

  public func createChain() throws {
    try fileManager.createDirectory(at: chainURL, withIntermediateDirectories: true)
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
    defer { if ownsStaging { try? fileManager.removeItem(at: cleanup) } }
    if requireChain {
      try sealed.write(to: temporary, options: .withoutOverwriting)
      ownsStaging = true
      try syncDurably(temporary, flags: O_RDWR | O_NOFOLLOW)
    } else {
      try sealed.write(to: temporary)
    }
    try coordinate(writing: destination, options: .forReplacing) { url in
      guard admitted() else { throw CancellationError() }
      try self.fileManager.moveItem(at: temporary, to: url)
      if requireChain {
        try self.syncDurably(url.deletingLastPathComponent(), flags: O_RDONLY | O_DIRECTORY)
        try self.syncDurably(self.chainURL, flags: O_RDONLY | O_DIRECTORY)
      }
    }
    if requireChain { sweepStaging(in: directory, now: Date()) }
    return id
  }

  private func syncDurably(_ url: URL, flags: Int32) throws {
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
        if expired(url) { try self.fileManager.removeItem(at: url) }
      }
    }
  }

  public func remove(scope: String, ids: [String]) {
    let directory = scopeURL(scope)
    for id in ids {
      let url = directory.appendingPathComponent("\(id).\(Self.fileExtension)")
      try? coordinate(writing: url, options: .forDeleting) { url in try self.fileManager.removeItem(at: url) }
      try? fileManager.removeItem(at: directory.appendingPathComponent(".\(id).\(Self.fileExtension).icloud"))
    }
  }

  public func removeFromExistingChain(scope: String, ids: [String], admitted: () -> Bool) throws {
    let directory = scopeURL(scope)
    for id in ids {
      guard Base32.isTag(id), chainExists(), admitted() else { throw CocoaError(.fileWriteUnknown) }
      for name in ["\(id).\(Self.fileExtension)", ".\(id).\(Self.fileExtension).icloud"] {
        let item = directory.appendingPathComponent(name)
        do {
          try coordinate(writing: item, options: .forDeleting) { url in
            guard admitted() else { throw CancellationError() }
            try self.fileManager.removeItem(at: url)
          }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
          continue
        }
      }
    }
  }

  public func deleteChain() throws {
    guard chainExists() else { return }
    try coordinate(writing: chainURL, options: .forDeleting) { url in try self.fileManager.removeItem(at: url) }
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

  private static func version(at url: URL) -> (fingerprint: String, modified: TimeInterval)? {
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

  private static func isDownloaded(_ url: URL) -> Bool {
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
        guard admitted(), covers(covering), Self.isDownloaded(candidate), let current = Self.version(at: candidate),
          current.fingerprint == target.fingerprint, current.modified <= modifiedBefore
        else { return }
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
    url.standardizedFileURL.path.hasPrefix(iCloudDrive.standardizedFileURL.path)
  }

  public static func hasSyncData(_ folder: URL) -> Bool {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    return names.contains { Base32.isTag($0) }
  }
}
