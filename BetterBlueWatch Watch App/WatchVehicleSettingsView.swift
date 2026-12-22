//
//  WatchVehicleSettingsView.swift
//  BetterBlueWatch Watch App
//
//  Vehicle settings for Apple Watch
//

import BetterBlueKit
import SwiftData
import SwiftUI

struct WatchVehicleSettingsView: View {
    let vehicle: BBVehicle
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var appSettings = AppSettings.shared
    @State private var showingDiagnostics = false
    @State private var selfHostedRefreshTick = 0

    private var activeServerURL: String? {
        currentVehicle.account?.activeSelfHostedServerURL
    }

    // Get the latest vehicle from the query
    @Query private var allVehicles: [BBVehicle]
    private var currentVehicle: BBVehicle {
        allVehicles.first(where: { $0.vin == vehicle.vin }) ?? vehicle
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Units") {
                    Picker("Distance", selection: $appSettings.preferredDistanceUnit) {
                        ForEach([Distance.Units.miles, Distance.Units.kilometers], id: \.self) { unit in
                            Text(unit.rawValue.capitalized)
                                .tag(unit)
                        }
                    }
                }

                Section("Complication") {
                    // Which vehicle the watch-face ring tracks. "" tags the
                    // follow-the-first-vehicle default; a VIN pins one.
                    Picker("Vehicle", selection: Binding(
                        get: { appSettings.watchComplicationVIN ?? "" },
                        set: { appSettings.watchComplicationVIN = $0.isEmpty ? nil : $0 }
                    )) {
                        Text("First vehicle").tag("")
                        ForEach(allVehicles.filter { !$0.isHidden }.sorted { $0.sortOrder < $1.sortOrder }) { v in
                            Text(v.displayName).tag(v.vin)
                        }
                    }

                    Picker("Color", selection: $appSettings.watchComplicationColor) {
                        ForEach(WatchComplicationColor.allCases) { option in
                            HStack {
                                Circle()
                                    .fill(option.color ?? .white)
                                    .frame(width: 12, height: 12)
                                Text(option.displayName)
                            }
                            .tag(option)
                        }
                    }
                }
                Section("Watch Background") {
                    ForEach(BBVehicle.availableWatchBackgrounds, id: \.name) { background in
                        Button {
                            updateWatchBackground(to: background.name)
                        } label: {
                            HStack {
                                // Background preview
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(LinearGradient(
                                        gradient: Gradient(colors: background.gradient),
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing,
                                    ))
                                    .frame(width: 24, height: 16)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(Color.primary.opacity(0.3), lineWidth: 0.5),
                                    )

                                Text(background.displayName)
                                    .foregroundColor(.primary)

                                Spacer()

                                if currentVehicle.watchBackgroundColorName == background.name {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(.blue)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section("Server") {
                    let _ = selfHostedRefreshTick
                    HStack {
                        Text("Mode")
                        Spacer()
                        if activeServerURL != nil {
                            Text("Self-Hosted")
                                .foregroundStyle(.green)
                        } else if currentVehicle.account?.needsSelfHostedPairingOnThisDevice == true {
                            Text("Pair Needed")
                                .foregroundStyle(.orange)
                        } else {
                            Text("Direct")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let url = activeServerURL ?? currentVehicle.account?.normalizedSelfHostedServerURL {
                        Text(SelfHostedConfig.displayHost(for: url))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        WatchPairingSync.shared.requestSyncFromPhone()
                    } label: {
                        Label("Sync from iPhone", systemImage: "iphone.and.arrow.right.inward")
                    }
                }

                Section("Debug") {
                    Button {
                        showingDiagnostics = true
                    } label: {
                        HStack {
                            Image(systemName: "info.circle")
                            Text("Sync Diagnostics")
                        }
                        .foregroundColor(.blue)
                    }
                    .buttonStyle(.plain)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .selfHostedConfigChanged)) { _ in
                selfHostedRefreshTick += 1
            }
        .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showingDiagnostics) {
                DiagnosticInfoView()
            }
        }
    }

    private func updateWatchBackground(to colorName: String) {
        currentVehicle.watchBackgroundColorName = colorName

        do {
            try modelContext.save()
        } catch {
            print("❌ [WatchSettings] Failed to save watch background: \(error)")
        }
    }
}

#Preview {
    let schema = Schema([
        BBAccount.self,
        BBVehicle.self,
        BBHTTPLog.self,
        ClimatePreset.self
    ])
    let modelConfiguration = ModelConfiguration(isStoredInMemoryOnly: true)
    let container: ModelContainer = {
        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            fatalError("Failed to create ModelContainer for preview: \(error)")
        }
    }()

    let sampleVehicle = BBVehicle(from: Vehicle(
        vin: "test",
        regId: "test",
        model: "Ioniq 5",
        accountId: UUID(),
        fuelType: .electric,
        generation: 3,
        odometer: Distance(length: 25000, units: .miles),
        vehicleKey: nil,
    ), backgroundColorName: "lightBlue")

    WatchVehicleSettingsView(vehicle: sampleVehicle)
        .modelContainer(container)
}
