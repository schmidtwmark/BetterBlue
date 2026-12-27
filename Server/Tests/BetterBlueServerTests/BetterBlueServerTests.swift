import BetterBlueKit
import BetterBlueServerCore
import BetterBlueServerShared
import Crypto
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import NIOCore
import Testing

private let validLiveToken = String(repeating: "d", count: 64)

private actor MockPushRelayClient: LiveActivityPushClient {
    var pushes: [LiveActivityPushRequest] = []
    var widgetPushes: [WidgetPushRequest] = []
    var nextResult: PushRelayResult = .sent
    var nextWidgetResult: PushRelayResult = .sent

    func setNextResult(_ result: PushRelayResult) {
        nextResult = result
    }

    func setNextWidgetResult(_ result: PushRelayResult) {
        nextWidgetResult = result
    }

    func pushLiveActivity(_ request: LiveActivityPushRequest) async -> PushRelayResult {
        pushes.append(request)
        return nextResult
    }

    func pushWidgetUpdate(_ request: WidgetPushRequest) async -> PushRelayResult {
        widgetPushes.append(request)
        return nextWidgetResult
    }
}

@MainActor
private final class StubOEMClient: APIClientProtocol {
    final class SharedState: @unchecked Sendable {
        var requireMFAOnLogin = false
        var loginCalls = 0
        var fetchStatusCachedFlags: [Bool] = []
        var sentCommands: [VehicleCommand] = []
        var mfaSentMethods: [MFAMethod] = []
        var currentStatus: VehicleStatus
        var liveConfirmStatus: VehicleStatus?
        var vehicles: [Vehicle]

        init(vin: String, accountId: UUID) {
            self.vehicles = [
                Vehicle(
                    vin: vin,
                    regId: "REG-1",
                    model: "IONIQ 5",
                    accountId: accountId,
                    fuelType: .electric,
                    generation: 3,
                    odometer: Distance(length: 12345, units: .miles)
                )
            ]
            self.currentStatus = VehicleStatus(
                vin: vin,
                evStatus: VehicleStatus.EVStatus(
                    charging: true,
                    chargeSpeed: 11.2,
                    evRange: .init(range: Distance(length: 210, units: .miles), percentage: 68),
                    plugType: .acCharger,
                    chargeTime: .seconds(5400),
                    targetSocAC: 80,
                    targetSocDC: 80
                ),
                location: .init(latitude: 37.334, longitude: -122.009),
                lockStatus: .unlocked,
                climateStatus: .init(
                    defrostOn: false,
                    airControlOn: false,
                    steeringWheelHeatingOn: false,
                    temperature: Temperature(value: 72, units: .fahrenheit)
                ),
                doorOpen: .init(frontLeft: false, frontRight: false, backLeft: false, backRight: false),
                trunkOpen: false,
                hoodOpen: false
            )
        }
    }

    let state: SharedState

    init(state: SharedState) {
        self.state = state
    }

    func login() async throws -> AuthToken {
        state.loginCalls += 1
        if state.requireMFAOnLogin {
            throw APIError.requiresMFA(
                xid: "xid-123",
                otpKey: "otp-456",
                hasEmail: true,
                hasPhone: true,
                email: "user@example.com",
                phone: "555-0100",
                apiName: "StubOEM"
            )
        }
        return AuthToken(
            accessToken: "access-\(state.loginCalls)",
            refreshToken: "refresh-\(state.loginCalls)",
            expiresAt: Date().addingTimeInterval(3600)
        )
    }

    func fetchVehicles(authToken: AuthToken) async throws -> [Vehicle] {
        state.vehicles
    }

    func fetchVehicleStatus(for vehicle: Vehicle, authToken: AuthToken, cached: Bool) async throws -> VehicleStatus {
        state.fetchStatusCachedFlags.append(cached)
        if !cached, let liveConfirmStatus = state.liveConfirmStatus {
            return liveConfirmStatus
        }
        return state.currentStatus
    }

    func sendCommand(for vehicle: Vehicle, command: VehicleCommand, authToken: AuthToken) async throws {
        state.sentCommands.append(command)
        if case .lock = command {
            state.currentStatus.lockStatus = .locked
        }
    }

    func fetchEVTripSummary(for vehicle: Vehicle, authToken: AuthToken) async throws -> [EVTripSummary]? {
        [
            EVTripSummary(
                distance: Distance(length: 14.5, units: .miles),
                odometer: Distance(length: 12345, units: .miles),
                accessoriesEnergy: 120,
                totalEnergyUsed: 3800,
                regenEnergy: 700,
                climateEnergy: 250,
                drivetrainEnergy: 3430,
                batteryCareEnergy: 0,
                startDate: Date(timeIntervalSince1970: 1_797_300_000),
                duration: .seconds(1500),
                avgSpeed: 35,
                maxSpeed: 65
            )
        ]
    }

    func fetchEVTripInfo(for vehicle: Vehicle, authToken: AuthToken, date: Date) async throws -> [EVTripInfo]? {
        []
    }

    func requestSurroundViewCapture(for vehicle: Vehicle, authToken: AuthToken) async throws {}

    func fetchSurroundViewCaptures(for vehicle: Vehicle, authToken: AuthToken) async throws -> [SurroundViewCapture] {
        [
            SurroundViewCapture(
                vin: vehicle.vin,
                capturedAt: Date(timeIntervalSince1970: 1_797_300_000),
                frames: [Data([0xFF, 0xD8, 0xFF, 0xD9])],
                tiles: [SurroundViewTile(position: .composite, frameIndex: 0)],
                providerID: "svm-1"
            )
        ]
    }

    func fetchSurroundViewImagery(
        for capture: SurroundViewCapture,
        vehicle: Vehicle,
        authToken: AuthToken
    ) async throws -> SurroundViewCapture {
        capture
    }

    func optionalFeaturesSupported() -> [OptionalAPIFeature] {
        [.mfa, .evTripSummary, .surroundView, .surroundViewCapture]
    }

    func sendMFACode(xid: String, otpKey: String, method: MFAMethod) async throws {
        state.mfaSentMethods.append(method)
    }

    func verifyMFACode(xid: String, otpKey: String, code: String) async throws -> (rememberMeToken: String, sid: String) {
        guard code == "123456" else {
            throw APIError.invalidCredentials("Bad MFA code", apiName: "StubOEM")
        }
        return (rememberMeToken: "rm-token-xyz", sid: "sid-abc")
    }

    func completeMFALogin(sid: String, rmToken: String) async throws -> AuthToken {
        state.requireMFAOnLogin = false
        return AuthToken(
            accessToken: "mfa-access-token",
            refreshToken: "mfa-refresh-token",
            expiresAt: Date().addingTimeInterval(3600)
        )
    }

    func registerDevice() async throws -> String? {
        "stub-device-id"
    }
}

private struct StubClientProvider: OEMClientProvider {
    let state: StubOEMClient.SharedState

    @MainActor
    func makeClient(configuration: APIClientConfiguration) throws -> any APIClientProtocol {
        StubOEMClient(state: state)
    }
}

