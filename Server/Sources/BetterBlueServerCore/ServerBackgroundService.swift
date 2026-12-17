import Foundation
import Logging
import ServiceLifecycle

/// Background service that ticks `DelayedJobEngine` (Walk-Away Lock) and
/// `LiveActivityEngine` (E2EE priority-10 pushes) every `pollTickSeconds`.
public struct ServerBackgroundService: Service {
    private let liveActivityEngine: LiveActivityEngine
    private let delayedJobEngine: DelayedJobEngine
    private let intervalSeconds: Int
    private let logger: Logger

    public init(
        liveActivityEngine: LiveActivityEngine,
        delayedJobEngine: DelayedJobEngine,
        intervalSeconds: Int = 15,
        logger: Logger = Logger(label: "betterblue.server.scheduler")
    ) {
        self.liveActivityEngine = liveActivityEngine
        self.delayedJobEngine = delayedJobEngine
        self.intervalSeconds = max(5, intervalSeconds)
        self.logger = logger
    }

    public func run() async throws {
        logger.info("Background scheduler started (tick interval: \(intervalSeconds)s)")
        await cancelWhenGracefulShutdown {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(intervalSeconds))
                } catch {
                    break
                }
                if Task.isCancelled { break }

                let jobSummary = await delayedJobEngine.tick()
                if jobSummary.executed > 0 || jobSummary.skipped > 0 || jobSummary.failed > 0 {
                    logger.info(
                        "Delayed jobs tick: executed=\(jobSummary.executed) skipped=\(jobSummary.skipped) failed=\(jobSummary.failed)"
                    )
                }

                let laSummary = await liveActivityEngine.tick()
                if laSummary.pushed > 0 || laSummary.ended > 0 || laSummary.removedInvalid > 0 {
                    logger.info(
                        "Live Activity tick: active=\(laSummary.active) pushed=\(laSummary.pushed) ended=\(laSummary.ended) invalid=\(laSummary.removedInvalid)"
                    )
                }
            }
        }
        logger.info("Background scheduler stopped")
    }
}
