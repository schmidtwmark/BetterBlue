import BetterBluePushRelayCore
import BetterBlueServerShared
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import NIOCore
import Testing

private actor DummyAPNS: APNSSender {
    nonisolated let isConfigured = true
    func sendBackgroundWakeup(deviceToken: String, payload: [String: Bool], expiryEpochSeconds: Int) async -> APNSSendResult { .sent }
    func sendLiveActivityStart(pushToStartToken: String, attributesType: String, attributes: JSONValue, contentState: JSONValue, alert: LiveActivityAlert, staleDateEpoch: Int?, expiryEpochSeconds: Int) async -> APNSSendResult { .sent }
    func sendLiveActivityUpdateOrEnd(deviceToken: String, event: LiveActivityPushEvent, contentState: JSONValue, staleDateEpoch: Int?, dismissalDateEpoch: Int?, alert: LiveActivityAlert?, priority: Int, expiryEpochSeconds: Int) async -> APNSSendResult { .sent }
    func sendWidgetUpdate(deviceToken: String, isWatchOS: Bool) async -> APNSSendResult { .sent }
    func shutdown() async throws {}
}

private func makeConfig(adminToken: String? = "test-admin-secret") -> RelayConfig {
    RelayConfig(
        host: "127.0.0.1",
        port: 0,
        sqlitePath: ":memory:",
        apnsKeyPEM: nil,
        apnsKeyID: "",
        apnsTeamID: "",
        apnsBundleID: "com.markschmidt.BetterBlue",
        apnsEnvironment: "development",
        adminToken: adminToken
    )
}

private func makeEngine(
    adminToken: String? = "test-admin-secret",
    rateMax: Int = 6
) throws -> RelayEngine {
    let store = try SQLiteRelayStore(path: ":memory:")
    return RelayEngine(
        store: store,
        apns: DummyAPNS(),
        config: makeConfig(adminToken: adminToken),
        clientHealthIPRateLimiter: SlidingWindowRateLimiter(maxRequests: rateMax, windowSeconds: 3600)
    )
}

@Suite("Client API Health Telemetry")
struct ClientHealthTelemetryTests {

    @Test("Validation rejects malformed inputs and accepts valid reports")
    func testValidation() async throws {
        let engine = try makeEngine()
        let baseBucket = ClientHealthBucketInput(
            brand: "hyundai",
            region: "US",
            protocolType: "legacy",
            mode: "direct",
            operation: "fetchStatus",
            outcome: "ok",
            latencyBucket: "lt1s",
            count: 5
        )

        // Bad schema version
        let badSchema = await engine.ingestClientHealth(
            ClientHealthReportRequest(schemaVersion: 2, reporterDayToken: "abcdef0123456789", appVersion: "2026.12.4", buildNumber: "84", buckets: [baseBucket]),
            clientIP: "1.1.1.1"
        )
        guard case .badRequest = badSchema else { Issue.record("Expected badRequest for schemaVersion=2"); return }

        // Bad app version (free-form injection attempt)
        let badVersion = await engine.ingestClientHealth(
            ClientHealthReportRequest(reporterDayToken: "abcdef0123456789", appVersion: "2026.12;DROP", buildNumber: "84", buckets: [baseBucket]),
            clientIP: "1.1.1.2"
        )
        guard case .badRequest = badVersion else { Issue.record("Expected badRequest for invalid appVersion"); return }

        // Fake brand rejected
        let fakeBrand = ClientHealthBucketInput(brand: "fake", region: "US", mode: "direct", operation: "login", outcome: "ok", count: 1)
        let badBrand = await engine.ingestClientHealth(
            ClientHealthReportRequest(reporterDayToken: "abcdef0123456789", appVersion: "2026.12.4", buildNumber: "84", buckets: [fakeBrand]),
            clientIP: "1.1.1.3"
        )
        guard case .badRequest = badBrand else { Issue.record("Expected badRequest for fake brand"); return }

        // Oversized count rejected
        let bigCount = ClientHealthBucketInput(brand: "kia", region: "EU", mode: "direct", operation: "login", outcome: "ok", count: 501)
        let badCount = await engine.ingestClientHealth(
            ClientHealthReportRequest(reporterDayToken: "abcdef0123456789", appVersion: "2026.12.4", buildNumber: "84", buckets: [bigCount]),
            clientIP: "1.1.1.4"
        )
        guard case .badRequest = badCount else { Issue.record("Expected badRequest for count > 500"); return }

        // Valid report succeeds
        let ok = await engine.ingestClientHealth(
            ClientHealthReportRequest(reporterDayToken: "abcdef0123456789", appVersion: "2026.12.4", buildNumber: "84", buckets: [baseBucket]),
            clientIP: "1.1.1.5"
        )
        guard case .ok(let resp) = ok else { Issue.record("Expected ok"); return }
        #expect(resp.accepted == true)
        #expect(resp.bucketsAccepted == 1)
    }

    @Test("Rate limiter caps uploads per client IP")
    func testRateLimit() async throws {
        let engine = try makeEngine(rateMax: 2)
        let req = ClientHealthReportRequest(
            reporterDayToken: "abcdef0123456789",
            appVersion: "2026.12.4",
            buildNumber: "84",
            buckets: [ClientHealthBucketInput(brand: "kia", region: "US", mode: "direct", operation: "commandLock", outcome: "ok", count: 1)]
        )
        let r1 = await engine.ingestClientHealth(req, clientIP: "203.0.113.10")
        let r2 = await engine.ingestClientHealth(req, clientIP: "203.0.113.10")
        let r3 = await engine.ingestClientHealth(req, clientIP: "203.0.113.10")
        guard case .ok = r1, case .ok = r2, case .tooManyRequests = r3 else {
            Issue.record("Expected 2 ok then 429")
            return
        }
    }

