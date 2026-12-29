//
//  LiveActivitySimulatorView.swift
//  BetterBlue
//
//  Debug-only sandbox for testing Live Activity layouts and transitions
//  on the Dynamic Island and Lock Screen without sending real commands
//  to a vehicle.
//

#if DEBUG && canImport(ActivityKit)
import ActivityKit
import BetterBlueKit
import SwiftUI

struct LiveActivitySimulatorView: View {
    @State private var delayBeforeStart = false
    @State private var stepDuration: Double = 2.5
    @State private var statusMessage: String?
    @State private var runningTask: Task<Void, Never>?

    private static let simVIN = "SIMULATEIONIQ5001"
    private static let simVehicleId = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    var body: some View {
        List {
            Section {
                NavigationLink {
                    LiveActivityGalleryPreviewView()
                } label: {
                    Label("Climate & Command Card Gallery", systemImage: "rectangle.stack.fill")
                }
                NavigationLink {
                    LiveActivityChargingGalleryPreviewView()
                } label: {
                    Label("Charging Card Gallery", systemImage: "bolt.batteryblock.fill")
                }
            }

            Section {
                Toggle("Delay 3s before starting", isOn: $delayBeforeStart)
                HStack {
                    Text("Step pacing")
                    Spacer()
                    Text("\(stepDuration, specifier: "%.1f")s")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $stepDuration, in: 1.0...6.0, step: 0.5)
            } header: {
                Text("Playback")
            } footer: {
                Text("Turn on the 3s delay to swipe home or lock your screen before a simulated sequence begins. No real vehicle commands are sent.")
            }

            if let statusMessage {
                Section {
                    HStack(spacing: 10) {
                        if runningTask != nil {
                            ProgressView()
                        }
                        Text(statusMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Animated Flows") {
                Button {
                    runFlow("Climate: Starting → Running (10m)") {
                        await simulateClimateFlow(pluggedIn: false, fail: false)
                    }
                } label: {
                    Label("Start Climate (Full Transition)", systemImage: "sun.max.fill")
                }

                Button {
                    runFlow("Climate while Charging") {
                        await simulateClimateFlow(pluggedIn: true, fail: false)
                    }
                } label: {
                    Label("Start Climate (While Charging)", systemImage: "bolt.badge.a.fill")
                }

                Button {
                    runFlow("Climate: Starting → Failed") {
                        await simulateClimateFlow(pluggedIn: false, fail: true)
                    }
                } label: {
                    Label("Start Climate (Error)", systemImage: "exclamationmark.triangle.fill")
                }

                Button {
                    runFlow("Lock: Locking → Confirming → Locked") {
                        await simulateLockUnlockFlow(lock: true, fail: false)
                    }
                } label: {
                    Label("Lock Vehicle", systemImage: "lock.fill")
                }

                Button {
                    runFlow("Unlock: Unlocking → Confirming → Unlocked") {
                        await simulateLockUnlockFlow(lock: false, fail: false)
                    }
                } label: {
                    Label("Unlock Vehicle", systemImage: "lock.open.fill")
                }

                Button {
                    runFlow("Lock overlaid on Charging") {
                        await simulateLockWhileCharging()
                    }
                } label: {
                    Label("Lock While Charging (Overlay)", systemImage: "lock.badge.clock.fill")
                }

                Button {
                    runFlow("Start Charge: Starting → Charging") {
                        await simulateStartChargeFlow()
                    }
                } label: {
                    Label("Start Charge (Full Transition)", systemImage: "bolt.fill")
                }
            }

            Section("Jump to Static State") {
                Button("Climate Running (10 min left)") {
                    runFlow("Climate Running (10m)") {
                        await showStaticState(Self.climateRunningState(remainingSeconds: 600))
                    }
                }
                Button("Climate Running (2 min left)") {
                    runFlow("Climate Running (2m)") {
                        await showStaticState(Self.climateRunningState(remainingSeconds: 120))
                    }
                }
                Button("Climate Starting (In Progress)") {
                    runFlow("Climate Starting") {
                        await showStaticState(Self.climateStartingState(detail: "Confirming with vehicle…"))
                    }
                }
                Button("Locking (In Progress)") {
                    runFlow("Locking") {
                        await showStaticState(Self.commandState(kind: .lock, phase: .inProgress, detail: "Confirming with vehicle…"))
                    }
                }
                Button("Locked (Confirmed)") {
                    runFlow("Locked") {
                        await showStaticState(Self.commandState(kind: .lock, phase: .succeeded))
                    }
                }
                Button("Charging (72% · 11.2 kW)") {
                    runFlow("Charging") {
                        await showStaticState(Self.chargingState())
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    runningTask?.cancel()
                    runningTask = nil
                    Task {
                        await endAllSimulatedActivities()
                        statusMessage = "Ended simulated Live Activities"
                    }
                } label: {
                    Label("End Simulated Live Activities", systemImage: "xmark.circle")
                }
            }
        }
        .navigationTitle("Live Activity Simulator")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func runFlow(_ label: String, _ work: @escaping @MainActor () async -> Void) {
        runningTask?.cancel()
        statusMessage = delayBeforeStart ? "Starting \"\(label)\" in 3s…" : label
        runningTask = Task { @MainActor in
            if delayBeforeStart {
                try? await Task.sleep(for: .seconds(3))
            }
            guard !Task.isCancelled else { return }
            statusMessage = label
            await work()
            if !Task.isCancelled {
                runningTask = nil
            }
        }
    }

    // MARK: - Simulated Flows

    private func simulateClimateFlow(pluggedIn: Bool, fail: Bool) async {
        let activity = await startOrReuseActivity(
            state: Self.climateStartingState(detail: "Sending to IONIQ 5…", pluggedIn: pluggedIn)
        )
        guard let activity else { return }

        try? await Task.sleep(for: .seconds(stepDuration))
        guard !Task.isCancelled else { return }

        statusMessage = "Confirming with vehicle…"
        await update(activity, state: Self.climateStartingState(detail: "Confirming with vehicle…", pluggedIn: pluggedIn))

        try? await Task.sleep(for: .seconds(stepDuration))
        guard !Task.isCancelled else { return }

        if fail {
            statusMessage = "Climate failed"
            let failed = Self.climateFailedState(detail: "Vehicle did not respond", pluggedIn: pluggedIn)
            await update(activity, state: failed)
            try? await Task.sleep(for: .seconds(stepDuration))
            guard !Task.isCancelled else { return }
            await end(activity, finalState: failed, dismissAfter: 8)
            statusMessage = "Ended (failed)"
            return
        }

        statusMessage = "Climate running (counting down from 10:00)"
        await update(activity, state: Self.climateRunningState(remainingSeconds: 600, pluggedIn: pluggedIn))
    }

    private func simulateLockUnlockFlow(lock: Bool, fail: Bool) async {
        let kind: LiveActivityCommandKind = lock ? .lock : .unlock
        let activity = await startOrReuseActivity(
            state: Self.commandState(kind: kind, phase: .inProgress, detail: "Sending to IONIQ 5…")
        )
        guard let activity else { return }

        try? await Task.sleep(for: .seconds(stepDuration))
        guard !Task.isCancelled else { return }

        statusMessage = "Confirming with vehicle…"
        await update(activity, state: Self.commandState(kind: kind, phase: .inProgress, detail: "Confirming with vehicle…"))

        try? await Task.sleep(for: .seconds(stepDuration))
        guard !Task.isCancelled else { return }

        let finalState = Self.commandState(
            kind: kind,
            phase: fail ? .failed : .succeeded,
            detail: fail ? "Door ajar — could not lock" : nil
        )
        statusMessage = fail ? "Failed" : "Confirmed!"
        await update(activity, state: finalState)

        try? await Task.sleep(for: .seconds(stepDuration))
        guard !Task.isCancelled else { return }
        await end(activity, finalState: finalState, dismissAfter: 8)
        statusMessage = "Completed & scheduled Lock Screen dismissal"
    }

    private func simulateLockWhileCharging() async {
        let activity = await startOrReuseActivity(state: Self.chargingState())
        guard let activity else { return }

        try? await Task.sleep(for: .seconds(stepDuration))
        guard !Task.isCancelled else { return }

        var locking = Self.chargingState()
        locking.commandProgress = LiveActivityCommandProgress(
            kind: .lock,
            phase: .inProgress,
            detail: "Confirming with vehicle…"
        )
        statusMessage = "Locking overlaid on Charging…"
        await update(activity, state: locking)

        try? await Task.sleep(for: .seconds(stepDuration))
        guard !Task.isCancelled else { return }

        var locked = Self.chargingState()
        locked.status.lockStatus = .locked
        locked.commandProgress = LiveActivityCommandProgress(
            kind: .lock,
            phase: .succeeded,
            completedAt: Date()
        )
        statusMessage = "Locked ✓ — restoring Charging card…"
        await update(activity, state: locked)

        try? await Task.sleep(for: .seconds(stepDuration))
        guard !Task.isCancelled else { return }

        await update(activity, state: Self.chargingState())
        statusMessage = "Restored Charging card"
    }

    private func simulateStartChargeFlow() async {
        var starting = Self.chargingState(isCharging: false)
        starting.activityState = .starting
        starting.commandProgress = LiveActivityCommandProgress(
            kind: .startCharge,
            phase: .inProgress,
            detail: "Sending to IONIQ 5…"
        )
        let activity = await startOrReuseActivity(state: starting)
        guard let activity else { return }

        try? await Task.sleep(for: .seconds(stepDuration))
        guard !Task.isCancelled else { return }

        starting.commandProgress?.detail = "Confirming with vehicle…"
        statusMessage = "Confirming charge…"
        await update(activity, state: starting)

        try? await Task.sleep(for: .seconds(stepDuration))
        guard !Task.isCancelled else { return }

        statusMessage = "Charging active"
        await update(activity, state: Self.chargingState(isCharging: true))
    }

    private func showStaticState(_ state: VehicleActivityAttributes.ContentState) async {
        _ = await startOrReuseActivity(state: state)
    }

    // MARK: - ActivityKit Helpers

    private func startOrReuseActivity(
        state: VehicleActivityAttributes.ContentState
    ) async -> Activity<VehicleActivityAttributes>? {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            statusMessage = "Live Activities are disabled in iOS Settings"
            return nil
        }

        if let existing = Activity<VehicleActivityAttributes>.activities.first(where: {
            $0.attributes.vin == Self.simVIN && LiveActivityManager.isLive($0)
        }) {
            await update(existing, state: state)
            return existing
        }

        let attributes = VehicleActivityAttributes(
            vehicleName: "IONIQ 5",
            vin: Self.simVIN,
            vehicleId: Self.simVehicleId,
            startClimateColorName: "orange",
            chargingColorName: "green"
        )
        do {
            return try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(15 * 60)),
                pushType: nil
            )
        } catch {
            statusMessage = "Activity.request failed: \(error.localizedDescription)"
            return nil
        }
    }

    private func update(
        _ activity: Activity<VehicleActivityAttributes>,
        state: VehicleActivityAttributes.ContentState
    ) async {
        nonisolated(unsafe) let target = activity
        await target.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(15 * 60)))
    }

