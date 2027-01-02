import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers
import Testing
@testable import GrafttyKit

struct WorktreePageAccessStoreTests {
    /// One worktree whose servers can start, stop, restart or be replaced.
    private final class Host: Sendable {
        struct State {
            var servers: [ListeningServer] = []
            var worktreeID: UUID? = UUID()
            var questions = 0
            var answer: Bool? = true
            var path = "/project"
            var exactListeners: Set<Int32> = []
            var finds = 0
            var walks = 0
            var holdsNextWalk = false
            var heldWalk: CheckedContinuation<Void, Never>?
        }
        let state: NIOLockedValueBox<State>
        let store: WorktreePageAccessStore
        let chromePorts = ChromeDebugPortRegistry()
        let peer: TrustedPeer
        let start = Date(timeIntervalSince1970: 1_000_000)

        init(_ permission: PairedDeviceCapabilities.PortTunnel = .allowedLoopback, servers: [ListeningServer] = [server(3000)]) throws {
            let state = NIOLockedValueBox(State(servers: servers))
            self.state = state
            peer = try Self.peer(permission)
            store = WorktreePageAccessStore(servers: .init(
                read: { binding in state.withLockedValue { state in
                    let server = state.servers.first { $0.binding.pid == binding.pid && $0.binding.port == binding.port }
                    return server.map { .init(binding: binding, startTime: $0.startTime, arguments: $0.arguments, folder: $0.folder) }
                } },
                isListening: { known in state.withLockedValue { $0.servers.contains { $0.isSameProcess(as: known) && $0.binding.port == known.binding.port } } },
                everyListener: {
                    let (found, holds) = state.withLockedValue { state in
                        state.walks += 1
                        defer { state.holdsNextWalk = false }
                        return (state.exactListeners, state.holdsNextWalk)
                    }
                    if holds { await withCheckedContinuation { held in state.withLockedValue { $0.heldWalk = held } } }
                    return found.map { .init(processName: "test", pid: $0, address: "127.0.0.1", port: 3000, isIPv6: false) }
                }),
                protectedPorts: chromePorts)
        }

