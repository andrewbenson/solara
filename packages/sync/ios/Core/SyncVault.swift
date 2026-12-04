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
    let directory = scopeURL(scope)
    let names: [String]
    do {
      names = try fileManager.contentsOfDirectory(atPath: directory.path)
    } catch let error as NSError where
      (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoSuchFile.rawValue) ||
      (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)) {
      let scopeName = directory.lastPathComponent
      let scopes = try fileManager.contentsOfDirectory(atPath: chainURL.path)
      guard !scopes.contains(scopeName), !scopes.contains(".\(scopeName).icloud") else { throw error }
      return Listing()
    }
    return read(scope: scope, names: names, skipping: Set(known.filter(Base32.isTag)))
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
