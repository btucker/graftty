#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import Testing
@testable import GrafttyRunner

@Suite(.serialized) @MainActor
struct HostServiceTests {
    private struct Fixture {
        let root: URL
        let repository: URL
        var configuration: HostConfiguration

        init() throws {
            let path = "/tmp/gs-" + UUID().uuidString
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            root = URL(fileURLWithPath: CanonicalPath.canonicalize(path), isDirectory: true)
            repository = root.appendingPathComponent("repo", isDirectory: true)
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            git.arguments = ["git", "init", "--initial-branch=main", repository.path]
            git.standardOutput = FileHandle.nullDevice
            git.standardError = FileHandle.nullDevice
            try git.run(); git.waitUntilExit()
            guard git.terminationStatus == 0 else { throw HostRuntimeError.invalid("fixture Git initialization failed") }
            configuration = HostConfiguration(httpPort: 0, sshPort: 0,
                stateDirectory: root.appendingPathComponent("state"),
                runtimeDirectory: root.appendingPathComponent("run"),
                zmxExecutable: URL(fileURLWithPath: "/bin/true"))
            try configuration.prepareDirectories()
            try AppState(repos: [RepoEntry(path: repository.path, displayName: "fixture",
                worktrees: [WorktreeEntry(path: repository.path, branch: "main")])])
                .save(to: configuration.stateDirectory)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    @Test("@spec REMOTE-29.2: While a managed Spot host runs, the host service shall monitor interruption notices independently of agent turns and initiate evacuation using the reported deadline.", .timeLimit(.minutes(1)))
    func interruptionMonitorStartsDrainWithoutAnAgent() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let notice = HostInterruptionNotice(provider: "test-cloud", eventID: "preemption", action: .terminate,
            deadline: Date().addingTimeInterval(120))
        let source = TestInterruptionSource(notice: notice)
        let service = try HostService(configuration: fixture.configuration,
            interruptionSource: source, interruptionPollInterval: .milliseconds(5))
        do {
            _ = try await service.start()
            var observed: HostDrainRecord?
            for _ in 0..<100 {
                if case .status(let status) = try await HostAdministrationServer.request(.status, configuration: fixture.configuration),
                   let drain = status.drain {
                    #expect(status.interruptionObservedAt != nil)
                    #expect(status.interruptionError == nil)
                    observed = drain; break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let drain = try #require(observed)
            #expect(drain.notice == notice)
            #expect(drain.deadline == notice.deadline)
            #expect(drain.placements.isEmpty)
            await service.stop()
            let polls = await source.polls
            try await Task.sleep(for: .milliseconds(20))
            #expect(await source.polls == polls)
        } catch { await service.stop(); throw error }
    }

    @Test("@spec PORTS-5.32: When Linux setup enrolls a Mac, the application shall permit loopback port forwarding while preserving an existing explicit tunnel denial.")
    func setupAllowsLoopbackForwarding() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let request = LinuxHostTrustRequest(deviceID: "ports-client", displayName: "Mac", publicKey: key.base64EncodedString())
        try HostService.trust(request, publicKeyData: key, configuration: fixture.configuration)
        let store = TrustedPeerStore(directory: fixture.configuration.identityDirectory)
        var peer = try #require(try store.get(id: RemoteDeviceID(value: request.deviceID)))
        #expect(peer.capabilities.portTunnel == .allowedLoopback)
        peer.capabilities.portTunnel = .disabled
        peer.capabilities.terminalControl = .disabled
        try store.update(peer)
        try HostService.trust(request, publicKeyData: key, configuration: fixture.configuration)
        let preserved = try #require(try store.get(id: peer.id))
        #expect(preserved.capabilities.portTunnel == .disabled)
        #expect(preserved.capabilities.terminalControl == .disabled)
    }

    @Test("@spec REMOTE-22.15: When the headless host service starts its direct SSH listener, the application shall immediately serve authenticated team roster requests through the configured runtime handler.", .timeLimit(.minutes(1)))
    func runtimeTeamHandlerIsActiveAtStartup() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let service = try HostService(configuration: fixture.configuration)
        let clientKey = Curve25519.Signing.PrivateKey()
        try HostService.trust(LinuxHostTrustRequest(deviceID: "test-client", displayName: "Test Mac",
            publicKey: clientKey.publicKey.rawRepresentation.base64EncodedString()),
            publicKeyData: clientKey.publicKey.rawRepresentation, configuration: fixture.configuration)
        let identity = try HostService.identity(configuration: fixture.configuration)
        let hostKey = try RemoteIdentityPublicKey(rawRepresentation: #require(Data(base64Encoded: identity.publicKey)))
        let client = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: RemoteIdentityFingerprint(of: hostKey))
        do {
            let port = try await service.start()
            guard case .status(let status) = try await HostAdministrationServer.request(.status, configuration: fixture.configuration) else {
                throw HostRuntimeError.invalid("missing live host status")
            }
            #expect(status.running)
            #expect(status.repositoryCount == 1)
            try await client.connect(host: "127.0.0.1", port: port)
            let team = try await client.makeTeamClient(handler: { $0 }, onClose: {})
            defer { team.close() }
            try await team.open()
            let bytes = try await team.send(JSONEncoder().encode(RemoteTeamRequest.list))
            let response = try JSONDecoder().decode(RemoteTeamResponse.self, from: bytes)
            guard case .members(let members) = response else { throw HostRuntimeError.invalid("unexpected team response: \(response)") }
            #expect(members.count == 1)
            #expect(members.first?.worktreePath == fixture.repository.path)
            #expect(members.first?.branch == "main")
        } catch {
            await client.close(); await service.stop()
            throw error
        }
        await client.close(); await service.stop()
    }

