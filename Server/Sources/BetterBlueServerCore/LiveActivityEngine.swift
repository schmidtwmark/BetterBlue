import BetterBlueKit
import BetterBlueServerShared
import Crypto
import Foundation
import Logging

/// Inner cleartext payload encrypted with AES-256-GCM (`LiveActivityCipher.encryptJSON`)
/// before being wrapped in `{ "encryptedPayload": "<base64>" }` and sent via
/// `BetterBluePushRelay`. Field names and ISO-8601 date encoding match
/// `VehicleActivityAttributes.ContentState` in `BetterBlue/Utility/LiveActivityManager.swift`.
public struct EncryptedContentStatePayload: Codable, Sendable {
    public let status: VehicleStatus
    public let activityType: String
    public let activityState: String
    public let isRefreshing: Bool
    public let climatePresetName: String?
    public let climatePresetIcon: String?
    public let wakeupCount: Int
    public let lastWakeupTime: Date?
    public let vehicleName: String?
    public let chargingColorName: String?
    public let startedAt: Date?

    public init(
        status: VehicleStatus,
        activityType: String,
        activityState: String = "running",
        isRefreshing: Bool = false,
        climatePresetName: String? = nil,
        climatePresetIcon: String? = nil,
        wakeupCount: Int = 0,
        lastWakeupTime: Date? = nil,
        vehicleName: String? = nil,
        chargingColorName: String? = nil,
        startedAt: Date? = nil
    ) {
        self.status = status
        self.activityType = activityType
        self.activityState = activityState
        self.isRefreshing = isRefreshing
        self.climatePresetName = climatePresetName
        self.climatePresetIcon = climatePresetIcon
        self.wakeupCount = wakeupCount
        self.lastWakeupTime = lastWakeupTime
        self.vehicleName = vehicleName
        self.chargingColorName = chargingColorName
        self.startedAt = startedAt
    }
}

public struct LiveActivityTickSummary: Sendable, Equatable {
    public let active: Int
    public let pushed: Int
    public let ended: Int
    public let skipped: Int
    public let removedInvalid: Int
}

