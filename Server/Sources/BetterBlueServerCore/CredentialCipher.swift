import BetterBlueServerShared
import Crypto
import Foundation

/// Cryptographic helpers for `BetterBlueServer`:
/// - AES-256-GCM encryption at rest for automaker credentials & Live Activity key
/// - SHA-256 hashing for stored bootstrap/invite/device Bearer tokens
/// - High-entropy URL-safe token generation (`bb_pair_`, `bb_dev_`, `bb_inv_`)
public enum CredentialCipher {
    public enum CipherError: Error, Equatable, Sendable {
        case invalidMasterKey
        case encryptionFailed
        case decryptionFailed
    }

    public static func parseMasterKey(base64: String) throws -> SymmetricKey {
        guard let data = Data(base64Encoded: base64), data.count == 32 else {
            throw CipherError.invalidMasterKey
        }
        return SymmetricKey(data: data)
    }

    /// Loads or persists the 256-bit master key for encrypting SQLite credentials.
    /// Precedence:
    /// 1. Explicit `BETTERBLUE_MASTER_KEY` environment variable
    /// 2. Persisted `.master.key` file next to `sqlitePath` (0600 permissions)
    /// 3. Freshly generated 256-bit key (persisted when `sqlitePath != ":memory:"`)
    public static func loadOrCreateMasterKey(
        envBase64: String?,
        sqlitePath: String
    ) throws -> SymmetricKey {
        if let envBase64 {
            return try parseMasterKey(base64: envBase64)
        }
        if sqlitePath == ":memory:" {
            return SymmetricKey(size: .bits256)
        }

        let dbURL = URL(fileURLWithPath: sqlitePath)
        let dirURL = dbURL.deletingLastPathComponent()
        let keyURL = dirURL.appendingPathComponent(".master.key")
        let fm = FileManager.default

        if fm.fileExists(atPath: keyURL.path) {
            let text = try String(contentsOf: keyURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return try parseMasterKey(base64: text)
        }

        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let freshBase64 = LiveActivityCipher.generateKeyBase64()
        let keyData = Data((freshBase64 + "\n").utf8)
        fm.createFile(
            atPath: keyURL.path,
            contents: keyData,
            attributes: [.posixPermissions: 0o600]
        )
        return try parseMasterKey(base64: freshBase64)
    }

    public static func encryptJSON<T: Encodable>(_ value: T, key: SymmetricKey) throws -> String {
        do {
            return try LiveActivityCipher.encryptJSON(value, key: key)
        } catch {
            throw CipherError.encryptionFailed
        }
    }

    public static func decryptJSON<T: Decodable>(_ type: T.Type, from ciphertext: String, key: SymmetricKey) throws -> T {
        do {
            return try LiveActivityCipher.decryptJSON(type, from: ciphertext, key: key)
        } catch {
            throw CipherError.decryptionFailed
        }
    }

    public static func encryptString(_ plaintext: String, key: SymmetricKey) throws -> String {
        do {
            return try LiveActivityCipher.encrypt(Data(plaintext.utf8), key: key)
        } catch {
            throw CipherError.encryptionFailed
        }
    }

    public static func decryptString(_ ciphertext: String, key: SymmetricKey) throws -> String {
        do {
            let data = try LiveActivityCipher.decrypt(ciphertext, key: key)
            guard let string = String(data: data, encoding: .utf8) else {
                throw CipherError.decryptionFailed
            }
            return string
        } catch {
            throw CipherError.decryptionFailed
        }
    }

    /// Computes lowercase hex SHA-256 hash of a Bearer/bootstrap/invite token.
    public static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Generates a 256-bit cryptographically random URL-safe token with the given prefix.
    public static func generateToken(prefix: String) -> String {
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        let b64url = raw.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(prefix)_\(b64url)"
    }
}
