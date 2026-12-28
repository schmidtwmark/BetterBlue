//
//  VehicleAppIntents.swift
//  BetterBlueWidget
//
//  Created by Mark Schmidt on 8/29/25.
//

#if canImport(ActivityKit)
import ActivityKit
#endif
import AppIntents
import BetterBlueKit
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
import SwiftData
import UniformTypeIdentifiers
import UserNotifications
import WidgetKit

// MARK: - Dynamic Per-Action Intent Authentication

/// Enforces the user's per-action authentication preference at runtime while
/// keeping every intent's static `authenticationPolicy` at `.alwaysAllowed`
/// (backwards-compatible with all existing Shortcuts, Widgets, and Controls).
private enum IntentAuthenticationGate {
    private enum AuthOutcome {
        case authenticated
        case notInteractive
        case denied
    }

    @MainActor
    static func authenticateIfNeeded<I: AppIntent>(
        for action: IntentAuthAction,
        intent: I
    ) async throws {
        guard AppSettings.liveRequiresIntentAuthentication(for: action) else {
            return
        }
        let reason = "Authenticate to \(action.authReason)"
        switch await evaluateLocalAuth(reason: reason) {
        case .authenticated:
            return
        case .denied:
            throw IntentError.authenticationRequired(action.displayName)
        case .notInteractive:
            do {
                try await intent.continueInForeground(
                    IntentDialog(stringLiteral: "Unlock your device to \(action.authReason)."),
                    alwaysConfirm: false
                )
            } catch {
                throw IntentError.authenticationRequired(action.displayName)
            }
            switch await evaluateLocalAuth(reason: reason) {
            case .authenticated:
                return
            case .notInteractive, .denied:
                throw IntentError.authenticationRequired(action.displayName)
            }
        }
    }

    private static func evaluateLocalAuth(reason: String) async -> AuthOutcome {
        #if canImport(LocalAuthentication)
        let context = LAContext()
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            if let laError = policyError as? LAError, laError.code == .passcodeNotSet {
                return .authenticated
            }
            return .notInteractive
        }

        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .authenticated : .denied
        } catch let error as LAError {
            switch error.code {
            case .notInteractive:
                return .notInteractive
            case .passcodeNotSet:
                return .authenticated
            default:
                return .denied
            }
        } catch {
            return .denied
        }
        #else
        return .authenticated
        #endif
    }
}

// MARK: - AppEnum Conformance for LiveActivityType

extension LiveActivityType: AppEnum {
    public static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "Activity Type")
    }

    public static var caseDisplayRepresentations: [LiveActivityType: DisplayRepresentation] {
        [
            .climate: DisplayRepresentation(title: "Climate"),
            .charging: DisplayRepresentation(title: "Charging"),
            .debug: DisplayRepresentation(title: "Debug"),
            .command: DisplayRepresentation(title: "Command"),
            .none: DisplayRepresentation(title: "None")
        ]
    }

    public static var allCases: [LiveActivityType] {
        [.climate, .charging, .debug, .command, .none]
    }
}

// MARK: - Live Activity Intents

struct StopLiveActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Live Activity"
    static let description = IntentDescription("Stop the current activity (climate or charging)")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "VIN")
    var vin: String

    @Parameter(title: "Activity Type")
    var activityType: LiveActivityType

    init() {
        vin = ""
        activityType = .none
    }

    init(vin: String, activityType: LiveActivityType) {
        self.vin = vin
        self.activityType = activityType
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if canImport(ActivityKit)
        switch activityType {
        case .climate:
            try await IntentAuthenticationGate.authenticateIfNeeded(for: .stopClimate, intent: self)
        case .charging:
            try await IntentAuthenticationGate.authenticateIfNeeded(for: .stopCharge, intent: self)
        case .debug, .command, .none:
            break
        }
        BBLogger.info(.intent, "StopLiveActivityIntent: Starting for VIN: \(vin), type: \(activityType)")

        // Find the existing activity (handles push-started cards whose VIN is in content state)
        guard let existingActivity = LiveActivityManager.activity(forVIN: vin) else {
            BBLogger.error(.intent, "StopLiveActivityIntent: No activity found for VIN: \(vin)")
            return .result()
        }

        // Fetch the vehicle and account
        let modelContainer = try sharedBackgroundModelContainer()
        let context = ModelContext(modelContainer)
        guard let (bbVehicle, account) = try? resolveVehicle(vin: vin, in: context) else {
            BBLogger.error(.intent, "StopLiveActivityIntent: Vehicle or account not found for VIN: \(vin)")
            return .result()
        }

        // Send the appropriate stop command
        do {
            switch activityType {
            case .climate:
                BBLogger.info(.intent, "StopLiveActivityIntent: Stopping climate...")
                try await account.stopClimate(bbVehicle, modelContext: context)
            case .charging:
                BBLogger.info(.intent, "StopLiveActivityIntent: Stopping charge...")
                try await account.stopCharge(bbVehicle, modelContext: context)
            case .debug:
                BBLogger.info(.intent, "StopLiveActivityIntent: Stopping debug activity...")
                bbVehicle.debugLiveActivity = false
                try context.save()
            case .command:
                BBLogger.info(.intent, "StopLiveActivityIntent: Dismissing transient command activity...")
            case .none:
                BBLogger.warning(.intent, "StopLiveActivityIntent: Activity type is .none, nothing to stop")
            }

            // End the Live Activity and unregister from wakeup backend if none remain
            nonisolated(unsafe) let activity = existingActivity
            await activity.end(nil, dismissalPolicy: .immediate)
            await LiveActivityManager.shared.unregisterFromBackendIfNoActiveActivities()
            BBLogger.info(.intent, "StopLiveActivityIntent: Activity ended successfully")

            // Send notification
            let actionName: String
            switch activityType {
            case .climate: actionName = "Climate"
            case .charging: actionName = "Charging"
            case .debug: actionName = "Debug"
            case .command: actionName = "Command"
            case .none: actionName = "Activity"
            }
            await sendNotification(title: "\(actionName) Stop Sent", body: "Command sent to \(bbVehicle.displayName)")

        } catch {
            BBLogger.error(.intent, "StopLiveActivityIntent: Error: \(error)")
        }

        return .result()
        #else
        return .result()
        #endif
    }
}