    @Test("Admin breakdown and k-anonymized public status thresholds")
    func testAdminAndPublicStatus() async throws {
        let engine = try makeEngine(rateMax: 50)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Reporter 1 & 2 on Kia EU (below k-anonymity threshold of 3 reporters)
        for idx in 1...2 {
            let req = ClientHealthReportRequest(
                reporterDayToken: "kia_reporter_token_\(idx)_000000",
                appVersion: "2026.12.4",
                buildNumber: "84",
                buckets: [
                    ClientHealthBucketInput(
                        brand: "kia", region: "EU", protocolType: "ccs2", mode: "direct",
                        operation: "login", outcome: "error", errorType: "invalidCredentials",
                        errorCode: 9034, latencyBucket: "1_3s", count: 6
                    )
                ]
            )
            _ = await engine.ingestClientHealth(req, clientIP: "10.0.0.\(idx)", now: now)
        }

        // Before 3rd reporter, public Kia EU must stay no_data
        let pubBefore = try await engine.publicRegionalStatus(bypassCache: true, now: now)
        let kiaEUBefore = try #require(pubBefore.regions.first { $0.brand == "kia" && $0.region == "EU" })
        #expect(kiaEUBefore.status == .noData)
        #expect(kiaEUBefore.successRate == nil)

        // Reporter 3 arrives on Kia EU (now 3 distinct reporters and 18 calls)
        let req3 = ClientHealthReportRequest(
            reporterDayToken: "kia_reporter_token_3_000000",
            appVersion: "2026.12.4",
            buildNumber: "84",
            buckets: [
                ClientHealthBucketInput(
                    brand: "kia", region: "EU", protocolType: "ccs2", mode: "direct",
                    operation: "login", outcome: "ok", latencyBucket: "lt1s", count: 3
                ),
                ClientHealthBucketInput(
                    brand: "kia", region: "EU", protocolType: "ccs2", mode: "direct",
                    operation: "login", outcome: "error", errorType: "invalidCredentials",
                    errorCode: 9034, latencyBucket: "1_3s", count: 3
                )
            ]
        )
        _ = await engine.ingestClientHealth(req3, clientIP: "10.0.0.3", now: now)

        // Now Kia EU meets k-anonymity (3 ok / 18 total = 17% -> issues)
        let pubAfter = try await engine.publicRegionalStatus(bypassCache: true, now: now)
        let kiaEUAfter = try #require(pubAfter.regions.first { $0.brand == "kia" && $0.region == "EU" })
        #expect(kiaEUAfter.status == .issues)
        #expect(kiaEUAfter.successRate == 17)
        #expect(kiaEUAfter.operations.login.status == .issues)
        #expect(kiaEUAfter.operations.commands.status == .noData)

        // Admin view exposes full error breakdown & affected reporter count
        let admin = try await engine.clientHealthAdmin(range: .days7, now: now)
        #expect(admin.totalCalls == 18)
        #expect(admin.okCalls == 3)
        #expect(admin.errorCalls == 15)
        #expect(admin.totalReporters == 3)
        let kiaAdmin = try #require(admin.regions.first { $0.brand == "kia" && $0.region == "EU" })
        #expect(kiaAdmin.affectedReporters == 3)
        #expect(kiaAdmin.topErrors.first?.errorType == "invalidCredentials")
        #expect(kiaAdmin.topErrors.first?.errorCode == 9034)
        #expect(kiaAdmin.topErrors.first?.count == 15)
    }

    @Test("HTTP routes serve /status, /v1/telemetry/status, /v1/telemetry/client-health, and /admin/client-health")
    func testHTTPRoutes() async throws {
        let engine = try makeEngine(adminToken: "secret-token")
        let app = Application(router: RelayRouter.build(engine: engine, config: makeConfig(adminToken: "secret-token")))

        try await app.test(.router) { client in
            // Public HTML page
            try await client.execute(uri: "/status", method: .get) { res in
                #expect(res.status == .ok)
                let html = String(buffer: res.body)
                #expect(html.contains("BetterBlue Regional API Status"))
            }

            // Public JSON status
            try await client.execute(uri: "/v1/telemetry/status", method: .get) { res in
                #expect(res.status == .ok)
                let decoded = try JSONDecoder().decode(PublicRegionalStatusResponse.self, from: Data(buffer: res.body))
                #expect(decoded.windowDays == 7)
                #expect(!decoded.regions.isEmpty)
            }

            // Admin client-health requires Bearer auth
            try await client.execute(uri: "/admin/client-health", method: .get) { res in
                #expect(res.status == .unauthorized)
            }

            // Upload client health report
            let payload = ClientHealthReportRequest(
                reporterDayToken: "http_test_reporter_token_1234",
                appVersion: "2026.12.4",
                buildNumber: "84",
                buckets: [
                    ClientHealthBucketInput(brand: "hyundai", region: "US", protocolType: "legacy", mode: "direct", operation: "commandUnlock", outcome: "ok", latencyBucket: "lt1s", count: 4)
                ]
            )
            let bodyData = try JSONEncoder().encode(payload)
            try await client.execute(
                uri: "/v1/telemetry/client-health",
                method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(bytes: bodyData)
            ) { res in
                #expect(res.status == .ok)
            }

            // Admin client-health returns the uploaded counts
            try await client.execute(
                uri: "/admin/client-health?range=24h",
                method: .get,
                headers: [.authorization: "Bearer secret-token"]
            ) { res in
                #expect(res.status == .ok)
                let decoded = try JSONDecoder().decode(ClientHealthAdminResponse.self, from: Data(buffer: res.body))
                #expect(decoded.totalCalls == 4)
                #expect(decoded.okCalls == 4)
            }
        }
    }
}
