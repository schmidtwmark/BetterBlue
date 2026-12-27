//
//  Account.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 9/6/25.
//

import BetterBlueKit
import Foundation
import SwiftData

@Model
class BBAccount {
    var id: UUID = UUID()
    var username: String = ""
    var password: String = ""
    var refreshToken: String = ""
    var pin: String = ""
    var brand: String = "" // Store as string, convert to/from Brand enum
    var region: String = "" // Store as string, convert to/from Region enum
    var dateCreated: Date = Date()
    var rememberMeToken: String?
    var serializedAuthToken: String?
    var deviceId: String?
    /// Timestamp of the most recent successful `fetchVehicles` call.
    /// Used by `fetchAndUpdateVehicleStatus` to decide whether the
    /// vehicle list (model name, fuelType, generation, vehicleKey,
    /// odometer) is stale enough to refetch alongside the next status
    /// request. Nil means it's never been fetched on this device.
    var lastVehiclesFetch: Date?
    /// Optional self-hosted `BetterBlueServer` base URL bound to this account.
    /// Non-secret metadata synced across the user's devices via CloudKit;
    /// each device stores its own Bearer token and encryption key in Shared Keychain.
    var selfHostedServerURL: String?

    @Relationship(deleteRule: .cascade) var vehicles: [BBVehicle]? = []

    var safeVehicles: [BBVehicle] {
        vehicles ?? []
    }

    @Transient
    private var api: (any APIClientProtocol)?
    @Transient
    private var cachedAuthToken: AuthToken?
    @Transient
    private var activeInitializeTask: Task<Void, any Error>?
    @Transient
    private var activeReauthTask: Task<Void, any Error>?
    /// The MFA challenge the last `login()` raised, until it's verified.
    /// While it's set, the stored token is the dead session that forced
    /// that login, so every request entry point goes through `initialize`
    /// (which rethrows the challenge) instead of sending the token. An
    /// automatic refresh swallows the challenge from its best-effort
    /// vehicle-list step; without the check, its status step then sent the
    /// dead token and the user saw the backend's rejection (Hyundai
    /// Canada's generic 7406) rather than "Tap to verify".
    @Transient
    private var pendingMFAError: APIError?

    /// Auth token with automatic persistence. Reads from cache first, then deserializes from storage.
    /// When set, automatically serializes to storage.
    private var authToken: AuthToken? {
        get {
            if let cached = cachedAuthToken {
                return cached
            }
            // Try to deserialize from persisted storage
            guard let serialized = serializedAuthToken,
                  let data = serialized.data(using: .utf8),
                  let token = try? JSONDecoder().decode(AuthToken.self, from: data) else {
                return nil
            }
            cachedAuthToken = token
            return token
        }
        set {
            cachedAuthToken = newValue
            if let token = newValue,
               let data = try? JSONEncoder().encode(token),
               let serialized = String(data: data, encoding: .utf8) {
                serializedAuthToken = serialized
            } else {
                serializedAuthToken = nil
            }
        }
    }

    init(username: String, password: String, refreshToken: String, pin: String, brand: Brand, region: Region) {
        id = UUID()
        self.username = username
        self.password = password
        self.refreshToken = refreshToken
        self.pin = pin
        self.brand = brand.rawValue
        self.region = region.rawValue
        dateCreated = Date()
    }

    // Computed properties to convert to existing types
    var brandEnum: Brand {
        Brand(rawValue: brand) ?? .hyundai
    }

    var regionEnum: Region {
        Region(rawValue: region) ?? .usa
    }

    /// Normalized self-hosted server URL when this real account is bound to a server.
    var normalizedSelfHostedServerURL: String? {
        guard brandEnum != .fake, let raw = selfHostedServerURL else { return nil }
        let normalized = SelfHostedConfig.normalizeURL(raw)
        return normalized.isEmpty ? nil : normalized
    }

    /// Active self-hosted server URL when this account is bound to a server
    /// AND this device is currently paired with it.
    var activeSelfHostedServerURL: String? {
        guard let url = normalizedSelfHostedServerURL, SelfHostedConfig.isPaired(serverURL: url) else {
            return nil
        }
        return url
    }

    /// True when this account was linked to a self-hosted server on another device
    /// (via iCloud) and this device has not paired with that server yet.
    var needsSelfHostedPairingOnThisDevice: Bool {
        guard let url = normalizedSelfHostedServerURL else { return false }
        return !SelfHostedConfig.isPaired(serverURL: url)
    }

    /// The login behind this account. Two accounts with the same key sign
    /// in as the same user and see the same cars, so a second one is a
    /// duplicate (see `cleanupDuplicateAccounts`).
    var loginKey: String {
        Self.loginKey(brand: brandEnum, region: regionEnum, username: username)
    }

    static func loginKey(brand: Brand, region: Region, username: String) -> String {
        let normalized = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(brand.rawValue)|\(region.rawValue)|\(normalized)"
    }

}

// MARK: - API Client Management

extension BBAccount {
    @MainActor
    func initialize(modelContext: ModelContext) async throws {
        try await initialize(modelContext: modelContext, deviceType: nil)
    }

    @MainActor
    func initialize(modelContext: ModelContext, deviceType: DeviceType?) async throws {
        // Coalesce concurrent initializations when no specific deviceType override
        // is requested so parallel refreshes don't race on login/registerDevice.
        if deviceType == nil, let existingTask = activeInitializeTask {
            try await existingTask.value
            return
        }

        let task = Task<Void, any Error> { @MainActor in
            try await performInitialize(modelContext: modelContext, deviceType: deviceType)
        }
        if deviceType == nil {
            activeInitializeTask = task
        }
        defer {
            if deviceType == nil {
                activeInitializeTask = nil
            }
        }
        try await task.value
    }

