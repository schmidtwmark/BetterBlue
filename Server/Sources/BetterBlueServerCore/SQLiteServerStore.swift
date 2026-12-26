import BetterBlueKit
import Crypto
import Foundation

#if canImport(SQLite3)
import SQLite3
#elseif canImport(CSQLite)
import CSQLite
#endif

public enum ServerStoreError: Error, Sendable {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)
    case notFound(String)
    case invalidInput(String)
}

private let serverSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Persistent SQLite store for `BetterBlueServer`.
/// Automaker credentials and the shared Live Activity E2EE key are encrypted
/// at rest with AES-256-GCM using `masterKey`; Bearer/bootstrap/invite tokens
/// are stored exclusively as SHA-256 hashes.
public actor SQLiteServerStore {
    private nonisolated(unsafe) var db: OpaquePointer?
    private let masterKey: SymmetricKey
    private let jsonEncoder: JSONEncoder
    private let jsonDecoder: JSONDecoder

    public init(path: String, masterKey: SymmetricKey) throws {
        self.masterKey = masterKey
        self.jsonEncoder = JSONEncoder()
        self.jsonEncoder.dateEncodingStrategy = .iso8601
        self.jsonDecoder = JSONDecoder()
        self.jsonDecoder.dateDecodingStrategy = .iso8601

        if path != ":memory:" {
            let parentDir = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(
            path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            if let handle { sqlite3_close(handle) }
            throw ServerStoreError.openFailed(msg)
        }
        self.db = handle

        try Self.exec(handle, "PRAGMA journal_mode = WAL;")
        try Self.exec(handle, "PRAGMA synchronous = NORMAL;")
        try Self.exec(handle, "PRAGMA busy_timeout = 5000;")
        try Self.exec(handle, "PRAGMA foreign_keys = ON;")

        try Self.exec(handle, """
            CREATE TABLE IF NOT EXISTS server_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS devices (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                platform TEXT NOT NULL,
                token_hash TEXT NOT NULL UNIQUE,
                push_to_start_token TEXT,
                created_at REAL NOT NULL,
                last_seen_at REAL,
                revoked_at REAL
            );

            CREATE TABLE IF NOT EXISTS invites (
                token_hash TEXT PRIMARY KEY,
                created_by_device_id TEXT NOT NULL,
                expires_at REAL NOT NULL,
                consumed_at REAL
            );

            CREATE TABLE IF NOT EXISTS accounts (
                id TEXT PRIMARY KEY,
                brand TEXT NOT NULL,
                region TEXT NOT NULL,
                username TEXT NOT NULL,
                display_name TEXT,
                credentials_enc TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS vehicles (
                vin TEXT PRIMARY KEY,
                account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                vehicle_json TEXT NOT NULL,
                display_name TEXT,
                charging_color_name TEXT,
                start_climate_color_name TEXT,
                status_json TEXT,
                status_updated_at REAL,
                last_live_poll_at REAL
            );

            CREATE TABLE IF NOT EXISTS live_activity_registrations (
                push_token TEXT PRIMARY KEY,
                device_id TEXT NOT NULL,
                vin TEXT NOT NULL,
                account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                activity_type TEXT NOT NULL,
                vehicle_name TEXT,
                charging_color_name TEXT,
                climate_preset_name TEXT,
                climate_preset_icon TEXT,
                started_at REAL NOT NULL,
                last_pushed_at REAL,
                last_polled_at REAL,
                wakeup_count INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS delayed_jobs (
                id TEXT PRIMARY KEY,
                vin TEXT NOT NULL,
                account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                command_json TEXT NOT NULL,
                label TEXT,
                skip_if_already_locked INTEGER NOT NULL DEFAULT 1,
                require_doors_closed INTEGER NOT NULL DEFAULT 1,
                status TEXT NOT NULL,
                scheduled_at REAL NOT NULL,
                execute_at REAL NOT NULL,
                completed_at REAL,
                reason TEXT,
                live_activity_push_token TEXT
            );

            CREATE TABLE IF NOT EXISTS widget_push_tokens (
                push_token TEXT PRIMARY KEY,
                device_id TEXT NOT NULL,
                platform TEXT NOT NULL,
                vins_json TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            """)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    // MARK: - Server Meta (Bootstrap Token & Live Activity Key)

    public func getMeta(_ key: String) throws -> String? {
        let stmt = try prepare("SELECT value FROM server_meta WHERE key = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnText(stmt, 0)
    }

    public func setMeta(_ key: String, value: String) throws {
        let stmt = try prepare("""
            INSERT INTO server_meta (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        bindText(stmt, 2, value)
        try stepDone(stmt)
    }

    public func getEncryptedLiveActivityKey() throws -> String? {
        guard let encrypted = try getMeta("live_activity_key_enc") else { return nil }
        return try CredentialCipher.decryptString(encrypted, key: masterKey)
    }

    public func setEncryptedLiveActivityKey(_ base64Key: String) throws {
        let encrypted = try CredentialCipher.encryptString(base64Key, key: masterKey)
        try setMeta("live_activity_key_enc", value: encrypted)
    }

    // MARK: - Devices & Invites

    public func activeDeviceCount() throws -> Int {
        let stmt = try prepare("SELECT COUNT(*) FROM devices WHERE revoked_at IS NULL;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    public func createDevice(
        id: UUID = UUID(),
        name: String,
        platform: String,
        tokenHash: String,
        now: Date = Date()
    ) throws -> PairedDeviceSummary {
        let stmt = try prepare("""
            INSERT INTO devices (id, name, platform, token_hash, created_at, last_seen_at)
            VALUES (?, ?, ?, ?, ?, ?);
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        bindText(stmt, 2, name)
        bindText(stmt, 3, platform)
        bindText(stmt, 4, tokenHash)
        sqlite3_bind_double(stmt, 5, now.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 6, now.timeIntervalSince1970)
        try stepDone(stmt)
        return PairedDeviceSummary(id: id, name: name, platform: platform, createdAt: now, lastSeenAt: now)
    }

    public func authenticateDevice(tokenHash: String, now: Date = Date()) throws -> PairedDeviceSummary? {
        let stmt = try prepare("""
            SELECT id, name, platform, created_at, last_seen_at
            FROM devices
            WHERE token_hash = ? AND revoked_at IS NULL;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, tokenHash)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let idStr = columnText(stmt, 0),
              let id = UUID(uuidString: idStr),
              let name = columnText(stmt, 1),
              let platform = columnText(stmt, 2) else {
            return nil
        }
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
        let update = try prepare("UPDATE devices SET last_seen_at = ? WHERE id = ?;")
        defer { sqlite3_finalize(update) }
        sqlite3_bind_double(update, 1, now.timeIntervalSince1970)
        bindText(update, 2, id.uuidString)
        try stepDone(update)
        return PairedDeviceSummary(id: id, name: name, platform: platform, createdAt: createdAt, lastSeenAt: now)
    }

    public func listDevices() throws -> [PairedDeviceSummary] {
        let stmt = try prepare("""
            SELECT id, name, platform, created_at, last_seen_at
            FROM devices
            WHERE revoked_at IS NULL
            ORDER BY created_at ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        var devices: [PairedDeviceSummary] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, 0),
                  let id = UUID(uuidString: idStr),
                  let name = columnText(stmt, 1),
                  let platform = columnText(stmt, 2) else { continue }
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            let lastSeenAt = columnOptionalDouble(stmt, 4).map { Date(timeIntervalSince1970: $0) }
            devices.append(PairedDeviceSummary(
                id: id, name: name, platform: platform, createdAt: createdAt, lastSeenAt: lastSeenAt
            ))
        }
        return devices
    }

    public func revokeDevice(id: UUID, now: Date = Date()) throws -> Bool {
        let stmt = try prepare("""
            UPDATE devices SET revoked_at = ?
            WHERE id = ? AND revoked_at IS NULL;
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970)
        bindText(stmt, 2, id.uuidString)
        try stepDone(stmt)
        let revoked = sqlite3_changes(db) > 0
        if revoked {
            // Best-effort cleanup: the Live Activity, push-to-start and widget list queries
            // and `consumeInvite` filter on `revoked_at` whether or not this succeeds.
            try? deleteWidgetTokens(forDeviceId: id)
            try? deleteLiveActivityState(forDeviceId: id)
        }
        return revoked
    }

    /// Drops the Live Activity tokens of a revoked device so nothing is pushed to it again.
    private func deleteLiveActivityState(forDeviceId deviceId: UUID) throws {
        // Delayed jobs carry no device id; detach the ones that target this device's
        // registered Live Activity tokens before those registrations are deleted.
        let detachJobs = try prepare("""
            UPDATE delayed_jobs SET live_activity_push_token = NULL
            WHERE status IN ('pending', 'executing')
              AND live_activity_push_token IN (
                  SELECT push_token FROM live_activity_registrations WHERE device_id = ?
              );
            """)
        defer { sqlite3_finalize(detachJobs) }
        bindText(detachJobs, 1, deviceId.uuidString)
        try stepDone(detachJobs)

        let deleteRegistrations = try prepare("DELETE FROM live_activity_registrations WHERE device_id = ?;")
        defer { sqlite3_finalize(deleteRegistrations) }
        bindText(deleteRegistrations, 1, deviceId.uuidString)
        try stepDone(deleteRegistrations)

        try clearDevicePushToStartToken(deviceId: deviceId)
    }

    public func setDevicePushToStartToken(deviceId: UUID, token: String) throws {
        let stmt = try prepare("UPDATE devices SET push_to_start_token = ? WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, token)
        bindText(stmt, 2, deviceId.uuidString)
        try stepDone(stmt)
    }

    public func clearDevicePushToStartToken(deviceId: UUID) throws {
        let stmt = try prepare("UPDATE devices SET push_to_start_token = NULL WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, deviceId.uuidString)
        try stepDone(stmt)
    }

    /// Raw stored push-to-start token for a device, regardless of revocation (cleanup checks).
    public func storedPushToStartToken(deviceId: UUID) throws -> String? {
        let stmt = try prepare("SELECT push_to_start_token FROM devices WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, deviceId.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnText(stmt, 0)
    }

    /// Raw count of stored Live Activity rows for a device, regardless of revocation (cleanup checks).
    public func storedLiveActivityCount(deviceId: UUID) throws -> Int {
        let stmt = try prepare("SELECT COUNT(*) FROM live_activity_registrations WHERE device_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, deviceId.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    public func allPushToStartTokens() throws -> [(deviceId: UUID, token: String)] {
        let stmt = try prepare("""
            SELECT id, push_to_start_token
            FROM devices
            WHERE revoked_at IS NULL AND push_to_start_token IS NOT NULL AND push_to_start_token != '';
            """)
        defer { sqlite3_finalize(stmt) }
        var out: [(UUID, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr),
               let token = columnText(stmt, 1) {
                out.append((id, token))
            }
        }
        return out
    }

    public func createInvite(tokenHash: String, createdByDeviceId: UUID, expiresAt: Date) throws {
        let stmt = try prepare("""
            INSERT INTO invites (token_hash, created_by_device_id, expires_at)
            VALUES (?, ?, ?);
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, tokenHash)
        bindText(stmt, 2, createdByDeviceId.uuidString)
        sqlite3_bind_double(stmt, 3, expiresAt.timeIntervalSince1970)
        try stepDone(stmt)
    }

    /// Atomically consumes a valid, unexpired, unconsumed invite token whose
    /// creating device has not been revoked.
    public func consumeInvite(tokenHash: String, now: Date = Date()) throws -> Bool {
        let stmt = try prepare("""
            UPDATE invites
            SET consumed_at = ?
            WHERE token_hash = ? AND consumed_at IS NULL AND expires_at > ?
              AND created_by_device_id IN (SELECT id FROM devices WHERE revoked_at IS NULL);
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970)
        bindText(stmt, 2, tokenHash)
        sqlite3_bind_double(stmt, 3, now.timeIntervalSince1970)
        try stepDone(stmt)
        return sqlite3_changes(db) > 0
    }

    // MARK: - Accounts (Encrypted Credentials at Rest)

    public func upsertAccount(_ record: StoredAccountRecord) throws {
        let encryptedCreds = try CredentialCipher.encryptJSON(record.credentials, key: masterKey)
        let stmt = try prepare("""
            INSERT INTO accounts (id, brand, region, username, display_name, credentials_enc, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                brand = excluded.brand,
                region = excluded.region,
                username = excluded.username,
                display_name = excluded.display_name,
                credentials_enc = excluded.credentials_enc,
                updated_at = excluded.updated_at;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, record.id.uuidString)
        bindText(stmt, 2, record.brand.rawValue)
        bindText(stmt, 3, record.region.rawValue)
        bindText(stmt, 4, record.username)
        bindOptionalText(stmt, 5, record.displayName)
        bindText(stmt, 6, encryptedCreds)
        sqlite3_bind_double(stmt, 7, record.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 8, record.updatedAt.timeIntervalSince1970)
        try stepDone(stmt)
    }

    public func getAccount(id: UUID) throws -> StoredAccountRecord? {
        let stmt = try prepare("""
            SELECT id, brand, region, username, display_name, credentials_enc, created_at, updated_at
            FROM accounts WHERE id = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return try readAccountRow(stmt)
    }

    public func listAccounts() throws -> [StoredAccountRecord] {
        let stmt = try prepare("""
            SELECT id, brand, region, username, display_name, credentials_enc, created_at, updated_at
            FROM accounts ORDER BY created_at ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        var accounts: [StoredAccountRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let record = try readAccountRow(stmt) {
                accounts.append(record)
            }
        }
        return accounts
    }

    public func deleteAccount(id: UUID) throws -> Bool {
        let stmt = try prepare("DELETE FROM accounts WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        try stepDone(stmt)
        return sqlite3_changes(db) > 0
    }

    public func accountCount() throws -> Int {
        let stmt = try prepare("SELECT COUNT(*) FROM accounts;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func readAccountRow(_ stmt: OpaquePointer) throws -> StoredAccountRecord? {
        guard let idStr = columnText(stmt, 0),
              let id = UUID(uuidString: idStr),
              let brandStr = columnText(stmt, 1),
              let brand = Brand(rawValue: brandStr),
              let regionStr = columnText(stmt, 2),
              let region = Region(rawValue: regionStr),
              let username = columnText(stmt, 3),
              let encryptedCreds = columnText(stmt, 5) else {
            return nil
        }
        let credentials = try CredentialCipher.decryptJSON(
            AccountCredentialsPayload.self,
            from: encryptedCreds,
            key: masterKey
        )
        return StoredAccountRecord(
            id: id,
            brand: brand,
            region: region,
            username: username,
            displayName: columnText(stmt, 4),
            credentials: credentials,
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
        )
    }

    // MARK: - Vehicles & Cached Status

    public func upsertVehicle(
        _ vehicle: Vehicle,
        accountId: UUID,
        displayName: String? = nil,
        chargingColorName: String? = nil,
        startClimateColorName: String? = nil
    ) throws {
        let vehicleData = try jsonEncoder.encode(vehicle)
        let vehicleJSON = String(decoding: vehicleData, as: UTF8.self)
        let stmt = try prepare("""
            INSERT INTO vehicles (vin, account_id, vehicle_json, display_name, charging_color_name, start_climate_color_name)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(vin) DO UPDATE SET
                account_id = excluded.account_id,
                vehicle_json = excluded.vehicle_json,
                display_name = COALESCE(excluded.display_name, vehicles.display_name),
                charging_color_name = COALESCE(excluded.charging_color_name, vehicles.charging_color_name),
                start_climate_color_name = COALESCE(excluded.start_climate_color_name, vehicles.start_climate_color_name);
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, vehicle.vin)
        bindText(stmt, 2, accountId.uuidString)
        bindText(stmt, 3, vehicleJSON)
        bindOptionalText(stmt, 4, displayName)
        bindOptionalText(stmt, 5, chargingColorName)
        bindOptionalText(stmt, 6, startClimateColorName)
        try stepDone(stmt)
    }

    public func updateVehicleStatus(
        vin: String,
        status: VehicleStatus,
        wasLivePoll: Bool,
        now: Date = Date()
    ) throws {
        let statusData = try jsonEncoder.encode(status)
        let statusJSON = String(decoding: statusData, as: UTF8.self)
        let stmt = try prepare("""
            UPDATE vehicles
            SET status_json = ?,
                status_updated_at = ?,
                last_live_poll_at = CASE WHEN ? = 1 THEN ? ELSE last_live_poll_at END
            WHERE vin = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, statusJSON)
        sqlite3_bind_double(stmt, 2, now.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 3, wasLivePoll ? 1 : 0)
        sqlite3_bind_double(stmt, 4, now.timeIntervalSince1970)
        bindText(stmt, 5, vin)
        try stepDone(stmt)
    }

    public func getVehicle(vin: String) throws -> VehicleSummaryDTO? {
        let stmt = try prepare("""
            SELECT account_id, vehicle_json, display_name, charging_color_name, start_climate_color_name, status_json, status_updated_at
            FROM vehicles WHERE vin = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, vin)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readVehicleRow(stmt)
    }

    public func listVehicles(accountId: UUID? = nil) throws -> [VehicleSummaryDTO] {
        let sql: String
        if accountId != nil {
            sql = """
                SELECT account_id, vehicle_json, display_name, charging_color_name, start_climate_color_name, status_json, status_updated_at
                FROM vehicles WHERE account_id = ? ORDER BY vin ASC;
                """
        } else {
            sql = """
                SELECT account_id, vehicle_json, display_name, charging_color_name, start_climate_color_name, status_json, status_updated_at
                FROM vehicles ORDER BY vin ASC;
                """
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let accountId {
            bindText(stmt, 1, accountId.uuidString)
        }
        var out: [VehicleSummaryDTO] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let dto = readVehicleRow(stmt) {
                out.append(dto)
            }
        }
        return out
    }

    public func vehicleCount(forAccount accountId: UUID) throws -> Int {
        let stmt = try prepare("SELECT COUNT(*) FROM vehicles WHERE account_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, accountId.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func readVehicleRow(_ stmt: OpaquePointer) -> VehicleSummaryDTO? {
        guard let accountIdStr = columnText(stmt, 0),
              let accountId = UUID(uuidString: accountIdStr),
              let vehicleJSON = columnText(stmt, 1),
              let vehicle = try? jsonDecoder.decode(Vehicle.self, from: Data(vehicleJSON.utf8)) else {
            return nil
        }
        let status: VehicleStatus? = columnText(stmt, 5).flatMap {
            try? jsonDecoder.decode(VehicleStatus.self, from: Data($0.utf8))
        }
        let statusUpdatedAt = columnOptionalDouble(stmt, 6).map { Date(timeIntervalSince1970: $0) }
        return VehicleSummaryDTO(
            accountId: accountId,
            vehicle: vehicle,
            displayName: columnText(stmt, 2),
            chargingColorName: columnText(stmt, 3),
            startClimateColorName: columnText(stmt, 4),
            cachedStatus: status,
            cachedStatusAt: statusUpdatedAt
        )
    }

    // MARK: - Live Activity Registrations

    /// Writes nothing when the device is unknown or revoked, so no orphan registration
    /// can appear after revocation.
    public func upsertLiveActivity(_ reg: LiveActivityRegistration) throws {
        // Replace any stale token for the same (device, vin) since BetterBlue runs at most
        // one Live Activity per vehicle on a device at a time.
        let prune = try prepare("""
            DELETE FROM live_activity_registrations
            WHERE device_id = ? AND vin = ? AND push_token != ?;
            """)
        defer { sqlite3_finalize(prune) }
        bindText(prune, 1, reg.deviceId.uuidString)
        bindText(prune, 2, reg.vin)
        bindText(prune, 3, reg.pushToken)
        try stepDone(prune)

        let stmt = try prepare("""
            INSERT INTO live_activity_registrations (
                push_token, device_id, vin, account_id, activity_type,
                vehicle_name, charging_color_name, climate_preset_name, climate_preset_icon,
                started_at, last_pushed_at, last_polled_at, wakeup_count
            )
            SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
            WHERE EXISTS (SELECT 1 FROM devices WHERE id = ? AND revoked_at IS NULL)
            ON CONFLICT(push_token) DO UPDATE SET
                device_id = excluded.device_id,
                vin = excluded.vin,
                account_id = excluded.account_id,
                activity_type = excluded.activity_type,
                vehicle_name = COALESCE(excluded.vehicle_name, live_activity_registrations.vehicle_name),
                charging_color_name = COALESCE(excluded.charging_color_name, live_activity_registrations.charging_color_name),
                climate_preset_name = COALESCE(excluded.climate_preset_name, live_activity_registrations.climate_preset_name),
                climate_preset_icon = COALESCE(excluded.climate_preset_icon, live_activity_registrations.climate_preset_icon);
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, reg.pushToken)
        bindText(stmt, 2, reg.deviceId.uuidString)
        bindText(stmt, 3, reg.vin)
        bindText(stmt, 4, reg.accountId.uuidString)
        bindText(stmt, 5, reg.activityType)
        bindOptionalText(stmt, 6, reg.vehicleName)
        bindOptionalText(stmt, 7, reg.chargingColorName)
        bindOptionalText(stmt, 8, reg.climatePresetName)
        bindOptionalText(stmt, 9, reg.climatePresetIcon)
        sqlite3_bind_double(stmt, 10, reg.startedAt.timeIntervalSince1970)
        bindOptionalDouble(stmt, 11, reg.lastPushedAt?.timeIntervalSince1970)
        bindOptionalDouble(stmt, 12, reg.lastPolledAt?.timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 13, Int64(reg.wakeupCount))
        bindText(stmt, 14, reg.deviceId.uuidString)
        try stepDone(stmt)
    }

    public func listLiveActivities(vin: String? = nil) throws -> [LiveActivityRegistration] {
        let sql: String
        if vin != nil {
            sql = """
                SELECT r.push_token, r.device_id, r.vin, r.account_id, r.activity_type,
                       r.vehicle_name, r.charging_color_name, r.climate_preset_name, r.climate_preset_icon,
                       r.started_at, r.last_pushed_at, r.last_polled_at, r.wakeup_count
                FROM live_activity_registrations r
                INNER JOIN devices d ON d.id = r.device_id
                WHERE d.revoked_at IS NULL AND r.vin = ?;
                """
        } else {
            sql = """
                SELECT r.push_token, r.device_id, r.vin, r.account_id, r.activity_type,
                       r.vehicle_name, r.charging_color_name, r.climate_preset_name, r.climate_preset_icon,
                       r.started_at, r.last_pushed_at, r.last_polled_at, r.wakeup_count
                FROM live_activity_registrations r
                INNER JOIN devices d ON d.id = r.device_id
                WHERE d.revoked_at IS NULL;
                """
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let vin { bindText(stmt, 1, vin) }
        var out: [LiveActivityRegistration] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let pushToken = columnText(stmt, 0),
                  let deviceIdStr = columnText(stmt, 1), let deviceId = UUID(uuidString: deviceIdStr),
                  let rowVin = columnText(stmt, 2),
                  let accountIdStr = columnText(stmt, 3), let accountId = UUID(uuidString: accountIdStr),
                  let activityType = columnText(stmt, 4) else { continue }
            out.append(LiveActivityRegistration(
                pushToken: pushToken,
                deviceId: deviceId,
                vin: rowVin,
                accountId: accountId,
                activityType: activityType,
                vehicleName: columnText(stmt, 5),
                chargingColorName: columnText(stmt, 6),
                climatePresetName: columnText(stmt, 7),
                climatePresetIcon: columnText(stmt, 8),
                startedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9)),
                lastPushedAt: columnOptionalDouble(stmt, 10).map { Date(timeIntervalSince1970: $0) },
                lastPolledAt: columnOptionalDouble(stmt, 11).map { Date(timeIntervalSince1970: $0) },
                wakeupCount: Int(sqlite3_column_int64(stmt, 12))
            ))
        }
        return out
    }

    public func markLiveActivityPushed(pushToken: String, now: Date = Date()) throws {
        let stmt = try prepare("""
            UPDATE live_activity_registrations
            SET last_pushed_at = ?, last_polled_at = ?, wakeup_count = wakeup_count + 1
            WHERE push_token = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 2, now.timeIntervalSince1970)
        bindText(stmt, 3, pushToken)
        try stepDone(stmt)
    }

    public func markLiveActivityPolled(pushToken: String, now: Date = Date()) throws {
        let stmt = try prepare("""
            UPDATE live_activity_registrations
            SET last_polled_at = ?
            WHERE push_token = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970)
        bindText(stmt, 2, pushToken)
        try stepDone(stmt)
    }

    // MARK: - Widget Push Registrations

    public func upsertWidgetToken(_ reg: WidgetRegistration) throws {
        let vinsData = try jsonEncoder.encode(reg.vins)
        let vinsJSON = String(data: vinsData, encoding: .utf8) ?? "[]"
        let stmt = try prepare("""
            INSERT INTO widget_push_tokens (push_token, device_id, platform, vins_json, updated_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(push_token) DO UPDATE SET
                device_id = excluded.device_id,
                platform = excluded.platform,
                vins_json = excluded.vins_json,
                updated_at = excluded.updated_at;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, reg.pushToken)
        bindText(stmt, 2, reg.deviceId.uuidString)
        bindText(stmt, 3, reg.platform)
        bindText(stmt, 4, vinsJSON)
        sqlite3_bind_double(stmt, 5, reg.updatedAt.timeIntervalSince1970)
        try stepDone(stmt)
    }

    public func listWidgetTokens(matchingVIN vin: String? = nil) throws -> [WidgetRegistration] {
        let stmt = try prepare("""
            SELECT w.push_token, w.device_id, w.platform, w.vins_json, w.updated_at
            FROM widget_push_tokens w
            INNER JOIN devices d ON d.id = w.device_id
            WHERE d.revoked_at IS NULL;
            """)
        defer { sqlite3_finalize(stmt) }
        var out: [WidgetRegistration] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let pushToken = columnText(stmt, 0),
                  let deviceIdStr = columnText(stmt, 1),
                  let deviceId = UUID(uuidString: deviceIdStr),
                  let platform = columnText(stmt, 2),
                  let vinsJSON = columnText(stmt, 3) else { continue }
            let vins = (try? jsonDecoder.decode([String].self, from: Data(vinsJSON.utf8))) ?? []
            if let vin, !vins.isEmpty, !vins.contains(vin) {
                continue
            }
            out.append(WidgetRegistration(
                pushToken: pushToken,
                deviceId: deviceId,
                platform: platform,
                vins: vins,
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
            ))
        }
        return out
    }

    public func deleteWidgetToken(_ pushToken: String) throws {
        let stmt = try prepare("DELETE FROM widget_push_tokens WHERE push_token = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, pushToken)
        try stepDone(stmt)
    }

    public func deleteWidgetTokens(forDeviceId deviceId: UUID) throws {
        let stmt = try prepare("DELETE FROM widget_push_tokens WHERE device_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, deviceId.uuidString)
        try stepDone(stmt)
    }

    public func deleteLiveActivity(pushToken: String) throws {
        let stmt = try prepare("DELETE FROM live_activity_registrations WHERE push_token = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, pushToken)
        try stepDone(stmt)
    }

    // MARK: - Delayed Jobs (Walk-Away Lock & Scheduled Commands)

    public func insertDelayedJob(_ job: DelayedJobDTO) throws {
        let commandJSON = String(decoding: try jsonEncoder.encode(job.command), as: UTF8.self)
        let stmt = try prepare("""
            INSERT INTO delayed_jobs (
                id, vin, account_id, command_json, label,
                skip_if_already_locked, require_doors_closed, status,
                scheduled_at, execute_at, completed_at, reason, live_activity_push_token
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, job.id.uuidString)
        bindText(stmt, 2, job.vin)
        bindText(stmt, 3, job.accountId.uuidString)
        bindText(stmt, 4, commandJSON)
        bindOptionalText(stmt, 5, job.label)
        sqlite3_bind_int(stmt, 6, job.skipIfAlreadyLocked ? 1 : 0)
        sqlite3_bind_int(stmt, 7, job.requireDoorsClosed ? 1 : 0)
        bindText(stmt, 8, job.status.rawValue)
        sqlite3_bind_double(stmt, 9, job.scheduledAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 10, job.executeAt.timeIntervalSince1970)
        bindOptionalDouble(stmt, 11, job.completedAt?.timeIntervalSince1970)
        bindOptionalText(stmt, 12, job.reason)
        bindOptionalText(stmt, 13, job.liveActivityPushToken)
        try stepDone(stmt)
    }

    public func getDelayedJob(id: UUID) throws -> DelayedJobDTO? {
        let stmt = try prepare("""
            SELECT id, vin, account_id, command_json, label,
                   skip_if_already_locked, require_doors_closed, status,
                   scheduled_at, execute_at, completed_at, reason, live_activity_push_token
            FROM delayed_jobs WHERE id = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readDelayedJobRow(stmt)
    }

    public func listDelayedJobs(includeCompleted: Bool = false) throws -> [DelayedJobDTO] {
        let sql: String
        if includeCompleted {
            sql = """
                SELECT id, vin, account_id, command_json, label,
                       skip_if_already_locked, require_doors_closed, status,
                       scheduled_at, execute_at, completed_at, reason, live_activity_push_token
                FROM delayed_jobs ORDER BY scheduled_at DESC LIMIT 100;
                """
        } else {
            sql = """
                SELECT id, vin, account_id, command_json, label,
                       skip_if_already_locked, require_doors_closed, status,
                       scheduled_at, execute_at, completed_at, reason, live_activity_push_token
                FROM delayed_jobs WHERE status IN ('pending', 'executing') ORDER BY execute_at ASC;
                """
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var out: [DelayedJobDTO] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let job = readDelayedJobRow(stmt) { out.append(job) }
        }
        return out
    }

    public func listDueDelayedJobs(asOf now: Date = Date()) throws -> [DelayedJobDTO] {
        let stmt = try prepare("""
            SELECT id, vin, account_id, command_json, label,
                   skip_if_already_locked, require_doors_closed, status,
                   scheduled_at, execute_at, completed_at, reason, live_activity_push_token
            FROM delayed_jobs
            WHERE status = 'pending' AND execute_at <= ?
            ORDER BY execute_at ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970)
        var out: [DelayedJobDTO] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let job = readDelayedJobRow(stmt) { out.append(job) }
        }
        return out
    }

    public func updateDelayedJobStatus(
        id: UUID,
        status: DelayedJobStatus,
        reason: String? = nil,
        completedAt: Date? = nil
    ) throws -> Bool {
        let stmt = try prepare("""
            UPDATE delayed_jobs
            SET status = ?, reason = ?, completed_at = ?
            WHERE id = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, status.rawValue)
        bindOptionalText(stmt, 2, reason)
        bindOptionalDouble(stmt, 3, completedAt?.timeIntervalSince1970)
        bindText(stmt, 4, id.uuidString)
        try stepDone(stmt)
        return sqlite3_changes(db) > 0
    }

    private func readDelayedJobRow(_ stmt: OpaquePointer) -> DelayedJobDTO? {
        guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr),
              let vin = columnText(stmt, 1),
              let accountIdStr = columnText(stmt, 2), let accountId = UUID(uuidString: accountIdStr),
              let commandJSON = columnText(stmt, 3),
              let command = try? jsonDecoder.decode(VehicleCommandDTO.self, from: Data(commandJSON.utf8)),
              let statusStr = columnText(stmt, 7), let status = DelayedJobStatus(rawValue: statusStr) else {
            return nil
        }
        return DelayedJobDTO(
            id: id,
            vin: vin,
            accountId: accountId,
            command: command,
            label: columnText(stmt, 4),
            skipIfAlreadyLocked: sqlite3_column_int(stmt, 5) != 0,
            requireDoorsClosed: sqlite3_column_int(stmt, 6) != 0,
            status: status,
            scheduledAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)),
            executeAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9)),
            completedAt: columnOptionalDouble(stmt, 10).map { Date(timeIntervalSince1970: $0) },
            reason: columnText(stmt, 11),
            liveActivityPushToken: columnText(stmt, 12)
        )
    }

    // MARK: - SQLite Helpers

    private static func exec(_ db: OpaquePointer?, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "rc=\(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw ServerStoreError.stepFailed(msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw ServerStoreError.prepareFailed(lastErrorMessage())
        }
        return stmt
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw ServerStoreError.stepFailed(lastErrorMessage())
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        value.withCString { cstr in
            _ = sqlite3_bind_text(stmt, index, cstr, -1, serverSQLiteTransient)
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            bindText(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer, _ index: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    private func columnOptionalDouble(_ stmt: OpaquePointer, _ index: Int32) -> Double? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    private func lastErrorMessage() -> String {
        db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown sqlite error"
    }
}
