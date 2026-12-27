import Foundation

public struct ServerConfig: Sendable {
    public static let defaultPushRelayURL = "https://betterblue-push-relay-production.up.railway.app"
    public static let serverVersion = "2026.12.4"

    public let host: String
    public let port: Int
    public let sqlitePath: String
    public let masterKeyBase64: String?
    public let bootstrapToken: String?
    public let liveActivityKeyBase64: String?
    public let pushRelayURL: String
    public let publicURL: String?
    public let accountsSeedJSON: String?
    public let accountsSeedFile: String?
    public let statusCacheTTLSeconds: TimeInterval
    public let pollTickSeconds: Int
    public let inviteTTLSeconds: TimeInterval
    public let authRateLimitMaxFailures: Int
    public let authRateLimitWindowSeconds: TimeInterval
    /// Reverse proxies in front of the server whose `X-Forwarded-For` entries are
    /// trusted (`TRUSTED_PROXY_HOPS`). 0 keys rate limits on the TCP peer address.
    public let trustedProxyHops: Int
    /// Optional single-IP header overwritten by a trusted edge proxy
    /// (`TRUSTED_CLIENT_IP_HEADER`, e.g. `X-Real-IP` on Railway). Ignored when nil.
    public let trustedClientIPHeader: String?

    public init(
        host: String = "0.0.0.0",
        port: Int = 8080,
        sqlitePath: String = "/data/server.sqlite",
        masterKeyBase64: String? = nil,
        bootstrapToken: String? = nil,
        liveActivityKeyBase64: String? = nil,
        pushRelayURL: String = ServerConfig.defaultPushRelayURL,
        publicURL: String? = nil,
        accountsSeedJSON: String? = nil,
        accountsSeedFile: String? = nil,
        statusCacheTTLSeconds: TimeInterval = 30,
        pollTickSeconds: Int = 15,
        inviteTTLSeconds: TimeInterval = 5 * 60,
        authRateLimitMaxFailures: Int = 5,
        authRateLimitWindowSeconds: TimeInterval = 60,
        trustedProxyHops: Int = 0,
        trustedClientIPHeader: String? = nil
    ) {
        self.host = host
        self.port = port
        self.sqlitePath = sqlitePath
        self.masterKeyBase64 = masterKeyBase64
        self.bootstrapToken = bootstrapToken
        self.liveActivityKeyBase64 = liveActivityKeyBase64
        self.pushRelayURL = pushRelayURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.publicURL = publicURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.accountsSeedJSON = accountsSeedJSON
        self.accountsSeedFile = accountsSeedFile
        self.statusCacheTTLSeconds = statusCacheTTLSeconds
        self.pollTickSeconds = max(5, pollTickSeconds)
        self.inviteTTLSeconds = inviteTTLSeconds
        self.authRateLimitMaxFailures = authRateLimitMaxFailures
        self.authRateLimitWindowSeconds = authRateLimitWindowSeconds
        self.trustedProxyHops = max(0, trustedProxyHops)
        self.trustedClientIPHeader = trustedClientIPHeader
    }

    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> ServerConfig {
        let host = env["HOST"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "0.0.0.0"
        let port = env["PORT"].flatMap(Int.init) ?? 8080
        let sqlitePath = env["SQLITE_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? "/data/server.sqlite"
        let masterKey = env["BETTERBLUE_MASTER_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let bootstrapToken = env["BETTERBLUE_BOOTSTRAP_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let liveActivityKey = env["BETTERBLUE_LIVE_ACTIVITY_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let relayURL = env["PUSH_RELAY_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? defaultPushRelayURL
        let publicURL = env["PUBLIC_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let accountsSeedJSON = env["BETTERBLUE_ACCOUNTS_JSON"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let explicitSeedFile = env["BETTERBLUE_ACCOUNTS_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let defaultSeedFile: String? = sqlitePath == ":memory:"
            ? nil
            : URL(fileURLWithPath: sqlitePath).deletingLastPathComponent().appendingPathComponent("accounts.json").path
        let cacheTTL = env["STATUS_CACHE_TTL_SECONDS"].flatMap(TimeInterval.init) ?? 30
        let pollTick = env["POLL_TICK_SECONDS"].flatMap(Int.init) ?? 15
        let trustedProxyHops = env["TRUSTED_PROXY_HOPS"].flatMap(Int.init) ?? 0
        let trustedClientIPHeader = env["TRUSTED_CLIENT_IP_HEADER"]?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty

        return ServerConfig(
            host: host,
            port: port,
            sqlitePath: sqlitePath,
            masterKeyBase64: masterKey,
            bootstrapToken: bootstrapToken,
            liveActivityKeyBase64: liveActivityKey,
            pushRelayURL: relayURL,
            publicURL: publicURL,
            accountsSeedJSON: accountsSeedJSON,
            accountsSeedFile: explicitSeedFile ?? defaultSeedFile,
            statusCacheTTLSeconds: cacheTTL,
            pollTickSeconds: pollTick,
            trustedProxyHops: trustedProxyHops,
            trustedClientIPHeader: trustedClientIPHeader
        )
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
