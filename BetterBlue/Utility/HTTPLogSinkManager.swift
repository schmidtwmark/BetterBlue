//
//  HTTPLogSinkManager.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 9/11/25.
//

import BetterBlueKit
import Foundation
import SwiftData

#if os(iOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#elseif os(watchOS)
    import WatchKit
#endif

@ModelActor
private actor HTTPLogPersistenceActor {
    func persist(_ httpLog: HTTPLog, deviceType: DeviceType) {
        do {
            let bbHttpLog = BBHTTPLog(log: httpLog, deviceType: deviceType)
            modelContext.insert(bbHttpLog)
            try modelContext.save()

            // Only clean up for non-widget contexts to avoid extended processing
            if deviceType != .widget && deviceType != .liveActivity {
                try cleanupOldLogs()
            }
        } catch {
            BBLogger.error(.app, "HTTPLog: Failed to save HTTP log: \(error)")
        }
    }

    private func cleanupOldLogs() throws {
        let logCountDescriptor = FetchDescriptor<BBHTTPLog>()
        let allLogs = try modelContext.fetch(logCountDescriptor)

        let maxLogs = 100
        let deleteThreshold = 50
        if allLogs.count > maxLogs {
            let sortedLogs = allLogs.sorted { $0.log.timestamp < $1.log.timestamp }
            let logsToDelete = sortedLogs.prefix(deleteThreshold)

            for logToDelete in logsToDelete {
                modelContext.delete(logToDelete)
            }

            try modelContext.save()
            BBLogger.info(.app, "HTTPLog: Cleaned up \(logsToDelete.count) old logs (now have \(allLogs.count - deleteThreshold) logs)")
        }
    }
}

@MainActor
class HTTPLogSinkManager {
    static let shared = HTTPLogSinkManager()
    private var modelContainer: ModelContainer?
    private var persistenceActor: HTTPLogPersistenceActor?
    private var deviceType: DeviceType?

    private init() {}

    func configure(with container: ModelContainer, deviceType: DeviceType) {
        modelContainer = container
        persistenceActor = HTTPLogPersistenceActor(modelContainer: container)
        self.deviceType = deviceType
    }

    /// Adopts `container` when nothing has configured this process yet.
    /// The main app, watch app and widget timeline provider configure up
    /// front, but an App Intent (Control Center / Lock Screen control,
    /// widget button, Siri) can run in a freshly launched widget extension
    /// where none of them has — `createLogSink()` then returned nil and the
    /// commands it sent were never logged (BetterBlue#109).
    func configureIfNeeded(with container: ModelContainer) {
        guard modelContainer == nil else { return }
        configure(with: container, deviceType: Self.detectCurrentProcessDeviceType())
    }

    func createLogSink() -> HTTPLogSink? {
        guard let deviceType else { return nil }
        return createLogSink(for: deviceType)
    }

    func createLogSink(for deviceType: DeviceType) -> HTTPLogSink? {
        guard let persistenceActor else { return nil }

        return { httpLog in
            guard httpLog.requestType == .telemetry || AppSettings.liveDebugModeEnabled() else { return }
            Task.detached(priority: .utility) {
                await persistenceActor.persist(httpLog, deviceType: deviceType)
            }
        }
    }

    /// Always records diagnostics upload logs so users can inspect every
    /// telemetry request in HTTP Logs even if Debug Mode wasn't enabled at
    /// the moment the upload occurred.
    func recordTelemetryLog(_ httpLog: HTTPLog) {
        guard let persistenceActor else { return }
        let targetDevice = deviceType ?? Self.detectMainAppDeviceType()
        Task.detached(priority: .utility) {
            await persistenceActor.persist(httpLog, deviceType: targetDevice)
        }
    }

    static func detectMainAppDeviceType() -> DeviceType {
        #if os(macOS)
            return .mac
        #elseif os(iOS)
            if UIDevice.current.userInterfaceIdiom == .pad {
                return .iPad
            } else {
                return .iPhone
            }
        #else
            return .iPhone
        #endif
    }

    /// `.widget` inside the widget extension — which also runs the control
    /// and widget-button intents — otherwise the containing app's type.
    static func detectCurrentProcessDeviceType() -> DeviceType {
        #if os(watchOS)
            return .watch
        #else
            return Bundle.main.bundleURL.pathExtension == "appex" ? .widget : detectMainAppDeviceType()
        #endif
    }
}

// MARK: - Privacy-Preserving Regional API Health Telemetry

