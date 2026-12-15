//
//  MFAFlowView.swift
//  BetterBlue
//
//  Shared MFA (Multi-Factor Authentication) flow components
//

import BetterBlueKit
import SwiftUI

// MARK: - MFA Navigation Path

enum MFANavigationDestination: Hashable {
    case verification
}

// MARK: - MFA Flow State

@MainActor @Observable
final class MFAFlowState {
    var isPresented = false
    var navigationPath = NavigationPath()
    var code = ""
    var xid: String?
    var otpKey: String?
    var email: String?
    var phone: String?
    var notifyType: String?
    var isSendingCode = false
    var isResendingCode = false
    var isVerifying = false
    /// Populated when a send/verify attempt fails. Rendered by the sheet
    /// as a full `ErrorDetailsView` (headline + summary + collapsible
    /// technical details) rather than a single opaque string.
    var actionError: ActionError?

    private var account: BBAccount?
    private var onSuccess: (() async -> Void)?
    private var onCancel: (() -> Void)?
    private var activeTask: Task<Void, Never>?

    var brandDisplayName: String {
        account?.brandEnum.displayName ?? "vehicle"
    }

    var canChangeMethod: Bool {
        email != nil && phone != nil
    }

    var deliveryDescription: String {
        if notifyType == "SMS", let phone {
            return "text message to \(phone)"
        } else if notifyType == "EMAIL", let email {
            return "email to \(email)"
        } else {
            return "email or phone"
        }
    }

    /// Start MFA flow from an APIError
    func start(
        from error: APIError,
        account: BBAccount,
        onSuccess: @escaping () async -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        guard let userInfo = error.userInfo else {
            BBLogger.error(.mfa, "MFA error missing userInfo: \(error)")
            onCancel?()
            return
        }

        activeTask?.cancel()
        activeTask = nil
        self.account = account
        self.onSuccess = onSuccess
        self.onCancel = onCancel

        xid = userInfo["xid"]
        otpKey = userInfo["otpKey"]
        email = userInfo["email"]
        phone = userInfo["phone"]
        code = ""
        actionError = nil
        isSendingCode = false
        isResendingCode = false
        isVerifying = false
        navigationPath = NavigationPath()

        BBLogger.info(.mfa, "MFA flow started - hasEmail: \(email != nil), hasPhone: \(phone != nil)")

        // If only one option, send code directly and show verification
        if phone != nil && email == nil {
            sendCode(notifyType: "SMS", showPickerFirst: false)
        } else if email != nil && phone == nil {
            sendCode(notifyType: "EMAIL", showPickerFirst: false)
        } else if phone != nil || email != nil {
            // Show method picker first
            isPresented = true
        } else {
            BBLogger.error(.mfa, "MFA required but no contact options available")
            onCancel?()
        }
    }

