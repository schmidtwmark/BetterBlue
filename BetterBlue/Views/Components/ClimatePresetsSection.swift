//
//  ClimatePresetsSection.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 9/8/25.
//

import BetterBlueKit
import SwiftData
import SwiftUI
import WidgetKit

struct ClimatePresetsSection: View {
    let bbVehicle: BBVehicle
    let vehiclePresets: [ClimatePreset]
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        if !vehiclePresets.isEmpty {
            Section {
                ForEach(vehiclePresets, id: \.id) { preset in
                    HStack(spacing: 0) {
                        Button {
                            selectPreset(preset)
                        } label: {
                            Image(systemName: preset.isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(preset.isSelected ? .green : .gray)
                                .frame(width: 32)
                                .expandedTapTarget()
                        }
                        .buttonStyle(.plain)

                        NavigationLink(destination: ClimateSettingsContent(
                            vehicle: bbVehicle,
                            preset: preset,
                            dismissesOnDelete: true
                        )) {
                            HStack {
                                Image(systemName: preset.iconName)
                                    .foregroundColor(.blue)
                                    .frame(width: 20)

                                Text(preset.name)
                                    .font(.subheadline)

                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                    }
                }
                .onMove(perform: movePresets)
                .onDelete(perform: deletePresets)
            } header: {
                HStack {
                    Text("Climate Presets")
                    Spacer()
                    Button {
                        createNewPreset()
                    } label: {
                        Text("Add Preset")
                            .expandedTapTarget()
                    }
                    .font(.caption)
                    .foregroundColor(.blue)
                }
            }
        }
    }

    private func movePresets(from source: IndexSet, to destination: Int) {
        var presets = Array(vehiclePresets)
        presets.move(fromOffsets: source, toOffset: destination)

        for (index, preset) in presets.enumerated() {
            preset.sortOrder = index
        }

        do {
            try modelContext.save()
        } catch {
            BBLogger.error(.app, "ClimatePresetsSection: Failed to update preset order: \(error)")
        }
    }

    private func deletePresets(offsets: IndexSet) {
        // Keep at least one preset on the vehicle
        guard vehiclePresets.count - offsets.count >= 1 else { return }

        let deletedIDs = Set(offsets.map { vehiclePresets[$0].id })
        var needsReselection = false

        for index in offsets {
            let preset = vehiclePresets[index]
            if preset.isSelected {
                needsReselection = true
            }
            modelContext.delete(preset)
        }

        if needsReselection {
            let remainingPresets = vehiclePresets.filter { !deletedIDs.contains($0.id) }
            remainingPresets.first?.isSelected = true
        }

        do {
            try modelContext.save()
            WidgetCenter.shared.reloadAllTimelines()
        } catch {
            BBLogger.error(.app, "ClimatePresetsSection: Failed to delete preset: \(error)")
        }
    }

    private func createNewPreset() {
        let randomIcon = ClimatePreset.availableIcons.randomElement()?.icon ?? "fan"
        let newPreset = ClimatePreset(
            name: "Preset \(vehiclePresets.count + 1)",
            iconName: randomIcon,
            climateOptions: ClimateOptions(preferredUnits: AppSettings.shared.preferredTemperatureUnit),
            isSelected: false,
            vehicle: bbVehicle
        )
        newPreset.sortOrder = vehiclePresets.count
        modelContext.insert(newPreset)

        do {
            try modelContext.save()
        } catch {
            BBLogger.error(.app, "ClimatePresetsSection: Failed to create preset: \(error)")
        }
    }

    private func selectPreset(_ preset: ClimatePreset) {
        for other in vehiclePresets {
            other.isSelected = false
        }
        preset.isSelected = true

        do {
            try modelContext.save()
        } catch {
            BBLogger.error(.app, "ClimatePresetsSection: Failed to select preset: \(error)")
        }
    }
}
