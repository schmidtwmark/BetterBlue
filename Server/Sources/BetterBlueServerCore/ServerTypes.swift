import BetterBlueKit
import Foundation

// MARK: - Health & Pairing DTOs

public struct ServerHealthResponse: Codable, Sendable, Equatable {
    public let status: String
    public let version: String
    public let uptimeSeconds: Int
    public let pairedDevices: Int
    public let accountsCount: Int

    public init(
        status: String = "ok",
        version: String = ServerConfig.serverVersion,
        uptimeSeconds: Int,
        pairedDevices: Int,
        accountsCount: Int
    ) {
        self.status = status
        self.version = version
        self.uptimeSeconds = uptimeSeconds
        self.pairedDevices = pairedDevices
        self.accountsCount = accountsCount
    }
}

public struct PairRequest: Codable, Sendable {
    public let token: String
    public let deviceName: String?
    public let platform: String?

    public init(token: String, deviceName: String? = nil, platform: String? = nil) {
        self.token = token
        self.deviceName = deviceName
        self.platform = platform
    }
}

public struct PairResponse: Codable, Sendable {
    public let deviceId: UUID
    public let deviceToken: String
    public let liveActivityEncryptionKey: String
    public let accounts: [AccountSummary]
    public let serverVersion: String

    public init(
        deviceId: UUID,
        deviceToken: String,
        liveActivityEncryptionKey: String,
        accounts: [AccountSummary],
        serverVersion: String = ServerConfig.serverVersion
    ) {
        self.deviceId = deviceId
        self.deviceToken = deviceToken
        self.liveActivityEncryptionKey = liveActivityEncryptionKey
        self.accounts = accounts
        self.serverVersion = serverVersion
    }
}

public struct CreateInviteResponse: Codable, Sendable {
    public let inviteToken: String
    public let expiresAt: Date
    public let pairingURI: String?

    public init(inviteToken: String, expiresAt: Date, pairingURI: String?) {
        self.inviteToken = inviteToken
        self.expiresAt = expiresAt
        self.pairingURI = pairingURI
    }
}

public struct PairedDeviceSummary: Codable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let platform: String
    public let createdAt: Date
    public let lastSeenAt: Date?

    public init(id: UUID, name: String, platform: String, createdAt: Date, lastSeenAt: Date?) {
        self.id = id
        self.name = name
        self.platform = platform
        self.createdAt = createdAt
        self.lastSeenAt = lastSeenAt
    }
}

// MARK: - Accounts & MFA DTOs

public struct AccountCredentialsPayload: Codable, Sendable {
    public var password: String
    public var pin: String
    public var deviceId: String?
    public var rememberMeToken: String?
    public var authToken: AuthToken?

    public init(
        password: String,
        pin: String,
        deviceId: String? = nil,
        rememberMeToken: String? = nil,
        authToken: AuthToken? = nil
    ) {
        self.password = password
        self.pin = pin
        self.deviceId = deviceId
        self.rememberMeToken = rememberMeToken
        self.authToken = authToken
    }
}

public struct StoredAccountRecord: Sendable {
    public let id: UUID
    public let brand: Brand
    public let region: Region
    public let username: String
    public let displayName: String?
    public var credentials: AccountCredentialsPayload
    public let createdAt: Date
    public let updatedAt: Date
}

public struct AccountUpsertRequest: Codable, Sendable {
    public let id: UUID?
    public let brand: Brand
    public let region: Region
    public let username: String
    public let password: String
    public let pin: String
    public let displayName: String?
    public let deviceId: String?
    public let rememberMeToken: String?

    public init(
        id: UUID? = nil,
        brand: Brand,
        region: Region,
        username: String,
        password: String,
        pin: String = "",
        displayName: String? = nil,
        deviceId: String? = nil,
        rememberMeToken: String? = nil
    ) {
        self.id = id
        self.brand = brand
        self.region = region
        self.username = username
        self.password = password
        self.pin = pin
        self.displayName = displayName
        self.deviceId = deviceId
        self.rememberMeToken = rememberMeToken
    }
}

