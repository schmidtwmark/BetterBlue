//
//  SelfHostedServer.swift
//  BetterBlue
//
//  Thin-client configuration, HTTP client, and `APIClientProtocol` conformance
//  for communicating with a user's self-hosted `BetterBlueServer`.
//
//  Shared across BetterBlue (iOS), WidgetExtension, BetterBlueWatch Watch App,
//  and WatchWidgetExtension. Non-secret config lives in the shared App Group
//  UserDefaults; Bearer deviceToken & Live Activity AES-256-GCM key live in the
//  shared Keychain Access Group (`SharedKeychain`).
//

import BetterBlueKit
import Foundation

// MARK: - Persistent Configuration (App Group + Shared Keychain)

enum SelfHostedConfig {
    private enum Keys {
        static let enabled = "SelfHostedServer.enabled"
        static let serverURL = "SelfHostedServer.serverURL"
        static let deviceId = "SelfHostedServer.deviceId"
        static let serverVersion = "SelfHostedServer.serverVersion"
        static let pairedWatchDeviceId = "SelfHostedServer.pairedWatchDeviceId"
        static let pairedWatchServerURL = "SelfHostedServer.pairedWatchServerURL"
        static let dismissedICloudHintURL = "SelfHostedServer.dismissedICloudHintURL"
        static let iCloudServerURL = "SelfHostedServer.iCloudServerURL"
    }

    private nonisolated static var defaults: UserDefaults {
        UserDefaults(suiteName: AppIdentifiers.appGroup) ?? .standard
    }

    nonisolated static var isEnabled: Bool {
        get { defaults.bool(forKey: Keys.enabled) }
        set { defaults.set(newValue, forKey: Keys.enabled) }
    }

    nonisolated static var serverURL: String {
        get { defaults.string(forKey: Keys.serverURL) ?? "" }
        set { defaults.set(normalizeURL(newValue), forKey: Keys.serverURL) }
    }

    nonisolated static var deviceId: UUID? {
        get { defaults.string(forKey: Keys.deviceId).flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: Keys.deviceId) }
    }

    nonisolated static var serverVersion: String? {
        get { defaults.string(forKey: Keys.serverVersion) }
        set { defaults.set(newValue, forKey: Keys.serverVersion) }
    }

    nonisolated static var pairedWatchDeviceId: UUID? {
        get { defaults.string(forKey: Keys.pairedWatchDeviceId).flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: Keys.pairedWatchDeviceId) }
    }

    nonisolated static var pairedWatchServerURL: String? {
        get { defaults.string(forKey: Keys.pairedWatchServerURL) }
        set { defaults.set(newValue, forKey: Keys.pairedWatchServerURL) }
    }

    nonisolated static var deviceToken: String? {
        get { SharedKeychain.loadString(forKey: .selfHostedDeviceToken) }
        set {
            if let newValue, !newValue.isEmpty {
                try? SharedKeychain.saveString(newValue, forKey: .selfHostedDeviceToken)
            } else {
                SharedKeychain.delete(forKey: .selfHostedDeviceToken)
            }
        }
    }

    /// Non-secret server URL synced across the user's Apple ID via iCloud KVS
    /// so other devices (iPad, Mac, second iPhone) detect that Self-Hosted Mode
    /// is active and prompt to pair instead of silently fighting for direct OEM sessions.
    nonisolated static var iCloudHintServerURL: String? {
        get {
            guard let raw = NSUbiquitousKeyValueStore.default.string(forKey: Keys.iCloudServerURL) else {
                return nil
            }
            let normalized = normalizeURL(raw)
            return normalized.isEmpty ? nil : normalized
        }
        set {
            if let newValue {
                let normalized = normalizeURL(newValue)
                if !normalized.isEmpty {
                    NSUbiquitousKeyValueStore.default.set(normalized, forKey: Keys.iCloudServerURL)
                    NSUbiquitousKeyValueStore.default.synchronize()
                    return
                }
            }
            NSUbiquitousKeyValueStore.default.removeObject(forKey: Keys.iCloudServerURL)
            NSUbiquitousKeyValueStore.default.synchronize()
        }
    }

    nonisolated static var dismissedICloudHintURL: String? {
        get { defaults.string(forKey: Keys.dismissedICloudHintURL) }
        set { defaults.set(newValue, forKey: Keys.dismissedICloudHintURL) }
    }

    /// True on an unpaired iCloud-synced device when another device on the same
    /// Apple ID has paired with a self-hosted BetterBlueServer.
    nonisolated static var needsPairingOnThisDevice: Bool {
        guard !isConfigured, let hint = iCloudHintServerURL else { return false }
        return dismissedICloudHintURL != hint
    }

    /// True when paired with a self-hosted `BetterBlueServer` and active.
    nonisolated static var isConfigured: Bool {
        isEnabled && !serverURL.isEmpty && deviceToken != nil
    }

    nonisolated static func savePairing(
        serverURL: String,
        deviceId: UUID,
        deviceToken: String,
        liveActivityEncryptionKey: String,
        serverVersion: String?
    ) throws {
        let normalized = normalizeURL(serverURL)
        try SharedKeychain.saveString(deviceToken, forKey: .selfHostedDeviceToken)
        try LiveActivityCrypto.saveKeyBase64(liveActivityEncryptionKey)
        self.serverURL = normalized
        self.deviceId = deviceId
        self.serverVersion = serverVersion
        self.isEnabled = true
        self.dismissedICloudHintURL = nil
        self.iCloudHintServerURL = normalized
    }

    nonisolated static func clearICloudHint() {
        iCloudHintServerURL = nil
        dismissedICloudHintURL = nil
    }

    nonisolated static func clearPairing() {
        isEnabled = false
        deviceId = nil
        serverVersion = nil
        pairedWatchDeviceId = nil
        pairedWatchServerURL = nil
        SharedKeychain.delete(forKey: .selfHostedDeviceToken)
        LiveActivityCrypto.clearKey()
    }

    nonisolated static func normalizeURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }
}