    private func end(
        _ activity: Activity<VehicleActivityAttributes>,
        finalState: VehicleActivityAttributes.ContentState,
        dismissAfter: TimeInterval
    ) async {
        nonisolated(unsafe) let target = activity
        await target.end(
            ActivityContent(state: finalState, staleDate: nil),
            dismissalPolicy: .after(Date().addingTimeInterval(dismissAfter))
        )
    }

    private func endAllSimulatedActivities() async {
        for activity in Activity<VehicleActivityAttributes>.activities where activity.attributes.vin == Self.simVIN {
            nonisolated(unsafe) let target = activity
            await target.end(nil, dismissalPolicy: .immediate)
        }
    }

    // MARK: - Sample States

    static func sampleStatus(
        charging: Bool = false,
        climateOn: Bool = false,
        locked: Bool = true
    ) -> VehicleStatus {
        VehicleStatus(
            vin: simVIN,
            gasRange: nil,
            evStatus: VehicleStatus.EVStatus(
                charging: charging,
                chargeSpeed: charging ? 11.2 : 0,
                evRange: VehicleStatus.FuelRange(
                    range: Distance(length: 238, units: .miles),
                    percentage: 78
                ),
                plugType: charging ? .acCharger : .unplugged,
                chargeTime: charging ? .seconds(2700) : .seconds(0),
                targetSocAC: 90,
                targetSocDC: 80
            ),
            location: VehicleStatus.Location(latitude: 0, longitude: 0),
            lockStatus: locked ? .locked : .unlocked,
            climateStatus: VehicleStatus.ClimateStatus(
                defrostOn: false,
                airControlOn: climateOn,
                steeringWheelHeatingOn: climateOn,
                temperature: Temperature(value: 72, units: .fahrenheit)
            ),
            odometer: Distance(length: 12400, units: .miles),
            syncDate: Date()
        )
    }