    @MainActor
    private func performInitialize(modelContext: ModelContext, deviceType: DeviceType?) async throws {
        // If MFA is pending, throw that error instead of trying to use a stale token
        if let mfaError = pendingMFAError {
            BBLogger.info(.auth, "BBAccount: MFA is pending, re-throwing MFA error")
            throw mfaError
        }

        // If a specific device type is requested, always reinitialize the API client
        if api == nil || deviceType != nil {
            HTTPLogSinkManager.shared.configureIfNeeded(with: modelContext.container)
            let logSink = if let deviceType {
                HTTPLogSinkManager.shared.createLogSink(for: deviceType)
            } else {
                HTTPLogSinkManager.shared.createLogSink()
            }

            // Capture only the container (not the caller's ModelContext) to avoid
            // a ModelContext <-> BBAccount retain cycle across per-wakeup contexts.
            let accountId = id
            let container = modelContext.container
            let onRotate: @MainActor @Sendable (String) -> Void = { newToken in
                let context = ModelContext(container)
                let descriptor = FetchDescriptor<BBAccount>(
                    predicate: #Predicate { $0.id == accountId }
                )
                guard let account = try? context.fetch(descriptor).first else {
                    BBLogger.warning(
                        .auth,
                        "BBAccount: rmToken rotated but matching account not found"
                    )
                    return
                }
                guard account.rememberMeToken != newToken else { return }
                account.rememberMeToken = newToken
                do {
                    try context.save()
                    BBLogger.info(.auth, "BBAccount: persisted rotated rmToken")
                } catch {
                    BBLogger.error(.auth, "BBAccount: failed to save rotated rmToken: \(error)")
                }
            }

            let configuration = APIClientFactoryConfiguration(
                region: regionEnum,
                brand: brandEnum,
                username: username,
                password: password,
                refreshToken: refreshToken.isEmpty ? nil : refreshToken,
                pin: pin,
                accountId: id,
                modelContext: modelContext,
                logSink: logSink,
                rememberMeToken: rememberMeToken,
                deviceId: deviceId,
                selfHostedServerURL: activeSelfHostedServerURL,
                onRememberMeTokenRotated: onRotate,
                onRefreshTokenRotated: refreshTokenRotationHandler(container: container)
            )
            api = try createAPIClient(configuration: configuration)
        }

        // Check if we have a valid persisted token
        if let existingToken = authToken, existingToken.isValid {
            BBLogger.info(.auth, "BBAccount: Using persisted auth token (expires: \(existingToken.expiresAt))")
            return
        }

        // Token is nil or expired, need to login
        BBLogger.info(.auth, "BBAccount: No valid token, performing login...")
        do {
            guard let api else {
                throw APIError(message: "API client not initialized")
            }
            // Generate a stable device ID (UUID) or do region/brand specific implementation
            // default UUID
            // -> api.configuration is updated with new id
            if deviceId == nil {
                deviceId = try await api.registerDevice()
                // Flush immediately rather than waiting on SwiftData's
                // autosave. The device id is what an MFA-gated backend
                // recognizes on the next login; losing it (app killed before
                // an autosave landed) means the next launch looks like a new
                // device and challenges for MFA again (BetterBlue#95).
                try? modelContext.save()
            }

            authToken = try await recordTelemetryOperation(.login) {
                try await api.login()
            }

            // persist refresh token in Account (can be used for login when token expired)
            if let token = authToken, !token.refreshToken.isEmpty {
                refreshToken = token.refreshToken
            }

            // Clear any pending MFA error on successful login
            pendingMFAError = nil
            try? modelContext.save()
        } catch let error as APIError where error.errorType == .requiresMFA {
            // Store MFA error so other parallel operations know MFA is required
            pendingMFAError = error
            throw error
        }
    }