@Suite("BetterBlueServer Core & API Tests")
struct BetterBlueServerTests {
    private let isoEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let isoDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private func makeTestHarness(
        bootstrapToken: String = "bb_pair_testbootstrap1234567890",
        vin: String = "KM8KRDDF0PU123456",
        accountId: UUID = UUID()
    ) async throws -> (
        app: Application<RouterResponder<ClientAddressRequestContext>>,
        store: SQLiteServerStore,
        auth: AuthService,
        oem: OEMSessionManager,
        liveActivity: LiveActivityEngine,
        jobs: DelayedJobEngine,
        relay: MockPushRelayClient,
        oemState: StubOEMClient.SharedState,
        accountId: UUID
    ) {
        let masterKey = SymmetricKey(size: .bits256)
        let config = ServerConfig(
            sqlitePath: ":memory:",
            bootstrapToken: bootstrapToken,
            publicURL: "https://bb.tailnet.ts.net",
            statusCacheTTLSeconds: 30,
            authRateLimitMaxFailures: 5,
            authRateLimitWindowSeconds: 60
        )
        let store = try SQLiteServerStore(path: ":memory:", masterKey: masterKey)
        let auth = try await AuthService(store: store, config: config)
        let oemState = StubOEMClient.SharedState(vin: vin, accountId: accountId)
        let oem = OEMSessionManager(
            store: store,
            clientProvider: StubClientProvider(state: oemState),
            config: config
        )
        let relay = MockPushRelayClient()
        let liveActivity = LiveActivityEngine(store: store, auth: auth, oem: oem, relayClient: relay)
        let jobs = DelayedJobEngine(store: store, oem: oem, liveActivityEngine: liveActivity)
        let router = ServerRouter.build(
            store: store,
            auth: auth,
            oem: oem,
            liveActivity: liveActivity,
            jobs: jobs
        )
        return (Application(router: router), store, auth, oem, liveActivity, jobs, relay, oemState, accountId)
    }

    @Test("Zero-trust pairing, bootstrap consumption, invite codes, rate limiting, and device revocation")
    func pairingInviteAndRevocationLifecycle() async throws {
        let bootstrap = "bb_pair_secret_initial_token"
        let harness = try await makeTestHarness(bootstrapToken: bootstrap)
        let auth = harness.auth

        try await harness.app.test(.router) { client in
            // 1. Health is public; protected routes require Bearer auth
            try await client.execute(uri: "/v1/health", method: .get) { res in
                #expect(res.status == .ok)
                let health = try isoDecoder.decode(ServerHealthResponse.self, from: Data(res.body.readableBytesView))
                #expect(health.status == "ok")
                #expect(health.pairedDevices == 0)
            }
            try await client.execute(uri: "/v1/accounts", method: .get) { res in
                #expect(res.status == .unauthorized)
            }

            // 2. Brute-force pairing rate limits after 5 failed attempts from the same address
            //    (called directly: the router test client has a single peer address)
            for _ in 0..<5 {
                await #expect(throws: AuthError.invalidToken) {
                    _ = try await auth.pair(request: PairRequest(token: "wrong-token"), clientIP: "203.0.113.10", accounts: [])
                }
            }
            await #expect(throws: AuthError.rateLimited) {
                _ = try await auth.pair(request: PairRequest(token: bootstrap), clientIP: "203.0.113.10", accounts: [])
            }

            // 3. Legitimate first-device pairing from another address consumes bootstrap token
            let pairBody = try isoEncoder.encode(PairRequest(token: bootstrap, deviceName: "Mark's iPhone", platform: "iOS"))
            var device1: PairResponse?
            try await client.execute(uri: "/v1/pair", method: .post, body: ByteBuffer(bytes: pairBody)) { res in
                #expect(res.status == .ok)
                device1 = try isoDecoder.decode(PairResponse.self, from: Data(res.body.readableBytesView))
            }
            let d1 = try #require(device1)
            #expect(d1.deviceToken.hasPrefix("bb_dev_"))
            #expect(try LiveActivityCipher.parseKey(base64: d1.liveActivityEncryptionKey).bitCount == 256)

            // Replaying the bootstrap token MUST fail
            try await client.execute(uri: "/v1/pair", method: .post, body: ByteBuffer(bytes: pairBody)) { res in
                #expect(res.status == .unauthorized)
            }

            // 4. Device #1 generates a single-use 5-minute invite for Device #2
            let d1Auth: HTTPFields = [.authorization: "Bearer \(d1.deviceToken)"]
            var invite: CreateInviteResponse?
            try await client.execute(uri: "/v1/invites", method: .post, headers: d1Auth) { res in
                #expect(res.status == .created)
                invite = try isoDecoder.decode(CreateInviteResponse.self, from: Data(res.body.readableBytesView))
            }
            let inv = try #require(invite)
            #expect(inv.inviteToken.hasPrefix("bb_inv_"))
            #expect(inv.pairingURI?.hasPrefix("betterblue://pair?") == true)

            // Device #2 pairs and gets the exact same Live Activity encryption key
            let d2PairBody = try isoEncoder.encode(PairRequest(token: inv.inviteToken, deviceName: "iPad Pro", platform: "iPadOS"))
            var device2: PairResponse?
            try await client.execute(uri: "/v1/pair", method: .post, body: ByteBuffer(bytes: d2PairBody)) { res in
                #expect(res.status == .ok)
                device2 = try isoDecoder.decode(PairResponse.self, from: Data(res.body.readableBytesView))
            }
            let d2 = try #require(device2)
            #expect(d2.liveActivityEncryptionKey == d1.liveActivityEncryptionKey)
            #expect(d2.deviceToken != d1.deviceToken)

            // Invite cannot be reused
            try await client.execute(uri: "/v1/pair", method: .post, body: ByteBuffer(bytes: d2PairBody)) { res in
                #expect(res.status == .unauthorized)
            }