    static func climateStartingState(detail: String, pluggedIn: Bool = false) -> VehicleActivityAttributes.ContentState {
        VehicleActivityAttributes.ContentState(
            status: sampleStatus(charging: pluggedIn, climateOn: false),
            activityType: .climate,
            activityState: .starting,
            climatePresetName: "Warm Up",
            climatePresetIcon: "sun.max.fill",
            vehicleName: "IONIQ 5",
            chargingColorName: "green",
            startedAt: Date(),
            commandProgress: LiveActivityCommandProgress(
                kind: .startClimate,
                phase: .inProgress,
                detail: detail
            ),
            climateDurationMinutes: 10
        )
    }

    static func climateRunningState(remainingSeconds: TimeInterval, pluggedIn: Bool = false) -> VehicleActivityAttributes.ContentState {
        let totalMinutes = 10
        let elapsed = max(0, TimeInterval(totalMinutes * 60) - remainingSeconds)
        return VehicleActivityAttributes.ContentState(
            status: sampleStatus(charging: pluggedIn, climateOn: true),
            activityType: .climate,
            activityState: .running,
            climatePresetName: "Warm Up",
            climatePresetIcon: "sun.max.fill",
            vehicleName: "IONIQ 5",
            chargingColorName: "green",
            startedAt: Date().addingTimeInterval(-elapsed),
            commandProgress: nil,
            climateDurationMinutes: totalMinutes
        )
    }

