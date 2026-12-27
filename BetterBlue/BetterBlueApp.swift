//
//  BetterBlueApp.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 6/12/25.
//

import AppIntents
import BetterBlueKit
import CloudKit
import SwiftData
import SwiftUI
import UserNotifications

extension Notification.Name {
    static let fakeAccountConfigurationChanged = Notification.Name("FakeAccountConfigurationChanged")
    static let selectVehicle = Notification.Name("SelectVehicle")
    static let openSelfHostedPairing = Notification.Name("OpenSelfHostedPairing")
}

@main
struct BetterBlueApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    /// Holds the result of the container init — either the actual
    /// `ModelContainer` (success path) or a `String` describing why
    /// we couldn't build one. Replaces a `fatalError` that was
    /// observed crashing real TestFlight users one second after
    /// launch when `createSharedModelContainer()` happened to throw
    /// (transient iCloud availability, App Group container not
    /// ready yet, SQLite migration in progress, …). Crashing in
    /// that situation guaranteed every subsequent launch would
    /// crash too until the underlying condition cleared — bad UX
    /// when a polite error screen lets the user retry.
    enum ContainerResult {
        case ready(ModelContainer)
        case failed(String)
    }

    let containerResult: ContainerResult = {
        // Configure BetterBlueKit to use OSLog via AppLogger
        BBLogger.sink = OSLogSink.shared

        // Spin up the CloudKit sync monitor synchronously BEFORE creating the
        // container so we catch the initial `setup` event(s) that fire as
        // SwiftData wires up its NSPersistentCloudKitContainer.
        MainActor.assumeIsolated { _ = CloudKitSyncMonitor.shared }

        do {
            let container = try createSharedModelContainer()
            appModelContainer = container

            // Configure the HTTP log sink manager with auto-detected device type
            let deviceType = HTTPLogSinkManager.detectMainAppDeviceType()
            HTTPLogSinkManager.shared.configure(with: container, deviceType: deviceType)

            // Order matters: purge zombie vehicles first so their cascaded
            // presets are removed, then drop duplicate accounts (their cars
            // and presets cascade with them), then collapse duplicate VINs
            // (which only considers vehicles that still have an account),
            // *then* sweep up any presets still left dangling (which can
            // happen independently via an interrupted delete on an earlier
            // schema).
            cleanupOrphanedVehicles(container: container)
            cleanupDuplicateAccounts(container: container)
            cleanupDuplicateVehicles(container: container)
            cleanupOrphanedClimatePresets(container: container)

            return .ready(container)
        } catch {
            BBLogger.error(.app, "Failed to create ModelContainer: \(error)")
            return .failed(error.localizedDescription)
        }
    }()

    var body: some Scene {
        WindowGroup {
            switch containerResult {
            case .ready(let container):
                #if DEBUG && canImport(ActivityKit)
                if let telemetryView = ProcessInfo.processInfo.environment["SIM_TELEMETRY_VIEW"] {
                    TelemetryPreviewHostView(screen: telemetryView)
                        .modelContainer(container)
                } else if let serverUpdateScreen = ProcessInfo.processInfo.environment["SIM_SERVER_UPDATE_SCREEN"] {
                    ServerUpdatePreviewHostView(screen: serverUpdateScreen)
                        .modelContainer(container)
                } else if ProcessInfo.processInfo.environment["SIM_LIVE_ACTIVITY"] == "gallery" {
                    NavigationStack {
                        LiveActivityGalleryPreviewView()
                    }
                } else if ProcessInfo.processInfo.environment["SIM_LIVE_ACTIVITY"] == "charging-gallery" {
                    NavigationStack {
                        LiveActivityChargingGalleryPreviewView()
                    }
                } else {
                    MainView()
                        .onOpenURL { url in
                            handleDeepLink(url)
                        }
                        .task {
                            let env = ProcessInfo.processInfo.environment
                            if let redact = env["SIM_REDACT_MAP"] {
                                AppSettings.shared.redactMapForScreenshots = (redact == "1" || redact == "true")
                                let ctx = container.mainContext
                                let existingAccounts = (try? ctx.fetch(FetchDescriptor<BBAccount>())) ?? []
                                let account: BBAccount
                                if let first = existingAccounts.first {
                                    account = first
                                } else {
                                    let created = BBAccount(
                                        username: "demo@betterblue.test",
                                        password: "demo",
                                        refreshToken: "",
                                        pin: "1234",
                                        brand: .fake,
                                        region: .usa
                                    )
                                    ctx.insert(created)
                                    account = created
                                }
                                let existingVehicles = (try? ctx.fetch(FetchDescriptor<BBVehicle>())) ?? []
                                if existingVehicles.isEmpty {
                                    let sample = Vehicle(
                                        vin: "KM8KR4AE8PU000001",
                                        regId: "REG000001",
                                        model: "2023 IONIQ 5",
                                        accountId: account.id,
                                        fuelType: .electric,
                                        generation: 2,
                                        odometer: Distance(length: 21605, units: .miles)
                                    )
                                    let bbVehicle = BBVehicle(from: sample)
                                    bbVehicle.account = account
                                    bbVehicle.customName = "IONIQ 5"
                                    bbVehicle.updateStatus(with: VehicleStatus(
                                        vin: sample.vin,
                                        gasRange: nil,
                                        evStatus: VehicleStatus.EVStatus(
                                            charging: false,
                                            chargeSpeed: 0,
                                            evRange: VehicleStatus.FuelRange(
                                                range: Distance(length: 238, units: .miles),
                                                percentage: 78
                                            ),
                                            plugType: .unplugged,
                                            chargeTime: .seconds(0),
                                            targetSocAC: 90,
                                            targetSocDC: 80
                                        ),
                                        location: VehicleStatus.Location(latitude: 37.7749, longitude: -122.4194),
                                        lockStatus: .locked,
                                        climateStatus: VehicleStatus.ClimateStatus(
                                            defrostOn: false,
                                            airControlOn: false,
                                            steeringWheelHeatingOn: false,
                                            temperature: Temperature(value: 72, units: .fahrenheit)
                                        ),
                                        odometer: Distance(length: 21605, units: .miles),
                                        syncDate: Date()
                                    ))
                                    ctx.insert(bbVehicle)
                                }
                                if let driving = env["SIM_DRIVING"] {
                                    let isDriving = (driving == "1" || driving == "true")
                                    let applyDriving = {
                                        let allVehicles = (try? ctx.fetch(FetchDescriptor<BBVehicle>())) ?? []
                                        for v in allVehicles {
                                            v.accessoryOn = isDriving
                                        }
                                        try? ctx.save()
                                    }
                                    applyDriving()
                                    try? await Task.sleep(for: .seconds(2.5))
                                    applyDriving()
                                }
                                try? ctx.save()
                            }
                            let args = ProcessInfo.processInfo.arguments
                            let envScenario = env["SIM_LIVE_ACTIVITY"]
                            let argScenario = args.firstIndex(of: "--sim-live-activity").flatMap {
                                $0 + 1 < args.count ? args[$0 + 1] : nil
                            }
                            if let scenario = envScenario ?? argScenario,
                               let url = URL(string: "betterblue://sim-live-activity/\(scenario)") {
                                try? await Task.sleep(for: .milliseconds(600))
                                LiveActivitySimulatorView.handleDebugURL(url)
                            }
                        }
                        .modelContainer(container)
                }
                #else
                MainView()
                    .onOpenURL { url in
                        handleDeepLink(url)
                    }
                    .modelContainer(container)
                #endif
            case .failed(let reason):
                ContainerFailureView(reason: reason)
            }
        }
    }

    private func handleDeepLink(_ url: URL) {
        guard url.scheme == "betterblue" else { return }

        #if DEBUG && canImport(ActivityKit)
        if url.host == "sim-live-activity" {
            LiveActivitySimulatorView.handleDebugURL(url)
            return
        }
        #endif

        let pathComponents = url.pathComponents.dropFirst() // Drop the leading "/"

        if url.host == "vehicle",
           let vin = pathComponents.first {
            NotificationCenter.default.post(
                name: .selectVehicle,
                object: vin,
            )
        } else if url.host == "pair",
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            let serverURL = components.queryItems?.first(where: { $0.name == "url" })?.value ?? ""
            let token = components.queryItems?.first(where: { $0.name == "token" })?.value ?? ""
            if !serverURL.isEmpty || !token.isEmpty {
                NotificationCenter.default.post(
                    name: .openSelfHostedPairing,
                    object: SelfHostedPairingPayload(serverURL: serverURL, token: token)
                )
            }
        }
    }
}

