#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Graftty)
@testable import Graftty
#endif
import GrafttyHostAgent
@testable import GrafttyKit
import GrafttyProtocol
@testable import GrafttyRemoteClient
#if os(macOS)
import NIOSSH
#endif
import Testing
import MCP
#if canImport(Network)
import Network
#endif

@Suite(.serialized)
struct DirectSSHLoopbackTests {
    @Test("@spec REMOTE-9.28: When a terminal client opens an SSH session with a known viewport, the application shall send that grid in the initial PTY request before shell startup, including after paging falls back to legacy attachment.", .timeLimit(.minutes(1)), arguments: [false, true])
    func initialViewportReachesHostBeforeShell(preferPaged: Bool) async throws {
        actor Capture {
            var grid: DisplayGrid?
            func record(_ grid: DisplayGrid?) { self.grid = grid }
        }
        let capture = Capture()
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let server = DirectSSHHostServer(hostKey: f.hostKey, trustedPeerStore: f.store,
            streamFactory: { _, grid in
                await capture.record(grid)
                return DirectEchoTerminalStream()
            }, panesStateSubscribe: { _ in .init {} }, paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init())
        let client = try f.client()
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)
            let expected = try DisplayGrid(cols: 117, rows: 43)
            let terminal = try await client.openTerminalSession(sessionName: "startup", preferPaged: preferPaged, initialGrid: expected)
            #expect(await capture.grid == expected)
            terminal.close()
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-33.25: When a paired client opens the agent-chat SSH subsystem on DirectSSHHostServer, including after team messaging is configured, the server shall forward the channel to agentChatOpener.", .timeLimit(.minutes(1)))
    func agentChatOpenerSurvivesTeamMessagingOnDirectSSHHostServer() async throws {
        actor OpenedCapture {
            var opened: (deviceID: RemoteDeviceID, worktreePath: String, agentID: String)?
            func record(deviceID: RemoteDeviceID, worktreePath: String, agentID: String) {
                opened = (deviceID, worktreePath, agentID)
            }
        }
        let capture = OpenedCapture()
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let expectedSnapshot = AgentChatSnapshot(
            binding: .init(agentID: "agent-1", assignmentID: "assign-1", conversationID: "conv-1")
        )
        let server = DirectSSHHostServer(
            hostKey: f.hostKey,
            trustedPeerStore: f.store,
            streamFactory: { _, _ in DirectEchoTerminalStream() },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            agentChatOpener: { deviceID, worktreePath, agentID, _ in
                await capture.record(deviceID: deviceID, worktreePath: worktreePath, agentID: agentID)
                return AgentChatConnection(
                    open: {
                        let (stream, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
                        continuation.finish()
                        return .attached(expectedSnapshot, stream)
                    },
                    submit: { _ in .accepted },
                    answer: { _, _, _ in true }
                )
            },
            displayOwnershipStore: .init()
        )
        // Configuring team messaging must not overwrite agentChatOpener.
        await server.setTeamMessaging(
            handler: { _, _ in Data() },
            onConnect: { _, _ in },
            onDisconnect: { _, _ in }
        )
        let client = try f.client()
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)
            let chat = try await client.makeAgentChatClient()
            let feed = await chat.open(worktreePath: "/tmp/wt", agentID: "agent-1")
            guard case .attached(let received, _) = feed else {
                Issue.record("Expected attached agent-chat feed over DirectSSHHostServer")
                await client.close(); await server.close()
                return
            }
            #expect(received == expectedSnapshot)
            let recorded = await capture.opened
            #expect(recorded?.worktreePath == "/tmp/wt")
            #expect(recorded?.agentID == "agent-1")
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }
    enum ChatReply: Sendable { case open, resume, explanation, update }