/// Public account summary returned to paired devices (never exposes password/pin/tokens).
public struct AccountSummary: Codable, Sendable, Equatable {
    public let id: UUID
    public let brand: Brand
    public let region: Region
    public let username: String
    public let displayName: String?
    public let hasValidSession: Bool
    public let vehicleCount: Int
    public let optionalFeatures: [OptionalAPIFeature]
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: UUID,
        brand: Brand,
        region: Region,
        username: String,
        displayName: String?,
        hasValidSession: Bool,
        vehicleCount: Int,
        optionalFeatures: [OptionalAPIFeature],
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.brand = brand
        self.region = region
        self.username = username
        self.displayName = displayName
        self.hasValidSession = hasValidSession
        self.vehicleCount = vehicleCount
        self.optionalFeatures = optionalFeatures
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct MFASendRequest: Codable, Sendable {
    public let xid: String
    public let otpKey: String
    public let method: String // "email" | "sms"

    public init(xid: String, otpKey: String, method: String) {
        self.xid = xid
        self.otpKey = otpKey
        self.method = method
    }
}

public struct MFAVerifyRequest: Codable, Sendable {
    public let xid: String
    public let otpKey: String
    public let code: String

    public init(xid: String, otpKey: String, code: String) {
        self.xid = xid
        self.otpKey = otpKey
        self.code = code
    }
}

public struct MFAVerifyResponse: Codable, Sendable, Equatable {
    public let rememberMeToken: String
    public let sid: String

    public init(rememberMeToken: String, sid: String) {
        self.rememberMeToken = rememberMeToken
        self.sid = sid
    }
}

public struct MFACompleteRequest: Codable, Sendable {
    public let sid: String
    public let rememberMeToken: String

    public init(sid: String, rememberMeToken: String) {
        self.sid = sid
        self.rememberMeToken = rememberMeToken
    }
}

// MARK: - Vehicle, Command, Trip, and Surround-View DTOs

public struct VehicleSummaryDTO: Codable, Sendable {
    public let accountId: UUID
    public let vehicle: Vehicle
    public let displayName: String?
    public let chargingColorName: String?
    public let startClimateColorName: String?
    public let cachedStatus: VehicleStatus?
    public let cachedStatusAt: Date?

    public init(
        accountId: UUID,
        vehicle: Vehicle,
        displayName: String? = nil,
        chargingColorName: String? = nil,
        startClimateColorName: String? = nil,
        cachedStatus: VehicleStatus? = nil,
        cachedStatusAt: Date? = nil
    ) {
        self.accountId = accountId
        self.vehicle = vehicle
        self.displayName = displayName
        self.chargingColorName = chargingColorName
        self.startClimateColorName = startClimateColorName
        self.cachedStatus = cachedStatus
        self.cachedStatusAt = cachedStatusAt
    }
}

public struct VehicleCommandDTO: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable {
        case lock
        case unlock
        case startClimate
        case stopClimate
        case startCharge
        case stopCharge
        case setTargetSOC
        case setChargingSchedule
    }

    public let action: Action
    public let climateOptions: ClimateOptions?
    public let acLevel: Int?
    public let dcLevel: Int?
    public let offPeakWindow: ChargingSchedule.OffPeakWindow?

    public init(
        action: Action,
        climateOptions: ClimateOptions? = nil,
        acLevel: Int? = nil,
        dcLevel: Int? = nil,
        offPeakWindow: ChargingSchedule.OffPeakWindow? = nil
    ) {
        self.action = action
        self.climateOptions = climateOptions
        self.acLevel = acLevel
        self.dcLevel = dcLevel
        self.offPeakWindow = offPeakWindow
    }

