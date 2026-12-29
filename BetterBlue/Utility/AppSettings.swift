//
//  AppSettings.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 8/3/25.
//

import BetterBlueKit
import Foundation
import SwiftUI
import WidgetKit

#if canImport(ActivityKit)
    import ActivityKit
#endif

#if canImport(UserNotifications)
    import UserNotifications
#endif

/// Tint options for the watch complication ring. Lives here (not in
/// CustomColors) because AppSettings is the one file already compiled
/// into BOTH watch targets — the watch app (settings UI) and the
/// complication extension (rendering).
enum WatchComplicationColor: String, CaseIterable, Identifiable {
    case automatic, green, blue, red, orange, yellow, purple, pink, teal

    var id: String { rawValue }

    var displayName: String {
        self == .automatic ? "Automatic" : rawValue.capitalized
    }

    /// `nil` for `.automatic` — no explicit tint, so the ring takes the
    /// watch face's tint like the system complications do.
    var color: Color? {
        switch self {
        case .automatic: nil
        case .green: .green
        case .blue: .blue
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .purple: .purple
        case .pink: .pink
        case .teal: .teal
        }
    }
}

/// How the EV trip screen expresses efficiency. Distance-per-energy
/// (mi/kWh) reads higher-is-better; energy-per-distance (kWh/100 km,
/// Wh/mi) is the common European convention and reads lower-is-better.
enum EfficiencyUnit: String, CaseIterable, Identifiable {
    case milesPerKWh, kilometersPerKWh
    case kWhPer100Miles, kWhPer100Kilometers
    case whPerMile, whPerKilometer

    var id: String { rawValue }

    var abbreviation: String {
        switch self {
        case .milesPerKWh: "mi/kWh"
        case .kilometersPerKWh: "km/kWh"
        case .kWhPer100Miles: "kWh/100 mi"
        case .kWhPer100Kilometers: "kWh/100 km"
        case .whPerMile: "Wh/mi"
        case .whPerKilometer: "Wh/km"
        }
    }

    private var distanceUnit: Distance.Units {
        switch self {
        case .milesPerKWh, .kWhPer100Miles, .whPerMile: .miles
        case .kilometersPerKWh, .kWhPer100Kilometers, .whPerKilometer: .kilometers
        }
    }

    /// What the trip screen showed before this was configurable:
    /// distance-per-kWh in the user's distance unit.
    static func defaultUnit(for distanceUnit: Distance.Units) -> EfficiencyUnit {
        distanceUnit == .miles ? .milesPerKWh : .kilometersPerKWh
    }

    /// `nil` when the divisor is zero (no energy recorded for a
    /// distance-per-energy unit, or no distance for an energy-per-distance
    /// one) — there's no meaningful number to show.
    func value(distance: Distance, energyWh: Int) -> Double? {
        let length = distance.units.convert(distance.length, to: distanceUnit)
        let kWh = Double(energyWh) / 1000.0
        switch self {
        case .milesPerKWh, .kilometersPerKWh:
            return kWh > 0 ? length / kWh : nil
        case .kWhPer100Miles, .kWhPer100Kilometers:
            return length > 0 ? kWh / length * 100 : nil
        case .whPerMile, .whPerKilometer:
            return length > 0 ? Double(energyWh) / length : nil
        }
    }

    func format(distance: Distance, energyWh: Int) -> String {
        guard let value = value(distance: distance, energyWh: energyWh) else {
            return "-- \(abbreviation)"
        }
        // Wh/distance lands in the hundreds, so a decimal is noise there.
        let fractionDigits = (self == .whPerMile || self == .whPerKilometer) ? 0 : 1
        return "\(value.formatted(.number.precision(.fractionLength(fractionDigits)))) \(abbreviation)"
    }
}

