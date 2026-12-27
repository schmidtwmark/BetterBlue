import BetterBluePushRelayCore
import BetterBlueServerShared
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import NIOCore
import Testing

private let validTokenA = String(repeating: "a", count: 64)
private let validTokenB = String(repeating: "b", count: 64)
private let validTokenC = String(repeating: "c", count: 64)

private actor MockAPNSSender: APNSSender {
    nonisolated let isConfigured: Bool
    struct BackgroundCall: Sendable, Equatable {
        let token: String
        let payload: [String: Bool]
        let expiry: Int
    }
    struct LiveStartCall: Sendable, Equatable {
        let token: String
        let attributesType: String
        let attributes: JSONValue
        let contentState: JSONValue
        let alert: LiveActivityAlert
        let staleDate: Int?
    }
    struct LiveUpdateCall: Sendable, Equatable {
        let token: String
        let event: LiveActivityPushEvent
        let contentState: JSONValue
        let staleDate: Int?
        let dismissalDate: Int?
        let priority: Int
    }
    struct WidgetCall: Sendable, Equatable {
        let token: String
        let isWatchOS: Bool
    }

    var backgroundCalls: [BackgroundCall] = []
    var liveStartCalls: [LiveStartCall] = []
    var liveUpdateCalls: [LiveUpdateCall] = []
    var widgetCalls: [WidgetCall] = []
    var nextResultsByToken: [String: APNSSendResult] = [:]
    var onSendHook: (@Sendable (String) async -> Void)?

    init(isConfigured: Bool = true) {
        self.isConfigured = isConfigured
    }

    func setResult(_ result: APNSSendResult, for token: String) {
        nextResultsByToken[token] = result
    }

    func setOnSendHook(_ hook: (@Sendable (String) async -> Void)?) {
        onSendHook = hook
    }

    func sendBackgroundWakeup(
        deviceToken: String,
        payload: [String: Bool],
        expiryEpochSeconds: Int
    ) async -> APNSSendResult {
        backgroundCalls.append(BackgroundCall(token: deviceToken, payload: payload, expiry: expiryEpochSeconds))
        if let hook = onSendHook { await hook(deviceToken) }
        return nextResultsByToken[deviceToken] ?? .sent
    }

    func sendLiveActivityStart(
        pushToStartToken: String,
        attributesType: String,
        attributes: JSONValue,
        contentState: JSONValue,
        alert: LiveActivityAlert,
        staleDateEpoch: Int?,
        expiryEpochSeconds: Int
    ) async -> APNSSendResult {
        liveStartCalls.append(LiveStartCall(
            token: pushToStartToken,
            attributesType: attributesType,
            attributes: attributes,
            contentState: contentState,
            alert: alert,
            staleDate: staleDateEpoch
        ))
        return nextResultsByToken[pushToStartToken] ?? .sent
    }

    func sendLiveActivityUpdateOrEnd(
        deviceToken: String,
        event: LiveActivityPushEvent,
        contentState: JSONValue,
        staleDateEpoch: Int?,
        dismissalDateEpoch: Int?,
        alert: LiveActivityAlert?,
        priority: Int,
        expiryEpochSeconds: Int
    ) async -> APNSSendResult {
        liveUpdateCalls.append(LiveUpdateCall(
            token: deviceToken,
            event: event,
            contentState: contentState,
            staleDate: staleDateEpoch,
            dismissalDate: dismissalDateEpoch,
            priority: priority
        ))
        return nextResultsByToken[deviceToken] ?? .sent
    }

    func sendWidgetUpdate(
        deviceToken: String,
        isWatchOS: Bool
    ) async -> APNSSendResult {
        widgetCalls.append(WidgetCall(token: deviceToken, isWatchOS: isWatchOS))
        return nextResultsByToken[deviceToken] ?? .sent
    }

    func shutdown() async throws {}
}

