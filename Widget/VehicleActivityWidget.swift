import ActivityKit
import AppIntents
import BetterBlueKit
import SwiftUI
import WidgetKit

struct VehicleActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VehicleActivityAttributes.self) { context in
            // Lock screen/banner UI
            let state = context.state.resolved()
            VehicleActivityContentView(context: context, state: state, isLockScreen: true)
        } dynamicIsland: { context in
            let state = context.state.resolved()
            let charging = ChargingDisplay(state: state, attributes: context.attributes, isStale: context.isStale)
            let commandProgress = state.commandProgress
            let isClimateCard = isClimateLifecycleCard(state)
            let climateColor = CustomColor.color(
                forName: context.attributes.startClimateColorName,
                default: "blue"
            )
            let climateStartDate = state.startedAt ?? state.status.lastUpdated
            let climateDuration = TimeInterval(max(1, state.climateDurationMinutes ?? 10) * 60)
            let climateTimerRange = climateStartDate...climateStartDate.addingTimeInterval(climateDuration)
            return DynamicIsland {
                // Expanded UI
                DynamicIslandExpandedRegion(.leading) {
                    if isClimateCard {
                        let isFailed = commandProgress?.phase == .failed
                        let tint: Color = if isFailed {
                            .red
                        } else if commandProgress?.phase == .succeeded {
                            .green
                        } else if commandProgress?.phase == .unconfirmed {
                            .secondary
                        } else {
                            climateColor
                        }
                        let wheelMode: LiveActivityWheelMode = if let progress = commandProgress {
                            switch progress.phase {
                            case .inProgress: .filling(startedAt: progress.startedAt, estimatedDuration: 28)
                            case .succeeded, .unconfirmed, .failed: .solid
                            }
                        } else {
                            .countdown(climateTimerRange)
                        }
                        LiveActivityProgressWheel(
                            mode: wheelMode,
                            symbolName: isFailed ? "exclamationmark.triangle.fill" : (state.climatePresetIcon ?? "fan.fill"),
                            tint: tint,
                            size: 32,
                            iconFont: .caption.weight(.semibold)
                        )
                        .padding(.leading, 8)
                    } else if let progress = commandProgress {
                        let accent = commandAccentColor(
                            for: progress,
                            state: state,
                            attributes: context.attributes
                        )
                        let wheelMode: LiveActivityWheelMode = switch progress.phase {
                        case .inProgress: .filling(startedAt: progress.startedAt, estimatedDuration: 25)
                        case .succeeded, .unconfirmed, .failed: .solid
                        }
                        LiveActivityProgressWheel(
                            mode: wheelMode,
                            symbolName: commandStatusSymbol(for: progress),
                            tint: accent,
                            size: 32,
                            iconFont: .caption.weight(.semibold)
                        )
                        .padding(.leading, 8)
                    } else if state.activityType == .debug {
                        Image(systemName: "ant")
                            .font(.headline)
                            .fontWeight(.semibold)
                            .foregroundColor(.orange)
                            .padding(.leading, 8)
                    } else if charging.phase != .placeholder {
                        Text(formattedRange(for: state.status))
                            .font(.headline)
                            .fontWeight(.semibold)
                            .padding(.leading, 8)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if isClimateCard {
                        ZStack(alignment: .trailing) {
                            if let progress = commandProgress, progress.phase == .failed {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.headline)
                                    .foregroundColor(.red)
                            } else if let progress = commandProgress, progress.phase == .succeeded {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.headline)
                                    .foregroundColor(.green)
                            } else if let progress = commandProgress, progress.phase == .unconfirmed {
                                Image(systemName: "paperplane.circle.fill")
                                    .font(.headline)
                                    .foregroundColor(.secondary)
                            } else if state.status.climateStatus.temperature.isPlausibleForDisplay {
                                let temp = state.status.climateStatus.temperature
                                Text(temp.units.format(temp.value, to: AppSettings.liveTemperatureUnit()))
                                    .font(.headline)
                                    .fontWeight(.semibold)
                                    .monospacedDigit()
                                    .opacity(commandProgress?.phase == .inProgress ? 0.5 : 1.0)
                                    .contentTransition(.numericText())
                            }
                        }
                        .padding(.trailing, 8)
                    } else if let progress = commandProgress {
                        switch progress.phase {
                        case .inProgress:
                            Image(systemName: "ellipsis")
                                .font(.headline)
                                .foregroundColor(commandAccentColor(
                                    for: progress,
                                    state: state,
                                    attributes: context.attributes
                                ))
                                .padding(.trailing, 8)
                        case .succeeded:
                            Image(systemName: "checkmark.circle.fill")
                                .font(.headline)
                                .foregroundColor(.green)
                                .padding(.trailing, 8)
                        case .unconfirmed:
                            Image(systemName: "paperplane.circle.fill")
                                .font(.headline)
                                .foregroundColor(.secondary)
                                .padding(.trailing, 8)
                        case .failed:
                            Image(systemName: "xmark.circle.fill")
                                .font(.headline)
                                .foregroundColor(.red)
                                .padding(.trailing, 8)
                        }
                    } else if state.activityType == .debug {
                        Text("#\(state.wakeupCount)")
                            .font(.headline)
                            .fontWeight(.semibold)
                            .padding(.trailing, 8)
                    } else if charging.phase != .placeholder {
                        Text("\(batteryPercentage(for: state.status))%")
                            .font(.headline)
                            .fontWeight(.semibold)
                            .padding(.trailing, 8)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    DynamicIslandExpandedContentView(context: context, state: state)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                }
            } compactLeading: {
                if isClimateCard {
                    let isFailed = commandProgress?.phase == .failed
                    let tint: Color = if isFailed {
                        .red
                    } else if commandProgress?.phase == .succeeded {
                        .green
                    } else if commandProgress?.phase == .unconfirmed {
                        .secondary
                    } else {
                        climateColor
                    }
                    let wheelMode: LiveActivityWheelMode = if let progress = commandProgress {
                        switch progress.phase {
                        case .inProgress: .filling(startedAt: progress.startedAt, estimatedDuration: 28)
                        case .succeeded, .unconfirmed, .failed: .solid
                        }
                    } else {
                        .countdown(climateTimerRange)
                    }
                    LiveActivityProgressWheel(
                        mode: wheelMode,
                        symbolName: isFailed ? "exclamationmark.triangle.fill" : (state.climatePresetIcon ?? "fan.fill"),
                        tint: tint,
                        size: 20,
                        iconFont: .system(size: 9, weight: .semibold)
                    )
                } else if let progress = commandProgress {
                    let accent = commandAccentColor(
                        for: progress,
                        state: state,
                        attributes: context.attributes
                    )
                    let wheelMode: LiveActivityWheelMode = switch progress.phase {
                    case .inProgress: .filling(startedAt: progress.startedAt, estimatedDuration: 25)
                    case .succeeded, .unconfirmed, .failed: .solid
                    }
                    LiveActivityProgressWheel(
                        mode: wheelMode,
                        symbolName: commandStatusSymbol(for: progress),
                        tint: accent,
                        size: 20,
                        iconFont: .system(size: 9, weight: .semibold)
                    )
                } else if state.activityType == .debug {
                    Image(systemName: "ant")
                        .font(.caption2)
                        .fontWeight(.medium)
                        .foregroundColor(.orange)
                } else if charging.phase == .placeholder {
                    Image(systemName: "bolt.fill")
                        .font(.caption2)
                        .foregroundColor(chargingColor(state: state, attributes: context.attributes))
                } else if case .waiting(let start) = charging.phase {
                    WaitingIslandLabel(start: start)
                        .staleDimmed(context.isStale)
                } else {
                    CompactIslandText(
                        text: formattedRange(for: state.status),
                        limitedWidthText: formattedRange(for: state.status, includesUnit: false),
                        cameraEdge: .trailing
                    )
                    .staleDimmed(context.isStale)
                }
            } compactTrailing: {
                if isClimateCard {
                    if let progress = commandProgress {
                        switch progress.phase {
                        case .inProgress:
                            Image(systemName: "ellipsis")
                                .font(.caption2)
                                .fontWeight(.semibold)
                                .foregroundColor(climateColor)
                        case .succeeded:
                            Image(systemName: "checkmark")
                                .font(.caption2)
                                .fontWeight(.bold)
                                .foregroundColor(.green)
                        case .unconfirmed:
                            Image(systemName: "paperplane.fill")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        case .failed:
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .fontWeight(.bold)
                                .foregroundColor(.red)
                        }
                    } else {
                        let fallbackTemp: String? = state.status.climateStatus.temperature.isPlausibleForDisplay
                            ? state.status.climateStatus.temperature.units.format(
                                state.status.climateStatus.temperature.value,
                                to: AppSettings.liveTemperatureUnit()
                            )
                            : nil
                        CompactIslandCountdownText(
                            timerRange: climateTimerRange,
                            limitedWidthText: fallbackTemp
                        )
                        .staleDimmed(context.isStale)
                    }
                } else if let progress = commandProgress {
                    switch progress.phase {
                    case .inProgress:
                        Image(systemName: "ellipsis")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .foregroundColor(commandAccentColor(
                                for: progress,
                                state: state,
                                attributes: context.attributes
                            ))
                    case .succeeded:
                        Image(systemName: "checkmark")
                            .font(.caption2)
                            .fontWeight(.bold)
                            .foregroundColor(.green)
                    case .unconfirmed:
                        Image(systemName: "paperplane.fill")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    case .failed:
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .fontWeight(.bold)
                            .foregroundColor(.red)
                    }
                } else if state.activityType == .debug {
                    CompactIslandText(text: "#\(state.wakeupCount)", cameraEdge: .leading)
                } else if charging.phase == .placeholder {
                    CompactIslandText(text: "…", cameraEdge: .leading)
                } else {
                    CompactIslandText(text: "\(batteryPercentage(for: state.status))%", cameraEdge: .leading)
                        .staleDimmed(context.isStale)
                }
            } minimal: {
                if isClimateCard {
                    let isFailed = commandProgress?.phase == .failed
                    let tint: Color = if isFailed {
                        .red
                    } else if commandProgress?.phase == .succeeded {
                        .green
                    } else if commandProgress?.phase == .unconfirmed {
                        .secondary
                    } else {
                        climateColor
                    }
                    let wheelMode: LiveActivityWheelMode = if let progress = commandProgress {
                        switch progress.phase {
                        case .inProgress: .filling(startedAt: progress.startedAt, estimatedDuration: 28)
                        case .succeeded, .unconfirmed, .failed: .solid
                        }
                    } else {
                        .countdown(climateTimerRange)
                    }
                    LiveActivityProgressWheel(
                        mode: wheelMode,
                        symbolName: isFailed ? "exclamationmark.triangle.fill" : (state.climatePresetIcon ?? "fan.fill"),
                        tint: tint,
                        size: 20,
                        iconFont: .system(size: 9, weight: .semibold)
                    )
                } else if let progress = commandProgress {
                    let accent = commandAccentColor(
                        for: progress,
                        state: state,
                        attributes: context.attributes
                    )
                    let wheelMode: LiveActivityWheelMode = switch progress.phase {
                    case .inProgress: .filling(startedAt: progress.startedAt, estimatedDuration: 25)
                    case .succeeded, .unconfirmed, .failed: .solid
                    }
                    LiveActivityProgressWheel(
                        mode: wheelMode,
                        symbolName: commandStatusSymbol(for: progress),
                        tint: accent,
                        size: 20,
                        iconFont: .system(size: 9, weight: .semibold)
                    )
                } else if state.activityType == .debug {
                    Image(systemName: "ant")
                        .font(.caption2)
                        .foregroundColor(.orange)
                } else if charging.phase == .placeholder {
                    Image(systemName: "bolt.fill")
                        .font(.caption2)
                        .foregroundColor(chargingColor(state: state, attributes: context.attributes))
                } else if charging.isWaiting {
                    Image(systemName: "clock")
                        .font(.caption2)
                        .foregroundColor(chargingColor(state: state, attributes: context.attributes))
                        .staleDimmed(context.isStale)
                } else {
                    Text("\(batteryPercentage(for: state.status))%")
                        .font(.caption2)
                        .compactIslandText()
                        .staleDimmed(context.isStale)
                }
            }
            .widgetURL(URL(string: "betterblue://vehicle/\(vehicleVIN(state: state, attributes: context.attributes))"))
            .keylineTint(keylineTintColor(state: state, attributes: context.attributes))
        }
    }

    func isClimateLifecycleCard(_ state: VehicleActivityAttributes.ContentState) -> Bool {
        if let progress = state.commandProgress {
            return progress.kind == .startClimate || progress.kind == .stopClimate
        }
        return state.activityType == .climate
    }

    func commandStatusSymbol(for progress: LiveActivityCommandProgress) -> String {
        progress.phase == .failed ? "exclamationmark.triangle.fill" : progress.kind.symbolName
    }

    func commandAccentColor(
        for progress: LiveActivityCommandProgress,
        state: VehicleActivityAttributes.ContentState,
        attributes: VehicleActivityAttributes
    ) -> Color {
        switch progress.phase {
        case .succeeded:
            return .green
        case .unconfirmed:
            return .secondary
        case .failed:
            return .red
        case .inProgress:
            switch progress.kind {
            case .startCharge, .stopCharge:
                return chargingColor(state: state, attributes: attributes)
            case .startClimate, .stopClimate:
                return CustomColor.color(forName: attributes.startClimateColorName, default: "blue")
            case .lock, .unlock:
                return .blue
            }
        }
    }

    func keylineTintColor(
        state: VehicleActivityAttributes.ContentState,
        attributes: VehicleActivityAttributes
    ) -> Color {
        if let progress = state.commandProgress {
            return commandAccentColor(for: progress, state: state, attributes: attributes)
        }
        switch state.activityType {
        case .climate:
            return CustomColor.color(forName: attributes.startClimateColorName, default: "blue")
        case .debug:
            return .orange
        case .command:
            return .blue
        case .charging, .none:
            return chargingColor(state: state, attributes: attributes)
        }
    }

    func chargingColor(
        state: VehicleActivityAttributes.ContentState,
        attributes: VehicleActivityAttributes
    ) -> Color {
        CustomColor.color(
            forName: state.chargingColorName ?? attributes.chargingColorName,
            default: "green"
        )
    }

    /// A card started by the backend has no VIN in its attributes; once
    /// filled in (or decrypted), its status has it.
    func vehicleVIN(
        state: VehicleActivityAttributes.ContentState,
        attributes: VehicleActivityAttributes
    ) -> String {
        attributes.vin.isEmpty ? state.status.vin : attributes.vin
    }

    func formattedRange(for status: VehicleStatus, includesUnit: Bool = true) -> String {
        let range: Distance
        if let evStatus = status.evStatus, evStatus.evRange.range.length > 0 {
            range = evStatus.evRange.range
        } else if let gasRange = status.gasRange, gasRange.range.length > 0 {
            range = gasRange.range
        } else {
            return "--"
        }
        let preferredUnit = AppSettings.liveDistanceUnit()
        guard includesUnit else {
            return range.units.convert(range.length, to: preferredUnit)
                .formatted(.number.precision(.fractionLength(0)))
        }
        return range.units.format(range.length, to: preferredUnit)
    }

    func batteryPercentage(for status: VehicleStatus) -> Int {
        if let evStatus = status.evStatus {
            return Int(evStatus.evRange.percentage)
        } else if let gasRange = status.gasRange {
            return Int(gasRange.percentage)
        }
        return 0
    }
}