// MARK: - Wire DTOs (matching BetterBlueServerCore)

struct SelfHostedHealthDTO: Codable, Sendable, Equatable {
    let status: String
    let version: String
    let uptimeSeconds: Int
    let pairedDevices: Int
    let accountsCount: Int
}

struct SelfHostedPairRequest: Codable, Sendable {
    let token: String
    let deviceName: String?
    let platform: String?
}

struct SelfHostedPairResponse: Codable, Sendable {
    let deviceId: UUID
    let deviceToken: String
    let liveActivityEncryptionKey: String
    let accounts: [SelfHostedAccountSummary]
    let serverVersion: String
}

struct SelfHostedCreateInviteResponse: Codable, Sendable {
    let inviteToken: String
    let expiresAt: Date
    let pairingURI: String?
}

struct SelfHostedDeviceSummary: Codable, Sendable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let platform: String
    let createdAt: Date
    let lastSeenAt: Date?
}

struct SelfHostedAccountUpsertRequest: Codable, Sendable {
    let id: UUID?
    let brand: Brand
    let region: Region
    let username: String
    let password: String
    let pin: String
    let displayName: String?
    let deviceId: String?
    let rememberMeToken: String?
}

struct SelfHostedAccountSummary: Codable, Sendable, Identifiable, Equatable {
    let id: UUID
    let brand: Brand
    let region: Region
    let username: String
    let displayName: String?
    let hasValidSession: Bool
    let vehicleCount: Int
    let optionalFeatures: [OptionalAPIFeature]
    let createdAt: Date
    let updatedAt: Date
}

struct SelfHostedVehicleSummaryDTO: Codable, Sendable {
    let accountId: UUID
    let vehicle: Vehicle
    let displayName: String?
    let chargingColorName: String?
    let startClimateColorName: String?
    let cachedStatus: VehicleStatus?
    let cachedStatusAt: Date?
}

struct SelfHostedCommandDTO: Codable, Sendable, Equatable {
    enum Action: String, Codable, Sendable {
        case lock
        case unlock
        case startClimate
        case stopClimate
        case startCharge
        case stopCharge
        case setTargetSOC
        case setChargingSchedule
    }

    let action: Action
    let climateOptions: ClimateOptions?
    let acLevel: Int?
    let dcLevel: Int?
    let offPeakWindow: ChargingSchedule.OffPeakWindow?