@Suite("BetterBlueServerShared & Push Relay Tests")
struct PushRelayTests {
    @Test("AES-256-GCM LiveActivityCipher round-trips JSON and rejects tampered boxes / wrong keys")
    func cipherRoundTrip() throws {
        struct SampleState: Codable, Equatable {
            let vin: String
            let soc: Int
            let powerKW: Double
            let charging: Bool
        }
        let keyB64 = LiveActivityCipher.generateKeyBase64()
        let key = try LiveActivityCipher.parseKey(base64: keyB64)
        let original = SampleState(vin: "KM8KRDDF0NU123456", soc: 72, powerKW: 9.2, charging: true)

        let encrypted = try LiveActivityCipher.encryptJSON(original, key: key)
        #expect(!encrypted.contains("KM8KRDDF0NU123456"))
        #expect(!encrypted.contains("powerKW"))
        // Fresh random nonce per encryption ensures identical plaintexts produce distinct ciphertexts.
        let encryptedAgain = try LiveActivityCipher.encryptJSON(original, key: key)
        #expect(encrypted != encryptedAgain)

        let decrypted = try LiveActivityCipher.decryptJSON(SampleState.self, from: encrypted, key: key)
        #expect(decrypted == original)

        // Wrong key must fail
        let otherKey = try LiveActivityCipher.parseKey(base64: LiveActivityCipher.generateKeyBase64())
        #expect(throws: LiveActivityCipher.CipherError.invalidCiphertext) {
            _ = try LiveActivityCipher.decryptJSON(SampleState.self, from: encrypted, key: otherKey)
        }

