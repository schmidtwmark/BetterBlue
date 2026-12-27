//
//  RegionalStatusService.swift
//  BetterBlue
//
//  Fetches the public, k-anonymized 7-day regional API health status from
//  BetterBluePushRelay so users can see what's working across brands & regions
//  during account setup and in Settings.
//

import BetterBlueKit
import Foundation
import SwiftUI

enum RegionalHealthState: String, Codable, Sendable, Equatable {
    case healthy
    case degraded
    case issues
    case noData = "no_data"

    var label: String {
        switch self {
        case .healthy: "Working Normally"
        case .degraded: "Partial Issues"
        case .issues: "Issues Reported"
        case .noData: "Not Enough Data"
        }
    }

    var shortLabel: String {
        switch self {
        case .healthy: "Working"
        case .degraded: "Partial"
        case .issues: "Issues"
        case .noData: "No Data"
        }
    }

    var color: Color {
        switch self {
        case .healthy: .green
        case .degraded: .orange
        case .issues: .red
        case .noData: .secondary
        }
    }

    var iconName: String {
        switch self {
        case .healthy: "checkmark.circle.fill"
        case .degraded: "exclamationmark.triangle.fill"
        case .issues: "xmark.octagon.fill"
        case .noData: "questionmark.circle.fill"
        }
    }
}

struct RegionalCategoryStatus: Codable, Sendable, Equatable {
    let status: RegionalHealthState
    let successRate: Int?
}

struct RegionalOperationsStatus: Codable, Sendable, Equatable {
    let login: RegionalCategoryStatus
    let status: RegionalCategoryStatus
    let commands: RegionalCategoryStatus
}

struct RegionalStatusEntry: Codable, Sendable, Equatable, Identifiable {
    let brand: String
    let brandLabel: String
    let region: String
    let regionLabel: String
    let isBeta: Bool
    let status: RegionalHealthState
    let successRate: Int?
    let activity: String
    let operations: RegionalOperationsStatus

    var id: String { "\(brand):\(region)" }

    var regionFlag: String {
        Self.flag(forRegionCode: region)
    }

    var regionDisplayWithFlag: String {
        regionFlag.isEmpty ? regionLabel : "\(regionFlag) \(regionLabel)"
    }

    static func flag(forRegionCode code: String) -> String {
        switch code.uppercased() {
        case "US": "🇺🇸"
        case "CA": "🇨🇦"
        case "EU": "🇪🇺"
        case "AU": "🇦🇺"
        case "CN": "🇨🇳"
        case "IN": "🇮🇳"
        case "JP": "🇯🇵"
        case "BR": "🇧🇷"
        case "NZ": "🇳🇿"
        default: ""
        }
    }

    var summaryDetail: String {
        switch status {
        case .healthy:
            if let rate = successRate {
                return "\(rate)% success across community reports over the last 7 days."
            }
            return "Community reports look healthy over the last 7 days."
        case .degraded:
            let problematic = failingOperationNames
            if !problematic.isEmpty {
                return "Some users are reporting \(problematic.joined(separator: " & ")) issues right now."
            }
            return "Some users are reporting intermittent issues over the last 7 days."
        case .issues:
            let problematic = failingOperationNames
            if !problematic.isEmpty {
                return "Many users are seeing \(problematic.joined(separator: " & ")) failures right now."
            }
            return "Many users are seeing failures in this region right now."
        case .noData:
            return isBeta
                ? "Beta region — not enough community reports yet to show a status."
                : "Not enough community reports in the last 7 days to show a status."
        }
    }

    private var failingOperationNames: [String] {
        var names: [String] = []
        if operations.login.status == .degraded || operations.login.status == .issues {
            names.append("login")
        }
        if operations.status.status == .degraded || operations.status.status == .issues {
            names.append("status")
        }
        if operations.commands.status == .degraded || operations.commands.status == .issues {
            names.append("command")
        }
        return names
    }
}

extension Region {
    var flagEmoji: String {
        RegionalStatusEntry.flag(forRegionCode: rawValue)
    }

    var displayNameWithFlag: String {
        flagEmoji.isEmpty ? displayName : "\(flagEmoji) \(displayName)"
    }
}

struct RegionalStatusSnapshot: Codable, Sendable, Equatable {
    let windowDays: Int
    let updatedAt: Int64
    let minReporters: Int
    let regions: [RegionalStatusEntry]

    var updatedDate: Date {
        Date(timeIntervalSince1970: TimeInterval(updatedAt))
    }
}

@MainActor @Observable
final class RegionalStatusService {
    static let shared = RegionalStatusService()

    private(set) var snapshot: RegionalStatusSnapshot?
    private(set) var isLoading = false
    private(set) var lastError: String?

    private var lastFetchTime: Date?
    private let cacheTTL: TimeInterval = 10 * 60

    static var publicWebStatusURL: URL? {
        URL(string: "\(AppTelemetry.backendBaseURL)/status")
    }

    private init() {}

    func entry(for brand: Brand, region: Region) -> RegionalStatusEntry? {
        snapshot?.regions.first {
            $0.brand.lowercased() == brand.rawValue.lowercased()
                && $0.region.uppercased() == region.rawValue.uppercased()
        }
    }

