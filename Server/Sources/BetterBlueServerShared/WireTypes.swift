import Foundation

// MARK: - Wakeup & Nightly Requests (wire-compatible with legacy AWS backend)

public struct WakeupRegisterRequest: Codable, Sendable {
    public let pushToken: String?
    public let activityType: String?
    public let startAt: Double?
    public let intervalMinutes: Double?

    public init(
        pushToken: String?,
        activityType: String? = nil,
        startAt: Double? = nil,
        intervalMinutes: Double? = nil
    ) {
        self.pushToken = pushToken
        self.activityType = activityType
        self.startAt = startAt
        self.intervalMinutes = intervalMinutes
    }
}

public struct PushTokenRequest: Codable, Sendable {
    public let pushToken: String?

    public init(pushToken: String?) {
        self.pushToken = pushToken
    }
}

public struct NightlyRegisterRequest: Codable, Sendable {
    public let pushToken: String?
    public let time: String?
    public let timeZone: String?

    public init(pushToken: String?, time: String?, timeZone: String?) {
        self.pushToken = pushToken
        self.time = time
        self.timeZone = timeZone
    }
}

public struct NightlyAckRequest: Codable, Sendable {
    public let pushToken: String?
    public let outcome: String?

    public init(pushToken: String?, outcome: String? = nil) {
        self.pushToken = pushToken
        self.outcome = outcome
    }
}

// MARK: - Live Activity Relay Requests

public struct LiveActivityAlert: Codable, Sendable, Equatable {
    public let title: String?
    public let body: String?

    public init(title: String? = nil, body: String? = nil) {
        self.title = title
        self.body = body
    }
}

/// Legacy push-to-start request (`POST /liveactivity/start`).
public struct LiveActivityStartRequest: Codable, Sendable {
    public let pushToStartToken: String?
    public let attributes: JSONValue?
    public let contentState: JSONValue?
    public let alert: LiveActivityAlert?
    public let staleDate: Double?

    public init(
        pushToStartToken: String?,
        attributes: JSONValue?,
        contentState: JSONValue?,
        alert: LiveActivityAlert? = nil,
        staleDate: Double? = nil
    ) {
        self.pushToStartToken = pushToStartToken
        self.attributes = attributes
        self.contentState = contentState
        self.alert = alert
        self.staleDate = staleDate
    }
}

public enum LiveActivityPushEvent: String, Codable, Sendable {
    case start
    case update
    case end
}

/// Stateless E2EE Live Activity push relay request (`POST /liveactivity/push`).
/// Used by `BetterBlueServer` instances to deliver encrypted Live Activity
/// start, update, and end notifications through Apple APNs.
public struct LiveActivityPushRequest: Codable, Sendable {
    public let pushToken: String?
    public let event: LiveActivityPushEvent?
    public let attributesType: String?
    public let attributes: JSONValue?
    public let contentState: JSONValue?
    public let staleDate: Double?
    public let dismissalDate: Double?
    public let alert: LiveActivityAlert?
    /// Optional APNs priority (`5` for routine background updates that don't
    /// consume Apple's high-priority Live Activity budget, or `10` for urgent
    /// transitions like command confirmation / start / end). Defaults to `10`.
    public let priority: Int?

    public init(
        pushToken: String?,
        event: LiveActivityPushEvent?,
        attributesType: String? = nil,
        attributes: JSONValue? = nil,
        contentState: JSONValue?,
        staleDate: Double? = nil,
        dismissalDate: Double? = nil,
        alert: LiveActivityAlert? = nil,
        priority: Int? = nil
    ) {
        self.pushToken = pushToken
        self.event = event
        self.attributesType = attributesType
        self.attributes = attributes
        self.contentState = contentState
        self.staleDate = staleDate
        self.dismissalDate = dismissalDate
        self.alert = alert
        self.priority = priority
    }
}

/// Stateless WidgetKit push relay request (`POST /widgets/push`).
/// Sends an empty `apns-push-type: widgets` (`{"aps":{"content-changed":true}}`)
/// notification so iOS 26 / watchOS 26 widgets reload from the user's server.
public struct WidgetPushRequest: Codable, Sendable, Equatable {
    public let pushToken: String?
    /// `"ios"` (default) or `"watchos"` (routes to `<bundleID>.watchkitapp.push-type.widgets`).
    public let platform: String?

    public init(pushToken: String?, platform: String? = nil) {
        self.pushToken = pushToken
        self.platform = platform
    }
}

// MARK: - Standard Responses

public struct SuccessResponse: Codable, Sendable, Equatable {
    public let success: Bool

    public init(success: Bool = true) {
        self.success = success
    }
}

public struct ErrorResponse: Codable, Sendable, Equatable {
    public let error: String
    public let supported: [String]?
    public let apnsReason: String?

    public init(error: String, supported: [String]? = nil, apnsReason: String? = nil) {
        self.error = error
        self.supported = supported
        self.apnsReason = apnsReason
    }
}

public struct HealthResponse: Codable, Sendable, Equatable {
    public let status: String
    public let environment: String
    public let apnsConfigured: Bool
    public let uptimeSeconds: Int

    public init(status: String, environment: String, apnsConfigured: Bool, uptimeSeconds: Int) {
        self.status = status
        self.environment = environment
        self.apnsConfigured = apnsConfigured
        self.uptimeSeconds = uptimeSeconds
    }
}

public struct RelayStatsResponse: Codable, Sendable, Equatable {
    public let environment: String
    public let uptimeSeconds: Int
    public let activeWakeups: Int
    public let nightlyRegistrations: Int
    public let totalWakeupsSent: Int
    public let totalNightlySent: Int
    public let totalLiveActivityPushesRelayed: Int
    public let totalInvalidTokensRemoved: Int
    public let totalExpiredRemoved: Int

    public init(
        environment: String,
        uptimeSeconds: Int,
        activeWakeups: Int,
        nightlyRegistrations: Int,
        totalWakeupsSent: Int,
        totalNightlySent: Int,
        totalLiveActivityPushesRelayed: Int,
        totalInvalidTokensRemoved: Int,
        totalExpiredRemoved: Int
    ) {
        self.environment = environment
        self.uptimeSeconds = uptimeSeconds
        self.activeWakeups = activeWakeups
        self.nightlyRegistrations = nightlyRegistrations
        self.totalWakeupsSent = totalWakeupsSent
        self.totalNightlySent = totalNightlySent
        self.totalLiveActivityPushesRelayed = totalLiveActivityPushesRelayed
        self.totalInvalidTokensRemoved = totalInvalidTokensRemoved
        self.totalExpiredRemoved = totalExpiredRemoved
    }
}