    func sendCode(notifyType: String, isResend: Bool = false, showPickerFirst: Bool = true) {
        guard !isSendingCode && !isResendingCode else { return }
        guard let account, let xid else {
            actionError = ActionError(
                action: "Start verification",
                error: APIError(message: "MFA context missing")
            )
            return
        }

        if isResend {
            isResendingCode = true
        } else {
            isSendingCode = true
        }

        activeTask?.cancel()
        activeTask = Task {
            let method: MFAMethod = notifyType == "EMAIL" ? .email : .sms
            do {
                try await account.sendMFA(otpKey: otpKey ?? "", xid: xid, method: method)
                guard !Task.isCancelled else { return }
                self.notifyType = notifyType
                self.isSendingCode = false
                self.isResendingCode = false
                self.actionError = nil

                if !isResend {
                    if showPickerFirst {
                        navigationPath.append(MFANavigationDestination.verification)
                    } else {
                        isPresented = true
                        try? await Task.sleep(for: .milliseconds(100))
                        guard !Task.isCancelled else { return }
                        navigationPath.append(MFANavigationDestination.verification)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let actionName = method == .email
                    ? "Send verification code by email"
                    : "Send verification code by SMS"
                self.actionError = ActionError(
                    action: actionName,
                    error: error,
                    accountId: account.id
                )
                self.isSendingCode = false
                self.isResendingCode = false
                if !isPresented {
                    isPresented = true
                }
            }
        }
    }

    func verify() {
        guard !isVerifying, let account, let xid else { return }

        isVerifying = true
        actionError = nil

        activeTask?.cancel()
        activeTask = Task {
            do {
                try await account.verifyMFA(otpKey: otpKey ?? "", xid: xid, otp: code)
                guard !Task.isCancelled else { return }
                isPresented = false
                navigationPath = NavigationPath()
                code = ""
                isVerifying = false
                await onSuccess?()
            } catch {
                guard !Task.isCancelled else { return }
                isVerifying = false
                actionError = ActionError(
                    action: "Verify code",
                    error: error,
                    accountId: account.id
                )
            }
        }
    }

    func cancel() {
        activeTask?.cancel()
        activeTask = nil
        isPresented = false
        navigationPath = NavigationPath()
        code = ""
        actionError = nil
        isSendingCode = false
        isResendingCode = false
        isVerifying = false
        onCancel?()
    }
}

// MARK: - MFA Flow Sheet Content

struct MFAFlowSheet: View {
    @Bindable var state: MFAFlowState

    var body: some View {
        NavigationStack(path: $state.navigationPath) {
            MFAMethodPickerView(state: state)
                .navigationDestination(for: MFANavigationDestination.self) { destination in
                    switch destination {
                    case .verification:
                        MFAVerificationView(state: state)
                    }
                }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled()
    }
}

// MARK: - MFA Method Picker View

struct MFAMethodPickerView: View {
    @Bindable var state: MFAFlowState

    var body: some View {
        Form {
            Section {
                Text("Your \(state.brandDisplayName) account requires verification. Select where to send the code.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } header: {
                Text("Verification Required")
            }

            Section {
                if let phone = state.phone {
                    Button {
                        state.sendCode(notifyType: "SMS")
                    } label: {
                        HStack {
                            Image(systemName: "message.fill")
                                .foregroundColor(.green)
                            VStack(alignment: .leading) {
                                Text("Text Message (SMS)")
                                    .foregroundColor(.primary)
                                Text(phone)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            if state.isSendingCode {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(state.isSendingCode)
                }

                if let email = state.email {
                    Button {
                        state.sendCode(notifyType: "EMAIL")
                    } label: {
                        HStack {
                            Image(systemName: "envelope.fill")
                                .foregroundColor(.blue)
                            VStack(alignment: .leading) {
                                Text("Email")
                                    .foregroundColor(.primary)
                                Text(email)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            if state.isSendingCode {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(state.isSendingCode)
                }
            } header: {
                Text("Send Code To")
            }

            if let actionError = state.actionError {
                Section {
                    ErrorDetailsView(error: actionError)
                }
            }
        }
        .navigationTitle("Verify Account")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    state.cancel()
                }
            }
        }
    }
}

// MARK: - MFA Verification View

struct MFAVerificationView: View {
    @Bindable var state: MFAFlowState
    @FocusState private var codeFieldFocused: Bool

    var body: some View {
        Form {
            Section {
                Text("Please enter the verification code sent via \(state.deliveryDescription).")
                    .font(.caption)
                    .foregroundColor(.secondary)

                TextField("Verification Code", text: $state.code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .focused($codeFieldFocused)
                    .onSubmit {
                        if !state.code.isEmpty && !state.isVerifying {
                            state.verify()
                        }
                    }
                    .disabled(state.isVerifying)
            } header: {
                Text("Enter Code")
            }

            Section {
                Button {
                    if let notifyType = state.notifyType {
                        state.sendCode(notifyType: notifyType, isResend: true)
                    }
                } label: {
                    HStack {
                        Image(systemName: "arrow.clockwise")
                        Text("Resend Code")
                        if state.isResendingCode {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(state.notifyType == nil || state.isResendingCode || state.isVerifying)
            }

            if let actionError = state.actionError {
                Section {
                    ErrorDetailsView(error: actionError)
                }
            }
        }
        .navigationTitle("Enter Code")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(!state.canChangeMethod)
        .toolbar {
            if !state.canChangeMethod {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        state.cancel()
                    }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    state.verify()
                } label: {
                    if state.isVerifying {
                        ProgressView()
                    } else {
                        Text("Verify")
                    }
                }
                .disabled(state.code.isEmpty || state.isVerifying)
            }
        }
        .onAppear {
            codeFieldFocused = true
        }
    }
}

// MARK: - View Modifier for MFA Flow

struct MFAFlowModifier: ViewModifier {
    @Bindable var state: MFAFlowState

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $state.isPresented) {
                MFAFlowSheet(state: state)
            }
    }
}

extension View {
    func mfaFlow(state: MFAFlowState) -> some View {
        modifier(MFAFlowModifier(state: state))
    }
}