/// Server-side Live Activity driver. Polls active vehicles on adaptive
/// intervals (L3 45s, L2 150s, L1 360s, schedule-waiting 600s, climate 45s,
/// debug 30s), encrypts display state with AES-256-GCM, and delivers
/// priority-10 updates through the composable `BetterBluePushRelay`.
public actor LiveActivityEngine {
    private let store: SQLiteServerStore
    private let auth: AuthService
    private let oem: OEMSessionManager
    private let relayClient: any LiveActivityPushClient
    private let logger: Logger

    public init(
        store: SQLiteServerStore,
        auth: AuthService,
        oem: OEMSessionManager,
        relayClient: any LiveActivityPushClient,
        logger: Logger = Logger(label: "betterblue.server.liveactivity")
    ) {
        self.store = store
        self.auth = auth
        self.oem = oem
        self.relayClient = relayClient
        self.logger = logger
    }

    // MARK: - Token Registration

    public func registerTokens(
        deviceId: UUID,
        request: LiveActivityTokenRegisterRequest,
        now: Date = Date()
    ) async throws {
        if let pts = request.pushToStartToken, PushValidation.isValidPushToken(pts) {
            try await store.setDevicePushToStartToken(deviceId: deviceId, token: pts)
        }

        if let token = request.pushToken {
            guard PushValidation.isValidPushToken(token) else {
                throw APIError(message: "Invalid Live Activity pushToken format", apiName: "BetterBlueServer")
            }
            guard let vehicle = try await store.getVehicle(vin: request.vin) else {
                throw ServerStoreError.notFound("Vehicle not found: \(request.vin)")
            }
            let registration = LiveActivityRegistration(
                pushToken: token,
                deviceId: deviceId,
                vin: request.vin,
                accountId: vehicle.accountId,
                activityType: request.activityType,
                vehicleName: request.vehicleName ?? vehicle.displayName ?? vehicle.vehicle.model,
                chargingColorName: request.chargingColorName ?? vehicle.chargingColorName,
                climatePresetName: request.climatePresetName,
                climatePresetIcon: request.climatePresetIcon,
                startedAt: now,
                lastPushedAt: nil,
                lastPolledAt: nil,
                wakeupCount: 0
            )
            try await store.upsertLiveActivity(registration)
            logger.info("Registered Live Activity push token for VIN \(request.vin.prefix(8)) type=\(request.activityType)")
        }
    }

    public func unregisterToken(_ pushToken: String) async throws {
        try await store.deleteLiveActivity(pushToken: pushToken)
    }

    // MARK: - Polling & Push Tick

    public func tick(now: Date = Date()) async -> LiveActivityTickSummary {
        let registrations: [LiveActivityRegistration]
        do {
            registrations = try await store.listLiveActivities()
        } catch {
            logger.error("Failed loading Live Activity registrations: \(error)")
            return LiveActivityTickSummary(active: 0, pushed: 0, ended: 0, skipped: 0, removedInvalid: 0)
        }

        guard !registrations.isEmpty else {
            return LiveActivityTickSummary(active: 0, pushed: 0, ended: 0, skipped: 0, removedInvalid: 0)
        }

        var pushed = 0
        var ended = 0
        var skipped = 0
        var removedInvalid = 0

        for reg in registrations {
            // Expire registrations older than 8 hours (ActivityKit maximum)
            if now.timeIntervalSince(reg.startedAt) >= 8 * 3600 {
                try? await store.deleteLiveActivity(pushToken: reg.pushToken)
                ended += 1
                continue
            }

            let vehicleSummary = try? await store.getVehicle(vin: reg.vin)
            let interval = Self.pollIntervalSeconds(
                activityType: reg.activityType,
                lastStatus: vehicleSummary?.cachedStatus
            )
            if let lastPolled = reg.lastPolledAt, now.timeIntervalSince(lastPolled) < interval {
                skipped += 1
                continue
            }

            do {
                // Poll cached endpoint first; live-confirm before retiring a charging card
                var status = try await oem.fetchVehicleStatus(
                    vin: reg.vin,
                    cached: true,
                    bypassLocalTTL: true,
                    now: now
                )
                var stillActive = Self.isStillActive(activityType: reg.activityType, status: status)

                if !stillActive && reg.activityType == "charging" {
                    logger.info("Cached status shows charging stopped for \(reg.vin.prefix(8)); confirming live")
                    if let liveStatus = try? await oem.fetchVehicleStatus(
                        vin: reg.vin,
                        cached: false,
                        bypassLocalTTL: true,
                        now: now
                    ) {
                        status = liveStatus
                        stillActive = Self.isStillActive(activityType: reg.activityType, status: status)
                    }
                }

                let event: LiveActivityPushEvent = stillActive ? .update : .end
                let payload = EncryptedContentStatePayload(
                    status: status,
                    activityType: reg.activityType,
                    activityState: "running",
                    isRefreshing: false,
                    climatePresetName: reg.climatePresetName,
                    climatePresetIcon: reg.climatePresetIcon,
                    wakeupCount: reg.wakeupCount + 1,
                    lastWakeupTime: now,
                    vehicleName: reg.vehicleName ?? vehicleSummary?.displayName ?? vehicleSummary?.vehicle.model,
                    chargingColorName: reg.chargingColorName ?? vehicleSummary?.chargingColorName,
                    startedAt: reg.startedAt
                )

                let staleInterval = Self.staleIntervalSeconds(activityType: reg.activityType, status: status)
                let result = try await pushEncrypted(
                    pushToken: reg.pushToken,
                    event: event,
                    payload: payload,
                    staleDate: stillActive ? now.addingTimeInterval(staleInterval) : nil,
                    dismissalDate: stillActive ? nil : now.addingTimeInterval(60)
                )

                switch result {
                case .sent:
                    if stillActive {
                        try? await store.markLiveActivityPushed(pushToken: reg.pushToken, now: now)
                        pushed += 1
                    } else {
                        try? await store.deleteLiveActivity(pushToken: reg.pushToken)
                        ended += 1
                    }
                case .invalidToken:
                    try? await store.deleteLiveActivity(pushToken: reg.pushToken)
                    removedInvalid += 1
                case .failed:
                    skipped += 1
                }
            } catch {
                logger.warning("Live Activity poll failed for \(reg.vin.prefix(8)): \(error)")
                skipped += 1
            }
        }

        return LiveActivityTickSummary(
            active: registrations.count,
            pushed: pushed,
            ended: ended,
            skipped: skipped,
            removedInvalid: removedInvalid
        )
    }

    /// Encrypts `payload` into `{ "encryptedPayload": "<base64>" }` and forwards
    /// it to `BetterBluePushRelay` (`POST /liveactivity/push`).
    @discardableResult
    public func pushEncrypted(
        pushToken: String,
        event: LiveActivityPushEvent,
        payload: EncryptedContentStatePayload,
        staleDate: Date? = nil,
        dismissalDate: Date? = nil,
        alert: LiveActivityAlert? = nil
    ) async throws -> PushRelayResult {
        let keyBase64 = await auth.liveActivityKeyString()
        let key = try LiveActivityCipher.parseKey(base64: keyBase64)
        let ciphertext = try LiveActivityCipher.encryptJSON(payload, key: key)
        let contentState: JSONValue = .object(["encryptedPayload": .string(ciphertext)])
        let request = LiveActivityPushRequest(
            pushToken: pushToken,
            event: event,
            contentState: contentState,
            staleDate: staleDate?.timeIntervalSince1970,
            dismissalDate: dismissalDate?.timeIntervalSince1970,
            alert: alert
        )
        return await relayClient.pushLiveActivity(request)
    }

    // MARK: - Adaptive Intervals

    public static func pollIntervalSeconds(activityType: String, lastStatus: VehicleStatus?) -> TimeInterval {
        switch activityType {
        case "charging":
            guard let ev = lastStatus?.evStatus else { return 150 }
            if ev.isWaitingForScheduledCharge { return 600 }
            if ev.knownPlugType == .dcCharger || ev.chargeSpeed >= 25 { return 45 }
            if ev.chargeSpeed > 0 && ev.chargeSpeed < 3 { return 360 }
            return 150
        case "climate":
            return 45
        case "debug":
            return 30
        default:
            return 60
        }
    }

    public static func staleIntervalSeconds(activityType: String, status: VehicleStatus) -> TimeInterval {
        let base = pollIntervalSeconds(activityType: activityType, lastStatus: status)
        return max(base * 3.5, 180)
    }

    public static func isStillActive(activityType: String, status: VehicleStatus) -> Bool {
        switch activityType {
        case "charging":
            return status.evStatus?.charging == true || status.evStatus?.isWaitingForScheduledCharge == true
        case "climate":
            return status.climateStatus.airControlOn
        case "debug":
            return true
        default:
            return false
        }
    }
}
