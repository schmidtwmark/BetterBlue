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
    public let autoStarted: Int

    public init(
        active: Int,
        pushed: Int,
        ended: Int,
        skipped: Int,
        removedInvalid: Int,
        autoStarted: Int = 0
    ) {
        self.active = active
        self.pushed = pushed
        self.ended = ended
        self.skipped = skipped
        self.removedInvalid = removedInvalid
        self.autoStarted = autoStarted
    }
}

/// Server-side Live Activity driver.
/// 1. Polls idle EVs via the cheap cached automaker endpoint (every 2m when plugged in,
///    5m when unplugged) and automatically dispatches encrypted push-to-start (`event: .start`)
///    the moment charging begins.
/// 2. Polls active Live Activities on adaptive intervals (L3 45s, L2 150s, L1 360s,
///    schedule-waiting 600s, climate 45s, debug 30s), encrypts display state with
///    AES-256-GCM, and delivers updates through `BetterBluePushRelay`.
public actor LiveActivityEngine {
    private let store: SQLiteServerStore
    private let auth: AuthService
    private let oem: OEMSessionManager
    private let relayClient: any LiveActivityPushClient
    private let logger: Logger

    /// Tracks the last time each idle EV was polled for automatic charge-start detection.
    private var lastIdlePollByVIN: [String: Date] = [:]
    /// Cooldown preventing duplicate push-to-start dispatches while waiting for iOS to hand
    /// back the newly started Live Activity's update push token.
    private var lastPushToStartByVIN: [String: Date] = [:]
    /// Minimum cooldown between push-to-start attempts for the same VIN (15 minutes).
    private let pushToStartCooldownSeconds: TimeInterval = 15 * 60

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
            logger.info("Registered push-to-start token for device \(deviceId.uuidString.prefix(8)) (len=\(pts.count))")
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
            // Clear push-to-start cooldown once an active update token is registered
            lastPushToStartByVIN.removeValue(forKey: request.vin)
            logger.info("Registered Live Activity update token for VIN \(request.vin.prefix(8)) device=\(deviceId.uuidString.prefix(8)) type=\(request.activityType) token=\(token.prefix(12))...")
        }
    }

    public func unregisterToken(_ pushToken: String) async throws {
        try await store.deleteLiveActivity(pushToken: pushToken)
        logger.info("Unregistered Live Activity update token \(pushToken.prefix(12))...")
    }

    // MARK: - Polling & Push Tick

    public func tick(now: Date = Date()) async -> LiveActivityTickSummary {
        let registrations: [LiveActivityRegistration]
        do {
            registrations = try await store.listLiveActivities()
        } catch {
            logger.error("Failed loading Live Activity registrations: \(error)")
            return LiveActivityTickSummary(active: 0, pushed: 0, ended: 0, skipped: 0, removedInvalid: 0, autoStarted: 0)
        }

        var pushed = 0
        var ended = 0
        var skipped = 0
        var removedInvalid = 0

        for reg in registrations {
            // Expire registrations older than 8 hours (ActivityKit maximum)
            if now.timeIntervalSince(reg.startedAt) >= 8 * 3600 {
                try? await store.deleteLiveActivity(pushToken: reg.pushToken)
                logger.info("Expired 8h Live Activity registration for \(reg.vin.prefix(8)) device=\(reg.deviceId.uuidString.prefix(8))")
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
                let nextWakeupCount = reg.wakeupCount + 1
                let payload = EncryptedContentStatePayload(
                    status: status,
                    activityType: reg.activityType,
                    activityState: "running",
                    isRefreshing: false,
                    climatePresetName: reg.climatePresetName,
                    climatePresetIcon: reg.climatePresetIcon,
                    wakeupCount: nextWakeupCount,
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

                let socDesc = status.evStatus.map { "\(Int($0.evRange.percentage.rounded()))%" } ?? "n/a"
                let powerDesc = status.evStatus.map { String(format: "%.1fkW", $0.chargeSpeed) } ?? "n/a"
                let rangeDesc = status.evStatus.map { "\(Int($0.evRange.range.length.rounded()))\($0.evRange.range.units.rawValue)" } ?? "n/a"
                let syncDesc = status.syncDate.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
                let nextInterval = Self.pollIntervalSeconds(activityType: reg.activityType, lastStatus: status)

                switch result {
                case .sent:
                    if stillActive {
                        try? await store.markLiveActivityPushed(pushToken: reg.pushToken, now: now)
                        pushed += 1
                        logger.info("Pushed Live Activity update #\(nextWakeupCount) for \(reg.vin.prefix(8)) device=\(reg.deviceId.uuidString.prefix(8)): soc=\(socDesc) power=\(powerDesc) range=\(rangeDesc) charging=\(status.evStatus?.charging ?? false) sync=\(syncDesc) nextPoll=\(Int(nextInterval))s")
                    } else {
                        try? await store.deleteLiveActivity(pushToken: reg.pushToken)
                        ended += 1
                        logger.info("Ended Live Activity for \(reg.vin.prefix(8)) device=\(reg.deviceId.uuidString.prefix(8)): soc=\(socDesc) power=\(powerDesc) sync=\(syncDesc) charging=false")
                    }
                case .invalidToken(let reason):
                    try? await store.deleteLiveActivity(pushToken: reg.pushToken)
                    removedInvalid += 1
                    logger.warning("Removed invalid Live Activity token for \(reg.vin.prefix(8)) device=\(reg.deviceId.uuidString.prefix(8)): \(reason)")
                case .failed(let code, let reason):
                    skipped += 1
                    logger.warning("Live Activity push failed for \(reg.vin.prefix(8)) (HTTP \(code)): \(reason)")
                }
            } catch {
                logger.warning("Live Activity poll failed for \(reg.vin.prefix(8)): \(error)")
                skipped += 1
            }
        }

        // Phase 2: Auto-detect charging start on idle EVs and send push-to-start
        // Skip any VIN that already has an active Live Activity (charging, climate, or debug)
        // so starting climate while plugged in doesn't trigger a duplicate charging card.
        let activeActivityVINs = Set(registrations.map(\.vin))
        let autoStarted = await pollIdleEVsForChargeStart(now: now, activeChargingVINs: activeActivityVINs)

        return LiveActivityTickSummary(
            active: registrations.count,
            pushed: pushed,
            ended: ended,
            skipped: skipped,
            removedInvalid: removedInvalid,
            autoStarted: autoStarted
        )
    }

    // MARK: - Automatic Push-to-Start Charge Detection

    private func pollIdleEVsForChargeStart(now: Date, activeChargingVINs: Set<String>) async -> Int {
        let pushToStartDevices: [(deviceId: UUID, token: String)]
        let allVehicles: [VehicleSummaryDTO]
        do {
            pushToStartDevices = try await store.allPushToStartTokens()
            guard !pushToStartDevices.isEmpty else { return 0 }
            allVehicles = try await store.listVehicles()
        } catch {
            logger.error("Failed loading idle EVs / push-to-start tokens: \(error)")
            return 0
        }

        var startedCount = 0

        for summary in allVehicles {
            let vin = summary.vehicle.vin
            guard summary.vehicle.fuelType.hasElectricCapability else { continue }
            guard !activeChargingVINs.contains(vin) else { continue }

            // Poll faster (2 min) when plugged in / waiting on schedule, else 5 min.
            // Cached endpoint only (zero 12V car wakeup).
            let lastEV = summary.cachedStatus?.evStatus
            let isPluggedIn = lastEV?.pluggedIn == true
            let isWaiting = lastEV?.isWaitingForScheduledCharge == true
            let idlePollInterval: TimeInterval = (isPluggedIn || isWaiting) ? 120 : 300

            if let lastPoll = lastIdlePollByVIN[vin], now.timeIntervalSince(lastPoll) < idlePollInterval {
                continue
            }
            lastIdlePollByVIN[vin] = now

            do {
                var status = try await oem.fetchVehicleStatus(
                    vin: vin,
                    cached: true,
                    bypassLocalTTL: true,
                    now: now
                )

                // If an on-car scheduled charge start time has passed since last sync,
                // confirm once live so a lagging automaker cache doesn't delay start.
                if let ev = status.evStatus, ev.isWaitingForScheduledCharge,
                   let syncOrUpdate = status.syncDate ?? Optional(status.lastUpdated),
                   let expectedStart = ev.expectedChargeStart(after: syncOrUpdate.addingTimeInterval(-60)),
                   syncOrUpdate < expectedStart, expectedStart <= now {
                    logger.info("Scheduled charge window passed for \(vin.prefix(8)); confirming live")
                    if let live = try? await oem.fetchVehicleStatus(
                        vin: vin,
                        cached: false,
                        bypassLocalTTL: true,
                        now: now
                    ) {
                        status = live
                    }
                }

                let ev = status.evStatus
                let charging = ev?.charging == true
                let pluggedNow = ev?.pluggedIn == true
                let socDesc = ev.map { "\(Int($0.evRange.percentage.rounded()))%" } ?? "n/a"
                let powerDesc = ev.map { String(format: "%.1fkW", $0.chargeSpeed) } ?? "n/a"
                let syncDesc = status.syncDate.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
                logger.info("Idle EV check \(vin.prefix(8)): charging=\(charging) plugged=\(pluggedNow) soc=\(socDesc) power=\(powerDesc) sync=\(syncDesc)")

                guard charging else { continue }

                if let lastStart = lastPushToStartByVIN[vin],
                   now.timeIntervalSince(lastStart) < pushToStartCooldownSeconds {
                    let remaining = Int(pushToStartCooldownSeconds - now.timeIntervalSince(lastStart))
                    logger.info("Charging active for \(vin.prefix(8)), push-to-start cooldown active (\(remaining)s remaining; awaiting iOS update token)")
                    continue
                }

                let payload = EncryptedContentStatePayload(
                    status: status,
                    activityType: "charging",
                    activityState: "running",
                    isRefreshing: false,
                    wakeupCount: 0,
                    lastWakeupTime: now,
                    vehicleName: summary.displayName ?? summary.vehicle.model,
                    chargingColorName: summary.chargingColorName,
                    startedAt: now
                )
                let staleInterval = Self.staleIntervalSeconds(activityType: "charging", status: status)
                let placeholderAttributes: JSONValue = .object([
                    "vehicleName": .string(""),
                    "vin": .string(""),
                    "vehicleId": .string(UUID().uuidString)
                ])

                logger.info("Charging detected for \(vin.prefix(8)) (soc=\(socDesc), power=\(powerDesc)) — dispatching push-to-start to \(pushToStartDevices.count) device(s)")
                var sentAny = false
                for target in pushToStartDevices {
                    let result = try await pushEncrypted(
                        pushToken: target.token,
                        event: .start,
                        payload: payload,
                        attributesType: "VehicleActivityAttributes",
                        attributes: placeholderAttributes,
                        staleDate: now.addingTimeInterval(staleInterval),
                        alert: LiveActivityAlert(title: "Charging Started", body: "Your vehicle is charging.")
                    )
                    switch result {
                    case .sent:
                        sentAny = true
                        logger.info("Push-to-start for \(vin.prefix(8)) -> device \(target.deviceId.uuidString.prefix(8)): sent")
                    case .invalidToken(let reason):
                        logger.warning("Push-to-start token invalid for device \(target.deviceId.uuidString.prefix(8)): \(reason) — clearing")
                        try? await store.clearDevicePushToStartToken(deviceId: target.deviceId)
                    case .failed(let code, let reason):
                        logger.warning("Push-to-start failed for device \(target.deviceId.uuidString.prefix(8)) (HTTP \(code)): \(reason)")
                    }
                }
                if sentAny {
                    lastPushToStartByVIN[vin] = now
                    startedCount += 1
                }
            } catch {
                logger.warning("Idle EV check failed for \(vin.prefix(8)): \(error)")
            }
        }

        return startedCount
    }

    /// Encrypts `payload` into `{ "encryptedPayload": "<base64>" }` and forwards
    /// it to `BetterBluePushRelay` (`POST /liveactivity/push`).
    @discardableResult
    public func pushEncrypted(
        pushToken: String,
        event: LiveActivityPushEvent,
        payload: EncryptedContentStatePayload,
        attributesType: String? = nil,
        attributes: JSONValue? = nil,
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
            attributesType: attributesType,
            attributes: attributes,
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
