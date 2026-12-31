import Foundation
import GrafttyProtocol
import NIO
import NIOHTTP1

// MARK: - writeHTTPResponse

private func isCompressibleHTTPContentType(_ contentType: String) -> Bool {
    let mime = contentType.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    if mime.hasPrefix("text/") { return true }
    switch mime {
    case "application/json", "application/javascript", "text/javascript",
         "application/xml", "image/svg+xml", "application/wasm":
        return true
    default:
        return false
    }
}

/// Writes a complete HTTP/1.1 response (head + body + end) on `context`
/// and closes the connection once the response has actually flushed.
///
/// Used by the one-shot `WebServer.HTTPHandler`, which responds with
/// `Connection: close`.
///
/// `clientOrigin` marks the web client's own page. `framePolicy` replaces the
/// whole policy for the one page that the web client may embed (WEB-11.3).
///
/// Chains `close` off the end-of-response flush promise rather than
/// closing synchronously after `writeAndFlush(..., promise: nil)`. NIO's
/// `close0(mode: .all)` cancels any writes still pending in
/// `PendingWritesManager` *after* closing the socket fd, so closing
/// synchronously after the flush truncates the body whenever the
/// kernel's TCP send buffer can't absorb the whole response in one pass
/// — which is the normal case on Tailscale's `utun` (MTU ~1280) and the
/// root cause of `ERR_CONTENT_LENGTH_MISMATCH` on `/app.js`.
///
/// `context.loopBound` proves to the compiler what NIO's contract
/// already guarantees: the `whenComplete` callback below runs back on
/// `context.eventLoop` — the same loop every caller of this function
/// runs on — because the promise was created from it. `ChannelHandlerContext`
/// itself isn't `Sendable`, so the explicit loop-bound wrapper documents
/// and enforces that executor relationship.
func writeHTTPResponse(
    context: ChannelHandlerContext,
    status: HTTPResponseStatus,
    body: Data,
    contentType: String,
    acceptsGzip: Bool = false,
    etag: String? = nil,
    cacheControl: String = "no-store",
    clientOrigin: WebServer.RequestOrigin? = nil,
    framePolicy: String? = nil
) {
    var payload = status == .notModified ? Data() : body
    var headers = HTTPHeaders()
    let compressible = isCompressibleHTTPContentType(contentType)
    if status != .notModified, !contentType.isEmpty {
        headers.add(name: "Content-Type", value: contentType)
    }
    if compressible {
        headers.add(name: "Vary", value: "Accept-Encoding")
    }
    if acceptsGzip,
       status != .notModified,
       body.count >= WireCompressedFrame.defaultMinimumBytes,
       compressible,
       let gzipped = try? WireCompression.gzip(body),
       gzipped.count < body.count {
        payload = gzipped
        headers.add(name: "Content-Encoding", value: "gzip")
    }
    if let etag {
        headers.add(name: "ETag", value: etag)
    }
    var policy = "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
    if let clientOrigin {
        // Ghostty fetches its bundled data: WASM and sets inline sizes and colors.
        policy += "; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'"
        policy += "; connect-src 'self' \(clientOrigin.webSocketSource) data:; img-src 'self' data:; font-src 'self'"
        policy += "; frame-src \(clientOrigin.httpsSource)\(WebPreviewFrame.path)"
    }
    if let framePolicy {
        // `frame-ancestors` in the policy names the only page that may embed this one.
        policy = framePolicy
        headers.add(name: "X-DNS-Prefetch-Control", value: "off")
    } else {
        headers.add(name: "X-Frame-Options", value: "DENY")
    }
    headers.add(name: "Referrer-Policy", value: framePolicy == nil ? "same-origin" : "no-referrer")
    headers.add(name: "Content-Security-Policy", value: policy)
    headers.add(name: "X-Content-Type-Options", value: "nosniff")
    headers.add(name: "Cache-Control", value: cacheControl)
    if status != .notModified {
        headers.add(name: "Content-Length", value: "\(payload.count)")
    }
    headers.add(name: "Connection", value: "close")
    let head = HTTPResponseHead(version: .init(major: 1, minor: 1), status: status, headers: headers)
    context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
    if !payload.isEmpty {
        var buf = context.channel.allocator.buffer(capacity: payload.count)
        buf.writeBytes(payload)
        context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buf))), promise: nil)
    }
    let loopBoundContext = context.loopBound
    let donePromise = context.eventLoop.makePromise(of: Void.self)
    context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: donePromise)
    donePromise.futureResult.whenComplete { _ in
        loopBoundContext.value.close(promise: nil)
    }
}
