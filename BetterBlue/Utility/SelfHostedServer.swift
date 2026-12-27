//
//  SelfHostedServer.swift
//  BetterBlue
//
//  Thin-client configuration, HTTP client, and `APIClientProtocol` conformance
//  for communicating with one or more self-hosted `BetterBlueServer` instances.
//
//  Each `BBAccount` can optionally point to its own `selfHostedServerURL`
//  (synced via CloudKit as non-secret metadata). Pairing secrets (Bearer
//  `deviceToken` and Live Activity AES-256-GCM key) are stored per normalized
//  server URL in the shared Keychain Access Group (`SharedKeychain`), so
//  BetterBlue (iOS), WidgetExtension, Watch app, and WatchWidget can all read
//  them — and different accounts can use different servers or stay direct.
//

import BetterBlueKit
import CryptoKit
import Foundation

// MARK: - Per-Server Pairing Metadata

struct PairedServerRecord: Codable, Sendable, Equatable, Identifiable {
    var id: String { serverURL }
    let serverURL: String
    var deviceId: UUID
    var serverVersion: String?
    var pairedWatchDeviceId: UUID?
}

// MARK: - Persistent Configuration (App Group + Shared Keychain)

enum SelfHostedConfig {
    static let bundledLatestServerVersion = "2026.12.4"
    static let bundledLatestServerReleaseNotes: [String] = [
        "Added beta support for 12 new regions (India, Australia, New Zealand, Japan, China, Brazil, Kia Canada, and Genesis Europe).",
        "Climate Live Activities now auto-dismiss when driving, moving away from the parked location, or after 15 minutes.",
        "Fixed Europe CCI sign-in cookie handling and Kia Canada PIN verification edge cases.",
        "Switched BetterBlueServer to calendar versioning (YYYY.M.PATCH) with prebuilt multi-arch Docker images on GHCR."
    ]
    static let serverUpdateGuideURL = URL(
        string: "https://github.com/schmidtwmark/BetterBlue/blob/main/Server/README.md#updating-betterblueserver"
    )!

    private enum Keys {
        static let pairedServers = "SelfHostedServer.pairedServers"
        static let dismissedPairPromptURLs = "SelfHostedServer.dismissedPairPromptURLs"
        static let dismissedUpdateBanners = "SelfHostedServer.dismissedUpdateBanners"
        static let relayLatestServerVersion = "SelfHostedServer.relayLatestServerVersion"
        static let relayLatestServerReleaseNotes = "SelfHostedServer.relayLatestServerReleaseNotes"
        static let lastRelayVersionCheckDate = "SelfHostedServer.lastRelayVersionCheckDate"
        static let widgetPushToken = "SelfHostedServer.widgetPushToken"
        // Legacy single-server keys (migrated automatically on first read)
        static let legacyEnabled = "SelfHostedServer.enabled"
        static let legacyServerURL = "SelfHostedServer.serverURL"
        static let legacyDeviceId = "SelfHostedServer.deviceId"
        static let legacyServerVersion = "SelfHostedServer.serverVersion"
        static let legacyPairedWatchDeviceId = "SelfHostedServer.pairedWatchDeviceId"
    }

    private nonisolated static var defaults: UserDefaults {
        UserDefaults(suiteName: AppIdentifiers.appGroup) ?? .standard
    }

    private nonisolated static func tokenAccount(for normalizedURL: String) -> String {
        "\(SharedKeychain.Key.selfHostedDeviceToken.rawValue).\(LiveActivityCrypto.serverKeySuffix(for: normalizedURL))"
    }

    /// Migrates any pre-per-account single-server pairing into `pairedServers` once.
    private nonisolated static func migrateLegacyIfNeeded() {
        guard defaults.data(forKey: Keys.pairedServers) == nil else { return }
        guard defaults.bool(forKey: Keys.legacyEnabled),
              let rawURL = defaults.string(forKey: Keys.legacyServerURL) else {
            return
        }
        let normalized = normalizeURL(rawURL)
        guard !normalized.isEmpty,
              let token = SharedKeychain.loadString(forKey: .selfHostedDeviceToken),
              let deviceIdStr = defaults.string(forKey: Keys.legacyDeviceId),
              let deviceId = UUID(uuidString: deviceIdStr) else {
            return
        }
        try? SharedKeychain.saveString(token, forAccount: tokenAccount(for: normalized))
        if let legacyKey = SharedKeychain.loadString(forKey: .liveActivityEncryptionKey) {
            try? LiveActivityCrypto.saveKeyBase64(legacyKey, forServerURL: normalized)
        }
        let record = PairedServerRecord(
            serverURL: normalized,
            deviceId: deviceId,
            serverVersion: defaults.string(forKey: Keys.legacyServerVersion),
            pairedWatchDeviceId: defaults.string(forKey: Keys.legacyPairedWatchDeviceId).flatMap(UUID.init(uuidString:))
        )
        persistRecords([record])
    }

