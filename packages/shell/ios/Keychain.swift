#if !SOLARA_NATIVE_ONLY
import ExpoModulesCore
#endif
import Foundation
import Security

#if !SOLARA_NATIVE_ONLY
public class KeychainModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraKeychain")

    AsyncFunction("get") { (account: String) -> String? in ConnectedAccountSecrets.readSecret(account) }

    AsyncFunction("set") { (account: String, secret: String) -> Bool in ConnectedAccountSecrets.writeSecret(account, secret) }
    AsyncFunction("delete") { (account: String) -> Bool in ConnectedAccountSecrets.deleteSecret(account) }
  }
}
#endif

public enum ConnectedAccountSecrets {
  private static let service = ConnectedAccounts.keychainService(info: Bundle.main.infoDictionary)

  public static func readSecret(_ account: String) -> String? {
    if let store = IsolatedSecrets.shared { return store.get(account) }
    var query = query(account)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    #if DEBUG
    query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
    #endif
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  public static func writeSecret(_ account: String, _ secret: String) -> Bool {
    if let store = IsolatedSecrets.shared { return store.set(account, secret) }
    let data = Data(secret.utf8)
    let update: [String: Any] = [kSecValueData as String: data]
    var status = SecItemUpdate(query(account) as CFDictionary, update as CFDictionary)
    if status == errSecItemNotFound {
      var add = query(account)
      add[kSecValueData as String] = data
      add[kSecAttrLabel as String] = "\(Bundle.main.productName): \(account)"
      status = SecItemAdd(add as CFDictionary, nil)
    } else if status != errSecSuccess {
      SecItemDelete(query(account) as CFDictionary)
      var add = query(account)
      add[kSecValueData as String] = data
      status = SecItemAdd(add as CFDictionary, nil)
    }
    return status == errSecSuccess
  }

  public static func deleteSecret(_ account: String) -> Bool {
    if let store = IsolatedSecrets.shared { return store.set(account, nil) }
    let status = SecItemDelete(query(account) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
  }

  private static func query(_ account: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
  }
}

private final class IsolatedSecrets {
  static let shared = ACIsolatedDataDirectory().map {
    IsolatedSecrets(URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("Connected Accounts.json"))
  }

  private let url: URL
  private let lock = NSLock()

  private init(_ url: URL) { self.url = url }

  private func load() -> [String: String]? {
    guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode([String: String].self, from: data)
  }

  func get(_ account: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return load()?[account]
  }

  func set(_ account: String, _ secret: String?) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard var secrets = load() else { return false }
    secrets[account] = secret
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(secrets).write(to: url, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
      return true
    } catch {
      return false
    }
  }
}