struct RefreshVehicleStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Refresh Vehicle Status"
    static let description = IntentDescription("Refresh the status of your vehicle")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle", description: "The vehicle to refresh")
    var vehicle: VehicleEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<VehicleEntity> & ProvidesDialog {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .statusAndRefresh, intent: self)
        let modelContainer = try sharedBackgroundModelContainer()
        let context = ModelContext(modelContainer)

        let (bbVehicle, account) = try resolveVehicle(vin: vehicle.vin, in: context)

        // Explicit user-invoked refresh intent → force real-time poll
        // AND a vehicle list refresh so a Siri / Control Center refresh
        // catches any metadata drift just like the in-app refresh
        // button does.
        try await account.fetchAndUpdateVehicleStatus(
            for: bbVehicle,
            modelContext: context,
            cached: false,
            forceVehicleListRefresh: true
        )
        try context.save()

        let unit = AppSettings.liveDistanceUnit()
        let allPresets = try await ClimatePresetEntity.defaultQuery.suggestedEntities()
        let updatedVehicle = VehicleEntity(from: bbVehicle, with: unit, allPresets: allPresets)

        WidgetCenter.shared.reloadAllTimelines()

        // Return the freshly-populated entity so a Shortcut can chain
        // "Refresh Vehicle Status → check isPluggedIn → notify."
        // The dialog still describes the result for Siri.
        return .result(
            value: updatedVehicle,
            dialog: "\(updatedVehicle.displayName) status updated. \(updatedVehicle.rangeText)"
        )
    }
}

struct GetVehicleStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Vehicle Status"
    static let description = IntentDescription("Get the current status of your vehicle")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle", description: "The vehicle to check")
    var vehicle: VehicleEntity

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<VehicleEntity> & ProvidesDialog {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .statusAndRefresh, intent: self)
        let modelContainer = try sharedBackgroundModelContainer()
        let context = ModelContext(modelContainer)

        let (bbVehicle, _) = try resolveVehicle(vin: vehicle.vin, in: context)

        // Build the freshly-populated entity first so both the returned
        // value and the Siri dialog reflect the latest stored status rather
        // than the potentially stale input `vehicle` parameter.
        let unit = AppSettings.liveDistanceUnit()
        let allPresets = try await ClimatePresetEntity.defaultQuery.suggestedEntities()
        let statusEntity = VehicleEntity(from: bbVehicle, with: unit, allPresets: allPresets)

        var statusComponents: [String] = []

        // Lock status
        if let lockStatus = bbVehicle.lockStatus {
            let lockText = lockStatus == .locked ? "locked" : "unlocked"
            statusComponents.append("Vehicle is \(lockText)")
        }

        // Range and battery/fuel information
        statusComponents.append("Range: \(statusEntity.rangeText)")

        // EV specific status
        if bbVehicle.fuelType.hasElectricCapability, let evStatus = bbVehicle.evStatus {
            statusComponents.append("Battery: \(Int(evStatus.evRange.percentage))%")

            if evStatus.pluggedIn {
                if evStatus.charging {
                    if evStatus.chargeSpeed > 0 {
                        statusComponents.append("Charging at \(String(format: "%.1f", evStatus.chargeSpeed)) kW")
                    } else {
                        statusComponents.append("Plugged in and charging")
                    }
                } else {
                    statusComponents.append("Plugged in but not charging")
                }
            }
        } else if bbVehicle.fuelType == .gas, let gasRange = bbVehicle.gasRange {
            statusComponents.append("Fuel: \(Int(gasRange.percentage))%")
        }

        // Climate status
        if let climateStatus = bbVehicle.climateStatus {
            if climateStatus.airControlOn {
                statusComponents.append("Climate control is on")
                if climateStatus.temperature.isPlausibleForDisplay {
                    let tempString = climateStatus.temperature.units.format(
                        climateStatus.temperature.value,
                        to: AppSettings.liveTemperatureUnit()
                    )
                    statusComponents.append("Target temperature: \(tempString)")
                }
            } else {
                statusComponents.append("Climate control is off")
            }
        }

        // Last updated info
        if let lastUpdated = bbVehicle.lastUpdated {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .short
            let timeText = formatter.localizedString(for: lastUpdated, relativeTo: Date())
            statusComponents.append("Last updated \(timeText)")
        }

        let statusText = statusComponents.joined(separator: "\n")
        return .result(
            value: statusEntity,
            dialog: IntentDialog(stringLiteral: statusText)
        )
    }
}

// MARK: - Property accessor intents
//
// These intents are first-class entries in the Shortcuts action
// library. Each takes a `VehicleEntity` parameter and returns a
// bare value (`Bool`, `Int`, `String`) so users don't have to
// discover the "Get Details of Vehicle" auto-generated action or
// learn the magic-variable property-picker UX — they can just
// search "Is Vehicle Plugged In" and add it directly.
//
// None of these refresh the vehicle status — they read the
// SwiftData-cached value. Chain `Refresh Vehicle Status` before
// them if you need a guaranteed-fresh reading.

@MainActor
private func fetchBBVehicle(forVin vin: String, context: ModelContext) throws -> BBVehicle {
    try resolveVehicle(vin: vin, in: context).0
}

struct IsVehiclePluggedInIntent: AppIntent {
    static let title: LocalizedStringResource = "Is Vehicle Plugged In"
    static let description = IntentDescription("Returns true if the vehicle's charging cable is connected.")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle")
    var vehicle: VehicleEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .statusAndRefresh, intent: self)
        let context = ModelContext(try sharedBackgroundModelContainer())
        let bbVehicle = try fetchBBVehicle(forVin: vehicle.vin, context: context)
        return .result(value: bbVehicle.evStatus?.pluggedIn ?? false)
    }
}

