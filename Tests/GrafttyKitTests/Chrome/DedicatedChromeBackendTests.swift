#if os(macOS)
import Foundation
import GrafttyProtocol
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing
@testable import GrafttyKit

private final class ChromeSmokePage: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let redirect: EventLoopFuture<String>?
    private let onRequest: @Sendable () -> Void

    init(redirect: EventLoopFuture<String>? = nil, onRequest: @escaping @Sendable () -> Void = {}) {
        self.redirect = redirect
        self.onRequest = onRequest
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .end = unwrapInboundIn(data) else { return }
        onRequest()
        if let redirect {
            let channel = context.channel
            redirect.hop(to: channel.eventLoop).whenSuccess { location in
                let headers = HTTPHeaders([("Location", location), ("Content-Length", "0")])
                channel.write(HTTPServerResponsePart.head(.init(version: .http1_1, status: .found, headers: headers)), promise: nil)
                channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
            }
            return
        }
        let html = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{margin:0;height:4000px}input{position:absolute;left:0;top:0;width:300px;height:60px}i{position:fixed;top:80px;animation:a .3s infinite alternate}@keyframes a{to{transform:translateX(80px)}}</style>
        <input id="field"><i>stream</i><script>window.keys=[];field.addEventListener('keydown',e=>keys.push(e.key));</script>
        """
        let body = context.channel.allocator.buffer(string: html)
        let headers = HTTPHeaders([("Content-Type", "text/html"), ("Content-Length", String(body.readableBytes))])
        context.write(wrapOutboundOut(.head(.init(version: .http1_1, status: .ok, headers: headers))), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}

@Suite(.serialized)
struct DedicatedChromeBackendTests {
    @Test("@spec CHROME-1.21: If the dedicated Chrome child does not exit after the debugging pipe closes, then the application shall terminate and reap that child.", .timeLimit(.minutes(1)))
    func reapsChildThatIgnoresPipeEOF() async throws {
        let pipe = try ChromeDebugPipe.launch(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["60"])
        pipe.stop()
        #expect(await pipe.waitForExit())
    }

    @Test("@spec CHROME-1.20: When dedicated Chrome follows an HTTP redirect, the application shall enforce the same destination policy used for its initial connection.", .timeLimit(.minutes(1)))
    func blocksUnapprovedRedirect() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent("graftty-chrome-redirect-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = DedicatedChromeBackend(testProfile: directory, allowLoopback: false)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let destination = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            channel.pipeline.configureHTTPServerPipeline().flatMap {
                channel.pipeline.addHandler(ChromeSmokePage {
                    Issue.record("Chrome reached the unapproved redirect destination")
                })
            }
        }.bind(host: "127.0.0.1", port: 0).get()
        let destinationURL = "http://127.0.0.1:\(try #require(destination.localAddress?.port))/"
        let redirect: Channel
        do {
            // An immediate 302 can replace the document with Chrome's error
            // page during DevTools attachment. Release it once launch returns.
            do {
                let location = group.next().makePromise(of: String.self)
                defer { location.succeed(destinationURL) }
                redirect = try await ServerBootstrap(group: group).childChannelInitializer { channel in
                    channel.pipeline.configureHTTPServerPipeline().flatMap {
                        channel.pipeline.addHandler(ChromeSmokePage(redirect: location.futureResult))
                    }
                }.bind(host: "127.0.0.1", port: 0).get()
                let redirectPort = try #require(redirect.localAddress?.port)
                await backend.setLocalDestinationAuthorization {
                    Int($0.port) == redirectPort ? $0.numericHost : nil
                }
                _ = try await backend.perform(.launch(url: "http://127.0.0.1:\(redirectPort)/"), authorize: { true })
            }
            try await expectValue("location.href", equals: "chrome-error://chromewebdata/", backend: backend)
        } catch {
            await backend.shutdown()
            try? await group.shutdownGracefully()
            throw error
        }
        await backend.shutdown()
        try await redirect.close().get()
        try await destination.close().get()
        try await group.shutdownGracefully()
    }

    @Test("@spec CHROME-1.18: When a dedicated Chrome process is still starting, the application shall allow up to fifteen seconds for the DevTools pipe to respond while honoring cancellation and detecting process exit.", .timeLimit(.minutes(1)))
    func slowColdLaunch() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent("graftty-slow-chrome-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let launcher = root.appendingPathComponent("chrome")
        // Delay the real process beyond the old five-second startup limit.
        // exec preserves the PID so production cleanup still owns Chrome.
        try """
        #!/bin/sh
        /bin/sleep 6
        exec '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' "$@"

        """.write(to: launcher, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let backend = DedicatedChromeBackend(testProfile: root.appendingPathComponent("profile"), executable: launcher)
        do {
            let state = try await backend.perform(.list, authorize: { true })
            #expect(!state.tabs.isEmpty)
        } catch {
            await backend.shutdownForTesting()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        await backend.shutdownForTesting()
        try FileManager.default.removeItem(at: root)
    }

    @Test("@spec CHROME-1.8: If pane ownership changes while an OAuth dispatch receipt is persisted, then the application shall recheck ownership before Chrome navigation and release the unsent receipt for a later authorized retry.", .timeLimit(.minutes(1)))
    func nativeOfferRevokedBeforeDispatch() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent("graftty-native-revoke-\(UUID())")
        let profile = root.appendingPathComponent(String(repeating: "c", count: 64))
        let backend = DedicatedChromeBackend(testProfile: profile)
        do {
            let before = try await backend.perform(.list, authorize: { true })
            let id = UUID(), original = "http://127.0.0.1:9/authorize?state=original"
            let storage = profile.appendingPathComponent("GrafttyOfferLaunches.json")
            await #expect(throws: (any Error).self) {
                try await backend.perform(.launchOffer(id: id, url: original), authorize: {
                    !FileManager.default.fileExists(atPath: storage.path)
                })
            }
            #expect(try ChromeOfferLaunchLedger(storageURL: storage).tab(for: id, url: original) == nil)
            let after = try await backend.perform(.list, authorize: { true })
            #expect(after.tabs.count == before.tabs.count)
            let retry = try await backend.perform(.launchOffer(id: id, url: original), authorize: { true })
            #expect(retry.tabs.count == before.tabs.count + 1)
            #expect(retry.selectedTabID != nil)
        } catch {
            await backend.shutdownForTesting(); try? FileManager.default.removeItem(at: root); throw error
        }
        await backend.shutdownForTesting()
        try FileManager.default.removeItem(at: root)
    }

    @Test("@spec CHROME-1.7: When a host Chrome OAuth launch succeeds but its viewer reply is lost, the application shall preserve the original state and callback URL and select the same host tab if the viewer reconnects to the running profile.", .timeLimit(.minutes(1)))
    func nativeOfferLostReplyReconnect() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent("graftty-native-offer-\(UUID())")
        let profile = root.appendingPathComponent(String(repeating: "b", count: 64))
        let backend = DedicatedChromeBackend(testProfile: profile)
        var rehydrated: DedicatedChromeBackend?
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let server = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            channel.pipeline.configureHTTPServerPipeline().flatMap { channel.pipeline.addHandler(ChromeSmokePage()) }
        }.bind(host: "127.0.0.1", port: 0).get()
        do {
            let port = try #require(server.localAddress?.port)
            let original = "http://127.0.0.1:\(port)/authorize?state=A%2Bb&redirect_uri=http%3A%2F%2Flocalhost%3A4567%2Fcallback"
            let id = UUID(), viewer = UUID()
            let broker = ChromeTabBroker(authorize: { _, _ in "/test-worktree" }, makeBackend: { _ in backend })
            let request = ChromeTabRequest(target: "pane", action: .launchOffer(id: id, url: original))
            // The host completes, but the viewer never sees this response.
            let lost = await broker.handle(request, peerID: "trusted", viewerID: viewer)
            #expect(lost.error == nil)
            let tab = try #require(lost.state?.selectedTabID)
            // Target creation can return before its initial navigation commits.
            try await expectValue("location.href", equals: original, backend: backend)
            _ = await broker.handle(.init(target: "pane", action: .text(tabID: tab, text: "")), peerID: "trusted", viewerID: viewer)
            await broker.disconnect(viewerID: viewer)
            let retried = await broker.handle(request, peerID: "trusted", viewerID: UUID())
            #expect(retried.error == nil)
            #expect(retried.state?.selectedTabID == tab)
            #expect(retried.state?.tabs.count == lost.state?.tabs.count)
            #expect(try await backend.evaluateForTesting("location.href") == original)
            // A new host uses a new pipe and refuses to replay a recorded offer.
            await backend.shutdownForTesting()
            rehydrated = DedicatedChromeBackend(testProfile: profile)
            let freshBroker = ChromeTabBroker(authorize: { _, _ in "/test-worktree" }, makeBackend: { [newBackend = rehydrated!] _ in newBackend })
            let freshViewer = UUID()
            let restored = await freshBroker.handle(request, peerID: "trusted", viewerID: freshViewer)
            #expect(restored.error?.contains("Start a new sign-in on the host.") == true)
            #expect(restored.state == nil)
            let fresh = await freshBroker.handle(.init(target: "pane", action: .list), peerID: "trusted", viewerID: freshViewer)
            #expect(fresh.error == nil)
            #expect(fresh.state?.tabs.map(\.url) == ["about:blank"])

        } catch {
            await rehydrated?.shutdownForTesting()
            await backend.shutdownForTesting()
            try? await server.close().get(); try? await group.shutdownGracefully()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        await rehydrated?.shutdownForTesting()
        await backend.shutdownForTesting()
        try await server.close().get(); try await group.shutdownGracefully()
        try FileManager.default.removeItem(at: root)
    }

    @Test("@spec CHROME-1.4: While an authorized phone controls a dedicated Chrome tab, the application shall stream bounded selected-tab screencast frames, dispatch tap, scroll, text and keyboard input on the host, and retain tab state across viewer reconnects.", .timeLimit(.minutes(1)))
    func nativeCDPVerticalSmoke() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent("graftty-native-chrome-\(UUID())")
        let directory = root.appendingPathComponent(String(repeating: "a", count: 64))
        let backend = DedicatedChromeBackend(testProfile: directory)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let server = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            channel.pipeline.configureHTTPServerPipeline().flatMap { channel.pipeline.addHandler(ChromeSmokePage()) }
        }.bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(server.localAddress?.port)
        let broker = ChromeTabBroker(authorize: { _, peer in peer == "trusted" ? "/test-worktree" : nil }, makeBackend: { _ in backend })
        let viewer = UUID()
        do {
            let launched = await broker.handle(.init(target: "pane", action: .launch(url: "http://127.0.0.1:\(port)")), peerID: "trusted", viewerID: viewer)
            #expect(launched.error == nil)
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("DevToolsActivePort").path))
            let tab = try #require(launched.state?.selectedTabID)
            var frame: ChromeTabFrame?
            for _ in 0..<30 {
                let response = await broker.handle(.init(target: "pane", action: .frame(tabID: tab)), peerID: "trusted", viewerID: viewer)
                frame = response.state?.frame
                if frame != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let jpeg = try #require(frame?.jpeg)
            #expect(jpeg.prefix(2) == Data([0xff, 0xd8]))
            #expect(jpeg.count <= ChromeTabFrame.maximumJPEGBytes)
            let initialSequence = try #require(frame?.sequence)
            let actions: [ChromeTabAction] = [.tap(tabID: tab, x: 0.1, y: 0.04), .text(tabID: tab, text: "Graftty phone input ✓"), .key(tabID: tab, key: .backspace), .key(tabID: tab, key: .enter), .scroll(tabID: tab, x: 0.5, y: 0.5, deltaX: 0, deltaY: 400)]
            for action in actions {
                let response = await broker.handle(.init(target: "pane", action: action), peerID: "trusted", viewerID: viewer)
                #expect(response.error == nil)
            }
            #expect(try await backend.evaluateForTesting("field.value") == "Graftty phone input ")
            #expect(try await backend.evaluateForTesting("keys.includes('Enter')") == "1")
            // Wheel acknowledgement can precede the compositor's scroll update.
            // Read fractional CSS positions without truncating or rejecting them.
            let scrollDeadline = ContinuousClock.now + .seconds(3)
            var scrollPosition = try await backend.evaluateForTesting("window.scrollY")
            while (Double(scrollPosition) ?? 0) <= 0 && ContinuousClock.now < scrollDeadline {
                try await Task.sleep(for: .milliseconds(50))
                scrollPosition = try await backend.evaluateForTesting("window.scrollY")
            }
            #expect((Double(scrollPosition) ?? 0) > 0, "Expected wheel input to scroll the page; window.scrollY was \(scrollPosition)")
            let otherViewer = await broker.handle(.init(target: "pane", action: .list), peerID: "trusted", viewerID: UUID())
            #expect(otherViewer.error != nil)
            await broker.disconnect(viewerID: viewer)
            let secondViewer = UUID()
            let listed = await broker.handle(.init(target: "pane", action: .list), peerID: "trusted", viewerID: secondViewer)
            #expect(listed.state?.tabs.contains(where: { $0.id == tab }) == true)
            #expect(listed.state?.frame == nil)
            _ = await broker.handle(.init(target: "pane", action: .select(tabID: tab)), peerID: "trusted", viewerID: secondViewer)
            #expect(try await backend.evaluateForTesting("field.value") == "Graftty phone input ")
            for _ in 0..<30 {
                let response = await broker.handle(.init(target: "pane", action: .frame(tabID: tab)), peerID: "trusted", viewerID: secondViewer)
                frame = response.state?.frame
                if frame?.sequence ?? 0 > initialSequence { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(frame?.sequence ?? 0 > initialSequence)
            let stale = await broker.handle(.init(target: "pane", action: .text(tabID: "obsolete", text: "wrong")), peerID: "trusted", viewerID: secondViewer)
            #expect(stale.error != nil)
            await broker.disconnect(viewerID: secondViewer)
            await backend.shutdownForTesting()
            let restarted = await broker.handle(.init(target: "pane", action: .launch(url: "http://127.0.0.1:\(port)")), peerID: "trusted", viewerID: UUID())
            #expect(restarted.error == nil)
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("DevToolsActivePort").path))
        } catch {
            await backend.shutdownForTesting()
            try? await server.close().get(); try? await group.shutdownGracefully()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        await backend.shutdownForTesting()
        try await server.close().get(); try await group.shutdownGracefully()
        try FileManager.default.removeItem(at: root)
    }
}
#endif
