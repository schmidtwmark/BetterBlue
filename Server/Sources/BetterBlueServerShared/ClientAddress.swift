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
    /// Returns the address to key per-client rate limits on.
    ///
    /// With `trustedProxyHops == 0` the forwarded header is ignored and the
    /// transport peer is used. With `n > 0` the peer and the right-most
    /// `n - 1` `X-Forwarded-For` entries are treated as trusted proxies and the
    /// `n`th address from the right is returned. Entries further left were
    /// supplied by the client and are never used, so a spoofed header cannot
    /// move a client into a fresh bucket.
    public static func resolve(peer: String?, forwardedFor: String?, trustedProxyHops: Int) -> String {
        let peerAddress = peer ?? "unknown"
        guard trustedProxyHops > 0, let forwardedFor else { return peerAddress }
        let forwarded = forwardedFor
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // Hop chain from the nearest proxy outwards: peer, then XFF right to left.
        let chain = [peerAddress] + forwarded.reversed()
        return chain[min(trustedProxyHops, chain.count - 1)]
    }
}

/// Resolves `ClientAddressRequestContext.clientAddress` from `X-Forwarded-For`
/// when the operator has declared trusted proxy hops in front of the server.
public struct ClientAddressMiddleware: RouterMiddleware {
    public typealias Context = ClientAddressRequestContext

    private let trustedProxyHops: Int

    public init(trustedProxyHops: Int) {
        self.trustedProxyHops = trustedProxyHops
    }

    public func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        var context = context
        context.clientAddress = ClientAddress.resolve(
            peer: context.remoteAddress?.ipAddress,
            forwardedFor: request.headers[HTTPField.Name("X-Forwarded-For")!],
            trustedProxyHops: trustedProxyHops
        )
        return try await next(request, context)
    }
}