    private nonisolated static func persistRecords(_ records: [PairedServerRecord]) {
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Keys.pairedServers)
        }
    }

    nonisolated static var pairedServers: [PairedServerRecord] {
        migrateLegacyIfNeeded()
        guard let data = defaults.data(forKey: Keys.pairedServers),
              let decoded = try? JSONDecoder().decode([PairedServerRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    nonisolated static var pairedServerURLs: [String] {
        pairedServers.map(\.serverURL)
    }

    nonisolated static var hasAnyPairedServer: Bool {
        pairedServers.contains { isPaired(serverURL: $0.serverURL) }
    }

    nonisolated static func record(for serverURL: String) -> PairedServerRecord? {
        let normalized = normalizeURL(serverURL)
        guard !normalized.isEmpty else { return nil }
        return pairedServers.first { $0.serverURL == normalized }
    }

    nonisolated static func deviceToken(for serverURL: String) -> String? {
        let normalized = normalizeURL(serverURL)
        guard !normalized.isEmpty else { return nil }
        migrateLegacyIfNeeded()
        return SharedKeychain.loadString(forAccount: tokenAccount(for: normalized))
    }

    nonisolated static func isPaired(serverURL: String?) -> Bool {
        guard let serverURL else { return false }
        let normalized = normalizeURL(serverURL)
        guard !normalized.isEmpty else { return false }
        return record(for: normalized) != nil && deviceToken(for: normalized) != nil
    }

    nonisolated static func deviceId(for serverURL: String) -> UUID? {
        record(for: serverURL)?.deviceId
    }

    nonisolated static func serverVersion(for serverURL: String) -> String? {
        record(for: serverURL)?.serverVersion
    }

    nonisolated static func updateServerVersion(_ version: String, for serverURL: String) {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = normalizeURL(serverURL)
        var records = pairedServers
        guard let index = records.firstIndex(where: { $0.serverURL == normalized }) else { return }
        guard records[index].serverVersion != trimmed else { return }
        records[index].serverVersion = trimmed
        persistRecords(records)
    }

    // MARK: Server Version Checks & Update Notices

    nonisolated static var relayLatestServerVersion: String? {
        get { defaults.string(forKey: Keys.relayLatestServerVersion) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: Keys.relayLatestServerVersion)
            } else {
                defaults.removeObject(forKey: Keys.relayLatestServerVersion)
            }
        }
    }

    nonisolated static var relayLatestServerReleaseNotes: [String]? {
        get { defaults.stringArray(forKey: Keys.relayLatestServerReleaseNotes) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: Keys.relayLatestServerReleaseNotes)
            } else {
                defaults.removeObject(forKey: Keys.relayLatestServerReleaseNotes)
            }
        }
    }

    nonisolated static var lastRelayVersionCheckDate: Date? {
        get { defaults.object(forKey: Keys.lastRelayVersionCheckDate) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Keys.lastRelayVersionCheckDate)
            } else {
                defaults.removeObject(forKey: Keys.lastRelayVersionCheckDate)
            }
        }
    }

    /// Highest known recommended `BetterBlueServer` version from either the app bundle
    /// or the push relay's `/health` metadata.
    nonisolated static var latestServerVersion: String {
        guard let relay = relayLatestServerVersion, !relay.isEmpty else {
            return bundledLatestServerVersion
        }
        return compareVersions(bundledLatestServerVersion, relay) == .orderedAscending
            ? relay
            : bundledLatestServerVersion
    }

    /// Release notes corresponding to `latestServerVersion`, preferring relay notes when
    /// the relay advertises a version equal to or newer than the bundled release.
    nonisolated static var latestServerReleaseNotes: [String] {
        if let relayVersion = relayLatestServerVersion,
           let relayNotes = relayLatestServerReleaseNotes,
           !relayNotes.isEmpty,
           compareVersions(bundledLatestServerVersion, relayVersion) != .orderedDescending {
            return relayNotes
        }
        return bundledLatestServerReleaseNotes
    }

    /// Compares dot-separated version strings (e.g. `"1.0.0"` vs `"2026.12.4"`).
    /// Strips any leading `"v"` prefix and compares integer components left-to-right.
    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func components(of raw: String) -> [Int] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V")
                ? String(trimmed.dropFirst())
                : trimmed
            return stripped.split(separator: ".").map { part in
                let digits = part.prefix { $0.isNumber }
                return Int(digits) ?? 0
            }
        }
        let a = components(of: lhs)
        let b = components(of: rhs)
        let count = max(a.count, b.count)
        for index in 0..<count {
            let av = index < a.count ? a[index] : 0
            let bv = index < b.count ? b[index] : 0
            if av < bv { return .orderedAscending }
            if av > bv { return .orderedDescending }
        }
        return .orderedSame
    }

    nonisolated static func isUpdateAvailable(
        installedVersion: String?,
        latestVersion: String = latestServerVersion
    ) -> Bool {
        guard let installedVersion else { return false }
        let trimmed = installedVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return compareVersions(trimmed, latestVersion) == .orderedAscending
    }

    nonisolated static func isUpdateAvailable(for serverURL: String) -> Bool {
        isUpdateAvailable(installedVersion: serverVersion(for: serverURL))
    }

    nonisolated static func isUpdateBannerDismissed(
        for serverURL: String,
        latestVersion: String = latestServerVersion
    ) -> Bool {
        let normalized = normalizeURL(serverURL)
        let dict = defaults.dictionary(forKey: Keys.dismissedUpdateBanners) as? [String: String] ?? [:]
        return dict[normalized] == latestVersion
    }

    nonisolated static func markUpdateBannerDismissed(
        for serverURL: String,
        latestVersion: String = latestServerVersion
    ) {
        let normalized = normalizeURL(serverURL)
        guard !normalized.isEmpty else { return }
        var dict = defaults.dictionary(forKey: Keys.dismissedUpdateBanners) as? [String: String] ?? [:]
        dict[normalized] = latestVersion
        defaults.set(dict, forKey: Keys.dismissedUpdateBanners)
    }

    nonisolated static func pairedWatchDeviceId(for serverURL: String) -> UUID? {
        record(for: serverURL)?.pairedWatchDeviceId
    }

    nonisolated static func setPairedWatchDeviceId(_ watchDeviceId: UUID?, for serverURL: String) {
        let normalized = normalizeURL(serverURL)
        var records = pairedServers
        guard let index = records.firstIndex(where: { $0.serverURL == normalized }) else { return }
        records[index].pairedWatchDeviceId = watchDeviceId
        persistRecords(records)
    }

    nonisolated static func savePairing(
        serverURL: String,
        deviceId: UUID,
        deviceToken: String,
        liveActivityEncryptionKey: String,
        serverVersion: String?
    ) throws {
        let normalized = normalizeURL(serverURL)
        guard !normalized.isEmpty else {
            throw APIError(message: "Invalid self-hosted server URL", apiName: "SelfHosted")
        }
        try SharedKeychain.saveString(deviceToken, forAccount: tokenAccount(for: normalized))
        try LiveActivityCrypto.saveKeyBase64(liveActivityEncryptionKey, forServerURL: normalized)

        var records = pairedServers
        let existingWatchId = records.first(where: { $0.serverURL == normalized })?.pairedWatchDeviceId
        records.removeAll { $0.serverURL == normalized }
        records.append(PairedServerRecord(
            serverURL: normalized,
            deviceId: deviceId,
            serverVersion: serverVersion,
            pairedWatchDeviceId: existingWatchId
        ))
        persistRecords(records)
        unmarkDismissedPrompt(for: normalized)
    }

    nonisolated static func clearPairing(for serverURL: String) {
        let normalized = normalizeURL(serverURL)
        guard !normalized.isEmpty else { return }
        var records = pairedServers
        records.removeAll { $0.serverURL == normalized }
        persistRecords(records)
        SharedKeychain.delete(forAccount: tokenAccount(for: normalized))
        LiveActivityCrypto.clearKey(forServerURL: normalized)

        // Clean up matching legacy keys if present
        if let legacyURL = defaults.string(forKey: Keys.legacyServerURL),
           normalizeURL(legacyURL) == normalized {
            defaults.set(false, forKey: Keys.legacyEnabled)
            defaults.removeObject(forKey: Keys.legacyServerURL)
            defaults.removeObject(forKey: Keys.legacyDeviceId)
            defaults.removeObject(forKey: Keys.legacyServerVersion)
            defaults.removeObject(forKey: Keys.legacyPairedWatchDeviceId)
            SharedKeychain.delete(forKey: .selfHostedDeviceToken)
            LiveActivityCrypto.clearKey()
        }
    }

    nonisolated static func clearAllPairings() {
        for record in pairedServers {
            clearPairing(for: record.serverURL)
        }
        defaults.set(false, forKey: Keys.legacyEnabled)
        SharedKeychain.delete(forKey: .selfHostedDeviceToken)
        LiveActivityCrypto.clearKey()
    }

    /// All Live Activity decryption keys across every paired server on this device.
    nonisolated static func allLiveActivityKeys() -> [SymmetricKey] {
        LiveActivityCrypto.loadAllKeys(serverURLs: pairedServerURLs)
    }

    /// Touches every paired server's device token and Live Activity encryption key
    /// so any secret saved in the private default Keychain before shared Keychain
    /// entitlements were enabled is automatically copied into the shared access group
    /// and mirrored into the hardware-encrypted App Group file for `WidgetExtension`.
    nonisolated static func migrateSecretsToSharedKeychainIfNeeded() {
        for url in pairedServerURLs {
            _ = SharedKeychain.loadDataWithStatus(forKey: tokenAccount(for: url))
            LiveActivityCrypto.mirrorKeychainKeyToAppGroup(forServerURL: url)
        }
        LiveActivityCrypto.mirrorLegacyKeychainKeyToAppGroup()
    }

    /// Cached iOS 26 / watchOS 26 WidgetKit push token stored in the shared App Group
    /// so newly paired servers receive it immediately without waiting for WidgetKit to rotate it.
    nonisolated static var widgetPushToken: String? {
        get { defaults.string(forKey: Keys.widgetPushToken) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: Keys.widgetPushToken)
            } else {
                defaults.removeObject(forKey: Keys.widgetPushToken)
            }
        }
    }

    // MARK: Dismissed Unpaired-Device Prompts

    nonisolated static func isPromptDismissed(for serverURL: String) -> Bool {
        let normalized = normalizeURL(serverURL)
        let list = defaults.stringArray(forKey: Keys.dismissedPairPromptURLs) ?? []
        return list.contains(normalized)
    }

    nonisolated static func markPromptDismissed(for serverURL: String) {
        let normalized = normalizeURL(serverURL)
        guard !normalized.isEmpty else { return }
        var list = Set(defaults.stringArray(forKey: Keys.dismissedPairPromptURLs) ?? [])
        list.insert(normalized)
        defaults.set(Array(list), forKey: Keys.dismissedPairPromptURLs)
    }

    nonisolated static func unmarkDismissedPrompt(for serverURL: String) {
        let normalized = normalizeURL(serverURL)
        var list = Set(defaults.stringArray(forKey: Keys.dismissedPairPromptURLs) ?? [])
        list.remove(normalized)
        defaults.set(Array(list), forKey: Keys.dismissedPairPromptURLs)
    }

    nonisolated static func displayHost(for serverURL: String) -> String {
        let normalized = normalizeURL(serverURL)
        return URL(string: normalized)?.host ?? normalized
    }

    nonisolated static func normalizeURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if !trimmed.contains("://") {
            // Infer the scheme from the host alone, never from the port: only
            // hosts that can't leave the local network default to cleartext.
            let authority = trimmed.split(separator: "/", maxSplits: 1).first.map(String.init) ?? trimmed
            let host: String
            if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
                host = String(authority[authority.index(after: authority.startIndex)..<close])
            } else if authority.filter({ $0 == ":" }).count > 1 {
                // Bare IPv6 literal (e.g. fe80::1): bracket it so the URL parses.
                host = authority
                trimmed = "[\(authority)]" + String(trimmed.dropFirst(authority.count))
            } else {
                host = authority.split(separator: ":", maxSplits: 1).first.map(String.init) ?? authority
            }
            trimmed = (isLocalNetworkHost(host) ? "http://" : "https://") + trimmed
        }
        guard var components = URLComponents(string: trimmed) else {
            return trimmed
        }
        if let scheme = components.scheme {
            components.scheme = scheme.lowercased()
        }
        if let host = components.host {
            components.host = host.lowercased()
        }
        var result = components.string ?? trimmed
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    /// Loopback, RFC 1918, link-local, CGNAT/Tailscale (100.64.0.0/10) and
    /// mDNS `.local` hosts, judged by parsed address rather than string prefix.
    private nonisolated static func isLocalNetworkHost(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased().split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
        if host == "localhost" || host.hasSuffix(".local") {
            return true
        }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let b = withUnsafeBytes(of: v4) { Array($0) }
            switch (b[0], b[1]) {
            case (127, _), (10, _), (172, 16...31), (192, 168), (169, 254), (100, 64...127):
                return true
            default:
                return false
            }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            let isLoopback = b.dropLast().allSatisfy { $0 == 0 } && b[15] == 1
            let isLinkLocal = b[0] == 0xFE && (b[1] & 0xC0) == 0x80
            return isLoopback || isLinkLocal
        }
        return false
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
    let pendingCommand: String?
    let restoreActivityType: String?

    init(
        vin: String,
        activityType: String,
        pushToken: String?,
        pushToStartToken: String?,
        vehicleName: String?,
        chargingColorName: String?,
        climatePresetName: String?,
        climatePresetIcon: String?,
        pendingCommand: String? = nil,
        restoreActivityType: String? = nil
    ) {
        self.vin = vin
        self.activityType = activityType
        self.pushToken = pushToken
        self.pushToStartToken = pushToStartToken
        self.vehicleName = vehicleName
        self.chargingColorName = chargingColorName
        self.climatePresetName = climatePresetName
        self.climatePresetIcon = climatePresetIcon
        self.pendingCommand = pendingCommand
        self.restoreActivityType = restoreActivityType
    }
}

