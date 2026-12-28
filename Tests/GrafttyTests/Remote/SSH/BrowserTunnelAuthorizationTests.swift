import GrafttyKit
import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyHostAgent

struct BrowserTunnelAuthorizationTests {
    @Test("@spec PORTS-5.58: When an agent link specifies a numeric localhost address, the host shall filter listeners before deduplication and reject mismatched or protected ports before granting approval.")
    func exactLinkApproval() async throws {
        let bindings: [PortBinding] = [
            .init(port: 3000, scope: .loopback, processName: "other", pid: 1, host: "::1"),
            .init(port: 3000, scope: .loopback, processName: "board", pid: 2, host: "127.0.0.1")
        ]
        let listeners = PortBinding.worktreePorts(from: bindings, requestedHost: "127.0.0.1")
        #expect(listeners.map(\.host) == ["127.0.0.1"])
        #expect(PortBinding.worktreePorts(from: bindings, requestedHost: "::1").map(\.host) == ["::1"])
        #expect(PortBinding.worktreePorts(from: bindings, requestedHost: "127.0.0.10").isEmpty)
        let box = AuthenticatedPeerBox()
        let device = RemoteDeviceID(value: "test")
        box.peer = TrustedPeer(id: device, kind: .iphone,
            publicKey: try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32)),
            displayName: "test", capabilities: .defaultsAfterPairing, pairedAt: .now, lastSeenAt: nil)
        let store = BrowserTunnelApprovalStore()
        let port = UInt16.random(in: 49152...65535)
        let request = WorktreeManagementRequest.openResource(worktreeID: "/test", request: .port(port, host: "127.0.0.1"))
        _ = await box.manage(request, using: { _ in .openResource(.url(URL(string: "http://[::1]:\(port)/")!)) }, approvals: store)
        #expect(!store.isApproved(deviceID: device, host: "::1", port: Int(port)))
        let owner = UUID()
        ChromeDebugPortRegistry.shared.register(port: Int(port), owner: owner)
        defer { ChromeDebugPortRegistry.shared.unregister(owner: owner) }
        _ = await box.manage(request, using: { _ in .openResource(.url(URL(string: "http://127.0.0.1:\(port)/")!)) }, approvals: store)
        #expect(!store.isApproved(deviceID: device, host: "127.0.0.1", port: Int(port)))
    }

    @Test func portApprovalRequiresLiveHostResolutionAndHonorsDisabledCapability() async throws {
        let box = AuthenticatedPeerBox()
        let device = RemoteDeviceID(value: "port-tap-test")
        var capability = PairedDeviceCapabilities.defaultsAfterPairing
        box.peer = TrustedPeer(id: device, kind: .ipad,
            publicKey: try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32)),
            displayName: "iPad", capabilities: capability, pairedAt: .now, lastSeenAt: nil)
        let approvals = BrowserTunnelApprovalStore()
        let request = WorktreeManagementRequest.openResource(worktreeID: "/project", request: .port(3000))
        _ = await box.manage(request, using: { _ in
            .error(code: "port-unavailable", message: "Stopped", forceAllowed: false, shortStatus: nil)
        }, approvals: approvals)
        #expect(!approvals.isApproved(deviceID: device, host: "localhost", port: 3000))
        _ = await box.manage(request, using: { _ in .openResource(.url(URL(string: "http://localhost:3000/")!)) }, approvals: approvals)
        #expect(approvals.isApproved(deviceID: device, host: "localhost", port: 3000))
        #expect(!approvals.isApproved(deviceID: device, host: "localhost", port: 3001))
        let lan = await box.manage(request, using: { _ in .openResource(.url(URL(string: "http://192.168.0.5:3000/")!)) }, approvals: approvals)
        guard case .error = lan else { Issue.record("LAN listener requires separate host approval"); return }
        #expect(!approvals.isApproved(deviceID: device, host: "192.168.0.5", port: 3000))
        let revoked = await box.manage(request, using: { _ in
            approvals.revoke(deviceID: device)
            return .openResource(.url(URL(string: "http://localhost:3000/")!))
        }, approvals: approvals)
        guard case .error = revoked else { Issue.record("A request started before revocation cannot restore approval"); return }
        #expect(!approvals.isApproved(deviceID: device, host: "localhost", port: 3000))
        capability.portTunnel = .disabled
        box.peer?.capabilities = capability
        let denied = await box.manage(request, using: { _ in
            Issue.record("A disabled device must not resolve ports")
            return .ok
        }, approvals: approvals)
        guard case .error(let code, _, _, _) = denied else { Issue.record("Expected denial"); return }
        #expect(code == "port-tunnel-disabled")
        #expect(!box.browserTunnelAllowed(host: "localhost", port: 3000))
    }

    @Test("@spec REMOTE-4.1: If a paired client requests a port tunnel under the default ask-each-time policy, then the host shall require active approval for the exact destination and shall require host confirmation for a non-loopback address.")
    func askEachTimeRequiresHostApproval() {
        #expect(!BrowserTunnelAuthorization.allows(
            capability: .askEachTime,
            host: "example.com",
            hasUserApproval: false
        ))
        #expect(BrowserTunnelAuthorization.allows(
            capability: .askEachTime,
            host: "192.168.1.2",
            hasUserApproval: true
        ))
        #expect(!BrowserTunnelAuthorization.allows(
            capability: .disabled,
            host: "localhost",
            hasUserApproval: true
        ))
    }

    @Test("@spec REMOTE-4.2: While a paired client has loopback-only port-tunnel permission, the host shall require an approved loopback endpoint before connecting.")
    func loopbackPermissionRejectsOtherTargets() {
        for host in ["localhost", "api.localhost", "127.0.0.1", "127.42.3.9", "::1"] {
            #expect(!BrowserTunnelAuthorization.allows(capability: .allowedLoopback, host: host, hasUserApproval: false))
            #expect(BrowserTunnelAuthorization.allows(capability: .allowedLoopback, host: host, hasUserApproval: true))
        }
        for host in ["example.com", "192.168.1.1", "8.8.8.8", "::2"] {
            #expect(!BrowserTunnelAuthorization.allows(
                capability: .allowedLoopback,
                host: host,
                hasUserApproval: true
            ))
        }
    }
    @Test func namesUnderLocalhostShareOneApproval() {
        let approvals = BrowserTunnelApprovalStore(), device = RemoteDeviceID(value: "laptop")
        #expect(approvals.approve(deviceID: device, host: "app.localhost", port: 3000, until: .now.addingTimeInterval(60)))
        for host in ["localhost", "app.localhost", "other.localhost", "localhost."] {
            #expect(approvals.isApproved(deviceID: device, host: host, port: 3000), "\(host)")
            #expect(!approvals.isApproved(deviceID: device, host: host, port: 3001))
        }
        #expect(!approvals.isApproved(deviceID: device, host: "127.0.0.1", port: 3000))
    }

    @Test("@spec REMOTE-4.6: When an ask-each-time peer requests a LAN-bound listener, the host shall require an explicit approval for the advertised endpoint, including wildcard listeners advertised on loopback.")
    func lanPortRequiresHostConfirmation() {
        let approvals = BrowserTunnelApprovalStore()
        let device = RemoteDeviceID(value: UUID().uuidString)
        let context = BrowserTunnelApprovalStore.PortRequestContext(deviceID: device, capability: .askEachTime)
        let mixed = PortBinding.worktreePorts(from: [
            .init(port: 3000, scope: .lan, processName: "fixture", pid: 1, host: "192.0.2.1"),
            .init(port: 3000, scope: .loopback, processName: "fixture", pid: 1, host: "127.0.0.1")
        ], requestedHost: "127.0.0.1")
        #expect(mixed.map(\.scope) == [.lan])
        #expect(!mixed.contains { approvals.permits($0, request: context) })
        let port = WorktreePort(port: 3000, scope: .lan, processName: "fixture", host: "::1")
        let deadline = Date().addingTimeInterval(60)
        approvals.approve(deviceID: device, host: "::1", port: 3000, until: deadline)
        #expect(!approvals.permits(port, request: context))
        approvals.approve(deviceID: device, host: "::1", port: 3000, until: deadline, hostConfirmed: true)
        #expect(approvals.permits(port, request: context))
        let other = WorktreePort(port: 3001, scope: .lan, processName: "fixture", host: "::1")
        #expect(!approvals.permits(other, request: context))
        approvals.revoke(deviceID: device)
        #expect(!approvals.permits(port, request: context))
    }

    @Test("@spec REMOTE-4.5: If a browser tunnel targets a link-local or cloud metadata address, then the host shall deny the request even when the paired peer has destination approval.",
          arguments: ["169.254.169.254", "169.254.1.2", "fe80::1", "febf::1", "fd00:ec2::254", "::ffff:169.254.169.254", "100.100.100.200",
                      "2852039166", "0xa9fea9fe", "169.254.43518", "::ffff:a9fe:a9fe", "0", "::ffff:0:0"])
    func blocksMetadata(host: String) {
        #expect(!BrowserTunnelAuthorization.allows(capability: .askEachTime, host: host, hasUserApproval: true))
    }

    @Test("@spec PORTS-5.17: When a paired device requests worktree OAuth sign-in, the host shall grant temporary browser approval only after resolving the callback listener and shall honor disabled or loopback-only tunnel permissions.")
    func authenticationApprovalRequiresValidatedCallback() async throws {
        let box = AuthenticatedPeerBox()
        let device = RemoteDeviceID(value: "authentication-test")
        var capability = PairedDeviceCapabilities.defaultsAfterPairing
        box.peer = TrustedPeer(id: device, kind: .ipad,
            publicKey: try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32)),
            displayName: "iPad", capabilities: capability, pairedAt: .now, lastSeenAt: nil)
        let url = URL(string: "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A43210%2Fcallback")!
        let request = WorktreeManagementRequest.openResource(worktreeID: "/project", request: .authenticate(url))
        let approvals = BrowserTunnelApprovalStore()
        _ = await box.manage(request, using: { _ in
            .error(code: "authentication-unavailable", message: "Stopped", forceAllowed: false, shortStatus: nil)
        }, approvals: approvals)
        #expect(!approvals.isApproved(deviceID: device, host: "example.com", port: 443))
        _ = await box.manage(request, using: { _ in .openResource(.authentication(url: url, callbackHost: "127.0.0.1")) }, approvals: approvals)
        #expect(approvals.isApproved(deviceID: device, host: "127.0.0.1", port: 43210))
        #expect(!approvals.isApproved(deviceID: device, host: "example.com", port: 443))
        for destination in [("127.0.0.1", 43211), ("example.com", 443), ("192.168.1.1", 80)] {
            #expect(!approvals.isApproved(deviceID: device, host: destination.0, port: destination.1))
        }
        #expect(!approvals.isApproved(deviceID: device, host: "127.0.0.1", port: 43210, now: Date().addingTimeInterval(901)))
        capability.portTunnel = .allowedLoopback
        box.peer?.capabilities = capability
        let loopbackOnly = BrowserTunnelApprovalStore()
        _ = await box.manage(request, using: { _ in .openResource(.authentication(url: url, callbackHost: "127.0.0.1")) }, approvals: loopbackOnly)
        #expect(loopbackOnly.isApproved(deviceID: device, host: "127.0.0.1", port: 43210))
        #expect(!loopbackOnly.isApproved(deviceID: device, host: "example.com", port: 443))
        let changed = BrowserTunnelApprovalStore()
        let revoked = await box.manage(request, using: { _ in
            box.peer?.capabilities.portTunnel = .disabled
            return .openResource(.authentication(url: url, callbackHost: "127.0.0.1"))
        }, approvals: changed)
        guard case .error = revoked else { Issue.record("Expected revoked permission denial"); return }
        #expect(!changed.isApproved(deviceID: device, host: "127.0.0.1", port: 43210))
        let denied = await box.manage(request, using: { _ in
            Issue.record("Disabled device must not resolve authentication")
            return .ok
        }, approvals: approvals)
        guard case .error = denied else { Issue.record("Expected denial"); return }
    }

}
