import BetterBlueServerShared
import Foundation
import Logging

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum PushRelayResult: Sendable, Equatable {
    case sent
    case invalidToken(String)
    case failed(Int, String)
}

/// Abstract client for sending E2EE Live Activity pushes (`priority: 10`)
/// through a composable `BetterBluePushRelay` container (Mark's Railway relay
/// by default, or a co-located `http://push-relay:8080` container under
/// `docker compose --profile own-apns`).
public protocol LiveActivityPushClient: Sendable {
    func pushLiveActivity(_ request: LiveActivityPushRequest) async -> PushRelayResult
    func pushWidgetUpdate(_ request: WidgetPushRequest) async -> PushRelayResult
}

public extension LiveActivityPushClient {
    func pushWidgetUpdate(_ request: WidgetPushRequest) async -> PushRelayResult {
        .sent
    }
}

public final class HTTPPushRelayClient: LiveActivityPushClient, @unchecked Sendable {
    private let baseURL: String
    private let session: URLSession
    private let logger: Logger

    public init(
        baseURL: String,
        session: URLSession = .shared,
        logger: Logger = Logger(label: "betterblue.server.relay-client")
    ) {
        self.baseURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.session = session
        self.logger = logger
    }

    public func pushLiveActivity(_ payload: LiveActivityPushRequest) async -> PushRelayResult {
        await postRelay(path: "/liveactivity/push", payload: payload, label: "Live Activity")
    }

    public func pushWidgetUpdate(_ payload: WidgetPushRequest) async -> PushRelayResult {
        await postRelay(path: "/widgets/push", payload: payload, label: "Widget")
    }

    private func postRelay<T: Encodable>(path: String, payload: T, label: String) async -> PushRelayResult {
        guard let url = URL(string: "\(baseURL)\(path)") else {
            return .failed(0, "Invalid PUSH_RELAY_URL: \(baseURL)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15

        do {
            let encoder = JSONEncoder()
            request.httpBody = try encoder.encode(payload)

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed(0, "Non-HTTP response from push relay")
            }

            if http.statusCode == 200 {
                return .sent
            }

            let decodedError = try? JSONDecoder().decode(ErrorResponse.self, from: data)
            let reason = decodedError?.apnsReason ?? decodedError?.error ?? "HTTP \(http.statusCode)"

            if http.statusCode == 404 || http.statusCode == 410 || reason == "BadDeviceToken" || reason == "Unregistered" {
                logger.warning("Push relay reported invalid \(label) token: \(reason)")
                return .invalidToken(reason)
            }

            logger.warning("Push relay returned HTTP \(http.statusCode) for \(label): \(reason)")
            return .failed(http.statusCode, reason)
        } catch {
            logger.error("Push relay \(label) request failed: \(error)")
            return .failed(0, error.localizedDescription)
        }
    }
}
