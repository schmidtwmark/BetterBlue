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

    nonisolated static func saveString(_ value: String, forAccount account: String) throws {
        try saveData(Data(value.utf8), forKey: account)
    }

    nonisolated static func loadString(forAccount account: String) -> String? {
        guard let data = loadData(forKey: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    nonisolated static func delete(forAccount account: String) {
        deleteData(forKey: account)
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
        loadDataWithStatus(forKey: account).0
    }

    nonisolated static func loadDataWithStatus(forKey account: String) -> (Data?, OSStatus) {
        let (data, status) = loadData(forKey: account, useAccessGroup: true)
        if status == errSecSuccess, let data {
            return (data, status)
        }
        if status == errSecMissingEntitlement || status == errSecItemNotFound {
            let (fallbackData, fallbackStatus) = loadData(forKey: account, useAccessGroup: false)
            if fallbackStatus == errSecSuccess, let fallbackData {
                // If an earlier build saved this secret into the app's private default
                // Keychain group, mirror it into the shared access group so WidgetExtension
                // and Live Activities can read it on the Lock Screen.
                if status == errSecItemNotFound {
                    _ = saveData(fallbackData, forKey: account, useAccessGroup: true)
                }
                return (fallbackData, fallbackStatus)
            }
            return (nil, status == errSecMissingEntitlement ? fallbackStatus : status)
        }
        return (nil, status)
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

    /// Deterministic, Keychain-safe account suffix derived from a normalized server URL.
    public nonisolated static func serverKeySuffix(for serverURL: String) -> String {
        var normalized = serverURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Persists the base64-encoded 256-bit Live Activity encryption key for a specific
    /// self-hosted server into the shared Keychain Access Group and mirrors it into
    /// a hardware-encrypted, backup-excluded App Group file for `WidgetExtension`.
    public nonisolated static func saveKeyBase64(_ base64: String, forServerURL serverURL: String) throws {
        _ = try parseKey(base64: base64)
        let suffix = serverKeySuffix(for: serverURL)
        let account = "\(SharedKeychain.Key.liveActivityEncryptionKey.rawValue).\(suffix)"
        try SharedKeychain.saveString(base64, forAccount: account)
        saveKeyToAppGroupMirror(base64: base64, slot: suffix)
    }

    /// Loads the Live Activity encryption key for a specific self-hosted server.
    public nonisolated static func loadKey(forServerURL serverURL: String) -> SymmetricKey? {
        let suffix = serverKeySuffix(for: serverURL)
        let account = "\(SharedKeychain.Key.liveActivityEncryptionKey.rawValue).\(suffix)"
        if let base64 = SharedKeychain.loadString(forAccount: account),
           let key = try? parseKey(base64: base64) {
            return key
        }
        if let mirrorBase64 = loadAppGroupMirror()[suffix],
           let key = try? parseKey(base64: mirrorBase64) {
            return key
        }
        return nil
    }

    /// Removes the stored Live Activity encryption key for a specific self-hosted server.
    public nonisolated static func clearKey(forServerURL serverURL: String) {
        let suffix = serverKeySuffix(for: serverURL)
        let account = "\(SharedKeychain.Key.liveActivityEncryptionKey.rawValue).\(suffix)"
        SharedKeychain.delete(forAccount: account)
        removeKeyFromAppGroupMirror(slot: suffix)
    }

    /// Short non-secret SHA-256 fingerprint (8 hex chars) for correlating keys in logs.
    public nonisolated static func keyFingerprint(_ key: SymmetricKey) -> String {
        let raw = key.withUnsafeBytes { Data($0) }
        let digest = SHA256.hash(data: raw)
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// Ensures any existing Keychain Live Activity key for `serverURL` (or legacy slot)
    /// is mirrored into the App Group's hardware-encrypted key file so `WidgetExtension`
    /// can always decrypt Lock Screen pushes even if `SecItemCopyMatching` is restricted.
    public nonisolated static func mirrorKeychainKeyToAppGroup(forServerURL serverURL: String) {
        let suffix = serverKeySuffix(for: serverURL)
        let account = "\(SharedKeychain.Key.liveActivityEncryptionKey.rawValue).\(suffix)"
        if let base64 = SharedKeychain.loadString(forAccount: account),
           (try? parseKey(base64: base64)) != nil {
            saveKeyToAppGroupMirror(base64: base64, slot: suffix)
        }
    }

    public nonisolated static func mirrorLegacyKeychainKeyToAppGroup() {
        if let base64 = SharedKeychain.loadString(forKey: .liveActivityEncryptionKey),
           (try? parseKey(base64: base64)) != nil {
            saveKeyToAppGroupMirror(base64: base64, slot: "legacy")
        }
    }

    // MARK: App Group Hardware-Encrypted Key Mirror (for WidgetExtension Lock Screen)

    private nonisolated static var appGroupKeyMirrorURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppIdentifiers.appGroup)?
            .appendingPathComponent("live_activity_keys.json")
    }

    private nonisolated static func loadAppGroupMirror() -> [String: String] {
        guard let url = appGroupKeyMirrorURL,
              let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    private nonisolated static func persistAppGroupMirror(_ dict: [String: String]) {
        guard let url = appGroupKeyMirrorURL else { return }
        if dict.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(resourceValues)
    }

    private nonisolated static func saveKeyToAppGroupMirror(base64: String, slot: String) {
        var dict = loadAppGroupMirror()
        guard dict[slot] != base64 else { return }
        dict[slot] = base64
        persistAppGroupMirror(dict)
    }

    private nonisolated static func removeKeyFromAppGroupMirror(slot: String) {
        var dict = loadAppGroupMirror()
        guard dict.removeValue(forKey: slot) != nil else { return }
        persistAppGroupMirror(dict)
    }

    /// Loads all stored Live Activity encryption keys across all paired servers
    /// (plus the legacy single-server slot and App Group key mirror if present).
    public nonisolated static func loadAllKeys(serverURLs: [String]) -> [SymmetricKey] {
        loadAllKeysWithDiagnostics(serverURLs: serverURLs).keys
    }

    /// Loads all stored Live Activity encryption keys along with a compact non-secret
    /// diagnostic summary (Keychain `OSStatus` + App Group mirror + 8-char fingerprint).
    public nonisolated static func loadAllKeysWithDiagnostics(
        serverURLs: [String]
    ) -> (keys: [SymmetricKey], summary: String) {
        var keys: [SymmetricKey] = []
        var seenFingerprints = Set<String>()
        var parts: [String] = []

        func appendIfNew(_ key: SymmetricKey) -> String {
            let fp = keyFingerprint(key)
            if seenFingerprints.insert(fp).inserted {
                keys.append(key)
            }
            return fp
        }

        for url in serverURLs {
            let suffix = serverKeySuffix(for: url)
            let account = "\(SharedKeychain.Key.liveActivityEncryptionKey.rawValue).\(suffix)"
            let (data, status) = SharedKeychain.loadDataWithStatus(forKey: account)
            if let data,
               let base64 = String(data: data, encoding: .utf8),
               let key = try? parseKey(base64: base64) {
                let fp = appendIfNew(key)
                parts.append("\(suffix):kc(\(fp))")
            } else {
                parts.append("\(suffix):kc(\(status))")
            }
        }
        let (legacyData, legacyStatus) = SharedKeychain.loadDataWithStatus(
            forKey: SharedKeychain.Key.liveActivityEncryptionKey.rawValue
        )
        if let legacyData,
           let base64 = String(data: legacyData, encoding: .utf8),
           let legacy = try? parseKey(base64: base64) {
            let fp = appendIfNew(legacy)
            parts.append("legacy:kc(\(fp))")
        } else if legacyStatus != errSecItemNotFound {
            parts.append("legacy:kc(\(legacyStatus))")
        }

        // Also include hardware-encrypted App Group mirror keys so WidgetExtension
        // can decrypt Lock Screen updates even if Keychain access is restricted.
        let mirror = loadAppGroupMirror()
        for (slot, base64) in mirror.sorted(by: { $0.key < $1.key }) {
            if let key = try? parseKey(base64: base64) {
                let fp = appendIfNew(key)
                parts.append("\(slot):ag(\(fp))")
            }
        }

        let summary = "grp=\(AppIdentifiers.keychainAccessGroup) [\(parts.joined(separator: ","))]"
        return (keys, summary)
    }

    /// Persists the base64-encoded 256-bit Live Activity encryption key into the
    /// shared Keychain Access Group so `WidgetExtension` can decrypt Lock Screen updates.
    public nonisolated static func saveKeyBase64(_ base64: String) throws {
        _ = try parseKey(base64: base64)
        try SharedKeychain.saveString(base64, forKey: .liveActivityEncryptionKey)
        saveKeyToAppGroupMirror(base64: base64, slot: "legacy")
    }

    /// Loads the shared Live Activity encryption key from the shared Keychain.
    public nonisolated static func loadKey() -> SymmetricKey? {
        if let base64 = SharedKeychain.loadString(forKey: .liveActivityEncryptionKey),
           let key = try? parseKey(base64: base64) {
            return key
        }
        if let mirrorBase64 = loadAppGroupMirror()["legacy"],
           let key = try? parseKey(base64: mirrorBase64) {
            return key
        }
        return nil
    }

    /// Removes the stored Live Activity encryption key from the shared Keychain.
    public nonisolated static func clearKey() {
        SharedKeychain.delete(forKey: .liveActivityEncryptionKey)
        removeKeyFromAppGroupMirror(slot: "legacy")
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
