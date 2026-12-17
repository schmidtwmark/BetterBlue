import Foundation
import Logging
import ServiceLifecycle

/// Periodically ticks `RelayEngine` inside a `ServiceGroup`, shutting down
/// cleanly when the container receives SIGTERM/SIGINT on Railway or Docker.
public struct WakeupSchedulerService: Service {
    private let engine: RelayEngine
    private let intervalSeconds: Int
    private let logger: Logger

    public init(
        engine: RelayEngine,
        intervalSeconds: Int = 60,
        logger: Logger = Logger(label: "betterblue.scheduler")
    ) {
        self.engine = engine
        self.intervalSeconds = max(5, intervalSeconds)
        self.logger = logger
    }

    public func run() async throws {
        logger.info("Wakeup scheduler started (interval: \(intervalSeconds)s)")
        await cancelWhenGracefulShutdown {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(intervalSeconds))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                _ = await engine.tick()
            }
        }
        logger.info("Wakeup scheduler stopped")
    }
}