    init(
        action: Action,
        climateOptions: ClimateOptions? = nil,
        acLevel: Int? = nil,
        dcLevel: Int? = nil,
        offPeakWindow: ChargingSchedule.OffPeakWindow? = nil
    ) {
        self.action = action
        self.climateOptions = climateOptions
        self.acLevel = acLevel
        self.dcLevel = dcLevel
        self.offPeakWindow = offPeakWindow
    }

    init(from command: VehicleCommand) {
        switch command {
        case .lock:
            self.init(action: .lock)
        case .unlock:
            self.init(action: .unlock)
        case .startClimate(let options):
            self.init(action: .startClimate, climateOptions: options)
        case .stopClimate:
            self.init(action: .stopClimate)
        case .startCharge:
            self.init(action: .startCharge)
        case .stopCharge:
            self.init(action: .stopCharge)
        case .setTargetSOC(let ac, let dc):
            self.init(action: .setTargetSOC, acLevel: ac, dcLevel: dc)
        case .setChargingSchedule(let window):
            self.init(action: .setChargingSchedule, offPeakWindow: window)
        }
    }
}

struct SelfHostedCommandResponse: Codable, Sendable {
    let success: Bool
    let status: VehicleStatus?
}

struct SelfHostedMFASendRequest: Codable, Sendable {
    let xid: String
    let otpKey: String
    let method: String
}

struct SelfHostedMFAVerifyRequest: Codable, Sendable {
    let xid: String
    let otpKey: String
    let code: String
}

struct SelfHostedMFAVerifyResponse: Codable, Sendable {
    let rememberMeToken: String
    let sid: String
}

struct SelfHostedMFACompleteRequest: Codable, Sendable {
    let sid: String
    let rememberMeToken: String
}

struct SelfHostedSurroundViewCaptureDTO: Codable, Sendable {
    let vin: String
    let capturedAt: Date?
    let location: VehicleStatus.Location?
    let heading: Int?
    let doorOpen: VehicleStatus.DoorStatus?
    let trunkOpen: Bool?
    let sideMirrorOpen: Bool?
    let framesBase64: [String]
    let tiles: [SurroundViewTile]
    let providerID: String?

    init(from capture: SurroundViewCapture) {
        self.vin = capture.vin
        self.capturedAt = capture.capturedAt
        self.location = capture.location
        self.heading = capture.heading
        self.doorOpen = capture.doorOpen
        self.trunkOpen = capture.trunkOpen
        self.sideMirrorOpen = capture.sideMirrorOpen
        self.framesBase64 = capture.frames.map { $0.base64EncodedString() }
        self.tiles = capture.tiles
        self.providerID = capture.providerID
    }

    func toModel() -> SurroundViewCapture {
        SurroundViewCapture(
            vin: vin,
            capturedAt: capturedAt,
            location: location,
            heading: heading,
            doorOpen: doorOpen,
            trunkOpen: trunkOpen,
            sideMirrorOpen: sideMirrorOpen,
            frames: framesBase64.compactMap { Data(base64Encoded: $0) },
            tiles: tiles,
            providerID: providerID
        )
    }
}

struct SelfHostedLiveActivityTokenRequest: Codable, Sendable {
    let vin: String
    let activityType: String
    let pushToken: String?
    let pushToStartToken: String?
    let vehicleName: String?
    let chargingColorName: String?
    let climatePresetName: String?
    let climatePresetIcon: String?
}

struct SelfHostedLiveActivityUnregisterRequest: Codable, Sendable {
    let pushToken: String
}

struct SelfHostedDelayedCommandRequest: Codable, Sendable {
    let command: SelfHostedCommandDTO
    let delaySeconds: Int
    let skipIfAlreadyLocked: Bool?
    let requireDoorsClosed: Bool?
    let label: String?
    let liveActivityPushToken: String?
}

enum SelfHostedDelayedJobStatus: String, Codable, Sendable {
    case pending
    case executing
    case completed
    case cancelled
    case skipped
    case failed
}

