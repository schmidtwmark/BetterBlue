import Foundation

// MARK: - Closed Allowlist Enums (Zero Free-Form Strings)

public enum ClientHealthBrand: String, Codable, Sendable, CaseIterable {
    case hyundai
    case kia
    case genesis

    public var displayName: String {
        switch self {
        case .hyundai: "Hyundai"
        case .kia: "Kia"
        case .genesis: "Genesis"
        }
    }

    public static func parse(_ raw: String) -> ClientHealthBrand? {
        ClientHealthBrand(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

public enum ClientHealthRegion: String, Codable, Sendable, CaseIterable {
    case usa = "US"
    case canada = "CA"
    case europe = "EU"
    case australia = "AU"
    case china = "CN"
    case india = "IN"
    case japan = "JP"
    case brazil = "BR"
    case newZealand = "NZ"

    public var displayName: String {
        switch self {
        case .usa: "USA"
        case .canada: "Canada"
        case .europe: "Europe"
        case .australia: "Australia"
        case .china: "China"
        case .india: "India"
        case .japan: "Japan"
        case .brazil: "Brazil"
        case .newZealand: "New Zealand"
        }
    }

    public static func parse(_ raw: String) -> ClientHealthRegion? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = ClientHealthRegion(rawValue: normalized.uppercased()) {
            return exact
        }
        switch normalized.lowercased() {
        case "usa", "us": return .usa
        case "canada", "ca": return .canada
        case "europe", "eu": return .europe
        case "australia", "au": return .australia
        case "china", "cn": return .china
        case "india", "in": return .india
        case "japan", "jp": return .japan
        case "brazil", "br": return .brazil
        case "new_zealand", "newzealand", "nz": return .newZealand
        default: return nil
        }
    }
}

public enum ClientHealthProtocol: String, Codable, Sendable, CaseIterable {
    case legacy
    case ccs2
    case unknown

    public static func parse(_ raw: String?) -> ClientHealthProtocol {
        guard let raw else { return .unknown }
        return ClientHealthProtocol(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .unknown
    }
}

public enum ClientHealthMode: String, Codable, Sendable, CaseIterable {
    case direct
    case selfHosted = "self_hosted"

    public static func parse(_ raw: String) -> ClientHealthMode? {
        ClientHealthMode(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

public enum ClientHealthPublicCategory: String, Codable, Sendable, CaseIterable {
    case login
    case status
    case commands
}

public enum ClientHealthOperation: String, Codable, Sendable, CaseIterable {
    case login
    case fetchVehicles
    case fetchStatus
    case commandLock
    case commandUnlock
    case commandClimateStart
    case commandClimateStop
    case commandChargeStart
    case commandChargeStop
    case commandChargeLimits
    case mfa
    case trips
    case surroundView

    public var displayLabel: String {
        switch self {
        case .login: "Login"
        case .fetchVehicles: "Fetch Vehicles"
        case .fetchStatus: "Fetch Status"
        case .commandLock: "Lock"
        case .commandUnlock: "Unlock"
        case .commandClimateStart: "Start Climate"
        case .commandClimateStop: "Stop Climate"
        case .commandChargeStart: "Start Charge"
        case .commandChargeStop: "Stop Charge"
        case .commandChargeLimits: "Charge Limits"
        case .mfa: "MFA Verification"
        case .trips: "Trip History"
        case .surroundView: "Surround View"
        }
    }

    public var publicCategory: ClientHealthPublicCategory {
        switch self {
        case .login, .mfa:
            return .login
        case .fetchVehicles, .fetchStatus, .trips, .surroundView:
            return .status
        case .commandLock, .commandUnlock,
             .commandClimateStart, .commandClimateStop,
             .commandChargeStart, .commandChargeStop,
             .commandChargeLimits:
            return .commands
        }
    }

    public static func parse(_ raw: String) -> ClientHealthOperation? {
        ClientHealthOperation(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

public enum ClientHealthOutcome: String, Codable, Sendable, CaseIterable {
    case ok
    case error

    public static func parse(_ raw: String) -> ClientHealthOutcome? {
        ClientHealthOutcome(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

public enum ClientHealthErrorType: String, Codable, Sendable, CaseIterable {
    case general
    case invalidVehicleSession
    case invalidCredentials
    case serverError
    case invalidPin
    case concurrentRequest
    case failedRetryLogin
    case requiresMFA
    case kiaInvalidRequest
    case regionNotSupported
    case featureNotSupported
    case statusVerificationTimeout
    case networkTimeout
    case networkOffline
    case decodeError
    case unknown

    public static func parse(_ raw: String?) -> ClientHealthErrorType? {
        guard let raw, !raw.isEmpty else { return nil }
        return ClientHealthErrorType(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .unknown
    }
}

public enum ClientHealthLatencyBucket: String, Codable, Sendable, CaseIterable {
    case lt1s
    case s1to3 = "1_3s"
    case s3to10 = "3_10s"
    case gt10s
    case unknown

    public static func parse(_ raw: String?) -> ClientHealthLatencyBucket {
        guard let raw, !raw.isEmpty else { return .unknown }
        return ClientHealthLatencyBucket(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .unknown
    }
}

// MARK: - Storage Rows

public struct ClientHealthBucketRow: Sendable, Equatable {
    public let bucketDaySec: Int64
    public let appVersion: String
    public let buildNumber: String
    public let brand: ClientHealthBrand
    public let region: ClientHealthRegion
    public let protocolType: ClientHealthProtocol
    public let mode: ClientHealthMode
    public let operation: ClientHealthOperation
    public let outcome: ClientHealthOutcome
    public let errorType: String // "" when ok
    public let errorCode: Int    // -1 when none
    public let latencyBucket: ClientHealthLatencyBucket
    public let count: Int

    public init(
        bucketDaySec: Int64,
        appVersion: String,
        buildNumber: String,
        brand: ClientHealthBrand,
        region: ClientHealthRegion,
        protocolType: ClientHealthProtocol,
        mode: ClientHealthMode,
        operation: ClientHealthOperation,
        outcome: ClientHealthOutcome,
        errorType: String,
        errorCode: Int,
        latencyBucket: ClientHealthLatencyBucket,
        count: Int
    ) {
        self.bucketDaySec = bucketDaySec
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.brand = brand
        self.region = region
        self.protocolType = protocolType
        self.mode = mode
        self.operation = operation
        self.outcome = outcome
        self.errorType = errorType
        self.errorCode = errorCode
        self.latencyBucket = latencyBucket
        self.count = count
    }
}

public struct ClientHealthReporterRow: Sendable, Equatable {
    public let bucketDaySec: Int64
    public let appVersion: String
    public let brand: ClientHealthBrand
    public let region: ClientHealthRegion
    public let operation: ClientHealthOperation
    public let outcome: ClientHealthOutcome
    public let reporterHash: String

    public init(
        bucketDaySec: Int64,
        appVersion: String,
        brand: ClientHealthBrand,
        region: ClientHealthRegion,
        operation: ClientHealthOperation,
        outcome: ClientHealthOutcome,
        reporterHash: String
    ) {
        self.bucketDaySec = bucketDaySec
        self.appVersion = appVersion
        self.brand = brand
        self.region = region
        self.operation = operation
        self.outcome = outcome
        self.reporterHash = reporterHash
    }
}

// MARK: - Validation

public enum ClientHealthValidation {
    public static let maxBucketsPerReport = 60
    public static let maxCountPerBucket = 500
    public static let maxErrorCode = 999_999

    public static func isValidAppVersion(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return false }
        return parts.allSatisfy { part in
            (1...4).contains(part.count) && part.allSatisfy(\.isASCII) && part.allSatisfy(\.isNumber)
        }
    }

    public static func isValidBuildNumber(_ value: String) -> Bool {
        (1...8).contains(value.count) && value.allSatisfy(\.isASCII) && value.allSatisfy(\.isNumber)
    }

    public static func isValidReporterDayToken(_ value: String) -> Bool {
        (16...64).contains(value.count) && value.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
        }
    }
}

// MARK: - Admin Response Models

public struct ClientHealthErrorBreakdown: Codable, Sendable, Equatable {
    public let errorType: String
    public let errorCode: Int?
    public let count: Int

    public init(errorType: String, errorCode: Int?, count: Int) {
        self.errorType = errorType
        self.errorCode = errorCode
        self.count = count
    }
}

public struct ClientHealthOperationStats: Codable, Sendable, Equatable {
    public let operation: String
    public let label: String
    public let total: Int
    public let ok: Int
    public let error: Int
    public let successRate: Double
    public let affectedReporters: Int
    public let topErrors: [ClientHealthErrorBreakdown]

    public init(
        operation: String,
        label: String,
        total: Int,
        ok: Int,
        error: Int,
        successRate: Double,
        affectedReporters: Int,
        topErrors: [ClientHealthErrorBreakdown]
    ) {
        self.operation = operation
        self.label = label
        self.total = total
        self.ok = ok
        self.error = error
        self.successRate = successRate
        self.affectedReporters = affectedReporters
        self.topErrors = topErrors
    }
}

public struct ClientHealthRegionAdminSummary: Codable, Sendable, Equatable {
    public let brand: String
    public let brandLabel: String
    public let region: String
    public let regionLabel: String
    public let total: Int
    public let ok: Int
    public let error: Int
    public let successRate: Double
    public let totalReporters: Int
    public let affectedReporters: Int
    public let protocols: [String: Int]
    public let operations: [ClientHealthOperationStats]
    public let topErrors: [ClientHealthErrorBreakdown]

    public init(
        brand: String,
        brandLabel: String,
        region: String,
        regionLabel: String,
        total: Int,
        ok: Int,
        error: Int,
        successRate: Double,
        totalReporters: Int,
        affectedReporters: Int,
        protocols: [String: Int],
        operations: [ClientHealthOperationStats],
        topErrors: [ClientHealthErrorBreakdown]
    ) {
        self.brand = brand
        self.brandLabel = brandLabel
        self.region = region
        self.regionLabel = regionLabel
        self.total = total
        self.ok = ok
        self.error = error
        self.successRate = successRate
        self.totalReporters = totalReporters
        self.affectedReporters = affectedReporters
        self.protocols = protocols
        self.operations = operations
        self.topErrors = topErrors
    }
}

public struct ClientHealthVersionSummary: Codable, Sendable, Equatable {
    public let appVersion: String
    public let buildNumber: String
    public let total: Int
    public let ok: Int
    public let error: Int
    public let successRate: Double
    public let reporters: Int

    public init(
        appVersion: String,
        buildNumber: String,
        total: Int,
        ok: Int,
        error: Int,
        successRate: Double,
        reporters: Int
    ) {
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.total = total
        self.ok = ok
        self.error = error
        self.successRate = successRate
        self.reporters = reporters
    }
}

public struct ClientHealthAdminResponse: Codable, Sendable, Equatable {
    public let range: String
    public let generatedAt: Int64
    public let filterVersion: String?
    public let filterMode: String?
    public let totalCalls: Int
    public let okCalls: Int
    public let errorCalls: Int
    public let overallSuccessRate: Double
    public let totalReporters: Int
    public let availableVersions: [String]
    public let regions: [ClientHealthRegionAdminSummary]
    public let versions: [ClientHealthVersionSummary]

    public init(
        range: String,
        generatedAt: Int64,
        filterVersion: String?,
        filterMode: String?,
        totalCalls: Int,
        okCalls: Int,
        errorCalls: Int,
        overallSuccessRate: Double,
        totalReporters: Int,
        availableVersions: [String],
        regions: [ClientHealthRegionAdminSummary],
        versions: [ClientHealthVersionSummary]
    ) {
        self.range = range
        self.generatedAt = generatedAt
        self.filterVersion = filterVersion
        self.filterMode = filterMode
        self.totalCalls = totalCalls
        self.okCalls = okCalls
        self.errorCalls = errorCalls
        self.overallSuccessRate = overallSuccessRate
        self.totalReporters = totalReporters
        self.availableVersions = availableVersions
        self.regions = regions
        self.versions = versions
    }
}

// MARK: - Public K-Anonymized Status Models

public enum PublicHealthState: String, Codable, Sendable, Equatable {
    case healthy
    case degraded
    case issues
    case noData = "no_data"

    public static func from(successRate: Double) -> PublicHealthState {
        if successRate >= 0.85 { return .healthy }
        if successRate >= 0.50 { return .degraded }
        return .issues
    }
}

public enum PublicActivityTier: String, Codable, Sendable, Equatable {
    case none
    case low
    case medium
    case high

    public static func from(reporters: Int, calls: Int, minReporters: Int, minCalls: Int) -> PublicActivityTier {
        guard reporters >= minReporters && calls >= minCalls else { return .none }
        if reporters >= 25 || calls >= 500 { return .high }
        if reporters >= 8 || calls >= 100 { return .medium }
        return .low
    }
}

public struct PublicCategoryStatus: Codable, Sendable, Equatable {
    public let status: PublicHealthState
    public let successRate: Int?

    public init(status: PublicHealthState, successRate: Int?) {
        self.status = status
        self.successRate = successRate
    }
}

public struct PublicRegionOperations: Codable, Sendable, Equatable {
    public let login: PublicCategoryStatus
    public let status: PublicCategoryStatus
    public let commands: PublicCategoryStatus

    public init(login: PublicCategoryStatus, status: PublicCategoryStatus, commands: PublicCategoryStatus) {
        self.login = login
        self.status = status
        self.commands = commands
    }
}

public struct PublicRegionStatusEntry: Codable, Sendable, Equatable {
    public let brand: String
    public let brandLabel: String
    public let region: String
    public let regionLabel: String
    public let isBeta: Bool
    public let status: PublicHealthState
    public let successRate: Int?
    public let activity: PublicActivityTier
    public let operations: PublicRegionOperations

    public init(
        brand: String,
        brandLabel: String,
        region: String,
        regionLabel: String,
        isBeta: Bool,
        status: PublicHealthState,
        successRate: Int?,
        activity: PublicActivityTier,
        operations: PublicRegionOperations
    ) {
        self.brand = brand
        self.brandLabel = brandLabel
        self.region = region
        self.regionLabel = regionLabel
        self.isBeta = isBeta
        self.status = status
        self.successRate = successRate
        self.activity = activity
        self.operations = operations
    }
}

public struct PublicRegionalStatusResponse: Codable, Sendable, Equatable {
    public let windowDays: Int
    public let updatedAt: Int64
    public let minReporters: Int
    public let regions: [PublicRegionStatusEntry]

    public init(windowDays: Int, updatedAt: Int64, minReporters: Int, regions: [PublicRegionStatusEntry]) {
        self.windowDays = windowDays
        self.updatedAt = updatedAt
        self.minReporters = minReporters
        self.regions = regions
    }
}
