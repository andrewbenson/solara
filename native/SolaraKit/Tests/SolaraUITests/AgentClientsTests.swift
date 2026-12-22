import Foundation
import Testing
@testable import SolaraUI

struct AgentClientsTests {
  @Test(arguments: AgentApp.allCases)
  func edit(app: AgentApp) throws {
    let home = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let file = home.appending(path: app.relativePath)
    let editor = AgentEditor(file: file, app: app, helper: "/Example App/solara-mcp", root: home.path)
    let id = UUID()
    let fresh = try editor.preview(id)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    try fresh.apply()
    #expect(try String(contentsOf: file, encoding: .utf8).contains(id.uuidString))
    #expect(throws: Error.self) { try editor.preview(UUID()) }
    try editor.remove(id)
    let other = app == .codex ? "[mcp_servers.other]\ncommand = \"x\"\n" : "{\"\(app.section)\":{\"other\":{\"command\":\"x\"}},\"keep\":true}"
    try Data(other.utf8).write(to: file)
    let edit = try editor.preview(id)
    try edit.apply()
    #expect(try Data(contentsOf: #require(edit.backup)) == Data(other.utf8))
    #expect(throws: Error.self) { try editor.remove(UUID()) }
    try editor.remove(id)
    #expect(try String(contentsOf: file, encoding: .utf8).contains("other"))
    let old = app == .codex ? "[mcp_servers.solara]\ncommand = \"solara\"\nargs = [\"mcp\"]\n" : "{\"\(app.section)\":{\"solara\":{\"command\":\"solara\",\"args\":[\"mcp\"]}}}"
    try Data(old.utf8).write(to: file)
    let replacement = try editor.preview(id)
    #expect(replacement.replacing)
    try replacement.apply()
    #expect(try String(contentsOf: file, encoding: .utf8).contains(id.uuidString))
    try Data("broken".utf8).write(to: file)
    #expect(throws: Error.self) { try replacement.apply() }
    #expect(throws: Error.self) { try editor.preview(id) }
    #expect(try Data(contentsOf: file) == Data("broken".utf8))
  }
}

extension AgentClientsTests {
  @Test func aSaveByTheAppAtTheLastMomentIsKept() throws {
    let folder = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath().appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "config.json")
    try Data("{}".utf8).write(to: file)
    var edit = try AgentEditor(file: file, app: .code, helper: "/helper", root: "/root").preview(UUID())
    let newer = Data("{\"newer\":true}".utf8)
    edit.beforeSwap = { try? newer.write(to: file) }
    #expect(throws: Error.self) { try edit.apply() }
    #expect(try Data(contentsOf: file) == newer)
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    #expect(names == ["config.json"])
  }

  @Test func aSaveStillBeingWrittenEndsUpInTheBackup() throws {
    let folder = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath().appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "config.json")
    try Data("{}".utf8).write(to: file)
    let edit = try AgentEditor(file: file, app: .code, helper: "/helper", root: "/root").preview(UUID())
    let writer = try FileHandle(forWritingTo: file)
    try edit.apply()
    let newer = Data("{\"newer\":true}".utf8)
    try writer.write(contentsOf: newer)
    try writer.close()
    #expect(try Data(contentsOf: file) == edit.updated)
    #expect(try Data(contentsOf: #require(edit.backup)) == newer)
  }

  @Test func codexNotesInsideTheOldEntryAreNotDropped() throws {
    let text = "[mcp_servers.solara]\ncommand = \"solara\"\nargs = [\n  # keep me\n  \"mcp\",\n]\n"
    #expect(throws: Error.self) { try AgentTOML(Data(text.utf8)) }
    #expect(try AgentTOML(Data("x = [\n  # fine\n  1,\n]\n".utf8)).entry == nil)
  }

  @Test func refusesOversizeResult() throws {
    let file = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data(("{}" + String(repeating: " ", count: 4194302)).utf8).write(to: file)
    let editor = AgentEditor(file: file, app: .cursor, helper: "/helper", root: "/root")
    #expect((try? editor.preview(UUID())) == nil)
  }

  @Test func codexPreservesRichValues() throws {
    let file = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let editor = AgentEditor(file: file, app: .codex, helper: "/helper", root: "/root")
    let original = """
    values = [
      'literal #', # note
      { enabled = true, numbers = [0.25, -2e3] },
    ]
    updated = 2026-12-22T10:30:00Z
    [projects.'some.path']
    name = '[mcp_servers.solara]'

    """
    let id = UUID()
    try Data(original.utf8).write(to: file)
    let edit = try editor.preview(id)
    #expect(edit.updated == Data((original + editor.snippet(id)).utf8))
    try edit.apply()
    try editor.remove(id)
    #expect(try Data(contentsOf: file) == Data(original.utf8))
    for invalid in ["x = [1,", "x = {a = 1", "x = 'a", "x = 1.", "x = 2026-02-31", "x = {a=1,a=2}",
      "mcp_servers = {}", "[mcp_servers.'solara'.env]", "[mcp_servers]\nsolara = {}", "x = [1 2]"] {
      try Data(invalid.utf8).write(to: file)
      #expect(throws: Error.self) { try editor.preview(id) }
    }
  }

  @Test func preservesTomlNotes() throws {
    let text = "[mcp_servers.solara]\ncommand = \"solara\" # user's note\nargs = [\"mcp\"]\n"
    let result = try AgentTOML(Data(text.utf8)).updating("")
    #expect(String(decoding: result, as: UTF8.self).contains("# user's note"))
  }
}