struct SelfHostedDelayedJobDTO: Codable, Sendable, Identifiable, Equatable {
    let id: UUID
    let vin: String
    let accountId: UUID
    let command: SelfHostedCommandDTO
    let label: String?
    let skipIfAlreadyLocked: Bool
    let requireDoorsClosed: Bool
    let status: SelfHostedDelayedJobStatus
    let scheduledAt: Date
    let executeAt: Date
    let completedAt: Date?
    let reason: String?
    let liveActivityPushToken: String?
}

private struct SelfHostedErrorEnvelope: Codable, Sendable {
    let error: String
    let apiError: APIError?
}

private struct SelfHostedSuccessDTO: Codable, Sendable {
    let success: Bool
}

// MARK: - HTTP Client

enum SelfHostedClient {
    private nonisolated static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private nonisolated static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: Unauthenticated Endpoints

    nonisolated static func checkHealth(serverURL: String) async throws -> SelfHostedHealthDTO {
        let normalized = SelfHostedConfig.normalizeURL(serverURL)
        return try await request(
            baseURL: normalized,
            path: "/v1/health",
            method: "GET",
            bearerToken: nil,
            body: Optional<Int>.none,
            timeout: 10
        )
    }

    nonisolated static func pair(
        serverURL: String,
        token: String,
        deviceName: String,
        platform: String
    ) async throws -> SelfHostedPairResponse {
        let normalized = SelfHostedConfig.normalizeURL(serverURL)
        let response = try await pairSecondaryDevice(
            serverURL: normalized,
            token: token,
            deviceName: deviceName,
            platform: platform
        )
        try SelfHostedConfig.savePairing(
            serverURL: normalized,
            deviceId: response.deviceId,
            deviceToken: response.deviceToken,
            liveActivityEncryptionKey: response.liveActivityEncryptionKey,
            serverVersion: response.serverVersion
        )
        return response
    }

    /// Redeems a pairing/invite token without modifying the local device's
    /// stored `SelfHostedConfig` (used by iPhone to mint a dedicated,
    /// independently revocable Bearer token for its paired Apple Watch).
    nonisolated static func pairSecondaryDevice(
        serverURL: String,
        token: String,
        deviceName: String,
        platform: String
    ) async throws -> SelfHostedPairResponse {
        let normalized = SelfHostedConfig.normalizeURL(serverURL)
        return try await request(
            baseURL: normalized,
            path: "/v1/pair",
            method: "POST",
            bearerToken: nil,
            body: SelfHostedPairRequest(token: token, deviceName: deviceName, platform: platform),
            timeout: 15
        )
    }

    // MARK: Devices & Invites

    nonisolated static func createInvite() async throws -> SelfHostedCreateInviteResponse {
        try await authedRequest(path: "/v1/invites", method: "POST", body: Optional<Int>.none)
    }

    nonisolated static func listDevices() async throws -> [SelfHostedDeviceSummary] {
        try await authedRequest(path: "/v1/devices", method: "GET", body: Optional<Int>.none)
    }

