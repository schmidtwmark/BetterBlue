import BetterBlueServerShared
import Crypto
import Foundation
import Logging

public enum AuthError: Error, Equatable, Sendable {
    case rateLimited
    case invalidToken
    case unauthorized
    case bootstrapAlreadyConsumed
}

/// Manages zero-trust pairing, per-device revocable Bearer tokens,
/// short-lived single-use invite codes, the shared Live Activity E2EE key,
/// and per-IP failed-authentication rate limiting.
public actor AuthService {
    private let store: SQLiteServerStore
    private let config: ServerConfig
    private let logger: Logger
    private let failureLimiter: SlidingWindowRateLimiter
    private var liveActivityKeyBase64: String
    private var initialBootstrapTokenForBanner: String?

    public init(
        store: SQLiteServerStore,
        config: ServerConfig,
        logger: Logger = Logger(label: "betterblue.server.auth")
    ) async throws {
        self.store = store
        self.config = config
        self.logger = logger
        self.failureLimiter = SlidingWindowRateLimiter(
            maxRequests: config.authRateLimitMaxFailures,
            windowSeconds: config.authRateLimitWindowSeconds
        )

        // 1. Load or create the shared 256-bit AES-GCM Live Activity E2EE key
        if let envKey = config.liveActivityKeyBase64 {
            _ = try LiveActivityCipher.parseKey(base64: envKey)
            try await store.setEncryptedLiveActivityKey(envKey)
            self.liveActivityKeyBase64 = envKey
        } else if let storedKey = try await store.getEncryptedLiveActivityKey() {
            self.liveActivityKeyBase64 = storedKey
        } else {
            let freshKey = LiveActivityCipher.generateKeyBase64()
            try await store.setEncryptedLiveActivityKey(freshKey)
            self.liveActivityKeyBase64 = freshKey
        }

        // 2. Ensure a bootstrap pairing token hash exists when 0 devices are paired
        let activeDevices = try await store.activeDeviceCount()
        let existingHash = try await store.getMeta("bootstrap_token_hash")
        let consumed = try await store.getMeta("bootstrap_consumed") == "1"

        if let envBootstrap = config.bootstrapToken {
            let envHash = CredentialCipher.sha256Hex(envBootstrap)
            if existingHash != envHash && activeDevices == 0 {
                try await store.setMeta("bootstrap_token_hash", value: envHash)
                try await store.setMeta("bootstrap_consumed", value: "0")
                self.initialBootstrapTokenForBanner = envBootstrap
            } else if activeDevices == 0 && !consumed {
                self.initialBootstrapTokenForBanner = envBootstrap
            }
        } else if activeDevices == 0 && existingHash == nil {
            let generated = CredentialCipher.generateToken(prefix: "bb_pair")
            try await store.setMeta("bootstrap_token_hash", value: CredentialCipher.sha256Hex(generated))
            try await store.setMeta("bootstrap_consumed", value: "0")
            self.initialBootstrapTokenForBanner = generated
        }
    }

    /// Returns the bootstrap pairing token if this is a fresh unpaired server boot.
    public func startupBootstrapToken() -> String? {
        initialBootstrapTokenForBanner
    }

    /// Returns the shared 256-bit Live Activity E2EE symmetric key encoded as base64.
    public func liveActivityKeyString() -> String {
        liveActivityKeyBase64
    }

    public func buildPairingURI(token: String) -> String? {
        guard let publicURL = config.publicURL else { return nil }
        var components = URLComponents()
        components.scheme = "betterblue"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "url", value: publicURL),
            URLQueryItem(name: "token", value: token)
        ]
        return components.string
    }

    /// Pairs a new device using either:
    /// - The one-time bootstrap token (only valid while 0 devices are paired and unconsumed)
    /// - A single-use 5-minute invite token created by an already-paired device
    public func pair(
        request: PairRequest,
        clientIP: String,
        accounts: [AccountSummary],
        now: Date = Date()
    ) async throws -> PairResponse {
        // Reserve a failure slot in one limiter call before any other await, so
        // concurrent attempts cannot all pass the check; refunded on success.
        let rateKey = "pair:\(clientIP)"
        guard await failureLimiter.allow(key: rateKey, now: now) else {
            throw AuthError.rateLimited
        }

        let trimmedToken = request.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw AuthError.invalidToken
        }

        let candidateHash = CredentialCipher.sha256Hex(trimmedToken)
        var authorized = false

        // Path 1: Bootstrap token (first device only)
        if let bootstrapHash = try await store.getMeta("bootstrap_token_hash"),
           try await store.getMeta("bootstrap_consumed") != "1",
           try await store.activeDeviceCount() == 0,
           constantTimeEqual(candidateHash, bootstrapHash) {
            try await store.setMeta("bootstrap_consumed", value: "1")
            initialBootstrapTokenForBanner = nil
            authorized = true
        }

        // Path 2: Single-use short-lived invite token
        if !authorized {
            if try await store.consumeInvite(tokenHash: candidateHash, now: now) {
                authorized = true
            }
        }

        guard authorized else {
            throw AuthError.invalidToken
        }
        await failureLimiter.refund(key: rateKey, now: now)

        let deviceToken = CredentialCipher.generateToken(prefix: "bb_dev")
        let deviceName = request.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let platform = request.platform?.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = try await store.createDevice(
            name: (deviceName?.isEmpty == false ? deviceName! : "BetterBlue Device"),
            platform: (platform?.isEmpty == false ? platform! : "iOS"),
            tokenHash: CredentialCipher.sha256Hex(deviceToken),
            now: now
        )

        logger.info("Paired device \(device.id.uuidString.prefix(8)) (\(device.name), \(device.platform))")
        return PairResponse(
            deviceId: device.id,
            deviceToken: deviceToken,
            liveActivityEncryptionKey: liveActivityKeyBase64,
            accounts: accounts
        )
    }

    /// Authenticates a request's `Authorization: Bearer <token>` header.
    public func authenticate(
        bearerToken: String?,
        clientIP: String,
        now: Date = Date()
    ) async throws -> PairedDeviceSummary {
        // Validate first: a valid device token is never blocked by failures
        // other clients sharing this address have run up. The flip side is that
        // the limiter only changes the status code for a wrong token (429
        // instead of 401); it never stops a guess from being checked. That is
        // acceptable because device tokens are 256-bit generated values.
        if let bearerToken = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bearerToken.isEmpty,
           let device = try await store.authenticateDevice(tokenHash: CredentialCipher.sha256Hex(bearerToken), now: now) {
            return device
        }
        // Count the failure and check the limit in one limiter call.
        guard await failureLimiter.allow(key: "auth:\(clientIP)", now: now) else {
            throw AuthError.rateLimited
        }
        throw AuthError.unauthorized
    }

    /// Creates a single-use, 5-minute invite token for pairing an additional device.
    public func createInvite(
        forDevice device: PairedDeviceSummary,
        now: Date = Date()
    ) async throws -> CreateInviteResponse {
        let token = CredentialCipher.generateToken(prefix: "bb_inv")
        let expiresAt = now.addingTimeInterval(config.inviteTTLSeconds)
        try await store.createInvite(
            tokenHash: CredentialCipher.sha256Hex(token),
            createdByDeviceId: device.id,
            expiresAt: expiresAt
        )
        return CreateInviteResponse(
            inviteToken: token,
            expiresAt: expiresAt,
            pairingURI: buildPairingURI(token: token)
        )
    }

    public func listDevices() async throws -> [PairedDeviceSummary] {
        try await store.listDevices()
    }

    public func revokeDevice(id: UUID) async throws -> Bool {
        try await store.revokeDevice(id: id)
    }

    private func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }
}
