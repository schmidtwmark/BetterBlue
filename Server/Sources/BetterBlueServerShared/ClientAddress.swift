import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

/// Request context that carries the transport peer address and the address
/// used as the client's rate-limit identity.
///
/// `clientAddress` starts as the TCP peer address. It is only replaced by an
/// `X-Forwarded-For` entry when `ClientAddressMiddleware` is installed with
/// a non-zero number of trusted proxy hops.
public struct ClientAddressRequestContext: RequestContext, RemoteAddressRequestContext {
    public var coreContext: CoreRequestContextStorage
    public let remoteAddress: SocketAddress?
    public var clientAddress: String

    public init(source: ApplicationRequestContextSource) {
        let remoteAddress = source.channel.remoteAddress
        self.coreContext = .init(source: source)
        self.remoteAddress = remoteAddress
        self.clientAddress = ClientAddress.resolve(
            peer: remoteAddress?.ipAddress,
            forwardedFor: nil,
            trustedProxyHops: 0
        )
    }
}

public enum ClientAddress {
    /// Returns the address to key per-client rate limits on, normalised with
    /// `normalize(_:)`.
    ///
    /// With `trustedProxyHops == 0` the forwarded header is ignored and the
    /// transport peer is used. With `n > 0` the peer and the right-most
    /// `n - 1` `X-Forwarded-For` entries are treated as trusted proxies and the
    /// `n`th address from the right is returned. Entries further left were
    /// supplied by the client and are never used, so a spoofed header cannot
    /// move a client into a fresh bucket. If the header has fewer than `n`
    /// entries the configuration does not match the request, so the transport
    /// peer is used rather than an entry the client may have written.
    public static func resolve(peer: String?, forwardedFor: String?, trustedProxyHops: Int) -> String {
        let peerAddress = normalize(peer ?? "unknown")
        guard trustedProxyHops > 0, let forwardedFor else { return peerAddress }
        let forwarded = forwardedFor
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard forwarded.count >= trustedProxyHops else { return peerAddress }
        return normalize(forwarded[forwarded.count - trustedProxyHops])
    }

    /// Maps an address to the identity a client is rate limited under: an
    /// IPv4-mapped IPv6 address (`::ffff:a.b.c.d`) becomes the IPv4 address, any
    /// other IPv6 address becomes its `/64` prefix (a single subscriber is
    /// normally delegated a whole `/64`, so rotating the low bits must not yield
    /// fresh buckets), and anything that is not an IP literal is returned as is.
    public static func normalize(_ address: String) -> String {
        var text = address.trimmingCharacters(in: .whitespaces)
        if let zone = text.firstIndex(of: "%") { text = String(text[..<zone]) }
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        guard text.contains(":") else { return address }
        var parsed = in6_addr()
        guard inet_pton(AF_INET6, text, &parsed) == 1 else { return address }
        let bytes = withUnsafeBytes(of: &parsed) { Array($0) }
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            return "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
        }
        let groups = stride(from: 0, to: 8, by: 2).map {
            String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16)
        }
        return groups.joined(separator: ":") + "::/64"
    }
}

/// Lets an action run once per instance; used for one-time log warnings.
public final class OneShotFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    public init() {}

    /// Returns true for the first caller only.
    public func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// Resolves `ClientAddressRequestContext.clientAddress` from an operator-declared
/// trusted single-IP header (`TRUSTED_CLIENT_IP_HEADER`, e.g. `X-Real-IP` on Railway)
/// or `X-Forwarded-For` (`TRUSTED_PROXY_HOPS`) when behind a reverse proxy.
public struct ClientAddressMiddleware: RouterMiddleware {
    public typealias Context = ClientAddressRequestContext

    private let trustedProxyHops: Int
    private let trustedHeaderName: HTTPField.Name?
    private let proxyWarning = OneShotFlag()

    public init(trustedProxyHops: Int, trustedHeaderName: String? = nil) {
        self.trustedProxyHops = trustedProxyHops
        let trimmed = trustedHeaderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.trustedHeaderName = (trimmed?.isEmpty == false) ? HTTPField.Name(trimmed!) : nil
    }

    public func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        var context = context
        if let trustedHeaderName,
           let raw = request.headers[trustedHeaderName]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            context.clientAddress = ClientAddress.normalize(raw)
            return try await next(request, context)
        }
        if trustedProxyHops == 0,
           trustedHeaderName == nil,
           request.headers[HTTPField.Name("X-Forwarded-For")!] != nil,
           proxyWarning.claim() {
            context.logger.warning(
                "Received X-Forwarded-For from \(context.remoteAddress?.ipAddress ?? "unknown") with TRUSTED_PROXY_HOPS=0. If that address is your reverse proxy, all clients share one rate-limit bucket until TRUSTED_PROXY_HOPS or TRUSTED_CLIENT_IP_HEADER is set. If clients reach this service directly, ignore this: setting TRUSTED_PROXY_HOPS without a proxy lets clients choose their own rate-limit address."
            )
        }
        context.clientAddress = ClientAddress.resolve(
            peer: context.remoteAddress?.ipAddress,
            forwardedFor: request.headers[HTTPField.Name("X-Forwarded-For")!],
            trustedProxyHops: trustedProxyHops
        )
        return try await next(request, context)
    }
}