    public func toVehicleCommand() throws -> VehicleCommand {
        switch action {
        case .lock:
            return .lock
        case .unlock:
            return .unlock
        case .startClimate:
            return .startClimate(climateOptions ?? ClimateOptions())
        case .stopClimate:
            return .stopClimate
        case .startCharge:
            return .startCharge
        case .stopCharge:
            return .stopCharge
        case .setTargetSOC:
            guard let ac = acLevel, let dc = dcLevel else {
                throw APIError(message: "setTargetSOC requires acLevel and dcLevel", apiName: "BetterBlueServer")
            }
            return .setTargetSOC(acLevel: ac, dcLevel: dc)
        case .setChargingSchedule:
            guard let window = offPeakWindow else {
                throw APIError(message: "setChargingSchedule requires offPeakWindow", apiName: "BetterBlueServer")
            }
            return .setChargingSchedule(window)
        }
    }
}

public struct CommandExecutionResponse: Codable, Sendable {
    public let success: Bool
    public let status: VehicleStatus?

    public init(success: Bool = true, status: VehicleStatus? = nil) {
        self.success = success
        self.status = status
    }
}

public struct SurroundViewCaptureDTO: Codable, Sendable {
    public let vin: String
    public let capturedAt: Date?
    public let location: VehicleStatus.Location?
    public let heading: Int?
    public let doorOpen: VehicleStatus.DoorStatus?
    public let trunkOpen: Bool?
    public let sideMirrorOpen: Bool?
    public let framesBase64: [String]
    public let tiles: [SurroundViewTile]
    public let providerID: String?

    public init(from capture: SurroundViewCapture) {
        self.vin = capture.vin
        self.capturedAt = capture.capturedAt
        self.location = capture.location
        self.heading = capture.heading
        self.doorOpen = capture.doorOpen
        self.trunkOpen = capture.trunkOpen
        self.sideMirrorOpen = capture.sideMirrorOpen
        self.framesBase64 = capture.frames.map { $0.base64EncodedString() }
        self.tiles = capture.tiles
        self.providerID = capture.providerID
    }

    public func toModel() -> SurroundViewCapture {
        SurroundViewCapture(
            vin: vin,
            capturedAt: capturedAt,
            location: location,
            heading: heading,
            doorOpen: doorOpen,
            trunkOpen: trunkOpen,
            sideMirrorOpen: sideMirrorOpen,
            frames: framesBase64.compactMap { Data(base64Encoded: $0) },
            tiles: tiles,
            providerID: providerID
        )
    }
}

// MARK: - Live Activity Registration & Delayed Job DTOs

public struct LiveActivityTokenRegisterRequest: Codable, Sendable {
    public let vin: String
    public let activityType: String
    public let pushToken: String?
    public let pushToStartToken: String?
    public let vehicleName: String?
    public let chargingColorName: String?
    public let climatePresetName: String?
    public let climatePresetIcon: String?
    /// Optional in-flight command for the server to confirm via live vehicle polling
    /// ("lock" | "unlock" | "startCharge" | "stopCharge" | "startClimate" | "stopClimate").
    public let pendingCommand: String?
    /// Preexisting Live Activity type ("charging" | "climate" | "debug") when the command
    /// was overlaid onto an already-running card so the server restores it after confirmation.
    public let restoreActivityType: String?

    public init(
        vin: String,
        activityType: String,
        pushToken: String? = nil,
        pushToStartToken: String? = nil,
        vehicleName: String? = nil,
        chargingColorName: String? = nil,
        climatePresetName: String? = nil,
        climatePresetIcon: String? = nil,
        pendingCommand: String? = nil,
        restoreActivityType: String? = nil
    ) {
        self.vin = vin
        self.activityType = activityType
        self.pushToken = pushToken
        self.pushToStartToken = pushToStartToken
        self.vehicleName = vehicleName
        self.chargingColorName = chargingColorName
        self.climatePresetName = climatePresetName
        self.climatePresetIcon = climatePresetIcon
        self.pendingCommand = pendingCommand
        self.restoreActivityType = restoreActivityType
    }
}

public struct LiveActivityTokenUnregisterRequest: Codable, Sendable {
    public let pushToken: String

    public init(pushToken: String) {
        self.pushToken = pushToken
    }
}