private extension View {
    /// Fades a Dynamic Island reading once the content is past its stale
    /// date, matching the greyed card.
    func staleDimmed(_ isStale: Bool) -> some View {
        opacity(isStale ? 0.5 : 1)
    }
}

/// What a charging card shows, which depends on where the charge is:
///
/// - **Placeholder**: a card the backend just started, before the app has
///   filled it in. It carries no readings at all.
/// - **Waiting**: plugged in and holding for the schedule. The bar shows
///   the battery in a muted color, with when the charge starts.
/// - **Charging**: rate and time left on the bar.
///
/// Past its stale date, wakeups have stopped refreshing the card, so the
/// rate, time left, or start time are likely wrong and the bar goes grey
/// (see `LiveActivityManager.staleDate(for:)`).
private struct ChargingDisplay {
    enum Phase: Equatable {
        case placeholder
        case waiting(start: Date?)
        case charging
    }

    let phase: Phase
    /// Text at the bar's leading edge: the rate, or "Waiting".
    let chargeSpeed: String?
    /// Text at the bar's trailing edge: time left, or when it starts.
    let chargeTimeRemaining: String?
    let barColor: Color

    init(
        state: VehicleActivityAttributes.ContentState,
        attributes: VehicleActivityAttributes,
        isStale: Bool
    ) {
        let evStatus = state.status.evStatus
        let color = CustomColor.color(
            forName: state.chargingColorName ?? attributes.chargingColorName,
            default: "green"
        )

        if state.status.vin.isEmpty {
            phase = .placeholder
            chargeSpeed = nil
            chargeTimeRemaining = nil
            barColor = color
            return
        }

        if let evStatus, evStatus.isWaitingForScheduledCharge {
            let start = evStatus.expectedChargeStart(after: state.status.lastUpdated.addingTimeInterval(-60))
            phase = .waiting(start: start)
            guard !isStale else {
                chargeSpeed = nil
                chargeTimeRemaining = nil
                barColor = .gray
                return
            }
            chargeSpeed = "Waiting"
            chargeTimeRemaining = start.map { "Starts \($0.formatted(date: .omitted, time: .shortened))" }
            barColor = color.opacity(0.45)
            return
        }

        phase = .charging
        guard !isStale else {
            chargeSpeed = nil
            chargeTimeRemaining = nil
            barColor = .gray
            return
        }
        barColor = color

        if let evStatus, evStatus.chargeSpeed > 0 {
            chargeSpeed = String(format: "%.1f kW", evStatus.chargeSpeed)
        } else {
            chargeSpeed = nil
        }

        if let evStatus, evStatus.chargeTime > .seconds(0) {
            let formattedTime = evStatus.chargeTime.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
            if let targetSOC = evStatus.currentTargetSOC {
                chargeTimeRemaining = "\(formattedTime) to \(Int(targetSOC))%"
            } else {
                chargeTimeRemaining = formattedTime
            }
        } else {
            chargeTimeRemaining = nil
        }
    }

