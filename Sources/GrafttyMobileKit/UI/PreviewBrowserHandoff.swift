#if canImport(UIKit)
import Foundation
import GrafttyCommandUI
import os
import NIO
import NIOHTTP1
import UIKit

/// Safari cannot read Graftty's private file URL. Serve just the chosen
/// snapshot on loopback until the browser receives it or the handoff expires.
enum PreviewBrowserHandoff {
    @MainActor static func open(_ file: URL) async throws {
        let (body, contentType) = try await Task.detached {
            let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
            return (ByteBuffer(bytes: bytes), SelectableFilePreview.textContentType("text/html", bytes: bytes))
        }.value
        let delivered = OSAllocatedUnfairLock(initialState: false)
        let path = "/" + UUID().uuidString + "/preview.html"
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.parent?.closeFuture.whenComplete { [weak channel] _ in channel?.close(promise: nil) }
                return channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(Document(path: path, body: body, contentType: contentType) {
                        delivered.withLock { $0 = true }
                    })
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        defer { server.close(promise: nil) }
        guard let port = server.localAddress?.port,
              let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { throw URLError(.badURL) }

        let timer = server.eventLoop.scheduleTask(in: .seconds(30)) { server.close(promise: nil) }
        defer { timer.cancel() }
        let task = MobileBackgroundTask(name: "Open preview in browser") { server.close(promise: nil) }
        defer { task.end() }
        guard await UIApplication.shared.open(url) else { throw URLError(.cannotLoadFromNetwork) }
        try await server.closeFuture.get()
        guard delivered.withLock({ $0 }) else { throw URLError(.timedOut) }
    }

    private final class Document: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart
        let path: String
        let body: ByteBuffer
        let contentType: String
        let didSend: @Sendable () -> Void

        init(path: String, body: ByteBuffer, contentType: String, didSend: @escaping @Sendable () -> Void) {
            self.path = path
            self.body = body
            self.contentType = contentType
            self.didSend = didSend
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard case .head(let request) = unwrapInboundIn(data) else { return }
            let found = request.uri == path && (request.method == .GET || request.method == .HEAD)
            let sendDocument = found && request.method == .GET
            var headers = HTTPHeaders()
            headers.add(name: "Connection", value: "close")
            headers.add(name: "Content-Length", value: String(found ? body.readableBytes : 0))
            headers.add(name: "Content-Type", value: contentType)
            headers.add(name: "Cache-Control", value: "no-store")
            headers.add(name: "Referrer-Policy", value: "no-referrer")
            headers.add(name: "Content-Security-Policy", value: "sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline' data:; img-src data:; font-src data:; media-src data:; form-action 'none'; base-uri 'none'")
            let head = HTTPResponseHead(version: request.version, status: found ? .ok : .notFound, headers: headers)
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            if sendDocument {
                context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
            }
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { [didSend] result in
                channel.close(promise: nil)
                if sendDocument, case .success = result {
                    didSend()
                    channel.parent?.close(promise: nil)
                }
            }
        }
    }
}
#endif
