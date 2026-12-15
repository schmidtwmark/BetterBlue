//
//  SharedModelContainer.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 9/4/25.
//

import BetterBlueKit
#if DEBUG
import CoreData
#endif
import Foundation
import SwiftData

/// The container the main app opened at launch; nil in the extensions and
/// on the watch. In-app code that would otherwise open a container of its
/// own (`LiveActivityManager`'s wakeup push) uses this one: a second
/// container on the same store is a second CloudKit mirroring delegate
/// writing to it, and more SQLite work to be caught holding a lock when the
/// app is suspended (0xdead10cc).
@MainActor var appModelContainer: ModelContainer?

/// Process-scoped non-CloudKit container reused across calls in Widget,
/// App Intent, and Watch Complication extensions so a single timeline reload
/// or intent execution doesn't open 2–3 overlapping containers (30 MB Jetsam
/// budget / SQLite lock contention).
@MainActor private var extensionModelContainer: ModelContainer?

@MainActor
func sharedBackgroundModelContainer() throws -> ModelContainer {
    if let appModelContainer {
        return appModelContainer
    }
    if let extensionModelContainer {
        return extensionModelContainer
    }
    let container = try createSharedModelContainer(enableCloudKit: false)
    extensionModelContainer = container
    return container
}

func getSimulatorStoreURL() -> URL {
    // In simulator, use a fixed shared location to work around App Group container isolation
    let sharedSimulatorPath = "/tmp/BetterBlue_Shared"
    try? FileManager.default.createDirectory(
        atPath: sharedSimulatorPath,
        withIntermediateDirectories: true,
        attributes: nil,
    )
    return URL(fileURLWithPath: sharedSimulatorPath).appendingPathComponent("BetterBlue.sqlite")
}

func getAppGroupStoreURL() throws -> URL {
    let appGroupID = AppIdentifiers.appGroup
    if let appGroupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
        return appGroupURL.appendingPathComponent("BetterBlue.sqlite")
    } else {
        BBLogger.warning(.app, "BetterBlue: App Group container not accessible from current context")
        throw NSError(
            domain: "BetterBlue",
            code: 1001,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Vehicle data not accessible. Please open the BetterBlue app first to sync your vehicles.",
                NSLocalizedRecoverySuggestionErrorKey:
                    "Open the BetterBlue app and try again."
            ],
        )
    }
}

func createContainer(storeURL: URL, schema: Schema, cloudKitDatabase: ModelConfiguration.CloudKitDatabase = .automatic) throws -> ModelContainer {
    do {
        let modelConfiguration = ModelConfiguration(url: storeURL, cloudKitDatabase: cloudKitDatabase)
        return try ModelContainer(for: schema, configurations: [modelConfiguration])
    } catch {
        BBLogger.error(.app, "BetterBlue: Failed to create ModelContainer: \(error)")
        throw NSError(
            domain: "BetterBlue",
            code: 1002,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Failed to create data storage: \(error.localizedDescription)",
                NSLocalizedRecoverySuggestionErrorKey:
                    "Try restarting the app. If the problem persists, contact support.",
                NSUnderlyingErrorKey: error
            ],
        )
    }
}

/// Removes orphaned climate presets that have no vehicle relationship.
/// These are leftover from before the relationship was properly set during creation.
@MainActor
func cleanupOrphanedClimatePresets(container: ModelContainer) {
    let context = container.mainContext

    do {
        let presetDescriptor = FetchDescriptor<ClimatePreset>()
        let allPresets = try context.fetch(presetDescriptor)

        var deletedCount = 0
        for preset in allPresets where preset.vehicle == nil {
            context.delete(preset)
            deletedCount += 1
        }

        if deletedCount > 0 {
            try context.save()
            BBLogger.info(.app, "Cleaned up \(deletedCount) orphaned climate preset(s)")
        }
    } catch {
        BBLogger.error(.app, "Failed to cleanup orphaned climate presets: \(error)")
    }
}

