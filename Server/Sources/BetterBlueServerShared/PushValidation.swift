import Foundation

public enum PushValidation {
    /// Hex-encoded APNs device or Live Activity token (32–400 hex characters).
    public static func isValidPushToken(_ token: String?) -> Bool {
        guard let token else { return false }
        let count = token.count
        guard count >= 32 && count <= 400 else { return false }
        return token.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)   // 0-9
                || (scalar.value >= 65 && scalar.value <= 70) // A-F
                || (scalar.value >= 97 && scalar.value <= 102) // a-f
        }
    }

    /// Strips control characters and truncates untrusted strings before logging.
    public static func sanitizeForLog(_ value: String, maxLength: Int = 64) -> String {
        let cleaned = value.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        }
        return String(String.UnicodeScalarView(cleaned).prefix(maxLength))
    }

    /// Parses `"HH:mm"` (24-hour) into minutes since midnight, or `nil` if invalid.
    public static func parseClockTime(_ time: String?) -> Int? {
        guard let time, time.count == 5 else { return nil }
        let parts = time.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0].count == 2, parts[1].count == 2,
              let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute) else {
            return nil
        }
        return hour * 60 + minute
    }

    public static func isValidTimeZone(_ identifier: String?) -> Bool {
        guard let identifier, !identifier.isEmpty, identifier.count <= 64 else { return false }
        return TimeZone(identifier: identifier) != nil
    }

    /// Rounds an untrusted JSON number and converts it to `T`, or returns `nil`
    /// when it is NaN, infinite, or outside `T`'s range. Use this instead of
    /// `T(value)`, which stops the process on such values.
    public static func integer<T: BinaryInteger>(
        _ value: Double,
        rounding rule: FloatingPointRoundingRule = .toNearestOrAwayFromZero
    ) -> T? {
        T(exactly: value.rounded(rule))
    }
}

/// Sliding-window in-memory rate limiter for protecting public relay and
/// pairing endpoints against abuse or brute-force attempts.
public actor SlidingWindowRateLimiter {
    private let maxRequests: Int
    private let windowSeconds: TimeInterval
    private var hits: [String: [Date]] = [:]
    private var lastPrune: Date = .distantPast

    public init(maxRequests: Int, windowSeconds: TimeInterval) {
        self.maxRequests = maxRequests
        self.windowSeconds = windowSeconds
    }

    /// Records an attempt for `key` and returns `true` if allowed, `false` if rate-limited.
    public func allow(key: String, now: Date = Date()) -> Bool {
        isAllowed(key: key, now: now, record: true)
    }

    /// Checks whether `key` is currently below the rate limit, optionally recording a hit.
    public func isAllowed(key: String, now: Date = Date(), record: Bool) -> Bool {
        let cutoff = now.addingTimeInterval(-windowSeconds)
        if now.timeIntervalSince(lastPrune) >= windowSeconds {
            prune(before: cutoff)
            lastPrune = now
        }
        var timestamps = (hits[key] ?? []).filter { $0 > cutoff }
        guard timestamps.count < maxRequests else {
            hits[key] = timestamps
            return false
        }
        if record {
            timestamps.append(now)
            hits[key] = timestamps
        }
        return true
    }

    /// Removes one hit recorded for `key` at `now`, undoing an earlier `allow(key:now:)`.
    public func refund(key: String, now: Date) {
        guard var timestamps = hits[key], let index = timestamps.lastIndex(of: now) else { return }
        timestamps.remove(at: index)
        hits[key] = timestamps.isEmpty ? nil : timestamps
    }

    private func prune(before cutoff: Date) {
        for (key, timestamps) in hits {
            let kept = timestamps.filter { $0 > cutoff }
            if kept.isEmpty {
                hits.removeValue(forKey: key)
            } else {
                hits[key] = kept
            }
        }
    }
}
