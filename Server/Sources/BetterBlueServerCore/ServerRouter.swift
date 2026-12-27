import BetterBlueKit
import BetterBlueServerShared
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

public enum ServerRouter {
    private static let defaultMaxBodyBytes = 256 * 1024
    private static let surroundViewMaxBodyBytes = 10 * 1024 * 1024

    public static func build(
        store: SQLiteServerStore,
        auth: AuthService,
        oem: OEMSessionManager,
        liveActivity: LiveActivityEngine,
        jobs: DelayedJobEngine,
        widgetPush: WidgetPushEngine? = nil,
        startedAt: Date = Date(),
        trustedProxyHops: Int = 0,
        trustedClientIPHeader: String? = nil
    ) -> Router<ClientAddressRequestContext> {
        let router = Router(context: ClientAddressRequestContext.self)
        router.addMiddleware {
            ClientAddressMiddleware(
                trustedProxyHops: trustedProxyHops,
                trustedHeaderName: trustedClientIPHeader
            )
        }

        // MARK: - Unauthenticated Routes (Health & Pairing ONLY)

        router.get("/v1/health") { _, _ -> Response in
            let devices = (try? await store.activeDeviceCount()) ?? 0
            let accounts = (try? await store.accountCount()) ?? 0
            return jsonResponse(
                status: .ok,
                body: ServerHealthResponse(
                    uptimeSeconds: max(0, Int(Date().timeIntervalSince(startedAt))),
                    pairedDevices: devices,
                    accountsCount: accounts
                )
            )
        }

        router.post("/v1/pair") { request, context -> Response in
            guard let body: PairRequest = await decodeBody(request) else {
                return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
            }
            do {
                let accounts = try await oem.listAccountSummaries()
                let response = try await auth.pair(request: body, clientIP: context.clientAddress, accounts: accounts)
                return jsonResponse(status: .ok, body: response)
            } catch let authError as AuthError {
                return authErrorResponse(authError)
            } catch {
                return mapErrorResponse(error)
            }
        }

        // MARK: - Devices & Invites

        router.post("/v1/invites") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { device in
                let invite = try await auth.createInvite(forDevice: device)
                return jsonResponse(status: .created, body: invite)
            }
        }