    nonisolated static func revokeDevice(id: UUID) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            path: "/v1/devices/\(id.uuidString)",
            method: "DELETE",
            body: Optional<Int>.none
        )
    }

    // MARK: Accounts & MFA

    nonisolated static func listAccounts() async throws -> [SelfHostedAccountSummary] {
        try await authedRequest(path: "/v1/accounts", method: "GET", body: Optional<Int>.none)
    }

    nonisolated static func upsertAccount(_ payload: SelfHostedAccountUpsertRequest) async throws -> SelfHostedAccountSummary {
        try await authedRequest(path: "/v1/accounts", method: "POST", body: payload)
    }

    nonisolated static func deleteAccount(id: UUID) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            path: "/v1/accounts/\(id.uuidString)",
            method: "DELETE",
            body: Optional<Int>.none
        )
    }

    nonisolated static func loginAccount(id: UUID) async throws -> SelfHostedAccountSummary {
        try await authedRequest(
            path: "/v1/accounts/\(id.uuidString)/login",
            method: "POST",
            body: Optional<Int>.none,
            timeout: 60
        )
    }

    nonisolated static func sendMFACode(accountId: UUID, xid: String, otpKey: String, method: MFAMethod) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            path: "/v1/accounts/\(accountId.uuidString)/mfa/send",
            method: "POST",
            body: SelfHostedMFASendRequest(xid: xid, otpKey: otpKey, method: method.rawValue),
            timeout: 30
        )
    }

    nonisolated static func verifyMFACode(
        accountId: UUID,
        xid: String,
        otpKey: String,
        code: String
    ) async throws -> SelfHostedMFAVerifyResponse {
        try await authedRequest(
            path: "/v1/accounts/\(accountId.uuidString)/mfa/verify",
            method: "POST",
            body: SelfHostedMFAVerifyRequest(xid: xid, otpKey: otpKey, code: code),
            timeout: 30
        )
    }

    nonisolated static func completeMFALogin(
        accountId: UUID,
        sid: String,
        rememberMeToken: String
    ) async throws -> SelfHostedAccountSummary {
        try await authedRequest(
            path: "/v1/accounts/\(accountId.uuidString)/mfa/complete",
            method: "POST",
            body: SelfHostedMFACompleteRequest(sid: sid, rememberMeToken: rememberMeToken),
            timeout: 60
        )
    }

    // MARK: Vehicles, Commands, Trips & Surround View

    nonisolated static func listVehicles(refresh: Bool) async throws -> [SelfHostedVehicleSummaryDTO] {
        let query = refresh ? "?refresh=true" : ""
        return try await authedRequest(
            path: "/v1/vehicles\(query)",
            method: "GET",
            body: Optional<Int>.none,
            timeout: refresh ? 60 : 20
        )
    }

    nonisolated static func fetchVehicleStatus(vin: String, cached: Bool) async throws -> VehicleStatus {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        return try await authedRequest(
            path: "/v1/vehicles/\(encodedVIN)/status?cached=\(cached ? "true" : "false")",
            method: "GET",
            body: Optional<Int>.none,
            timeout: cached ? 30 : 90
        )
    }

    nonisolated static func sendCommand(vin: String, command: VehicleCommand) async throws -> SelfHostedCommandResponse {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        return try await authedRequest(
            path: "/v1/vehicles/\(encodedVIN)/commands",
            method: "POST",
            body: SelfHostedCommandDTO(from: command),
            timeout: 90
        )
    }

    nonisolated static func fetchEVTripSummary(vin: String) async throws -> [EVTripSummary] {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        return try await authedRequest(
            path: "/v1/vehicles/\(encodedVIN)/trips/summary",
            method: "GET",
            body: Optional<Int>.none,
            timeout: 45
        )
    }

    nonisolated static func fetchEVTripInfo(vin: String, date: Date) async throws -> [EVTripInfo] {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        let isoDate = ISO8601DateFormatter().string(from: date)
        let encodedDate = isoDate.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? isoDate
        return try await authedRequest(
            path: "/v1/vehicles/\(encodedVIN)/trips/info?date=\(encodedDate)",
            method: "GET",
            body: Optional<Int>.none,
            timeout: 45
        )
    }

    nonisolated static func fetchSurroundViewCaptures(vin: String) async throws -> [SurroundViewCapture] {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        let dtos: [SelfHostedSurroundViewCaptureDTO] = try await authedRequest(
            path: "/v1/vehicles/\(encodedVIN)/surround-view",
            method: "GET",
            body: Optional<Int>.none,
            timeout: 60
        )
        return dtos.map { $0.toModel() }
    }

    nonisolated static func requestSurroundViewCapture(vin: String) async throws {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        let _: SelfHostedSuccessDTO = try await authedRequest(
            path: "/v1/vehicles/\(encodedVIN)/surround-view/capture",
            method: "POST",
            body: Optional<Int>.none,
            timeout: 45
        )
    }

    nonisolated static func fetchSurroundViewImagery(
        vin: String,
        capture: SurroundViewCapture
    ) async throws -> SurroundViewCapture {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        let loaded: SelfHostedSurroundViewCaptureDTO = try await authedRequest(
            path: "/v1/vehicles/\(encodedVIN)/surround-view/imagery",
            method: "POST",
            body: SelfHostedSurroundViewCaptureDTO(from: capture),
            timeout: 60
        )
        return loaded.toModel()
    }

    // MARK: Live Activity Tokens & Delayed Jobs (Walk-Away Lock)

    nonisolated static func registerLiveActivityTokens(_ payload: SelfHostedLiveActivityTokenRequest) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            path: "/v1/liveactivity/tokens",
            method: "POST",
            body: payload,
            timeout: 15
        )
    }

    nonisolated static func unregisterLiveActivityToken(_ pushToken: String) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            path: "/v1/liveactivity/tokens",
            method: "DELETE",
            body: SelfHostedLiveActivityUnregisterRequest(pushToken: pushToken),
            timeout: 15
        )
    }

    nonisolated static func scheduleDelayedCommand(
        vin: String,
        command: VehicleCommand,
        delaySeconds: Int,
        skipIfAlreadyLocked: Bool = true,
        requireDoorsClosed: Bool = true,
        label: String? = nil,
        liveActivityPushToken: String? = nil
    ) async throws -> SelfHostedDelayedJobDTO {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        return try await authedRequest(
            path: "/v1/vehicles/\(encodedVIN)/commands/delayed",
            method: "POST",
            body: SelfHostedDelayedCommandRequest(
                command: SelfHostedCommandDTO(from: command),
                delaySeconds: delaySeconds,
                skipIfAlreadyLocked: skipIfAlreadyLocked,
                requireDoorsClosed: requireDoorsClosed,
                label: label,
                liveActivityPushToken: liveActivityPushToken
            ),
            timeout: 15
        )
    }

    nonisolated static func listDelayedJobs(includeCompleted: Bool = false) async throws -> [SelfHostedDelayedJobDTO] {
        let query = includeCompleted ? "?all=true" : ""
        return try await authedRequest(
            path: "/v1/jobs\(query)",
            method: "GET",
            body: Optional<Int>.none,
            timeout: 15
        )
    }

    nonisolated static func cancelDelayedJob(id: UUID) async throws -> SelfHostedDelayedJobDTO {
        try await authedRequest(
            path: "/v1/jobs/\(id.uuidString)",
            method: "DELETE",
            body: Optional<Int>.none,
            timeout: 15
        )
    }

    // MARK: Core HTTP Plumbing

    private nonisolated static func authedRequest<Body: Encodable, Response: Decodable>(
        path: String,
        method: String,
        body: Body?,
        timeout: TimeInterval = 30
    ) async throws -> Response {
        let baseURL = SelfHostedConfig.serverURL
        guard !baseURL.isEmpty, let token = SelfHostedConfig.deviceToken else {
            throw APIError.invalidCredentials("Self-hosted server is not paired", apiName: "SelfHosted")
        }
        return try await request(
            baseURL: baseURL,
            path: path,
            method: method,
            bearerToken: token,
            body: body,
            timeout: timeout
        )
    }

    private nonisolated static func request<Body: Encodable, Response: Decodable>(
        baseURL: String,
        path: String,
        method: String,
        bearerToken: String?,
        body: Body?,
        timeout: TimeInterval
    ) async throws -> Response {
        guard let url = URL(string: "\(baseURL)\(path)") else {
            throw APIError(message: "Invalid self-hosted server URL: \(baseURL)\(path)", apiName: "SelfHosted")
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.timeoutInterval = timeout
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearerToken {
            urlRequest.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try makeEncoder().encode(body)
        }

        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.serverError("Invalid response from self-hosted server", apiName: "SelfHosted")
        }

        guard (200...299).contains(http.statusCode) else {
            if let envelope = try? makeDecoder().decode(SelfHostedErrorEnvelope.self, from: data) {
                if let passthroughError = envelope.apiError {
                    throw passthroughError
                }
                if http.statusCode == 401 {
                    throw APIError.invalidCredentials(envelope.error, apiName: "SelfHosted")
                }
                throw APIError(message: envelope.error, code: http.statusCode, apiName: "SelfHosted")
            }
            let statusText = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            if http.statusCode == 401 {
                throw APIError.invalidCredentials("Self-hosted server unauthorized (device token may have been revoked)", apiName: "SelfHosted")
            }
            throw APIError(message: "HTTP \(http.statusCode): \(statusText)", code: http.statusCode, apiName: "SelfHosted")
        }

        return try makeDecoder().decode(Response.self, from: data)
    }
}