    static func climateFailedState(detail: String, pluggedIn: Bool = false) -> VehicleActivityAttributes.ContentState {
        VehicleActivityAttributes.ContentState(
            status: sampleStatus(charging: pluggedIn, climateOn: false),
            activityType: .climate,
            activityState: .failed,
            climatePresetName: "Warm Up",
            climatePresetIcon: "sun.max.fill",
            vehicleName: "IONIQ 5",
            chargingColorName: "green",
            startedAt: Date(),
            commandProgress: LiveActivityCommandProgress(
                kind: .startClimate,
                phase: .failed,
                completedAt: Date(),
                detail: detail
            ),
            climateDurationMinutes: 10
        )
    }

    static func commandState(
        kind: LiveActivityCommandKind,
        phase: LiveActivityCommandPhase,
        detail: String? = nil
    ) -> VehicleActivityAttributes.ContentState {
        VehicleActivityAttributes.ContentState(
            status: sampleStatus(locked: kind == .lock),
            activityType: .command,
            activityState: phase == .inProgress ? .starting : (phase == .failed ? .failed : .running),
            vehicleName: "IONIQ 5",
            chargingColorName: "green",
            startedAt: Date(),
            commandProgress: LiveActivityCommandProgress(
                kind: kind,
                phase: phase,
                completedAt: phase == .inProgress ? nil : Date(),
                detail: detail
            )
        )
    }

    static func chargingWaitingState() -> VehicleActivityAttributes.ContentState {
        let scheduledStart = Calendar.current.date(bySettingHour: 23, minute: 0, second: 0, of: Date())
            ?? Date().addingTimeInterval(3600)
        let status = VehicleStatus(
            vin: simVIN,
            gasRange: nil,
            evStatus: VehicleStatus.EVStatus(
                charging: false,
                chargeSpeed: 0,
                evRange: VehicleStatus.FuelRange(
                    range: Distance(length: 117, units: .miles),
                    percentage: 38
                ),
                plugType: .acCharger,
                chargeTime: .seconds(0),
                targetSocAC: 90,
                targetSocDC: 80,
                waitingForScheduledCharge: true,
                estimatedChargeStart: scheduledStart
            ),
            location: VehicleStatus.Location(latitude: 0, longitude: 0),
            lockStatus: .locked,
            climateStatus: VehicleStatus.ClimateStatus(
                defrostOn: false,
                airControlOn: false,
                steeringWheelHeatingOn: false,
                temperature: Temperature(value: 72, units: .fahrenheit)
            ),
            odometer: Distance(length: 12400, units: .miles),
            syncDate: Date()
        )
        return VehicleActivityAttributes.ContentState(
            status: status,
            activityType: .charging,
            activityState: .running,
            vehicleName: "IONIQ 5",
            chargingColorName: "green",
            startedAt: Date()
        )
    }