    @MainActor
    private func refreshTokenRotationHandler(container: ModelContainer) -> @MainActor @Sendable (String) -> Void {
        let accountID = id
        return { [weak self] token in
            guard !token.isEmpty else { return }
            do {
                if let account = self, let context = account.modelContext {
                    guard !account.isDeleted else { return }
                    guard account.refreshToken != token else { return }
                    account.refreshToken = token
                    try context.save()
                } else if let account = self, account.modelContext == nil {
                    // Account creation and credential checks run before SwiftData insertion.
                    account.refreshToken = token
                } else {
                    // Kit can finish a rotation after its caller has been cancelled.
                    let context = ModelContext(container)
                    let descriptor = FetchDescriptor<BBAccount>(predicate: #Predicate { $0.id == accountID })
                    guard let account = try context.fetch(descriptor).first else { return }
                    guard account.refreshToken != token else { return }
                    account.refreshToken = token
                    try context.save()
                }
            } catch {
                BBLogger.error(.auth, "BBAccount: failed to save rotated refresh token: \(error)")
            }
        }
    }

    /// Clears the cached session and forces a fresh login. Use when the
    /// server-side session has gone stale but the locally-stored token
    /// hasn't expired yet, so the app keeps failing with no way to recover
    /// short of deleting the account (BetterBlue#71).
    ///
    /// This is a FULL reset: the remember-me token and device id are
    /// dropped too. They're session artifacts the backends regenerate on a
    /// clean login — and a stale rotated rmToken (Kia US) or device
    /// registration is exactly what made "Reset Session" insufficient for
    /// an expired session (BetterBlue#84). Credentials and the refresh
    /// token (the EU accounts' long-lived credential) are preserved.
    @MainActor
    func resetSession(modelContext: ModelContext) async throws {
        BBLogger.info(.auth, "BBAccount: resetting session")
        authToken = nil
        api = nil
        pendingMFAError = nil
        rememberMeToken = nil
        deviceId = nil
        do {
            try modelContext.save()
        } catch {
            BBLogger.error(.auth, "BBAccount: failed to save after session reset: \(error)")
        }
        // Re-create the client and perform a fresh login.
        try await initialize(modelContext: modelContext)
    }

    /// Drops the in-memory API client and cached token without touching
    /// stored credentials or deviceId (used when switching between Direct
    /// and Self-Hosted Server modes).
    @MainActor
    func invalidateCachedClient() {
        api = nil
        authToken = nil
        pendingMFAError = nil
    }

    @MainActor
    func sendMFA(otpKey: String, xid: String, method: MFAMethod = .sms) async throws {
        BBLogger.info(.mfa, "BBAccount: sendMFA requested")

        // Don't re-initialize during MFA flow - that would trigger a new login and reset the otpKey
        // The API should already be initialized from the initial login attempt that triggered MFA
        let actualApi: any APIClientProtocol = if let cached = api as? CachedAPIClient {
            cached.underlyingClient
        } else if let api {
            api
        } else {
            BBLogger.error(.api, "BBAccount: API not initialized during MFA request")
            throw APIError(message: "API not initialized. Please try logging in again.", apiName: "BBAccount")
        }

        BBLogger.info(.mfa, "BBAccount: Using API type: \(type(of: actualApi))")
        guard actualApi.supportsMFA() else {
            BBLogger.error(.api, "BBAccount: MFA not supported for this API")
            throw APIError(message: "MFA not supported for this brand", apiName: "BBAccount")
        }
        try await recordTelemetryOperation(.mfa) {
            try await actualApi.sendMFACode(xid: xid, otpKey: otpKey, method: method)
        }
    }

    @MainActor
    func verifyMFA(otpKey: String, xid: String, otp: String) async throws {
        // Don't re-initialize during MFA flow - that would trigger a new login and reset the otpKey
        // The API should already be initialized from the initial login attempt that triggered MFA
        let actualApi: any APIClientProtocol = if let cached = api as? CachedAPIClient {
            cached.underlyingClient
        } else if let api {
            api
        } else {
            throw APIError(message: "API not initialized. Please try logging in again.", apiName: "BBAccount")
        }

        guard actualApi.supportsMFA() else {
            throw APIError(message: "MFA not supported for this brand", apiName: "BBAccount")
        }

        // Step 1 & 2: Verify OTP and complete MFA login
        let (newRememberMeToken, finalAuthToken): (String, AuthToken) = try await recordTelemetryOperation(.mfa) {
            let (rmToken, verifyOTPSid) = try await actualApi.verifyMFACode(xid: xid, otpKey: otpKey, code: otp)
            let token = try await actualApi.completeMFALogin(sid: verifyOTPSid, rmToken: rmToken)
            return (rmToken, token)
        }
        self.rememberMeToken = newRememberMeToken
        self.authToken = finalAuthToken
        if !finalAuthToken.refreshToken.isEmpty {
            self.refreshToken = finalAuthToken.refreshToken
        }
        // Clear pending MFA error now that MFA is complete
        self.pendingMFAError = nil

        // Persist the just-earned session immediately. Everything the next
        // launch needs to avoid re-challenging — the remember-me token, the
        // serialized auth token, and the device id the backend just accepted
        // — lives on this model, and waiting for an autosave risks losing it
        // if the app is killed after the user dismisses the MFA sheet
        // (BetterBlue#95).
        if let modelContext = self.modelContext {
            do {
                try modelContext.save()
            } catch {
                BBLogger.error(.auth, "BBAccount: failed to persist session after MFA: \(error)")
            }
        }

        BBLogger.info(.api, "BBAccount: MFA complete")
    }

    /// Determines if an error should trigger a full re-authentication.
    ///
    /// Only errors that genuinely indicate the session is no longer
    /// valid should clear the auth token and trigger a fresh `login()`
    /// (which on Kia means another `authUser` call, and after enough
    /// of those Kia's anti-fraud logic challenges the rmToken and
    /// forces MFA again). Transient failures — server errors,
    /// concurrent-request rejections, network blips — are surfaced to
    /// the caller without touching the session.
    private func shouldReauthenticate(for error: APIError) -> Bool {
        switch error.errorType {
        case .invalidCredentials,
             .invalidVehicleSession,
             .failedRetryLogin,
             .kiaInvalidRequest:
            return true
        case .requiresMFA,
             .invalidPin,
             .serverError,
             .concurrentRequest,
             .regionNotSupported,
             .featureNotSupported,
             .statusVerificationTimeout,
             .general:
            return false
        }
    }

    @MainActor
    private func handleAPIError(_ error: APIError, modelContext: ModelContext) async throws {
        // Coalesce concurrent re-authentications so parallel failures don't
        // destroy each other's newly created API client or trigger duplicate logins.
        if let existingReauth = activeReauthTask {
            try await existingReauth.value
            return
        }

        let task = Task<Void, any Error> { @MainActor in
            // A request that went out before a parallel login hit an MFA
            // challenge. Surface the challenge instead of re-initializing:
            // dropping `api` would discard the client holding the challenge's
            // state, and verifying would then fail with "API not initialized".
            if let pendingMFAError {
                throw pendingMFAError
            }

            BBLogger.info(.api, "BBAccount: API error (\(error.errorType)) detected, performing full re-initialization...")

            clearAPICache()
            self.api = nil
            self.authToken = nil

            // Deliberately KEEP `deviceId` and `rememberMeToken` here (BetterBlue#95).
            try await initialize(modelContext: modelContext)

            guard let api, let authToken else {
                throw APIError.failedRetryLogin()
            }
            let fetchedVehicles = try await api.fetchVehicles(authToken: authToken)
            updateVehicles(vehicles: fetchedVehicles)

            BBLogger.info(.api, "BBAccount: Re-initialization complete")
        }
        activeReauthTask = task
        defer { activeReauthTask = nil }
        try await task.value
    }

    @MainActor
    private func ensureAuthenticated(modelContext: ModelContext) async throws -> (any APIClientProtocol, AuthToken) {
        if pendingMFAError == nil, let api, let authToken, authToken.isValid {
            return (api, authToken)
        }
        try await initialize(modelContext: modelContext)
        guard let api, let authToken else {
            throw APIError.failedRetryLogin()
        }
        return (api, authToken)
    }

    @MainActor
    func clearAPICache() {
        if let cachedClient = api as? CachedAPIClient {
            cachedClient.clearCache()
        }
    }

    @MainActor
    var cacheStatistics: CacheStatistics? {
        (api as? CachedAPIClient)?.cacheStatistics
    }
}

// MARK: - Vehicle Data Management

extension BBAccount {
    @MainActor
    func loadVehicles(modelContext: ModelContext) async throws {
        let (api, authToken) = try await ensureAuthenticated(modelContext: modelContext)

        try await recordTelemetryOperation(.fetchVehicles) {
            do {
                let fetchedVehicles = try await api.fetchVehicles(authToken: authToken)
                updateVehicles(vehicles: fetchedVehicles)
            } catch let error as APIError where shouldReauthenticate(for: error) {
                // `handleAPIError` already re-authenticates, fetches vehicles, and calls `updateVehicles`.
                try await handleAPIError(error, modelContext: modelContext)
            }
        }
    }

