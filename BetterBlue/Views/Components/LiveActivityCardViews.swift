//
//  LiveActivityCardViews.swift
//  BetterBlue
//
//  Shared Live Activity components compiled into both BetterBlue and WidgetExtension
//  so the in-app Live Activity Simulator renders the exact same Lock Screen and
//  Dynamic Island views as ActivityKit.
//

#if canImport(ActivityKit)
import ActivityKit
import BetterBlueKit
import SwiftUI

enum LiveActivityWheelMode {
    /// Smoothly draining countdown ring (e.g. active 10-minute remote climate).
    case countdown(ClosedRange<Date>)
    /// Smoothly filling progress ring while waiting on vehicle confirmation.
    case filling(startedAt: Date, estimatedDuration: TimeInterval)
    /// Static tinted badge (confirmed or failed).
    case solid
}

/// Fixed-width countdown timer (`10:00 → 0:00`) safe for WidgetKit / ActivityKit
/// Lock Screen and Expanded Dynamic Island `HStack`s.
///
/// Never apply `.fixedSize(horizontal: true, vertical: false)` directly to
/// `Text(timerInterval:)` in ActivityKit — the archived widget renderer expands
/// it greedily and can blow out the entire Lock Screen card layout. Using a
/// hidden `"10:00"` template locks the layout width cleanly while the live
/// timer paints in place.
struct LiveActivityCountdownText: View {
    let range: ClosedRange<Date>

    var body: some View {
        Text("10:00")
            .monospacedDigit()
            .hidden()
            .overlay(alignment: .leading) {
                Text(timerInterval: range, countsDown: true)
                    .monospacedDigit()
                    .multilineTextAlignment(.leading)
                    .lineLimit(1)
            }
    }
}

/// Circular progress wheel used across Lock Screen, Expanded Dynamic Island,
/// Compact Leading, and Minimal slots. Driven natively by ActivityKit's
/// `ProgressView(timerInterval:)` so rings animate smoothly without app wakeups.
struct LiveActivityProgressWheel: View {
    let mode: LiveActivityWheelMode
    let symbolName: String
    let tint: Color
    let size: CGFloat
    let iconFont: Font

    /// SwiftUI only renders `ProgressView(timerInterval:).progressViewStyle(.circular)`
    /// as a determinate circular ring inside WidgetKit / ActivityKit extensions.
    /// Inside the main app (e.g. `LiveActivityGalleryPreviewView`), it falls back
    /// to a UIActivityIndicatorView spinner, so we render a matching live ring there.
    private static let isWidgetExtension: Bool = Bundle.main.bundlePath.hasSuffix(".appex")

    private var strokeWidth: CGFloat {
        size >= 36 ? 3.2 : (size >= 28 ? 2.5 : 2.0)
    }

    var body: some View {
        ZStack {
            switch mode {
            case .countdown(let range):
                if Self.isWidgetExtension {
                    ProgressView(
                        timerInterval: range,
                        countsDown: true
                    ) {
                        EmptyView()
                    } currentValueLabel: {
                        symbolIcon
                    }
                    .progressViewStyle(.circular)
                    .tint(tint)
                    .frame(width: size, height: size)
                } else {
                    TimelineView(.periodic(from: .now, by: 0.25)) { context in
                        let total = max(1, range.upperBound.timeIntervalSince(range.lowerBound))
                        let remaining = max(0, range.upperBound.timeIntervalSince(context.date))
                        ringView(fraction: min(1, remaining / total))
                    }
                }

            case .filling(let startedAt, let estimatedDuration):
                let duration = max(5, estimatedDuration)
                let end = startedAt.addingTimeInterval(duration)
                if Self.isWidgetExtension {
                    ProgressView(
                        timerInterval: startedAt...end,
                        countsDown: false
                    ) {
                        EmptyView()
                    } currentValueLabel: {
                        symbolIcon
                    }
                    .progressViewStyle(.circular)
                    .tint(tint)
                    .frame(width: size, height: size)
                } else {
                    TimelineView(.periodic(from: .now, by: 0.25)) { context in
                        let elapsed = max(0, context.date.timeIntervalSince(startedAt))
                        let fraction = min(0.95, max(0.08, elapsed / duration))
                        ringView(fraction: fraction)
                    }
                }

            case .solid:
                Circle()
                    .fill(tint.opacity(0.18))
                Circle()
                    .stroke(tint, lineWidth: strokeWidth)
                symbolIcon
            }
        }
        .frame(width: size, height: size)
    }