    var isWaiting: Bool {
        if case .waiting = phase { return true }
        return false
    }
}

/// A card the backend has just started, before the app fills it in.
private struct PlaceholderChargingLabel: View {
    let color: Color
    var compact = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.fill")
                .font(compact ? .subheadline : .title2)
                .foregroundColor(color)
                .symbolEffect(.pulse)
            VStack(alignment: .leading, spacing: 2) {
                Text("Charging Started")
                    .font(compact ? .subheadline : .headline)
                    .fontWeight(.semibold)
                Text("Updating…")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
    }
}

/// Compact Dynamic Island text for a car waiting on its schedule: a
/// clock and the start time.
private struct WaitingIslandLabel: View {
    let start: Date?

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "clock")
            if let start {
                Text(start.formatted(date: .omitted, time: .shortened))
            }
        }
        .font(.caption2)
        .fontWeight(.medium)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.5)
    }
}

/// Compact secondary line shown under a Climate Live Activity when the car is
/// also plugged in / drawing shore power so both states are clear at a glance.
private struct ClimateChargingSubstatusView: View {
    let evStatus: VehicleStatus.EVStatus
    let chargingColor: Color

    var body: some View {
        if evStatus.charging {
            HStack(spacing: 4) {
                Image(systemName: "bolt.fill")
                    .font(.caption2)
                    .foregroundColor(chargingColor)
                if evStatus.chargeSpeed > 0 {
                    Text("Charging · \(String(format: "%.1f kW", evStatus.chargeSpeed)) · \(Int(evStatus.evRange.percentage))%")
                } else {
                    Text("Charging · \(Int(evStatus.evRange.percentage))%")
                }
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .monospacedDigit()
        } else if evStatus.isWaitingForScheduledCharge {
            HStack(spacing: 4) {
                Image(systemName: "powerplug.fill")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text("Plugged in · \(Int(evStatus.evRange.percentage))%")
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .monospacedDigit()
        }
    }
}

/// Compact badge shown alongside a Charging Live Activity when climate is also running.
private struct ChargingClimateSubstatusView: View {
    let climateStatus: VehicleStatus.ClimateStatus
    let climateColor: Color
    let presetName: String?
    let presetIcon: String?

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: presetIcon ?? "fan.fill")
                .font(.caption2.weight(.semibold))
                .foregroundColor(climateColor)
            if let presetName {
                Text("\(presetName) Active")
                    .font(.caption.weight(.medium))
            } else {
                Text("Climate Active")
                    .font(.caption.weight(.medium))
            }
            if climateStatus.temperature.isPlausibleForDisplay {
                Text("· \(climateStatus.temperature.units.format(climateStatus.temperature.value, to: AppSettings.liveTemperatureUnit()))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
    }
}

/// The footer's time: "Updated 6:39 PM", or once the content is past its
/// stale date, "Last updated 6:39 PM" behind a clock badge, so a card
/// that stopped updating doesn't pass for a live one.
/// When `compact` is true (e.g. alongside a centered Stop button), omits the
/// leading words so the timestamp never crowds or overlaps the button.
private struct UpdatedLabel: View {
    let date: Date
    let isStale: Bool
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            if isStale {
                Image(systemName: "clock.badge.exclamationmark")
                if compact {
                    Text(date, style: .time)
                } else {
                    Text("Last updated \(date, style: .time)")
                }
            } else {
                if compact {
                    Text(date, style: .time)
                } else {
                    Text("Updated \(date, style: .time)")
                }
            }
        }
        .font(.caption2)
        .foregroundColor(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
    }
}

private extension Text {
    /// Compact/minimal Dynamic Island slots can be narrower than the text.
    /// Keep it on one line and shrink instead of wrapping ("329\nmi").
    func compactIslandText() -> some View {
        self
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
    }
}

/// Text for a compact leading/trailing Dynamic Island slot.
///
/// When iOS 27 shares the island between activities
/// (`isDynamicIslandLimitedInWidth`), it stops sizing the slots to their
/// content: each gets a fixed 28 pt square with the content centered in it.
/// With three activities on iPhone 18 Pro those squares straddle the camera,
/// which hides about 5 pt of each one's inner side — "82%" read "32%" and
/// "255 mi" read "255 m" (#110). There, keep the text clear of the camera
/// and use the shorter text if there is one.
private struct CompactIslandText: View {
    let text: String
    /// Shown instead of `text` in a limited-width island, e.g. the range
    /// without its unit, which would otherwise shrink to half size.
    var limitedWidthText: String?
    /// The slot's side facing the camera: trailing for compact leading,
    /// leading for compact trailing.
    let cameraEdge: HorizontalEdge