// MARK: - APIClientProtocol Drop-In Implementation

/// Thin-client `APIClientProtocol` implementation that proxies all automaker
/// operations (including MFA SMS/email verification, vehicle polling, commands,
/// EV trips, and surround view) through the user's self-hosted `BetterBlueServer`.
@MainActor
final class SelfHostedAPIClient: APIClientProtocol {
    private let configuration: APIClientConfiguration

    init(configuration: APIClientConfiguration) {
        self.configuration = configuration
    }

    func optionalFeaturesSupported() -> [OptionalAPIFeature] {
        // Delegate locally to BetterBlueKit so brand/region feature flags (MFA,
        // surround view, EV trip types, charging schedule) match identically.
        (try? createBetterBlueKitAPIClient(configuration: configuration).optionalFeaturesSupported()) ?? []
    }

    func login() async throws -> AuthToken {
        let start = Date()
        do {
            // Sync local credentials up to the server if present (secondary
            // paired devices that pulled accounts from the server may have an
            // empty local password and rely on the server's encrypted copy).
            if !configuration.password.isEmpty {
                _ = try await SelfHostedClient.upsertAccount(SelfHostedAccountUpsertRequest(
                    id: configuration.accountId,
                    brand: configuration.brand,
                    region: configuration.region,
                    username: configuration.username,
                    password: configuration.password,
                    pin: configuration.pin,
                    displayName: nil,
                    deviceId: configuration.deviceId,
                    rememberMeToken: configuration.rememberMeToken
                ))
            }

            _ = try await SelfHostedClient.loginAccount(id: configuration.accountId)
            logRequest(type: .login, path: "/v1/accounts/\(configuration.accountId.uuidString)/login", method: "POST", status: 200, error: nil, start: start)
            return AuthToken(
                accessToken: "self-hosted",
                refreshToken: "",
                expiresAt: Date().addingTimeInterval(24 * 3600)
            )
        } catch {
            logRequest(type: .login, path: "/v1/accounts/\(configuration.accountId.uuidString)/login", method: "POST", status: nil, error: error.localizedDescription, start: start)
            throw error
        }
    }