    static func chargingFastDCState() -> VehicleActivityAttributes.ContentState {
        let status = VehicleStatus(
            vin: simVIN,
            gasRange: nil,
            evStatus: VehicleStatus.EVStatus(
                charging: true,
                chargeSpeed: 158.4,
                evRange: VehicleStatus.FuelRange(
                    range: Distance(length: 138, units: .miles),
                    percentage: 46
                ),
                plugType: .dcCharger,
                chargeTime: .seconds(1080),
                targetSocAC: 90,
                targetSocDC: 80
            ),
            location: VehicleStatus.Location(latitude: 0, longitude: 0),
            lockStatus: .locked,
            climateStatus: VehicleStatus.ClimateStatus(
                defrostOn: false,
                airControlOn: false,
                steeringWheelHeatingOn: false,
                temperature: Temperature(value: 72, units: .fahrenheit)
            ),
            odometer: Distance(length: 12400, units: .miles),
            syncDate: Date()
        )
        return VehicleActivityAttributes.ContentState(
            status: status,
            activityType: .charging,
            activityState: .running,
            vehicleName: "IONIQ 5",
            chargingColorName: "green",
            startedAt: Date()
        )
    }

    static func chargingWithClimateState() -> VehicleActivityAttributes.ContentState {
        var state = chargingState(isCharging: true)
        state.status.climateStatus.airControlOn = true
        state.climatePresetName = "Warm Up"
        state.climatePresetIcon = "sun.max.fill"
        return state
    }

    static func chargingState(isCharging: Bool = true) -> VehicleActivityAttributes.ContentState {
        VehicleActivityAttributes.ContentState(
            status: sampleStatus(charging: isCharging),
            activityType: .charging,
            activityState: .running,
            vehicleName: "IONIQ 5",
            chargingColorName: "green",
            startedAt: Date()
        )
    }

    /// Deep-link entry point (`betterblue://sim-live-activity/<scenario>`) for
    /// driving Live Activity states directly in the iOS Simulator via `xcrun simctl openurl`.
    @MainActor
    static func handleDebugURL(_ url: URL) {
        let scenario = url.pathComponents.dropFirst().first ?? "climate-running"
        Task { @MainActor in
            let state: VehicleActivityAttributes.ContentState?
            switch scenario {
            case "climate-starting":
                state = climateStartingState(detail: "Confirming with vehicle…")
            case "climate-running":
                state = climateRunningState(remainingSeconds: 452)
            case "climate-charging":
                state = climateRunningState(remainingSeconds: 452, pluggedIn: true)
            case "climate-failed":
                state = climateFailedState(detail: "Vehicle did not respond")
            case "lock-progress":
                state = commandState(kind: .lock, phase: .inProgress, detail: "Confirming with vehicle…")
            case "lock-done":
                state = commandState(kind: .lock, phase: .succeeded)
            case "charging":
                state = chargingState()
            case "charging-waiting":
                state = chargingWaitingState()
            case "end":
                for activity in Activity<VehicleActivityAttributes>.activities where activity.attributes.vin == simVIN {
                    nonisolated(unsafe) let target = activity
                    await target.end(nil, dismissalPolicy: .immediate)
                }
                return
            default:
                state = climateRunningState(remainingSeconds: 452)
            }

            guard let state else { return }
            if let existing = Activity<VehicleActivityAttributes>.activities.first(where: {
                $0.attributes.vin == simVIN && LiveActivityManager.isLive($0)
            }) {
                nonisolated(unsafe) let target = existing
                await target.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(15 * 60)))
            } else {
                let attributes = VehicleActivityAttributes(
                    vehicleName: "IONIQ 5",
                    vin: simVIN,
                    vehicleId: simVehicleId,
                    startClimateColorName: "orange",
                    chargingColorName: "green"
                )
                _ = try? Activity.request(
                    attributes: attributes,
                    content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(15 * 60)),
                    pushType: nil
                )
            }
        }
    }
}