@MainActor
class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        SystemDiagnostics.shared.start()
        SyncBackgroundGuard.shared.start()
        WatchPairingSync.shared.activate()
        // Push-to-start tokens let the backend start a charging card while
        // the app isn't running (the nightly charge check).
        LiveActivityManager.shared.startObservingPushToStartTokens()

        // Register for remote notifications immediately at launch — silent
        // background pushes for Live Activity wakeups do not depend on user
        // alert/sound notification authorization (BetterBlue#138).
        application.registerForRemoteNotifications()

        // Request user-facing notification permissions asynchronously
        #if DEBUG
        let skipNotificationPrompt = ProcessInfo.processInfo.arguments.contains("--sim-live-activity")
            || ProcessInfo.processInfo.environment["SIM_LIVE_ACTIVITY"] != nil
            || ProcessInfo.processInfo.environment["SIM_REDACT_MAP"] != nil
            || ProcessInfo.processInfo.environment["SIM_TELEMETRY_VIEW"] != nil
            || ProcessInfo.processInfo.environment["SIM_SERVER_UPDATE_SCREEN"] != nil
        #else
        let skipNotificationPrompt = false
        #endif
        if !skipNotificationPrompt {
            Task {
                let notificationCenter = UNUserNotificationCenter.current()
                let granted = try? await notificationCenter.requestAuthorization(options: [.alert, .sound, .badge])
                AppLogger.push.info("AppDelegate: Notification permissions granted: \(granted ?? false)")
            }
        }

        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let tokenString = deviceToken.map { String(format: "%02x", $0) }.joined()
        AppLogger.push.info("Received device token: \(tokenString.prefix(20), privacy: .public)...")
        LiveActivityManager.shared.setDeviceToken(tokenString)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AppLogger.push.error("Failed to register for remote notifications: \(error)")
    }

    // Handle background push notifications for Live Activity wakeup
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        AppLogger.push.info("Received remote notification: \(userInfo, privacy: .public)")
        // Taken here, synchronously, where background time is still
        // guaranteed. Pushes are when the app runs in the background, and
        // CloudKit writes to the App Group store for a while after each
        // one; a write still under way when the app is suspended gets it
        // killed (0xdead10cc). Keep the app awake until it's done, within
        // the ~30 s a push allows.
        let backgroundTask = BackgroundTask(name: "BetterBlue.push")
        let deadline = ContinuousClock.now + .seconds(25)

        if userInfo["liveActivityWakeup"] != nil {
            AppLogger.push.info("Processing Live Activity wakeup push")
            runPushWork(deadline: deadline, backgroundTask: backgroundTask, completionHandler: completionHandler) {
                await LiveActivityManager.shared.handleWakeupPush()
                await CloudKitSyncMonitor.shared.waitUntilIdle(deadline: deadline)
            }
        } else if userInfo["nightlyChargeCheck"] != nil {
            AppLogger.push.info("Processing nightly charge check push")
            runPushWork(deadline: deadline, backgroundTask: backgroundTask, completionHandler: completionHandler) {
                await LiveActivityManager.shared.handleNightlyCheckPush()
                await CloudKitSyncMonitor.shared.waitUntilIdle(deadline: deadline)
            }
        } else if CKNotification(fromRemoteNotificationDictionary: userInfo) != nil {
            runPushWork(deadline: deadline, backgroundTask: backgroundTask, completionHandler: completionHandler) {
                await CloudKitSyncMonitor.shared.waitForImport(deadline: deadline)
            }
        } else {
            completionHandler(.noData)
            backgroundTask.end()
        }
    }

    private func runPushWork(
        deadline: ContinuousClock.Instant,
        backgroundTask: BackgroundTask,
        completionHandler: @escaping (UIBackgroundFetchResult) -> Void,
        work: @escaping @MainActor () async -> Void
    ) {
        let workTask = Task { @MainActor in
            await work()
        }
        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(until: deadline, clock: .continuous)
            workTask.cancel()
        }
        Task { @MainActor in
            await workTask.value
            timeoutTask.cancel()
            completionHandler(.newData)
            backgroundTask.end()
        }
    }

    // Allow notifications to show when app is in foreground
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // Handle notification tap - navigate to vehicle if VIN provided.
        // Project the Sendable bits out before crossing the actor
        // boundary — `UNNotificationResponse` itself isn't Sendable.
        if let vin = response.notification.request.content.userInfo["vin"] as? String {
            let notificationId = response.notification.request.identifier
            Task { @MainActor in
                BBLogger.info(.app, "[SVI] push-notification tap posting .selectVehicle vin=\(vin) (notificationId=\(notificationId))")
                NotificationCenter.default.post(name: .selectVehicle, object: vin)
            }
        }
        completionHandler()
    }
}

