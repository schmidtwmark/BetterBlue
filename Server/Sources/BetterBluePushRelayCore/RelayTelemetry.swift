import Foundation

public enum TelemetryMode: String, Codable, Sendable, CaseIterable {
    case direct
    case selfHosted = "self_hosted"
}

public enum TelemetryRequestType: String, Codable, Sendable, CaseIterable {
    case wakeupRegister = "wakeup_register"
    case wakeupUnregister = "wakeup_unregister"
    case wakeupSent = "wakeup_sent"
    case nightlyRegister = "nightly_register"
    case nightlyUnregister = "nightly_unregister"
    case nightlyAck = "nightly_ack"
    case nightlySent = "nightly_sent"
    case laStartDirect = "la_start_direct"
    case laPushStart = "la_push_start"
    case laPushUpdate = "la_push_update"
    case laPushEnd = "la_push_end"
    case widgetPushIOS = "widget_push_ios"
    case widgetPushWatchOS = "widget_push_watchos"

    public var displayLabel: String {
        switch self {
        case .wakeupRegister: "Wakeup Register"
        case .wakeupUnregister: "Wakeup Unregister"
        case .wakeupSent: "Wakeup Push Sent"
        case .nightlyRegister: "Nightly Register"
        case .nightlyUnregister: "Nightly Unregister"
        case .nightlyAck: "Nightly Ack"
        case .nightlySent: "Nightly Push Sent"
        case .laStartDirect: "LA Push-to-Start (Direct)"
        case .laPushStart: "LA Push Start (E2EE)"
        case .laPushUpdate: "LA Push Update (E2EE)"
        case .laPushEnd: "LA Push End (E2EE)"
        case .widgetPushIOS: "Widget Push (iOS)"
        case .widgetPushWatchOS: "Widget Push (watchOS)"
        }
    }

    public var defaultMode: TelemetryMode {
        switch self {
        case .wakeupRegister, .wakeupUnregister, .wakeupSent,
             .nightlyRegister, .nightlyUnregister, .nightlyAck, .nightlySent,
             .laStartDirect:
            return .direct
        case .laPushStart, .laPushUpdate, .laPushEnd,
             .widgetPushIOS, .widgetPushWatchOS:
            return .selfHosted
        }
    }
}

public enum TelemetryOutcome: String, Codable, Sendable, CaseIterable {
    case ok
    case invalidToken = "invalid_token"
    case rateLimited = "rate_limited"
    case error
}

public enum TelemetryRange: String, Codable, Sendable, CaseIterable {
    case hours24 = "24h"
    case days7 = "7d"
    case days30 = "30d"
    case days90 = "90d"

    public static func parse(_ raw: String?) -> TelemetryRange {
        guard let raw else { return .hours24 }
        return TelemetryRange(rawValue: raw.lowercased()) ?? .hours24
    }

    /// Total lookback window in seconds.
    public var windowSeconds: Int64 {
        switch self {
        case .hours24: 24 * 3600
        case .days7: 7 * 24 * 3600
        case .days30: 30 * 24 * 3600
        case .days90: 90 * 24 * 3600
        }
    }

    /// Display aggregation bucket width in seconds.
    public var bucketSeconds: Int64 {
        switch self {
        case .hours24: 3600          // 1 hour (24 buckets)
        case .days7: 6 * 3600        // 6 hours (28 buckets)
        case .days30: 24 * 3600      // 1 day (30 buckets)
        case .days90: 24 * 3600      // 1 day (90 buckets)
        }
    }
}

public struct TelemetryBucketRow: Sendable, Equatable {
    public let bucketStartSec: Int64
    public let mode: TelemetryMode
    public let requestType: TelemetryRequestType
    public let outcome: TelemetryOutcome
    public let count: Int

    public init(
        bucketStartSec: Int64,
        mode: TelemetryMode,
        requestType: TelemetryRequestType,
        outcome: TelemetryOutcome,
        count: Int
    ) {
        self.bucketStartSec = bucketStartSec
        self.mode = mode
        self.requestType = requestType
        self.outcome = outcome
        self.count = count
    }
}

public struct TelemetryClientRow: Sendable, Equatable {
    public let bucketStartSec: Int64
    public let mode: TelemetryMode
    public let clientHash: String

    public init(bucketStartSec: Int64, mode: TelemetryMode, clientHash: String) {
        self.bucketStartSec = bucketStartSec
        self.mode = mode
        self.clientHash = clientHash
    }
}

public struct RelayMetricsLive: Codable, Sendable, Equatable {
    public let activeWakeups: Int
    public let nightlyRegistrations: Int
    public let uniqueClients24h: Int
    public let directClients24h: Int
    public let selfHostedClients24h: Int