    func fetchIfNeeded(force: Bool = false) async {
        if !force, let lastFetchTime, snapshot != nil,
           Date().timeIntervalSince(lastFetchTime) < cacheTTL {
            return
        }
        guard !isLoading else { return }
        guard let url = URL(string: "\(AppTelemetry.backendBaseURL)/v1/telemetry/status") else {
            return
        }

        isLoading = true
        defer { isLoading = false }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                lastError = "Unable to reach status service"
                return
            }
            let decoded = try JSONDecoder().decode(RegionalStatusSnapshot.self, from: data)
            snapshot = decoded
            lastFetchTime = Date()
            lastError = nil
        } catch {
            lastError = "Unable to load community status"
        }
    }

    #if DEBUG
    func seedPreviewSnapshot(_ preview: RegionalStatusSnapshot) {
        snapshot = preview
        lastFetchTime = Date()
        lastError = nil
    }

    static var samplePreviewSnapshot: RegionalStatusSnapshot {
        RegionalStatusSnapshot(
            windowDays: 7,
            updatedAt: Int64(Date().timeIntervalSince1970) - 180,
            minReporters: 3,
            regions: [
                RegionalStatusEntry(
                    brand: "hyundai", brandLabel: "Hyundai", region: "US", regionLabel: "USA",
                    isBeta: false, status: .healthy, successRate: 97, activity: "high",
                    operations: RegionalOperationsStatus(
                        login: .init(status: .healthy, successRate: 96),
                        status: .init(status: .healthy, successRate: 98),
                        commands: .init(status: .healthy, successRate: 95)
                    )
                ),
                RegionalStatusEntry(
                    brand: "kia", brandLabel: "Kia", region: "US", regionLabel: "USA",
                    isBeta: false, status: .healthy, successRate: 94, activity: "high",
                    operations: RegionalOperationsStatus(
                        login: .init(status: .healthy, successRate: 92),
                        status: .init(status: .healthy, successRate: 96),
                        commands: .init(status: .healthy, successRate: 91)
                    )
                ),
                RegionalStatusEntry(
                    brand: "hyundai", brandLabel: "Hyundai", region: "CA", regionLabel: "Canada",
                    isBeta: true, status: .healthy, successRate: 91, activity: "medium",
                    operations: RegionalOperationsStatus(
                        login: .init(status: .healthy, successRate: 89),
                        status: .init(status: .healthy, successRate: 93),
                        commands: .init(status: .healthy, successRate: 88)
                    )
                ),
                RegionalStatusEntry(
                    brand: "hyundai", brandLabel: "Hyundai", region: "EU", regionLabel: "Europe",
                    isBeta: true, status: .degraded, successRate: 76, activity: "medium",
                    operations: RegionalOperationsStatus(
                        login: .init(status: .degraded, successRate: 71),
                        status: .init(status: .healthy, successRate: 89),
                        commands: .init(status: .degraded, successRate: 68)
                    )
                ),
                RegionalStatusEntry(
                    brand: "kia", brandLabel: "Kia", region: "EU", regionLabel: "Europe",
                    isBeta: true, status: .issues, successRate: 42, activity: "low",
                    operations: RegionalOperationsStatus(
                        login: .init(status: .issues, successRate: 38),
                        status: .init(status: .degraded, successRate: 62),
                        commands: .init(status: .noData, successRate: nil)
                    )
                ),
                RegionalStatusEntry(
                    brand: "genesis", brandLabel: "Genesis", region: "US", regionLabel: "USA",
                    isBeta: true, status: .healthy, successRate: 93, activity: "low",
                    operations: RegionalOperationsStatus(
                        login: .init(status: .healthy, successRate: 95),
                        status: .init(status: .healthy, successRate: 94),
                        commands: .init(status: .healthy, successRate: 90)
                    )
                ),
                RegionalStatusEntry(
                    brand: "genesis", brandLabel: "Genesis", region: "CA", regionLabel: "Canada",
                    isBeta: true, status: .noData, successRate: nil, activity: "none",
                    operations: RegionalOperationsStatus(
                        login: .init(status: .noData, successRate: nil),
                        status: .init(status: .noData, successRate: nil),
                        commands: .init(status: .noData, successRate: nil)
                    )
                )
            ]
        )
    }

    static var sampleInsufficientDataSnapshot: RegionalStatusSnapshot {
        RegionalStatusSnapshot(
            windowDays: 7,
            updatedAt: Int64(Date().timeIntervalSince1970) - 60,
            minReporters: 3,
            regions: samplePreviewSnapshot.regions.map { entry in
                RegionalStatusEntry(
                    brand: entry.brand,
                    brandLabel: entry.brandLabel,
                    region: entry.region,
                    regionLabel: entry.regionLabel,
                    isBeta: entry.isBeta,
                    status: .noData,
                    successRate: nil,
                    activity: "none",
                    operations: RegionalOperationsStatus(
                        login: .init(status: .noData, successRate: nil),
                        status: .init(status: .noData, successRate: nil),
                        commands: .init(status: .noData, successRate: nil)
                    )
                )
            }
        )
    }
    #endif
}
