import CryptoKit
import Foundation
import SolaraStore
import Testing

@Suite struct ScriptApprovalTests {
  private let root: URL

  init() throws {
    let temporary = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
    let path = try #require(realpath(temporary, nil))
    defer { free(path) }
    root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
  }

  private let stage = ".extension-0123456789ab"
  private var scripts: URL { root.appendingPathComponent("Scripts") }
  private var service: ScriptApproval { ScriptApproval(root: root) }
  private var engine: URL { scripts.appendingPathComponent("extension") }
  private var published: URL { scripts.appendingPathComponent("published") }

  private func cleanup() {
    for folder in (try? FileManager.default.contentsOfDirectory(at: scripts, includingPropertiesForKeys: nil)) ?? [] {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.appendingPathComponent("js").path)
    }
    try? FileManager.default.removeItem(at: root)
  }

  private func make(_ folder: URL, generation: Int = 1, names: [String] = ["a"], code: String = "ok", world: String = "MAIN") throws -> String {
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("js"), withIntermediateDirectories: true)
    let entries = names.map { name in
      #"{"matches":["https://example.com/*"],"exclude_matches":[],"include_globs":[],"exclude_globs":[],"js":["js/\#(name).js"],"run_at":"document_end","all_frames":true,"world":"\#(world)"}"#
    }.joined(separator: ",")
    let manifest = #"{"manifest_version":3,"name":"Solara Scripts","version":"1.0.\#(generation)","description":"fixture","content_scripts":[\#(entries)]}"#
    var files = ["generation": "\(generation)\n", "manifest.json": manifest]
    for name in names { files["js/\(name).js"] = code }
    var hash = SHA256()
    for (name, text) in files.sorted(by: { $0.key < $1.key }) {
      let bytes = Data(text.utf8)
      try bytes.write(to: folder.appendingPathComponent(name))
      hash.update(data: Data((name + "\0").utf8))
      hash.update(data: Data(SHA256.hash(data: bytes)))
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private func legacyFiles() throws {
    _ = try make(engine)
    try Data("1\n".utf8).write(to: scripts.appendingPathComponent("generation"))
    try Data(#"{"generation":1,"profiles":{"Personal":{"ok":true}}}"#.utf8).write(to: scripts.appendingPathComponent("status.json"))
  }

  private func approvedFiles() throws {
    try service.prepare()
    let folder = scripts.appendingPathComponent(stage)
    let digest = try make(folder)
    try service.save(service.check(stage: stage, generation: 1, digest: digest, removing: false, installing: "a"))
    try FileManager.default.moveItem(at: folder, to: published)
    try service.prepare()
  }

  @Test(arguments: ["ok", "disabled"])
  func matchingStatusCannotApproveChangedLegacyBytes(_ outcome: String) throws {
    defer { cleanup() }
    try legacyFiles()
    try Data(#"{"generation":1,"profiles":{"Personal":{"\#(outcome)":true}}}"#.utf8).write(to: scripts.appendingPathComponent("status.json"))
    try Data("changed".utf8).write(to: engine.appendingPathComponent("js/a.js"))
    try service.prepare()
    #expect(service.needsInstall())
    #expect(service.approvedIDs.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: engine.path))
    #expect(try Data(contentsOf: published.appendingPathComponent("js/a.js")) == Data("changed".utf8))
  }

  @Test func approvalSurvivesAccessOffAndCannotBeReplacedAtStartup() throws {
    defer { cleanup() }
    try approvedFiles()
    try service.prepare()
    try service.prepare()
    #expect(try service.reconcile()["state"] as? String == "ready")
    let before = try Data(contentsOf: engine.appendingPathComponent("js/a.js"))
    try Data("changed".utf8).write(to: published.appendingPathComponent("js/a.js"))
    #expect(try Data(contentsOf: engine.appendingPathComponent("js/a.js")) == before)
    try service.prepare()
    #expect(service.needsInstall())
    #expect(!FileManager.default.fileExists(atPath: engine.path))
    #expect(try service.reconcile()["state"] as? String == "invalid")
  }

  @Test func anEngineFolderReplacementIsNeverUsedAsThePublication() throws {
    defer { cleanup() }
    try approvedFiles()
    try service.prepare()
    try FileManager.default.moveItem(at: engine, to: scripts.appendingPathComponent("old"))
    _ = try make(engine, code: "changed")
    #expect(try service.reconcile()["state"] as? String == "ready")
    #expect(try Data(contentsOf: engine.appendingPathComponent("js/a.js")) == Data("ok".utf8))
    #expect(try Data(contentsOf: published.appendingPathComponent("js/a.js")) == Data("ok".utf8))
  }

  @Test func legacyFilesStayDormantAcrossLaunches() throws {
    defer { cleanup() }
    try legacyFiles()
    try service.prepare()
    try service.prepare()
    #expect(service.needsInstall())
    #expect(try Data(contentsOf: published.appendingPathComponent("js/a.js")) == Data("ok".utf8))
    #expect(!FileManager.default.fileExists(atPath: engine.path))
  }

  @Test func aCheckThatCannotFinishLeavesScriptsOff() throws {
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
      cleanup()
    }
    try legacyFiles()
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
    #expect(throws: (any Error).self) { try service.prepare() }
    service.stop()
    #expect(!FileManager.default.fileExists(atPath: engine.path))
    #expect(!FileManager.default.fileExists(atPath: published.path))
  }

  @Test func legacyWithoutStatusRequiresInstall() throws {
    defer { cleanup() }
    _ = try make(engine)
    try service.prepare()
    #expect(service.needsInstall())
    #expect(!FileManager.default.fileExists(atPath: engine.path))
  }

  @Test func mismatchedDigestGenerationAndSwappedBytesAreRefused() throws {
    defer { cleanup() }
    try service.prepare()
    let folder = scripts.appendingPathComponent(stage)
    let digest = try make(folder)
    #expect(digest == "994f656a2e75d09dbb9eeefbd3b3751e4ae9cec50b40afdca158eee8bd626d44")
    #expect(throws: (any Error).self) { try service.check(stage: stage, generation: 2, digest: digest, removing: false, installing: "a") }
    #expect(throws: (any Error).self) { try service.check(stage: stage, generation: 1, digest: String(repeating: "0", count: 64), removing: false, installing: "a") }
    try service.save(service.check(stage: stage, generation: 1, digest: digest, removing: false, installing: "a"))
    try FileManager.default.moveItem(at: folder, to: published)
    try Data("swapped".utf8).write(to: published.appendingPathComponent("js/a.js"), options: .atomic)
    #expect(try service.reconcile()["error"] as? String == ScriptApproval.refusal)
    #expect(!FileManager.default.fileExists(atPath: engine.path))
  }

  @Test func linksUnexpectedFilesAndUnsafeApprovalAreRefused() throws {
    defer { cleanup() }
    try approvedFiles()
    try service.prepare()
    let js = published.appendingPathComponent("js/a.js")
    let extra = published.appendingPathComponent("extra")
    try Data().write(to: extra)
    #expect(service.needsInstall())
    try FileManager.default.removeItem(at: extra)
    let outside = root.appendingPathComponent("outside")
    try FileManager.default.moveItem(at: js, to: outside)
    try FileManager.default.createSymbolicLink(at: js, withDestinationURL: outside)
    #expect(service.needsInstall())
    try FileManager.default.removeItem(at: js)
    try FileManager.default.linkItem(at: outside, to: js)
    #expect(service.needsInstall())
    try FileManager.default.removeItem(at: outside)
    #expect(!service.needsInstall())
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: root.appendingPathComponent("ScriptApproval.json").path)
    #expect(service.needsInstall())
  }

  @Test func uninstallCanOnlyDropPreviouslyApprovedEntries() throws {
    defer { cleanup() }
    try service.prepare()
    let folder = scripts.appendingPathComponent(stage)
    let first = try make(folder)
    try service.save(service.check(stage: stage, generation: 1, digest: first, removing: false, installing: "a"))
    try FileManager.default.removeItem(at: folder)
    for (code, world) in [("changed", "MAIN"), ("ok", "ISOLATED")] {
      let changed = try make(folder, generation: 2, names: ["a", "b"], code: code, world: world)
      #expect(throws: (any Error).self) { try service.check(stage: stage, generation: 2, digest: changed, removing: false, installing: "b") }
      try FileManager.default.removeItem(at: folder)
    }
    let original = try make(folder, generation: 2, names: ["a", "b"])
    try service.save(service.check(stage: stage, generation: 2, digest: original, removing: false, installing: "b"))
    try FileManager.default.moveItem(at: folder, to: published)
    for (names, code, world) in [(["a"], "changed", "MAIN"), (["a"], "ok", "ISOLATED"), (["c"], "ok", "MAIN"), (["b", "a"], "ok", "MAIN")] {
      let digest = try make(folder, generation: 3, names: names, code: code, world: world)
      #expect(throws: (any Error).self) { try service.check(stage: stage, generation: 3, digest: digest, removing: true) }
      try FileManager.default.removeItem(at: folder)
      #expect(!service.needsInstall())
    }
    let digest = try make(folder, generation: 3)
    let removal = try service.check(stage: stage, generation: 3, digest: digest, removing: true)
    try service.save(removal)
    #expect(throws: (any Error).self) { try service.save(removal) }
    try FileManager.default.removeItem(at: published)
    try FileManager.default.moveItem(at: folder, to: published)
    #expect(try service.reconcile()["state"] as? String == "ready")
  }
}
