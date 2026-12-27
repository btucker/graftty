#if os(macOS)
import CryptoKit
import Foundation
import Network
import NIOCore
import NIOPosix
import GrafttyHostAgent
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import Testing

@Suite("Mac-to-Mac authenticated SSH loopback", .serialized)
struct RemoteMacConnectionLoopbackTests {
    @Test("Compute Expansion sends the working copy over authenticated SSH and leaves both checkouts alone",
          .timeLimit(.minutes(1)))
    func computeExpansionOverSSH() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = "https://example.org/team/project"
        func git(_ folder: URL, _ args: String...) async throws {
            _ = try await GitRunner.run(args: args, at: folder.path)
        }
        try await git(source, "init")
        try await git(source, "remote", "add", "origin", origin)
        try Data("base".utf8).write(to: source.appendingPathComponent("item"))
        try await git(source, "add", "item")
        try await git(source, "-c", "user.name=Tester", "-c", "user.email=test@example.com", "commit", "-m", "base")
        try await git(root, "clone", source.path, destination.path)
        try await git(destination, "remote", "set-url", "origin", origin)
        try Data("incoming".utf8).write(to: source.appendingPathComponent("item"))
        try Data("unrelated".utf8).write(to: destination.appendingPathComponent("item"))
        let snapshot = try await ComputeCheckout.capture(at: source.path)
        var repo = RepoEntry(path: destination.path, displayName: "Project")
        repo.originKey = origin

