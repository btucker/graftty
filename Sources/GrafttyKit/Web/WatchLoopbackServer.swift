#if os(macOS)
import Foundation
import NIO
import NIOHTTP1
import os

/// A separate reverse-proxy upstream. It has no web UI, WebSocket upgrades,
/// pairing, or management routes. Both directions carry sealed data only.
public final class WatchLoopbackServer: Sendable {
    public typealias Respond = @Sendable (UUID, Data) async -> Data?
    private let channel: Channel
    public var port: Int? { channel.localAddress?.port }

    private init(channel: Channel) { self.channel = channel }
    deinit { channel.close(promise: nil) }

    public static func listen(port: Int, respond: @escaping Respond) async throws -> WatchLoopbackServer {
        let limit = WebServer.ConnectionLimit(maximum: 16, pendingPerPeer: 16)
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                let id = ObjectIdentifier(channel)
                guard limit.acquire(id, peer: "loopback") else {
                    return channel.eventLoop.makeFailedFuture(URLError(.resourceUnavailable))
                }
                channel.closeFuture.whenComplete { _ in limit.release(id) }
                return configure(channel, respond: respond)
            }.bind(host: "127.0.0.1", port: port).get()
        return WatchLoopbackServer(channel: listener)
    }

    private static func configure(_ channel: Channel, respond: @escaping Respond) -> EventLoopFuture<Void> {
        channel.eventLoop.makeCompletedFuture {
            let pipeline = channel.pipeline.syncOperations
            try pipeline.addHandler(WebServer.PreAuthTimeout(deadline: .seconds(15)))
            try pipeline.configureHTTPServerPipeline()
            try pipeline.addHandler(Handler(respond: respond))
        }
    }

    /// Tailcat owns the original socket. Hand separate duplicates to NIO,
    /// matching the ownership rules of DirectSSHHostServer.accept.
    public static func accept(_ socket: FileHandle, respond: @escaping Respond) async throws
        -> @Sendable () async -> Void {
        let reader = fcntl(socket.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard reader >= 0 else { throw POSIXError(.EBADF) }
        let writer = fcntl(socket.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard writer >= 0 else {
            Darwin.close(reader)
            throw POSIXError(.EBADF)
        }
        let initialized = OSAllocatedUnfairLock(initialState: false)
        do {
            let channel = try await NIOPipeBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelInitializer { channel in
                    initialized.withLock { $0 = true }
                    return configure(channel, respond: respond)
                }.takingOwnershipOfDescriptors(input: reader, output: writer).get()
            return { _ = try? await channel.closeFuture.get() }
        } catch {
            if !initialized.withLock({ $0 }) {
                Darwin.close(reader)
                Darwin.close(writer)
            }
            throw error
        }
    }

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        let respond: Respond
        var grant: UUID?
        var body = Data()
        var finished = false
        var operation: Task<Void, Never>?

        func channelInactive(context: ChannelHandlerContext) {
            operation?.cancel()
            context.fireChannelInactive()
        }

        init(respond: @escaping Respond) { self.respond = respond }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard !finished else { return }
            switch unwrapInboundIn(data) {
            case .head(let head):
                guard head.method == .POST, head.uri == "/watch/v1",
                      head.headers.first(name: "Content-Type") == "application/octet-stream",
                      let value = head.headers.first(name: "X-Graftty-Grant"), let id = UUID(uuidString: value)
                else { return reject(context) }
                grant = id
            case .body(let bytes):
                guard body.count + bytes.readableBytes <= 61_000 else { return reject(context) }
                body.append(contentsOf: bytes.readableBytesView)
            case .end:
                guard let grant else { return reject(context) }
                finished = true
                let promise = context.eventLoop.makePromise(of: Data?.self)
                let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
                promise.futureResult.whenSuccess { result in
                    writeHTTPResponse(context: bound.value, status: result == nil ? .forbidden : .ok,
                                      body: result ?? Data(), contentType: "application/octet-stream")
                }
                operation = Task { [respond, body] in promise.succeed(await respond(grant, body)) }
            }
        }

        private func reject(_ context: ChannelHandlerContext) {
            finished = true
            writeHTTPResponse(context: context, status: .badRequest, body: Data(), contentType: "application/octet-stream")
        }
    }
}
#endif