        // Tampered ciphertext must fail
        var bytes = Data(base64Encoded: encrypted)!
        bytes[bytes.count - 1] ^= 0xFF
        #expect(throws: LiveActivityCipher.CipherError.invalidCiphertext) {
            _ = try LiveActivityCipher.decrypt(bytes.base64EncodedString(), key: key)
        }
    }

    @Test("Encrypted ContentState envelope stays well under APNs 4 KB budget and round-trips ISO-8601 dates")
    func encryptedContentStateEnvelope() throws {
        struct MockEVStatus: Codable, Equatable {
            let charging: Bool
            let chargeSpeed: Double
            let targetSocAC: Double?
        }
        struct MockVehicleStatus: Codable, Equatable {
            let vin: String
            let lastUpdated: Date
            let syncDate: Date?
            let evStatus: MockEVStatus
        }
        struct MockContentState: Codable, Equatable {
            let status: MockVehicleStatus
            let activityType: String
            let activityState: String
            let isRefreshing: Bool
            let wakeupCount: Int
            let vehicleName: String?
            let chargingColorName: String?
        }

        let key = try LiveActivityCipher.parseKey(base64: LiveActivityCipher.generateKeyBase64())
        let now = Date(timeIntervalSince1970: 1_797_300_000)
        let original = MockContentState(
            status: MockVehicleStatus(
                vin: "KM8KRDDF0PU123456",
                lastUpdated: now,
                syncDate: now.addingTimeInterval(-30),
                evStatus: MockEVStatus(charging: true, chargeSpeed: 11.2, targetSocAC: 80)
            ),
            activityType: "charging",
            activityState: "running",
            isRefreshing: false,
            wakeupCount: 3,
            vehicleName: "My Ioniq 5",
            chargingColorName: "green"
        )

        let ciphertext = try LiveActivityCipher.encryptJSON(original, key: key)
        let envelopeJSON = try JSONEncoder().encode(["encryptedPayload": ciphertext])
        #expect(envelopeJSON.count < 1024)
        let envelopeString = String(decoding: envelopeJSON, as: UTF8.self)
        #expect(!envelopeString.contains("KM8KRDDF0PU123456"))
        #expect(!envelopeString.contains("My Ioniq 5"))

        let decrypted = try LiveActivityCipher.decryptJSON(MockContentState.self, from: ciphertext, key: key)
        #expect(decrypted == original)
    }

    @Test("Rejects invalid push tokens and unsupported activity types across endpoints")
    func validationRejectsBadInputs() async throws {
        let store = try SQLiteRelayStore(path: ":memory:")
        let apns = MockAPNSSender()
        let config = RelayConfig(sqlitePath: ":memory:", apnsEnvironment: "development")
        let engine = RelayEngine(store: store, apns: apns, config: config)
        let router = RelayRouter.build(engine: engine, config: config)
        let app = Application(router: router)

        try await app.test(.router) { client in
            for badToken in ["", "too-short", "nightly#\(validTokenA)", "not-hex-zzzzzzzzzzzzzzzzzzzzzzzzzzzz"] {
                let body = try JSONEncoder().encode(WakeupRegisterRequest(pushToken: badToken))
                try await client.execute(
                    uri: "/wakeup",
                    method: .post,
                    body: ByteBuffer(bytes: body)
                ) { res in
                    #expect(res.status == .badRequest)
                }
            }

            let climateBody = try JSONEncoder().encode(
                WakeupRegisterRequest(pushToken: validTokenA, activityType: "climate")
            )
            try await client.execute(
                uri: "/wakeup",
                method: .post,
                body: ByteBuffer(bytes: climateBody)
            ) { res in
                #expect(res.status == .badRequest)
            }

            // Malformed JSON
            try await client.execute(
                uri: "/wakeup",
                method: .post,
                body: ByteBuffer(string: "{bad json")
            ) { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("Adaptive charging intervals, startAt deferral, expiry, and invalid token cleanup")
    func adaptiveWakeupScheduling() async throws {
        let store = try SQLiteRelayStore(path: ":memory:")
        let apns = MockAPNSSender()
        let config = RelayConfig(sqlitePath: ":memory:", apnsEnvironment: "development")
        let engine = RelayEngine(store: store, apns: apns, config: config)

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // L3 fast charger (2 min) without startAt -> seeds lastPushTime = t0
        let r1 = await engine.registerWakeup(
            WakeupRegisterRequest(pushToken: validTokenA, activityType: "charging", intervalMinutes: 2),
            clientIP: "192.0.2.10",
            now: t0
        )
        guard case .ok = r1 else { Issue.record("Expected ok"); return }

        // L1 slow charger (15 min) with explicit startAt = t0 + 5 min -> lastPushTime = 0
        let r2 = await engine.registerWakeup(
            WakeupRegisterRequest(
                pushToken: validTokenB,
                activityType: "charging",
                startAt: (t0.timeIntervalSince1970 + 300) * 1000,
                intervalMinutes: 15
            ),
            clientIP: "192.0.2.10",
            now: t0
        )
        guard case .ok = r2 else { Issue.record("Expected ok"); return }

        // Out-of-range interval clamps (999 -> 30) and debug ignores intervalMinutes (always 1)
        _ = await engine.registerWakeup(
            WakeupRegisterRequest(pushToken: validTokenC, activityType: "charging", intervalMinutes: 999),
            clientIP: "192.0.2.10",
            now: t0
        )
        let rows = try await store.listWakeups()
        #expect(rows.first(where: { $0.pushToken == validTokenC })?.intervalMinutes == 30)

        // Tick at t0 + 30s: both A (deferred 2m via lastPushTime) and B (startAt +5m) skipped
        let tick1 = await engine.tick(now: t0.addingTimeInterval(30))
        #expect(tick1.wakeupsSent == 0)
        #expect(tick1.wakeupsSkipped == 3)

        // Tick at t0 + 2m: A (L3 2m) fires with 120s expiry; B & C stay skipped
        let tick2 = await engine.tick(now: t0.addingTimeInterval(120))
        #expect(tick2.wakeupsSent == 1)
        let callsAfterTick2 = await apns.backgroundCalls
        #expect(callsAfterTick2.count == 1)
        #expect(callsAfterTick2[0].token == validTokenA)
        #expect(callsAfterTick2[0].expiry == Int(t0.addingTimeInterval(120).timeIntervalSince1970) + 120)

        // Simulate APNs 410 invalid token on B at t0 + 5m -> B deleted automatically
        await apns.setResult(.failed(status: 410, reason: "DeviceTokenNotForTopic", isInvalidToken: true), for: validTokenB)
        _ = await engine.tick(now: t0.addingTimeInterval(305))
        let remainingAfterInvalid = try await store.listWakeups()
        #expect(!remainingAfterInvalid.contains(where: { $0.pushToken == validTokenB }))

        // Simulate concurrent unregister during APNs send for A -> row must NOT be resurrected
        await apns.setOnSendHook { token in
            if token == validTokenA {
                try? await store.deleteWakeup(pushToken: validTokenA)
            }
        }
        _ = await engine.tick(now: t0.addingTimeInterval(430))
        let remainingAfterUnreg = try await store.listWakeups()
        #expect(!remainingAfterUnreg.contains(where: { $0.pushToken == validTokenA }))
    }

    @Test("Out-of-range or non-finite numeric fields are rejected with 400 instead of trapping")
    func nonRepresentableNumbersAreRejected() async throws {
        let store = try SQLiteRelayStore(path: ":memory:")
        let apns = MockAPNSSender()
        let config = RelayConfig(sqlitePath: ":memory:", apnsEnvironment: "production")
        let engine = RelayEngine(store: store, apns: apns, config: config)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let badValues: [Double] = [1e300, -1e300, .nan, .infinity, -.infinity]
        let contentState: JSONValue = .object(["encryptedPayload": .string("x")])

        for bad in badValues {
            let startAt = await engine.registerWakeup(
                WakeupRegisterRequest(pushToken: validTokenA, startAt: bad),
                now: now
            )
            guard case .badRequest = startAt else { Issue.record("startAt=\(bad) not rejected"); continue }

            let interval = await engine.registerWakeup(
                WakeupRegisterRequest(pushToken: validTokenA, intervalMinutes: bad),
                now: now
            )
            guard case .badRequest = interval else { Issue.record("intervalMinutes=\(bad) not rejected"); continue }

            let stale = await engine.pushLiveActivity(
                LiveActivityPushRequest(pushToken: validTokenA, event: .update, contentState: contentState, staleDate: bad),
                clientIP: "1.2.3.4",
                now: now
            )
            guard case .badRequest = stale else { Issue.record("staleDate=\(bad) not rejected"); continue }

            let dismissal = await engine.pushLiveActivity(
                LiveActivityPushRequest(pushToken: validTokenA, event: .end, contentState: contentState, dismissalDate: bad),
                clientIP: "1.2.3.4",
                now: now
            )
            guard case .badRequest = dismissal else { Issue.record("dismissalDate=\(bad) not rejected"); continue }

            let legacyStale = await engine.startLiveActivity(
                LiveActivityStartRequest(
                    pushToStartToken: validTokenA,
                    attributes: .object([:]),
                    contentState: contentState,
                    staleDate: bad
                ),
                clientIP: "1.2.3.4",
                now: now
            )
            guard case .badRequest = legacyStale else { Issue.record("legacy staleDate=\(bad) not rejected"); continue }

            // The public helper must not trap either; it falls back to the default.
            #expect(RelayEngine.resolveIntervalMinutes(activityType: "charging", requested: bad)
                == RelayEngine.defaultChargingIntervalMinutes)
        }
        #expect(try await store.listWakeups().isEmpty)
        #expect(await apns.liveStartCalls.isEmpty)
        #expect(await apns.liveUpdateCalls.isEmpty)

        // Same payloads over HTTP: every one is a 4xx and the relay keeps serving.
        let app = Application(router: RelayRouter.build(engine: engine, config: config))
        let token = validTokenB
        let payloads: [(String, String)] = ["1e300", "-1e300", "NaN", "Infinity"].flatMap { num in
            [
                ("/wakeup", #"{"pushToken":"\#(token)","startAt":\#(num)}"#),
                ("/wakeup", #"{"pushToken":"\#(token)","intervalMinutes":\#(num)}"#),
                ("/liveactivity/push",
                 #"{"pushToken":"\#(token)","event":"update","contentState":{},"staleDate":\#(num)}"#),
                ("/liveactivity/push",
                 #"{"pushToken":"\#(token)","event":"end","contentState":{},"dismissalDate":\#(num)}"#),
                ("/liveactivity/start",
                 #"{"pushToStartToken":"\#(token)","attributes":{},"contentState":{},"staleDate":\#(num)}"#)
            ]
        }
        try await app.test(.router) { client in
            for (uri, body) in payloads {
                try await client.execute(uri: uri, method: .post, body: ByteBuffer(string: body)) { res in
                    #expect(res.status == .badRequest, "\(uri) \(body)")
                }
            }
            try await client.execute(
                uri: "/wakeup",
                method: .post,
                body: ByteBuffer(string: #"{"pushToken":"\#(token)","intervalMinutes":15}"#)
            ) { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("Nightly registration preserves ackedNight on re-sync and fires on schedule")
    func nightlySchedulingAndAck() async throws {
        let store = try SQLiteRelayStore(path: ":memory:")
        let apns = MockAPNSSender()
        let config = RelayConfig(sqlitePath: ":memory:", apnsEnvironment: "development")
        let engine = RelayEngine(store: store, apns: apns, config: config)

        // 2026-12-13T05:00:00Z == 23:00 America/Chicago (CST, UTC-6) on 2026-12-12
        let elevenPM = ISO8601DateFormatter().date(from: "2026-12-13T05:00:00Z")!

        _ = await engine.registerNightly(
            NightlyRegisterRequest(pushToken: validTokenA, time: "23:00", timeZone: "America/Chicago"),
            clientIP: "192.0.2.10",
            now: elevenPM.addingTimeInterval(-3600)
        )

        // At 23:00 -> attempt 0 fires
        let tick1 = await engine.tick(now: elevenPM)
        #expect(tick1.nightlySent == 1)

        // Ack for tonight
        let ackRes = await engine.ackNightly(
            NightlyAckRequest(pushToken: validTokenA, outcome: "charging"),
            now: elevenPM.addingTimeInterval(60)
        )
        guard case .ok = ackRes else { Issue.record("Expected ack ok"); return }

        // Re-sync nightly time during same night -> must preserve ackedNight!
        _ = await engine.registerNightly(
            NightlyRegisterRequest(pushToken: validTokenA, time: "23:05", timeZone: "America/Chicago"),
            clientIP: "192.0.2.10",
            now: elevenPM.addingTimeInterval(120)
        )
        let row = try await store.getNightly(deviceToken: validTokenA)
        #expect(row?.clockTime == "23:05")
        #expect(row?.ackedNight == "2026-12-12")

        // Next tick at 23:10 must NOT re-fire because ackedNight was preserved
        let tick2 = await engine.tick(now: elevenPM.addingTimeInterval(600))
        #expect(tick2.nightlySent == 0)
    }

    @Test("Stateless E2EE /liveactivity/push relays start, update, end and enforces rate limits")
    func liveActivityPushRelay() async throws {
        let store = try SQLiteRelayStore(path: ":memory:")
        let apns = MockAPNSSender()
        let config = RelayConfig(sqlitePath: ":memory:", apnsEnvironment: "production", adminToken: "secret-admin")
        let engine = RelayEngine(
            store: store,
            apns: apns,
            config: config,
            relayTokenRateLimiter: SlidingWindowRateLimiter(maxRequests: 3, windowSeconds: 60),
            relayIPRateLimiter: SlidingWindowRateLimiter(maxRequests: 10, windowSeconds: 60)
        )
        let router = RelayRouter.build(engine: engine, config: config)
        let app = Application(router: router)

        let key = try LiveActivityCipher.parseKey(base64: LiveActivityCipher.generateKeyBase64())
        let ciphertext = try LiveActivityCipher.encrypt(Data("{\"soc\":80}".utf8), key: key)

        try await app.test(.router) { client in
            // Health check
            try await client.execute(uri: "/health", method: .get) { res in
                #expect(res.status == .ok)
                let health = try JSONDecoder().decode(HealthResponse.self, from: Data(res.body.readableBytesView))
                #expect(health.status == "ok")
                #expect(health.environment == "production")
                #expect(health.apnsConfigured == true)
            }

            // Start event with encryptedPayload
            let startBody = try JSONEncoder().encode(LiveActivityPushRequest(
                pushToken: validTokenA,
                event: .start,
                attributes: .object(["vehicleId": .string("00000000-0000-0000-0000-000000000001")]),
                contentState: .object(["encryptedPayload": .string(ciphertext)])
            ))
            try await client.execute(uri: "/liveactivity/push", method: .post, body: ByteBuffer(bytes: startBody)) { res in
                #expect(res.status == .ok)
            }

            // Update event
            let updateBody = try JSONEncoder().encode(LiveActivityPushRequest(
                pushToken: validTokenA,
                event: .update,
                contentState: .object(["encryptedPayload": .string(ciphertext)])
            ))
            try await client.execute(uri: "/liveactivity/push", method: .post, body: ByteBuffer(bytes: updateBody)) { res in
                #expect(res.status == .ok)
            }

            // End event with dismissalDate
            let endBody = try JSONEncoder().encode(LiveActivityPushRequest(
                pushToken: validTokenA,
                event: .end,
                contentState: .object(["encryptedPayload": .string(ciphertext)]),
                dismissalDate: Date().timeIntervalSince1970 + 30
            ))
            try await client.execute(uri: "/liveactivity/push", method: .post, body: ByteBuffer(bytes: endBody)) { res in
                #expect(res.status == .ok)
            }

            // 4th request within window hits rate limit (429)
            try await client.execute(uri: "/liveactivity/push", method: .post, body: ByteBuffer(bytes: updateBody)) { res in
                #expect(res.status == .tooManyRequests)
            }

            // Admin stats require Bearer token
            try await client.execute(uri: "/admin/stats", method: .get) { res in
                #expect(res.status == .unauthorized)
            }
            try await client.execute(
                uri: "/admin/stats",
                method: .get,
                headers: [.authorization: "Bearer secret-admin"]
            ) { res in
                #expect(res.status == .ok)
                let stats = try JSONDecoder().decode(RelayStatsResponse.self, from: Data(res.body.readableBytesView))
                #expect(stats.totalLiveActivityPushesRelayed == 3)
                #expect(stats.activeWakeups == 0)
            }
        }

        // Stateless: nothing stored in SQLite for relayed Live Activity pushes
        #expect(try await store.listWakeups().isEmpty)
        #expect(await apns.liveStartCalls.count == 1)
        #expect(await apns.liveUpdateCalls.count == 2)
    }

    @Test("Wakeup and nightly registration are throttled by the per-IP limiter, ignoring spoofed X-Forwarded-For")
    func registrationIsRateLimitedPerIP() async throws {
        let store = try SQLiteRelayStore(path: ":memory:")
        let apns = MockAPNSSender()
        let config = RelayConfig(sqlitePath: ":memory:", apnsEnvironment: "development")
        let engine = RelayEngine(
            store: store,
            apns: apns,
            config: config,
            registrationIPRateLimiter: SlidingWindowRateLimiter(maxRequests: 3, windowSeconds: 60)
        )
        let router = RelayRouter.build(engine: engine, config: config)
        let app = Application(router: router)
        let forwardedFor = HTTPField.Name("X-Forwarded-For")!

        try await app.test(.router) { client in
            for (index, token) in [validTokenA, validTokenB, validTokenC].enumerated() {
                let body = try JSONEncoder().encode(WakeupRegisterRequest(pushToken: token))
                let headers: HTTPFields = [forwardedFor: "203.0.113.\(index + 1)"]
                try await client.execute(uri: "/wakeup", method: .post, headers: headers, body: ByteBuffer(bytes: body)) { res in
                    #expect(res.status == .ok)
                }
            }

            let extraWakeup = try JSONEncoder().encode(
                WakeupRegisterRequest(pushToken: String(repeating: "e", count: 64))
            )
            try await client.execute(
                uri: "/wakeup",
                method: .post,
                headers: [forwardedFor: "198.51.100.9"],
                body: ByteBuffer(bytes: extraWakeup)
            ) { res in
                #expect(res.status == .tooManyRequests)
            }

            let nightly = try JSONEncoder().encode(
                NightlyRegisterRequest(pushToken: validTokenA, time: "23:00", timeZone: "America/Chicago")
            )
            try await client.execute(
                uri: "/nightly",
                method: .post,
                headers: [forwardedFor: "198.51.100.10"],
                body: ByteBuffer(bytes: nightly)
            ) { res in
                #expect(res.status == .tooManyRequests)
            }
        }

        #expect(try await store.listWakeups().count == 3)
        #expect(try await store.listNightlies().isEmpty)
    }

    @Test("Stateless /widgets/push relays iOS and watchOS widget pushes and handles invalid tokens")
    func widgetPushRelay() async throws {
        let store = try SQLiteRelayStore(path: ":memory:")
        let apns = MockAPNSSender()
        let config = RelayConfig(sqlitePath: ":memory:", apnsEnvironment: "production")
        let engine = RelayEngine(store: store, apns: apns, config: config)
        let router = RelayRouter.build(engine: engine, config: config)
        let app = Application(router: router)

        await apns.setResult(.failed(status: 400, reason: "BadDeviceToken", isInvalidToken: true), for: validTokenC)

        try await app.test(.router) { client in
            let iosBody = try JSONEncoder().encode(WidgetPushRequest(pushToken: validTokenA, platform: "ios"))
            try await client.execute(uri: "/widgets/push", method: .post, body: ByteBuffer(bytes: iosBody)) { res in
                #expect(res.status == .ok)
            }

            let watchBody = try JSONEncoder().encode(WidgetPushRequest(pushToken: validTokenB, platform: "watchos"))
            try await client.execute(uri: "/widgets/push", method: .post, body: ByteBuffer(bytes: watchBody)) { res in
                #expect(res.status == .ok)
            }

            let badBody = try JSONEncoder().encode(WidgetPushRequest(pushToken: validTokenC, platform: "ios"))
            try await client.execute(uri: "/widgets/push", method: .post, body: ByteBuffer(bytes: badBody)) { res in
                #expect(res.status == .notFound)
            }
        }

        let calls = await apns.widgetCalls
        #expect(calls.count == 3)
        #expect(calls[0] == .init(token: validTokenA, isWatchOS: false))
        #expect(calls[1] == .init(token: validTokenB, isWatchOS: true))
        #expect(calls[2] == .init(token: validTokenC, isWatchOS: false))
    }

    @Test("Telemetry tracks unique clients, Direct vs. Self-Hosted split, request types, and admin dashboard auth")
    func monitoringTelemetryAndDashboard() async throws {
        let store = try SQLiteRelayStore(path: ":memory:")
        let apns = MockAPNSSender()
        let config = RelayConfig(sqlitePath: ":memory:", apnsEnvironment: "production", adminToken: "dash-secret")
        let engine = RelayEngine(store: store, apns: apns, config: config)
        let router = RelayRouter.build(engine: engine, config: config)
        let app = Application(router: router)

        let t0 = Date(timeIntervalSince1970: 1_798_000_000)
        let directToken1 = String(repeating: "1", count: 64)
        let directToken2 = String(repeating: "2", count: 64)
        let laToken1 = String(repeating: "3", count: 64)
        let laToken2 = String(repeating: "4", count: 64)
        let widgetToken1 = String(repeating: "5", count: 64)
        let badWidgetToken = String(repeating: "6", count: 64)

        await apns.setResult(.failed(status: 410, reason: "Unregistered", isInvalidToken: true), for: badWidgetToken)

        // Direct traffic: 2 unique devices (registering wakeup, nightly, and direct push-to-start)
        _ = await engine.registerWakeup(
            WakeupRegisterRequest(pushToken: directToken1, activityType: "charging", intervalMinutes: 5),
            now: t0
        )
        _ = await engine.registerNightly(
            NightlyRegisterRequest(pushToken: directToken1, time: "23:05", timeZone: "America/Chicago"),
            now: t0
        )
        _ = await engine.registerWakeup(
            WakeupRegisterRequest(pushToken: directToken2, activityType: "charging", intervalMinutes: 10),
            now: t0
        )
        _ = await engine.startLiveActivity(
            LiveActivityStartRequest(
                pushToStartToken: directToken2,
                attributes: .object(["vin": .string("")]),
                contentState: .object(["activityType": .string("charging")])
            ),
            clientIP: "198.51.100.10",
            now: t0
        )

        // Self-hosted traffic: server #1 sends 2 different LA tokens + 2 widget tokens (1 invalid) -> still 1 unique self-hosted client
        _ = await engine.pushLiveActivity(
            LiveActivityPushRequest(
                pushToken: laToken1,
                event: .update,
                contentState: .object(["encryptedPayload": .string("cipher1")]),
                priority: 5
            ),
            clientIP: "203.0.113.10",
            now: t0
        )
        _ = await engine.pushLiveActivity(
            LiveActivityPushRequest(
                pushToken: laToken2,
                event: .end,
                contentState: .object(["encryptedPayload": .string("cipher2")]),
                priority: 10
            ),
            clientIP: "203.0.113.10",
            now: t0
        )
        _ = await engine.pushWidgetUpdate(
            WidgetPushRequest(pushToken: widgetToken1, platform: "ios"),
            clientIP: "203.0.113.10",
            now: t0
        )
        _ = await engine.pushWidgetUpdate(
            WidgetPushRequest(pushToken: badWidgetToken, platform: "watchos"),
            clientIP: "203.0.113.10",
            now: t0
        )

        // Self-hosted server #2
        _ = await engine.pushWidgetUpdate(
            WidgetPushRequest(pushToken: widgetToken1, platform: "ios"),
            clientIP: "203.0.113.20",
            now: t0
        )

        let metrics24h = try await engine.metrics(range: .hours24, now: t0)
        #expect(metrics24h.series.count == 24)
        #expect(metrics24h.summary.totalRequests == 9)
        #expect(metrics24h.summary.directRequests == 4)
        #expect(metrics24h.summary.selfHostedRequests == 5)
        #expect(metrics24h.summary.uniqueClientsDirect == 2)
        #expect(metrics24h.summary.uniqueClientsSelfHosted == 2)
        #expect(metrics24h.summary.uniqueClientsTotal == 4)
        #expect(metrics24h.summary.okCount == 8)
        #expect(metrics24h.summary.invalidTokenCount == 1)
        #expect(metrics24h.live.activeWakeups == 2)
        #expect(metrics24h.live.nightlyRegistrations == 1)

        let metrics7d = try await engine.metrics(range: .days7, now: t0)
        #expect(metrics7d.series.count == 28)

        let metrics30d = try await engine.metrics(range: .days30, now: t0)
        #expect(metrics30d.series.count == 30)

        // Verify HTTP routes: /admin serves HTML, /admin/metrics enforces Bearer auth
        try await app.test(.router) { client in
            try await client.execute(uri: "/admin", method: .get) { res in
                #expect(res.status == .ok)
                let html = String(decoding: Data(res.body.readableBytesView), as: UTF8.self)
                #expect(html.contains("BetterBlue Push Relay"))
                #expect(html.contains("clientsChart"))
            }
            try await client.execute(uri: "/admin/metrics?range=24h", method: .get) { res in
                #expect(res.status == .unauthorized)
            }
            try await client.execute(
                uri: "/admin/metrics?range=7d",
                method: .get,
                headers: [.authorization: "Bearer dash-secret"]
            ) { res in
                #expect(res.status == .ok)
                let decoded = try JSONDecoder().decode(RelayMetricsResponse.self, from: Data(res.body.readableBytesView))
                #expect(decoded.range == "7d")
                #expect(decoded.environment == "production")
                #expect(decoded.live.activeWakeups == 2)
            }
            try await client.execute(uri: "/health", method: .get) { res in
                #expect(res.status == .ok)
                let decoded = try JSONDecoder().decode(HealthResponse.self, from: Data(res.body.readableBytesView))
                #expect(decoded.status == "ok")
                #expect(decoded.latestServerVersion == RelayConfig.defaultLatestServerVersion)
                #expect(decoded.latestServerReleaseNotes == RelayConfig.defaultLatestServerReleaseNotes)
            }
        }
    }
}
