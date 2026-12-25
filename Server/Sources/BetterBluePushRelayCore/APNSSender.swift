import APNS
import APNSCore
import BetterBlueServerShared
import Crypto
import Foundation
import NIOPosix

public enum APNSSendResult: Sendable, Equatable {
    case sent
    case payloadTooLarge(bytes: Int)
    case notConfigured
    case failed(status: Int?, reason: String, isInvalidToken: Bool)
}

public protocol APNSSender: Sendable {
    var isConfigured: Bool { get }

    func sendBackgroundWakeup(
        deviceToken: String,
        payload: [String: Bool],
        expiryEpochSeconds: Int
    ) async -> APNSSendResult

    func sendLiveActivityStart(
        pushToStartToken: String,
        attributesType: String,
        attributes: JSONValue,
        contentState: JSONValue,
        alert: LiveActivityAlert,
        staleDateEpoch: Int?,
        expiryEpochSeconds: Int
    ) async -> APNSSendResult

    func sendLiveActivityUpdateOrEnd(
        deviceToken: String,
        event: LiveActivityPushEvent,
        contentState: JSONValue,
        staleDateEpoch: Int?,
        dismissalDateEpoch: Int?,
        alert: LiveActivityAlert?,
        priority: Int,
        expiryEpochSeconds: Int
    ) async -> APNSSendResult

    func sendWidgetUpdate(
        deviceToken: String,
        isWatchOS: Bool
    ) async -> APNSSendResult

    func shutdown() async throws
}

/// Production APNs sender backed by `APNSwift` (`APNSClient` over a persistent
/// HTTP/2 connection pool with automatic JWT refresh).
public final class LiveAPNSSender: APNSSender, Sendable {
    public static let maxLiveActivityPayloadBytes = 4096

    private let client: APNSClient<JSONDecoder, JSONEncoder>?
    private let bundleID: String
    private let encoder = JSONEncoder()

    public var isConfigured: Bool { client != nil }