    @Test("@spec TEAM-14.39: When an agent requests an unscoped roster on a headless runner, the application shall include local members and discover connected Macs' members over the team channels those Macs opened.", .timeLimit(.minutes(1)))
    func runnerDiscoversMacRosterThroughIncomingConnection() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let service = try HostService(configuration: fixture.configuration)
        let clientKey = Curve25519.Signing.PrivateKey()
        let device = RemoteDeviceID(value: "test-mac")
        let macProject = "/projects/testing"
        let macWorktree = macProject + "/.worktrees/foo#bar"
        let agentID = "codex-123456abcdef"
        let remote = TeamListMember(name: "testing/foo", branch: "foo", worktreePath: macWorktree,
            isMainWorktree: false, isRunning: true,
            agents: [.init(id: agentID, address: macWorktree + "#" + agentID, runtime: .codex,
                           displayName: "Tester", isReachable: true, paneSessionName: nil)],
            projectPath: macProject, projectName: "testing")
        let publicKey = clientKey.publicKey.rawRepresentation
        try HostService.trust(.init(deviceID: device.value, displayName: "Test Mac", publicKey: publicKey.base64EncodedString()),
            publicKeyData: publicKey, configuration: fixture.configuration)
        let identity = try HostService.identity(configuration: fixture.configuration)
        let hostKey = try RemoteIdentityPublicKey(rawRepresentation: #require(Data(base64Encoded: identity.publicKey)))
        let client = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: RemoteIdentityFingerprint(of: hostKey))
        do {
            let port = try await service.start()
            let list = NotificationMessage.teamList(callerWorktree: fixture.repository.path)
            let local = try await roster(list, fixture: fixture)
            #expect(local.members.map(\.worktreePath) == [fixture.repository.path])
            try await client.connect(host: "127.0.0.1", port: port)
            let team = try await client.makeTeamClient(handler: { bytes in
                #expect((try? JSONDecoder().decode(RemoteTeamRequest.self, from: bytes)) == .list)
                return (try? JSONEncoder().encode(RemoteTeamResponse.members([remote]))) ?? Data()
            }, onClose: {})
            defer { team.close() }
            try await team.open()
            // A reply to the runner's roster confirms the server registered the
            // channel before the CLI requests members in the reverse direction.
            let request = try JSONEncoder().encode(RemoteTeamRequest.list)
            let response = try await team.send(request)
            guard case .members(let members) = try JSONDecoder().decode(RemoteTeamResponse.self, from: response) else {
                throw HostRuntimeError.invalid("Expected the runner's local roster")
            }
            #expect(members.map(\.worktreePath) == [fixture.repository.path])
            for command in [list, .teamMembers(callerWorktree: fixture.repository.path, worktree: nil, repo: nil)] {
                let result = try await roster(command, fixture: fixture)
                #expect(result.team == local.team)
                #expect(result.members.count == 2)
                #expect(result.members.first == local.members.first)
                let member = try #require(result.members.first { $0.name == "Test Mac/testing/foo" })
                #expect(member.projectName == remote.projectName)
                #expect(member.worktreePath == (try RemoteTeamAddress(deviceID: device, worktreePath: macWorktree).rawValue))
                #expect(member.projectPath == (try RemoteTeamAddress(deviceID: device, worktreePath: macProject).rawValue))
                let agent = try #require(member.agents.first)
                #expect(agent.address == (try RemoteTeamAddress(deviceID: device, worktreePath: macWorktree, suffix: agentID).rawValue))
                #expect(agent.isReachable)
            }
            let scoped = try await roster(.teamMembers(callerWorktree: nil, worktree: nil, repo: fixture.repository.path),
                                          fixture: fixture)
            #expect(scoped.members == local.members)
            await client.close()
            let disconnected = try await roster(list, fixture: fixture)
            #expect(disconnected.members == local.members)
        } catch {
            await client.close(); await service.stop()
            throw error
        }
        await service.stop()
    }