    @Test("@spec REMOTE-33.61: Before the host sends a chat reply or update to a device, the application shall check again that the device is paired, and otherwise send nothing from the conversation.", .timeLimit(.minutes(1)), arguments: [ChatReply.open, .resume, .explanation, .update])
    func pairingIsCheckedAgainBeforeEachChatReply(_ reply: ChatReply) async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let unpair: @Sendable () -> Void = { try? f.store.remove(id: .init(value: "client")) }
        let binding = AgentChatBinding(agentID: "agent", assignmentID: "assignment", conversationID: "conversation")
        let updates = AsyncStream<AgentChatUpdate>.makeStream()
        let server = DirectSSHHostServer(
            hostKey: f.hostKey, trustedPeerStore: f.store, streamFactory: { _, _ in DirectEchoTerminalStream() },
            panesStateSubscribe: { _ in .init {} }, paneControlMutator: { _ in .ok },
            agentChatOpener: { _, _, _, _ in
                AgentChatConnection(
                    openResuming: { _ in
                        switch reply {
                        case .open: unpair()
                        case .resume:
                            unpair()
                            return .resumed(binding, sequence: 1, [], updates.stream)
                        case .explanation, .update: break
                        }
                        var snapshot = AgentChatSnapshot(binding: binding)
                        snapshot.supportsWhy = true
                        return .attached(snapshot, updates.stream)
                    },
                    submit: { _ in .accepted }, answer: { _, _, _ in true },
                    explain: { _ in
                        unpair()
                        return .busy
                    })
            }, displayOwnershipStore: .init())
        let link = try f.client()
        do {
            try await link.connect(host: "127.0.0.1", port: await server.start(host: "127.0.0.1", port: 0))
            let chat = AgentChatConnection.remote(worktreePath: "/tmp/wt", agentID: "agent") { try await link.makeAgentChatClient() }
            let feed = await chat.open()
            switch (reply, feed) {
            case (.open, .unavailable), (.resume, .unavailable): break
            case (.explanation, .attached(_, let received)):
                let question = AgentChatWhy(binding: binding, passage: "Done", evidence: [], previous: [])
                #expect(await chat.explain(question) == .unavailable)
                withExtendedLifetime(received) {}
            case (.update, .attached(_, let received)):
                var iterator = received.makeAsyncIterator()
                updates.continuation.yield(.init(sequence: 1, event: .turnState(.active)))
                #expect(await iterator.next()?.sequence == 1)
                unpair()
                updates.continuation.yield(.init(sequence: 2, event: .turnState(.idle)))
                #expect(await iterator.next() == nil)
            default: Issue.record("Unexpected reply: \(feed)")
            }
        } catch { await link.close(); await server.close(); throw error }
        await link.close(); await server.close()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func replicationOnlyRejectsMobilePeersAndMissingReceiver(configured: Bool) async throws {
        let f = Fixture(); defer { f.cleanup() }
        let peer = TrustedPeer(id: .init(value: "worker"), kind: configured ? .iphone : .linux,
            publicKey: try .init(rawRepresentation: f.clientKey.publicKey.rawRepresentation), displayName: "worker",
            capabilities: .init(terminalControl: .disabled, portTunnel: .disabled, screenView: .disabled,
                                screenControl: .disabled, worktreeManagement: .disabled, replication: .allowed),
            pairedAt: Date(), lastSeenAt: nil)
        try f.store.add(peer)
        let server = f.server()
        if configured { await server.setGitControl(.init(handler: { _, _ in Issue.record("Unauthorized worker reached Git"); return Data() })) }
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        await #expect(throws: (any Error).self) { try await client.connect(host: "127.0.0.1", port: port) }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-26.22: When SSH uses a provider proxy's standard streams, the application shall retain host-key pinning, public-key client authentication, and bidirectional control without exposing a local TCP listener.", .timeLimit(.minutes(1)), arguments: [true, false])
    func authenticatesProxyStreams(pinned: Bool) async throws {
        let f = Fixture(); defer { f.cleanup() }
        var peer = try f.peer(key: f.clientKey)
        peer.capabilities.replication = .allowed
        try f.store.add(peer)
        let server = f.server()
        let callback = AsyncStream<Data>.makeStream()
        await server.setGitControl(.init(handler: { _, data in data }, onConnect: { _, session in
            do { callback.continuation.yield(try await session.send(Data("worker callback".utf8))) }
            catch { callback.continuation.finish() }
        }))
        let port = try await server.start(host: "127.0.0.1", port: 0)
        // nc is only the loopback fixture. The production proxy will be aws.
        // Use the production process owner: Foundation's termination callback
        // can miss an exited child after other tests change signal handling.
        let proxy = try DuplexSubprocess(command: "/bin/sh", arguments: ["-c",
            "printf 'Starting session with SessionId: fixture\\n'; exec /usr/bin/nc 127.0.0.1 \(port)"])
        let fingerprint = pinned ? try f.fingerprint : try RemoteIdentityFingerprint(rawBytes: Data(repeating: 7, count: 32))
        let client = try f.client(fingerprint: fingerprint)
        do {
            if pinned {
                try await client.connect(input: proxy.output, output: proxy.input)
                let channel = try await client.makeGitControlClient(handler: { bytes in bytes })
                try await channel.open()
                #expect(try await channel.send(Data("parent request".utf8)) == Data("parent request".utf8))
                var iterator = callback.stream.makeAsyncIterator()
                #expect(await iterator.next() == Data("worker callback".utf8))
                channel.close()
            } else {
                await #expect(throws: (any Error).self) { try await client.connect(input: proxy.output, output: proxy.input) }
            }
        } catch { await client.close(); await server.close(); await proxy.stop(); throw error }
        await client.close(); await server.close(); await proxy.stop()
    }

    @Test("@spec REMOTE-26.26: When a host resource probe receives its first authenticated sidebar snapshot, the application shall timestamp the observation locally, preserve unknown metrics, and fail on timeout or disconnect.", .timeLimit(.minutes(1)), arguments: ["sample", "unknown", "timeout", "disconnect"])
    func probesAuthenticatedResources(mode: String) async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let sample = HostResourceSnapshot(sampledAt: Date().timeIntervalSince1970, cpuCount: 4, cpuUtilization: 0.25, diskPath: "/workspace")
        let server = DirectSSHHostServer(hostKey: f.hostKey, trustedPeerStore: f.store,
            streamFactory: { _, _ in DirectEchoTerminalStream() }, panesStateSubscribe: { _ in .init {} },
            panesStateV2Subscribe: { onChange in
                if mode == "sample" || mode == "unknown" {
                    await onChange(.snapshot([], sidebar: .init(projects: [], hostResources: mode == "sample" ? sample : nil)))
                }
                return .init {}
            }, paneControlMutator: { _ in .ok }, displayOwnershipStore: SessionDisplayOwnershipStore())
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            if mode == "sample" {
                let observation = try #require(try await client.resourceObservation())
                #expect(observation.sample == sample)
                #expect(observation.isFresh())
            } else if mode == "unknown" {
                #expect(try await client.resourceObservation() == nil)
            } else if mode == "disconnect" {
                await server.close()
                await #expect(throws: (any Error).self) { _ = try await client.resourceObservation() }
            } else {
                await #expect(throws: (any Error).self) { _ = try await client.resourceObservation(timeout: .milliseconds(50)) }
            }
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test(.timeLimit(.minutes(1))) func pipeBootstrapRejectsFilesWithoutClosingCallerHandles() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: true)
        let file = f.directory.appendingPathComponent("not-a-pipe")
        try Data("original".utf8).write(to: file)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let output = Pipe()
        let client = try f.client()
        await #expect(throws: (any Error).self) { try await client.connect(input: input, output: output.fileHandleForWriting) }
        #expect(try input.readToEnd() == Data("original".utf8))
        await client.close()
    }

    #if canImport(Graftty)
    @Test("@spec REMOTE-30.20: When an app-owned parent MCP transport disconnects, the application shall authenticate a fresh connection, invalidate old worker sessions without replay, and stop reconnecting if provider authorization is revoked.", .timeLimit(.minutes(1)), arguments: [false, true])
    @MainActor func appOwnedMCPReconnectsWithFreshAuthorization(proxy: Bool) async throws {
        let f = Fixture(); defer { f.cleanup() }
        let parentPeer = try f.peer(key: f.clientKey)
        try f.store.add(parentPeer)
        let parent = LinuxHostTrustRequest(deviceID: parentPeer.id.value, displayName: "parent",
            publicKey: f.clientKey.publicKey.rawRepresentation.base64EncodedString())
        let parentID = RemoteMacConnectionSummary.ID(deviceID: parentPeer.id, fingerprint: parentPeer.fingerprint)
        let workerID = RemoteMacConnectionSummary.ID(deviceID: .init(value: "worker"), fingerprint: try f.fingerprint)
        let bridge = MCPWorkerBridge()
        let server = f.server()
        await server.setMCPControl(.init(handler: { _, bytes in bytes }, onConnect: { identity, session in
            await bridge.connected(identity, session: session)
        }, onDisconnect: { _, id in await bridge.disconnected(id) }))
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let operation = UUID()
        let provider = ReconnectingMCPProvider(plan: .init(binding: .init(provider: "fixture", operationID: operation),
            target: "loopback", identity: .init(deviceID: "worker", displayName: "worker",
                publicKey: f.hostKey.publicKey.rawRepresentation.base64EncodedString(), port: port),
            transport: proxy ? .proxy(command: "/usr/bin/nc", arguments: ["127.0.0.1", String(port)]) : .directSSH(host: "127.0.0.1", port: port)))
        let registry = try HostProviderRegistry(providers: [provider])
        let policyFile = f.directory.appendingPathComponent("policy.json")
        let scope = MCPProxyScope(grantID: UUID(), generation: 1, repositoryID: UUID(), worktreePath: "/work", serverID: "fixture")
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repository.deleteLastPathComponent() }
        let credential = f.directory.appendingPathComponent("credential")
        let marker = f.directory.appendingPathComponent("marker")
        try Data("graftty-parent-only-fixture".utf8).write(to: credential)
        let policy = MCPProxyPolicy(servers: ["fixture": .stdio(executable: "/usr/bin/python3",
            arguments: [repository.appendingPathComponent("scripts/linux/mcp-fixture-server.py").path, marker.path, credential.path], environmentKeys: [])],
            grants: [.init(scope: scope, host: workerID, expiresAt: Date().addingTimeInterval(60))])
        try JSONEncoder().encode(policy).write(to: policyFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: policyFile.path)
        let service = MCPConnectionSupervisor(directory: f.directory, retryDelay: .milliseconds(10)) { configuration, ready in
            try await ParentMCPConnection.run(configuration, registry: registry, identity: { (parent, f.clientKey) }, ready: ready)
        }
        func waitFor(_ phase: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(condition(), "\(phase): state=\(service.statuses.first?.state.rawValue ?? "none"), attempts=\(provider.attempts)")
        }
        func callTool(session: UUID, waitForToolReply: Bool = true) async throws {
            for (index, json) in [
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"fixture","version":"1"}}}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"touch_parent","arguments":{}}}"#
            ].enumerated() {
                #expect(await bridge.handle(.init(parent: parentID, request: .send(sessionID: session, message: Data(json.utf8)))) == .accepted)
                if index == 1 && !waitForToolReply { return }
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                var received = false
                while ContinuousClock.now < deadline && !received {
                    let response = await bridge.handle(.init(parent: parentID, request: .receive(sessionID: session)))
                    if case .messages(let messages) = response { received = !messages.isEmpty }
                    else { Issue.record("Unexpected MCP response: \(response)"); break }
                    if !received { try await Task.sleep(for: .milliseconds(10)) }
                }
                try #require(received)
                if index == 0 {
                    let initialized = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
                    #expect(await bridge.handle(.init(parent: parentID, request: .send(sessionID: session, message: initialized))) == .accepted)
                }
            }
        }
        do {
            try service.start(.init(provider: "fixture", operationID: operation, policyPath: policyFile.path))
            try await waitFor("initial connection") { service.statuses.first?.state == .connected }
            let old = UUID()
            #expect(await bridge.handle(.init(parent: parentID, request: .open(sessionID: old, scope: scope))) == .opened)
            // The mutation runs, but its result is never received by the worker.
            try await callTool(session: old, waitForToolReply: false)
            // Opening the file for append creates it before the fixture flushes its write.
            let execution = "parent executed\n"
            try await waitFor("unacknowledged tool execution") {
                (try? String(contentsOf: marker, encoding: .utf8)) == execution
            }
            #expect(await f.registry.count == 1)
            await f.registry.revoke(deviceID: parentPeer.id)
            #expect(await f.registry.count == 0)
            try await waitFor("reconnection") { provider.attempts >= 2 && service.statuses.first?.state == .connected }
            #expect(await bridge.handle(.init(parent: parentID, request: .receive(sessionID: old))) == .error(.outcomeUnknown))
            let afterReconnect = try String(contentsOf: marker, encoding: .utf8)
            #expect(afterReconnect == execution)
            let fresh = UUID()
            #expect(await bridge.handle(.init(parent: parentID, request: .open(sessionID: fresh, scope: scope))) == .opened)
            try await callTool(session: fresh)
            let afterFreshCall = try String(contentsOf: marker, encoding: .utf8)
            #expect(afterFreshCall == execution + execution)
            provider.revoke()
            try await waitFor("revocation") { service.statuses.first?.state == .blocked }
            let attempts = provider.attempts
            try await Task.sleep(for: .milliseconds(100))
            #expect(provider.attempts == attempts)
            #expect(await bridge.handle(.init(parent: parentID, request: .receive(sessionID: fresh))) == .error(.outcomeUnknown))
        } catch { await service.shutdown(); await server.close(); throw error }
        await service.shutdown(); await server.close()
    }

    @Test("@spec REMOTE-30.23: While an authenticated interactive connection to the enrolled worker exists, the parent MCP service shall reuse that connection and shall leave its terminal and control channels open when MCP stops.", .timeLimit(.minutes(1)))
    @MainActor func mcpBorrowsInteractiveConnectionWithoutClosingIt() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let peer = try f.peer(key: f.clientKey)
        try f.store.add(peer)
        let parent = LinuxHostTrustRequest(deviceID: peer.id.value, displayName: "parent", publicKey: f.clientKey.publicKey.rawRepresentation.base64EncodedString())
        let bridge = MCPWorkerBridge()
        let server = f.server()
        await server.setMCPControl(.init(handler: { _, bytes in bytes }, onConnect: { identity, session in
            await bridge.connected(identity, session: session)
        }, onDisconnect: { _, id in await bridge.disconnected(id) }))
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let interactive = try f.client()
        let operation = UUID()
        let plan = HostProviderConnection(binding: .init(provider: "fixture", operationID: operation), target: "loopback",
            identity: .init(deviceID: "worker", displayName: "worker", publicKey: f.hostKey.publicKey.rawRepresentation.base64EncodedString(), port: port),
            transport: .directSSH(host: "127.0.0.1", port: port))
        let registry = try HostProviderRegistry(providers: [ReconnectingMCPProvider(plan: plan)])
        let policy = f.directory.appendingPathComponent("policy.json")
        try JSONEncoder().encode(MCPProxyPolicy(servers: [:], grants: [])).write(to: policy)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: policy.path)
        let fingerprint = try f.fingerprint
        let service = MCPConnectionSupervisor(directory: f.directory) { configuration, ready in
            try await ParentMCPConnection.run(configuration, registry: registry, existingConnection: { identity in
                #expect(identity.deviceID.value == "worker" && identity.fingerprint == fingerprint)
                return interactive
            }, identity: { (parent, f.clientKey) }, ready: ready)
        }
        do {
            try await interactive.connect(host: "127.0.0.1", port: port)
            let control = try await interactive.makePaneControlClient()
            defer { control.close() }
            try await control.open()
            try service.start(.init(provider: "fixture", operationID: operation, policyPath: policy.path))
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while service.statuses.first?.state != .connected && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(service.statuses.first?.state == .connected)
            #expect(try await control.send(.equalize(target: "before-stop")) == .ok)
            try await service.remove(provider: "fixture", operationID: operation)
            #expect(await interactive.state == .connected)
            #expect(try await control.send(.equalize(target: "after-stop")) == .ok)
        } catch { await service.shutdown(); await interactive.close(); await server.close(); throw error }
        await service.shutdown(); await interactive.close(); await server.close()
    }

    #endif

    @Test("@spec REMOTE-8.1: When both SSH peers support hybrid key exchange, the application shall prefer mlkem768x25519-sha256 and authenticate with the existing paired identities.", .timeLimit(.minutes(1)))
    func pairedSSHKeyExchange() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let server = f.server()
        let client = try f.client()
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)
            let algorithm = client.initialKeyExchangeAlgorithm
            if #available(macOS 26, iOS 26, *) {
                #expect(algorithm == "mlkem768x25519-sha256")
            } else {
                #expect(algorithm?.hasPrefix("ecdh-") == true)
            }
        } catch {
            await client.close()
            await server.close()
            throw error
        }
        await client.close()
        await server.close()
    }

    @Test("@spec REMOTE-9.35: When a direct Mac client disconnects from a headless host, the host shall keep one terminal running, replay intervening output to authorized direct clients and deliver each owner's input once while rejecting follower writes.", .timeLimit(.minutes(1)))
    @MainActor func directHostContinuity() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let tabletKey = Curve25519.Signing.PrivateKey()
        try f.store.add(f.peer(key: f.clientKey))
        try f.store.add(f.peer(key: tabletKey, id: "tablet", kind: .ipad))
        let root = f.directory.resolvingSymlinksInPath()
        let driver = ContinuityTerminal()
        let runtime = try HeadlessHostRuntime(
            configuration: HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"),
                                             zmxExecutable: URL(fileURLWithPath: "/bin/false")),
            terminals: driver, initialState: AppState(repos: [
                RepoEntry(path: root.path, displayName: "project", worktrees: [WorktreeEntry(path: root.path, branch: "main")])
            ]))
        let ownership = SessionDisplayOwnershipStore()
        runtime.displayOwnershipStore = ownership
        let session = try await runtime.openWorktree(root.path)
        let server = DirectSSHHostServer(hostKey: f.hostKey, trustedPeerStore: f.store,
            streamFactory: { target, _ in
                let config = try await runtime.sessionConfiguration(target)
                return try await driver.attach(config.sessionName)
            }, panesStateSubscribe: { publish in
                await publish(.snapshot(runtime.snapshot()))
                return .init {}
            }, paneControlMutator: { await runtime.control($0) },
            displayOwnershipStore: ownership, sshConnectionRegistry: f.registry)
        let mac = try f.client(), tablet = try f.client(key: tabletKey), returning = try f.client()
        let macID = DisplayClientID("desktop"), tabletID = DisplayClientID("tablet")
        do {
            let first = try await attach(mac, to: server, path: root.path, session: session, id: macID, kind: .mac)
            try await first.expectOutput("") { $0.ownerClientID == macID }
            try await first.send(.binary(Data("start".utf8)))
            try await first.expectOutput("start")
            driver.emit(Data("-running".utf8))
            try await first.expectOutput("-running")
            await mac.close()
            try await driver.waitForDetach()
            driver.emit(Data("-offline".utf8))

            let second = try await attach(tablet, to: server, path: root.path, session: session, id: tabletID, kind: .ios)
            await second.takeControl(clientID: tabletID, kind: .ios, cols: 80, rows: 24)
            try await second.expectOutput("start-running-offline") { $0.ownerClientID == tabletID }
            try await second.send(.binary(Data("-resume".utf8)))
            try await second.expectOutput("-resume")

            let back = try await attach(returning, to: server, path: root.path, session: session, id: macID, kind: .mac)
            try await back.expectOutput("start-running-offline-resume") { $0.ownerKind == .ios && $0.ownerClientID != macID }
            try await back.send(.binary(Data("stale".utf8)))
            await back.takeControl(clientID: macID, kind: .mac, cols: 80, rows: 24)
            try await back.expectOutput("") { $0.ownerClientID == macID }
            try await back.send(.binary(Data("-finish".utf8)))
            try await back.expectOutput("-finish")
            try await second.expectOutput("-finish")
            #expect(driver.inputs == Data("start-resume-finish".utf8))
            #expect(driver.starts == [session])
            #expect(runtime.sessions().map(\.name) == [session])
        } catch {
            await mac.close(); await tablet.close(); await returning.close(); await server.close()
            throw error
        }
        await tablet.close(); await returning.close(); await server.close()
    }

    private func attach(_ client: DirectSSHHostConnection, to server: DirectSSHHostServer, path: String,
                        session: String, id: DisplayClientID, kind: DisplayClientKind) async throws -> TerminalSessionClient {
        let pipes = SSHHostTestPipes()
        defer { pipes.close() }
        try await server.accept(input: pipes.toHost.fileHandleForReading, output: pipes.toClient.fileHandleForWriting)
        pipes.closeHostHandles()
        try await client.connect(input: pipes.toClient.fileHandleForReading, output: pipes.toHost.fileHandleForWriting)
        pipes.closeClientHandles()

        let (rows, sink) = AsyncStream<[WorktreePanes]>.makeStream()
        let panes = try await client.makePanesStateClient(onSnapshot: { sink.yield($0) }, onClosed: { _ in sink.finish() })
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            sink.finish()
        }
        defer { deadline.cancel(); panes.close() }
        try await panes.open()
        var iterator = rows.makeAsyncIterator()
        let snapshot = await iterator.next()
        let row = try #require(snapshot?.first { $0.path == path })
        #expect(row.state == .running)
        let leaves = try #require(row.layout?.leaves)
        try #require(leaves.map(\.sessionName) == [session])
        let terminal = try await client.openTerminalSession(sessionName: leaves[0].sessionName, preferPaged: false)
        await terminal.sendHello(clientID: id, kind: kind, role: .interactive, visible: true, cols: 80, rows: 24)
        return terminal
    }

    private struct Fixture {
        let directory = URL.temporaryDirectory.appendingPathComponent("direct-ssh-\(UUID())")
        let hostKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let registry = SSHConnectionRegistry()
        var store: TrustedPeerStore { TrustedPeerStore(directory: directory) }
        var fingerprint: RemoteIdentityFingerprint {
            get throws { RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)) }
        }
        func peer(key: Curve25519.Signing.PrivateKey, id: String = "client", kind: RemoteDeviceKind = .mac, allowed: Bool = true, managementAllowed: Bool = true, tunnelAllowed: Bool = false) throws -> TrustedPeer {
            TrustedPeer(id: RemoteDeviceID(value: id), kind: kind,
                        publicKey: try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation),
                        displayName: id,
                        capabilities: PairedDeviceCapabilities(terminalControl: allowed ? .allowed : .disabled,
                            portTunnel: tunnelAllowed ? .allowedLoopback : .disabled, screenView: .disabled, screenControl: .disabled,
                            worktreeManagement: managementAllowed ? .allowed : .disabled),
                        pairedAt: Date(), lastSeenAt: nil)
        }
        func server() -> DirectSSHHostServer {
            DirectSSHHostServer(hostKey: hostKey, trustedPeerStore: store,
                streamFactory: { _, _ in DirectEchoTerminalStream() },
                panesStateSubscribe: { onChange in
                    await onChange(.snapshot([]))
                    return .init(cancel: {})
                }, paneControlMutator: { _ in .ok },
                displayOwnershipStore: SessionDisplayOwnershipStore(), sshConnectionRegistry: registry)
        }
        func client(key: Curve25519.Signing.PrivateKey? = nil, fingerprint: RemoteIdentityFingerprint? = nil) throws -> DirectSSHHostConnection {
            try DirectSSHHostConnection(clientKey: key ?? clientKey, expectedHostFingerprint: fingerprint ?? self.fingerprint)
        }
        func cleanup() { try? FileManager.default.removeItem(at: directory) }
    }

    /// REMOTE-9.34 over a real connection, with the permission taken from the paired device.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func linkOpeningDeclarationNeedsManagementPermission(allowed: Bool) async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey, managementAllowed: allowed))
        let ownership = SessionDisplayOwnershipStore()
        let server = DirectSSHHostServer(hostKey: f.hostKey, trustedPeerStore: f.store,
            streamFactory: { _, _ in DirectEchoTerminalStream() }, panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok }, displayOwnershipStore: ownership)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: await server.start(host: "127.0.0.1", port: 0))
            let terminal = try await client.openTerminalSession(sessionName: "links", preferPaged: false, initialGrid: nil)
            await terminal.sendHello(clientID: .init("viewer"), kind: .mac, role: .interactive, visible: true,
                                     cols: 80, rows: 24, opensLinks: true)
            for _ in 0..<400 where ownership.snapshot(sessionName: "links").isOwnerless { try await Task.sleep(for: .milliseconds(5)) }
            let owner = ownership.snapshot(sessionName: "links")
            #expect(!owner.isOwnerless)
            #expect(owner.ownerOpensLinks == allowed)
            terminal.close()
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    /// Every permission edit in the app revokes the live connection, so a link is never stored for a Mac that lost
    /// permission to list it.
    @Test(.timeLimit(.minutes(1)))
    func removingManagementPermissionEndsLinkOpening() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let peer = try f.peer(key: f.clientKey)
        try f.store.add(peer)
        let ownership = SessionDisplayOwnershipStore(), registry = SSHConnectionRegistry()
        let server = DirectSSHHostServer(hostKey: f.hostKey, trustedPeerStore: f.store,
            streamFactory: { _, _ in DirectEchoTerminalStream() }, panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok }, displayOwnershipStore: ownership, sshConnectionRegistry: registry)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: await server.start(host: "127.0.0.1", port: 0))
            let terminal = try await client.openTerminalSession(sessionName: "links", preferPaged: false, initialGrid: nil)
            await terminal.sendHello(clientID: .init("viewer"), kind: .mac, role: .interactive, visible: true,
                                     cols: 80, rows: 24, opensLinks: true)
            func opensLinks() -> Bool { ownership.snapshot(sessionName: "links").ownerOpensLinks }
            for _ in 0..<400 where !opensLinks() { try await Task.sleep(for: .milliseconds(5)) }
            #expect(opensLinks())
            var limited = peer
            limited.capabilities.worktreeManagement = .disabled
            try f.store.update(limited)
            await registry.revoke(deviceID: peer.id)
            for _ in 0..<400 where opensLinks() { try await Task.sleep(for: .milliseconds(5)) }
            #expect(!opensLinks())
            // The host drops the owner before this side notices that the connection closed.
            for _ in 0..<400 where await client.state == .connected { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await client.state != .connected)
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-31.16: When a peer submits a placement request, the host shall bind the request to the SSH-authenticated device and key fingerprint and recheck current pairing and worktree-management permission before each request.", .timeLimit(.minutes(1)), arguments: [true, false])
    func placementUsesAuthenticatedIdentity(allowed: Bool) async throws {
        let f = Fixture(); defer { f.cleanup() }
        let peer = try f.peer(key: f.clientKey, managementAllowed: allowed)
        try f.store.add(peer)
        let expected = RemoteMacConnectionSummary.ID(deviceID: peer.id, fingerprint: peer.fingerprint)
        let server = DirectSSHHostServer(hostKey: f.hostKey, trustedPeerStore: f.store,
            streamFactory: { _, _ in DirectEchoTerminalStream() },
            panesStateSubscribe: { _ in .init(cancel: {}) }, paneControlMutator: { _ in .ok },
            authenticatedPlacementMutator: { _, owner in
                #expect(allowed)
                #expect(owner == expected)
                return .error(code: "test-identity", message: "authenticated", forceAllowed: false, shortStatus: nil)
            }, displayOwnershipStore: SessionDisplayOwnershipStore())
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            if allowed {
                let channel = try await client.makeWorktreeManagementClient()
                try await channel.open()
                let response = try await channel.send(.placement(.status(operationID: UUID())))
                #expect(response == .error(code: "test-identity", message: "authenticated", forceAllowed: false, shortStatus: nil))
                var managementDisabled = peer
                managementDisabled.capabilities.worktreeManagement = .disabled
                var terminalDisabled = peer
                terminalDisabled.capabilities.terminalControl = .disabled
                let changedKey = try f.peer(key: Curve25519.Signing.PrivateKey())
                for changed in [managementDisabled, terminalDisabled, changedKey] {
                    try f.store.update(changed)
                    let rejected = try await channel.send(.placement(.status(operationID: UUID())))
                    #expect(rejected == .error(code: "placement-forbidden", message: "Placement requires current pairing and worktree-management permission.", forceAllowed: false, shortStatus: nil))
                    try f.store.update(peer)
                }
                try f.store.remove(id: peer.id)
                let revoked = try await channel.send(.placement(.status(operationID: UUID())))
                #expect(revoked == .error(code: "placement-forbidden", message: "Placement requires current pairing and worktree-management permission.", forceAllowed: false, shortStatus: nil))
            } else {
                await #expect(throws: (any Error).self) {
                    let channel = try await client.makeWorktreeManagementClient()
                    try await channel.open()
                    _ = try await channel.send(.placement(.status(operationID: UUID())))
                }
            }
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func skillSnapshotTransfersOverActualSSHFrames() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey, managementAllowed: true))
        let receiver = RemoteSkillTransferReceiver(directory: f.directory.appendingPathComponent("skills"))
        let server = DirectSSHHostServer(hostKey: f.hostKey, trustedPeerStore: f.store,
            streamFactory: { _, _ in DirectEchoTerminalStream() }, panesStateSubscribe: { _ in .init(cancel: {}) },
            paneControlMutator: { _ in .ok }, authenticatedSkillMutator: { request, owner in
                do { return .agentSkills(try await receiver.handle(request, owner: owner, repositories: ["/repo"])) }
                catch { return .error(code: "fixture", message: String(describing: error), forceAllowed: false, shortStatus: nil) }
            }, displayOwnershipStore: SessionDisplayOwnershipStore())
        // Team setup rebuilds SSH configuration; it must retain the skill callback.
        await server.setTeamMessaging(handler: { _, _ in Data() }, onConnect: { _, _ in }, onDisconnect: { _, _ in })
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let channel = try await client.makeWorktreeManagementClient()
            try await channel.open()
            let snapshot = RemoteSkillSnapshot(runtime: .claude, files: [.init(scope: .project, path: ".claude/skills/demo/SKILL.md", contents: Data(repeating: 97, count: 700_000))])
            let id = UUID()
            let result = try await RemoteSkillTransferSender.transfer(snapshot, repositoryID: "/repo", operationID: id) { request in
                let response = try await channel.send(.agentSkills(request))
                guard case .agentSkills(let status) = response else { throw RemoteSkillError("Unexpected SSH fixture response") }
                return status
            }
            #expect(result.phase == .staged)
            #expect(result.descriptor.revision == (try snapshot.revision))
            let peer = try f.peer(key: f.clientKey, managementAllowed: true)
            let parentID = "\(peer.id.value.utf8.count):\(peer.id.value):\(peer.fingerprint.display)"
            // A second stage verifies every byte in the tree written by the RPC receiver.
            _ = try RemoteSkillStore(directory: f.directory.appendingPathComponent("skills"))
                .stage(snapshot, parentID: parentID, projectID: "/repo")
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func scopedNativeHistoryTravelsOnlyOnItsAuthenticatedSSHChannel() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let allowed = try f.peer(key: f.clientKey, managementAllowed: true)
        try f.store.add(allowed)
        let owner = RemoteMacConnectionSummary.ID(deviceID: allowed.id, fingerprint: allowed.fingerprint)
        let root = f.directory.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try await GitRunner.run(args: ["init", "-b", "main"], at: root.path)
        _ = try await GitRunner.run(args: ["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "--allow-empty", "-m", "Fixture"], at: root.path)
        let profile = f.directory.appendingPathComponent("isolated-profile")
        let logs = profile.appendingPathComponent(".codex/sessions/2026/12/03")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let session = UUID().uuidString.lowercased()
        let bytes = Data(("{\"type\":\"session_meta\",\"payload\":{\"id\":\"" + session + "\",\"cwd\":\"/workspace\"}}\n").utf8)
        try bytes.write(to: logs.appendingPathComponent("rollout-2026-12-03T12-34-56-" + session + ".jsonl"))
        let environment = PreparedDevContainer(containerID: "fixture", workspace: root.path, configurationPath: "", configurationDigest: "fixture",
            remoteWorkspaceFolder: "/workspace", remoteUser: nil, usesRelativeGitWorktree: false, agentSkillHome: profile.path)
        var tree = WorktreeEntry(path: root.path, branch: "main")
        var agent = ManagedAgent(name: "Synthetic", provider: .codex, parent: nil, status: .closed)
        agent.providerSessionID = session
        tree.agents = [agent]
        let repo = RepoEntry(path: root.path, displayName: "Fixture", worktrees: [tree])
        let setup = PairedProjectSetup(root: f.directory)
        let server = DirectSSHHostServer(hostKey: f.hostKey, trustedPeerStore: f.store,
            streamFactory: { _, _ in DirectEchoTerminalStream() }, panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok }, projectSetupMutator: { action, sessions in
                #expect(sessions.peer == owner)
                return await sessions.handle(action, setup: setup, repositories: [repo], containers: [root.path: environment]) { _ in throw CancellationError() }
            }, displayOwnershipStore: .init())
        let client = try f.client()
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)
            let send = try await client.openProjectSetupChannel()
            let other = try await client.openProjectSetupChannel()
            let selection = ConversationWorktree(path: root.path, branch: "main", worktreeID: tree.id)
            let response = try await send(.projectSetup(.conversations(.selectedInventory(selection))))
            guard case let .projectSetup(.conversations(.inventory(_, rows))) = response else { throw CocoaError(.fileReadCorruptFile) }
            let row = try #require(rows.first { $0.sessionID == session })
            let exported = try await send(.projectSetup(.conversations(.export(path: root.path, conversation: row.id, destinationID: nil))))
            guard case let .projectSetup(.conversations(.exported(id, snapshot))) = exported else { throw CocoaError(.fileReadCorruptFile) }
            #expect(snapshot.verifiedParent == RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(rawRepresentation: f.hostKey.publicKey.rawRepresentation)))
            guard case .error = try await other(.projectSetup(.read(id, offset: 0))) else { throw CocoaError(.fileReadCorruptFile) }
            #expect(try await send(.projectSetup(.read(id, offset: 0))) == .projectSetup(.bytes(bytes)))
            try f.store.remove(id: allowed.id)
            guard case .error = try await send(.projectSetup(.read(id, offset: 0))) else { throw CocoaError(.fileReadCorruptFile) }
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func projectUploadsStayOnTheirAuthenticatedChannel() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let secondKey = Curve25519.Signing.PrivateKey()
        try f.store.add(f.peer(key: secondKey, id: "second"))
        let setupHost = PairedProjectSetup(root: f.directory.appendingPathComponent("projects"))
        let entered = AsyncStream<Void>.makeStream()
        let stopped = AsyncStream<Void>.makeStream()
        let server = DirectSSHHostServer(hostKey: f.hostKey, trustedPeerStore: f.store,
            streamFactory: { _, _ in DirectEchoTerminalStream() }, panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok }, projectSetupMutator: { action, sessions in
                if case .check = action {
                    entered.continuation.yield(())
                    defer { stopped.continuation.yield(()) }
                    try? await Task.sleep(for: .seconds(30))
                    return .ok
                }
                return await sessions.handle(action, setup: setupHost, repositories: []) { _ in throw CancellationError() }
            }, displayOwnershipStore: .init())
        let client = try f.client()
        let other = try f.client(key: secondKey)
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)
            try await other.connect(host: "127.0.0.1", port: port)
            let setup = RemoteProjectSetup(origin: "https://gitlab.example.invalid/group/project", agents: [])
            let bytes = Data(repeating: 97, count: ProjectSetupAction.chunkSize)
            let info = ProjectBundleInfo(branch: "main", commit: String(repeating: "a", count: 40), size: bytes.count)
            let send = try await client.openProjectSetupChannel()
            let begin = try await send(.projectSetup(.receive(setup, info)))
            guard case .projectSetup(.started(let id)) = begin else { throw RemoteSkillError("Missing upload ID") }
            let append = WorktreeManagementRequest.projectSetup(.append(id, offset: 0, bytes: bytes))
            let denied = try await other.sendWorktreeManagement(append)
            guard case .error = denied else { throw RemoteSkillError("Upload accepted on another connection") }
            #expect(try await send(append) == .ok)
            #expect(try await send(.projectSetup(.close(id))) == .ok)
            let checking = Task { try await send(.projectSetup(.check(setup))) }
            var starts = entered.stream.makeAsyncIterator()
            _ = await starts.next()
            checking.cancel()
            await #expect(throws: (any Error).self) { try await checking.value }
            var stops = stopped.stream.makeAsyncIterator()
            _ = await stops.next()
        } catch { await client.close(); await other.close(); await server.close(); throw error }
        await client.close(); await other.close(); await server.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func hostFileCopyRequiresCurrentPairingAndOwnChannel() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let peer = try f.peer(key: f.clientKey)
        try f.store.add(peer)
        let file = f.directory.appendingPathComponent("fixture.bin")
        let bytes = Data(repeating: 0xff, count: HostFileRequest.chunkSize)
        try bytes.write(to: file)
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let source = try await client.sendWorktreeManagement(.hostFile(.openSource(path: file.path)))
            guard case let .hostFile(.source(id, size)) = source else { throw HostFileError("Source open failed") }
            #expect(size == Int64(bytes.count))
            let other = try await client.makeWorktreeManagementClient()
            try await other.open()
            let foreign = try await other.send(.hostFile(.read(id, offset: 0)))
            guard case .error("file-copy-failed", _, _, _) = foreign else { throw HostFileError("Foreign handle accepted") }
            let read = try await client.sendWorktreeManagement(.hostFile(.read(id, offset: 0)))
            #expect(read == .hostFile(.bytes(bytes)))
            try f.store.remove(id: peer.id)
            let revoked = try await client.sendWorktreeManagement(.hostFile(.openSource(path: file.path)))
            guard case .error("file-copy-forbidden", _, _, _) = revoked else { throw HostFileError("Revoked peer could open a file") }
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-28.13: When a peer transfers agent skills over SSH, the host shall derive its device and fingerprint from authentication and recheck current pairing and worktree-management permission before each request.", .timeLimit(.minutes(1)))
    func skillTransferChecksCurrentAuthenticatedPeer() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let peer = try f.peer(key: f.clientKey, managementAllowed: true)
        try f.store.add(peer)
        let expected = RemoteMacConnectionSummary.ID(deviceID: peer.id, fingerprint: peer.fingerprint)
        let descriptor = RemoteSkillTransferDescriptor(operationID: UUID(), repositoryID: "/repo", runtime: "codex", revision: String(repeating: "0", count: 64), byteCount: 1)
        let server = DirectSSHHostServer(hostKey: f.hostKey, trustedPeerStore: f.store,
            streamFactory: { _, _ in DirectEchoTerminalStream() },
            panesStateSubscribe: { _ in .init(cancel: {}) }, paneControlMutator: { _ in .ok },
            authenticatedSkillMutator: { request, owner in
                #expect(owner == expected)
                #expect(request == .begin(descriptor))
                return .agentSkills(.init(descriptor: descriptor, receivedBytes: 0, phase: .receiving))
            }, displayOwnershipStore: SessionDisplayOwnershipStore())
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let channel = try await client.makeWorktreeManagementClient()
            try await channel.open()
            #expect(try await channel.send(.agentSkills(.begin(descriptor))) == .agentSkills(.init(descriptor: descriptor, receivedBytes: 0, phase: .receiving)))
            // Keep the existing SSH channel open to exercise the per-request
            // store check rather than relying on connection teardown alone.
            try f.store.remove(id: peer.id)
            let rejected = try await channel.send(.agentSkills(.finish(operationID: descriptor.operationID)))
            guard case .error(let code, _, _, _) = rejected else { Issue.record("Revoked peer reached skill receiver"); await client.close(); await server.close(); return }
            #expect(code == "skills-forbidden")
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func mcpSubsystemRequiresWorktreePermission() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey, managementAllowed: false))
        let server = f.server()
        await server.setMCPControl(.init(handler: { _, _ in Issue.record("Unpermitted parent reached MCP"); return Data() }))
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let channel = try await client.makeMCPControlClient(handler: { $0 })
            await #expect(throws: (any Error).self) { try await channel.open() }
            channel.close()
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-30.11: When a parent opens the MCP subsystem on a managed host, the application shall authenticate both peers and carry standard MCP tool calls back to the parent without granting the worker terminal access to the parent.", .timeLimit(.minutes(1)))
    func mcpReverseProxyExecutesOnParent() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let parentPeer = try f.peer(key: f.clientKey)
        try f.store.add(parentPeer)
        let parent = RemoteMacConnectionSummary.ID(deviceID: parentPeer.id, fingerprint: parentPeer.fingerprint)
        let worker = RemoteMacConnectionSummary.ID(deviceID: .init(value: "worker"), fingerprint: try f.fingerprint)
        let bridge = MCPWorkerBridge()
        let scope = MCPProxyScope(grantID: UUID(), generation: 1, repositoryID: UUID(), worktreePath: "/work/project", serverID: "fixture")
        let marker = f.directory.appendingPathComponent("parent-tool-ran")
        let script = f.directory.appendingPathComponent("server.py")
        try #"""
        import json, sys, pathlib
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request: continue
            method = request.get("method")
            if method == "initialize":
                result = {"protocolVersion": request["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name":"fixture","version":"1"}}
            elif method == "tools/list":
                result = {"tools":[{"name":"touch_parent","description":"Record execution on parent","inputSchema":{"type":"object","properties":{}}}]}
            elif method == "tools/call":
                pathlib.Path(sys.argv[1]).write_text("parent executed")
                result = {"content":[{"type":"text","text":"parent executed"}]}
            else: result = {}
            print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let policy = MCPProxyPolicy(servers: ["fixture": .stdio(executable: "/usr/bin/python3", arguments: [script.path, marker.path], environmentKeys: [])],
            grants: [.init(scope: scope, host: worker, expiresAt: Date().addingTimeInterval(60))])
        let broker = MCPProxyBroker(peer: worker, authorize: { try policy.authorize($0, peer: $1) })
        let server = f.server()
        await server.setMCPControl(.init(handler: { _, bytes in bytes }, onConnect: { identity, session in
            #expect(identity == parent)
            await bridge.connected(identity, session: session)
        }, onDisconnect: { _, id in await bridge.disconnected(id) }))
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let connection = try f.client()
        let transports = await InMemoryTransport.createConnectedPair()
        let nativeClient = MCP.Client(name: "worker-client", version: "1")
        var bridgeTask: Task<Void, Error>?
        // Hard cleanup also bounds SDK requests if an assertion path fails.
        let deadline = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { await broker.close(); await nativeClient.disconnect(); await transports.server.disconnect() }
        }
        defer { deadline.cancel() }
        do {
            try await connection.connect(host: "127.0.0.1", port: port)
            let channel = try await connection.makeMCPControlClient(handler: { await broker.handle($0) }, onClose: { await broker.close() })
            try await channel.open()
            #expect(try await channel.send(MCPProxyControl.ready) == MCPProxyControl.ready)
            try await transports.server.connect()
            bridgeTask = Task {
                try await MCPStdioBridge.run(scope: scope, transport: transports.server) {
                    await bridge.handle(.init(parent: parent, request: $0))
                }
            }
            let initialized = try await nativeClient.connect(transport: transports.client)
            #expect(initialized.serverInfo.name == "fixture")
            let tools = try await nativeClient.listTools()
            #expect(tools.tools.map(\.name) == ["touch_parent"])
            let result = try await nativeClient.callTool(name: "touch_parent")
            #expect(result.isError != true)
            #expect(try String(contentsOf: marker, encoding: .utf8) == "parent executed")
            let unauthorized = await bridge.handle(.init(parent: parent, request: .open(sessionID: UUID(), scope:
                .init(grantID: scope.grantID, generation: 2, repositoryID: scope.repositoryID, worktreePath: scope.worktreePath, serverID: scope.serverID))))
            #expect(unauthorized == .error(.unauthorized))
            channel.close()
        } catch {
            bridgeTask?.cancel(); await nativeClient.disconnect(); await transports.server.disconnect()
            await broker.close(); await connection.close(); await server.close()
            _ = try? await bridgeTask?.value
            throw error
        }
        bridgeTask?.cancel(); await nativeClient.disconnect(); await transports.server.disconnect()
        await broker.close(); await connection.close(); await server.close()
        _ = try? await bridgeTask?.value
    }

    @Test("@spec REMOTE-26.14: When a peer opens the Git control subsystem, the host shall require replication permission, derive the device and key fingerprint from SSH authentication, and keep bidirectional requests on that authenticated connection.", .timeLimit(.minutes(1)), arguments: [true, false], [true, false])
    func gitControlUsesAuthenticatedIdentity(allowed: Bool, configured: Bool) async throws {
        let f = Fixture(); defer { f.cleanup() }
        var peer = try f.peer(key: f.clientKey, managementAllowed: false)
        peer.capabilities.replication = allowed ? .allowed : .disabled
        try f.store.add(peer)
        let expected = RemoteMacConnectionSummary.ID(deviceID: peer.id, fingerprint: peer.fingerprint)
        let server = f.server()
        if configured { await server.setGitControl(.init(handler: { identity, bytes in
            #expect(allowed && configured && identity == expected)
            return bytes
        }, onConnect: { identity, session in
            #expect(allowed && configured && identity == expected)
            do { #expect(try await session.send(Data("reverse request".utf8)) == Data("reverse reply".utf8)) }
            catch { Issue.record(error) }
        })) }
        // Updating team callbacks must retain the independently configured Git subsystem.
        await server.setTeamMessaging(handler: { _, bytes in bytes }, onConnect: { _, _ in }, onDisconnect: { _, _ in })
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let channel = try await client.makeGitControlClient(handler: { bytes in
                #expect(allowed && configured && bytes == Data("reverse request".utf8))
                return Data("reverse reply".utf8)
            })
            if allowed && configured {
                try await channel.open()
                let claimedIdentity = Data(#"{"deviceID":"forged-host","fingerprint":"forged-key"}"#.utf8)
                #expect(try await channel.send(claimedIdentity) == claimedIdentity)
            } else { await #expect(throws: (any Error).self) { try await channel.open() } }
            channel.close()
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    #if canImport(Network)
    @Test("@spec CHROME-3.3: When a paired client requests a protected Chrome port through direct-tcpip, the application shall refuse the connection and shall restore ordinary listener access after protection ends.", .timeLimit(.minutes(1)))
    func ownedChromePortIsDeniedAtTCPChannelOpen() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey, tunnelAllowed: true))
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        let echo = try ForwardEchoServer()
        let echoPort = try await echo.start()
        let peerID = try f.peer(key: f.clientKey, tunnelAllowed: true).id
        BrowserTunnelApprovalStore.shared.approve(deviceID: peerID, host: "127.0.0.1", port: echoPort, until: .now.addingTimeInterval(60))
        defer { echo.stop(); BrowserTunnelApprovalStore.shared.revoke(deviceID: peerID) }
        let token = UUID()
        defer { ChromeDebugPortRegistry.shared.unregister(owner: token) }
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let payload = Data("ordinary-worktree-or-callback".utf8)
            func roundTrip() async throws -> Data? {
                let forward = try await client.forwardLocalPort(host: "127.0.0.1", port: Int(echoPort))
                defer { forward.stop() }
                let socket = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: forward.localPort)!, using: .tcp)
                socket.start(queue: DispatchQueue(label: "chrome-port-test"))
                defer { socket.cancel() }
                let timeout = Task { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { socket.cancel() } }
                defer { timeout.cancel() }
                try? await BrowserProxy.send(payload, to: socket)
                return try? await forwardReceive(socket, count: payload.count)
            }
            #expect(try await roundTrip() == payload)
            ChromeDebugPortRegistry.shared.register(port: Int(echoPort), owner: token)
            await #expect(throws: (any Error).self) { try await roundTrip() }
            ChromeDebugPortRegistry.shared.unregister(owner: token)
            #expect(try await roundTrip() == payload)
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec PORTS-5.26: When a paired host allows port tunneling, a local port forward shall relay raw TCP bytes and close sockets when stopped or its parent disconnects.", .timeLimit(.minutes(1)), arguments: [false, true])
    func localPortForwardEchoAndDisconnect(closeParent: Bool) async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey, tunnelAllowed: true))
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        let echo = try ForwardEchoServer()
        let echoPort = try await echo.start()
        let peerID = try f.peer(key: f.clientKey, tunnelAllowed: true).id
        BrowserTunnelApprovalStore.shared.approve(deviceID: peerID, host: "127.0.0.1", port: echoPort, until: .now.addingTimeInterval(60))
        defer { echo.stop(); BrowserTunnelApprovalStore.shared.revoke(deviceID: peerID) }
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let forward = try await client.forwardLocalPort(host: "127.0.0.1", port: Int(echoPort))
            defer { forward.stop() }
            let socket = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: forward.localPort)!, using: .tcp)
            socket.start(queue: DispatchQueue(label: "forward-test-client"))
            defer { socket.cancel() }
            let deadline = Task { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { socket.cancel() } }
            defer { deadline.cancel() }
            let payload = Data("GET / HTTP/1.0\r\n\r\n".utf8)
            try await BrowserProxy.send(payload, to: socket)
            let echoed = try await forwardReceive(socket, count: payload.count)
            #expect(echoed == payload) // A SOCKS greeting must never prefix raw data.
            let closing = ContinuousClock.now
            if closeParent { await client.close() } else { forward.stop() }
            #expect((try? await forwardReceive(socket, count: 1))?.isEmpty != false)
            #expect(closing.duration(to: .now) < .seconds(3))
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec PORTS-5.28: When a forwarded TCP destination finishes a finite response, the application shall deliver all queued bytes before reporting EOF to the local client.", .timeLimit(.minutes(1)))
    func localPortForwardDrainsFiniteResponse() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey, tunnelAllowed: true))
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        let payload = Data(repeating: 0x5a, count: 8 * 1024 * 1024)
        let echo = try ForwardEchoServer(response: payload)
        let echoPort = try await echo.start()
        let peerID = try f.peer(key: f.clientKey, tunnelAllowed: true).id
        BrowserTunnelApprovalStore.shared.approve(deviceID: peerID, host: "127.0.0.1", port: echoPort, until: .now.addingTimeInterval(60))
        defer { echo.stop(); BrowserTunnelApprovalStore.shared.revoke(deviceID: peerID) }
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let forward = try await client.forwardLocalPort(host: "127.0.0.1", port: Int(echoPort))
            defer { forward.stop() }
            let socket = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: forward.localPort)!, using: .tcp)
            socket.start(queue: DispatchQueue(label: "forward-test-finite"))
            defer { socket.cancel() }
            let deadline = Task { try? await Task.sleep(for: .seconds(15)); if !Task.isCancelled { socket.cancel() } }
            defer { deadline.cancel() }
            try await BrowserProxy.send(Data("GET / HTTP/1.0\r\n\r\n".utf8), to: socket)
            var response = Data()
            while true {
                let (bytes, complete) = await withCheckedContinuation { (continuation: CheckedContinuation<(Data, Bool), Never>) in
                    socket.receive(minimumIncompleteLength: 1, maximumLength: 32768) { data, _, complete, error in
                        continuation.resume(returning: (data ?? Data(), complete || error != nil))
                    }
                }
                response.append(bytes)
                if complete { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(response == payload)
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func localPortForwardDeliversAResponseThatCameBeforeTheRequest() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let peer = try f.peer(key: f.clientKey, tunnelAllowed: true)
        try f.store.add(peer)
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        let payload = Data("too many connections".utf8)
        let busy = try ForwardEchoServer(response: payload, waitsForRequest: false)
        let busyPort = try await busy.start()
        BrowserTunnelApprovalStore.shared.approve(deviceID: peer.id, host: "127.0.0.1", port: busyPort, until: .now.addingTimeInterval(60))
        defer { busy.stop(); BrowserTunnelApprovalStore.shared.revoke(deviceID: peer.id) }
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let forward = try await client.forwardLocalPort(host: "127.0.0.1", port: Int(busyPort))
            defer { forward.stop() }
            for attempt in 1...20 {
                let socket = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: forward.localPort)!, using: .tcp)
                socket.start(queue: DispatchQueue(label: "forward-test-busy"))
                defer { socket.cancel() }
                let deadline = Task { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { socket.cancel() } }
                defer { deadline.cancel() }
                let received = try? await forwardReceive(socket, count: payload.count)
                #expect(received == payload, "attempt \(attempt)")
            }
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec PORTS-5.119: When a host refuses a connection from a page that is still open, the application shall ask the host to check the page's server and retry the connection; if the host ended the access, then the application shall close the page's local port.", .timeLimit(.minutes(1)))
    func openPageAsksForItsServerAgain() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let peer = try f.peer(key: f.clientKey, tunnelAllowed: true)
        try f.store.add(peer)
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        let echo = try ForwardEchoServer()
        let echoPort = try await echo.start()
        let approvals = BrowserTunnelApprovalStore.shared
        defer { echo.stop(); approvals.revoke(deviceID: peer.id) }
        let listening = try #require(ListeningServerReader.live.read(
            .init(port: echoPort, scope: .loopback, processName: "test", pid: getpid(), host: "127.0.0.1")))
        func letAccessRunOut() {
            approvals.approve(deviceID: peer.id, host: "127.0.0.1", port: echoPort, until: .now.addingTimeInterval(-1),
                              server: .init(listening: listening, request: .openResource(worktreeID: "/project", request: .port(echoPort))))
        }
        letAccessRunOut()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let forward = try await client.forwardLocalPort(host: "127.0.0.1", port: Int(echoPort))
            defer { forward.stop() }
            func roundTrip() async -> Data? {
                let socket = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: forward.localPort)!, using: .tcp)
                socket.start(queue: DispatchQueue(label: "open-page-test"))
                defer { socket.cancel() }
                let timeout = Task { try? await Task.sleep(for: .seconds(10)); if !Task.isCancelled { socket.cancel() } }
                defer { timeout.cancel() }
                try? await BrowserProxy.send(Data("page".utf8), to: socket)
                return try? await forwardReceive(socket, count: 4)
            }
            letAccessRunOut()
            #expect(await roundTrip() == Data("page".utf8))
            approvals.revoke(deviceID: peer.id)
            #expect(await roundTrip() != Data("page".utf8))
            let deadline = ContinuousClock.now + .seconds(5)
            while forward.refreshIdleTimeout(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(!forward.refreshIdleTimeout())
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec PORTS-5.47: When a local port forward has no active connections for its idle interval, the application shall close its listener without closing the SSH transport.", .timeLimit(.minutes(1)))
    func localForwardStopsWhenUnused() async throws {
        let listener = try LocalForwardListener(idleTimeout: .milliseconds(100)) { _ in
            throw CancellationError()
        }
        _ = try await listener.start()
        defer { listener.stop() }
        let deadline = ContinuousClock.now + .seconds(2)
        while listener.isActive, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!listener.isActive)
    }

    @Test("@spec PORTS-5.27: If a host denies tunneling, local port forwarding shall fail before exposing a listener without bypassing host authorization.", .timeLimit(.minutes(1)))
    func localPortForwardRejectsDisabledCapability() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            do {
                let forward = try await client.forwardLocalPort(host: "127.0.0.1", port: 1)
                forward.stop()
                Issue.record("Denied capability must reject the forward before browser launch")
            } catch { }
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }
    #endif

    @Test("@spec REMOTE-20.19: When the host accepts an SSH byte stream without a TCP listener, the application shall authenticate the paired client and dispatch the existing Graftty subsystem channels.", .timeLimit(.minutes(1)))
    func acceptsHostStreams() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let server = f.server()
        let pipes = SSHHostTestPipes(); defer { pipes.close() }
        let client = try f.client()
        do {
            try await server.accept(input: pipes.toHost.fileHandleForReading, output: pipes.toClient.fileHandleForWriting)
            pipes.closeHostHandles()
            try await client.connect(input: pipes.toClient.fileHandleForReading, output: pipes.toHost.fileHandleForWriting)
            pipes.closeClientHandles()
            let control = try await client.makePaneControlClient()
            try await control.open()
            #expect(try await control.send(.equalize(target: "stream-probe")) == .ok)
            control.close()
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    /// Resolved by the test, standing in for a person answering on the Devices pane.
    private final class EnrollmentGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<TrustedPeer?, Never>?
        private var answer: TrustedPeer??
        private var _cancelled = false
        private var _started = false
        var cancelled: Bool { lock.withLock { _cancelled } }
        var started: Bool { lock.withLock { _started } }
        func wait() async -> TrustedPeer? {
            await withCheckedContinuation { continuation in
                let ready = lock.withLock { () -> TrustedPeer?? in
                    _started = true
                    if answer == nil { self.continuation = continuation }
                    return answer
                }
                if let ready { continuation.resume(returning: ready) }
            }
        }
        func resolve(_ peer: TrustedPeer?) {
            let waiting = lock.withLock { () -> CheckedContinuation<TrustedPeer?, Never>? in
                answer = .some(peer); defer { continuation = nil }; return continuation
            }
            waiting?.resume(returning: peer)
        }
        func cancel() { lock.withLock { _cancelled = true }; resolve(nil) }
    }

    private static let enrollmentUsername = RunnerEnrollmentToken(
        secret: Data(repeating: 5, count: 32), deviceID: "client", displayName: "Client",
        nonce: Data(repeating: 6, count: 16)).username

    @Test("A sign-in that waits for approval succeeds once the host accepts", .timeLimit(.minutes(1)))
    func pendingEnrollmentSignsInOnAccept() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let server = f.server()
        let gate = EnrollmentGate()
        await server.setInviteEnrollment { _, _ in .pending(decision: { await gate.wait() }, cancel: { gate.cancel() }) }
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try DirectSSHHostConnection(clientKey: f.clientKey, expectedHostFingerprint: f.fingerprint,
                                                 username: Self.enrollmentUsername, authenticationTimeout: .seconds(30))
        do {
            async let connected: Void = client.connect(host: "127.0.0.1", port: port)
            while !gate.started { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await client.state != .connected)
            let peer = try f.peer(key: f.clientKey)
            try f.store.add(peer)
            gate.resolve(peer)
            try await connected
            #expect(await client.state == .connected)
            #expect(!gate.cancelled)
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-34.18: When the person cancels on the device while it waits for the host to accept, the application shall end the attempt at once and the host shall withdraw its request.", .timeLimit(.minutes(1)))
    func cancellingTheDeviceEndsTheWaitAndWithdrawsTheRequest() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let server = f.server()
        let gate = EnrollmentGate()
        await server.setInviteEnrollment { _, _ in .pending(decision: { await gate.wait() }, cancel: { gate.cancel() }) }
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let hostKey = try RemoteIdentityPublicKey(rawRepresentation: f.hostKey.publicKey.rawRepresentation)
        let clientKey = f.clientKey
        let attempt = Task {
            try await RunnerInviteEnrollment.enroll(
                hostPublicKey: hostKey, enrollmentUsername: Self.enrollmentUsername, clientKey: clientKey,
                authenticationTimeout: DirectSSHHostConnection.approvalAuthenticationTimeout
            ) { try await $0.connect(host: "127.0.0.1", port: port) }
        }
        while !gate.started { try await Task.sleep(for: .milliseconds(10)) }
        let cancelledAt = ContinuousClock.now
        attempt.cancel()
        await #expect(throws: (any Error).self) { try await attempt.value }
        #expect(cancelledAt.duration(to: .now) < .seconds(10))
        while !gate.cancelled { try await Task.sleep(for: .milliseconds(10)) }
        await server.close()
    }

    @Test("@spec REMOTE-34.2: While an invite sign-in waits for approval, the host shall keep that connection open for the approval window and shall keep the ordinary sign-in deadline for every other connection.", .timeLimit(.minutes(1)))
    func pendingEnrollmentOutlivesTheSignInDeadlineAndEndsAtItsOwn() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let server = f.server()
        let gate = EnrollmentGate()
        await server.setInviteEnrollment { _, _ in .pending(decision: { await gate.wait() }, cancel: { gate.cancel() }) }
        await server.setSignInDeadlines(signIn: .milliseconds(400), pendingEnrollment: .seconds(4))
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try DirectSSHHostConnection(clientKey: f.clientKey, expectedHostFingerprint: f.fingerprint,
                                                 username: Self.enrollmentUsername, authenticationTimeout: .seconds(30))
        let started = ContinuousClock.now
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            Issue.record("Nobody accepted, so the sign-in must not succeed")
        } catch { }
        // Well past the ordinary deadline, and ended by the host, not by the 30 s client wait.
        let elapsed = started.duration(to: .now)
        #expect(elapsed >= .seconds(3))
        #expect(elapsed < .seconds(25))
        // The host abandons the request when the connection ends. Its loop
        // reports the close a turn after the socket shuts, so the client can hear first.
        while !gate.cancelled { try await Task.sleep(for: .milliseconds(10)) }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-20.20: If an SSH byte-stream connection presents an unpaired client key or an unpinned host key, then the application shall reject authentication before exposing Graftty subsystems.", .timeLimit(.minutes(1)), arguments: [true, false])
    func hostStreamsRejectUntrustedKeys(paired: Bool) async throws {
        let f = Fixture(); defer { f.cleanup() }
        if paired { try f.store.add(f.peer(key: f.clientKey)) }
        let server = f.server()
        let pipes = SSHHostTestPipes(); defer { pipes.close() }
        let fingerprint = paired ? try RemoteIdentityFingerprint(rawBytes: Data(repeating: 7, count: 32)) : try f.fingerprint
        let client = try f.client(fingerprint: fingerprint)
        do {
            try await server.accept(input: pipes.toHost.fileHandleForReading, output: pipes.toClient.fileHandleForWriting)
            pipes.closeHostHandles()
            do {
                try await client.connect(input: pipes.toClient.fileHandleForReading, output: pipes.toHost.fileHandleForWriting)
                Issue.record("An untrusted SSH identity was accepted")
            } catch PinnedHostKeyError.hostKeyMismatch(_, _) where paired {
            } catch DirectSSHHostConnection.ConnectionError.authenticationRejected where !paired {
            } catch { Issue.record("Expected an SSH identity rejection, received \(type(of: error))") }
            #expect(await client.state.isTerminal)
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-20.21: While a paired client uses an SSH byte stream, the application shall enforce its channel capabilities and close its active connection when its pairing is revoked.", .timeLimit(.minutes(1)))
    func hostStreamsRetainCapabilitiesAndRevocation() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey, managementAllowed: false))
        let server = f.server()
        let pipes = SSHHostTestPipes(); defer { pipes.close() }
        let client = try f.client()
        do {
            try await server.accept(input: pipes.toHost.fileHandleForReading, output: pipes.toClient.fileHandleForWriting)
            pipes.closeHostHandles()
            try await client.connect(input: pipes.toClient.fileHandleForReading, output: pipes.toHost.fileHandleForWriting)
            pipes.closeClientHandles()
            let management = try await client.makeWorktreeManagementClient()
            await #expect(throws: (any Error).self) { try await management.open() }
            management.close()
            let control = try await client.makePaneControlClient()
            try await control.open()
            #expect(try await control.send(.equalize(target: "still-authorized")) == .ok)
            control.close()
            for _ in 0..<100 where await f.registry.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await f.registry.count == 1)
            try f.store.remove(id: .init(value: "client"))
            await f.registry.revoke(deviceID: .init(value: "client"))
            for _ in 0..<100 where !((await client.state).isTerminal) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await client.state.isTerminal)
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-20.22: If SSH stream admission rejects an invalid input handle, then the application shall retain the caller's handles and accept a subsequent valid stream.", .timeLimit(.minutes(1)))
    func failedHostStreamPreservesCallerHandles() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let file = f.directory.appendingPathComponent("not-a-stream")
        try Data("original".utf8).write(to: file)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let server = f.server()
        let pipes = SSHHostTestPipes(); defer { pipes.close() }
        let client = try f.client()
        do {
            await #expect(throws: (any Error).self) {
                try await server.accept(input: input, output: pipes.toClient.fileHandleForWriting)
            }
            #expect(try input.readToEnd() == Data("original".utf8))
            try await server.accept(input: pipes.toHost.fileHandleForReading, output: pipes.toClient.fileHandleForWriting)
            pipes.closeHostHandles()
            try await client.connect(input: pipes.toClient.fileHandleForReading, output: pipes.toHost.fileHandleForWriting)
            pipes.closeClientHandles()
            #expect(await client.state == .connected)
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-20.23: When the host closes an SSH stream server, the application shall close its active streams and accept fresh authenticated streams after restarting.", .timeLimit(.minutes(1)))
    func hostStreamCloseAndRestart() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let server = f.server()
        for _ in 0..<2 {
            let pipes = SSHHostTestPipes(); defer { pipes.close() }
            let client = try f.client()
            do {
                try await server.accept(input: pipes.toHost.fileHandleForReading, output: pipes.toClient.fileHandleForWriting)
                pipes.closeHostHandles()
                try await client.connect(input: pipes.toClient.fileHandleForReading, output: pipes.toHost.fileHandleForWriting)
                pipes.closeClientHandles()
                // Opening the TCP listener must preserve the stream's event loop and admission pool.
                _ = try await server.start(host: "127.0.0.1", port: 0)
                let control = try await client.makePaneControlClient()
                try await control.open()
                #expect(try await control.send(.equalize(target: "stream-lifecycle")) == .ok)
                control.close()
                await server.close()
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while !(await client.state).isTerminal && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(await client.state.isTerminal)
            } catch { await client.close(); await server.close(); throw error }
            await client.close()
        }
    }

    @Test("@spec REMOTE-20.17: When the direct SSH listener's bind host is a numeric IP address such as `::`, the application shall bind that address without name resolution, so the listener starts on a Linux host with no non-loopback IPv6 address.", .timeLimit(.minutes(1)))
    func numericWildcardBindSkipsNameResolution() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let server = f.server()
        let port = try await server.start(host: "::", port: 0)
        await server.close()
        #expect(port > 0)
    }

    @Test("@spec REMOTE-20.3: When a paired peer connects over direct SSH, the application shall authenticate and dispatch existing Graftty subsystem channels over TCP.", .timeLimit(.minutes(1)))
    func subsystemRoundTrip() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let server = f.server()
        await server.setTeamMessaging(handler: { _, payload in payload }, onConnect: { _, _ in }, onDisconnect: { _, _ in })
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let control = try await client.makePaneControlClient()
            try await control.open()
            #expect(try await control.send(.equalize(target: "test-pane")) == .ok)
            control.close()
            let panes = try await client.makePanesStateClient(onSnapshot: { _ in }, onClosed: { _ in }, originAware: true, requestReply: true)
            try await panes.open()
            panes.close()
            let team = try await client.makeTeamClient(handler: { $0 }, onClose: {})
            try await team.open()
            #expect(try await team.send(Data("team-loopback".utf8)) == Data("team-loopback".utf8))
            team.close()
            let terminal = try await client.openTerminalSession(sessionName: "echo", preferPaged: true)
            let deadline = Task { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { terminal.close() } }
            defer { deadline.cancel(); terminal.close() }
            let payload = Data("direct-terminal".utf8)
            try await terminal.send(.binary(payload))
            #expect(try await terminal.receive() == .binary(payload))
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-20.12: When a direct SSH hostname resolves to IPv4 and IPv6, the application shall authenticate the successful connection without failed address attempts closing its authentication waiter.", .timeLimit(.minutes(1)))
    func hostnameFallbackKeepsWinningAuthentication() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "localhost", port: port)
            let control = try await client.makePaneControlClient()
            try await control.open()
            #expect(try await control.send(.equalize(target: "test-pane")) == .ok)
            control.close()
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-20.4: If a direct SSH host key is unpinned or a peer lacks trust or terminal control, then the application shall reject the connection.", .timeLimit(.minutes(1)))
    func rejectsWrongHostAndUnauthorizedPeers() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        for mode in 0..<3 {
            let key = Curve25519.Signing.PrivateKey()
            if mode != 1 { try f.store.add(f.peer(key: key, id: "peer-\(mode)", allowed: mode != 2)) }
            let fingerprint = mode == 0 ? try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0, count: 32)) : try f.fingerprint
            let client = try f.client(key: key, fingerprint: fingerprint)
            await #expect(throws: (any Error).self) { try await client.connect(host: "127.0.0.1", port: port) }
            await client.close()
        }
        await server.close()
    }

    @Test("@spec REMOTE-20.11: If direct SSH negotiation fails, then the application shall report the original connection error and retain it in the failed state even when the transport closes before the caller resumes.", .timeLimit(.minutes(1)))
    func negotiationFailureRemainsFailed() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let pinned = try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0, count: 32))
        let mismatch = PinnedHostKeyError.hostKeyMismatch(expected: pinned, offered: try f.fingerprint)
        let client = try f.client(fingerprint: pinned)
        await #expect(throws: mismatch) { try await client.connect(host: "127.0.0.1", port: port) }
        #expect(await client.state == .failed(reason: String(describing: mismatch)))
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-20.7: When a paired peer reconnects over direct SSH, the application shall authenticate a fresh session and prevent stale teardown from closing the replacement.", .timeLimit(.minutes(1)))
    func reconnectReplacesOnlySamePeer() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey))
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let old = try f.client(); let fresh = try f.client()
        do {
            try await old.connect(host: "127.0.0.1", port: port)
            for _ in 0..<100 where await f.registry.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
            try await fresh.connect(host: "127.0.0.1", port: port)
            for _ in 0..<100 where await old.state != .closed { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await old.state == .closed)
            await old.close()
            let control = try await fresh.makePaneControlClient()
            try await control.open()
            #expect(try await control.send(.equalize(target: "fresh")) == .ok)
            control.close()
            #expect(await f.registry.count == 1)
        } catch { await old.close(); await fresh.close(); await server.close(); throw error }
        await old.close(); await fresh.close(); await server.close()
    }

    @Test("@spec REMOTE-20.10: While a peer is authenticated over direct SSH, the application shall enforce its worktree management and port tunnel capabilities for each channel.", .timeLimit(.minutes(1)))
    func channelCapabilitiesAreEnforced() async throws {
        let f = Fixture(); defer { f.cleanup() }
        try f.store.add(f.peer(key: f.clientKey, managementAllowed: false))
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let client = try f.client()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            let management = try await client.makeWorktreeManagementClient()
            await #expect(throws: (any Error).self) { try await management.open() }
            management.close()
            await #expect(throws: (any Error).self) {
                _ = try await client.openTCPChannel(host: "127.0.0.1", port: port) { child in child.eventLoop.makeSucceededVoidFuture() }
            }
            let control = try await client.makePaneControlClient()
            try await control.open(); control.close()
        } catch { await client.close(); await server.close(); throw error }
        await client.close(); await server.close()
    }

    @Test("@spec REMOTE-20.5: While distinct paired peers use direct SSH, the application shall keep their connections independent and close revoked peers before rejecting fresh authentication.", .timeLimit(.minutes(1)))
    func concurrentPeersAndRevocation() async throws {
        let f = Fixture(); defer { f.cleanup() }
        let otherKey = Curve25519.Signing.PrivateKey()
        try f.store.add(f.peer(key: f.clientKey))
        try f.store.add(f.peer(key: otherKey, id: "other"))
        let server = f.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        let first = try f.client(); let other = try f.client(key: otherKey)
        do {
            try await first.connect(host: "127.0.0.1", port: port)
            try await other.connect(host: "127.0.0.1", port: port)
            // Auth registration is asynchronous; wait for both registry entries.
            for _ in 0..<100 where await f.registry.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await f.registry.count == 2)
            try f.store.remove(id: .init(value: "client"))
            await f.registry.revoke(deviceID: .init(value: "client"))
            for _ in 0..<100 where await first.state == .connected { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await first.state.isTerminal)
            let control = try await other.makePaneControlClient()
            try await control.open(); control.close()
            let retry = try f.client()
            await #expect(throws: (any Error).self) { try await retry.connect(host: "127.0.0.1", port: port) }
            await retry.close()
        } catch { await first.close(); await other.close(); await server.close(); throw error }
        await first.close(); await other.close(); await server.close()
    }
}

