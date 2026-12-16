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
            """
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
}