    func fetchVehicles(authToken: AuthToken) async throws -> [Vehicle] {
        let start = Date()
        do {
            let summaries = try await SelfHostedClient.listVehicles(refresh: true)
            let matched = summaries
                .filter { $0.accountId == configuration.accountId }
                .map(\.vehicle)
            logRequest(type: .fetchVehicles, path: "/v1/vehicles?refresh=true", method: "GET", status: 200, error: nil, start: start)
            return matched
        } catch {
            logRequest(type: .fetchVehicles, path: "/v1/vehicles?refresh=true", method: "GET", status: nil, error: error.localizedDescription, start: start)
            throw error
        }
    }

    func fetchVehicleStatus(for vehicle: Vehicle, authToken: AuthToken, cached: Bool) async throws -> VehicleStatus {
        let start = Date()
        let path = "/v1/vehicles/\(vehicle.vin)/status?cached=\(cached)"
        do {
            let status = try await SelfHostedClient.fetchVehicleStatus(vin: vehicle.vin, cached: cached)
            logRequest(type: .fetchVehicleStatus, path: path, method: "GET", status: 200, error: nil, vin: vehicle.vin, start: start)
            return status
        } catch {
            logRequest(type: .fetchVehicleStatus, path: path, method: "GET", status: nil, error: error.localizedDescription, vin: vehicle.vin, start: start)
            throw error
        }
    }

    func sendCommand(for vehicle: Vehicle, command: VehicleCommand, authToken: AuthToken) async throws {
        let start = Date()
        let path = "/v1/vehicles/\(vehicle.vin)/commands"
        do {
            _ = try await SelfHostedClient.sendCommand(vin: vehicle.vin, command: command)
            logRequest(type: .sendCommand, path: path, method: "POST", status: 200, error: nil, vin: vehicle.vin, start: start)
        } catch {
            logRequest(type: .sendCommand, path: path, method: "POST", status: nil, error: error.localizedDescription, vin: vehicle.vin, start: start)
            throw error
        }
    }

    func fetchEVTripSummary(for vehicle: Vehicle, authToken: AuthToken) async throws -> [EVTripSummary]? {
        try await SelfHostedClient.fetchEVTripSummary(vin: vehicle.vin)
    }

