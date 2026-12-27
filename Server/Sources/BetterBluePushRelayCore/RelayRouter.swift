import BetterBlueServerShared
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

public enum RelayRouter {
    private static let maxRequestBodyBytes = 16 * 1024

    public static func build(engine: RelayEngine, config: RelayConfig) -> Router<ClientAddressRequestContext> {
        let router = Router(context: ClientAddressRequestContext.self)
        router.addMiddleware {
            CORSMiddleware()
            ClientAddressMiddleware(
                trustedProxyHops: config.trustedProxyHops,
                trustedHeaderName: config.trustedClientIPHeader
            )
        }

        router.get("/health") { _, _ -> Response in
            let body = await engine.health()
            return jsonResponse(status: .ok, body: body)
        }

        router.get("/admin") { _, _ -> Response in
            htmlResponse(status: .ok, body: AdminDashboardHTML.page)
        }

        router.get("/admin/dashboard") { _, _ -> Response in
            htmlResponse(status: .ok, body: AdminDashboardHTML.page)
        }

        router.get("/status") { _, _ -> Response in
            htmlResponse(status: .ok, body: PublicStatusHTML.page)
        }

        router.get("/v1/telemetry/status") { _, _ -> Response in
            do {
                let status = try await engine.publicRegionalStatus()
                return jsonResponse(status: .ok, body: status, cacheControl: "public, max-age=300")
            } catch {
                return jsonResponse(status: .internalServerError, body: ErrorResponse(error: "Failed to load status"))
            }
        }

        router.post("/v1/telemetry/client-health") { request, context -> Response in
            guard let body: ClientHealthReportRequest = await decodeBody(request, maxBytes: 8 * 1024) else {
                return jsonResponse(status: .badRequest, body: ErrorResponse(error: "Invalid JSON body"))
            }
            return outcomeResponse(await engine.ingestClientHealth(body, clientIP: context.clientAddress))
        }

        router.get("/admin/stats") { request, _ -> Response in
            if let authFailure = verifyAdminAuth(request, config: config) {
                return authFailure
            }
            do {
                let stats = try await engine.stats()
                return jsonResponse(status: .ok, body: stats)
            } catch {
                return jsonResponse(status: .internalServerError, body: ErrorResponse(error: "Failed to load stats"))
            }
        }

        router.get("/admin/metrics") { request, _ -> Response in
            if let authFailure = verifyAdminAuth(request, config: config) {
                return authFailure
            }
            let range = TelemetryRange.parse(request.uri.queryParameters.get("range"))
            do {
                let metrics = try await engine.metrics(range: range)
                return jsonResponse(status: .ok, body: metrics)
            } catch {
                return jsonResponse(status: .internalServerError, body: ErrorResponse(error: "Failed to load metrics"))
            }
        }

        router.get("/admin/client-health") { request, _ -> Response in
            if let authFailure = verifyAdminAuth(request, config: config) {
                return authFailure
            }
            let range = TelemetryRange.parse(request.uri.queryParameters.get("range"))
            let version = request.uri.queryParameters.get("version")
            let mode = request.uri.queryParameters.get("mode")
            do {
                let health = try await engine.clientHealthAdmin(range: range, version: version, mode: mode)
                return jsonResponse(status: .ok, body: health)
            } catch {
                return jsonResponse(status: .internalServerError, body: ErrorResponse(error: "Failed to load client health"))
            }
        }

        router.post("/wakeup") { request, context -> Response in
            guard let body: WakeupRegisterRequest = await decodeBody(request) else {
                return jsonResponse(status: .badRequest, body: ErrorResponse(error: "Invalid JSON body"))
            }
            return outcomeResponse(await engine.registerWakeup(body, clientIP: context.clientAddress))
        }

        router.post("/wakeup/unregister") { request, _ -> Response in
            guard let body: PushTokenRequest = await decodeBody(request) else {
                return jsonResponse(status: .badRequest, body: ErrorResponse(error: "Invalid JSON body"))
            }
            return outcomeResponse(await engine.unregisterWakeup(body))
        }

        router.post("/nightly") { request, context -> Response in
            guard let body: NightlyRegisterRequest = await decodeBody(request) else {
                return jsonResponse(status: .badRequest, body: ErrorResponse(error: "Invalid JSON body"))
            }
            return outcomeResponse(await engine.registerNightly(body, clientIP: context.clientAddress))
        }

        router.post("/nightly/unregister") { request, _ -> Response in
            guard let body: PushTokenRequest = await decodeBody(request) else {
                return jsonResponse(status: .badRequest, body: ErrorResponse(error: "Invalid JSON body"))
            }
            return outcomeResponse(await engine.unregisterNightly(body))
        }

        router.post("/nightly/ack") { request, _ -> Response in
            guard let body: NightlyAckRequest = await decodeBody(request) else {
                return jsonResponse(status: .badRequest, body: ErrorResponse(error: "Invalid JSON body"))
            }
            return outcomeResponse(await engine.ackNightly(body))
        }

        router.post("/liveactivity/start") { request, context -> Response in
            guard let body: LiveActivityStartRequest = await decodeBody(request) else {
                return jsonResponse(status: .badRequest, body: ErrorResponse(error: "Invalid JSON body"))
            }
            return outcomeResponse(await engine.startLiveActivity(body, clientIP: context.clientAddress))
        }

        router.post("/liveactivity/push") { request, context -> Response in
            guard let body: LiveActivityPushRequest = await decodeBody(request) else {
                return jsonResponse(status: .badRequest, body: ErrorResponse(error: "Invalid JSON body"))
            }
            return outcomeResponse(await engine.pushLiveActivity(body, clientIP: context.clientAddress))
        }

        router.post("/widgets/push") { request, context -> Response in
            guard let body: WidgetPushRequest = await decodeBody(request) else {
                return jsonResponse(status: .badRequest, body: ErrorResponse(error: "Invalid JSON body"))
            }
            return outcomeResponse(await engine.pushWidgetUpdate(body, clientIP: context.clientAddress))
        }

        return router
    }

