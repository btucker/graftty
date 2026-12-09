import Foundation
import GrafttyProtocol
import NIO
import NIOHTTP1
import Testing
@testable import GrafttyKit

@Suite("WebServerCompression")
struct WebServerCompressionTests {
    @Test("@spec WEB-9.12: When a client sends Accept-Encoding: gzip, writeHTTPResponse shall compress eligible text and JSON responses with Content-Encoding: gzip and preserve ETag and 304 Not Modified semantics.")
    func gzipAndETagResponses() throws {
        let jsPayload = Data(String(repeating: "function renderTerminal(row){return row.cells.join('');}\n", count: 80).utf8)

        // 1. Gzipped response when Accept-Encoding: gzip is advertised
        let gzChannel = EmbeddedChannel()
        defer { _ = try? gzChannel.finish() }
        try gzChannel.pipeline.syncOperations.addHandler(ResponseCaptureHandler())
        let gzContext = try gzChannel.pipeline.syncOperations.context(handlerType: ResponseCaptureHandler.self)
        writeHTTPResponse(
            context: gzContext,
            status: .ok,
            body: jsPayload,
            contentType: "application/javascript; charset=utf-8",
            acceptsGzip: true,
            etag: "\"abc123\"",
            cacheControl: "no-cache"
        )

        let headPart = try #require(try gzChannel.readOutbound(as: HTTPServerResponsePart.self))
        guard case .head(let head) = headPart else { Issue.record("Expected HTTP response head"); return }
        #expect(head.status == .ok)
        #expect(head.headers.first(name: "Content-Encoding") == "gzip")
        #expect(head.headers.first(name: "Vary") == "Accept-Encoding")
        #expect(head.headers.first(name: "ETag") == "\"abc123\"")
        #expect(head.headers.first(name: "Cache-Control") == "no-cache")

        let bodyPart = try #require(try gzChannel.readOutbound(as: HTTPServerResponsePart.self))
        guard case .body(.byteBuffer(let buf)) = bodyPart else { Issue.record("Expected HTTP body"); return }
        let wireBody = Data(buf.readableBytesView)
        #expect(wireBody.count * 5 < jsPayload.count) // >80% reduction
        #expect(try WireCompression.gunzip(wireBody) == jsPayload)

        // 2. 304 Not Modified omits Content-Length and Content-Type, keeps Vary and ETag
        let notModChannel = EmbeddedChannel()
        defer { _ = try? notModChannel.finish() }
        try notModChannel.pipeline.syncOperations.addHandler(ResponseCaptureHandler())
        let notModContext = try notModChannel.pipeline.syncOperations.context(handlerType: ResponseCaptureHandler.self)
        writeHTTPResponse(
            context: notModContext,
            status: .notModified,
            body: Data(),
            contentType: "application/javascript; charset=utf-8",
            acceptsGzip: true,
            etag: "W/\"abc123\"",
            cacheControl: "no-cache"
        )
        let notModHeadPart = try #require(try notModChannel.readOutbound(as: HTTPServerResponsePart.self))
        guard case .head(let notModHead) = notModHeadPart else { Issue.record("Expected 304 head"); return }
        #expect(notModHead.status == .notModified)
        #expect(notModHead.headers.first(name: "Content-Encoding") == nil)
        #expect(notModHead.headers.first(name: "Content-Length") == nil)
        #expect(notModHead.headers.first(name: "Content-Type") == nil)
        #expect(notModHead.headers.first(name: "Vary") == "Accept-Encoding")
        #expect(notModHead.headers.first(name: "ETag") == "W/\"abc123\"")
    }
}

private final class ResponseCaptureHandler: ChannelOutboundHandler {
    typealias OutboundIn = HTTPServerResponsePart
    typealias OutboundOut = HTTPServerResponsePart
}