/// Renders the exact shared Lock Screen Live Activity cards stacked on a dark
/// Lock Screen backdrop so designers/users can inspect every state side-by-side
/// without touching a real vehicle.
struct LiveActivityGalleryPreviewView: View {
    private let attributes = VehicleActivityAttributes(
        vehicleName: "IONIQ 5",
        vin: "SIMULATEIONIQ5001",
        vehicleId: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        startClimateColorName: "orange",
        chargingColorName: "green"
    )

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                card("Climate · Starting (Confirming)") {
                    let s: VehicleActivityAttributes.ContentState = {
                        var st = LiveActivitySimulatorView.climateStartingState(detail: "Confirming with vehicle…")
                        st.commandProgress?.startedAt = Date().addingTimeInterval(-9)
                        return st
                    }()
                    lockScreenBanner(state: s)
                }
                card("Climate · Running (7:32 remaining + Progress Wheel)") {
                    lockScreenBanner(state: LiveActivitySimulatorView.climateRunningState(remainingSeconds: 452))
                }
                card("Climate · Running While Charging") {
                    lockScreenBanner(state: LiveActivitySimulatorView.climateRunningState(remainingSeconds: 452, pluggedIn: true))
                }
                card("Lock · In Progress (Filling Wheel)") {
                    let s: VehicleActivityAttributes.ContentState = {
                        var st = LiveActivitySimulatorView.commandState(kind: .lock, phase: .inProgress, detail: "Confirming with vehicle…")
                        st.commandProgress?.startedAt = Date().addingTimeInterval(-9)
                        return st
                    }()
                    lockScreenBanner(state: s)
                }
                card("Lock · Confirmed") {
                    lockScreenBanner(state: LiveActivitySimulatorView.commandState(kind: .lock, phase: .succeeded))
                }
            }
            .padding()
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .navigationTitle("Live Activity Gallery")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func card<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            content()
        }
    }

    @ViewBuilder
    private func lockScreenBanner(state: VehicleActivityAttributes.ContentState) -> some View {
        let isClimate = state.commandProgress.map { $0.kind == .startClimate || $0.kind == .stopClimate }
            ?? (state.activityType == .climate)
        let showStop = state.commandProgress == nil && state.activityType == .climate

        VStack(spacing: 12) {
            if isClimate {
                LiveActivityClimateCardBody(
                    state: state,
                    attributes: attributes,
                    chargingColor: .green
                )
            } else if let progress = state.commandProgress {
                LiveActivityCommandCardBody(
                    state: state,
                    attributes: attributes,
                    progress: progress,
                    chargingColor: .green
                )
            }

            HStack(alignment: .center, spacing: 8) {
                Text(state.vehicleName ?? attributes.vehicleName)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if showStop {
                    HStack(spacing: 4) {
                        Image(systemName: "power")
                        Text("Stop")
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.red)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.red.opacity(0.16)))
                    .fixedSize(horizontal: true, vertical: false)
                }

                Group {
                    if let progress = state.commandProgress {
                        Text(progress.completedAt ?? progress.startedAt, style: .time)
                    } else if showStop {
                        Text(state.status.lastUpdated, style: .time)
                    } else {
                        Text("Updated \(state.status.lastUpdated, style: .time)")
                    }
                }
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .frame(minHeight: 20)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 23.5, style: .continuous)
                .fill(Color(white: 0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 23.5, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                )
        )
    }
}