private extension TerminalSessionClient {
    func expectOutput(_ expected: String, ownership: ((DisplayOwnershipSnapshot) -> Bool)? = nil) async throws {
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            self.close()
        }
        defer { deadline.cancel() }
        var bytes = Data()
        var matched = ownership == nil
        let target = Data(expected.utf8)
        while bytes.count < target.count || !matched {
            switch try await receive() {
            case .binary(let data):
                bytes.append(data)
                try #require(target.starts(with: bytes))
            case .paged, .rawPaged:
                throw CocoaError(.coderInvalidValue)
            case .text(let text):
                if case .ownership(let snapshot) = try? WebControlEnvelope.parse(Data(text.utf8)) {
                    if ownership?(snapshot) == true { matched = true }
                }
            }
        }
        #expect(bytes == target)
    }
}

@MainActor
private final class ContinuityTerminal: HostTerminalDriver {
    private(set) var starts: [String] = []
    private(set) var inputs = Data()
    private var live: Set<String> = []
    private var history = Data()
    private var viewers: [UUID: AsyncStream<Data>.Continuation] = [:]

    func sessions() async throws -> Set<String> { live }
    func start(_ configuration: ZmxSpawnConfiguration) async throws {
        starts.append(configuration.sessionName)
        live.insert(configuration.sessionName)
    }
    func kill(_ session: String) async throws { live.remove(session) }
    func show(_ session: String, lines: Int) async throws -> String { String(decoding: history, as: UTF8.self) }
    func send(_ text: String, to session: String) async throws { record(Data(text.utf8)) }
    func detachAll() {
        for viewer in viewers.values { viewer.finish() }
        viewers.removeAll()
    }

