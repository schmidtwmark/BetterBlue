import BetterBlueServerShared
import Crypto
import Foundation
import Logging

public struct TickSummary: Sendable, Equatable {
    public let activeWakeups: Int
    public let wakeupsSent: Int
    public let wakeupsSkipped: Int
    public let wakeupsExpired: Int
    public let nightlySent: Int
    public let nightlyTotal: Int
}

public enum RelayOutcome<Value: Sendable>: Sendable {
    case ok(Value)
    case badRequest(ErrorResponse)
    case notFound(ErrorResponse)
    case payloadTooLarge(ErrorResponse)
    case tooManyRequests(ErrorResponse)
    case badGateway(ErrorResponse)
    case internalError(ErrorResponse)
}

public actor RelayEngine {
    public static let defaultChargingIntervalMinutes = 10
    public static let minChargingIntervalMinutes = 2
    public static let maxChargingIntervalMinutes = 30
    public static let debugIntervalMinutes = 1
    public static let supportedActivityTypes = ["charging", "debug"]
    public static let registrationLifetimeMinutes: Double = 480
    public static let maxStartDelayMs: Int64 = 24 * 60 * 60 * 1000
    public static let intervalJitterMinutes: Double = 0.5
    public static let maxLiveActivityPayloadBytes = 4096

    private let store: any RelayStore
    private let apns: any APNSSender
    private let config: RelayConfig
    private let logger: Logger
    private let startedAt: Date

    private let relayTokenRateLimiter: SlidingWindowRateLimiter
    private let relayIPRateLimiter: SlidingWindowRateLimiter
    /// Separate from `relayIPRateLimiter` so registrations and pushes from one
    /// address do not consume each other's budget.
    private let registrationIPRateLimiter: SlidingWindowRateLimiter
    private let clientHealthIPRateLimiter: SlidingWindowRateLimiter

    private var totalWakeupsSent = 0
    private var totalNightlySent = 0
    private var totalLiveActivityPushesRelayed = 0
    private var totalInvalidTokensRemoved = 0
    private var totalExpiredRemoved = 0

    private var cachedTelemetrySalt: String?
    private var lastTelemetryPruneSec: Int64 = 0
    private var cachedPublicStatus: (expiresAt: Date, response: PublicRegionalStatusResponse)?
    private static let telemetryRetentionSeconds: Int64 = 95 * 24 * 3600
    private static let publicStatusCacheSeconds: TimeInterval = 300

    public init(
        store: any RelayStore,
        apns: any APNSSender,
        config: RelayConfig,
        logger: Logger = Logger(label: "betterblue.push-relay"),
        relayTokenRateLimiter: SlidingWindowRateLimiter = SlidingWindowRateLimiter(maxRequests: 10, windowSeconds: 60),
        relayIPRateLimiter: SlidingWindowRateLimiter = SlidingWindowRateLimiter(maxRequests: 60, windowSeconds: 60),
        registrationIPRateLimiter: SlidingWindowRateLimiter = SlidingWindowRateLimiter(maxRequests: 60, windowSeconds: 60),
        clientHealthIPRateLimiter: SlidingWindowRateLimiter = SlidingWindowRateLimiter(maxRequests: 6, windowSeconds: 3600),
        startedAt: Date = Date()
    ) {
        self.store = store
        self.apns = apns
        self.config = config
        self.logger = logger
        self.relayTokenRateLimiter = relayTokenRateLimiter
        self.relayIPRateLimiter = relayIPRateLimiter
        self.registrationIPRateLimiter = registrationIPRateLimiter
        self.clientHealthIPRateLimiter = clientHealthIPRateLimiter
        self.startedAt = startedAt
    }

    public static func resolveIntervalMinutes(activityType: String, requested: Double?) -> Int {
        if activityType == "debug" { return debugIntervalMinutes }
        guard let requested, let rounded: Int = PushValidation.integer(requested) else {
            return defaultChargingIntervalMinutes
        }
        return min(maxChargingIntervalMinutes, max(minChargingIntervalMinutes, rounded))
    }

    // MARK: - Health & Stats

    public func health(now: Date = Date()) -> HealthResponse {
        HealthResponse(
            status: "ok",
            environment: config.apnsEnvironment,
            apnsConfigured: apns.isConfigured,
            uptimeSeconds: max(0, Int(now.timeIntervalSince(startedAt))),
            latestServerVersion: config.latestServerVersion,
            latestServerReleaseNotes: config.latestServerReleaseNotes
        )
    }

    public func stats(now: Date = Date()) async throws -> RelayStatsResponse {
        let wakeups = try await store.listWakeups()
        let nightlies = try await store.listNightlies()
        return RelayStatsResponse(
            environment: config.apnsEnvironment,
            uptimeSeconds: max(0, Int(now.timeIntervalSince(startedAt))),
            activeWakeups: wakeups.count,
            nightlyRegistrations: nightlies.count,
            totalWakeupsSent: totalWakeupsSent,
            totalNightlySent: totalNightlySent,
            totalLiveActivityPushesRelayed: totalLiveActivityPushesRelayed,
            totalInvalidTokensRemoved: totalInvalidTokensRemoved,
            totalExpiredRemoved: totalExpiredRemoved
        )
    }

    public func metrics(range: TelemetryRange, now: Date = Date()) async throws -> RelayMetricsResponse {
        let nowSec = Int64(now.timeIntervalSince1970)
        let bucketSec = range.bucketSeconds
        let currentDisplayBucket = (nowSec / bucketSec) * bucketSec
        let bucketCount = max(1, Int(range.windowSeconds / bucketSec))
        let startBucket = currentDisplayBucket - Int64(bucketCount - 1) * bucketSec
        let last24hCutoff = ((nowSec - 24 * 3600) / 3600) * 3600
        let querySinceSec = min(startBucket, last24hCutoff)

        let wakeups = try await store.listWakeups()
        let nightlies = try await store.listNightlies()
        let bucketRows = try await store.queryTelemetryBuckets(sinceSec: querySinceSec)
        let clientRows = try await store.queryTelemetryClients(sinceSec: querySinceSec)

        struct BucketAcc {
            var directRequests = 0
            var selfHostedRequests = 0
            var directClients: Set<String> = []
            var selfHostedClients: Set<String> = []
            var byType: [String: Int] = [:]
            var byOutcome: [String: Int] = [:]
        }
        var displayBuckets: [Int64: BucketAcc] = [:]
        var orderedTimestamps: [Int64] = []
        orderedTimestamps.reserveCapacity(bucketCount)
        for i in 0..<bucketCount {
            let ts = startBucket + Int64(i) * bucketSec
            orderedTimestamps.append(ts)
            displayBuckets[ts] = BucketAcc()
        }

        struct TypeAcc {
            var mode: TelemetryMode
            var total = 0
            var ok = 0
            var invalidToken = 0
            var rateLimited = 0
            var error = 0
        }
        var typeBreakdown: [TelemetryRequestType: TypeAcc] = [:]

        var totalRequests = 0
        var directRequests = 0
        var selfHostedRequests = 0
        var okCount = 0
        var invalidTokenCount = 0
        var rateLimitedCount = 0
        var errorCount = 0

        for row in bucketRows where row.bucketStartSec >= startBucket {
            let alignedTs = (row.bucketStartSec / bucketSec) * bucketSec
            guard displayBuckets[alignedTs] != nil else { continue }

            totalRequests += row.count
            switch row.mode {
            case .direct:
                directRequests += row.count
                displayBuckets[alignedTs]?.directRequests += row.count
            case .selfHosted:
                selfHostedRequests += row.count
                displayBuckets[alignedTs]?.selfHostedRequests += row.count
            }

            displayBuckets[alignedTs]?.byType[row.requestType.rawValue, default: 0] += row.count
            displayBuckets[alignedTs]?.byOutcome[row.outcome.rawValue, default: 0] += row.count

            var acc = typeBreakdown[row.requestType] ?? TypeAcc(mode: row.mode)
            acc.total += row.count
            switch row.outcome {
            case .ok:
                okCount += row.count
                acc.ok += row.count
            case .invalidToken:
                invalidTokenCount += row.count
                acc.invalidToken += row.count
            case .rateLimited:
                rateLimitedCount += row.count
                acc.rateLimited += row.count
            case .error:
                errorCount += row.count
                acc.error += row.count
            }
            typeBreakdown[row.requestType] = acc
        }

        var rangeDirectClients: Set<String> = []
        var rangeSelfHostedClients: Set<String> = []
        var last24hDirectClients: Set<String> = []
        var last24hSelfHostedClients: Set<String> = []

        for row in clientRows {
            if row.bucketStartSec >= last24hCutoff {
                switch row.mode {
                case .direct: last24hDirectClients.insert(row.clientHash)
                case .selfHosted: last24hSelfHostedClients.insert(row.clientHash)
                }
            }
            if row.bucketStartSec >= startBucket {
                let alignedTs = (row.bucketStartSec / bucketSec) * bucketSec
                switch row.mode {
                case .direct:
                    rangeDirectClients.insert(row.clientHash)
                    displayBuckets[alignedTs]?.directClients.insert(row.clientHash)
                case .selfHosted:
                    rangeSelfHostedClients.insert(row.clientHash)
                    displayBuckets[alignedTs]?.selfHostedClients.insert(row.clientHash)
                }
            }
        }

        let series: [RelayMetricsSeriesPoint] = orderedTimestamps.map { ts in
            let acc = displayBuckets[ts] ?? BucketAcc()
            let uniqueTotal = acc.directClients.union(acc.selfHostedClients).count
            return RelayMetricsSeriesPoint(
                timestamp: ts,
                directRequests: acc.directRequests,
                selfHostedRequests: acc.selfHostedRequests,
                uniqueTotal: uniqueTotal,
                uniqueDirect: acc.directClients.count,
                uniqueSelfHosted: acc.selfHostedClients.count,
                byType: acc.byType,
                byOutcome: acc.byOutcome
            )
        }

        let breakdown: [RelayMetricsTypeBreakdown] = typeBreakdown
            .map { reqType, acc in
                RelayMetricsTypeBreakdown(
                    requestType: reqType.rawValue,
                    label: reqType.displayLabel,
                    mode: acc.mode.rawValue,
                    total: acc.total,
                    ok: acc.ok,
                    invalidToken: acc.invalidToken,
                    rateLimited: acc.rateLimited,
                    error: acc.error
                )
            }
            .sorted { lhs, rhs in
                if lhs.total != rhs.total { return lhs.total > rhs.total }
                return lhs.requestType < rhs.requestType
            }

        let unique24h = last24hDirectClients.union(last24hSelfHostedClients).count
        let uniqueRange = rangeDirectClients.union(rangeSelfHostedClients).count

        return RelayMetricsResponse(
            environment: config.apnsEnvironment,
            apnsConfigured: apns.isConfigured,
            uptimeSeconds: max(0, Int(now.timeIntervalSince(startedAt))),
            range: range.rawValue,
            bucketSeconds: bucketSec,
            generatedAt: nowSec,
            live: RelayMetricsLive(
                activeWakeups: wakeups.count,
                nightlyRegistrations: nightlies.count,
                uniqueClients24h: unique24h,
                directClients24h: last24hDirectClients.count,
                selfHostedClients24h: last24hSelfHostedClients.count
            ),
            summary: RelayMetricsSummary(
                totalRequests: totalRequests,
                directRequests: directRequests,
                selfHostedRequests: selfHostedRequests,
                uniqueClientsTotal: uniqueRange,
                uniqueClientsDirect: rangeDirectClients.count,
                uniqueClientsSelfHosted: rangeSelfHostedClients.count,
                okCount: okCount,
                invalidTokenCount: invalidTokenCount,
                rateLimitedCount: rateLimitedCount,
                errorCount: errorCount
            ),
            series: series,
            breakdownByType: breakdown
        )
    }

    private func recordTelemetry(
        mode: TelemetryMode,
        requestType: TelemetryRequestType,
        outcome: TelemetryOutcome,
        clientIdentifier: String?,
        now: Date
    ) async {
        let bucketStartSec = (Int64(now.timeIntervalSince1970) / 3600) * 3600
        let hashedClient: String?
        if let clientIdentifier, !clientIdentifier.isEmpty {
            let salt = await loadTelemetrySalt()
            let digest = SHA256.hash(data: Data("\(salt):\(mode.rawValue):\(clientIdentifier)".utf8))
            hashedClient = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        } else {
            hashedClient = nil
        }

        try? await store.recordTelemetry(
            bucketStartSec: bucketStartSec,
            mode: mode,
            requestType: requestType,
            outcome: outcome,
            clientHash: hashedClient
        )
    }

    private func loadTelemetrySalt() async -> String {
        if let existing = cachedTelemetrySalt {
            return existing
        }
        if let loaded = try? await store.telemetrySalt() {
            cachedTelemetrySalt = loaded
            return loaded
        }
        return "fallback"
    }

    // MARK: - Client API Health Telemetry

    private static let baselinePublicRegions: [(brand: ClientHealthBrand, region: ClientHealthRegion, isBeta: Bool)] = [
        (.hyundai, .usa, false),
        (.hyundai, .canada, true),
        (.hyundai, .europe, true),
        (.hyundai, .india, true),
        (.hyundai, .australia, true),
        (.hyundai, .japan, true),
        (.hyundai, .china, true),
        (.hyundai, .brazil, true),
        (.kia, .usa, false),
        (.kia, .canada, true),
        (.kia, .europe, true),
        (.kia, .india, true),
        (.kia, .australia, true),
        (.kia, .newZealand, true),
        (.kia, .china, true),
        (.genesis, .usa, true),
        (.genesis, .canada, true),
        (.genesis, .europe, true),
        (.genesis, .australia, true)
    ]

    public func ingestClientHealth(
        _ req: ClientHealthReportRequest,
        clientIP: String = "unknown",
        now: Date = Date()
    ) async -> RelayOutcome<ClientHealthReportResponse> {
        guard await clientHealthIPRateLimiter.allow(key: clientIP, now: now) else {
            return .tooManyRequests(ErrorResponse(error: "Rate limit exceeded for diagnostics upload"))
        }

        guard req.schemaVersion == 1 else {
            return .badRequest(ErrorResponse(error: "Unsupported schemaVersion"))
        }
        guard ClientHealthValidation.isValidReporterDayToken(req.reporterDayToken) else {
            return .badRequest(ErrorResponse(error: "Invalid reporterDayToken"))
        }
        guard ClientHealthValidation.isValidAppVersion(req.appVersion),
              ClientHealthValidation.isValidBuildNumber(req.buildNumber) else {
            return .badRequest(ErrorResponse(error: "Invalid appVersion or buildNumber"))
        }
        guard !req.buckets.isEmpty, req.buckets.count <= ClientHealthValidation.maxBucketsPerReport else {
            return .badRequest(ErrorResponse(error: "buckets must contain 1...\(ClientHealthValidation.maxBucketsPerReport) items"))
        }

        let nowSec = Int64(now.timeIntervalSince1970)
        let bucketDaySec = (nowSec / 86_400) * 86_400
        let salt = await loadTelemetrySalt()
        // Daily-rotating salted hash: mathematically unlinkable across UTC days.
        let digest = SHA256.hash(data: Data("\(salt):client-health:\(bucketDaySec):\(req.reporterDayToken)".utf8))
        let reporterHash = digest.prefix(8).map { String(format: "%02x", $0) }.joined()

        var bucketRows: [ClientHealthBucketRow] = []
        bucketRows.reserveCapacity(req.buckets.count)
        var reporterRows: [ClientHealthReporterRow] = []
        var seenReporterKeys: Set<String> = []

        for item in req.buckets {
            guard let brand = ClientHealthBrand.parse(item.brand),
                  let region = ClientHealthRegion.parse(item.region),
                  let mode = ClientHealthMode.parse(item.mode),
                  let operation = ClientHealthOperation.parse(item.operation),
                  let outcome = ClientHealthOutcome.parse(item.outcome),
                  (1...ClientHealthValidation.maxCountPerBucket).contains(item.count) else {
                return .badRequest(ErrorResponse(error: "Invalid bucket entry"))
            }

            let errorTypeStr: String
            let errorCodeInt: Int
            if outcome == .ok {
                errorTypeStr = ""
                errorCodeInt = -1
            } else {
                errorTypeStr = (ClientHealthErrorType.parse(item.errorType) ?? .unknown).rawValue
                if let code = item.errorCode {
                    guard (0...ClientHealthValidation.maxErrorCode).contains(code) else {
                        return .badRequest(ErrorResponse(error: "Invalid errorCode"))
                    }
                    errorCodeInt = code
                } else {
                    errorCodeInt = -1
                }
            }

            let proto = ClientHealthProtocol.parse(item.protocolType)
            let latency = ClientHealthLatencyBucket.parse(item.latencyBucket)

            bucketRows.append(ClientHealthBucketRow(
                bucketDaySec: bucketDaySec,
                appVersion: req.appVersion,
                buildNumber: req.buildNumber,
                brand: brand,
                region: region,
                protocolType: proto,
                mode: mode,
                operation: operation,
                outcome: outcome,
                errorType: errorTypeStr,
                errorCode: errorCodeInt,
                latencyBucket: latency,
                count: item.count
            ))

            let rKey = "\(brand.rawValue)|\(region.rawValue)|\(operation.rawValue)|\(outcome.rawValue)"
            if seenReporterKeys.insert(rKey).inserted {
                reporterRows.append(ClientHealthReporterRow(
                    bucketDaySec: bucketDaySec,
                    appVersion: req.appVersion,
                    brand: brand,
                    region: region,
                    operation: operation,
                    outcome: outcome,
                    reporterHash: reporterHash
                ))
            }
        }

        do {
            try await store.recordClientHealth(buckets: bucketRows, reporters: reporterRows)
            return .ok(ClientHealthReportResponse(accepted: true, bucketsAccepted: bucketRows.count))
        } catch {
            logger.error("Failed storing client health telemetry: \(error)")
            return .internalError(ErrorResponse(error: "Failed to persist diagnostics"))
        }
    }

    public func clientHealthAdmin(
        range: TelemetryRange,
        version: String? = nil,
        mode: String? = nil,
        now: Date = Date()
    ) async throws -> ClientHealthAdminResponse {
        let nowSec = Int64(now.timeIntervalSince1970)
        let sinceSec = ((nowSec - range.windowSeconds) / 86_400) * 86_400
        let allBuckets = try await store.queryClientHealthBuckets(sinceSec: sinceSec)
        let allReporters = try await store.queryClientHealthReporters(sinceSec: sinceSec)

        let normalizedVersion = (version?.isEmpty == false && version != "all") ? version : nil
        let parsedMode = mode.flatMap { ($0.isEmpty || $0 == "all") ? nil : ClientHealthMode.parse($0) }

        var availableVersionsSet: Set<String> = []
        for b in allBuckets {
            availableVersionsSet.insert(b.appVersion)
        }
        let availableVersions = availableVersionsSet.sorted(by: >)

        let filteredBuckets = allBuckets.filter { row in
            if let normalizedVersion, row.appVersion != normalizedVersion { return false }
            if let parsedMode, row.mode != parsedMode { return false }
            return true
        }
        let filteredReporters = allReporters.filter { row in
            if let normalizedVersion, row.appVersion != normalizedVersion { return false }
            return true
        }

        struct ErrorKey: Hashable {
            let errorType: String
            let errorCode: Int
        }
        struct OpAcc {
            var ok = 0
            var error = 0
            var affectedReporters: Set<String> = []
            var errors: [ErrorKey: Int] = [:]
        }
        struct RegionKey: Hashable {
            let brand: ClientHealthBrand
            let region: ClientHealthRegion
        }
        struct RegionAcc {
            var ok = 0
            var error = 0
            var allReporters: Set<String> = []
            var affectedReporters: Set<String> = []
            var protocols: [String: Int] = [:]
            var ops: [ClientHealthOperation: OpAcc] = [:]
            var errors: [ErrorKey: Int] = [:]
        }
        struct VersionKey: Hashable {
            let appVersion: String
            let buildNumber: String
        }
        struct VersionAcc {
            var ok = 0
            var error = 0
        }

        var regionMap: [RegionKey: RegionAcc] = [:]
        var versionMap: [VersionKey: VersionAcc] = [:]
        var versionReporters: [String: Set<String>] = [:]
        var totalOk = 0
        var totalError = 0
        var globalReporters: Set<String> = []

        for row in filteredBuckets {
            let rKey = RegionKey(brand: row.brand, region: row.region)
            var rAcc = regionMap[rKey] ?? RegionAcc()
            var oAcc = rAcc.ops[row.operation] ?? OpAcc()
            let vKey = VersionKey(appVersion: row.appVersion, buildNumber: row.buildNumber)
            var vAcc = versionMap[vKey] ?? VersionAcc()

            if row.outcome == .ok {
                totalOk += row.count
                rAcc.ok += row.count
                oAcc.ok += row.count
                vAcc.ok += row.count
            } else {
                totalError += row.count
                rAcc.error += row.count
                oAcc.error += row.count
                vAcc.error += row.count
                let eKey = ErrorKey(
                    errorType: row.errorType.isEmpty ? "unknown" : row.errorType,
                    errorCode: row.errorCode
                )
                rAcc.errors[eKey, default: 0] += row.count
                oAcc.errors[eKey, default: 0] += row.count
            }
            rAcc.protocols[row.protocolType.rawValue, default: 0] += row.count
            rAcc.ops[row.operation] = oAcc
            regionMap[rKey] = rAcc
            versionMap[vKey] = vAcc
        }

        for rep in filteredReporters {
            let token = "\(rep.bucketDaySec):\(rep.reporterHash)"
            globalReporters.insert(token)
            versionReporters[rep.appVersion, default: []].insert(token)
            let rKey = RegionKey(brand: rep.brand, region: rep.region)
            if var rAcc = regionMap[rKey] {
                rAcc.allReporters.insert(token)
                if rep.outcome == .error {
                    rAcc.affectedReporters.insert(token)
                    var oAcc = rAcc.ops[rep.operation] ?? OpAcc()
                    oAcc.affectedReporters.insert(token)
                    rAcc.ops[rep.operation] = oAcc
                }
                regionMap[rKey] = rAcc
            }
        }

        let topErrorsFn: ([ErrorKey: Int]) -> [ClientHealthErrorBreakdown] = { map in
            map.map { key, count in
                ClientHealthErrorBreakdown(
                    errorType: key.errorType,
                    errorCode: key.errorCode >= 0 ? key.errorCode : nil,
                    count: count
                )
            }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.errorType < $1.errorType }
            .prefix(5)
            .map { $0 }
        }

        let regions: [ClientHealthRegionAdminSummary] = regionMap.map { key, acc in
            let total = acc.ok + acc.error
            let rate = total > 0 ? Double(acc.ok) / Double(total) : 0
            let opList: [ClientHealthOperationStats] = acc.ops.map { op, oAcc in
                let oTotal = oAcc.ok + oAcc.error
                return ClientHealthOperationStats(
                    operation: op.rawValue,
                    label: op.displayLabel,
                    total: oTotal,
                    ok: oAcc.ok,
                    error: oAcc.error,
                    successRate: oTotal > 0 ? Double(oAcc.ok) / Double(oTotal) : 0,
                    affectedReporters: oAcc.affectedReporters.count,
                    topErrors: topErrorsFn(oAcc.errors)
                )
            }.sorted { lhs, rhs in
                if lhs.error != rhs.error { return lhs.error > rhs.error }
                return lhs.total > rhs.total
            }

            return ClientHealthRegionAdminSummary(
                brand: key.brand.rawValue,
                brandLabel: key.brand.displayName,
                region: key.region.rawValue,
                regionLabel: key.region.displayName,
                total: total,
                ok: acc.ok,
                error: acc.error,
                successRate: rate,
                totalReporters: acc.allReporters.count,
                affectedReporters: acc.affectedReporters.count,
                protocols: acc.protocols,
                operations: opList,
                topErrors: topErrorsFn(acc.errors)
            )
        }.sorted { lhs, rhs in
            if lhs.total != rhs.total { return lhs.total > rhs.total }
            if lhs.brand != rhs.brand { return lhs.brand < rhs.brand }
            return lhs.region < rhs.region
        }

        let versions: [ClientHealthVersionSummary] = versionMap.map { key, acc in
            let total = acc.ok + acc.error
            return ClientHealthVersionSummary(
                appVersion: key.appVersion,
                buildNumber: key.buildNumber,
                total: total,
                ok: acc.ok,
                error: acc.error,
                successRate: total > 0 ? Double(acc.ok) / Double(total) : 0,
                reporters: versionReporters[key.appVersion]?.count ?? 0
            )
        }.sorted { lhs, rhs in
            if lhs.appVersion != rhs.appVersion { return lhs.appVersion > rhs.appVersion }
            return (Int(lhs.buildNumber) ?? 0) > (Int(rhs.buildNumber) ?? 0)
        }

        let totalCalls = totalOk + totalError
        return ClientHealthAdminResponse(
            range: range.rawValue,
            generatedAt: nowSec,
            filterVersion: normalizedVersion,
            filterMode: parsedMode?.rawValue,
            totalCalls: totalCalls,
            okCalls: totalOk,
            errorCalls: totalError,
            overallSuccessRate: totalCalls > 0 ? Double(totalOk) / Double(totalCalls) : 0,
            totalReporters: globalReporters.count,
            availableVersions: availableVersions,
            regions: regions,
            versions: versions
        )
    }

    public func publicRegionalStatus(
        windowDays: Int = 7,
        minReporters: Int = 3,
        minCalls: Int = 10,
        bypassCache: Bool = false,
        now: Date = Date()
    ) async throws -> PublicRegionalStatusResponse {
        let isDefaultQuery = windowDays == 7 && minReporters == 3 && minCalls == 10
        if !bypassCache, isDefaultQuery, let cached = cachedPublicStatus, now < cached.expiresAt {
            return cached.response
        }

        let nowSec = Int64(now.timeIntervalSince1970)
        let sinceSec = ((nowSec - Int64(windowDays) * 86_400) / 86_400) * 86_400
        let buckets = try await store.queryClientHealthBuckets(sinceSec: sinceSec)
        let reporters = try await store.queryClientHealthReporters(sinceSec: sinceSec)

        struct RegionKey: Hashable {
            let brand: ClientHealthBrand
            let region: ClientHealthRegion
        }
        struct CatAcc {
            var ok = 0
            var error = 0
            var reporters: Set<String> = []
        }
        struct RegionAcc {
            var ok = 0
            var error = 0
            var reporters: Set<String> = []
            var categories: [ClientHealthPublicCategory: CatAcc] = [:]
        }

        var map: [RegionKey: RegionAcc] = [:]
        for row in buckets {
            let key = RegionKey(brand: row.brand, region: row.region)
            var acc = map[key] ?? RegionAcc()
            let cat = row.operation.publicCategory
            var catAcc = acc.categories[cat] ?? CatAcc()
            if row.outcome == .ok {
                acc.ok += row.count
                catAcc.ok += row.count
            } else {
                acc.error += row.count
                catAcc.error += row.count
            }
            acc.categories[cat] = catAcc
            map[key] = acc
        }
        for rep in reporters {
            let key = RegionKey(brand: rep.brand, region: rep.region)
            let token = "\(rep.bucketDaySec):\(rep.reporterHash)"
            var acc = map[key] ?? RegionAcc()
            acc.reporters.insert(token)
            let cat = rep.operation.publicCategory
            var catAcc = acc.categories[cat] ?? CatAcc()
            catAcc.reporters.insert(token)
            acc.categories[cat] = catAcc
            map[key] = acc
        }

        var orderedKeys: [(brand: ClientHealthBrand, region: ClientHealthRegion, isBeta: Bool)] = Self.baselinePublicRegions
        var seen: Set<RegionKey> = Set(orderedKeys.map { RegionKey(brand: $0.brand, region: $0.region) })
        for key in map.keys.sorted(by: { ($0.brand.rawValue, $0.region.rawValue) < ($1.brand.rawValue, $1.region.rawValue) }) {
            if seen.insert(key).inserted {
                orderedKeys.append((key.brand, key.region, true))
            }
        }

        func evalCategory(_ catAcc: CatAcc?) -> PublicCategoryStatus {
            guard let catAcc else { return PublicCategoryStatus(status: .noData, successRate: nil) }
            let total = catAcc.ok + catAcc.error
            guard catAcc.reporters.count >= minReporters, total >= minCalls else {
                return PublicCategoryStatus(status: .noData, successRate: nil)
            }
            let rate = Double(catAcc.ok) / Double(total)
            return PublicCategoryStatus(
                status: PublicHealthState.from(successRate: rate),
                successRate: Int((rate * 100).rounded())
            )
        }

        let entries: [PublicRegionStatusEntry] = orderedKeys.map { spec in
            let key = RegionKey(brand: spec.brand, region: spec.region)
            let acc = map[key]
            let total = (acc?.ok ?? 0) + (acc?.error ?? 0)
            let reporterCount = acc?.reporters.count ?? 0
            let meetsThreshold = reporterCount >= minReporters && total >= minCalls
            let overallRate = meetsThreshold && total > 0 ? Double(acc?.ok ?? 0) / Double(total) : nil
            let overallStatus: PublicHealthState = overallRate.map { PublicHealthState.from(successRate: $0) } ?? .noData
            let activity = PublicActivityTier.from(
                reporters: reporterCount,
                calls: total,
                minReporters: minReporters,
                minCalls: minCalls
            )
            return PublicRegionStatusEntry(
                brand: spec.brand.rawValue,
                brandLabel: spec.brand.displayName,
                region: spec.region.rawValue,
                regionLabel: spec.region.displayName,
                isBeta: spec.isBeta,
                status: overallStatus,
                successRate: overallRate.map { Int(($0 * 100).rounded()) },
                activity: activity,
                operations: PublicRegionOperations(
                    login: evalCategory(acc?.categories[.login]),
                    status: evalCategory(acc?.categories[.status]),
                    commands: evalCategory(acc?.categories[.commands])
                )
            )
        }

        let response = PublicRegionalStatusResponse(
            windowDays: windowDays,
            updatedAt: nowSec,
            minReporters: minReporters,
            regions: entries
        )
        if isDefaultQuery {
            cachedPublicStatus = (now.addingTimeInterval(Self.publicStatusCacheSeconds), response)
        }
        return response
    }

    // MARK: - Wakeup endpoints

    public func registerWakeup(
        _ req: WakeupRegisterRequest,
        clientIP: String = "unknown",
        now: Date = Date()
    ) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToken, PushValidation.isValidPushToken(token) else {
            return .badRequest(ErrorResponse(error: "Invalid or missing pushToken"))
        }

        let resolvedType = req.activityType ?? "charging"
        guard Self.supportedActivityTypes.contains(resolvedType) else {
            return .badRequest(ErrorResponse(
                error: "Unsupported activityType",
                supported: Self.supportedActivityTypes
            ))
        }
        guard await registrationIPRateLimiter.allow(key: clientIP, now: now) else {
            await recordTelemetry(
                mode: .direct,
                requestType: .wakeupRegister,
                outcome: .rateLimited,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            return .tooManyRequests(ErrorResponse(error: "Rate limit exceeded"))
        }

        let startAtMs: Int64? = req.startAt.flatMap { PushValidation.integer($0, rounding: .down) }
        let requestedIntervalMinutes: Int? = req.intervalMinutes.flatMap { PushValidation.integer($0) }
        guard req.startAt == nil || startAtMs != nil,
              req.intervalMinutes == nil || requestedIntervalMinutes != nil else {
            return .badRequest(ErrorResponse(error: "startAt and intervalMinutes must be finite numbers in range"))
        }

        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let delayedStartMs: Int64
        if let candidate = startAtMs {
            if candidate > nowMs && (candidate - nowMs) <= Self.maxStartDelayMs {
                delayedStartMs = candidate
            } else {
                delayedStartMs = 0
            }
        } else {
            delayedStartMs = 0
        }

        let intervalMinutes = Self.resolveIntervalMinutes(
            activityType: resolvedType,
            requested: req.intervalMinutes
        )

        let row = WakeupRow(
            pushToken: token,
            activityType: resolvedType,
            intervalMinutes: intervalMinutes,
            startTimeMs: nowMs,
            startAtMs: delayedStartMs,
            lastPushTimeMs: delayedStartMs > 0 ? 0 : nowMs,
            wakeupCount: 0
        )

        do {
            try await store.upsertWakeup(row)
            await recordTelemetry(
                mode: .direct,
                requestType: .wakeupRegister,
                outcome: .ok,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            let tokenShort = PushValidation.sanitizeForLog(token, maxLength: 12)
            logger.info("Registered wakeup: \(tokenShort)... type=\(resolvedType) interval=\(intervalMinutes)m")
            return .ok(SuccessResponse())
        } catch {
            await recordTelemetry(
                mode: .direct,
                requestType: .wakeupRegister,
                outcome: .error,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            logger.error("Failed to register wakeup: \(error)")
            return .internalError(ErrorResponse(error: "Internal server error"))
        }
    }

    public func unregisterWakeup(_ req: PushTokenRequest, now: Date = Date()) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToken, PushValidation.isValidPushToken(token) else {
            return .badRequest(ErrorResponse(error: "Invalid or missing pushToken"))
        }
        do {
            try await store.deleteWakeup(pushToken: token)
            await recordTelemetry(
                mode: .direct,
                requestType: .wakeupUnregister,
                outcome: .ok,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            return .ok(SuccessResponse())
        } catch {
            await recordTelemetry(
                mode: .direct,
                requestType: .wakeupUnregister,
                outcome: .error,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            logger.error("Failed to unregister wakeup: \(error)")
            return .internalError(ErrorResponse(error: "Internal server error"))
        }
    }

    // MARK: - Nightly endpoints

    public func registerNightly(
        _ req: NightlyRegisterRequest,
        clientIP: String = "unknown",
        now: Date = Date()
    ) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToken,
              PushValidation.isValidPushToken(token),
              let time = req.time, PushValidation.parseClockTime(time) != nil,
              let timeZone = req.timeZone, PushValidation.isValidTimeZone(timeZone) else {
            return .badRequest(ErrorResponse(error: "Expected valid pushToken, time (HH:mm), and timeZone"))
        }
        guard await registrationIPRateLimiter.allow(key: clientIP, now: now) else {
            await recordTelemetry(
                mode: .direct,
                requestType: .nightlyRegister,
                outcome: .rateLimited,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            return .tooManyRequests(ErrorResponse(error: "Rate limit exceeded"))
        }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        do {
            try await store.upsertNightly(deviceToken: token, clockTime: time, timeZone: timeZone, nowMs: nowMs)
            await recordTelemetry(
                mode: .direct,
                requestType: .nightlyRegister,
                outcome: .ok,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            return .ok(SuccessResponse())
        } catch {
            await recordTelemetry(
                mode: .direct,
                requestType: .nightlyRegister,
                outcome: .error,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            logger.error("Failed to register nightly: \(error)")
            return .internalError(ErrorResponse(error: "Internal server error"))
        }
    }

    public func unregisterNightly(_ req: PushTokenRequest, now: Date = Date()) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToken, PushValidation.isValidPushToken(token) else {
            return .badRequest(ErrorResponse(error: "Invalid or missing pushToken"))
        }
        do {
            try await store.deleteNightly(deviceToken: token)
            await recordTelemetry(
                mode: .direct,
                requestType: .nightlyUnregister,
                outcome: .ok,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            return .ok(SuccessResponse())
        } catch {
            await recordTelemetry(
                mode: .direct,
                requestType: .nightlyUnregister,
                outcome: .error,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            logger.error("Failed to unregister nightly: \(error)")
            return .internalError(ErrorResponse(error: "Internal server error"))
        }
    }

    public func ackNightly(_ req: NightlyAckRequest, now: Date = Date()) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToken, PushValidation.isValidPushToken(token) else {
            return .badRequest(ErrorResponse(error: "Invalid or missing pushToken"))
        }
        do {
            guard let row = try await store.getNightly(deviceToken: token),
                  let night = NightlySchedule.nightKey(
                      clockTime: row.clockTime,
                      timeZoneIdentifier: row.timeZone,
                      now: now
                  ) else {
                return .notFound(ErrorResponse(error: "No nightly check registered"))
            }
            let outcome = PushValidation.sanitizeForLog(req.outcome ?? "unknown", maxLength: 32)
            let updated = try await store.ackNightly(deviceToken: token, night: night, outcome: outcome)
            guard updated else {
                return .notFound(ErrorResponse(error: "No nightly check registered"))
            }
            await recordTelemetry(
                mode: .direct,
                requestType: .nightlyAck,
                outcome: .ok,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            return .ok(SuccessResponse())
        } catch {
            await recordTelemetry(
                mode: .direct,
                requestType: .nightlyAck,
                outcome: .error,
                clientIdentifier: "tok:\(token)",
                now: now
            )
            logger.error("Failed to ack nightly: \(error)")
            return .internalError(ErrorResponse(error: "Internal server error"))
        }
    }

    // MARK: - Live Activity Relay endpoints

    /// Legacy push-to-start endpoint (`POST /liveactivity/start`).
    public func startLiveActivity(
        _ req: LiveActivityStartRequest,
        clientIP: String,
        now: Date = Date()
    ) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToStartToken, PushValidation.isValidPushToken(token),
              let attributes = req.attributes, attributes.isObject,
              let contentState = req.contentState, contentState.isObject else {
            return .badRequest(ErrorResponse(error: "Expected pushToStartToken, attributes, and contentState"))
        }
        let pushReq = LiveActivityPushRequest(
            pushToken: token,
            event: .start,
            attributesType: "VehicleActivityAttributes",
            attributes: attributes,
            contentState: contentState,
            staleDate: req.staleDate,
            dismissalDate: nil,
            alert: req.alert ?? LiveActivityAlert(title: "Charging Started", body: "")
        )
        return await pushLiveActivityInternal(
            pushReq,
            clientIP: clientIP,
            telemetryMode: .direct,
            requestTypeOverride: .laStartDirect,
            clientIdentifierOverride: "tok:\(token)",
            now: now
        )
    }

    /// Stateless E2EE Live Activity push relay (`POST /liveactivity/push`).
    /// Forwards `start`, `update`, and `end` events to APNs and stores nothing.
    public func pushLiveActivity(
        _ req: LiveActivityPushRequest,
        clientIP: String,
        now: Date = Date()
    ) async -> RelayOutcome<SuccessResponse> {
        await pushLiveActivityInternal(
            req,
            clientIP: clientIP,
            telemetryMode: .selfHosted,
            requestTypeOverride: nil,
            clientIdentifierOverride: nil,
            now: now
        )
    }

    private func pushLiveActivityInternal(
        _ req: LiveActivityPushRequest,
        clientIP: String,
        telemetryMode: TelemetryMode,
        requestTypeOverride: TelemetryRequestType?,
        clientIdentifierOverride: String?,
        now: Date
    ) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToken, PushValidation.isValidPushToken(token),
              let event = req.event,
              let contentState = req.contentState, contentState.isObject else {
            return .badRequest(ErrorResponse(error: "Expected valid pushToken, event (start|update|end), and contentState object"))
        }
        if event == .start {
            guard let attributes = req.attributes, attributes.isObject else {
                return .badRequest(ErrorResponse(error: "event 'start' requires an attributes object"))
            }
        }
        let staleSec: Int? = req.staleDate.flatMap { PushValidation.integer($0, rounding: .towardZero) }
        let dismissalEpoch: Int? = req.dismissalDate.flatMap { PushValidation.integer($0, rounding: .towardZero) }
        guard req.staleDate == nil || staleSec != nil,
              req.dismissalDate == nil || dismissalEpoch != nil else {
            return .badRequest(ErrorResponse(error: "staleDate and dismissalDate must be finite epoch seconds"))
        }
        guard apns.isConfigured else {
            return .internalError(ErrorResponse(error: "APNs not configured"))
        }

        let reqType: TelemetryRequestType = requestTypeOverride ?? {
            switch event {
            case .start: .laPushStart
            case .update: .laPushUpdate
            case .end: .laPushEnd
            }
        }()
        let clientId: String = clientIdentifierOverride ?? {
            let trimmedIP = clientIP.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedIP.isEmpty && trimmedIP != "unknown" {
                return "ip:\(trimmedIP)"
            }
            return "tok:\(token)"
        }()

        let ipAllowed = await relayIPRateLimiter.allow(key: clientIP, now: now)
        let tokenAllowed = await relayTokenRateLimiter.allow(key: token, now: now)
        guard ipAllowed && tokenAllowed else {
            await recordTelemetry(
                mode: telemetryMode,
                requestType: reqType,
                outcome: .rateLimited,
                clientIdentifier: clientId,
                now: now
            )
            return .tooManyRequests(ErrorResponse(error: "Rate limit exceeded"))
        }

        let nowSec = Int(now.timeIntervalSince1970)
        let staleEpoch: Int? = if let staleSec, staleSec > nowSec { staleSec } else { nil }
        let expirySec = nowSec + 5 * 60

        let resolvedPriority: Int = (event == .update && req.priority == 5) ? 5 : 10

        let result: APNSSendResult
        switch event {
        case .start:
            let attributesType = PushValidation.sanitizeForLog(
                req.attributesType ?? "VehicleActivityAttributes",
                maxLength: 64
            )
            result = await apns.sendLiveActivityStart(
                pushToStartToken: token,
                attributesType: attributesType.isEmpty ? "VehicleActivityAttributes" : attributesType,
                attributes: req.attributes ?? .object([:]),
                contentState: contentState,
                alert: req.alert ?? LiveActivityAlert(title: "BetterBlue", body: "Live Activity started"),
                staleDateEpoch: staleEpoch,
                expiryEpochSeconds: expirySec
            )
        case .update, .end:
            result = await apns.sendLiveActivityUpdateOrEnd(
                deviceToken: token,
                event: event,
                contentState: contentState,
                staleDateEpoch: staleEpoch,
                dismissalDateEpoch: dismissalEpoch,
                alert: req.alert,
                priority: resolvedPriority,
                expiryEpochSeconds: expirySec
            )
        }

        switch result {
        case .sent:
            totalLiveActivityPushesRelayed += 1
            await recordTelemetry(
                mode: telemetryMode,
                requestType: reqType,
                outcome: .ok,
                clientIdentifier: clientId,
                now: now
            )
            logger.info("Relayed Live Activity \(event.rawValue) push (p=\(resolvedPriority)) to \(token.prefix(12))...")
            return .ok(SuccessResponse())
        case .payloadTooLarge:
            await recordTelemetry(
                mode: telemetryMode,
                requestType: reqType,
                outcome: .error,
                clientIdentifier: clientId,
                now: now
            )
            return .payloadTooLarge(ErrorResponse(error: "Payload exceeds 4096-byte APNs limit"))
        case .notConfigured:
            return .internalError(ErrorResponse(error: "APNs not configured"))
        case .failed(let status, let reason, let isInvalidToken):
            await recordTelemetry(
                mode: telemetryMode,
                requestType: reqType,
                outcome: isInvalidToken ? .invalidToken : .error,
                clientIdentifier: clientId,
                now: now
            )
            logger.warning("Live Activity relay APNs rejection (\(status ?? 0)): \(reason)")
            if isInvalidToken {
                return .notFound(ErrorResponse(error: "Invalid or expired push token", apnsReason: reason))
            }
            return .badGateway(ErrorResponse(error: "APNs rejected the push", apnsReason: reason))
        }
    }

    /// Stateless WidgetKit push relay (`POST /widgets/push`).
    /// Sends an empty `apns-push-type: widgets` notification (`content-changed: true`)
    /// so iOS 26 / watchOS 26 widgets reload without waking the main app.
    public func pushWidgetUpdate(
        _ req: WidgetPushRequest,
        clientIP: String,
        now: Date = Date()
    ) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToken, PushValidation.isValidPushToken(token) else {
            return .badRequest(ErrorResponse(error: "Expected valid pushToken"))
        }
        guard apns.isConfigured else {
            return .internalError(ErrorResponse(error: "APNs not configured"))
        }

        let isWatchOS = req.platform?.lowercased() == "watchos"
        let reqType: TelemetryRequestType = isWatchOS ? .widgetPushWatchOS : .widgetPushIOS
        let trimmedIP = clientIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientId = (!trimmedIP.isEmpty && trimmedIP != "unknown") ? "ip:\(trimmedIP)" : "tok:\(token)"

        let ipAllowed = await relayIPRateLimiter.allow(key: clientIP, now: now)
        let tokenAllowed = await relayTokenRateLimiter.allow(key: token, now: now)
        guard ipAllowed && tokenAllowed else {
            await recordTelemetry(
                mode: .selfHosted,
                requestType: reqType,
                outcome: .rateLimited,
                clientIdentifier: clientId,
                now: now
            )
            return .tooManyRequests(ErrorResponse(error: "Rate limit exceeded"))
        }

        let result = await apns.sendWidgetUpdate(deviceToken: token, isWatchOS: isWatchOS)
        switch result {
        case .sent:
            await recordTelemetry(
                mode: .selfHosted,
                requestType: reqType,
                outcome: .ok,
                clientIdentifier: clientId,
                now: now
            )
            logger.info("Relayed \(isWatchOS ? "watchOS" : "iOS") widget push to \(token.prefix(12))...")
            return .ok(SuccessResponse())
        case .payloadTooLarge:
            await recordTelemetry(
                mode: .selfHosted,
                requestType: reqType,
                outcome: .error,
                clientIdentifier: clientId,
                now: now
            )
            return .payloadTooLarge(ErrorResponse(error: "Payload exceeds APNs limit"))
        case .notConfigured:
            return .internalError(ErrorResponse(error: "APNs not configured"))
        case .failed(let status, let reason, let isInvalidToken):
            await recordTelemetry(
                mode: .selfHosted,
                requestType: reqType,
                outcome: isInvalidToken ? .invalidToken : .error,
                clientIdentifier: clientId,
                now: now
            )
            logger.warning("Widget relay APNs rejection (\(status ?? 0)): \(reason)")
            if isInvalidToken {
                return .notFound(ErrorResponse(error: "Invalid or expired widget push token", apnsReason: reason))
            }
            return .badGateway(ErrorResponse(error: "APNs rejected the widget push", apnsReason: reason))
        }
    }

    // MARK: - Periodic Scheduler Tick

    public func tick(now: Date = Date()) async -> TickSummary {
        guard apns.isConfigured else {
            logger.warning("Skipping scheduler tick: APNs not configured")
            return TickSummary(
                activeWakeups: 0, wakeupsSent: 0, wakeupsSkipped: 0,
                wakeupsExpired: 0, nightlySent: 0, nightlyTotal: 0
            )
        }

        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let nowSec = Int(now.timeIntervalSince1970)

        let wakeups: [WakeupRow]
        let nightlies: [NightlyRow]
        do {
            wakeups = try await store.listWakeups()
            nightlies = try await store.listNightlies()
        } catch {
            logger.error("Failed reading relay store during tick: \(error)")
            return TickSummary(
                activeWakeups: 0, wakeupsSent: 0, wakeupsSkipped: 0,
                wakeupsExpired: 0, nightlySent: 0, nightlyTotal: 0
            )
        }

        var sentCount = 0
        var skippedCount = 0
        var expiredCount = 0

        for row in wakeups {
            let activeSinceMs = max(row.startTimeMs, row.startAtMs)
            if nowMs < activeSinceMs {
                skippedCount += 1
                continue
            }

            let minutesSinceStart = Double(nowMs - activeSinceMs) / 60_000.0
            if minutesSinceStart > Self.registrationLifetimeMinutes {
                try? await store.deleteWakeup(pushToken: row.pushToken)
                expiredCount += 1
                totalExpiredRemoved += 1
                continue
            }

            let intervalMinutes = Self.resolveIntervalMinutes(
                activityType: row.activityType,
                requested: Double(row.intervalMinutes)
            )
            let minutesSinceLastPush = Double(nowMs - row.lastPushTimeMs) / 60_000.0
            if row.lastPushTimeMs > 0 && minutesSinceLastPush < Double(intervalMinutes) - Self.intervalJitterMinutes {
                skippedCount += 1
                continue
            }

            let expirySec = nowSec + max(60, intervalMinutes * 60)
            let result = await apns.sendBackgroundWakeup(
                deviceToken: row.pushToken,
                payload: ["liveActivityWakeup": true],
                expiryEpochSeconds: expirySec
            )

            switch result {
            case .sent:
                _ = try? await store.markWakeupSent(
                    pushToken: row.pushToken,
                    expectedStartTimeMs: row.startTimeMs,
                    nowMs: nowMs,
                    newCount: row.wakeupCount + 1
                )
                sentCount += 1
                totalWakeupsSent += 1
                await recordTelemetry(
                    mode: .direct,
                    requestType: .wakeupSent,
                    outcome: .ok,
                    clientIdentifier: "tok:\(row.pushToken)",
                    now: now
                )
            case .failed(_, let reason, let isInvalidToken):
                let short = PushValidation.sanitizeForLog(row.pushToken, maxLength: 8)
                logger.warning("Wakeup APNs error for \(short): \(reason)")
                if isInvalidToken {
                    try? await store.deleteWakeup(pushToken: row.pushToken)
                    totalInvalidTokensRemoved += 1
                }
                await recordTelemetry(
                    mode: .direct,
                    requestType: .wakeupSent,
                    outcome: isInvalidToken ? .invalidToken : .error,
                    clientIdentifier: "tok:\(row.pushToken)",
                    now: now
                )
            case .payloadTooLarge, .notConfigured:
                break
            }
        }

        var nightlySent = 0
        for row in nightlies {
            guard let due = NightlySchedule.attemptDue(for: row, now: now) else { continue }
            let result = await apns.sendBackgroundWakeup(
                deviceToken: row.deviceToken,
                payload: ["nightlyChargeCheck": true],
                expiryEpochSeconds: nowSec + 5 * 60
            )
            switch result {
            case .sent:
                _ = try? await store.markNightlySent(
                    deviceToken: row.deviceToken,
                    night: due.night,
                    attempt: due.attempt
                )
                nightlySent += 1
                totalNightlySent += 1
                await recordTelemetry(
                    mode: .direct,
                    requestType: .nightlySent,
                    outcome: .ok,
                    clientIdentifier: "tok:\(row.deviceToken)",
                    now: now
                )
            case .failed(_, let reason, let isInvalidToken):
                let short = PushValidation.sanitizeForLog(row.deviceToken, maxLength: 8)
                logger.warning("Nightly APNs error for \(short): \(reason)")
                if isInvalidToken {
                    try? await store.deleteNightly(deviceToken: row.deviceToken)
                    totalInvalidTokensRemoved += 1
                }
                await recordTelemetry(
                    mode: .direct,
                    requestType: .nightlySent,
                    outcome: isInvalidToken ? .invalidToken : .error,
                    clientIdentifier: "tok:\(row.deviceToken)",
                    now: now
                )
            case .payloadTooLarge, .notConfigured:
                break
            }
        }

        let nowSec64 = Int64(nowSec)
        if nowSec64 - lastTelemetryPruneSec >= 3600 {
            lastTelemetryPruneSec = nowSec64
            try? await store.pruneTelemetry(beforeSec: nowSec64 - Self.telemetryRetentionSeconds)
        }

        if sentCount > 0 || expiredCount > 0 || nightlySent > 0 {
            logger.info("Tick: \(wakeups.count) active · sent \(sentCount) · skipped \(skippedCount) · expired \(expiredCount) · nightly \(nightlySent)/\(nightlies.count)")
        }

        return TickSummary(
            activeWakeups: wakeups.count,
            wakeupsSent: sentCount,
            wakeupsSkipped: skippedCount,
            wakeupsExpired: expiredCount,
            nightlySent: nightlySent,
            nightlyTotal: nightlies.count
        )
    }
}
