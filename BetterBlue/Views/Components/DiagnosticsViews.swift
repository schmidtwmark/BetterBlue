//
//  DiagnosticsViews.swift
//  BetterBlue
//
//  User-facing views for privacy-preserving Anonymous API Diagnostics and
//  public 7-day Community Regional API Status.
//

import BetterBlueKit
import SwiftUI

// MARK: - Diagnostics Info & Pending Preview Sheet

struct DiagnosticsInfoSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var appSettings = AppSettings.shared
    @State private var previewJSON = "{}"
    @State private var pendingCount = 0
    #if DEBUG
    @State private var flushStatus: String?
    @State private var isFlushing = false
    #endif

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Share Anonymous Diagnostics", isOn: $appSettings.shareAnonymousDiagnostics)
                } footer: {
                    Text(
                        appSettings.shareAnonymousDiagnostics
                            ? "Enabled. Aggregated counts are uploaded at most once every 6 hours and recorded in HTTP Logs."
                            : "Disabled. No diagnostic data is collected or uploaded, and any pending local counts are cleared."
                    )
                }

                Section("What Is Sent") {
                    infoRow(
                        icon: "globe",
                        color: .blue,
                        title: "Brand, Region & Protocol",
                        detail: "e.g. Hyundai USA (legacy) or Kia Europe (CCS2) so regional breakages stand out."
                    )
                    infoRow(
                        icon: "chart.bar.fill",
                        color: .green,
                        title: "Operation Success & Error Counts",
                        detail: "Counts for login, status, and command groups plus numeric error codes and coarse latency buckets."
                    )
                    infoRow(
                        icon: "number.circle",
                        color: .purple,
                        title: "App Version & Daily Random Token",
                        detail: "A random token that rotates every UTC day and is hashed on the server so distinct affected installs can be counted without tracking across days."
                    )
                }

                Section("What Is Never Sent") {
                    Label("No VINs, account emails, passwords, or PINs", systemImage: "lock.shield")
                        .font(.subheadline)
                    Label("No vehicle locations, trips, or request/response bodies", systemImage: "location.slash")
                        .font(.subheadline)
                    Label("No raw error text, persistent device IDs, or stored IPs", systemImage: "hand.raised")
                        .font(.subheadline)
                }

                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(pendingCount > 0 ? "Pending Buffered Payload (\(pendingCount) events)" : "Sample Payload Format")
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(previewJSON)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        .padding(10)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .padding(.vertical, 4)

                    #if DEBUG
                    Button {
                        Task {
                            isFlushing = true
                            let ok = await AppTelemetry.shared.flushIfDue(force: true)
                            flushStatus = ok
                                ? "Uploaded to development relay (check HTTP Logs)."
                                : "Nothing to upload or relay unreachable."
                            await refreshPreview()
                            isFlushing = false
                        }
                    } label: {
                        HStack {
                            Text("Flush Diagnostics Now (Debug)")
                            Spacer()
                            if isFlushing { ProgressView() }
                        }
                    }
                    .disabled(isFlushing || !appSettings.shareAnonymousDiagnostics)

                    if let flushStatus {
                        Text(flushStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    #endif
                } header: {
                    Text("Transparency")
                } footer: {
                    Text("Every diagnostics upload is also saved in Settings → HTTP Logs so you can inspect the exact bytes sent at any time.")
                }
            }
            .navigationTitle("Anonymous Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                await refreshPreview()
            }
            .onChange(of: appSettings.shareAnonymousDiagnostics) {
                Task { await refreshPreview() }
            }
        }
    }

    private func refreshPreview() async {
        pendingCount = await AppTelemetry.shared.pendingEventCount()
        previewJSON = await AppTelemetry.shared.previewPayloadJSON()
    }

    private func infoRow(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 22)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Inline Regional Status Banner (for AddAccountView)

