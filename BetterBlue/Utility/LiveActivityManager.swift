//
//  LiveActivityManager.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 12/13/25.
//

#if canImport(ActivityKit)
import ActivityKit
#endif
import BetterBlueKit
import CryptoKit
import Foundation
import OSLog
import SwiftData
import UIKit
import WidgetKit

#if DEBUG
private let liveActivityBackendURL = "https://betterblue-push-relay-development.up.railway.app"
#else
private let liveActivityBackendURL = "https://betterblue-push-relay-production.up.railway.app"
#endif

@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    #if DEBUG
    private static let deviceTokenKey = "LiveActivityDeviceToken.debug"
    #else
    private static let deviceTokenKey = "LiveActivityDeviceToken"
    #endif

    /// Persisted APNs device token so cold background wakeups / nightly pushes
    /// can call the backend before `didRegisterForRemoteNotifications` fires.
    private var deviceToken: String? = UserDefaults.standard.string(forKey: LiveActivityManager.deviceTokenKey)
    private var isRegisteredWithBackend = false
    private var lastBackendRegistrationDate: Date?
    private var lastRegisteredIntervalMinutes: Int?
    private var isObservingPushToStartTokens = false
    private var isObservingSelfHostedActivities = false
    private var selfHostedTokenTasks: [String: Task<Void, Never>] = [:]
    private var registeredSelfHostedTokens: [String: (serverURL: String, pushToken: String, activityType: LiveActivityType)] = [:]
    private var commandPollTasksByVIN: [String: Task<Void, Never>] = [:]

    /// Minimum interval between idempotent foreground re-registrations for an
    /// already-active Live Activity, recovering if the backend row expired or
    /// was dropped without spamming `/wakeup` on every local UI refresh
    /// (BetterBlue#138).
    private static let backendReregisterInterval: TimeInterval = 15 * 60

    /// Adaptive charging wakeup intervals (minutes) based on plug type and
    /// power so L3 fast charges stay live while multi-hour L1/L2 sessions stay
    /// inside iOS's silent background push budget.
    nonisolated static let dcFastChargeWakeupMinutes = 2
    nonisolated static let level2ChargeWakeupMinutes = 10
    nonisolated static let level1ChargeWakeupMinutes = 15

    /// Power threshold (kW) above which a session is treated as L3 DC fast
    /// charging even if the automaker omits the DC plug code (e.g. EU CCS2).
    nonisolated static let dcFastChargePowerThresholdKW: Double = 25.0
    /// Power threshold (kW) below which a non-DC session is treated as L1.
    nonisolated static let level1ChargePowerThresholdKW: Double = 3.0

    /// Chooses the backend wakeup cadence for `status`. Detects DC fast
    /// chargers immediately from `knownPlugType == .dcCharger` even while
    /// ramping up at 0 kW, and falls back to power thresholds for `.unknownPlug`.
    nonisolated static func wakeupIntervalMinutes(
        for status: VehicleStatus,
        activityType: LiveActivityType = .charging
    ) -> Int {
        guard activityType == .charging else { return 1 }
        guard let ev = status.evStatus else { return level2ChargeWakeupMinutes }
        if ev.knownPlugType == .dcCharger || ev.chargeSpeed >= dcFastChargePowerThresholdKW {
            return dcFastChargeWakeupMinutes
        }
        if ev.chargeSpeed > 0 && ev.chargeSpeed < level1ChargePowerThresholdKW {
            return level1ChargeWakeupMinutes
        }
        return level2ChargeWakeupMinutes
    }

    /// Default stale interval when no charging-speed context is available.
    /// Past it, iOS marks the card stale (`context.isStale`) and it greys out
    /// instead of passing a frozen reading off as live.
    nonisolated static let staleInterval: TimeInterval = 35 * 60

    /// How long an update's numbers count as current for `status` — scales
    /// with the wakeup interval (15 min for L3 DC, 35 min for L2 AC, 50 min
    /// for L1 AC) so 2–3 delayed pushes don't prematurely grey out the card.
    nonisolated static func staleInterval(for status: VehicleStatus) -> TimeInterval {
        let minutes = wakeupIntervalMinutes(for: status, activityType: .charging)
        return TimeInterval(max(15, minutes * 3 + 5) * 60)
    }

    /// The stale date for content carrying a fresh status.
    nonisolated static func freshStaleDate() -> Date {
        Date().addingTimeInterval(staleInterval)
    }

    /// The stale date for content showing `status`. A car waiting for its
    /// schedule stays accurate until the charge is due, so its card goes
    /// stale only once that time has passed without an update.
    nonisolated static func staleDate(for status: VehicleStatus, now: Date = Date()) -> Date {
        let interval = staleInterval(for: status)
        guard let ev = status.evStatus, ev.isWaitingForScheduledCharge else {
            return now.addingTimeInterval(interval)
        }
        guard let start = ev.expectedChargeStart(after: now) else {
            return now.addingTimeInterval(2 * 3600)
        }
        return max(start, now).addingTimeInterval(interval)
    }

    /// A card that has been up this long is replaced, not updated, when
    /// its car goes from waiting to charging. ActivityKit ends every
    /// Live Activity 8 hours after it starts, so a card started at 6 PM
    /// for an 11:30 PM charge would otherwise vanish mid-charge at 2 AM.
    private static let replaceWaitingCardAfter: TimeInterval = 3600

    private init() {}

    func setDeviceToken(_ token: String) {
        let tokenChanged = deviceToken != token
        deviceToken = token
        UserDefaults.standard.set(token, forKey: Self.deviceTokenKey)
        if tokenChanged {
            isRegisteredWithBackend = false
            lastBackendRegistrationDate = nil
            lastRegisteredIntervalMinutes = nil
        }
        AppLogger.liveActivity.info("Device token set: \(token.prefix(12), privacy: .public)...")

        // If we have active Live Activities, register with backend now
        #if canImport(ActivityKit)
        if let activity = Activity<VehicleActivityAttributes>.activities.first(where: Self.isLive),
           !isRegisteredWithBackend {
            let state = activity.content.state.resolved()
            let interval = Self.effectiveChargingIntervalMinutes(fallbackStatus: state.status, activityType: state.activityType)
            Task {
                await registerWithBackend(
                    activityType: state.activityType,
                    intervalMinutes: interval,
                    startAt: Self.wakeupStart(for: state.status, activityType: state.activityType)
                )
            }
        }
        #endif
        Task { await syncNightlyCheck() }
    }

    // MARK: - Lookup

    #if canImport(ActivityKit)
    /// True while a Live Activity can still receive updates (`.active` or
    /// `.stale`). Excludes `.ended` and `.dismissed` cards, which ActivityKit
    /// can keep in `Activity.activities` for up to 4 hours after ending.
    nonisolated static func isLive(_ activity: Activity<VehicleActivityAttributes>) -> Bool {
        switch activity.activityState {
        case .active, .stale: return true
        case .ended, .dismissed: return false
        @unknown default: return false
        }
    }

    /// The card for a vehicle. Cards started by a push carry no VIN in
    /// their attributes (nothing identifying goes through the backend),
    /// so those match on the VIN in their content or the vehicle's id.
    nonisolated static func activity(forVIN vin: String, vehicleId: UUID? = nil) -> Activity<VehicleActivityAttributes>? {
        Activity<VehicleActivityAttributes>.activities.first { activity in
            guard Self.isLive(activity) else { return false }
            if activity.attributes.vin == vin, !vin.isEmpty { return true }
            guard activity.attributes.vin.isEmpty else { return false }
            if !vin.isEmpty, activity.content.state.resolved().status.vin == vin { return true }
            return vehicleId != nil && activity.attributes.vehicleId == vehicleId
        }
    }
    #endif

    /// What the manager needs to know about a vehicle outside a
    /// SwiftData scope.
    struct VehicleSnapshot: Sendable {
        let id: UUID
        let vin: String
        let displayName: String
        let startClimateColorName: String?
        let chargingColorName: String?

        @MainActor init(_ vehicle: BBVehicle) {
            id = vehicle.id
            vin = vehicle.vin
            displayName = vehicle.displayName
            startClimateColorName = vehicle.startClimateColorName
            chargingColorName = vehicle.chargingColorName
        }
    }

    // MARK: - Wakeup pushes

    /// Handle a wakeup push from the backend - fetch fresh data and update all Live Activities
    ///
    /// Restructured to minimise SwiftData lock hold time during the
    /// background wakeup window. The old shape held the container's
    /// `mainContext` for the entire loop body, which kept a SQLite
    /// connection live across multiple seconds of HTTP — exactly the
    /// pattern that trips RunningBoard's 0xdead10cc kill if iOS
    /// suspends us mid-request. The new shape:
    ///
    ///   1. Snapshots only the active live-activity VINs (Sendable
    ///      strings) so we don't iterate `Activity.activities` from
    ///      inside a SwiftData scope.
    ///   2. For each VIN, opens a *fresh* `ModelContext` in a tight
    ///      `do { … }` block. Fetch → HTTP → save → drop. SwiftData
    ///      releases that context's tracking state at scope exit;
    ///      saves complete promptly because change sets are small.
    ///   3. Saves explicitly with `try context.save()` so writes flush
    ///      before the context drops (the default fresh context does
    ///      not autosave the way `mainContext` does).
    ///   4. Defers the `refreshActivity(…)` ActivityKit update until
    ///      *after* the SwiftData scope, so there's no chance of the
    ///      live-activity push holding open the SQLite connection.
    func handleWakeupPush() async {
        AppLogger.liveActivity.info("Handling wakeup push...")

        #if canImport(ActivityKit)
        // Snapshot just the identifiers — Sendable values — so iteration
        // happens outside any SwiftData scope. A push-started card that
        // hasn't been filled in yet has neither VIN; its vehicle id finds it.
        let targets = Activity<VehicleActivityAttributes>.activities
            .filter(Self.isLive)
            .filter { $0.content.state.resolved().activityType != .command }
            .map { activity in
                (
                    vin: activity.attributes.vin.isEmpty ? activity.content.state.resolved().status.vin : activity.attributes.vin,
                    vehicleId: activity.attributes.vehicleId
                )
            }
        guard !targets.isEmpty else {
            AppLogger.liveActivity.info("No active Live Activities to update; unregistering from backend")
            await unregisterFromBackend()
            return
        }

        guard let container = Self.backgroundContainer() else {
            AppLogger.liveActivity.error("Failed to create model container")
            return
        }

        for target in targets {
            AppLogger.liveActivity.info("Updating Live Activity for VIN: \(target.vin.prefix(8), privacy: .public)...")

            // Per-iteration scope: fresh context, save, drop at end.
            // ActivityKit work happens outside the per-iteration context
            // scope so the push doesn't extend the SwiftData lock-hold window.
            do {
                let existingActivity = Self.activity(forVIN: target.vin, vehicleId: target.vehicleId)
                let existingState = existingActivity?.content.state.resolved()
                let existingActivityType = existingState?.activityType
                let existingSyncDate = existingState?.status.syncDate

                guard var fetched = try await updateVehicleStatus(
                    vin: target.vin, vehicleId: target.vehicleId, container: container
                ) else {
                    // No vehicle/account for this VIN — the activity is orphaned
                    // (e.g. the vehicle was removed). End it so wakeups stop.
                    await retireActivity(forVIN: target.vin, vehicleId: target.vehicleId, reason: "vehicle or account not found")
                    continue
                }

                // Automaker cached endpoints can lag behind a recent live fetch
                // (e.g. right after manually starting a charge) and return a
                // snapshot older than what the Live Activity already displays.
                // Ignore strictly older cached snapshots rather than regressing
                // or prematurely retiring the card.
                if let existingSyncDate,
                   let incomingSyncDate = fetched.0.syncDate,
                   incomingSyncDate < existingSyncDate {
                    AppLogger.liveActivity.info(
                        "Ignoring stale cached status for \(target.vin.prefix(8), privacy: .public) (incoming \(incomingSyncDate, privacy: .public) < current \(existingSyncDate, privacy: .public))"
                    )
                    continue
                }

                // Before retiring a charging Live Activity on a cached
                // `charging == false` reading, confirm once directly with the
                // vehicle (`cached: false`). Cached endpoints occasionally lag
                // or return a transient non-charging snapshot mid-charge.
                if existingActivityType == .charging,
                   !Self.isStillLive(activityType: .charging, status: fetched.0) {
                    AppLogger.liveActivity.info(
                        "Cached wakeup reported charging inactive for \(target.vin.prefix(8), privacy: .public); verifying live before retiring"
                    )
                    if let live = try await updateVehicleStatus(
                        vin: target.vin, vehicleId: target.vehicleId, container: container, cached: false
                    ) {
                        fetched = live
                    }
                }

                // Authoritative: only refresh when this fetch confirms the
                // vehicle is still in the activity's state; otherwise end the
                // activity so the backend stops waking us (BetterBlue#88).
                await refreshOrRetireActivity(for: fetched.1, status: fetched.0)
            } catch {
                AppLogger.liveActivity.error(
                    "Error updating Live Activity for \(target.vin.prefix(8), privacy: .public): \(error)"
                )
                // A permanently-broken session fails identically on every 1/min
                // wakeup forever — the background CPU/battery drain in #88. Retire
                // the activity so the push stream stops; transient errors (server
                // hiccup, network blip) are left alone to retry on the next push.
                if Self.isUnrecoverableWakeupError(error) {
                    await retireActivity(forVIN: target.vin, vehicleId: target.vehicleId, reason: "session unrecoverable")
                }
            }
        }
        #endif
    }

    /// Max number of 1/min background wakeups before an activity is force-ended
    /// regardless of reported state — a safety net so a stuck or stale
    /// "charging" status can't keep the wakeup-push loop alive forever (#88).
    /// Set well beyond any realistic charge session (~24h at one wakeup/minute).
    private static let maxWakeups = 1440
    /// Remote climate auto-stops after ~10 min; dismiss any climate Live Activity
    /// still running past 15 min or once the vehicle is driving.
    nonisolated private static let climateMaxLifetimeSeconds: TimeInterval = 15 * 60
    nonisolated private static let climateDrivingDistanceMeters: Double = 150
    private var climateStartLocationByVIN: [String: VehicleStatus.Location] = [:]

    nonisolated static func isStillLive(
        activityType: LiveActivityType,
        status: VehicleStatus,
        startedAt: Date? = nil,
        startLocation: VehicleStatus.Location? = nil,
        now: Date = Date()
    ) -> Bool {
        switch activityType {
        case .charging:
            // Waiting for the schedule keeps a charging card: the charge
            // is coming, and the card says when.
            return status.evStatus?.charging == true || status.evStatus?.isWaitingForScheduledCharge == true
        case .climate:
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
        case .debug: return true // manually controlled; never auto-end
        case .command: return false // transient; managed by beginCommandProgress/finishCommandProgress
        case .none: return false
        }
    }

    /// Refresh the activity **only** if this wakeup's fresh status confirms
    /// the vehicle is still in the activity's state; otherwise end it.
    /// Being authoritative here — rather than trusting the
    /// `updateActivity` side-effect inside `fetchVehicleStatus` — closes the
    /// window where a just-ended activity could be revived by a blind refresh.
    private func refreshOrRetireActivity(for vehicle: VehicleSnapshot, status: VehicleStatus) async {
        #if canImport(ActivityKit)
        guard let activity = Self.activity(forVIN: vehicle.vin, vehicleId: vehicle.id) else {
            return // already ended (e.g. charging stopped -> updateActivity ended it)
        }

        let state = activity.content.state.resolved()
        let startLocation = climateStartLocationByVIN[vehicle.vin]
        let stillLive = Self.isStillLive(
            activityType: state.activityType,
            status: status,
            startedAt: state.startedAt,
            startLocation: startLocation
        )

        guard stillLive else {
            await retireActivity(forVIN: vehicle.vin, vehicleId: vehicle.id, reason: "vehicle no longer in activity state")
            return
        }
        guard state.wakeupCount < Self.maxWakeups else {
            await retireActivity(forVIN: vehicle.vin, vehicleId: vehicle.id, reason: "exceeded max wakeups")
            return
        }

        if Self.shouldReplace(state: state, with: status),
           await replaceFromBackground(activity, vehicle: vehicle, status: status) {
            let nextInterval = Self.effectiveChargingIntervalMinutes(fallbackStatus: status, activityType: .charging)
            await registerWithBackend(
                activityType: .charging,
                intervalMinutes: nextInterval,
                startAt: Self.wakeupStart(for: status, activityType: .charging, deferInitialChargingWakeup: true)
            )
            return
        }

        let previousInterval = Self.wakeupIntervalMinutes(for: state.status, activityType: state.activityType)
        let nextInterval = Self.wakeupIntervalMinutes(for: status, activityType: state.activityType)
        let wasWaiting = state.status.evStatus?.isWaitingForScheduledCharge == true
        let isWaiting = status.evStatus?.isWaitingForScheduledCharge == true

        await refreshActivity(for: vehicle.vin, vehicleId: vehicle.id, status: status, incrementWakeup: true, vehicle: vehicle)
        AppLogger.liveActivity.info("Updated Live Activity for \(vehicle.vin.prefix(8), privacy: .public)")

        // If the charging speed tier changed (e.g. EU CCS2 ramped up to DC
        // fast-charge speeds, or settled onto L1) or a waiting car transitioned
        // into charging, update the backend wakeup interval.
        if state.activityType == .charging && (previousInterval != nextInterval || wasWaiting != isWaiting) {
            let effectiveInterval = Self.effectiveChargingIntervalMinutes(fallbackStatus: status, activityType: .charging)
            await registerWithBackend(
                activityType: .charging,
                intervalMinutes: effectiveInterval,
                startAt: Self.wakeupStart(for: status, activityType: .charging, deferInitialChargingWakeup: true)
            )
        }
        #endif
    }

    #if canImport(ActivityKit)
    /// A waiting card that has just seen its car start charging, and has
    /// been up long enough that ActivityKit's 8-hour limit would cut the
    /// charge short.
    private static func shouldReplace(state: VehicleActivityAttributes.ContentState, with status: VehicleStatus) -> Bool {
        guard state.activityType == .charging,
              state.status.evStatus?.isWaitingForScheduledCharge == true,
              status.evStatus?.charging == true else { return false }
        let startedAt = state.startedAt ?? .distantPast
        return Date().timeIntervalSince(startedAt) > replaceWaitingCardAfter
    }

    /// Swaps an old card for a fresh one while the app is in the
    /// background, where it can't start one itself: the backend starts it
    /// with a push. Returns false (leaving the old card alone) if no new
    /// card turns up.
    private func replaceFromBackground(
        _ old: Activity<VehicleActivityAttributes>,
        vehicle: VehicleSnapshot,
        status: VehicleStatus
    ) async -> Bool {
        nonisolated(unsafe) let old = old
        guard let fresh = await startActivityByPush(for: vehicle, status: status, excluding: old.id) else {
            return false
        }
        AppLogger.liveActivity.info("Replaced waiting Live Activity \(old.id, privacy: .public) with \(fresh.id, privacy: .public)")
        await old.end(nil, dismissalPolicy: .immediate)
        return true
    }
    #endif

    /// End a Live Activity and, if it was the last one, unregister from the
    /// backend so it stops sending wakeup pushes.
    private func retireActivity(forVIN vin: String, vehicleId: UUID?, reason: String) async {
        #if canImport(ActivityKit)
        guard let existingActivity = Self.activity(forVIN: vin, vehicleId: vehicleId) else {
            return
        }
        AppLogger.liveActivity.info(
            "Retiring Live Activity for \(vin.prefix(8), privacy: .public): \(reason, privacy: .public)"
        )
        nonisolated(unsafe) let activity = existingActivity
        let endedId = activity.id
        await activity.end(nil, dismissalPolicy: .immediate)
        let hasOtherActive = Activity<VehicleActivityAttributes>.activities.contains {
            $0.id != endedId && Self.isLive($0)
        }
        if !hasOtherActive {
            await unregisterFromBackend()
        }
        #endif
    }

    /// Whether a wakeup fetch error means the session is permanently broken
    /// (re-login won't help until the user re-authenticates), versus a
    /// transient failure worth retrying on the next push.
    private static func isUnrecoverableWakeupError(_ error: Error) -> Bool {
        guard let apiError = error as? APIError else { return false }
        switch apiError.errorType {
        case .invalidCredentials, .failedRetryLogin:
            return true
        default:
            return false
        }
    }

    /// The app's own container when there is one (always, in the app
    /// process); otherwise one without CloudKit — the app's container
    /// mirrors whatever it saves.
    private static func backgroundContainer() -> ModelContainer? {
        try? sharedBackgroundModelContainer()
    }

    /// Per-activity SwiftData scope. Opens a fresh `ModelContext`,
    /// fetches the vehicle (by VIN, or by id for a card that doesn't know
    /// its VIN yet), fires the HTTP refresh, persists, and returns the new
    /// status to the caller. The context drops when this function
    /// returns, so SwiftData releases its change-tracking state
    /// immediately rather than carrying it across every other activity in
    /// the same push batch.
    private func updateVehicleStatus(
        vin: String,
        vehicleId: UUID?,
        container: ModelContainer,
        cached: Bool = true
    ) async throws -> (VehicleStatus, VehicleSnapshot)? {
        let context = ModelContext(container)

        let descriptor: FetchDescriptor<BBVehicle>
        if !vin.isEmpty {
            descriptor = FetchDescriptor(predicate: #Predicate<BBVehicle> { $0.vin == vin })
        } else if let vehicleId {
            descriptor = FetchDescriptor(predicate: #Predicate<BBVehicle> { $0.id == vehicleId })
        } else {
            return nil
        }

        let matches = try context.fetch(descriptor)
        let resolvedVehicle = matches.first { $0.account != nil && !$0.isHidden }
            ?? matches.first { $0.account != nil }
        guard let vehicle = resolvedVehicle,
              let account = vehicle.account else {
            AppLogger.liveActivity.error("Vehicle or account not found for VIN: \(vin.prefix(8), privacy: .public)")
            return nil
        }

        try await account.initialize(modelContext: context, deviceType: .liveActivity)
        // Pass `updateLiveActivity: false`: the wakeup/nightly handler itself
        // calls `refreshOrRetireActivity`, avoiding a racing unstructured update
        // that could overwrite `wakeupCount`.
        let status = try await account.fetchVehicleStatus(
            for: vehicle,
            modelContext: context,
            cached: cached,
            updateLiveActivity: false
        )

        let isOlderCachedSnapshot: Bool = {
            guard cached,
                  let incoming = status.syncDate,
                  let existing = vehicle.syncDate else { return false }
            return incoming < existing
        }()
        if !isOlderCachedSnapshot {
            vehicle.updateStatus(with: status)
            try context.save()
        }
        return (status, VehicleSnapshot(vehicle))
    }

    // MARK: - Foreground updates

    func updateActivity(for vehicle: BBVehicle, status: VehicleStatus, modelContext: ModelContext) {
        #if canImport(ActivityKit)
        guard AppSettings.liveLiveActivitiesEnabled() else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        if let existing = Self.activity(forVIN: vehicle.vin, vehicleId: vehicle.id),
           let existingSyncDate = existing.content.state.resolved().status.syncDate,
           let incomingSyncDate = status.syncDate,
           incomingSyncDate < existingSyncDate {
            AppLogger.liveActivity.info(
                "Ignoring older status in updateActivity for \(vehicle.vin.prefix(8), privacy: .public) (incoming \(incomingSyncDate, privacy: .public) < current \(existingSyncDate, privacy: .public))"
            )
            return
        }

        let existingActivity = Self.activity(forVIN: vehicle.vin, vehicleId: vehicle.id)
        let existingState = existingActivity?.content.state.resolved()
        let existingType = existingState?.activityType

        // Don't interrupt any in-flight command progress card (Start Climate,
        // Start Charge, Lock, Unlock, Stop) while confirmation is still running.
        if let progress = existingState?.commandProgress,
           !progress.isExpired() {
            return
        }

        var type: LiveActivityType = .none
        let isPendingClimateCommand = existingType == .climate && commandPollTasksByVIN[vehicle.vin] != nil

        if existingType == .climate,
           climateStartLocationByVIN[vehicle.vin] == nil,
           let initialLoc = existingState?.status.location,
           initialLoc.hasCoordinates {
            climateStartLocationByVIN[vehicle.vin] = initialLoc
        }

        if vehicle.debugLiveActivity {
            type = .debug
        } else if existingType == .climate && (
            isPendingClimateCommand || Self.isStillLive(
                activityType: .climate,
                status: status,
                startedAt: existingState?.startedAt,
                startLocation: climateStartLocationByVIN[vehicle.vin]
            )
        ) {
            // Keep a user-initiated climate Live Activity in front even when the car
            // is plugged in and drawing shore power / waiting on a charge schedule,
            // unless the vehicle has started driving or remote climate has elapsed.
            type = .climate
        } else if status.evStatus?.charging == true || status.evStatus?.isWaitingForScheduledCharge == true {
            // Waiting for the schedule gets the charging card too, showing
            // when the charge starts.
            type = .charging
        }

        if type != .none {
            startOrUpdateActivity(for: vehicle, status: status, type: type)
        } else {
            climateStartLocationByVIN.removeValue(forKey: vehicle.vin)
            endActivity(for: vehicle)
        }
        #endif
    }

    nonisolated func refreshActivity(
        for vin: String,
        vehicleId: UUID? = nil,
        status: VehicleStatus,
        incrementWakeup: Bool = false,
        vehicle: VehicleSnapshot? = nil
    ) async {
        #if canImport(ActivityKit)
        guard let existingActivity = Self.activity(forVIN: vin, vehicleId: vehicleId) else {
            return
        }

        var updatedState = existingActivity.content.state.resolved()
        updatedState.status = status
        updatedState.isRefreshing = false
        if let progress = updatedState.commandProgress,
           progress.phase != .inProgress || progress.isExpired() {
            updatedState.commandProgress = nil
        }
        if incrementWakeup {
            updatedState.wakeupCount += 1
            updatedState.lastWakeupTime = Date()
        }
        if let vehicle {
            updatedState.vehicleName = vehicle.displayName
            updatedState.chargingColorName = vehicle.chargingColorName
        }

        await existingActivity.update(ActivityContent(state: updatedState, staleDate: Self.staleDate(for: status)))

        // Refresh widgets to stay in sync with live activity
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    nonisolated func setRefreshing(for vin: String, isRefreshing: Bool) async {
        #if canImport(ActivityKit)
        guard let existingActivity = Self.activity(forVIN: vin) else {
            return
        }

        var updatedState = existingActivity.content.state.resolved()
        updatedState.isRefreshing = isRefreshing

        // Same status as before, so it doesn't get any fresher.
        await existingActivity.update(
            ActivityContent(state: updatedState, staleDate: existingActivity.content.staleDate)
        )
        #endif
    }

    /// Start or stop the debug Live Activity based on the vehicle's debugLiveActivity flag
    func updateDebugActivity(for vehicle: BBVehicle) {
        #if canImport(ActivityKit)
        guard AppSettings.liveLiveActivitiesEnabled() else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        if vehicle.debugLiveActivity {
            // Start the debug Live Activity
            guard let status = createStatusFromVehicle(vehicle) else {
                AppLogger.liveActivity.error("Cannot start debug activity: missing vehicle status")
                return
            }
            startOrUpdateActivity(for: vehicle, status: status, type: .debug)
        } else {
            // End the debug Live Activity
            endActivity(for: vehicle)
        }
        #endif
    }

    func startCommandActivity(
        for vehicle: BBVehicle,
        type: LiveActivityType,
        modelContext: ModelContext,
        climatePresetName: String? = nil,
        climatePresetIcon: String? = nil
    ) {
        #if canImport(ActivityKit)
        guard AppSettings.liveLiveActivitiesEnabled() else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard let status = createStatusFromVehicle(vehicle) else { return }

        let vin = vehicle.vin
        let vehicleId = vehicle.id
        if type == .climate, status.location.hasCoordinates {
            climateStartLocationByVIN[vin] = status.location
        }

        startOrUpdateActivity(
            for: vehicle,
            status: status,
            type: type,
            climatePresetName: climatePresetName,
            climatePresetIcon: climatePresetIcon
        )

        // Avoid spawning a 35s polling task inside short-lived widget/intent extensions.
        guard Self.isAppActive else { return }

        // Cancel any previous poll task for this VIN so an older task's delayed
        // cleanup cannot kill a newly started activity.
        commandPollTasksByVIN[vin]?.cancel()
        commandPollTasksByVIN[vin] = Task { @MainActor [weak self] in
            defer {
                if self?.commandPollTasksByVIN[vin] != nil {
                    self?.commandPollTasksByVIN[vin] = nil
                }
            }

            var taskId = UIBackgroundTaskIdentifier.invalid
            if let app = UIApplication.value(forKeyPath: "sharedApplication") as? UIApplication {
                taskId = app.beginBackgroundTask(withName: "CommandActivityPoll") {
                    if taskId != .invalid {
                        app.endBackgroundTask(taskId)
                        taskId = .invalid
                    }
                }
            }

            defer {
                if let app = UIApplication.value(forKeyPath: "sharedApplication") as? UIApplication, taskId != .invalid {
                    app.endBackgroundTask(taskId)
                    taskId = .invalid
                }
            }

            for _ in 1...3 {
                do {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, vehicle.isLive, let account = vehicle.account else { return }
                try? await account.fetchAndUpdateVehicleStatus(
                    for: vehicle,
                    modelContext: modelContext,
                    cached: false
                )
                guard !Task.isCancelled, vehicle.isLive else { return }

                let chargingOrWaiting = vehicle.evStatus?.charging == true
                    || vehicle.evStatus?.isWaitingForScheduledCharge == true
                if (type == .climate && vehicle.climateStatus?.airControlOn == true) ||
                    (type == .charging && chargingOrWaiting) {
                    return
                }
            }

            guard !Task.isCancelled, vehicle.isLive else { return }
            let chargingOrWaiting = vehicle.evStatus?.charging == true
                || vehicle.evStatus?.isWaitingForScheduledCharge == true
            if (type == .climate && vehicle.climateStatus?.airControlOn != true) ||
                (type == .charging && !chargingOrWaiting) {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                if type == .climate, chargingOrWaiting, vehicle.isLive,
                   let fallbackStatus = self?.createStatusFromVehicle(vehicle) {
                    self?.startOrUpdateActivity(for: vehicle, status: fallbackStatus, type: .charging)
                } else {
                    await self?.retireActivity(forVIN: vin, vehicleId: vehicleId, reason: "command state did not confirm")
                }
            }
        }
        #endif
    }

    func createStatusFromVehicle(_ vehicle: BBVehicle) -> VehicleStatus? {
        guard let location = vehicle.location,
              let lock = vehicle.lockStatus,
              let climate = vehicle.climateStatus else { return nil }

        return VehicleStatus(
            vin: vehicle.vin,
            gasRange: vehicle.gasRange,
            evStatus: vehicle.evStatus,
            location: location,
            lockStatus: lock,
            climateStatus: climate,
            odometer: vehicle.odometer,
            syncDate: vehicle.syncDate
        )
    }

    private func fallbackStatus(for vehicle: BBVehicle) -> VehicleStatus {
        VehicleStatus(
            vin: vehicle.vin,
            gasRange: vehicle.gasRange,
            evStatus: vehicle.evStatus,
            location: vehicle.location ?? .init(latitude: 0, longitude: 0),
            lockStatus: vehicle.lockStatus ?? .unknown,
            climateStatus: vehicle.climateStatus ?? .init(
                defrostOn: false,
                airControlOn: false,
                steeringWheelHeatingOn: false,
                temperature: Temperature(value: 72, units: .fahrenheit)
            ),
            odometer: vehicle.odometer,
            syncDate: vehicle.syncDate
        )
    }

    // MARK: - Command Progress Live Activities (Siri / Widgets / Control Center)

    /// Tracks an in-flight vehicle command's Live Activity lifecycle so callers
    /// can show immediate progress before the API call returns and transition
    /// cleanly to success, failure, or a long-running Charging/Climate card.
    struct CommandProgressSession: Sendable {
        let vin: String
        let vehicleId: UUID
        let vehicle: VehicleSnapshot
        let kind: LiveActivityCommandKind
        let startedAt: Date
        let hadPreexistingActivity: Bool
        let preexistingActivityType: LiveActivityType?
        let activityId: String?
        let pushStartTask: Task<String?, Never>?
        let climatePresetName: String?
        let climatePresetIcon: String?
        let climateTemperature: Temperature?
        let selfHostedServerURL: String?
    }

    /// Starts (or overlays onto an existing card) a progress Live Activity right
    /// before executing a vehicle command from Siri, Shortcuts, Widgets, or Control Center.
    func beginCommandProgress(
        for vehicle: BBVehicle,
        kind: LiveActivityCommandKind,
        climatePresetName: String? = nil,
        climatePresetIcon: String? = nil,
        climateDurationMinutes: Int? = nil,
        climateTemperature: Temperature? = nil
    ) async -> CommandProgressSession? {
        #if canImport(ActivityKit)
        guard AppSettings.liveLiveActivitiesEnabled() else { return nil }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return nil }

        let now = Date()
        let snapshot = VehicleSnapshot(vehicle)
        var status = createStatusFromVehicle(vehicle) ?? fallbackStatus(for: vehicle)
        if kind == .startClimate, let climateTemperature {
            // Avoid flashing the vehicle's stale idle/off temperature (e.g. 62°F)
            // while starting climate at the user's requested target temperature.
            status.climateStatus.temperature = climateTemperature
        }
        let selfHostedServerURL = vehicle.account?.activeSelfHostedServerURL
        let progress = LiveActivityCommandProgress(kind: kind, phase: .inProgress, startedAt: now)

        if let existing = Self.activity(forVIN: vehicle.vin, vehicleId: vehicle.id) {
            let currentState = existing.content.state.resolved()
            var updatedState = currentState
            updatedState.commandProgress = progress
            updatedState.vehicleName = vehicle.displayName
            updatedState.chargingColorName = vehicle.chargingColorName
            if kind == .startClimate {
                updatedState.climatePresetName = climatePresetName ?? currentState.climatePresetName
                updatedState.climatePresetIcon = climatePresetIcon ?? currentState.climatePresetIcon
                if let climateDurationMinutes {
                    updatedState.climateDurationMinutes = climateDurationMinutes
                }
                if let climateTemperature {
                    updatedState.status.climateStatus.temperature = climateTemperature
                }
            }
            nonisolated(unsafe) let activity = existing
            await activity.update(ActivityContent(state: updatedState, staleDate: existing.content.staleDate))
            AppLogger.liveActivity.info(
                "Overlaying command progress (\(kind.rawValue, privacy: .public)) onto existing Live Activity \(existing.id.prefix(8), privacy: .public)"
            )
            return CommandProgressSession(
                vin: vehicle.vin,
                vehicleId: vehicle.id,
                vehicle: snapshot,
                kind: kind,
                startedAt: now,
                hadPreexistingActivity: true,
                preexistingActivityType: currentState.activityType,
                activityId: existing.id,
                pushStartTask: nil,
                climatePresetName: climatePresetName ?? currentState.climatePresetName,
                climatePresetIcon: climatePresetIcon ?? currentState.climatePresetIcon,
                climateTemperature: climateTemperature,
                selfHostedServerURL: selfHostedServerURL
            )
        }

        let initialType = kind.transitionsToPersistentActivityType ?? .command
        let contentState = VehicleActivityAttributes.ContentState(
            status: status,
            activityType: initialType,
            activityState: .starting,
            climatePresetName: climatePresetName,
            climatePresetIcon: climatePresetIcon,
            vehicleName: vehicle.displayName,
            chargingColorName: vehicle.chargingColorName,
            startedAt: now,
            commandProgress: progress,
            climateDurationMinutes: climateDurationMinutes
        )
        let attributes = VehicleActivityAttributes(
            vehicleName: vehicle.displayName,
            vin: vehicle.vin,
            vehicleId: vehicle.id,
            startClimateColorName: vehicle.startClimateColorName,
            chargingColorName: vehicle.chargingColorName
        )

        let needsPushToken = (selfHostedServerURL != nil)
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: contentState, staleDate: now.addingTimeInterval(5 * 60)),
                pushType: needsPushToken ? .token : nil
            )
            AppLogger.liveActivity.info(
                "Started command progress Live Activity \(activity.id.prefix(8), privacy: .public) directly for \(kind.rawValue, privacy: .public)"
            )
            return CommandProgressSession(
                vin: vehicle.vin,
                vehicleId: vehicle.id,
                vehicle: snapshot,
                kind: kind,
                startedAt: now,
                hadPreexistingActivity: false,
                preexistingActivityType: nil,
                activityId: activity.id,
                pushStartTask: nil,
                climatePresetName: climatePresetName,
                climatePresetIcon: climatePresetIcon,
                climateTemperature: climateTemperature,
                selfHostedServerURL: selfHostedServerURL
            )
        } catch {
            AppLogger.liveActivity.info(
                "Direct Activity.request for \(kind.rawValue, privacy: .public) unavailable (\(error)); falling back to push-to-start"
            )
            // Fire push-to-start concurrently so we never delay the vehicle API command.
            let pushTask = Task<String?, Never> { @MainActor [weak self] in
                guard let self else { return nil }
                let activity = await self.startActivityByPush(
                    for: snapshot,
                    status: status,
                    activityType: initialType,
                    activityState: .starting,
                    commandProgress: progress,
                    climatePresetName: climatePresetName,
                    climatePresetIcon: climatePresetIcon,
                    alertTitle: kind.pushStartAlertTitle,
                    alertBody: ""
                )
                return activity?.id
            }
            return CommandProgressSession(
                vin: vehicle.vin,
                vehicleId: vehicle.id,
                vehicle: snapshot,
                kind: kind,
                startedAt: now,
                hadPreexistingActivity: false,
                preexistingActivityType: nil,
                activityId: nil,
                pushStartTask: pushTask,
                climatePresetName: climatePresetName,
                climatePresetIcon: climatePresetIcon,
                climateTemperature: climateTemperature,
                selfHostedServerURL: selfHostedServerURL
            )
        }
        #else
        return nil
        #endif
    }

    /// Updates the subtitle detail on an in-flight command progress Live Activity
    /// (for example switching from "Sending…" to "Confirming…").
    func updateCommandProgressDetail(_ session: CommandProgressSession?, detail: String) async {
        #if canImport(ActivityKit)
        guard let session else { return }
        let target: Activity<VehicleActivityAttributes>? = {
            if let id = session.activityId {
                return Activity<VehicleActivityAttributes>.activities.first { $0.id == id && Self.isLive($0) }
            }
            return Self.activity(forVIN: session.vin, vehicleId: session.vehicleId)
        }()
        guard let activity = target else { return }
        var state = activity.content.state.resolved()
        guard var progress = state.commandProgress, progress.phase == .inProgress else { return }
        progress.detail = detail
        state.commandProgress = progress
        nonisolated(unsafe) let liveActivity = activity
        await liveActivity.update(ActivityContent(state: state, staleDate: liveActivity.content.staleDate))
        #endif
    }

    /// Hands off post-command vehicle confirmation to the user's self-hosted
    /// `BetterBlueServer` so the Live Activity stays alive until the vehicle actually
    /// confirms the requested state (even after a short-lived Widget or Siri intent exits).
    /// Returns `true` when the server accepted the handoff; `false` if not self-hosted or
    /// no ActivityKit push token was available (caller should fall back to local polling).
    func handOffCommandConfirmationToServer(_ session: CommandProgressSession?) async -> Bool {
        #if canImport(ActivityKit)
        guard let session,
              let serverURL = session.selfHostedServerURL,
              SelfHostedConfig.isPaired(serverURL: serverURL) else {
            return false
        }

        var targetActivity: Activity<VehicleActivityAttributes>? = {
            if let id = session.activityId {
                return Activity<VehicleActivityAttributes>.activities.first { $0.id == id && Self.isLive($0) }
            }
            return Self.activity(forVIN: session.vin, vehicleId: session.vehicleId)
        }()

        if targetActivity == nil, let pushTask = session.pushStartTask {
            let resolvedId: String? = await withTaskGroup(of: String?.self) { group in
                group.addTask { await pushTask.value }
                group.addTask {
                    try? await Task.sleep(for: .seconds(2.5))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let resolvedId {
                targetActivity = Activity<VehicleActivityAttributes>.activities.first {
                    $0.id == resolvedId && Self.isLive($0)
                }
            }
            if targetActivity == nil {
                targetActivity = Self.activity(forVIN: session.vin, vehicleId: session.vehicleId)
            }
        }
        session.pushStartTask?.cancel()

        guard let activity = targetActivity else { return false }
        nonisolated(unsafe) let observed = activity

        // Update the local card immediately while grabbing the push token.
        var state = observed.content.state.resolved()
        if var progress = state.commandProgress, progress.phase == .inProgress {
            progress.detail = "Confirming with vehicle…"
            state.commandProgress = progress
            await observed.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(5 * 60)))
        }

        let tokenData: Data?
        if let existing = observed.pushToken {
            tokenData = existing
        } else {
            tokenData = await withTaskGroup(of: Data?.self) { group in
                group.addTask {
                    for await data in observed.pushTokenUpdates {
                        return data
                    }
                    return nil
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(2.5))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }

        guard let tokenData else {
            AppLogger.liveActivity.warning(
                "No ActivityKit pushToken available for command confirmation handoff (\(session.kind.rawValue, privacy: .public)); falling back to local polling"
            )
            return false
        }

        let hex = tokenData.map { String(format: "%02x", $0) }.joined()
        let restoreType: String? = (session.hadPreexistingActivity && session.preexistingActivityType != .command)
            ? session.preexistingActivityType?.rawValue
            : nil
        let activityTypeStr = session.kind.transitionsToPersistentActivityType?.rawValue ?? "command"

        do {
            try await SelfHostedClient.registerLiveActivityTokens(
                serverURL: serverURL,
                SelfHostedLiveActivityTokenRequest(
                    vin: session.vin,
                    activityType: activityTypeStr,
                    pushToken: hex,
                    pushToStartToken: currentPushToStartToken(),
                    vehicleName: session.vehicle.displayName,
                    chargingColorName: session.vehicle.chargingColorName,
                    climatePresetName: session.climatePresetName,
                    climatePresetIcon: session.climatePresetIcon,
                    pendingCommand: session.kind.rawValue,
                    restoreActivityType: restoreType
                )
            )
            AppLogger.liveActivity.info(
                "Handed off command confirmation (\(session.kind.rawValue, privacy: .public)) for \(session.vin.prefix(8), privacy: .public) to \(SelfHostedConfig.displayHost(for: serverURL), privacy: .public)"
            )
            return true
        } catch {
            AppLogger.liveActivity.error(
                "Failed handing off command confirmation for \(session.vin.prefix(8), privacy: .public): \(error)"
            )
            return false
        }
        #else
        return false
        #endif
    }

    /// Finalizes a command progress Live Activity after the vehicle API call completes.
    func finishCommandProgress(
        _ session: CommandProgressSession?,
        result: Result<Void, Error>,
        updatedVehicleStatus: VehicleStatus? = nil
    ) async {
        #if canImport(ActivityKit)
        guard let session else { return }

        var targetActivity: Activity<VehicleActivityAttributes>? = {
            if let id = session.activityId {
                return Activity<VehicleActivityAttributes>.activities.first { $0.id == id && Self.isLive($0) }
            }
            return Self.activity(forVIN: session.vin, vehicleId: session.vehicleId)
        }()

        // If push-to-start was still delivering when the command returned, wait briefly.
        if targetActivity == nil, let pushTask = session.pushStartTask {
            let resolvedId: String? = await withTaskGroup(of: String?.self) { group in
                group.addTask { await pushTask.value }
                group.addTask {
                    try? await Task.sleep(for: .seconds(2.5))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let resolvedId {
                targetActivity = Activity<VehicleActivityAttributes>.activities.first {
                    $0.id == resolvedId && Self.isLive($0)
                }
            }
            if targetActivity == nil {
                targetActivity = Self.activity(forVIN: session.vin, vehicleId: session.vehicleId)
            }
        }
        session.pushStartTask?.cancel()

        guard let activity = targetActivity else {
            AppLogger.liveActivity.info(
                "No Live Activity available to finalize for \(session.kind.rawValue, privacy: .public)"
            )
            return
        }

        nonisolated(unsafe) let liveActivity = activity
        var state = activity.content.state.resolved()
        if let updatedVehicleStatus {
            state.status = updatedVehicleStatus
        }
        if session.kind == .startClimate,
           let climateTemperature = session.climateTemperature,
           updatedVehicleStatus == nil || !state.status.climateStatus.temperature.isPlausibleForDisplay {
            state.status.climateStatus.temperature = climateTemperature
        }
        state.vehicleName = session.vehicle.displayName
        state.chargingColorName = session.vehicle.chargingColorName
        if let presetName = session.climatePresetName {
            state.climatePresetName = presetName
        }
        if let presetIcon = session.climatePresetIcon {
            state.climatePresetIcon = presetIcon
        }

        let completedAt = Date()
        switch result {
        case .success:
            if session.kind == .lock {
                state.status.lockStatus = .locked
                state.status.lastUpdated = completedAt
            } else if session.kind == .unlock {
                state.status.lockStatus = .unlocked
                state.status.lastUpdated = completedAt
            }
            state.activityState = .running
            state.commandProgress = LiveActivityCommandProgress(
                kind: session.kind,
                phase: .succeeded,
                startedAt: session.startedAt,
                completedAt: completedAt
            )

            // 1. Commands that transition into a long-running Live Activity (Start Charge / Start Climate).
            // Transition directly into the live running state in a single update so the card
            // animates smoothly without redrawing through an intermediate confirmation screen.
            if let persistentType = session.kind.transitionsToPersistentActivityType {
                state.activityType = persistentType
                state.startedAt = completedAt
                state.commandProgress = nil
                let staleDate = Self.staleDate(for: state.status)
                await liveActivity.update(ActivityContent(state: state, staleDate: staleDate))

                if let serverURL = session.selfHostedServerURL {
                    await registerSelfHostedPushTokenBriefly(
                        for: liveActivity,
                        serverURL: serverURL,
                        vin: session.vin,
                        activityType: persistentType,
                        vehicleName: session.vehicle.displayName,
                        chargingColorName: session.vehicle.chargingColorName,
                        climatePresetName: state.climatePresetName,
                        climatePresetIcon: state.climatePresetIcon
                    )
                } else if persistentType == .charging {
                    let interval = Self.effectiveChargingIntervalMinutes(fallbackStatus: state.status, activityType: .charging)
                    await registerWithBackend(
                        activityType: .charging,
                        intervalMinutes: interval,
                        startAt: Self.wakeupStart(for: state.status, activityType: .charging, deferInitialChargingWakeup: true)
                    )
                }
                return
            }

            // 2. Stop commands that end a matching preexisting Charging / Climate activity.
            if let stopsType = session.kind.endsPreexistingActivityType,
               session.hadPreexistingActivity,
               session.preexistingActivityType == stopsType {
                await liveActivity.update(ActivityContent(state: state, staleDate: nil))
                try? await Task.sleep(for: .seconds(1.5))
                await endCommandActivity(liveActivity, finalState: state, dismissAfter: 8)
                return
            }

            // 3. Transient commands (Lock / Unlock / Stop when standalone).
            if !session.hadPreexistingActivity {
                await liveActivity.update(ActivityContent(state: state, staleDate: nil))
                try? await Task.sleep(for: .seconds(1.5))
                await endCommandActivity(liveActivity, finalState: state, dismissAfter: 8)
            } else {
                await liveActivity.update(ActivityContent(state: state, staleDate: liveActivity.content.staleDate))
                try? await Task.sleep(for: .seconds(2.2))
                if Self.isLive(liveActivity) {
                    var restored = liveActivity.content.state.resolved()
                    restored.commandProgress = nil
                    await liveActivity.update(ActivityContent(state: restored, staleDate: liveActivity.content.staleDate))
                }
            }

        case .failure(let error):
            let isVerificationTimeout = (error as? APIError)?.errorType == .statusVerificationTimeout
            state.commandProgress = LiveActivityCommandProgress(
                kind: session.kind,
                phase: isVerificationTimeout ? .unconfirmed : .failed,
                startedAt: session.startedAt,
                completedAt: completedAt,
                detail: isVerificationTimeout ? "Sent — awaiting vehicle status" : Self.conciseCommandError(error)
            )
            if !session.hadPreexistingActivity {
                state.activityState = isVerificationTimeout ? .running : .failed
                await liveActivity.update(ActivityContent(state: state, staleDate: nil))
                try? await Task.sleep(for: .seconds(2.0))
                await endCommandActivity(liveActivity, finalState: state, dismissAfter: isVerificationTimeout ? 8 : 10)
            } else {
                await liveActivity.update(ActivityContent(state: state, staleDate: liveActivity.content.staleDate))
                try? await Task.sleep(for: .seconds(2.8))
                if Self.isLive(liveActivity) {
                    var restored = liveActivity.content.state.resolved()
                    restored.commandProgress = nil
                    await liveActivity.update(ActivityContent(state: restored, staleDate: liveActivity.content.staleDate))
                }
            }
        }
        #endif
    }

    #if canImport(ActivityKit)
    private func endCommandActivity(
        _ activity: Activity<VehicleActivityAttributes>,
        finalState: VehicleActivityAttributes.ContentState,
        dismissAfter seconds: TimeInterval
    ) async {
        nonisolated(unsafe) let target = activity
        let endedId = target.id
        selfHostedTokenTasks.removeValue(forKey: endedId)?.cancel()
        let selfHostedEntry = registeredSelfHostedTokens.removeValue(forKey: endedId)
        await target.end(
            ActivityContent(state: finalState, staleDate: nil),
            dismissalPolicy: .after(Date().addingTimeInterval(seconds))
        )
        if let selfHostedEntry, SelfHostedConfig.isPaired(serverURL: selfHostedEntry.serverURL) {
            try? await SelfHostedClient.unregisterLiveActivityToken(
                serverURL: selfHostedEntry.serverURL,
                selfHostedEntry.pushToken
            )
        }
        let hasOtherActive = Activity<VehicleActivityAttributes>.activities.contains {
            $0.id != endedId && Self.isLive($0)
        }
        if !hasOtherActive {
            await unregisterFromBackend()
        }
    }

    /// Registers an activity's pushToken with a self-hosted server synchronously
    /// (up to 1.5s) so short-lived Widget/Siri extensions hand off Live Activity
    /// updates to BetterBlueServer before exiting.
    private func registerSelfHostedPushTokenBriefly(
        for activity: Activity<VehicleActivityAttributes>,
        serverURL: String,
        vin: String,
        activityType: LiveActivityType,
        vehicleName: String,
        chargingColorName: String?,
        climatePresetName: String?,
        climatePresetIcon: String?
    ) async {
        guard SelfHostedConfig.isPaired(serverURL: serverURL) else { return }
        nonisolated(unsafe) let observed = activity

        let tokenData: Data?
        if let existing = observed.pushToken {
            tokenData = existing
        } else {
            tokenData = await withTaskGroup(of: Data?.self) { group in
                group.addTask {
                    for await data in observed.pushTokenUpdates {
                        return data
                    }
                    return nil
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(1.5))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }

        if let tokenData {
            let hex = tokenData.map { String(format: "%02x", $0) }.joined()
            registeredSelfHostedTokens[observed.id] = (serverURL: serverURL, pushToken: hex, activityType: activityType)
            do {
                try await SelfHostedClient.registerLiveActivityTokens(
                    serverURL: serverURL,
                    SelfHostedLiveActivityTokenRequest(
                        vin: vin,
                        activityType: activityType.rawValue,
                        pushToken: hex,
                        pushToStartToken: currentPushToStartToken(),
                        vehicleName: vehicleName,
                        chargingColorName: chargingColorName,
                        climatePresetName: climatePresetName,
                        climatePresetIcon: climatePresetIcon
                    )
                )
                AppLogger.liveActivity.info(
                    "Registered intent-started Live Activity token \(hex.prefix(12), privacy: .public)... for \(vin.prefix(8), privacy: .public)"
                )
            } catch {
                AppLogger.liveActivity.error(
                    "Failed registering intent-started Live Activity token for \(vin.prefix(8), privacy: .public): \(error)"
                )
            }
        }

        if Self.isAppActive {
            observeSelfHostedPushToken(
                for: observed,
                serverURL: serverURL,
                vin: vin,
                activityType: activityType,
                vehicleName: vehicleName,
                chargingColorName: chargingColorName,
                climatePresetName: climatePresetName,
                climatePresetIcon: climatePresetIcon
            )
        }
    }
    #endif

    private static func conciseCommandError(_ error: Error) -> String {
        let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "Command failed" }
        if raw.count <= 64 { return raw }
        return String(raw.prefix(61)) + "…"
    }

    /// Whether the app is in the foreground, where it can start cards
    /// itself. False in extensions, which have no shared application.
    private static var isAppActive: Bool {
        #if canImport(ActivityKit)
        (UIApplication.value(forKeyPath: "sharedApplication") as? UIApplication)?.applicationState == .active
        #else
        false
        #endif
    }

    /// When the backend should start waking us for this status: the
    /// expected charge start for a car waiting on its schedule (no point
    /// polling a car that won't change for hours), one adaptive charging
    /// interval out when deferring the initial wakeup for a freshly-updated
    /// charging card, or now otherwise.
    nonisolated static func wakeupStart(
        for status: VehicleStatus,
        activityType: LiveActivityType = .charging,
        deferInitialChargingWakeup: Bool = false,
        now: Date = Date()
    ) -> Date? {
        if let ev = status.evStatus, ev.isWaitingForScheduledCharge {
            return ev.expectedChargeStart(after: now)
        }
        if deferInitialChargingWakeup && activityType == .charging {
            let minutes = wakeupIntervalMinutes(for: status, activityType: activityType)
            return now.addingTimeInterval(TimeInterval(minutes * 60))
        }
        return nil
    }

    #if canImport(ActivityKit)
    /// Picks the fastest (smallest) wakeup interval across all live charging
    /// activities so a device with both an L3 and an L2 charge keeps up with
    /// the faster session.
    private nonisolated static func effectiveChargingIntervalMinutes(
        fallbackStatus: VehicleStatus,
        activityType: LiveActivityType
    ) -> Int {
        guard activityType == .charging else { return 1 }
        let fallback = wakeupIntervalMinutes(for: fallbackStatus, activityType: .charging)
        let activeChargingIntervals = Activity<VehicleActivityAttributes>.activities
            .filter(Self.isLive)
            .map { $0.content.state.resolved() }
            .filter { $0.activityType == .charging }
            .map { wakeupIntervalMinutes(for: $0.status, activityType: .charging) }
        return activeChargingIntervals.min().map { min($0, fallback) } ?? fallback
    }
    #endif

    private func startOrUpdateActivity(
        for vehicle: BBVehicle,
        status: VehicleStatus,
        type: LiveActivityType,
        climatePresetName: String? = nil,
        climatePresetIcon: String? = nil
    ) {
        #if canImport(ActivityKit)
        var existingActivity = Self.activity(forVIN: vehicle.vin, vehicleId: vehicle.id)

        // A long-running waiting card whose car has started charging gets
        // replaced. In the foreground the app starts the new card itself.
        // In the background it can't, and this runs as a side effect of
        // the status fetch, before the wakeup handler has looked at the
        // card: leave the card alone so the handler can replace it by push.
        if let activity = existingActivity, type == .charging,
           Self.shouldReplace(state: activity.content.state.resolved(), with: status) {
            guard Self.isAppActive else { return }
            nonisolated(unsafe) let old = activity
            Task { await old.end(nil, dismissalPolicy: .immediate) }
            existingActivity = nil
        }

        if let activity = existingActivity {
            let currentState = activity.content.state.resolved()
            let wasWaiting = currentState.status.evStatus?.isWaitingForScheduledCharge == true
            var contentState = currentState
            contentState.status = status
            if currentState.activityType != type && type == .climate {
                contentState.startedAt = Date()
            }
            contentState.activityType = type
            contentState.climatePresetName = climatePresetName ?? currentState.climatePresetName
            contentState.climatePresetIcon = climatePresetIcon ?? currentState.climatePresetIcon
            contentState.vehicleName = vehicle.displayName
            contentState.chargingColorName = vehicle.chargingColorName
            if let progress = contentState.commandProgress,
               progress.phase != .inProgress || progress.isExpired() {
                contentState.commandProgress = nil
            }
            nonisolated(unsafe) let activity = activity
            Task { @MainActor in
                await activity.update(ActivityContent(state: contentState, staleDate: Self.staleDate(for: status)))
            }
            let selfHostedServerURL = vehicle.account?.activeSelfHostedServerURL
            let hasInFlightCommand = contentState.commandProgress?.phase == .inProgress
            if let selfHostedServerURL {
                let existingType = registeredSelfHostedTokens[activity.id]?.activityType
                if !hasInFlightCommand && (selfHostedTokenTasks[activity.id] == nil || existingType != type) {
                    observeSelfHostedPushToken(
                        for: activity,
                        serverURL: selfHostedServerURL,
                        vin: vehicle.vin,
                        activityType: type,
                        vehicleName: vehicle.displayName,
                        chargingColorName: vehicle.chargingColorName,
                        climatePresetName: climatePresetName,
                        climatePresetIcon: climatePresetIcon
                    )
                }
            } else {
                // Waiting holds the wakeups until the charge is due; charging
                // wants them now. Re-register when that flips, or when the
                // foregrounded app refreshes an existing activity whose backend
                // registration may have expired or been dropped (BetterBlue#138).
                let isWaiting = status.evStatus?.isWaitingForScheduledCharge == true
                let desiredInterval = Self.effectiveChargingIntervalMinutes(fallbackStatus: status, activityType: type)
                let intervalChanged = type == .charging && lastRegisteredIntervalMinutes != desiredInterval
                let registrationStale = !isRegisteredWithBackend
                    || lastBackendRegistrationDate.map { Date().timeIntervalSince($0) >= Self.backendReregisterInterval } ?? true
                if (type == .charging && (wasWaiting != isWaiting || intervalChanged))
                    || (Self.isAppActive && (type == .charging || type == .debug) && registrationStale) {
                    Task {
                        await registerWithBackend(
                            activityType: type,
                            intervalMinutes: desiredInterval,
                            startAt: Self.wakeupStart(for: status, activityType: type, deferInitialChargingWakeup: true)
                        )
                    }
                }
            }
        } else {
            let contentState = VehicleActivityAttributes.ContentState(
                status: status,
                activityType: type,
                climatePresetName: climatePresetName,
                climatePresetIcon: climatePresetIcon,
                vehicleName: vehicle.displayName,
                chargingColorName: vehicle.chargingColorName,
                startedAt: Date()
            )
            let attributes = VehicleActivityAttributes(
                vehicleName: vehicle.displayName,
                vin: vehicle.vin,
                vehicleId: vehicle.id,
                startClimateColorName: vehicle.startClimateColorName,
                chargingColorName: vehicle.chargingColorName
            )
            do {
                let selfHostedServerURL = vehicle.account?.activeSelfHostedServerURL
                let activity = try Activity.request(
                    attributes: attributes,
                    content: ActivityContent(state: contentState, staleDate: Self.staleDate(for: status)),
                    pushType: selfHostedServerURL != nil ? .token : nil
                )
                if let selfHostedServerURL {
                    observeSelfHostedPushToken(
                        for: activity,
                        serverURL: selfHostedServerURL,
                        vin: vehicle.vin,
                        activityType: type,
                        vehicleName: vehicle.displayName,
                        chargingColorName: vehicle.chargingColorName,
                        climatePresetName: climatePresetName,
                        climatePresetIcon: climatePresetIcon
                    )
                } else {
                    // Register with backend for wakeup pushes with the activity type
                    let desiredInterval = Self.effectiveChargingIntervalMinutes(fallbackStatus: status, activityType: type)
                    Task {
                        await registerWithBackend(
                            activityType: type,
                            intervalMinutes: desiredInterval,
                            startAt: Self.wakeupStart(for: status, activityType: type, deferInitialChargingWakeup: true)
                        )
                    }
                }
            } catch {
                AppLogger.liveActivity.error("Error requesting activity: \(error)")
            }
        }
        #endif
    }

    // MARK: - Backend

    private func postToBackend(_ path: String, body: [String: Any]) async throws -> Int {
        guard let url = URL(string: "\(liveActivityBackendURL)/\(path)") else { return 0 }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    private func registerWithBackend(
        activityType: LiveActivityType = .charging,
        intervalMinutes: Int? = nil,
        startAt: Date? = nil
    ) async {
        guard let deviceToken = deviceToken else {
            AppLogger.liveActivity.warning("No device token available for backend registration")
            return
        }

        // Only charging and debug get backend wakeup pushes. Climate
        // activities are short-lived and driven by the foregrounded
        // app's polling — registering them just stuffs the wakeup
        // table with rows that don't need long-term refresh. The
        // backend now rejects them with 400 too.
        guard activityType == .charging || activityType == .debug else {
            AppLogger.liveActivity.info(
                "Skipping backend registration for short-lived activity type: \(activityType.rawValue, privacy: .public)"
            )
            return
        }

        var body: [String: Any] = [
            "pushToken": deviceToken,
            "activityType": activityType.rawValue  // "charging" or "debug"
        ]
        if activityType == .charging, let intervalMinutes {
            body["intervalMinutes"] = intervalMinutes
        }
        if let startAt, startAt > Date() {
            // Milliseconds, like the backend's own timestamps.
            body["startAt"] = Int(startAt.timeIntervalSince1970 * 1000)
        }

        do {
            let statusCode = try await postToBackend("wakeup", body: body)
            if statusCode == 200 {
                isRegisteredWithBackend = true
                lastBackendRegistrationDate = Date()
                lastRegisteredIntervalMinutes = activityType == .charging ? intervalMinutes : 1
                let intervalDesc = intervalMinutes.map { ", interval: \($0)m" } ?? ""
                AppLogger.liveActivity.info("Registered with backend for wakeup pushes (type: \(activityType.rawValue, privacy: .public)\(intervalDesc, privacy: .public))")
            } else {
                AppLogger.liveActivity.error("Backend registration failed: \(statusCode)")
            }
        } catch {
            AppLogger.liveActivity.error("Backend registration error: \(error)")
        }
    }

    func unregisterFromBackendIfNoActiveActivities() async {
        #if canImport(ActivityKit)
        let hasActive = Activity<VehicleActivityAttributes>.activities.contains(where: Self.isLive)
        if !hasActive {
            await unregisterFromBackend()
        }
        #endif
    }

    private func unregisterFromBackend() async {
        guard let deviceToken = deviceToken else { return }
        do {
            let statusCode = try await postToBackend("wakeup/unregister", body: ["pushToken": deviceToken])
            if (200..<300).contains(statusCode) {
                isRegisteredWithBackend = false
                lastBackendRegistrationDate = nil
                lastRegisteredIntervalMinutes = nil
                AppLogger.liveActivity.info("Unregistered from backend")
            } else {
                AppLogger.liveActivity.error("Backend unregistration failed: \(statusCode)")
            }
        } catch {
            AppLogger.liveActivity.error("Backend unregistration error: \(error)")
        }
    }

    private func endActivity(for vehicle: BBVehicle) {
        #if canImport(ActivityKit)
        guard let existingActivity = Self.activity(forVIN: vehicle.vin, vehicleId: vehicle.id) else {
            return
        }

        nonisolated(unsafe) let activity = existingActivity
        let endedId = activity.id
        selfHostedTokenTasks.removeValue(forKey: endedId)?.cancel()
        let selfHostedEntry = registeredSelfHostedTokens.removeValue(forKey: endedId)
        Task { @MainActor in
            await activity.end(nil, dismissalPolicy: .immediate)

            if let selfHostedEntry, SelfHostedConfig.isPaired(serverURL: selfHostedEntry.serverURL) {
                try? await SelfHostedClient.unregisterLiveActivityToken(
                    serverURL: selfHostedEntry.serverURL,
                    selfHostedEntry.pushToken
                )
            }

            let hasOtherActive = Activity<VehicleActivityAttributes>.activities.contains {
                $0.id != endedId && Self.isLive($0)
            }
            if !hasOtherActive {
                await unregisterFromBackend()
            }
        }
        #endif
    }

    // MARK: - Push-to-start

    #if DEBUG
    private static let pushToStartTokenKey = "LiveActivityPushToStartToken.debug"
    #else
    private static let pushToStartTokenKey = "LiveActivityPushToStartToken"
    #endif

    /// Shared App Group defaults so both the main app and WidgetExtension
    /// (interactive widgets / Control Center) can access `pushToStartToken`.
    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: AppIdentifiers.appGroup) ?? .standard
    }

    private static func loadPersistedPushToStartToken() -> String? {
        sharedDefaults.string(forKey: pushToStartTokenKey)
            ?? UserDefaults.standard.string(forKey: pushToStartTokenKey)
    }

    private static func persistPushToStartToken(_ token: String?) {
        if let token {
            sharedDefaults.set(token, forKey: pushToStartTokenKey)
            UserDefaults.standard.set(token, forKey: pushToStartTokenKey)
        } else {
            sharedDefaults.removeObject(forKey: pushToStartTokenKey)
            UserDefaults.standard.removeObject(forKey: pushToStartTokenKey)
        }
    }

    /// The token the backend uses to start a card on this phone with a
    /// push. iOS hands it out once the app has asked for it and may
    /// rotate it; the latest is kept so a background wakeup or widget
    /// intent can use it.
    private(set) var pushToStartToken: String? = LiveActivityManager.loadPersistedPushToStartToken()

    /// Returns the live OS push-to-start token when available (iOS 17.2+),
    /// syncing it to shared App Group `UserDefaults` so extensions always
    /// see the latest token and stale tokens from another APNs environment
    /// (e.g. TestFlight -> Xcode Debug) are never sent.
    private func currentPushToStartToken() -> String? {
        #if canImport(ActivityKit)
        if #available(iOS 17.2, *),
           let liveData = Activity<VehicleActivityAttributes>.pushToStartToken {
            let liveHex = liveData.map { String(format: "%02x", $0) }.joined()
            if liveHex != pushToStartToken {
                pushToStartToken = liveHex
                Self.persistPushToStartToken(liveHex)
            }
            return liveHex
        }
        #endif
        if let persisted = Self.loadPersistedPushToStartToken() {
            pushToStartToken = persisted
            return persisted
        }
        return pushToStartToken
    }

    /// Starts listening for push-to-start tokens. Call at launch.
    func startObservingPushToStartTokens() {
        #if canImport(ActivityKit)
        guard !isObservingPushToStartTokens else { return }
        isObservingPushToStartTokens = true
        // Mirror any previously stored token into the shared App Group immediately.
        if let existing = currentPushToStartToken() {
            Self.persistPushToStartToken(existing)
        }
        Task {
            for await data in Activity<VehicleActivityAttributes>.pushToStartTokenUpdates {
                let token = data.map { String(format: "%02x", $0) }.joined()
                let changed = token != pushToStartToken
                pushToStartToken = token
                Self.persistPushToStartToken(token)
                if changed {
                    AppLogger.liveActivity.info("Push-to-start token updated: \(token.prefix(12), privacy: .public)... (len=\(token.count))")
                }
                for serverURL in SelfHostedConfig.pairedServerURLs where SelfHostedConfig.isPaired(serverURL: serverURL) {
                    do {
                        try await SelfHostedClient.registerLiveActivityTokens(
                            serverURL: serverURL,
                            SelfHostedLiveActivityTokenRequest(
                                vin: "",
                                activityType: "charging",
                                pushToken: nil,
                                pushToStartToken: token,
                                vehicleName: nil,
                                chargingColorName: nil,
                                climatePresetName: nil,
                                climatePresetIcon: nil
                            )
                        )
                        AppLogger.liveActivity.info("Synced push-to-start token to \(SelfHostedConfig.displayHost(for: serverURL), privacy: .public)")
                    } catch {
                        AppLogger.liveActivity.error("Failed syncing push-to-start token to \(SelfHostedConfig.displayHost(for: serverURL), privacy: .public): \(error)")
                    }
                }
            }
        }
        startObservingSelfHostedActivities()
        #endif
    }

    /// Continuously watches `Activity.activityUpdates` (and any already-live cards)
    /// so when a self-hosted server starts a Live Activity via push-to-start in the
    /// background, the phone immediately registers the new card's update `pushToken`
    /// back with that server for frequent overnight updates.
    func startObservingSelfHostedActivities() {
        #if canImport(ActivityKit)
        SelfHostedConfig.migrateSecretsToSharedKeychainIfNeeded()
        guard !isObservingSelfHostedActivities else { return }
        isObservingSelfHostedActivities = true
        for existing in Activity<VehicleActivityAttributes>.activities where Self.isLive(existing) {
            attachSelfHostedObserverIfNeeded(for: existing)
        }
        Task { @MainActor [weak self] in
            for await activity in Activity<VehicleActivityAttributes>.activityUpdates {
                AppLogger.liveActivity.info("Observed new Live Activity \(activity.id.prefix(8), privacy: .public) state=\(String(describing: activity.activityState), privacy: .public)")
                self?.attachSelfHostedObserverIfNeeded(for: activity)
            }
        }
        #endif
    }

    #if canImport(ActivityKit)
    private func attachSelfHostedObserverIfNeeded(for activity: Activity<VehicleActivityAttributes>) {
        guard Self.isLive(activity) else { return }
        guard selfHostedTokenTasks[activity.id] == nil else { return }
        guard SelfHostedConfig.hasAnyPairedServer else { return }

        let resolvedState = activity.content.state.resolved()
        guard resolvedState.activityType != .command else { return }
        let vin = !activity.attributes.vin.isEmpty ? activity.attributes.vin : resolvedState.status.vin
        guard !vin.isEmpty else {
            AppLogger.liveActivity.warning("Observed Live Activity \(activity.id.prefix(8), privacy: .public) with empty VIN after decrypt")
            return
        }

        guard let container = appModelContainer ?? Self.backgroundContainer() else { return }
        let context = ModelContext(container)
        let vehicles = (try? context.fetch(FetchDescriptor<BBVehicle>())) ?? []
        guard let vehicle = vehicles.first(where: { $0.vin == vin }),
              let serverURL = vehicle.account?.activeSelfHostedServerURL else {
            return
        }

        AppLogger.liveActivity.info("Attaching self-hosted pushToken observer for push-started activity \(activity.id.prefix(8), privacy: .public) VIN=\(vin.prefix(8), privacy: .public) server=\(SelfHostedConfig.displayHost(for: serverURL), privacy: .public)")
        observeSelfHostedPushToken(
            for: activity,
            serverURL: serverURL,
            vin: vin,
            activityType: resolvedState.activityType == .none ? .charging : resolvedState.activityType,
            vehicleName: resolvedState.vehicleName ?? vehicle.displayName,
            chargingColorName: resolvedState.chargingColorName ?? vehicle.chargingColorName,
            climatePresetName: resolvedState.climatePresetName,
            climatePresetIcon: resolvedState.climatePresetIcon
        )
    }
    #endif

    /// Called when the user pairs, unpairs, or changes a self-hosted server binding.
    /// Syncs push-to-start tokens to all paired servers and updates nightly check registration.
    func handleSelfHostedModeChanged(serverURL: String? = nil) async {
        if let token = currentPushToStartToken() {
            let targets = serverURL.map { [$0] } ?? SelfHostedConfig.pairedServerURLs
            for targetURL in targets where SelfHostedConfig.isPaired(serverURL: targetURL) {
                try? await SelfHostedClient.registerLiveActivityTokens(
                    serverURL: targetURL,
                    SelfHostedLiveActivityTokenRequest(
                        vin: "",
                        activityType: "charging",
                        pushToken: nil,
                        pushToStartToken: token,
                        vehicleName: nil,
                        chargingColorName: nil,
                        climatePresetName: nil,
                        climatePresetIcon: nil
                    )
                )
            }
        }

        // Cancel observers for any server that is no longer paired
        for (activityId, entry) in registeredSelfHostedTokens where !SelfHostedConfig.isPaired(serverURL: entry.serverURL) {
            selfHostedTokenTasks.removeValue(forKey: activityId)?.cancel()
            registeredSelfHostedTokens.removeValue(forKey: activityId)
        }

        await syncNightlyCheck()
    }

    #if canImport(ActivityKit)
    private func observeSelfHostedPushToken(
        for activity: Activity<VehicleActivityAttributes>,
        serverURL: String,
        vin: String,
        activityType: LiveActivityType,
        vehicleName: String,
        chargingColorName: String?,
        climatePresetName: String?,
        climatePresetIcon: String?
    ) {
        let activityId = activity.id
        selfHostedTokenTasks[activityId]?.cancel()
        nonisolated(unsafe) let observedActivity = activity
        selfHostedTokenTasks[activityId] = Task { @MainActor [weak self] in
            var lastSentHex: String?
            let sendToken: (Data) async -> Void = { tokenData in
                guard !Task.isCancelled, SelfHostedConfig.isPaired(serverURL: serverURL) else { return }
                let hex = tokenData.map { String(format: "%02x", $0) }.joined()
                guard hex != lastSentHex else { return }
                lastSentHex = hex
                self?.registeredSelfHostedTokens[activityId] = (serverURL: serverURL, pushToken: hex, activityType: activityType)
                do {
                    try await SelfHostedClient.registerLiveActivityTokens(
                        serverURL: serverURL,
                        SelfHostedLiveActivityTokenRequest(
                            vin: vin,
                            activityType: activityType.rawValue,
                            pushToken: hex,
                            pushToStartToken: self?.currentPushToStartToken(),
                            vehicleName: vehicleName,
                            chargingColorName: chargingColorName,
                            climatePresetName: climatePresetName,
                            climatePresetIcon: climatePresetIcon
                        )
                    )
                    AppLogger.liveActivity.info("Registered Live Activity update token \(hex.prefix(12), privacy: .public)... for \(vin.prefix(8), privacy: .public) on \(SelfHostedConfig.displayHost(for: serverURL), privacy: .public)")
                } catch {
                    lastSentHex = nil
                    AppLogger.liveActivity.error("Failed registering Live Activity update token for \(vin.prefix(8), privacy: .public): \(error)")
                }
            }

            if let initialToken = observedActivity.pushToken {
                await sendToken(initialToken)
            }
            for await tokenData in observedActivity.pushTokenUpdates {
                guard !Task.isCancelled, SelfHostedConfig.isPaired(serverURL: serverURL) else { break }
                await sendToken(tokenData)
            }
        }
    }
    #endif

    #if canImport(ActivityKit)
    /// A stand-in status for a card the backend starts: no VIN, no
    /// readings. It is all the backend ever sees, and the app replaces
    /// it with the real status as soon as the card appears.
    private static var placeholderStatus: VehicleStatus {
        VehicleActivityAttributes.ContentState.placeholderStatus
    }

    /// Asks the backend to start a Live Activity card with a push — used
    /// when iOS denies direct `Activity.request` in the background — then
    /// fills it in with `status` once it appears. What goes to the backend
    /// identifies nothing: an empty name and VIN, the stand-in status, and
    /// the vehicle's app-local id so the card can be matched up again.
    /// Returns nil if there's no token or no card turns up in time.
    private func startActivityByPush(
        for vehicle: VehicleSnapshot,
        status: VehicleStatus,
        activityType: LiveActivityType = .charging,
        activityState: LiveActivityState = .running,
        commandProgress: LiveActivityCommandProgress? = nil,
        climatePresetName: String? = nil,
        climatePresetIcon: String? = nil,
        alertTitle: String = "Charging Started",
        alertBody: String = "Your vehicle is charging.",
        excluding excludedId: String? = nil
    ) async -> Activity<VehicleActivityAttributes>? {
        guard let token = currentPushToStartToken() else {
            AppLogger.liveActivity.warning("No push-to-start token; can't start a Live Activity from the background")
            return nil
        }

        let attributes = VehicleActivityAttributes(
            vehicleName: "",
            vin: "",
            vehicleId: vehicle.id,
            startClimateColorName: vehicle.startClimateColorName,
            chargingColorName: vehicle.chargingColorName
        )
        let relayCommandProgress = commandProgress.map {
            LiveActivityCommandProgress(kind: $0.kind, phase: $0.phase, startedAt: $0.startedAt)
        }
        let placeholder = VehicleActivityAttributes.ContentState(
            status: Self.placeholderStatus,
            activityType: activityType,
            activityState: .starting,
            commandProgress: relayCommandProgress
        )
        do {
            let encoder = JSONEncoder()
            guard let attributesJSON = try JSONSerialization.jsonObject(with: encoder.encode(attributes)) as? [String: Any],
                  let stateJSON = try JSONSerialization.jsonObject(with: encoder.encode(placeholder)) as? [String: Any] else {
                return nil
            }
            let body: [String: Any] = [
                "pushToStartToken": token,
                "attributes": attributesJSON,
                "contentState": stateJSON,
                "staleDate": Int(Date().addingTimeInterval(10 * 60).timeIntervalSince1970),
                "alert": ["title": alertTitle, "body": alertBody]
            ]
            let statusCode = try await postToBackend("liveactivity/start", body: body)
            guard statusCode == 200 else {
                if statusCode == 404 {
                    pushToStartToken = nil
                    Self.persistPushToStartToken(nil)
                    AppLogger.liveActivity.warning("Push-to-start token rejected by APNs (404); cleared cached token")
                } else {
                    AppLogger.liveActivity.error("Push-to-start request failed: \(statusCode)")
                }
                return nil
            }
        } catch {
            AppLogger.liveActivity.error("Push-to-start request error: \(error)")
            return nil
        }

        guard let activity = await Self.awaitNewActivity(vehicleId: vehicle.id, excluding: excludedId, timeout: 8) else {
            AppLogger.liveActivity.warning("Push-started Live Activity didn't appear in time")
            return nil
        }

        var state = placeholder
        state.status = status
        state.activityState = activityState
        state.vehicleName = vehicle.displayName
        state.chargingColorName = vehicle.chargingColorName
        state.climatePresetName = climatePresetName
        state.climatePresetIcon = climatePresetIcon
        state.commandProgress = commandProgress
        state.startedAt = Date()
        nonisolated(unsafe) let started = activity
        await started.update(ActivityContent(state: state, staleDate: Self.staleDate(for: status)))
        return activity
    }

    /// The first card for `vehicleId` other than `excludedId`, waiting up
    /// to `timeout` seconds for the push to land.
    private nonisolated static func awaitNewActivity(
        vehicleId: UUID,
        excluding excludedId: String?,
        timeout: TimeInterval
    ) async -> Activity<VehicleActivityAttributes>? {
        if let existing = Activity<VehicleActivityAttributes>.activities.first(where: {
            isPushStarted($0, vehicleId: vehicleId, excluding: excludedId)
        }) {
            return existing
        }
        let foundId: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                for await activity in Activity<VehicleActivityAttributes>.activityUpdates
                    where isPushStarted(activity, vehicleId: vehicleId, excluding: excludedId) {
                    return activity.id
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return Activity<VehicleActivityAttributes>.activities.first { activity in
            if let foundId { return activity.id == foundId }
            return isPushStarted(activity, vehicleId: vehicleId, excluding: excludedId)
        }
    }

    private nonisolated static func isPushStarted(
        _ activity: Activity<VehicleActivityAttributes>,
        vehicleId: UUID,
        excluding excludedId: String?
    ) -> Bool {
        activity.attributes.vehicleId == vehicleId && activity.attributes.vin.isEmpty && activity.id != excludedId
    }
    #endif

    // MARK: - Nightly charge check

    /// What the backend holds for the nightly check.
    private struct NightlyRegistration: Codable, Equatable {
        let backendURL: String
        let pushToken: String
        /// Local "HH:mm".
        let time: String
        let timeZone: String
    }

    private static let lastNightlyRegistrationKey = "LastNightlyRegistration"

    /// The check time 5 minutes after the first EV's off-peak start, with
    /// that vehicle's name, or nil when no EV reports an off-peak window.
    static func defaultNightlyCheckTime(for vehicles: [BBVehicle]) -> (time: TimeOfDay, vehicleName: String, offPeakStart: TimeOfDay)? {
        let first = vehicles
            .filter { !$0.isHidden && $0.account != nil && $0.fuelType.hasElectricCapability }
            .sorted { $0.sortOrder < $1.sortOrder }
            .first { $0.evStatus?.chargingSchedule?.offPeakEnabled == true }
        guard let first, let start = first.evStatus?.chargingSchedule?.offPeakWindow.start else { return nil }
        return (start.adding(minutes: 5), first.displayName, start)
    }

    /// The time the nightly check runs: the user's own, else 5 minutes
    /// after the first EV's off-peak start, else 12:05 AM.
    static func nightlyCheckTime(for vehicles: [BBVehicle]) -> TimeOfDay {
        if let minutes = AppSettings.shared.nightlyChargeCheckMinutes {
            return TimeOfDay(minutesSinceMidnight: minutes)
        }
        return defaultNightlyCheckTime(for: vehicles)?.time ?? TimeOfDay(hour: 0, minute: 5)
    }

    /// Brings the backend's nightly check in line with the settings:
    /// registers (or re-times) it when on, removes it when off. Sends
    /// nothing when the backend already has the same thing.
    func syncNightlyCheck() async {
        guard let deviceToken else { return }
        let defaults = UserDefaults.standard
        let lastSent = defaults.data(forKey: Self.lastNightlyRegistrationKey)
            .flatMap { try? JSONDecoder().decode(NightlyRegistration.self, from: $0) }
        let settings = AppSettings.shared

        let vehicles = (try? appModelContainer?.mainContext.fetch(FetchDescriptor<BBVehicle>())) ?? []
        let directVehicles = vehicles.filter { $0.account?.activeSelfHostedServerURL == nil }
        let allVehiclesAreSelfHosted = !vehicles.isEmpty && directVehicles.isEmpty

        guard !allVehiclesAreSelfHosted, settings.liveActivitiesEnabled, settings.nightlyChargeCheckEnabled else {
            guard lastSent != nil else { return }
            do {
                let statusCode = try await postToBackend("nightly/unregister", body: ["pushToken": deviceToken])
                if (200..<300).contains(statusCode) {
                    defaults.removeObject(forKey: Self.lastNightlyRegistrationKey)
                    AppLogger.liveActivity.info("Nightly charge check off")
                } else {
                    AppLogger.liveActivity.error("Nightly unregister failed: \(statusCode)")
                }
            } catch {
                AppLogger.liveActivity.error("Nightly unregister error: \(error)")
            }
            return
        }

        let time = Self.nightlyCheckTime(for: directVehicles)
        let registration = NightlyRegistration(
            backendURL: liveActivityBackendURL,
            pushToken: deviceToken,
            time: String(format: "%02d:%02d", time.hour, time.minute),
            timeZone: TimeZone.current.identifier
        )
        guard registration != lastSent else { return }

        let body: [String: Any] = [
            "pushToken": registration.pushToken,
            "time": registration.time,
            "timeZone": registration.timeZone
        ]
        do {
            let statusCode = try await postToBackend("nightly", body: body)
            guard statusCode == 200 else {
                AppLogger.liveActivity.error("Nightly registration failed: \(statusCode)")
                return
            }
            defaults.set(try JSONEncoder().encode(registration), forKey: Self.lastNightlyRegistrationKey)
            AppLogger.liveActivity.info("Nightly charge check at \(registration.time, privacy: .public) \(registration.timeZone, privacy: .public)")
        } catch {
            AppLogger.liveActivity.error("Nightly registration error: \(error)")
        }
    }

    /// The nightly push: for each EV, see whether it's charging and, if
    /// it is and has no card, have the backend start one. Then tell the
    /// backend whether to try again in 10 minutes (a car still waiting on
    /// its schedule) or call it a night.
    func handleNightlyCheckPush() async {
        AppLogger.liveActivity.info("Handling nightly charge check...")
        #if canImport(ActivityKit)
        let settings = AppSettings.shared
        guard AppSettings.liveLiveActivitiesEnabled(), settings.nightlyChargeCheckEnabled,
              ActivityAuthorizationInfo().areActivitiesEnabled,
              let container = Self.backgroundContainer() else {
            await acknowledgeNightlyCheck(outcome: "disabled")
            return
        }

        let targets: [(vin: String, id: UUID)] = {
            let context = ModelContext(container)
            let vehicles = (try? context.fetch(FetchDescriptor<BBVehicle>())) ?? []
            return vehicles
                .filter {
                    !$0.isHidden
                        && $0.fuelType.hasElectricCapability
                        && $0.account != nil
                        && $0.account?.activeSelfHostedServerURL == nil
                }
                .sorted { $0.sortOrder < $1.sortOrder }
                .map { ($0.vin, $0.id) }
        }()

        var anyCharging = false
        var anyWaiting = false
        var fastestChargingInterval: Int?
        for target in targets {
            do {
                guard let fetched = try await updateVehicleStatus(
                    vin: target.vin, vehicleId: target.id, container: container
                ) else { continue }
                var (status, vehicle) = fetched

                // The cached status may predate the charge starting (the
                // car doesn't always report it). If it still says waiting
                // and is older than the expected start, ask the car itself.
                if let ev = status.evStatus, ev.isWaitingForScheduledCharge,
                   let start = ev.expectedChargeStart(after: (status.syncDate ?? status.lastUpdated).addingTimeInterval(-60)),
                   (status.syncDate ?? status.lastUpdated) < start, start <= Date(),
                   let live = try await updateVehicleStatus(
                       vin: target.vin, vehicleId: target.id, container: container, cached: false
                   ) {
                    (status, vehicle) = live
                }

                guard let ev = status.evStatus else { continue }
                if ev.charging {
                    let interval = Self.wakeupIntervalMinutes(for: status, activityType: .charging)
                    if Self.activity(forVIN: vehicle.vin, vehicleId: vehicle.id) != nil {
                        anyCharging = true
                        fastestChargingInterval = fastestChargingInterval.map { min($0, interval) } ?? interval
                        await refreshOrRetireActivity(for: vehicle, status: status)
                    } else if await startActivityByPush(for: vehicle, status: status) != nil {
                        anyCharging = true
                        fastestChargingInterval = fastestChargingInterval.map { min($0, interval) } ?? interval
                    } else {
                        anyWaiting = true // start failed; let the next nightly attempt retry
                    }
                } else if ev.isWaitingForScheduledCharge {
                    anyWaiting = true
                }
            } catch {
                AppLogger.liveActivity.error("Nightly check failed for \(target.vin.prefix(8), privacy: .public): \(error)")
                anyWaiting = true // try again on the next attempt
            }
        }

        if anyCharging {
            let interval = fastestChargingInterval ?? Self.level2ChargeWakeupMinutes
            await registerWithBackend(
                activityType: .charging,
                intervalMinutes: interval,
                startAt: Date().addingTimeInterval(TimeInterval(interval * 60))
            )
        }
        // Still waiting: let the backend's next attempt look again.
        if anyCharging || !anyWaiting {
            await acknowledgeNightlyCheck(outcome: anyCharging ? "charging" : "notCharging")
        }
        #endif
    }

    private func acknowledgeNightlyCheck(outcome: String) async {
        guard let deviceToken else { return }
        do {
            _ = try await postToBackend("nightly/ack", body: ["pushToken": deviceToken, "outcome": outcome])
        } catch {
            AppLogger.liveActivity.error("Nightly ack error: \(error)")
        }
    }
}

// MARK: - Types

public enum LiveActivityState: String, Codable, Hashable, Sendable {
    case starting, running, failed
}

public enum LiveActivityCommandKind: String, Codable, Hashable, Sendable {
    case lock
    case unlock
    case startCharge
    case stopCharge
    case startClimate
    case stopClimate

    public var inProgressTitle: String {
        switch self {
        case .lock: return "Locking…"
        case .unlock: return "Unlocking…"
        case .startCharge: return "Starting Charge…"
        case .stopCharge: return "Stopping Charge…"
        case .startClimate: return "Starting Climate…"
        case .stopClimate: return "Stopping Climate…"
        }
    }

    public var succeededTitle: String {
        switch self {
        case .lock: return "Locked"
        case .unlock: return "Unlocked"
        case .startCharge: return "Charging Started"
        case .stopCharge: return "Charging Stopped"
        case .startClimate: return "Climate Started"
        case .stopClimate: return "Climate Stopped"
        }
    }

    public var sentTitle: String {
        switch self {
        case .lock: return "Lock Sent"
        case .unlock: return "Unlock Sent"
        case .startCharge: return "Start Charge Sent"
        case .stopCharge: return "Stop Charge Sent"
        case .startClimate: return "Climate Sent"
        case .stopClimate: return "Stop Climate Sent"
        }
    }

    public var failedTitle: String {
        switch self {
        case .lock: return "Lock Failed"
        case .unlock: return "Unlock Failed"
        case .startCharge: return "Start Charge Failed"
        case .stopCharge: return "Stop Charge Failed"
        case .startClimate: return "Start Climate Failed"
        case .stopClimate: return "Stop Climate Failed"
        }
    }

    public var symbolName: String {
        switch self {
        case .lock: return "lock.fill"
        case .unlock: return "lock.open.fill"
        case .startCharge: return "bolt.fill"
        case .stopCharge: return "bolt.slash.fill"
        case .startClimate: return "fan.fill"
        case .stopClimate: return "fan.slash"
        }
    }

    public var pushStartAlertTitle: String {
        switch self {
        case .lock: return "Locking Vehicle"
        case .unlock: return "Unlocking Vehicle"
        case .startCharge: return "Starting Charge"
        case .stopCharge: return "Stopping Charge"
        case .startClimate: return "Starting Climate"
        case .stopClimate: return "Stopping Climate"
        }
    }

    public var transitionsToPersistentActivityType: LiveActivityType? {
        switch self {
        case .startCharge: return .charging
        case .startClimate: return .climate
        default: return nil
        }
    }

    public var endsPreexistingActivityType: LiveActivityType? {
        switch self {
        case .stopCharge: return .charging
        case .stopClimate: return .climate
        default: return nil
        }
    }
}

public enum LiveActivityCommandPhase: String, Codable, Hashable, Sendable {
    case inProgress
    case succeeded
    case unconfirmed
    case failed
}

public struct LiveActivityCommandProgress: Codable, Hashable, Sendable {
    public var kind: LiveActivityCommandKind
    public var phase: LiveActivityCommandPhase
    public var startedAt: Date
    public var completedAt: Date?
    public var detail: String?

    public init(
        kind: LiveActivityCommandKind,
        phase: LiveActivityCommandPhase,
        startedAt: Date = Date(),
        completedAt: Date? = nil,
        detail: String? = nil
    ) {
        self.kind = kind
        self.phase = phase
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.detail = detail
    }

    public var title: String {
        switch phase {
        case .inProgress: return kind.inProgressTitle
        case .succeeded: return kind.succeededTitle
        case .unconfirmed: return kind.sentTitle
        case .failed: return kind.failedTitle
        }
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        switch phase {
        case .inProgress:
            return now.timeIntervalSince(startedAt) > 75
        case .succeeded, .unconfirmed, .failed:
            return now.timeIntervalSince(completedAt ?? startedAt) > 15
        }
    }
}

public enum LiveActivityType: String, Codable, Hashable, Sendable {
    case climate, charging, debug, command, none

    public func message(for state: LiveActivityState) -> String {
        switch (self, state) {
        case (.climate, .starting): return "Starting Climate..."
        case (.climate, .running): return "Climate Active"
        case (.climate, .failed): return "Climate Failed"
        case (.charging, .starting): return "Starting Charge..."
        case (.charging, .running): return "Charging"
        case (.charging, .failed): return "Charge Failed"
        case (.debug, .starting): return "Debug Starting..."
        case (.debug, .running): return "Debug Active"
        case (.debug, .failed): return "Debug Failed"
        case (.command, .starting): return "Sending Command..."
        case (.command, .running): return "Command Sent"
        case (.command, .failed): return "Command Failed"
        case (.none, .starting): return "Updating..."
        case (.none, .running): return "Updated"
        case (.none, .failed): return "Update Failed"
        }
    }

    public var refreshIntervalMinutes: Int {
        return 1
    }
}

// MARK: - Activity Attributes

#if canImport(ActivityKit)
public struct VehicleActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var status: VehicleStatus
        public var activityType: LiveActivityType
        public var activityState: LiveActivityState
        public var isRefreshing: Bool
        public var climatePresetName: String?
        public var climatePresetIcon: String?
        // Debug fields
        public var wakeupCount: Int
        public var lastWakeupTime: Date?
        /// The vehicle's name and charging color, carried here as well as
        /// in the attributes because a card the backend starts has empty
        /// attributes (nothing identifying goes through it) and attributes
        /// can't change afterwards. The card prefers these.
        public var vehicleName: String?
        public var chargingColorName: String?
        /// When the card started, for replacing a long-running waiting
        /// card before ActivityKit's 8-hour limit ends it mid-charge.
        public var startedAt: Date?
        /// Optional base64 AES-256-GCM combined box carrying an encrypted JSON
        /// `ContentState` payload from a self-hosted `BetterBlueServer` relayed
        /// through `BetterBluePushRelay`. `nil` for standard unencrypted updates.
        public var encryptedPayload: String?
        /// Transient in-flight / just-completed command progress (e.g. Locking,
        /// Unlocking, Starting Charge from Siri, Widgets, or Control Center).
        public var commandProgress: LiveActivityCommandProgress?
        /// Remote climate runtime duration in minutes (default 10) for countdown
        /// progress ring and remaining-time display.
        public var climateDurationMinutes: Int?

        /// Non-identifying stand-in status used for push-to-start placeholders
        /// and as the cleartext shell when `encryptedPayload` carries the real state.
        public nonisolated static var placeholderStatus: VehicleStatus {
            VehicleStatus(
                vin: "",
                evStatus: VehicleStatus.EVStatus(
                    charging: true,
                    chargeSpeed: 0,
                    evRange: .init(range: Distance(length: 0, units: .miles), percentage: 0),
                    chargeTime: .seconds(0)
                ),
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

        public init(
            status: VehicleStatus,
            activityType: LiveActivityType = .none,
            activityState: LiveActivityState = .running,
            isRefreshing: Bool = false,
            climatePresetName: String? = nil,
            climatePresetIcon: String? = nil,
            wakeupCount: Int = 0,
            lastWakeupTime: Date? = nil,
            vehicleName: String? = nil,
            chargingColorName: String? = nil,
            startedAt: Date? = nil,
            encryptedPayload: String? = nil,
            commandProgress: LiveActivityCommandProgress? = nil,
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
            self.encryptedPayload = encryptedPayload
            self.commandProgress = commandProgress
            self.climateDurationMinutes = climateDurationMinutes
        }

        private enum CodingKeys: String, CodingKey {
            case status
            case activityType
            case activityState
            case isRefreshing
            case climatePresetName
            case climatePresetIcon
            case wakeupCount
            case lastWakeupTime
            case vehicleName
            case chargingColorName
            case startedAt
            case encryptedPayload
            case commandProgress
            case climateDurationMinutes
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let incomingEncrypted = try container.decodeIfPresent(String.self, forKey: .encryptedPayload)
            let isEncryptedOnly = incomingEncrypted != nil

            // Decrypt E2EE payloads right at decode time when possible so ActivityKit,
            // WidgetExtension, Dynamic Island, and the main app all see the cleartext
            // state immediately without redundant Keychain/AES calls per SwiftUI frame.
            if let incomingEncrypted,
               let decrypted = Self.decryptEnvelope(incomingEncrypted, using: nil).state {
                self = decrypted
                return
            }

            self.encryptedPayload = incomingEncrypted
            self.status = try container.decodeIfPresent(VehicleStatus.self, forKey: .status) ?? Self.placeholderStatus
            self.activityType = try container.decodeIfPresent(LiveActivityType.self, forKey: .activityType)
                ?? (isEncryptedOnly ? .charging : .none)
            self.activityState = try container.decodeIfPresent(LiveActivityState.self, forKey: .activityState)
                ?? (isEncryptedOnly ? .starting : .running)
            self.isRefreshing = try container.decodeIfPresent(Bool.self, forKey: .isRefreshing) ?? false
            self.climatePresetName = try container.decodeIfPresent(String.self, forKey: .climatePresetName)
            self.climatePresetIcon = try container.decodeIfPresent(String.self, forKey: .climatePresetIcon)
            self.wakeupCount = try container.decodeIfPresent(Int.self, forKey: .wakeupCount) ?? 0
            self.lastWakeupTime = try container.decodeIfPresent(Date.self, forKey: .lastWakeupTime)
            self.vehicleName = try container.decodeIfPresent(String.self, forKey: .vehicleName)
            self.chargingColorName = try container.decodeIfPresent(String.self, forKey: .chargingColorName)
            self.startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt)
            self.commandProgress = try container.decodeIfPresent(LiveActivityCommandProgress.self, forKey: .commandProgress)
            self.climateDurationMinutes = try container.decodeIfPresent(Int.self, forKey: .climateDurationMinutes)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            if let encryptedPayload {
                // When carrying an E2EE envelope, omit all cleartext display fields
                // so nothing identifying leaks to the relay and APNs stays well under 4 KB.
                try container.encode(encryptedPayload, forKey: .encryptedPayload)
                return
            }
            try container.encode(status, forKey: .status)
            try container.encode(activityType, forKey: .activityType)
            try container.encode(activityState, forKey: .activityState)
            try container.encode(isRefreshing, forKey: .isRefreshing)
            try container.encodeIfPresent(climatePresetName, forKey: .climatePresetName)
            try container.encodeIfPresent(climatePresetIcon, forKey: .climatePresetIcon)
            try container.encode(wakeupCount, forKey: .wakeupCount)
            try container.encodeIfPresent(lastWakeupTime, forKey: .lastWakeupTime)
            try container.encodeIfPresent(vehicleName, forKey: .vehicleName)
            try container.encodeIfPresent(chargingColorName, forKey: .chargingColorName)
            try container.encodeIfPresent(startedAt, forKey: .startedAt)
            try container.encodeIfPresent(commandProgress, forKey: .commandProgress)
            try container.encodeIfPresent(climateDurationMinutes, forKey: .climateDurationMinutes)
        }

        private nonisolated static let decryptDiagnosticKey = "LiveActivity.lastDecryptDiagnostic"
        private nonisolated static let decryptDiagnosticFilename = "last_la_decrypt_diag.txt"

        private nonisolated static var decryptDiagnosticFileURL: URL? {
            FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: AppIdentifiers.appGroup)?
                .appendingPathComponent(decryptDiagnosticFilename)
        }

        /// Last non-secret decryption diagnostic written by the WidgetExtension or app
        /// into the shared App Group so issues on the Lock Screen can be inspected in-app.
        public nonisolated static var lastDecryptDiagnostic: String? {
            if let fileURL = decryptDiagnosticFileURL,
               let text = try? String(contentsOf: fileURL, encoding: .utf8),
               !text.isEmpty {
                return text
            }
            return UserDefaults(suiteName: AppIdentifiers.appGroup)?.string(forKey: decryptDiagnosticKey)
        }

        private nonisolated static func recordDecryptDiagnostic(_ message: String) {
            let time = Date().formatted(date: .omitted, time: .standard)
            let formatted = "[\(time)] \(message)"
            if let fileURL = decryptDiagnosticFileURL {
                try? Data(formatted.utf8).write(to: fileURL, options: .atomic)
            }
            UserDefaults(suiteName: AppIdentifiers.appGroup)?
                .set(formatted, forKey: decryptDiagnosticKey)
        }

        /// Attempts to decrypt a base64 AES-256-GCM `ContentState` envelope using `key`
        /// (or every stored self-hosted server key in the shared Keychain when `key` is `nil`).
        private nonisolated static func decryptEnvelope(
            _ encryptedPayload: String,
            using key: SymmetricKey?
        ) -> (state: ContentState?, errorHint: String?) {
            let serverURLs = SelfHostedConfig.pairedServerURLs
            let candidateKeys: [SymmetricKey]
            let loadSummary: String
            if let key {
                candidateKeys = [key]
                loadSummary = "explicit"
            } else {
                let loaded = LiveActivityCrypto.loadAllKeysWithDiagnostics(serverURLs: serverURLs)
                candidateKeys = loaded.keys
                loadSummary = loaded.summary
            }
            guard !candidateKeys.isEmpty else {
                let msg = "noKeys(urls=\(serverURLs.count) \(loadSummary))"
                AppLogger.liveActivity.warning("Live Activity decrypt skipped: \(msg, privacy: .public)")
                Self.recordDecryptDiagnostic(msg)
                return (nil, msg)
            }
            var errors: [String] = []
            for candidate in candidateKeys {
                let fp = LiveActivityCrypto.keyFingerprint(candidate)
                let plaintext: Data
                do {
                    plaintext = try LiveActivityCrypto.decrypt(encryptedPayload, key: candidate)
                } catch {
                    errors.append("aes[\(fp)]:\(error)")
                    continue
                }
                do {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    var decrypted = try decoder.decode(ContentState.self, from: plaintext)
                    decrypted.encryptedPayload = nil
                    Self.recordDecryptDiagnostic("ok(fp=\(fp) soc=\(Int(decrypted.status.evStatus?.evRange.percentage ?? 0))% bytes=\(plaintext.count))")
                    return (decrypted, nil)
                } catch {
                    errors.append("decode[\(fp) bytes=\(plaintext.count)]:\(error)")
                }
            }
            let msg = "failed(keys=\(candidateKeys.count) \(loadSummary)): \(errors.joined(separator: "; "))"
            AppLogger.liveActivity.error("Live Activity decrypt failed: \(msg, privacy: .public)")
            Self.recordDecryptDiagnostic(msg)
            return (nil, msg)
        }

        /// Decrypts `encryptedPayload` using the supplied key (or trying every stored
        /// self-hosted server key in the shared Keychain/App Group when `key` is `nil`),
        /// returning the resolved cleartext `ContentState`.
        public nonisolated func resolved(using key: SymmetricKey? = nil) -> ContentState {
            guard let encryptedPayload else { return self }
            return Self.decryptEnvelope(encryptedPayload, using: key).state ?? self
        }

        /// Same as `resolved()`, plus the in-memory failure reason (never stale cross-process data).
        public nonisolated func resolvedWithDiagnostic(using key: SymmetricKey? = nil) -> (state: ContentState, errorHint: String?) {
            guard let encryptedPayload else { return (self, nil) }
            let result = Self.decryptEnvelope(encryptedPayload, using: key)
            return (result.state ?? self, result.errorHint)
        }

        /// Produces a cleartext-free encrypted `ContentState` envelope suitable for
        /// relaying through `BetterBluePushRelay`.
        public nonisolated func encrypted(using key: SymmetricKey) throws -> ContentState {
            var plain = self
            plain.encryptedPayload = nil
            let ciphertext = try LiveActivityCrypto.encryptJSON(plain, key: key)
            return ContentState(
                status: Self.placeholderStatus,
                activityType: .charging,
                activityState: .starting,
                encryptedPayload: ciphertext
            )
        }
    }

    public var vehicleName: String
    public var vin: String
    public var vehicleId: UUID
    /// Per-vehicle accent colors. Captured at activity-start time so the
    /// Live Activity can render in the user's chosen palette without doing
    /// SwiftData lookups in the widget process. Already-running activities
    /// won't reflect changes until the activity is restarted.
    public var startClimateColorName: String?
    public var chargingColorName: String?

    public init(
        vehicleName: String,
        vin: String,
        vehicleId: UUID,
        startClimateColorName: String? = nil,
        chargingColorName: String? = nil
    ) {
        self.vehicleName = vehicleName
        self.vin = vin
        self.vehicleId = vehicleId
        self.startClimateColorName = startClimateColorName
        self.chargingColorName = chargingColorName
    }
}
#endif