        router.get("/v1/devices") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                let devices = try await auth.listDevices()
                return jsonResponse(status: .ok, body: devices)
            }
        }

        router.delete("/v1/devices/:id") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let idStr = context.parameters.get("id"), let id = UUID(uuidString: idStr) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid device id"))
                }
                let revoked = try await auth.revokeDevice(id: id)
                if revoked {
                    await liveActivity.cancelCommandConfirmations(forDeviceId: id)
                }
                guard revoked else {
                    return jsonResponse(status: .notFound, body: ServerAPIErrorResponse(error: "Device not found"))
                }
                return jsonResponse(status: .ok, body: SuccessResponse(success: true))
            }
        }

        // MARK: - Accounts & MFA

        router.get("/v1/accounts") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                let accounts = try await oem.listAccountSummaries()
                return jsonResponse(status: .ok, body: accounts)
            }
        }

        router.post("/v1/accounts") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let body: AccountUpsertRequest = await decodeBody(request) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                let summary = try await oem.upsertAccount(body)
                return jsonResponse(status: .ok, body: summary)
            }
        }

        router.delete("/v1/accounts/:id") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let idStr = context.parameters.get("id"), let id = UUID(uuidString: idStr) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid account id"))
                }
                let deleted = try await oem.deleteAccount(id: id)
                guard deleted else {
                    return jsonResponse(status: .notFound, body: ServerAPIErrorResponse(error: "Account not found"))
                }
                return jsonResponse(status: .ok, body: SuccessResponse(success: true))
            }
        }

        router.post("/v1/accounts/:id/login") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let idStr = context.parameters.get("id"), let id = UUID(uuidString: idStr) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid account id"))
                }
                let summary = try await oem.loginAccount(id: id)
                return jsonResponse(status: .ok, body: summary)
            }
        }

        router.post("/v1/accounts/:id/mfa/send") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let idStr = context.parameters.get("id"), let id = UUID(uuidString: idStr) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid account id"))
                }
                guard let body: MFASendRequest = await decodeBody(request) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                try await oem.sendMFACode(accountId: id, request: body)
                return jsonResponse(status: .ok, body: SuccessResponse(success: true))
            }
        }

        router.post("/v1/accounts/:id/mfa/verify") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let idStr = context.parameters.get("id"), let id = UUID(uuidString: idStr) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid account id"))
                }
                guard let body: MFAVerifyRequest = await decodeBody(request) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                let result = try await oem.verifyMFACode(accountId: id, request: body)
                return jsonResponse(status: .ok, body: result)
            }
        }

        router.post("/v1/accounts/:id/mfa/complete") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let idStr = context.parameters.get("id"), let id = UUID(uuidString: idStr) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid account id"))
                }
                guard let body: MFACompleteRequest = await decodeBody(request) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                let summary = try await oem.completeMFALogin(accountId: id, request: body)
                return jsonResponse(status: .ok, body: summary)
            }
        }

        // MARK: - Vehicles, Status, Commands, Trips, Surround View

        router.get("/v1/vehicles") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                let refresh = request.uri.queryParameters.get("refresh") == "true"
                let vehicles = try await oem.listVehicles(refresh: refresh)
                return jsonResponse(status: .ok, body: vehicles)
            }
        }

        router.get("/v1/vehicles/:vin/status") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let vin = context.parameters.get("vin"), !vin.isEmpty else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Missing vin"))
                }
                let cachedParam = request.uri.queryParameters.get("cached")
                let cached = cachedParam != "false"
                let status = try await oem.fetchVehicleStatus(vin: vin, cached: cached)
                return jsonResponse(status: .ok, body: status)
            }
        }

        router.post("/v1/vehicles/:vin/commands") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let vin = context.parameters.get("vin"), !vin.isEmpty else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Missing vin"))
                }
                guard let body: VehicleCommandDTO = await decodeBody(request) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                let result = try await oem.sendCommand(vin: vin, commandDTO: body)
                return jsonResponse(status: .ok, body: result)
            }
        }

        router.post("/v1/vehicles/:vin/commands/delayed") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let vin = context.parameters.get("vin"), !vin.isEmpty else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Missing vin"))
                }
                guard let body: DelayedCommandRequest = await decodeBody(request) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                let job = try await jobs.schedule(vin: vin, request: body)
                return jsonResponse(status: .created, body: job)
            }
        }

        router.get("/v1/vehicles/:vin/trips/summary") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let vin = context.parameters.get("vin"), !vin.isEmpty else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Missing vin"))
                }
                let summary = try await oem.fetchEVTripSummary(vin: vin)
                return jsonResponse(status: .ok, body: summary)
            }
        }

        router.get("/v1/vehicles/:vin/trips/info") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let vin = context.parameters.get("vin"), !vin.isEmpty else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Missing vin"))
                }
                let dateParam = request.uri.queryParameters.get("date")
                let date = parseDateParameter(dateParam) ?? Date()
                let info = try await oem.fetchEVTripInfo(vin: vin, date: date)
                return jsonResponse(status: .ok, body: info)
            }
        }

        router.get("/v1/vehicles/:vin/surround-view") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let vin = context.parameters.get("vin"), !vin.isEmpty else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Missing vin"))
                }
                let captures = try await oem.fetchSurroundViewCaptures(vin: vin)
                return jsonResponse(status: .ok, body: captures)
            }
        }

        router.post("/v1/vehicles/:vin/surround-view/capture") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let vin = context.parameters.get("vin"), !vin.isEmpty else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Missing vin"))
                }
                try await oem.requestSurroundViewCapture(vin: vin)
                return jsonResponse(status: .accepted, body: SuccessResponse(success: true))
            }
        }

        router.post("/v1/vehicles/:vin/surround-view/imagery") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let vin = context.parameters.get("vin"), !vin.isEmpty else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Missing vin"))
                }
                guard let body: SurroundViewCaptureDTO = await decodeBody(
                    request,
                    maxBytes: surroundViewMaxBodyBytes
                ) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                let loaded = try await oem.fetchSurroundViewImagery(vin: vin, capture: body)
                return jsonResponse(status: .ok, body: loaded)
            }
        }

        // MARK: - Live Activity Tokens & Delayed Jobs

        router.post("/v1/liveactivity/tokens") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { device in
                guard let body: LiveActivityTokenRegisterRequest = await decodeBody(request) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                try await liveActivity.registerTokens(deviceId: device.id, request: body)
                return jsonResponse(status: .ok, body: SuccessResponse(success: true))
            }
        }

        router.delete("/v1/liveactivity/tokens") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let body: LiveActivityTokenUnregisterRequest = await decodeBody(request) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                try await liveActivity.unregisterToken(body.pushToken)
                return jsonResponse(status: .ok, body: SuccessResponse(success: true))
            }
        }

        // MARK: - WidgetKit Push Tokens

        router.post("/v1/widgets/tokens") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { device in
                guard let widgetPush else {
                    return jsonResponse(status: .serviceUnavailable, body: ServerAPIErrorResponse(error: "Widget push not configured"))
                }
                guard let body: WidgetTokenRegisterRequest = await decodeBody(request) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                try await widgetPush.registerToken(deviceId: device.id, request: body)
                return jsonResponse(status: .ok, body: SuccessResponse(success: true))
            }
        }

        router.delete("/v1/widgets/tokens") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let widgetPush else {
                    return jsonResponse(status: .serviceUnavailable, body: ServerAPIErrorResponse(error: "Widget push not configured"))
                }
                guard let body: WidgetTokenUnregisterRequest = await decodeBody(request) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid JSON body"))
                }
                try await widgetPush.unregisterToken(body.pushToken)
                return jsonResponse(status: .ok, body: SuccessResponse(success: true))
            }
        }

        router.get("/v1/jobs") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                let includeCompleted = request.uri.queryParameters.get("all") == "true"
                let allJobs = try await jobs.listJobs(includeCompleted: includeCompleted)
                return jsonResponse(status: .ok, body: allJobs)
            }
        }

        router.delete("/v1/jobs/:id") { request, context -> Response in
            await authenticated(request, context: context, auth: auth) { _ in
                guard let idStr = context.parameters.get("id"), let id = UUID(uuidString: idStr) else {
                    return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: "Invalid job id"))
                }
                guard let cancelled = try await jobs.cancelJob(id: id) else {
                    return jsonResponse(status: .notFound, body: ServerAPIErrorResponse(error: "Job not found"))
                }
                return jsonResponse(status: .ok, body: cancelled)
            }
        }

        return router
    }

    // MARK: - Auth & Error Helpers

    private static func authenticated(
        _ request: Request,
        context: ClientAddressRequestContext,
        auth: AuthService,
        handler: (PairedDeviceSummary) async throws -> Response
    ) async -> Response {
        let bearer = extractBearerToken(request)
        do {
            let device = try await auth.authenticate(bearerToken: bearer, clientIP: context.clientAddress)
            return try await handler(device)
        } catch let authError as AuthError {
            return authErrorResponse(authError)
        } catch {
            return mapErrorResponse(error)
        }
    }

    private static func extractBearerToken(_ request: Request) -> String? {
        guard let header = request.headers[.authorization] else { return nil }
        let prefix = "Bearer "
        guard header.hasPrefix(prefix) else { return nil }
        return String(header.dropFirst(prefix.count))
    }

    private static func authErrorResponse(_ error: AuthError) -> Response {
        switch error {
        case .rateLimited:
            return jsonResponse(
                status: .tooManyRequests,
                body: ServerAPIErrorResponse(error: "Too many failed authentication attempts; try again shortly")
            )
        case .invalidToken:
            return jsonResponse(
                status: .unauthorized,
                body: ServerAPIErrorResponse(error: "Invalid or expired pairing token")
            )
        case .unauthorized:
            return jsonResponse(
                status: .unauthorized,
                body: ServerAPIErrorResponse(error: "Unauthorized")
            )
        case .bootstrapAlreadyConsumed:
            return jsonResponse(
                status: .forbidden,
                body: ServerAPIErrorResponse(error: "Bootstrap token already consumed; generate an invite code from a paired device")
            )
        }
    }

    private static func mapErrorResponse(_ error: Error) -> Response {
        if let apiError = error as? APIError {
            let status: HTTPResponse.Status
            switch apiError.errorType {
            case .invalidCredentials:
                status = .unauthorized
            case .requiresMFA:
                status = .preconditionRequired
            case .concurrentRequest:
                status = .conflict
            case .featureNotSupported, .regionNotSupported, .invalidPin:
                status = .unprocessableContent
            case .serverError, .failedRetryLogin, .invalidVehicleSession:
                status = .badGateway
            case .general, .kiaInvalidRequest, .statusVerificationTimeout:
                status = .badRequest
            }
            return jsonResponse(
                status: status,
                body: ServerAPIErrorResponse(error: apiError.message, apiError: apiError)
            )
        }

        if let storeError = error as? ServerStoreError {
            switch storeError {
            case .notFound(let msg):
                return jsonResponse(status: .notFound, body: ServerAPIErrorResponse(error: msg))
            case .invalidInput(let msg):
                return jsonResponse(status: .badRequest, body: ServerAPIErrorResponse(error: msg))
            default:
                return jsonResponse(
                    status: .internalServerError,
                    body: ServerAPIErrorResponse(error: "Storage error")
                )
            }
        }

        return jsonResponse(
            status: .internalServerError,
            body: ServerAPIErrorResponse(error: error.localizedDescription)
        )
    }

    private static func decodeBody<T: Decodable>(
        _ request: Request,
        maxBytes: Int = defaultMaxBodyBytes
    ) async -> T? {
        do {
            let buffer = try await request.body.collect(upTo: maxBytes)
            let data = Data(buffer.readableBytesView)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(T.self, from: data)
        } catch {
            return nil
        }
    }

    private static func jsonResponse<T: Encodable>(status: HTTPResponse.Status, body: T) -> Response {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = (try? encoder.encode(body)) ?? Data("{\"error\":\"encoding failure\"}".utf8)
        var headers = HTTPFields()
        headers[.contentType] = "application/json; charset=utf-8"
        return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }

    private static func parseDateParameter(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        if let parsed = iso.date(from: raw) { return parsed }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        return df.date(from: raw)
    }
}