/// A `UIApplication` background task: asks for background time on
/// creation and gives it back on `end()` — or when the time runs out,
/// which iOS requires to happen right away. Safe to end more than once.
@MainActor
final class BackgroundTask {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    /// False once ended, expired, or if iOS refused the task.
    var isActive: Bool { identifier != .invalid }

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// Keeps the app awake while CloudKit sync writes to the App Group
/// store, whatever set the sync off. The push handler and
/// `MainView.finishStoreWorkBeforeSuspension` each cover one way the app
/// comes to be running in the background; sync also runs when iOS
/// decides to start Core Data's own scheduled activity, with no call
/// into the app at all. A store write still under way at suspension gets
/// the app killed (0xdead10cc), so hold a background task for as long as
/// a sync event is in flight. iOS caps how long that can be: a sync that
/// outlasts the task (a new device's first import) is still exposed.
@MainActor
final class SyncBackgroundGuard {
    static let shared = SyncBackgroundGuard()

    private var task: BackgroundTask?
    private var release: Task<Void, Never>?
    /// How long to hold on after sync goes idle. Imports and the exports
    /// they set off run back to back; this bridges the gaps.
    private static let idleGrace: Duration = .seconds(1)

    func start() {
        CloudKitSyncMonitor.shared.onSyncActivity = { [weak self] inFlight in
            self?.syncActivityChanged(inFlight: inFlight)
        }
    }