        let hostKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let store = TrustedPeerStore(directory: root.appendingPathComponent("trust"))
        try store.add(TrustedPeer(id: .generate(), kind: .mac,
            publicKey: try .init(rawRepresentation: clientKey.publicKey.rawRepresentation),
            displayName: "Mac", capabilities: .defaultsAfterPairing, pairedAt: Date(), lastSeenAt: nil))
        let worker = await ComputeWorker(measure: {
            .init(sampledAt: Date().timeIntervalSince1970, architecture: "arm64", operatingSystem: "macos", diskPath: "/")
        })
        let server = DirectSSHHostServer(hostKey: hostKey, trustedPeerStore: store,
            streamFactory: { _, _ in EchoTerminalStream() },
            panesStateSubscribe: { _ in .init {} }, paneControlMutator: { _ in .ok },
            worktreeManagementMutator: { [repo] request in
                guard case .compute(let action) = request else { return .ok }
                return await worker.handle(action, store: store, repositories: [repo])
            }, displayOwnershipStore: .init())
        let client = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: RemoteIdentityFingerprint(of: hostPub))
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)
            func send(_ action: ComputeRequest) async throws -> WorktreeManagementResponse {
                try await client.sendWorktreeManagement(.compute(action))
            }
            #expect(try await send(.probe) == .compute(.available(origins: [origin], system: "macos", architecture: "arm64")))
            let reservation = try await send(.reserve(origin: origin, base: snapshot.base, system: nil, architecture: nil))
            let id: UUID? = if case .compute(.reserved(let job)) = reservation { job } else { nil }
            let job = try #require(id)
            #expect(try await send(.start(job, snapshot, directory: "", arguments: ["cat", "item"])) == .compute(.running))
            try Data("later".utf8).write(to: source.appendingPathComponent("item"))
            var response = try await send(.status(job))
            let deadline = ContinuousClock.now + .seconds(10)
            while response == .compute(.running), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                response = try await send(.status(job))
            }
            #expect(response == .compute(.finished(.init(exitCode: 0, stdout: Data("incoming".utf8), stderr: Data()))))
            #expect(try String(contentsOf: source.appendingPathComponent("item"), encoding: .utf8) == "later")
            #expect(try String(contentsOf: destination.appendingPathComponent("item"), encoding: .utf8) == "unrelated")
        } catch {
            await client.close()
            await server.close()
            throw error
        }
        await client.close()
        await server.close()
    }

    @Test(
        "@spec IOS-12.5: When a mobile browser requests an approved loopback endpoint through its authenticated SOCKS proxy, the application shall relay HTTP bytes through authenticated SSH to the paired host.",
        .timeLimit(.minutes(1))
    )
    func terminalAndSOCKSProxyRoundTripOverDirectSSH() async throws {
        let clientDeviceID = RemoteDeviceID(value: UUID().uuidString)
        let clientKey = Curve25519.Signing.PrivateKey()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-mac-ssh-loopback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let hostKey = Curve25519.Signing.PrivateKey()
        let hostPublicKey = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let hostFingerprint = RemoteIdentityFingerprint(of: hostPublicKey)

        let trustedPeerStore = TrustedPeerStore(
            directory: directory.appendingPathComponent("trusted-peers", isDirectory: true)
        )
        try trustedPeerStore.add(
            TrustedPeer(
                id: clientDeviceID,
                kind: .mac,
                publicKey: try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation),
                displayName: "Loopback Client",
                capabilities: PairedDeviceCapabilities(
                    terminalControl: .allowed,
                    portTunnel: .allowedLoopback,
                    screenView: .disabled,
                    screenControl: .disabled
                ),
                pairedAt: Date(),
                lastSeenAt: nil
            )
        )

        let hostServer = DirectSSHHostServer(
            hostKey: hostKey,
            trustedPeerStore: trustedPeerStore,
            streamFactory: { _, _ in EchoTerminalStream() },
            panesStateSubscribe: { onChange in
                await onChange(.snapshot([]))
                return PanesStateChannelHandler.Cancellable(cancel: {})
            },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: SessionDisplayOwnershipStore()
        )
        let sshPort = try await hostServer.start(host: "127.0.0.1", port: 0)

        let httpChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(Static404HTTPHandler())
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let httpPort = try #require(httpChannel.localAddress?.port)
        BrowserTunnelApprovalStore.shared.approve(deviceID: clientDeviceID, host: "127.0.0.1",
                                                   port: UInt16(httpPort), until: .now.addingTimeInterval(60))
        defer { BrowserTunnelApprovalStore.shared.revoke(deviceID: clientDeviceID) }

        let connection = DirectSSHHostConnection(
            clientKey: clientKey,
            expectedHostFingerprint: hostFingerprint
        )
        var terminal: TerminalSessionClient?
        do {
            try await connection.connect(host: "127.0.0.1", port: sshPort)

            let openedTerminal = try await connection.openTerminalSession(sessionName: "loopback-session")
            terminal = openedTerminal
            let payload = Data("mac-to-mac-direct-ssh".utf8)
            try await openedTerminal.send(.binary(payload))
            let frame = try await Self.receiveWithTimeout(openedTerminal)

            #expect(frame == .binary(payload))
            #expect(await connection.state == .connected)

            let destinations = BrowserTunnelDestinations()
            let proxy = try BrowserProxy { socket, host, requestedPort in
                await destinations.record(host)
                #expect(host == "host-only.invalid")
                #expect(requestedPort == httpPort)
                try await connection.openBrowserTunnel(socket, host: "127.0.0.1", port: requestedPort)
            }
            let proxyPort = try await proxy.start()
            defer { proxy.stop() }
            let configuration = URLSessionConfiguration.ephemeral
            var settings = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: proxyPort)!))
            settings.applyCredential(username: proxy.username, password: proxy.password)
            settings.allowFailover = false
            // URLSession can bypass proxies for loopback names. The fixture
            // uses one synthetic name and maps it to the approved SSH endpoint.
            settings.matchDomains = ["host-only.invalid"]
            settings.excludedDomains = []
            configuration.proxyConfigurations = [settings]
            configuration.timeoutIntervalForRequest = 15
            let browser = URLSession(configuration: configuration)
            defer { browser.invalidateAndCancel() }
            let (_, response) = try await browser.data(from: URL(string: "http://host-only.invalid:\(httpPort)/not-a-route")!)
            #expect((response as? HTTPURLResponse)?.statusCode == 404)
            #expect(await destinations.contains("host-only.invalid"))

            let portProbe = try BrowserProxy { _, _, _ in }
            let forwardingPort = try await portProbe.start()
            await portProbe.stopAndWait()
            let forwarder = try BrowserProxy(forwardingTo: "127.0.0.1", port: forwardingPort) { socket, host, requestedPort in
                #expect(host == "127.0.0.1")
                #expect(requestedPort == Int(forwardingPort))
                try await connection.openBrowserTunnel(socket, host: host, port: httpPort, handshakeReply: Data())
            }
            _ = try await forwarder.start()
            defer { forwarder.stop() }
            let directConfiguration = URLSessionConfiguration.ephemeral
            directConfiguration.timeoutIntervalForRequest = 15
            let loopbackBrowser = URLSession(configuration: directConfiguration)
            defer { loopbackBrowser.invalidateAndCancel() }
            let (body, loopbackResponse) = try await loopbackBrowser.data(from: URL(string: "http://127.0.0.1:\(forwardingPort)/not-a-route")!)
            #expect((loopbackResponse as? HTTPURLResponse)?.statusCode == 404)
            #expect(!body.isEmpty)
        } catch {
            terminal?.close()
            await connection.close()
            await hostServer.close()
            try? await httpChannel.close().get()
            throw error
        }

        terminal?.close()
        await connection.close()
        await hostServer.close()
        try? await httpChannel.close().get()
    }

    @Test("@spec PORTS-5.56: When a Mac opens a remote localhost page with a conflicting viewer port, the application shall route both the page and relative requests through the approved SSH listener without contacting the viewer.",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")),
          .timeLimit(.minutes(1)))
    func agentBrowserCollision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let counts = AgentPageCounts()
        let viewer = try await fixture("127.0.0.1", 0, marker: "viewer", counts: counts)
        defer { viewer.close(promise: nil) }
        let port = try #require(viewer.localAddress?.port)
        let origin = try await fixture("::1", port, marker: "origin", counts: counts)
        defer { origin.close(promise: nil) }
        let clientKey = Curve25519.Signing.PrivateKey()
        let hostKey = Curve25519.Signing.PrivateKey()
        let peerID = RemoteDeviceID(value: UUID().uuidString)
        let store = TrustedPeerStore(directory: root.appendingPathComponent("peers"))
        try store.add(TrustedPeer(id: peerID, kind: .mac,
            publicKey: try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation),
            displayName: "Fixture", capabilities: .defaultsAfterPairing, pairedAt: .now, lastSeenAt: nil))
        defer { BrowserTunnelApprovalStore.shared.revoke(deviceID: peerID) }
        let server = DirectSSHHostServer(hostKey: hostKey, trustedPeerStore: store,
            streamFactory: { _, _ in EchoTerminalStream() },
            panesStateSubscribe: { _ in PanesStateChannelHandler.Cancellable(cancel: {}) },
            paneControlMutator: { _ in .ok },
            worktreeManagementMutator: { request in
                guard request == .openResource(worktreeID: "/fixture", request: .port(UInt16(port), host: "localhost", session: "fixture")) else {
                    return .error(code: "denied", message: "Not the fixture", forceAllowed: false, shortStatus: nil)
                }
                return .openResource(.url(URL(string: "http://[::1]:\(port)/")!))
            }, displayOwnershipStore: SessionDisplayOwnershipStore())
        let sshPort = try await server.start(host: "127.0.0.1", port: 0)
        let connection = DirectSSHHostConnection(clientKey: clientKey,
            expectedHostFingerprint: try RemoteIdentityFingerprint(of: RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)))
        let browser = DedicatedChromeBackend(testProfile: root.appendingPathComponent("browser"), allowLoopback: false)
        do {
            try await connection.connect(host: "127.0.0.1", port: sshPort)
            let row = WorktreePanes(path: "/fixture", displayName: "fixture", repoDisplayName: "repo",
                displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
            let url = URL(string: "http://localhost:\(port)/board/open?q=a%2Fb#details")!
            await #expect(throws: AgentLink.Failure.self) {
                try await AgentLink.resolve(url, in: row, deviceID: nil, session: "denied") {
                    try await connection.sendWorktreeManagement($0)
                }
            }
            #expect(counts.values.isEmpty)
            let link = try await AgentLink.resolve(url, in: row, deviceID: nil, session: "fixture") {
                try await connection.sendWorktreeManagement($0)
            }
            #expect(link.supportsPinnedChrome)
            try await browser.openAgentPage(link.url, headless: true) { socket in
                try await connection.openBrowserTunnel(socket, host: link.listener.host, port: Int(link.listener.port))
                counts.add("ssh")
            }
            for _ in 0..<300 where !counts.contains("origin /board/relative?marker=origin-details") {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(counts.contains("origin /board/open?q=a%2Fb"))
            #expect(counts.contains("origin /board/relative?marker=origin-details"))
            #expect(counts.values.filter { $0 == "ssh" }.count >= 2)
            await browser.shutdown()
            await connection.close()
            let before = counts.values
            await #expect(throws: (any Error).self) {
                try await AgentLink.resolve(url, in: row, deviceID: nil, session: "fixture") {
                    try await connection.sendWorktreeManagement($0)
                }
            }
            #expect(counts.values == before)
            #expect(!counts.values.contains { $0.hasPrefix("viewer ") })
        } catch {
            await browser.shutdown()
            await connection.close()
            await server.close()
            throw error
        }
        await server.close()
    }

    @Test("@spec PORTS-5.61: When only the relay is reachable, the application shall authenticate the paired viewer at the pinned origin and load the page and relative requests there without contacting either conflicting listener.",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")),
          .timeLimit(.minutes(2)), arguments: ["localhost", "[::1]"])
    func relayedAgentBrowserCollision(address: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let counts = AgentPageCounts()
        let viewer = try await fixture("127.0.0.1", 0, marker: "viewer", counts: counts)
        defer { viewer.close(promise: nil) }
        let port = try #require(viewer.localAddress?.port)
        let origin = try await fixture("::1", port, marker: "origin", counts: counts)
        defer { origin.close(promise: nil) }
        // The third address is scoped to the Mac's loopback interface.
        let decoy = try await fixture("fe80::1%lo0", port, marker: "relay", counts: counts)
        defer { decoy.close(promise: nil) }

        func peer(_ key: Curve25519.Signing.PrivateKey) throws -> TrustedPeer {
            TrustedPeer(id: .generate(), kind: .mac,
                publicKey: try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation),
                displayName: "Fixture", capabilities: .defaultsAfterPairing, pairedAt: .now, lastSeenAt: nil)
        }
        let clientKey = Curve25519.Signing.PrivateKey()
        let relayKey = Curve25519.Signing.PrivateKey()
        let hostKey = Curve25519.Signing.PrivateKey()
        let client = try peer(clientKey)
        let relay = try peer(relayKey)
        let host = try peer(hostKey)
        let originStore = TrustedPeerStore(directory: root.appendingPathComponent("origin"))
        let relayStore = TrustedPeerStore(directory: root.appendingPathComponent("relay"))
        try originStore.add(relay)
        try relayStore.add(client)
        let approvals = BrowserTunnelApprovalStore.shared
        defer { approvals.revoke(deviceID: client.id) }
        func snapshot(_ relayed: Bool, assignment: String = "a") -> WorktreePanes {
            let session = relayed ? "relay-pane-fixture" : "fixture"
            let path = relayed ? "relay-worktree-fixture" : "/fixture"
            return WorktreePanes(path: path, displayName: "fixture", repoDisplayName: "repo",
                displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil,
                layout: .leaf(sessionName: session, title: "", attentionText: nil, isBusy: false, attentionSource: nil),
                origin: .init(deviceID: host.id, deviceLabel: "Origin", relayDepth: relayed ? 1 : 0),
                route: relayed ? .init(repositoryID: "relay-repository-fixture", worktreeID: path) : nil,
                sidebar: .init(id: "stable", projectID: "repo", paneIDs: [session: "pane"]),
                agents: [.init(id: "agent", name: "Fixture", provider: "codex", status: "running",
                               sessionName: session, assignmentID: assignment)])
        }
        let ownership = AgentPageCounts()
        let row = snapshot(false)
        let route = try #require(AgentLinkRoute(source: snapshot(true), session: "relay-pane-fixture"))
        let server = DirectSSHHostServer(hostKey: hostKey, trustedPeerStore: originStore,
            streamFactory: { _, _ in EchoTerminalStream() },
            panesStateSubscribe: { _ in PanesStateChannelHandler.Cancellable(cancel: {}) },
            paneControlMutator: { _ in .ok },
            worktreeManagementMutator: { request in
                guard !ownership.contains("reassigned"), PairedHostRequest.identity?.deviceID == client.id,
                      BrowserTunnelApprovalStore.portRequest?.deviceID == client.id,
                      request == .openResource(worktreeID: "/fixture", request: .port(UInt16(port), host: address == "[::1]" ? "::1" : address, session: "fixture")) else {
                    return .error(code: "denied", message: "Denied", forceAllowed: false, shortStatus: nil)
                }
                return .openResource(.url(URL(string: "http://[::1]:\(port)/")!))
            }, agentLinkRows: { _ in [row] }, displayOwnershipStore: SessionDisplayOwnershipStore())
        let downstream = DirectSSHHostConnection(clientKey: relayKey, expectedHostFingerprint: host.fingerprint)
        let intermediary = DirectSSHHostServer(hostKey: relayKey, trustedPeerStore: relayStore,
            streamFactory: { _, _ in EchoTerminalStream() },
            panesStateSubscribe: { _ in PanesStateChannelHandler.Cancellable(cancel: {}) },
            paneControlMutator: { _ in .ok },
            agentLinkRelay: { request, viewer in
                guard request.worktree == route.worktree, request.pane == route.pane else { throw AgentLink.Failure.unavailable }
                return try await downstream.openAgentLinkOrigin(target: request.target, viewer: viewer)
            }, displayOwnershipStore: SessionDisplayOwnershipStore())
        let outer = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: relay.fingerprint)
        let browser = DedicatedChromeBackend(testProfile: root.appendingPathComponent("browser"), allowLoopback: false)
        do {
            let sshPort = try await server.start(host: "127.0.0.1", port: 0)
            try await downstream.connect(host: "127.0.0.1", port: sshPort)
            let relayPort = try await intermediary.start(host: "127.0.0.1", port: 0)
            try await outer.connect(host: "127.0.0.1", port: relayPort)
            let url = URL(string: "http://\(address):\(port)/fixture/open?q=a%2Fb#details")!
            await #expect(throws: (any Error).self) {
                try await outer.openRelayedAgentLink(url, route: route, pin: host.fingerprint)
            }
            var disabled = client
            disabled.capabilities.portTunnel = .disabled
            try originStore.add(disabled)
            await #expect(throws: (any Error).self) {
                try await outer.openRelayedAgentLink(url, route: route, pin: host.fingerprint)
            }
            try originStore.update(client)
            let sessions = await AgentLinkSessions()
            let pins = PinnedHostStore(directory: root.appendingPathComponent("pins"))
            await #expect(throws: (any Error).self) {
                try await sessions.open(url, route: route, origin: host.fingerprint, relay: outer, pins: pins)
            }
            try pins.add(PinnedHost(id: host.id, kind: .mac, publicKey: host.publicKey,
                                    displayName: "Fixture", pinnedAt: .now, pairingURL: URL(string: "tailcat:")!))
            let stale = try #require(AgentLinkRoute(source: snapshot(true, assignment: "b"), session: route.pane))
            await #expect(throws: (any Error).self) {
                try await outer.openRelayedAgentLink(url, route: stale, pin: host.fingerprint)
            }
            await #expect(throws: (any Error).self) {
                try await outer.openRelayedAgentLink(url, route: route, pin: client.fingerprint)
            }
            await #expect(throws: (any Error).self) {
                try await outer.openRelayedAgentLink(URL(string: "http://127.0.0.1:\(port)/")!, route: route, pin: host.fingerprint)
            }
            let owner = UUID()
            ChromeDebugPortRegistry.shared.register(port: port, owner: owner)
            defer { ChromeDebugPortRegistry.shared.unregister(owner: owner) }
            await #expect(throws: (any Error).self) {
                try await outer.openRelayedAgentLink(url, route: route, pin: host.fingerprint)
            }
            ChromeDebugPortRegistry.shared.unregister(owner: owner)
            #expect(counts.values.isEmpty)
            #expect(!approvals.isApproved(deviceID: client.id, host: "::1", port: port))
            let (link, inner) = try await sessions.open(url, route: route, origin: host.fingerprint, relay: outer, pins: pins)
            // A separate approval for this viewer must not expand the stream.
            #expect(approvals.approve(deviceID: client.id, host: "127.0.0.1", port: UInt16(port), until: .distantFuture))
            await #expect(throws: (any Error).self) {
                try await inner.openTCPChannel(host: "127.0.0.1", port: port) { $0.eventLoop.makeSucceededVoidFuture() }
            }
            let other = try await inner.sendWorktreeManagement(.openResource(worktreeID: row.path, request: .list))
            guard case .error = other else { throw AgentLink.Failure.unavailable }
            #expect(link.url.absoluteString == url.absoluteString)
            #expect(!link.supportsPinnedChrome)
            #expect(!approvals.isApproved(deviceID: relay.id, host: "::1", port: port))
            #expect(approvals.isApproved(deviceID: client.id, host: "::1", port: port))
            try await browser.openAgentPage(link.url, headless: true) { socket in
                try await inner.openBrowserTunnel(socket, host: link.listener.host, port: Int(link.listener.port))
            }
            for _ in 0..<300 where !counts.contains("origin /fixture/relative?marker=origin-details") {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(counts.values.filter { $0 == "origin /fixture/open?q=a%2Fb" }.count == 1)
            #expect(counts.values.filter { $0 == "origin /fixture/relative?marker=origin-details" }.count == 1)
            await browser.shutdown()
            ownership.add("reassigned")
            await #expect(throws: (any Error).self) {
                try await inner.openTCPChannel(host: "::1", port: port) { $0.eventLoop.makeSucceededVoidFuture() }
            }
            ownership.clear()
            approvals.revoke(deviceID: client.id)
            await #expect(throws: (any Error).self) {
                try await inner.openTCPChannel(host: "::1", port: port) { $0.eventLoop.makeSucceededVoidFuture() }
            }
            for _ in 0..<100 where await inner.state == .connected { try await Task.sleep(for: .milliseconds(20)) }
            #expect(await inner.state != .connected)
            let (_, replacement) = try await sessions.open(url, route: route, origin: host.fingerprint, relay: outer, pins: pins)
            await downstream.close()
            for _ in 0..<100 where await replacement.state == .connected { try await Task.sleep(for: .milliseconds(20)) }
            #expect(await replacement.state != .connected)
            for _ in 0..<100 where !server.activeRemotePeers.entries(peerID: client.id).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            #expect(server.activeRemotePeers.entries(peerID: client.id).isEmpty)
            #expect(!counts.values.contains { $0.hasPrefix("viewer ") || $0.hasPrefix("relay ") })
        } catch {
            await browser.shutdown()
            await outer.close()
            await downstream.close()
            await intermediary.close()
            await server.close()
            throw error
        }
        await outer.close()
        await intermediary.close()
        await server.close()
    }

    private func fixture(_ host: String, _ port: Int, marker: String, counts: AgentPageCounts) async throws -> Channel {
        try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(AgentPageHandler(marker: marker, counts: counts)) }
            .bind(host: host, port: port).get()
    }

    private static func receiveWithTimeout(
        _ terminal: TerminalSessionClient
    ) async throws -> WebSocketFrame {
        let timeout = Task {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            terminal.close()
        }
        defer { timeout.cancel() }
        return try await terminal.receive()
    }
}

