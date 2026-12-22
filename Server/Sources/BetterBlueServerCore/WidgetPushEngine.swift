import BetterBlueKit
import BetterBlueServerShared
import Foundation
import Logging

/// Sends debounced `apns-push-type: widgets` notifications through
/// `BetterBluePushRelay` whenever a vehicle's cached status changes
/// meaningfully on `BetterBlueServer`, keeping iOS 26 / watchOS 26 widgets
/// and complications fresh within Apple's daily widget reload budget.
public actor WidgetPushEngine {
    public enum ChangeUrgency: Equatable, Sendable {
        case none
        case debounced
        case immediate
    }

    private let store: SQLiteServerStore
    private let relayClient: any LiveActivityPushClient
    private let logger: Logger
    private let debounceInterval: TimeInterval
    private var lastPushedAtByVIN: [String: Date] = [:]

    public init(
        store: SQLiteServerStore,
        relayClient: any LiveActivityPushClient,
        debounceInterval: TimeInterval = 10 * 60,
        logger: Logger = Logger(label: "betterblue.server.widget-push")
    ) {
        self.store = store
        self.relayClient = relayClient
        self.debounceInterval = debounceInterval
        self.logger = logger
    }

    // MARK: - Registration

    public func registerToken(
        deviceId: UUID,
        request: WidgetTokenRegisterRequest,
        now: Date = Date()
    ) async throws {
        let token = request.pushToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PushValidation.isValidPushToken(token) else {
            throw ServerStoreError.invalidInput("Invalid widget push token")
        }
        let platform = (request.platform?.lowercased() == "watchos") ? "watchos" : "ios"
        let vins = (request.vins ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }

        try await store.upsertWidgetToken(WidgetRegistration(
            pushToken: token,
            deviceId: deviceId,
            platform: platform,
            vins: vins,
            updatedAt: now
        ))
        logger.info("Registered \(platform) widget push token for device \(deviceId.uuidString.prefix(8)) (vins: \(vins.isEmpty ? "all" : "\(vins.count)"))")
    }

    public func unregisterToken(_ pushToken: String) async throws {
        try await store.deleteWidgetToken(pushToken)
    }

    // MARK: - Change Detection & Push Dispatch

    /// Evaluates whether a status transition warrants a widget reload push.
    public static func classifyChange(from previous: VehicleStatus?, to current: VehicleStatus) -> ChangeUrgency {
        guard let previous else { return .immediate }

        // Immediate triggers: discrete state flips users care about right away
        if previous.lockStatus != current.lockStatus { return .immediate }
        if previous.climateStatus.airControlOn != current.climateStatus.airControlOn { return .immediate }
        if previous.evStatus?.charging != current.evStatus?.charging { return .immediate }
        if previous.evStatus?.plugType != current.evStatus?.plugType { return .immediate }
        if previous.doorOpen != current.doorOpen { return .immediate }
        if previous.trunkOpen != current.trunkOpen { return .immediate }
        if previous.hoodOpen != current.hoodOpen { return .immediate }

        // Debounced triggers: gradually changing readings (battery %, gas %, range)
        let prevEVPct = previous.evStatus.map { Int($0.evRange.percentage.rounded()) }
        let currEVPct = current.evStatus.map { Int($0.evRange.percentage.rounded()) }
        if prevEVPct != currEVPct { return .debounced }

        let prevGasPct = previous.gasRange.map { Int($0.percentage.rounded()) }
        let currGasPct = current.gasRange.map { Int($0.percentage.rounded()) }
        if prevGasPct != currGasPct { return .debounced }

        if previous.odometer?.length != current.odometer?.length { return .debounced }

        return .none
    }

    @discardableResult
    public func handleStatusUpdated(
        vin: String,
        previous: VehicleStatus?,
        current: VehicleStatus,
        now: Date = Date()
    ) async -> Int {
        let urgency = Self.classifyChange(from: previous, to: current)
        switch urgency {
        case .none:
            return 0
        case .debounced:
            if let last = lastPushedAtByVIN[vin], now.timeIntervalSince(last) < debounceInterval {
                return 0
            }
        case .immediate:
            break
        }

        let registrations: [WidgetRegistration]
        do {
            registrations = try await store.listWidgetTokens(matchingVIN: vin)
        } catch {
            logger.error("Failed listing widget tokens for \(vin.prefix(8)): \(error)")
            return 0
        }
        guard !registrations.isEmpty else { return 0 }

        var sentCount = 0
        for reg in registrations {
            let result = await relayClient.pushWidgetUpdate(WidgetPushRequest(
                pushToken: reg.pushToken,
                platform: reg.platform
            ))
            switch result {
            case .sent:
                sentCount += 1
            case .invalidToken(let reason):
                logger.info("Removing invalid \(reg.platform) widget push token (\(reason))")
                try? await store.deleteWidgetToken(reg.pushToken)
            case .failed(let status, let reason):
                logger.warning("Widget push failed (\(status)): \(reason)")
            }
        }

        if sentCount > 0 {
            lastPushedAtByVIN[vin] = now
            logger.info("Sent \(sentCount) widget push update(s) for \(vin.prefix(8)) (\(urgency))")
        }
        return sentCount
    }
}
