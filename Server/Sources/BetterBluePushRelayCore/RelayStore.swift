import Foundation

public struct WakeupRow: Sendable, Equatable {
    public let pushToken: String
    public let activityType: String
    public let intervalMinutes: Int
    public let startTimeMs: Int64
    public let startAtMs: Int64
    public let lastPushTimeMs: Int64
    public let wakeupCount: Int

    public init(
        pushToken: String,
        activityType: String,
        intervalMinutes: Int,
        startTimeMs: Int64,
        startAtMs: Int64,
        lastPushTimeMs: Int64,
        wakeupCount: Int
    ) {
        self.pushToken = pushToken
        self.activityType = activityType
        self.intervalMinutes = intervalMinutes
        self.startTimeMs = startTimeMs
        self.startAtMs = startAtMs
        self.lastPushTimeMs = lastPushTimeMs
        self.wakeupCount = wakeupCount
    }
}

public struct NightlyRow: Sendable, Equatable {
    public let deviceToken: String
    public let clockTime: String
    public let timeZone: String
    public let createdAtMs: Int64
    public let lastNight: String?
    public let lastAttempt: Int?
    public let ackedNight: String?
    public let lastOutcome: String?

    public init(
        deviceToken: String,
        clockTime: String,
        timeZone: String,
        createdAtMs: Int64,
        lastNight: String? = nil,
        lastAttempt: Int? = nil,
        ackedNight: String? = nil,
        lastOutcome: String? = nil
    ) {
        self.deviceToken = deviceToken
        self.clockTime = clockTime
        self.timeZone = timeZone
        self.createdAtMs = createdAtMs
        self.lastNight = lastNight
        self.lastAttempt = lastAttempt
        self.ackedNight = ackedNight
        self.lastOutcome = lastOutcome
    }
}

public protocol RelayStore: Sendable {
    func upsertWakeup(_ row: WakeupRow) async throws
    func deleteWakeup(pushToken: String) async throws
    func listWakeups() async throws -> [WakeupRow]
    func markWakeupSent(pushToken: String, expectedStartTimeMs: Int64, nowMs: Int64, newCount: Int) async throws -> Bool

    func upsertNightly(deviceToken: String, clockTime: String, timeZone: String, nowMs: Int64) async throws
    func deleteNightly(deviceToken: String) async throws
    func getNightly(deviceToken: String) async throws -> NightlyRow?
    func listNightlies() async throws -> [NightlyRow]
    func markNightlySent(deviceToken: String, night: String, attempt: Int) async throws -> Bool
    func ackNightly(deviceToken: String, night: String, outcome: String) async throws -> Bool

    // Telemetry (privacy-preserving salted hashes + hourly rollups)
    func telemetrySalt() async throws -> String
    func recordTelemetry(
        bucketStartSec: Int64,
        mode: TelemetryMode,
        requestType: TelemetryRequestType,
        outcome: TelemetryOutcome,
        clientHash: String?
    ) async throws
    func queryTelemetryBuckets(sinceSec: Int64) async throws -> [TelemetryBucketRow]
    func queryTelemetryClients(sinceSec: Int64) async throws -> [TelemetryClientRow]
    func pruneTelemetry(beforeSec: Int64) async throws

    // Client API Health Telemetry (daily rollups + daily salted reporter hashes)
    func recordClientHealth(
        buckets: [ClientHealthBucketRow],
        reporters: [ClientHealthReporterRow]
    ) async throws
    func queryClientHealthBuckets(sinceSec: Int64) async throws -> [ClientHealthBucketRow]
    func queryClientHealthReporters(sinceSec: Int64) async throws -> [ClientHealthReporterRow]
}