    func attach(_ session: String) throws -> any GrafttyKit.TerminalByteStream {
        try #require(live == [session])
        let id = UUID()
        let (stream, sink) = AsyncStream<Data>.makeStream()
        if !history.isEmpty { sink.yield(history) }
        viewers[id] = sink
        return Viewer(inboundBytes: stream, host: self, id: id)
    }

    func waitForDetach() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !viewers.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(viewers.isEmpty)
    }

    func emit(_ data: Data) {
        #expect(live.count == 1)
        history.append(data)
        for viewer in viewers.values { viewer.yield(data) }
    }

    private func record(_ data: Data) {
        inputs.append(data)
        emit(data)
    }

    private func detach(_ id: UUID) { viewers.removeValue(forKey: id)?.finish() }

    private struct Viewer: GrafttyKit.TerminalByteStream {
        let inboundBytes: AsyncStream<Data>
        let host: ContinuityTerminal
        let id: UUID
        func send(_ bytes: Data) async throws { Issue.record("Input bypassed the SSH owner gate") }
        func sendOwnerInput(_ bytes: Data) async throws { await host.record(bytes) }
        func close() async { await host.detach(id) }
    }
}

private struct SSHHostTestPipes {
    let toHost = Pipe()
    let toClient = Pipe()
    func closeHostHandles() {
        try? toHost.fileHandleForReading.close()
        try? toClient.fileHandleForWriting.close()
    }
    func closeClientHandles() {
        try? toClient.fileHandleForReading.close()
        try? toHost.fileHandleForWriting.close()
    }
    func close() { closeHostHandles(); closeClientHandles() }
}

