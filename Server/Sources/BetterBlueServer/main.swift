import BetterBlueServerCore
import Foundation
import Hummingbird
import Logging
import ServiceLifecycle

@main
struct BetterBlueServerApp {
    static func main() async throws {
        let config = ServerConfig.fromEnvironment()
        let logger = Logger(label: "betterblue.server")

        let masterKey = try CredentialCipher.loadOrCreateMasterKey(
            envBase64: config.masterKeyBase64,
            sqlitePath: config.sqlitePath
        )
        let store = try SQLiteServerStore(path: config.sqlitePath, masterKey: masterKey)
        let auth = try await AuthService(store: store, config: config)
        let oem = OEMSessionManager(store: store, config: config)
        let seededCount = try await oem.seedAccountsFromConfig()
        if seededCount > 0 {
            logger.info("Loaded \(seededCount) pre-configured account(s) into encrypted SQLite store")
        }
        let relayClient = HTTPPushRelayClient(baseURL: config.pushRelayURL)
        let widgetPush = WidgetPushEngine(store: store, relayClient: relayClient)
        await oem.setStatusUpdatedHandler { vin, previous, current, now in
            await widgetPush.handleStatusUpdated(vin: vin, previous: previous, current: current, now: now)
        }
        let liveActivity = LiveActivityEngine(store: store, auth: auth, oem: oem, relayClient: relayClient)
        let jobs = DelayedJobEngine(store: store, oem: oem, liveActivityEngine: liveActivity)

        let router = ServerRouter.build(
            store: store,
            auth: auth,
            oem: oem,
            liveActivity: liveActivity,
            jobs: jobs,
            widgetPush: widgetPush,
            trustedProxyHops: config.trustedProxyHops,
            trustedClientIPHeader: config.trustedClientIPHeader
        )

        if let bootstrapToken = await auth.startupBootstrapToken() {
            let pairURI = await auth.buildPairingURI(token: bootstrapToken)
            print("""
                ========================================================================
                BetterBlueServer — First-Boot Pairing Token (one-time use)
                ========================================================================
                Bootstrap Token: \(bootstrapToken)
                \(pairURI.map { "Pairing URI:     \($0)" } ?? "Set PUBLIC_URL to also emit a betterblue://pair URI")

                Enter this token in BetterBlue -> Settings -> Self-Hosted Server.
                It is automatically invalidated as soon as your first device pairs.
                ========================================================================
                """)
            fflush(nil)
        }

        let app = Application(
            router: router,
            configuration: .init(address: .hostname(config.host, port: config.port)),
            logger: logger
        )

        let scheduler = ServerBackgroundService(
            liveActivityEngine: liveActivity,
            delayedJobEngine: jobs,
            intervalSeconds: config.pollTickSeconds
        )

        logger.info("Starting BetterBlueServer v\(ServerConfig.serverVersion) on \(config.host):\(config.port) (sqlite: \(config.sqlitePath), pushRelay: \(config.pushRelayURL))")

        let group = ServiceGroup(
            services: [app, scheduler],
            gracefulShutdownSignals: [.sigint, .sigterm],
            logger: logger
        )
        do {
            try await group.run()
        } catch is CancellationError {
            logger.info("BetterBlueServer shut down cleanly")
        }
    }
}