    /// Covers the camera's overlap with a limited-width slot (4.3–5.7 pt).
    private static let cameraClearance: CGFloat = 7

    var body: some View {
        if #available(iOS 27.0, *) {
            LimitedWidthReader { isLimited in label(isLimited: isLimited) }
        } else {
            label(isLimited: false)
        }
    }

    private func label(isLimited: Bool) -> some View {
        Text(isLimited ? limitedWidthText ?? text : text)
            .font(.caption2)
            .fontWeight(.medium)
            .compactIslandText()
            .padding(cameraEdge == .leading ? .leading : .trailing, isLimited ? Self.cameraClearance : 0)
    }
}

@available(iOS 27.0, *)
private struct LimitedWidthReader<Content: View>: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var isLimited
    @ViewBuilder let content: (_ isLimited: Bool) -> Content

    var body: some View {
        content(isLimited)
    }
}

/// Live countdown timer (`9:42`, `0:15`) for compact trailing Dynamic Island slots.
/// Constrains width explicitly so SwiftUI's `.timer` style never stretches the pill
/// or jumps width when digits roll over, and falls back cleanly on limited-width islands.
private struct CompactIslandCountdownText: View {
    let timerRange: ClosedRange<Date>
    var limitedWidthText: String?

    private static let cameraClearance: CGFloat = 7