struct IsVehicleChargingIntent: AppIntent {
    static let title: LocalizedStringResource = "Is Vehicle Charging"
    static let description = IntentDescription("Returns true if the vehicle is actively drawing power.")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle")
    var vehicle: VehicleEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .statusAndRefresh, intent: self)
        let context = ModelContext(try sharedBackgroundModelContainer())
        let bbVehicle = try fetchBBVehicle(forVin: vehicle.vin, context: context)
        return .result(value: bbVehicle.evStatus?.charging ?? false)
    }
}

struct IsVehicleLockedIntent: AppIntent {
    static let title: LocalizedStringResource = "Is Vehicle Locked"
    static let description = IntentDescription("Returns true if the vehicle's doors are locked.")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle")
    var vehicle: VehicleEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .statusAndRefresh, intent: self)
        let context = ModelContext(try sharedBackgroundModelContainer())
        let bbVehicle = try fetchBBVehicle(forVin: vehicle.vin, context: context)
        return .result(value: bbVehicle.lockStatus == .locked)
    }
}

struct IsClimateOnIntent: AppIntent {
    static let title: LocalizedStringResource = "Is Climate Control On"
    static let description = IntentDescription("Returns true if climate control is currently running.")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle")
    var vehicle: VehicleEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .statusAndRefresh, intent: self)
        let context = ModelContext(try sharedBackgroundModelContainer())
        let bbVehicle = try fetchBBVehicle(forVin: vehicle.vin, context: context)
        return .result(value: bbVehicle.climateStatus?.airControlOn ?? false)
    }
}

struct GetBatteryPercentageIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Battery Percentage"
    static let description = IntentDescription("Returns the EV battery percentage (0–100), or the fuel level for ICE vehicles.")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle")
    var vehicle: VehicleEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .statusAndRefresh, intent: self)
        let context = ModelContext(try sharedBackgroundModelContainer())
        let bbVehicle = try fetchBBVehicle(forVin: vehicle.vin, context: context)
        // EV battery first; fall back to gas tank percentage for ICE.
        if bbVehicle.fuelType.hasElectricCapability, let ev = bbVehicle.evStatus {
            return .result(value: Int(ev.evRange.percentage.rounded()))
        }
        if let gas = bbVehicle.gasRange {
            return .result(value: Int(gas.percentage.rounded()))
        }
        return .result(value: 0)
    }
}

struct GetVehicleRangeIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Vehicle Range"
    static let description = IntentDescription("Returns the formatted remaining range (e.g. \"218 mi\").")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle")
    var vehicle: VehicleEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .statusAndRefresh, intent: self)
        let context = ModelContext(try sharedBackgroundModelContainer())
        let bbVehicle = try fetchBBVehicle(forVin: vehicle.vin, context: context)
        let unit = AppSettings.liveDistanceUnit()
        if bbVehicle.fuelType.hasElectricCapability,
           let ev = bbVehicle.evStatus, ev.evRange.range.length > 0 {
            return .result(value: ev.evRange.range.units.format(ev.evRange.range.length, to: unit))
        }
        if bbVehicle.fuelType != .electric,
           let gas = bbVehicle.gasRange, gas.range.length > 0 {
            return .result(value: gas.range.units.format(gas.range.length, to: unit))
        }
        return .result(value: vehicle.rangeText)
    }
}

struct GetChargeTimeRemainingIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Charge Time Remaining"
    static let description = IntentDescription("Returns the minutes until the charge target is reached. Zero if not charging.")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle")
    var vehicle: VehicleEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .statusAndRefresh, intent: self)
        let context = ModelContext(try sharedBackgroundModelContainer())
        let bbVehicle = try fetchBBVehicle(forVin: vehicle.vin, context: context)
        guard let ev = bbVehicle.evStatus, ev.charging else { return .result(value: 0) }
        let minutes = Int(ev.chargeTime.components.seconds / 60)
        return .result(value: max(0, minutes))
    }
}

// MARK: - Helper Functions

/// Finds the `BBVehicle` (and its account) for a VIN. When several rows
/// share the VIN — duplicates can survive an iCloud merge until the
/// next launch's `cleanupDuplicateVehicles()` — prefer the visible one,
/// then the lowest sort order, so intents act on the car the user sees.
@MainActor
private func resolveVehicle(vin: String, in context: ModelContext) throws -> (BBVehicle, BBAccount) {
    let vehicles = try context.fetch(FetchDescriptor<BBVehicle>())
    let matches = vehicles.filter { $0.vin == vin && $0.account != nil }
    guard let vehicle = matches.min(by: {
        ($0.isHidden ? 1 : 0, $0.sortOrder) < ($1.isHidden ? 1 : 0, $1.sortOrder)
    }), let account = vehicle.account else {
        throw IntentError.vehicleNotFound
    }
    return (vehicle, account)
}

@MainActor
private func performVehicleActionWithVin(
    _ vin: String,
    action: @escaping @MainActor (BBVehicle, BBAccount, ModelContext) async throws -> Void,
) async throws {
    let modelContainer = try sharedBackgroundModelContainer()
    let context = ModelContext(modelContainer)

    let (vehicle, account) = try resolveVehicle(vin: vin, in: context)
    try await action(vehicle, account, context)
}