    public init(config: RelayConfig) throws {
        self.bundleID = config.apnsBundleID
        guard let pem = config.apnsKeyPEM else {
            self.client = nil
            return
        }
        let privateKey = try P256.Signing.PrivateKey(pemRepresentation: pem)
        let environment: APNSEnvironment = config.apnsEnvironment == "production" ? .production : .development
        let apnsConfig = APNSClientConfiguration(
            authenticationMethod: .jwt(
                privateKey: privateKey,
                keyIdentifier: config.apnsKeyID,
                teamIdentifier: config.apnsTeamID
            ),
            environment: environment
        )
        self.client = APNSClient(
            configuration: apnsConfig,
            eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton),
            responseDecoder: JSONDecoder(),
            requestEncoder: JSONEncoder()
        )
    }

    public func sendBackgroundWakeup(
        deviceToken: String,
        payload: [String: Bool],
        expiryEpochSeconds: Int
    ) async -> APNSSendResult {
        guard let client else { return .notConfigured }
        let notification = APNSBackgroundNotification(
            expiration: .timeIntervalSince1970InSeconds(expiryEpochSeconds),
            topic: bundleID,
            payload: payload
        )
        do {
            _ = try await client.sendBackgroundNotification(notification, deviceToken: deviceToken)
            return .sent
        } catch {
            return classifyError(error)
        }
    }

    public func sendLiveActivityStart(
        pushToStartToken: String,
        attributesType: String,
        attributes: JSONValue,
        contentState: JSONValue,
        alert: LiveActivityAlert,
        staleDateEpoch: Int?,
        expiryEpochSeconds: Int
    ) async -> APNSSendResult {
        guard let client else { return .notConfigured }
        let nowSec = Int(Date().timeIntervalSince1970)
        let title = String((alert.title?.isEmpty == false ? alert.title! : "BetterBlue").prefix(64))
        let body = String((alert.body ?? "").prefix(128))
        let apnsAlert = APNSAlertNotificationContent(
            title: .raw(title),
            body: .raw(body)
        )
        let notification = APNSStartLiveActivityNotification(
            expiration: .timeIntervalSince1970InSeconds(expiryEpochSeconds),
            priority: .immediately,
            appID: bundleID,
            contentState: contentState,
            timestamp: nowSec,
            staleDate: staleDateEpoch,
            attributes: attributes,
            attributesType: attributesType,
            alert: apnsAlert
        )
        if let encoded = try? encoder.encode(notification),
           encoded.count > Self.maxLiveActivityPayloadBytes {
            return .payloadTooLarge(bytes: encoded.count)
        }
        do {
            _ = try await client.sendStartLiveActivityNotification(
                notification,
                pushToStartToken: pushToStartToken
            )
            return .sent
        } catch {
            return classifyError(error)
        }
    }

    public func sendLiveActivityUpdateOrEnd(
        deviceToken: String,
        event: LiveActivityPushEvent,
        contentState: JSONValue,
        staleDateEpoch: Int?,
        dismissalDateEpoch: Int?,
        alert: LiveActivityAlert?,
        priority: Int = 10,
        expiryEpochSeconds: Int
    ) async -> APNSSendResult {
        guard let client else { return .notConfigured }
        let nowSec = Int(Date().timeIntervalSince1970)
        let apnsEvent: APNSLiveActivityNotificationEvent = (event == .end) ? .end : .update
        let apnsPriority: APNSPriority = (priority == 5) ? .consideringDevicePower : .immediately
        let apnsDismissal: APNSLiveActivityDismissalDate = if let dismissalDateEpoch {
            .timeIntervalSince1970InSeconds(dismissalDateEpoch)
        } else {
            .none
        }
        let apnsAlert: APNSAlertNotificationContent? = if let alert, (alert.title != nil || alert.body != nil) {
            APNSAlertNotificationContent(
                title: alert.title.map { .raw(String($0.prefix(64))) },
                body: alert.body.map { .raw(String($0.prefix(128))) }
            )
        } else {
            nil
        }
        let notification = APNSLiveActivityNotification(
            expiration: .timeIntervalSince1970InSeconds(expiryEpochSeconds),
            priority: apnsPriority,
            appID: bundleID,
            contentState: contentState,
            event: apnsEvent,
            alert: apnsAlert,
            timestamp: nowSec,
            dismissalDate: apnsDismissal,
            staleDate: staleDateEpoch
        )
        if let encoded = try? encoder.encode(notification),
           encoded.count > Self.maxLiveActivityPayloadBytes {
            return .payloadTooLarge(bytes: encoded.count)
        }
        do {
            _ = try await client.sendLiveActivityNotification(notification, deviceToken: deviceToken)
            return .sent
        } catch {
            return classifyError(error)
        }
    }

    public func sendWidgetUpdate(
        deviceToken: String,
        isWatchOS: Bool
    ) async -> APNSSendResult {
        guard let client else { return .notConfigured }
        let appID = isWatchOS ? "\(bundleID).watchkitapp" : bundleID
        let notification = APNSWidgetsNotification(appID: appID)
        do {
            _ = try await client.sendWidgetsNotification(
                notification: notification,
                deviceToken: deviceToken
            )
            return .sent
        } catch {
            return classifyError(error)
        }
    }

    public func shutdown() async throws {
        if let client {
            try await client.shutdown()
        }
    }

    private func classifyError(_ error: Error) -> APNSSendResult {
        if let apnsError = error as? APNSError {
            let status = Int(apnsError.responseStatus)
            let reasonStr = apnsError.reason?.reason ?? "APNs HTTP \(status)"
            let invalidReasons: Set<String> = [
                "Unregistered",
                "BadDeviceToken",
                "ExpiredToken",
                "DeviceTokenNotForTopic"
            ]
            let invalidToken = (status == 410) || invalidReasons.contains(reasonStr)
            return .failed(status: status, reason: reasonStr, isInvalidToken: invalidToken)
        }
        return .failed(status: nil, reason: String(describing: error), isInvalidToken: false)
    }
}