            // 5. Device #1 revokes Device #2 -> Device #2's Bearer token immediately fails
            try await client.execute(uri: "/v1/devices/\(d2.deviceId.uuidString)", method: .delete, headers: d1Auth) { res in
                #expect(res.status == .ok)
            }
            let d2Auth: HTTPFields = [.authorization: "Bearer \(d2.deviceToken)"]
            try await client.execute(uri: "/v1/accounts", method: .get, headers: d2Auth) { res in
                #expect(res.status == .unauthorized)
            }
        }
    }

    @Test("Revoking a device stops its Live Activity pushes, pending invites, and delayed-job pushes")
    func revocationTakesEffectImmediately() async throws {
        let vin = "KM8KRDDF0PU123456"
        let harness = try await makeTestHarness(vin: vin)
        _ = try await harness.oem.upsertAccount(AccountUpsertRequest(
            id: harness.accountId,
            brand: .hyundai,
            region: .usa,
            username: "u@example.com",
            password: "pw",
            pin: "1234"
        ))
        _ = try await harness.oem.refreshVehicles(forAccount: harness.accountId)

        let keeperPair = try await harness.auth.pair(
            request: PairRequest(token: "bb_pair_testbootstrap1234567890"),
            clientIP: "127.0.0.1",
            accounts: []
        )
        let keeper = try await harness.auth.authenticate(bearerToken: keeperPair.deviceToken, clientIP: "127.0.0.1")
        let invite = try await harness.auth.createInvite(forDevice: keeper)
        let revokedPair = try await harness.auth.pair(
            request: PairRequest(token: invite.inviteToken),
            clientIP: "127.0.0.1",
            accounts: []
        )
        let revoked = try await harness.auth.authenticate(bearerToken: revokedPair.deviceToken, clientIP: "127.0.0.1")

        let revokedToken = String(repeating: "e", count: 64)
        let t0 = Date(timeIntervalSince1970: 1_797_300_000)
        try await harness.liveActivity.registerTokens(
            deviceId: keeper.id,
            request: LiveActivityTokenRegisterRequest(vin: vin, activityType: "charging", pushToken: validLiveToken),
            now: t0
        )
        try await harness.liveActivity.registerTokens(
            deviceId: revoked.id,
            request: LiveActivityTokenRegisterRequest(
                vin: vin,
                activityType: "charging",
                pushToken: revokedToken,
                pushToStartToken: String(repeating: "f", count: 64)
            ),
            now: t0
        )
        // Minted by the device before it was revoked, not yet redeemed.
        let pendingInvite = try await harness.auth.createInvite(forDevice: revoked)
        let job = try await harness.jobs.schedule(
            vin: vin,
            request: DelayedCommandRequest(
                command: VehicleCommandDTO(action: .lock),
                delaySeconds: 60,
                liveActivityPushToken: revokedToken
            ),
            now: t0
        )

        // An in-flight command confirmation loop for the device (the loop's display delays keep it
        // alive well past this test body).
        try await harness.liveActivity.registerTokens(
            deviceId: revoked.id,
            request: LiveActivityTokenRegisterRequest(
                vin: vin,
                activityType: "charging",
                pushToken: String(repeating: "d", count: 64),
                pendingCommand: "lock"
            ),
            now: t0
        )
        #expect(await harness.liveActivity.commandConfirmationCount(forDeviceId: revoked.id) == 1)
        #expect(try await harness.store.storedLiveActivityCount(deviceId: revoked.id) == 1)
        #expect(try await harness.store.storedPushToStartToken(deviceId: revoked.id) != nil)

        #expect(try await harness.auth.revokeDevice(id: revoked.id))
        await harness.liveActivity.cancelCommandConfirmations(forDeviceId: revoked.id)
        #expect(await harness.liveActivity.commandConfirmationCount(forDeviceId: revoked.id) == 0)

        // Stored rows themselves are gone, not just filtered out of the lists.
        #expect(try await harness.store.storedLiveActivityCount(deviceId: revoked.id) == 0)
        #expect(try await harness.store.storedPushToStartToken(deviceId: revoked.id) == nil)
        #expect(try await harness.store.storedLiveActivityCount(deviceId: keeper.id) == 1)

        #expect(try await harness.store.listLiveActivities().map(\.pushToken) == [validLiveToken])
        #expect(try await harness.store.listLiveActivities(vin: vin).map(\.pushToken) == [validLiveToken])
        #expect(try await harness.store.allPushToStartTokens().isEmpty)
        #expect(try await harness.store.getDelayedJob(id: job.id)?.liveActivityPushToken == nil)
        await #expect(throws: AuthError.invalidToken) {
            _ = try await harness.auth.pair(
                request: PairRequest(token: pendingInvite.inviteToken),
                clientIP: "127.0.0.1",
                accounts: []
            )
        }

        // A registration that lands after revocation (a request authenticated just before it,
        // or an in-flight command confirmation finishing) must stay inert.
        try await harness.liveActivity.registerTokens(
            deviceId: revoked.id,
            request: LiveActivityTokenRegisterRequest(vin: vin, activityType: "charging", pushToken: revokedToken),
            now: t0
        )
        #expect(try await harness.store.listLiveActivities().map(\.pushToken) == [validLiveToken])
        #expect(try await harness.store.storedLiveActivityCount(deviceId: revoked.id) == 0)

        _ = await harness.liveActivity.tick(now: t0)
        let pushedTokens = await harness.relay.pushes.compactMap(\.pushToken)
        #expect(pushedTokens.contains(validLiveToken))
        #expect(!pushedTokens.contains(revokedToken))
    }

    @Test("Spoofed X-Forwarded-For / X-Real-IP do not move a client into a fresh rate-limit bucket")
    func spoofedForwardedHeadersDoNotChangeRateLimitBucket() async throws {
        let bootstrap = "bb_pair_spoofed_header_token"
        let harness = try await makeTestHarness(bootstrapToken: bootstrap)

        try await harness.app.test(.router) { client in
            for attempt in 1...5 {
                let headers: HTTPFields = [
                    HTTPField.Name("X-Forwarded-For")!: "203.0.113.\(attempt)",
                    HTTPField.Name("X-Real-IP")!: "203.0.113.\(attempt)"
                ]
                let body = try isoEncoder.encode(PairRequest(token: "wrong-token"))
                try await client.execute(uri: "/v1/pair", method: .post, headers: headers, body: ByteBuffer(bytes: body)) { res in
                    #expect(res.status == .unauthorized)
                }
            }
            // A fresh forwarded address must not reset the limit for the same peer.
            let headers: HTTPFields = [
                HTTPField.Name("X-Forwarded-For")!: "198.51.100.77",
                HTTPField.Name("X-Real-IP")!: "198.51.100.77"
            ]
            let body = try isoEncoder.encode(PairRequest(token: bootstrap))
            try await client.execute(uri: "/v1/pair", method: .post, headers: headers, body: ByteBuffer(bytes: body)) { res in
                #expect(res.status == .tooManyRequests)
            }
        }
    }

    @Test("A flood of bad bearer tokens from the same address does not lock out a valid device token")
    func badTokenFloodDoesNotLockOutValidToken() async throws {
        let harness = try await makeTestHarness()

        try await harness.app.test(.router) { client in
            let pairBody = try isoEncoder.encode(PairRequest(token: "bb_pair_testbootstrap1234567890"))
            var token = ""
            try await client.execute(uri: "/v1/pair", method: .post, body: ByteBuffer(bytes: pairBody)) { res in
                #expect(res.status == .ok)
                token = try isoDecoder.decode(PairResponse.self, from: Data(res.body.readableBytesView)).deviceToken
            }

            let badAuth: HTTPFields = [.authorization: "Bearer bb_dev_not_a_real_token"]
            for _ in 0..<5 {
                try await client.execute(uri: "/v1/devices", method: .get, headers: badAuth) { res in
                    #expect(res.status == .unauthorized)
                }
            }
            // Over the cap, wrong tokens get 429 instead of 401. Validation runs first,
            // so this only changes the status code, not whether a guess can succeed;
            // fine for 256-bit generated tokens...
            try await client.execute(uri: "/v1/devices", method: .get, headers: badAuth) { res in
                #expect(res.status == .tooManyRequests)
            }
            // ...but the paired device sharing that address keeps working.
            let goodAuth: HTTPFields = [.authorization: "Bearer \(token)"]
            try await client.execute(uri: "/v1/devices", method: .get, headers: goodAuth) { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("Client address ignores X-Forwarded-For by default and takes the right-most untrusted hop when opted in")
    func clientAddressResolution() {
        // Default: forwarded header is client-controlled and ignored
        #expect(ClientAddress.resolve(peer: "192.0.2.1", forwardedFor: "203.0.113.9", trustedProxyHops: 0) == "192.0.2.1")
        #expect(ClientAddress.resolve(peer: nil, forwardedFor: "203.0.113.9", trustedProxyHops: 0) == "unknown")
        // One trusted proxy: the entry it appended (right-most) is the client
        #expect(ClientAddress.resolve(peer: "10.0.0.2", forwardedFor: "6.6.6.6, 203.0.113.9", trustedProxyHops: 1) == "203.0.113.9")
        #expect(ClientAddress.resolve(peer: "10.0.0.2", forwardedFor: "203.0.113.9", trustedProxyHops: 1) == "203.0.113.9")
        // Two trusted proxies: skip the inner proxy's entry
        #expect(ClientAddress.resolve(peer: "10.0.0.2", forwardedFor: "6.6.6.6,203.0.113.9 , 10.0.0.1", trustedProxyHops: 2) == "203.0.113.9")
        // Missing header behind a trusted proxy falls back to the peer
        #expect(ClientAddress.resolve(peer: "10.0.0.2", forwardedFor: nil, trustedProxyHops: 1) == "10.0.0.2")
        // Fewer entries than configured hops: fail closed to the peer, never a client-written entry
        #expect(ClientAddress.resolve(peer: "10.0.0.2", forwardedFor: "203.0.113.9", trustedProxyHops: 3) == "10.0.0.2")
        #expect(ClientAddress.resolve(peer: "10.0.0.2", forwardedFor: "6.6.6.6", trustedProxyHops: 2) == "10.0.0.2")
    }

    @Test("Client addresses are normalised: IPv6 to its /64, IPv4-mapped IPv6 to IPv4")
    func clientAddressNormalisation() {
        #expect(ClientAddress.normalize("192.0.2.1") == "192.0.2.1")
        #expect(ClientAddress.normalize("unknown") == "unknown")
        #expect(ClientAddress.normalize("::ffff:192.0.2.1") == "192.0.2.1")
        #expect(ClientAddress.normalize("::FFFF:c000:201") == "192.0.2.1")
        #expect(ClientAddress.normalize("::1") == "0:0:0:0::/64")
        #expect(ClientAddress.normalize("2001:db8:1:2:aaaa:bbbb:cccc:dddd") == "2001:db8:1:2::/64")
        #expect(ClientAddress.normalize("2001:db8:1:2:1::9") == ClientAddress.normalize("2001:DB8:1:2::1"))
        #expect(ClientAddress.normalize("2001:db8:1:3::1") != ClientAddress.normalize("2001:db8:1:2::1"))
        #expect(ClientAddress.normalize("fe80::1%en0") == "fe80:0:0:0::/64")
        // Applied by resolve to both the peer and the forwarded entry
        #expect(ClientAddress.resolve(peer: "::ffff:10.0.0.2", forwardedFor: nil, trustedProxyHops: 0) == "10.0.0.2")
        #expect(ClientAddress.resolve(peer: "10.0.0.2", forwardedFor: "2001:db8:1:2::77", trustedProxyHops: 1) == "2001:db8:1:2::/64")
    }

    @Test("The proxy-misconfiguration warning is claimed once")
    func oneShotFlagClaimsOnce() {
        let flag = OneShotFlag()
        #expect(flag.claim())
        #expect(!flag.claim())
    }

    @Test("Live server keys clients on the TCP peer address, not a spoofed X-Forwarded-For")
    func liveServerUsesPeerAddress() async throws {
        // The live test server binds and connects over "localhost" (IPv4 or IPv6 loopback).
        for (hops, expected) in [(0, ["127.0.0.1", "::1"]), (1, ["203.0.113.9"])] {
            let router = Router(context: ClientAddressRequestContext.self)
            router.addMiddleware {
                ClientAddressMiddleware(trustedProxyHops: hops)
            }
            router.get("/whoami") { _, context -> String in
                context.clientAddress
            }
            let app = Application(router: router)
            try await app.test(.live) { client in
                let headers: HTTPFields = [HTTPField.Name("X-Forwarded-For")!: "6.6.6.6, 203.0.113.9"]
                try await client.execute(uri: "/whoami", method: .get, headers: headers) { res in
                    #expect(res.status == .ok)
                    #expect(expected.contains(String(buffer: res.body)))
                }
            }
        }
    }

    @Test("Concurrent bad pairing attempts cannot exceed the failure cap")
    func concurrentPairFailuresRespectCap() async throws {
        let harness = try await makeTestHarness()
        let auth = harness.auth

        let outcomes = await withTaskGroup(of: AuthError?.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    do {
                        _ = try await auth.pair(request: PairRequest(token: "wrong-token"), clientIP: "203.0.113.50", accounts: [])
                        return nil
                    } catch let error as AuthError {
                        return error
                    } catch {
                        return nil
                    }
                }
            }
            var results: [AuthError?] = []
            for await outcome in group {
                results.append(outcome)
            }
            return results
        }
        #expect(outcomes.filter { $0 == .invalidToken }.count == 5)
        #expect(outcomes.filter { $0 == .rateLimited }.count == 15)
    }

    @Test("Trusted client IP header (e.g. Railway X-Real-IP) overrides peer only when explicitly configured")
    func trustedClientIPHeaderOverridesPeerWhenConfigured() async throws {
        let router = Router(context: ClientAddressRequestContext.self)
        router.addMiddleware {
            ClientAddressMiddleware(trustedProxyHops: 0, trustedHeaderName: "X-Real-IP")
        }
        router.get("/whoami") { _, context -> String in
            context.clientAddress
        }
        let app = Application(router: router)
        try await app.test(.router) { client in
            let headers: HTTPFields = [
                HTTPField.Name("X-Real-IP")!: "203.0.113.42",
                HTTPField.Name("X-Forwarded-For")!: "198.51.100.7"
            ]
            try await client.execute(uri: "/whoami", method: .get, headers: headers) { res in
                #expect(res.status == .ok)
                #expect(String(buffer: res.body) == "203.0.113.42")
            }
        }
    }

    @Test("Accounts, MFA passthrough, vehicles, commands, trips, and surround view proxy end-to-end")
    func oemProxyAndMFAFlow() async throws {
        let vin = "KM8KRDDF0PU123456"
        let harness = try await makeTestHarness(vin: vin)
        harness.oemState.requireMFAOnLogin = true

        try await harness.app.test(.router) { client in
            // Pair device #1
            let pairBody = try isoEncoder.encode(PairRequest(token: "bb_pair_testbootstrap1234567890"))
            var token = ""
            try await client.execute(uri: "/v1/pair", method: .post, body: ByteBuffer(bytes: pairBody)) { res in
                let parsed = try isoDecoder.decode(PairResponse.self, from: Data(res.body.readableBytesView))
                token = parsed.deviceToken
            }
            let authHeaders: HTTPFields = [.authorization: "Bearer \(token)"]

            // Create account (password never returned in summary)
            let upsert = AccountUpsertRequest(
                id: harness.accountId,
                brand: .hyundai,
                region: .usa,
                username: "driver@example.com",
                password: "super-secret-password",
                pin: "1234",
                displayName: "Primary Hyundai"
            )
            let upsertBody = try isoEncoder.encode(upsert)
            try await client.execute(uri: "/v1/accounts", method: .post, headers: authHeaders, body: ByteBuffer(bytes: upsertBody)) { res in
                #expect(res.status == .ok)
                let raw = String(decoding: Data(res.body.readableBytesView), as: UTF8.self)
                #expect(!raw.contains("super-secret-password"))
                #expect(!raw.contains("1234"))
            }

            // Login triggers 428 requiresMFA with intact APIError metadata
            // AND persists the registered deviceId before throwing so follow-up MFA calls match.
            try await client.execute(uri: "/v1/accounts/\(harness.accountId.uuidString)/login", method: .post, headers: authHeaders) { res in
                #expect(res.status == .preconditionRequired)
                let err = try isoDecoder.decode(ServerAPIErrorResponse.self, from: Data(res.body.readableBytesView))
                #expect(err.apiError?.errorType == .requiresMFA)
                #expect(err.apiError?.userInfo?["xid"] == "xid-123")
            }
            let storedBeforeMFA = try await harness.store.getAccount(id: harness.accountId)
            #expect(storedBeforeMFA?.credentials.deviceId == "stub-device-id")

            // MFA send -> verify -> complete
            let sendBody = try isoEncoder.encode(MFASendRequest(xid: "xid-123", otpKey: "otp-456", method: "email"))
            try await client.execute(uri: "/v1/accounts/\(harness.accountId.uuidString)/mfa/send", method: .post, headers: authHeaders, body: ByteBuffer(bytes: sendBody)) { res in
                #expect(res.status == .ok)
            }
            let verifyBody = try isoEncoder.encode(MFAVerifyRequest(xid: "xid-123", otpKey: "otp-456", code: "123456"))
            var verifyResp: MFAVerifyResponse?
            try await client.execute(uri: "/v1/accounts/\(harness.accountId.uuidString)/mfa/verify", method: .post, headers: authHeaders, body: ByteBuffer(bytes: verifyBody)) { res in
                #expect(res.status == .ok)
                verifyResp = try isoDecoder.decode(MFAVerifyResponse.self, from: Data(res.body.readableBytesView))
            }
            let vr = try #require(verifyResp)
            let completeBody = try isoEncoder.encode(MFACompleteRequest(sid: vr.sid, rememberMeToken: vr.rememberMeToken))
            try await client.execute(uri: "/v1/accounts/\(harness.accountId.uuidString)/mfa/complete", method: .post, headers: authHeaders, body: ByteBuffer(bytes: completeBody)) { res in
                #expect(res.status == .ok)
                let summary = try isoDecoder.decode(AccountSummary.self, from: Data(res.body.readableBytesView))
                #expect(summary.hasValidSession == true)
            }

            // Refresh vehicles & fetch status (cached then live)
            try await client.execute(uri: "/v1/vehicles?refresh=true", method: .get, headers: authHeaders) { res in
                #expect(res.status == .ok)
                let vehicles = try isoDecoder.decode([VehicleSummaryDTO].self, from: Data(res.body.readableBytesView))
                #expect(vehicles.count == 1)
                #expect(vehicles[0].vehicle.vin == vin)
            }
            try await client.execute(uri: "/v1/vehicles/\(vin)/status?cached=false", method: .get, headers: authHeaders) { res in
                #expect(res.status == .ok)
                let status = try isoDecoder.decode(VehicleStatus.self, from: Data(res.body.readableBytesView))
                #expect(status.evStatus?.evRange.percentage == 68)
            }

            // Send command, fetch EV trip summary, fetch surround view
            let cmdBody = try isoEncoder.encode(VehicleCommandDTO(action: .lock))
            try await client.execute(uri: "/v1/vehicles/\(vin)/commands", method: .post, headers: authHeaders, body: ByteBuffer(bytes: cmdBody)) { res in
                #expect(res.status == .ok)
            }
            try await client.execute(uri: "/v1/vehicles/\(vin)/trips/summary", method: .get, headers: authHeaders) { res in
                #expect(res.status == .ok)
                let trips = try isoDecoder.decode([EVTripSummary].self, from: Data(res.body.readableBytesView))
                #expect(trips.count == 1)
            }
            try await client.execute(uri: "/v1/vehicles/\(vin)/surround-view", method: .get, headers: authHeaders) { res in
                #expect(res.status == .ok)
                let captures = try isoDecoder.decode([SurroundViewCaptureDTO].self, from: Data(res.body.readableBytesView))
                #expect(captures.count == 1)
                #expect(captures[0].providerID == "svm-1")
            }
        }
    }

    @Test("E2EE Live Activity engine encrypts state, hides cleartext, and live-confirms before ending")
    func liveActivityE2EEAndLiveConfirm() async throws {
        let vin = "KM8KRDDF0PU123456"
        let harness = try await makeTestHarness(vin: vin)

        let pairResp = try await harness.auth.pair(
            request: PairRequest(token: "bb_pair_testbootstrap1234567890"),
            clientIP: "127.0.0.1",
            accounts: []
        )
        _ = try await harness.oem.upsertAccount(AccountUpsertRequest(
            id: harness.accountId,
            brand: .hyundai,
            region: .usa,
            username: "u@example.com",
            password: "pw",
            pin: "1234"
        ))
        _ = try await harness.oem.refreshVehicles(forAccount: harness.accountId)

        let t0 = Date(timeIntervalSince1970: 1_797_300_000)
        try await harness.liveActivity.registerTokens(
            deviceId: pairResp.deviceId,
            request: LiveActivityTokenRegisterRequest(
                vin: vin,
                activityType: "charging",
                pushToken: validLiveToken,
                vehicleName: "My Ioniq 5",
                chargingColorName: "green"
            ),
            now: t0
        )

        // First tick pushes encrypted update
        let summary1 = await harness.liveActivity.tick(now: t0)
        #expect(summary1.pushed == 1)
        #expect(summary1.ended == 0)

        let pushes1 = await harness.relay.pushes
        #expect(pushes1.count == 1)
        #expect(pushes1[0].event == .update)
        #expect(pushes1[0].priority == 5)

        // Outer contentState must contain ONLY encryptedPayload (zero cleartext leakage)
        let encodedOuter = try JSONEncoder().encode(pushes1[0].contentState)
        let outerStr = String(decoding: encodedOuter, as: UTF8.self)
        #expect(!outerStr.contains(vin))
        #expect(!outerStr.contains("My Ioniq 5"))
        #expect(outerStr.contains("encryptedPayload"))

        // Decrypt with device's paired key and verify inner state
        let key = try LiveActivityCipher.parseKey(base64: pairResp.liveActivityEncryptionKey)
        guard case .object(let dict) = pushes1[0].contentState,
              case .string(let ciphertext) = dict["encryptedPayload"] else {
            Issue.record("Missing encryptedPayload in relayed contentState")
            return
        }
        let decrypted = try LiveActivityCipher.decryptJSON(
            EncryptedContentStatePayload.self,
            from: ciphertext,
            key: key
        )
        #expect(decrypted.status.vin == vin)
        #expect(decrypted.vehicleName == "My Ioniq 5")
        #expect(decrypted.wakeupCount == 1)

        // Cached status now says charging stopped -> engine MUST live-confirm (`cached: false`) before ending
        var stoppedStatus = harness.oemState.currentStatus
        stoppedStatus.evStatus?.charging = false
        harness.oemState.currentStatus = stoppedStatus
        harness.oemState.liveConfirmStatus = stoppedStatus
        harness.oemState.fetchStatusCachedFlags = []

        // Advance past L2 poll interval (150s)
        let summary2 = await harness.liveActivity.tick(now: t0.addingTimeInterval(200))
        #expect(summary2.ended == 1)
        #expect(harness.oemState.fetchStatusCachedFlags == [true, false])
        let pushes2 = await harness.relay.pushes
        #expect(pushes2.last?.event == .end)
    }

    @Test("Delayed command / Walk-Away Lock respects safety guards, executes when clear, and supports cancel")
    func delayedWalkAwayLockEngine() async throws {
        let vin = "KM8KRDDF0PU123456"
        let harness = try await makeTestHarness(vin: vin)

        _ = try await harness.oem.upsertAccount(AccountUpsertRequest(
            id: harness.accountId,
            brand: .hyundai,
            region: .usa,
            username: "u@example.com",
            password: "pw",
            pin: "1234"
        ))
        _ = try await harness.oem.refreshVehicles(forAccount: harness.accountId)

        let t0 = Date(timeIntervalSince1970: 1_797_300_000)

        // 1. Cancel before due time -> never executes
        let cancellable = try await harness.jobs.schedule(
            vin: vin,
            request: DelayedCommandRequest(command: VehicleCommandDTO(action: .lock), delaySeconds: 120, label: "Walk-Away Lock"),
            now: t0
        )
        let cancelled = try await harness.jobs.cancelJob(id: cancellable.id, now: t0.addingTimeInterval(30))
        #expect(cancelled?.status == .cancelled)

        // 2. Skip if door is open (safety guard)
        harness.oemState.currentStatus.lockStatus = .unlocked
        harness.oemState.currentStatus.doorOpen = .init(frontLeft: true, frontRight: false, backLeft: false, backRight: false)
        let doorOpenJob = try await harness.jobs.schedule(
            vin: vin,
            request: DelayedCommandRequest(command: VehicleCommandDTO(action: .lock), delaySeconds: 60),
            now: t0
        )
        let tickDoorOpen = await harness.jobs.tick(now: t0.addingTimeInterval(65))
        #expect(tickDoorOpen.skipped == 1)
        let loadedDoorJob = try await harness.store.getDelayedJob(id: doorOpenJob.id)
        #expect(loadedDoorJob?.status == .skipped)
        #expect(loadedDoorJob?.reason?.contains("open") == true)
        #expect(harness.oemState.sentCommands.isEmpty)

        // 3. Skip if already locked
        harness.oemState.currentStatus.doorOpen = .init(frontLeft: false, frontRight: false, backLeft: false, backRight: false)
        harness.oemState.currentStatus.lockStatus = .locked
        let alreadyLockedJob = try await harness.jobs.schedule(
            vin: vin,
            request: DelayedCommandRequest(command: VehicleCommandDTO(action: .lock), delaySeconds: 60),
            now: t0
        )
        let tickLocked = await harness.jobs.tick(now: t0.addingTimeInterval(65))
        #expect(tickLocked.skipped == 1)
        #expect(try await harness.store.getDelayedJob(id: alreadyLockedJob.id)?.status == .skipped)

        // 4. Execute when unlocked and all doors closed
        harness.oemState.currentStatus.lockStatus = .unlocked
        let runJob = try await harness.jobs.schedule(
            vin: vin,
            request: DelayedCommandRequest(command: VehicleCommandDTO(action: .lock), delaySeconds: 60),
            now: t0
        )
        let tickRun = await harness.jobs.tick(now: t0.addingTimeInterval(65))
        #expect(tickRun.executed == 1)
        #expect(try await harness.store.getDelayedJob(id: runJob.id)?.status == .completed)
        #expect(harness.oemState.sentCommands.count == 1)
    }

    @Test("Server-side account seeding encrypts accounts, returns them on first pair, and is idempotent")
    func serverSideAccountSeeding() async throws {
        let seedJSON = """
            [
              {
                "brand": "hyundai",
                "region": "US",
                "username": "newuser@example.com",
                "password": "server-only-password",
                "pin": "4321",
                "displayName": "Family IONIQ 5"
              }
            ]
            """
        let masterKey = SymmetricKey(size: .bits256)
        let config = ServerConfig(
            sqlitePath: ":memory:",
            bootstrapToken: "bb_pair_seedtest123456",
            accountsSeedJSON: seedJSON
        )
        let store = try SQLiteServerStore(path: ":memory:", masterKey: masterKey)
        let auth = try await AuthService(store: store, config: config)
        let oemState = StubOEMClient.SharedState(vin: "KM8SEED0000000001", accountId: UUID())
        let oem = OEMSessionManager(
            store: store,
            clientProvider: StubClientProvider(state: oemState),
            config: config
        )

        // First seed + second seed on restart must stay at 1 account (same UUID)
        let seeded1 = try await oem.seedAccountsFromConfig()
        #expect(seeded1 == 1)
        let accountsAfterFirst = try await oem.listAccountSummaries()
        #expect(accountsAfterFirst.count == 1)
        let firstId = accountsAfterFirst[0].id

        let seeded2 = try await oem.seedAccountsFromConfig()
        #expect(seeded2 == 1)
        let accountsAfterSecond = try await oem.listAccountSummaries()
        #expect(accountsAfterSecond.count == 1)
        #expect(accountsAfterSecond[0].id == firstId)

        // Pairing a brand-new phone immediately receives the pre-seeded account
        let pair = try await auth.pair(
            request: PairRequest(token: "bb_pair_seedtest123456", deviceName: "Fresh iPhone", platform: "iOS"),
            clientIP: "127.0.0.1",
            accounts: accountsAfterSecond
        )
        #expect(pair.accounts.count == 1)
        #expect(pair.accounts[0].username == "newuser@example.com")
    }

    @Test("WidgetPushEngine sends immediate pushes for discrete flips, debounces battery %, and cleans invalid tokens")
    func widgetPushEngineBehavior() async throws {
        let vin = "KM8KRDDF0PU123456"
        let harness = try await makeTestHarness(vin: vin)
        let widgetEngine = WidgetPushEngine(
            store: harness.store,
            relayClient: harness.relay,
            debounceInterval: 600
        )

        let pair = try await harness.auth.pair(
            request: PairRequest(token: "bb_pair_testbootstrap1234567890", deviceName: "iPhone", platform: "iOS"),
            clientIP: "127.0.0.1",
            accounts: []
        )

        let iosWidgetToken = String(repeating: "e", count: 64)
        let watchWidgetToken = String(repeating: "f", count: 64)
        let t0 = Date(timeIntervalSince1970: 1_797_400_000)

        try await widgetEngine.registerToken(
            deviceId: pair.deviceId,
            request: WidgetTokenRegisterRequest(pushToken: iosWidgetToken, platform: "ios"),
            now: t0
        )
        try await widgetEngine.registerToken(
            deviceId: pair.deviceId,
            request: WidgetTokenRegisterRequest(pushToken: watchWidgetToken, platform: "watchos", vins: [vin]),
            now: t0
        )

        let base = harness.oemState.currentStatus
        // 1. Identical status -> no push
        let sent0 = await widgetEngine.handleStatusUpdated(vin: vin, previous: base, current: base, now: t0)
        #expect(sent0 == 0)

        // 2. Battery % tick -> debounced push sent to both iOS + watchOS
        var pctUp = base
        pctUp.evStatus?.evRange.percentage = 66
        let sent1 = await widgetEngine.handleStatusUpdated(vin: vin, previous: base, current: pctUp, now: t0)
        #expect(sent1 == 2)

        // 3. Another battery % tick 2 minutes later -> suppressed by 10-min debounce
        var pctUp2 = pctUp
        pctUp2.evStatus?.evRange.percentage = 67
        let sent2 = await widgetEngine.handleStatusUpdated(vin: vin, previous: pctUp, current: pctUp2, now: t0.addingTimeInterval(120))
        #expect(sent2 == 0)

        // 4. Lock state flip 3 minutes later -> immediate push bypasses debounce
        var flipped = pctUp2
        flipped.lockStatus = (pctUp2.lockStatus == .locked) ? .unlocked : .locked
        let sent3 = await widgetEngine.handleStatusUpdated(vin: vin, previous: pctUp2, current: flipped, now: t0.addingTimeInterval(180))
        #expect(sent3 == 2)

        // 5. Invalid token response prunes tokens from SQLite
        await harness.relay.setNextWidgetResult(.invalidToken("BadDeviceToken"))
        var flippedBack = flipped
        flippedBack.lockStatus = pctUp2.lockStatus
        let sent4 = await widgetEngine.handleStatusUpdated(vin: vin, previous: flipped, current: flippedBack, now: t0.addingTimeInterval(240))
        #expect(sent4 == 0)
        let remaining = try await harness.store.listWidgetTokens(matchingVIN: vin)
        #expect(remaining.isEmpty)
    }

    @Test("LiveActivityEngine auto-detects idle EV charging and dispatches encrypted push-to-start")
    func autoPushToStartOnIdleEVCharge() async throws {
        let vin = "KM8KRDDF0PU123456"
        let harness = try await makeTestHarness(vin: vin)

        let pairResp = try await harness.auth.pair(
            request: PairRequest(token: "bb_pair_testbootstrap1234567890", deviceName: "iPhone", platform: "iOS"),
            clientIP: "127.0.0.1",
            accounts: []
        )
        _ = try await harness.oem.upsertAccount(AccountUpsertRequest(
            id: harness.accountId,
            brand: .hyundai,
            region: .usa,
            username: "u@example.com",
            password: "pw",
            pin: "1234"
        ))
        _ = try await harness.oem.refreshVehicles(forAccount: harness.accountId)

        let ptsToken = String(repeating: "a", count: 160)
        try await harness.liveActivity.registerTokens(
            deviceId: pairResp.deviceId,
            request: LiveActivityTokenRegisterRequest(vin: "", activityType: "charging", pushToStartToken: ptsToken)
        )

        // Idle car is charging -> tick dispatches encrypted event: .start with placeholder attributes
        harness.oemState.currentStatus.evStatus?.charging = true
        let t0 = Date(timeIntervalSince1970: 1_797_500_000)
        let summary1 = await harness.liveActivity.tick(now: t0)
        #expect(summary1.autoStarted == 1)

        let pushes = await harness.relay.pushes
        #expect(pushes.count == 1)
        #expect(pushes[0].event == .start)
        #expect(pushes[0].attributesType == "VehicleActivityAttributes")
        #expect(pushes[0].pushToken == ptsToken)

        // Second tick 3 minutes later is suppressed by push-to-start cooldown until iOS registers update token
        let summary2 = await harness.liveActivity.tick(now: t0.addingTimeInterval(180))
        #expect(summary2.autoStarted == 0)
    }

    @Test("LiveActivityEngine confirms pending lock/startCharge commands live and pushes E2EE result")
    func serverCommandConfirmation() async throws {
        let vin = "KM8KRDDF0CMD12345"
        let harness = try await makeTestHarness(vin: vin)

        let pairResp = try await harness.auth.pair(
            request: PairRequest(token: "bb_pair_testbootstrap1234567890", deviceName: "iPhone", platform: "iOS"),
            clientIP: "127.0.0.1",
            accounts: []
        )
        _ = try await harness.oem.upsertAccount(AccountUpsertRequest(
            id: harness.accountId,
            brand: .hyundai,
            region: .usa,
            username: "u@example.com",
            password: "pw",
            pin: "1234"
        ))
        _ = try await harness.oem.refreshVehicles(forAccount: harness.accountId)
        guard let summary = try await harness.store.getVehicle(vin: vin) else {
            Issue.record("Expected seeded vehicle")
            return
        }

        // 1. Lock command confirmed: should push E2EE .update (succeeded) then .end
        harness.oemState.currentStatus.lockStatus = .locked
        let lockToken = String(repeating: "c", count: 160)
        await harness.liveActivity.runCommandConfirmation(
            deviceId: pairResp.deviceId,
            vehicle: summary,
            pushToken: lockToken,
            pendingCommand: "lock",
            restoreActivityType: nil,
            vehicleName: "IONIQ 5",
            chargingColorName: "green",
            climatePresetName: nil,
            climatePresetIcon: nil,
            initialDelaySeconds: 0,
            retryDelaySeconds: 0,
            maxAttempts: 2,
            confirmationDisplaySeconds: 0,
            sleep: { _ in }
        )

        let pushesAfterLock = await harness.relay.pushes
        #expect(pushesAfterLock.count == 2)
        #expect(pushesAfterLock[0].event == .update)
        #expect(pushesAfterLock[1].event == .end)

        let key = try LiveActivityCipher.parseKey(base64: await harness.auth.liveActivityKeyString())
        guard case .object(let firstState) = pushesAfterLock[0].contentState,
              case .string(let enc) = firstState["encryptedPayload"] else {
            Issue.record("Expected encryptedPayload on command confirmation push")
            return
        }
        let decoded = try LiveActivityCipher.decryptJSON(EncryptedContentStatePayload.self, from: enc, key: key)
        #expect(decoded.commandProgress?.kind == "lock")
        #expect(decoded.commandProgress?.phase == "succeeded")
        #expect(decoded.status.lockStatus == .locked)

        // 2. Unlock command not confirmed (car stays locked): should push soft "unconfirmed" (not red "failed") then .end
        let failToken = String(repeating: "d", count: 160)
        await harness.liveActivity.runCommandConfirmation(
            deviceId: pairResp.deviceId,
            vehicle: summary,
            pushToken: failToken,
            pendingCommand: "unlock",
            restoreActivityType: nil,
            vehicleName: "IONIQ 5",
            chargingColorName: "green",
            climatePresetName: nil,
            climatePresetIcon: nil,
            initialDelaySeconds: 0,
            retryDelaySeconds: 0,
            maxAttempts: 2,
            confirmationDisplaySeconds: 0,
            sleep: { _ in }
        )
        let pushesAfterFail = await harness.relay.pushes
        #expect(pushesAfterFail.count == 4)
        #expect(pushesAfterFail[2].event == .update)
        #expect(pushesAfterFail[3].event == .end)
        if case .object(let failState) = pushesAfterFail[2].contentState,
           case .string(let failEnc) = failState["encryptedPayload"] {
            let failDecoded = try LiveActivityCipher.decryptJSON(EncryptedContentStatePayload.self, from: failEnc, key: key)
            #expect(failDecoded.commandProgress?.kind == "unlock")
            #expect(failDecoded.commandProgress?.phase == "unconfirmed")
        } else {
            Issue.record("Expected encryptedPayload on unconfirmed timeout push")
        }

        // 3. Start Climate confirmed: transitions in a SINGLE E2EE update directly into
        // running climate state (no intermediate redraw) and registers persistent polling.
        harness.oemState.currentStatus.climateStatus.airControlOn = true
        let climateToken = String(repeating: "e", count: 160)
        await harness.liveActivity.runCommandConfirmation(
            deviceId: pairResp.deviceId,
            vehicle: summary,
            pushToken: climateToken,
            pendingCommand: "startClimate",
            restoreActivityType: nil,
            vehicleName: "IONIQ 5",
            chargingColorName: "green",
            climatePresetName: "Warm Up",
            climatePresetIcon: "sun.max",
            initialDelaySeconds: 0,
            retryDelaySeconds: 0,
            maxAttempts: 2,
            confirmationDisplaySeconds: 0,
            sleep: { _ in }
        )
        let pushesAfterClimate = await harness.relay.pushes
        #expect(pushesAfterClimate.count == 5)
        #expect(pushesAfterClimate[4].event == .update)
        #expect(pushesAfterClimate[4].priority == 10)
        if case .object(let climateState) = pushesAfterClimate[4].contentState,
           case .string(let climateEnc) = climateState["encryptedPayload"] {
            let climateDecoded = try LiveActivityCipher.decryptJSON(EncryptedContentStatePayload.self, from: climateEnc, key: key)
            #expect(climateDecoded.activityType == "climate")
            #expect(climateDecoded.commandProgress == nil)
            #expect(climateDecoded.climatePresetName == "Warm Up")
            #expect(climateDecoded.startedAt != nil)
        } else {
            Issue.record("Expected encryptedPayload on climate confirmation push")
        }

        // 4. Subsequent unchanged climate tick must NOT burn an APNs push, while
        // turning climate off immediately sends a priority-10 .end push.
        let t1 = Date().addingTimeInterval(60)
        let unchangedTick = await harness.liveActivity.tick(now: t1)
        #expect(unchangedTick.pushed == 0)
        #expect(unchangedTick.skipped == 1)
        #expect(await harness.relay.pushes.count == 5)

        harness.oemState.currentStatus.climateStatus.airControlOn = false
        let endTick = await harness.liveActivity.tick(now: t1.addingTimeInterval(60))
        #expect(endTick.ended == 1)
        let pushesAfterEnd = await harness.relay.pushes
        #expect(pushesAfterEnd.count == 6)
        #expect(pushesAfterEnd[5].event == .end)
        #expect(pushesAfterEnd[5].priority == 10)
    }

    @Test("Climate Live Activity auto-dismisses when driving, moving >150m, or past 15 minutes")
    func testClimateAutoDismissesWhenDriving() throws {
        let parked = VehicleStatus.Location(latitude: 37.7749, longitude: -122.4194)
        let moved220m = VehicleStatus.Location(latitude: 37.7769, longitude: -122.4194)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        let remoteClimate = VehicleStatus(
            vin: "TESTVIN0000000001",
            location: parked,
            lockStatus: .locked,
            climateStatus: .init(defrostOn: false, airControlOn: true, steeringWheelHeatingOn: false, temperature: .init(value: 72, units: .fahrenheit)),
            engineOn: true,
            accessoryOn: false,
            remoteIgnition: true
        )
        #expect(LiveActivityEngine.isStillActive(
            activityType: "climate",
            status: remoteClimate,
            startedAt: startedAt,
            startLocation: parked,
            now: startedAt.addingTimeInterval(300)
        ) == true)

        // Driving detected via accessoryOn = true (even while airControlOn stays true)
        var drivingByAcc = remoteClimate
        drivingByAcc.accessoryOn = true
        #expect(LiveActivityEngine.isStillActive(
            activityType: "climate",
            status: drivingByAcc,
            startedAt: startedAt,
            startLocation: parked,
            now: startedAt.addingTimeInterval(300)
        ) == false)

        // Driving detected via engineOn = true && remoteIgnition = false
        var drivingByIgnition = remoteClimate
        drivingByIgnition.remoteIgnition = false
        #expect(LiveActivityEngine.isStillActive(
            activityType: "climate",
            status: drivingByIgnition,
            startedAt: startedAt,
            startLocation: parked,
            now: startedAt.addingTimeInterval(300)
        ) == false)

        // Driving detected via >150m GPS displacement
        var movedStatus = remoteClimate
        movedStatus.location = moved220m
        #expect(LiveActivityEngine.isStillActive(
            activityType: "climate",
            status: movedStatus,
            startedAt: startedAt,
            startLocation: parked,
            now: startedAt.addingTimeInterval(300)
        ) == false)

        // Hard 15-minute remote climate cap
        #expect(LiveActivityEngine.isStillActive(
            activityType: "climate",
            status: remoteClimate,
            startedAt: startedAt,
            startLocation: parked,
            now: startedAt.addingTimeInterval(15 * 60)
        ) == false)
    }
}
