import CryptoKit
import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyRemoteClient

struct WakeOnLANClientTests {
    @Test("@spec REMOTE-2.11: When a client sends a wake packet, the application shall broadcast only on active local IPv4 interfaces whose subnet contains the remembered host address.")
    func subnetSelection() {
        #expect(WakeOnLANClient.broadcastAddress(host: "192.168.1.10", local: "192.168.1.20", netmask: "255.255.255.0") == "192.168.1.255")
        #expect(WakeOnLANClient.broadcastAddress(host: "192.168.2.10", local: "192.168.1.20", netmask: "255.255.255.0") == nil)
        #expect(WakeOnLANClient.broadcastAddress(host: "studio.local", local: "192.168.1.20", netmask: "255.255.255.0") == nil)
        #expect(WakeOnLANClient.broadcastAddress(host: "192.168.1.255", local: "192.168.1.20", netmask: "255.255.255.0") == nil)
        #expect(WakeOnLANClient.broadcastAddress(host: "192.168.1.0", local: "192.168.1.20", netmask: "255.255.255.0") == nil)
        #expect(WakeOnLANClient.broadcastAddress(host: "192.168.1.10", local: "192.168.1.20", netmask: "0.0.0.0") == nil)
    }

    @Test(
        "@spec REMOTE-2.18: When a client on any supported platform sends a wake packet for a host on an active local subnet, the application shall transmit it rather than report the wake as unsupported.",
        .enabled(if: localBroadcastIPv4Address() != nil, "requires an active IPv4 broadcast interface")
    )
    func sendsOnLocalSubnet() async throws {
        let local = try #require(localBroadcastIPv4Address())
        // Locally administered address: no real NIC matches it, so nothing wakes.
        let target = WakeOnLANTarget(macAddress: "02:00:5e:00:53:01", ipv4Address: local)
        #expect(await WakeOnLANClient.send([target]))
    }

    @Test("@spec REMOTE-2.12: When connecting to a paired host with verified wake addresses on a reachable local subnet, the client shall attempt a wake and make at most three Tailcat dial attempts, while preserving authentication and cancellation.")
    func wakesThenRetriesUnavailableHost() async throws {
        let fixture = try Fixture()
        let events = Events()
        let dialed = try await TailcatHostDialer.dial(
            makeConnection: { StubWakeLink() },
            pinnedHost: fixture.pinnedHost(),
            allowsWake: true,
            savedTailcatEndpoint: { _ in fixture.endpoint },
            dialEndpoint: { _, _ in
                let count = await events.dial()
                if count == 1 { throw URLError(.cannotConnectToHost) }
            },
            wake: { targets in
                #expect(targets == fixture.advertisement.targets)
                await events.record("wake")
                return true
            },
            wakeRetryDelay: { await events.record("delay") }
        )
        #expect(dialed.refreshedPin.id == fixture.hostID)
        #expect(await events.values == ["wake", "dial", "delay", "dial"])
    }

    @Test
    func doesNotRetryWithoutSuccessfulWakeSend() async throws {
        let fixture = try Fixture()
        let events = Events()
        await #expect(throws: URLError.self) {
            _ = try await TailcatHostDialer.dial(
                makeConnection: { StubWakeLink() },
                pinnedHost: fixture.pinnedHost(),
                allowsWake: true,
                savedTailcatEndpoint: { _ in fixture.endpoint },
                dialEndpoint: { _, _ in
                    _ = await events.dial()
                    throw URLError(.cannotConnectToHost)
                },
                wake: { _ in false },
                wakeRetryDelay: { await events.record("delay") }
            )
        }
        #expect(await events.values == ["dial"])
    }

    @Test
    func retriesAreBounded() async throws {
        let fixture = try Fixture()
        let events = Events()
        await #expect(throws: URLError.self) {
            _ = try await TailcatHostDialer.dial(
                makeConnection: { StubWakeLink() },
                pinnedHost: fixture.pinnedHost(),
                allowsWake: true,
                savedTailcatEndpoint: { _ in fixture.endpoint },
                dialEndpoint: { _, _ in
                    _ = await events.dial()
                    throw URLError(.timedOut)
                },
                wake: { _ in true },
                wakeRetryDelay: { await events.record("delay") }
            )
        }
        #expect(await events.values == ["dial", "delay", "dial", "delay", "dial"])
    }

    @Test
    func doesNotRetryHostKeyMismatch() async throws {
        let fixture = try Fixture()
        let events = Events()
        let mismatch = PinnedHostKeyError.hostKeyMismatch(
            expected: try fixture.pinnedHost().fingerprint,
            offered: RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(
                rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            ))
        )
        await #expect(throws: PinnedHostKeyError.self) {
            _ = try await TailcatHostDialer.dial(
                makeConnection: { StubWakeLink() },
                pinnedHost: fixture.pinnedHost(),
                allowsWake: true,
                savedTailcatEndpoint: { _ in fixture.endpoint },
                dialEndpoint: { _, _ in
                    _ = await events.dial()
                    throw mismatch
                },
                wake: { _ in true },
                wakeRetryDelay: { await events.record("delay") }
            )
        }
        #expect(await events.values == ["dial"])
    }

    @Test
    func doesNotRetryAuthenticationRejection() async throws {
        let fixture = try Fixture()
        let events = Events()
        await #expect(throws: DirectSSHHostConnection.ConnectionError.authenticationRejected) {
            _ = try await TailcatHostDialer.dial(
                makeConnection: { StubWakeLink() },
                pinnedHost: fixture.pinnedHost(),
                allowsWake: true,
                savedTailcatEndpoint: { _ in fixture.endpoint },
                dialEndpoint: { _, _ in
                    _ = await events.dial()
                    throw DirectSSHHostConnection.ConnectionError.authenticationRejected
                },
                wake: { _ in true },
                wakeRetryDelay: { await events.record("delay") }
            )
        }
        #expect(await events.values == ["dial"])
    }

    @Test
    func cancellationStopsWakeRetries() async throws {
        let fixture = try Fixture()
        let events = Events()
        await #expect(throws: CancellationError.self) {
            _ = try await TailcatHostDialer.dial(
                makeConnection: { StubWakeLink() },
                pinnedHost: fixture.pinnedHost(),
                allowsWake: true,
                savedTailcatEndpoint: { _ in fixture.endpoint },
                dialEndpoint: { _, _ in
                    _ = await events.dial()
                    throw URLError(.cannotConnectToHost)
                },
                wake: { _ in true },
                wakeRetryDelay: { throw CancellationError() }
            )
        }
        #expect(await events.values == ["dial"])
    }

    @Test
    func untrustedWakeAdvertisementIsIgnored() async throws {
        let fixture = try Fixture()
        let other = try Fixture()
        _ = try await TailcatHostDialer.dial(
            makeConnection: { StubWakeLink() },
            pinnedHost: fixture.pinnedHost(advertisement: other.advertisement),
            allowsWake: true,
            savedTailcatEndpoint: { _ in fixture.endpoint },
            dialEndpoint: { _, _ in },
            wake: { _ in Issue.record("Used another host's wake addresses"); return true }
        )
    }

    @Test
    func acceptsOnlyVerifiedWakeMetadataFromHostQuery() async throws {
        let fixture = try Fixture()
        let other = try Fixture()
        for advertisement in [fixture.advertisement, other.advertisement] {
            let link = StubWakeLink(wakeResponse: .wakeOnLAN(advertisement))
            let verified = await TailcatHostDialer.queryWakeOnLAN(on: link, pinnedHost: try fixture.pinnedHost())
            #expect(verified == (advertisement == fixture.advertisement ? advertisement : nil))
        }
    }
}

