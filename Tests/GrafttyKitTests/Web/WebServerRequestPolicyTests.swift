import NIO
import NIOHTTP1
import Testing
@testable import GrafttyKit

struct WebServerRequestPolicyTests {
    @Test func originAndHostMustMatchConfiguredHTTPSAuthority() {
        let origin = WebServer.RequestOrigin(host: "mac.example.test", port: 8799)
        let headers = HTTPHeaders([
            ("Host", "Mac.Example.Test:8799"),
            ("Origin", "https://mac.example.test:8799"),
            ("Sec-Fetch-Site", "same-origin"),
            ("X-Graftty-Request", "1"),
            ("Content-Type", "application/json")
        ])
        #expect(origin.permitsMutation(headers))
        #expect(origin.permitsCredentialRequest(headers))
        #expect(WebServer.RequestOrigin.isJSON(headers))

        for name in ["Host", "Origin", "Sec-Fetch-Site", "X-Graftty-Request"] {
            var missing = headers
            missing.remove(name: name)
            #expect(!origin.permitsMutation(missing))

            var duplicate = headers
            duplicate.add(name: name, value: headers[name][0])
            #expect(!origin.permitsMutation(duplicate))
        }

        for (name, value) in [
            ("Host", "mac.example.test"),
            ("Origin", "https://mac.example.test"),
            ("Origin", "https://mac.example.test:8799/"),
            ("Origin", "null"),
            ("Sec-Fetch-Site", "same-site")
        ] {
            var mismatched = headers
            mismatched.replaceOrAdd(name: name, value: value)
            #expect(!origin.permitsMutation(mismatched))
            #expect(!origin.permitsCredentialRequest(mismatched))
        }

        for contentType in ["text/plain", "application/x-www-form-urlencoded", "multipart/form-data"] {
            #expect(!WebServer.RequestOrigin.isJSON(HTTPHeaders([("Content-Type", contentType)])))
        }
        #expect(WebServer.RequestOrigin(host: "mac.example.test", port: 443).matchesOrigin(in:
            HTTPHeaders([("Origin", "https://mac.example.test")])
        ))
    }

    @Test func webSocketCredentialIsBoundToTheServerInstance() {
        let credential = WebServer.WebSocketCredential()
        let protocols = HTTPHeaders([("Sec-WebSocket-Protocol", "graftty, graftty-auth.\(credential.token)")])
        #expect(credential.matchesProtocol(in: protocols))
        #expect(!WebServer.WebSocketCredential().matchesProtocol(in: protocols))
        #expect(!credential.matchesProtocol(in: HTTPHeaders([("Sec-WebSocket-Protocol", "graftty")])))
        #expect(!credential.matchesProtocol(in: HTTPHeaders([("Sec-WebSocket-Protocol", "graftty-auth.\(credential.token)")])))
    }

    @Test func webSocketTargetNamesExactlyOnePane() {
        #expect(WebServer.webSocketSession(in: "/ws?session=demo%20pane") == "demo pane")
        for target in ["/ws", "/ws/extra?session=a", "/ws?session=", "/ws?session=a&session=b", "/ws?session=%ZZ"] {
            #expect(WebServer.webSocketSession(in: target) == nil)
        }
    }

    @Test("@spec WEB-2.8: While the web server is listening, the application shall cap total connections and pending connections per peer IP, and shall close pending connections that exceed the idle timeout or deadline.")
    func limitsConnectionsAndClosesTimedOutChannels() throws {
        let limit = WebServer.ConnectionLimit(maximum: 3, pendingPerPeer: 1)
        let channels = (0..<4).map { _ in EmbeddedChannel() }
        defer { channels.forEach { _ = try? $0.finish() } }
        let ids = channels.map(ObjectIdentifier.init)
        #expect(limit.acquire(ids[0], peer: "first"))
        #expect(!limit.acquire(ids[1], peer: "first"))
        #expect(limit.acquire(ids[2], peer: "second"))
        limit.finishPending(ids[0])
        #expect(limit.acquire(ids[1], peer: "first"))
        #expect(!limit.acquire(ids[3], peer: "third"))
        limit.release(ids[2])
        #expect(limit.acquire(ids[3], peer: "third"))

        let address = try SocketAddress(ipAddress: "127.0.0.1", port: 8799)
        let idle = EmbeddedChannel()
        defer { _ = try? idle.finish() }
        try idle.connect(to: address).wait()
        try idle.pipeline.syncOperations.addHandler(WebServer.PreAuthTimeout(deadline: .seconds(20)))
        idle.pipeline.fireUserInboundEventTriggered(IdleStateHandler.IdleStateEvent.read)
        #expect(!idle.isActive)

        let deadline = EmbeddedChannel()
        defer { _ = try? deadline.finish() }
        try deadline.connect(to: address).wait()
        try deadline.pipeline.syncOperations.addHandler(
            IdleStateHandler(readTimeout: .seconds(10)), name: WebServer.PreAuthTimeout.idleHandlerName
        )
        try deadline.pipeline.syncOperations.addHandler(
            WebServer.PreAuthTimeout(deadline: .seconds(20)), name: WebServer.PreAuthTimeout.handlerName
        )
        WebServer.PreAuthTimeout.removeReadIdle(from: deadline)
        #expect((try? deadline.pipeline.syncOperations.context(name: WebServer.PreAuthTimeout.idleHandlerName)) == nil)
        deadline.embeddedEventLoop.advanceTime(by: .seconds(19))
        #expect(deadline.isActive)
        deadline.embeddedEventLoop.advanceTime(by: .seconds(1))
        #expect(!deadline.isActive)
    }
}