/// Removes "zombie" vehicles whose parent `BBAccount` no longer exists.
/// Normally `BBAccount` → `BBVehicle` is cascade-delete, but interrupted
/// CloudKit syncs and earlier schema iterations can leave orphan vehicle
/// rows that Siri/App Intents/widget pickers would otherwise still list.
/// Their cascaded `climatePresets` are dropped by SwiftData automatically
/// once the vehicle goes away.
@MainActor
func cleanupOrphanedVehicles(container: ModelContainer) {
    let context = container.mainContext

    do {
        let existingAccountIDs = Set(try context.fetch(FetchDescriptor<BBAccount>()).map(\.id))
        let vehicleDescriptor = FetchDescriptor<BBVehicle>()
        let allVehicles = try context.fetch(vehicleDescriptor)

        var deletedCount = 0
        // Only purge vehicles whose accountId doesn't match any known account —
        // during multi-batch CloudKit imports a vehicle row can briefly arrive
        // before its relationship to an existing BBAccount resolves.
        for vehicle in allVehicles where vehicle.account == nil && !existingAccountIDs.contains(vehicle.accountId) {
            BBLogger.info(.app, "Purging orphaned vehicle \(vehicle.vin.suffix(6)) (\(vehicle.displayName))")
            context.delete(vehicle)
            deletedCount += 1
        }

        if deletedCount > 0 {
            try context.save()
            BBLogger.info(.app, "Cleaned up \(deletedCount) orphaned vehicle(s)")
        }
    } catch {
        BBLogger.error(.app, "Failed to cleanup orphaned vehicles: \(error)")
    }
}

