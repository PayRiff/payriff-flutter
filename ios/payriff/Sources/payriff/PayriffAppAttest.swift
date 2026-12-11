import DeviceCheck
import Flutter
import Foundation
import Security

/// The platform calls of device attestation on iOS (CONTRACT §21.5, §21.7): App Attest and the
/// Keychain item of the keyId. Dart decides the rest: which orders attest, the binding hashes,
/// the key registration request, the headers, the 10 s limit and the Keychain account
/// (`<API host>/<publishable key hash>`, one key per API host and publishable key), which the
/// calls below use exactly as given.
///
/// - `appAttestIsSupported` -> Bool: `DCAppAttestService.shared.isSupported`; false before iOS 14
///   and on the simulator.
/// - `appAttestGenerateKey` -> {keyId}
/// - `appAttestAttestKey` {keyId, clientDataHash: bytes} -> {attestation: bytes}
/// - `appAttestGenerateAssertion` {keyId, clientDataHash: bytes} -> {assertion: bytes}
/// - `appAttestReadKeyId` {account} -> {keyId: String or nil}
/// - `appAttestStoreKeyId` {account, keyId} -> {stored: Bool}
/// - `appAttestDeleteKeyId` {account, keyId} -> {deleted: Bool}, only while the stored keyId is
///   still `keyId`, so a newer key is never removed. Without `keyId` it deletes the item whatever
///   it holds, without reading it: Dart sends that for the 1.1 item, whose account is the bare
///   API host and whose key is never reused.
///
/// A failed App Attest call replies `{dcError: <DCError code raw value>}`, or `{error: "unknown"}`
/// for anything that is not a `DCError`. Nothing is logged: the keyId identifies the device, and
/// the attestation object and the assertion are only passed on.
enum PayriffAppAttest {
  /// The Keychain item of the keyId (`attestation.json` → `registration.keychain`): a generic
  /// password with this service and the account Dart sends (`<API host>/<publishable key hash>`;
  /// 1.1 used the bare API host), readable after the first unlock on this device only, never
  /// synchronized.
  static let keychainService = "com.payriff.sdk.app-attest"

  /// The Keychain is used on this queue, one call at a time.
  private static let keychainQueue = DispatchQueue(
    label: "com.payriff.flutter.app-attest", qos: .userInitiated)

  /// Handles `method` when it is one of the calls above; false otherwise.
  static func handle(_ method: String, _ args: [String: Any]?, result: @escaping FlutterResult)
    -> Bool
  {
    switch method {
    case "appAttestIsSupported":
      result(isSupported())
    case "appAttestGenerateKey":
      generateKey(result)
    case "appAttestAttestKey":
      attestKey(args, result)
    case "appAttestGenerateAssertion":
      generateAssertion(args, result)
    case "appAttestReadKeyId":
      withAccount(args, result) { account in
        ["keyId": readKeyId(account: account) ?? NSNull()]
      }
    case "appAttestStoreKeyId":
      guard let keyId = args?["keyId"] as? String, !keyId.isEmpty else {
        result(["stored": false])
        return true
      }
      withAccount(args, result) { account in
        ["stored": storeKeyId(keyId, account: account)]
      }
    case "appAttestDeleteKeyId":
      let keyId: String?
      switch args?["keyId"] {
      case nil, is NSNull:
        // No keyId: the 1.1 item, deleted whatever it holds and never read.
        keyId = nil
      case let value as String where !value.isEmpty:
        keyId = value
      default:
        result(["deleted": false])
        return true
      }
      withAccount(args, result) { account in
        ["deleted": deleteKeyId(keyId, account: account)]
      }
    default:
      return false
    }
    return true
  }

  // MARK: - App Attest

