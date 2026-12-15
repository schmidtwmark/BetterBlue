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
            guard AppSettings.liveDebugModeEnabled() else { return }
            Task.detached(priority: .utility) {
                await persistenceActor.persist(httpLog, deviceType: deviceType)
            }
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