/// Runs `action` against the vehicle that owns climate preset `presetId`.
/// The preset is looked up directly rather than via the VIN so the
/// command targets the exact record the user picked the preset from —
/// with duplicate vehicle rows, a VIN lookup could land on the other
/// copy, fail to find the preset there, and silently fall back to that
/// copy's selected preset. Falls back to the VIN for the synthetic
/// "Default" entity, whose id is a vehicle id rather than a preset id;
/// `action` then receives a nil preset.
@MainActor
private func performVehicleActionWithPreset(
    _ presetId: UUID,
    fallbackVin vin: String,
    action: @escaping @MainActor (BBVehicle, ClimatePreset?, BBAccount, ModelContext) async throws -> Void,
) async throws {
    let modelContainer = try sharedBackgroundModelContainer()
    let context = ModelContext(modelContainer)

    let descriptor = FetchDescriptor<ClimatePreset>(predicate: #Predicate { $0.id == presetId })
    if let preset = try context.fetch(descriptor).first,
       let vehicle = preset.vehicle,
       let account = vehicle.account {
        try await action(vehicle, preset, account, context)
        return
    }

    let (vehicle, account) = try resolveVehicle(vin: vin, in: context)
    try await action(vehicle, nil, account, context)
}

/// Runs a vehicle command while driving a progress Live Activity (Lock Screen
/// and Dynamic Island) until the server/vehicle confirms the change (or errors).
/// Returns `true` when a Live Activity is actively tracking or confirmed the command.
@MainActor
private func performCommandWithLiveActivity(
    vin: String,
    kind: LiveActivityCommandKind,
    action: @escaping @MainActor (BBVehicle, BBAccount, ModelContext) async throws -> Void
) async throws -> Bool {
    let modelContainer = try sharedBackgroundModelContainer()
    let context = ModelContext(modelContainer)
    let (vehicle, account) = try resolveVehicle(vin: vin, in: context)

    let session = await LiveActivityManager.shared.beginCommandProgress(for: vehicle, kind: kind)
    do {
        try await action(vehicle, account, context)
    } catch {
        await LiveActivityManager.shared.finishCommandProgress(session, result: .failure(error))
        throw error
    }

    // Self-hosted server path: hand off live confirmation polling to BetterBlueServer
    // so the Live Activity stays up until the vehicle actually confirms the state change.
    if await LiveActivityManager.shared.handOffCommandConfirmationToServer(session) {
        return true
    }

    // Direct mode (or fallback if no pushToken): poll directly inside the intent
    // before resolving the Live Activity so it stays up until confirmed or timed out.
    if let session {
        await confirmCommandDirectlyInIntent(
            session: session,
            vehicle: vehicle,
            kind: kind,
            modelContext: context
        )
        return true
    }
    return false
}

@MainActor
private func performPresetCommandWithLiveActivity(
    presetId: UUID,
    fallbackVin vin: String,
    presetName: String,
    presetIcon: String,
    action: @escaping @MainActor (BBVehicle, ClimatePreset?, BBAccount, ModelContext) async throws -> Void
) async throws -> Bool {
    let modelContainer = try sharedBackgroundModelContainer()
    let context = ModelContext(modelContainer)

    let descriptor = FetchDescriptor<ClimatePreset>(predicate: #Predicate { $0.id == presetId })
    let vehicle: BBVehicle
    let account: BBAccount
    let matchedPreset: ClimatePreset?
    if let preset = try context.fetch(descriptor).first,
       let presetVehicle = preset.vehicle,
       let presetAccount = presetVehicle.account {
        vehicle = presetVehicle
        account = presetAccount
        matchedPreset = preset
    } else {
        (vehicle, account) = try resolveVehicle(vin: vin, in: context)
        matchedPreset = nil
    }

    // Without a matched preset, `BBAccount.startClimate` falls back in this same order.
    let startedPreset = matchedPreset
        ?? vehicle.safeClimatePresets.first(where: { $0.isSelected })
        ?? vehicle.safeClimatePresets.first
    let requestedTemperature = startedPreset?.climateOptions.temperature
        ?? ClimateOptions(preferredUnits: AppSettings.liveTemperatureUnit()).temperature
    let session = await LiveActivityManager.shared.beginCommandProgress(
        for: vehicle,
        kind: .startClimate,
        climatePresetName: presetName,
        climatePresetIcon: presetIcon,
        climateDurationMinutes: startedPreset?.climateOptions.duration,
        climateTemperature: requestedTemperature
    )
    do {
        try await action(vehicle, matchedPreset, account, context)
    } catch {
        await LiveActivityManager.shared.finishCommandProgress(session, result: .failure(error))
        throw error
    }

    if await LiveActivityManager.shared.handOffCommandConfirmationToServer(session) {
        return true
    }

    if let session {
        await confirmCommandDirectlyInIntent(
            session: session,
            vehicle: vehicle,
            kind: .startClimate,
            modelContext: context
        )
        return true
    }
    return false
}

@MainActor
private func confirmCommandDirectlyInIntent(
    session: LiveActivityManager.CommandProgressSession,
    vehicle: BBVehicle,
    kind: LiveActivityCommandKind,
    modelContext: ModelContext
) async {
    await LiveActivityManager.shared.updateCommandProgressDetail(session, detail: "Confirming with vehicle…")
    do {
        try await vehicle.waitForStatusChange(
            modelContext: modelContext,
            condition: { status in
                switch kind {
                case .lock: return status.lockStatus == .locked
                case .unlock: return status.lockStatus == .unlocked
                case .startCharge: return status.evStatus?.charging == true
                case .stopCharge: return status.evStatus?.charging == false
                case .startClimate: return status.climateStatus.airControlOn
                case .stopClimate: return !status.climateStatus.airControlOn
                }
            },
            maxAttempts: 4,
            initialDelaySeconds: 5,
            retryDelaySeconds: 6
        )
        try? modelContext.save()
        WidgetCenter.shared.reloadAllTimelines()
        await LiveActivityManager.shared.finishCommandProgress(
            session,
            result: .success(()),
            updatedVehicleStatus: LiveActivityManager.shared.createStatusFromVehicle(vehicle)
        )
    } catch {
        await LiveActivityManager.shared.finishCommandProgress(session, result: .failure(error))
    }
}

public func refreshWidgets() {
    WidgetCenter.shared.reloadAllTimelines()
}

private func sendNotification(title: String, body: String) async {
    #if canImport(UserNotifications) && !os(watchOS)
        // Live App Group read so warm widget/intent extension processes pick up toggles
        guard AppSettings.liveNotificationsEnabled() else {
            BBLogger.info(.push, "Notifications: Notifications disabled in settings")
            return
        }

        do {
            let center = UNUserNotificationCenter.current()

            // Check permission first
            let notificationSettings = await center.notificationSettings()
            guard notificationSettings.authorizationStatus == .authorized else {
                BBLogger.error(.push, "Notifications: Not authorized")
                return
            }

            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil,
            )

            try await center.add(request)
            BBLogger.info(.push, "Notifications: Sent: \(title)")
        } catch {
            BBLogger.error(.push, "Notifications: Failed to send: \(error)")
        }
    #else
        BBLogger.info(.push, "Notifications: Notifications not available on this platform")
    #endif
}

// MARK: - Control Center Configuration Intents

struct LockVehicleControlIntent: ControlConfigurationIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Lock Vehicle"
    static let description = IntentDescription("Lock your vehicle")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(
        title: "Vehicle",
        description: "Select the vehicle to lock"
    )
    var vehicle: VehicleEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let vehicle else {
            throw IntentError.noVehicleSelected
        }
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .lock, intent: self)
        let targetVin = vehicle.vin
        let vehicleName = vehicle.displayName

        // Optimistically surface the request on the widget right away,
        // before the (possibly slow) command round-trips. Claiming the slot
        // also collapses a duplicate delivery of this intent (#94).
        guard WidgetCommandStatus.beginCommand("Lock", vin: targetVin) else {
            BBLogger.info(.intent, "LockVehicleIntent: duplicate lock for \(targetVin.prefix(8)), ignoring")
            return .result(dialog: "Lock request already sent to \(vehicleName)")
        }
        WidgetCenter.shared.reloadAllTimelines()

        let hasLiveActivity: Bool
        do {
            hasLiveActivity = try await performCommandWithLiveActivity(vin: targetVin, kind: .lock) { bbVehicle, account, context in
                try await account.lockVehicle(bbVehicle, modelContext: context)
            }
        } catch {
            WidgetCommandStatus.clear(vin: targetVin)
            WidgetCenter.shared.reloadAllTimelines()
            throw error
        }

        if !hasLiveActivity {
            await sendNotification(title: "Lock Request Sent", body: "Command sent to \(vehicleName)")
        }

        WidgetCenter.shared.reloadAllTimelines()
        return .result(dialog: "Lock request sent to \(vehicleName)")
    }
}

