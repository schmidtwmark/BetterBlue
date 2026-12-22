//
//  WatchPairingSync.swift
//  BetterBlue
//
//  Automatic iPhone <-> Apple Watch self-hosted server pairing over
//  WatchConnectivity. For each paired self-hosted server on the iPhone, mints a
//  dedicated, independently revocable Bearer token for the Watch and delivers
//  the full set of paired servers via WCSession applicationContext.
//

import BetterBlueKit
import Foundation
import SwiftData
import WidgetKit

#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

extension Notification.Name {
    static let selfHostedConfigChanged = Notification.Name("SelfHostedConfigChanged")
}

@MainActor
final class WatchPairingSync: NSObject {
    static let shared = WatchPairingSync()

    private var isActivated = false

    private enum PayloadKey {
        static let action = "action"
        static let servers = "servers"
        static let serverURL = "serverURL"
        static let deviceId = "deviceId"
        static let deviceToken = "deviceToken"
        static let liveActivityKey = "liveActivityEncryptionKey"
        static let serverVersion = "serverVersion"
        static let updatedAt = "updatedAt"
    }

    private override init() {
        super.init()
    }

    func activate() {
        #if canImport(WatchConnectivity)
        guard !isActivated, WCSession.isSupported() else { return }
        isActivated = true
        let session = WCSession.default
        session.delegate = self
        session.activate()
        BBLogger.info(.app, "WatchPairingSync: WCSession activating")
        #endif
    }

    #if os(iOS)
    /// True when an Apple Watch is paired and has BetterBlue installed.
    var isWatchAvailable: Bool {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return false }
        let session = WCSession.default
        return session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
        #else
        return false
        #endif
    }

    /// Syncs all paired self-hosted servers from iPhone to Apple Watch (or sends
    /// an unpair signal when no servers remain paired).
    @discardableResult
    func syncToWatch(force: Bool = false) async -> String? {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return nil }
        let session = WCSession.default
        if session.activationState != .activated {
            activate()
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard session.activationState == .activated,
              session.isPaired,
              session.isWatchAppInstalled else {
            return nil
        }

        let paired = SelfHostedConfig.pairedServers.filter { SelfHostedConfig.isPaired(serverURL: $0.serverURL) }
        if paired.isEmpty {
            let payload: [String: Any] = [
                PayloadKey.action: "syncServers",
                PayloadKey.servers: [[String: Any]](),
                PayloadKey.updatedAt: Date().timeIntervalSince1970
            ]
            try? session.updateApplicationContext(payload)
            if session.isReachable {
                session.sendMessage(payload, replyHandler: nil, errorHandler: nil)
            }
            BBLogger.info(.app, "WatchPairingSync: sent empty server sync to Apple Watch")
            return nil
        }

        // Skip minting new tokens if every server already has a Watch device ID and !force.
        if !force && paired.allSatisfy({ $0.pairedWatchDeviceId != nil }) {
            return nil
        }

        var serverPayloads: [[String: Any]] = []
        for record in paired {
            let serverURL = record.serverURL
            do {
                if let oldWatchId = record.pairedWatchDeviceId {
                    try? await SelfHostedClient.revokeDevice(serverURL: serverURL, id: oldWatchId)
                }
                let invite = try await SelfHostedClient.createInvite(serverURL: serverURL)
                let watchPair = try await SelfHostedClient.pairSecondaryDevice(
                    serverURL: serverURL,
                    token: invite.inviteToken,
                    deviceName: "Apple Watch",
                    platform: "watchOS"
                )
                SelfHostedConfig.setPairedWatchDeviceId(watchPair.deviceId, for: serverURL)
                serverPayloads.append([
                    PayloadKey.serverURL: serverURL,
                    PayloadKey.deviceId: watchPair.deviceId.uuidString,
                    PayloadKey.deviceToken: watchPair.deviceToken,
                    PayloadKey.liveActivityKey: watchPair.liveActivityEncryptionKey,
                    PayloadKey.serverVersion: watchPair.serverVersion
                ])
                BBLogger.info(.app, "WatchPairingSync: minted Watch token \(watchPair.deviceId.uuidString.prefix(8)) for \(SelfHostedConfig.displayHost(for: serverURL))")
            } catch {
                BBLogger.error(.app, "WatchPairingSync: failed syncing \(serverURL) to Watch: \(error)")
            }
        }

        guard !serverPayloads.isEmpty else { return nil }

        let payload: [String: Any] = [
            PayloadKey.action: "syncServers",
            PayloadKey.servers: serverPayloads,
            PayloadKey.updatedAt: Date().timeIntervalSince1970
        ]
        do {
            try session.updateApplicationContext(payload)
            if session.isReachable {
                session.sendMessage(payload, replyHandler: nil) { error in
                    BBLogger.warning(.app, "WatchPairingSync: live sendMessage failed (context queued): \(error)")
                }
            }
            return "Synced self-hosted server to Apple Watch."
        } catch {
            BBLogger.error(.app, "WatchPairingSync: updateApplicationContext failed: \(error)")
            return nil
        }
        #else
        return nil
        #endif
    }
    #endif

    #if os(watchOS)
    /// Asks the paired iPhone to push its current self-hosted server pairings.
    func requestSyncFromPhone() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else {
            activate()
            return
        }
        if !session.receivedApplicationContext.isEmpty {
            applyIncomingPayload(session.receivedApplicationContext)
        }
        if session.isReachable {
            session.sendMessage([PayloadKey.action: "requestSync"], replyHandler: nil) { error in
                BBLogger.warning(.app, "WatchPairingSync: requestSync failed: \(error)")
            }
        }
        #endif
    }

    private func applyIncomingPayload(_ payload: [String: Any]) {
        guard let action = payload[PayloadKey.action] as? String else { return }

        switch action {
        case "syncServers":
            let entries = (payload[PayloadKey.servers] as? [[String: Any]]) ?? []
            var incomingURLs = Set<String>()
            for entry in entries {
                guard let serverURL = entry[PayloadKey.serverURL] as? String,
                      let deviceIdStr = entry[PayloadKey.deviceId] as? String,
                      let deviceId = UUID(uuidString: deviceIdStr),
                      let deviceToken = entry[PayloadKey.deviceToken] as? String,
                      let liveActivityKey = entry[PayloadKey.liveActivityKey] as? String else {
                    continue
                }
                let normalized = SelfHostedConfig.normalizeURL(serverURL)
                incomingURLs.insert(normalized)
                do {
                    try SelfHostedConfig.savePairing(
                        serverURL: normalized,
                        deviceId: deviceId,
                        deviceToken: deviceToken,
                        liveActivityEncryptionKey: liveActivityKey,
                        serverVersion: entry[PayloadKey.serverVersion] as? String
                    )
                } catch {
                    BBLogger.error(.app, "WatchPairingSync: failed saving Watch pairing for \(normalized): \(error)")
                }
            }
            for existing in SelfHostedConfig.pairedServerURLs where !incomingURLs.contains(existing) {
                SelfHostedConfig.clearPairing(for: existing)
            }
            let syncedURLs = Array(incomingURLs)
            Task {
                for url in syncedURLs {
                    await SelfHostedClient.syncCachedWidgetToken(to: url, platform: "watchos")
                }
            }
            invalidateWatchAccountsAndReload()
            BBLogger.info(.app, "WatchPairingSync: synced \(incomingURLs.count) self-hosted server(s) to Apple Watch")

        case "pair":
            // Legacy single-server payload compatibility
            guard let serverURL = payload[PayloadKey.serverURL] as? String,
                  let deviceIdStr = payload[PayloadKey.deviceId] as? String,
                  let deviceId = UUID(uuidString: deviceIdStr),
                  let deviceToken = payload[PayloadKey.deviceToken] as? String,
                  let liveActivityKey = payload[PayloadKey.liveActivityKey] as? String else {
                return
            }
            try? SelfHostedConfig.savePairing(
                serverURL: serverURL,
                deviceId: deviceId,
                deviceToken: deviceToken,
                liveActivityEncryptionKey: liveActivityKey,
                serverVersion: payload[PayloadKey.serverVersion] as? String
            )
            invalidateWatchAccountsAndReload()

        case "unpair":
            SelfHostedConfig.clearAllPairings()
            invalidateWatchAccountsAndReload()

        default:
            break
        }
    }

    private func invalidateWatchAccountsAndReload() {
        if let container = appModelContainer {
            let context = container.mainContext
            if let accounts = try? context.fetch(FetchDescriptor<BBAccount>()) {
                for account in accounts {
                    account.invalidateCachedClient()
                }
            }
        }
        WidgetCenter.shared.reloadAllTimelines()
        NotificationCenter.default.post(name: .selfHostedConfigChanged, object: nil)
    }
    #endif
}

