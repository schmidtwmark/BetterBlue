import AppIntents
import BetterBlueKit
import SwiftData

struct ClimatePresetEntity: AppEntity, Sendable {
    var id: UUID

    var vehicleVin: String
    var vehicleName: String
    var presetName: String
    var presetIcon: String
    var isSelected: Bool

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Climate Preset"
    static let defaultQuery = ClimatePresetQuery()

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(vehicleName) - \(presetName)")
    }
}

struct ClimatePresetQuery: EntityQuery {
    func entities(for identifiers: [ClimatePresetEntity.ID]) async throws -> [ClimatePresetEntity] {
        return await ClimatePresetFetcher.fetchPresets(withIDs: identifiers)
    }

    func suggestedEntities() async throws -> [ClimatePresetEntity] {
        return await ClimatePresetFetcher.fetchAllPresets()
    }

    /// Pre-fills preset parameters (e.g. the Start Climate control)
    /// with the primary vehicle's selected preset instead of an empty
    /// placeholder, so an unconfigured control works out of the box.
    /// Falls back to any preset of the primary vehicle, then to the
    /// first preset overall.
    func defaultResult() async -> ClimatePresetEntity? {
        await ClimatePresetFetcher.fetchDefaultPreset()
    }
}

@MainActor
private struct ClimatePresetFetcher {
    static func fetchAllPresets() -> [ClimatePresetEntity] {
        return fetchPresets(withIDs: nil)
    }

    static func fetchDefaultPreset() -> ClimatePresetEntity? {
        do {
            let modelContainer = try sharedBackgroundModelContainer()
            let context = ModelContext(modelContainer)
            let all = try fetchPresets(withIDs: nil, in: context)
            let descriptor = FetchDescriptor<BBVehicle>(
                predicate: #Predicate { !$0.isHidden },
                sortBy: [SortDescriptor(\.sortOrder)]
            )
            guard let primaryVin = try context.fetch(descriptor).first(where: { $0.account != nil })?.vin else {
                return all.first(where: \.isSelected) ?? all.first
            }
            let forVehicle = all.filter { $0.vehicleVin == primaryVin }
            return forVehicle.first(where: \.isSelected) ?? forVehicle.first ?? all.first
        } catch {
            BBLogger.error(.app, "Failed to fetch default preset: \(error)")
            return nil
        }
    }

    static func fetchPresets(withIDs ids: [UUID]?) -> [ClimatePresetEntity] {
        do {
            let modelContainer = try sharedBackgroundModelContainer()
            let context = ModelContext(modelContainer)
            return try fetchPresets(withIDs: ids, in: context)
        } catch {
            BBLogger.error(.app, "Failed to fetch presets: \(error)")
            return []
        }
    }

    static func fetchPresets(withIDs ids: [UUID]?, in context: ModelContext) throws -> [ClimatePresetEntity] {
            // Fetch all presets directly (like @Query does)
            let presetDescriptor = FetchDescriptor<ClimatePreset>(sortBy: [SortDescriptor(\.sortOrder)])
            let allPresets = try context.fetch(presetDescriptor)

            // Fetch all vehicles to identify those without presets
            let vehicleDescriptor = FetchDescriptor<BBVehicle>(sortBy: [SortDescriptor(\.sortOrder)])
            let allVehicles = try context.fetch(vehicleDescriptor)

            var entities: [ClimatePresetEntity] = []

            // Track which vehicles have presets
            var vehiclesWithPresets = Set<UUID>()

            let suggesting = ids == nil
            for preset in allPresets {
                guard let vehicle = preset.vehicle, vehicle.account != nil else { continue }
                vehiclesWithPresets.insert(vehicle.id)
                if suggesting, vehicle.isHidden { continue }

                if ids == nil || ids?.contains(preset.id) == true {
                    entities.append(ClimatePresetEntity(
                        id: preset.id,
                        vehicleVin: vehicle.vin,
                        vehicleName: vehicle.displayName,
                        presetName: preset.name,
                        presetIcon: preset.iconName,
                        isSelected: preset.isSelected
                    ))
                }
            }

            // Add default presets for vehicles without any presets (still
            // filtering out orphaned zombies).
            for vehicle in allVehicles where !vehiclesWithPresets.contains(vehicle.id) && vehicle.account != nil {
                if suggesting, vehicle.isHidden { continue }
                if ids == nil || ids?.contains(vehicle.id) == true {
                    entities.append(ClimatePresetEntity(
                        id: vehicle.id,
                        vehicleVin: vehicle.vin,
                        vehicleName: vehicle.displayName,
                        presetName: "Default",
                        presetIcon: "fan",
                        isSelected: true
                    ))
                }
            }

            return entities
    }

    // Helper to resolve just the vehicle VIN from a preset ID (which might be a vehicle ID for default)
    static func getVehicleId(for presetId: UUID) async -> String? {
        let allEntities = fetchPresets(withIDs: [presetId])
        return allEntities.first?.vehicleVin
    }
}