    var body: some View {
        if #available(iOS 27.0, *) {
            LimitedWidthReader { isLimited in content(isLimited: isLimited) }
        } else {
            content(isLimited: false)
        }
    }

    @ViewBuilder
    private func content(isLimited: Bool) -> some View {
        if isLimited, let limitedWidthText {
            Text(limitedWidthText)
                .font(.caption2)
                .fontWeight(.medium)
                .compactIslandText()
                .padding(.leading, Self.cameraClearance)
        } else {
            Text(timerInterval: timerRange, countsDown: true)
                .font(.caption2)
                .fontWeight(.medium)
                .compactIslandText()
                .multilineTextAlignment(.trailing)
                .frame(width: 38, alignment: .trailing)
                .padding(.leading, isLimited ? Self.cameraClearance : 0)
        }
    }
}

/// Content view for Dynamic Island expanded region
struct DynamicIslandExpandedContentView: View {
    let context: ActivityViewContext<VehicleActivityAttributes>
    let state: VehicleActivityAttributes.ContentState

    private var evStatus: VehicleStatus.EVStatus? {
        state.status.evStatus
    }

    private var batteryPercentage: Int {
        Int(evStatus?.evRange.percentage ?? 0)
    }

    private var charging: ChargingDisplay {
        ChargingDisplay(state: state, attributes: context.attributes, isStale: context.isStale)
    }

    private var vehicleDisplayName: String {
        let resolved = state.vehicleName ?? context.attributes.vehicleName
        return resolved.isEmpty ? "Vehicle" : resolved
    }

    private var isClimateLifecycle: Bool {
        if let progress = state.commandProgress {
            return progress.kind == .startClimate || progress.kind == .stopClimate
        }
        return state.activityType == .climate
    }

    private var climateTimerRange: ClosedRange<Date> {
        let start = state.startedAt ?? state.status.lastUpdated
        let duration = TimeInterval(max(1, state.climateDurationMinutes ?? 10) * 60)
        return start...start.addingTimeInterval(duration)
    }

    private var climateTitle: String {
        if let progress = state.commandProgress {
            if progress.kind == .startClimate, progress.phase == .inProgress,
               let presetName = state.climatePresetName, !presetName.isEmpty {
                return "Starting \(presetName)…"
            }
            return progress.title
        }
        if let presetName = state.climatePresetName, !presetName.isEmpty {
            return presetName
        }
        return "Climate Active"
    }

    var body: some View {
        VStack(spacing: 8) {
            if isClimateLifecycle {
                // Single unified view hierarchy across Starting -> Running -> Stopping
                // so SwiftUI animates transitions in place without tearing down the card.
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(climateTitle)
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .contentTransition(.interpolate)

                        if let progress = state.commandProgress {
                            Text(commandSubtitle(for: progress))
                                .font(.caption)
                                .foregroundColor(progress.phase == .failed ? .red : .secondary)
                                .lineLimit(1)
                        } else {
                            HStack(spacing: 4) {
                                LiveActivityCountdownText(range: climateTimerRange)
                                Text("remaining")
                            }
                            .font(.caption)
                            .foregroundColor(.secondary)
                        }

                        if let evStatus, evStatus.charging || evStatus.isWaitingForScheduledCharge {
                            ClimateChargingSubstatusView(
                                evStatus: evStatus,
                                chargingColor: charging.barColor
                            )
                        }
                    }
                    Spacer()
                }
            } else if let progress = state.commandProgress {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(progress.title)
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .contentTransition(.interpolate)
                        Text(commandSubtitle(for: progress))
                            .font(.caption)
                            .foregroundColor(progress.phase == .failed ? .red : .secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                }
                if state.activityType == .charging,
                   progress.kind != .startCharge,
                   let evStatus,
                   evStatus.charging || evStatus.isWaitingForScheduledCharge {
                    ClimateChargingSubstatusView(
                        evStatus: evStatus,
                        chargingColor: charging.barColor
                    )
                }
            } else {
                // Progress bar for charging
                if state.activityType == .charging, charging.phase == .placeholder {
                    PlaceholderChargingLabel(color: charging.barColor, compact: true)
                } else if state.activityType == .charging {
                    EVChargingProgressView(
                        batteryPercentage: batteryPercentage,
                        isCharging: true,
                        chargeSpeed: charging.chargeSpeed,
                        chargeTimeRemaining: charging.chargeTimeRemaining,
                        targetSOC: evStatus?.currentTargetSOC,
                        showHeader: false,
                        chargingColor: charging.barColor
                    )
                    if state.status.climateStatus.airControlOn {
                        ChargingClimateSubstatusView(
                            climateStatus: state.status.climateStatus,
                            climateColor: CustomColor.color(
                                forName: context.attributes.startClimateColorName,
                                default: "blue"
                            ),
                            presetName: state.climatePresetName,
                            presetIcon: state.climatePresetIcon
                        )
                    }
                }

                // Debug status
                if state.activityType == .debug {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Debug Live Activity")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                            if let lastWakeup = state.lastWakeupTime {
                                Text("Last wakeup: \(lastWakeup, style: .time)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            } else {
                                Text("No wakeups yet")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                    }
                }
            }