  static func isSupported() -> Bool {
    if #available(iOS 14.0, *) {
      return DCAppAttestService.shared.isSupported
    }
    return false
  }

  private static func generateKey(_ result: @escaping FlutterResult) {
    guard #available(iOS 14.0, *) else {
      result(failure(nil))
      return
    }
    DCAppAttestService.shared.generateKey { keyId, error in
      let reply: [String: Any]
      if let keyId, !keyId.isEmpty {
        reply = ["keyId": keyId]
      } else {
        reply = failure(error)
      }
      DispatchQueue.main.async { result(reply) }
    }
  }

  private static func attestKey(_ args: [String: Any]?, _ result: @escaping FlutterResult) {
    guard #available(iOS 14.0, *), let (keyId, hash) = keyAndHash(args) else {
      result(failure(nil))
      return
    }
    DCAppAttestService.shared.attestKey(keyId, clientDataHash: hash) { attestation, error in
      let reply: [String: Any]
      if let attestation, !attestation.isEmpty {
        reply = ["attestation": FlutterStandardTypedData(bytes: attestation)]
      } else {
        reply = failure(error)
      }
      DispatchQueue.main.async { result(reply) }
    }
  }

  private static func generateAssertion(_ args: [String: Any]?, _ result: @escaping FlutterResult)
  {
    guard #available(iOS 14.0, *), let (keyId, hash) = keyAndHash(args) else {
      result(failure(nil))
      return
    }
    DCAppAttestService.shared.generateAssertion(keyId, clientDataHash: hash) { assertion, error in
      let reply: [String: Any]
      if let assertion, !assertion.isEmpty {
        reply = ["assertion": FlutterStandardTypedData(bytes: assertion)]
      } else {
        reply = failure(error)
      }
      DispatchQueue.main.async { result(reply) }
    }
  }

  /// The keyId and the SHA-256 client data hash Dart sent.
  private static func keyAndHash(_ args: [String: Any]?) -> (String, Data)? {
    guard let keyId = args?["keyId"] as? String, !keyId.isEmpty,
      let hash = (args?["clientDataHash"] as? FlutterStandardTypedData)?.data, hash.count == 32
    else {
      return nil
    }
    return (keyId, hash)
  }

  /// `{dcError: <raw value>}` for a `DCError`, `{error: "unknown"}` for anything else.
  static func failure(_ error: Error?) -> [String: Any] {
    if let error = error as NSError?, error.domain == DCErrorDomain {
      return ["dcError": error.code]
    }
    return ["error": "unknown"]
  }

  // MARK: - Keychain

  /// Runs `body` for the `account` argument on the Keychain queue and replies on the main thread.
  private static func withAccount(
    _ args: [String: Any]?, _ result: @escaping FlutterResult,
    _ body: @escaping (String) -> [String: Any]
  ) {
    guard let account = args?["account"] as? String, !account.isEmpty else {
      result(["error": "unknown"])
      return
    }
    keychainQueue.async {
      let reply = body(account)
      DispatchQueue.main.async { result(reply) }
    }
  }

  /// The item's identity: generic password, service, account, not synchronizable.
  static func keychainQuery(account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
      kSecAttrAccount as String: account,
      kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
      kSecUseDataProtectionKeychain as String: true,
    ]
  }

  /// The stored keyId; nil when there is none or it cannot be read.
  static func readKeyId(account: String) -> String? {
    var query = keychainQuery(account: account)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
      let data = item as? Data, let keyId = String(data: data, encoding: .utf8), !keyId.isEmpty
    else {
      return nil
    }
    return keyId
  }

  /// Replaces the stored keyId; false when the Keychain refused it.
  static func storeKeyId(_ keyId: String, account: String) -> Bool {
    let query = keychainQuery(account: account)
    SecItemDelete(query as CFDictionary)
    var item = query
    item[kSecValueData as String] = Data(keyId.utf8)
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
  }

  /// Deletes the stored keyId while it is still `keyId`. With no `keyId`, deletes the item
  /// whatever it holds, without reading it.
  static func deleteKeyId(_ keyId: String?, account: String) -> Bool {
    if let keyId, readKeyId(account: account) != keyId { return false }
    let status = SecItemDelete(keychainQuery(account: account) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
  }
}