private final class DirectEchoTerminalStream: GrafttyKit.TerminalByteStream, Sendable {
    let inboundBytes: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    init() {
        let stream = AsyncStream<Data>.makeStream()
        inboundBytes = stream.stream; continuation = stream.continuation
    }
    func send(_ bytes: Data) async throws { continuation.yield(bytes) }
    func close() async { continuation.finish() }
}

#if canImport(Network)
private func forwardReceive(_ socket: NWConnection, count: Int) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
        socket.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
            if let error { continuation.resume(throwing: error) }
            else { continuation.resume(returning: data ?? Data()) }
        }
    }
}

private final class ForwardEchoServer: @unchecked Sendable {
    let listener: NWListener
    let queue = DispatchQueue(label: "forward-test-echo")
    private var sockets: [NWConnection] = []
    private let response: Data?
    private let waitsForRequest: Bool
    init(response: Data? = nil, waitsForRequest: Bool = true) throws {
        self.response = response
        self.waitsForRequest = waitsForRequest
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
                if case .ready = state, let port = listener.port {
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: port.rawValue)
                } else if case .failed(let error) = state {
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                }
            }
            listener.newConnectionHandler = { [self] socket in
                sockets.append(socket)
                socket.start(queue: queue)
                if !waitsForRequest {
                    socket.send(content: response, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in socket.cancel() })
                    return
                }
                socket.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    guard let data, !data.isEmpty else { socket.cancel(); return }
                    if let response = self.response {
                        socket.send(content: response, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in })
                    } else {
                        socket.send(content: data, completion: .contentProcessed { _ in })
                    }
                }
            }
            listener.start(queue: queue)
        }
    }
    func stop() {
        queue.async { [self] in
            listener.newConnectionHandler = nil
            listener.stateUpdateHandler = nil
            listener.cancel()
            sockets.forEach { $0.cancel() }
            sockets.removeAll()
        }
    }
}
#endif