/// Renders all Charging Live Activity Lock Screen states side-by-side so the
/// charging progress bar, scheduled waiting state, fast DC charging, climate
/// substatus, and start-charge confirmation can be inspected in simulation.
struct LiveActivityChargingGalleryPreviewView: View {
    private let attributes = VehicleActivityAttributes(
        vehicleName: "IONIQ 5",
        vin: "SIMULATEIONIQ5001",
        vehicleId: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        startClimateColorName: "orange",
        chargingColorName: "green"
    )

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                card("Charging · Starting Charge (Confirming)") {
                    let s: VehicleActivityAttributes.ContentState = {
                        var st = LiveActivitySimulatorView.chargingState(isCharging: false)
                        st.activityState = .starting
                        st.commandProgress = LiveActivityCommandProgress(
                            kind: .startCharge,
                            phase: .inProgress,
                            startedAt: Date().addingTimeInterval(-9),
                            detail: "Confirming with vehicle…"
                        )
                        return st
                    }()
                    chargingBanner(state: s)
                }

                card("Charging · Active AC (11.2 kW · 78% → 90%)") {
                    chargingBanner(state: LiveActivitySimulatorView.chargingState(isCharging: true))
                }

                card("Charging · Active + Climate Running") {
                    chargingBanner(state: LiveActivitySimulatorView.chargingWithClimateState())
                }

                card("Charging · Scheduled / Waiting (Starts 11:00 PM)") {
                    chargingBanner(state: LiveActivitySimulatorView.chargingWaitingState())
                }
            }
            .padding()
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .navigationTitle("Charging Live Activities")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func card<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            content()
        }
    }

    @ViewBuilder
    private func chargingBanner(state: VehicleActivityAttributes.ContentState) -> some View {
        let evStatus = state.status.evStatus
        let isWaiting = evStatus?.isWaitingForScheduledCharge == true
        let barColor: Color = isWaiting ? Color.green.opacity(0.45) : .green
        let speedText: String? = if isWaiting {
            "Waiting"
        } else if let evStatus, evStatus.chargeSpeed > 0 {
            String(format: "%.1f kW", evStatus.chargeSpeed)
        } else {
            nil
        }
        let timeText: String? = if isWaiting {
            evStatus?.expectedChargeStart(after: state.status.lastUpdated.addingTimeInterval(-60))
                .map { "Starts \($0.formatted(date: .omitted, time: .shortened))" }
        } else if let evStatus, evStatus.chargeTime > .seconds(0) {
            {
                let formatted = evStatus.chargeTime.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
                if let target = evStatus.currentTargetSOC {
                    return "\(formatted) to \(Int(target))%"
                }
                return formatted
            }()
        } else {
            nil
        }
        let formattedRange: String = if let evStatus, evStatus.evRange.range.length > 0 {
            evStatus.evRange.range.units.format(evStatus.evRange.range.length, to: AppSettings.liveDistanceUnit())
        } else {
            "--"
        }

        VStack(spacing: 12) {
            if let progress = state.commandProgress {
                LiveActivityCommandCardBody(
                    state: state,
                    attributes: attributes,
                    progress: progress,
                    chargingColor: .green
                )
            } else {
                EVChargingProgressView(
                    formattedRange: formattedRange,
                    batteryPercentage: Int(evStatus?.evRange.percentage ?? 0),
                    isCharging: true,
                    chargeSpeed: speedText,
                    chargeTimeRemaining: timeText,
                    targetSOC: evStatus?.currentTargetSOC,
                    chargingColor: barColor
                )

                if state.status.climateStatus.airControlOn {
                    HStack(spacing: 4) {
                        Image(systemName: state.climatePresetIcon ?? "fan.fill")
                            .font(.caption2)
                            .foregroundColor(.orange)
                        Text(state.climatePresetName ?? "Climate")
                        if state.status.climateStatus.temperature.isPlausibleForDisplay {
                            let temp = state.status.climateStatus.temperature
                            Text("· \(temp.units.format(temp.value, to: AppSettings.liveTemperatureUnit()))")
                        }
                        Spacer()
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                }
            }

            HStack(alignment: .center) {
                Text(state.vehicleName ?? attributes.vehicleName)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
                if let progress = state.commandProgress {
                    Text(progress.completedAt ?? progress.startedAt, style: .time)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else {
                    Text("Updated \(state.status.lastUpdated, style: .time)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .frame(minHeight: 20)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 23.5, style: .continuous)
                .fill(Color(white: 0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 23.5, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                )
        )
    }
}
#endif