struct UnlockVehicleControlIntent: ControlConfigurationIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Unlock Vehicle"
    static let description = IntentDescription("Unlock your vehicle")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(
        title: "Vehicle",
        description: "Select the vehicle to unlock"
    )
    var vehicle: VehicleEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let vehicle else {
            throw IntentError.noVehicleSelected
        }
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .unlock, intent: self)
        let targetVin = vehicle.vin
        let vehicleName = vehicle.displayName

        guard WidgetCommandStatus.beginCommand("Unlock", vin: targetVin) else {
            BBLogger.info(.intent, "UnlockVehicleIntent: duplicate unlock for \(targetVin.prefix(8)), ignoring")
            return .result(dialog: "Unlock request already sent to \(vehicleName)")
        }
        WidgetCenter.shared.reloadAllTimelines()

        let hasLiveActivity: Bool
        do {
            hasLiveActivity = try await performCommandWithLiveActivity(vin: targetVin, kind: .unlock) { bbVehicle, account, context in
                try await account.unlockVehicle(bbVehicle, modelContext: context)
            }
        } catch {
            WidgetCommandStatus.clear(vin: targetVin)
            WidgetCenter.shared.reloadAllTimelines()
            throw error
        }

        if !hasLiveActivity {
            await sendNotification(title: "Unlock Request Sent", body: "Command sent to \(vehicleName)")
        }

        WidgetCenter.shared.reloadAllTimelines()
        return .result(dialog: "Unlock request sent to \(vehicleName)")
    }
}

struct StartClimateControlIntent: ControlConfigurationIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Start Climate Control"
    static let description = IntentDescription("Start climate control for your vehicle")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Preset", description: "The climate control preset to use")
    var preset: ClimatePresetEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let preset else {
            throw IntentError.noPresetSelected
        }
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .startClimate, intent: self)

        let presetId = preset.id
        let presetName = preset.presetName
        let presetIcon = preset.presetIcon
        let targetVin = preset.vehicleVin

        guard WidgetCommandStatus.beginCommand("Start Climate", vin: targetVin) else {
            BBLogger.info(.intent, "StartClimateIntent: duplicate start for \(targetVin.prefix(8)), ignoring")
            return .result(dialog: "Climate start request already sent to \(preset.vehicleName)")
        }
        WidgetCenter.shared.reloadAllTimelines()

        let hasLiveActivity: Bool
        do {
            hasLiveActivity = try await performPresetCommandWithLiveActivity(
                presetId: presetId,
                fallbackVin: targetVin,
                presetName: presetName,
                presetIcon: presetIcon
            ) { bbVehicle, climatePreset, account, context in
                try await account.startClimate(
                    bbVehicle,
                    options: climatePreset?.climateOptions,
                    modelContext: context,
                    presetName: presetName,
                    presetIcon: presetIcon
                )
            }
        } catch {
            WidgetCommandStatus.clear(vin: targetVin)
            WidgetCenter.shared.reloadAllTimelines()
            throw error
        }

        if !hasLiveActivity {
            await sendNotification(title: "Climate Start Request Sent", body: "Command sent to \(preset.vehicleName)")
        }

        WidgetCenter.shared.reloadAllTimelines()
        return .result(dialog: "Climate start request sent to \(preset.vehicleName)")
    }
}

struct StopClimateControlIntent: ControlConfigurationIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Climate Control"
    static let description = IntentDescription("Stop climate control for your vehicle")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(
        title: "Vehicle",
        description: "Select the vehicle to stop climate control"
    )
    var vehicle: VehicleEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let vehicle else {
            throw IntentError.noVehicleSelected
        }
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .stopClimate, intent: self)
        let targetVin = vehicle.vin
        let vehicleName = vehicle.displayName

        guard WidgetCommandStatus.beginCommand("Stop Climate", vin: targetVin) else {
            BBLogger.info(.intent, "StopClimateIntent: duplicate stop for \(targetVin.prefix(8)), ignoring")
            return .result(dialog: "Climate stop request already sent to \(vehicleName)")
        }
        WidgetCenter.shared.reloadAllTimelines()

        let hasLiveActivity: Bool
        do {
            hasLiveActivity = try await performCommandWithLiveActivity(vin: targetVin, kind: .stopClimate) { bbVehicle, account, context in
                try await account.stopClimate(bbVehicle, modelContext: context)
            }
        } catch {
            WidgetCommandStatus.clear(vin: targetVin)
            WidgetCenter.shared.reloadAllTimelines()
            throw error
        }

        if !hasLiveActivity {
            await sendNotification(title: "Climate Stop Request Sent", body: "Command sent to \(vehicleName)")
        }

        WidgetCenter.shared.reloadAllTimelines()
        return .result(dialog: "Climate stop request sent to \(vehicleName)")
    }
}

