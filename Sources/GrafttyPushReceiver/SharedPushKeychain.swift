import CryptoKit
import Foundation
import GrafttyProtocol
import Security

/// Only notification decryption material is shared with the extension. Account
/// access tokens remain in the application's private Keychain access group.
public struct SharedPushKeychain {
    private let accessGroup: String

    public init(bundle: Bundle = .main) throws {
        guard let group = bundle.object(forInfoDictionaryKey: "GrafttyPushKeychainAccessGroup") as? String,
              !group.isEmpty, !group.contains("$(") else {
            throw Failure.missingAccessGroup
        }
        accessGroup = group
    }

    public enum Failure: Error { case missingAccessGroup, missingPrivateKey, keychain(OSStatus) }

    public func privateKey() throws -> Data {
        guard let key = try read(account: "hpke-private-v1") else { throw Failure.missingPrivateKey }
        _ = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: key)
        return key
    }

    /// Only the application creates keys. An extension never silently rotates
    /// an unavailable key, including before the first device unlock.
    public func loadOrCreatePublicKey() throws -> Data {
        if let stored = try read(account: "hpke-private-v1") {
            return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: stored).publicKey.rawRepresentation
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        let status = SecItemAdd(query(account: "hpke-private-v1").merging([
            kSecValueData as String: key.rawRepresentation,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]) { _, new in new } as CFDictionary, nil)
        if status == errSecDuplicateItem {
            return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey()).publicKey.rawRepresentation
        }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
        return key.publicKey.rawRepresentation
    }

    public func removePrivateKey() throws {
        let status = SecItemDelete(query(account: "hpke-private-v1") as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
    }

    public func trustedHosts() throws -> [PushTrustedHost] {
        guard let data = try read(account: "paired-hosts-v1") else { return [] }
        return try JSONDecoder().decode([PushTrustedHost].self, from: data)
    }

    public func saveTrustedHosts(_ hosts: [PushTrustedHost]) throws {
        try write(JSONEncoder().encode(hosts), account: "paired-hosts-v1")
    }

    private func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.quotably.graftty.push-receive",
         kSecAttrAccount as String: account,
         kSecAttrAccessGroup as String: accessGroup]
    }

    private func read(account: String) throws -> Data? {
        var query = query(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure.keychain(status) }
        return data
    }

    private func write(_ data: Data, account: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let query = query(account: account)
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }
}
