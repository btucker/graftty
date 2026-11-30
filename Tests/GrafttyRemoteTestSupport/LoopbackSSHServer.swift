#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH

/// In-process NIOSSH server bound to `127.0.0.1:0` on SwiftNIO's shared event
/// loop group. Used across test targets to exercise real `DirectSSHHostConnection`
/// and NIOSSH channel flows in milliseconds without WebRTC.
public final class LoopbackSSHServer: Sendable {
    public let port: Int
    private let channel: any Channel
    private let acceptedChannels: NIOLockedValueBox<[any Channel]>

    private init(port: Int, channel: any Channel, acceptedChannels: NIOLockedValueBox<[any Channel]>) {
        self.port = port
        self.channel = channel
        self.acceptedChannels = acceptedChannels
    }

    public static func start(
        hostKey: Curve25519.Signing.PrivateKey,
        userAuthDelegate: @escaping @Sendable () -> any NIOSSHServerUserAuthenticationDelegate,
        childChannelInitializer: (@Sendable (any Channel, SSHChannelType) -> EventLoopFuture<Void>)? = nil
    ) async throws -> LoopbackSSHServer {
        let accepted = NIOLockedValueBox<[any Channel]>([])
        let serverChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                accepted.withLockedValue { $0.append(channel) }
                return channel.eventLoop.makeCompletedFuture {
                    let config = SSHServerConfiguration(
                        hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
                        userAuthDelegate: userAuthDelegate()
                    )
                    let handler = NIOSSHHandler(
                        role: .server(config),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: childChannelInitializer
                    )
                    try channel.pipeline.syncOperations.addHandler(handler)
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        guard let port = serverChannel.localAddress?.port else {
            try? await serverChannel.close().get()
            throw URLError(.cannotFindHost)
        }
        return LoopbackSSHServer(port: port, channel: serverChannel, acceptedChannels: accepted)
    }

    public func closeAcceptedClients() async {
        let clients = acceptedChannels.withLockedValue { list -> [any Channel] in
            let copy = list
            list.removeAll()
            return copy
        }
        for client in clients {
            try? await client.close().get()
        }
    }

    public func stop() async {
        await closeAcceptedClients()
        try? await channel.close().get()
    }
}

/// Simple server user-auth delegate that accepts every public-key offer and
/// optionally counts completed authentications.
public final class AcceptAllSSHUserAuthDelegate: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
    public let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .publicKey
    private let onAuthenticate: (@Sendable (String, NIOSSHPublicKey) -> Bool)?

    public init(onAuthenticate: (@Sendable (String, NIOSSHPublicKey) -> Bool)? = nil) {
        self.onAuthenticate = onAuthenticate
    }

    public func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        guard case .publicKey(let offer) = request.request else {
            responsePromise.succeed(.failure)
            return
        }
        let allowed = onAuthenticate?(request.username, offer.publicKey) ?? true
        responsePromise.succeed(allowed ? .success : .failure)
    }
}

/// Test-only `@unchecked Sendable` wrapper for non-Sendable NIO pipeline
/// handles (`NIOSSHHandler`) returned across event-loop channel initializers.
public struct UnsafeSendable<Value>: @unchecked Sendable {
    public let value: Value
    public init(_ value: Value) { self.value = value }
}

/// A connected loopback TCP channel pair on SwiftNIO's shared event-loop group
/// for tests that configure both client and server `NIOSSHHandler` pipelines directly.
public final class LoopbackTCPChannelPair: Sendable {
    public let clientChannel: any Channel
    private let listener: any Channel
    private let serverChannelBox: NIOLockedValueBox<(any Channel)?>

    private init(
        clientChannel: any Channel,
        listener: any Channel,
        serverChannelBox: NIOLockedValueBox<(any Channel)?>
    ) {
        self.clientChannel = clientChannel
        self.listener = listener
        self.serverChannelBox = serverChannelBox
    }

    public static func start(
        configureServer: @escaping @Sendable (any Channel) -> EventLoopFuture<Void>,
        configureClient: @escaping @Sendable (any Channel) -> EventLoopFuture<Void>
    ) async throws -> LoopbackTCPChannelPair {
        let serverChannelBox = NIOLockedValueBox<(any Channel)?>(nil)
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .childChannelInitializer { channel in
                serverChannelBox.withLockedValue { $0 = channel }
                return configureServer(channel)
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        guard let port = listener.localAddress?.port else {
            try? await listener.close().get()
            throw URLError(.cannotFindHost)
        }
        do {
            let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
                .channelInitializer(configureClient)
                .connect(host: "127.0.0.1", port: port)
                .get()
            return LoopbackTCPChannelPair(
                clientChannel: client,
                listener: listener,
                serverChannelBox: serverChannelBox
            )
        } catch {
            try? await listener.close().get()
            throw error
        }
    }

    public func close() async {
        try? await clientChannel.close().get()
        let serverChannel = serverChannelBox.withLockedValue { $0 }
        try? await serverChannel?.close().get()
        try? await listener.close().get()
    }
}