struct StartChargeControlIntent: ControlConfigurationIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Start Charging"
    static let description = IntentDescription("Start charging for your vehicle")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(
        title: "Vehicle",
        description: "Select the vehicle to start charging"
    )
    var vehicle: VehicleEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let vehicle else {
            throw IntentError.noVehicleSelected
        }
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .startCharge, intent: self)
        let targetVin = vehicle.vin
        let vehicleName = vehicle.displayName

        guard WidgetCommandStatus.beginCommand("Start Charge", vin: targetVin) else {
            BBLogger.info(.intent, "StartChargeIntent: duplicate start for \(targetVin.prefix(8)), ignoring")
            return .result(dialog: "Charge start request already sent to \(vehicleName)")
        }
        WidgetCenter.shared.reloadAllTimelines()

        let hasLiveActivity: Bool
        do {
            hasLiveActivity = try await performCommandWithLiveActivity(vin: targetVin, kind: .startCharge) { bbVehicle, account, context in
                try await account.startCharge(bbVehicle, modelContext: context)
            }
        } catch {
            WidgetCommandStatus.clear(vin: targetVin)
            WidgetCenter.shared.reloadAllTimelines()
            throw error
        }

        if !hasLiveActivity {
            await sendNotification(title: "Charge Start Request Sent", body: "Command sent to \(vehicleName)")
        }

        WidgetCenter.shared.reloadAllTimelines()
        return .result(dialog: "Charge start request sent to \(vehicleName)")
    }
}

struct StopChargeControlIntent: ControlConfigurationIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Charging"
    static let description = IntentDescription("Stop charging for your vehicle")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(
        title: "Vehicle",
        description: "Select the vehicle to stop charging"
    )
    var vehicle: VehicleEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let vehicle else {
            throw IntentError.noVehicleSelected
        }
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .stopCharge, intent: self)
        let targetVin = vehicle.vin
        let vehicleName = vehicle.displayName

        guard WidgetCommandStatus.beginCommand("Stop Charge", vin: targetVin) else {
            BBLogger.info(.intent, "StopChargeIntent: duplicate stop for \(targetVin.prefix(8)), ignoring")
            return .result(dialog: "Charge stop request already sent to \(vehicleName)")
        }
        WidgetCenter.shared.reloadAllTimelines()

        let hasLiveActivity: Bool
        do {
            hasLiveActivity = try await performCommandWithLiveActivity(vin: targetVin, kind: .stopCharge) { bbVehicle, account, context in
                try await account.stopCharge(bbVehicle, modelContext: context)
            }
        } catch {
            WidgetCommandStatus.clear(vin: targetVin)
            WidgetCenter.shared.reloadAllTimelines()
            throw error
        }

        if !hasLiveActivity {
            await sendNotification(title: "Charge Stop Request Sent", body: "Command sent to \(vehicleName)")
        }

        WidgetCenter.shared.reloadAllTimelines()
        return .result(dialog: "Charge stop request sent to \(vehicleName)")
    }
}

struct SetChargeLimitsIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Charge Limits"
    static let description = IntentDescription("Set the AC and DC charge limits for your vehicle")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(
        title: "Vehicle",
        description: "Select the vehicle to set charge limits"
    )
    var vehicle: VehicleEntity

    @Parameter(
        title: "AC Charge Limit",
        description: "The charge limit for AC charging (Level 1/2)",
        controlStyle: .stepper,
        inclusiveRange: (50, 100)
    )
    var acLimit: Int

    @Parameter(
        title: "DC Charge Limit",
        description: "The charge limit for DC fast charging",
        controlStyle: .stepper,
        inclusiveRange: (50, 100)
    )
    var dcLimit: Int

    init() {}

    init(vehicle: VehicleEntity, acLimit: Int, dcLimit: Int) {
        self.vehicle = vehicle
        self.acLimit = acLimit
        self.dcLimit = dcLimit
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .chargeSettings, intent: self)
        let targetVin = vehicle.vin
        let vehicleName = vehicle.displayName

        try await performVehicleActionWithVin(targetVin) { bbVehicle, account, context in
            try await account.setTargetSOC(
                bbVehicle,
                acLevel: acLimit,
                dcLevel: dcLimit,
                modelContext: context
            )
        }

        await sendNotification(
            title: "Charge Limits Set",
            body: "AC: \(acLimit)%, DC: \(dcLimit)% for \(vehicleName)"
        )

        WidgetCenter.shared.reloadAllTimelines()
        return .result(dialog: "Charge limits set to AC: \(acLimit)%, DC: \(dcLimit)% for \(vehicleName)")
    }
}

// MARK: - Charging Schedule

