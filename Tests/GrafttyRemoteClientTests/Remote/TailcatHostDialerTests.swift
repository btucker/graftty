#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyRemoteClient

@Suite("TailcatHostDialer — Tailcat dialing and Wake-on-LAN")
struct TailcatHostDialerTests {
    @Test("@spec REMOTE-2.33: While a client connects in the background, it shall not send a wake to the host; it shall send one only when an interaction needs that host.")
    func dialSendsWakeOnlyWhenAllowed() async throws {
        let fixture = try DialerFixture()
        let targets = [WakeOnLANTarget(macAddress: "02:00:5e:00:53:01", ipv4Address: "192.168.1.20")]
        var pinned = fixture.pinnedHost
        pinned.wakeOnLAN = try WakeOnLANAdvertisement(
            hostDeviceID: fixture.hostDeviceID,
            targets: targets,
            signingKey: fixture.hostKey
        )
        for allowed in [false, true] {
            let wakes = EventLog()
            let result = try await TailcatHostDialer.dial(
                makeConnection: { ScriptedDirectLink() },
                pinnedHost: pinned,
                allowsWake: allowed,
                savedTailcatEndpoint: { _ in fixture.endpoint },
                dialEndpoint: { _, _ in },
                wake: { _ in wakes.append("wake"); return true },
                wakeRetryDelay: {},
                connectedAt: { Date(timeIntervalSince1970: 1_800_000_100) }
            )
            #expect(wakes.values == (allowed ? ["wake"] : []))
            #expect(result.refreshedPin.lastConnectedAt == Date(timeIntervalSince1970: 1_800_000_100))
        }
    }

    @Test("@spec REMOTE-33.43: If a paired host has no saved Tailcat endpoint, then the dial error shown to the user shall tell them to pair again with a new invite from that host.")
    func missingEndpointTellsUserToPairAgain() {
        let message = TailcatHostDialer.DialError.missingEndpoint.localizedDescription
        #expect(message.contains("invite"))
        #expect(!message.contains("error 0"))
    }

    @Test("@spec REMOTE-33.42: If reading a host's saved Tailcat endpoint from Keychain fails, then TailcatHostDialer.dial shall treat it as missing and fail with missingEndpoint.")
    func unreadableKeychainTreatedAsMissingEndpoint() async throws {
        struct KeychainError: Error {}
        let fixture = try DialerFixture()
        await #expect(throws: TailcatHostDialer.DialError.missingEndpoint) {
            _ = try await TailcatHostDialer.dial(
                makeConnection: { ScriptedDirectLink() },
                pinnedHost: fixture.pinnedHost,
                allowsWake: false,
                savedTailcatEndpoint: { _ in throw KeychainError() },
                dialEndpoint: { _, _ in Issue.record("dial should not run without an endpoint") }
            )
        }
    }

    @Test("Wake-on-LAN retries up to three attempts with fresh connections and stops immediately on host-key mismatch")
    func wakeRetriesAndStopsOnHostKeyMismatch() async throws {
        let fixture = try DialerFixture()
        var pinned = fixture.pinnedHost
        pinned.wakeOnLAN = try WakeOnLANAdvertisement(
            hostDeviceID: fixture.hostDeviceID,
            targets: [WakeOnLANTarget(macAddress: "02:00:5e:00:53:01", ipv4Address: "192.168.1.20")],
            signingKey: fixture.hostKey
        )

        let attempts = EventLog()
        _ = try await TailcatHostDialer.dial(
            makeConnection: { ScriptedDirectLink() },
            pinnedHost: pinned,
            allowsWake: true,
            savedTailcatEndpoint: { _ in fixture.endpoint },
            dialEndpoint: { _, _ in
                attempts.append("dial")
                if attempts.values.filter({ $0 == "dial" }).count < 3 { throw URLError(.cannotConnectToHost) }
            },
            wake: { _ in true },
            wakeRetryDelay: { attempts.append("sleep") }
        )
        #expect(attempts.values == ["dial", "sleep", "dial", "sleep", "dial"])

        let mismatchAttempts = EventLog()
        let mismatch = PinnedHostKeyError.hostKeyMismatch(
            expected: fixture.pinnedHost.fingerprint,
            offered: RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(
                rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            ))
        )
        await #expect(throws: PinnedHostKeyError.self) {
            _ = try await TailcatHostDialer.dial(
                makeConnection: { ScriptedDirectLink() },
                pinnedHost: pinned,
                allowsWake: true,
                savedTailcatEndpoint: { _ in fixture.endpoint },
                dialEndpoint: { _, _ in
                    mismatchAttempts.append("dial")
                    throw mismatch
                },
                wake: { _ in true },
                wakeRetryDelay: { mismatchAttempts.append("sleep") }
            )
        }
        #expect(mismatchAttempts.values == ["dial"])
    }

    @Test("dial runs its connection factory and checkpoints on the caller's actor")
    @MainActor
    func dialRunsCallbacksOnCallersActor() async throws {
        let fixture = try DialerFixture()
        var threads: [String: Bool] = [:]
        _ = try await TailcatHostDialer.dial(
            makeConnection: {
                threads["makeConnection"] = Thread.isMainThread
                return ScriptedDirectLink()
            },
            pinnedHost: fixture.pinnedHost,
            allowsWake: false,
            savedTailcatEndpoint: { _ in fixture.endpoint },
            dialEndpoint: { _, _ in },
            checkpoint: { threads["checkpoint"] = Thread.isMainThread }
        )
        #expect(threads == ["makeConnection": true, "checkpoint": true])
    }

    @Test("persistRefreshedPin rethrows a revoked pin without reporting it and reports other store failures")
    func persistRefreshedPinSemantics() throws {
        let fixture = try DialerFixture()
        let reported = EventLog()

        #expect(throws: PinnedHostStore.Error.notFound) {
            try TailcatHostDialer.persistRefreshedPin(
                fixture.pinnedHost,
                using: { _ in throw PinnedHostStore.Error.notFound },
                onFailure: { reported.append(String(describing: $0)) }
            )
        }
        #expect(reported.values.isEmpty)

        try TailcatHostDialer.persistRefreshedPin(
            fixture.pinnedHost,
            using: { _ in throw CocoaError(.fileWriteNoPermission) },
            onFailure: { reported.append(String(describing: $0)) }
        )
        #expect(reported.values.count == 1)
    }

    @Test("""
    @spec REMOTE-36.22: When TailcatHostDialer sends Wake-on-LAN packets before dialing, it shall bypass cached warm peers and apply progressive per-attempt dial timeouts across Wake-on-LAN retries.
    """)
    func wakeDialUsesProgressiveTimeoutsAndBypassesWarmPeers() async throws {
        let fixture = try DialerFixture()
        var pinned = fixture.pinnedHost
        pinned.wakeOnLAN = try WakeOnLANAdvertisement(
            hostDeviceID: fixture.hostDeviceID,
            targets: [WakeOnLANTarget(macAddress: "02:00:5e:00:53:01", ipv4Address: "192.168.1.20")],
            signingKey: fixture.hostKey
        )

        let observed = DialOptionsLog()
        _ = try await TailcatHostDialer.dial(
            makeConnection: { ScriptedDirectLink() },
            pinnedHost: pinned,
            allowsWake: true,
            savedTailcatEndpoint: { _ in fixture.endpoint },
            dialEndpoint: { _, _ in
                let count = observed.record(TailcatDialOptions.current)
                if count < 3 { throw URLError(.timedOut) }
            },
            wake: { _ in true },
            wakeRetryDelay: {}
        )
        #expect(observed.values.map(\.bypassWarmPeer) == [true, true, true])
        #expect(observed.values.map(\.dialTimeout) == [.seconds(5), .seconds(8), .seconds(15)])

        // When no wake is sent, warm peer reuse is preserved with no WoL timeout override.
        let noWakeObserved = DialOptionsLog()
        _ = try await TailcatHostDialer.dial(
            makeConnection: { ScriptedDirectLink() },
            pinnedHost: pinned,
            allowsWake: false,
            savedTailcatEndpoint: { _ in fixture.endpoint },
            dialEndpoint: { _, _ in
                _ = noWakeObserved.record(TailcatDialOptions.current)
            },
            wake: { _ in true },
            wakeRetryDelay: {}
        )
        #expect(noWakeObserved.values == [.init(dialTimeout: nil, bypassWarmPeer: false)])
    }
}