            // Unified footer row — keeps identical height and edge alignment across
            // Starting -> Running transitions while placing Stop cleanly in the middle
            // without ever overlapping the vehicle name or timestamp.
            let showStopButton = state.commandProgress == nil && (state.activityType == .climate || state.activityType == .debug)
            HStack(alignment: .center, spacing: 8) {
                if state.isRefreshing && state.commandProgress == nil {
                    HStack(spacing: 4) {
                        ProgressView()
                            .scaleEffect(0.6)
                        Text("Refreshing...")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(vehicleDisplayName)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if showStopButton {
                    let vin = context.attributes.vin.isEmpty ? state.status.vin : context.attributes.vin
                    let stopType: LiveActivityType = isClimateLifecycle ? .climate : state.activityType
                    Button(intent: StopLiveActivityIntent(vin: vin, activityType: stopType)) {
                        HStack(spacing: 4) {
                            Image(systemName: stopType == .climate ? "power" : "stop.fill")
                            Text("Stop")
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.red)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(state.isRefreshing)
                }

                if !(state.isRefreshing && state.commandProgress == nil) {
                    Group {
                        if let progress = state.commandProgress {
                            Text(progress.completedAt ?? progress.startedAt, style: .time)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        } else {
                            UpdatedLabel(
                                date: state.status.lastUpdated,
                                isStale: context.isStale,
                                compact: showStopButton
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                } else if showStopButton {
                    Spacer(minLength: 0)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(minHeight: 20)
        }
    }

    private func commandSubtitle(for progress: LiveActivityCommandProgress) -> String {
        if let detail = progress.detail, !detail.isEmpty {
            return detail
        }
        switch progress.phase {
        case .inProgress:
            if progress.kind == .startClimate, let presetName = state.climatePresetName, !presetName.isEmpty {
                return "\(presetName) · \(vehicleDisplayName)"
            }
            return "Sending to \(vehicleDisplayName)…"
        case .succeeded:
            if progress.kind == .startCharge, state.status.evStatus?.charging != true {
                return "Waiting for vehicle status…"
            }
            return "Confirmed by \(vehicleDisplayName)"
        case .unconfirmed:
            return "Sent to \(vehicleDisplayName) · Check status"
        case .failed:
            return "Could not reach \(vehicleDisplayName)"
        }
    }

}

#Preview("Charging", as: .content, using: VehicleActivityAttributes(vehicleName: "My Ioniq 5", vin: "VIN123", vehicleId: UUID())) {
    VehicleActivityWidget()
} contentStates: {
    VehicleActivityAttributes.ContentState(
        status: VehicleStatus(
            vin: "VIN123",
            gasRange: nil,
            evStatus: VehicleStatus.EVStatus(
                charging: true,
                chargeSpeed: 7.2,
                evRange: VehicleStatus.FuelRange(
                    range: Distance(length: 200, units: .miles),
                    percentage: 65
                ),
                plugType: .acCharger,
                chargeTime: .seconds(3600),
                targetSocAC: 80,
                targetSocDC: 80
            ),
            location: VehicleStatus.Location(latitude: 0, longitude: 0),
            lockStatus: .locked,
            climateStatus: VehicleStatus.ClimateStatus(
                defrostOn: false,
                airControlOn: false,
                steeringWheelHeatingOn: false,
                temperature: Temperature(units: 1, value: "72")
            ),
            odometer: Distance(length: 10000, units: .miles),
            syncDate: Date()
        ),
        activityType: .charging
    )
}

#Preview("Waiting to Charge", as: .content, using: VehicleActivityAttributes(vehicleName: "My Ioniq 5", vin: "VIN123", vehicleId: UUID())) {
    VehicleActivityWidget()
} contentStates: {
    VehicleActivityAttributes.ContentState(
        status: VehicleStatus(
            vin: "VIN123",
            gasRange: nil,
            evStatus: VehicleStatus.EVStatus(
                charging: false,
                chargeSpeed: 0,
                evRange: VehicleStatus.FuelRange(
                    range: Distance(length: 117, units: .miles),
                    percentage: 28
                ),
                plugType: .acCharger,
                chargeTime: .seconds(0),
                targetSocAC: 90,
                targetSocDC: 90,
                waitingForScheduledCharge: true,
                estimatedChargeStart: Calendar.current.date(bySettingHour: 23, minute: 30, second: 0, of: Date())
            ),
            location: VehicleStatus.Location(latitude: 0, longitude: 0),
            lockStatus: .locked,
            climateStatus: VehicleStatus.ClimateStatus(
                defrostOn: false,
                airControlOn: false,
                steeringWheelHeatingOn: false,
                temperature: Temperature(units: 1, value: "72")
            ),
            odometer: Distance(length: 10000, units: .miles),
            syncDate: Date()
        ),
        activityType: .charging
    )
}

#Preview("Climate", as: .content, using: VehicleActivityAttributes(vehicleName: "My EV6", vin: "VIN456", vehicleId: UUID())) {
    VehicleActivityWidget()
} contentStates: {
    VehicleActivityAttributes.ContentState(
        status: VehicleStatus(
            vin: "VIN456",
            gasRange: nil,
            evStatus: VehicleStatus.EVStatus(
                charging: false,
                chargeSpeed: 0,
                evRange: VehicleStatus.FuelRange(
                    range: Distance(length: 250, units: .miles),
                    percentage: 80
                ),
                plugType: .unplugged,
                chargeTime: .seconds(0)
            ),
            location: VehicleStatus.Location(latitude: 0, longitude: 0),
            lockStatus: .locked,
            climateStatus: VehicleStatus.ClimateStatus(
                defrostOn: false,
                airControlOn: true,
                steeringWheelHeatingOn: false,
                temperature: Temperature(units: 1, value: "70")
            ),
            odometer: Distance(length: 5000, units: .miles),
            syncDate: Date()
        ),
        activityType: .climate,
        climatePresetName: "Warm Up",
        climatePresetIcon: "sun.max"
    )
}

#Preview("Dynamic Island", as: .dynamicIsland(.expanded), using: VehicleActivityAttributes(vehicleName: "My Ioniq 5", vin: "VIN123", vehicleId: UUID())) {
    VehicleActivityWidget()
} contentStates: {
    VehicleActivityAttributes.ContentState(
        status: VehicleStatus(
            vin: "VIN123",
            gasRange: nil,
            evStatus: VehicleStatus.EVStatus(
                charging: true,
                chargeSpeed: 150.0,
                evRange: VehicleStatus.FuelRange(
                    range: Distance(length: 120, units: .miles),
                    percentage: 45
                ),
                plugType: .dcCharger,
                chargeTime: .seconds(1800),
                targetSocAC: 80,
                targetSocDC: 80
            ),
            location: VehicleStatus.Location(latitude: 0, longitude: 0),
            lockStatus: .locked,
            climateStatus: VehicleStatus.ClimateStatus(
                defrostOn: false,
                airControlOn: false,
                steeringWheelHeatingOn: false,
                temperature: Temperature(units: 1, value: "72")
            ),
            odometer: Distance(length: 10000, units: .miles),
            syncDate: Date()
        ),
        activityType: .charging
    )
}

#Preview("Climate Dynamic Island", as: .dynamicIsland(.expanded), using: VehicleActivityAttributes(vehicleName: "My EV6", vin: "VIN456", vehicleId: UUID())) {
    VehicleActivityWidget()
} contentStates: {
    VehicleActivityAttributes.ContentState(
        status: VehicleStatus(
            vin: "VIN456",
            gasRange: nil,
            evStatus: VehicleStatus.EVStatus(
                charging: false,
                chargeSpeed: 0,
                evRange: VehicleStatus.FuelRange(
                    range: Distance(length: 250, units: .miles),
                    percentage: 80
                ),
                plugType: .unplugged,
                chargeTime: .seconds(0)
            ),
            location: VehicleStatus.Location(latitude: 0, longitude: 0),
            lockStatus: .locked,
            climateStatus: VehicleStatus.ClimateStatus(
                defrostOn: false,
                airControlOn: true,
                steeringWheelHeatingOn: false,
                temperature: Temperature(units: 1, value: "70")
            ),
            odometer: Distance(length: 5000, units: .miles),
            syncDate: Date()
        ),
        activityType: .climate,
        climatePresetName: "Warm Up",
        climatePresetIcon: "sun.max"
    )
}

struct VehicleActivityContentView: View {
    let context: ActivityViewContext<VehicleActivityAttributes>
    let state: VehicleActivityAttributes.ContentState
    let isLockScreen: Bool

