import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import Testing
@testable import GrafttyHostAgent
@testable import GrafttyKit

struct PageAccessTests {
    /// One port in a worktree, whose server can stop, restart or be replaced.
    private final class Worktree: Sendable {
        static let port: UInt16 = 3000
        let server = NIOLockedValueBox<ListeningServer?>(server(pid: 10))
        let acceptsNetwork = NIOLockedValueBox(false)
        /// What a scan that began earlier still reports.
        let earlierScan = NIOLockedValueBox<PortBinding?>(nil)
        let device = RemoteDeviceID(value: "phone")
        let box = AuthenticatedPeerBox()
        let approvals: BrowserTunnelApprovalStore
        let start = Date(timeIntervalSince1970: 1_000_000)

        init() throws {
            let server = server
            approvals = BrowserTunnelApprovalStore(servers: .init(
                read: { binding in server.withLockedValue { $0?.binding == binding ? $0 : nil } },
                isListening: { known in server.withLockedValue { $0?.isSameProcess(as: known) == true } }))
            box.peer = TrustedPeer(id: device, kind: .iphone,
                publicKey: try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32)),
                displayName: "phone", capabilities: .defaultsAfterPairing, pairedAt: .now, lastSeenAt: nil)
        }

        static func server(pid: Int32, arguments: [String] = ["node", "board.js"], folder: String? = "/project") -> ListeningServer {
            .init(binding: .init(port: port, scope: .loopback, processName: "node", pid: pid, host: "127.0.0.1"),
                  startTime: Int64(pid), arguments: arguments, folder: folder)
        }

        func send(_ request: RemoteOpenRequest, after seconds: TimeInterval = 0) async -> WorktreeManagementResponse {
            await box.manage(.openResource(worktreeID: "/project", request: request), using: answer, approvals: approvals,
                             now: start.addingTimeInterval(seconds))
        }

        func connects(after seconds: TimeInterval) async -> Bool {
            await approvals.access(by: box.peer!, host: "127.0.0.1", port: Int(Self.port),
                                   pageIsOpen: false, now: start.addingTimeInterval(seconds), resolve: answer) == .ok
        }

        func keep(after seconds: TimeInterval) async -> WorktreeManagementResponse {
            await send(.keepPort(Self.port, host: "127.0.0.1"), after: seconds)
        }

        @Sendable private func answer(_ request: WorktreeManagementRequest) async -> WorktreeManagementResponse {
            var bindings = (earlierScan.withLockedValue { $0 } ?? server.withLockedValue { $0?.binding }).map { [$0] } ?? []
            if acceptsNetwork.withLockedValue({ $0 }) {
                bindings += bindings.map { .init(port: $0.port, scope: .lan, processName: $0.processName, pid: $0.pid, host: "192.0.2.1") }
            }
            guard let listener = PortBinding.worktreePorts(from: bindings).first, let url = listener.url,
                  approvals.admits(listener, among: bindings) else {
                return PageAccess.serverStopped(Self.port)
            }
            return .openResource(.url(url))
        }
    }

    private func code(_ response: WorktreeManagementResponse) -> String? {
        if case .error(let code, _, _, _) = response { return code }
        return nil
    }

    @Test("@spec PORTS-5.115: While a page keeps connecting to the worktree server that its device opened, the host shall keep the device's access, and shall end it 15 minutes after the last connection.")
    func connectionsKeepAccess() async throws {
        let worktree = try Worktree()
        _ = await worktree.send(.port(Worktree.port))
        for minute in stride(from: 10.0, through: 60, by: 10) {
            #expect(await worktree.connects(after: minute * 60), "minute \(minute)")
        }
        #expect(await !worktree.connects(after: 75 * 60 + 1))
    }

    @Test("@spec PORTS-5.116: When a page that stayed open without connecting needs its server again, the host shall restore access if the same server still listens.")
    func openPageRestoresAccess() async throws {
        let worktree = try Worktree()
        #expect(code(await worktree.keep(after: 0)) == "port-access-ended")
        _ = await worktree.send(.port(Worktree.port))
        #expect(await !worktree.connects(after: 3600))
        #expect(await worktree.keep(after: 3600) == .ok)
        #expect(await worktree.connects(after: 3601))
        #expect(code(await worktree.keep(after: 3601 + 900 + 24 * 3600)) == "port-access-ended")
        worktree.approvals.revoke(deviceID: worktree.device)
        #expect(code(await worktree.keep(after: 3602)) == "port-access-ended")
    }

    @Test("@spec PORTS-5.117: If another server took over an open page's port, or the host can't tell whether it is the same one, then the host shall refuse the page until the user opens the port again.",
          arguments: [
              Worktree.server(pid: 11, arguments: ["node", "other.js"]),
              Worktree.server(pid: 11, folder: "/elsewhere"),
              Worktree.server(pid: 11, arguments: []),
              Worktree.server(pid: 11, folder: nil),
          ])
    func anotherServerNeedsApproval(replacement: ListeningServer) async throws {
        let worktree = try Worktree()
        _ = await worktree.send(.port(Worktree.port))
        worktree.server.withLockedValue { $0 = replacement }
        #expect(await !worktree.connects(after: 60))
        let refusal = await worktree.keep(after: 61)
        #expect(code(refusal) == "port-server-changed")
        guard case .error(_, let message, _, _) = refusal else { return }
        #expect(message == "A different server now uses port 3000. Open the page again to use it.")
        #expect(await !worktree.connects(after: 62))
        _ = await worktree.send(.port(Worktree.port), after: 63)
        #expect(await worktree.connects(after: 64))
    }

    @Test("@spec PORTS-5.118: When a worktree restarts its server with the same command in the same folder, the host shall keep the access of a page that uses it, and shall refuse connections while nothing listens.")
    func restartKeepsAccess() async throws {
        let worktree = try Worktree()
        _ = await worktree.send(.port(Worktree.port))
        worktree.server.withLockedValue { $0 = nil }
        #expect(await !worktree.connects(after: 60))
        #expect(code(await worktree.keep(after: 61)) == "port-unavailable")
        worktree.server.withLockedValue { $0 = Worktree.server(pid: 11) }
        #expect(await worktree.connects(after: 62))
        #expect(await worktree.connects(after: 62 + 800))
    }

    @Test(arguments: [
        ("/tmp/go-build3288781540/b001/exe/demo", true), ("/home/me/.cache/go-build/8e/8ec2-d/demo", true),
        ("/tmp/go-build3288781540/b001/exe/other", false), ("/project/new/demo", false),
    ])
    func goRunStartsTheSameServerFromANewFolder(program: String, isRestart: Bool) async throws {
        let worktree = try Worktree()
        worktree.server.withLockedValue { $0 = Worktree.server(pid: 10, arguments: ["/tmp/go-build3183360180/b001/exe/demo", "-v"]) }
        _ = await worktree.send(.port(Worktree.port))
        worktree.server.withLockedValue { $0 = Worktree.server(pid: 11, arguments: [program, "-v"]) }
        #expect(await worktree.connects(after: 60) == isRestart)
    }

    @Test func aScanFromBeforeTheServerStoppedIsNotAnotherServer() async throws {
        let worktree = try Worktree()
        _ = await worktree.send(.port(Worktree.port))
        worktree.earlierScan.withLockedValue { $0 = Worktree.server(pid: 10).binding }
        worktree.server.withLockedValue { $0 = nil }
        #expect(await !worktree.connects(after: 60))
        #expect(code(await worktree.keep(after: 61)) == "port-unavailable")
        worktree.earlierScan.withLockedValue { $0 = nil }
        worktree.server.withLockedValue { $0 = Worktree.server(pid: 11) }
        #expect(await worktree.connects(after: 62))
    }

    @Test func openingThePortAgainDuringACheckKeepsTheNewAccess() async throws {
        let worktree = try Worktree()
        _ = await worktree.send(.port(Worktree.port))
        worktree.server.withLockedValue { $0 = Worktree.server(pid: 11, arguments: ["node", "other.js"]) }
        let answer = try await worktree.approvals.access(
            by: #require(worktree.box.peer), host: "127.0.0.1", port: Int(Worktree.port),
            pageIsOpen: true, now: worktree.start.addingTimeInterval(60),
            resolve: { _ in await worktree.send(.port(Worktree.port), after: 60) })
        #expect(answer == .ok)
    }

    @Test func aServerThatTheHostCannotReadIsNotARestart() async throws {
        let worktree = try Worktree()
        let unreadable = Worktree.server(pid: 11, arguments: [], folder: nil)
        worktree.server.withLockedValue { $0 = unreadable }
        _ = await worktree.send(.port(Worktree.port))
        #expect(await worktree.connects(after: 1))
        worktree.server.withLockedValue { $0 = Worktree.server(pid: 12, arguments: [], folder: nil) }
        #expect(code(await worktree.keep(after: 2)) == "port-server-changed")
    }

    @Test func approvalWithoutAKnownServerKeepsItsLimit() async throws {
        let worktree = try Worktree()
        worktree.approvals.approve(deviceID: worktree.device, host: "127.0.0.1", port: Worktree.port,
                                   until: worktree.start.addingTimeInterval(900))
        #expect(await worktree.connects(after: 899))
        #expect(await !worktree.connects(after: 901))
        #expect(code(await worktree.keep(after: 901)) == "port-access-ended")
    }

    @Test("@spec PORTS-5.121: While a device uses a port that the user approved on the host for 15 minutes, the host shall end that access after 15 minutes even if the device keeps connecting.")
    func hostConfirmationKeepsItsLimit() async throws {
        let worktree = try Worktree()
        let now = Date()
        worktree.acceptsNetwork.withLockedValue { $0 = true }
        #expect(code(await worktree.send(.port(Worktree.port))) != nil)
        worktree.approvals.approve(deviceID: worktree.device, host: "127.0.0.1", port: Worktree.port,
                                   until: now.addingTimeInterval(900), hostConfirmed: true)
        #expect(code(await worktree.send(.port(Worktree.port))) == nil)
        let sinceStart = now.timeIntervalSince(worktree.start)
        #expect(await worktree.connects(after: sinceStart + 890))
        #expect(await !worktree.connects(after: sinceStart + 901))
        #expect(code(await worktree.keep(after: sinceStart + 901)) == "port-access-ended")
    }

    @Test func olderHostsLeaveTheRefusalUnchanged() {
        for code in ["malformed-request", "unsupported", "port-unavailable"] {
            #expect(PageAccess(.error(code: code, message: "", forceAllowed: false, shortStatus: nil)) == .unchanged)
        }
        #expect(PageAccess(.ok) == .restored)
        #expect(PageAccess(PageAccess.disabled) == .ended(.init(message:
            "Port forwarding is off for this device. Turn it on for this device on the host, then try again.")))
    }

    @Test func theHostsReasonIsOneShortLine() throws {
        func reason(_ message: String) throws -> String {
            guard case .ended(let ended) = PageAccess(.error(code: "port-access-ended", message: message, forceAllowed: false, shortStatus: nil)) else {
                throw CancellationError()
            }
            return ended.message
        }
        #expect(try reason("a\nb\u{202E}c") == "a bc")
        #expect(try reason(String(repeating: "x", count: 5000)).count == 200)
        guard case .error(_, let longest, _, _) = PageAccess.needsHostApproval(65535, hostHasSettings: true) else { return }
        #expect(longest.count <= 200)
    }

    @Test func everyCheckKnowsTheDeviceAndItsPermission() async throws {
        let worktree = try Worktree()
        _ = await worktree.send(.port(Worktree.port))
        worktree.server.withLockedValue { $0 = nil }
        var peer = try #require(worktree.box.peer)
        let asking = NIOLockedValueBox<[RemoteMacConnectionSummary.ID?]>([])
        func check() async -> WorktreeManagementResponse {
            await worktree.approvals.access(by: peer, host: "127.0.0.1", port: Int(Worktree.port), pageIsOpen: true, now: worktree.start) { _ in
                asking.withLockedValue { $0.append(PairedHostRequest.identity) }
                return PageAccess.serverStopped(Worktree.port)
            }
        }
        #expect(await check() == PageAccess.serverStopped(Worktree.port))
        #expect(asking.withLockedValue { $0 } == [.init(deviceID: peer.id, fingerprint: peer.fingerprint)])
        peer.capabilities.portTunnel = .disabled
        #expect(await check() == PageAccess.disabled)
        #expect(asking.withLockedValue { $0.count } == 1)
    }

    @Test func disabledForwardingEndsOpenPages() async throws {
        let worktree = try Worktree()
        _ = await worktree.send(.port(Worktree.port))
        worktree.box.peer?.capabilities.portTunnel = .disabled
        #expect(code(await worktree.keep(after: 1)) == "port-tunnel-disabled")
    }

    @Test func recognizesARunningServer() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let socket = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let port = UInt16(try #require(socket.localAddress?.port))
        let binding = PortBinding(port: port, scope: .loopback, processName: "test", pid: getpid(), host: "127.0.0.1")
        let server = try #require(ListeningServerReader.live.read(binding))
        #expect(!server.arguments.isEmpty && server.folder != nil)
        #expect(await ListeningServerReader.live.isListening(server))
        let earlier = ListeningServer(binding: binding, startTime: server.startTime - 1, arguments: server.arguments, folder: server.folder)
        #expect(await !ListeningServerReader.live.isListening(earlier))
        try await socket.close()
        #expect(await !ListeningServerReader.live.isListening(server))
        try await group.shutdownGracefully()
    }

    @Test func aServerThatStartsAcceptingTheNetworkIsCheckedAgain() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let socket = try await ServerBootstrap(group: group).bind(host: "0.0.0.0", port: 0).get()
        let port = UInt16(try #require(socket.localAddress?.port))
        func server(_ scope: BindScope) throws -> ListeningServer {
            try #require(ListeningServerReader.live.read(
                .init(port: port, scope: scope, processName: "test", pid: getpid(), host: "127.0.0.1")))
        }
        #expect(await !ListeningServerReader.live.isListening(try server(.loopback)))
        #expect(await ListeningServerReader.live.isListening(try server(.lan)))
        try await socket.close()
        try await group.shutdownGracefully()
    }
}