    /// Fetches a vehicle's status.
    /// - Parameter cached: pass `false` when the user explicitly asked for
    ///   fresh data (manual sync, post-command verification). Defaults to
    ///   `true` for background/widget reads so we don't repeatedly wake the
    ///   vehicle modem.
    @MainActor
    func fetchVehicleStatus(
        for bbVehicle: BBVehicle,
        modelContext: ModelContext,
        cached: Bool = true,
        allowVehicleKeyRefresh: Bool = true,
        updateLiveActivity: Bool = true
    ) async throws -> VehicleStatus {
        guard bbVehicle.isLive else { throw CancellationError() }
        let (api, authToken) = try await ensureAuthenticated(modelContext: modelContext)
        guard bbVehicle.isLive else { throw CancellationError() }

        // For Kia vehicles, ensure vehicleKey is populated by refreshing once if needed
        if allowVehicleKeyRefresh && brandEnum == .kia && regionEnum == .usa && bbVehicle.vehicleKey == nil {
            BBLogger.debug(.api, "BBAccount: Kia vehicle missing vehicleKey, fetching fresh data...")
            try await loadVehicles(modelContext: modelContext)
            return try await fetchVehicleStatus(
                for: bbVehicle,
                modelContext: modelContext,
                cached: cached,
                allowVehicleKeyRefresh: false,
                updateLiveActivity: updateLiveActivity
            )
        }

        let vehicle = try bbVehicle.liveVehicle()
        let status: VehicleStatus = try await recordTelemetryOperation(.fetchStatus, vehicle: bbVehicle) {
            do {
                return try await api.fetchVehicleStatus(for: vehicle, authToken: authToken, cached: cached)
            } catch let error as APIError where shouldReauthenticate(for: error) {
                try await handleAPIError(error, modelContext: modelContext)
                guard let api = self.api, let authToken = self.authToken else {
                    throw APIError.failedRetryLogin()
                }
                // Re-snapshot vehicle after handleAPIError refreshed vehicleKey/metadata.
                let refreshedVehicle = try bbVehicle.liveVehicle()
                return try await api.fetchVehicleStatus(for: refreshedVehicle, authToken: authToken, cached: cached)
            }
        }
        guard bbVehicle.isLive else { throw CancellationError() }
        if updateLiveActivity {
            LiveActivityManager.shared.updateActivity(for: bbVehicle, status: status, modelContext: modelContext)
        }
        return status
    }

    /// Maximum age of the cached vehicle list before
    /// `fetchAndUpdateVehicleStatus` will re-fetch vehicles alongside
    /// the requested status. Two hours covers the day-to-day staleness
    /// (model name, fuelType, generation, vehicleKey, odometer) without
    /// adding meaningful traffic — vehicle metadata barely changes.
    static let vehicleListMaxAge: TimeInterval = 2 * 3600

