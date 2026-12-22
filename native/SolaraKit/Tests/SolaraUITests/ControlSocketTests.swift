import Foundation
import SolaraModel
import SolaraStore
import Testing
@testable import SolaraUI

@MainActor
struct ControlSocketTests {
  private let profile = Profile(id: "default", name: "A", color: "blue", icon: nil, createdAt: 1)
  private var resources: URL {
    URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../apps/cli/solara_cli").standardizedFileURL
  }

  @Test func strictWire() throws {
    let wire = try ControlWire(resources)
    let valid = #"{"version":1,"id":"a","command":"current_url","arguments":{},"key":"synthetic-fixture-only"}"#
    #expect(wire.request(Data(valid.utf8))?.id == "a")
    #expect(wire.request(Data(valid.replacingOccurrences(of: "1,", with: "1.0,").utf8))?.refusal == .unsupported)
    for invalid in [valid + ",", "\u{feff}" + valid, valid.replacingOccurrences(of: "{}", with: #"{"x":1,"\u0078":2}"#),
      valid.replacingOccurrences(of: "{}", with: #"{"x":1e999}"#), valid.replacingOccurrences(of: "{}", with: "{,}"),
      valid.replacingOccurrences(of: "a\"", with: #"\ud800""#), valid.replacingOccurrences(of: "1,", with: #"1,"version":1,"#)] {
      #expect(wire.request(Data(invalid.utf8)) == nil)
    }
  }

  @Test func incompleteDescriptor() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: resources.appending(path: "commands.json"), to: root.appending(path: "commands.json"))
    let descriptor = try String(contentsOf: resources.appending(path: "control.json"), encoding: .utf8)
    try Data(descriptor.replacingOccurrences(of: "denied", with: "unknown").utf8).write(to: root.appending(path: "control.json"))
    #expect(throws: (any Error).self) { try ControlWire(root) }
  }

  @Test func missingResourcesAndCorruptPolicy() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(throws: (any Error).self) { try ControlWire(root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    try grants.update { $0.enabled = true }
    try Data("broken".utf8).write(to: grants.file)
    #expect(throws: (any Error).self) { try grants.reconcile([profile], blocked: []) }
    #expect(!grants.read().enabled)
    try grants.reset([profile])
    try grants.update { $0.enabled = true }
    #expect(grants.read().clients.isEmpty)
  }

  @Test func independentRotationAndStop() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "c\(getpid())")
    defer { try? FileManager.default.removeItem(at: root) }
    let grants = AgentGrants(root: root)
    try grants.reconcile([profile], blocked: [])
    let server = try ControlSocket(root: root, resources: resources, state: { nil }, text: { _, done in done(nil) })
    defer { server.stop() }
    try server.refresh()
    let path = root.appending(path: "Control/v1.sock")
    #expect(!FileManager.default.fileExists(atPath: path.path))
    try grants.update {
      $0.enabled = true
      $0.clients["terminal"] = AgentClient()
      $0.clients["other"] = AgentClient()
    }
    try server.refresh()
    let owner = try String(contentsOf: root.appending(path: "Control/cli.key"), encoding: .utf8)
    let other = try server.rotate("other")
    #expect(server.client(for: owner) == "terminal")
    #expect(server.client(for: other) == "other")
    _ = try server.rotate("terminal")
    #expect(server.client(for: owner) == nil)
    #expect(server.client(for: other) == "other")
    _ = try server.rotate("other")
    #expect(server.client(for: other) == nil)
    server.stop()
    #expect(!FileManager.default.fileExists(atPath: path.path))
    try server.refresh()
    #expect(FileManager.default.fileExists(atPath: path.path))
    try grants.update { $0.enabled = false }
    try server.refresh()
    #expect(!FileManager.default.fileExists(atPath: path.path))
  }
}
