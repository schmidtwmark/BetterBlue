import Foundation

public struct RelayConfig: Sendable {
    public static let defaultLatestServerVersion = "2026.12.4"
    public static let defaultLatestServerReleaseNotes: [String] = [
        "Added beta support for 12 new regions (India, Australia, New Zealand, Japan, China, Brazil, Kia Canada, and Genesis Europe).",
        "Climate Live Activities now auto-dismiss when driving, moving away from the parked location, or after 15 minutes.",
        "Fixed Europe CCI sign-in cookie handling and Kia Canada PIN verification edge cases.",
        "Switched BetterBlueServer to calendar versioning (YYYY.M.PATCH) with prebuilt multi-arch Docker images on GHCR."
    ]

    public let host: String
    public let port: Int
    public let sqlitePath: String
    public let apnsKeyPEM: String?
    public let apnsKeyID: String
    public let apnsTeamID: String
    public let apnsBundleID: String
    public let apnsEnvironment: String // "development" or "production"
    public let adminToken: String?
    public let tickIntervalSeconds: Int
    /// Reverse proxies in front of the relay whose `X-Forwarded-For` entries are
    /// trusted (`TRUSTED_PROXY_HOPS`). 0 keys rate limits on the TCP peer address.
    public let trustedProxyHops: Int
    /// Optional single-IP header overwritten by a trusted edge proxy
    /// (`TRUSTED_CLIENT_IP_HEADER`, e.g. `X-Real-IP` on Railway). Ignored when nil.
    public let trustedClientIPHeader: String?
    /// Latest recommended `BetterBlueServer` calendar version advertised on `/health`.
    public let latestServerVersion: String
    /// Concise bullet-point release notes for `latestServerVersion` advertised on `/health`.
    public let latestServerReleaseNotes: [String]

    public init(
        host: String = "0.0.0.0",
        port: Int = 8080,
        sqlitePath: String = "/data/relay.sqlite",
        apnsKeyPEM: String? = nil,
        apnsKeyID: String = "LRNJLUAH2P",
        apnsTeamID: String = "C2UW47HS8X",
        apnsBundleID: String = "com.markschmidt.BetterBlue",
        apnsEnvironment: String = "development",
        adminToken: String? = nil,
        tickIntervalSeconds: Int = 60,
        trustedProxyHops: Int = 0,
        trustedClientIPHeader: String? = nil,
        latestServerVersion: String = RelayConfig.defaultLatestServerVersion,
        latestServerReleaseNotes: [String] = RelayConfig.defaultLatestServerReleaseNotes
    ) {
        self.host = host
        self.port = port
        self.sqlitePath = sqlitePath
        self.apnsKeyPEM = apnsKeyPEM
        self.apnsKeyID = apnsKeyID
        self.apnsTeamID = apnsTeamID
        self.apnsBundleID = apnsBundleID
        self.apnsEnvironment = apnsEnvironment
        self.adminToken = adminToken
        self.tickIntervalSeconds = tickIntervalSeconds
        self.trustedProxyHops = max(0, trustedProxyHops)
        self.trustedClientIPHeader = trustedClientIPHeader
        self.latestServerVersion = latestServerVersion
        self.latestServerReleaseNotes = latestServerReleaseNotes
    }

    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> RelayConfig {
        let host = env["HOST"] ?? "0.0.0.0"
        let port = env["PORT"].flatMap(Int.init) ?? 8080
        let sqlitePath = env["SQLITE_PATH"] ?? "/data/relay.sqlite"
        let rawKey = env["APNS_KEY"].flatMap { normalizePEM($0) }
        let keyID = env["APNS_KEY_ID"] ?? "LRNJLUAH2P"
        let teamID = env["APNS_TEAM_ID"] ?? "C2UW47HS8X"
        let bundleID = env["APNS_BUNDLE_ID"] ?? "com.markschmidt.BetterBlue"
        let apnsEnv = (env["APNS_ENVIRONMENT"] ?? "development").lowercased() == "production"
            ? "production"
            : "development"
        let adminToken = env["ADMIN_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
        let tickSeconds = env["TICK_INTERVAL_SECONDS"].flatMap(Int.init).map { max(5, $0) } ?? 60
        let trustedProxyHops = env["TRUSTED_PROXY_HOPS"].flatMap(Int.init) ?? 0
        let trustedClientIPHeader = env["TRUSTED_CLIENT_IP_HEADER"].flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let latestServerVersion = env["LATEST_SERVER_VERSION"].flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } ?? defaultLatestServerVersion
        let latestServerReleaseNotes: [String] = env["LATEST_SERVER_RELEASE_NOTES"].flatMap { raw in
            let parsed = raw
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return parsed.isEmpty ? nil : parsed
        } ?? defaultLatestServerReleaseNotes

        return RelayConfig(
            host: host,
            port: port,
            sqlitePath: sqlitePath,
            apnsKeyPEM: rawKey,
            apnsKeyID: keyID,
            apnsTeamID: teamID,
            apnsBundleID: bundleID,
            apnsEnvironment: apnsEnv,
            adminToken: adminToken,
            tickIntervalSeconds: tickSeconds,
            trustedProxyHops: trustedProxyHops,
            trustedClientIPHeader: trustedClientIPHeader,
            latestServerVersion: latestServerVersion,
            latestServerReleaseNotes: latestServerReleaseNotes
        )
    }

    /// Normalizes PEM strings supplied via Railway/Docker env vars:
    /// supports raw multiline PEM, literal `\n`-escaped single-line PEM,
    /// or base64-encoded PEM.
    public static func normalizePEM(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.contains("BEGIN PRIVATE KEY") {
            return trimmed.replacingOccurrences(of: "\\n", with: "\n")
        }
        if let decoded = Data(base64Encoded: trimmed),
           let text = String(data: decoded, encoding: .utf8),
           text.contains("BEGIN PRIVATE KEY") {
            return text.replacingOccurrences(of: "\\n", with: "\n")
        }
        return trimmed.replacingOccurrences(of: "\\n", with: "\n")
    }
}