    private func roster(_ request: NotificationMessage, fixture: Fixture) async throws -> TeamListDocument {
        let reply = try await socketRequest(request, fixture: fixture)
        guard case .teamList(let team, let members) = reply else {
            throw HostRuntimeError.invalid("Expected a roster, received \(reply)")
        }
        return TeamListDocument(team: team, members: members)
    }

    @Test("@spec REMOTE-30.29: When the worker receives an MCP bridge request on its shared control socket, it shall reject it and reserve MCP forwarding for profile sockets.")
    func sharedSocketRejectsBridge() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let service = try HostService(configuration: fixture.configuration)
        _ = try await service.start()
        do {
            let key = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32))
            let peer = RemoteMacConnectionSummary.ID(deviceID: .init(value: "fixture"), fingerprint: RemoteIdentityFingerprint(of: key))
            let reply = try await socketRequest(.mcpBridge(.init(parent: peer, request: .close(sessionID: UUID()))), fixture: fixture)
            guard case .error = reply else { throw HostRuntimeError.invalid("Shared socket dispatched an MCP request") }
        } catch { await service.stop(); throw error }
        await service.stop()
    }

    private func socketRequest(_ request: NotificationMessage, fixture: Fixture) async throws -> ResponseMessage {
        let path = fixture.configuration.socketPath
        return try await Task.detached {
            let fd = socket(AF_UNIX, GrafttyPOSIX.streamSocket, 0)
            try #require(fd >= 0)
            defer { close(fd) }
            try #require(GrafttyPOSIX.configureNoSigPipe(fd) == 0)
            var timeout = timeval(tv_sec: 7, tv_usec: 0)
            try #require(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            try #require(path.utf8.count < MemoryLayout.size(ofValue: address.sun_path))
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    GrafttyPOSIX.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            try #require(connected == 0)
            let payload = try JSONEncoder().encode(request)
            try SocketIO.writeAll(fd: fd, string: String(decoding: payload, as: UTF8.self) + "\n")
            try #require(GrafttyPOSIX.shutdown(fd, Int32(SHUT_WR)) == 0)
            return try SocketResponseDecoder.decode(SocketIO.readAll(fd: fd, cap: 1_048_576)).get()
        }.value
    }

    @Test("@spec REMOTE-22.16: If the headless SSH listener cannot bind, then the application shall keep its readiness administration socket unavailable and clean up local control sockets.", .timeLimit(.minutes(1)))
    func failedListenerDoesNotPublishReadiness() async throws {
        let occupyingFixture = try Fixture()
        var failedFixture = try Fixture()
        defer { occupyingFixture.cleanup(); failedFixture.cleanup() }
        let occupying = try HostService(configuration: occupyingFixture.configuration)
        do {
            failedFixture.configuration.sshPort = try await occupying.start()
            let replacement = try HostService(configuration: failedFixture.configuration)
            let adminPath = HostAdministrationServer.socketPath(configuration: failedFixture.configuration)
            let observer = Task { @MainActor in
                while !Task.isCancelled {
                    if FileManager.default.fileExists(atPath: adminPath) { return true }
                    await Task.yield()
                }
                return false
            }
            await #expect(throws: (any Error).self) { try await replacement.start() }
            observer.cancel()
            #expect(await observer.value == false)
            #expect(!FileManager.default.fileExists(atPath: adminPath))
            #expect(!FileManager.default.fileExists(atPath: failedFixture.configuration.socketPath))
            await replacement.stop()
        } catch {
            await occupying.stop()
            throw error
        }
        await occupying.stop()
    }
}

private actor TestInterruptionSource: HostInterruptionSource {
    let notice: HostInterruptionNotice
    var polls = 0
    init(notice: HostInterruptionNotice) { self.notice = notice }
    func poll() async throws -> HostInterruptionNotice? {
        polls += 1
        return polls == 1 ? nil : notice
    }
}
