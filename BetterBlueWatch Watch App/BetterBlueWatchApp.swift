//
//  BetterBlueWatchApp.swift
//  BetterBlueWatch Watch App
//
//  Created by Mark Schmidt on 8/28/25.
//

import BetterBlueKit
import Foundation
import SwiftData
import SwiftUI

extension Notification.Name {
    static let fakeAccountConfigurationChanged = Notification.Name("FakeAccountConfigurationChanged")
}

@main
struct BetterBlueWatchApp: App {
    enum ContainerResult {
        case ready(ModelContainer)
        case failed(String)
    }

    let containerResult: ContainerResult = {
        // Spin up the CloudKit sync monitor synchronously BEFORE creating the
        // container so we catch the initial `setup` events.
        MainActor.assumeIsolated {
            _ = CloudKitSyncMonitor.shared
            WatchPairingSync.shared.activate()
        }

        do {
            let container = try createSharedModelContainer()
            appModelContainer = container

            // Configure the HTTP log sink manager for watch
            HTTPLogSinkManager.shared.configure(with: container, deviceType: .watch)
            Task { @MainActor in WatchComplicationReloader.observeCloudKitImports(in: container) }

            print("✅ [WatchApp] Created shared ModelContainer")
            return .ready(container)
        } catch {
            print("❌ [WatchApp] Failed to create ModelContainer: \(error)")
            return .failed(error.localizedDescription)
        }
    }()
}

extension BetterBlueWatchApp {
    var body: some Scene {
        WindowGroup {
            switch containerResult {
            case .ready(let container):
                WatchMainView()
                    .modifier(ComplicationReloadOnBackground())
                    .modelContainer(container)
            case .failed(let reason):
                ScrollView {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.icloud.fill")
                            .font(.title2)
                            .foregroundStyle(.orange)
                        Text("Couldn't Load Data")
                            .font(.headline)
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                }
            }
        }
    }
}

/// Catch-all for edits no explicit path reloads for (a status poll the
/// user wrist-downed out of, say): flush them and refresh the
/// complication on the way out, if it would change.
private struct ComplicationReloadOnBackground: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content.onChange(of: scenePhase) { _, phase in
            if phase == .background {
                WatchComplicationReloader.reloadIfChanged(modelContext)
            }
        }
    }
}