    @MainActor
    func fetchAndUpdateVehicleStatus(
        for vehicle: BBVehicle,
        modelContext: ModelContext,
        cached: Bool = true,
        forceVehicleListRefresh: Bool = false
    ) async throws {
        // Decide whether to also refresh the vehicle list. Manual user
        // refreshes always do (`forceVehicleListRefresh: true`). Background
        // / widget reads only do when the list is older than the threshold.
        let isStale: Bool = {
            guard let last = lastVehiclesFetch else { return true }
            return Date().timeIntervalSince(last) > Self.vehicleListMaxAge
        }()

        if forceVehicleListRefresh || isStale {
            do {
                BBLogger.info(
                    .api,
                    "BBAccount: refreshing vehicle list before status (force=\(forceVehicleListRefresh), stale=\(isStale))"
                )
                try await loadVehicles(modelContext: modelContext)
            } catch {
                if forceVehicleListRefresh {
                    // The user explicitly asked for fresh data — don't
                    // silently skip past a list-fetch failure.
                    throw error
                } else {
                    // Best-effort on automatic paths: log and proceed
                    // with a stale list so the user still gets a status
                    // update from the periodic poll.
                    BBLogger.warning(
                        .api,
                        "BBAccount: vehicle list refresh failed during background poll, falling back to cached list: \(error)"
                    )
                }
            }
        }

        let status = try await fetchVehicleStatus(for: vehicle, modelContext: modelContext, cached: cached)
        guard vehicle.isLive else { throw CancellationError() }
        // Don't let a stale cached OEM snapshot (e.g. Hyundai US's cached endpoint
        // stuck on a months-old reading) overwrite a newer live reading already
        // stored on the vehicle.
        if cached,
           let incomingSync = status.syncDate,
           let existingSync = vehicle.syncDate,
           incomingSync < existingSync {
            BBLogger.warning(
                .api,
                "BBAccount: Ignoring older cached status for \(vehicle.vin) (incoming syncDate \(incomingSync) < existing \(existingSync))"
            )
            return
        }
        vehicle.updateStatus(with: status)
        // Manually-created ModelContexts (App Intents, widgets, background
        // wakeups) have autosave disabled by default — persist the updated
        // status/odometer immediately so subsequent Shortcut steps and widget
        // reads see fresh data instead of dropping the writes on context
        // deallocation (BetterBlue#128).
        do {
            try modelContext.save()
        } catch {
            BBLogger.error(.api, "BBAccount: Failed to save updated vehicle status: \(error)")
        }
    }

    @MainActor
    func updateVehicles(vehicles: [Vehicle]) {
        guard let modelContext else {
            BBLogger.error(.api, "BBAccount: Model context not available for updating vehicles")
            return
        }

        // Guard against a transient empty API response wiping every stored
        // vehicle (and cascade-deleting all custom names and climate presets).
        if vehicles.isEmpty && !safeVehicles.isEmpty {
            BBLogger.warning(
                .api,
                "BBAccount: API returned 0 vehicles while \(safeVehicles.count) exist locally — preserving local vehicles"
            )
            return
        }

        // Create a map of existing BBVehicles by VIN for quick lookup
        var existingVehicleMap: [String: BBVehicle] = [:]
        var maxSortOrder = 0

        for bbVehicle in safeVehicles {
            existingVehicleMap[bbVehicle.vin] = bbVehicle
            maxSortOrder = max(maxSortOrder, bbVehicle.sortOrder)
        }

        // Track which vehicles we've processed
        var processedVINs = Set<String>()

        // First pass: Update existing vehicles and insert new ones
        for (index, vehicle) in vehicles.enumerated() {
            processedVINs.insert(vehicle.vin)

            if let existingBBVehicle = existingVehicleMap[vehicle.vin] {
                // Update existing vehicle's core data (but preserve UI state like custom names, etc.)
                existingBBVehicle.regId = vehicle.regId
                existingBBVehicle.model = vehicle.model
                existingBBVehicle.fuelType = vehicle.fuelType
                existingBBVehicle.generation = vehicle.generation
                // Not every region's vehicle list reports an odometer
                // (Hyundai Canada's never does — it comes from the status
                // refresh instead). A zero here means "not reported", so
                // keep the stored reading rather than resetting it.
                if vehicle.odometer.length > 0 {
                    existingBBVehicle.odometer = vehicle.odometer
                }
                existingBBVehicle.modelYear = vehicle.modelYear
                existingBBVehicle.vehicleKey = vehicle.vehicleKey
                existingBBVehicle.maybeMarketOptions = vehicle.marketOptions
            } else {
                // Create new vehicle; setting `bbVehicle.account = self`
                // updates the inverse `self.vehicles` relationship automatically.
                let bbVehicle = BBVehicle(from: vehicle)
                bbVehicle.sortOrder = maxSortOrder + index + 1
                modelContext.insert(bbVehicle)
                bbVehicle.account = self
            }
        }

        // Second pass: Remove vehicles that no longer exist
        for bbVehicle in safeVehicles.reversed() where !processedVINs.contains(bbVehicle.vin) {
            modelContext.delete(bbVehicle)
        }

        // Mark the list as fresh — drives the staleness check in
        // `fetchAndUpdateVehicleStatus(forceVehicleListRefresh:)`.
        lastVehiclesFetch = Date()

        do {
            try modelContext.save()
        } catch {
            BBLogger.error(.api, "BBAccount: Failed to update vehicles in SwiftData: \(error)")
        }
    }
}

// MARK: - Vehicle Commands

extension BBAccount {
    /// Whether a failed command may be re-sent after re-authenticating.
    ///
    /// Commands change vehicle state, so a blind retry can act on the car
    /// twice. Only retry when the error proves the backend rejected the
    /// request before it reached the vehicle — an authentication failure.
    /// `kiaInvalidRequest` is deliberately excluded: it is a generic
    /// "request rejected" that Kia's anti-fraud layer can return *after*
    /// accepting a command, so retrying it risks a second lock/unlock.
    private func shouldRetryCommand(after error: APIError) -> Bool {
        switch error.errorType {
        case .invalidCredentials, .invalidVehicleSession, .failedRetryLogin:
            return true
        default:
            return false
        }
    }

