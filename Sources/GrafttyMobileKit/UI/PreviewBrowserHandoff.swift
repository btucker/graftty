#if canImport(UIKit)
import Foundation
import NIO
import NIOHTTP1
import UIKit

/// Safari cannot read Graftty's private file URL. Serve just the chosen
/// snapshot on loopback until the browser receives it or the handoff expires.
enum PreviewBrowserHandoff {
    @MainActor static func open(_ file: URL) async throws {
        let document = try Data(contentsOf: file, options: .mappedIfSafe)
        let path = "/" + UUID().uuidString + "/preview.html"
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.parent?.closeFuture.whenComplete { [weak channel] _ in channel?.close(promise: nil) }
                return channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(Document(path: path, bytes: document))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        defer { server.close(promise: nil) }
        guard let port = server.localAddress?.port,
              let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { throw URLError(.badURL) }

        let timer = server.eventLoop.scheduleTask(in: .seconds(30)) { server.close(promise: nil) }
        defer { timer.cancel() }
        let app = UIApplication.shared
        let task = app.beginBackgroundTask(withName: "Open preview in browser") { server.close(promise: nil) }
        defer { if task != .invalid { app.endBackgroundTask(task) } }
        guard await app.open(url) else { throw URLError(.cannotLoadFromNetwork) }
        try await server.closeFuture.get()
    }

    private final class Document: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart
        let path: String
        let bytes: Data

        init(path: String, bytes: Data) {
            self.path = path
            self.bytes = bytes
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard case .head(let request) = unwrapInboundIn(data) else { return }
            let found = request.uri == path && (request.method == .GET || request.method == .HEAD)
            let sendDocument = found && request.method == .GET
            var headers = HTTPHeaders()
            headers.add(name: "Connection", value: "close")
            headers.add(name: "Content-Length", value: String(found ? bytes.count : 0))
            headers.add(name: "Content-Type", value: "text/html")
            headers.add(name: "Cache-Control", value: "no-store")
            headers.add(name: "Referrer-Policy", value: "no-referrer")
            headers.add(name: "Content-Security-Policy", value: "sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline' data:; img-src data:; font-src data:; media-src data:; form-action 'none'; base-uri 'none'")
            let head = HTTPResponseHead(version: request.version, status: found ? .ok : .notFound, headers: headers)
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            if sendDocument {
                let body = context.channel.allocator.buffer(bytes: bytes)
                context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
            }
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { result in
                channel.close(promise: nil)
                if sendDocument, case .success = result { channel.parent?.close(promise: nil) }
            }
        }
    }
}
#endif
