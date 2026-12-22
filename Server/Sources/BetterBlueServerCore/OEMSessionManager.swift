import BetterBlueKit
import Foundation
import Logging

/// Factory seam allowing `OEMSessionManager` to create real `BetterBlueKit`
/// clients in production and deterministic mock clients in unit tests.
public protocol OEMClientProvider: Sendable {
    @MainActor
    func makeClient(configuration: APIClientConfiguration) throws -> any APIClientProtocol
}

public struct BetterBlueKitClientProvider: OEMClientProvider {
    public init() {}

    @MainActor
    public func makeClient(configuration: APIClientConfiguration) throws -> any APIClientProtocol {
        try createBetterBlueKitAPIClient(configuration: configuration)
    }
}

/// Single session owner for automaker accounts on `BetterBlueServer`.
/// Serializes token refreshes, persists rotated credentials encrypted into
/// SQLite, caches recent status snapshots, and proxies every `APIClientProtocol`
/// operation on behalf of paired BetterBlue devices.
public actor OEMSessionManager {
    private let store: SQLiteServerStore
    private let clientProvider: any OEMClientProvider
    private let config: ServerConfig
    private let logger: Logger
    private var statusUpdatedHandler: (@Sendable (String, VehicleStatus?, VehicleStatus, Date) async -> Void)?

    public init(
        store: SQLiteServerStore,
        clientProvider: any OEMClientProvider = BetterBlueKitClientProvider(),
        config: ServerConfig,
        logger: Logger = Logger(label: "betterblue.server.oem")
    ) {
        self.store = store
        self.clientProvider = clientProvider
        self.config = config
        self.logger = logger
    }

    public func setStatusUpdatedHandler(
        _ handler: (@Sendable (String, VehicleStatus?, VehicleStatus, Date) async -> Void)?
    ) {
        self.statusUpdatedHandler = handler
    }

    // MARK: - Accounts

    public func listAccountSummaries() async throws -> [AccountSummary] {
        let records = try await store.listAccounts()
        var summaries: [AccountSummary] = []
        summaries.reserveCapacity(records.count)
        for record in records {
            summaries.append(try await buildSummary(for: record))
        }
        return summaries
    }

    public func upsertAccount(_ request: AccountUpsertRequest, now: Date = Date()) async throws -> AccountSummary {
        let id = request.id ?? UUID()
        let existing = try await store.getAccount(id: id)

        var credentials = existing?.credentials ?? AccountCredentialsPayload(
            password: request.password,
            pin: request.pin
        )
        credentials.password = request.password
        credentials.pin = request.pin
        if let deviceId = request.deviceId, !deviceId.isEmpty {
            credentials.deviceId = deviceId
        }
        if let rmToken = request.rememberMeToken, !rmToken.isEmpty {
            credentials.rememberMeToken = rmToken
        }

        // If password or username changed, invalidate cached AuthToken so next call re-authenticates cleanly
        if let existing, (existing.username != request.username || existing.credentials.password != request.password) {
            credentials.authToken = nil
        }

        let record = StoredAccountRecord(
            id: id,
            brand: request.brand,
            region: request.region,
            username: request.username,
            displayName: request.displayName ?? existing?.displayName,
            credentials: credentials,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now
        )
        try await store.upsertAccount(record)
        logger.info("Saved account \(id.uuidString.prefix(8)) (\(record.brand.rawValue)/\(record.region.rawValue))")
        return try await buildSummary(for: record)
    }

    public func deleteAccount(id: UUID) async throws -> Bool {
        try await store.deleteAccount(id: id)
    }

    /// Seeds accounts on startup from `BETTERBLUE_ACCOUNTS_JSON` or
    /// `BETTERBLUE_ACCOUNTS_FILE` (defaulting to `<dataDir>/accounts.json`),
    /// encrypting credentials into SQLite. Matches existing accounts by
    /// `(brand, region, lowercased username)` so restarts update credentials
    /// idempotently without creating duplicates.
    @discardableResult
    public func seedAccountsFromConfig(now: Date = Date()) async throws -> Int {
        var rawJSONData: Data?
        if let envJSON = config.accountsSeedJSON {
            rawJSONData = Data(envJSON.utf8)
        } else if let seedFile = config.accountsSeedFile,
                  FileManager.default.fileExists(atPath: seedFile) {
            rawJSONData = try Data(contentsOf: URL(fileURLWithPath: seedFile))
        }
        guard let rawJSONData else { return 0 }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let seededRequests = try decoder.decode([AccountUpsertRequest].self, from: rawJSONData)
        guard !seededRequests.isEmpty else { return 0 }

        let existingAccounts = try await store.listAccounts()
        var existingByKey: [String: StoredAccountRecord] = [:]
        for record in existingAccounts {
            let key = "\(record.brand.rawValue)|\(record.region.rawValue)|\(record.username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
            existingByKey[key] = record
        }

        var count = 0
        for req in seededRequests {
            let key = "\(req.brand.rawValue)|\(req.region.rawValue)|\(req.username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
            let resolvedId = req.id ?? existingByKey[key]?.id ?? UUID()
            let merged = AccountUpsertRequest(
                id: resolvedId,
                brand: req.brand,
                region: req.region,
                username: req.username,
                password: req.password,
                pin: req.pin,
                displayName: req.displayName,
                deviceId: req.deviceId,
                rememberMeToken: req.rememberMeToken
            )
            _ = try await upsertAccount(merged, now: now)
            count += 1
        }
        logger.info("Seeded \(count) automaker account(s) from server configuration")
        return count
    }

    public func loginAccount(id: UUID, now: Date = Date()) async throws -> AccountSummary {
        var record = try await requireAccount(id: id)
        let (token, updatedDeviceId) = try await performLogin(record: record)
        record.credentials.authToken = token
        if let updatedDeviceId {
            record.credentials.deviceId = updatedDeviceId
        }
        let updated = StoredAccountRecord(
            id: record.id,
            brand: record.brand,
            region: record.region,
            username: record.username,
            displayName: record.displayName,
            credentials: record.credentials,
            createdAt: record.createdAt,
            updatedAt: now
        )
        try await store.upsertAccount(updated)
        return try await buildSummary(for: updated)
    }

    // MARK: - MFA Passthrough

    public func sendMFACode(accountId: UUID, request: MFASendRequest) async throws {
        let record = try await requireAccount(id: accountId)
        guard let method = MFAMethod(rawValue: request.method.lowercased()) else {
            throw APIError(message: "Invalid MFA method '\(request.method)' (expected email or sms)", apiName: "BetterBlueServer")
        }
        let provider = self.clientProvider
        let storeRef = self.store
        try await Task { @MainActor in
            let clientConfig = Self.makeClientConfig(for: record, store: storeRef)
            let client = try provider.makeClient(configuration: clientConfig)
            try await client.sendMFACode(xid: request.xid, otpKey: request.otpKey, method: method)
        }.value
    }

    public func verifyMFACode(accountId: UUID, request: MFAVerifyRequest) async throws -> MFAVerifyResponse {
        let record = try await requireAccount(id: accountId)
        let provider = self.clientProvider
        let storeRef = self.store
        let result = try await Task { @MainActor in
            let clientConfig = Self.makeClientConfig(for: record, store: storeRef)
            let client = try provider.makeClient(configuration: clientConfig)
            return try await client.verifyMFACode(xid: request.xid, otpKey: request.otpKey, code: request.code)
        }.value
        return MFAVerifyResponse(rememberMeToken: result.rememberMeToken, sid: result.sid)
    }

    public func completeMFALogin(
        accountId: UUID,
        request: MFACompleteRequest,
        now: Date = Date()
    ) async throws -> AccountSummary {
        var record = try await requireAccount(id: accountId)
        let provider = self.clientProvider
        let storeRef = self.store
        let snapshot = record
        let token = try await Task { @MainActor in
            let clientConfig = Self.makeClientConfig(for: snapshot, store: storeRef)
            let client = try provider.makeClient(configuration: clientConfig)
            return try await client.completeMFALogin(sid: request.sid, rmToken: request.rememberMeToken)
        }.value

        record.credentials.rememberMeToken = request.rememberMeToken
        record.credentials.authToken = token
        let updated = StoredAccountRecord(
            id: record.id,
            brand: record.brand,
            region: record.region,
            username: record.username,
            displayName: record.displayName,
            credentials: record.credentials,
            createdAt: record.createdAt,
            updatedAt: now
        )
        try await store.upsertAccount(updated)
        return try await buildSummary(for: updated)
    }

    // MARK: - Vehicles & Status

    public func listVehicles(refresh: Bool, now: Date = Date()) async throws -> [VehicleSummaryDTO] {
        if refresh {
            let accounts = try await store.listAccounts()
            for account in accounts {
                do {
                    _ = try await refreshVehicles(forAccount: account.id, now: now)
                } catch {
                    logger.warning("Failed refreshing vehicles for account \(account.id.uuidString.prefix(8)): \(error)")
                    if accounts.count == 1 {
                        throw error
                    }
                }
            }
        }
        return try await store.listVehicles()
    }

    public func refreshVehicles(forAccount accountId: UUID, now: Date = Date()) async throws -> [VehicleSummaryDTO] {
        let vehicles = try await withValidSession(accountId: accountId, now: now) { client, token in
            try await client.fetchVehicles(authToken: token)
        }
        for vehicle in vehicles {
            try await store.upsertVehicle(vehicle, accountId: accountId)
        }
        return try await store.listVehicles(accountId: accountId)
    }

    public func fetchVehicleStatus(
        vin: String,
        cached: Bool,
        bypassLocalTTL: Bool = false,
        now: Date = Date()
    ) async throws -> VehicleStatus {
        guard let vehicleSummary = try await store.getVehicle(vin: vin) else {
            throw ServerStoreError.notFound("Vehicle not found: \(vin)")
        }

        // Fast local SQLite cache hit for cheap cached requests within TTL
        if cached,
           !bypassLocalTTL,
           let cachedStatus = vehicleSummary.cachedStatus,
           let cachedAt = vehicleSummary.cachedStatusAt,
           now.timeIntervalSince(cachedAt) < config.statusCacheTTLSeconds {
            return cachedStatus
        }

        let status = try await withValidSession(accountId: vehicleSummary.accountId, now: now) { client, token in
            try await client.fetchVehicleStatus(for: vehicleSummary.vehicle, authToken: token, cached: cached)
        }

        // Guard against automaker cached endpoint returning a strictly older syncDate
        if let existingSync = vehicleSummary.cachedStatus?.syncDate,
           let incomingSync = status.syncDate,
           incomingSync < existingSync,
           let existingStatus = vehicleSummary.cachedStatus {
            logger.info("Ignoring older cached syncDate for \(vin.prefix(8)) (\(incomingSync) < \(existingSync))")
            return existingStatus
        }

        let previousStatus = vehicleSummary.cachedStatus
        try await store.updateVehicleStatus(vin: vin, status: status, wasLivePoll: !cached, now: now)
        if let handler = statusUpdatedHandler {
            Task {
                await handler(vin, previousStatus, status, now)
            }
        }
        return status
    }

    // MARK: - Commands

    public func sendCommand(
        vin: String,
        commandDTO: VehicleCommandDTO,
        now: Date = Date()
    ) async throws -> CommandExecutionResponse {
        guard let vehicleSummary = try await store.getVehicle(vin: vin) else {
            throw ServerStoreError.notFound("Vehicle not found: \(vin)")
        }
        let command = try commandDTO.toVehicleCommand()
        try await withValidSession(accountId: vehicleSummary.accountId, now: now) { client, token in
            try await client.sendCommand(for: vehicleSummary.vehicle, command: command, authToken: token)
        }
        return CommandExecutionResponse(success: true, status: vehicleSummary.cachedStatus)
    }

    // MARK: - EV Trips

    public func fetchEVTripSummary(vin: String, now: Date = Date()) async throws -> [EVTripSummary] {
        guard let vehicleSummary = try await store.getVehicle(vin: vin) else {
            throw ServerStoreError.notFound("Vehicle not found: \(vin)")
        }
        let trips = try await withValidSession(accountId: vehicleSummary.accountId, now: now) { client, token in
            try await client.fetchEVTripSummary(for: vehicleSummary.vehicle, authToken: token)
        }
        return trips ?? []
    }

    public func fetchEVTripInfo(vin: String, date: Date, now: Date = Date()) async throws -> [EVTripInfo] {
        guard let vehicleSummary = try await store.getVehicle(vin: vin) else {
            throw ServerStoreError.notFound("Vehicle not found: \(vin)")
        }
        let trips = try await withValidSession(accountId: vehicleSummary.accountId, now: now) { client, token in
            try await client.fetchEVTripInfo(for: vehicleSummary.vehicle, authToken: token, date: date)
        }
        return trips ?? []
    }

    // MARK: - Surround View

    public func fetchSurroundViewCaptures(vin: String, now: Date = Date()) async throws -> [SurroundViewCaptureDTO] {
        guard let vehicleSummary = try await store.getVehicle(vin: vin) else {
            throw ServerStoreError.notFound("Vehicle not found: \(vin)")
        }
        let captures = try await withValidSession(accountId: vehicleSummary.accountId, now: now) { client, token in
            try await client.fetchSurroundViewCaptures(for: vehicleSummary.vehicle, authToken: token)
        }
        return captures.map(SurroundViewCaptureDTO.init(from:))
    }

    public func requestSurroundViewCapture(vin: String, now: Date = Date()) async throws {
        guard let vehicleSummary = try await store.getVehicle(vin: vin) else {
            throw ServerStoreError.notFound("Vehicle not found: \(vin)")
        }
        try await withValidSession(accountId: vehicleSummary.accountId, now: now) { client, token in
            try await client.requestSurroundViewCapture(for: vehicleSummary.vehicle, authToken: token)
        }
    }

    public func fetchSurroundViewImagery(
        vin: String,
        capture: SurroundViewCaptureDTO,
        now: Date = Date()
    ) async throws -> SurroundViewCaptureDTO {
        guard let vehicleSummary = try await store.getVehicle(vin: vin) else {
            throw ServerStoreError.notFound("Vehicle not found: \(vin)")
        }
        let model = capture.toModel()
        let loaded = try await withValidSession(accountId: vehicleSummary.accountId, now: now) { client, token in
            try await client.fetchSurroundViewImagery(for: model, vehicle: vehicleSummary.vehicle, authToken: token)
        }
        return SurroundViewCaptureDTO(from: loaded)
    }

    // MARK: - Session & Token Lifecycle

    private func withValidSession<T: Sendable>(
        accountId: UUID,
        now: Date,
        operation: @escaping @Sendable @MainActor (any APIClientProtocol, AuthToken) async throws -> T
    ) async throws -> T {
        var record = try await requireAccount(id: accountId)
        var token: AuthToken
        if let existing = record.credentials.authToken, existing.isValid {
            token = existing
        } else {
            let (freshToken, updatedDeviceId) = try await performLogin(record: record)
            token = freshToken
            record.credentials.authToken = freshToken
            if let updatedDeviceId {
                record.credentials.deviceId = updatedDeviceId
            }
            try await persistCredentials(for: record, now: now)
        }

        do {
            return try await runOnMainActor(record: record, token: token, operation: operation)
        } catch let apiError as APIError where apiError.errorType == .invalidCredentials || apiError.errorType == .invalidVehicleSession {
            logger.info("Session expired for account \(accountId.uuidString.prefix(8)); re-authenticating once")
            let (freshToken, updatedDeviceId) = try await performLogin(record: record)
            record.credentials.authToken = freshToken
            if let updatedDeviceId {
                record.credentials.deviceId = updatedDeviceId
            }
            try await persistCredentials(for: record, now: now)
            return try await runOnMainActor(record: record, token: freshToken, operation: operation)
        }
    }

    private func runOnMainActor<T: Sendable>(
        record: StoredAccountRecord,
        token: AuthToken,
        operation: @escaping @Sendable @MainActor (any APIClientProtocol, AuthToken) async throws -> T
    ) async throws -> T {
        let provider = self.clientProvider
        let storeRef = self.store
        return try await Task { @MainActor in
            let config = Self.makeClientConfig(for: record, store: storeRef)
            let client = try provider.makeClient(configuration: config)
            return try await operation(client, token)
        }.value
    }

    private func performLogin(record: StoredAccountRecord) async throws -> (AuthToken, String?) {
        let provider = self.clientProvider
        let storeRef = self.store
        var workingRecord = record

        // Register and persist deviceId BEFORE attempting login() so that if
        // login() throws .requiresMFA (Kia USA / Genesis Canada), subsequent
        // sendMFACode / verifyMFACode / completeMFALogin calls present the
        // exact same deviceId/clientUUID header.
        if workingRecord.credentials.deviceId == nil {
            let initialSnapshot = workingRecord
            let registeredDeviceId: String? = try await Task { @MainActor in
                let config = Self.makeClientConfig(for: initialSnapshot, store: storeRef)
                let client = try provider.makeClient(configuration: config)
                return try await client.registerDevice()
            }.value
            if let registeredDeviceId, !registeredDeviceId.isEmpty {
                workingRecord.credentials.deviceId = registeredDeviceId
                try await store.upsertAccount(workingRecord)
            }
        }

        let snapshot = workingRecord
        let authToken = try await Task { @MainActor in
            let config = Self.makeClientConfig(for: snapshot, store: storeRef)
            let client = try provider.makeClient(configuration: config)
            return try await client.login()
        }.value
        return (authToken, workingRecord.credentials.deviceId)
    }

    private func persistCredentials(for record: StoredAccountRecord, now: Date) async throws {
        let updated = StoredAccountRecord(
            id: record.id,
            brand: record.brand,
            region: record.region,
            username: record.username,
            displayName: record.displayName,
            credentials: record.credentials,
            createdAt: record.createdAt,
            updatedAt: now
        )
        try await store.upsertAccount(updated)
    }

    private func requireAccount(id: UUID) async throws -> StoredAccountRecord {
        guard let record = try await store.getAccount(id: id) else {
            throw ServerStoreError.notFound("Account not found: \(id.uuidString)")
        }
        return record
    }

    private nonisolated static func makeClientConfig(
        for record: StoredAccountRecord,
        store storeRef: SQLiteServerStore
    ) -> APIClientConfiguration {
        let accountId = record.id
        return APIClientConfiguration(
            region: record.region,
            brand: record.brand,
            username: record.username,
            password: record.credentials.password,
            refreshToken: record.credentials.authToken?.refreshToken,
            pin: record.credentials.pin,
            accountId: record.id,
            rememberMeToken: record.credentials.rememberMeToken,
            deviceId: record.credentials.deviceId,
            onRememberMeTokenRotated: { rotatedRMToken in
                Task {
                    if var current = try? await storeRef.getAccount(id: accountId) {
                        current.credentials.rememberMeToken = rotatedRMToken
                        try? await storeRef.upsertAccount(current)
                    }
                }
            },
            onRefreshTokenRotated: { rotatedRefreshToken in
                Task {
                    if var current = try? await storeRef.getAccount(id: accountId),
                       let existingToken = current.credentials.authToken {
                        current.credentials.authToken = AuthToken(
                            accessToken: existingToken.accessToken,
                            refreshToken: rotatedRefreshToken,
                            expiresAt: existingToken.expiresAt
                        )
                        try? await storeRef.upsertAccount(current)
                    }
                }
            }
        )
    }

    private func buildSummary(for record: StoredAccountRecord) async throws -> AccountSummary {
        let count = try await store.vehicleCount(forAccount: record.id)
        let provider = self.clientProvider
        let storeRef = self.store
        let features: [OptionalAPIFeature] = await MainActor.run {
            let config = Self.makeClientConfig(for: record, store: storeRef)
            return (try? provider.makeClient(configuration: config).optionalFeaturesSupported()) ?? []
        }
        return AccountSummary(
            id: record.id,
            brand: record.brand,
            region: record.region,
            username: record.username,
            displayName: record.displayName,
            hasValidSession: record.credentials.authToken?.isValid == true,
            vehicleCount: count,
            optionalFeatures: features,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt
        )
    }
}