    private var evStatus: VehicleStatus.EVStatus? {
        state.status.evStatus
    }

    private var batteryPercentage: Int {
        Int(evStatus?.evRange.percentage ?? 0)
    }

    private var charging: ChargingDisplay {
        ChargingDisplay(state: state, attributes: context.attributes, isStale: context.isStale)
    }

    private var formattedRange: String {
        guard let evStatus, evStatus.evRange.range.length > 0 else { return "--" }
        return evStatus.evRange.range.units.format(evStatus.evRange.range.length, to: AppSettings.liveDistanceUnit())
    }

    private var vehicleDisplayName: String {
        let resolved = state.vehicleName ?? context.attributes.vehicleName
        return resolved.isEmpty ? "Vehicle" : resolved
    }

    private var isClimateLifecycle: Bool {
        if let progress = state.commandProgress {
            return progress.kind == .startClimate || progress.kind == .stopClimate
        }
        return state.activityType == .climate
    }

    private var climateColor: Color {
        CustomColor.color(forName: context.attributes.startClimateColorName, default: "blue")
    }

    private var climateTimerRange: ClosedRange<Date> {
        let start = state.startedAt ?? state.status.lastUpdated
        let duration = TimeInterval(max(1, state.climateDurationMinutes ?? 10) * 60)
        return start...start.addingTimeInterval(duration)
    }

    private var climateTitle: String {
        if let progress = state.commandProgress {
            if progress.kind == .startClimate, progress.phase == .inProgress,
               let presetName = state.climatePresetName, !presetName.isEmpty {
                return "Starting \(presetName)…"
            }
            return progress.title
        }
        if let presetName = state.climatePresetName, !presetName.isEmpty {
            return presetName
        }
        return "Climate Active"
    }