    @MainActor
    func sendCommand(
        for bbVehicle: BBVehicle,
        command: VehicleCommand,
        modelContext: ModelContext,
        climatePresetName: String? = nil,
        climatePresetIcon: String? = nil,
        allowAuthRetry: Bool = true
    ) async throws {
        guard bbVehicle.isLive else { throw CancellationError() }
        guard pendingMFAError == nil, let api, let authToken, authToken.isValid else {
            try await initialize(modelContext: modelContext)
            // Re-entering with a freshly-initialized session: a subsequent auth
            // failure is genuine, so don't let this path stack another retry on
            // top of the one below (a bad session could otherwise turn a single
            // tap into several commands at the car).
            return try await sendCommand(
                for: bbVehicle,
                command: command,
                modelContext: modelContext,
                climatePresetName: climatePresetName,
                climatePresetIcon: climatePresetIcon,
                allowAuthRetry: false
            )
        }

        // For Kia vehicles, ensure vehicleKey is populated by refreshing if needed
        if brandEnum == .kia && regionEnum == .usa && bbVehicle.vehicleKey == nil {
            BBLogger.debug(.api, "BBAccount: Kia vehicle missing vehicleKey, fetching fresh data...")
            let fetchedVehicles = try await api.fetchVehicles(authToken: authToken)

            guard bbVehicle.isLive else { throw CancellationError() }
            guard let matchingVehicle = fetchedVehicles.first(where: { $0.vin == bbVehicle.vin }) else {
                throw APIError.logError("Vehicle not found in fetched data", apiName: "BBAccount")
            }

            bbVehicle.vehicleKey = matchingVehicle.vehicleKey
            BBLogger.debug(.api, "BBAccount: Updated vehicleKey for VIN: \(bbVehicle.vin)")
        }

        let vehicle = try bbVehicle.liveVehicle()
        try await recordTelemetryOperation(AppTelemetryOperation.from(command: command), vehicle: bbVehicle) {
            do {
                try await api.sendCommand(for: vehicle, command: command, authToken: authToken)
            } catch let error as APIError where allowAuthRetry && shouldRetryCommand(after: error) {
                BBLogger.info(.api, "BBAccount: command rejected (\(error.errorType)), re-authenticating and retrying once")
                try await handleAPIError(error, modelContext: modelContext)
                guard let api = self.api, let authToken = self.authToken else {
                    throw APIError.failedRetryLogin()
                }
                let refreshedVehicle = try bbVehicle.liveVehicle()
                try await api.sendCommand(for: refreshedVehicle, command: command, authToken: authToken)
            }
        }

        // Command Live Activity lifecycles are managed by each command caller
        // (`PersistentVehicleSheet`, `VehicleAppIntents`) via `beginCommandProgress`
        // and `handOffCommandConfirmationToServer` / `finishCommandProgress` so
        // pending commands show progress first and never get clobbered by a
        // premature running state before the vehicle confirms.
    }

    @MainActor
    func lockVehicle(_ vehicle: BBVehicle, modelContext: ModelContext) async throws {
        try await sendCommand(for: vehicle, command: .lock, modelContext: modelContext)
    }

    @MainActor
    func unlockVehicle(_ vehicle: BBVehicle, modelContext: ModelContext) async throws {
        try await sendCommand(for: vehicle, command: .unlock, modelContext: modelContext)
    }

    @MainActor
    func startClimate(
        _ vehicle: BBVehicle,
        options: ClimateOptions? = nil,
        modelContext: ModelContext,
        presetName: String? = nil,
        presetIcon: String? = nil
    ) async throws {
        var resolvedPresetName = presetName
        var resolvedPresetIcon = presetIcon
        let climateOptions: ClimateOptions

        if let options {
            climateOptions = options
        } else {
            // Use vehicle's climate presets: selected preset first, then first available preset, then default
            if let selectedPreset = vehicle.safeClimatePresets.first(where: { $0.isSelected }) {
                climateOptions = selectedPreset.climateOptions
                resolvedPresetName = resolvedPresetName ?? selectedPreset.name
                resolvedPresetIcon = resolvedPresetIcon ?? selectedPreset.iconName
            } else if let firstPreset = vehicle.safeClimatePresets.first {
                climateOptions = firstPreset.climateOptions
                resolvedPresetName = resolvedPresetName ?? firstPreset.name
                resolvedPresetIcon = resolvedPresetIcon ?? firstPreset.iconName
            } else {
                climateOptions = ClimateOptions(preferredUnits: AppSettings.liveTemperatureUnit())
            }
        }

        try await sendCommand(
            for: vehicle,
            command: .startClimate(climateOptions),
            modelContext: modelContext,
            climatePresetName: resolvedPresetName,
            climatePresetIcon: resolvedPresetIcon
        )
    }

    @MainActor
    func stopClimate(_ vehicle: BBVehicle, modelContext: ModelContext) async throws {
        try await sendCommand(for: vehicle, command: .stopClimate, modelContext: modelContext)
    }

    @MainActor
    func startCharge(_ vehicle: BBVehicle, modelContext: ModelContext) async throws {
        try await sendCommand(for: vehicle, command: .startCharge, modelContext: modelContext)
    }

    @MainActor
    func stopCharge(_ vehicle: BBVehicle, modelContext: ModelContext) async throws {
        try await sendCommand(for: vehicle, command: .stopCharge, modelContext: modelContext)
    }

