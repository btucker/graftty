import Foundation
import GrafttyProtocol
import NIOCore
import NIOEmbedded
import NIOHTTP1
import Testing
@testable import GrafttyKit

@Suite("WebServer - file previews")
struct WebPreviewTests {
    @Test("@spec WEB-11.1: When a browser lists a worktree's files, the application shall return only the unexpired files offered in that worktree that name no recipient, and shall omit links and files addressed to a paired device.")
    func listsOnlyFilesWithoutARecipient() async throws {
        let store = RemoteOpenStore()
        let phone = RemoteDeviceID.generate()
        let start = Date()
        let shared = try await store.publishPreviews([.init(filename: "plan.html", bytes: Data("<p>".utf8))], worktree: "/r/wt",
                                                     paneSessionName: "a", ownerDeviceID: nil, now: start)
        let opened = try await store.offerSnapshot(bytes: Data([1]), filename: "log.txt", worktree: "/r/wt", now: start)
        let addressed = try await store.publishPreviews([.init(filename: "secret.md", bytes: Data([2]))], worktree: "/r/wt",
                                                        paneSessionName: "b", ownerDeviceID: phone, now: start)
        _ = try await store.offer(file: #require(URL(string: "http://localhost:3000")), worktree: "/r/wt",
                                  browserOwnerClientID: DisplayClientID("ssh-\(phone.value)-\(UUID().uuidString)"), now: start)
        _ = try await store.publishPreviews([.init(filename: "other.md", bytes: Data([3]))], worktree: "/r/other",
                                            paneSessionName: "c", ownerDeviceID: nil, now: start)

        #expect(Set(await store.filesForBrowsers(worktree: "/r/wt", now: start).map(\.id)) == Set((shared + [opened]).map(\.id)))
        await #expect(throws: RemoteOpenStore.Failure.self) {
            try await store.fileForBrowsers(id: addressed[0].id, worktree: "/r/wt", now: start)
        }
        // A delivery ends after 15 minutes. Then every device can list the stored preview (REMOTE-13.83).
        let later = start.addingTimeInterval(901)
        #expect(Set(await store.filesForBrowsers(worktree: "/r/wt", now: later).map(\.id)) == Set((shared + addressed).map(\.id)))
    }

    @Test func returnsAWholeFileLargerThanOneChunk() async throws {
        let store = RemoteOpenStore()
        let bytes = Data((0..<(RemoteOpenOffer.chunkBytes * 2 + 7)).map { UInt8(truncatingIfNeeded: $0) })
        let offers = try await store.publishPreviews([.init(filename: "a.bin", bytes: bytes), .init(filename: "empty", bytes: Data())],
                                                     worktree: "/r/wt", paneSessionName: "a", ownerDeviceID: nil)
        #expect(try await store.fileForBrowsers(id: offers[0].id, worktree: "/r/wt") == bytes)
        #expect(try await store.fileForBrowsers(id: offers[1].id, worktree: "/r/wt").isEmpty)
    }

    @Test("@spec WEB-11.2: When a browser reads a file, the application shall accept only the ID of a file it may list in the named worktree, and shall never interpret request text as a host path.")
    func neverReadsAHostPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("web-preview-\(UUID().uuidString)")
        let catalog = root.appendingPathComponent("catalog")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A UUID-named file beside the catalog is the nearest thing to a target that an ID could name.
        let stray = UUID()
        try Data("private".utf8).write(to: root.appendingPathComponent(stray.uuidString))
        let store = RemoteOpenStore(previewDirectory: catalog)
        let offer = try #require(try await store.publishPreviews([.init(filename: "a.md", bytes: Data("shared".utf8))], worktree: "/r/wt",
                                                                 paneSessionName: "a", ownerDeviceID: nil).first)
        try Data("private".utf8).write(to: catalog.appendingPathComponent(stray.uuidString))

        #expect(try await store.fileForBrowsers(id: offer.id, worktree: "/r/wt") == Data("shared".utf8))
        await #expect(throws: RemoteOpenStore.Failure.self) { try await store.fileForBrowsers(id: stray, worktree: "/r/wt") }
        for worktree in ["/r/other/../wt", "/r/wt/", "/r/wt/.", "/r", "", root.path, "../wt"] {
            #expect(await store.filesForBrowsers(worktree: worktree).isEmpty, "\(worktree)")
            await #expect(throws: RemoteOpenStore.Failure.self, "\(worktree)") {
                try await store.fileForBrowsers(id: offer.id, worktree: worktree)
            }
        }
        for id in ["../index.json", "..%2Findex.json", "/etc/passwd", offer.id.uuidString + "/../index.json", ""] {
            let body = try JSONSerialization.data(withJSONObject: ["worktreeID": "/r/wt", "id": id])
            #expect(throws: DecodingError.self, "\(id)") { try JSONDecoder().decode(WebPreviewReadRequest.self, from: body) }
        }
    }

    private static func headers(_ write: (ChannelHandlerContext) -> Void) throws -> HTTPHeaders {
        let channel = EmbeddedChannel()
        defer { _ = try? channel.finish() }
        final class Probe: ChannelInboundHandler { typealias InboundIn = Any }
        try channel.pipeline.syncOperations.addHandler(Probe(), name: "probe")
        write(try channel.pipeline.syncOperations.context(name: "probe"))
        guard case .head(let head) = try #require(try channel.readOutbound(as: HTTPServerResponsePart.self)) else {
            throw NSError(domain: "test", code: 1)
        }
        return head.headers
    }

    private static func directives(_ headers: HTTPHeaders) throws -> [String: String] {
        let policies = headers["Content-Security-Policy"]
        #expect(policies.count == 1)
        return Dictionary(uniqueKeysWithValues: try #require(policies.first).components(separatedBy: "; ").map { directive in
            let words = directive.split(separator: " ", maxSplits: 1).map(String.init)
            return (words[0], words.count > 1 ? words[1] : "")
        })
    }

    private static let origin = WebServer.RequestOrigin(host: "mac.example.test", port: 8799)

    @Test("@spec WEB-11.3: The application shall render agent-made HTML only in a frame whose Content-Security-Policy gives it an opaque origin, allows inline scripts and embedded data, blocks every HTTP and WebSocket request, and lets only the web client embed it.")
    func previewFrameIsSealed() throws {
        let headers = try Self.headers { WebPreviewFrame.respond(context: $0, origin: Self.origin) }
        #expect(try Self.directives(headers) == [
            "sandbox": "allow-scripts",
            "default-src": "'none'",
            "script-src": "'unsafe-inline'",
            "style-src": "'unsafe-inline' data:",
            "img-src": "data:",
            "font-src": "data:",
            "media-src": "data:",
            "base-uri": "'none'",
            "form-action": "'none'",
            "frame-ancestors": "https://mac.example.test:8799",
        ])
        // DENY would also stop the web client from embedding the frame.
        #expect(headers["X-Frame-Options"].isEmpty)
        #expect(headers["X-Content-Type-Options"] == ["nosniff"])
        #expect(headers["Referrer-Policy"] == ["no-referrer"])
        #expect(headers["Cache-Control"] == ["no-store"])
    }

    @Test("@spec WEB-11.4: The web client's Content-Security-Policy shall let its frames load only the empty preview frame, so that a preview cannot navigate its frame to another host route or site.")
    func webClientFramesOnlyThePreviewFrame() throws {
        let headers = try Self.headers {
            writeHTTPResponse(context: $0, status: .ok, body: Data(), contentType: "text/html", clientOrigin: Self.origin)
        }
        let directives = try Self.directives(headers)
        #expect(directives["frame-src"] == "https://mac.example.test:8799/preview-frame")
        #expect(directives["frame-ancestors"] == "'none'")
        #expect(directives["script-src"] == "'self' 'wasm-unsafe-eval'")
        #expect(headers["X-Frame-Options"] == ["DENY"])
    }
}