    private func syncActivityChanged(inFlight: Bool) {
        release?.cancel()
        release = nil
        if inFlight {
            // A task iOS already expired is no use: take a new one.
            if task?.isActive != true {
                task = BackgroundTask(name: "BetterBlue.cloudKitSync")
            }
        } else {
            release = Task { [weak self] in
                try? await Task.sleep(for: Self.idleGrace)
                guard !Task.isCancelled else { return }
                self?.task?.end()
                self?.task = nil
            }
        }
    }
}

/// Shown when `createSharedModelContainer()` throws at launch.
/// Used to be a `fatalError`, which guaranteed the app would
/// crash one second after launch every time until the underlying
/// condition cleared. A polite error screen with a retry button
/// is a much better failure mode — the user can at least kill +
/// relaunch the app explicitly once they fix whatever was wrong
/// (e.g. signed back into iCloud), and the bug report sent in
/// from this screen is more actionable than a SIGTRAP.
struct ContainerFailureView: View {
    let reason: String

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.icloud.fill")
                .font(.system(size: 56))
                .foregroundStyle(.orange)
            Text("Couldn't Load Your Data")
                .font(.title2)
                .fontWeight(.semibold)
            Text("BetterBlue couldn't open its local data store. This usually clears up after signing back into iCloud or restarting the device.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            // Surface the raw error so the user can include it in a
            // bug report. Read-only, selectable, monospaced so we
            // recognize it instantly when it lands in our inbox.
            ScrollView {
                Text(reason)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
            .padding(12)
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 12))

