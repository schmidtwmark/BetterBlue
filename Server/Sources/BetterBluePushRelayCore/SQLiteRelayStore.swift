import Crypto
import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

public enum SQLiteError: Error, CustomStringConvertible {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)

    public var description: String {
        switch self {
        case .openFailed(let msg): "SQLite open failed: \(msg)"
        case .prepareFailed(let msg): "SQLite prepare failed: \(msg)"
        case .stepFailed(let msg): "SQLite step failed: \(msg)"
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public actor SQLiteRelayStore: RelayStore {
    nonisolated(unsafe) private var db: OpaquePointer?

    public init(path: String) throws {
        if path != ":memory:" {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close(handle) }
            throw SQLiteError.openFailed(msg)
        }
        self.db = opened
        try Self.bootstrap(opened)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func bootstrap(_ db: OpaquePointer) throws {
        let statements = [
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = NORMAL;",
            "PRAGMA busy_timeout = 5000;",
            """
            CREATE TABLE IF NOT EXISTS wakeup_registrations (
                push_token TEXT PRIMARY KEY,
                activity_type TEXT NOT NULL,
                interval_minutes INTEGER NOT NULL,
                start_time_ms INTEGER NOT NULL,
                start_at_ms INTEGER NOT NULL,
                last_push_time_ms INTEGER NOT NULL,
                wakeup_count INTEGER NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS nightly_registrations (
                device_token TEXT PRIMARY KEY,
                clock_time TEXT NOT NULL,
                time_zone TEXT NOT NULL,
                created_at_ms INTEGER NOT NULL,
                last_night TEXT,
                last_attempt INTEGER,
                acked_night TEXT,
                last_outcome TEXT
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS relay_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS telemetry_buckets (
                bucket_start_sec INTEGER NOT NULL,
                mode TEXT NOT NULL,
                request_type TEXT NOT NULL,
                outcome TEXT NOT NULL,
                count INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (bucket_start_sec, mode, request_type, outcome)
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS telemetry_clients (
                bucket_start_sec INTEGER NOT NULL,
                mode TEXT NOT NULL,
                client_hash TEXT NOT NULL,
                PRIMARY KEY (bucket_start_sec, mode, client_hash)
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_telemetry_buckets_ts ON telemetry_buckets(bucket_start_sec);",
            "CREATE INDEX IF NOT EXISTS idx_telemetry_clients_ts ON telemetry_clients(bucket_start_sec);",
            """
            CREATE TABLE IF NOT EXISTS client_health_buckets (
                bucket_day_sec INTEGER NOT NULL,
                app_version TEXT NOT NULL,
                build_number TEXT NOT NULL,
                brand TEXT NOT NULL,
                region TEXT NOT NULL,
                protocol TEXT NOT NULL,
                mode TEXT NOT NULL,
                operation TEXT NOT NULL,
                outcome TEXT NOT NULL,
                error_type TEXT NOT NULL,
                error_code INTEGER NOT NULL,
                latency_bucket TEXT NOT NULL,
                count INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (
                    bucket_day_sec, app_version, build_number, brand, region,
                    protocol, mode, operation, outcome, error_type, error_code, latency_bucket
                )
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS client_health_reporters (
                bucket_day_sec INTEGER NOT NULL,
                app_version TEXT NOT NULL,
                brand TEXT NOT NULL,
                region TEXT NOT NULL,
                operation TEXT NOT NULL,
                outcome TEXT NOT NULL,
                reporter_hash TEXT NOT NULL,
                PRIMARY KEY (bucket_day_sec, app_version, brand, region, operation, outcome, reporter_hash)
            ) WITHOUT ROWID;
            """,
            "CREATE INDEX IF NOT EXISTS idx_client_health_buckets_day ON client_health_buckets(bucket_day_sec);",
            "CREATE INDEX IF NOT EXISTS idx_client_health_reporters_day ON client_health_reporters(bucket_day_sec);"
        ]
        for sql in statements {
            var errMsg: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
            if rc != SQLITE_OK {
                let msg = errMsg.map { String(cString: $0) } ?? "code \(rc)"
                sqlite3_free(errMsg)
                throw SQLiteError.stepFailed(msg)
            }
        }
    }

    private func requireDB() throws -> OpaquePointer {
        guard let db else { throw SQLiteError.openFailed("Database closed") }
        return db
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        let db = try requireDB()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        _ = value.withCString { cStr in
            sqlite3_bind_text(stmt, index, cStr, -1, sqliteTransient)
        }
    }

    private func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let raw = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: raw)
    }

    private func columnOptionalInt(_ stmt: OpaquePointer, index: Int32) -> Int? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int64(stmt, index))
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        let db = try requireDB()
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw SQLiteError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Wakeup operations

    public func upsertWakeup(_ row: WakeupRow) throws {
        let stmt = try prepare("""
            INSERT INTO wakeup_registrations (
                push_token, activity_type, interval_minutes, start_time_ms,
                start_at_ms, last_push_time_ms, wakeup_count
            ) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(push_token) DO UPDATE SET
                activity_type = excluded.activity_type,
                interval_minutes = excluded.interval_minutes,
                start_time_ms = excluded.start_time_ms,
                start_at_ms = excluded.start_at_ms,
                last_push_time_ms = excluded.last_push_time_ms,
                wakeup_count = excluded.wakeup_count;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: row.pushToken)
        bindText(stmt, index: 2, value: row.activityType)
        sqlite3_bind_int64(stmt, 3, Int64(row.intervalMinutes))
        sqlite3_bind_int64(stmt, 4, row.startTimeMs)
        sqlite3_bind_int64(stmt, 5, row.startAtMs)
        sqlite3_bind_int64(stmt, 6, row.lastPushTimeMs)
        sqlite3_bind_int64(stmt, 7, Int64(row.wakeupCount))
        try stepDone(stmt)
    }

    public func deleteWakeup(pushToken: String) throws {
        let stmt = try prepare("DELETE FROM wakeup_registrations WHERE push_token = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: pushToken)
        try stepDone(stmt)
    }

    public func listWakeups() throws -> [WakeupRow] {
        let stmt = try prepare("""
            SELECT push_token, activity_type, interval_minutes, start_time_ms,
                   start_at_ms, last_push_time_ms, wakeup_count
            FROM wakeup_registrations;
            """)
        defer { sqlite3_finalize(stmt) }
        var rows: [WakeupRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let token = columnText(stmt, index: 0),
                  let type = columnText(stmt, index: 1) else { continue }
            rows.append(WakeupRow(
                pushToken: token,
                activityType: type,
                intervalMinutes: Int(sqlite3_column_int64(stmt, 2)),
                startTimeMs: sqlite3_column_int64(stmt, 3),
                startAtMs: sqlite3_column_int64(stmt, 4),
                lastPushTimeMs: sqlite3_column_int64(stmt, 5),
                wakeupCount: Int(sqlite3_column_int64(stmt, 6))
            ))
        }
        return rows
    }

    public func markWakeupSent(pushToken: String, expectedStartTimeMs: Int64, nowMs: Int64, newCount: Int) throws -> Bool {
        let db = try requireDB()
        let stmt = try prepare("""
            UPDATE wakeup_registrations
            SET last_push_time_ms = ?, wakeup_count = ?
            WHERE push_token = ? AND start_time_ms = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, nowMs)
        sqlite3_bind_int64(stmt, 2, Int64(newCount))
        bindText(stmt, index: 3, value: pushToken)
        sqlite3_bind_int64(stmt, 4, expectedStartTimeMs)
        try stepDone(stmt)
        return sqlite3_changes(db) > 0
    }

    // MARK: - Nightly operations

    public func upsertNightly(deviceToken: String, clockTime: String, timeZone: String, nowMs: Int64) throws {
        // Preserves acked_night / last_night / last_attempt when re-syncing during the check window.
        let stmt = try prepare("""
            INSERT INTO nightly_registrations (device_token, clock_time, time_zone, created_at_ms)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(device_token) DO UPDATE SET
                clock_time = excluded.clock_time,
                time_zone = excluded.time_zone;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceToken)
        bindText(stmt, index: 2, value: clockTime)
        bindText(stmt, index: 3, value: timeZone)
        sqlite3_bind_int64(stmt, 4, nowMs)
        try stepDone(stmt)
    }

    public func deleteNightly(deviceToken: String) throws {
        let stmt = try prepare("DELETE FROM nightly_registrations WHERE device_token = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceToken)
        try stepDone(stmt)
    }

    public func getNightly(deviceToken: String) throws -> NightlyRow? {
        let stmt = try prepare("""
            SELECT device_token, clock_time, time_zone, created_at_ms,
                   last_night, last_attempt, acked_night, last_outcome
            FROM nightly_registrations
            WHERE device_token = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceToken)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readNightlyRow(stmt)
    }

    public func listNightlies() throws -> [NightlyRow] {
        let stmt = try prepare("""
            SELECT device_token, clock_time, time_zone, created_at_ms,
                   last_night, last_attempt, acked_night, last_outcome
            FROM nightly_registrations;
            """)
        defer { sqlite3_finalize(stmt) }
        var rows: [NightlyRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let row = readNightlyRow(stmt) {
                rows.append(row)
            }
        }
        return rows
    }

    public func markNightlySent(deviceToken: String, night: String, attempt: Int) throws -> Bool {
        let db = try requireDB()
        let stmt = try prepare("""
            UPDATE nightly_registrations
            SET last_night = ?, last_attempt = ?
            WHERE device_token = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: night)
        sqlite3_bind_int64(stmt, 2, Int64(attempt))
        bindText(stmt, index: 3, value: deviceToken)
        try stepDone(stmt)
        return sqlite3_changes(db) > 0
    }

    public func ackNightly(deviceToken: String, night: String, outcome: String) throws -> Bool {
        let db = try requireDB()
        let stmt = try prepare("""
            UPDATE nightly_registrations
            SET acked_night = ?, last_outcome = ?
            WHERE device_token = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: night)
        bindText(stmt, index: 2, value: outcome)
        bindText(stmt, index: 3, value: deviceToken)
        try stepDone(stmt)
        return sqlite3_changes(db) > 0
    }

    private func readNightlyRow(_ stmt: OpaquePointer) -> NightlyRow? {
        guard let token = columnText(stmt, index: 0),
              let time = columnText(stmt, index: 1),
              let tz = columnText(stmt, index: 2) else { return nil }
        return NightlyRow(
            deviceToken: token,
            clockTime: time,
            timeZone: tz,
            createdAtMs: sqlite3_column_int64(stmt, 3),
            lastNight: columnText(stmt, index: 4),
            lastAttempt: columnOptionalInt(stmt, index: 5),
            ackedNight: columnText(stmt, index: 6),
            lastOutcome: columnText(stmt, index: 7)
        )
    }

    // MARK: - Telemetry operations

    private var cachedSalt: String?

    public func telemetrySalt() throws -> String {
        if let cachedSalt { return cachedSalt }

        let select = try prepare("SELECT value FROM relay_meta WHERE key = 'telemetry_salt';")
        defer { sqlite3_finalize(select) }
        if sqlite3_step(select) == SQLITE_ROW, let existing = columnText(select, index: 0), !existing.isEmpty {
            cachedSalt = existing
            return existing
        }

        let randomKey = SymmetricKey(size: .bits256)
        let generated = randomKey.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
        let insert = try prepare("""
            INSERT INTO relay_meta (key, value) VALUES ('telemetry_salt', ?)
            ON CONFLICT(key) DO NOTHING;
            """)
        defer { sqlite3_finalize(insert) }
        bindText(insert, index: 1, value: generated)
        try stepDone(insert)
        cachedSalt = generated
        return generated
    }

    public func recordTelemetry(
        bucketStartSec: Int64,
        mode: TelemetryMode,
        requestType: TelemetryRequestType,
        outcome: TelemetryOutcome,
        clientHash: String?
    ) throws {
        let bucketStmt = try prepare("""
            INSERT INTO telemetry_buckets (bucket_start_sec, mode, request_type, outcome, count)
            VALUES (?, ?, ?, ?, 1)
            ON CONFLICT(bucket_start_sec, mode, request_type, outcome)
            DO UPDATE SET count = count + 1;
            """)
        defer { sqlite3_finalize(bucketStmt) }
        sqlite3_bind_int64(bucketStmt, 1, bucketStartSec)
        bindText(bucketStmt, index: 2, value: mode.rawValue)
        bindText(bucketStmt, index: 3, value: requestType.rawValue)
        bindText(bucketStmt, index: 4, value: outcome.rawValue)
        try stepDone(bucketStmt)

        if let clientHash, !clientHash.isEmpty {
            let clientStmt = try prepare("""
                INSERT OR IGNORE INTO telemetry_clients (bucket_start_sec, mode, client_hash)
                VALUES (?, ?, ?);
                """)
            defer { sqlite3_finalize(clientStmt) }
            sqlite3_bind_int64(clientStmt, 1, bucketStartSec)
            bindText(clientStmt, index: 2, value: mode.rawValue)
            bindText(clientStmt, index: 3, value: clientHash)
            try stepDone(clientStmt)
        }
    }

    public func queryTelemetryBuckets(sinceSec: Int64) throws -> [TelemetryBucketRow] {
        let stmt = try prepare("""
            SELECT bucket_start_sec, mode, request_type, outcome, count
            FROM telemetry_buckets
            WHERE bucket_start_sec >= ?
            ORDER BY bucket_start_sec ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, sinceSec)
        var rows: [TelemetryBucketRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ts = sqlite3_column_int64(stmt, 0)
            guard let modeRaw = columnText(stmt, index: 1),
                  let mode = TelemetryMode(rawValue: modeRaw),
                  let typeRaw = columnText(stmt, index: 2),
                  let reqType = TelemetryRequestType(rawValue: typeRaw),
                  let outcomeRaw = columnText(stmt, index: 3),
                  let outcome = TelemetryOutcome(rawValue: outcomeRaw) else { continue }
            rows.append(TelemetryBucketRow(
                bucketStartSec: ts,
                mode: mode,
                requestType: reqType,
                outcome: outcome,
                count: Int(sqlite3_column_int64(stmt, 4))
            ))
        }
        return rows
    }

    public func queryTelemetryClients(sinceSec: Int64) throws -> [TelemetryClientRow] {
        let stmt = try prepare("""
            SELECT bucket_start_sec, mode, client_hash
            FROM telemetry_clients
            WHERE bucket_start_sec >= ?
            ORDER BY bucket_start_sec ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, sinceSec)
        var rows: [TelemetryClientRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ts = sqlite3_column_int64(stmt, 0)
            guard let modeRaw = columnText(stmt, index: 1),
                  let mode = TelemetryMode(rawValue: modeRaw),
                  let hash = columnText(stmt, index: 2) else { continue }
            rows.append(TelemetryClientRow(bucketStartSec: ts, mode: mode, clientHash: hash))
        }
        return rows
    }

    public func pruneTelemetry(beforeSec: Int64) throws {
        let delBuckets = try prepare("DELETE FROM telemetry_buckets WHERE bucket_start_sec < ?;")
        defer { sqlite3_finalize(delBuckets) }
        sqlite3_bind_int64(delBuckets, 1, beforeSec)
        try stepDone(delBuckets)

        let delClients = try prepare("DELETE FROM telemetry_clients WHERE bucket_start_sec < ?;")
        defer { sqlite3_finalize(delClients) }
        sqlite3_bind_int64(delClients, 1, beforeSec)
        try stepDone(delClients)

        let delHealthBuckets = try prepare("DELETE FROM client_health_buckets WHERE bucket_day_sec < ?;")
        defer { sqlite3_finalize(delHealthBuckets) }
        sqlite3_bind_int64(delHealthBuckets, 1, beforeSec)
        try stepDone(delHealthBuckets)

        let delHealthReporters = try prepare("DELETE FROM client_health_reporters WHERE bucket_day_sec < ?;")
        defer { sqlite3_finalize(delHealthReporters) }
        sqlite3_bind_int64(delHealthReporters, 1, beforeSec)
        try stepDone(delHealthReporters)
    }

    // MARK: - Client API Health Telemetry operations

    public func recordClientHealth(
        buckets: [ClientHealthBucketRow],
        reporters: [ClientHealthReporterRow]
    ) throws {
        guard !buckets.isEmpty || !reporters.isEmpty else { return }
        let db = try requireDB()
        sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)
        do {
            let bucketStmt = try prepare("""
                INSERT INTO client_health_buckets (
                    bucket_day_sec, app_version, build_number, brand, region,
                    protocol, mode, operation, outcome, error_type, error_code, latency_bucket, count
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(
                    bucket_day_sec, app_version, build_number, brand, region,
                    protocol, mode, operation, outcome, error_type, error_code, latency_bucket
                ) DO UPDATE SET count = count + excluded.count;
                """)
            defer { sqlite3_finalize(bucketStmt) }

            for row in buckets {
                sqlite3_reset(bucketStmt)
                sqlite3_clear_bindings(bucketStmt)
                sqlite3_bind_int64(bucketStmt, 1, row.bucketDaySec)
                bindText(bucketStmt, index: 2, value: row.appVersion)
                bindText(bucketStmt, index: 3, value: row.buildNumber)
                bindText(bucketStmt, index: 4, value: row.brand.rawValue)
                bindText(bucketStmt, index: 5, value: row.region.rawValue)
                bindText(bucketStmt, index: 6, value: row.protocolType.rawValue)
                bindText(bucketStmt, index: 7, value: row.mode.rawValue)
                bindText(bucketStmt, index: 8, value: row.operation.rawValue)
                bindText(bucketStmt, index: 9, value: row.outcome.rawValue)
                bindText(bucketStmt, index: 10, value: row.errorType)
                sqlite3_bind_int64(bucketStmt, 11, Int64(row.errorCode))
                bindText(bucketStmt, index: 12, value: row.latencyBucket.rawValue)
                sqlite3_bind_int64(bucketStmt, 13, Int64(row.count))
                try stepDone(bucketStmt)
            }

            let reporterStmt = try prepare("""
                INSERT OR IGNORE INTO client_health_reporters (
                    bucket_day_sec, app_version, brand, region, operation, outcome, reporter_hash
                ) VALUES (?, ?, ?, ?, ?, ?, ?);
                """)
            defer { sqlite3_finalize(reporterStmt) }

            for row in reporters {
                sqlite3_reset(reporterStmt)
                sqlite3_clear_bindings(reporterStmt)
                sqlite3_bind_int64(reporterStmt, 1, row.bucketDaySec)
                bindText(reporterStmt, index: 2, value: row.appVersion)
                bindText(reporterStmt, index: 3, value: row.brand.rawValue)
                bindText(reporterStmt, index: 4, value: row.region.rawValue)
                bindText(reporterStmt, index: 5, value: row.operation.rawValue)
                bindText(reporterStmt, index: 6, value: row.outcome.rawValue)
                bindText(reporterStmt, index: 7, value: row.reporterHash)
                try stepDone(reporterStmt)
            }

            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        } catch {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    public func queryClientHealthBuckets(sinceSec: Int64) throws -> [ClientHealthBucketRow] {
        let stmt = try prepare("""
            SELECT bucket_day_sec, app_version, build_number, brand, region,
                   protocol, mode, operation, outcome, error_type, error_code, latency_bucket, count
            FROM client_health_buckets
            WHERE bucket_day_sec >= ?
            ORDER BY bucket_day_sec ASC;
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, sinceSec)
        var rows: [ClientHealthBucketRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let day = sqlite3_column_int64(stmt, 0)
            guard let appVersion = columnText(stmt, index: 1),
                  let buildNumber = columnText(stmt, index: 2),
                  let brandRaw = columnText(stmt, index: 3),
                  let brand = ClientHealthBrand(rawValue: brandRaw),
                  let regionRaw = columnText(stmt, index: 4),
                  let region = ClientHealthRegion(rawValue: regionRaw),
                  let protoRaw = columnText(stmt, index: 5),
                  let modeRaw = columnText(stmt, index: 6),
                  let mode = ClientHealthMode(rawValue: modeRaw),
                  let opRaw = columnText(stmt, index: 7),
                  let op = ClientHealthOperation(rawValue: opRaw),
                  let outRaw = columnText(stmt, index: 8),
                  let outcome = ClientHealthOutcome(rawValue: outRaw),
                  let errType = columnText(stmt, index: 9),
                  let latRaw = columnText(stmt, index: 11) else { continue }
            rows.append(ClientHealthBucketRow(
                bucketDaySec: day,
                appVersion: appVersion,
                buildNumber: buildNumber,
                brand: brand,
                region: region,
                protocolType: ClientHealthProtocol(rawValue: protoRaw) ?? .unknown,
                mode: mode,
                operation: op,
                outcome: outcome,
                errorType: errType,
                errorCode: Int(sqlite3_column_int64(stmt, 10)),
                latencyBucket: ClientHealthLatencyBucket(rawValue: latRaw) ?? .unknown,
                count: Int(sqlite3_column_int64(stmt, 12))
            ))
        }
        return rows
    }

    public func queryClientHealthReporters(sinceSec: Int64) throws -> [ClientHealthReporterRow] {
        let stmt = try prepare("""
            SELECT bucket_day_sec, app_version, brand, region, operation, outcome, reporter_hash
            FROM client_health_reporters
            WHERE bucket_day_sec >= ?;
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, sinceSec)
        var rows: [ClientHealthReporterRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let day = sqlite3_column_int64(stmt, 0)
            guard let appVersion = columnText(stmt, index: 1),
                  let brandRaw = columnText(stmt, index: 2),
                  let brand = ClientHealthBrand(rawValue: brandRaw),
                  let regionRaw = columnText(stmt, index: 3),
                  let region = ClientHealthRegion(rawValue: regionRaw),
                  let opRaw = columnText(stmt, index: 4),
                  let op = ClientHealthOperation(rawValue: opRaw),
                  let outRaw = columnText(stmt, index: 5),
                  let outcome = ClientHealthOutcome(rawValue: outRaw),
                  let hash = columnText(stmt, index: 6) else { continue }
            rows.append(ClientHealthReporterRow(
                bucketDaySec: day,
                appVersion: appVersion,
                brand: brand,
                region: region,
                operation: op,
                outcome: outcome,
                reporterHash: hash
            ))
        }
        return rows
    }
}