enum AppTelemetryOperation: String, Codable, Sendable, CaseIterable {
    case login
    case fetchVehicles
    case fetchStatus
    case commandLock
    case commandUnlock
    case commandClimateStart
    case commandClimateStop
    case commandChargeStart
    case commandChargeStop
    case commandChargeLimits
    case mfa
    case trips
    case surroundView

    static func from(command: VehicleCommand) -> AppTelemetryOperation {
        switch command {
        case .lock: .commandLock
        case .unlock: .commandUnlock
        case .startClimate: .commandClimateStart
        case .stopClimate: .commandClimateStop
        case .startCharge: .commandChargeStart
        case .stopCharge: .commandChargeStop
        case .setTargetSOC, .setChargingSchedule: .commandChargeLimits
        }
    }
}

struct AppTelemetryBucketKey: Hashable, Codable, Sendable {
    let brand: String
    let region: String
    let protocolType: String
    let mode: String
    let operation: String
    let outcome: String
    let errorType: String?
    let errorCode: Int?
    let latencyBucket: String
}

private struct AppTelemetryBucketPayload: Codable, Sendable {
    let brand: String
    let region: String
    let protocolType: String
    let mode: String
    let operation: String
    let outcome: String
    let errorType: String?
    let errorCode: Int?
    let latencyBucket: String
    let count: Int

    enum CodingKeys: String, CodingKey {
        case brand
        case region
        case protocolType = "protocol"
        case mode
        case operation
        case outcome
        case errorType
        case errorCode
        case latencyBucket
        case count
    }
}

private struct AppTelemetryReportPayload: Codable, Sendable {
    let schemaVersion: Int
    let reporterDayToken: String
    let appVersion: String
    let buildNumber: String
    let buckets: [AppTelemetryBucketPayload]
}