    private static func decodeBody<T: Decodable>(_ request: Request, maxBytes: Int = maxRequestBodyBytes) async -> T? {
        guard let buffer = try? await request.body.collect(upTo: maxBytes) else {
            return nil
        }
        let data = Data(buffer.readableBytesView)
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func outcomeResponse<T: Encodable>(_ outcome: RelayOutcome<T>) -> Response {
        switch outcome {
        case .ok(let value): jsonResponse(status: .ok, body: value)
        case .badRequest(let err): jsonResponse(status: .badRequest, body: err)
        case .notFound(let err): jsonResponse(status: .notFound, body: err)
        case .payloadTooLarge(let err): jsonResponse(status: .contentTooLarge, body: err)
        case .tooManyRequests(let err): jsonResponse(status: .tooManyRequests, body: err)
        case .badGateway(let err): jsonResponse(status: .badGateway, body: err)
        case .internalError(let err): jsonResponse(status: .internalServerError, body: err)
        }
    }

    private static func verifyAdminAuth(_ request: Request, config: RelayConfig) -> Response? {
        guard let expected = config.adminToken, !expected.isEmpty else {
            return jsonResponse(status: .notFound, body: ErrorResponse(error: "Admin endpoints disabled"))
        }
        guard let authHeader = request.headers[.authorization],
              constantTimeEqual(authHeader, "Bearer \(expected)") else {
            return jsonResponse(status: .unauthorized, body: ErrorResponse(error: "Unauthorized"))
        }
        return nil
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }

    private static func htmlResponse(status: HTTPResponse.Status, body: String) -> Response {
        var headers = HTTPFields()
        headers[.contentType] = "text/html; charset=utf-8"
        headers[.cacheControl] = "no-store"
        return Response(
            status: status,
            headers: headers,
            body: .init(byteBuffer: ByteBuffer(bytes: Data(body.utf8)))
        )
    }

    private static func jsonResponse<T: Encodable>(
        status: HTTPResponse.Status,
        body: T,
        cacheControl: String? = nil
    ) -> Response {
        let data = (try? JSONEncoder().encode(body)) ?? Data("{\"error\":\"encoding\"}".utf8)
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        if let cacheControl {
            headers[.cacheControl] = cacheControl
        }
        return Response(
            status: status,
            headers: headers,
            body: .init(byteBuffer: ByteBuffer(bytes: data))
        )
    }
}

/// Minimal CORS middleware matching the legacy API Gateway configuration.
struct CORSMiddleware<Context: RequestContext>: RouterMiddleware {
    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        if request.method == .options {
            var headers = HTTPFields()
            headers[HTTPField.Name("Access-Control-Allow-Origin")!] = "*"
            headers[HTTPField.Name("Access-Control-Allow-Methods")!] = "GET, POST, OPTIONS"
            headers[HTTPField.Name("Access-Control-Allow-Headers")!] = "Content-Type, Authorization"
            return Response(status: .noContent, headers: headers)
        }
        var response = try await next(request, context)
        response.headers[HTTPField.Name("Access-Control-Allow-Origin")!] = "*"
        return response
    }
}