        static func peer(_ permission: PairedDeviceCapabilities.PortTunnel = .allowedLoopback, id: String = "phone", key: UInt8 = 1) throws -> TrustedPeer {
            var capabilities = PairedDeviceCapabilities.defaultsAfterPairing
            capabilities.portTunnel = permission
            return TrustedPeer(id: RemoteDeviceID(value: id), kind: .iphone,
                               publicKey: try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: key, count: 32)),
                               displayName: id, capabilities: capabilities, pairedAt: .now, lastSeenAt: nil)
        }

        static func server(_ port: UInt16, pid: Int32 = 10, host: String = "127.0.0.1", scope: BindScope = .loopback,
                           arguments: [String] = ["node", "board.js"]) -> ListeningServer {
            .init(binding: .init(port: port, scope: scope, processName: "node", pid: pid, host: host),
                  startTime: Int64(pid), arguments: arguments, folder: "/project")
        }

        func run(_ servers: ListeningServer...) { state.withLockedValue { $0.servers = servers } }
        var questions: Int { state.withLockedValue { $0.questions } }

        var listeners: WorktreeListeners {
            WorktreeListeners(find: { [state] path in
                state.withLockedValue { state in
                    state.finds += 1
                    guard path == state.path, let id = state.worktreeID else { return nil }
                    return .init(worktreeID: id, bindings: state.servers.map(\.binding))
                }
            }, confirmNetworkServer: { [state] _, _ in
                state.withLockedValue { $0.questions += 1; return $0.answer }
            })
        }

        func open(_ port: UInt16 = 3000, host: String = "localhost", reusing: UUID? = nil, after seconds: TimeInterval = 0) async throws -> UUID {
            try await store.open(worktree: state.withLockedValue { $0.path }, port: port, host: host, reusing: reusing, by: peer,
                                 listeners: listeners, now: start.addingTimeInterval(seconds)).get().id
        }

        func connect(_ access: UUID, _ port: UInt16 = 3000, host: String = "localhost", by other: TrustedPeer? = nil,
                     after seconds: TimeInterval = 0) async -> Result<WorktreePageAccessStore.Connection, PageRefusal> {
            await store.connect(access: access, port: port, host: host, by: other ?? peer, listeners: listeners,
                                now: start.addingTimeInterval(seconds))
        }

        func refusal(_ access: UUID, _ port: UInt16 = 3000, host: String = "localhost", by other: TrustedPeer? = nil,
                     after seconds: TimeInterval = 0) async -> PageRefusal? {
            if case .failure(let refusal) = await connect(access, port, host: host, by: other, after: seconds) { return refusal }
            return nil
        }

        /// The answer arrives on another task.
        func settles(_ access: UUID, _ port: UInt16 = 3000, to expected: PageRefusal?) async -> Bool {
            for _ in 0..<500 {
                if await refusal(access, port) == expected { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }
    }

    @Test("@spec PORTS-5.124: While a device has access to a worktree's page, the host shall connect it to any port that the worktree's own programs listen on, including a port that started later, and to no other port.")
    func coversOnlyTheWorktree() async throws {
        let host = try Host()
        let page = try await host.open()
        #expect(await host.refusal(page) == nil)
        #expect(await host.refusal(page, 3001) == .outsideWorktree)
        host.run(Host.server(3000), Host.server(3001, pid: 11))
        #expect(await host.refusal(page, 3001) == nil)
        #expect(await host.refusal(page, 5432) == .outsideWorktree)
        #expect(await host.refusal(page, host: "192.0.2.1") == .outsideWorktree)
    }

    @Test("@spec PORTS-5.125: When a page connects, the host shall check the worktree and its server again and dial the address it found, whatever the device asked for.")
    func dialsWhatItFound() async throws {
        let host = try Host(servers: [Host.server(3000, host: "::1")])
        let page = try await host.open()
        #expect(try await host.connect(page, host: "app.localhost").get().destination == BrowserDestination(host: "::1", port: 3000))
        #expect(await host.refusal(page, host: "127.0.0.1") == .outsideWorktree)
        host.run()
        #expect(await host.refusal(page) == .stopped)
    }

    @Test("@spec PORTS-5.126: If a different server of the worktree took over a port that the page used, then the host shall refuse the connection until the user opens it again.")
    func replacedServerNeedsTheUser() async throws {
        let host = try Host()
        let page = try await host.open()
        host.run(Host.server(3000, pid: 11))
        #expect(await host.refusal(page) == nil, "a restart is the same server")
        host.run(Host.server(3000, pid: 12, arguments: ["node", "other.js"]))
        #expect(await host.refusal(page) == .differentServer)
        #expect(try await host.open(reusing: page) == page)
        #expect(await host.refusal(page) == nil)
    }

    @Test("@spec PORTS-5.127: If a server also accepts connections from the network, then the host shall follow the device's port permission, and with Ask through host shall ask once for each page.")
    func networkServersFollowThePermission() async throws {
        let servers = [Host.server(3000, scope: .lan), Host.server(3001, pid: 11, scope: .lan)]
        let host = try Host(.askEachTime, servers: servers)
        let page = try await host.open()
        #expect(await host.settles(page, to: nil))
        #expect(await host.refusal(page, 3001) == nil)
        #expect(host.questions == 1)

        let allowed = try Host(.allowedLoopback, servers: servers)
        #expect(await allowed.refusal(try await allowed.open()) == nil)
        #expect(allowed.questions == 0)
    }

    @Test func refusedNetworkServerStaysRefusedUntilTheUserOpensItAgain() async throws {
        let host = try Host(.askEachTime, servers: [Host.server(3000, scope: .lan)])
        host.state.withLockedValue { $0.answer = false }
        let page = try await host.open()
        #expect(await host.settles(page, to: .declined))
        for _ in 0..<20 { #expect(await host.refusal(page) == .declined) }
        #expect(host.questions == 1)
        host.state.withLockedValue { $0.answer = true }
        #expect(try await host.open(reusing: page) == page)
        #expect(await host.settles(page, to: nil))
        #expect(host.questions == 2)
    }

    @Test(arguments: [Ending.close, .unpair, .removal])
    func endedPageWithdrawsItsQuestion(ending: Ending) async throws {
        let host = try Host(.askEachTime, servers: [Host.server(3000, scope: .lan)])
        let (asked, ask) = AsyncStream<Void>.makeStream()
        let (withdrawn, finish) = AsyncStream<Bool>.makeStream()
        var listeners = host.listeners
        listeners.confirmNetworkServer = { _, _ in
            ask.yield()
            try? await Task.sleep(for: .seconds(5))
            finish.yield(Task.isCancelled)
            return true
        }
        let page = try await host.store.open(worktree: "/project", port: 3000, host: "localhost", reusing: nil, by: host.peer,
                                             listeners: listeners, now: host.start).get()
        _ = await asked.first { _ in true }
        switch ending {
        case .close, .pause: host.store.close(page.id, by: host.peer.id)
        case .unpair: host.store.revoke(host.peer.id)
        case .removal: host.store.removeWorktree("/project")
        }
        #expect(await withdrawn.first { _ in true } == true)
    }

    /// Listening on a network address in addition to localhost must not look like a localhost server.
    @Test func serverOnSeveralAddressesCountsAsNetworkServer() async throws {
        let host = try Host(.askEachTime, servers: [Host.server(3000), Host.server(3000, host: "192.0.2.1", scope: .lan)])
        let page = try await host.open()
        #expect(await host.settles(page, to: nil))
        #expect(host.questions == 1)
    }

    enum Ending: CaseIterable { case close, unpair, removal, pause }

    @Test("@spec PORTS-5.128: When a page closes, its device is unpaired, its port permission changes, its worktree is removed or 24 hours pass without use, the host shall end the page's access and close its open connections.",
          arguments: Ending.allCases)
    func accessEnds(ending: Ending) async throws {
        let host = try Host()
        let page = try await host.open()
        let other = try await host.open()
        let closed = NIOLockedValueBox(0)
        var later: TimeInterval = 0
        if ending != .pause {
            let connection = try await host.connect(page).get()
            #expect(await host.store.attach(connection, now: host.start) { closed.withLockedValue { $0 += 1 } } != nil)
        }
        switch ending {
        case .close:
            host.store.close(page, by: RemoteDeviceID(value: "other"))
            #expect(await host.refusal(page) == nil, "another device must not close it")
            host.store.close(page, by: host.peer.id)
            #expect(await host.refusal(other) == nil, "another page stays open")
        case .unpair: host.store.revoke(host.peer.id)
        case .removal: host.store.removeWorktree("/project")
        case .pause:
            #expect(await host.refusal(page, after: 24 * 3600 - 60) == nil)
            later = 2 * 24 * 3600
        }
        #expect(await host.refusal(page, after: later) == .ended)
        #expect(closed.withLockedValue { $0 } == (ending == .pause ? 0 : 1))
    }

    @Test("@spec PORTS-5.149: While a page has an open connection to its worktree's server, the host shall keep the page's access.")
    func openConnectionIsUse() async throws {
        let host = try Host()
        let page = try await host.open()
        let connection = try await host.connect(page).get()
        let open = try #require(await host.store.attach(connection, now: host.start) {})
        #expect(await host.refusal(page, after: 30 * 3600) == nil)
        host.store.detach(open, from: connection, now: host.start.addingTimeInterval(60 * 3600))
        #expect(await host.refusal(page, after: 83 * 3600) == nil)
        #expect(await host.refusal(page, after: 108 * 3600) == .ended)
    }

    @Test func anotherProgramThatTakesThePortGetsNoConnection() async throws {
        let host = try Host()
        let page = try await host.open()
        let connection = try await host.connect(page).get()
        host.run(Host.server(3000, pid: 99))
        #expect(await host.store.attach(connection, now: host.start) {} == nil)
    }

    @Test func accessThatEndsDuringTheLastCheckAdmitsNothing() async throws {
        let host = try Host()
        let connection = try await host.connect(try await host.open()).get()
        host.store.revoke(host.peer.id)
        #expect(await host.store.attach(connection, now: host.start) {} == nil)
    }

    @Test func accessBelongsToOneDeviceAndKey() async throws {
        let host = try Host()
        let page = try await host.open()
        #expect(await host.refusal(page, by: try Host.peer(id: "tablet")) == .ended)
        #expect(await host.refusal(page, by: try Host.peer(key: 2)) == .ended)
        #expect(await host.refusal(page, by: try Host.peer(.disabled)) == .disabled)
        #expect(await host.refusal(UUID()) == .ended)
    }

    @Test func worktreeCreatedAgainAtTheSamePathRefusesTheOldAccess() async throws {
        let host = try Host()
        let page = try await host.open()
        host.state.withLockedValue { $0.worktreeID = UUID() }
        #expect(await host.refusal(page) == .ended)
        #expect(try await host.open(reusing: page) != page)
    }

    @Test func openingThePageAgainFollowsAWorktreeThatMoved() async throws {
        let host = try Host()
        let page = try await host.open()
        host.state.withLockedValue { $0.path = "/moved" }
        #expect(await host.refusal(page) == .stopped)
        #expect(try await host.open(reusing: page) == page)
        #expect(await host.refusal(page) == nil)
        host.store.removeWorktree("/moved")
        #expect(await host.refusal(page) == .ended)
    }

    /// Node and Python listen like this unless they are told otherwise. The scan then reports one IPv6 listener.
    @Test func serverOnEveryAddressAnswersIPv4() async throws {
        let host = try Host(servers: [Host.server(3000, host: "::1", scope: .lan)])
        let page = try await host.open(host: "127.0.0.1")
        #expect(try await host.connect(page, host: "127.0.0.1").get().destination == BrowserDestination(host: "::1", port: 3000))
        #expect(await host.refusal(page, host: "127.0.0.2") == .outsideWorktree)
    }

    @Test func outsideProgramOnTheSamePortGetsNoConnection() async throws {
        let everywhere = Host.server(3000, scope: .lan)
        let host = try Host(servers: [everywhere])
        let page = try await host.open()
        let connection = try await host.connect(page).get()
        host.state.withLockedValue { $0.exactListeners = [99] }
        #expect(await host.refusal(page) != nil)
        #expect(await host.store.attach(connection, now: host.start) {} == nil)
        host.run(everywhere, Host.server(3000, pid: 99))
        #expect(await host.refusal(page) == nil, "the worktree's own program may answer")
    }

    /// A walk visits every process of the computer.
    @Test(.timeLimit(.minutes(1))) func connectionsAtTheSameTimeShareAWalkThatStartedAfterThem() async throws {
        let host = try Host(servers: [Host.server(3000, scope: .lan)])
        let page = try await host.open()
        host.state.withLockedValue { $0.holdsNextWalk = true }
        let earlier = Task { await host.refusal(page) }
        while host.state.withLockedValue({ $0.heldWalk == nil }) { try await Task.sleep(for: .milliseconds(1)) }
        let finds = host.state.withLockedValue { state in
            state.exactListeners = [99]
            return state.finds
        }
        let waiting = (0..<40).map { _ in Task { await host.refusal(page) } }
        while host.state.withLockedValue({ $0.finds < finds + 40 }) { try await Task.sleep(for: .milliseconds(1)) }
        host.state.withLockedValue { $0.heldWalk }?.resume()
        #expect(await earlier.value == nil)
        for connection in waiting { #expect(await connection.value == .stopped) }
        #expect(host.state.withLockedValue { $0.walks } <= 6)
    }

    #if canImport(Darwin)
    @Test func findsTheProgramThatSharesAPortWithAServerOnEveryAddress() async throws {
        func listen(on address: String, port: UInt16) throws -> (socket: Int32, port: UInt16) {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            var yes: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var name = sockaddr_in()
            name.sin_family = sa_family_t(AF_INET)
            name.sin_port = port.bigEndian
            name.sin_addr.s_addr = inet_addr(address)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &name) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, length) == 0 && Darwin.listen(descriptor, 1) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            }
            try #require(result)
            return (descriptor, UInt16(bigEndian: name.sin_port))
        }
        let everywhere = try listen(on: "0.0.0.0", port: 0)
        defer { close(everywhere.socket) }
        func owners() async -> [pid_t] {
            await ListeningServerReader.live.everyListener().filter { $0.port == everywhere.port && $0.address == "127.0.0.1" }.map(\.pid)
        }
        #expect(await owners().isEmpty)
        let exact = try listen(on: "127.0.0.1", port: everywhere.port)
        defer { close(exact.socket) }
        #expect(await owners() == [getpid()])
    }
    #endif

    @Test func browserControlPortIsNotAWorktreePort() async throws {
        let host = try Host()
        let page = try await host.open()
        host.chromePorts.register(port: 3000, owner: UUID())
        #expect(await host.refusal(page) == .outsideWorktree)
    }

    @Test func approvalOfThePortDoesNotReplaceTheAccess() async throws {
        let host = try Host()
        let page = try await host.open()
        let approvals = BrowserTunnelApprovalStore.shared
        approvals.approve(deviceID: host.peer.id, port: 5432, until: .distantFuture, hostConfirmed: true)
        defer { approvals.revoke(deviceID: host.peer.id) }
        #expect(await host.refusal(page, 5432) == .outsideWorktree)
    }
}