struct SelfHostedLiveActivityUnregisterRequest: Codable, Sendable {
    let pushToken: String
}

struct SelfHostedWidgetTokenRequest: Codable, Sendable {
    let pushToken: String
    let platform: String
    let vins: [String]?
}

struct SelfHostedWidgetTokenUnregisterRequest: Codable, Sendable {
    let pushToken: String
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
        let health: SelfHostedHealthDTO = try await request(
            baseURL: normalized,
            path: "/v1/health",
            method: "GET",
            bearerToken: nil,
            body: Optional<Int>.none,
            timeout: 25
        )
        if SelfHostedConfig.isPaired(serverURL: normalized) {
            SelfHostedConfig.updateServerVersion(health.version, for: normalized)
        }
        return health
    }

    private struct RelayHealthDTO: Decodable, Sendable {
        let latestServerVersion: String?
        let latestServerReleaseNotes: [String]?
    }

    private static let relayVersionCacheTTL: TimeInterval = 6 * 3600

    /// Fetches `latestServerVersion` and `latestServerReleaseNotes` from BetterBluePushRelay `/health` (cached 6h unless forced).
    nonisolated static func refreshRelayLatestVersion(force: Bool = false) async {
        if !force,
           let lastCheck = SelfHostedConfig.lastRelayVersionCheckDate,
           Date().timeIntervalSince(lastCheck) < relayVersionCacheTTL {
            return
        }
        #if DEBUG
        let relayBase = "https://betterblue-push-relay-dev.up.railway.app"
        #else
        let relayBase = "https://betterblue-push-relay-production.up.railway.app"
        #endif
        guard let url = URL(string: "\(relayBase)/health") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return
            }
            SelfHostedConfig.lastRelayVersionCheckDate = Date()
            if let dto = try? JSONDecoder().decode(RelayHealthDTO.self, from: data) {
                if let latest = dto.latestServerVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !latest.isEmpty {
                    SelfHostedConfig.relayLatestServerVersion = latest
                }
                if let notes = dto.latestServerReleaseNotes?.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).filter({ !$0.isEmpty }),
                   !notes.isEmpty {
                    SelfHostedConfig.relayLatestServerReleaseNotes = notes
                }
            }
        } catch {
            // Best-effort background check; bundled version still acts as baseline.
        }
    }

    /// Background check for paired servers: refreshes the relay's latest version
    /// and pings `/v1/health` on each unique paired server URL to keep its stored
    /// version up to date, posting `.selfHostedConfigChanged` if anything changed.
    nonisolated static func refreshServerUpdateStatus(
        for serverURLs: [String],
        forceRelayCheck: Bool = false
    ) async {
        let uniqueURLs = Array(Set(serverURLs.map(SelfHostedConfig.normalizeURL))).filter {
            !$0.isEmpty && SelfHostedConfig.isPaired(serverURL: $0)
        }
        guard !uniqueURLs.isEmpty else { return }

        let beforeLatest = SelfHostedConfig.latestServerVersion
        let beforeVersions = Dictionary(uniqueKeysWithValues: uniqueURLs.map {
            ($0, SelfHostedConfig.serverVersion(for: $0))
        })

        await refreshRelayLatestVersion(force: forceRelayCheck)

        await withTaskGroup(of: Void.self) { group in
            for url in uniqueURLs {
                group.addTask {
                    _ = try? await checkHealth(serverURL: url)
                }
            }
        }

        let afterLatest = SelfHostedConfig.latestServerVersion
        let changed = (beforeLatest != afterLatest) || uniqueURLs.contains {
            beforeVersions[$0] != SelfHostedConfig.serverVersion(for: $0)
        }
        if changed {
            await MainActor.run {
                NotificationCenter.default.post(name: Notification.Name("SelfHostedConfigChanged"), object: nil)
            }
        }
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

    nonisolated static func createInvite(serverURL: String) async throws -> SelfHostedCreateInviteResponse {
        try await authedRequest(serverURL: serverURL, path: "/v1/invites", method: "POST", body: Optional<Int>.none)
    }

    nonisolated static func listDevices(serverURL: String) async throws -> [SelfHostedDeviceSummary] {
        try await authedRequest(serverURL: serverURL, path: "/v1/devices", method: "GET", body: Optional<Int>.none)
    }

    nonisolated static func revokeDevice(serverURL: String, id: UUID) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            serverURL: serverURL,
            path: "/v1/devices/\(id.uuidString)",
            method: "DELETE",
            body: Optional<Int>.none
        )
    }

    // MARK: Accounts & MFA

    nonisolated static func listAccounts(serverURL: String) async throws -> [SelfHostedAccountSummary] {
        try await authedRequest(serverURL: serverURL, path: "/v1/accounts", method: "GET", body: Optional<Int>.none)
    }

    nonisolated static func upsertAccount(serverURL: String, _ payload: SelfHostedAccountUpsertRequest) async throws -> SelfHostedAccountSummary {
        try await authedRequest(serverURL: serverURL, path: "/v1/accounts", method: "POST", body: payload)
    }

    nonisolated static func deleteAccount(serverURL: String, id: UUID) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            serverURL: serverURL,
            path: "/v1/accounts/\(id.uuidString)",
            method: "DELETE",
            body: Optional<Int>.none
        )
    }

    nonisolated static func loginAccount(serverURL: String, id: UUID) async throws -> SelfHostedAccountSummary {
        try await authedRequest(
            serverURL: serverURL,
            path: "/v1/accounts/\(id.uuidString)/login",
            method: "POST",
            body: Optional<Int>.none,
            timeout: 60
        )
    }

    nonisolated static func sendMFACode(
        serverURL: String,
        accountId: UUID,
        xid: String,
        otpKey: String,
        method: MFAMethod
    ) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            serverURL: serverURL,
            path: "/v1/accounts/\(accountId.uuidString)/mfa/send",
            method: "POST",
            body: SelfHostedMFASendRequest(xid: xid, otpKey: otpKey, method: method.rawValue),
            timeout: 30
        )
    }

    nonisolated static func verifyMFACode(
        serverURL: String,
        accountId: UUID,
        xid: String,
        otpKey: String,
        code: String
    ) async throws -> SelfHostedMFAVerifyResponse {
        try await authedRequest(
            serverURL: serverURL,
            path: "/v1/accounts/\(accountId.uuidString)/mfa/verify",
            method: "POST",
            body: SelfHostedMFAVerifyRequest(xid: xid, otpKey: otpKey, code: code),
            timeout: 30
        )
    }

    nonisolated static func completeMFALogin(
        serverURL: String,
        accountId: UUID,
        sid: String,
        rememberMeToken: String
    ) async throws -> SelfHostedAccountSummary {
        try await authedRequest(
            serverURL: serverURL,
            path: "/v1/accounts/\(accountId.uuidString)/mfa/complete",
            method: "POST",
            body: SelfHostedMFACompleteRequest(sid: sid, rememberMeToken: rememberMeToken),
            timeout: 60
        )
    }

    // MARK: Vehicles, Commands, Trips & Surround View

    nonisolated static func listVehicles(serverURL: String, refresh: Bool) async throws -> [SelfHostedVehicleSummaryDTO] {
        let query = refresh ? "?refresh=true" : ""
        return try await authedRequest(
            serverURL: serverURL,
            path: "/v1/vehicles\(query)",
            method: "GET",
            body: Optional<Int>.none,
            timeout: refresh ? 60 : 20
        )
    }

    nonisolated static func fetchVehicleStatus(serverURL: String, vin: String, cached: Bool) async throws -> VehicleStatus {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        return try await authedRequest(
            serverURL: serverURL,
            path: "/v1/vehicles/\(encodedVIN)/status?cached=\(cached ? "true" : "false")",
            method: "GET",
            body: Optional<Int>.none,
            timeout: cached ? 30 : 90
        )
    }

    nonisolated static func sendCommand(serverURL: String, vin: String, command: VehicleCommand) async throws -> SelfHostedCommandResponse {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        return try await authedRequest(
            serverURL: serverURL,
            path: "/v1/vehicles/\(encodedVIN)/commands",
            method: "POST",
            body: SelfHostedCommandDTO(from: command),
            timeout: 90
        )
    }

    nonisolated static func fetchEVTripSummary(serverURL: String, vin: String) async throws -> [EVTripSummary] {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        return try await authedRequest(
            serverURL: serverURL,
            path: "/v1/vehicles/\(encodedVIN)/trips/summary",
            method: "GET",
            body: Optional<Int>.none,
            timeout: 45
        )
    }

    nonisolated static func fetchEVTripInfo(serverURL: String, vin: String, date: Date) async throws -> [EVTripInfo] {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        let isoDate = ISO8601DateFormatter().string(from: date)
        let encodedDate = isoDate.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? isoDate
        return try await authedRequest(
            serverURL: serverURL,
            path: "/v1/vehicles/\(encodedVIN)/trips/info?date=\(encodedDate)",
            method: "GET",
            body: Optional<Int>.none,
            timeout: 45
        )
    }

    nonisolated static func fetchSurroundViewCaptures(serverURL: String, vin: String) async throws -> [SurroundViewCapture] {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        let dtos: [SelfHostedSurroundViewCaptureDTO] = try await authedRequest(
            serverURL: serverURL,
            path: "/v1/vehicles/\(encodedVIN)/surround-view",
            method: "GET",
            body: Optional<Int>.none,
            timeout: 60
        )
        return dtos.map { $0.toModel() }
    }

    nonisolated static func requestSurroundViewCapture(serverURL: String, vin: String) async throws {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        let _: SelfHostedSuccessDTO = try await authedRequest(
            serverURL: serverURL,
            path: "/v1/vehicles/\(encodedVIN)/surround-view/capture",
            method: "POST",
            body: Optional<Int>.none,
            timeout: 45
        )
    }

    nonisolated static func fetchSurroundViewImagery(
        serverURL: String,
        vin: String,
        capture: SurroundViewCapture
    ) async throws -> SurroundViewCapture {
        let encodedVIN = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? vin
        let loaded: SelfHostedSurroundViewCaptureDTO = try await authedRequest(
            serverURL: serverURL,
            path: "/v1/vehicles/\(encodedVIN)/surround-view/imagery",
            method: "POST",
            body: SelfHostedSurroundViewCaptureDTO(from: capture),
            timeout: 60
        )
        return loaded.toModel()
    }

    // MARK: Live Activity Tokens

    nonisolated static func registerLiveActivityTokens(
        serverURL: String,
        _ payload: SelfHostedLiveActivityTokenRequest
    ) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            serverURL: serverURL,
            path: "/v1/liveactivity/tokens",
            method: "POST",
            body: payload,
            timeout: 15
        )
    }

    nonisolated static func unregisterLiveActivityToken(serverURL: String, _ pushToken: String) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            serverURL: serverURL,
            path: "/v1/liveactivity/tokens",
            method: "DELETE",
            body: SelfHostedLiveActivityUnregisterRequest(pushToken: pushToken),
            timeout: 15
        )
    }

    // MARK: WidgetKit Push Tokens

    nonisolated static func registerWidgetToken(
        serverURL: String,
        pushToken: String,
        platform: String,
        vins: [String]? = nil
    ) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            serverURL: serverURL,
            path: "/v1/widgets/tokens",
            method: "POST",
            body: SelfHostedWidgetTokenRequest(pushToken: pushToken, platform: platform, vins: vins),
            timeout: 15
        )
    }

    nonisolated static func unregisterWidgetToken(serverURL: String, pushToken: String) async throws {
        let _: SelfHostedSuccessDTO = try await authedRequest(
            serverURL: serverURL,
            path: "/v1/widgets/tokens",
            method: "DELETE",
            body: SelfHostedWidgetTokenUnregisterRequest(pushToken: pushToken),
            timeout: 15
        )
    }

    /// Forwards the device's cached WidgetKit push token (if available) to `serverURL`.
    nonisolated static func syncCachedWidgetToken(to serverURL: String, platform: String) async {
        guard let token = SelfHostedConfig.widgetPushToken,
              SelfHostedConfig.isPaired(serverURL: serverURL) else {
            return
        }
        try? await registerWidgetToken(serverURL: serverURL, pushToken: token, platform: platform, vins: nil)
    }

    // MARK: Core HTTP Plumbing

    private nonisolated static func authedRequest<Body: Encodable, Response: Decodable>(
        serverURL: String,
        path: String,
        method: String,
        body: Body?,
        timeout: TimeInterval = 30
    ) async throws -> Response {
        let normalized = SelfHostedConfig.normalizeURL(serverURL)
        guard !normalized.isEmpty, let token = SelfHostedConfig.deviceToken(for: normalized) else {
            throw APIError.invalidCredentials("Self-hosted server is not paired", apiName: "SelfHosted")
        }
        return try await request(
            baseURL: normalized,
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

/// Thin-client `APIClientProtocol` implementation that proxies automaker
/// operations (including MFA SMS/email verification, vehicle polling, commands,
/// EV trips, and surround view) through a specific self-hosted `BetterBlueServer`.
@MainActor
final class SelfHostedAPIClient: APIClientProtocol {
    private let configuration: APIClientConfiguration
    private let serverURL: String

    init(configuration: APIClientConfiguration, serverURL: String) {
        self.configuration = configuration
        self.serverURL = SelfHostedConfig.normalizeURL(serverURL)
    }

    func optionalFeaturesSupported() -> [OptionalAPIFeature] {
        (try? createBetterBlueKitAPIClient(configuration: configuration).optionalFeaturesSupported()) ?? []
    }

    func login() async throws -> AuthToken {
        let start = Date()
        do {
            if !configuration.password.isEmpty {
                _ = try await SelfHostedClient.upsertAccount(serverURL: serverURL, SelfHostedAccountUpsertRequest(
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

            _ = try await SelfHostedClient.loginAccount(serverURL: serverURL, id: configuration.accountId)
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
            let summaries = try await SelfHostedClient.listVehicles(serverURL: serverURL, refresh: true)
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
            let status = try await SelfHostedClient.fetchVehicleStatus(serverURL: serverURL, vin: vehicle.vin, cached: cached)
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
            _ = try await SelfHostedClient.sendCommand(serverURL: serverURL, vin: vehicle.vin, command: command)
            logRequest(type: .sendCommand, path: path, method: "POST", status: 200, error: nil, vin: vehicle.vin, start: start)
        } catch {
            logRequest(type: .sendCommand, path: path, method: "POST", status: nil, error: error.localizedDescription, vin: vehicle.vin, start: start)
            throw error
        }
    }

    func fetchEVTripSummary(for vehicle: Vehicle, authToken: AuthToken) async throws -> [EVTripSummary]? {
        try await SelfHostedClient.fetchEVTripSummary(serverURL: serverURL, vin: vehicle.vin)
    }

    func fetchEVTripInfo(for vehicle: Vehicle, authToken: AuthToken, date: Date) async throws -> [EVTripInfo]? {
        try await SelfHostedClient.fetchEVTripInfo(serverURL: serverURL, vin: vehicle.vin, date: date)
    }

    func requestSurroundViewCapture(for vehicle: Vehicle, authToken: AuthToken) async throws {
        try await SelfHostedClient.requestSurroundViewCapture(serverURL: serverURL, vin: vehicle.vin)
    }

    func fetchSurroundViewCaptures(for vehicle: Vehicle, authToken: AuthToken) async throws -> [SurroundViewCapture] {
        try await SelfHostedClient.fetchSurroundViewCaptures(serverURL: serverURL, vin: vehicle.vin)
    }

    func fetchSurroundViewImagery(
        for capture: SurroundViewCapture,
        vehicle: Vehicle,
        authToken: AuthToken
    ) async throws -> SurroundViewCapture {
        try await SelfHostedClient.fetchSurroundViewImagery(serverURL: serverURL, vin: vehicle.vin, capture: capture)
    }

    func sendMFACode(xid: String, otpKey: String, method: MFAMethod) async throws {
        let start = Date()
        let path = "/v1/accounts/\(configuration.accountId.uuidString)/mfa/send"
        do {
            try await SelfHostedClient.sendMFACode(
                serverURL: serverURL,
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
                serverURL: serverURL,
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
                serverURL: serverURL,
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
        let fullURL = "\(serverURL)\(path)"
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