    func fetchEVTripInfo(for vehicle: Vehicle, authToken: AuthToken, date: Date) async throws -> [EVTripInfo]? {
        try await SelfHostedClient.fetchEVTripInfo(vin: vehicle.vin, date: date)
    }

    func requestSurroundViewCapture(for vehicle: Vehicle, authToken: AuthToken) async throws {
        try await SelfHostedClient.requestSurroundViewCapture(vin: vehicle.vin)
    }

    func fetchSurroundViewCaptures(for vehicle: Vehicle, authToken: AuthToken) async throws -> [SurroundViewCapture] {
        try await SelfHostedClient.fetchSurroundViewCaptures(vin: vehicle.vin)
    }

    func fetchSurroundViewImagery(
        for capture: SurroundViewCapture,
        vehicle: Vehicle,
        authToken: AuthToken
    ) async throws -> SurroundViewCapture {
        try await SelfHostedClient.fetchSurroundViewImagery(vin: vehicle.vin, capture: capture)
    }

    func sendMFACode(xid: String, otpKey: String, method: MFAMethod) async throws {
        let start = Date()
        let path = "/v1/accounts/\(configuration.accountId.uuidString)/mfa/send"
        do {
            try await SelfHostedClient.sendMFACode(
                accountId: configuration.accountId,
                xid: xid,
                otpKey: otpKey,
                method: method
            )
            logRequest(type: .sendMFA, path: path, method: "POST", status: 200, error: nil, start: start)
        } catch {
            logRequest(type: .sendMFA, path: path, method: "POST", status: nil, error: error.localizedDescription, start: start)
            throw error
        }
    }

    func verifyMFACode(xid: String, otpKey: String, code: String) async throws -> (rememberMeToken: String, sid: String) {
        let start = Date()
        let path = "/v1/accounts/\(configuration.accountId.uuidString)/mfa/verify"
        do {
            let response = try await SelfHostedClient.verifyMFACode(
                accountId: configuration.accountId,
                xid: xid,
                otpKey: otpKey,
                code: code
            )
            logRequest(type: .verifyMFA, path: path, method: "POST", status: 200, error: nil, start: start)
            return (rememberMeToken: response.rememberMeToken, sid: response.sid)
        } catch {
            logRequest(type: .verifyMFA, path: path, method: "POST", status: nil, error: error.localizedDescription, start: start)
            throw error
        }
    }

    func completeMFALogin(sid: String, rmToken: String) async throws -> AuthToken {
        let start = Date()
        let path = "/v1/accounts/\(configuration.accountId.uuidString)/mfa/complete"
        do {
            _ = try await SelfHostedClient.completeMFALogin(
                accountId: configuration.accountId,
                sid: sid,
                rememberMeToken: rmToken
            )
            logRequest(type: .login, path: path, method: "POST", status: 200, error: nil, start: start)
            return AuthToken(
                accessToken: "self-hosted",
                refreshToken: "",
                expiresAt: Date().addingTimeInterval(24 * 3600)
            )
        } catch {
            logRequest(type: .login, path: path, method: "POST", status: nil, error: error.localizedDescription, start: start)
            throw error
        }
    }

    func registerDevice() async throws -> String? {
        // Server manages OEM device registration per account.
        configuration.deviceId
    }

    private func logRequest(
        type: HTTPRequestType,
        path: String,
        method: String,
        status: Int?,
        error: String?,
        vin: String? = nil,
        start: Date
    ) {
        guard let sink = configuration.logSink else { return }
        let fullURL = "\(SelfHostedConfig.serverURL)\(path)"
        let log = HTTPLog(
            timestamp: start,
            accountId: configuration.accountId,
            requestType: type,
            method: method,
            url: SensitiveDataRedactor.redact(fullURL) ?? fullURL,
            requestHeaders: [:],
            requestBody: nil,
            responseStatus: status,
            responseHeaders: [:],
            responseBody: nil,
            error: error.flatMap(SensitiveDataRedactor.redact),
            apiError: nil,
            duration: Date().timeIntervalSince(start),
            stackTrace: nil,
            vin: vin
        )
        sink(log)
    }
}
