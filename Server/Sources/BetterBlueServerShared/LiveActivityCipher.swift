import Crypto
import Foundation

/// End-to-end AES-256-GCM encryption for Live Activity payloads relayed
/// through `BetterBluePushRelay`. The relay sees only an opaque base64
/// combined box (`12B nonce || ciphertext || 16B GCM tag`); only the user's
/// self-hosted server and paired BetterBlue devices hold the 256-bit key.
public enum LiveActivityCipher {
    public enum CipherError: Error, Equatable, Sendable {
        case invalidKey
        case invalidCiphertext
    }

    /// Generates a new random 256-bit symmetric key encoded as base64.
    public static func generateKeyBase64() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0).base64EncodedString() }
    }

    public static func parseKey(base64: String) throws -> SymmetricKey {
        guard let data = Data(base64Encoded: base64), data.count == 32 else {
            throw CipherError.invalidKey
        }
        return SymmetricKey(data: data)
    }

    /// Encrypts `plaintext` with AES-256-GCM and returns a base64 combined box.
    public static func encrypt(_ plaintext: Data, key: SymmetricKey) throws -> String {
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw CipherError.invalidCiphertext
        }
        return combined.base64EncodedString()
    }

    /// Decrypts a base64 AES-256-GCM combined box back into plaintext bytes.
    public static func decrypt(_ base64Box: String, key: SymmetricKey) throws -> Data {
        guard let data = Data(base64Encoded: base64Box) else {
            throw CipherError.invalidCiphertext
        }
        do {
            let box = try AES.GCM.SealedBox(combined: data)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw CipherError.invalidCiphertext
        }
    }

    /// Convenience JSON `Encodable` encryption helper.
    public static func encryptJSON<T: Encodable>(_ value: T, key: SymmetricKey) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        return try encrypt(data, key: key)
    }

    /// Convenience JSON `Decodable` decryption helper.
    public static func decryptJSON<T: Decodable>(_ type: T.Type, from base64Box: String, key: SymmetricKey) throws -> T {
        let data = try decrypt(base64Box, key: key)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}