struct RegionalStatusBannerRow: View {
    let brand: Brand
    let region: Region
    let entry: RegionalStatusEntry?
    let isLoading: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 10) {
                if let entry {
                    Image(systemName: entry.status.iconName)
                        .foregroundStyle(entry.status.color)
                        .font(.body)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text("Community Status: \(entry.status.label)")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }

                        Text(entry.summaryDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if entry.status != .noData {
                            HStack(spacing: 6) {
                                miniPill("Login", category: entry.operations.login)
                                miniPill("Status", category: entry.operations.status)
                                miniPill("Commands", category: entry.operations.commands)
                            }
                            .padding(.top, 2)
                        }
                    }
                } else if isLoading {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking community status for \(brand.displayName) \(region.displayName)…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Community Regional Status")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                        Text("Tap to view what's working across regions.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func miniPill(_ title: String, category: RegionalCategoryStatus) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(category.status.color)
                .frame(width: 6, height: 6)
            Text(title)
                .font(.caption2)
                .fontWeight(.medium)
                .foregroundStyle(.primary)
            if let rate = category.successRate, category.status != .noData {
                Text("\(rate)%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(category.status.color.opacity(0.12), in: Capsule())
    }
}

// MARK: - Full Regional Status View

enum RegionalStatusGrouping: String, CaseIterable, Identifiable {
    case region = "By Region"
    case brand = "By Brand"

    var id: String { rawValue }
}

struct RegionalStatusView: View {
    @State private var statusService = RegionalStatusService.shared
    @State private var appSettings = AppSettings.shared
    @State private var grouping: RegionalStatusGrouping
    @State private var showingDiagnosticsInfo = false
    var showDoneButton: Bool = false
    @Environment(\.dismiss) private var dismiss

    init(showDoneButton: Bool = false, initialGrouping: RegionalStatusGrouping = .region) {
        self.showDoneButton = showDoneButton
        _grouping = State(initialValue: initialGrouping)
    }

    private struct StatusGroup: Identifiable {
        let id: String
        let title: String
        let entries: [RegionalStatusEntry]
    }

    private func groupedSections(from entries: [RegionalStatusEntry]) -> [StatusGroup] {
        var order: [String] = []
        var titles: [String: String] = [:]
        var buckets: [String: [RegionalStatusEntry]] = [:]

        for entry in entries {
            let key = grouping == .region ? entry.region : entry.brand
            let title = grouping == .region ? entry.regionDisplayWithFlag : entry.brandLabel
            if buckets[key] == nil {
                order.append(key)
                titles[key] = title
            }
            buckets[key, default: []].append(entry)
        }

        return order.map { key in
            StatusGroup(id: key, title: titles[key] ?? key, entries: buckets[key] ?? [])
        }
    }

    private func hasAnyCategoryData(_ entry: RegionalStatusEntry) -> Bool {
        entry.operations.login.status != .noData
            || entry.operations.status.status != .noData
            || entry.operations.commands.status != .noData
    }

    var body: some View {
        List {
            if let snapshot = statusService.snapshot {
                let allInsufficient = snapshot.regions.allSatisfy { $0.status == .noData && !hasAnyCategoryData($0) }

                Section {
                    Picker("Group By", selection: $grouping) {
                        ForEach(RegionalStatusGrouping.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                if allInsufficient {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                Image(systemName: "chart.bar.xaxis.ascending")
                                    .font(.title2)
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Gathering Community Reports")
                                        .font(.headline)
                                    Text("Rolling \(snapshot.windowDays)-day window")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Text(
                                "Not enough anonymous reports have arrived yet to publish regional scores. To protect privacy and avoid noisy alerts, each brand and region appears once at least \(snapshot.minReporters) distinct devices and 10 calls are recorded."
                            )
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                            if appSettings.shareAnonymousDiagnostics {
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    Text("This device is contributing anonymous diagnostics.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.top, 2)
                            } else {
                                HStack(spacing: 10) {
                                    Button {
                                        appSettings.applyDiagnosticsConsent(true)
                                    } label: {
                                        Text("Enable Anonymous Diagnostics")
                                            .font(.caption)
                                            .fontWeight(.semibold)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(Color.accentColor, in: Capsule())
                                            .foregroundStyle(.white)
                                    }
                                    .buttonStyle(.plain)

                                    Button("Learn More") {
                                        showingDiagnosticsInfo = true
                                    }
                                    .font(.caption)
                                }
                                .padding(.top, 2)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }

                let groups = groupedSections(from: snapshot.regions)
                ForEach(Array(groups.enumerated()), id: \.element.id) { idx, group in
                    Section {
                        ForEach(group.entries) { entry in
                            statusRow(for: entry)
                        }
                    } header: {
                        Text(group.title)
                    } footer: {
                        if idx == groups.count - 1 {
                            Text(
                                "Updated \(snapshot.updatedDate.formatted(date: .omitted, time: .shortened)). Regions require at least \(snapshot.minReporters) distinct daily reporters and 10 calls before a score is published."
                            )
                        }
                    }
                }

                if let webURL = RegionalStatusService.publicWebStatusURL {
                    Section {
                        Link(destination: webURL) {
                            HStack {
                                Label("Open Public Status Page", systemImage: "safari")
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else if statusService.isLoading {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Loading community regional status…")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                }
            } else {
                Section {
                    ContentUnavailableView(
                        "Status Unavailable",
                        systemImage: "wifi.slash",
                        description: Text(statusService.lastError ?? "Pull to refresh to check community status.")
                    )
                }
            }
        }
        .navigationTitle("Regional Service Status")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await statusService.fetchIfNeeded(force: true)
        }
        .toolbar {
            if showDoneButton {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .sheet(isPresented: $showingDiagnosticsInfo) {
            DiagnosticsInfoSheet()
        }
        .task {
            await statusService.fetchIfNeeded()
        }
    }

    @ViewBuilder
    private func statusRow(for entry: RegionalStatusEntry) -> some View {
        let primaryLabel = grouping == .region ? entry.brandLabel : entry.regionDisplayWithFlag
        let showCategories = hasAnyCategoryData(entry)

        VStack(alignment: .leading, spacing: showCategories ? 8 : 4) {
            HStack {
                HStack(spacing: 6) {
                    Text(primaryLabel)
                        .font(.headline)
                    if entry.isBeta {
                        Text("BETA")
                            .font(.caption2)
                            .fontWeight(.bold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.15), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                }
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: entry.status.iconName)
                        .font(.caption)
                    Text(overallText(for: entry))
                        .font(.caption)
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(entry.status.color.opacity(0.14), in: Capsule())
                .foregroundStyle(entry.status.color)
            }

            if showCategories {
                HStack(spacing: 8) {
                    categoryBadge("Login", category: entry.operations.login)
                    categoryBadge("Status", category: entry.operations.status)
                    categoryBadge("Commands", category: entry.operations.commands)
                }
            } else {
                Text("Not enough reports in the last 7 days")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func overallText(for entry: RegionalStatusEntry) -> String {
        if let rate = entry.successRate, entry.status != .noData {
            return "\(entry.status.shortLabel) · \(rate)%"
        }
        return entry.status.shortLabel
    }

    private func categoryBadge(_ title: String, category: RegionalCategoryStatus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Circle()
                    .fill(category.status.color)
                    .frame(width: 7, height: 7)
                if let rate = category.successRate, category.status != .noData {
                    Text("\(rate)%")
                        .font(.caption)
                        .fontWeight(.semibold)
                } else {
                    Text("No Data")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Telemetry HTTP Log Inline Banner (Info + Immediate Opt-Out)

struct TelemetryHTTPLogBanner: View {
    @State private var appSettings = AppSettings.shared
    @State private var showingInfo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: appSettings.shareAnonymousDiagnostics ? "chart.bar.doc.horizontal" : "hand.raised.fill")
                    .foregroundStyle(appSettings.shareAnonymousDiagnostics ? .blue : .secondary)
                    .font(.title3)

                VStack(alignment: .leading, spacing: 2) {
                    Text(appSettings.shareAnonymousDiagnostics ? "Anonymous Diagnostics Upload" : "Diagnostics Turned Off")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Text(
                        appSettings.shareAnonymousDiagnostics
                            ? "Inspect the exact JSON below. No VIN, account, or location data is included."
                            : "You have opted out. No further diagnostic reports will be sent."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                Button {
                    showingInfo = true
                } label: {
                    Label("Info", systemImage: "info.circle")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.blue.opacity(0.14), in: Capsule())
                        .foregroundStyle(.blue)
                }
                .buttonStyle(.plain)

                if appSettings.shareAnonymousDiagnostics {
                    Button {
                        appSettings.applyDiagnosticsConsent(false)
                    } label: {
                        Label("Opt Out Now", systemImage: "xmark.circle.fill")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.red.opacity(0.14), in: Capsule())
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        appSettings.applyDiagnosticsConsent(true)
                    } label: {
                        Label("Re-enable", systemImage: "checkmark.circle")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .sheet(isPresented: $showingInfo) {
            DiagnosticsInfoSheet()
        }
    }
}

#if DEBUG
struct TelemetryPreviewHostView: View {
    let screen: String

    private var sampleTelemetryLog: HTTPLog {
        let body = """
        {"appVersion":"2026.12.4","buckets":[{"brand":"hyundai","count":14,"latencyBucket":"lt1s","mode":"direct","operation":"fetchStatus","outcome":"ok","protocol":"legacy","region":"US"},{"brand":"hyundai","count":3,"latencyBucket":"1_3s","mode":"direct","operation":"commandUnlock","outcome":"ok","protocol":"legacy","region":"US"},{"brand":"kia","count":2,"errorCode":9034,"errorType":"invalidCredentials","latencyBucket":"1_3s","mode":"direct","operation":"login","outcome":"error","protocol":"ccs2","region":"EU"}],"buildNumber":"84","reporterDayToken":"9b4e2f10a8c74d56e123456789abcdef","schemaVersion":1}
        """
        return HTTPLog(
            timestamp: Date(),
            accountId: AppTelemetry.logAccountId,
            requestType: .telemetry,
            method: "POST",
            url: "\(AppTelemetry.backendBaseURL)/v1/telemetry/client-health",
            requestHeaders: [
                "Content-Type": "application/json",
                "Accept": "application/json"
            ],
            requestBody: body,
            responseStatus: 200,
            responseHeaders: [
                "Content-Type": "application/json"
            ],
            responseBody: #"{"accepted":true,"bucketsAccepted":3}"#,
            error: nil,
            duration: 0.14
        )
    }

    var body: some View {
        Group {
            switch screen {
            case "add-account":
                NavigationStack {
                    AddAccountView()
                }
            case "regional-status", "regional-status-region":
                NavigationStack {
                    RegionalStatusView(initialGrouping: .region)
                }
            case "regional-status-brand":
                NavigationStack {
                    RegionalStatusView(initialGrouping: .brand)
                }
            case "regional-status-empty":
                NavigationStack {
                    RegionalStatusView(initialGrouping: .region)
                }
            case "diagnostics-info":
                DiagnosticsInfoSheet()
            case "telemetry-log":
                NavigationStack {
                    HTTPLogDetailView(log: sampleTelemetryLog)
                }
            case "settings":
                SettingsView()
            default:
                NavigationStack {
                    RegionalStatusView()
                }
            }
        }
        .onAppear {
            if screen == "regional-status-empty" {
                RegionalStatusService.shared.seedPreviewSnapshot(RegionalStatusService.sampleInsufficientDataSnapshot)
                AppSettings.shared.applyDiagnosticsConsent(false)
            } else {
                RegionalStatusService.shared.seedPreviewSnapshot(RegionalStatusService.samplePreviewSnapshot)
            }
            if screen == "telemetry-log" || screen == "diagnostics-info" {
                AppSettings.shared.applyDiagnosticsConsent(true)
            }
        }
    }
}
#endif