/// Vehicle actions runnable from Siri, Shortcuts, Widgets, and Control Center
/// that can individually require device authentication (Face ID / Touch ID / Passcode).
/// Defaults to always allowed (empty set) so existing Shortcuts and controls
/// keep working without reconfiguration.
enum IntentAuthAction: String, CaseIterable, Identifiable, Sendable {
    case unlock
    case lock
    case startClimate
    case stopClimate
    case startCharge
    case stopCharge
    case chargeSettings
    case surroundView
    case statusAndRefresh

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .unlock: "Unlock Vehicle"
        case .lock: "Lock Vehicle"
        case .startClimate: "Start Climate"
        case .stopClimate: "Stop Climate"
        case .startCharge: "Start Charging"
        case .stopCharge: "Stop Charging"
        case .chargeSettings: "Charge Limits & Schedule"
        case .surroundView: "Surround View"
        case .statusAndRefresh: "Status & Refresh"
        }
    }

    var systemImage: String {
        switch self {
        case .unlock: "lock.open.fill"
        case .lock: "lock.fill"
        case .startClimate: "fan.fill"
        case .stopClimate: "fan.slash"
        case .startCharge: "bolt.fill"
        case .stopCharge: "bolt.slash.fill"
        case .chargeSettings: "slider.horizontal.3"
        case .surroundView: "camera.viewfinder"
        case .statusAndRefresh: "arrow.clockwise"
        }
    }

    /// Lowercase phrase used in Face ID / unlock prompts (e.g. "Authenticate to unlock your vehicle").
    var authReason: String {
        switch self {
        case .unlock: "unlock your vehicle"
        case .lock: "lock your vehicle"
        case .startClimate: "start climate control"
        case .stopClimate: "stop climate control"
        case .startCharge: "start charging"
        case .stopCharge: "stop charging"
        case .chargeSettings: "change charging settings"
        case .surroundView: "access surround view"
        case .statusAndRefresh: "check or refresh vehicle status"
        }
    }
}

enum WidgetRefreshInterval: Int, CaseIterable {
    case oneHour = 1
    case twoHours = 2
    case threeHours = 3
    case fourHours = 4
    case sixHours = 6
    case twelveHours = 12

    var displayName: String {
        switch self {
        case .oneHour:
            return "1 hour"
        case .twoHours:
            return "2 hours"
        case .threeHours:
            return "3 hours"
        case .fourHours:
            return "4 hours"
        case .sixHours:
            return "6 hours"
        case .twelveHours:
            return "12 hours"
        }
    }

    var timeInterval: TimeInterval {
        return TimeInterval(rawValue * 3600) // Convert hours to seconds
    }
}

/// Protocol to abstract storage for cross-device sync (iCloud on device, shared file in simulator)
private protocol SyncStore {
    func string(forKey key: String) -> String?
    func setString(_ value: String, forKey key: String)
    func performSync()
}

extension NSUbiquitousKeyValueStore: SyncStore {
    func setString(_ value: String, forKey key: String) {
        set(value as Any, forKey: key)
    }

    func performSync() {
        synchronize()
    }
}

/// Shared plist-backed sync store for simulator (uses /tmp/BetterBlue_Shared/settings.plist)
private final class SimulatorSyncStore: SyncStore {
    private let fileURL: URL

    init() {
        let sharedDir = URL(fileURLWithPath: "/tmp/BetterBlue_Shared", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: sharedDir,
            withIntermediateDirectories: true,
            attributes: nil
        )
        fileURL = sharedDir.appendingPathComponent("settings.plist")
    }

    private func loadDictionary() -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
              let dict = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil
              ) as? [String: String] else {
            return [:]
        }
        return dict
    }

    func string(forKey key: String) -> String? {
        loadDictionary()[key]
    }

    func setString(_ value: String, forKey key: String) {
        var dict = loadDictionary()
        dict[key] = value
        if let data = try? PropertyListSerialization.data(
            fromPropertyList: dict, format: .binary, options: 0
        ) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func performSync() {}
}

@MainActor @Observable
class AppSettings {
    static let shared = AppSettings()

    private let userDefaults = UserDefaults(suiteName: AppIdentifiers.appGroup) ?? .standard
    private let syncStore: SyncStore
    private let isSimulator: Bool
    private var isApplyingExternalSync = false
    private let distanceUnitKey = "DistanceUnit"
    private let temperatureUnitKey = "TemperatureUnit"
    private let efficiencyUnitKey = "EfficiencyUnit"
    private let notificationsEnabledKey = "NotificationsEnabled"
    private let widgetRefreshIntervalKey = "WidgetRefreshInterval"
    private let debugModeEnabledKey = "DebugModeEnabled"
    private let redactMapForScreenshotsKey = "RedactMapForScreenshots"
    private let liveActivitiesEnabledKey = "LiveActivitiesEnabled"
    private let nightlyChargeCheckEnabledKey = "NightlyChargeCheckEnabled"
    private let nightlyChargeCheckMinutesKey = "NightlyChargeCheckMinutes"
    private let intentAuthRequiredActionsKey = "IntentAuthRequiredActions"
    private let shareAnonymousDiagnosticsKey = "ShareAnonymousDiagnostics"
    private let hasConfiguredDiagnosticsKey = "HasConfiguredDiagnostics"

