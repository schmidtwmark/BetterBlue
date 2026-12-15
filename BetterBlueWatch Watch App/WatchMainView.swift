//
//  WatchMainView.swift
//  BetterBlueWatch Watch App
//
//  Created by Mark Schmidt on 8/29/25.
//

import BetterBlueKit
import SwiftData
import SwiftUI

extension Color {
    struct RGBAComponents {
        let red: Double
        let green: Double
        let blue: Double
        let opacity: Double
    }

    var components: RGBAComponents {
        #if canImport(UIKit)
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var opacity: CGFloat = 0

            guard UIColor(self).getRed(&red, green: &green, blue: &blue, alpha: &opacity) else {
                return RGBAComponents(red: 0, green: 0, blue: 0, opacity: 1)
            }

            return RGBAComponents(red: Double(red), green: Double(green), blue: Double(blue), opacity: Double(opacity))
        #else
            return RGBAComponents(red: 0, green: 0, blue: 0, opacity: 1)
        #endif
    }
}

struct WatchMainView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(
        filter: #Predicate<BBVehicle> { vehicle in !vehicle.isHidden },
        sort: \BBVehicle.sortOrder,
    ) private var vehicles: [BBVehicle]
    @Query private var accounts: [BBAccount]

    var body: some View {
        NavigationStack {
            VStack {
                if vehicles.isEmpty {
                    WatchEmptyStateView()
                } else {
                    WatchVehicleCarouselView(vehicles: vehicles)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fakeAccountConfigurationChanged)) { notification in
            guard let username = notification.object as? String else { return }

            print("🔄 [WatchMainView] Fake vehicle configuration changed for username: \(username)")
            Task {
                await refreshFakeAccount(username: username)
            }
        }
    }

    /// Refresh fake account when configuration changes
    private func refreshFakeAccount(username: String) async {
        // Find the fake account with the given username
        guard let fakeAccount = accounts.first(where: { $0.username == username && $0.brandEnum == .fake }) else {
            print("⚠️ [WatchMainView] No fake account found for username: \(username)")
            return
        }

        print("🔄 [WatchMainView] Refreshing fake account: \(username)")

        do {
            // Clear cached API data first
            fakeAccount.clearAPICache()

            // Reload vehicles with new configuration
            try await fakeAccount.initialize(modelContext: modelContext)
            try await fakeAccount.loadVehicles(modelContext: modelContext)

            print("✅ [WatchMainView] Successfully refreshed fake account: \(username)")

        } catch {
            print("❌ [WatchMainView] Failed to refresh fake account \(username): \(error)")
        }
    }
}

struct WatchEmptyStateView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var showingDiagnostics = false
    @State private var showingTroubleshooting = false

    var body: some View {
        // Drop the giant car icon — it ate ~1/3 of the screen and
        // forced the helper text to truncate. Text-first layout
        // leaves room for the full "Add an account on your iPhone
        // to get started" string and gives the two action buttons
        // proper tap targets (BorderedProminent + plain bordered)
        // that can't be hit accidentally together.
        VStack(spacing: 10) {
            Text("No Vehicles")
                .font(.headline)
                .multilineTextAlignment(.center)

            Text("Add an account on your iPhone to get started.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            // Real buttons (not .plain labels) — proper tap targets,
            // visible borders, and watchOS handles the row spacing
            // so users can't tap both at once.
            VStack(spacing: 6) {
                Button {
                    showingDiagnostics = true
                } label: {
                    Label("Sync Info", systemImage: "info.circle")
                        .font(.footnote)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.blue)

                Button {
                    showingTroubleshooting = true
                } label: {
                    Label("Troubleshooting", systemImage: "questionmark.circle")
                        .font(.footnote)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.secondary)
            }
            .padding(.top, 4)
        }
        .padding(.horizontal)
        .sheet(isPresented: $showingDiagnostics) {
            DiagnosticInfoView()
        }
        .sheet(isPresented: $showingTroubleshooting) {
            NavigationStack {
                WatchTroubleshootingView()
            }
        }
    }
}

struct WatchVehicleCarouselView: View {
    let vehicles: [BBVehicle]
    @State private var scrollOffset: Double = 0

    private var interpolatedGradient: [Color] {
        guard vehicles.count > 1 else {
            return vehicles.first?.watchBackgroundGradient ?? [Color.gray.opacity(0.1)]
        }

        // Clamp the scroll offset to valid vehicle indices
        let clampedOffset = max(0.0, min(Double(vehicles.count - 1), scrollOffset))

        let leftIndex = Int(floor(clampedOffset))
        let rightIndex = min(leftIndex + 1, vehicles.count - 1)
        let progress = clampedOffset - Double(leftIndex)

        // Ensure indices are valid
        guard leftIndex >= 0, leftIndex < vehicles.count, rightIndex >= 0, rightIndex < vehicles.count else {
            return vehicles.first?.watchBackgroundGradient ?? [Color.gray.opacity(0.1)]
        }

        let leftColors = vehicles[leftIndex].watchBackgroundGradient
        let rightColors = vehicles[rightIndex].watchBackgroundGradient

        // Interpolate between the two gradients
        return zip(leftColors, rightColors).map { leftColor, rightColor in
            Color(
                red: leftColor.components.red * (1 - progress) + rightColor.components.red * progress,
                green: leftColor.components.green * (1 - progress) + rightColor.components.green * progress,
                blue: leftColor.components.blue * (1 - progress) + rightColor.components.blue * progress,
                opacity: leftColor.components.opacity * (1 - progress) + rightColor.components.opacity * progress,
            )
        }
    }

    var body: some View {
        Group {
            if vehicles.count <= 1 {
                // Only one vehicle: skip the horizontal pager entirely so
                // the inner ScrollView is the outermost ScrollView and
                // therefore gets the digital crown. Otherwise the crown
                // would have nothing to do (a one-page horizontal pager
                // can't scroll anywhere).
                if let vehicle = vehicles.first {
                    WatchVehicleView(vehicle: vehicle)
                }
            } else {
                // Multi-vehicle: keep the horizontal paging carousel —
                // its drag-tracked offset drives the smooth gradient
                // interpolation between vehicle pages.
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(Array(vehicles.enumerated()), id: \.element.id) { _, vehicle in
                            WatchVehicleView(vehicle: vehicle)
                                .containerRelativeFrame(.horizontal)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .onScrollGeometryChange(for: Double.self) { geometry in
                    let pageWidth = geometry.containerSize.width
                    guard pageWidth > 0 else { return 0 }
                    return geometry.contentOffset.x / pageWidth
                } action: { _, newOffset in
                    scrollOffset = newOffset
                }
            }
        }
        .background(
            LinearGradient(
                gradient: Gradient(colors: interpolatedGradient),
                startPoint: .topLeading,
                endPoint: .bottomTrailing,
            ),
        )
    }
}

#Preview {
    WatchMainView()
}
