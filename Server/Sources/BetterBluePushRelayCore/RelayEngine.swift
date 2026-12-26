import BetterBlueServerShared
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

    private var totalWakeupsSent = 0
    private var totalNightlySent = 0
    private var totalLiveActivityPushesRelayed = 0
    private var totalInvalidTokensRemoved = 0
    private var totalExpiredRemoved = 0

    public init(
        store: any RelayStore,
        apns: any APNSSender,
        config: RelayConfig,
        logger: Logger = Logger(label: "betterblue.push-relay"),
        relayTokenRateLimiter: SlidingWindowRateLimiter = SlidingWindowRateLimiter(maxRequests: 10, windowSeconds: 60),
        relayIPRateLimiter: SlidingWindowRateLimiter = SlidingWindowRateLimiter(maxRequests: 60, windowSeconds: 60),
        registrationIPRateLimiter: SlidingWindowRateLimiter = SlidingWindowRateLimiter(maxRequests: 60, windowSeconds: 60),
        startedAt: Date = Date()
    ) {
        self.store = store
        self.apns = apns
        self.config = config
        self.logger = logger
        self.relayTokenRateLimiter = relayTokenRateLimiter
        self.relayIPRateLimiter = relayIPRateLimiter
        self.registrationIPRateLimiter = registrationIPRateLimiter
        self.startedAt = startedAt
    }

    public static func resolveIntervalMinutes(activityType: String, requested: Double?) -> Int {
        if activityType == "debug" { return debugIntervalMinutes }
        guard let requested, requested.isFinite else { return defaultChargingIntervalMinutes }
        let rounded = Int(requested.rounded())
        return min(maxChargingIntervalMinutes, max(minChargingIntervalMinutes, rounded))
    }

    // MARK: - Health & Stats

    public func health(now: Date = Date()) -> HealthResponse {
        HealthResponse(
            status: "ok",
            environment: config.apnsEnvironment,
            apnsConfigured: apns.isConfigured,
            uptimeSeconds: max(0, Int(now.timeIntervalSince(startedAt)))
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

    // MARK: - Wakeup endpoints

    public func registerWakeup(
        _ req: WakeupRegisterRequest,
        clientIP: String,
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
            return .tooManyRequests(ErrorResponse(error: "Rate limit exceeded"))
        }

        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let delayedStartMs: Int64
        if let startAt = req.startAt, startAt.isFinite {
            let candidate = Int64(startAt.rounded(.down))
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
            let tokenShort = PushValidation.sanitizeForLog(token, maxLength: 12)
            logger.info("Registered wakeup: \(tokenShort)... type=\(resolvedType) interval=\(intervalMinutes)m")
            return .ok(SuccessResponse())
        } catch {
            logger.error("Failed to register wakeup: \(error)")
            return .internalError(ErrorResponse(error: "Internal server error"))
        }
    }

    public func unregisterWakeup(_ req: PushTokenRequest) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToken, PushValidation.isValidPushToken(token) else {
            return .badRequest(ErrorResponse(error: "Invalid or missing pushToken"))
        }
        do {
            try await store.deleteWakeup(pushToken: token)
            return .ok(SuccessResponse())
        } catch {
            logger.error("Failed to unregister wakeup: \(error)")
            return .internalError(ErrorResponse(error: "Internal server error"))
        }
    }

    // MARK: - Nightly endpoints

    public func registerNightly(
        _ req: NightlyRegisterRequest,
        clientIP: String,
        now: Date = Date()
    ) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToken,
              PushValidation.isValidPushToken(token),
              let time = req.time, PushValidation.parseClockTime(time) != nil,
              let timeZone = req.timeZone, PushValidation.isValidTimeZone(timeZone) else {
            return .badRequest(ErrorResponse(error: "Expected valid pushToken, time (HH:mm), and timeZone"))
        }
        guard await registrationIPRateLimiter.allow(key: clientIP, now: now) else {
            return .tooManyRequests(ErrorResponse(error: "Rate limit exceeded"))
        }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        do {
            try await store.upsertNightly(deviceToken: token, clockTime: time, timeZone: timeZone, nowMs: nowMs)
            return .ok(SuccessResponse())
        } catch {
            logger.error("Failed to register nightly: \(error)")
            return .internalError(ErrorResponse(error: "Internal server error"))
        }
    }

    public func unregisterNightly(_ req: PushTokenRequest) async -> RelayOutcome<SuccessResponse> {
        guard let token = req.pushToken, PushValidation.isValidPushToken(token) else {
            return .badRequest(ErrorResponse(error: "Invalid or missing pushToken"))
        }
        do {
            try await store.deleteNightly(deviceToken: token)
            return .ok(SuccessResponse())
        } catch {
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
            return .ok(SuccessResponse())
        } catch {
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
        return await pushLiveActivity(pushReq, clientIP: clientIP, now: now)
    }

    /// Stateless E2EE Live Activity push relay (`POST /liveactivity/push`).
    /// Forwards `start`, `update`, and `end` events with `priority: 10` to APNs
    /// and stores nothing.
    public func pushLiveActivity(
        _ req: LiveActivityPushRequest,
        clientIP: String,
        now: Date = Date()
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
        guard apns.isConfigured else {
            return .internalError(ErrorResponse(error: "APNs not configured"))
        }

        let ipAllowed = await relayIPRateLimiter.allow(key: clientIP, now: now)
        let tokenAllowed = await relayTokenRateLimiter.allow(key: token, now: now)
        guard ipAllowed && tokenAllowed else {
            return .tooManyRequests(ErrorResponse(error: "Rate limit exceeded"))
        }

        let nowSec = Int(now.timeIntervalSince1970)
        let staleEpoch: Int? = if let s = req.staleDate, s.isFinite, Int(s) > nowSec { Int(s) } else { nil }
        let dismissalEpoch: Int? = if let d = req.dismissalDate, d.isFinite { Int(d) } else { nil }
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
            logger.info("Relayed Live Activity \(event.rawValue) push (p=\(resolvedPriority)) to \(token.prefix(12))...")
            return .ok(SuccessResponse())
        case .payloadTooLarge:
            return .payloadTooLarge(ErrorResponse(error: "Payload exceeds 4096-byte APNs limit"))
        case .notConfigured:
            return .internalError(ErrorResponse(error: "APNs not configured"))
        case .failed(let status, let reason, let isInvalidToken):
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

        let ipAllowed = await relayIPRateLimiter.allow(key: clientIP, now: now)
        let tokenAllowed = await relayTokenRateLimiter.allow(key: token, now: now)
        guard ipAllowed && tokenAllowed else {
            return .tooManyRequests(ErrorResponse(error: "Rate limit exceeded"))
        }

        let isWatchOS = req.platform?.lowercased() == "watchos"
        let result = await apns.sendWidgetUpdate(deviceToken: token, isWatchOS: isWatchOS)
        switch result {
        case .sent:
            logger.info("Relayed \(isWatchOS ? "watchOS" : "iOS") widget push to \(token.prefix(12))...")
            return .ok(SuccessResponse())
        case .payloadTooLarge:
            return .payloadTooLarge(ErrorResponse(error: "Payload exceeds APNs limit"))
        case .notConfigured:
            return .internalError(ErrorResponse(error: "APNs not configured"))
        case .failed(let status, let reason, let isInvalidToken):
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
            case .failed(_, let reason, let isInvalidToken):
                let short = PushValidation.sanitizeForLog(row.pushToken, maxLength: 8)
                logger.warning("Wakeup APNs error for \(short): \(reason)")
                if isInvalidToken {
                    try? await store.deleteWakeup(pushToken: row.pushToken)
                    totalInvalidTokensRemoved += 1
                }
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
            case .failed(_, let reason, let isInvalidToken):
                let short = PushValidation.sanitizeForLog(row.deviceToken, maxLength: 8)
                logger.warning("Nightly APNs error for \(short): \(reason)")
                if isInvalidToken {
                    try? await store.deleteNightly(deviceToken: row.deviceToken)
                    totalInvalidTokensRemoved += 1
                }
            case .payloadTooLarge, .notConfigured:
                break
            }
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
