import CameraCore
import CryptoKit
import Foundation
import Security

/// Each installation owns one random, non-synchronizing key. No passphrase,
/// plaintext SSID or reusable Wi-Fi credential goes into preferences or logs.
@MainActor
enum CameraBinding {
  private static let recordKey = "camera.lab.binding.v1"
  private static var keyQuery: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Lumivo") + ".camera",
      kSecAttrAccount as String: "lab-continuity-v1",
      kSecAttrSynchronizable as String: false,
    ]
  }

  static func load() throws -> LabBinding? {
    let prefs = UserDefaults.standard
    guard prefs.object(forKey: recordKey) == nil || prefs.data(forKey: recordKey) != nil else {
      throw Fault.changed
    }
    return try LabBinding.restore(
      deviceID: prefs.string(forKey: "camera.identity"), record: prefs.data(forKey: recordKey))
  }

  private static func localKey(create: Bool) -> SymmetricKey? {
    var query = keyQuery
    query[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecSuccess, let bytes = result as? Data, bytes.count == 32 {
      return SymmetricKey(data: bytes)
    }
    guard create, status == errSecItemNotFound else { return nil }
    let key = SymmetricKey(size: .bits256)
    var item = keyQuery
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
    guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { return nil }
    return key
  }

  private static func input(
    _ binding: LabBinding, client: UUID, ssid: String, password: String
  ) -> Data {
    var data = Data("Lumivo.Lab.network.v1".utf8)
    for part in [Data(binding.deviceID.utf8), binding.fingerprint, Data(client.uuidString.utf8),
                 Data(ssid.utf8), Data(password.utf8)] {
      withUnsafeBytes(of: UInt64(part.count).bigEndian) { data.append(contentsOf: $0) }
      data.append(part)
    }
    return data
  }

  static func matches(
    _ binding: LabBinding, client: UUID, ssid: String, password: String
  ) -> Bool {
    guard let tag = binding.networkTag, tag.count == 32, let key = localKey(create: false) else { return false }
    return HMAC<SHA256>.isValidAuthenticationCode(
      tag, authenticating: input(binding, client: client, ssid: ssid, password: password), using: key)
  }

  static func prepared(
    _ binding: LabBinding, client: UUID, ssid: String, password: String
  ) -> LabBinding {
    guard let key = localKey(create: true) else { return binding }
    let tag = HMAC<SHA256>.authenticationCode(
      for: input(binding, client: client, ssid: ssid, password: password), using: key)
    return binding.withNetworkTag(Data(tag))
  }

  /// Compare again after the asynchronous join and login, before committing.
  static func commit(_ binding: LabBinding, replacing previous: LabBinding?) throws {
    guard try load() == previous else { throw Fault.changed }
    let encoded = try JSONEncoder().encode(binding)
    UserDefaults.standard.set(encoded, forKey: recordKey)
    UserDefaults.standard.set(binding.deviceID, forKey: "camera.identity")
  }

  static func forget() {
    UserDefaults.standard.removeObject(forKey: recordKey)
    SecItemDelete(keyQuery as CFDictionary)
  }
}
