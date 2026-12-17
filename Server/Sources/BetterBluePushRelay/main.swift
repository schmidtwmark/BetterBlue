import BetterBluePushRelayCore
import Foundation
import Hummingbird
import Logging
import ServiceLifecycle

@main
struct BetterBluePushRelayApp {
    static func main() async throws {
        var logger = Logger(label: "betterblue.push-relay")
        logger.logLevel = .info

        let config = RelayConfig.fromEnvironment()
        let store = try SQLiteRelayStore(path: config.sqlitePath)
        let apns = try LiveAPNSSender(config: config)
        let engine = RelayEngine(store: store, apns: apns, config: config, logger: logger)
        let router = RelayRouter.build(engine: engine, config: config)

        let app = Application(
            router: router,
            configuration: .init(address: .hostname(config.host, port: config.port)),
            logger: logger
        )
        let scheduler = WakeupSchedulerService(
            engine: engine,
            intervalSeconds: config.tickIntervalSeconds,
            logger: logger
        )

        logger.info(
            "Starting BetterBluePushRelay on \(config.host):\(config.port) (env: \(config.apnsEnvironment), apnsConfigured: \(apns.isConfigured), sqlite: \(config.sqlitePath))"
        )

        let serviceGroup = ServiceGroup(
            services: [app, scheduler],
            gracefulShutdownSignals: [.sigterm, .sigint],
            logger: logger
        )
        do {
            try await serviceGroup.run()
        } catch is CancellationError {
            logger.info("BetterBluePushRelay shut down cleanly")
        } catch {
            try? await apns.shutdown()
            throw error
        }
        try? await apns.shutdown()
    }
}
