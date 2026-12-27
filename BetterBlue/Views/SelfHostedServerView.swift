//
//  SelfHostedServerView.swift
//  BetterBlue
//
//  Per-account Server Settings screen. Explains Direct vs. Self-Hosted mode
//  with interactive system architecture diagrams, pairs a self-hosted
//  `BetterBlueServer`, generates 5-minute single-use QR invite codes for
//  additional devices, manages paired devices, and syncs accounts & vehicles.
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

enum ServerConnectionMode: String, CaseIterable, Identifiable {
    case direct = "Direct"
    case selfHosted = "Self-Hosted"

    var id: String { rawValue }
}

enum DiagramFlowMode: String, CaseIterable, Identifiable {
    case commands = "Commands"
    case liveActivities = "Live Activities"

    var id: String { rawValue }
}

struct SelfHostedServerView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query private var accounts: [BBAccount]

    /// When editing an existing account from `AccountInfoView` or pairing an
    /// iCloud-synced account from the `MainView` banner.
    private let account: BBAccount?
    /// Optional binding back to `AddAccountView` when choosing a server for a new account.
    private let selectedServerURLBinding: Binding<String?>?
    /// Called when pairing inside `AddAccountView` pulls existing account(s) from the server
    /// so the Add Account sheet can dismiss automatically.
    private let onImportedServerAccounts: (() -> Void)?

    @State private var activeServerURL: String?
    @State private var serverURLInput: String
    @State private var pairingTokenInput: String

    @State private var health: SelfHostedHealthDTO?
    @State private var devices: [SelfHostedDeviceSummary] = []
    @State private var activeInvite: SelfHostedCreateInviteResponse?

    @State private var isBusy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var showingUnpairConfirmation = false
    @State private var isReleaseNotesExpanded: Bool = {
        #if DEBUG
        return ProcessInfo.processInfo.environment["SIM_RELEASE_NOTES_EXPANDED"] == "1"
        #else
        return false
        #endif
    }()
    @State private var mfaState = MFAFlowState()

    /// Server URL that came from a `betterblue://pair` link (opened or pasted). Nothing is
    /// sent to it until the user confirms its host in `showingLinkServerConfirmation`.
    @State private var unconfirmedLinkServerURL: String?
    @State private var pendingLinkAction: LinkPairingAction?
    @State private var showingLinkServerConfirmation = false

    /// Existing local accounts the server's account list matched but that are direct or
    /// bound elsewhere. They move (and upload their credentials) only after the user confirms.
    @State private var pendingAccountMove: PendingAccountMove?
    @State private var showingAccountMoveConfirmation = false

    private enum LinkPairingAction {
        case testConnection
        case pairDevice
    }

    private struct PendingAccountMove {
        let serverURL: String
        let accounts: [BBAccount]
        let serverAccounts: [SelfHostedAccountSummary]
        let importedCount: Int
    }

    /// Account-scoped initializer (from `AccountInfoView` or `MainView` banner).
    init(
        account: BBAccount? = nil,
        prefillURL: String? = nil,
        prefillToken: String? = nil
    ) {
        self.account = account
        self.selectedServerURLBinding = nil
        self.onImportedServerAccounts = nil

        let boundURL = account?.normalizedSelfHostedServerURL
        let resolvedPrefill = prefillURL ?? boundURL ?? ""
        let pairedURL: String? = if let boundURL, SelfHostedConfig.isPaired(serverURL: boundURL) {
            boundURL
        } else if let prefillURL, !prefillURL.isEmpty, SelfHostedConfig.isPaired(serverURL: prefillURL) {
            SelfHostedConfig.normalizeURL(prefillURL)
        } else {
            nil
        }

        _activeServerURL = State(initialValue: pairedURL)
        _serverURLInput = State(initialValue: resolvedPrefill)
        _pairingTokenInput = State(initialValue: prefillToken ?? "")
        _unconfirmedLinkServerURL = State(
            initialValue: prefillURL.flatMap { $0.isEmpty ? nil : SelfHostedConfig.normalizeURL($0) }
        )
    }

    /// Add-Account initializer (from `AddAccountView`).
    init(
        selectedServerURL: Binding<String?>,
        onImportedServerAccounts: (() -> Void)? = nil
    ) {
        self.account = nil
        self.selectedServerURLBinding = selectedServerURL
        self.onImportedServerAccounts = onImportedServerAccounts

        let boundURL = selectedServerURL.wrappedValue.map(SelfHostedConfig.normalizeURL)
        let pairedURL = boundURL.flatMap { SelfHostedConfig.isPaired(serverURL: $0) ? $0 : nil }

        _activeServerURL = State(initialValue: pairedURL)
        _serverURLInput = State(initialValue: boundURL ?? "")
        _pairingTokenInput = State(initialValue: "")
    }

    private var isActiveServerPaired: Bool {
        guard let activeServerURL else { return false }
        return SelfHostedConfig.isPaired(serverURL: activeServerURL)
    }

    /// Other servers already paired on this device (handy if the user wants to reuse one).
    private var reusablePairedServers: [PairedServerRecord] {
        SelfHostedConfig.pairedServers.filter {
            SelfHostedConfig.isPaired(serverURL: $0.serverURL) && $0.serverURL != activeServerURL
        }
    }

    var body: some View {
        List {
            if isActiveServerPaired, let serverURL = activeServerURL {
                connectedSections(serverURL: serverURL)
            } else {
                directStatusSection
                pairingSections
            }
        }
        .navigationTitle("Server Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    ServerInfoView()
                } label: {
                    Image(systemName: "info.circle")
                        .accessibilityLabel("How Self-Hosted Servers Work")
                }
            }
        }
        .mfaFlow(state: mfaState)
        .task(id: activeServerURL) {
            if let serverURL = activeServerURL, SelfHostedConfig.isPaired(serverURL: serverURL) {
                await refreshConnectedState(serverURL: serverURL)
            }
        }
        .confirmationDialog(
            "Unpair This Device from Server?",
            isPresented: $showingUnpairConfirmation,
            titleVisibility: .visible
        ) {
            Button("Unpair & Switch to Direct", role: .destructive) {
                Task { await disconnectAndUnpair() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Revokes this device's access token on the server and switches accounts using this server back to direct automaker connections."
            )
        }
        .confirmationDialog(
            "Connect to \(SelfHostedConfig.displayHost(for: serverURLInput))?",
            isPresented: $showingLinkServerConfirmation,
            titleVisibility: .visible,
            presenting: pendingLinkAction
        ) { action in
            Button("Connect to \(SelfHostedConfig.displayHost(for: serverURLInput))") {
                unconfirmedLinkServerURL = nil
                performLinkAction(action)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(
                "This pairing link points to \(SelfHostedConfig.displayHost(for: serverURLInput)). Only continue if you run this server or trust whoever does."
            )
        }
        .confirmationDialog(
            "Move Accounts to \(SelfHostedConfig.displayHost(for: pendingAccountMove?.serverURL ?? ""))?",
            isPresented: $showingAccountMoveConfirmation,
            titleVisibility: .visible,
            presenting: pendingAccountMove
        ) { move in
            Button("Move to \(SelfHostedConfig.displayHost(for: move.serverURL))") {
                Task { await confirmAccountMove(move) }
            }
            Button("Keep Current Connection", role: .cancel) {
                // Accounts imported in the same pass still count for the Add Account sheet.
                if move.importedCount > 0, account == nil { onImportedServerAccounts?() }
            }
        } message: { move in
            Text(
                "BetterBlue will send the automaker password and PIN for \(move.accounts.map(\.username).joined(separator: ", ")) to \(SelfHostedConfig.displayHost(for: move.serverURL))\(move.serverURL.lowercased().hasPrefix("http://") ? " over an unencrypted http:// connection" : ""), and that server will control these vehicles. Only continue if you run this server or trust whoever does."
            )
        }
    }

    // MARK: - Direct Status Section (Unpaired)

    @ViewBuilder
    private var directStatusSection: some View {
        Section {
            if let account, account.normalizedSelfHostedServerURL != nil {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pairing Needed on This Device")
                            .font(.subheadline.weight(.semibold))
                        Text(SelfHostedConfig.displayHost(for: account.normalizedSelfHostedServerURL ?? ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button(role: .destructive) {
                    Task { await switchAccountToDirect(account: account) }
                } label: {
                    Label("Switch Account to Direct", systemImage: "arrow.uturn.backward")
                }
                .disabled(isBusy)
            } else if selectedServerURLBinding?.wrappedValue != nil {
                Button {
                    selectedServerURLBinding?.wrappedValue = nil
                    activeServerURL = nil
                    statusMessage = "New account will connect directly to the automaker."
                } label: {
                    Label("Use Direct Connection", systemImage: "checkmark.circle")
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(
                        account != nil
                            ? "Connecting directly to \(account!.brandEnum.displayName)"
                            : "Connecting directly to your automaker"
                    )
                    .font(.subheadline)
                }
            }
        } header: {
            Text("Current Connection")
        } footer: {
            Text("Tap the info button above to see how Direct and Self-Hosted modes compare, or to view the setup guide.")
        }
    }

    // MARK: - Unpaired Self-Hosted Sections

    @ViewBuilder
    private var pairingSections: some View {
        if !reusablePairedServers.isEmpty {
            Section {
                ForEach(reusablePairedServers) { record in
                    Button {
                        Task { await attachExistingServer(record.serverURL) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(SelfHostedConfig.displayHost(for: record.serverURL))
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text("Already paired on this device")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("Use Server")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.blue)
                        }
                    }
                    .disabled(isBusy)
                }
            } header: {
                Text("Paired on This Device")
            }
        }

        Section {
            TextField("betterblue.your-tailnet.ts.net", text: $serverURLInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)

            HStack(spacing: 10) {
                SecureField("Bootstrap or Invite Token", text: $pairingTokenInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    if let pasted = UIPasteboard.general.string {
                        applyPastedText(pasted)
                    }
                } label: {
                    Text("Paste")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.blue.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                dimensions[.leading]
            }

            Button {
                performConfirmingLinkServer(.testConnection)
            } label: {
                HStack {
                    Text("Test Connection")
                    Spacer()
                    if isBusy {
                        ProgressView()
                    }
                }
            }
            .disabled(isBusy || serverURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button {
                performConfirmingLinkServer(.pairDevice)
            } label: {
                Text("Pair & Connect")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                isBusy
                    || serverURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || pairingTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

            inlineFeedbackRows
        } header: {
            Text("Pair a Self-Hosted Server")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if SelfHostedConfig.normalizeURL(serverURLInput).hasPrefix("http://") {
                    Text(
                        "This address uses http://, so your pairing token and automaker sign-in are sent unencrypted. Only use it on a network you trust."
                    )
                    .foregroundStyle(.orange)
                }
                Text(
                    "On first boot, BetterBlueServer prints a one-time bb_pair_ token. Once your first device pairs, that token is disabled and additional devices use a 5-minute invite code generated from an already-paired device."
                )
            }
        }
    }

    // MARK: - Connected Self-Hosted Sections

    @ViewBuilder
    private func serverReleaseNotesView(version: String, notes: [String]) -> some View {
        if !notes.isEmpty {
            let collapsedCount = 2
            let visibleNotes = isReleaseNotesExpanded ? notes : Array(notes.prefix(collapsedCount))
            let needsExpandToggle = notes.count > collapsedCount || notes.prefix(collapsedCount).contains { $0.count > 65 }

            VStack(alignment: .leading, spacing: 6) {
                Text("What's New in v\(version)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ForEach(Array(visibleNotes.enumerated()), id: \.offset) { _, note in
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(note)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(isReleaseNotesExpanded ? nil : 2)
                            .fixedSize(horizontal: false, vertical: isReleaseNotesExpanded)
                    }
                }

                if needsExpandToggle {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isReleaseNotesExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(isReleaseNotesExpanded ? "Show Less" : "Show More")
                            Image(systemName: isReleaseNotesExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.blue)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
            }
        }
    }

    @ViewBuilder
    private func connectedSections(serverURL: String) -> some View {
        let installedVersion = health?.version ?? SelfHostedConfig.serverVersion(for: serverURL)
        let latestVersion = SelfHostedConfig.latestServerVersion
        let releaseNotes = SelfHostedConfig.latestServerReleaseNotes
        let hasServerUpdate = SelfHostedConfig.isUpdateAvailable(
            installedVersion: installedVersion,
            latestVersion: latestVersion
        )

        if hasServerUpdate, let installedVersion {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Server Update Available")
                                .font(.headline)
                            Text("v\(installedVersion) → v\(latestVersion)")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                    }

                    serverReleaseNotesView(version: latestVersion, notes: releaseNotes)

                    HStack(spacing: 12) {
                        Link(destination: SelfHostedConfig.serverUpdateGuideURL) {
                            Label("How to Update", systemImage: "arrow.up.right.square")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)

                        Button {
                            Task {
                                isBusy = true
                                defer { isBusy = false }
                                await SelfHostedClient.refreshRelayLatestVersion(force: true)
                                await refreshConnectedState(serverURL: serverURL)
                            }
                        } label: {
                            Text("Check Again")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isBusy)
                    }
                    .padding(.top, 2)
                }
                .padding(.vertical, 4)
            }
        } else if let installedVersion {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.title3)
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Server Up to Date")
                                .font(.headline)
                            Text("Running v\(installedVersion)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            Task {
                                isBusy = true
                                defer { isBusy = false }
                                await SelfHostedClient.refreshRelayLatestVersion(force: true)
                                await refreshConnectedState(serverURL: serverURL)
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                        .disabled(isBusy)
                        .accessibilityLabel("Check for Server Updates")
                    }

                    serverReleaseNotesView(version: installedVersion, notes: releaseNotes)
                }
                .padding(.vertical, 4)
            }
        }

        Section {
            HStack {
                Label("Connected", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.headline)
                Spacer()
                if let version = installedVersion {
                    Text("v\(version)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(hasServerUpdate ? .orange : .secondary)
                }
            }

            LabeledContent("Server", value: SelfHostedConfig.displayHost(for: serverURL))
                .lineLimit(1)

            if let health {
                LabeledContent("Paired Devices", value: "\(health.pairedDevices)")
                LabeledContent("Server Accounts", value: "\(health.accountsCount)")
            }

            Button {
                Task { await syncNow(serverURL: serverURL) }
            } label: {
                HStack {
                    Label("Sync Account & Vehicles", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if isBusy {
                        ProgressView()
                    }
                }
            }
            .disabled(isBusy)

            if WatchPairingSync.shared.isWatchAvailable {
                Button {
                    Task { await syncAppleWatch() }
                } label: {
                    Label("Sync Pairing to Apple Watch", systemImage: "applewatch.radiowaves.left.and.right")
                }
                .disabled(isBusy)
            }

            inlineFeedbackRows
        } header: {
            Text("Status")
        } footer: {
            Text(
                "This device's access token and Live Activity decryption key are stored in your shared Keychain so widgets and the Lock Screen stay updated."
            )
        }

        Section {
            Button {
                Task { await generateInvite(serverURL: serverURL) }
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
                            .frame(width: 200, height: 200)
                            .padding(8)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    Text(invite.inviteToken)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .multilineTextAlignment(.center)

                    HStack {
                        Text("Expires \(invite.expiresAt, style: .relative)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Copy Token") {
                            UIPasteboard.general.string = invite.inviteToken
                            statusMessage = "Copied invite token to clipboard."
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
        } header: {
            Text("Pair Another Device")
        } footer: {
            Text(
                "Single-use code valid for 5 minutes. Newly paired devices inherit this server's account without re-entering automaker passwords or repeating MFA."
            )
        }

        if !devices.isEmpty {
            Section {
                let myId = SelfHostedConfig.deviceId(for: serverURL)
                ForEach(devices) { device in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(device.name)
                                    .font(.body)
                                if device.id == myId {
                                    Text("This Device")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.blue.opacity(0.15))
                                        .foregroundStyle(.blue)
                                        .clipShape(Capsule())
                                }
                            }
                            HStack(spacing: 6) {
                                Text(device.platform)
                                if let lastSeen = device.lastSeenAt {
                                    Text("· Active \(lastSeen, style: .relative) ago")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .swipeActions(edge: .trailing) {
                        if device.id != myId {
                            Button(role: .destructive) {
                                Task { await revokeDevice(serverURL: serverURL, device: device) }
                            } label: {
                                Label("Revoke", systemImage: "trash")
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

        Section {
            if let account, account.normalizedSelfHostedServerURL == serverURL {
                Button {
                    Task { await switchAccountToDirect(account: account) }
                } label: {
                    Label("Switch This Account to Direct", systemImage: "arrow.uturn.backward")
                }
                .disabled(isBusy)
            }

            Button(role: .destructive) {
                showingUnpairConfirmation = true
            } label: {
                Label("Unpair This Device from Server", systemImage: "xmark.circle")
            }
            .disabled(isBusy)
        }
    }

    // MARK: - Inline Feedback

    @ViewBuilder
    private var inlineFeedbackRows: some View {
        if let statusMessage {
            Label(statusMessage, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.callout)
        }
        if let errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.callout)
        }
    }

    // MARK: - Actions

    private func applyPastedText(_ pasted: String) {
        let trimmed = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed),
           url.scheme == "betterblue",
           url.host == "pair",
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            if let server = components.queryItems?.first(where: { $0.name == "url" })?.value {
                serverURLInput = server
                unconfirmedLinkServerURL = SelfHostedConfig.normalizeURL(server)
            }
            if let token = components.queryItems?.first(where: { $0.name == "token" })?.value {
                pairingTokenInput = token
            }
        } else {
            pairingTokenInput = trimmed
        }
    }

    /// Runs `action`, first asking the user to confirm the host if the server URL
    /// still is the one a pairing link supplied.
    private func performConfirmingLinkServer(_ action: LinkPairingAction) {
        if let unconfirmedLinkServerURL,
           unconfirmedLinkServerURL == SelfHostedConfig.normalizeURL(serverURLInput) {
            pendingLinkAction = action
            showingLinkServerConfirmation = true
        } else {
            performLinkAction(action)
        }
    }

    private func performLinkAction(_ action: LinkPairingAction) {
        switch action {
        case .testConnection:
            Task { await testConnection() }
        case .pairDevice:
            Task { await pairDevice() }
        }
    }

    private func testConnection() async {
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        do {
            let result = try await SelfHostedClient.checkHealth(serverURL: serverURLInput)
            statusMessage = "Reachable — BetterBlueServer v\(result.version) (\(result.accountsCount) account(s))."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func attachExistingServer(_ serverURL: String) async {
        isBusy = true
        pendingAccountMove = nil
        errorMessage = nil
        statusMessage = nil
        // Ask about an account move only after every step above has finished and isBusy is clear.
        defer {
            isBusy = false
            showingAccountMoveConfirmation = pendingAccountMove != nil
        }

        let normalized = SelfHostedConfig.normalizeURL(serverURL)
        activeServerURL = normalized
        serverURLInput = normalized
        selectedServerURLBinding?.wrappedValue = normalized

        do {
            let serverAccounts = try await SelfHostedClient.listAccounts(serverURL: normalized)
            let imported = try await syncAccountsWithServer(serverURL: normalized, serverAccounts: serverAccounts)
            await LiveActivityManager.shared.handleSelfHostedModeChanged(serverURL: normalized)
            await SelfHostedClient.syncCachedWidgetToken(to: normalized, platform: "ios")
            NotificationCenter.default.post(name: .selfHostedConfigChanged, object: nil)
            await refreshConnectedState(serverURL: normalized)
            if imported > 0, account == nil, pendingAccountMove == nil, let onImportedServerAccounts {
                onImportedServerAccounts()
                return
            }
            statusMessage = "Connected to \(SelfHostedConfig.displayHost(for: normalized))."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func pairDevice() async {
        isBusy = true
        pendingAccountMove = nil
        errorMessage = nil
        statusMessage = nil
        // Ask about an account move only after every step above has finished and isBusy is clear.
        defer {
            isBusy = false
            showingAccountMoveConfirmation = pendingAccountMove != nil
        }

        do {
            let deviceName = UIDevice.current.name
            let platform = "iOS \(UIDevice.current.systemVersion)"
            let normalized = SelfHostedConfig.normalizeURL(serverURLInput)
            let response = try await SelfHostedClient.pair(
                serverURL: normalized,
                token: pairingTokenInput.trimmingCharacters(in: .whitespacesAndNewlines),
                deviceName: deviceName,
                platform: platform
            )
            pairingTokenInput = ""
            activeServerURL = normalized
            selectedServerURLBinding?.wrappedValue = normalized

            let importedCount = try await syncAccountsWithServer(
                serverURL: normalized,
                serverAccounts: response.accounts
            )

            await LiveActivityManager.shared.handleSelfHostedModeChanged(serverURL: normalized)
            await SelfHostedClient.syncCachedWidgetToken(to: normalized, platform: "ios")
            let watchNote = await WatchPairingSync.shared.syncToWatch(force: true)
            NotificationCenter.default.post(name: .selfHostedConfigChanged, object: nil)

            await refreshConnectedState(serverURL: normalized)

            if importedCount > 0, account == nil, pendingAccountMove == nil, let onImportedServerAccounts {
                onImportedServerAccounts()
                return
            }

            if let watchNote {
                statusMessage = "Paired with BetterBlueServer v\(response.serverVersion). \(watchNote)"
            } else {
                statusMessage = "Paired with BetterBlueServer v\(response.serverVersion)."
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func refreshConnectedState(serverURL: String) async {
        #if DEBUG
        if ProcessInfo.processInfo.environment["SIM_SERVER_UPDATE_SCREEN"] != nil {
            health = SelfHostedHealthDTO(
                status: "ok",
                version: SelfHostedConfig.serverVersion(for: serverURL) ?? "1.0.0",
                uptimeSeconds: 14285,
                pairedDevices: 2,
                accountsCount: 1
            )
            return
        }
        #endif
        do {
            async let healthTask = SelfHostedClient.checkHealth(serverURL: serverURL)
            async let devicesTask = SelfHostedClient.listDevices(serverURL: serverURL)
            async let relayTask: Void = SelfHostedClient.refreshRelayLatestVersion(force: false)
            let (h, d) = try await (healthTask, devicesTask)
            _ = await relayTask
            health = h
            devices = d
            NotificationCenter.default.post(name: .selfHostedConfigChanged, object: nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func syncNow(serverURL: String) async {
        isBusy = true
        pendingAccountMove = nil
        errorMessage = nil
        statusMessage = nil
        // Ask about an account move only after every step above has finished and isBusy is clear.
        defer {
            isBusy = false
            showingAccountMoveConfirmation = pendingAccountMove != nil
        }

        do {
            let serverAccounts = try await SelfHostedClient.listAccounts(serverURL: serverURL)
            _ = try await syncAccountsWithServer(serverURL: serverURL, serverAccounts: serverAccounts)
            await refreshConnectedState(serverURL: serverURL)
            statusMessage = "Synced account and vehicles with server."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Synchronizes accounts between this device and `serverURL`:
    /// 1. Pulls any server-side accounts not yet present locally (linking `selfHostedServerURL`).
    ///    Existing accounts that are direct or bound to another server (including `account`)
    ///    are never moved here; they are offered in `pendingAccountMove` for the user to confirm.
    /// 2. If editing a specific `account` bound to this server, uploads that account to the
    ///    server if missing and triggers login + vehicle fetch (handling MFA passthrough if needed).
    @discardableResult
    private func syncAccountsWithServer(
        serverURL: String,
        serverAccounts: [SelfHostedAccountSummary]
    ) async throws -> Int {
        var importedCount = 0
        var accountsToMove: [BBAccount] = []

        // 1. Pull accounts already on this server that aren't local yet
        for remote in serverAccounts {
            let remoteKey = BBAccount.loginKey(brand: remote.brand, region: remote.region, username: remote.username)
            if let existing = accounts.first(where: { $0.id == remote.id || $0.loginKey == remoteKey }) {
                if existing.normalizedSelfHostedServerURL == serverURL {
                    existing.invalidateCachedClient()
                } else if existing.brandEnum != .fake, !accountsToMove.contains(where: { $0.id == existing.id }) {
                    accountsToMove.append(existing)
                }
            } else {
                let local = BBAccount(
                    username: remote.username,
                    password: "",
                    refreshToken: "",
                    pin: "",
                    brand: remote.brand,
                    region: remote.region
                )
                local.id = remote.id
                local.selfHostedServerURL = serverURL
                modelContext.insert(local)
                importedCount += 1
            }
        }
        if let account, account.brandEnum != .fake, account.normalizedSelfHostedServerURL != serverURL,
           !accountsToMove.contains(where: { $0.id == account.id }) {
            accountsToMove.append(account)
        }
        try? modelContext.save()
        pendingAccountMove = accountsToMove.isEmpty ? nil : PendingAccountMove(
            serverURL: serverURL,
            accounts: accountsToMove,
            serverAccounts: serverAccounts,
            importedCount: importedCount
        )

        // 2. Push the scoped account (when editing one) if it isn't on the server yet
        if let account, account.brandEnum != .fake, account.normalizedSelfHostedServerURL == serverURL {
            let existsOnServer = serverAccounts.contains {
                $0.id == account.id
                    || BBAccount.loginKey(brand: $0.brand, region: $0.region, username: $0.username) == account.loginKey
            }
            if !existsOnServer, !account.password.isEmpty {
                _ = try await SelfHostedClient.upsertAccount(
                    serverURL: serverURL,
                    SelfHostedAccountUpsertRequest(
                        id: account.id,
                        brand: account.brandEnum,
                        region: account.regionEnum,
                        username: account.username,
                        password: account.password,
                        pin: account.pin,
                        displayName: nil,
                        deviceId: account.deviceId,
                        rememberMeToken: account.rememberMeToken
                    )
                )
            }
        }

        // 3. Refresh vehicles for accounts linked to this server
        let refreshedAccounts = (try? modelContext.fetch(FetchDescriptor<BBAccount>())) ?? accounts
        let linkedAccounts = refreshedAccounts.filter { $0.activeSelfHostedServerURL == serverURL }
        for linked in linkedAccounts {
            linked.invalidateCachedClient()
            do {
                try await linked.initialize(modelContext: modelContext)
                try await linked.loadVehicles(modelContext: modelContext)
            } catch let apiError as APIError where apiError.errorType == .requiresMFA {
                mfaState.start(from: apiError, account: linked) {
                    try? await linked.loadVehicles(modelContext: modelContext)
                    await refreshConnectedState(serverURL: serverURL)
                    statusMessage = "MFA verified and account synced."
                }
            }
        }
        return importedCount
    }

    /// Moves the accounts the user confirmed to `move.serverURL`, then syncs again so they
    /// upload (if missing on the server), log in and load vehicles through it.
    private func confirmAccountMove(_ move: PendingAccountMove) async {
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        for moved in move.accounts {
            moved.selfHostedServerURL = move.serverURL
            moved.invalidateCachedClient()
        }
        try? modelContext.save()

        do {
            _ = try await syncAccountsWithServer(serverURL: move.serverURL, serverAccounts: move.serverAccounts)
            await LiveActivityManager.shared.handleSelfHostedModeChanged(serverURL: move.serverURL)
            NotificationCenter.default.post(name: .selfHostedConfigChanged, object: nil)
            await refreshConnectedState(serverURL: move.serverURL)
            if account == nil, let onImportedServerAccounts {
                onImportedServerAccounts()
                return
            }
            statusMessage = "Moved \(move.accounts.count) account(s) to \(SelfHostedConfig.displayHost(for: move.serverURL))."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func generateInvite(serverURL: String) async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            activeInvite = try await SelfHostedClient.createInvite(serverURL: serverURL)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func revokeDevice(serverURL: String, device: SelfHostedDeviceSummary) async {
        do {
            try await SelfHostedClient.revokeDevice(serverURL: serverURL, id: device.id)
            devices.removeAll { $0.id == device.id }
            statusMessage = "Revoked \(device.name)."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func syncAppleWatch() async {
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        if let message = await WatchPairingSync.shared.syncToWatch(force: true) {
            statusMessage = message
            if let serverURL = activeServerURL {
                await refreshConnectedState(serverURL: serverURL)
            }
        } else {
            errorMessage = "Could not sync to Apple Watch. Make sure BetterBlue is installed on your Watch."
        }
    }

    private func switchAccountToDirect(account: BBAccount) async {
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        account.selfHostedServerURL = nil
        account.invalidateCachedClient()
        try? modelContext.save()

        activeServerURL = nil
        await LiveActivityManager.shared.handleSelfHostedModeChanged()
        NotificationCenter.default.post(name: .selfHostedConfigChanged, object: nil)
        statusMessage = "Switched \(account.username) back to Direct mode."
    }

    private func disconnectAndUnpair() async {
        guard let serverURL = activeServerURL else { return }
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        let myId = SelfHostedConfig.deviceId(for: serverURL)
        let watchId = SelfHostedConfig.pairedWatchDeviceId(for: serverURL)
        if let watchId {
            try? await SelfHostedClient.revokeDevice(serverURL: serverURL, id: watchId)
        }
        if let myId {
            try? await SelfHostedClient.revokeDevice(serverURL: serverURL, id: myId)
        }
        SelfHostedConfig.clearPairing(for: serverURL)

        // Switch any accounts bound to this server back to Direct mode
        let allAccounts = (try? modelContext.fetch(FetchDescriptor<BBAccount>())) ?? accounts
        for acct in allAccounts where acct.normalizedSelfHostedServerURL == serverURL {
            acct.selfHostedServerURL = nil
            acct.invalidateCachedClient()
        }
        try? modelContext.save()

        if selectedServerURLBinding?.wrappedValue.map(SelfHostedConfig.normalizeURL) == serverURL {
            selectedServerURLBinding?.wrappedValue = nil
        }

        activeServerURL = nil
        health = nil
        devices = []
        activeInvite = nil

        await LiveActivityManager.shared.handleSelfHostedModeChanged()
        _ = await WatchPairingSync.shared.syncToWatch(force: true)
        NotificationCenter.default.post(name: .selfHostedConfigChanged, object: nil)
        statusMessage = "Unpaired from server and switched back to Direct mode."
    }

    // MARK: - QR Code Rendering

    private func generateQRCode(from string: String) -> UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - Server Info & Architecture Explainer Page

struct ServerInfoView: View {
    @State private var selectedFlow: DiagramFlowMode = .commands

    private static let setupGuideURL = URL(
        string: "https://github.com/schmidtwmark/BetterBlue/blob/main/Server/README.md"
    )!

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    flowPicker
                    ServerArchitectureDiagramView(mode: .direct, flow: selectedFlow)

                    VStack(alignment: .leading, spacing: 10) {
                        valueRow(
                            icon: "bolt.horizontal.circle.fill",
                            color: .blue,
                            title: "Ready Out of the Box",
                            detail: "Your devices talk directly to your automaker and share tokens via iCloud — no extra server to set up."
                        )
                        valueRow(
                            icon: "lock.shield.fill",
                            color: .green,
                            title: "Private On-Device Live Activities",
                            detail: "BetterBlue's push relay only sends an empty wake-up ping so your phone fetches fresh status itself. iOS can occasionally delay or pause background wake-ups when locked."
                        )
                    }
                }
                .padding(.vertical, 6)
            } header: {
                Text("Direct (Default)")
            }

            Section {
                VStack(alignment: .leading, spacing: 12) {
                    flowPicker
                    ServerArchitectureDiagramView(mode: .selfHosted, flow: selectedFlow)

                    VStack(alignment: .leading, spacing: 10) {
                        valueRow(
                            icon: "bell.badge.waveform.fill",
                            color: .indigo,
                            title: "Always-On Live Activities & Widgets",
                            detail: "Your own server polls your car on schedule and sends sealed Live Activity updates and widget reload pings through the push relay — no waiting for iOS to wake a locked phone, and the relay still can't read your vehicle data."
                        )
                        valueRow(
                            icon: "qrcode",
                            color: .teal,
                            title: "Share Access Without Credentials",
                            detail: "Pair a partner's phone (even on a different Apple ID), an extra device, or Apple Watch with a 5-minute QR code — revocable per device without handing out automaker passwords or repeating MFA."
                        )
                        valueRow(
                            icon: "arrow.triangle.2.circlepath.circle.fill",
                            color: .blue,
                            title: "Cached Status & Central Renewals",
                            detail: "One server keeps fresh vehicle status cached and handles session renewals in one place instead of devices racing each other when tokens expire."
                        )
                    }
                }
                .padding(.vertical, 6)
            } header: {
                Text("Self-Hosted Server")
            }

            Section {
                Link(destination: Self.setupGuideURL) {
                    HStack(spacing: 12) {
                        Image(systemName: "book.pages.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Self-Hosting Setup Guide on GitHub")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("Instructions for Railway, Fly.io, and Tailscale on a Raspberry Pi or Mac")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Setup Guide")
            }
        }
        .navigationTitle("How It Works")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var flowPicker: some View {
        Picker("Packet Flow", selection: $selectedFlow.animation(.snappy(duration: 0.25))) {
            ForEach(DiagramFlowMode.allCases) { flow in
                Text(flow.rawValue).tag(flow)
            }
        }
        .pickerStyle(.segmented)
        .controlSize(.small)
    }

    private func valueRow(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 20, alignment: .center)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Animated Whole-System Architecture Diagram

private enum SystemNodeID: CaseIterable, Hashable {
    case devices
    case pushRelay
    case selfHostedServer
    case automaker
    case car

    var title: String {
        switch self {
        case .devices: "Your Devices"
        case .pushRelay: "Push Relay"
        case .selfHostedServer: "Your Server"
        case .automaker: "Automaker"
        case .car: "Your Car"
        }
    }

    var icon: String {
        switch self {
        case .devices: "ipad.and.iphone"
        case .pushRelay: "cloud.fill"
        case .selfHostedServer: "server.rack"
        case .automaker: "building.2.fill"
        case .car: "car.fill"
        }
    }

    var tint: Color {
        switch self {
        case .devices: .blue
        case .pushRelay: .teal
        case .selfHostedServer: .indigo
        case .automaker: .orange
        case .car: .primary
        }
    }

    /// Fixed 2D topology coordinates (0...1) with zero edge crossings across all 4 flows.
    var normalizedPosition: CGPoint {
        switch self {
        case .devices: CGPoint(x: 0.21, y: 0.18)
        case .pushRelay: CGPoint(x: 0.79, y: 0.18)
        case .selfHostedServer: CGPoint(x: 0.50, y: 0.50)
        case .automaker: CGPoint(x: 0.21, y: 0.82)
        case .car: CGPoint(x: 0.79, y: 0.82)
        }
    }
}

private struct PacketHop: Identifiable, Equatable {
    let id: Int
    let from: SystemNodeID
    let to: SystemNodeID
    let caption: String
    let icon: String
    let color: Color
    let badge: String?
}

private struct ServerArchitectureDiagramView: View {
    let mode: ServerConnectionMode
    let flow: DiagramFlowMode

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animationOrigin = Date()

    /// Duration of each animated packet hop in seconds.
    private let hopDuration: TimeInterval = 1.85
    /// Pause at the end of a full cycle before starting over.
    private let endPauseDuration: TimeInterval = 2.0

    private struct DiagramAnimationState {
        let hop: PacketHop
        let hopProgress: Double
        let isPausedAtEnd: Bool
        let pauseProgress: Double
        let cycleProgress: Double
    }

    private var hops: [PacketHop] {
        switch (mode, flow) {
        case (.direct, .commands):
            return [
                PacketHop(
                    id: 0, from: .devices, to: .automaker,
                    caption: "Device sends command directly to automaker",
                    icon: "bolt.fill", color: .blue, badge: nil
                ),
                PacketHop(
                    id: 1, from: .automaker, to: .car,
                    caption: "Automaker relays command to your car",
                    icon: "bolt.fill", color: .orange, badge: nil
                ),
                PacketHop(
                    id: 2, from: .car, to: .automaker,
                    caption: "Car reports updated vehicle status",
                    icon: "checkmark", color: .green, badge: nil
                ),
                PacketHop(
                    id: 3, from: .automaker, to: .devices,
                    caption: "Automaker returns fresh status to device",
                    icon: "checkmark", color: .green, badge: nil
                )
            ]

        case (.selfHosted, .commands):
            return [
                PacketHop(
                    id: 0, from: .devices, to: .selfHostedServer,
                    caption: "Device sends command to your server",
                    icon: "bolt.fill", color: .indigo, badge: nil
                ),
                PacketHop(
                    id: 1, from: .selfHostedServer, to: .automaker,
                    caption: "Server forwards via shared session",
                    icon: "bolt.fill", color: .indigo, badge: nil
                ),
                PacketHop(
                    id: 2, from: .automaker, to: .car,
                    caption: "Automaker relays command to your car",
                    icon: "bolt.fill", color: .orange, badge: nil
                ),
                PacketHop(
                    id: 3, from: .car, to: .automaker,
                    caption: "Car confirms updated status",
                    icon: "checkmark", color: .green, badge: nil
                ),
                PacketHop(
                    id: 4, from: .automaker, to: .selfHostedServer,
                    caption: "Server receives and caches status",
                    icon: "checkmark", color: .green, badge: nil
                ),
                PacketHop(
                    id: 5, from: .selfHostedServer, to: .devices,
                    caption: "Server updates your devices",
                    icon: "checkmark", color: .green, badge: nil
                )
            ]

        case (.direct, .liveActivities):
            return [
                PacketHop(
                    id: 0, from: .pushRelay, to: .devices,
                    caption: "Relay sends empty wake-up ping",
                    icon: "bell.fill", color: .teal, badge: "Wake"
                ),
                PacketHop(
                    id: 1, from: .devices, to: .automaker,
                    caption: "iPhone wakes and polls automaker",
                    icon: "arrow.triangle.2.circlepath", color: .blue, badge: nil
                ),
                PacketHop(
                    id: 2, from: .automaker, to: .car,
                    caption: "Automaker checks charging state",
                    icon: "battery.75percent", color: .orange, badge: nil
                ),
                PacketHop(
                    id: 3, from: .car, to: .automaker,
                    caption: "Car returns battery and charge power",
                    icon: "bolt.batteryblock.fill", color: .green, badge: nil
                ),
                PacketHop(
                    id: 4, from: .automaker, to: .devices,
                    caption: "iPhone updates Lock Screen privately",
                    icon: "checkmark", color: .green, badge: nil
                )
            ]

        case (.selfHosted, .liveActivities):
            return [
                PacketHop(
                    id: 0, from: .selfHostedServer, to: .automaker,
                    caption: "Server polls automaker on schedule",
                    icon: "arrow.triangle.2.circlepath", color: .indigo, badge: nil
                ),
                PacketHop(
                    id: 1, from: .automaker, to: .car,
                    caption: "Automaker checks charging state",
                    icon: "battery.75percent", color: .orange, badge: nil
                ),
                PacketHop(
                    id: 2, from: .car, to: .automaker,
                    caption: "Car returns battery and charge power",
                    icon: "bolt.batteryblock.fill", color: .green, badge: nil
                ),
                PacketHop(
                    id: 3, from: .automaker, to: .selfHostedServer,
                    caption: "Server seals update with your key",
                    icon: "lock.fill", color: .indigo, badge: nil
                ),
                PacketHop(
                    id: 4, from: .selfHostedServer, to: .pushRelay,
                    caption: "Server sends sealed update to relay",
                    icon: "lock.fill", color: .indigo, badge: "Sealed"
                ),
                PacketHop(
                    id: 5, from: .pushRelay, to: .devices,
                    caption: "Relay delivers straight to Lock Screen",
                    icon: "lock.fill", color: .teal, badge: "Sealed"
                )
            ]
        }
    }

    private var activeNodes: Set<SystemNodeID> {
        var set = Set<SystemNodeID>()
        for hop in hops {
            set.insert(hop.from)
            set.insert(hop.to)
        }
        return set
    }

    private var activeUndirectedEdges: Set<EdgeKey> {
        Set(hops.map { EdgeKey($0.from, $0.to) })
    }

    private static let allTopologyEdges: [EdgeKey] = [
        EdgeKey(.devices, .pushRelay),
        EdgeKey(.devices, .automaker),
        EdgeKey(.automaker, .car),
        EdgeKey(.devices, .selfHostedServer),
        EdgeKey(.selfHostedServer, .automaker),
        EdgeKey(.selfHostedServer, .pushRelay)
    ]

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let state = animationState(at: timeline.date)
            VStack(spacing: 8) {
                GeometryReader { proxy in
                    let size = proxy.size
                    ZStack {
                        // 1. Topology connections (background dashed + active highlighted)
                        Canvas { context, canvasSize in
                            drawConnections(
                                in: &context,
                                size: canvasSize,
                                activeHop: state.hop,
                                progress: state.hopProgress,
                                isPausedAtEnd: state.isPausedAtEnd
                            )
                        }

                        // 2. All 5 fixed system nodes
                        ForEach(SystemNodeID.allCases, id: \.self) { node in
                            let pos = point(for: node, in: size)
                            let isInFlow = activeNodes.contains(node)
                            let isReceiving = !reduceMotion && !state.isPausedAtEnd && state.hop.to == node && state.hopProgress > 0.72
                            let isSending = !reduceMotion && !state.isPausedAtEnd && state.hop.from == node && state.hopProgress < 0.28
                            let isCompletedDestination = !reduceMotion && state.isPausedAtEnd && state.hop.to == node && state.pauseProgress < 0.75
                            let isPulsing = isReceiving || isSending || isCompletedDestination

                            systemNodeView(
                                node: node,
                                isActiveInFlow: isInFlow,
                                isHighlightedServer: node == .selfHostedServer && mode == .selfHosted,
                                isPulsing: isPulsing,
                                pulseColor: state.isPausedAtEnd ? .green : state.hop.color
                            )
                            .position(pos)
                        }

                        // 3. Animated traveling packet along the active hop (hidden during end pause)
                        if !reduceMotion && !state.isPausedAtEnd {
                            let start = point(for: state.hop.from, in: size)
                            let end = point(for: state.hop.to, in: size)
                            let eased = smoothstep(state.hopProgress)
                            let packetPos = CGPoint(
                                x: start.x + (end.x - start.x) * eased,
                                y: start.y + (end.y - start.y) * eased
                            )

                            packetView(hop: state.hop)
                                .position(packetPos)
                        }
                    }
                }
                .frame(height: 224)

                // 4. Live synchronized step caption & hop progress dots (fixed height to prevent jitter)
                VStack(spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: state.isPausedAtEnd ? "checkmark.circle.fill" : state.hop.icon)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(state.isPausedAtEnd ? .green : state.hop.color)
                            .frame(width: 16, height: 16)

                        Text(state.isPausedAtEnd ? "Cycle complete · Repeating…" : state.hop.caption)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(state.isPausedAtEnd ? .secondary : .primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)

                        Spacer(minLength: 4)

                        HStack(spacing: 3) {
                            ForEach(hops) { hop in
                                let isCurrent = !state.isPausedAtEnd && hop.id == state.hop.id
                                let isCompleted = state.isPausedAtEnd || hop.id < state.hop.id
                                Capsule()
                                    .fill(
                                        isCurrent
                                            ? state.hop.color
                                            : (isCompleted ? Color.green.opacity(0.65) : Color.primary.opacity(0.15))
                                    )
                                    .frame(width: isCurrent ? 10 : 4, height: 4)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(.tertiarySystemGroupedBackground))
                    )

                    // 5. Continuous cycle progress bar: fills across hops, then smoothly unfills during the end pause
                    GeometryReader { barProxy in
                        let unfillT = max(0, min(1, (state.pauseProgress - 0.25) / 0.75))
                        let barFillFraction = state.isPausedAtEnd
                            ? (1.0 - smoothstep(unfillT))
                            : state.cycleProgress
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.10))
                            if barFillFraction > 0.005 {
                                Capsule()
                                    .fill(state.isPausedAtEnd ? Color.green : state.hop.color)
                                    .frame(width: max(3, barProxy.size.width * barFillFraction))
                            }
                        }
                    }
                    .frame(height: 3)
                    .padding(.horizontal, 2)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .onChange(of: mode) { _, _ in animationOrigin = Date() }
        .onChange(of: flow) { _, _ in animationOrigin = Date() }
    }

    private func animationState(at date: Date) -> DiagramAnimationState {
        let currentHops = hops
        guard !currentHops.isEmpty else {
            return DiagramAnimationState(
                hop: PacketHop(id: 0, from: .devices, to: .automaker, caption: "", icon: "bolt.fill", color: .blue, badge: nil),
                hopProgress: 0.5,
                isPausedAtEnd: false,
                pauseProgress: 0,
                cycleProgress: 0.5
            )
        }
        if reduceMotion {
            let previewIndex = min(currentHops.count - 1, mode == .selfHosted && flow == .liveActivities ? 4 : 0)
            return DiagramAnimationState(
                hop: currentHops[previewIndex],
                hopProgress: 0.5,
                isPausedAtEnd: false,
                pauseProgress: 0,
                cycleProgress: Double(previewIndex + 1) / Double(currentHops.count)
            )
        }
        let elapsed = max(0, date.timeIntervalSince(animationOrigin))
        let activeDuration = hopDuration * Double(currentHops.count)
        let totalDuration = activeDuration + endPauseDuration
        let cycleTime = elapsed.truncatingRemainder(dividingBy: totalDuration)

        if cycleTime >= activeDuration {
            let pauseProgress = min(1, max(0, (cycleTime - activeDuration) / endPauseDuration))
            return DiagramAnimationState(
                hop: currentHops[currentHops.count - 1],
                hopProgress: 1.0,
                isPausedAtEnd: true,
                pauseProgress: pauseProgress,
                cycleProgress: 1.0
            )
        }

        let index = min(currentHops.count - 1, Int(cycleTime / hopDuration))
        let localProgress = (cycleTime - Double(index) * hopDuration) / hopDuration
        let cycleProgress = cycleTime / activeDuration
        return DiagramAnimationState(
            hop: currentHops[index],
            hopProgress: max(0, min(1, localProgress)),
            isPausedAtEnd: false,
            pauseProgress: 0,
            cycleProgress: max(0, min(1, cycleProgress))
        )
    }

    private func point(for node: SystemNodeID, in size: CGSize) -> CGPoint {
        let norm = node.normalizedPosition
        return CGPoint(x: norm.x * size.width, y: norm.y * size.height)
    }

    private func smoothstep(_ t: Double) -> Double {
        let clamped = max(0, min(1, t))
        return clamped * clamped * (3 - 2 * clamped)
    }

    private func drawConnections(
        in context: inout GraphicsContext,
        size: CGSize,
        activeHop: PacketHop,
        progress: Double,
        isPausedAtEnd: Bool
    ) {
        let activeEdgeSet = activeUndirectedEdges
        let currentHopEdge = EdgeKey(activeHop.from, activeHop.to)

        for edge in Self.allTopologyEdges {
            let p1 = point(for: edge.a, in: size)
            let p2 = point(for: edge.b, in: size)
            var path = Path()
            path.move(to: p1)
            path.addLine(to: p2)

            if activeEdgeSet.contains(edge) {
                let isCurrent = !isPausedAtEnd && edge == currentHopEdge
                context.stroke(
                    path,
                    with: .color(isCurrent ? activeHop.color.opacity(0.45) : Color.primary.opacity(0.20)),
                    style: StrokeStyle(lineWidth: isCurrent ? 2.5 : 1.75, lineCap: .round)
                )
            } else {
                context.stroke(
                    path,
                    with: .color(Color.primary.opacity(0.08)),
                    style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3, 4])
                )
            }
        }

        // Draw glowing animated trail behind the active packet
        if !reduceMotion && !isPausedAtEnd {
            let start = point(for: activeHop.from, in: size)
            let end = point(for: activeHop.to, in: size)
            let headT = smoothstep(progress)
            let tailT = max(0, headT - 0.28)
            let tailPoint = CGPoint(
                x: start.x + (end.x - start.x) * tailT,
                y: start.y + (end.y - start.y) * tailT
            )
            let headPoint = CGPoint(
                x: start.x + (end.x - start.x) * headT,
                y: start.y + (end.y - start.y) * headT
            )
            var trail = Path()
            trail.move(to: tailPoint)
            trail.addLine(to: headPoint)
            context.stroke(
                trail,
                with: .linearGradient(
                    Gradient(colors: [activeHop.color.opacity(0.0), activeHop.color.opacity(0.85)]),
                    startPoint: tailPoint,
                    endPoint: headPoint
                ),
                style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
            )
        }
    }

    private func systemNodeView(
        node: SystemNodeID,
        isActiveInFlow: Bool,
        isHighlightedServer: Bool,
        isPulsing: Bool,
        pulseColor: Color
    ) -> some View {
        VStack(spacing: 3) {
            Image(systemName: node.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isActiveInFlow ? node.tint : Color.secondary.opacity(0.45))
                .frame(height: 19)
            Text(node.title)
                .font(.system(size: 10, weight: isHighlightedServer || isPulsing ? .bold : .medium))
                .foregroundStyle(isActiveInFlow ? Color.primary : Color.secondary.opacity(0.55))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(width: 86, height: 48)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color(.tertiarySystemGroupedBackground))
                if isHighlightedServer {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(node.tint.opacity(0.14))
                }
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    isPulsing
                        ? pulseColor.opacity(0.85)
                        : (isHighlightedServer ? node.tint.opacity(0.45) : (isActiveInFlow ? Color.primary.opacity(0.10) : Color.primary.opacity(0.06))),
                    style: StrokeStyle(
                        lineWidth: isPulsing ? 1.8 : 1.0,
                        dash: (node == .selfHostedServer && !isActiveInFlow) ? [4, 3] : []
                    )
                )
        )
        .shadow(color: isPulsing ? pulseColor.opacity(0.28) : .clear, radius: 6, x: 0, y: 0)
        .opacity(isActiveInFlow ? 1.0 : 0.65)
    }

    private func packetView(hop: PacketHop) -> some View {
        HStack(spacing: 3) {
            Image(systemName: hop.icon)
                .font(.system(size: 9, weight: .bold))
            if let badge = hop.badge {
                Text(badge)
                    .font(.system(size: 8.5, weight: .bold))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, hop.badge != nil ? 6 : 5)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(hop.color)
        )
        .shadow(color: hop.color.opacity(0.55), radius: 5, x: 0, y: 0)
    }
}

private struct EdgeKey: Hashable {
    let a: SystemNodeID
    let b: SystemNodeID

    init(_ first: SystemNodeID, _ second: SystemNodeID) {
        let all = SystemNodeID.allCases
        let i1 = all.firstIndex(of: first) ?? 0
        let i2 = all.firstIndex(of: second) ?? 0
        if i1 <= i2 {
            a = first
            b = second
        } else {
            a = second
            b = first
        }
    }
}