#if os(macOS)
@Suite("WebServer - file preview endpoints", .serialized)
struct WebPreviewEndpointTests {
    private static func withServer(_ store: RemoteOpenStore?, allowed: Bool = true, _ body: (Int) async throws -> Void) async throws {
        let config = WebServer.Config(port: 0, zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: URL(fileURLWithPath: "/tmp"),
                                      previewStore: store)
        let server = WebServer(config: config, auth: .init(isAllowed: { _ in allowed }),
                               bindAddresses: ["127.0.0.1"], tlsProvider: try makeTestTLSProvider())
        try await server.startAsync()
        guard case let .listening(_, port) = server.status else { throw NSError(domain: "test", code: 1) }
        do { try await body(port) } catch { await server.stopAsync(); throw error }
        await server.stopAsync()
    }

    private static func post(_ path: String, port: Int, _ body: [String: String],
                             headers: [String: String?] = [:]) async throws -> (HTTPURLResponse, Data) {
        var request = fixtureJSONPost(to: URL(string: "https://localhost:\(port)\(path)")!)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await trustAllData(for: request)
        return (response as! HTTPURLResponse, data)
    }

    private static func storeWithHTML() async throws -> (RemoteOpenStore, RemoteOpenOffer) {
        let store = RemoteOpenStore()
        let offers = try await store.publishPreviews([.init(filename: "plan.html", bytes: Data("<script>1</script>".utf8))],
                                                     worktree: "/r/wt", paneSessionName: "a", ownerDeviceID: nil)
        return (store, try #require(offers.first))
    }

    @Test func listsAndReadsWithoutServingADocument() async throws {
        if skipInCI() { return }
        let (store, offer) = try await Self.storeWithHTML()
        try await Self.withServer(store) { port in
            let (listed, data) = try await Self.post("/host/previews", port: port, ["worktreeID": "/r/wt"])
            #expect(listed.statusCode == 200)
            #expect(try JSONDecoder().decode([RemoteOpenOffer].self, from: data) == [offer])

            let read = ["worktreeID": "/r/wt", "id": offer.id.uuidString]
            let (response, bytes) = try await Self.post("/host/previews/read", port: port, read)
            #expect(response.statusCode == 200)
            #expect(bytes == Data("<script>1</script>".utf8))
            #expect(response.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
            #expect(response.value(forHTTPHeaderField: "X-Content-Type-Options") == "nosniff")

            let (missing, _) = try await Self.post("/host/previews/read", port: port, ["worktreeID": "/r/other", "id": offer.id.uuidString])
            #expect(missing.statusCode == 404)
            let (malformed, _) = try await Self.post("/host/previews/read", port: port, ["worktreeID": "/r/wt", "id": "../index.json"])
            #expect(malformed.statusCode == 400)
            // Nothing serves the file to a plain navigation.
            for path in ["/host/previews", "/host/previews/read?worktreeID=%2Fr%2Fwt&id=\(offer.id.uuidString)"] {
                let (_, get) = try await trustAllData(from: URL(string: "https://localhost:\(port)\(path)")!)
                #expect((get as? HTTPURLResponse)?.statusCode == 405, "\(path)")
            }
        }
        try await Self.withServer(nil) { port in
            let (response, _) = try await Self.post("/host/previews", port: port, ["worktreeID": "/r/wt"])
            #expect(response.statusCode == 503)
        }
    }

    @Test("@spec WEB-11.5: If a preview request comes from another user, another site or a preview's own opaque origin, then the application shall refuse it with 403.")
    func refusesOtherOriginsAndUsers() async throws {
        if skipInCI() { return }
        let (store, offer) = try await Self.storeWithHTML()
        let read = ["worktreeID": "/r/wt", "id": offer.id.uuidString]
        try await Self.withServer(store) { port in
            let forged: [[String: String?]] = [
                ["Origin": "null"], ["Origin": nil], ["Origin": "https://evil.example"], ["Sec-Fetch-Site": "cross-site"],
                ["X-Graftty-Request": nil], ["Host": "evil.example"],
            ]
            for path in ["/host/previews", "/host/previews/read"] {
                for headers in forged {
                    let (response, _) = try await Self.post(path, port: port, read, headers: headers)
                    #expect(response.statusCode == 403, "\(path) \(headers)")
                }
            }
            var frame = URLRequest(url: URL(string: "https://localhost:\(port)/preview-frame")!)
            let (page, ok) = try await trustAllData(for: frame)
            #expect((ok as? HTTPURLResponse)?.statusCode == 200)
            #expect((ok as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Security-Policy")?.hasPrefix("sandbox allow-scripts;") == true)
            #expect(!String(decoding: page, as: UTF8.self).contains("<script>1</script>"))
            frame.setValue("evil.example", forHTTPHeaderField: "Host")
            let (_, refused) = try await trustAllData(for: frame)
            #expect((refused as? HTTPURLResponse)?.statusCode == 403)
        }
        try await Self.withServer(store, allowed: false) { port in
            for path in ["/host/previews", "/host/previews/read"] {
                let (response, _) = try await Self.post(path, port: port, read)
                #expect(response.statusCode == 403)
            }
            let (_, response) = try await trustAllData(from: URL(string: "https://localhost:\(port)/preview-frame")!)
            #expect((response as? HTTPURLResponse)?.statusCode == 403)
        }
    }
}
#endif