            Button {
                exit(0)
            } label: {
                Text("Quit")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(24)
    }
}

#if DEBUG
private struct ServerUpdatePreviewHostView: View {
    let screen: String
    @Environment(\.modelContext) private var modelContext
    @State private var seededAccount: BBAccount?

    private static let previewServerURL = "https://betterblue.tailnet.ts.net"

    var body: some View {
        Group {
            if let account = seededAccount {
                switch screen {
                case "settings":
                    SettingsView()
                case "account":
                    NavigationStack {
                        AccountInfoView(account: account)
                    }
                case "server", "server-uptodate":
                    NavigationStack {
                        SelfHostedServerView(account: account)
                    }
                default:
                    MainView()
                }
            } else {
                Color.clear
            }
        }
        .onAppear {
            guard seededAccount == nil else { return }
            seedPreviewState()
        }
    }

    private func seedPreviewState() {
        let previewURL = Self.previewServerURL
        let key = Data(repeating: 0x42, count: 32).base64EncodedString()
        let previewVersion = screen == "server-uptodate" ? SelfHostedConfig.bundledLatestServerVersion : "1.0.0"
        try? SelfHostedConfig.savePairing(
            serverURL: previewURL,
            deviceId: UUID(),
            deviceToken: "preview-token",
            liveActivityEncryptionKey: key,
            serverVersion: previewVersion
        )
        // Clear any dismissal for the preview server
        UserDefaults(suiteName: AppIdentifiers.appGroup)?.removeObject(forKey: "SelfHostedServer.dismissedUpdateBanners")
        AppSettings.shared.redactMapForScreenshots = true

        let existingAccounts = (try? modelContext.fetch(FetchDescriptor<BBAccount>())) ?? []
        let account: BBAccount
        if let first = existingAccounts.first {
            account = first
            account.brand = Brand.hyundai.rawValue
            account.selfHostedServerURL = previewURL
        } else {
            let created = BBAccount(
                username: "mark@betterblue.app",
                password: "demo",
                refreshToken: "",
                pin: "1234",
                brand: .hyundai,
                region: .usa
            )
            created.selfHostedServerURL = previewURL
            modelContext.insert(created)
            account = created
        }

        let existingVehicles = (try? modelContext.fetch(FetchDescriptor<BBVehicle>())) ?? []
        if existingVehicles.isEmpty {
            let sample = Vehicle(
                vin: "KM8KR4AE8PU000001",
                regId: "REG000001",
                model: "2023 IONIQ 5",
                accountId: account.id,
                fuelType: .electric,
                generation: 2,
                odometer: Distance(length: 21605, units: .miles)
            )
            let bbVehicle = BBVehicle(from: sample)
            bbVehicle.account = account
            bbVehicle.customName = "IONIQ 5"
            bbVehicle.updateStatus(with: VehicleStatus(
                vin: sample.vin,
                gasRange: nil,
                evStatus: VehicleStatus.EVStatus(
                    charging: false,
                    chargeSpeed: 0,
                    evRange: VehicleStatus.FuelRange(
                        range: Distance(length: 238, units: .miles),
                        percentage: 78
                    ),
                    plugType: .unplugged,
                    chargeTime: .seconds(0),
                    targetSocAC: 90,
                    targetSocDC: 80
                ),
                location: VehicleStatus.Location(latitude: 37.7749, longitude: -122.4194),
                lockStatus: .locked,
                climateStatus: VehicleStatus.ClimateStatus(
                    defrostOn: false,
                    airControlOn: false,
                    steeringWheelHeatingOn: false,
                    temperature: Temperature(value: 72, units: .fahrenheit)
                ),
                odometer: Distance(length: 21605, units: .miles),
                syncDate: Date()
            ))
            modelContext.insert(bbVehicle)
        }
        try? modelContext.save()
        seededAccount = account
    }
}
#endif