private final class ReconnectingMCPProvider: HostProvider, @unchecked Sendable {
    let identifier = "fixture"
    let plan: HostProviderConnection
    private let lock = NSLock()
    private var revoked = false
    private var count = 0
    var attempts: Int { lock.withLock { count } }
    init(plan: HostProviderConnection) { self.plan = plan }
    func revoke() { lock.withLock { revoked = true } }
    func prepareConnection(operationID: UUID, parent: LinuxHostTrustRequest) async throws -> HostProviderConnection {
        lock.withLock { count += 1 }
        try authorize(plan, parent: parent)
        return plan
    }
    func authorize(_ connection: HostProviderConnection, parent: LinuxHostTrustRequest) throws {
        guard lock.withLock({ !revoked }) else { throw HostProviderConnectionError.authorization }
    }
}

#if os(macOS)
extension DirectSSHLoopbackTests {
    private static var hasHybridCrypto: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    @Test("OpenSSH verifies the Graftty host signature and decrypts its userauth response",
          .enabled(if: hasHybridCrypto), .timeLimit(.minutes(1)))
    func openSSHClientToGrafttyHost() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let server = fixture.server()
        let port = try await server.start(host: "127.0.0.1", port: 0)
        do {
            try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
            let knownHosts = fixture.directory.appendingPathComponent("known_hosts")
            let key = NIOSSHPrivateKey(ed25519Key: fixture.hostKey).publicKey
            try "[127.0.0.1]:\(port) \(String(openSSHPublicKey: key))\n".write(to: knownHosts, atomically: true, encoding: .utf8)
            // Repeated exchanges exercise independent random shared secrets.
            for _ in 0..<8 {
                let output = try await CLIRunner().capture(command: "/usr/bin/ssh", args: [
                    "-F", "/dev/null", "-vT", "-p", String(port), "-o", "KexAlgorithms=mlkem768x25519-sha256",
                    "-o", "StrictHostKeyChecking=yes", "-o", "GlobalKnownHostsFile=/dev/null",
                    "-o", "UserKnownHostsFile=\(knownHosts.path)", "-o", "BatchMode=yes",
                    "-o", "IdentityAgent=none", "-o", "IdentityFile=none", "-o", "PreferredAuthentications=none",
                    "graftty@127.0.0.1",
                ], at: fixture.directory.path, timeout: .seconds(5))
                // No user key is offered. This rejection is encrypted with the negotiated keys.
                try #require(output.stderr.contains("Permission denied (publickey)"), "\(output.stderr)")
            }
        } catch {
            await server.close()
            throw error
        }
        await server.close()
    }

    @Test("@spec REMOTE-8.6: When a paired connection starts with a classical SSH key exchange, the application shall keep the connection available and identify the classical exchange in its host list.",
          .timeLimit(.minutes(1)), arguments: ["curve25519-sha256", "mlkem768x25519-sha256"])
    func grafttyClientToOpenSSHHost(algorithm: String) async throws {
        let classical = algorithm == "curve25519-sha256"
        if !classical && !Self.hasHybridCrypto { return }
        let f = Fixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: true)
        let hostKey = f.directory.appendingPathComponent("host")
        _ = try await CLIRunner().run(command: "/usr/bin/ssh-keygen", args: [
            "-q", "-t", "ed25519", "-N", "", "-f", hostKey.path,
        ], at: f.directory.path, timeout: .seconds(5))
        let hostLine = try String(contentsOf: hostKey.appendingPathExtension("pub"), encoding: .utf8)
        let fingerprint = try PinnedHostKeyAuthDelegate.fingerprint(of: NIOSSHPublicKey(openSSHPublicKey: hostLine))
        let authorized = f.directory.appendingPathComponent("authorized_keys")
        let clientPublicKey = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: f.clientKey).publicKey)
        try "from=\"127.0.0.1\" \(clientPublicKey)\n".write(to: authorized, atomically: true, encoding: .utf8)

        let config = f.directory.appendingPathComponent("sshd_config")
        try """
        HostKey "\(hostKey.path)"
        AuthorizedKeysFile "\(authorized.path)"
        KexAlgorithms \(algorithm)
        StrictModes no
        UsePAM no
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        LoginGraceTime 10

        """.write(to: config, atomically: true, encoding: .utf8)

        for _ in 0..<(classical ? 1 : 8) {
            // macOS sshd needs the peer's IP to create its audit session after authentication.
            // Bind port zero and pass the accepted socket to inetd-mode sshd in this process group.
            let process = try DuplexSubprocess(command: "/usr/bin/python3", arguments: ["-c", """
                import os, socket, sys
                with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
                    listener.bind(("127.0.0.1", 0))
                    listener.listen(1)
                    listener.settimeout(10)
                    print(listener.getsockname()[1], flush=True)
                    connection, _ = listener.accept()
                with connection:
                    os.dup2(connection.fileno(), 0)
                    os.dup2(connection.fileno(), 1)
                os.execv("/usr/sbin/sshd", ["/usr/sbin/sshd", "-i", "-e", "-f", sys.argv[1]])
                """, config.path])
            let client = DirectSSHHostConnection(clientKey: f.clientKey, expectedHostFingerprint: fingerprint, username: NSUserName())
            do {
                var lines = process.output.bytes.lines.makeAsyncIterator()
                let portLine = try await lines.next()
                let port = try #require(portLine.flatMap(Int.init), "Missing loopback port: \(process.diagnostics)")
                try await client.connect(host: "127.0.0.1", port: port)
            } catch {
                Issue.record(error, "sshd reported \(process.diagnostics)")
                await process.stop()
                return
            }
            #expect(client.initialKeyExchangeAlgorithm == algorithm)
            #expect(client.classicalKeyExchangeNotice == (classical ? "Classical SSH key exchange" : nil))
            await client.close()
            await process.stop()
        }
    }
}
#endif
