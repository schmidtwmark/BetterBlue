//
//  SelfHostedServerView.swift
//  BetterBlue
//
//  Settings UI for pairing with a self-hosted `BetterBlueServer`, generating
//  5-minute single-use invite QR codes for additional devices, managing paired
//  devices, syncing accounts bidirectionally (with full MFA support), and
//  viewing/cancelling scheduled Walk-Away Lock jobs.
//

import BetterBlueKit
import CoreImage.CIFilterBuiltins
import SwiftData
import SwiftUI
import UIKit

struct SelfHostedPairingPayload: Identifiable, Sendable {
    let id = UUID()
    let serverURL: String
    let token: String
}

struct SelfHostedServerView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var accounts: [BBAccount]

    @State private var isConfigured = SelfHostedConfig.isConfigured
    @State private var serverURLInput: String
    @State private var pairingTokenInput: String

    @State private var health: SelfHostedHealthDTO?
    @State private var devices: [SelfHostedDeviceSummary] = []
    @State private var pendingJobs: [SelfHostedDelayedJobDTO] = []
    @State private var activeInvite: SelfHostedCreateInviteResponse?

    @State private var isBusy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var showingUnpairConfirmation = false
    @State private var mfaState = MFAFlowState()

    init(prefillURL: String? = nil, prefillToken: String? = nil) {
        let fallbackURL = SelfHostedConfig.serverURL.isEmpty
            ? (SelfHostedConfig.iCloudHintServerURL ?? "")
            : SelfHostedConfig.serverURL
        _serverURLInput = State(initialValue: prefillURL ?? fallbackURL)
        _pairingTokenInput = State(initialValue: prefillToken ?? "")
    }

    var body: some View {
        List {
            if isConfigured {
                connectedSections
            } else {
                pairingSections
            }
        }
        .navigationTitle("Self-Hosted Server")
        .navigationBarTitleDisplayMode(.inline)
        .mfaFlow(state: mfaState)
        .task {
            if isConfigured {
                await refreshServerDashboard()
            }
        }
        .alert("Disconnect Self-Hosted Server?", isPresented: $showingUnpairConfirmation) {
            Button("Disconnect", role: .destructive) {
                Task { await unpair() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This device's token will be revoked on your server and BetterBlue will switch back to connecting directly to your automaker."
            )
        }
    }

    // MARK: - Unpaired View

    @ViewBuilder
    private var pairingSections: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label("Run Your Own BetterBlue Server", systemImage: "server.rack")
                    .font(.headline)
                Text(
                    "Keep one automaker session on your home server (Docker + Tailscale, Railway, or Fly.io) for instant refreshes, priority-10 end-to-end encrypted Live Activities, and server-side Walk-Away Lock."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }

        Section {
            TextField("https://betterblue.tailnet.ts.net", text: $serverURLInput)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            HStack {
                SecureField("Bootstrap or Invite Token", text: $pairingTokenInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Paste") {
                    if let clip = UIPasteboard.general.string {
                        applyPastedString(clip)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                Task { await testConnection() }
            } label: {
                HStack {
                    Text("Test Connection")
                    if isBusy {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(isBusy || serverURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button {
                Task { await pairDevice() }
            } label: {
                HStack {
                    Spacer()
                    Text("Pair This Device")
                        .fontWeight(.semibold)
                    Spacer()
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                isBusy
                    || serverURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || pairingTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        } header: {
            Text("Connect")
        } footer: {
            Text(
                "On first boot, BetterBlueServer prints a one-time bb_pair_ token. Once your first device pairs, that token is permanently disabled and additional devices require a 5-minute invite code generated from an already-paired device."
            )
        }

        feedbackSection
    }

    // MARK: - Paired View

    @ViewBuilder
    private var connectedSections: some View {
        Section {
            HStack {
                Label("Connected", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .fontWeight(.semibold)
                Spacer()
                if let version = health?.version ?? SelfHostedConfig.serverVersion {
                    Text("v\(version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent("Server", value: SelfHostedConfig.serverURL)
                .font(.callout)

            if let health {
                LabeledContent("Paired Devices", value: "\(health.pairedDevices)")
                LabeledContent("Server Accounts", value: "\(health.accountsCount)")
            }

            Button {
                Task { await syncAccountsAndVehicles() }
            } label: {
                HStack {
                    Label("Sync Accounts & Vehicles", systemImage: "arrow.triangle.2.circlepath")
                    if isBusy {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(isBusy)

            if WatchPairingSync.shared.isWatchAvailable {
                Button {
                    Task { await syncToAppleWatch() }
                } label: {
                    Label("Sync Pairing to Apple Watch", systemImage: "applewatch")
                }
                .disabled(isBusy)
            }
        } header: {
            Text("Status")
        } footer: {
            Text(
                "Live Activities are encrypted end-to-end with AES-256-GCM using a key stored in your device's shared Keychain."
            )
        }

        feedbackSection

        // Pair Another Device (5-minute single-use invite)
        Section {
            Button {
                Task { await generateInvite() }
            } label: {
                Label("Generate 5-Minute Invite Code", systemImage: "qrcode")
            }
            .disabled(isBusy)

            if let invite = activeInvite {
                VStack(spacing: 12) {
                    if let qrImage = generateQRCode(from: invite.pairingURI ?? invite.inviteToken) {
                        Image(uiImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 180, height: 180)
                            .padding(8)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    Text(invite.inviteToken)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .multilineTextAlignment(.center)

                    HStack {
                        Text("Expires \(invite.expiresAt, style: .relative)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Copy Token") {
                            UIPasteboard.general.string = invite.pairingURI ?? invite.inviteToken
                            statusMessage = "Copied pairing invite to clipboard."
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
        } header: {
            Text("Pair Another Device")
        } footer: {
            Text("Single-use code valid for 5 minutes. Newly paired devices automatically inherit your accounts without re-entering automaker passwords or redoing MFA.")
        }

        // Paired Devices
        if !devices.isEmpty {
            Section {
                ForEach(devices) { device in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(device.name)
                                    .font(.body.weight(.medium))
                                if device.id == SelfHostedConfig.deviceId {
                                    Text("This Device")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.blue.opacity(0.15))
                                        .foregroundStyle(.blue)
                                        .clipShape(Capsule())
                                }
                            }
                            if let lastSeen = device.lastSeenAt {
                                Text("\(device.platform) · Active \(lastSeen, style: .relative) ago")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(device.platform)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .swipeActions(edge: .trailing) {
                        if device.id != SelfHostedConfig.deviceId {
                            Button("Revoke", role: .destructive) {
                                Task { await revokeDevice(device) }
                            }
                        }
                    }
                }
            } header: {
                Text("Paired Devices")
            } footer: {
                Text("Swipe left on any other device to immediately revoke its access token.")
            }
        }

        // Active Scheduled Jobs (Walk-Away Lock)
        if !pendingJobs.isEmpty {
            Section {
                ForEach(pendingJobs) { job in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(job.label ?? job.command.action.rawValue.capitalized)
                                .font(.body.weight(.medium))
                            Text("VIN \(job.vin.prefix(8))… · Runs \(job.executeAt, style: .relative)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Cancel", role: .destructive) {
                            Task { await cancelJob(job) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            } header: {
                Text("Scheduled Commands")
            }
        }

        Section {
            Button("Disconnect & Unpair", role: .destructive) {
                showingUnpairConfirmation = true
            }
        }
    }

    @ViewBuilder
    private var feedbackSection: some View {
        if let statusMessage {
            Section {
                Label(statusMessage, systemImage: "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(.green)
            }
        }
        if let errorMessage {
            Section {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - Actions

    private func applyPastedString(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed),
           url.scheme == "betterblue",
           url.host == "pair",
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            if let server = components.queryItems?.first(where: { $0.name == "url" })?.value {
                serverURLInput = server
            }
            if let token = components.queryItems?.first(where: { $0.name == "token" })?.value {
                pairingTokenInput = token
            }
        } else {
            pairingTokenInput = trimmed
        }
    }

    private func testConnection() async {
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        do {
            let result = try await SelfHostedClient.checkHealth(serverURL: serverURLInput)
            health = result
            statusMessage = "Reachable! BetterBlueServer v\(result.version) (\(result.pairedDevices) paired device(s))."
        } catch {
            errorMessage = "Connection failed: \(error.localizedDescription)"
        }
    }

    private func pairDevice() async {
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        do {
            let deviceName = UIDevice.current.name
            let platform = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
            let response = try await SelfHostedClient.pair(
                serverURL: serverURLInput,
                token: pairingTokenInput,
                deviceName: deviceName,
                platform: platform
            )
            pairingTokenInput = ""
            isConfigured = true

            // Disable standard silent wakeup + nightly backend while in self-hosted mode
            await LiveActivityManager.shared.handleSelfHostedModeChanged()

            // Switch all local accounts over to SelfHostedAPIClient
            for account in accounts {
                account.invalidateCachedClient()
            }

            // Pull accounts already configured on the server + push any local accounts up
            try await syncAccountsBidirectionally(serverAccounts: response.accounts)
            // Automatically mint & deliver a dedicated revocable token to paired Apple Watch
            let watchNote = await WatchPairingSync.shared.syncToWatch(force: true)
            NotificationCenter.default.post(name: .selfHostedConfigChanged, object: nil)
            await refreshServerDashboard()
            if let watchNote {
                statusMessage = "Paired! \(watchNote)"
            } else {
                statusMessage = "Paired! Switched BetterBlue to your self-hosted server."
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func refreshServerDashboard() async {
        do {
            async let healthTask = SelfHostedClient.checkHealth(serverURL: SelfHostedConfig.serverURL)
            async let devicesTask = SelfHostedClient.listDevices()
            async let jobsTask = SelfHostedClient.listDelayedJobs()
            health = try await healthTask
            devices = try await devicesTask
            pendingJobs = try await jobsTask
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func syncAccountsAndVehicles() async {
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        do {
            let serverAccounts = try await SelfHostedClient.listAccounts()
            try await syncAccountsBidirectionally(serverAccounts: serverAccounts)
            await refreshServerDashboard()
            statusMessage = "Synced accounts and vehicles with your server."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Bidirectional account sync:
    /// 1. Pulls any accounts on the server that aren't yet in local SwiftData
    ///    (with empty local password — server owns the encrypted credentials).
    /// 2. Pushes any local non-fake accounts with passwords up to the server.
    /// 3. Initializes each account and fetches its vehicle list (launching the
    ///    native MFA sheet on-device if an automaker requires SMS/email verification).
    private func syncAccountsBidirectionally(serverAccounts: [SelfHostedAccountSummary]) async throws {
        var existingById = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        var existingByLoginKey = Dictionary(uniqueKeysWithValues: accounts.map { ($0.loginKey, $0) })

        // 1. Pull server accounts into local SwiftData
        for remote in serverAccounts {
            let key = BBAccount.loginKey(brand: remote.brand, region: remote.region, username: remote.username)
            if existingById[remote.id] != nil {
                continue
            }
            if let matchedByKey = existingByLoginKey[key] {
                // Align local account ID with server's canonical ID
                matchedByKey.id = remote.id
                matchedByKey.invalidateCachedClient()
                existingById[remote.id] = matchedByKey
                continue
            }
            let local = BBAccount(
                username: remote.username,
                password: "",
                refreshToken: "",
                pin: "",
                brand: remote.brand,
                region: remote.region
            )
            local.id = remote.id
            modelContext.insert(local)
            existingById[remote.id] = local
            existingByLoginKey[key] = local
        }
        try modelContext.save()

        // 2. Push local non-fake accounts that have credentials up to the server
        let serverIds = Set(serverAccounts.map(\.id))
        for account in existingById.values where account.brandEnum != .fake {
            account.invalidateCachedClient()
            if !serverIds.contains(account.id), !account.password.isEmpty {
                _ = try await SelfHostedClient.upsertAccount(SelfHostedAccountUpsertRequest(
                    id: account.id,
                    brand: account.brandEnum,
                    region: account.regionEnum,
                    username: account.username,
                    password: account.password,
                    pin: account.pin,
                    displayName: nil,
                    deviceId: account.deviceId,
                    rememberMeToken: account.rememberMeToken
                ))
            }
        }

        // 3. Initialize & load vehicles for each account (handling MFA on-device if required)
        for account in existingById.values where account.brandEnum != .fake {
            do {
                try await account.loadVehicles(modelContext: modelContext)
            } catch let apiError as APIError where apiError.errorType == .requiresMFA {
                mfaState.start(from: apiError, account: account) { [modelContext] in
                    try? await account.loadVehicles(modelContext: modelContext)
                }
                return
            }
        }
    }

    private func generateInvite() async {
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        do {
            activeInvite = try await SelfHostedClient.createInvite()
        } catch {
            errorMessage = "Failed to generate invite: \(error.localizedDescription)"
        }
    }

    private func revokeDevice(_ device: SelfHostedDeviceSummary) async {
        do {
            try await SelfHostedClient.revokeDevice(id: device.id)
            devices.removeAll { $0.id == device.id }
            statusMessage = "Revoked \(device.name)."
        } catch {
            errorMessage = "Failed to revoke device: \(error.localizedDescription)"
        }
    }

    private func cancelJob(_ job: SelfHostedDelayedJobDTO) async {
        do {
            _ = try await SelfHostedClient.cancelDelayedJob(id: job.id)
            pendingJobs.removeAll { $0.id == job.id }
            statusMessage = "Cancelled scheduled command."
        } catch {
            errorMessage = "Failed to cancel job: \(error.localizedDescription)"
        }
    }

    private func syncToAppleWatch() async {
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        if let message = await WatchPairingSync.shared.syncToWatch(force: true) {
            await refreshServerDashboard()
            statusMessage = message
        } else {
            errorMessage = "Could not sync to Apple Watch. Make sure BetterBlue is installed on your Watch."
        }
    }

    private func unpair() async {
        let myId = SelfHostedConfig.deviceId
        let watchId = SelfHostedConfig.pairedWatchDeviceId
        let hasOtherDevices = devices.contains { $0.id != myId && $0.id != watchId }

        if let watchId {
            try? await SelfHostedClient.revokeDevice(id: watchId)
        }
        if let myId {
            try? await SelfHostedClient.revokeDevice(id: myId)
        }
        SelfHostedConfig.clearPairing()
        if !hasOtherDevices {
            SelfHostedConfig.clearICloudHint()
        }
        isConfigured = false
        health = nil
        devices = []
        pendingJobs = []
        activeInvite = nil
        statusMessage = "Disconnected from self-hosted server."

        for account in accounts {
            account.invalidateCachedClient()
        }
        await LiveActivityManager.shared.handleSelfHostedModeChanged()
        _ = await WatchPairingSync.shared.syncToWatch(force: true)
        NotificationCenter.default.post(name: .selfHostedConfigChanged, object: nil)
    }

    private func generateQRCode(from string: String) -> UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