    var preferredDistanceUnit: Distance.Units {
        didSet {
            userDefaults.set(preferredDistanceUnit.rawValue, forKey: distanceUnitKey)
            guard !isApplyingExternalSync else { return }
            syncStore.setString(preferredDistanceUnit.rawValue, forKey: distanceUnitKey)
            syncStore.performSync()
            refreshWidgetsAndLiveActivities()
        }
    }

    var preferredTemperatureUnit: Temperature.Units {
        didSet {
            userDefaults.set(preferredTemperatureUnit.rawValue, forKey: temperatureUnitKey)
            guard !isApplyingExternalSync else { return }
            syncStore.setString(preferredTemperatureUnit.rawValue, forKey: temperatureUnitKey)
            syncStore.performSync()
            refreshWidgetsAndLiveActivities()
        }
    }

    /// The user's explicit efficiency-unit pick; `nil` until they make
    /// one, so the default keeps following their distance unit.
    private var efficiencyUnitChoice: EfficiencyUnit? {
        didSet {
            guard let efficiencyUnitChoice else { return }
            userDefaults.set(efficiencyUnitChoice.rawValue, forKey: efficiencyUnitKey)
            guard !isApplyingExternalSync else { return }
            syncStore.setString(efficiencyUnitChoice.rawValue, forKey: efficiencyUnitKey)
            syncStore.performSync()
        }
    }

    /// Unit for EV trip efficiency. Only the main app's trip screen
    /// shows it, so unlike the other units there's nothing to reload.
    var preferredEfficiencyUnit: EfficiencyUnit {
        get { efficiencyUnitChoice ?? .defaultUnit(for: preferredDistanceUnit) }
        set { efficiencyUnitChoice = newValue }
    }

    // MARK: - Live cross-process reads
    //
    // `AppSettings.shared` is a process-lifetime singleton — its
    // stored properties are populated ONCE at first access and
    // never re-read from UserDefaults. That's fine for the main
    // app (any change goes through `didSet` in the same process)
    // but breaks widget / Live Activity / App Intent extensions:
    // those run in a separate process that iOS keeps alive across
    // multiple timeline reloads, so their in-memory copy of
    // `preferredDistanceUnit` stays at whatever it was when the
    // extension process first launched. Even after the main app
    // wrote the new value to App Group UserDefaults, the widget
    // process's singleton kept returning the old one.
    //
    // The two `live*` accessors below skip the singleton and read
    // App Group UserDefaults directly each time, so extensions
    // always reflect the latest setting on their next reload.

    nonisolated private static let appGroupSuiteName = AppIdentifiers.appGroup
    nonisolated private static let distanceUnitKey = "DistanceUnit"
    nonisolated private static let temperatureUnitKey = "TemperatureUnit"
    nonisolated private static let widgetRefreshIntervalKey = "WidgetRefreshInterval"
    nonisolated private static let shareAnonymousDiagnosticsLiveKey = "ShareAnonymousDiagnostics"

    nonisolated static func liveShareAnonymousDiagnostics() -> Bool {
        let defaults = UserDefaults(suiteName: appGroupSuiteName) ?? .standard
        return defaults.bool(forKey: shareAnonymousDiagnosticsLiveKey)
    }
    nonisolated private static let notificationsEnabledKey = "NotificationsEnabled"
    nonisolated private static let debugModeEnabledKey = "DebugModeEnabled"
    nonisolated private static let liveActivitiesEnabledKey = "LiveActivitiesEnabled"
    nonisolated private static let intentAuthRequiredActionsKey = "IntentAuthRequiredActions"