actor AppTelemetry {
    static let shared = AppTelemetry()

    /// Sentinel UUID used in `HTTPLog.accountId` for telemetry uploads so
    /// global HTTP Logs can display them without tying them to a vehicle account.
    static let logAccountId = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    #if DEBUG
    static let backendBaseURL = "https://betterblue-push-relay-development.up.railway.app"
    #else
    static let backendBaseURL = "https://betterblue-push-relay-production.up.railway.app"
    #endif

    private static let bufferStorageKey = "AppTelemetryPendingBucketsV1"
    private static let lastFlushKey = "AppTelemetryLastFlushDateV1"
    private static let dayTokenKey = "AppTelemetryReporterDayTokenV1"
    private static let dayStampKey = "AppTelemetryReporterDayStampV1"
    private static let flushIntervalSeconds: TimeInterval = 6 * 3600
    private static let maxBuckets = 60
    private static let maxCountPerBucket = 500

    private var buffer: [AppTelemetryBucketKey: Int] = [:]
    private var loadedFromDisk = false
    private var unsavedEventCount = 0
    private var isFlushing = false

    private static var isMainIOSApp: Bool {
        #if os(iOS)
        return !Bundle.main.bundleURL.pathExtension.lowercased().hasSuffix("appex")
        #else
        return false
        #endif
    }

    private func ensureLoaded() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        guard let data = UserDefaults.standard.data(forKey: Self.bufferStorageKey),
              let entries = try? JSONDecoder().decode([StoredBucket].self, from: data) else {
            return
        }
        var restored: [AppTelemetryBucketKey: Int] = [:]
        for entry in entries.prefix(Self.maxBuckets) {
            restored[entry.key] = min(Self.maxCountPerBucket, max(1, entry.count))
        }
        buffer = restored
    }

    private struct StoredBucket: Codable {
        let key: AppTelemetryBucketKey
        let count: Int
    }

    private func persistBuffer() {
        unsavedEventCount = 0
        if buffer.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.bufferStorageKey)
            return
        }
        let entries = buffer.map { StoredBucket(key: $0.key, count: $0.value) }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.bufferStorageKey)
        }
    }

    // MARK: - Recording (O(1) in-memory)

    nonisolated static func recordAsync(
        brand: Brand,
        region: Region,
        protocolType: String,
        isSelfHosted: Bool,
        operation: AppTelemetryOperation,
        duration: TimeInterval,
        error: Error?
    ) {
        guard isMainIOSApp else { return }
        guard brand != .fake else { return }
        guard AppSettings.liveShareAnonymousDiagnostics() else { return }
        if error is CancellationError { return }
        if let apiError = error as? APIError, apiError.errorType == .requiresMFA {
            // MFA challenge is an expected interactive step, not a login failure.
            return
        }

        let (errorType, errorCode) = Self.classifyError(error)
        let latency = Self.latencyBucket(for: duration)
        let key = AppTelemetryBucketKey(
            brand: brand.rawValue,
            region: region.rawValue,
            protocolType: protocolType,
            mode: isSelfHosted ? "self_hosted" : "direct",
            operation: operation.rawValue,
            outcome: error == nil ? "ok" : "error",
            errorType: error == nil ? nil : errorType,
            errorCode: error == nil ? nil : errorCode,
            latencyBucket: latency
        )

        Task(priority: .utility) {
            await AppTelemetry.shared.increment(key: key)
        }
    }

    private func increment(key: AppTelemetryBucketKey) {
        guard Self.isMainIOSApp else { return }
        guard AppSettings.liveShareAnonymousDiagnostics() else { return }
        ensureLoaded()

        if let existing = buffer[key] {
            buffer[key] = min(Self.maxCountPerBucket, existing + 1)
        } else if buffer.count < Self.maxBuckets {
            buffer[key] = 1
        }
        unsavedEventCount += 1
        if unsavedEventCount >= 10 {
            persistBuffer()
        }
    }

    func clearBuffer() {
        loadedFromDisk = true
        buffer.removeAll()
        unsavedEventCount = 0
        UserDefaults.standard.removeObject(forKey: Self.bufferStorageKey)
    }

    func pendingEventCount() -> Int {
        ensureLoaded()
        return buffer.values.reduce(0, +)
    }

    /// Returns a pretty-printed JSON preview of the exact payload that would
    /// be uploaded right now (or a sample skeleton if the buffer is empty).
    func previewPayloadJSON() -> String {
        ensureLoaded()
        let payload = buildPayload(includeSampleIfEmpty: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    func persistPendingToDisk() {
        guard Self.isMainIOSApp else { return }
        ensureLoaded()
        if unsavedEventCount > 0 {
            persistBuffer()
        }
    }

    // MARK: - Flushing

    @discardableResult
    func flushIfDue(force: Bool = false) async -> Bool {
        guard Self.isMainIOSApp else { return false }
        guard AppSettings.liveShareAnonymousDiagnostics() else {
            clearBuffer()
            return false
        }
        guard !isFlushing else { return false }
        ensureLoaded()
        guard !buffer.isEmpty else { return false }

        if !force, let last = UserDefaults.standard.object(forKey: Self.lastFlushKey) as? Date {
            if Date().timeIntervalSince(last) < Self.flushIntervalSeconds {
                persistBuffer()
                return false
            }
        }

        isFlushing = true
        defer { isFlushing = false }

        let snapshot = buffer
        let payload = buildPayload(from: snapshot)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bodyData = try? encoder.encode(payload),
              let url = URL(string: "\(Self.backendBaseURL)/v1/telemetry/client-health") else {
            return false
        }

        let headers = [
            "Content-Type": "application/json",
            "Accept": "application/json"
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        request.httpBody = bodyData

        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let started = Date()
        var responseStatus: Int?
        var responseHeaders: [String: String] = [:]
        var responseBody: String?
        var errorMessage: String?
        var succeeded = false

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                responseStatus = http.statusCode
                for (key, value) in http.allHeaderFields {
                    responseHeaders[String(describing: key)] = String(describing: value)
                }
                succeeded = (200...299).contains(http.statusCode)
                if !succeeded {
                    errorMessage = "HTTP \(http.statusCode)"
                }
            }
            if !data.isEmpty {
                responseBody = String(data: data, encoding: .utf8)
            }
        } catch {
            errorMessage = error.localizedDescription
        }

        let duration = Date().timeIntervalSince(started)
        let bodyString = String(data: bodyData, encoding: .utf8)

        // Log the exact upload into HTTP Logs so users can inspect every byte sent.
        let logEntry = HTTPLog(
            timestamp: started,
            accountId: Self.logAccountId,
            requestType: .telemetry,
            method: "POST",
            url: url.absoluteString,
            requestHeaders: headers,
            requestBody: bodyString,
            responseStatus: responseStatus,
            responseHeaders: responseHeaders,
            responseBody: responseBody,
            error: errorMessage,
            duration: duration
        )
        await MainActor.run {
            HTTPLogSinkManager.shared.recordTelemetryLog(logEntry)
        }

        if succeeded {
            // Subtract only the counts that were included in this upload so any
            // events recorded concurrently during the network call are preserved.
            for (key, sentCount) in snapshot {
                if let current = buffer[key] {
                    let remaining = current - sentCount
                    if remaining > 0 {
                        buffer[key] = remaining
                    } else {
                        buffer.removeValue(forKey: key)
                    }
                }
            }
            UserDefaults.standard.set(Date(), forKey: Self.lastFlushKey)
            persistBuffer()
        } else {
            persistBuffer()
        }

        return succeeded
    }

    // MARK: - Helpers

    private func buildPayload(includeSampleIfEmpty: Bool = false) -> AppTelemetryReportPayload {
        if buffer.isEmpty && includeSampleIfEmpty {
            let sample = AppTelemetryBucketPayload(
                brand: "hyundai",
                region: "US",
                protocolType: "legacy",
                mode: "direct",
                operation: "fetchStatus",
                outcome: "ok",
                errorType: nil,
                errorCode: nil,
                latencyBucket: "lt1s",
                count: 1
            )
            return AppTelemetryReportPayload(
                schemaVersion: 1,
                reporterDayToken: currentReporterDayToken(),
                appVersion: Self.sanitizedAppVersion(),
                buildNumber: Self.sanitizedBuildNumber(),
                buckets: [sample]
            )
        }
        return buildPayload(from: buffer)
    }

    private func buildPayload(from map: [AppTelemetryBucketKey: Int]) -> AppTelemetryReportPayload {
        let items = map.map { key, count in
            AppTelemetryBucketPayload(
                brand: key.brand,
                region: key.region,
                protocolType: key.protocolType,
                mode: key.mode,
                operation: key.operation,
                outcome: key.outcome,
                errorType: key.errorType,
                errorCode: key.errorCode,
                latencyBucket: key.latencyBucket,
                count: min(Self.maxCountPerBucket, max(1, count))
            )
        }.sorted { lhs, rhs in
            if lhs.brand != rhs.brand { return lhs.brand < rhs.brand }
            if lhs.region != rhs.region { return lhs.region < rhs.region }
            if lhs.operation != rhs.operation { return lhs.operation < rhs.operation }
            return lhs.outcome < rhs.outcome
        }
        return AppTelemetryReportPayload(
            schemaVersion: 1,
            reporterDayToken: currentReporterDayToken(),
            appVersion: Self.sanitizedAppVersion(),
            buildNumber: Self.sanitizedBuildNumber(),
            buckets: Array(items.prefix(Self.maxBuckets))
        )
    }

    /// Generates a random 32-char hex token that rotates automatically every
    /// UTC calendar day and is never linked across days.
    private func currentReporterDayToken() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())

        let defaults = UserDefaults.standard
        if defaults.string(forKey: Self.dayStampKey) == today,
           let existing = defaults.string(forKey: Self.dayTokenKey),
           existing.count >= 16 {
            return existing
        }

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(today, forKey: Self.dayStampKey)
        defaults.set(token, forKey: Self.dayTokenKey)
        return token
    }

    private static func sanitizedAppVersion() -> String {
        let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"
        let parts = raw.split(separator: ".").prefix(3).map { part in
            String(part.filter(\.isNumber).prefix(4))
        }.filter { !$0.isEmpty }
        return parts.isEmpty ? "0.0" : parts.joined(separator: ".")
    }

    private static func sanitizedBuildNumber() -> String {
        let raw = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        let digits = String(raw.filter(\.isNumber).prefix(8))
        return digits.isEmpty ? "0" : digits
    }

    private nonisolated static func latencyBucket(for duration: TimeInterval) -> String {
        if duration < 1.0 { return "lt1s" }
        if duration < 3.0 { return "1_3s" }
        if duration < 10.0 { return "3_10s" }
        return "gt10s"
    }

    private nonisolated static func classifyError(_ error: Error?) -> (String?, Int?) {
        guard let error else { return (nil, nil) }
        if let apiError = error as? APIError {
            let safeCode: Int? = apiError.code.flatMap { (0...999_999).contains($0) ? $0 : nil }
            return (apiError.errorType.rawValue, safeCode)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return ("networkTimeout", nil)
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return ("networkOffline", nil)
            default:
                return ("general", nil)
            }
        }
        if error is DecodingError {
            return ("decodeError", nil)
        }
        return ("unknown", nil)
    }
}