private final class DialOptionsLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TailcatDialOptions] = []
    var values: [TailcatDialOptions] { lock.withLock { storage } }
    @discardableResult
    func record(_ options: TailcatDialOptions) -> Int {
        lock.withLock {
            storage.append(options)
            return storage.count
        }
    }
}

private struct DialerFixture {
    let hostKey = Curve25519.Signing.PrivateKey()
    let hostDeviceID = RemoteDeviceID(value: "tailcat-dialer-host")
    let endpoint = TailcatEndpoint(address: "tailcat-test-address", port: 8801)
    let pinnedHost: PinnedHost

    init() throws {
        let hostPublicKey = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        pinnedHost = PinnedHost(
            id: hostDeviceID,
            kind: .mac,
            publicKey: hostPublicKey,
            displayName: "Studio",
            pinnedAt: Date(timeIntervalSince1970: 1_700_000_000),
            pairingURL: URL(string: "tailcat:")!
        )
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var values: [String] { lock.withLock { storage } }
    func append(_ value: String) { lock.withLock { storage.append(value) } }
}

private struct LinkUnused: Error {}

private actor ScriptedDirectLink: DirectHostLink {
    private(set) var closed = false
    var state: RemoteHostConnectionState { closed ? .closed : .connected }
    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}
    func connect(host: String, port: Int) async throws {}
    func makePanesStateDriver(originAware: Bool) throws -> any PanesStateSubscriptionDriver { throw LinkUnused() }
    func makePaneControlDriver() throws -> any PaneControlChannelDriver { throw LinkUnused() }
    func makeWorktreeManagementDriver() throws -> any WorktreeManagementChannelDriver { throw LinkUnused() }
    func makeTeamClient(
        handler: @escaping TeamRPCSession.Handler,
        onClose: @escaping @Sendable () async -> Void
    ) throws -> TeamChannelClient { throw LinkUnused() }
    func openTerminalClient(sessionName: String, preferPaged: Bool) throws -> any WebSocketClient & Sendable {
        throw LinkUnused()
    }
    #if canImport(Network)
    func forwardLocalPort(host: String, port: Int) throws -> LocalPortForward { throw LinkUnused() }
    #endif
    func close() { closed = true }
}