    nonisolated static func liveRequiresIntentAuthentication(for action: IntentAuthAction) -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupSuiteName),
              let rawList = defaults.stringArray(forKey: intentAuthRequiredActionsKey) else {
            return false
        }
        return rawList.contains(action.rawValue)
    }

    nonisolated static func liveNotificationsEnabled() -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupSuiteName) else { return false }
        return defaults.bool(forKey: notificationsEnabledKey)
    }

    nonisolated static func liveDebugModeEnabled() -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupSuiteName) else { return false }
        return defaults.bool(forKey: debugModeEnabledKey)
    }

    nonisolated static func liveLiveActivitiesEnabled() -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupSuiteName) else { return true }
        return defaults.object(forKey: liveActivitiesEnabledKey) != nil
            ? defaults.bool(forKey: liveActivitiesEnabledKey)
            : true
    }

    // `nonisolated` because UserDefaults reads are thread-safe and
    // these callers (widget timeline provider, intent perform
    // methods) are explicitly NOT on the main actor. The enclosing
    // type is @MainActor for the Observable property storage.
    nonisolated static func liveDistanceUnit() -> Distance.Units {
        if let defaults = UserDefaults(suiteName: appGroupSuiteName),
           let raw = defaults.string(forKey: distanceUnitKey),
           let unit = Distance.Units(rawValue: raw) {
            return unit
        }
        #if !targetEnvironment(simulator)
        if let raw = NSUbiquitousKeyValueStore.default.string(forKey: distanceUnitKey),
           let unit = Distance.Units(rawValue: raw) {
            return unit
        }
        #endif
        return .miles
    }

    nonisolated static func liveTemperatureUnit() -> Temperature.Units {
        if let defaults = UserDefaults(suiteName: appGroupSuiteName),
           let raw = defaults.string(forKey: temperatureUnitKey),
           let unit = Temperature.Units(rawValue: raw) {
            return unit
        }
        #if !targetEnvironment(simulator)
        if let raw = NSUbiquitousKeyValueStore.default.string(forKey: temperatureUnitKey),
           let unit = Temperature.Units(rawValue: raw) {
            return unit
        }
        #endif
        return .fahrenheit
    }

    nonisolated static func liveWidgetRefreshInterval() -> WidgetRefreshInterval {
        guard let defaults = UserDefaults(suiteName: appGroupSuiteName),
              defaults.object(forKey: widgetRefreshIntervalKey) != nil,
              let interval = WidgetRefreshInterval(rawValue: defaults.integer(forKey: widgetRefreshIntervalKey)) else {
            return .fourHours
        }
        return interval
    }

    nonisolated private static let watchComplicationVINKey = "WatchComplicationVIN"
    nonisolated private static let watchComplicationColorKey = "WatchComplicationColor"

    /// VIN the watch complication shows; nil/absent = first visible
    /// vehicle. Live read — the complication runs in its own process.
    nonisolated static func liveWatchComplicationVIN() -> String? {
        guard let defaults = UserDefaults(suiteName: appGroupSuiteName),
              let vin = defaults.string(forKey: watchComplicationVINKey),
              !vin.isEmpty else {
            return nil
        }
        return vin
    }

    nonisolated static func liveWatchComplicationColor() -> WatchComplicationColor {
        guard let defaults = UserDefaults(suiteName: appGroupSuiteName),
              let raw = defaults.string(forKey: watchComplicationColorKey),
              let color = WatchComplicationColor(rawValue: raw) else {
            return .automatic
        }
        return color
    }

    /// Which vehicle the watch complication tracks (VIN; nil = first
    /// visible vehicle). Watch-local: written by the watch app's
    /// settings into the watch's own app-group defaults — deliberately
    /// NOT synced across devices, since it only means anything to the
    /// complication on this watch.
    var watchComplicationVIN: String? {
        didSet {
            userDefaults.set(watchComplicationVIN, forKey: Self.watchComplicationVINKey)
            refreshWidgetsAndLiveActivities()
        }
    }

    var watchComplicationColor: WatchComplicationColor {
        didSet {
            userDefaults.set(watchComplicationColor.rawValue, forKey: Self.watchComplicationColorKey)
            refreshWidgetsAndLiveActivities()
        }
    }

    var notificationsEnabled: Bool {
        didSet {
            userDefaults.set(notificationsEnabled, forKey: notificationsEnabledKey)
            if notificationsEnabled {
                #if canImport(UserNotifications)
                    Task {
                        await requestNotificationPermission()
                    }
                #endif
            }
        }
    }

    var widgetRefreshInterval: WidgetRefreshInterval {
        didSet {
            userDefaults.set(widgetRefreshInterval.rawValue, forKey: Self.widgetRefreshIntervalKey)
            // Reschedule existing widget timelines so the new interval takes
            // effect immediately rather than waiting for the old timeline to
            // expire (BetterBlue#137).
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    var debugModeEnabled: Bool {
        didSet {
            userDefaults.set(debugModeEnabled, forKey: debugModeEnabledKey)
        }
    }

    /// Blurs the map background so users can share screenshots without revealing
    /// where their vehicle is parked.
    var redactMapForScreenshots: Bool {
        didSet {
            userDefaults.set(redactMapForScreenshots, forKey: redactMapForScreenshotsKey)
        }
    }

    var liveActivitiesEnabled: Bool {
        didSet {
            userDefaults.set(liveActivitiesEnabled, forKey: liveActivitiesEnabledKey)
        }
    }

    /// Check each night whether an EV has started charging and, if so,
    /// start its Live Activity — without the app having to be opened.
    var nightlyChargeCheckEnabled: Bool {
        didSet {
            userDefaults.set(nightlyChargeCheckEnabled, forKey: nightlyChargeCheckEnabledKey)
        }
    }

    /// The nightly check's time in minutes after midnight, or nil to run
    /// 5 minutes after the first EV's off-peak start.
    var nightlyChargeCheckMinutes: Int? {
        didSet {
            if let nightlyChargeCheckMinutes {
                userDefaults.set(nightlyChargeCheckMinutes, forKey: nightlyChargeCheckMinutesKey)
            } else {
                userDefaults.removeObject(forKey: nightlyChargeCheckMinutesKey)
            }
        }
    }

    /// Opt-in anonymous API health diagnostics (brand, region, operation,
    /// success/error counts). Defaults to `false` so existing installs never
    /// opt in silently; new onboarding accounts present a toggle defaulted ON.
    var shareAnonymousDiagnostics: Bool {
        didSet {
            userDefaults.set(shareAnonymousDiagnostics, forKey: shareAnonymousDiagnosticsKey)
            if !hasConfiguredDiagnostics {
                hasConfiguredDiagnostics = true
            }
            if !shareAnonymousDiagnostics {
                Task(priority: .utility) {
                    await AppTelemetry.shared.clearBuffer()
                }
            }
        }
    }

    /// Whether the user has explicitly set their diagnostics preference
    /// (via onboarding or Settings).
    var hasConfiguredDiagnostics: Bool {
        didSet {
            userDefaults.set(hasConfiguredDiagnostics, forKey: hasConfiguredDiagnosticsKey)
        }
    }

    func applyDiagnosticsConsent(_ enabled: Bool) {
        hasConfiguredDiagnostics = true
        shareAnonymousDiagnostics = enabled
    }

    /// Actions that require device authentication (Face ID / Touch ID / Passcode)
    /// when invoked from Siri, Shortcuts, Widgets, or Control Center.
    /// Empty by default (always allow).
    var intentAuthRequiredActions: Set<IntentAuthAction> {
        didSet {
            let sorted = intentAuthRequiredActions.map(\.rawValue).sorted()
            userDefaults.set(sorted, forKey: intentAuthRequiredActionsKey)
            guard !isApplyingExternalSync else { return }
            syncStore.setString(sorted.joined(separator: ","), forKey: intentAuthRequiredActionsKey)
            syncStore.performSync()
        }
    }

    func requiresIntentAuthentication(for action: IntentAuthAction) -> Bool {
        intentAuthRequiredActions.contains(action)
    }

    func setRequiresIntentAuthentication(_ required: Bool, for action: IntentAuthAction) {
        if required {
            intentAuthRequiredActions.insert(action)
        } else {
            intentAuthRequiredActions.remove(action)
        }
    }

    var allIntentsRequireAuthentication: Bool {
        intentAuthRequiredActions.count == IntentAuthAction.allCases.count
    }

    func setAllIntentsRequireAuthentication(_ required: Bool) {
        intentAuthRequiredActions = required ? Set(IntentAuthAction.allCases) : []
    }

    private nonisolated static func parseIntentAuthActions(from rawCSV: String) -> Set<IntentAuthAction> {
        guard !rawCSV.isEmpty else { return [] }
        return Set(rawCSV.split(separator: ",").compactMap { IntentAuthAction(rawValue: String($0)) })
    }

    private init() {
        #if targetEnvironment(simulator)
            isSimulator = true
            syncStore = SimulatorSyncStore()
        #else
            isSimulator = false
            syncStore = NSUbiquitousKeyValueStore.default
        #endif

        // Read App Group UserDefaults FIRST, iCloud second. The
        // widget extension is a separate process from the main app,
        // and `NSUbiquitousKeyValueStore` keeps its own per-process
        // local cache that lags behind the main app's writes until
        // iCloud delivers a change notification. App Group
        // UserDefaults, by contrast, is shared synchronously across
        // processes on the same device — writes from the main app
        // are immediately visible to the widget. iCloud remains the
        // cross-device source (picked up below in `handleiCloudChange`),
        // but UserDefaults is the source of truth for "what this
        // device's main app last saved."
        let savedDistanceUnit = userDefaults.string(forKey: distanceUnitKey)
            ?? UserDefaults.standard.string(forKey: distanceUnitKey)
            ?? syncStore.string(forKey: distanceUnitKey)
            ?? Distance.Units.miles.rawValue
        let resolvedDistanceUnit = Distance.Units(rawValue: savedDistanceUnit) ?? .miles
        preferredDistanceUnit = resolvedDistanceUnit
        if userDefaults.string(forKey: distanceUnitKey) == nil {
            userDefaults.set(resolvedDistanceUnit.rawValue, forKey: distanceUnitKey)
        }

        let savedTemperatureUnit = userDefaults.string(forKey: temperatureUnitKey)
            ?? UserDefaults.standard.string(forKey: temperatureUnitKey)
            ?? syncStore.string(forKey: temperatureUnitKey)
            ?? Temperature.Units.fahrenheit.rawValue
        let resolvedTemperatureUnit = Temperature.Units(rawValue: savedTemperatureUnit) ?? .fahrenheit
        preferredTemperatureUnit = resolvedTemperatureUnit
        if userDefaults.string(forKey: temperatureUnitKey) == nil {
            userDefaults.set(resolvedTemperatureUnit.rawValue, forKey: temperatureUnitKey)
        }

        let resolvedEfficiencyUnit = (userDefaults.string(forKey: efficiencyUnitKey)
            ?? syncStore.string(forKey: efficiencyUnitKey))
            .flatMap(EfficiencyUnit.init(rawValue:))
        efficiencyUnitChoice = resolvedEfficiencyUnit
        if userDefaults.string(forKey: efficiencyUnitKey) == nil, let resolvedEfficiencyUnit {
            userDefaults.set(resolvedEfficiencyUnit.rawValue, forKey: efficiencyUnitKey)
        }

        notificationsEnabled = userDefaults.bool(forKey: notificationsEnabledKey)

        let savedRefreshInterval = userDefaults.integer(forKey: widgetRefreshIntervalKey)
        widgetRefreshInterval = WidgetRefreshInterval(rawValue: savedRefreshInterval) ?? .fourHours

        let savedComplicationVIN = userDefaults.string(forKey: Self.watchComplicationVINKey)
        watchComplicationVIN = (savedComplicationVIN?.isEmpty ?? true) ? nil : savedComplicationVIN
        watchComplicationColor = WatchComplicationColor(
            rawValue: userDefaults.string(forKey: Self.watchComplicationColorKey) ?? ""
        ) ?? .automatic

        if userDefaults.object(forKey: debugModeEnabledKey) == nil {
            #if DEBUG
                debugModeEnabled = true
            #else
                debugModeEnabled = false
            #endif
        } else {
            debugModeEnabled = userDefaults.bool(forKey: debugModeEnabledKey)
        }

        redactMapForScreenshots = userDefaults.bool(forKey: redactMapForScreenshotsKey)

        // Live Activities is a beta feature, disabled by default
        liveActivitiesEnabled = userDefaults.bool(forKey: liveActivitiesEnabledKey)
        nightlyChargeCheckEnabled = userDefaults.bool(forKey: nightlyChargeCheckEnabledKey)
        nightlyChargeCheckMinutes = userDefaults.object(forKey: nightlyChargeCheckMinutesKey) as? Int
        hasConfiguredDiagnostics = userDefaults.bool(forKey: hasConfiguredDiagnosticsKey)
        shareAnonymousDiagnostics = userDefaults.bool(forKey: shareAnonymousDiagnosticsKey)

        if let storedActions = userDefaults.stringArray(forKey: intentAuthRequiredActionsKey) {
            intentAuthRequiredActions = Set(storedActions.compactMap(IntentAuthAction.init(rawValue:)))
        } else if let syncedCSV = syncStore.string(forKey: intentAuthRequiredActionsKey) {
            let parsed = Self.parseIntentAuthActions(from: syncedCSV)
            intentAuthRequiredActions = parsed
            userDefaults.set(parsed.map(\.rawValue).sorted(), forKey: intentAuthRequiredActionsKey)
        } else {
            intentAuthRequiredActions = []
        }

        // Start sync store and listen for changes from other devices
        syncStore.performSync()

        #if !targetEnvironment(simulator)
            // Only set up iCloud observer on real devices
            NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: NSUbiquitousKeyValueStore.default,
                queue: .main
            ) { [weak self] notification in
                // Extract values from notification before async boundary
                guard let self,
                      let userInfo = notification.userInfo,
                      let changeReason = userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int,
                      let changedKeys = userInfo[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] else {
                    return
                }
                Task { @MainActor [self] in
                    self.handleiCloudChange(changeReason: changeReason, changedKeys: changedKeys)
                }
            }
        #endif
    }

    private func handleiCloudChange(changeReason: Int, changedKeys: [String]) {
        BBLogger.info(.app, "iCloud settings changed externally (reason: \(changeReason)): \(changedKeys)")

        // Update stored properties & App Group UserDefaults without writing
        // back to iCloud KVS, and refresh widgets/Live Activities once.
        isApplyingExternalSync = true
        defer { isApplyingExternalSync = false }

        var needsWidgetReload = false

        if changedKeys.contains(distanceUnitKey),
           let value = syncStore.string(forKey: distanceUnitKey),
           let unit = Distance.Units(rawValue: value),
           unit != preferredDistanceUnit {
            preferredDistanceUnit = unit
            needsWidgetReload = true
        }

        if changedKeys.contains(temperatureUnitKey),
           let value = syncStore.string(forKey: temperatureUnitKey),
           let unit = Temperature.Units(rawValue: value),
           unit != preferredTemperatureUnit {
            preferredTemperatureUnit = unit
            needsWidgetReload = true
        }

        if changedKeys.contains(efficiencyUnitKey),
           let value = syncStore.string(forKey: efficiencyUnitKey),
           let unit = EfficiencyUnit(rawValue: value),
           unit != efficiencyUnitChoice {
            efficiencyUnitChoice = unit
        }

        if changedKeys.contains(intentAuthRequiredActionsKey),
           let csv = syncStore.string(forKey: intentAuthRequiredActionsKey) {
            let parsed = Self.parseIntentAuthActions(from: csv)
            if parsed != intentAuthRequiredActions {
                intentAuthRequiredActions = parsed
            }
        }

        if needsWidgetReload {
            refreshWidgetsAndLiveActivities()
        }
    }

    private func requestNotificationPermission() async {
        #if canImport(UserNotifications)
            do {
                let granted = try await UNUserNotificationCenter.current()
                    .requestAuthorization(options: [.alert, .sound, .badge])
                if granted {
                    BBLogger.info(.push, "Notifications: Permission granted")
                } else {
                    BBLogger.warning(.push, "Notifications: Permission denied")
                    await MainActor.run {
                        notificationsEnabled = false
                    }
                }
            } catch {
                BBLogger.error(.push, "Notifications: Permission request failed: \(error)")
                await MainActor.run {
                    notificationsEnabled = false
                }
            }
        #endif
    }

    private func refreshWidgetsAndLiveActivities() {
        
        // Refresh all widgets to pick up the new unit settings
        BBLogger.info(.app, "Refreshing widget and live activities")
        WidgetCenter.shared.reloadAllTimelines()

        // Refresh all live activities to pick up the new unit settings
        #if canImport(ActivityKit)
            Task { @MainActor in
                for activity in Activity<VehicleActivityAttributes>.activities {
                    // Units only: the status is no fresher than before.
                    await activity.update(activity.content)
                }
            }
        #endif
    }
}