    private var symbolIcon: some View {
        Image(systemName: symbolName)
            .font(iconFont)
            .foregroundColor(tint)
            .contentTransition(.symbolEffect(.replace))
    }

    private func ringView(fraction: Double) -> some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.24), lineWidth: strokeWidth)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(tint, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            symbolIcon
        }
    }
}

/// Shared Lock Screen / banner card body for Climate and Command Live Activities,
/// used by both `VehicleActivityContentView` (WidgetExtension) and `LiveActivitySimulatorView`.
struct LiveActivityClimateCardBody: View {
    let state: VehicleActivityAttributes.ContentState
    let attributes: VehicleActivityAttributes
    let chargingColor: Color

    private var climateColor: Color {
        CustomColor.color(forName: attributes.startClimateColorName, default: "blue")
    }

    private var vehicleDisplayName: String {
        let resolved = state.vehicleName ?? attributes.vehicleName
        return resolved.isEmpty ? "Vehicle" : resolved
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

    private var subtitleText: String {
        guard let progress = state.commandProgress else { return "" }
        if let detail = progress.detail, !detail.isEmpty {
            return detail
        }
        switch progress.phase {
        case .inProgress: return "Sending to \(vehicleDisplayName)…"
        case .succeeded: return "Confirmed by \(vehicleDisplayName)"
        case .unconfirmed: return "Sent to \(vehicleDisplayName) · Check status"
        case .failed: return "Could not reach \(vehicleDisplayName)"
        }
    }

    var body: some View {
        let progress = state.commandProgress
        let isFailed = progress?.phase == .failed
        let isInProgress = progress?.phase == .inProgress
        let accent: Color = if isFailed {
            .red
        } else if progress?.phase == .succeeded {
            .green
        } else if progress?.phase == .unconfirmed {
            .secondary
        } else {
            climateColor
        }
        let wheelMode: LiveActivityWheelMode = if let progress {
            switch progress.phase {
            case .inProgress: .filling(startedAt: progress.startedAt, estimatedDuration: 28)
            case .succeeded, .unconfirmed, .failed: .solid
            }
        } else {
            .countdown(climateTimerRange)
        }

        HStack(spacing: 12) {
            LiveActivityProgressWheel(
                mode: wheelMode,
                symbolName: isFailed ? "exclamationmark.triangle.fill" : (state.climatePresetIcon ?? "fan.fill"),
                tint: accent,
                size: 44,
                iconFont: .headline
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(climateTitle)
                    .font(.headline)
                    .fontWeight(.semibold)
                    .contentTransition(.interpolate)

                if progress != nil {
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundColor(isFailed ? .red : .secondary)
                        .lineLimit(2)
                } else {
                    HStack(spacing: 4) {
                        LiveActivityCountdownText(range: climateTimerRange)
                        Text("remaining")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }

                if let evStatus = state.status.evStatus,
                   evStatus.charging || evStatus.isWaitingForScheduledCharge {
                    HStack(spacing: 4) {
                        Image(systemName: evStatus.charging ? "bolt.fill" : "powerplug.fill")
                            .font(.caption2)
                            .foregroundColor(evStatus.charging ? chargingColor : .secondary)
                        if evStatus.charging && evStatus.chargeSpeed > 0 {
                            Text("Charging · \(String(format: "%.1f kW", evStatus.chargeSpeed)) · \(Int(evStatus.evRange.percentage))%")
                        } else if evStatus.charging {
                            Text("Charging · \(Int(evStatus.evRange.percentage))%")
                        } else {
                            Text("Plugged in · \(Int(evStatus.evRange.percentage))%")
                        }
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                }
            }

            Spacer(minLength: 8)

            ZStack(alignment: .trailing) {
                if let progress, progress.phase == .failed {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.red)
                } else if let progress, progress.phase == .succeeded {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.green)
                } else if let progress, progress.phase == .unconfirmed {
                    Image(systemName: "paperplane.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                } else if state.status.climateStatus.temperature.isPlausibleForDisplay {
                    let temp = state.status.climateStatus.temperature
                    Text(temp.units.format(temp.value, to: AppSettings.liveTemperatureUnit()))
                        .font(.title3)
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .opacity(isInProgress ? 0.5 : 1.0)
                        .contentTransition(.numericText())
                }
            }
            .frame(minWidth: 48, alignment: .trailing)
        }
    }
}

/// Shared Lock Screen / banner card body for non-climate command progress
/// (Lock, Unlock, Start Charge, Stop Charge).
struct LiveActivityCommandCardBody: View {
    let state: VehicleActivityAttributes.ContentState
    let attributes: VehicleActivityAttributes
    let progress: LiveActivityCommandProgress
    let chargingColor: Color

    private var vehicleDisplayName: String {
        let resolved = state.vehicleName ?? attributes.vehicleName
        return resolved.isEmpty ? "Vehicle" : resolved
    }

    private var accent: Color {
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
                return chargingColor
            case .startClimate, .stopClimate:
                return CustomColor.color(forName: attributes.startClimateColorName, default: "blue")
            case .lock, .unlock:
                return .blue
            }
        }
    }

