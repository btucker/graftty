#if os(macOS)
import Foundation
import NIO
import NIOHTTP1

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
                return channel.eventLoop.makeCompletedFuture {
                    let pipeline = channel.pipeline.syncOperations
                    try pipeline.addHandler(WebServer.PreAuthTimeout(deadline: .seconds(15)))
                    try pipeline.configureHTTPServerPipeline()
                    try pipeline.addHandler(Handler(respond: respond))
                }
            }.bind(host: "127.0.0.1", port: port).get()
        return WatchLoopbackServer(channel: listener)
    }

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        let respond: Respond
        var grant: UUID?
        var body = Data()
        var finished = false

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
                Task { [respond, body] in promise.succeed(await respond(grant, body)) }
            }
        }

        private func reject(_ context: ChannelHandlerContext) {
            finished = true
            writeHTTPResponse(context: context, status: .badRequest, body: Data(), contentType: "application/octet-stream")
        }
    }
}
#endif
