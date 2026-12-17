import BetterBlueKit
import BetterBlueServerShared
import Foundation
import Logging

public struct DelayedJobTickSummary: Sendable, Equatable {
    public let executed: Int
    public let skipped: Int
    public let failed: Int
}

/// Server-side delayed command engine powering Walk-Away Lock and scheduled
/// vehicle actions. Executes due jobs safely (checking already-locked and
/// door/trunk/hood open guards before sending), confirms state live, and
/// supports instant cancellation.
public actor DelayedJobEngine {
    private let store: SQLiteServerStore
    private let oem: OEMSessionManager
    private let liveActivityEngine: LiveActivityEngine
    private let logger: Logger

    public init(
        store: SQLiteServerStore,
        oem: OEMSessionManager,
        liveActivityEngine: LiveActivityEngine,
        logger: Logger = Logger(label: "betterblue.server.jobs")
    ) {
        self.store = store
        self.oem = oem
        self.liveActivityEngine = liveActivityEngine
        self.logger = logger
    }

    public func schedule(
        vin: String,
        request: DelayedCommandRequest,
        now: Date = Date()
    ) async throws -> DelayedJobDTO {
        guard let vehicle = try await store.getVehicle(vin: vin) else {
            throw ServerStoreError.notFound("Vehicle not found: \(vin)")
        }
        // Validate command payload upfront before persisting
        _ = try request.command.toVehicleCommand()

        let clampedDelay = max(5, min(request.delaySeconds, 24 * 3600))
        let job = DelayedJobDTO(
            id: UUID(),
            vin: vin,
            accountId: vehicle.accountId,
            command: request.command,
            label: request.label,
            skipIfAlreadyLocked: request.skipIfAlreadyLocked ?? true,
            requireDoorsClosed: request.requireDoorsClosed ?? true,
            status: .pending,
            scheduledAt: now,
            executeAt: now.addingTimeInterval(TimeInterval(clampedDelay)),
            completedAt: nil,
            reason: nil,
            liveActivityPushToken: request.liveActivityPushToken
        )
        try await store.insertDelayedJob(job)
        logger.info("Scheduled delayed job \(job.id.uuidString.prefix(8)) (\(job.command.action.rawValue)) for \(vin.prefix(8)) in \(clampedDelay)s")
        return job
    }

    public func listJobs(includeCompleted: Bool = false) async throws -> [DelayedJobDTO] {
        try await store.listDelayedJobs(includeCompleted: includeCompleted)
    }

    public func cancelJob(id: UUID, now: Date = Date()) async throws -> DelayedJobDTO? {
        guard let existing = try await store.getDelayedJob(id: id) else {
            return nil
        }
        guard existing.status == .pending else {
            return existing
        }
        _ = try await store.updateDelayedJobStatus(
            id: id,
            status: .cancelled,
            reason: "Cancelled by user",
            completedAt: now
        )
        if let pushToken = existing.liveActivityPushToken,
           PushValidation.isValidPushToken(pushToken),
           let vehicle = try? await store.getVehicle(vin: existing.vin),
           let cached = vehicle.cachedStatus {
            let endPayload = EncryptedContentStatePayload(
                status: cached,
                activityType: "none",
                activityState: "running",
                vehicleName: vehicle.displayName ?? vehicle.vehicle.model
            )
            _ = try? await liveActivityEngine.pushEncrypted(
                pushToken: pushToken,
                event: .end,
                payload: endPayload,
                dismissalDate: now
            )
        }
        logger.info("Cancelled delayed job \(id.uuidString.prefix(8))")
        return try await store.getDelayedJob(id: id)
    }

    public func tick(now: Date = Date()) async -> DelayedJobTickSummary {
        let dueJobs: [DelayedJobDTO]
        do {
            dueJobs = try await store.listDueDelayedJobs(asOf: now)
        } catch {
            logger.error("Failed loading due delayed jobs: \(error)")
            return DelayedJobTickSummary(executed: 0, skipped: 0, failed: 0)
        }

        var executed = 0
        var skipped = 0
        var failed = 0

        for job in dueJobs {
            _ = try? await store.updateDelayedJobStatus(id: job.id, status: .executing)

            do {
                // Pre-flight safety checks for lock commands (Walk-Away Lock)
                if job.command.action == .lock && (job.skipIfAlreadyLocked || job.requireDoorsClosed) {
                    let currentStatus = try await oem.fetchVehicleStatus(
                        vin: job.vin,
                        cached: true,
                        bypassLocalTTL: true,
                        now: now
                    )
                    if job.skipIfAlreadyLocked && currentStatus.lockStatus == .locked {
                        _ = try await store.updateDelayedJobStatus(
                            id: job.id,
                            status: .skipped,
                            reason: "Vehicle is already locked",
                            completedAt: now
                        )
                        await finishJobLiveActivity(job: job, status: currentStatus, now: now)
                        skipped += 1
                        continue
                    }
                    if job.requireDoorsClosed && hasOpenEntry(currentStatus) {
                        _ = try await store.updateDelayedJobStatus(
                            id: job.id,
                            status: .skipped,
                            reason: "Door, trunk, or hood is open",
                            completedAt: now
                        )
                        await finishJobLiveActivity(job: job, status: currentStatus, now: now)
                        skipped += 1
                        continue
                    }
                }

                _ = try await oem.sendCommand(vin: job.vin, commandDTO: job.command, now: now)
                // Best-effort live confirmation refresh
                let confirmedStatus = try? await oem.fetchVehicleStatus(
                    vin: job.vin,
                    cached: false,
                    bypassLocalTTL: true,
                    now: now
                )
                _ = try await store.updateDelayedJobStatus(
                    id: job.id,
                    status: .completed,
                    reason: nil,
                    completedAt: now
                )
                if let confirmedStatus {
                    await finishJobLiveActivity(job: job, status: confirmedStatus, now: now)
                }
                logger.info("Completed delayed job \(job.id.uuidString.prefix(8)) (\(job.command.action.rawValue)) for \(job.vin.prefix(8))")
                executed += 1
            } catch {
                _ = try? await store.updateDelayedJobStatus(
                    id: job.id,
                    status: .failed,
                    reason: error.localizedDescription,
                    completedAt: now
                )
                logger.warning("Delayed job \(job.id.uuidString.prefix(8)) failed: \(error)")
                failed += 1
            }
        }

        return DelayedJobTickSummary(executed: executed, skipped: skipped, failed: failed)
    }

    private func hasOpenEntry(_ status: VehicleStatus) -> Bool {
        if status.doorOpen?.anyOpen == true { return true }
        if status.trunkOpen == true { return true }
        if status.hoodOpen == true { return true }
        return false
    }

    private func finishJobLiveActivity(job: DelayedJobDTO, status: VehicleStatus, now: Date) async {
        guard let pushToken = job.liveActivityPushToken, PushValidation.isValidPushToken(pushToken) else { return }
        let vehicle = try? await store.getVehicle(vin: job.vin)
        let payload = EncryptedContentStatePayload(
            status: status,
            activityType: "none",
            activityState: "running",
            vehicleName: vehicle?.displayName ?? vehicle?.vehicle.model
        )
        _ = try? await liveActivityEngine.pushEncrypted(
            pushToken: pushToken,
            event: .end,
            payload: payload,
            dismissalDate: now.addingTimeInterval(30)
        )
    }
}