    @MainActor
    func setTargetSOC(_ vehicle: BBVehicle, acLevel: Int, dcLevel: Int, modelContext: ModelContext) async throws {
        try await sendCommand(
            for: vehicle,
            command: .setTargetSOC(acLevel: acLevel, dcLevel: dcLevel),
            modelContext: modelContext
        )
    }

    /// Sets when the vehicle's off-peak charging starts and stops. The
    /// rest of its schedule stays as the vehicle has it.
    @MainActor
    func setOffPeakHours(
        _ vehicle: BBVehicle,
        window: ChargingSchedule.OffPeakWindow,
        modelContext: ModelContext
    ) async throws {
        try await sendCommand(
            for: vehicle,
            command: .setChargingSchedule(window),
            modelContext: modelContext
        )
    }
}

// MARK: - EV Trip Details

extension BBAccount {
    /// Fetches EV trip summaries for a vehicle. Returns nil if the API doesn't support this feature.
    @MainActor
    func fetchEVTripSummary(for bbVehicle: BBVehicle, modelContext: ModelContext) async throws -> [EVTripSummary]? {
        let (api, authToken) = try await ensureAuthenticated(modelContext: modelContext)
        let vehicle = try bbVehicle.liveVehicle()

        return try await recordTelemetryOperation(.trips, vehicle: bbVehicle) {
            do {
                return try await api.fetchEVTripSummary(for: vehicle, authToken: authToken)
            } catch let error as APIError where shouldReauthenticate(for: error) {
                try await handleAPIError(error, modelContext: modelContext)
                guard let api = self.api, let authToken = self.authToken else {
                    throw APIError.failedRetryLogin()
                }
                let refreshedVehicle = try bbVehicle.liveVehicle()
                return try await api.fetchEVTripSummary(for: refreshedVehicle, authToken: authToken)
            }
        }
    }

    /// Fetches per-trip details for a specific day. Returns nil if the API
    /// doesn't support this feature (only Hyundai Europe today).
    @MainActor
    func fetchEVTripInfo(for bbVehicle: BBVehicle, date: Date, modelContext: ModelContext) async throws -> [EVTripInfo]? {
        let (api, authToken) = try await ensureAuthenticated(modelContext: modelContext)
        let vehicle = try bbVehicle.liveVehicle()

        return try await recordTelemetryOperation(.trips, vehicle: bbVehicle) {
            do {
                return try await api.fetchEVTripInfo(for: vehicle, authToken: authToken, date: date)
            } catch let error as APIError where shouldReauthenticate(for: error) {
                try await handleAPIError(error, modelContext: modelContext)
                guard let api = self.api, let authToken = self.authToken else {
                    throw APIError.failedRetryLogin()
                }
                let refreshedVehicle = try bbVehicle.liveVehicle()
                return try await api.fetchEVTripInfo(for: refreshedVehicle, authToken: authToken, date: date)
            }
        }
    }

    /// The trip-history capabilities of the account's API. Delegates to the
    /// client (like `supportsMFA`) so new brand support in BetterBlueKit
    /// lights up without app changes. Empty until the client is initialized;
    /// the UI re-evaluates once startup init completes.
    @MainActor
    var supportedEVTripTypes: [EVTripType] {
        api?.supportedEVTripTypes() ?? []
    }
}

// MARK: - Surround View

extension BBAccount {
    /// Asks the vehicle to take a fresh surround-view capture. Returns
    /// once the request is accepted — the vehicle then wakes its
    /// cameras, shoots, and uploads, which takes a few minutes.
    @MainActor
    func requestSurroundViewCapture(for bbVehicle: BBVehicle, modelContext: ModelContext) async throws {
        let (api, authToken) = try await ensureAuthenticated(modelContext: modelContext)
        let vehicle = try bbVehicle.liveVehicle()

        try await recordTelemetryOperation(.surroundView, vehicle: bbVehicle) {
            do {
                try await api.requestSurroundViewCapture(for: vehicle, authToken: authToken)
            } catch let error as APIError where shouldReauthenticate(for: error) {
                try await handleAPIError(error, modelContext: modelContext)
                guard let api = self.api, let authToken = self.authToken else {
                    throw APIError.failedRetryLogin()
                }
                let refreshedVehicle = try bbVehicle.liveVehicle()
                try await api.requestSurroundViewCapture(for: refreshedVehicle, authToken: authToken)
            }
        }
    }

    /// The captures the server is holding for a vehicle, newest first.
    /// Never triggers a new capture.
    @MainActor
    func fetchSurroundViewCaptures(
        for bbVehicle: BBVehicle,
        modelContext: ModelContext
    ) async throws -> [SurroundViewCapture] {
        let (api, authToken) = try await ensureAuthenticated(modelContext: modelContext)
        let vehicle = try bbVehicle.liveVehicle()

        return try await recordTelemetryOperation(.surroundView, vehicle: bbVehicle) {
            do {
                return try await api.fetchSurroundViewCaptures(for: vehicle, authToken: authToken)
            } catch let error as APIError where shouldReauthenticate(for: error) {
                try await handleAPIError(error, modelContext: modelContext)
                guard let api = self.api, let authToken = self.authToken else {
                    throw APIError.failedRetryLogin()
                }
                let refreshedVehicle = try bbVehicle.liveVehicle()
                return try await api.fetchSurroundViewCaptures(for: refreshedVehicle, authToken: authToken)
            }
        }
    }

    // MARK: - Privacy-Preserving Telemetry Helpers

    @MainActor
    private var telemetryProtocolDefault: String {
        for v in safeVehicles {
            let p = telemetryProtocol(for: v)
            if p != "unknown" { return p }
        }
        return "unknown"
    }

