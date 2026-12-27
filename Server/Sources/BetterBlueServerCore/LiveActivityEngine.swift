import BetterBlueKit
import BetterBlueServerShared
import Crypto
import Foundation
import Logging

/// Matches `LiveActivityCommandProgress` in `BetterBlue/Utility/LiveActivityManager.swift`.
public struct EncryptedCommandProgressPayload: Codable, Sendable, Equatable {
    public let kind: String
    public let phase: String
    public let startedAt: Date
    public let completedAt: Date?
    public let detail: String?

    public init(
        kind: String,
        phase: String,
        startedAt: Date,
        completedAt: Date? = nil,
        detail: String? = nil
    ) {
        self.kind = kind
        self.phase = phase
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.detail = detail
    }
}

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
    public let commandProgress: EncryptedCommandProgressPayload?
    public let climateDurationMinutes: Int?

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
        startedAt: Date? = nil,
        commandProgress: EncryptedCommandProgressPayload? = nil,
        climateDurationMinutes: Int? = nil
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
        self.commandProgress = commandProgress
        self.climateDurationMinutes = climateDurationMinutes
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
    /// Active server-side command confirmation loops keyed by "\(deviceId):\(vin)".
    private var commandConfirmationTasks: [String: Task<Void, Never>] = [:]
    /// VINs currently undergoing command confirmation so periodic `tick()` does not
    /// overwrite an overlaid command progress state before confirmation completes.
    private var confirmingVINs: Set<String> = []
    /// Display-relevant snapshot last pushed per Live Activity token so unchanged
    /// periodic polls (especially 45s climate checks where SwiftUI already runs the
    /// countdown locally) don't waste APNs Live Activity budget.
    private var lastPushedFingerprintByToken: [String: DisplayFingerprint] = [:]
    /// Initial parked location captured when a climate Live Activity starts so
    /// periodic polls can detect when the user drives away even if the automaker
    /// keeps reporting `airCtrlOn: true` (e.g. cabin HVAC on while driving).
    private var climateStartLocationByToken: [String: VehicleStatus.Location] = [:]

    /// Hyundai/Kia/Genesis remote climate auto-stops after ~10 minutes. Any
    /// climate Live Activity still active past 15 minutes is either stale or
    /// reflecting cabin HVAC while driving.
    public static let climateMaxLifetimeSeconds: TimeInterval = 15 * 60
    /// Distance in meters from the parked start location that indicates the
    /// vehicle is being driven.
    public static let climateDrivingDistanceMeters: Double = 150

    private struct DisplayFingerprint: Equatable {
        let activityType: String
        let airControlOn: Bool
        let temperatureTenths: Int
        let charging: Bool
        let pluggedIn: Bool
        let waitingForSchedule: Bool
        let socPercent: Int
        let rangeRounded: Int
        let chargeSpeedTenths: Int
        let chargeMinutes: Int

        init(activityType: String, status: VehicleStatus) {
            self.activityType = activityType
            self.airControlOn = status.climateStatus.airControlOn
            self.temperatureTenths = Int((status.climateStatus.temperature.value * 10).rounded())
            self.charging = status.evStatus?.charging == true
            self.pluggedIn = status.evStatus?.pluggedIn == true
            self.waitingForSchedule = status.evStatus?.isWaitingForScheduledCharge == true
            self.socPercent = Int((status.evStatus?.evRange.percentage ?? 0).rounded())
            self.rangeRounded = Int((status.evStatus?.evRange.range.length ?? 0).rounded())
            self.chargeSpeedTenths = Int(((status.evStatus?.chargeSpeed ?? 0) * 10).rounded())
            let seconds = status.evStatus?.chargeTime.components.seconds ?? 0
            self.chargeMinutes = Int(seconds / 60)
        }
    }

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

            if let pendingCommand = request.pendingCommand, !pendingCommand.isEmpty {
                startCommandConfirmation(
                    deviceId: deviceId,
                    vehicle: vehicle,
                    pushToken: token,
                    pendingCommand: pendingCommand,
                    restoreActivityType: request.restoreActivityType,
                    vehicleName: request.vehicleName ?? vehicle.displayName ?? vehicle.vehicle.model,
                    chargingColorName: request.chargingColorName ?? vehicle.chargingColorName,
                    climatePresetName: request.climatePresetName,
                    climatePresetIcon: request.climatePresetIcon,
                    startedAt: now
                )
                return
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

    // MARK: - Command Confirmation Loop

    private func startCommandConfirmation(
        deviceId: UUID,
        vehicle: VehicleSummaryDTO,
        pushToken: String,
        pendingCommand: String,
        restoreActivityType: String?,
        vehicleName: String,
        chargingColorName: String?,
        climatePresetName: String?,
        climatePresetIcon: String?,
        startedAt: Date
    ) {
        let vin = vehicle.vehicle.vin
        let taskKey = "\(deviceId.uuidString):\(vin)"
        commandConfirmationTasks[taskKey]?.cancel()
        confirmingVINs.insert(vin)
        logger.info("Starting server command confirmation (\(pendingCommand)) for \(vin.prefix(8)) device=\(deviceId.uuidString.prefix(8)) restore=\(restoreActivityType ?? "none") token=\(pushToken.prefix(12))...")

        commandConfirmationTasks[taskKey] = Task { [weak self] in
            guard let self else { return }
            await self.runCommandConfirmation(
                deviceId: deviceId,
                vehicle: vehicle,
                pushToken: pushToken,
                pendingCommand: pendingCommand,
                restoreActivityType: restoreActivityType,
                vehicleName: vehicleName,
                chargingColorName: chargingColorName,
                climatePresetName: climatePresetName,
                climatePresetIcon: climatePresetIcon,
                startedAt: startedAt
            )
            await self.clearCommandConfirmation(taskKey: taskKey, vin: vin)
        }
    }

    private func clearCommandConfirmation(taskKey: String, vin: String) {
        commandConfirmationTasks.removeValue(forKey: taskKey)
        let stillConfirmingVIN = commandConfirmationTasks.keys.contains { $0.hasSuffix(":\(vin)") }
        if !stillConfirmingVIN {
            confirmingVINs.remove(vin)
        }
    }

    /// Cancels the command confirmation loops of a device (called when it is revoked) so
    /// no further encrypted status is pushed to its tokens.
    public func cancelCommandConfirmations(forDeviceId deviceId: UUID) {
        let prefix = "\(deviceId.uuidString):"
        for (key, task) in commandConfirmationTasks where key.hasPrefix(prefix) {
            task.cancel()
            clearCommandConfirmation(taskKey: key, vin: String(key.dropFirst(prefix.count)))
        }
    }

    /// Number of active command confirmation loops for a device.
    public func commandConfirmationCount(forDeviceId deviceId: UUID) -> Int {
        let prefix = "\(deviceId.uuidString):"
        return commandConfirmationTasks.keys.filter { $0.hasPrefix(prefix) }.count
    }

    /// Polls the vehicle live until `pendingCommand` is confirmed (or fails/times out),
    /// pushing E2EE Live Activity updates so the card stays up until the vehicle actually
    /// reflects the requested state.
    public func runCommandConfirmation(
        deviceId: UUID,
        vehicle: VehicleSummaryDTO,
        pushToken: String,
        pendingCommand: String,
        restoreActivityType: String?,
        vehicleName: String,
        chargingColorName: String?,
        climatePresetName: String?,
        climatePresetIcon: String?,
        startedAt: Date = Date(),
        initialDelaySeconds: TimeInterval = 4,
        retryDelaySeconds: TimeInterval = 5,
        maxAttempts: Int = 10,
        confirmationDisplaySeconds: TimeInterval = 4,
        sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            if seconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
        }
    ) async {
        let vin = vehicle.vehicle.vin
        var latestStatus = vehicle.cachedStatus ?? Self.fallbackStatus(vin: vin)

        await sleep(initialDelaySeconds)
        if Task.isCancelled { return }

        var confirmed = false
        var terminalErrorMessage: String?
        let totalAttempts = max(1, maxAttempts)

        for attempt in 1...totalAttempts {
            if Task.isCancelled { return }

            // 1. Always check the OEM's cached status first (~200ms, never triggers
            // Hyundai USA's HTTP 502 HT_533 "previous request is pending" lock).
            // This catches post-command telemetry pushes immediately — critical for
            // remote unlock, where Hyundai/Kia auto-relock after 30s if no door opens.
            do {
                let cachedStatus = try await oem.fetchVehicleStatus(
                    vin: vin,
                    cached: true,
                    bypassLocalTTL: true
                )
                latestStatus = cachedStatus
                if Self.isCommandConfirmed(pendingCommand, status: cachedStatus) {
                    confirmed = true
                    logger.info("Command confirmation (\(pendingCommand)) succeeded for \(vin.prefix(8)) on attempt \(attempt)/\(totalAttempts) (cached)")
                    break
                }
            } catch let error as APIError where Self.isTransientCommandPollError(error) {
                logger.info("Command confirmation (\(pendingCommand)) transient cached poll error for \(vin.prefix(8)) (attempt \(attempt)/\(totalAttempts)): \(error.message)")
            } catch {
                logger.warning("Command confirmation (\(pendingCommand)) cached poll failed for \(vin.prefix(8)): \(error)")
                terminalErrorMessage = Self.conciseErrorMessage(error)
                break
            }

            // 2. Periodically run a live vehicle refresh for OEMs/commands that don't
            // push immediately into server cache, without spamming HT_533 on every tick.
            let shouldPollLive = attempt % 3 == 0 || attempt == totalAttempts
            if shouldPollLive {
                do {
                    let liveStatus = try await oem.fetchVehicleStatus(
                        vin: vin,
                        cached: false,
                        bypassLocalTTL: true
                    )
                    latestStatus = liveStatus
                    if Self.isCommandConfirmed(pendingCommand, status: liveStatus) {
                        confirmed = true
                        logger.info("Command confirmation (\(pendingCommand)) succeeded for \(vin.prefix(8)) on attempt \(attempt)/\(totalAttempts) (live)")
                        break
                    }
                } catch let error as APIError where Self.isTransientCommandPollError(error) {
                    logger.info("Command confirmation (\(pendingCommand)) transient live poll error for \(vin.prefix(8)) (attempt \(attempt)/\(totalAttempts)): \(error.message)")
                } catch {
                    logger.warning("Command confirmation (\(pendingCommand)) live poll failed for \(vin.prefix(8)): \(error)")
                    terminalErrorMessage = Self.conciseErrorMessage(error)
                    break
                }
            }

            let syncDesc = latestStatus.syncDate.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
            logger.info("Command confirmation (\(pendingCommand)) pending for \(vin.prefix(8)) (attempt \(attempt)/\(totalAttempts), live=\(shouldPollLive)): lock=\(latestStatus.lockStatus.rawValue) climate=\(latestStatus.climateStatus.airControlOn) charging=\(latestStatus.evStatus?.charging ?? false) sync=\(syncDesc)")

            if attempt < totalAttempts {
                await sleep(retryDelaySeconds)
            }
        }

        if Task.isCancelled { return }

        let now = Date()
        let persistentType = Self.persistentActivityType(for: pendingCommand)
        let stopsType = Self.stoppedActivityType(for: pendingCommand)

        if confirmed {
            let succeededProgress = EncryptedCommandProgressPayload(
                kind: pendingCommand,
                phase: "succeeded",
                startedAt: startedAt,
                completedAt: now
            )

            // 1. Start Charge / Start Climate: transition directly into the live running card
            // in a single update (no intermediate redraw) and anchor `startedAt` to confirmation
            // time so the climate runtime timer starts cleanly at 0:00.
            if let persistentType {
                let staleInterval = Self.staleIntervalSeconds(activityType: persistentType, status: latestStatus)
                let runningPayload = EncryptedContentStatePayload(
                    status: latestStatus,
                    activityType: persistentType,
                    activityState: "running",
                    isRefreshing: false,
                    climatePresetName: climatePresetName,
                    climatePresetIcon: climatePresetIcon,
                    wakeupCount: 1,
                    lastWakeupTime: now,
                    vehicleName: vehicleName,
                    chargingColorName: chargingColorName,
                    startedAt: now,
                    commandProgress: nil
                )
                let sent = await pushCommandConfirmation(
                    pendingCommand: pendingCommand,
                    pushToken: pushToken,
                    event: .update,
                    payload: runningPayload,
                    staleDate: now.addingTimeInterval(staleInterval)
                )
                if sent {
                    lastPushedFingerprintByToken[pushToken] = DisplayFingerprint(
                        activityType: persistentType,
                        status: latestStatus
                    )
                }

                // Register persistent Live Activity so normal adaptive polling continues
                // with the exact confirmation `startedAt`.
                let registration = LiveActivityRegistration(
                    pushToken: pushToken,
                    deviceId: deviceId,
                    vin: vin,
                    accountId: vehicle.accountId,
                    activityType: persistentType,
                    vehicleName: vehicleName,
                    chargingColorName: chargingColorName,
                    climatePresetName: climatePresetName,
                    climatePresetIcon: climatePresetIcon,
                    startedAt: now,
                    lastPushedAt: now,
                    lastPolledAt: now,
                    wakeupCount: 1
                )
                try? await store.upsertLiveActivity(registration)
                lastPushToStartByVIN.removeValue(forKey: vin)
                return
            }

            // 2. Stop Charge / Stop Climate matching a preexisting activity, OR standalone Lock/Unlock/Stop.
            let shouldRestorePreexisting = restoreActivityType != nil
                && restoreActivityType != "command"
                && (stopsType == nil || restoreActivityType != stopsType)

            let displayType = shouldRestorePreexisting ? (restoreActivityType ?? "command") : "command"
            let confirmPayload = EncryptedContentStatePayload(
                status: latestStatus,
                activityType: displayType,
                activityState: "running",
                isRefreshing: false,
                climatePresetName: climatePresetName,
                climatePresetIcon: climatePresetIcon,
                wakeupCount: 1,
                lastWakeupTime: now,
                vehicleName: vehicleName,
                chargingColorName: chargingColorName,
                startedAt: startedAt,
                commandProgress: succeededProgress
            )
            await pushCommandConfirmation(
                pendingCommand: pendingCommand,
                pushToken: pushToken,
                event: .update,
                payload: confirmPayload,
                staleDate: shouldRestorePreexisting
                    ? now.addingTimeInterval(Self.staleIntervalSeconds(activityType: displayType, status: latestStatus))
                    : nil
            )

            await sleep(confirmationDisplaySeconds)
            if Task.isCancelled { return }

            if shouldRestorePreexisting, let restoreType = restoreActivityType {
                let staleInterval = Self.staleIntervalSeconds(activityType: restoreType, status: latestStatus)
                let restoredPayload = EncryptedContentStatePayload(
                    status: latestStatus,
                    activityType: restoreType,
                    activityState: "running",
                    isRefreshing: false,
                    climatePresetName: climatePresetName,
                    climatePresetIcon: climatePresetIcon,
                    wakeupCount: 1,
                    lastWakeupTime: Date(),
                    vehicleName: vehicleName,
                    chargingColorName: chargingColorName,
                    startedAt: startedAt,
                    commandProgress: nil
                )
                let sent = await pushCommandConfirmation(
                    pendingCommand: pendingCommand,
                    pushToken: pushToken,
                    event: .update,
                    payload: restoredPayload,
                    staleDate: Date().addingTimeInterval(staleInterval)
                )
                if sent {
                    lastPushedFingerprintByToken[pushToken] = DisplayFingerprint(
                        activityType: restoreType,
                        status: latestStatus
                    )
                }
            } else {
                if stopsType != nil {
                    try? await store.deleteLiveActivity(pushToken: pushToken)
                }
                lastPushedFingerprintByToken.removeValue(forKey: pushToken)
                await pushCommandConfirmation(
                    pendingCommand: pendingCommand,
                    pushToken: pushToken,
                    event: .end,
                    payload: confirmPayload,
                    dismissalDate: Date().addingTimeInterval(8)
                )
            }
            return
        }

        // Terminal OEM error vs. soft confirmation timeout (the command was already
        // accepted with HTTP 200; polling simply timed out — e.g. car auto-relocked
        // after 30s or Bluelink status lagged; see BetterBlue#83).
        let isHardFailure = terminalErrorMessage != nil
        let phaseString = isHardFailure ? "failed" : "unconfirmed"
        let detail = terminalErrorMessage ?? "Sent — awaiting vehicle status"
        if isHardFailure {
            logger.warning("Command confirmation (\(pendingCommand)) failed for \(vin.prefix(8)): \(detail)")
        } else {
            logger.info("Command confirmation (\(pendingCommand)) timed out for \(vin.prefix(8)) after accepted command")
        }
        let outcomeProgress = EncryptedCommandProgressPayload(
            kind: pendingCommand,
            phase: phaseString,
            startedAt: startedAt,
            completedAt: now,
            detail: detail
        )
        let shouldRestore = restoreActivityType != nil && restoreActivityType != "command"
        let displayType = shouldRestore ? (restoreActivityType ?? "command") : "command"
        let outcomePayload = EncryptedContentStatePayload(
            status: latestStatus,
            activityType: displayType,
            activityState: shouldRestore ? "running" : (isHardFailure ? "failed" : "running"),
            isRefreshing: false,
            climatePresetName: climatePresetName,
            climatePresetIcon: climatePresetIcon,
            wakeupCount: 1,
            lastWakeupTime: now,
            vehicleName: vehicleName,
            chargingColorName: chargingColorName,
            startedAt: startedAt,
            commandProgress: outcomeProgress
        )
        await pushCommandConfirmation(
            pendingCommand: pendingCommand,
            pushToken: pushToken,
            event: .update,
            payload: outcomePayload
        )
        await sleep(confirmationDisplaySeconds)
        if Task.isCancelled { return }

        if shouldRestore, let restoreType = restoreActivityType {
            let staleInterval = Self.staleIntervalSeconds(activityType: restoreType, status: latestStatus)
            let restoredPayload = EncryptedContentStatePayload(
                status: latestStatus,
                activityType: restoreType,
                activityState: "running",
                isRefreshing: false,
                climatePresetName: climatePresetName,
                climatePresetIcon: climatePresetIcon,
                wakeupCount: 1,
                lastWakeupTime: Date(),
                vehicleName: vehicleName,
                chargingColorName: chargingColorName,
                startedAt: startedAt,
                commandProgress: nil
            )
            let sent = await pushCommandConfirmation(
                pendingCommand: pendingCommand,
                pushToken: pushToken,
                event: .update,
                payload: restoredPayload,
                staleDate: Date().addingTimeInterval(staleInterval)
            )
            if sent {
                lastPushedFingerprintByToken[pushToken] = DisplayFingerprint(
                    activityType: restoreType,
                    status: latestStatus
                )
            }
        } else {
            lastPushedFingerprintByToken.removeValue(forKey: pushToken)
            await pushCommandConfirmation(
                pendingCommand: pendingCommand,
                pushToken: pushToken,
                event: .end,
                payload: outcomePayload,
                dismissalDate: Date().addingTimeInterval(isHardFailure ? 12 : 8)
            )
        }
    }

    @discardableResult
    private func pushCommandConfirmation(
        pendingCommand: String,
        pushToken: String,
        event: LiveActivityPushEvent,
        payload: EncryptedContentStatePayload,
        staleDate: Date? = nil,
        dismissalDate: Date? = nil
    ) async -> Bool {
        do {
            let result = try await pushEncrypted(
                pushToken: pushToken,
                event: event,
                payload: payload,
                staleDate: staleDate,
                dismissalDate: dismissalDate,
                priority: 10
            )
            if result == .sent {
                logger.info("Sent command confirmation (\(pendingCommand)) \(event.rawValue) push to \(pushToken.prefix(12))...")
                return true
            }
            return false
        } catch {
            logger.error("Failed encrypting/sending command confirmation (\(pendingCommand)) \(event.rawValue) push to \(pushToken.prefix(12))...: \(error)")
            return false
        }
    }

    public static func isCommandConfirmed(_ command: String, status: VehicleStatus) -> Bool {
        switch command {
        case "lock":
            return status.lockStatus == .locked
        case "unlock":
            return status.lockStatus == .unlocked
        case "startCharge":
            return status.evStatus?.charging == true
        case "stopCharge":
            return status.evStatus?.charging == false
        case "startClimate":
            return status.climateStatus.airControlOn
        case "stopClimate":
            return !status.climateStatus.airControlOn
        default:
            return false
        }
    }

    private static func persistentActivityType(for command: String) -> String? {
        switch command {
        case "startCharge": return "charging"
        case "startClimate": return "climate"
        default: return nil
        }
    }

    private static func stoppedActivityType(for command: String) -> String? {
        switch command {
        case "stopCharge": return "charging"
        case "stopClimate": return "climate"
        default: return nil
        }
    }

    private static func isTransientCommandPollError(_ error: APIError) -> Bool {
        switch error.errorType {
        case .serverError, .concurrentRequest:
            return true
        default:
            return false
        }
    }

    private static func conciseErrorMessage(_ error: Error) -> String {
        let raw = (error as? APIError)?.message ?? error.localizedDescription
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Command failed" }
        if trimmed.count <= 64 { return trimmed }
        return String(trimmed.prefix(61)) + "…"
    }

    private static func fallbackStatus(vin: String) -> VehicleStatus {
        VehicleStatus(
            vin: vin,
            evStatus: nil,
            location: .init(latitude: 0, longitude: 0),
            lockStatus: .unknown,
            climateStatus: .init(
                defrostOn: false,
                airControlOn: false,
                steeringWheelHeatingOn: false,
                temperature: Temperature(value: 72, units: .fahrenheit)
            )
        )
    }

    public func unregisterToken(_ pushToken: String) async throws {
        lastPushedFingerprintByToken.removeValue(forKey: pushToken)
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
            // Leave cards currently confirming a command alone until confirmation finishes.
            if confirmingVINs.contains(reg.vin) {
                skipped += 1
                continue
            }
            // Expire registrations older than 8 hours (ActivityKit maximum)
            if now.timeIntervalSince(reg.startedAt) >= 8 * 3600 {
                lastPushedFingerprintByToken.removeValue(forKey: reg.pushToken)
                climateStartLocationByToken.removeValue(forKey: reg.pushToken)
                try? await store.deleteLiveActivity(pushToken: reg.pushToken)
                logger.info("Expired 8h Live Activity registration for \(reg.vin.prefix(8)) device=\(reg.deviceId.uuidString.prefix(8))")
                ended += 1
                continue
            }

            let vehicleSummary = try? await store.getVehicle(vin: reg.vin)
            if reg.activityType == "climate",
               climateStartLocationByToken[reg.pushToken] == nil,
               let cachedLoc = vehicleSummary?.cachedStatus?.location,
               cachedLoc.hasCoordinates {
                climateStartLocationByToken[reg.pushToken] = cachedLoc
            }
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
                if reg.activityType == "climate",
                   climateStartLocationByToken[reg.pushToken] == nil,
                   status.location.hasCoordinates {
                    climateStartLocationByToken[reg.pushToken] = status.location
                }
                let climateStartLoc = climateStartLocationByToken[reg.pushToken]
                var stillActive = Self.isStillActive(
                    activityType: reg.activityType,
                    status: status,
                    startedAt: reg.startedAt,
                    startLocation: climateStartLoc,
                    now: now
                )

                if !stillActive && reg.activityType == "charging" {
                    logger.info("Cached status shows charging stopped for \(reg.vin.prefix(8)); confirming live")
                    if let liveStatus = try? await oem.fetchVehicleStatus(
                        vin: reg.vin,
                        cached: false,
                        bypassLocalTTL: true,
                        now: now
                    ) {
                        status = liveStatus
                        stillActive = Self.isStillActive(
                            activityType: reg.activityType,
                            status: status,
                            startedAt: reg.startedAt,
                            startLocation: climateStartLoc,
                            now: now
                        )
                    }
                }

                let staleInterval = Self.staleIntervalSeconds(activityType: reg.activityType, status: status)
                let fingerprint = DisplayFingerprint(activityType: reg.activityType, status: status)
                if stillActive,
                   reg.activityType != "debug",
                   lastPushedFingerprintByToken[reg.pushToken] == fingerprint,
                   let lastPushed = reg.lastPushedAt,
                   now.timeIntervalSince(lastPushed) < staleInterval * 0.65 {
                    try? await store.markLiveActivityPolled(pushToken: reg.pushToken, now: now)
                    skipped += 1
                    continue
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

                // Routine periodic ticks use APNs priority 5 so they don't exhaust
                // iOS's strict high-priority Live Activity budget; ending an activity
                // uses priority 10 so the card dismisses promptly.
                let endDismissal: Date? = stillActive
                    ? nil
                    : (reg.activityType == "climate" ? now : now.addingTimeInterval(60))
                let result = try await pushEncrypted(
                    pushToken: reg.pushToken,
                    event: event,
                    payload: payload,
                    staleDate: stillActive ? now.addingTimeInterval(staleInterval) : nil,
                    dismissalDate: endDismissal,
                    priority: stillActive ? 5 : 10
                )

                let socDesc = status.evStatus.map { "\(Int($0.evRange.percentage.rounded()))%" } ?? "n/a"
                let powerDesc = status.evStatus.map { String(format: "%.1fkW", $0.chargeSpeed) } ?? "n/a"
                let rangeDesc = status.evStatus.map { "\(Int($0.evRange.range.length.rounded()))\($0.evRange.range.units.rawValue)" } ?? "n/a"
                let syncDesc = status.syncDate.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
                let nextInterval = Self.pollIntervalSeconds(activityType: reg.activityType, lastStatus: status)

                switch result {
                case .sent:
                    if stillActive {
                        lastPushedFingerprintByToken[reg.pushToken] = fingerprint
                        try? await store.markLiveActivityPushed(pushToken: reg.pushToken, now: now)
                        pushed += 1
                        logger.info("Pushed Live Activity update #\(nextWakeupCount) for \(reg.vin.prefix(8)) device=\(reg.deviceId.uuidString.prefix(8)): soc=\(socDesc) power=\(powerDesc) range=\(rangeDesc) charging=\(status.evStatus?.charging ?? false) sync=\(syncDesc) nextPoll=\(Int(nextInterval))s")
                    } else {
                        lastPushedFingerprintByToken.removeValue(forKey: reg.pushToken)
                        climateStartLocationByToken.removeValue(forKey: reg.pushToken)
                        try? await store.deleteLiveActivity(pushToken: reg.pushToken)
                        ended += 1
                        let moved = climateStartLoc.flatMap { VehicleStatus.distanceMeters(from: $0, to: status.location) }.map { "\(Int($0))m" } ?? "n/a"
                        logger.info("Ended Live Activity (\(reg.activityType)) for \(reg.vin.prefix(8)) device=\(reg.deviceId.uuidString.prefix(8)): airCtrl=\(status.climateStatus.airControlOn) driving=\(status.isDriving) moved=\(moved) soc=\(socDesc) sync=\(syncDesc)")
                    }
                case .invalidToken(let reason):
                    lastPushedFingerprintByToken.removeValue(forKey: reg.pushToken)
                    climateStartLocationByToken.removeValue(forKey: reg.pushToken)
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
        // Skip any VIN that already has an active Live Activity (charging, climate, debug,
        // or in-flight command confirmation) so starting climate or locking while plugged in
        // doesn't trigger a duplicate charging card.
        let activeActivityVINs = Set(registrations.map(\.vin)).union(confirmingVINs)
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
        alert: LiveActivityAlert? = nil,
        priority: Int = 10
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
            alert: alert,
            priority: priority
        )
        let result = await relayClient.pushLiveActivity(request)
        switch result {
        case .sent:
            break
        case .invalidToken(let reason):
            logger.warning("Live Activity push (\(event.rawValue)) rejected with invalid token \(pushToken.prefix(12))...: \(reason)")
        case .failed(let code, let message):
            logger.warning("Live Activity push (\(event.rawValue)) failed (\(code)) for \(pushToken.prefix(12))...: \(message)")
        }
        return result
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
        if activityType == "climate" {
            // Remote climate runs its countdown locally in SwiftUI; keep a 12-minute
            // stale window so unchanged 45s status polls don't need redundant pushes.
            return 12 * 60
        }
        let base = pollIntervalSeconds(activityType: activityType, lastStatus: status)
        return max(base * 3.5, 180)
    }

    public static func isStillActive(
        activityType: String,
        status: VehicleStatus,
        startedAt: Date? = nil,
        startLocation: VehicleStatus.Location? = nil,
        now: Date = Date()
    ) -> Bool {
        switch activityType {
        case "charging":
            return status.evStatus?.charging == true || status.evStatus?.isWaitingForScheduledCharge == true
        case "climate":
            guard status.climateStatus.airControlOn else { return false }
            if status.isDriving { return false }
            if let startLocation,
               let moved = VehicleStatus.distanceMeters(from: startLocation, to: status.location),
               moved > Self.climateDrivingDistanceMeters {
                return false
            }
            if let startedAt, now.timeIntervalSince(startedAt) >= Self.climateMaxLifetimeSeconds {
                return false
            }
            return true
        case "debug":
            return true
        default:
            return false
        }
    }
}