    public init(
        activeWakeups: Int,
        nightlyRegistrations: Int,
        uniqueClients24h: Int,
        directClients24h: Int,
        selfHostedClients24h: Int
    ) {
        self.activeWakeups = activeWakeups
        self.nightlyRegistrations = nightlyRegistrations
        self.uniqueClients24h = uniqueClients24h
        self.directClients24h = directClients24h
        self.selfHostedClients24h = selfHostedClients24h
    }
}

public struct RelayMetricsSummary: Codable, Sendable, Equatable {
    public let totalRequests: Int
    public let directRequests: Int
    public let selfHostedRequests: Int
    public let uniqueClientsTotal: Int
    public let uniqueClientsDirect: Int
    public let uniqueClientsSelfHosted: Int
    public let okCount: Int
    public let invalidTokenCount: Int
    public let rateLimitedCount: Int
    public let errorCount: Int

    public init(
        totalRequests: Int,
        directRequests: Int,
        selfHostedRequests: Int,
        uniqueClientsTotal: Int,
        uniqueClientsDirect: Int,
        uniqueClientsSelfHosted: Int,
        okCount: Int,
        invalidTokenCount: Int,
        rateLimitedCount: Int,
        errorCount: Int
    ) {
        self.totalRequests = totalRequests
        self.directRequests = directRequests
        self.selfHostedRequests = selfHostedRequests
        self.uniqueClientsTotal = uniqueClientsTotal
        self.uniqueClientsDirect = uniqueClientsDirect
        self.uniqueClientsSelfHosted = uniqueClientsSelfHosted
        self.okCount = okCount
        self.invalidTokenCount = invalidTokenCount
        self.rateLimitedCount = rateLimitedCount
        self.errorCount = errorCount
    }
}

public struct RelayMetricsSeriesPoint: Codable, Sendable, Equatable {
    public let timestamp: Int64
    public let directRequests: Int
    public let selfHostedRequests: Int
    public let uniqueTotal: Int
    public let uniqueDirect: Int
    public let uniqueSelfHosted: Int
    public let byType: [String: Int]
    public let byOutcome: [String: Int]

    public init(
        timestamp: Int64,
        directRequests: Int,
        selfHostedRequests: Int,
        uniqueTotal: Int,
        uniqueDirect: Int,
        uniqueSelfHosted: Int,
        byType: [String: Int],
        byOutcome: [String: Int]
    ) {
        self.timestamp = timestamp
        self.directRequests = directRequests
        self.selfHostedRequests = selfHostedRequests
        self.uniqueTotal = uniqueTotal
        self.uniqueDirect = uniqueDirect
        self.uniqueSelfHosted = uniqueSelfHosted
        self.byType = byType
        self.byOutcome = byOutcome
    }
}

public struct RelayMetricsTypeBreakdown: Codable, Sendable, Equatable {
    public let requestType: String
    public let label: String
    public let mode: String
    public let total: Int
    public let ok: Int
    public let invalidToken: Int
    public let rateLimited: Int
    public let error: Int

    public init(
        requestType: String,
        label: String,
        mode: String,
        total: Int,
        ok: Int,
        invalidToken: Int,
        rateLimited: Int,
        error: Int
    ) {
        self.requestType = requestType
        self.label = label
        self.mode = mode
        self.total = total
        self.ok = ok
        self.invalidToken = invalidToken
        self.rateLimited = rateLimited
        self.error = error
    }
}

public struct RelayMetricsResponse: Codable, Sendable, Equatable {
    public let environment: String
    public let apnsConfigured: Bool
    public let uptimeSeconds: Int
    public let range: String
    public let bucketSeconds: Int64
    public let generatedAt: Int64
    public let live: RelayMetricsLive
    public let summary: RelayMetricsSummary
    public let series: [RelayMetricsSeriesPoint]
    public let breakdownByType: [RelayMetricsTypeBreakdown]

    public init(
        environment: String,
        apnsConfigured: Bool,
        uptimeSeconds: Int,
        range: String,
        bucketSeconds: Int64,
        generatedAt: Int64,
        live: RelayMetricsLive,
        summary: RelayMetricsSummary,
        series: [RelayMetricsSeriesPoint],
        breakdownByType: [RelayMetricsTypeBreakdown]
    ) {
        self.environment = environment
        self.apnsConfigured = apnsConfigured
        self.uptimeSeconds = uptimeSeconds
        self.range = range
        self.bucketSeconds = bucketSeconds
        self.generatedAt = generatedAt
        self.live = live
        self.summary = summary
        self.series = series
        self.breakdownByType = breakdownByType
    }
}
