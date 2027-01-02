#if canImport(UIKit)
import Foundation
import GrafttyRemoteClient
import GrafttyProtocol
import Network
import Observation
import SafariServices
import SwiftUI
import Testing
import UIKit
import WebKit
@testable import GrafttyMobileKit

@MainActor
@Suite(.serialized)
struct HostBrowserProxyTests {
    // These serialized loopback navigations model one paired host. Let
    // WebKit reuse its persistent store across origins. Every case still
    // configures its own tunnel, loads a fresh document and checks the DOM.
    private static let loopbackHostID = UUID()

    @Test("@spec CHROME-4.8: When a device page's preparation finishes before its presenting view has appeared, the application shall defer Safari presentation until that view has appeared.")
    func safariWaitsForPresentationAppearance() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let parent = ControlledAppearanceContainer()
        window.rootViewController = parent
        window.makeKeyAndVisible()
        let anchor = SafariModalPresenter.Anchor()
        parent.addChild(anchor)
        parent.view.addSubview(anchor.view)
        anchor.didMove(toParent: parent)
        defer {
            anchor.close()
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        try #require(anchor.view.window != nil)
        anchor.page = .init(id: UUID(), url: URL(string: "https://example.invalid/")!)
        anchor.presentIfReady()
        try #require(anchor.presentedViewController == nil, "An attached view can still be in its parent's presentation transition")
        anchor.beginAppearanceTransition(true, animated: false)
        anchor.endAppearanceTransition()
        try await waitForBrowserState("Safari must present after the anchor appears") {
            guard let safari = anchor.presentedViewController as? SFSafariViewController else { return false }
            return !safari.isBeingPresented
        }
    }

    @Test func aBrowserWaitDoesNotChargeAMainThreadStallToItsDeadline() {
        var now = ContinuousClock.now
        var wait = MainThreadStallDeadline(.seconds(5), now: { now })
        now += .seconds(1)
        let afterOneSecond = wait.hasTimeLeft()
        // WebKit blocks the main thread while a process launch stalls.
        now += .seconds(348)
        let afterStall = wait.hasTimeLeft()
        // Four seconds of the five remain; ordinary polls spend them.
        now += .seconds(1.9)
        _ = wait.hasTimeLeft()
        now += .seconds(1.9)
        let justBeforeBudget = wait.hasTimeLeft()
        now += .seconds(1.9)
        let pastBudget = wait.hasTimeLeft()
        #expect(afterOneSecond && afterStall && justBeforeBudget)
        #expect(wait.stalled == .seconds(348))
        #expect(!pastBudget)

        // Blocking beyond the cap is a hang, and fails the wait.
        var hung = MainThreadStallDeadline(.seconds(60), now: { now })
        now += .seconds(9 * 60)
        let afterHang = hung.hasTimeLeft()
        #expect(!afterHang)
    }

    private final class ControlledAppearanceContainer: UIViewController {
        override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
    }

    // Simulator processes share the Mac's loopback ports. Ask the OS for a
    // free port and wait for the probe to release it before the fixed bind.
    private func unusedLoopbackPort() async throws -> UInt16 {
        let probe = try BrowserProxy { socket, _, _ in socket.cancel() }
        let port = try await probe.start()
        await probe.stopAndWait()
        return port
    }

    @Test("@spec PORTS-5.55: When the mobile application opens a localhost link from an agent reached through another Mac, the application shall serve the original page and relative requests through the exact approved listener with isolated browser storage.",
          arguments: ["localhost", "[::1]", "app.localhost", "localhost.", "127.1", "[::ffff:127.0.0.1]"])
    func agentPageUsesPinnedListener(address: String) async throws {
        let decoyPort = try await unusedLoopbackPort()
        let decoy = try BrowserProxy(forwardingTo: "127.0.0.1", port: decoyPort) { socket, _, _ in
            try await Self.startHTTPFixture(socket: socket, reply: Data()) { _ in
                Issue.record("An agent subresource reached viewer loopback")
                return Self.pageResponse("viewer")
            }
        }
        _ = try await decoy.start()
        defer { decoy.stop() }
        let pagePort = try await unusedLoopbackPort()
        let url = URL(string: "http://\(address):\(pagePort)/board/open?key=a%2Fb#detail")!
        let listener = address == "[::1]" ? "::1" : "127.0.0.1"
        let link = try AgentLink.relayed(url, response: .openResource(.agentPort(
            URL(string: "http://\(address == "[::1]" ? address : listener):\(pagePort)/")!)))
        let decoys = ["0.0.0.0", "0", "2130706433", "[::]", "[::ffff:127.0.0.1]"]
            .map { "<script src='http://\($0):\(decoyPort)/decoy'></script>" }.joined()
        let network = HostBrowserNetwork()
        defer { network.stop() }
        let configuration = try await network.startRelayedPage(link) { socket, host, port, reply in
            #expect(host == listener && port == Int(pagePort))
            try await Self.startHTTPFixture(socket: socket, reply: reply) { data in
                let request = String(decoding: data, as: UTF8.self)
                let sent = ["127.1": "127.0.0.1", "[::ffff:127.0.0.1]": "[::ffff:7f00:1]"][address] ?? address
                #expect(request.contains("Host: \(sent):\(pagePort)"))
                let body: String
                if request.hasPrefix("GET /board/open?key=a%2Fb HTTP/") {
                    body = "<body>origin<script src='http://127.0.0.1:\(decoyPort)/decoy'></script><script src='http://other.localhost:\(decoyPort)/decoy'></script>\(decoys)<script src='relative.js'></script></body>"
                } else if request.hasPrefix("GET /board/relative.js HTTP/") {
                    body = "document.body.textContent += location.hash"
                } else { return Self.pageResponse("unexpected") }
                let mime = body.hasPrefix("<") ? "text/html" : "application/javascript"
                return Data("HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
            }
        }
        #expect(!configuration.websiteDataStore.isPersistent)
        try await expectPage("origin#detail", url: url, configuration: configuration)
        let second = HostBrowserNetwork()
        await #expect(throws: (any Error).self) {
            try await second.startRelayedPage(link) { _, _, _, _ in
                Issue.record("Contacted another host")
            }
        }
        second.stop()
    }

