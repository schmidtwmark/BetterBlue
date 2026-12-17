//
//  WatchPairingSync.swift
//  BetterBlue
//
//  Automatic iPhone <-> Apple Watch self-hosted server pairing over
//  WatchConnectivity. The iPhone mints a dedicated, independently revocable
//  Bearer token for the Watch (via POST /v1/invites + POST /v1/pair) and
//  delivers it over WCSession applicationContext so the Watch pairs with zero
//  typing, works even if the Watch was asleep during iPhone pairing, and
//  automatically unpairs if the iPhone disconnects.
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

    /// Mints a dedicated Apple Watch token (when paired) or sends an unpair
    /// signal (when disconnected) over WatchConnectivity.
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

        if SelfHostedConfig.isConfigured {
            let serverURL = SelfHostedConfig.serverURL
            if !force,
               SelfHostedConfig.pairedWatchServerURL == serverURL,
               SelfHostedConfig.pairedWatchDeviceId != nil {
                return nil
            }

            do {
                if let oldWatchId = SelfHostedConfig.pairedWatchDeviceId {
                    try? await SelfHostedClient.revokeDevice(id: oldWatchId)
                }

                let invite = try await SelfHostedClient.createInvite()
                let watchPair = try await SelfHostedClient.pairSecondaryDevice(
                    serverURL: serverURL,
                    token: invite.inviteToken,
                    deviceName: "Apple Watch",
                    platform: "watchOS"
                )

                SelfHostedConfig.pairedWatchDeviceId = watchPair.deviceId
                SelfHostedConfig.pairedWatchServerURL = serverURL

                let payload: [String: Any] = [
                    PayloadKey.action: "pair",
                    PayloadKey.serverURL: serverURL,
                    PayloadKey.deviceId: watchPair.deviceId.uuidString,
                    PayloadKey.deviceToken: watchPair.deviceToken,
                    PayloadKey.liveActivityKey: watchPair.liveActivityEncryptionKey,
                    PayloadKey.serverVersion: watchPair.serverVersion,
                    PayloadKey.updatedAt: Date().timeIntervalSince1970
                ]
                try session.updateApplicationContext(payload)
                if session.isReachable {
                    session.sendMessage(payload, replyHandler: nil) { error in
                        BBLogger.warning(.app, "WatchPairingSync: live sendMessage failed (context queued): \(error)")
                    }
                }
                BBLogger.info(.app, "WatchPairingSync: synced dedicated token \(watchPair.deviceId.uuidString.prefix(8)) to Apple Watch")
                return "Synced self-hosted server to Apple Watch."
            } catch {
                BBLogger.error(.app, "WatchPairingSync: failed syncing to Apple Watch: \(error)")
                return nil
            }
        } else {
            let payload: [String: Any] = [
                PayloadKey.action: "unpair",
                PayloadKey.updatedAt: Date().timeIntervalSince1970
            ]
            try? session.updateApplicationContext(payload)
            if session.isReachable {
                session.sendMessage(payload, replyHandler: nil, errorHandler: nil)
            }
            BBLogger.info(.app, "WatchPairingSync: sent unpair signal to Apple Watch")
            return nil
        }
        #else
        return nil
        #endif
    }
    #endif

    #if os(watchOS)
    /// Asks the paired iPhone to push its current self-hosted pairing state.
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
        case "pair":
            guard let serverURL = payload[PayloadKey.serverURL] as? String,
                  let deviceIdStr = payload[PayloadKey.deviceId] as? String,
                  let deviceId = UUID(uuidString: deviceIdStr),
                  let deviceToken = payload[PayloadKey.deviceToken] as? String,
                  let liveActivityKey = payload[PayloadKey.liveActivityKey] as? String else {
                BBLogger.warning(.app, "WatchPairingSync: received incomplete pair payload")
                return
            }
            let serverVersion = payload[PayloadKey.serverVersion] as? String
            do {
                try SelfHostedConfig.savePairing(
                    serverURL: serverURL,
                    deviceId: deviceId,
                    deviceToken: deviceToken,
                    liveActivityEncryptionKey: liveActivityKey,
                    serverVersion: serverVersion
                )
                invalidateWatchAccountsAndReload()
                BBLogger.info(.app, "WatchPairingSync: paired Apple Watch with \(serverURL)")
            } catch {
                BBLogger.error(.app, "WatchPairingSync: failed saving Watch pairing: \(error)")
            }

        case "unpair":
            SelfHostedConfig.clearPairing()
            invalidateWatchAccountsAndReload()
            BBLogger.info(.app, "WatchPairingSync: unpaired Apple Watch")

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
            if !SelfHostedConfig.isConfigured && isReachable {
                self.requestSyncFromPhone()
            }
        }
        #elseif os(iOS)
        Task { @MainActor in
            if SelfHostedConfig.isConfigured {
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
            if SelfHostedConfig.isConfigured {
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
