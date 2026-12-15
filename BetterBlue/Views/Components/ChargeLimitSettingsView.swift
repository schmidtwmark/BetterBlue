//
//  ChargeLimitSettingsView.swift
//  BetterBlue
//
//  Created by Claude on 1/16/26.
//

import BetterBlueKit
import SwiftData
import SwiftUI
import WidgetKit

/// Sheet wrapper for modal presentation (from the vehicle sheet: the
/// charging row's menu and the action list)
struct ChargeLimitSettingsSheet: View {
    let vehicle: BBVehicle
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ChargeLimitSettingsContent(vehicle: vehicle, onSave: { dismiss() })
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Done") {
                            dismiss()
                        }
                    }
                }
        }
    }
}

/// Content view for navigation push (from VehicleInfoView settings)
struct ChargeLimitSettingsContent: View {
    let vehicle: BBVehicle
    var onSave: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @State private var acLevel: Double
    @State private var dcLevel: Double
    @State private var isSaving = false
    @State private var statusMessage: String?
    @State private var saveError: ActionError?
    @State private var successMessage: String?
    @State private var saveTask: Task<Void, Never>?

    private static func clampedLimit(_ raw: Double?) -> Double {
        guard let raw, raw >= 50 else { return 80 }
        let snapped = (raw / 10.0).rounded() * 10.0
        return min(max(snapped, 50), 100)
    }

    init(vehicle: BBVehicle, onSave: (() -> Void)? = nil) {
        self.vehicle = vehicle
        self.onSave = onSave
        _acLevel = State(initialValue: Self.clampedLimit(vehicle.evStatus?.targetSocAC))
        _dcLevel = State(initialValue: Self.clampedLimit(vehicle.evStatus?.targetSocDC))
    }

    var body: some View {
        PersistentModelGuard(model: vehicle) {
            activeBody
                .onDisappear {
                    saveTask?.cancel()
                }
        }
    }

    @ViewBuilder
    private var activeBody: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: vehicle.chargePortType.acPlugIcon)
                            .foregroundColor(.blue)
                        Text("AC Charging Limit")
                            .font(.headline)
                        Spacer()
                        Text("\(Int(acLevel))%")
                            .font(.title3)
                            .fontWeight(.bold)
                            .foregroundColor(.blue)
                    }

                    Slider(value: $acLevel, in: 50...100, step: 10)
                        .tint(.blue)

                    Text("Set the charge limit for AC charging (Level 1/2)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 8)
            }
            .disabled(isSaving)

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: vehicle.chargePortType.dcPlugIcon)
                            .foregroundColor(.green)
                        Text("DC Charging Limit")
                            .font(.headline)
                        Spacer()
                        Text("\(Int(dcLevel))%")
                            .font(.title3)
                            .fontWeight(.bold)
                            .foregroundColor(.green)
                    }

                    Slider(value: $dcLevel, in: 50...100, step: 10)
                        .tint(.green)

                    Text("Set the charge limit for DC fast charging")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 8)
            }
            .disabled(isSaving)

            if let saveError {
                Section {
                    ErrorDetailsView(error: saveError)
                }
            }

            if let successMessage {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text(successMessage)
                            .foregroundColor(.green)
                    }
                    .font(.callout)
                }
            }

            Section {
                Button(action: saveChargeLimits) {
                    HStack {
                        Spacer()
                        if isSaving {
                            ProgressView()
                                .progressViewStyle(.circular)
                            if let statusMessage {
                                Text(statusMessage)
                                    .padding(.leading, 8)
                            }
                        } else {
                            Text("Save Charge Limits")
                                .fontWeight(.semibold)
                        }
                        Spacer()
                    }
                }
                .disabled(isSaving)
            }
        }
        .navigationTitle("Charge Limits")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: acLevel) {
            successMessage = nil
        }
        .onChange(of: dcLevel) {
            successMessage = nil
        }
    }

    @MainActor
    private func saveChargeLimits() {
        guard let account = vehicle.account else {
            saveError = ActionError(
                action: "Set charge limits",
                error: APIError(message: "Account not found for vehicle")
            )
            return
        }

        isSaving = true
        saveError = nil
        statusMessage = "Sending command..."

        saveTask?.cancel()
        saveTask = Task {
            do {
                try await account.setTargetSOC(
                    vehicle,
                    acLevel: Int(acLevel),
                    dcLevel: Int(dcLevel),
                    modelContext: modelContext
                )

                let targetAcLevel = acLevel
                let targetDcLevel = dcLevel

                // Wait for status to update
                try await vehicle.waitForStatusChange(
                    modelContext: modelContext,
                    condition: { status in
                        // Check if the target SOC values match what we set
                        guard let evStatus = status.evStatus else { return false }
                        return evStatus.targetSocAC == targetAcLevel && evStatus.targetSocDC == targetDcLevel
                    },
                    statusMessageUpdater: { message in
                        Task { @MainActor in
                            self.statusMessage = message
                        }
                    },
                    maxAttempts: 3,
                    initialDelaySeconds: 5,
                    retryDelaySeconds: 5
                )

                guard !Task.isCancelled else { return }
                try? modelContext.save()
                WidgetCenter.shared.reloadAllTimelines()
                isSaving = false
                statusMessage = nil
                successMessage = "Charge limits saved"
                onSave?()
            } catch {
                guard !(error is CancellationError) else {
                    isSaving = false
                    statusMessage = nil
                    return
                }
                isSaving = false
                statusMessage = nil
                // Don't show error if it's just a timeout waiting for status - the command likely succeeded
                if (error as? APIError)?.errorType == .statusVerificationTimeout {
                    try? modelContext.save()
                    WidgetCenter.shared.reloadAllTimelines()
                    successMessage = "Charge limits saved"
                    onSave?()
                } else {
                    saveError = ActionError(
                        action: "Set charge limits",
                        error: error,
                        accountId: account.id
                    )
                }
            }
        }
    }
}
