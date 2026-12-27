//
//  SettingsView.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 7/14/25.
//

import BetterBlueKit
import SwiftData
import SwiftUI
import UIKit
import WidgetKit

extension Bundle {
    var releaseVersionNumber: String? {
        return infoDictionary?["CFBundleShortVersionString"] as? String
    }

    var buildVersionNumber: String? {
        return infoDictionary?["CFBundleVersion"] as? String
    }
}

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var accounts: [BBAccount]
    @Query(
        filter: #Predicate<BBVehicle> { $0.isHidden == false },
        sort: \BBVehicle.sortOrder,
    ) private var displayedVehicles: [BBVehicle]
    @Environment(\.dismiss) private var dismiss
    @State private var appSettings = AppSettings.shared

    // Debug functionality - only in debug builds
    @State private var showingClearDataAlert = false
    @State private var clearDataResult: String?
    #if DEBUG
    @State private var isInitializingCloudKitSchema = false
    @State private var cloudKitSchemaResult: String?
    #endif
    @State private var showingLiveActivitiesInfo = false
    @State private var showingExportSheet = false
    @State private var showingDiagnosticsInfo = false
    @State private var selfHostedRefreshTick = 0

    // MARK: - Nightly charge check

    private var showsNightlyChargeCheck: Bool {
        appSettings.liveActivitiesEnabled
            && displayedVehicles.contains { $0.fuelType.hasElectricCapability }
    }

    /// The check time as a date for the picker; picking one makes it the
    /// user's own time instead of the schedule-derived default.
    private var nightlyCheckTimeBinding: Binding<Date> {
        Binding(
            get: {
                LiveActivityManager.nightlyCheckTime(for: displayedVehicles).date(on: Date()) ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                appSettings.nightlyChargeCheckMinutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            }
        )
    }

    private var nightlyCheckFooter: String {
        let explanation = "Each night at this time, BetterBlue checks whether your EV has started charging "
            + "and, if it has, starts its Live Activity — no need to open the app."
        if appSettings.nightlyChargeCheckMinutes == nil,
           let fallback = LiveActivityManager.defaultNightlyCheckTime(for: displayedVehicles) {
            return explanation + " Set to 5 minutes after \(fallback.vehicleName)'s "
                + "\(fallback.offPeakStart.localizedString) off-peak start."
        }
        return explanation
    }

    private func syncNightlyCheck() {
        Task { await LiveActivityManager.shared.syncNightlyCheck() }
    }

    private var intentAuthSummary: String {
        let count = appSettings.intentAuthRequiredActions.count
        if count == 0 { return "Off" }
        if count == IntentAuthAction.allCases.count { return "All" }
        return "\(count) of \(IntentAuthAction.allCases.count)"
    }

    var body: some View {
        NavigationView {
            List {
                // Vehicles section for display management
                let allVehicles = displayedVehicles
                if !allVehicles.isEmpty {
                    Section {
                        ForEach(displayedVehicles, id: \.id) { bbVehicle in
                            NavigationLink(destination: VehicleInfoView(
                                bbVehicle: bbVehicle,
                            )) {
                                VStack(alignment: .leading) {
                                    Text(bbVehicle.displayName)
                                        .font(.headline)
                                    Text("VIN: \(bbVehicle.vin)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .onMove(perform: moveVehicles)
                        .onDelete(perform: hideVehicles)
                    } header: {
                        Text("Vehicles")
                    }
                }

                Section {
                    ForEach(accounts) { account in
                        NavigationLink(destination: AccountInfoView(
                            account: account,
                        )) {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(account.username)
                                        .font(.headline)
                                    Text(account.brandEnum.displayName)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                Spacer()

                                let _ = selfHostedRefreshTick
                                if let activeServerURL = account.activeSelfHostedServerURL {
                                    if SelfHostedConfig.isUpdateAvailable(for: activeServerURL) {
                                        VStack(alignment: .trailing, spacing: 2) {
                                            Text("Self-Hosted")
                                                .font(.caption)
                                                .foregroundStyle(.green)
                                            HStack(spacing: 3) {
                                                Image(systemName: "arrow.down.circle.fill")
                                                Text("Server Update")
                                            }
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.orange)
                                        }
                                    } else {
                                        Text("Self-Hosted")
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                    }
                                } else if account.needsSelfHostedPairingOnThisDevice {
                                    Text("Pair Needed")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    .onDelete(perform: deleteAccounts)
                } header: {
                    HStack {
                        Text("Accounts")
                        Spacer()
                        NavigationLink {
                            AddAccountView()
                        } label: {
                            Text("Add Account")
                                .expandedTapTarget()
                        }
                        .font(.caption)
                        .foregroundColor(.blue)
                    }
                }

                Section {
                    Picker("Refresh Interval", selection: $appSettings.widgetRefreshInterval) {
                        ForEach(WidgetRefreshInterval.allCases, id: \.rawValue) { interval in
                            Text(interval.displayName).tag(interval)
                        }
                    }
                    Toggle("Widget Notifications", isOn: $appSettings.notificationsEnabled)
                    NavigationLink {
                        IntentAuthenticationSettingsView()
                    } label: {
                        HStack {
                            Text("Action Authentication")
                            Spacer()
                            Text(intentAuthSummary)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $appSettings.liveActivitiesEnabled) {
                        HStack(spacing: 6) {
                            Text("Live Activities")
                            Button {
                                showingLiveActivitiesInfo = true
                            } label: {
                                Text("Beta")
                                    .font(.caption2)
                                    .fontWeight(.bold)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.blue)
                                    .foregroundColor(.white)
                                    .clipShape(Capsule())
                                    .expandedTapTarget()
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if showsNightlyChargeCheck {
                        Toggle("Start When Charging Begins", isOn: $appSettings.nightlyChargeCheckEnabled)
                        if appSettings.nightlyChargeCheckEnabled {
                            DatePicker(
                                "Check At",
                                selection: nightlyCheckTimeBinding,
                                displayedComponents: .hourAndMinute
                            )
                            if appSettings.nightlyChargeCheckMinutes != nil,
                               LiveActivityManager.defaultNightlyCheckTime(for: displayedVehicles) != nil {
                                Button("Use Charging Schedule Time") {
                                    appSettings.nightlyChargeCheckMinutes = nil
                                }
                            }
                        }
                    }
                } header: {
                    Text("Widget Settings")
                } footer: {
                    if showsNightlyChargeCheck, appSettings.nightlyChargeCheckEnabled {
                        Text(nightlyCheckFooter)
                    }
                }
                .onChange(of: appSettings.liveActivitiesEnabled) { syncNightlyCheck() }
                .onChange(of: appSettings.nightlyChargeCheckEnabled) { syncNightlyCheck() }
                .onChange(of: appSettings.nightlyChargeCheckMinutes) { syncNightlyCheck() }

                Section {
                    Picker("Distance Unit", selection: $appSettings.preferredDistanceUnit) {
                        ForEach(Distance.Units.allCases) { unit in
                            Text(unit.displayName).tag(unit)
                        }
                    }

                    Picker("Temperature Unit", selection: $appSettings.preferredTemperatureUnit) {
                        ForEach(Temperature.Units.allCases) { unit in
                            Text(unit.displayName).tag(unit)
                        }
                    }

                    // Only the EV trip screen uses it, so hide it from
                    // gas-only garages.
                    if displayedVehicles.contains(where: { $0.fuelType.hasElectricCapability }) {
                        Picker("Efficiency Unit", selection: $appSettings.preferredEfficiencyUnit) {
                            ForEach(EfficiencyUnit.allCases) { unit in
                                Text(unit.abbreviation).tag(unit)
                            }
                        }
                    }
                } header: {
                    Text("Units")
                }

                Section {
                    NavigationLink {
                        RegionalStatusView()
                    } label: {
                        Label("Regional Service Status", systemImage: "waveform.path.ecg")
                    }

                    Toggle("Share Anonymous Diagnostics", isOn: $appSettings.shareAnonymousDiagnostics)

                    Button {
                        showingDiagnosticsInfo = true
                    } label: {
                        HStack {
                            Text("About Diagnostics & Pending Data")
                            Spacer()
                            Image(systemName: "info.circle")
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Privacy & Community Status")
                } footer: {
                    Text(
                        "Anonymous diagnostics send only brand, region, and operation success/error counts—never your VIN, account, or location. Every upload is visible in HTTP Logs."
                    )
                }

                Section {
                    Toggle("Debug Mode", isOn: $appSettings.debugModeEnabled)

                    Toggle(isOn: $appSettings.redactMapForScreenshots) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Redact Map for Screenshots")
                            Text("Blurs the map background to hide your vehicle's location")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if appSettings.debugModeEnabled {
                        #if DEBUG
                            NavigationLink("Map Centering Debug") {
                                MapCenteringDebugView()
                            }
                        #endif

                        NavigationLink("HTTP Logs") {
                            HTTPLogView()
                        }

                        NavigationLink("Sync Diagnostics") {
                            DiagnosticInfoView()
                        }

                        #if DEBUG
                            NavigationLink("Live Activity Simulator") {
                                LiveActivitySimulatorView()
                            }

                            NavigationLink("Widget Status") {
                                WidgetStatusDebugView()
                            }

                            Button {
                                runCloudKitSchemaInit()
                            } label: {
                                HStack {
                                    Text("Initialize CloudKit Schema")
                                    if isInitializingCloudKitSchema {
                                        Spacer()
                                        ProgressView()
                                    }
                                }
                            }
                            .disabled(isInitializingCloudKitSchema)

                            if let schemaResult = cloudKitSchemaResult {
                                Text(schemaResult)
                                    .font(.caption)
                                    .foregroundColor(schemaResult.hasPrefix("Error") ? .red : .green)
                            }
                        #endif
                    }

                    Button("Clear All Data") {
                        showingClearDataAlert = true
                    }
                    .foregroundColor(.red)

                    if let result = clearDataResult {
                        Text(result)
                            .font(.caption)
                            .foregroundColor(result.contains("Error") ? .red : .green)
                    }

                    Button("Export Debug Data") {
                        showingExportSheet = true
                    }

                    // Outside debug mode on purpose: it's how a tester whose
                    // app froze and was killed — no crash log for TestFlight
                    // to attach — can still send the hang's call stack.
                    let systemReports = SystemDiagnostics.shared.reportURLs
                    if !systemReports.isEmpty {
                        ShareLink(items: systemReports) {
                            Text("Share Crash & Hang Reports (\(systemReports.count))")
                        }
                    }
                } header: {
                    Text("Debug Settings")
                }

                Section {
                    // Walk-away-lock Shortcuts guide hidden until the packaged
                    // shortcut is ready to distribute.
                    // NavigationLink(destination: WalkAwayLockGuideView()) {
                    //     Label("Walk-Away Lock", systemImage: "car.side.lock")
                    // }
                    NavigationLink(destination: TroubleshootingView()) {
                        Label("Troubleshooting", systemImage: "questionmark.circle")
                    }
                } header: {
                    Text("Help")
                }

                // About section with version and GitHub links
                Section {
                    if let version = Bundle.main.releaseVersionNumber, let build = Bundle.main.buildVersionNumber {
                        HStack {
                            Label("Version Number", systemImage: "calendar")
                            Spacer()
                            Text(version)
                        }
                        HStack {
                            Label("Build Number", systemImage: "swift")
                            Spacer()
                            Text(build)
                        }
                    }

                    Link(destination: URL(string: "https://github.com/schmidtwmark/BetterBlue")!) {
                        Label("App Source Code", systemImage: "location.app")
                    }

                    Link(destination: URL(string: "https://github.com/schmidtwmark/BetterBlueKit")!) {
                        Label("Client Source Code", systemImage: "apple.terminal")
                    }
                } header: {
                    Text("About")
                }

                Section {
                    Link(destination: URL(string: "https://apps.apple.com/qa/developer/mark-schmidt/id1502505700")!) {
                        Label("My Other Apps", systemImage: "storefront")
                    }
                } header: {
                    Text("Shameless Self Promotion")
                } footer: {
                    let link = "[Mark Schmidt](https://markschmidt.io)"
                    if let mailLink = try? AttributedString(markdown: "Created by \(link)") {
                        Text(mailLink)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .task {
                let serverURLs = accounts.compactMap(\.activeSelfHostedServerURL)
                await SelfHostedClient.refreshServerUpdateStatus(for: serverURLs)
                selfHostedRefreshTick += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .selfHostedConfigChanged)) { _ in
                selfHostedRefreshTick += 1
            }
        }
        .alert("Clear All Data", isPresented: $showingClearDataAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All", role: .destructive) {
                clearAllData()
            }
        } message: {
            Text(
                "This will permanently delete all accounts, vehicles, debug " +
                    "configurations, and other app data. This action cannot be undone.",
            )
        }
        .sheet(isPresented: $showingLiveActivitiesInfo) {
            LiveActivitiesInfoSheet()
        }
        .sheet(isPresented: $showingExportSheet) {
            DebugExportSheet(accounts: accounts, appSettings: appSettings, modelContext: modelContext)
        }
        .sheet(isPresented: $showingDiagnosticsInfo) {
            DiagnosticsInfoSheet()
        }
    }

    private func deleteAccounts(offsets: IndexSet) {
        for index in offsets {
            BBAccount.removeAccount(accounts[index], modelContext: modelContext)
        }
    }

    private func getSortedVehiclesForSettings() -> [BBVehicle] {
        displayedVehicles
    }

    private func moveVehicles(from source: IndexSet, to destination: Int) {
        var vehicles = Array(displayedVehicles)
        vehicles.move(fromOffsets: source, toOffset: destination)

        // Update sort orders based on new positions
        for (index, vehicle) in vehicles.enumerated() {
            vehicle.sortOrder = index
        }

        do {
            try modelContext.save()
        } catch {
            BBLogger.error(.app, "SettingsView: Failed to update vehicle order: \(error)")
        }
    }

    private func hideVehicles(offsets: IndexSet) {
        for index in offsets {
            let bbVehicle = displayedVehicles[index]
            bbVehicle.isHidden = true
            do {
                try modelContext.save()
            } catch {
                BBLogger.error(.app, "SettingsView: Failed to hide vehicle: \(error)")
            }
        }
    }

    #if DEBUG
    private func runCloudKitSchemaInit() {
        isInitializingCloudKitSchema = true
        cloudKitSchemaResult = nil
        Task {
            do {
                try await initializeCloudKitDevelopmentSchema()
                await MainActor.run {
                    isInitializingCloudKitSchema = false
                    cloudKitSchemaResult =
                        "Development schema initialized. Open CloudKit Console → Deploy Schema Changes to push to Production."
                }
            } catch {
                await MainActor.run {
                    isInitializingCloudKitSchema = false
                    cloudKitSchemaResult = "Error: \(error.localizedDescription)"
                }
            }
        }
    }
    #endif

    private func clearAllData() {
        do {
            // Delete all BBAccounts (which should cascade delete their vehicles due to .cascade relationship)
            try modelContext.delete(model: BBAccount.self)

            // Delete any orphaned BBVehicles that might still exist
            try modelContext.delete(model: BBVehicle.self)

            // Delete any orphaned climate presets
            try modelContext.delete(model: ClimatePreset.self)

            // Delete any HTTP logs
            try modelContext.delete(model: BBHTTPLog.self)

            try modelContext.save()

            clearDataResult = "✅ All data cleared successfully"
            BBLogger.info(.app, "SettingsView: Successfully cleared all SwiftData storage")

            // Clear the result message after 3 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                clearDataResult = nil
            }
        } catch {
            clearDataResult = "❌ Error: \(error.localizedDescription)"
            BBLogger.error(.app, "SettingsView: Failed to clear data: \(error)")

            // Clear the error message after 5 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                clearDataResult = nil
            }
        }
    }

}

// `DebugExportData` and its supporting Codable types live in
// `BetterBlue/Utility/DebugExport.swift` so the error-detail share
// button produces the same payload as Settings → Export Debug Data.

// MARK: - Debug Export Sheet

private enum ExportMode: String, CaseIterable {
    case redacted = "Redacted"
    case raw = "Unredacted"
}

private struct DebugExportSheet: View {
    let accounts: [BBAccount]
    let appSettings: AppSettings
    let modelContext: ModelContext

    @Environment(\.dismiss) private var dismiss
    @State private var exportData: DebugExportData?
    @State private var showingShareSheet = false
    @State private var exportMode: ExportMode = .redacted

    private var displayedContent: String {
        guard let data = exportData else { return "" }
        return exportMode == .redacted ? data.redacted : data.raw
    }

    var body: some View {
        NavigationView {
            Group {
                if exportData == nil {
                    VStack(spacing: 16) {
                        ProgressView()
                            .scaleEffect(1.5)
                        Text("Generating export...")
                            .foregroundColor(.secondary)
                    }
                } else {
                    ScrollView {
                        Text(displayedContent)
                            .font(.system(.caption, design: .monospaced))
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Debug Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                }
                if exportData != nil {
                    ToolbarItem(placement: .principal) {
                        Picker("Export Mode", selection: $exportMode) {
                            ForEach(ExportMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            showingShareSheet = true
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
            .sheet(isPresented: $showingShareSheet) {
                ShareSheet(activityItems: [displayedContent])
            }
            .task {
                exportData = await DebugExportData.generate(
                    accounts: accounts,
                    appSettings: appSettings,
                    modelContext: modelContext
                )
            }
        }
    }
}

// MARK: - Live Activities Info Sheet

private struct LiveActivitiesInfoSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Header
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Live Activities", systemImage: "bolt.fill")
                            .font(.title2)
                            .fontWeight(.bold)
                        Text("Beta Feature")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }

                    Divider()

                    // What it does
                    VStack(alignment: .leading, spacing: 8) {
                        Text("What it does")
                            .font(.headline)
                        Text(
                            "When enabled, BetterBlue will display a Live Activity on your " +
                            "Lock Screen and Dynamic Island while your vehicle is charging. " +
                            "The Live Activity shows real-time charging progress without " +
                            "needing to open the app."
                        )
                        .foregroundColor(.secondary)
                    }

                    // How it works
                    VStack(alignment: .leading, spacing: 8) {
                        Text("How it works")
                            .font(.headline)
                        Text(
                            "To keep the Live Activity updated, BetterBlue registers your " +
                            "device with a lightweight backend service that periodically " +
                            "sends silent push notifications to wake the app and refresh " +
                            "the charging status."
                        )
                        .foregroundColor(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Why Beta?").font(.headline)
                        Text(
                            "Live Activities are considered a Beta feature for now. " +
                            "Supporting push notifications in this way requires paying for " +
                            "cloud server time. If this feature ends up being too expensive " +
                            "to maintain, I will likely disable it."
                        )
                        .foregroundColor(.secondary)
                    }

                    // Privacy section
                    VStack(alignment: .leading, spacing: 12) {
                        Label("Your Privacy", systemImage: "lock.shield.fill")
                            .font(.headline)
                            .foregroundColor(.green)

                        VStack(alignment: .leading, spacing: 8) {
                            PrivacyBullet(
                                icon: "checkmark.circle.fill",
                                text: "No vehicle information is sent to the backend"
                            )
                            PrivacyBullet(
                                icon: "checkmark.circle.fill",
                                text: "No account credentials leave your device"
                            )
                            PrivacyBullet(
                                icon: "checkmark.circle.fill",
                                text: "Only your device's push token is stored"
                            )
                            PrivacyBullet(
                                icon: "checkmark.circle.fill",
                                text: "Tokens are automatically deleted after 8 hours"
                            )
                        }
                    }
                    .padding()
                    .background(Color.green.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                    // Open source
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Open Source")
                            .font(.headline)
                        Text(
                            "The backend service is fully open source. You can review " +
                            "exactly what data is collected and how it's used."
                        )
                        .foregroundColor(.secondary)

                        Button {
                            if let url = URL(string: "https://github.com/schmidtwmark/BetterBlue/tree/main/LiveActivityBackend") {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Text("View Backend Source Code")
                                .font(.subheadline)
                                .fontWeight(.medium)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.blue)
                                .foregroundColor(.white)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer(minLength: 20)
                }
                .padding()
            }
            .navigationTitle("About Live Activities")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct IntentAuthenticationSettingsView: View {
    @State private var appSettings = AppSettings.shared

    private var allActionsBinding: Binding<Bool> {
        Binding(
            get: { appSettings.allIntentsRequireAuthentication },
            set: { appSettings.setAllIntentsRequireAuthentication($0) }
        )
    }

    private func actionBinding(_ action: IntentAuthAction) -> Binding<Bool> {
        Binding(
            get: { appSettings.requiresIntentAuthentication(for: action) },
            set: { appSettings.setRequiresIntentAuthentication($0, for: action) }
        )
    }

    var body: some View {
        List {
            Section {
                Toggle("Require Authentication for All", isOn: allActionsBinding)
            } footer: {
                Text(
                    "When enabled for an action, Face ID, Touch ID, or your device passcode is required before running it from Siri, Shortcuts, Widgets, or Control Center."
                )
            }

            Section("Vehicle Access") {
                actionRow(.unlock)
                actionRow(.lock)
            }

            Section("Climate & Charging") {
                actionRow(.startClimate)
                actionRow(.stopClimate)
                actionRow(.startCharge)
                actionRow(.stopCharge)
                actionRow(.chargeSettings)
            }

            Section {
                actionRow(.surroundView)
                actionRow(.statusAndRefresh)
            } header: {
                Text("Other Actions")
            } footer: {
                Text(
                    "Unattended Shortcuts automations running while your device is locked will not execute actions that require authentication."
                )
            }
        }
        .navigationTitle("Action Authentication")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func actionRow(_ action: IntentAuthAction) -> some View {
        Toggle(isOn: actionBinding(action)) {
            Label(action.displayName, systemImage: action.systemImage)
        }
    }
}

private struct PrivacyBullet: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(.green)
                .font(.subheadline)
            Text(text)
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }
}

#Preview {
    struct PreviewWrapper: View {
        var body: some View {
            SettingsView()
                .modelContainer(for: [BBAccount.self, BBVehicle.self, ClimatePreset.self])
        }
    }
    return PreviewWrapper()
}