private func localBroadcastIPv4Address() -> String? {
    WakeOnLANClient.broadcastInterfaces().first {
        WakeOnLANClient.broadcastAddress(host: $0.local, local: $0.local, netmask: $0.netmask) != nil
    }?.local
}

private actor Events {
    var values: [String] = []
    private var dials = 0
    func record(_ value: String) { values.append(value) }
    func dial() -> Int {
        values.append("dial")
        dials += 1
        return dials
    }
}

private struct Fixture: Sendable {
    let key = Curve25519.Signing.PrivateKey()
    let hostID = RemoteDeviceID(value: "host")
    let endpoint = TailcatEndpoint(address: "127.0.0.1", port: 8801)
    let advertisement: WakeOnLANAdvertisement

    init() throws {
        advertisement = try WakeOnLANAdvertisement(
            hostDeviceID: hostID,
            targets: [WakeOnLANTarget(macAddress: "02:11:22:33:44:55", ipv4Address: "192.168.1.10")],
            signingKey: key
        )
    }

    func pinnedHost(advertisement: WakeOnLANAdvertisement? = nil) throws -> PinnedHost {
        let publicKey = try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
        return PinnedHost(
            id: hostID,
            kind: .mac,
            publicKey: publicKey,
            displayName: "Studio",
            pinnedAt: Date(),
            pairingURL: URL(string: "tailcat://studio")!,
            wakeOnLAN: advertisement ?? self.advertisement
        )
    }
}

private struct UnusedLinkError: Error {}

private final class StubWakeLink: DirectHostLink, @unchecked Sendable {
    let wakeResponse: WorktreeManagementResponse
    init(wakeResponse: WorktreeManagementResponse = .wakeOnLAN(nil)) {
        self.wakeResponse = wakeResponse
    }
    var state: RemoteHostConnectionState { .connected }
    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}
    func connect(host: String, port: Int) async throws {}
    func connect(tailcat endpoint: TailcatEndpoint) async throws {}
    func makePanesStateDriver(originAware: Bool) throws -> any PanesStateSubscriptionDriver { throw UnusedLinkError() }
    func makePaneControlDriver() throws -> any PaneControlChannelDriver { throw UnusedLinkError() }
    func makeWorktreeManagementDriver() -> any WorktreeManagementChannelDriver {
        StubWakeManagementDriver(response: wakeResponse)
    }
    func makeTeamClient(
        handler: @escaping TeamRPCSession.Handler,
        onClose: @escaping @Sendable () async -> Void
    ) throws -> TeamChannelClient { throw UnusedLinkError() }
    func openTerminalClient(sessionName: String, preferPaged: Bool) throws -> any WebSocketClient & Sendable {
        throw UnusedLinkError()
    }
    func forwardLocalPort(host: String, port: Int) throws -> LocalPortForward { throw UnusedLinkError() }
    func close() {}
}

private struct StubWakeManagementDriver: WorktreeManagementChannelDriver {
    let response: WorktreeManagementResponse
    func open() async throws {}
    func send(_ request: WorktreeManagementRequest) async throws -> WorktreeManagementResponse { response }
    func close() {}
}