struct SetChargingScheduleIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Off-Peak Charging Hours"
    static let description = IntentDescription(
        "Set when your vehicle's off-peak charging starts and stops. The rest of its charging schedule stays as it is."
    )
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle", description: "The vehicle whose off-peak hours to change")
    var vehicle: VehicleEntity

    @Parameter(title: "Start Time", description: "When off-peak charging starts", kind: .time)
    var startTime: Date

    @Parameter(title: "Stop Time", description: "When off-peak charging stops", kind: .time)
    var stopTime: Date

    static var parameterSummary: some ParameterSummary {
        Summary("Set off-peak charging for \(\.$vehicle) from \(\.$startTime) to \(\.$stopTime)")
    }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .chargeSettings, intent: self)
        let vehicleName = vehicle.displayName
        let window = ChargingSchedule.OffPeakWindow(
            start: Self.timeOfDay(from: startTime),
            end: Self.timeOfDay(from: stopTime)
        )

        try await performVehicleActionWithVin(vehicle.vin) { bbVehicle, account, context in
            // Initialize before asking about the capability: it reads
            // through to the API client, which is nil (and would answer
            // "unsupported") until login has happened.
            try await account.initialize(modelContext: context)
            guard bbVehicle.fuelType.hasElectricCapability, account.supportsChargingSchedule else {
                throw IntentError.chargingScheduleUnsupported
            }
            try await account.setOffPeakHours(bbVehicle, window: window, modelContext: context)
            // The write returns once the vehicle has the change, so pick up
            // the new hours with a cached read, which doesn't wake the car.
            try? await account.fetchAndUpdateVehicleStatus(for: bbVehicle, modelContext: context, cached: true)
        }

        WidgetCenter.shared.reloadAllTimelines()
        return .result(
            dialog: "Off-peak charging for \(vehicleName) set to \(window.start.localizedString) to \(window.end.localizedString)"
        )
    }

    private static func timeOfDay(from date: Date) -> TimeOfDay {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return TimeOfDay(hour: components.hour ?? 0, minute: components.minute ?? 0)
    }
}

// MARK: - Surround View

struct RequestSurroundViewCaptureIntent: AppIntent {
    static let title: LocalizedStringResource = "Request Surround View Capture"
    // A single literal, not a concatenation: IntentDescription takes a
    // LocalizedStringResource, which only a literal can satisfy.
    static let description = IntentDescription(
        "Ask your vehicle to take a fresh set of surround view photos, ready in a minute or two."
    )
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle", description: "The vehicle to photograph")
    var vehicle: VehicleEntity

    init() {}

    init(vehicle: VehicleEntity) {
        self.vehicle = vehicle
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .surroundView, intent: self)
        let vehicleName = vehicle.displayName

        try await performVehicleActionWithVin(vehicle.vin) { bbVehicle, account, context in
            // Initialize before asking about the capability: it reads
            // through to the API client, which is nil (and would answer
            // "unsupported") until login has happened.
            try await account.initialize(modelContext: context)

            guard bbVehicle.showsSurroundView else {
                throw IntentError.surroundViewUnsupported
            }
            // Showing the gallery and asking for a new capture are
            // separate capabilities — Kia can do the first but not the
            // second — so requesting needs its own gate.
            guard account.supportsSurroundViewCapture else {
                throw IntentError.surroundViewCaptureUnsupported
            }

            try await account.requestSurroundViewCapture(for: bbVehicle, modelContext: context)
        }

        await sendNotification(
            title: "Surround View Requested",
            body: "Surround view images have been requested for \(vehicleName). Please wait 1-2 minutes."
        )

        // Deliberately returns as soon as the vehicle accepts the
        // request rather than polling for the images: a Shortcut that
        // sat blocked for two minutes would look hung, and Siri would
        // time out well before the photos landed.
        return .result(
            dialog: "Surround view images have been requested for \(vehicleName). Please wait 1-2 minutes."
        )
    }
}

/// Control Center variant of `RequestSurroundViewCaptureIntent`.
///
/// Separate because a control's vehicle is configured once when the
/// control is added, so the parameter has to be optional — the same
/// split every other command here uses (`StartChargeControlIntent` vs
/// `StartChargeIntent`).
struct RequestSurroundViewControlIntent: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Request Surround View"
    static let description = IntentDescription("Ask your vehicle to take a fresh set of surround view photos")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle", description: "Select the vehicle to photograph")
    var vehicle: VehicleEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let vehicle else {
            throw IntentError.noVehicleSelected
        }
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .surroundView, intent: self)
        let targetVin = vehicle.vin
        let vehicleName = vehicle.displayName

        // A capture is slow and rate-limited at the vehicle, so a
        // double-press must not queue a second one.
        guard WidgetCommandStatus.beginCommand("Surround View", vin: targetVin) else {
            BBLogger.info(.intent, "SurroundViewIntent: duplicate request for \(targetVin.prefix(8)), ignoring")
            return .result(dialog: "Surround view already requested for \(vehicleName)")
        }

        do {
            try await performVehicleActionWithVin(targetVin) { bbVehicle, account, context in
                try await account.initialize(modelContext: context)

                guard bbVehicle.showsSurroundView else {
                    throw IntentError.surroundViewUnsupported
                }
                guard account.supportsSurroundViewCapture else {
                    throw IntentError.surroundViewCaptureUnsupported
                }

                try await account.requestSurroundViewCapture(for: bbVehicle, modelContext: context)
            }
        } catch {
            WidgetCommandStatus.clear(vin: targetVin)
            throw error
        }

        await sendNotification(
            title: "Surround View Requested",
            body: "Surround view images have been requested for \(vehicleName). Please wait 1-2 minutes."
        )

        return .result(
            dialog: "Surround view images have been requested for \(vehicleName). Please wait 1-2 minutes."
        )
    }
}

/// Which camera a Shortcut wants back.
///
/// A mirror of `SurroundViewCameraPosition` because `AppEnum` conformance
/// has to carry `LocalizedStringResource` display names, which don't
/// belong in BetterBlueKit.
enum SurroundViewCameraAppEnum: String, AppEnum {
    case topDown, front, rear, left, right, composite

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Camera")

    static let caseDisplayRepresentations: [SurroundViewCameraAppEnum: DisplayRepresentation] = [
        .topDown: "Top-Down",
        .front: "Front",
        .rear: "Rear",
        .left: "Left",
        .right: "Right",
        .composite: "All Cameras"
    ]

    var position: SurroundViewCameraPosition {
        switch self {
        case .topDown: .topDown
        case .front: .front
        case .rear: .rear
        case .left: .left
        case .right: .right
        case .composite: .composite
        }
    }
}