private final class AgentPageCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [String] = []
    func clear() { lock.withLock { requests.removeAll() } }
    func add(_ request: String) { lock.withLock { requests.append(request) } }
    var values: [String] { lock.withLock { requests } }
    func contains(_ value: String) -> Bool { values.contains(value) }
}

private final class AgentPageHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    let marker: String
    let counts: AgentPageCounts
    private var bytes = Data()

    init(marker: String, counts: AgentPageCounts) { self.marker = marker; self.counts = counts }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        bytes.append(contentsOf: unwrapInboundIn(data).readableBytesView)
        let request = String(decoding: bytes, as: UTF8.self)
        guard request.contains("\r\n\r\n"), let path = request.split(separator: " ").dropFirst().first else { return }
        counts.add("\(marker) \(path)")
        let body = "<body>\(marker)<script>fetch('relative?marker=\(marker)-'+location.hash.slice(1))</script></body>"
        let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(string: reply))).whenComplete { _ in
            context.close(promise: nil)
        }
    }
}

private final class Static404HTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private var responded = false

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !responded else { return }
        responded = true
        let body = "not found"
        let reply = "HTTP/1.1 404 Not Found\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        var buffer = context.channel.allocator.buffer(capacity: reply.utf8.count)
        buffer.writeString(reply)
        context.writeAndFlush(wrapOutboundOut(buffer)).whenComplete { _ in
            context.close(promise: nil)
        }
    }
}

private final class EchoTerminalStream: GrafttyKit.TerminalByteStream, @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    let inboundBytes: AsyncStream<Data>

    init() {
        var continuation: AsyncStream<Data>.Continuation!
        inboundBytes = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    func send(_ bytes: Data) async throws {
        continuation.yield(bytes)
    }

    func close() async {
        continuation.finish()
    }
}

private actor BrowserTunnelDestinations {
    private var hosts: Set<String> = []
    func record(_ host: String) { hosts.insert(host) }
    func contains(_ host: String) -> Bool { hosts.contains(host) }
}
#endif