    @Test("@spec PORTS-5.62: When a relayed agent link needs an occupied device port, the mobile application shall fail before navigation, and when the port is free it shall load only the origin in isolated storage.")
    func relayedPageRequiresExclusivePort() async throws {
        actor Requests {
            var hits: [String] = []
            func record(_ value: String) { hits.append(value) }
        }
        let requests = Requests()
        let pagePort = try await unusedLoopbackPort()
        let url = URL(string: "http://127.0.0.1:\(pagePort)/fixture/page?q=a%2Fb#details")!
        let link = try AgentLink.relayed(url, response: .openResource(.agentPort(url)))
        #expect(!link.supportsPinnedChrome)
        let viewer = try BrowserProxy(forwardingTo: "127.0.0.1", port: pagePort) { socket, _, _ in
            try await Self.startHTTPFixture(socket: socket, reply: Data()) { _ in
                await requests.record("viewer")
                return Self.pageResponse("viewer")
            }
        }
        _ = try await viewer.start()
        defer { viewer.stop() }

        // The simulator shares the Mac's loopback namespace. Some runtimes
        // can bind the scoped link-local address but cannot dial it. Keep
        // that address as the relay decoy and connect only to ::1.
        let port = try #require(NWEndpoint.Port(rawValue: pagePort))
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "fe80::1%lo0", port: port)
        let relay = try NWListener(using: parameters)
        defer { relay.cancel() }
        relay.newConnectionHandler = { socket in
            socket.start(queue: .global())
            Task {
                do {
                    try await Self.startHTTPFixture(socket: socket, reply: Data()) { _ in
                        await requests.record("relay")
                        return Self.pageResponse("relay")
                    }
                } catch { Issue.record("Relay fixture failed: \(error)"); socket.cancel() }
            }
        }
        let states = AsyncStream<NWListener.State> { stream in
            relay.stateUpdateHandler = { stream.yield($0) }
        }
        relay.start(queue: .global())
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
            if case .waiting(let error) = state { throw error }
        }

        let respond: @Sendable (Data) async -> Data = { bytes in
            let request = String(decoding: bytes, as: UTF8.self)
            #expect(request.contains("Host: 127.0.0.1:\(pagePort)"))
            let body: String
            if request.hasPrefix("GET /fixture/page?q=a%2Fb HTTP/") {
                await requests.record("origin page")
                body = "<body>origin<script src='relative.js'></script></body>"
            } else if request.hasPrefix("GET /fixture/relative.js HTTP/") {
                await requests.record("origin relative")
                body = "document.body.textContent += location.hash"
            } else {
                await requests.record("unexpected")
                return Self.pageResponse("unexpected")
            }
            let mime = body.hasPrefix("<") ? "text/html" : "application/javascript"
            return Data("HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        }
        let server = try BrowserProxy(forwardingTo: "::1", port: pagePort) { socket, _, _ in
            try await Self.startHTTPFixture(socket: socket, reply: Data(), response: respond)
        }
        _ = try await server.start()
        defer { server.stop() }
        let address = NWEndpoint.hostPort(host: .ipv6(.loopback), port: port)
        let origin: HostBrowserNetwork.Connector = { socket, host, port, reply in
            #expect(host == "127.0.0.1" && port == Int(pagePort))
            try await Self.startHTTPFixture(socket: socket, reply: reply) { request in
                let remote = NWConnection(to: address, using: .tcp)
                let deadline = DispatchWorkItem { remote.cancel() }
                DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: deadline)
                defer { deadline.cancel(); remote.cancel() }
                remote.start(queue: .global())
                do {
                    try await BrowserProxy.send(request, to: remote)
                    var response = Data()
                    while true {
                        let (chunk, complete) = try await Self.receiveChunk(from: remote, maximumLength: 16384)
                        response.append(chunk)
                        if complete { return response }
                    }
                } catch {
                    Issue.record("Origin fixture failed: \(error)")
                    return Data()
                }
            }
        }
        let network = HostBrowserNetwork()
        defer { network.stop() }
        await #expect(throws: (any Error).self) {
            try await network.startRelayedPage(link, connect: origin)
        }
        #expect(await requests.hits.isEmpty)
        await viewer.stopAndWait()
        let configuration = try await network.startRelayedPage(link, connect: origin)
        #expect(!configuration.websiteDataStore.isPersistent)
        let other = HostBrowserNetwork()
        defer { other.stop() }
        await #expect(throws: (any Error).self) {
            try await other.startRelayedPage(link, connect: origin)
        }
        try await expectPage("origin#details", url: url, configuration: configuration)
        #expect(await requests.hits == ["origin page", "origin relative"])
    }

    // Ten minutes leaves room for a WebKit launch stall; see MainThreadStallDeadline.
    @Test("@spec PORTS-5.13: When the host browser loads a worktree URL, the application shall send WebKit's HTTP request through the paired host's authenticated tunnel and render the host's response.", .timeLimit(.minutes(10)), arguments: ["127.0.0.1", "localhost", "[::1]", "app.localhost"])
    func webKitLoadsLoopbackPageThroughProxy(targetHost: String) async throws {
        let url = URL(string: "http://\(targetHost):32123/")!
        let network = HostBrowserNetwork()
        defer { network.stop() }
        let configuration = try await network.start(url: url, dataStoreIdentifier: Self.loopbackHostID) { socket, host, port, reply in
            #expect(host == targetHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    || (host == "localhost" && targetHost.hasSuffix(".localhost")))
            #expect(port == 32123)
            try await Self.servePage("graftty-tunneled-page", socket: socket, reply: reply)
        }
        try await expectPage("graftty-tunneled-page", url: url, configuration: configuration)
    }

    @Test("The browser HTTP fixture handles unused and fragmented connections", .timeLimit(.minutes(1)), arguments: [false, true])
    func pageFixtureHandlesTCPBoundaries(fragmented: Bool) async throws {
        // Exercise the fixture's parser directly. Its EOF and fragment checks
        // must not depend on an idle loopback connection being accepted. The
        // WebKit tests above still exercise real sockets through the proxy.
        let chunks: [(Data, Bool)] = fragmented
            ? [(Data("GE".utf8), false), (Data("T / HTTP/1.1\r\nHost: fixture\r\n\r\n".utf8), false)]
            : [(Data(), true)]
        var received = 0
        var responses: [Data] = []
        try await Self.serveHTTP(receive: { maximumLength in
            try #require(received < chunks.count, "The fixture read beyond the supplied request")
            #expect(responses.isEmpty, "The fixture must not respond before the complete request arrives")
            let chunk = chunks[received]
            #expect(chunk.0.count <= maximumLength)
            received += 1
            return chunk
        }, send: { response in
            #expect(received == chunks.count)
            responses.append(response)
        }, response: { _ in Self.pageResponse("fixture-page") })
        #expect(received == chunks.count)
        if fragmented {
            let expected = Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 12\r\nConnection: close\r\n\r\nfixture-page".utf8)
            #expect(responses == [expected])
        } else {
            #expect(responses.isEmpty, "An unused connection must receive no response")
        }
    }

    @Test("The fixture establishes a browser tunnel before the client sends its HTTP request", .timeLimit(.minutes(1)))
    func fixtureHandshakeCompletesBeforeHTTPRequest() async throws {
        let (connections, signal) = AsyncStream<Void>.makeStream()
        let proxy = try BrowserProxy { socket, _, _ in
            defer { signal.finish() }
            try await Self.servePage("ready", socket: socket, reply: BrowserProxy.socksSuccessReply)
            signal.yield(())
        }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let socket = try await authenticatedConnection(to: proxy, port: port)
        defer { socket.cancel() }
        try await BrowserProxy.send(Data([5, 1, 0, 1, 127, 0, 0, 1, 0, 80]), to: socket)
        #expect(try await Self.receive(10, from: socket) == BrowserProxy.socksSuccessReply)
        var handshakes = connections.makeAsyncIterator()
        try #require(await handshakes.next() != nil, "The connector waited for HTTP during the SOCKS handshake")
        try await BrowserProxy.send(Data("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8), to: socket)
        let response = Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nready".utf8)
        var bytes = Data()
        while true {
            let (chunk, complete) = try await Self.receiveChunk(from: socket, maximumLength: 16_384)
            bytes.append(chunk)
            if complete { break }
        }
        #expect(bytes == response)
    }

    @Test("OAuth fixtures wait for complete HTTP headers and ignore unused connections", arguments: [false, true])
    func oauthFixtureHandlesTCPBoundaries(fragmented: Bool) async throws {
        let request = Data("GET /callback?code=test HTTP/1.1\r\nHost: fixture\r\n\r\n".utf8)
        let chunks: [(Data, Bool)] = fragmented
            ? [(Data(request.prefix(2)), false), (Data(request.dropFirst(2)), true)]
            : [(Data(), true)]
        var reads = 0
        let received = try await Self.readRequest { maximumLength in
            try #require(reads < chunks.count)
            let chunk = chunks[reads]
            #expect(chunk.0.count <= maximumLength)
            reads += 1
            return chunk
        }
        #expect(reads == chunks.count)
        #expect(received == (fragmented ? request : Data()))
    }

    @Test("@spec PORTS-5.14: When a host browser sign-in page redirects to its loopback OAuth callback, the application shall load the provider on the phone and forward the unchanged callback path and query through the paired Mac.", .timeLimit(.minutes(10)))
    func signInUsesPhoneNetworkingAndOnlyTunnelsItsCallback() async throws {
        let provider = try NWListener(using: .tcp, on: .any)
        let callback = URL(string: "http://localhost:32137/callback?code=test&state=unchanged")!
        let queue = DispatchQueue(label: "graftty.auth.phone-provider.test")
        provider.newConnectionHandler = { socket in
            socket.start(queue: queue)
            Task {
                defer { socket.cancel() }
                // WebKit can open a speculative connection, then close or
                // reset it without sending HTTP (see servePage). Only a real
                // request gets the redirect, and only its failure is an issue.
                guard let request = try? await Self.readRequest(from: socket), !request.isEmpty else { return }
                do {
                    try await BrowserProxy.send(Self.redirectResponse(to: callback), to: socket)
                } catch {
                    Issue.record("phone-side provider failed to answer: \(error)")
                }
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    provider.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    provider.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            provider.start(queue: queue)
        }
        defer { provider.cancel() }
        // This fixture serves the public provider locally on the simulated
        // phone. Production worktree auth rejects loopback provider origins.
        let providerPort = try #require(provider.port)
        var authorization = URLComponents(string: "http://127.0.0.1:\(providerPort.rawValue)/authorize")!
        authorization.queryItems = [URLQueryItem(name: "redirect_uri", value: "http://localhost:32137/callback")]
        let network = HostBrowserNetwork()
        defer { network.stop() }
        let configuration = try await network.start(url: authorization.url!, dataStoreIdentifier: UUID(), callbackHost: "127.0.0.1") { socket, host, port, reply in
            #expect(host == "127.0.0.1" && port == 32137)
            #expect(reply.isEmpty)
            try await Self.startHTTPFixture(socket: socket, reply: reply) { request in
                #expect(String(decoding: request, as: UTF8.self).hasPrefix("GET /callback?code=test&state=unchanged HTTP/1.1"))
                return Self.pageResponse("scoped-auth-complete")
            }
        }
        #expect(configuration.websiteDataStore.proxyConfigurations.isEmpty)
        #expect(!configuration.websiteDataStore.isPersistent)
        try await expectPage("scoped-auth-complete", url: authorization.url!, configuration: configuration)
    }

    // Ten minutes leaves room for a WebKit launch stall; see MainThreadStallDeadline.
    @Test("@spec CHROME-4.3: When a sign-in open in the device's Safari redirects to the unchanged localhost callback, the application shall keep its foreground callback leases alive and forward the original request to the authorized host.", .timeLimit(.minutes(10)))
    func safariRedirectUsesOriginalLoopbackCallback() async throws {
        let provider = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "graftty.safari.fixture")
        let callback = URL(string: "http://localhost:32182/callback?code=fixture&state=unchanged")!
        let probe = SafariCallbackProbe()
        provider.newConnectionHandler = { socket in
            socket.start(queue: queue)
            Task {
                defer { socket.cancel() }
                // Safari can open and abandon a speculative connection.
                guard let request = try? await Self.readRequest(from: socket), !request.isEmpty else { return }
                await probe.providerRequested()
                do {
                    try await BrowserProxy.send(Self.redirectResponse(to: callback), to: socket)
                } catch { await probe.providerFailed() }
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.stateUpdateHandler = { state in
                switch state {
                case .ready: provider.stateUpdateHandler = nil; continuation.resume()
                case .failed(let error): provider.stateUpdateHandler = nil; continuation.resume(throwing: error)
                default: break
                }
            }
            provider.start(queue: queue)
        }
        defer { provider.cancel() }
        let providerPort = try #require(provider.port)
        // The app opens a public page. Safari loads the fixture that stands in for it over loopback,
        // because a test machine may not let Safari reach a network address.
        let authorization = URL(string: "https://provider.example/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A32182%2Fcallback")!
        try #require(DeviceBrowserLink(url: authorization) == .signIn)
        let fixture = URL(string: "http://127.0.0.1:\(providerPort.rawValue)/authorize")!
        var opened: [URL] = []
        let local = LocalBrowserController()
        defer { local.stop() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        var parentDisappeared = false
        let chrome = ChromeOpenCounter()
        let anchor = UIHostingController(rootView: DeviceBrowserSheet {
            DeviceBrowserView(target: "fixture-pane", hostID: UUID(), place: .init(device: "iPhone", host: "mini"),
                              canUseHost: true, connectionProvider: { nil }, originalURL: authorization,
                              authenticate: { .init(url: $0, callbackHost: "127.0.0.1") }, isPaneOwner: { true },
                              local: local, makeTunnel: {
                                  LocalBrowserTunnel(isConnected: { true }, connect: { socket, host, port, reply in
                                      #expect(host == "127.0.0.1" && port == 32182 && reply.isEmpty)
                                      await probe.callbackConnected()
                                      try await Self.startHTTPFixture(socket: socket, reply: reply) { request in
                                          await probe.record(request)
                                          return Self.pageResponse("Fixture callback received by the original host")
                                      }
                                  })
                              }, driverProvider: { chrome.opened() }, makeSafari: { opened.append($0); return SFSafariViewController(url: fixture) })
        }
        .onDisappear { parentDisappeared = true }
        .environment(\.scenePhase, .active))
        window.rootViewController = anchor
        window.makeKeyAndVisible()
        defer {
            anchor.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        try await waitForBrowserState("The browser sheet must appear") { anchor.presentedViewController != nil }
        let browserSheet = try #require(anchor.presentedViewController)
        try await waitForBrowserState("Safari must finish presenting before its callback is awaited") {
            guard let safari = browserSheet.presentedViewController as? SFSafariViewController else { return false }
            return !safari.isBeingPresented
        }
        let safari = try #require(browserSheet.presentedViewController as? SFSafariViewController)
        // Safari starts its own browser processes. Match expectPage's bounded
        // wait for cold CI simulators, where startup alone can exceed 30s.
        var wait = MainThreadStallDeadline(.seconds(60))
        while await probe.request == nil, wait.hasTimeLeft() {
            try await Task.sleep(for: .milliseconds(20))
        }
        let stage = await probe.stage
        let request = try #require(await probe.request,
            "Safari callback timed out: \(stage); error: \(local.session.error ?? "none")")
        #expect(opened == [authorization])
        #expect(request.hasPrefix("GET /callback?code=fixture&state=unchanged HTTP/1.1"))
        try await Task.sleep(for: .milliseconds(350))
        #expect(scene.activationState == .foregroundActive)
        #expect(!parentDisappeared)
        #expect(browserSheet.presentedViewController === safari)
        #expect(chrome.count == 0, "Signing in on the device must not start host Chrome")
        safari.delegate?.safariViewControllerDidFinish?(safari)
        try await waitForBrowserState("Done must close Safari and its sheet") {
            local.session.url == nil && anchor.presentedViewController == nil
        }
        #expect(chrome.count == 0)
    }

    @Test("@spec CHROME-4.6: When a page open on the device backgrounds or waits for foreground transport reconnection, the application shall retain the same Safari presentation and callback listener, resume callbacks through the current host connection when ready, and cancel unfinished preparation until the pane is ready again.", .timeLimit(.minutes(1)), arguments: [false, true])
    func localSafariSurvivesBackgroundAndReconnect(loopback: Bool) async throws {
        let local = LocalBrowserController()
        let state = BrowserLifecycleState()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let url = URL(string: loopback ? "http://127.0.0.1:32186/" : "https://example.com")!
        let root = UIHostingController(rootView: DeviceBrowserSheet {
            BrowserLifecycleFixture(state: state, local: local, url: url)
        })
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            local.stop()
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        try await waitForBrowserState("The browser sheet must appear") { root.presentedViewController != nil }
        let host = try #require(root.presentedViewController)
        try await waitForBrowserState("Safari must finish presenting") {
            guard let safari = host.presentedViewController as? SFSafariViewController else { return false }
            return !safari.isBeingPresented
        }
        let safari = try #require(host.presentedViewController as? SFSafariViewController)
        state.active = false; state.ready = false; state.owner = false
        // Apply the background transition before replacing the transport.
        try await waitForBrowserState("Backgrounding must suspend callbacks") {
            state.renderedReadiness == BrowserLifecycleReadiness(active: false, ready: false) && !local.allowed
        }
        state.generation += 1
        #expect(local.session.url == url)
        #expect(Bool(host.presentedViewController === safari))
        state.active = true
        try await waitForBrowserState("Foreground transport reconnection must reach the browser") {
            state.renderedReadiness == BrowserLifecycleReadiness(active: true, ready: false)
        }
        #expect(!local.allowed)
        #expect(local.session.url == url)
        #expect(Bool(host.presentedViewController === safari))
        state.owner = true; state.ready = true
        try await waitForBrowserState("Reconnected foreground readiness must resume callbacks") { local.allowed }
        try #require(local.allowed && local.session.url == url)
        #expect(Bool(host.presentedViewController === safari))
        if loopback {
            let socket = NWConnection(host: "127.0.0.1", port: 32186, using: .tcp)
            socket.start(queue: DispatchQueue(label: "graftty.safari.resumed-callback.test"))
            defer { socket.cancel() }
            #expect(try await Self.receive(5, from: socket) == Data("alive".utf8))
            #expect(state.lastConnected == state.generation)
        }
        safari.delegate?.safariViewControllerDidFinish?(safari)
        try await waitForBrowserState("Done must close Safari and its sheet") {
            local.session.url == nil && root.presentedViewController == nil
        }
    }

    @Test("@spec CHROME-4.12: If the pane becomes unavailable while a page is still being prepared on the device, then the application shall discard that attempt and prepare the page again when the pane is ready.", .timeLimit(.minutes(1)))
    func interruptedPreparationRestarts() async throws {
        let local = LocalBrowserController(), state = BrowserLifecycleState()
        let signIn = URL(string: "https://example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A32187%2Fcallback")!
        var approvals: [CheckedContinuation<WorktreePortClient.AuthenticationPreview, Never>] = []
        let approved = WorktreePortClient.AuthenticationPreview(url: signIn, callbackHost: "localhost")
        defer { approvals.forEach { $0.resume(returning: approved) } }
        let fixture = try present {
            BrowserLifecycleFixture(state: state, local: local, url: signIn, authenticate: { _ in
                await withCheckedContinuation { approvals.append($0) }
            })
        }
        defer { local.stop(); fixture.close() }
        try await waitForBrowserState("Preparation must request authentication") { approvals.count == 1 }
        state.active = false; state.ready = false
        try await waitForBrowserState("Suspension must cancel unfinished preparation") {
            !local.allowed && !local.session.preparing
        }
        approvals.removeFirst().resume(returning: approved)
        try await Task.sleep(for: .milliseconds(100))
        #expect(local.session.url == nil, "A late approval must not open a page while the pane is unavailable")
        state.active = true; state.ready = true
        try await waitForBrowserState("Preparation must restart when the pane is ready") { approvals.count == 1 }
        #expect(local.session.url == nil)
        approvals.removeFirst().resume(returning: approved)
        try await waitForBrowserState("The restarted attempt must open Safari") {
            fixture.sheet?.presentedViewController is SFSafariViewController
        }
    }

    @Test("A failed page explains why and waits for the user to choose the host", .timeLimit(.minutes(1)), arguments: [true, false])
    func failedPageOffersTheHost(canUseHost: Bool) async throws {
        let chrome = ChromeOpenCounter()
        let launch = ChromeTabInitialLaunch(id: UUID(), url: "http://127.0.0.1:32189/")
        let fixture = try present {
            DeviceBrowserView(target: "pane", hostID: UUID(), place: .init(device: "iPhone", host: "mini"),
                              canUseHost: canUseHost, connectionProvider: { nil }, originalURL: URL(string: "http://127.0.0.1:32189/"),
                              authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true },
                              initialLaunch: launch, makeTunnel: { nil }, driverProvider: { chrome.opened() })
        }
        defer { fixture.close() }
        try await waitForBrowserState("The failure must explain what went wrong") {
            fixture.labels.contains { $0.contains("mini is disconnected") }
        }
        #expect(fixture.labels.contains("Open on iPhone"))
        #expect(fixture.labels.contains("Open on mini") == canUseHost)
        try await Task.sleep(for: .milliseconds(300))
        #expect(chrome.count == 0, "A failure must not switch to the host")
        guard canUseHost else { return }
        try #require(fixture.element("Open on mini")).accessibilityActivate()
        try await waitForBrowserState("Choosing the host must open its Chrome") { chrome.count > 0 }
    }

    @Test("@spec CHROME-4.13: While a page is open in the device's Safari and the user controls the pane, the application shall offer the host in the share menu; when the user chooses it, the application shall close Safari and send the original URL to host Chrome.", .timeLimit(.minutes(1)))
    func shareMenuOpensTheHost() async throws {
        let chrome = ChromeOpenCounter(), url = URL(string: "https://example.com/original")!
        var appeared = 0
        let launch = ChromeTabInitialLaunch(id: UUID(), url: url.absoluteString)
        let fixture = try present {
            DeviceBrowserView(target: "pane", hostID: UUID(), place: .init(device: "iPhone", host: "mini"), canUseHost: true,
                              connectionProvider: { nil }, originalURL: url,
                              authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true },
                              initialLaunch: launch, onLaunch: { appeared += 1 }, driverProvider: { chrome.opened() })
        }
        defer { fixture.close() }
        let safari = try await openSafari(in: fixture)
        try await waitForBrowserState("Safari's appearance must complete the request") { appeared == 1 }
        #expect(chrome.count == 0)
        let current = URL(string: "https://example.com/elsewhere")!
        let activities = safari.delegate?.safariViewController?(safari, activityItemsFor: current, title: nil) ?? []
        #expect(activities.map(\.activityTitle) == ["Open on mini"])
        // Choosing an activity can leave the share menu above Safari.
        let shareMenu = UIViewController()
        safari.present(shareMenu, animated: false)
        try #require(activities.first).perform()
        try await waitForBrowserState("The host must receive the original page") {
            chrome.actions.contains(.launchOffer(id: launch.offerID, url: url.absoluteString))
        }
        try await waitForBrowserState("Safari must close behind its share menu") { fixture.sheet?.presentedViewController == nil }
        #expect(fixture.sheet != nil)
    }

    @Test("@spec CHROME-4.21: When the user moves a page between the device and host Chrome, the application shall keep the page open in the place the user chose last, however quickly the choices follow each other.", .timeLimit(.minutes(1)), arguments: [1, 4])
    func movingAPageKeepsTheLastChoice(moves: Int) async throws {
        let port = Int(try await unusedLoopbackPort()), chrome = ChromeOpenCounter()
        let fixture = try await presentAgentLink(URL(string: "http://localhost:\(port)/a")!, onHost: true, chrome: chrome)
        defer { fixture.close() }
        for move in 1...moves {
            try await chooseDevice(in: fixture)
            // Move on as soon as Safari starts to appear.
            try await waitForBrowserState("Safari must appear on move \(move)", timeout: .seconds(15)) {
                fixture.sheet?.presentedViewController is SFSafariViewController
            }
            guard move < moves else { break }
            try chooseHost(in: try #require(fixture.sheet?.presentedViewController as? SFSafariViewController))
            try await waitForBrowserState("Safari must close even while it is appearing") { fixture.sheet?.presentedViewController == nil }
        }
        let safari = try await openSafari(in: fixture)
        // The view that showed an earlier choice goes away a moment later.
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(100))
            try #require(fixture.sheet?.presentedViewController === safari, "Shown: \(fixture.labels)")
        }
        let page = connection(to: port)
        defer { page.cancel() }
        let expected = Data("127.0.0.1:\(port)".utf8)
        #expect(try await Self.receive(expected.count, from: page) == expected)

        try chooseHost(in: safari)
        try await waitForBrowserState("Host Chrome must return", timeout: .seconds(15)) { fixture.placePicker != nil }
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(100))
            try #require(fixture.sheet?.presentedViewController == nil && fixture.placePicker != nil, "Shown: \(fixture.labels)")
        }
        // The device no longer holds the page's port.
        let other = try BrowserProxy(forwardingTo: "127.0.0.1", port: UInt16(port)) { socket, _, _ in socket.cancel() }
        #expect(try await other.start() == UInt16(port))
        await other.stopAndWait()
    }

    @Test("@spec CHROME-4.22: If something else covers the browser when a page is ready on the device, then the application shall open the page when the cover closes, or after five seconds say why it could not open and offer to try again.", .timeLimit(.minutes(1)), arguments: [true, false])
    func coveredBrowserDoesNotWaitForever(closesInTime: Bool) async throws {
        let local = LocalBrowserController(), state = BrowserLifecycleState()
        state.ready = false
        let fixture = try present { BrowserLifecycleFixture(state: state, local: local, url: URL(string: "https://example.com/")!) }
        defer { local.stop(); fixture.close() }
        try await waitForBrowserState("The browser must appear") {
            fixture.labels.contains { $0.contains("Waiting") } && fixture.sheet?.isBeingPresented == false
        }
        let cover = UIViewController()
        cover.modalPresentationStyle = .overFullScreen
        fixture.sheet?.present(cover, animated: false)
        state.ready = true
        try await waitForBrowserState("The page must be ready") { local.session.url != nil }
        if closesInTime {
            try await Task.sleep(for: .milliseconds(300))
            cover.dismiss(animated: false)
        } else {
            try await waitForBrowserState("The browser must say why it stopped waiting", timeout: .seconds(15)) {
                fixture.labels.contains { $0.contains("Close any other dialog and try again.") }
            }
            cover.dismiss(animated: false)
            try await waitForBrowserState("The cover must close") { fixture.sheet?.presentedViewController == nil }
            try #require(fixture.element("Open on iPhone")).accessibilityActivate()
        }
        _ = try await openSafari(in: fixture)
    }

    @Test("@spec CHROME-4.14: When the user taps Done in the device's Safari or opens its page in the browser app, the application shall close the whole browser and return to the terminal.", .timeLimit(.minutes(1)), arguments: [true, false])
    func leavingSafariClosesTheBrowser(done: Bool) async throws {
        let fixture = try present {
            DeviceBrowserView(target: "pane", hostID: UUID(), place: .init(device: "iPhone", host: "mini"), canUseHost: true,
                              connectionProvider: { nil }, originalURL: URL(string: "https://example.com/")!,
                              authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true })
        }
        defer { fixture.close() }
        let safari = try await openSafari(in: fixture)
        if done { safari.delegate?.safariViewControllerDidFinish?(safari) }
        else { safari.delegate?.safariViewControllerWillOpenInBrowser?(safari) }
        try await waitForBrowserState("Leaving Safari must close its sheet") { fixture.sheet == nil }
    }

    @Test("@spec CHROME-4.15: If Graftty locks while a page is open on the device, then the application shall close the page and shall not load it again until the user asks after unlocking.", .timeLimit(.minutes(1)))
    func lockingClosesThePageWithoutReloading() async throws {
        let gate = BiometricGate(authenticator: UnlockingAuthenticator(), idleTimeout: 0)
        gate.applicationWillEnterForeground()
        await gate.authenticate()
        var appeared = 0
        let fixture = try present {
            DeviceBrowserView(target: "pane", hostID: UUID(), place: .init(device: "iPhone", host: "mini"), canUseHost: true,
                              connectionProvider: { nil }, originalURL: URL(string: "https://example.com/")!,
                              authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true },
                              onLaunch: { appeared += 1 })
                .environment(\.biometricGate, gate)
        }
        defer { fixture.close() }
        _ = try await openSafari(in: fixture)
        try await waitForBrowserState("Safari must finish appearing") { appeared == 1 }
        gate.applicationDidEnterBackground()
        gate.applicationWillEnterForeground()
        try #require(gate.state == .locked)
        try await waitForBrowserState("Locking must close Safari and hide the page") {
            fixture.sheet?.presentedViewController == nil && fixture.labels.contains("Unlock Graftty")
        }
        #expect(!fixture.labels.contains("Open on iPhone"))
        await gate.authenticate()
        try await waitForBrowserState("Unlocking must wait for a choice") { fixture.labels.contains("Open on iPhone") }
        #expect(appeared == 1 && fixture.sheet?.presentedViewController == nil)
        try #require(fixture.element("Open on iPhone")).accessibilityActivate()
        try await waitForBrowserState("Choosing the device must open the page again") { appeared == 2 }
    }

    private struct UnlockingAuthenticator: BiometricAuthenticator {
        func authenticate(reason: String) async -> Result<Void, Error> { .success(()) }
    }

    @MainActor
    private struct SheetFixture {
        let window: UIWindow
        let previous: UIWindow?
        var sheet: UIViewController? { window.rootViewController?.presentedViewController }
        var labels: [String] { elements.compactMap(\.accessibilityLabel) }
        func element(_ label: String) -> NSObject? { elements.first { $0.accessibilityLabel == label } }
        /// Host Chrome's choice between this device and the host.
        var placePicker: UISegmentedControl? {
            elements.lazy.compactMap { $0 as? UISegmentedControl }.first { $0.isEnabled && $0.titleForSegment(at: 1) == "mini" }
        }
        func close() {
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        private var elements: [NSObject] {
            var result: [NSObject] = [], pending: [NSObject] = sheet.map { [$0.view] } ?? [], seen: Set<ObjectIdentifier> = []
            while let object = pending.popLast(), result.count < 4096 {
                guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
                result.append(object)
                if let view = object as? UIView { pending.append(contentsOf: view.subviews) }
                pending.append(contentsOf: (object.accessibilityElements ?? []).compactMap { $0 as? NSObject })
                pending.append(contentsOf: (object.automationElements ?? []).compactMap { $0 as? NSObject })
                for index in 0..<max(0, min(object.accessibilityElementCount(), 128)) {
                    if let child = object.accessibilityElement(at: index) as? NSObject { pending.append(child) }
                }
            }
            return result
        }
    }

    private func present<Content: View>(@ViewBuilder _ content: @escaping () -> Content) throws -> SheetFixture {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = UIHostingController(rootView: DeviceBrowserSheet(content: content)
            .environment(\.scenePhase, .active).environment(\.accessibilityEnabled, true))
        window.makeKeyAndVisible()
        return SheetFixture(window: window, previous: previous)
    }

    /// Chooses the device in host Chrome's picker.
    private func chooseDevice(in fixture: SheetFixture) async throws {
        try await waitForBrowserState("Host Chrome must offer the device", timeout: .seconds(15)) { fixture.placePicker != nil }
        let picker = try #require(fixture.placePicker)
        picker.selectedSegmentIndex = 0
        picker.sendActions(for: .valueChanged)
    }

    /// Chooses the host in Safari's share menu.
    private func chooseHost(in safari: SFSafariViewController) throws {
        let page = URL(string: "http://localhost/")!
        try #require(safari.delegate?.safariViewController?(safari, activityItemsFor: page, title: nil).first).perform()
    }

    private func openSafari(in fixture: SheetFixture) async throws -> SFSafariViewController {
        try await waitForBrowserState("Safari must finish presenting") {
            guard let safari = fixture.sheet?.presentedViewController as? SFSafariViewController else { return false }
            return !safari.isBeingPresented
        }
        return try #require(fixture.sheet?.presentedViewController as? SFSafariViewController)
    }

    /// Owns its presentation, so the browser can dismiss it as it does in a pane.
    private struct DeviceBrowserSheet<Content: View>: View {
        @ViewBuilder let content: () -> Content
        @State private var isPresented = true
        var body: some View {
            Color.clear.sheet(isPresented: $isPresented) { content() }
        }
    }

    /// Records every attempt to reach Chrome on the host.
    @MainActor
    private final class ChromeOpenCounter {
        private let driver = RecordingChromeDriver()
        private(set) var count = 0
        var requests: [ChromeTabRequest] { driver.recorded }
        var actions: [ChromeTabAction] { requests.map(\.action) }
        func opened() -> any ChromeTabChannelDriver { count += 1; return driver }
    }

    private final class RecordingChromeDriver: ChromeTabChannelDriver, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [ChromeTabRequest] = []
        private var url = "https://example.com/original"
        private var size = (ChromeTabFrame.viewportWidth, ChromeTabFrame.viewportHeight)
        private var revision: UInt64 = 1
        var recorded: [ChromeTabRequest] { lock.withLock { values } }
        func open() async throws {}
        func close() {}
        func send(_ request: ChromeTabRequest) async throws -> ChromeTabResponse {
            let (url, size, revision) = lock.withLock {
                values.append(request)
                switch request.action {
                case .launch(let raw), .launchOffer(_, let raw): url = raw; revision += 1
                case .viewport(_, let width, let height): size = (width, height); revision += 1
                default: break
                }
                return (url, size, revision)
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let jpeg = UIGraphicsImageRenderer(size: CGSize(width: size.0, height: size.1), format: format)
                .jpegData(withCompressionQuality: 0.1) { $0.fill(CGRect(x: 0, y: 0, width: size.0, height: size.1)) }
            return .init(state: .init(tabs: [.init(id: "page", title: "Page", url: url, urlTruncated: false)], selectedTabID: "page",
                frame: .init(tabID: "page", jpeg: jpeg, sequence: revision, width: size.0, height: size.1, viewportID: revision),
                width: size.0, height: size.1, viewportID: revision))
        }
    }

    private func waitForBrowserState(_ message: String, timeout: Duration = .seconds(5),
                                     until condition: () async -> Bool) async throws {
        var wait = MainThreadStallDeadline(timeout)
        while wait.hasTimeLeft() {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await condition(), "\(message)")
    }

    // MARK: Localhost links from the terminal, Chat, questions, reports and previews

    @Test("@spec PORTS-5.66: When a localhost link from an agent opens on the device, the application shall load its original URL in Safari, forward only that page's port to the listener the host checked, treat a sign-in callback in the URL as data, and not start host Chrome.", .timeLimit(.minutes(1)), arguments: ["localhost", "[::1]", "app.localhost"])
    func agentLinkOpensInSafariThroughItsCheckedListener(address: String) async throws {
        let pagePort = Int(try await unusedLoopbackPort()), callbackPort = try await unusedLoopbackPort()
        let url = URL(string: "http://\(address):\(pagePort)/a?b=1&redirect_uri=http%3A%2F%2Flocalhost%3A\(callbackPort)%2Fcb")!
        let chrome = ChromeOpenCounter()
        let fixture = try await presentAgentLink(url, chrome: chrome, tunnel: Self.destinationTunnel)
        defer { fixture.close() }
        _ = try await openSafari(in: fixture)
        let listener = address == "[::1]" ? "::1" : "127.0.0.1"
        let page = connection(to: pagePort, host: listener)
        defer { page.cancel() }
        let expected = Data("\(listener):\(pagePort)".utf8)
        #expect(try await Self.receive(expected.count, from: page) == expected)
        // The callback port stays free, so another listener can bind it.
        let other = try BrowserProxy(forwardingTo: "127.0.0.1", port: callbackPort) { socket, _, _ in socket.cancel() }
        #expect(try await other.start() == callbackPort)
        await other.stopAndWait()
        #expect(chrome.count == 0)
    }

    @Test("@spec PORTS-5.67: If the device cannot open a localhost link from an agent, then the application shall show why and shall start host Chrome only after the user chooses it, offering that choice only while the user controls the link's pane and its host can pin the checked listener.", .timeLimit(.minutes(1)),
          arguments: [(true, true), (false, true), (true, false)])
    func busyAgentPortOffersTheHostOnlyWithControl(controlsPane: Bool, pinned: Bool) async throws {
        let port = try await unusedLoopbackPort()
        let busy = try BrowserProxy(forwardingTo: "127.0.0.1", port: port) { socket, _, _ in socket.cancel() }
        _ = try await busy.start()
        defer { busy.stop() }
        let chrome = ChromeOpenCounter(), url = URL(string: "http://127.0.0.1:\(port)/a?b=1")!
        let fixture = try await presentAgentLink(url, controlsPane: controlsPane, pinned: pinned, chrome: chrome)
        defer { fixture.close() }
        try await waitForBrowserState("The failure must name the busy port", timeout: .seconds(15)) {
            fixture.labels.contains { $0.contains("couldn’t use port \(port)") }
        }
        #expect(fixture.labels.contains("Open on mini") == (controlsPane && pinned))
        try await Task.sleep(for: .milliseconds(300))
        #expect(chrome.count == 0 && fixture.sheet?.presentedViewController == nil)
        guard controlsPane, pinned else { return }
        try #require(fixture.element("Open on mini")).accessibilityActivate()
        try await waitForBrowserState("Choosing the host must open the checked page") { !chrome.requests.isEmpty }
        let request = try #require(chrome.requests.first)
        guard case .launchOffer(_, let opened) = request.action else { Issue.record("Expected a launch"); return }
        #expect(opened == url.absoluteString && request.agentListener == "127.0.0.1" && request.target == "pane")
    }

    @Test("@spec PORTS-5.71: If a localhost link uses a numeric address that the device does not have, then the application shall say that the device cannot open pages at that address and offer host Chrome with the listener at that address; if the agent is reached through another Mac, then the application shall say only that the link could not open.", .timeLimit(.minutes(1)))
    func unavailableDeviceAddressIsExplained() async throws {
        let port = try await unusedLoopbackPort()
        let chrome = ChromeOpenCounter(), url = URL(string: "http://127.0.0.10:\(port)/a?b=1")!
        let fixture = try await presentAgentLink(url, chrome: chrome)
        defer { fixture.close() }
        try await waitForBrowserState("The failure must name the address", timeout: .seconds(15)) {
            fixture.labels.contains { $0.contains("can’t open pages at 127.0.0.10") }
        }
        #expect(chrome.count == 0)
        try #require(fixture.element("Open on mini")).accessibilityActivate()
        try await waitForBrowserState("Choosing the host must open the checked page") { !chrome.requests.isEmpty }
        let request = try #require(chrome.requests.first)
        guard case .launchOffer(_, let opened) = request.action else { Issue.record("Expected a launch"); return }
        #expect(opened == url.absoluteString && request.agentListener == "127.0.0.10")
    }

    @Test("@spec PORTS-5.68: When the user chooses the host for a localhost link, the application shall open it in host Chrome without opening it on the device; if that host cannot open it, then the application shall say why.", .timeLimit(.minutes(1)), arguments: [true, false])
    func choosingTheHostNeverOpensTheDevice(pinned: Bool) async throws {
        let port = try await unusedLoopbackPort()
        let chrome = ChromeOpenCounter(), url = URL(string: "http://localhost:\(port)/a?b=1")!
        let fixture = try await presentAgentLink(url, onHost: true, pinned: pinned, chrome: chrome)
        defer { fixture.close() }
        if pinned {
            try await waitForBrowserState("The host must open the link") { !chrome.requests.isEmpty }
            #expect(chrome.requests.first?.agentListener == "127.0.0.1")
        } else {
            try await waitForBrowserState("An older host must be explained") {
                fixture.labels.contains { $0.contains("Update Graftty on mini") }
            }
            #expect(chrome.count == 0)
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!(fixture.sheet?.presentedViewController is SFSafariViewController))
    }

    @Test("@spec PORTS-5.111: While the host's worktree list is unavailable, the application shall wait five seconds for it before it connects for a localhost link, then open the link, or say that the host is disconnected and offer to try again.", .timeLimit(.minutes(1)), arguments: [true, false])
    func aMissingHostListDoesNotBlockTheLink(connected: Bool) async throws {
        let url = URL(string: "http://localhost:\(try await unusedLoopbackPort())/")!
        let connect = Self.destinationTunnel.connect
        let fixture = try await presentAgentLink(url, feed: MultiHostFeed(coordinator: nil, updates: { _ in nil }), chrome: ChromeOpenCounter(),
                                                 tunnel: LocalBrowserTunnel(isConnected: { connected }, connect: connect))
        defer { fixture.close() }
        try await waitForBrowserState("The browser must wait for the host first") {
            fixture.labels.contains { $0.contains("Waiting for pane connection") }
        }
        if connected {
            try await waitForBrowserState("The link must open without the list", timeout: .seconds(15)) {
                fixture.sheet?.presentedViewController is SFSafariViewController
            }
        } else {
            try await waitForBrowserState("The browser must say why", timeout: .seconds(15)) {
                fixture.labels.contains { $0.contains("mini is disconnected") }
            }
            #expect(fixture.labels.contains(Self.openOnDevice))
        }
    }

    @Test("@spec PORTS-5.112: When a localhost page opens on the device again, the application shall first ask the host to check its server again; if the host refuses a link from an agent, then the application shall show the reason and shall not offer the host.", .timeLimit(.minutes(1)), arguments: [true, false])
    func tryingAgainChecksTheServerAgain(serverRuns: Bool) async throws {
        let port = try await unusedLoopbackPort()
        let busy = try BrowserProxy(forwardingTo: "127.0.0.1", port: port) { socket, _, _ in socket.cancel() }
        _ = try await busy.start()
        defer { busy.stop() }
        var checks = 0
        let fixture = try await presentAgentLink(URL(string: "http://127.0.0.1:\(port)/")!, chrome: ChromeOpenCounter(), checked: {
            checks += 1
            if checks > 1, !serverRuns { throw AgentLink.Failure("The server stopped.") }
        })
        defer { fixture.close() }
        try await waitForBrowserState("The first try must fail", timeout: .seconds(15)) { fixture.labels.contains(Self.openOnDevice) }
        #expect(checks == 1 && fixture.labels.contains("Open on mini"))
        await busy.stopAndWait()
        try #require(fixture.element(Self.openOnDevice)).accessibilityActivate()
        if serverRuns {
            _ = try await openSafari(in: fixture)
        } else {
            try await waitForBrowserState("The host's reason must appear", timeout: .seconds(15)) {
                fixture.labels.contains { $0.contains("The server stopped.") }
            }
            #expect(fixture.labels.contains(Self.openOnDevice) && !fixture.labels.contains("Open on mini"))
        }
        #expect(checks == 2)
    }

    @Test("A check from the host is used only while it is recent", .timeLimit(.minutes(1)), arguments: [30, 61])
    func anOldCheckIsMadeAgain(age: Int) async throws {
        let port = try await unusedLoopbackPort(), listener = try #require(BrowserDestination(host: "127.0.0.1", port: Int(port)))
        var checks = 0
        let fixture = try present {
            DeviceBrowserView(target: "pane", hostID: UUID(), place: .init(device: "iPhone", host: "mini"), canUseHost: true,
                              connectionProvider: { nil }, originalURL: URL(string: "http://localhost:\(port)/")!,
                              checkedListener: listener, approvedAt: .now - .seconds(age), checkAgain: { _ in checks += 1; return listener },
                              authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true },
                              makeTunnel: { Self.destinationTunnel })
        }
        defer { fixture.close() }
        _ = try await openSafari(in: fixture)
        #expect(checks == (age > 60 ? 1 : 0))
    }

    @Test func anotherHostsPaneDoesNotControlTheLink() async throws {
        let url = URL(string: "http://localhost:3000/")!
        let link = try await checkedLink(url, pinned: true)
        let relay = Self.host("relay"), origin = Self.host("origin")
        // The pane is controlled through the relay, which its own host does not recognize.
        let page = try MobileAgentLink(url: url, host: relay, worktree: nil).page(link, on: origin, session: "pane")
        #expect(page.hostLaunch == nil)
        #expect(throws: AgentLink.Failure.self) {
            try MobileAgentLink(url: url, host: relay, worktree: nil, onHost: true).page(link, on: origin, session: "pane")
        }
        #expect(try MobileAgentLink(url: url, host: origin, worktree: nil).page(link, on: origin, session: nil).hostLaunch == nil)
    }

    @Test("@spec PORTS-5.69: While a localhost link from the terminal is open in the device's Safari, the application shall keep it open when the pane's connection is suspended; if the page came through another Mac, then the application shall close it.", .timeLimit(.minutes(1)), arguments: [false, true])
    func suspendedPaneKeepsOnlySafariOpen(relayed: Bool) async throws {
        let url = URL(string: "http://localhost:\(try await unusedLoopbackPort())/")!
        let state = PaneControlState(), chrome = ChromeOpenCounter()
        let fixture = try await presentAgentLink(url, relayed: relayed, state: state, chrome: chrome, tunnel: Self.destinationTunnel)
        defer { fixture.close() }
        if relayed {
            try await waitForBrowserState("The isolated page must appear") { fixture.labels.contains("Via mini") }
            #expect(!(fixture.sheet?.presentedViewController is SFSafariViewController))
        } else { _ = try await openSafari(in: fixture) }
        state.controlsPane = false
        if relayed {
            try await waitForBrowserState("Suspension must close the isolated page") { fixture.sheet == nil }
        } else {
            // A dismissal under Safari finishes later than an uncovered sheet's.
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(100))
                try #require(fixture.sheet?.presentedViewController is SFSafariViewController)
            }
        }
        #expect(chrome.count == 0)
    }

    @MainActor @Observable
    final class PaneControlState { var controlsPane = true }

    private static let openOnDevice: String = {
        let place = BrowserPlace.thisDevice(host: nil)
        return place.openOn(place.device)
    }()

    private static func host(_ name: String) -> Host { Host(label: name, baseURL: URL(string: "tailcat:")!) }

    /// Answers each connection with the address it was forwarded to.
    nonisolated private static let destinationTunnel = LocalBrowserTunnel(isConnected: { true }, connect: { socket, host, port, _ in
        try await BrowserProxy.send(Data("\(host):\(port)".utf8), to: socket)
        socket.cancel()
    })

    private func checkedLink(_ url: URL, pinned: Bool) async throws -> AgentLink {
        let row = WorktreePanes(path: "/fixture", displayName: "fixture", repoDisplayName: "fixture",
            displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        let listener = WorktreeAuthenticationURL.canonicalLoopbackHost(url.host ?? "") == "localhost" ? try #require(URL(string: "http://127.0.0.1:\(url.port ?? 80)/")) : url
        return try await AgentLink.resolve(url, in: row, deviceID: nil) { _ in
            .openResource(pinned ? .agentPort(listener) : .url(listener))
        }
    }

    private func presentAgentLink(_ url: URL, onHost: Bool = false, controlsPane: Bool = true, pinned: Bool = true, relayed: Bool = false,
                                  state: PaneControlState? = nil, feed: MultiHostFeed? = nil, chrome: ChromeOpenCounter,
                                  checked: @escaping @MainActor () throws -> Void = {},
                                  tunnel: LocalBrowserTunnel = HostBrowserProxyTests.destinationTunnel) async throws -> SheetFixture {
        let link = relayed ? try AgentLink.relayed(url, response: .openResource(.agentPort(url))) : try await checkedLink(url, pinned: pinned)
        let host = Self.host("mini")
        let request = MobileAgentLink(url: url, host: host, worktree: nil, session: "pane", onHost: onHost)
        return try present {
            MobileAgentBrowser(request: request, controlsPane: state?.controlsPane ?? controlsPane, belongsToPane: state != nil)
                .environment(\.multiHostFeed, feed)
                .environment(\.agentPageTransport, .init(load: { try checked(); return try $0.page(link, on: host, session: "pane") },
                                                         makeTunnel: { tunnel }, driverProvider: { chrome.opened() }))
        }
    }

    @Test("@spec CHROME-4.7: While multiple device browsers share a Mac callback endpoint, the application shall skip a suspended browser's retained connector and forward through an active browser before writing socket data.", .timeLimit(.minutes(1)))
    func suspendedLocalLeaseFallsBackToActiveWindow() async throws {
        let first = LocalBrowserController(), second = LocalBrowserController()
        first.allowed = true; second.allowed = true
        defer { first.stop(); second.stop() }
        let url = URL(string: "http://127.0.0.1:32188/")!, hostID = UUID()
        let tunnel = LocalBrowserTunnel(isConnected: { true }, connect: { socket, _, _, _ in
            try await BrowserProxy.send(Data("alive".utf8), to: socket)
            socket.cancel()
        })
        for (index, local) in [first, second].enumerated() {
            local.open(url: url, hostID: hostID, makeTunnel: { tunnel },
                       authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true })
            // Hosted simulators can delay listener readiness. Wait for the
            // preparation outcome, and report failures without waiting out the budget.
            let started = ContinuousClock.now
            let deadline = started + .seconds(15)
            while local.session.url == nil, local.session.error == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(local.session.url == url,
                         "Browser \(index + 1) did not prepare after \(started.duration(to: ContinuousClock.now)); preparing=\(local.session.preparing), error=\(local.session.error ?? "none")")
        }
        second.allowed = false
        let socket = NWConnection(host: "127.0.0.1", port: 32188, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.safari.active-window.test"))
        defer { socket.cancel() }
        #expect(try await Self.receive(5, from: socket) == Data("alive".utf8))
        #expect(second.session.url == url)
    }

    @MainActor @Observable
    final class BrowserLifecycleState {
        var active = true
        var ready = true
        var owner = true
        var generation = 1
        var lastConnected: Int?
        var renderedReadiness: BrowserLifecycleReadiness?
    }
    struct BrowserLifecycleReadiness: Equatable {
        let active: Bool
        let ready: Bool
    }
    private struct BrowserLifecycleFixture: View {
        let state: BrowserLifecycleState
        let local: LocalBrowserController
        let url: URL
        var authenticate: (URL) async throws -> WorktreePortClient.AuthenticationPreview = { .init(url: $0, callbackHost: "localhost") }
        var body: some View {
            let readiness = BrowserLifecycleReadiness(active: state.active, ready: state.ready)
            DeviceBrowserView(target: "pane", hostID: UUID(), place: .init(device: "iPhone", host: "mini"), canUseHost: state.owner,
                              connectionProvider: { nil }, originalURL: url, authenticate: authenticate,
                              isPaneOwner: { state.owner }, paneReady: state.ready, local: local, makeTunnel: {
                                  let generation = state.generation
                                  return LocalBrowserTunnel(isConnected: { await MainActor.run { state.generation == generation } },
                                                            connect: { socket, _, _, _ in
                                      await MainActor.run { state.lastConnected = generation }
                                      try await BrowserProxy.send(Data("alive".utf8), to: socket)
                                      socket.cancel()
                                  })
                              })
                .environment(\.scenePhase, state.active ? .active : .background)
                .onChange(of: readiness, initial: true) { _, value in
                    state.renderedReadiness = value
                }
        }
    }

    @Test("@spec CHROME-4.4: If a canceled device attempt resumes after another explicit attempt opens its callback, then the application shall preserve the replacement listener and ignore the obsolete transport result.", .timeLimit(.minutes(1)))
    func staleLocalTransportCannotReleaseReplacementListener() async throws {
        let local = LocalBrowserController()
        local.allowed = true
        defer { local.stop() }
        let url = URL(string: "http://127.0.0.1:32183/")!
        let hostID = UUID()
        var held: CheckedContinuation<LocalBrowserTunnel?, Never>?
        let tunnel = LocalBrowserTunnel(isConnected: { true }, connect: { socket, _, _, _ in
            try await BrowserProxy.send(Data("alive".utf8), to: socket)
            socket.cancel()
        })
        local.open(url: url, hostID: hostID, makeTunnel: {
            await withCheckedContinuation { held = $0 }
        }, authenticate: { .init(url: $0, callbackHost: "127.0.0.1") }, isPaneOwner: { true })
        let heldDeadline = ContinuousClock.now + .seconds(2)
        while held == nil, ContinuousClock.now < heldDeadline { await Task.yield() }
        let pending = try #require(held)
        local.stop()
        local.open(url: url, hostID: hostID, makeTunnel: { tunnel },
                   authenticate: { .init(url: $0, callbackHost: "127.0.0.1") }, isPaneOwner: { true })
        let deadline = ContinuousClock.now + .seconds(2)
        while local.session.url == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(local.session.url == url)
        pending.resume(returning: tunnel)
        try await Task.sleep(for: .milliseconds(100))
        let socket = NWConnection(host: "127.0.0.1", port: 32183, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.safari.stale-transport.test"))
        defer { socket.cancel() }
        #expect(try await Self.receive(5, from: socket) == Data("alive".utf8))
        #expect(local.session.url == url)
    }

    @Test("@spec PORTS-5.122: If a host ends access to the server of a page that is open on an iPhone or iPad, then the application shall close the page and show the host's reason.", .timeLimit(.minutes(1)))
    func endedAccessClosesThePageWithTheReason() async throws {
        let local = LocalBrowserController(place: .init(device: "iPhone", host: "mini"))
        local.allowed = true
        defer { local.stop() }
        let reason = "A different server now uses port 32194. Open the page again to use it."
        let tunnel = LocalBrowserTunnel(isConnected: { true }, connect: { _, _, _, _ in throw PageAccess.Ended(message: reason) })
        local.open(url: URL(string: "http://127.0.0.1:32194/")!, hostID: UUID(), makeTunnel: { tunnel },
                   authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true })
        try await waitForBrowserState("The page must open", timeout: .seconds(15)) { local.session.url != nil }
        let socket = NWConnection(host: "127.0.0.1", port: 32194, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.ended-access.test"))
        defer { socket.cancel() }
        try await waitForBrowserState("The page must close", timeout: .seconds(15)) { local.session.url == nil }
        #expect(local.session.error == reason)
    }

    @Test(.timeLimit(.minutes(1)))
    func endedAccessToAnotherPortKeepsThePageOpen() async throws {
        let local = LocalBrowserController(place: .init(device: "iPhone", host: "mini"))
        local.allowed = true
        defer { local.stop() }
        let port = try await unusedLoopbackPort(), other = try await unusedLoopbackPort()
        let tunnel = LocalBrowserTunnel(isConnected: { true }, connect: { _, _, _, _ in throw PageAccess.Ended(message: "ended") })
        local.open(url: URL(string: "http://127.0.0.1:\(port)/?redirect_uri=http%3A%2F%2F127.0.0.1%3A\(other)%2Fcallback")!, hostID: UUID(),
                   makeTunnel: { tunnel }, authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true })
        try await waitForBrowserState("The page must open", timeout: .seconds(15)) { local.session.url != nil }
        let socket = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: other)!, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.other-port.test"))
        defer { socket.cancel() }
        await withCheckedContinuation { continuation in
            socket.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in continuation.resume() }
        }
        #expect(local.session.url != nil && local.session.error == nil)
    }

    @Test func busyDevicePortIsNamed() async throws {
        let place = BrowserPlace(device: "iPhone", host: "mini")
        let first = LocalBrowserController(place: place), second = LocalBrowserController(place: place)
        first.allowed = true; second.allowed = true
        defer { first.stop(); second.stop() }
        let url = URL(string: "http://127.0.0.1:32190/")!
        let tunnel = LocalBrowserTunnel(isConnected: { true }, connect: { socket, _, _, _ in socket.cancel() })
        for local in [first, second] {
            local.open(url: url, hostID: UUID(), makeTunnel: { tunnel },
                       authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true })
            try await waitForBrowserState("Preparation must finish", timeout: .seconds(15)) {
                local.session.url != nil || local.session.error != nil
            }
        }
        #expect(first.session.url == url)
        #expect(second.session.error == "Port 32190 is already in use by a page or sign-in from another host, or to another address. Close it and try again.")
    }

    @Test("@spec CHROME-4.17: If the host refuses to prepare a sign-in on the device, then the application shall show the host's reason.", .timeLimit(.minutes(1)))
    func hostSignInRefusalIsShown() async throws {
        let reason = "The sign-in callback is no longer listening in this worktree. Start re-auth again."
        let signIn = URL(string: "https://example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A32191%2Fcallback")!
        let fixture = try present {
            DeviceBrowserView(target: "pane", hostID: UUID(), place: .init(device: "iPhone", host: "mini"), canUseHost: true,
                              connectionProvider: { nil }, originalURL: signIn, authenticate: { url in
                                  try await WorktreePortClient.authenticate(url, in: "/tree") { _ in
                                      .error(code: "authentication-unavailable", message: reason, forceAllowed: false, shortStatus: nil)
                                  }
                              }, isPaneOwner: { true })
        }
        defer { fixture.close() }
        try await waitForBrowserState("The failure screen must appear") { fixture.labels.contains("Open on iPhone") }
        #expect(fixture.labels.contains { $0.contains(reason) }, "Shown: \(fixture.labels)")
    }

    @Test("@spec CHROME-4.18: When a localhost page with a localhost sign-in callback opens on the device, the application shall forward both the page's port and the callback's port without requesting sign-in approval, and name only the port that it cannot use.", .timeLimit(.minutes(1)))
    func localhostSignInPageForwardsBothPorts() async throws {
        let place = BrowserPlace(device: "iPhone", host: "mini")
        let first = LocalBrowserController(place: place), second = LocalBrowserController(place: place)
        first.allowed = true; second.allowed = true
        defer { first.stop(); second.stop() }
        let url = URL(string: "http://localhost:32192/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A32193%2Fcb")!
        let tunnel = LocalBrowserTunnel(isConnected: { true }, connect: { socket, host, port, _ in
            try await BrowserProxy.send(Data("\(host):\(port)".utf8), to: socket)
            socket.cancel()
        })
        for local in [first, second] {
            local.open(url: url, hostID: UUID(), makeTunnel: { tunnel }, authenticate: { url in
                try await WorktreePortClient.authenticate(url, in: "/tree") { _ in
                    Issue.record("A localhost page has no sign-in to approve")
                    throw CancellationError()
                }
            }, isPaneOwner: { true })
            try await waitForBrowserState("Preparation must finish", timeout: .seconds(15)) {
                local.session.url != nil || local.session.error != nil
            }
        }
        try #require(first.session.url == url, "\(first.session.error ?? "none")")
        for port in [32192, 32193] {
            let socket = connection(to: port)
            defer { socket.cancel() }
            #expect(try await Self.receive(15, from: socket) == Data("localhost:\(port)".utf8))
        }
        #expect(second.session.error == place.portHeld(32192))
        first.stop()
        var busy: BrowserProxy?
        try await waitForBrowserState("The callback's port must be free again") {
            busy = try? BrowserProxy(forwardingTo: "127.0.0.1", port: 32193) { socket, _, _ in socket.cancel() }
            return (try? await busy?.start()) != nil
        }
        defer { busy?.stop() }
        second.open(url: url, hostID: UUID(), makeTunnel: { tunnel },
                    authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true })
        try await waitForBrowserState("The page must fail", timeout: .seconds(15)) {
            second.session.url != nil || second.session.error != nil
        }
        #expect(second.session.error == "iPhone couldn’t use port 32193. Close anything using that port and try again.")
    }

    @Test("@spec CHROME-4.19: If a server on the host refuses one connection from a page open on the device, then the application shall fail only that connection and keep the page open.", .timeLimit(.minutes(1)))
    func refusedConnectionKeepsThePageOpen() async throws {
        let calls = ConnectionCounter()
        let local = try await openSignIn(callbackPort: 32194, tunnel: LocalBrowserTunnel(isConnected: { true }, connect: { socket, _, _, _ in
            // The sign-in tool answers its callback, then exits before the favicon request.
            guard await calls.next() == 1 else { throw RefusedConnection() }
            try await BrowserProxy.send(Data("alive".utf8), to: socket)
            socket.cancel()
        }))
        defer { local.stop() }
        let callback = connection(to: 32194)
        defer { callback.cancel() }
        #expect(try await Self.receive(5, from: callback) == Data("alive".utf8))
        let favicon = connection(to: 32194)
        defer { favicon.cancel() }
        try await waitForBrowserState("The second request must reach the host") { await calls.count == 2 }
        let refused = (try? await Self.receive(5, from: favicon)) ?? Data()
        #expect(refused.isEmpty, "The refused connection must close without data")
        try await Task.sleep(for: .milliseconds(400))
        #expect(local.session.url != nil && local.session.error == nil, "\(local.session.error ?? "none")")
    }

    @Test("A lost host connection still closes the page and says so", .timeLimit(.minutes(1)), arguments: [true, false])
    func lostHostConnectionClosesThePage(noTransport: Bool) async throws {
        let calls = ConnectionCounter()
        let local = try await openSignIn(callbackPort: 32195, tunnel: LocalBrowserTunnel(
            // Without a transport, only the failed request can report the loss here.
            isConnected: { if noTransport { true } else { await calls.count == 0 } },
            connect: { _, _, _, _ in
                _ = await calls.next()
                if noTransport { throw DirectSSHHostConnection.ConnectionError.notConnected }
                throw RefusedConnection()
            }))
        defer { local.stop() }
        let socket = connection(to: 32195)
        defer { socket.cancel() }
        try await waitForBrowserState("The loss must close the page") { local.session.error != nil }
        #expect(local.session.url == nil && local.session.error?.contains("mini") == true)
    }

    private struct RefusedConnection: Error {}

    private actor ConnectionCounter {
        private(set) var count = 0
        func next() -> Int { count += 1; return count }
    }

    @Test("@spec PORTS-5.108: If a link that opens on the device or through its host names an address that means something else on each machine, then the mobile application shall say that the device can't open it, without connecting to the host.", .timeLimit(.minutes(1)),
          arguments: ["http://0.0.0.0:3000/", "http://0:3000/", "http://2852039166/"], [true, false])
    func addressesOfTheDeviceItselfAreRefused(text: String, onDevice: Bool) async throws {
        let url = try #require(URL(string: text))
        let fixture = try present {
            if onDevice {
                DeviceBrowserView(target: "pane", hostID: UUID(), place: .init(device: "iPhone", host: "mini"), canUseHost: true,
                                  connectionProvider: { Issue.record("Connected to the host"); return nil }, originalURL: url,
                                  authenticate: { .init(url: $0, callbackHost: "localhost") }, isPaneOwner: { true })
            } else {
                HostBrowserView(url: url, host: Self.host("mini"), connectionProvider: { Issue.record("Connected to the host"); return nil })
            }
        }
        defer { fixture.close() }
        try await waitForBrowserState("The refusal must name the address", timeout: .seconds(15)) {
            fixture.labels.contains { $0.contains("can’t open") && $0.contains(url.host ?? "") }
        }
        #expect(fixture.sheet?.presentedViewController == nil)
    }

    private func connection(to port: Int, host: String = "127.0.0.1") -> NWConnection {
        let socket = NWConnection(host: .init(host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.safari.page.test"))
        return socket
    }

    /// An approved public sign-in whose callback port is forwarded to the host.
    private func openSignIn(callbackPort: Int, tunnel: LocalBrowserTunnel) async throws -> LocalBrowserController {
        let local = LocalBrowserController(place: .init(device: "iPhone", host: "mini"))
        local.allowed = true
        let url = URL(string: "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A\(callbackPort)%2Fcallback")!
        local.open(url: url, hostID: UUID(), makeTunnel: { tunnel },
                   authenticate: { .init(url: $0, callbackHost: "127.0.0.1") }, isPaneOwner: { true })
        try await waitForBrowserState("The sign-in must be ready", timeout: .seconds(15)) {
            local.session.url != nil || local.session.error != nil
        }
        try #require(local.session.url == url, "\(local.session.error ?? "none")")
        return local
    }

    @Test func cancelledListenerStartCannotReleaseActiveLocalPage() async throws {
        let network = HostBrowserNetwork()
        defer { network.stop() }
        let url = URL(string: "http://127.0.0.1:32184/")!, hostID = UUID()
        let connector: HostBrowserNetwork.Connector = { socket, _, _, _ in
            try await BrowserProxy.send(Data("alive".utf8), to: socket)
            socket.cancel()
        }
        try await network.startLocalPage(url: url, hostID: hostID, connect: connector)
        var held: CheckedContinuation<Void, Never>?
        let stale = Task {
            await withCheckedContinuation { held = $0 }
            do {
                try await network.startLocalPage(url: url, hostID: hostID, connect: connector)
                Issue.record("A canceled start must be rejected.")
            } catch is CancellationError { }
            catch { Issue.record("Expected cancellation before resource mutation.") }
        }
        while held == nil { await Task.yield() }
        stale.cancel()
        held?.resume()
        await stale.value
        let socket = NWConnection(host: "127.0.0.1", port: 32184, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.safari.cancelled-start.test"))
        defer { socket.cancel() }
        #expect(try await Self.receive(5, from: socket) == Data("alive".utf8))
    }

    @Test func obsoleteDisconnectedWatcherCannotStopReplacement() async throws {
        let local = LocalBrowserController()
        local.allowed = true
        let gate = ConnectionStateGate()
        defer {
            local.stop()
            Task { await gate.resumeDisconnected() }
        }
        let url = URL(string: "http://127.0.0.1:32185/")!, hostID = UUID()
        let connect: HostBrowserNetwork.Connector = { socket, _, _, _ in
            try await BrowserProxy.send(Data("alive".utf8), to: socket)
            socket.cancel()
        }
        let oldTunnel = LocalBrowserTunnel(isConnected: { await gate.connected() }, connect: connect)
        local.open(url: url, hostID: hostID, makeTunnel: { oldTunnel },
                   authenticate: { .init(url: $0, callbackHost: "127.0.0.1") }, isPaneOwner: { true })
        try await waitForBrowserState("Original connection watcher did not start", timeout: .seconds(15)) {
            if local.session.error != nil { return true }
            return await gate.isHeld
        }
        try #require(await gate.isHeld, "Original browser failed to prepare: \(local.session.error ?? "none")")
        local.stop()
        let replacement = LocalBrowserTunnel(isConnected: { true }, connect: connect)
        local.open(url: url, hostID: hostID, makeTunnel: { replacement },
                   authenticate: { .init(url: $0, callbackHost: "127.0.0.1") }, isPaneOwner: { true })
        try await waitForBrowserState("Replacement browser did not finish preparing", timeout: .seconds(15)) {
            local.session.url != nil || local.session.error != nil
        }
        try #require(local.session.url == url, "Replacement browser failed to prepare: \(local.session.error ?? "none")")
        await gate.resumeDisconnected()
        try await Task.sleep(for: .milliseconds(100))
        #expect(local.session.url == url)
        let socket = NWConnection(host: "127.0.0.1", port: 32185, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.safari.stale-watcher.test"))
        defer { socket.cancel() }
        #expect(try await Self.receive(5, from: socket) == Data("alive".utf8))
    }

    private actor ConnectionStateGate {
        var calls = 0
        var held: CheckedContinuation<Bool, Never>?
        var isHeld: Bool { held != nil }
        func connected() async -> Bool {
            calls += 1
            if calls == 2, !Task.isCancelled { return await withCheckedContinuation { held = $0 } }
            return true
        }
        func resumeDisconnected() { held?.resume(returning: false); held = nil }
    }

    private actor SafariCallbackProbe {
        var request: String?
        private(set) var stage = "waiting for provider request"
        func providerRequested() { stage = "provider requested; waiting for callback connection" }
        func providerFailed() { stage = "provider redirect send failed" }
        func callbackConnected() { stage = "callback connected; waiting for HTTP request" }
        func record(_ bytes: Data) { request = String(decoding: bytes, as: UTF8.self) }
    }

    nonisolated private static func readRequest(from socket: NWConnection) async throws -> Data {
        // Speculative WebKit connections may remain idle. Cancel the socket
        // independently of the main actor so a pending receive always resumes.
        let deadline = DispatchWorkItem { socket.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: deadline)
        defer { deadline.cancel() }
        return try await readRequest { maximumLength in
            try await receiveChunk(from: socket, maximumLength: maximumLength)
        }
    }

    nonisolated private static func receiveChunk(from socket: NWConnection, maximumLength: Int) async throws -> (Data, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            socket.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (data ?? Data(), complete)) }
            }
        }
    }

    nonisolated private static func readRequest(receive: (Int) async throws -> (Data, Bool)) async throws -> Data {
        var request = Data()
        let headerEnd = Data("\r\n\r\n".utf8)
        while request.range(of: headerEnd) == nil {
            try #require(request.count < 16_384, "HTTP fixture headers exceed 16 KiB")
            let remaining = 16_384 - request.count
            let (chunk, complete): (Data, Bool)
            do {
                (chunk, complete) = try await receive(remaining)
            } catch {
                if !request.isEmpty { Issue.record("HTTP fixture receive failed after a partial request: \(error)") }
                throw error
            }
            request.append(chunk)
            // An unused speculative connection must receive no HTTP response.
            if complete && request.isEmpty { return Data() }
            try #require(!complete || request.range(of: headerEnd) != nil, "HTTP fixture received truncated headers")
        }
        try #require(String(decoding: request, as: UTF8.self).hasPrefix("GET /"))
        return request
    }

    /// A sign-in provider's redirect to its OAuth callback, closing the connection.
    nonisolated private static func redirectResponse(to callback: URL) -> Data {
        Data("HTTP/1.1 302 Found\r\nLocation: \(callback.absoluteString)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }

    private func expectPage(_ expected: String, url: URL, configuration: WKWebViewConfiguration) async throws {
        let view = WKWebView(frame: .zero, configuration: configuration)
        let navigation = NavigationProbe()
        view.navigationDelegate = navigation
        // iOS 26 can defer a detached WebKit view's first navigation. Mount it
        // as the browser sheet does, and tear down its load before the listener.
        let scene = try #require(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        let controller = UIViewController()
        controller.view = view
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            view.stopLoading()
            view.navigationDelegate = nil
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        // A fresh CI simulator can take over 30 seconds to start WebContent
        // and GPU processes. Finish immediately on navigation or its failure.
        var wait = MainThreadStallDeadline(.seconds(60))
        while !navigation.finished, navigation.failure == nil, wait.hasTimeLeft() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(navigation.failure == nil, "\(String(describing: navigation.failure))")
        try #require(navigation.finished, "WebKit did not finish loading the fixture page within 60 seconds")
        let body = try await view.evaluateJavaScript("document.body.textContent") as? String
        #expect(body == expected)
    }

    nonisolated private static func servePage(_ body: String, socket: NWConnection, reply: Data) async throws {
        try await startHTTPFixture(socket: socket, reply: reply) { _ in pageResponse(body) }
    }

    nonisolated private static func startHTTPFixture(socket: NWConnection, reply: Data,
                                                     response: @escaping @Sendable (Data) async -> Data) async throws {
        if !reply.isEmpty { try await BrowserProxy.send(reply, to: socket) }
        // The SSH bridge returns once the tunnel is established. Serve HTTP
        // independently so its request does not consume the SOCKS handshake deadline.
        Task {
            let deadline = DispatchWorkItem { socket.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: deadline)
            defer { deadline.cancel(); socket.cancel() }
            // Unused speculative sockets can reset before sending a request.
            try? await serveHTTP(receive: { try await receiveChunk(from: socket, maximumLength: $0) }, send: { bytes in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    socket.send(content: bytes, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    })
                }
                while let (_, complete) = try? await receiveChunk(from: socket, maximumLength: 16_384), !complete {}
            }, response: response)
        }
    }

    nonisolated private static func serveHTTP(receive: (Int) async throws -> (Data, Bool), send: (Data) async throws -> Void,
                                              response: (Data) async -> Data) async throws {
        let request = try await readRequest(receive: receive)
        guard !request.isEmpty else { return }
        do {
            try await send(response(request))
        } catch {
            Issue.record("HTTP fixture could not send its response: \(error)")
            throw error
        }
    }

    nonisolated private static func pageResponse(_ body: String) -> Data {
        let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        return Data(response.utf8)
    }

    @Test func browserWindowsShareTheSameHostEndpoint() async throws {
        let first = HostBrowserNetwork(), second = HostBrowserNetwork()
        defer { first.stop(); second.stop() }
        let url = URL(string: "http://127.0.0.1:32124/")!
        let hostID = UUID()
        let connect: HostBrowserNetwork.Connector = { socket, _, _, reply in
            #expect(reply.isEmpty)
            try await BrowserProxy.send(Data("shared".utf8), to: socket)
            socket.cancel()
        }
        _ = try await first.start(url: url, dataStoreIdentifier: hostID) { _, _, _, _ in throw ExpectedFailure() }
        _ = try await second.start(url: url, dataStoreIdentifier: hostID, connect: connect)
        first.stop()
        let socket = NWConnection(host: "127.0.0.1", port: 32124, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.browser.shared.test"))
        defer { socket.cancel() }
        #expect(try await Self.receive(6, from: socket) == Data("shared".utf8))
    }

    @Test(.timeLimit(.minutes(10))) func closingSecondWindowPreservesFirstWindowsLoopbackForwarder() async throws {
        let first = HostBrowserNetwork(), second = HostBrowserNetwork()
        defer { first.stop(); second.stop() }
        let url = URL(string: "http://127.0.0.1:32128/")!
        let hostID = Self.loopbackHostID
        let configuration = try await first.start(url: url, dataStoreIdentifier: hostID) { socket, _, _, reply in
            try await Self.servePage("surviving-window", socket: socket, reply: reply)
        }
        _ = try await second.start(url: url, dataStoreIdentifier: hostID) { _, _, _, _ in throw ExpectedFailure() }
        second.stop()
        try await expectPage("surviving-window", url: url, configuration: configuration)
    }

    @Test(.timeLimit(.minutes(1)))
    func backgroundWindowsDisconnectedLeaseDoesNotBlockActiveWindow() async throws {
        let first = HostBrowserNetwork(), second = HostBrowserNetwork()
        defer { first.stop(); second.stop() }
        let url = URL(string: "http://127.0.0.1:32129/")!
        let hostID = UUID()
        _ = try await first.start(url: url, dataStoreIdentifier: hostID) { socket, _, _, reply in
            try await Self.servePage("active-window", socket: socket, reply: reply)
        }
        _ = try await second.start(url: url, dataStoreIdentifier: hostID) { _, _, _, _ in
            throw DirectSSHHostConnection.ConnectionError.notConnected
        }
        // A background scene can keep its browser view and lease while its
        // coordinator has closed. Do not stop the second browser here.
        // WebKit bypasses SOCKS for loopback. Exercise the same listener
        // directly so WebKit startup cannot stall this lease fallback check.
        let socket = NWConnection(host: "127.0.0.1", port: 32129, using: .tcp)
        let deadline = DispatchWorkItem { socket.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: deadline)
        defer { deadline.cancel(); socket.cancel() }
        socket.start(queue: DispatchQueue(label: "graftty.browser.loopback.test"))
        try await BrowserProxy.send(Data("GET / HTTP/1.1\r\nHost: 127.0.0.1:32129\r\nConnection: close\r\n\r\n".utf8), to: socket)
        let expected = Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 13\r\nConnection: close\r\n\r\nactive-window".utf8)
        #expect(try await Self.receive(expected.count, from: socket) == expected)
        #expect(try await Self.receive(1, from: socket).isEmpty, "The response must end with TCP EOF")
    }

    @Test func conflictingHostPreservesTheOpenBrowser() async throws {
        let first = HostBrowserNetwork(), second = HostBrowserNetwork()
        defer { first.stop(); second.stop() }
        let url = URL(string: "http://127.0.0.1:32126/")!
        _ = try await first.start(url: url, dataStoreIdentifier: UUID()) { socket, _, _, _ in
            try await BrowserProxy.send(Data("first".utf8), to: socket)
            socket.cancel()
        }
        do {
            _ = try await second.start(url: url, dataStoreIdentifier: UUID()) { socket, _, _, _ in socket.cancel() }
            Issue.record("A different host took over the active endpoint")
        } catch {
            #expect(error.localizedDescription.contains("another host"))
        }
        let socket = NWConnection(host: "127.0.0.1", port: 32126, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.browser.conflict.test"))
        defer { socket.cancel() }
        #expect(try await Self.receive(5, from: socket) == Data("first".utf8))
    }

    @Test func conflictingCallbackDestinationPreservesTheOpenBrowser() async throws {
        let first = HostBrowserNetwork(), second = HostBrowserNetwork()
        defer { first.stop(); second.stop() }
        let hostID = UUID()
        _ = try await first.start(url: URL(string: "http://localhost:32138/")!, dataStoreIdentifier: hostID) { socket, host, _, _ in
            #expect(host == "localhost")
            try await BrowserProxy.send(Data("first".utf8), to: socket)
            socket.cancel()
        }
        let authorization = URL(string: "https://example.invalid/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A32138%2Fcallback")!
        do {
            _ = try await second.start(url: authorization, dataStoreIdentifier: hostID, callbackHost: "127.0.0.1") { socket, _, _, _ in socket.cancel() }
            Issue.record("A different destination took over the active endpoint")
        } catch {
            #expect(error.localizedDescription.contains("already open"))
        }
        let socket = NWConnection(host: "127.0.0.1", port: 32138, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.browser.callback.conflict.test"))
        defer { socket.cancel() }
        #expect(try await Self.receive(5, from: socket) == Data("first".utf8))
    }

    @Test func supersededStartCannotStopItsReplacement() async throws {
        let network = HostBrowserNetwork()
        defer { network.stop() }
        let url = URL(string: "http://127.0.0.1:32127/")!
        let hostID = UUID()
        let connect: HostBrowserNetwork.Connector = { socket, _, _, _ in
            try await BrowserProxy.send(Data("current".utf8), to: socket)
            socket.cancel()
        }
        let first = Task { try await network.start(url: url, dataStoreIdentifier: hostID, connect: connect) }
        await Task.yield()
        _ = try await network.start(url: url, dataStoreIdentifier: hostID, connect: connect)
        _ = try? await first.value
        let socket = NWConnection(host: "127.0.0.1", port: 32127, using: .tcp)
        socket.start(queue: DispatchQueue(label: "graftty.browser.replacement.test"))
        defer { socket.cancel() }
        #expect(try await Self.receive(7, from: socket) == Data("current".utf8))
    }

    @Test func loopbackDefaultPortIgnoresSchemeCase() throws {
        let endpoint = try #require(HostBrowserNetwork.LoopbackEndpoint(url: URL(string: "HTTPS://localhost/")!))
        #expect(endpoint.port == 443)
        #expect(HostBrowserNetwork.LoopbackEndpoint(url: URL(string: "HTTP://localhost/")!)?.port == 80)
    }

    @Test func rapidBrowserRestartReleasesItsPreviousEndpoint() async throws {
        let network = HostBrowserNetwork()
        defer { network.stop() }
        let url = URL(string: "http://127.0.0.1:32125/")!
        let hostID = UUID()
        for _ in 0..<20 {
            _ = try await network.start(url: url, dataStoreIdentifier: hostID) { socket, _, _, _ in socket.cancel() }
        }
    }

    @Test("@spec PORTS-5.48: When the mobile host browser configures its proxy, the application shall route loopback domains and the selected private origin through the authenticated host tunnel.")
    func webKitConfigurationUsesProxy() async throws {
        let proxy = try BrowserProxy { _, _, _ in }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let dataStoreID = UUID(uuidString: "8B2C0D79-593D-43E0-84ED-65F34236DB14")!
        let config = HostBrowserProxyConfiguration.make(
            proxy: proxy,
            port: port,
            dataStoreIdentifier: dataStoreID
        )
        #expect(config.websiteDataStore.isPersistent)
        #expect(config.websiteDataStore.identifier == dataStoreID)
        let settings = try #require(config.websiteDataStore.proxyConfigurations.first)
        #expect(config.websiteDataStore.proxyConfigurations.count == 1)
        #expect(settings.allowFailover == false)
        #expect(settings.matchDomains == ["localhost", "127.0.0.1", "::1"])
        let lan = HostBrowserProxyConfiguration.make(proxy: proxy, port: port,
            dataStoreIdentifier: UUID(), proxyHost: "192.168.0.5")
        #expect(lan.websiteDataStore.proxyConfigurations.first?.matchDomains == ["localhost", "127.0.0.1", "::1", "192.168.0.5"])
    }

    @Test("The SOCKS proxy forwards localhost unchanged to the paired Mac")
    func localhostIsResolvedByHost() async throws {
        try await expectForwarded(host: "localhost", port: 3000)
    }

    @Test("The SOCKS proxy forwards public hostnames unchanged to the paired Mac")
    func publicHostnameIsResolvedByHost() async throws {
        try await expectForwarded(host: "example.invalid", port: 443)
    }

    private func expectForwarded(host: String, port: Int) async throws {
        let expectedHost = host
        let expectedPort = port
        let proxy = try BrowserProxy { socket, requestedHost, requestedPort in
            #expect(requestedHost == expectedHost)
            #expect(requestedPort == expectedPort)
            try await BrowserProxy.send(Data([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]), to: socket)
            socket.cancel()
        }
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let socket = try await authenticatedConnection(to: proxy, port: proxyPort)
        defer { socket.cancel() }
        let hostname = Data(host.utf8)
        var request = Data([5, 1, 0, 3, UInt8(hostname.count)])
        request.append(hostname)
        request.append(contentsOf: [UInt8(port / 256), UInt8(port % 256)])
        try await BrowserProxy.send(request, to: socket)
        let reply = try await Self.receive(10, from: socket)
        #expect(reply[0] == 5)
        #expect(reply[1] == 0)
    }

    @Test("SOCKS CONNECT failures return an RFC 1928 failure reply", .timeLimit(.minutes(1)))
    func connectFailureReturnsProtocolReply() async throws {
        let proxy = try BrowserProxy { _, _, _ in throw ExpectedFailure() }
        let port = try await proxy.start()
        defer { proxy.stop() }

        let socket = try await authenticatedConnection(to: proxy, port: port)
        defer { socket.cancel() }

        let hostname = Data("example.invalid".utf8)
        var request = Data([5, 1, 0, 3, UInt8(hostname.count)])
        request.append(hostname)
        request.append(contentsOf: [0, 80])
        try await BrowserProxy.send(request, to: socket)
        let reply = try await Self.receive(10, from: socket)
        #expect(reply[0] == 5)
        #expect(reply[1] == 1)
    }

    private func authenticatedConnection(to proxy: BrowserProxy, port: UInt16) async throws -> NWConnection {
        let socket = NWConnection(
            host: "127.0.0.1",
            port: try #require(NWEndpoint.Port(rawValue: port)),
            using: .tcp
        )
        socket.start(queue: DispatchQueue(label: "graftty.browser.proxy.test-client"))

        try await BrowserProxy.send(Data([5, 1, 2]), to: socket)
        #expect(try await Self.receive(2, from: socket) == Data([5, 2]))

        let user = Data(proxy.username.utf8)
        let password = Data(proxy.password.utf8)
        var auth = Data([1, UInt8(user.count)])
        auth.append(user)
        auth.append(UInt8(password.count))
        auth.append(password)
        try await BrowserProxy.send(auth, to: socket)
        #expect(try await Self.receive(2, from: socket) == Data([1, 0]))
        return socket
    }

    private static func receive(_ count: Int, from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }

    private struct ExpectedFailure: Error {}
}

@MainActor
/// A browser wait's deadline that does not count time the main thread was
/// blocked. On CI's simulator, launching a WebKit process occasionally blocks
/// the main thread for about six minutes (one log reports a WebContent process
/// that "took 348.79 seconds to launch"), after which the page loads normally.
/// No wait on the main actor can run during that time, so charging it to the
/// deadline fails a test whose browser behaves correctly.
struct MainThreadStallDeadline {
    /// A poll that returns this late means the main thread was blocked.
    static let stallThreshold: Duration = .seconds(2)
    /// Stalls beyond this count against the deadline, so a real hang still fails.
    static let maximumStall: Duration = .seconds(8 * 60)
    private var remaining: Duration
    private var last: ContinuousClock.Instant
    private let now: () -> ContinuousClock.Instant
    private(set) var stalled: Duration = .zero

    init(_ budget: Duration, now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        remaining = budget
        self.now = now
        last = now()
    }

    mutating func hasTimeLeft() -> Bool {
        let current = now()
        let elapsed = last.duration(to: current)
        last = current
        if elapsed >= Self.stallThreshold, stalled + elapsed <= Self.maximumStall {
            stalled += elapsed
            print("WebKit blocked the main thread for \(elapsed) during a browser wait")
        } else {
            remaining -= elapsed
        }
        return remaining > .zero
    }
}

private final class NavigationProbe: NSObject, WKNavigationDelegate {
    var finished = false
    var failure: Error?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failure = error }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failure = error }
}
#endif