public struct WidgetTokenRegisterRequest: Codable, Sendable {
    public let pushToken: String
    /// `"ios"` or `"watchos"`.
    public let platform: String?
    /// Optional VIN filter (empty or nil means reload for any vehicle on this server).
    public let vins: [String]?

    public init(pushToken: String, platform: String? = "ios", vins: [String]? = nil) {
        self.pushToken = pushToken
        self.platform = platform
        self.vins = vins
    }
}

public struct WidgetTokenUnregisterRequest: Codable, Sendable {
    public let pushToken: String

    public init(pushToken: String) {
        self.pushToken = pushToken
    }
}

public struct WidgetRegistration: Codable, Sendable, Equatable {
    public let pushToken: String
    public let deviceId: UUID
    public let platform: String
    public let vins: [String]
    public let updatedAt: Date

    public init(
        pushToken: String,
        deviceId: UUID,
        platform: String,
        vins: [String],
        updatedAt: Date
    ) {
        self.pushToken = pushToken
        self.deviceId = deviceId
        self.platform = platform
        self.vins = vins
        self.updatedAt = updatedAt
    }
}

public struct DelayedCommandRequest: Codable, Sendable {
    public let command: VehicleCommandDTO
    public let delaySeconds: Int
    public let skipIfAlreadyLocked: Bool?
    public let requireDoorsClosed: Bool?
    public let label: String?
    public let liveActivityPushToken: String?

    public init(
        command: VehicleCommandDTO,
        delaySeconds: Int,
        skipIfAlreadyLocked: Bool? = true,
        requireDoorsClosed: Bool? = true,
        label: String? = nil,
        liveActivityPushToken: String? = nil
    ) {
        self.command = command
        self.delaySeconds = delaySeconds
        self.skipIfAlreadyLocked = skipIfAlreadyLocked
        self.requireDoorsClosed = requireDoorsClosed
        self.label = label
        self.liveActivityPushToken = liveActivityPushToken
    }
}

public enum DelayedJobStatus: String, Codable, Sendable {
    case pending
    case executing
    case completed
    case cancelled
    case skipped
    case failed
}

public struct DelayedJobDTO: Codable, Sendable, Equatable {
    public let id: UUID
    public let vin: String
    public let accountId: UUID
    public let command: VehicleCommandDTO
    public let label: String?
    public let skipIfAlreadyLocked: Bool
    public let requireDoorsClosed: Bool
    public let status: DelayedJobStatus
    public let scheduledAt: Date
    public let executeAt: Date
    public let completedAt: Date?
    public let reason: String?
    public let liveActivityPushToken: String?

    public init(
        id: UUID,
        vin: String,
        accountId: UUID,
        command: VehicleCommandDTO,
        label: String?,
        skipIfAlreadyLocked: Bool,
        requireDoorsClosed: Bool,
        status: DelayedJobStatus,
        scheduledAt: Date,
        executeAt: Date,
        completedAt: Date?,
        reason: String?,
        liveActivityPushToken: String?
    ) {
        self.id = id
        self.vin = vin
        self.accountId = accountId
        self.command = command
        self.label = label
        self.skipIfAlreadyLocked = skipIfAlreadyLocked
        self.requireDoorsClosed = requireDoorsClosed
        self.status = status
        self.scheduledAt = scheduledAt
        self.executeAt = executeAt
        self.completedAt = completedAt
        self.reason = reason
        self.liveActivityPushToken = liveActivityPushToken
    }
}

public struct LiveActivityRegistration: Sendable {
    public let pushToken: String
    public let deviceId: UUID
    public let vin: String
    public let accountId: UUID
    public let activityType: String
    public let vehicleName: String?
    public let chargingColorName: String?
    public let climatePresetName: String?
    public let climatePresetIcon: String?
    public let startedAt: Date
    public let lastPushedAt: Date?
    public let lastPolledAt: Date?
    public let wakeupCount: Int
}

public struct ServerAPIErrorResponse: Codable, Sendable {
    public let error: String
    public let apiError: APIError?

    public init(error: String, apiError: APIError? = nil) {
        self.error = error
        self.apiError = apiError
    }
}