/// Returns the newest surround-view image the server is holding, as a
/// file a Shortcut can save, share, or send on.
///
/// Reads only — it never asks the vehicle to shoot, so it's cheap and
/// safe to run on a schedule. Pair it with `RequestSurroundViewControlIntent`
/// in a Shortcut to take a fresh set first.
struct GetSurroundViewImageIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Surround View Image"
    static let description = IntentDescription(
        "Get the most recent surround view image your vehicle uploaded, without taking a new one."
    )
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle", description: "The vehicle to read images from")
    var vehicle: VehicleEntity

    @Parameter(title: "Camera", description: "Which camera to return", default: .topDown)
    var camera: SurroundViewCameraAppEnum

    init() {}

    init(vehicle: VehicleEntity, camera: SurroundViewCameraAppEnum = .topDown) {
        self.vehicle = vehicle
        self.camera = camera
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> & ProvidesDialog {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .surroundView, intent: self)
        let vehicleName = vehicle.displayName
        var captures: [SurroundViewCapture] = []

        try await performVehicleActionWithVin(vehicle.vin) { bbVehicle, account, context in
            try await account.initialize(modelContext: context)

            guard bbVehicle.showsSurroundView else {
                throw IntentError.surroundViewUnsupported
            }

            captures = try await account.fetchSurroundViewCaptures(for: bbVehicle, modelContext: context)
        }

        guard let capture = captures.first else {
            throw IntentError.noSurroundViewCaptures
        }

        // `.composite` means "whatever the payload gave us whole", which
        // is exactly the uncropped frame.
        let position: SurroundViewCameraPosition? = camera == .composite ? nil : camera.position
        guard let data = camera == .composite
            ? capture.frames.first
            : SurroundViewRendering.jpegData(in: capture, position: position) else {
            throw IntentError.noSurroundViewCaptures
        }

        let stamp = capture.capturedAt.map {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd-HHmmss"
            return formatter.string(from: $0)
        } ?? "latest"

        let file = IntentFile(
            data: data,
            filename: "\(vehicleName)-surround-\(camera.rawValue)-\(stamp).jpg",
            type: .jpeg
        )

        return .result(value: file, dialog: "Here's the latest surround view image for \(vehicleName)")
    }
}

// MARK: - Directions

/// Maps app choices for `GetDirectionsToVehicleIntent`. Mirrors the
/// in-app `MapApp` menu, but every case resolves to a universal link
/// (`OpenURLIntent` can't open custom schemes like `maps://`) — an
/// uninstalled app falls back to its website rather than failing.
enum DirectionsMapAppEnum: String, AppEnum {
    case appleMaps, googleMaps, waze

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Maps App")

    static let caseDisplayRepresentations: [DirectionsMapAppEnum: DisplayRepresentation] = [
        .appleMaps: "Apple Maps",
        .googleMaps: "Google Maps",
        .waze: "Waze"
    ]

    func directionsURL(latitude: Double, longitude: Double) -> URL? {
        let destination = "\(latitude),\(longitude)"
        switch self {
        case .appleMaps:
            return URL(string: "https://maps.apple.com/?daddr=\(destination)")
        case .googleMaps:
            return URL(string: "https://www.google.com/maps/dir/?api=1&destination=\(destination)")
        case .waze:
            return URL(string: "https://waze.com/ul?ll=\(destination)&navigate=yes")
        }
    }
}

/// Opens directions to the vehicle's last reported location.
///
/// Reads the stored location only — it never wakes the vehicle. Put
/// `RefreshVehicleStatusIntent` ahead of it in a Shortcut when the
/// position needs to be current.
struct GetDirectionsToVehicleIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Directions to Vehicle"
    static let description = IntentDescription(
        "Open directions to your vehicle's last known location in the maps app of your choice."
    )
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Vehicle", description: "The vehicle to navigate to")
    var vehicle: VehicleEntity

    @Parameter(title: "Maps App", description: "Which app to open directions in", default: .appleMaps)
    var mapApp: DirectionsMapAppEnum

    static var parameterSummary: some ParameterSummary {
        Summary("Get directions to \(\.$vehicle) in \(\.$mapApp)")
    }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & OpensIntent {
        try await IntentAuthenticationGate.authenticateIfNeeded(for: .statusAndRefresh, intent: self)
        let context = ModelContext(try sharedBackgroundModelContainer())
        let bbVehicle = try fetchBBVehicle(forVin: vehicle.vin, context: context)

        guard let location = bbVehicle.location, location.hasCoordinates,
              let url = mapApp.directionsURL(latitude: location.latitude, longitude: location.longitude)
        else {
            throw IntentError.locationUnavailable
        }

        return .result(opensIntent: OpenURLIntent(url))
    }
}

// MARK: - Intent Errors

enum IntentError: Swift.Error, LocalizedError {
    case vehicleNotFound
    case accountNotFound
    case refreshFailed(String)
    case noVehicleSelected
    case noPresetSelected
    case surroundViewUnsupported
    case surroundViewCaptureUnsupported
    case noSurroundViewCaptures
    case locationUnavailable
    case chargingScheduleUnsupported
    case authenticationRequired(String)

    var errorDescription: String? {
        switch self {
        case .vehicleNotFound:
            "Vehicle not found"
        case .accountNotFound:
            "Account not found for vehicle"
        case let .refreshFailed(message):
            "Failed to refresh vehicle status: \(message)"
        case .noVehicleSelected:
            "Please edit this control and select a vehicle before using it"
        case .noPresetSelected:
            "Please select a climate preset"
        case .surroundViewUnsupported:
            "Surround view isn't supported by this vehicle"
        case .surroundViewCaptureUnsupported:
            "This service can show surround view photos your vehicle has already taken, but can't ask "
                + "for a new one. Start a capture from the brand's own app."
        case .noSurroundViewCaptures:
            "No surround view images are available yet — request a capture first"
        case .locationUnavailable:
            "This vehicle hasn't reported a location yet — refresh its status and try again"
        case .chargingScheduleUnsupported:
            "Charging schedules aren't supported for this vehicle"
        case let .authenticationRequired(action):
            "Authentication is required to \(action.lowercased())"
        }
    }
}
