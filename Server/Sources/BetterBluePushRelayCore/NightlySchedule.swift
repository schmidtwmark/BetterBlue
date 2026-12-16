import BetterBlueServerShared
import Foundation

public struct NightlyDue: Sendable, Equatable {
    public let night: String
    public let attempt: Int

    public init(night: String, attempt: Int) {
        self.night = night
        self.attempt = attempt
    }
}

/// Pure nightly charge-check timing helpers (exact Swift port of the legacy
/// Node.js `handler.js` timing math so DST and midnight-crossing windows
/// behave identically).
public enum NightlySchedule {
    public static let maxAttempts = 3
    public static let attemptSpacingMinutes = 10

    public static func localClock(now: Date, timeZone: TimeZone) -> (date: String, minutes: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let dateString = String(format: "%04d-%02d-%02d", year, month, day)
        return (dateString, hour * 60 + minute)
    }

    public static func previousDate(_ dateString: String) -> String {
        let parts = dateString.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else {
            return dateString
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = DateComponents(year: year, month: month, day: day, hour: 12)
        guard let noon = calendar.date(from: comps),
              let prev = calendar.date(byAdding: .day, value: -1, to: noon) else {
            return dateString
        }
        let out = calendar.dateComponents([.year, .month, .day], from: prev)
        return String(format: "%04d-%02d-%02d", out.year ?? year, out.month ?? month, out.day ?? day)
    }

    /// Key for the night whose check window `now` falls in (handles windows
    /// that straddle midnight, e.g. 23:55 with attempts at 00:05 and 00:15).
    public static func nightKey(clockTime: String, timeZoneIdentifier: String, now: Date) -> String? {
        guard let target = PushValidation.parseClockTime(clockTime),
              let tz = TimeZone(identifier: timeZoneIdentifier) else {
            return nil
        }
        let (date, minutes) = localClock(now: now, timeZone: tz)
        return minutes < target ? previousDate(date) : date
    }

    public static func attemptDue(for row: NightlyRow, now: Date) -> NightlyDue? {
        guard let target = PushValidation.parseClockTime(row.clockTime),
              let tz = TimeZone(identifier: row.timeZone),
              let night = nightKey(clockTime: row.clockTime, timeZoneIdentifier: row.timeZone, now: now) else {
            return nil
        }
        if row.ackedNight == night { return nil }
        let (_, minutes) = localClock(now: now, timeZone: tz)
        let sinceTarget = (minutes - target + 1440) % 1440
        let attempt = sinceTarget / attemptSpacingMinutes
        guard attempt < maxAttempts else { return nil }
        let lastAttempt = row.lastNight == night ? (row.lastAttempt ?? -1) : -1
        guard attempt > lastAttempt else { return nil }
        return NightlyDue(night: night, attempt: attempt)
    }
}