    private var subtitleText: String {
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
        let wheelMode: LiveActivityWheelMode = switch progress.phase {
        case .inProgress: .filling(startedAt: progress.startedAt, estimatedDuration: 25)
        case .succeeded, .unconfirmed, .failed: .solid
        }

        HStack(spacing: 12) {
            LiveActivityProgressWheel(
                mode: wheelMode,
                symbolName: progress.phase == .failed ? "exclamationmark.triangle.fill" : progress.kind.symbolName,
                tint: accent,
                size: 44,
                iconFont: .headline
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(progress.title)
                    .font(.headline)
                    .fontWeight(.semibold)
                    .contentTransition(.interpolate)
                Text(subtitleText)
                    .font(.caption)
                    .foregroundColor(progress.phase == .failed ? .red : .secondary)
                    .lineLimit(2)
                if state.activityType == .charging,
                   progress.kind != .startCharge,
                   let evStatus = state.status.evStatus,
                   evStatus.charging || evStatus.isWaitingForScheduledCharge {
                    HStack(spacing: 4) {
                        Image(systemName: evStatus.charging ? "bolt.fill" : "powerplug.fill")
                            .font(.caption2)
                            .foregroundColor(evStatus.charging ? chargingColor : .secondary)
                        if evStatus.charging && evStatus.chargeSpeed > 0 {
                            Text("Charging · \(String(format: "%.1f kW", evStatus.chargeSpeed)) · \(Int(evStatus.evRange.percentage))%")
                        } else {
                            Text("Plugged in · \(Int(evStatus.evRange.percentage))%")
                        }
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                }
            }

            Spacer(minLength: 8)

            ZStack(alignment: .trailing) {
                switch progress.phase {
                case .inProgress:
                    Image(systemName: "ellipsis")
                        .font(.headline)
                        .foregroundColor(accent)
                case .succeeded:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.green)
                case .unconfirmed:
                    Image(systemName: "paperplane.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                case .failed:
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.red)
                }
            }
            .frame(minWidth: 32, alignment: .trailing)
        }
    }
}
#endif