    private func commandAccentColor(for progress: LiveActivityCommandProgress) -> Color {
        switch progress.phase {
        case .succeeded:
            return .green
        case .unconfirmed:
            return .secondary
        case .failed:
            return .red
        case .inProgress:
            switch progress.kind {
            case .startCharge, .stopCharge:
                return charging.barColor
            case .startClimate, .stopClimate:
                return climateColor
            case .lock, .unlock:
                return .blue
            }
        }
    }

    private func commandSubtitle(for progress: LiveActivityCommandProgress) -> String {
        if let detail = progress.detail, !detail.isEmpty {
            return detail
        }
        switch progress.phase {
        case .inProgress:
            return "Sending to \(vehicleDisplayName)…"
        case .succeeded:
            if progress.kind == .startCharge, state.status.evStatus?.charging != true {
                return "Waiting for vehicle status…"
            }
            return "Confirmed by \(vehicleDisplayName)"
        case .unconfirmed:
            return "Sent to \(vehicleDisplayName) · Check status"
        case .failed:
            return "Could not reach \(vehicleDisplayName)"
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            if isClimateLifecycle, isLockScreen {
                LiveActivityClimateCardBody(
                    state: state,
                    attributes: context.attributes,
                    chargingColor: charging.barColor
                )
            } else if let progress = state.commandProgress, isLockScreen {
                LiveActivityCommandCardBody(
                    state: state,
                    attributes: context.attributes,
                    progress: progress,
                    chargingColor: charging.barColor
                )
            } else {
                // Charging activity uses shared EVChargingProgressView (no icon for Live Activity)
                if state.activityType == .charging, isLockScreen, charging.phase == .placeholder {
                    PlaceholderChargingLabel(color: charging.barColor)
                } else if state.activityType == .charging, isLockScreen {
                    EVChargingProgressView(
                        formattedRange: formattedRange,
                        batteryPercentage: batteryPercentage,
                        isCharging: true,
                        chargeSpeed: charging.chargeSpeed,
                        chargeTimeRemaining: charging.chargeTimeRemaining,
                        targetSOC: evStatus?.currentTargetSOC,
                        chargingColor: charging.barColor
                    )
                    if state.status.climateStatus.airControlOn {
                        ChargingClimateSubstatusView(
                            climateStatus: state.status.climateStatus,
                            climateColor: climateColor,
                            presetName: state.climatePresetName,
                            presetIcon: state.climatePresetIcon
                        )
                    }
                }

                // Debug status (if debug is running)
                if state.activityType == .debug, isLockScreen {
                    HStack(spacing: 12) {
                        Image(systemName: "ant")
                            .font(.title2)
                            .foregroundColor(.orange)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Debug Live Activity")
                                .font(.headline)
                                .fontWeight(.semibold)
                            if let lastWakeup = state.lastWakeupTime {
                                Text("Last wakeup: \(lastWakeup, style: .time)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            } else {
                                Text("Waiting for wakeup...")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        Spacer()

                        Text("#\(state.wakeupCount)")
                            .font(.title)
                            .fontWeight(.bold)
                            .foregroundColor(.orange)
                    }
                }
            }

            // Unified footer row — keeps identical height and edge alignment across
            // Starting -> Running transitions while placing Stop cleanly in the middle
            // without ever overlapping the vehicle name or timestamp.
            let showStopButton = state.commandProgress == nil && (state.activityType == .climate || state.activityType == .debug)
            HStack(alignment: .center, spacing: 8) {
                if state.isRefreshing && state.commandProgress == nil {
                    HStack(spacing: 4) {
                        ProgressView()
                            .scaleEffect(0.7)
                        Text("Refreshing...")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(vehicleDisplayName)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if showStopButton {
                    let vin = context.attributes.vin.isEmpty ? state.status.vin : context.attributes.vin
                    let stopType: LiveActivityType = isClimateLifecycle ? .climate : state.activityType
                    Button(intent: StopLiveActivityIntent(vin: vin, activityType: stopType)) {
                        HStack(spacing: 4) {
                            Image(systemName: stopType == .climate ? "power" : "stop.fill")
                            Text("Stop")
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.red)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(state.isRefreshing)
                }

                if !(state.isRefreshing && state.commandProgress == nil) {
                    Group {
                        if let progress = state.commandProgress {
                            Text(progress.completedAt ?? progress.startedAt, style: .time)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        } else {
                            UpdatedLabel(
                                date: state.status.lastUpdated,
                                isStale: context.isStale,
                                compact: showStopButton
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                } else if showStopButton {
                    Spacer(minLength: 0)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(minHeight: 20)
        }
        .padding(isLockScreen ? 16 : 0)
        .activityBackgroundTint(Color.black.opacity(0.8))
        .activitySystemActionForegroundColor(Color.white)
    }
}

#Preview("Locking Command", as: .content, using: VehicleActivityAttributes(vehicleName: "My Ioniq 5", vin: "VIN123", vehicleId: UUID())) {
    VehicleActivityWidget()
} contentStates: {
    VehicleActivityAttributes.ContentState(
        status: VehicleActivityAttributes.ContentState.placeholderStatus,
        activityType: .command,
        activityState: .starting,
        vehicleName: "My Ioniq 5",
        commandProgress: LiveActivityCommandProgress(kind: .lock, phase: .inProgress)
    )
    VehicleActivityAttributes.ContentState(
        status: VehicleActivityAttributes.ContentState.placeholderStatus,
        activityType: .command,
        activityState: .running,
        vehicleName: "My Ioniq 5",
        commandProgress: LiveActivityCommandProgress(kind: .lock, phase: .succeeded, completedAt: Date())
    )
}
