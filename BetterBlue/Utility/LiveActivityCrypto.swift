//
//  LiveActivityCrypto.swift
//  BetterBlue
//
//  Shared Keychain storage and AES-256-GCM Live Activity E2EE helpers.
//  Wire-compatible with `Server/Sources/BetterBlueServerShared/LiveActivityCipher.swift`:
//  base64-encoded AES-256-GCM combined box (12-byte nonce || ciphertext || 16-byte tag)
//  wrapping ISO-8601 JSON.
//

import CryptoKit
import Foundation
import Security

// MARK: - Shared Keychain

/// Keychain wrapper scoped to BetterBlue's shared Keychain Access Group so the
/// main app, WidgetExtension (including on the locked Lock Screen), Watch app,
/// and WatchWidget can all read pairing secrets safely.
enum SharedKeychain {
    enum Key: String, Sendable {
        case liveActivityEncryptionKey = "live_activity_encryption_key"
        case selfHostedDeviceToken = "self_hosted_device_token"
    }

    enum KeychainError: Error, Equatable, Sendable {
        case unhandledStatus(OSStatus)
    }

    private nonisolated static let service = "com.betterblue.shared"

    nonisolated static func saveString(_ value: String, forKey key: Key) throws {
        try saveData(Data(value.utf8), forKey: key.rawValue)
    }

    nonisolated static func loadString(forKey key: Key) -> String? {
        guard let data = loadData(forKey: key.rawValue) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    nonisolated static func delete(forKey key: Key) {
        deleteData(forKey: key.rawValue)
    }

    nonisolated static func saveData(_ data: Data, forKey account: String) throws {
        let status = saveData(data, forKey: account, useAccessGroup: true)
        if status == errSecMissingEntitlement {
            // Fall back to the process default Keychain group in Simulator / Previews
            // when a shared keychain-access-groups entitlement isn't signed.
            let fallbackStatus = saveData(data, forKey: account, useAccessGroup: false)
            guard fallbackStatus == errSecSuccess else {
                throw KeychainError.unhandledStatus(fallbackStatus)
            }
            return
        }
        guard status == errSecSuccess else {
            throw KeychainError.unhandledStatus(status)
        }
    }

    nonisolated static func loadData(forKey account: String) -> Data? {
        let (data, status) = loadData(forKey: account, useAccessGroup: true)
        if status == errSecMissingEntitlement {
            return loadData(forKey: account, useAccessGroup: false).0
        }
        return data
    }

    nonisolated static func deleteData(forKey account: String) {
        let status = SecItemDelete(baseQuery(forKey: account, useAccessGroup: true) as CFDictionary)
        if status == errSecMissingEntitlement {
            SecItemDelete(baseQuery(forKey: account, useAccessGroup: false) as CFDictionary)
        }
    }

    private nonisolated static func baseQuery(forKey account: String, useAccessGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if useAccessGroup {
            let group = AppIdentifiers.keychainAccessGroup
            if !group.isEmpty {
                query[kSecAttrAccessGroup as String] = group
            }
        }
        return query
    }

    private nonisolated static func saveData(_ data: Data, forKey account: String, useAccessGroup: Bool) -> OSStatus {
        let query = baseQuery(forKey: account, useAccessGroup: useAccessGroup)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(addQuery as CFDictionary, nil)
        }
        return updateStatus
    }

    private nonisolated static func loadData(forKey account: String, useAccessGroup: Bool) -> (Data?, OSStatus) {
        var query = baseQuery(forKey: account, useAccessGroup: useAccessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return (nil, status)
        }
        return (data, status)
    }
}

// MARK: - Live Activity AES-256-GCM E2EE

/// End-to-end AES-256-GCM encryption/decryption for Live Activity `ContentState`
/// payloads pushed from a self-hosted `BetterBlueServer` through `BetterBluePushRelay`.
public enum LiveActivityCrypto {
    public enum CryptoError: Error, Equatable, Sendable {
        case invalidKey
        case invalidCiphertext
    }

    /// Generates a new random 256-bit key encoded as base64.
    public nonisolated static func generateKeyBase64() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0).base64EncodedString() }
    }

    /// Parses a base64-encoded 256-bit (32-byte) symmetric key.
    public nonisolated static func parseKey(base64: String) throws -> SymmetricKey {
        guard let data = Data(base64Encoded: base64), data.count == 32 else {
            throw CryptoError.invalidKey
        }
        return SymmetricKey(data: data)
    }

    /// Persists the base64-encoded 256-bit Live Activity encryption key into the
    /// shared Keychain Access Group so `WidgetExtension` can decrypt Lock Screen updates.
    public nonisolated static func saveKeyBase64(_ base64: String) throws {
        _ = try parseKey(base64: base64)
        try SharedKeychain.saveString(base64, forKey: .liveActivityEncryptionKey)
    }

    /// Loads the shared Live Activity encryption key from the shared Keychain.
    public nonisolated static func loadKey() -> SymmetricKey? {
        guard let base64 = SharedKeychain.loadString(forKey: .liveActivityEncryptionKey) else {
            return nil
        }
        return try? parseKey(base64: base64)
    }

    /// Removes the stored Live Activity encryption key from the shared Keychain.
    public nonisolated static func clearKey() {
        SharedKeychain.delete(forKey: .liveActivityEncryptionKey)
    }

    /// Encrypts `plaintext` with AES-256-GCM and returns a base64 combined box
    /// (`12-byte nonce || ciphertext || 16-byte tag`).
    public nonisolated static func encrypt(_ plaintext: Data, key: SymmetricKey) throws -> String {
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw CryptoError.invalidCiphertext
        }
        return combined.base64EncodedString()
    }

    /// Decrypts a base64 AES-256-GCM combined box back into plaintext bytes.
    public nonisolated static func decrypt(_ base64Box: String, key: SymmetricKey) throws -> Data {
        guard let data = Data(base64Encoded: base64Box) else {
            throw CryptoError.invalidCiphertext
        }
        do {
            let box = try AES.GCM.SealedBox(combined: data)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw CryptoError.invalidCiphertext
        }
    }

    /// Encrypts a JSON-encodable value using ISO-8601 dates (matching `BetterBlueServerShared.LiveActivityCipher`).
    public nonisolated static func encryptJSON<T: Encodable>(_ value: T, key: SymmetricKey) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        return try encrypt(data, key: key)
    }

    /// Decrypts a JSON-decodable value encrypted with `LiveActivityCipher.encryptJSON`.
    public nonisolated static func decryptJSON<T: Decodable>(
        _ type: T.Type,
        from base64Box: String,
        key: SymmetricKey
    ) throws -> T {
        let data = try decrypt(base64Box, key: key)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}