    @MainActor
    private func telemetryProtocol(for vehicle: BBVehicle?) -> String {
        guard let opts = vehicle?.maybeMarketOptions else { return "unknown" }
        switch opts {
        case .hyundaiEurope(let ccs2), .kiaEurope(let ccs2):
            return ccs2 ? "ccs2" : "legacy"
        case .generic:
            return "legacy"
        }
    }

    @MainActor
    private func recordTelemetryOperation<T>(
        _ operation: AppTelemetryOperation,
        vehicle: BBVehicle? = nil,
        body: () async throws -> T
    ) async throws -> T {
        let start = Date()
        let proto = vehicle.map { telemetryProtocol(for: $0) } ?? telemetryProtocolDefault
        let brand = brandEnum
        let region = regionEnum
        let selfHosted = activeSelfHostedServerURL != nil
        do {
            let result = try await body()
            AppTelemetry.recordAsync(
                brand: brand,
                region: region,
                protocolType: proto,
                isSelfHosted: selfHosted,
                operation: operation,
                duration: Date().timeIntervalSince(start),
                error: nil
            )
            return result
        } catch {
            AppTelemetry.recordAsync(
                brand: brand,
                region: region,
                protocolType: proto,
                isSelfHosted: selfHosted,
                operation: operation,
                duration: Date().timeIntervalSince(start),
                error: error
            )
            throw error
        }
    }

    /// Fills in one capture's imagery, for regions that list captures
    /// without it. A no-op where the images arrived with the listing, so
    /// callers can call it for whatever the user selected.
    @MainActor
    func fetchSurroundViewImagery(
        for capture: SurroundViewCapture,
        bbVehicle: BBVehicle,
        modelContext: ModelContext
    ) async throws -> SurroundViewCapture {
        let (api, authToken) = try await ensureAuthenticated(modelContext: modelContext)
        let vehicle = try bbVehicle.liveVehicle()

        do {
            return try await api.fetchSurroundViewImagery(
                for: capture,
                vehicle: vehicle,
                authToken: authToken
            )
        } catch let error as APIError where shouldReauthenticate(for: error) {
            try await handleAPIError(error, modelContext: modelContext)
            guard let api = self.api, let authToken = self.authToken else {
                throw APIError.failedRetryLogin()
            }
            let refreshedVehicle = try bbVehicle.liveVehicle()
            return try await api.fetchSurroundViewImagery(
                for: capture,
                vehicle: refreshedVehicle,
                authToken: authToken
            )
        }
    }

    /// Whether this account's API exposes surround view. Like
    /// `supportedEVTripTypes`, this delegates to the client so new brand
    /// support lights up without app changes, and reads false until the
    /// client is initialized.
    @MainActor
    var supportsSurroundView: Bool {
        api?.supportsSurroundView() ?? false
    }

    /// Whether this account's client can write charging schedules.
    @MainActor
    var supportsChargingSchedule: Bool {
        api?.supportsChargingSchedule() ?? false
    }

    /// Whether this account's API can ask the vehicle for a NEW capture.
    /// Always a subset of `supportsSurroundView` — Kia US can show the
    /// gallery the vehicle has already uploaded but has no known capture
    /// trigger, so the "New Capture" affordance hides itself there.
    @MainActor
    var supportsSurroundViewCapture: Bool {
        api?.supportsSurroundViewCapture() ?? false
    }
}

// MARK: - Static Helper Methods

extension BBAccount {
    @MainActor
    static func removeAccount(_ account: BBAccount, modelContext: ModelContext) {
        modelContext.delete(account)

        do {
            try modelContext.save()
            BBLogger.info(.api, "BBAccount: Removed account from SwiftData")
        } catch {
            BBLogger.error(.api, "BBAccount: Failed to remove account from SwiftData: \(error)")
        }
    }

    @MainActor
    static func updateAccount(_ account: BBAccount, password: String, pin: String,
                              refreshToken: String, modelContext: ModelContext) {
        let authCredentialsChanged = account.password != password || account.refreshToken != refreshToken
        account.password = password
        account.pin = pin
        account.refreshToken = refreshToken

        // Drop the live APIClient so updated PIN / password / refreshToken
        // take effect immediately instead of waiting for app restart.
        account.clearAPICache()
        account.api = nil
        if authCredentialsChanged {
            account.authToken = nil
            account.pendingMFAError = nil
        }

        do {
            try modelContext.save()
            BBLogger.info(.api, "BBAccount: Updated account in SwiftData")
        } catch {
            BBLogger.error(.api, "BBAccount: Failed to update account in SwiftData: \(error)")
        }
    }

    @MainActor
    static func updateVehicleSortOrders(_ vehicles: [BBVehicle], modelContext: ModelContext) {
        for (index, vehicle) in vehicles.enumerated() {
            vehicle.sortOrder = index
        }

        do {
            try modelContext.save()
            BBLogger.info(.api, "BBAccount: Updated vehicle sort orders")
        } catch {
            BBLogger.error(.api, "BBAccount: Failed to update vehicle sort orders: \(error)")
        }
    }
}

// MARK: - Codable Conformance for Export

extension BBAccount: Encodable {
    enum CodingKeys: String, CodingKey {
        case id, username, brand, region, dateCreated, vehicles
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        try container.encode(id, forKey: .id)
        try container.encode(username, forKey: .username)
        try container.encode(brand, forKey: .brand)
        try container.encode(region, forKey: .region)
        try container.encode(dateCreated, forKey: .dateCreated)
        try container.encode(safeVehicles, forKey: .vehicles)
    }
}