/// Removes extra `BBAccount` rows for the same login (`loginKey`: brand,
/// region and username). Re-adding an account that stopped working is the
/// usual way to get one — `AddAccountView` now refuses, but older installs
/// already have them — and two devices that each added the account before
/// iCloud synced is another. The extra copy is never harmless: it keeps
/// signing in on its own (on Hyundai Canada, re-raising the OTP challenge
/// on every refresh), and widgets and intents resolve cars by VIN, so they
/// can land on the dead copy.
///
/// Keep an account with a visible car, then the newest, and delete the
/// rest with their cars and presets. Every input is synced and the
/// creation date never changes, so each device picks the same keeper; a
/// rule like "fetched most recently" could have two devices delete
/// different copies and lose both once the deletions sync. Fake-brand
/// accounts are left alone: their usernames are random unless typed, so a
/// shared one is a deliberate test setup.
@MainActor
func cleanupDuplicateAccounts(container: ModelContainer) {
    let context = container.mainContext

    do {
        let accounts = try context.fetch(FetchDescriptor<BBAccount>())
            .filter { $0.brandEnum != .fake }
        let groups = Dictionary(grouping: accounts, by: \.loginKey)

        var deletedCount = 0
        for (_, rows) in groups where rows.count > 1 {
            let ordered = rows.sorted { lhs, rhs in
                let lhsVisible = lhs.safeVehicles.contains { !$0.isHidden }
                let rhsVisible = rhs.safeVehicles.contains { !$0.isHidden }
                if lhsVisible != rhsVisible { return lhsVisible }
                if lhs.dateCreated != rhs.dateCreated { return lhs.dateCreated > rhs.dateCreated }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            let keeper = ordered[0]
            for duplicate in ordered.dropFirst() {
                BBLogger.info(
                    .app,
                    "Purging duplicate \(duplicate.brandEnum.displayName) account created " +
                        "\(duplicate.dateCreated) (\(duplicate.safeVehicles.count) vehicle(s)), " +
                        "keeping the one created \(keeper.dateCreated)"
                )
                context.delete(duplicate)
                deletedCount += 1
            }
        }

        if deletedCount > 0 {
            try context.save()
            BBLogger.info(.app, "Cleaned up \(deletedCount) duplicate account(s)")
        }
    } catch {
        BBLogger.error(.app, "Failed to cleanup duplicate accounts: \(error)")
    }
}

/// Removes duplicate `BBVehicle` rows that share a VIN within one account.
/// `BBAccount.updateVehicles()` keys existing vehicles by VIN, so it never
/// creates a second row itself — but an iCloud merge (reinstall, second
/// device) can land one, and once two exist neither is ever swept up
/// because both match the fetched VIN. The duplicate is worse than
/// cosmetic: intents and widgets resolve vehicles by VIN and can land on
/// the wrong copy, running commands with that copy's presets. Keep the
/// visible row (then lowest sort order) and delete the rest; their
/// cascaded presets go with them.
@MainActor
func cleanupDuplicateVehicles(container: ModelContainer) {
    let context = container.mainContext

    do {
        let allVehicles = try context.fetch(FetchDescriptor<BBVehicle>())

        var groups: [String: [BBVehicle]] = [:]
        for vehicle in allVehicles {
            guard let account = vehicle.account else { continue }
            groups["\(account.id)|\(vehicle.vin)", default: []].append(vehicle)
        }

        var deletedCount = 0
        for (_, rows) in groups where rows.count > 1 {
            // Deterministic tie-breaker (`id.uuidString`) so two devices syncing
            // duplicate vehicles always pick the same keeper and never delete both.
            let ordered = rows.sorted {
                ($0.isHidden ? 1 : 0, $0.sortOrder, $0.id.uuidString)
                    < ($1.isHidden ? 1 : 0, $1.sortOrder, $1.id.uuidString)
            }
            let keeper = ordered[0]
            for duplicate in ordered.dropFirst() {
                BBLogger.info(
                    .app,
                    "Purging duplicate vehicle \(duplicate.vin.suffix(6)) (\(duplicate.displayName)), keeping \(keeper.displayName)"
                )
                context.delete(duplicate)
                deletedCount += 1
            }
        }

        if deletedCount > 0 {
            try context.save()
            BBLogger.info(.app, "Cleaned up \(deletedCount) duplicate vehicle(s)")
        }
    } catch {
        BBLogger.error(.app, "Failed to cleanup duplicate vehicles: \(error)")
    }
}

/// Creates a shared ModelContainer for use across main app, widget, and watch app.
/// - Parameter enableCloudKit: Whether to enable CloudKit sync. Set to `false` for
///   App Intents and widgets running in the background to avoid `0xdead10cc` crashes
///   caused by holding SQLite file locks during process suspension.
func createSharedModelContainer(enableCloudKit: Bool = true) throws -> ModelContainer {
    let schema = Schema([
        BBAccount.self,
        BBVehicle.self,
        BBHTTPLog.self,
        ClimatePreset.self
    ], version: .init(1, 0, 9))

    let cloudKitDatabase: ModelConfiguration.CloudKitDatabase = enableCloudKit ? .automatic : .none

    #if targetEnvironment(simulator)
        let storeURL = getSimulatorStoreURL()
        return try createContainer(storeURL: storeURL, schema: schema, cloudKitDatabase: cloudKitDatabase)
    #else
        let cloudConfig = ModelConfiguration(
            AppIdentifiers.iCloudContainer,
            cloudKitDatabase: cloudKitDatabase
        )

        do {
            return try ModelContainer(
                for: schema,
                configurations: [cloudConfig]
            )
        } catch {
            BBLogger.warning(
                .app,
                "BetterBlue: Default iCloud ModelContainer failed (\(error)), falling back to App Group store URL"
            )
        }
        let storeURL = try getAppGroupStoreURL()
        return try createContainer(storeURL: storeURL, schema: schema, cloudKitDatabase: cloudKitDatabase)
    #endif
}

#if DEBUG
/// Pushes the entire SwiftData/Core Data model (including optional fields that
/// happen to be `nil` on the developer's own vehicles, such as `accessoryOn`)
/// into the CloudKit Development schema using a disposable temporary SQLite
/// store — never touching the real App Group store.
/// After running this once on a Debug device signed into iCloud, open CloudKit
/// Console → Deploy Schema Changes… to promote every field to Production
/// (BetterBlue#140).
func initializeCloudKitDevelopmentSchema() async throws {
    try await Task.detached(priority: .userInitiated) {
        let modelTypes: [any PersistentModel.Type] = [
            BBAccount.self,
            BBVehicle.self,
            BBHTTPLog.self,
            ClimatePreset.self
        ]
        guard let managedObjectModel = NSManagedObjectModel.makeManagedObjectModel(for: modelTypes) else {
            throw NSError(
                domain: "BetterBlue",
                code: 1003,
                userInfo: [NSLocalizedDescriptionKey: "Failed to build NSManagedObjectModel from SwiftData models."]
            )
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloudkit-schema-init-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("schema-init.sqlite")
        let description = NSPersistentStoreDescription(url: storeURL)
        description.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(
            containerIdentifier: AppIdentifiers.iCloudContainer
        )
        description.shouldAddStoreAsynchronously = false

        let container = NSPersistentCloudKitContainer(
            name: "BetterBlueSchemaInit",
            managedObjectModel: managedObjectModel
        )
        container.persistentStoreDescriptions = [description]

        var loadError: Error?
        container.loadPersistentStores { _, error in
            loadError = error
        }
        if let loadError {
            throw loadError
        }

        try container.initializeCloudKitSchema(options: [])

        for store in container.persistentStoreCoordinator.persistentStores {
            try? container.persistentStoreCoordinator.remove(store)
        }
    }.value
}
#endif