#if canImport(WatchConnectivity)
extension WatchPairingSync: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if let error {
            BBLogger.error(.app, "WatchPairingSync: WCSession activation error: \(error)")
            return
        }
        guard activationState == .activated else { return }
        #if os(watchOS)
        let context = session.receivedApplicationContext
        let isReachable = session.isReachable
        Task { @MainActor in
            if !context.isEmpty {
                self.applyIncomingPayload(context)
            }
            if !SelfHostedConfig.hasAnyPairedServer && isReachable {
                self.requestSyncFromPhone()
            }
        }
        #elseif os(iOS)
        Task { @MainActor in
            if SelfHostedConfig.hasAnyPairedServer {
                _ = await self.syncToWatch(force: false)
            }
        }
        #endif
    }

    #if os(iOS)
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            if SelfHostedConfig.hasAnyPairedServer {
                _ = await self.syncToWatch(force: false)
            }
        }
    }
    #endif

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        #if os(watchOS)
        nonisolated(unsafe) let payload = applicationContext
        Task { @MainActor in
            self.applyIncomingPayload(payload)
        }
        #endif
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        nonisolated(unsafe) let payload = message
        #if os(watchOS)
        Task { @MainActor in
            self.applyIncomingPayload(payload)
        }
        #elseif os(iOS)
        if (payload[PayloadKey.action] as? String) == "requestSync" {
            Task { @MainActor in
                _ = await self.syncToWatch(force: true)
            }
        }
        #endif
    }
}
#endif
