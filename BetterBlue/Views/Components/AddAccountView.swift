//
//  AddAccountView.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 8/25/25.
//

import BetterBlueKit
import SwiftData
import SwiftUI
import WidgetKit

struct ErrorBox: View {
    let headline: String
    let detail: AttributedString?
    let backgroundColor: Color
    let icon: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(backgroundColor)

            VStack(alignment: .leading, spacing: 6) {
                Text(headline)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundColor(.primary)

                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background {
            RoundedRectangle(cornerRadius: 12)
                .fill(backgroundColor.opacity(0.1))
                .stroke(backgroundColor.opacity(0.3), lineWidth: 1)
        }
        .padding(.top, 8)
    }
}

struct AddAccountView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query private var existingAccounts: [BBAccount]
    @State private var username = ""
    @State private var password = ""
    @State private var refreshToken = ""
    @State private var pin = ""
    @State private var selectedBrand: Brand = .hyundai
    @State private var selectedRegion: Region = .usa
    @State private var isLoading = false
    /// Hyundai Europe only. When true the user signs in with a
    /// pre-generated refresh token instead of a password.
    @State private var useToken: Bool = false
    /// Drives the "Use Refresh Token" confirmation sheet. We require
    /// an explicit confirm step because switching INTO refresh-token
    /// mode is the rare path — most users don't know what one is and
    /// could tap it accidentally. Switching back to Password mode is
    /// instant (no sheet).
    @State private var showingRefreshTokenInfo: Bool = false
    @State private var selectedSelfHostedServerURL: String?
    /// Defaults to ON for new accounts (onboarding); existing users who already
    /// configured diagnostics keep their saved preference.
    @State private var shareDiagnostics: Bool = true
    @State private var hasInitializedDiagnosticsToggle = false
    @State private var showingDiagnosticsInfo = false
    @State private var showingRegionalStatus = false
    @State private var statusService = RegionalStatusService.shared
    /// Populated when login or first vehicle-load fails so the form can
    /// render a full `ErrorDetailsView` (headline + summary + technical
    /// details collapsed by default).
    @State private var saveError: ActionError?

    // MFA State
    @State private var mfaState = MFAFlowState()
    @State private var mfaAccount: BBAccount?

    @State private var fakeVehicles: [BBVehicle] = []

    /// Debug-only: force the fake-account creation to fail so the
    /// `ErrorDetailsView` card on this screen can be previewed without
    /// needing a real Hyundai/Kia outage. Shown as a toggle under the
    /// fake-vehicle configuration section when the fake brand is
    /// selected.
    @State private var simulateLoginFailure: Bool = false

    // Focus states for keyboard navigation
    @FocusState private var focusedField: AddAccountField?

    enum AddAccountField: CaseIterable {
        case username, password, pin, refreshToken
    }

    private var availableBrands: [Brand] {
        Brand.availableBrands(for: username, password: password)
    }

    private var isTestAccount: Bool {
        BetterBlueKit.isTestAccount(username: username, password: password)
    }

    /// BetterBlueKit has no client for an unsupported brand/region pair,
    /// and the app factory would fall back to an empty fake client, so
    /// "sign-in" would succeed with no vehicles. Don't offer to add one.
    private var isSupportedSelection: Bool {
        selectedBrand == .fake || isTestAccount
            || supportedRegions(for: selectedBrand).contains(selectedRegion)
    }

    /// This login is already an account. A second copy only hurts: it keeps
    /// signing in on its own, and widgets and intents find cars by VIN, so
    /// they can land on whichever copy is broken. Change Password and Reset
    /// Session on the existing account cover every reason to re-add it.
    private var isDuplicate: Bool {
        let key = BBAccount.loginKey(brand: selectedBrand, region: selectedRegion, username: username)
        return existingAccounts.contains { $0.loginKey == key }
    }

    var body: some View {
        Form {
            serviceConfigurationSection
            accountInformationSection
            diagnosticsSection
            fakeVehicleConfigurationSection
            debugFailureSection

            if let saveError {
                Section {
                    ErrorDetailsView(error: saveError)
                }
            }
        }
        .navigationTitle("Add Account")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Add") {
                    Task {
                        await addAccount()
                    }
                }
                .disabled(!canSubmit)
            }
        }
        .disabled(isLoading)
        .overlay {
            if isLoading {
                LoadingOverlayView(brandName: selectedBrand.displayName)
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.8).combined(with: .opacity),
                        removal: .scale(scale: 1.1).combined(with: .opacity),
                    ))
                    .animation(.spring(response: 0.4, dampingFraction: 0.8), value: isLoading)
            }
        }
        .mfaFlow(state: mfaState)
        .sheet(isPresented: $showingRefreshTokenInfo) {
            RefreshTokenInfoSheet {
                useToken = true
                // Drop the user straight onto the new field so they
                // can paste in their token immediately. Schedule
                // after the dismiss animation so SwiftUI doesn't
                // race the focus update against the sheet teardown.
                DispatchQueue.main.async {
                    focusedField = .refreshToken
                }
            }
        }
        .sheet(isPresented: $showingDiagnosticsInfo) {
            DiagnosticsInfoSheet()
        }
        .sheet(isPresented: $showingRegionalStatus) {
            NavigationStack {
                RegionalStatusView(showDoneButton: true)
            }
        }
        .task {
            await statusService.fetchIfNeeded()
        }
        .onAppear {
            if !hasInitializedDiagnosticsToggle {
                let settings = AppSettings.shared
                if existingAccounts.isEmpty || !settings.hasConfiguredDiagnostics {
                    shareDiagnostics = true
                } else {
                    shareDiagnostics = settings.shareAnonymousDiagnostics
                }
                hasInitializedDiagnosticsToggle = true
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["SIM_TELEMETRY_VIEW"] == nil {
                focusedField = .username
            }
            #else
            focusedField = .username
            #endif
        }
    }

    // MARK: - Extracted View Sections

    @ViewBuilder
    private var serviceConfigurationSection: some View {
        Section {
            Picker("Brand", selection: $selectedBrand) {
                ForEach(availableBrands, id: \.self) { brand in
                    Text(brand.displayName).tag(brand)
                }
            }
            .pickerStyle(MenuPickerStyle())
            .onChange(of: isTestAccount) { _, newValue in
                if newValue, availableBrands.contains(.fake) {
                    selectedBrand = .fake
                } else if !availableBrands.contains(selectedBrand) {
                    selectedBrand = availableBrands.first ?? .hyundai
                }
            }
            .onChange(of: selectedBrand) { _, newValue in
                if !(newValue == .hyundai && selectedRegion == .europe) {
                    useToken = false
                }
                if newValue == .fake && username.isEmpty && password.isEmpty {
                    username = "fake-\(UUID().uuidString.prefix(8).lowercased())@betterblue.com"
                    password = "betterblue"
                }
            }

            // Only show region picker for non-fake accounts
            if selectedBrand != .fake {
                Picker("Region", selection: $selectedRegion) {
                    ForEach(Region.allCases, id: \.self) { region in
                        Text(region.displayNameWithFlag).tag(region)
                    }
                }
                .pickerStyle(MenuPickerStyle())
                .onChange(of: selectedRegion) { _, newRegion in
                    if !(selectedBrand == .hyundai && newRegion == .europe) {
                        useToken = false
                    }
                }

                NavigationLink {
                    SelfHostedServerView(
                        selectedServerURL: $selectedSelfHostedServerURL,
                        onImportedServerAccounts: {
                            dismiss()
                        }
                    )
                } label: {
                    HStack {
                        Label("Server Settings", systemImage: "server.rack")
                        Spacer()
                        if let serverURL = selectedSelfHostedServerURL,
                           SelfHostedConfig.isPaired(serverURL: serverURL) {
                            Text("Self-Hosted")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            Text("Direct")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if isSupportedSelection {
                    RegionalStatusBannerRow(
                        brand: selectedBrand,
                        region: selectedRegion,
                        entry: statusService.entry(for: selectedBrand, region: selectedRegion),
                        isLoading: statusService.isLoading
                    ) {
                        showingRegionalStatus = true
                    }
                }
            }
        } header: {
            Text("Service Configuration")
                    } footer: {
                        if betaRegions(for: selectedBrand).contains(selectedRegion) {
                            let regionDetail = try? AttributedString(markdown: "If you experience issues, please report them on the [Github page](https://github.com/schmidtwmark/BetterBlueKit).")
                            ErrorBox(headline: "\(selectedBrand.displayName) \(selectedRegion.displayName) is in BETA", detail: regionDetail, backgroundColor: .blue, icon: "hammer.circle")
                        } else if !supportedRegions(for: selectedBrand).contains(selectedRegion) {
                            let regionDetail = try? AttributedString(
                                markdown: "If you'd like to help bring BetterBlue to your region, " +
                                          "please consider [contributing to the open source project]" +
                                          "(https://github.com/schmidtwmark/BetterBlueKit)."
                            )
                            ErrorBox(headline: "\(selectedBrand.displayName) \(selectedRegion.displayName) is unsupported.", detail: regionDetail, backgroundColor: .orange, icon: "exclamationmark.triangle")
                        }        }
    }

    @ViewBuilder
    private var accountInformationSection: some View {
        Section {
            HStack {
                Text("Username")
                Spacer()
                TextField("", text: $username)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .multilineTextAlignment(.trailing)
                    .focused($focusedField, equals: .username)
                    .submitLabel(.next)
                    .onSubmit {
                        focusedField = useToken ? .refreshToken : .password
                    }
            }


            if useToken {
                HStack {
                    Text("Refresh Token")
                    Spacer()
                    SecureField("", text: $refreshToken)
                        .multilineTextAlignment(.trailing)
                        .focused($focusedField, equals: .refreshToken)
                        .submitLabel(.done)
                        .onSubmit {
                            if requiresPin(brand: selectedBrand, region: selectedRegion) {
                                focusedField = .pin
                            } else {
                                Task {
                                    await addAccount()
                                }
                            }
                        }
                }
            } else {
                HStack {
                    Text("Password")
                    Spacer()
                    SecureField("", text: $password)
                        .multilineTextAlignment(.trailing)
                        .focused($focusedField, equals: .password)
                        .submitLabel(requiresPin(brand: selectedBrand, region: selectedRegion) ? .next : .done)
                        .onSubmit {
                            if requiresPin(brand: selectedBrand, region: selectedRegion) {
                                focusedField = .pin
                            } else {
                                Task {
                                    await addAccount()
                                }
                            }
                        }
                }
            }

            // Per-(brand, region) gating — BetterBlueKit owns the
            // matrix of which combinations actually require a PIN.
            // Today: Hyundai USA / Canada / EU, Kia EU, and Genesis USA / Canada.
            if requiresPin(brand: selectedBrand, region: selectedRegion) {
                HStack {
                    Text("PIN")
                    Spacer()
                    SecureField("", text: $pin)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .focused($focusedField, equals: .pin)
                        .submitLabel(.done)
                        .onSubmit {
                            Task {
                                await addAccount()
                            }
                        }
                }
            }

        } header: {
            HStack {
                Text("Account Information")
                Spacer()
                // Refresh-token toggle moved to the section header so
                // the field block stays a clean credentials form. Only
                // Hyundai Europe offers refresh-token auth, so hide
                // for everyone else.
                if selectedBrand == .hyundai && selectedRegion == .europe {
                    Button {
                        if useToken {
                            // Switching back to password is the common
                            // case — no confirmation needed.
                            useToken = false
                        } else {
                            // Switching INTO refresh-token mode opens
                            // an explainer sheet first.
                            showingRefreshTokenInfo = true
                        }
                    } label: {
                        Text(useToken ? "Use Password" : "Use Refresh Token")
                            .expandedTapTarget()
                    }
                    .font(.caption)
                    .textCase(nil)
                }
            }
        } footer: {
            if isDuplicate {
                ErrorBox(
                    headline: "This account is already added.",
                    detail: AttributedString(
                        "If it stopped working, open it in Settings and use Change Password or Reset Session."
                    ),
                    backgroundColor: .orange,
                    icon: "person.2"
                )
            } else if selectedBrand == .fake {
                Text("Using test account - fake data will be used")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("BetterBlue requires an active Hyundai BlueLink, Kia Connect, or Genesis Connect subscription.")
                    Text("BetterBlue stores your credentials securely on your device and in iCloud.")

                    let link = "[GitHub](https://github.com/schmidtwmark/BetterBlue)"
                    if let openSourceString = try? AttributedString(
                        markdown: "BetterBlue is fully open source. To view the source code, visit \(link).") {
                        Text(openSourceString)
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private var diagnosticsSection: some View {
        if selectedBrand != .fake && !isTestAccount {
            Section {
                Toggle("Share Anonymous Diagnostics", isOn: $shareDiagnostics)
            } header: {
                Text("Diagnostics")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        "Shares anonymous success and error counts by brand, region, and app version to power the community status page and catch regional breakages—never your VIN, account, or location."
                    )
                    Button("Learn what is sent") {
                        showingDiagnosticsInfo = true
                    }
                    .font(.caption)
                }
            }
        }
    }

    @ViewBuilder
    private var fakeVehicleConfigurationSection: some View {
        // Fake Vehicle Configuration Section
        if selectedBrand == .fake {
            FakeVehicleListView(vehicles: $fakeVehicles, accountId: nil)
        }
    }

    /// Shown only for the fake brand (or when the current credentials
    /// pattern-match the test account). Toggle simulates the login
    /// throwing, so the on-screen `ErrorDetailsView` card can be
    /// previewed without needing real API credentials.
    @ViewBuilder
    private var debugFailureSection: some View {
        if selectedBrand == .fake || isTestAccount {
            Section {
                Toggle("Fail Account Creation", isOn: $simulateLoginFailure)
            } header: {
                Text("Debug")
            } footer: {
                Text("When on, tapping Add throws an `invalidCredentials` error before the fake client runs. Use this to preview the error card on this screen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var canSubmit: Bool {
        let hasActiveCredential = useToken ? !refreshToken.isEmpty : !password.isEmpty
        let hasRequiredPin = !requiresPin(brand: selectedBrand, region: selectedRegion) || !pin.isEmpty
        return !username.isEmpty
            && hasActiveCredential
            && hasRequiredPin
            && isSupportedSelection
            && !isDuplicate
            && !isLoading
    }

    private func addAccount() async {
        // The Return-key paths call this directly, bypassing the
        // disabled Add button — enforce the exact same validation.
        guard canSubmit else { return }
        isLoading = true
        saveError = nil

        let bbAccount = BBAccount(
            username: username,
            password: useToken ? "" : password,
            refreshToken: useToken ? refreshToken : "",
            pin: pin,
            brand: selectedBrand,
            region: selectedRegion
        )
        if selectedBrand != .fake && !isTestAccount,
           let serverURL = selectedSelfHostedServerURL,
           SelfHostedConfig.isPaired(serverURL: serverURL) {
            bbAccount.selfHostedServerURL = serverURL
        }

        // Debug short-circuit: throw before we even hit the fake client so
        // the error-details card on this screen renders against a known
        // error shape. Only available for the fake brand (or test
        // credentials) — no way to reach this for real Hyundai/Kia sign-in.
        if simulateLoginFailure, selectedBrand == .fake || isTestAccount {
            await MainActor.run {
                saveError = ActionError(
                    action: "Sign in to \(selectedBrand.displayName)",
                    error: APIError.invalidCredentials(
                        "Simulated account-creation failure (debug toggle on).",
                        apiName: "FakeAPI"
                    ),
                    accountId: bbAccount.id
                )
                isLoading = false
            }
            return
        }

        if selectedBrand != .fake && !isTestAccount {
            AppSettings.shared.applyDiagnosticsConsent(shareDiagnostics)
        }

        do {
            try await bbAccount.initialize(modelContext: modelContext)
            // If successful immediately:
            await saveAndFinish(account: bbAccount)
        } catch {
            await MainActor.run {
                // MFA is handled out-of-band via the MFA sheet, not as an
                // error — keep that branch separate so we don't render
                // "Sign in failed" while the verification prompt is open.
                if let apiError = error as? APIError, apiError.errorType == .requiresMFA {
                    self.mfaAccount = bbAccount
                    mfaState.start(from: apiError, account: bbAccount) { [self] in
                        await saveAndFinish(account: bbAccount)
                    } onCancel: { [self] in
                        isLoading = false
                        mfaAccount = nil
                    }
                    return
                }

                saveError = ActionError(
                    action: "Sign in to \(selectedBrand.displayName)",
                    error: error,
                    accountId: bbAccount.id
                )
                isLoading = false
            }
        }
    }

    private func saveAndFinish(account: BBAccount) async {
        do {
            modelContext.insert(account)
            try modelContext.save()

            for fakeVehicle in fakeVehicles {
                fakeVehicle.accountId = account.id
                BBLogger.debug(.app, "AddAccountView: Inserting vehicle \(fakeVehicle.vin)")
                if fakeVehicle.modelContext == nil {
                    modelContext.insert(fakeVehicle)
                }
                fakeVehicle.account = account
            }
            try modelContext.save()

            try await account.loadVehicles(modelContext: modelContext)

            await MainActor.run {
                isLoading = false
                dismiss()
            }
        } catch {
            // Roll back the inserted account on loadVehicles failure so
            // `isDuplicate` doesn't lock out retrying.
            modelContext.delete(account)
            try? modelContext.save()
            await MainActor.run {
                saveError = ActionError(
                    action: "Load vehicles",
                    error: error,
                    accountId: account.id
                )
                isLoading = false
            }
        }
    }
}

#Preview("Add Account") {
    NavigationView {
        AddAccountView()
    }
    .modelContainer(for: [BBAccount.self, BBVehicle.self, ClimatePreset.self, BBHTTPLog.self])
}

#Preview("Add Account with Warning") {
    struct PreviewWrapper: View {
        @State private var selectedRegion: Region = .canada
        @State private var selectedBrand: Brand = .hyundai

        var body: some View {
            NavigationView {
                AddAccountView()
            }
            .onAppear {
                // This would show the warning state in the preview
            }
        }
    }

    return PreviewWrapper()
        .modelContainer(for: [BBAccount.self, BBVehicle.self, ClimatePreset.self, BBHTTPLog.self])
}

#Preview("Add Europe Account") {
    struct PreviewWrapper: View {
        @State private var selectedRegion: Region = .europe
        @State private var selectedBrand: Brand = .hyundai
        
        var body: some View {
            NavigationView {
                AddAccountView()
            }
            .onAppear {
                
            }
        }
    }
    return PreviewWrapper()
        .modelContainer(for: [BBAccount.self, BBVehicle.self, ClimatePreset.self, BBHTTPLog.self])
}
