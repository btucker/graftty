#if canImport(UIKit)
import CryptoKit
import Foundation
import Observation
import GrafttyProtocol
@testable import GrafttyRemoteClient
import GrafttyRemoteTestSupport
import NIOCore
import NIOSSH
import Testing
@testable import GrafttyMobileKit

/// Tests for `RemoteConnectionCoordinator` — dial-on-demand, in-flight dedup,
/// failure cooldowns, access suspension, registry, and eviction. Drives real
/// `DirectSSHHostConnection`s against in-process `LoopbackSSHServer`s.
@MainActor
@Suite("RemoteConnectionCoordinator — dial-on-demand, dedup, registry, eviction.", .serialized)
struct RemoteConnectionCoordinatorTests {
    @Test("@spec REMOTE-11.14: When the user retries a failed mobile worktree connection, the application shall bypass the failure cooldown and dial a fresh host connection.", .timeLimit(.minutes(1)))
    func explicitRetryBypassesCooldownAndDialsFreshConnection() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let dials = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in
                dials.increment()
                throw Self.unreachable
            },
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        #expect(await coordinator.connection(for: host) == nil)
        #expect(dials.count == 1)
        #expect(await coordinator.connection(for: host) == nil)
        #expect(dials.count == 1, "automatic polling must still respect the cooldown")
        #expect(await coordinator.connection(for: host, replacingExistingConnection: true) == nil)
        #expect(dials.count == 2, "Retry must bypass cooldown and dial immediately")
    }

    @Test("@spec REMOTE-2.34: When an interaction needs a host inside its post-failure cooldown, the client shall dial immediately, while background connections keep honoring the cooldown.")
    func wakeRequestBypassesFailureCooldown() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let dials = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in
                dials.increment()
                throw URLError(.cannotConnectToHost)
            },
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        #expect(await coordinator.connection(for: host, wake: .never) == nil)
        let quiet = dials.count
        #expect(quiet > 0)
        #expect(await coordinator.connection(for: host, wake: .never) == nil)
        #expect(dials.count == quiet, "a background connection keeps the cooldown")
        #expect(await coordinator.connection(for: host, wake: .now) == nil)
        #expect(dials.count > quiet, "an interaction dials at once")
    }

    @Test("A request through the feed's provider dials past the cooldown its quiet dials leave")
    func feedProviderDialsInsideCooldown() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let dials = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in
                dials.increment()
                throw URLError(.cannotConnectToHost)
            },
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        let feed = MultiHostFeed(coordinator: coordinator)
        #expect(await coordinator.connection(for: host, wake: .never) == nil)
        let quiet = dials.count
        _ = await feed.provider(for: host)()
        #expect(dials.count > quiet, "a request needs the host, so it dials at once")
        let requested = dials.count
        _ = await feed.provider(for: host, wake: .never)()
        #expect(dials.count == requested, "a background read keeps the cooldown")
    }

    @Test("@spec REMOTE-2.36: When a mobile interaction fetches worktrees or sends a management request after a failed background dial, the application shall bypass the failure cooldown without replaying a management mutation.")
    func demandReadsAndManagementBypassCooldown() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let dials = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in
                dials.increment()
                throw URLError(.cannotConnectToHost)
            },
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        #expect(await coordinator.connection(for: host, wake: .never) == nil)
        let quiet = dials.count
        _ = try? await coordinator.sendWorktreeManagement(.listRemoteMacConnections, to: host, wake: .never)
        #expect(dials.count == quiet, "background management polls preserve the cooldown")
        let feed = MultiHostFeed(coordinator: coordinator)
        _ = try? await feed.fetchRows(on: host)
        #expect(dials.count > quiet)
        let fetched = dials.count
        _ = try? await coordinator.sendWorktreeManagement(.listRemoteMacConnections, to: host)
        #expect(dials.count > fetched)
    }

    @Test("Concurrent demand callers share one retry after a failed ordinary dial", .timeLimit(.minutes(1)))
    func demandCallersShareRetryAfterFailedOrdinaryDial() async throws {
        let clock = MutableClock()
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let gate = Gate()
        let dials = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in
                dials.increment()
                await gate.wait()
                throw URLError(.cannotConnectToHost)
            },
            now: { clock.now() }
        )
        let ordinary = Task { await coordinator.connection(for: host, wake: .whileDialing) }
        try await gate.waitUntilEntered()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let demand = Task { @MainActor in
            signal.yield(())
            return await coordinator.connection(for: host, wake: .now)
        }
        let secondDemand = Task { @MainActor in
            signal.yield(())
            return await coordinator.connection(for: host, wake: .now)
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        _ = await iterator.next()
        await gate.open()
        #expect(await ordinary.value == nil)
        #expect(await demand.value == nil)
        #expect(await secondDemand.value == nil)
        #expect(dials.count == 2, "one failed ordinary dial and one shared demand retry")
        clock.advance(by: 1)
        _ = await coordinator.connection(for: host, wake: .never)
        #expect(dials.count == 2, "the second failed dial should keep the two-second cooldown")
        clock.advance(by: 1)
        _ = await coordinator.connection(for: host, wake: .never)
        #expect(dials.count == 3)
    }

    // MARK: - Fast-nil for unpaired hosts

    @Test(.timeLimit(.minutes(1)))
    func hostWithNoRemoteDeviceIDReturnsNilWithoutNegotiating() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let counter = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fp in
                counter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
            },
            tailcatEndpoint: { _ in Issue.record("endpoint lookup should not run"); return nil },
            dialEndpoint: { _, _ in Issue.record("dial should not run"); throw Self.unreachable }
        )
        let host = Host(label: "Unpaired", baseURL: URL(string: "https://host.local:9999")!, remoteDeviceID: nil)

        let result = await coordinator.connection(for: host)

        #expect(result == nil)
        #expect(counter.count == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func hostWithRemoteDeviceIDButNoPinnedEntryReturnsNilWithoutNegotiating() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let counter = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fp in
                counter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
            },
            tailcatEndpoint: { _ in Issue.record("endpoint lookup should not run"); return nil },
            dialEndpoint: { _, _ in Issue.record("dial should not run"); throw Self.unreachable }
        )
        let host = Host(
            label: "Never paired",
            baseURL: URL(string: "https://host.local:9999")!,
            remoteDeviceID: .generate()
        )

        let result = await coordinator.connection(for: host)

        #expect(result == nil)
        #expect(counter.count == 0)
    }

    // MARK: - In-flight dedup

    @Test(.timeLimit(.minutes(1)))
    func concurrentCallsForSameHostDedupToOneNegotiation() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let gate = Gate()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fp in
                counter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
            },
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in
                await gate.wait()
                throw Self.unreachable
            }
        )

        async let first = coordinator.connection(for: host)
        async let second = coordinator.connection(for: host)

        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) { await gate.enteredCount >= 1 }
        await gate.open()

        let r1 = await first
        let r2 = await second
        #expect(r1 == nil)
        #expect(r2 == nil)
        #expect(counter.count == 1, "expected exactly one dial, factory was called \(counter.count) times")
    }

    // MARK: - Failure cooldown

    @Test("@spec REMOTE-2.38: While mobile observes a paired host that cannot connect, the application shall retry failed dials with a per-host cooldown that doubles from one second to two minutes, resets on success and permits immediate user retries.", .timeLimit(.minutes(1)))
    func observedHostBacksOffUntilReachable() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let dials = CallCounter()
        let clock = VirtualClock()
        let wallClock = MutableClock()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fp in
                dials.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
            },
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in throw Self.unreachable },
            now: { wallClock.now() }
        )
        coordinator.worktreeRetryClock = clock
        coordinator.retryTime = { clock.now.timeIntervalSinceReferenceDate }
        var updates = coordinator.worktreeUpdates(for: host, wake: .never).makeAsyncIterator()
        for (index, seconds) in [1, 2, 4, 8, 16, 32, 64, 120, 120].enumerated() {
            try #require(await updates.next() == .unavailable)
            try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(2)) {
                clock.pendingSleepCount == 1
            }
            try #require(dials.count == index + 1)
            try #require(clock.hasPendingSleep(for: TimeInterval(seconds)))
            // Correct the device clock backwards halfway through each delay.
            wallClock.advance(by: TimeInterval(seconds) / 2)
            clock.advance(by: TimeInterval(seconds))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func transientFailureReturnsNilAndRetriesAfterCooldownExpires() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let clock = MutableClock()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fp in
                counter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
            },
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in throw Self.unreachable },
            now: { clock.now() }
        )

        let first = await coordinator.connection(for: host)
        #expect(first == nil)
        #expect(counter.count == 1)

        clock.advance(by: 1)

        let second = await coordinator.connection(for: host)
        #expect(second == nil)
        #expect(counter.count == 2, "a transient failure must retry once the cooldown expires")
    }

    @Test(.timeLimit(.minutes(1)))
    func cooldownSkipsNegotiationWithoutClockAdvance() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let clock = MutableClock()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fp in
                counter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
            },
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in throw Self.unreachable },
            now: { clock.now() }
        )

        let first = await coordinator.connection(for: host)
        #expect(first == nil)
        #expect(counter.count == 1)

        let second = await coordinator.connection(for: host)
        #expect(second == nil)
        #expect(counter.count == 1, "a call within the cooldown window must fast-nil WITHOUT dialing again")
    }

    @Test(.timeLimit(.minutes(1)))
    func suspendedCoordinatorCannotNegotiateUntilAccessIsAllowed() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fingerprint in
                counter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
            },
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in throw Self.unreachable },
            connectionsAllowedInitially: false
        )

        #expect(await coordinator.connection(for: host) == nil)
        #expect(counter.count == 0)

        coordinator.setConnectionsAllowed(true)
        #expect(await coordinator.connection(for: host) == nil)
        #expect(counter.count == 1)

        coordinator.setConnectionsAllowed(false)
        #expect(await coordinator.connection(for: host) == nil)
        #expect(counter.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func rapidResumeStartsFreshAttemptInsteadOfReusingInvalidatedDial() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let gate = Gate()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fingerprint in
                counter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
            },
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in
                await gate.wait()
                throw Self.unreachable
            }
        )

        async let backgroundDial = coordinator.connection(for: host)
        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) {
            await gate.enteredCount == 1
        }

        coordinator.setConnectionsAllowed(false)
        coordinator.setConnectionsAllowed(true)
        async let foregroundDial = coordinator.connection(for: host)

        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) {
            await gate.enteredCount == 2
        }
        await gate.open()

        #expect(await backgroundDial == nil)
        #expect(await foregroundDial == nil)
        #expect(
            counter.count == 2,
            "foreground must start fresh instead of inheriting the invalidated dial"
        )
    }

    @Test("@spec REMOTE-2.31: When mobile access is suspended during a dial, the application shall synchronously invalidate the old connection and reject every awaiting caller even if access resumes before store teardown completes.", .timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func suspensionRejectsReadyDialDuringStoreTeardown(resume: Bool, provisional: Bool) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let hostA = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let hostB = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let pins = PinnedHostStore(directory: dir)
        let originalPin = try pins.get(id: #require(hostB.remoteDeviceID))
        let server = try await LoopbackSSHServer.start(hostKey: hostKey, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))
        try await ConnectionBox.withFixture { box in
            let dialGate = Gate()
            let teardownGate = Gate()
            let counter = CallCounter()
            var registrations = 0
            let coordinator = Self.makeCoordinator(
                directory: dir,
                connectionFactory: { key, fingerprint in
                    counter.increment()
                    let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
                    box.set(connection)
                    return connection
                },
                tailcatEndpoint: { _ in endpoint },
                dialEndpoint: { connection, target in
                    try await connection.connect(host: target.address, port: Int(target.port))
                }
            )
            coordinator.registerPanesStoreForTesting(
                WorktreePanesStore(driver: TeardownGatedDriver(gate: teardownGate)), hostID: hostA.id
            )
            coordinator.beforeRegistration = {
                if !provisional { await dialGate.wait() }
            }
            coordinator.stateAfterRegistration = { connection in
                registrations += 1
                let state = await connection.state
                if provisional { await dialGate.wait() }
                return state
            }
            var usedOldConnection = false
            let first = Task {
                let connection = await coordinator.connection(for: hostB)
                if let connection {
                    usedOldConnection = true
                    _ = await connection.state
                }
                return connection
            }
            var secondEntered = false
            let second = Task {
                secondEntered = true
                return await coordinator.connection(for: hostB)
            }
            do {
                try await dialGate.waitUntilEntered()
                let callerClock = ContinuousClock()
                let callerDeadline = callerClock.now.advanced(by: .seconds(10))
                while !secondEntered, callerClock.now < callerDeadline { await Task.yield() }
                #expect(secondEntered)
                #expect(counter.count == 1, "concurrent callers must share the dial")
                let oldConnection = try #require(box.get())
                coordinator.setConnectionsAllowed(false)
                if resume { coordinator.setConnectionsAllowed(true) }
                #expect(coordinator.registeredConnectionForTesting(hostID: hostB.id) == nil,
                        "suspension must remove provisional registrations synchronously")
                try await teardownGate.waitUntilEntered()
                await dialGate.open()
                #expect(await first.value == nil)
                #expect(await second.value == nil)
                #expect(!usedOldConnection, "a consumer must not use an old dial during suspension")
                #expect(registrations == (provisional ? 1 : 0), "a ready dial must not register after suspension")
                #expect(coordinator.registeredConnectionForTesting(hostID: hostB.id) == nil)
                #expect(await oldConnection.state == .closed)
                let persisted = try pins.get(id: #require(hostB.remoteDeviceID))
                #expect(persisted == originalPin)
                if !resume { #expect(await coordinator.connection(for: hostB) == nil) }
                coordinator.setConnectionsAllowed(true)
                var freshEntered = false
                let fresh = Task {
                    freshEntered = true
                    return await coordinator.connection(for: hostB)
                }
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: .seconds(10))
                while !freshEntered, clock.now < deadline { await Task.yield() }
                #expect(freshEntered)
                #expect(counter.count == 1, "resume must wait for store teardown before dialing")
                await teardownGate.open()
                let newConnection = try #require(await fresh.value)
                #expect(newConnection !== oldConnection)
                #expect(counter.count == 2, "stale completion must not impose a cooldown")
                #expect(coordinator.registeredConnectionForTesting(hostID: hostB.id) === newConnection)
                await coordinator.invalidateAll()
            } catch {
                await dialGate.open()
                await teardownGate.open()
                _ = await first.value
                _ = await second.value
                await coordinator.invalidateAll()
                throw error
            }
        }
    }

    @Test("@spec REMOTE-2.32: When a mobile connection request spans an access suspension and resume before starting its dial, the application shall reject that stale request without evicting a newer connection and allow a fresh request to negotiate.", .timeLimit(.minutes(1)), arguments: [false, true])
    func retryAwaitingStoreTeardownCannotCrossAccessGeneration(preserveNewerConnection: Bool) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostA = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let hostB = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let retryGate = Gate()
        let suspensionGate = Gate()
        let counter = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fingerprint in
                counter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
            },
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in throw Self.unreachable }
        )
        coordinator.registerPanesStoreForTesting(
            WorktreePanesStore(driver: TeardownGatedDriver(gate: suspensionGate)), hostID: hostA.id
        )
        coordinator.registerPanesStoreForTesting(
            WorktreePanesStore(driver: TeardownGatedDriver(gate: retryGate)), hostID: hostB.id
        )
        let stale = Task { await coordinator.connection(for: hostB, replacingExistingConnection: true) }
        do {
            try await retryGate.waitUntilEntered()
            coordinator.setConnectionsAllowed(false)
            coordinator.setConnectionsAllowed(true)
            try await suspensionGate.waitUntilEntered()
            await suspensionGate.open()
            let unpaired = Host(label: "Unpaired", baseURL: hostA.baseURL, remoteDeviceID: nil)
            #expect(await coordinator.connection(for: unpaired) == nil)
            let key = Curve25519.Signing.PrivateKey()
            let publicKey = try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
            let newer = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: RemoteIdentityFingerprint(of: publicKey))
            if preserveNewerConnection {
                coordinator.registerLiveConnectionForTesting(newer, hostID: hostB.id)
            }
            await retryGate.open()
            #expect(await stale.value == nil)
            #expect(counter.count == 0, "the old request must not dial after access resumes")
            if preserveNewerConnection {
                #expect(coordinator.registeredConnectionForTesting(hostID: hostB.id) === newer)
                #expect(await newer.state != .closed)
                await coordinator.invalidate(host: hostB)
            } else {
                await newer.close()
            }
            #expect(await coordinator.connection(for: hostB) == nil)
            #expect(counter.count == 1, "a new request must negotiate without a stale cooldown")
        } catch {
            await retryGate.open()
            await suspensionGate.open()
            _ = await stale.value
            await coordinator.invalidateAll()
            throw error
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func invalidateClearsCooldownAllowingImmediateRetry() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let clock = MutableClock()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fp in
                counter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
            },
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in throw Self.unreachable },
            now: { clock.now() }
        )

        let first = await coordinator.connection(for: host)
        #expect(first == nil)
        #expect(counter.count == 1)

        await coordinator.invalidate(host: host)

        let second = await coordinator.connection(for: host)
        #expect(second == nil)
        #expect(counter.count == 2, "invalidate(host:) must clear the cooldown so the very next call dials again")
    }

    @Test(.timeLimit(.minutes(1)))
    func successfulNegotiationLeavesNoCooldownForSubsequentRenegotiation() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let server = try await LoopbackSSHServer.start(hostKey: hostKey, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let clock = MutableClock()
            let dialCount = CallCounter()
            let coordinator = Self.makeCoordinator(
                directory: dir,
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                },
                tailcatEndpoint: { _ in endpoint },
                dialEndpoint: { connection, target in
                    dialCount.increment()
                    if dialCount.count != 2 {
                        throw Self.unreachable
                    }
                    try await connection.connect(host: target.address, port: Int(target.port))
                },
                now: { clock.now() }
            )

            #expect(await coordinator.connection(for: host, wake: .never) == nil)
            let negotiated = await coordinator.connection(for: host, wake: .now)
            let live = try #require(negotiated)
            #expect(counter.count == 2)

            await live.close()
            try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(5)) {
                _ = await coordinator.connection(for: host)
                return counter.count == 3
            }
            clock.advance(by: 1)
            _ = await coordinator.connection(for: host)
            #expect(counter.count == 4, "the next outage starts again at one second")
        }
    }

    @Test("@spec IOS-10.14: If a connected host never answers the attempt to open its worktree feed, then the mobile application shall close that connection so the next request dials the host again. Other feed failures shall keep the connection.", .timeLimit(.minutes(1)), arguments: [true, false])
    func unansweredFeedOpenDiscardsConnection(hostIsSilent: Bool) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: .init())
        let coordinator = Self.makeCoordinator(directory: dir)
        let connection = DirectSSHHostConnection(clientKey: .init(), expectedHostFingerprint: RemoteIdentityFingerprint(
            of: try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)))
        coordinator.registerLiveConnectionForTesting(connection, hostID: host.id)
        await coordinator.panesStoreOpenFailed(PanesStateChannelClient.ClientError.openFailed(
            hostIsSilent ? SSHChildChannelOpenError.timedOut : PanesStateChannelClient.ClientError.channelClosed),
            hostID: host.id, connection: connection)
        #expect((coordinator.registeredConnectionForTesting(hostID: host.id) == nil) == hostIsSilent)
        await connection.close()
    }

    // MARK: - Eviction on terminal state change

    @Test(.timeLimit(.minutes(1)))
    func terminalStateChangeEvictsFromRegistry() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let server = try await LoopbackSSHServer.start(hostKey: hostKey, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let coordinator = Self.makeCoordinator(
                directory: dir,
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                },
                tailcatEndpoint: { _ in endpoint },
                dialEndpoint: { connection, target in
                    try await connection.connect(host: target.address, port: Int(target.port))
                }
            )

            let negotiated = await coordinator.connection(for: host)
            let live = try #require(negotiated)
            #expect(counter.count == 1)

            await live.close()

            var again: DirectSSHHostConnection?
            try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(5)) {
                again = await coordinator.connection(for: host)
                return again !== live
            }
            #expect(counter.count == 2, "eviction should allow a fresh dial on the next call")
            await again?.close()
        }
    }

    @Test("@spec REMOTE-2.27: If a mobile connection becomes terminal or loses registration during post-connect verification, then the client shall discard it without saving connection metadata.", .timeLimit(.minutes(1)), arguments: [false, true])
    func rejectedPostConnectVerificationDoesNotRefreshPin(invalidate: Bool) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let store = PinnedHostStore(directory: dir)
        let deviceID = try #require(host.remoteDeviceID)
        let before = try #require(try store.get(id: deviceID))
        let server = try await LoopbackSSHServer.start(hostKey: hostKey, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))
        try await ConnectionBox.withFixture { box in
            let coordinator = Self.makeCoordinator(
                directory: dir,
                connectionFactory: { key, fingerprint in
                    let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
                    box.set(connection)
                    return connection
                },
                tailcatEndpoint: { _ in endpoint },
                dialEndpoint: { connection, target in
                    try await connection.connect(host: target.address, port: Int(target.port))
                }
            )
            coordinator.stateAfterRegistration = { [weak coordinator] connection in
                if invalidate {
                    await coordinator?.invalidate(host: host)
                    return .connected
                }
                await connection.close()
                return await connection.state
            }

            #expect(await coordinator.connection(for: host) == nil)
            let persisted = try store.get(id: before.id)
            #expect(persisted == before)
        }
    }

    @Test("@spec REMOTE-2.29: While a mobile dial awaits post-connect validation, concurrent callers shall await that attempt's final result rather than receive its provisional connection.", .timeLimit(.minutes(1)))
    func waitersDoNotReceiveProvisionalConnection() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let store = PinnedHostStore(directory: dir)
        let deviceID = try #require(host.remoteDeviceID)
        let original = try #require(try store.get(id: deviceID))
        let server = try await LoopbackSSHServer.start(hostKey: hostKey, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))
        try await ConnectionBox.withFixture { box in
            let gate = Gate()
            let coordinator = Self.makeCoordinator(
                directory: dir,
                connectionFactory: { key, fingerprint in
                    let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
                    box.set(connection)
                    return connection
                },
                tailcatEndpoint: { _ in endpoint },
                dialEndpoint: { connection, target in
                    try await connection.connect(host: target.address, port: Int(target.port))
                }
            )
            coordinator.stateAfterRegistration = { connection in
                await gate.wait()
                return await connection.state
            }
            let first = Task { await coordinator.connection(for: host) }
            do { try await gate.waitUntilEntered() }
            catch { await gate.open(); _ = await first.value; throw error }
            let replacement = PinnedHost(
                id: original.id, kind: original.kind,
                publicKey: try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation),
                displayName: "Repaired", pinnedAt: original.pinnedAt, pairingURL: original.pairingURL
            )
            do { try store.upsertAfterPairing(replacement) }
            catch { await gate.open(); _ = await first.value; throw error }
            var secondEntered = false
            var secondFinished = false
            let second = Task {
                secondEntered = true
                let result = await coordinator.connection(for: host)
                secondFinished = true
                return result
            }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(10))
            while !secondEntered, clock.now < deadline { await Task.yield() }
            #expect(secondEntered)
            #expect(!secondFinished)
            await gate.open()
            #expect(await first.value == nil)
            #expect(await second.value == nil)
            let persisted = try store.get(id: original.id)
            #expect(persisted == replacement)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func negotiationWhosePeerDiesImmediatelyIsNeverLeftRegisteredAsLive() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let server = try await LoopbackSSHServer.start(hostKey: hostKey, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))
        try await ConnectionBox.withFixture { box in
            let coordinator = Self.makeCoordinator(
                directory: dir,
                connectionFactory: { key, fp in
                    let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                },
                tailcatEndpoint: { _ in endpoint },
                dialEndpoint: { connection, target in
                    try await connection.connect(host: target.address, port: Int(target.port))
                    box.retain(Task {
                        try? await Task.sleep(for: .milliseconds(50))
                        await server.closeAcceptedClients()
                    })
                }
            )

            let firstResult = await coordinator.connection(for: host)

            try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) {
                guard let firstResult else { return true }
                let again = await coordinator.connection(for: host)
                return again !== firstResult
            }
        }
    }

    // MARK: - invalidate(host:) closes and evicts

    @Test(.timeLimit(.minutes(1)))
    func invalidateClosesAndEvictsTheLiveConnection() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let server = try await LoopbackSSHServer.start(hostKey: hostKey, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let coordinator = Self.makeCoordinator(
                directory: dir,
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                },
                tailcatEndpoint: { _ in endpoint },
                dialEndpoint: { connection, target in
                    try await connection.connect(host: target.address, port: Int(target.port))
                }
            )

            let negotiated = await coordinator.connection(for: host)
            let live = try #require(negotiated)
            #expect(counter.count == 1)

            await coordinator.invalidate(host: host)

            #expect(await live.state == .closed)
            let again = await coordinator.connection(for: host)
            #expect(again !== live, "invalidate must evict so the next call dials fresh")
            #expect(counter.count == 2)
            await again?.close()
        }
    }

    // MARK: - invalidateAll()

    @Test(.timeLimit(.minutes(1)))
    func invalidateAllEvictsEveryLiveConnection() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKeyA = Curve25519.Signing.PrivateKey()
        let hostKeyB = Curve25519.Signing.PrivateKey()
        let hostA = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir,
            serverKey: hostKeyA,
            baseURL: URL(string: "https://host-a.local:9998")!
        )
        let hostB = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir,
            serverKey: hostKeyB,
            baseURL: URL(string: "https://host-b.local:9999")!
        )
        let serverA = try await LoopbackSSHServer.start(hostKey: hostKeyA, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        let serverB = try await LoopbackSSHServer.start(hostKey: hostKeyB, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        defer { Task { await serverA.stop(); await serverB.stop() } }
        let fpA = RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(rawRepresentation: hostKeyA.publicKey.rawRepresentation))
        let endpoints: [RemoteIdentityFingerprint: TailcatEndpoint] = [
            fpA: TailcatEndpoint(address: "127.0.0.1", port: UInt16(serverA.port)),
            RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(rawRepresentation: hostKeyB.publicKey.rawRepresentation)): TailcatEndpoint(address: "127.0.0.1", port: UInt16(serverB.port)),
        ]
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let coordinator = Self.makeCoordinator(
                directory: dir,
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                },
                tailcatEndpoint: { endpoints[$0] },
                dialEndpoint: { connection, target in
                    try await connection.connect(host: target.address, port: Int(target.port))
                }
            )

            let liveA = try #require(await coordinator.connection(for: hostA))
            let liveB = try #require(await coordinator.connection(for: hostB))
            #expect(counter.count == 2)

            await coordinator.invalidateAll()

            #expect(await liveA.state == .closed)
            #expect(await liveB.state == .closed)

            let againA = await coordinator.connection(for: hostA)
            #expect(againA !== liveA)
            #expect(counter.count == 3)
            await againA?.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func invalidateAllEvictsInFlightAttemptWithoutRegisteringItsResult() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let server = try await LoopbackSSHServer.start(hostKey: hostKey, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let gate = Gate()
            let coordinator = Self.makeCoordinator(
                directory: dir,
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                },
                tailcatEndpoint: { _ in endpoint },
                dialEndpoint: { connection, target in
                    await gate.wait()
                    try await connection.connect(host: target.address, port: Int(target.port))
                }
            )

            async let negotiated = coordinator.connection(for: host)

            do {
                try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) { await gate.enteredCount >= 1 }
            } catch {
                await gate.open()
                throw error
            }
            await coordinator.invalidateAll()
            await gate.open()

            let result = await negotiated
            #expect(result == nil, "a connection invalidated mid-dial via invalidateAll must never be handed back")
            #expect(counter.count == 1, "invalidateAll must not itself trigger a second dial")

            let firstConnection = try #require(box.get())
            #expect(await firstConnection.state == .closed, "the in-flight dial's result must be closed, not left dangling")

            let again = await coordinator.connection(for: host)
            #expect(counter.count == 2, "a fresh call after invalidateAll must dial again")
            #expect(again !== firstConnection)
            await again?.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func invalidateAllClearsCooldownAllowingImmediateRetry() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            connectionFactory: { key, fp in
                counter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
            },
            tailcatEndpoint: { _ in Self.dummyEndpoint },
            dialEndpoint: { _, _ in throw Self.unreachable }
        )

        let first = await coordinator.connection(for: host)
        #expect(first == nil)
        #expect(counter.count == 1)

        await coordinator.invalidateAll()

        let second = await coordinator.connection(for: host)
        #expect(second == nil)
        #expect(counter.count == 2, "invalidateAll must clear the cooldown so the very next call dials again")
    }

    // MARK: - isPaired(_:)

    @Test(.timeLimit(.minutes(1)))
    func isPairedFalseForHostWithNoRemoteDeviceID() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let coordinator = Self.makeCoordinator(directory: dir)
        let host = Host(label: "Unpaired", baseURL: URL(string: "https://host.local:9999")!, remoteDeviceID: nil)

        #expect(!coordinator.isPaired(host))
    }

    @Test(.timeLimit(.minutes(1)))
    func isPairedFalseForRemoteDeviceIDWithNoPinnedEntry() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let coordinator = Self.makeCoordinator(directory: dir)
        let host = Host(
            label: "Never paired",
            baseURL: URL(string: "https://host.local:9999")!,
            remoteDeviceID: .generate()
        )

        #expect(!coordinator.isPaired(host))
    }

    @Test(.timeLimit(.minutes(1)))
    func isPairedTrueForHostWithMatchingPinnedEntry() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let coordinator = Self.makeCoordinator(directory: dir)

        #expect(coordinator.isPaired(host))
    }

    // MARK: - invalidate(host:) mid-dial

    @Test("@spec REMOTE-2.26: When a mobile dial is invalidated before it becomes usable, the application shall discard its connection without saving refreshed connection metadata.", .timeLimit(.minutes(1)))
    func invalidateDuringInFlightNegotiationEvictsOnCompletionRatherThanRegistering() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let store = PinnedHostStore(directory: dir)
        let deviceID = try #require(host.remoteDeviceID)
        let before = try #require(try store.get(id: deviceID))
        let server = try await LoopbackSSHServer.start(hostKey: hostKey, userAuthDelegate: { AcceptAllSSHUserAuthDelegate() })
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let gate = Gate()
            let coordinator = Self.makeCoordinator(
                directory: dir,
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                },
                tailcatEndpoint: { _ in endpoint },
                dialEndpoint: { connection, target in
                    await gate.wait()
                    try await connection.connect(host: target.address, port: Int(target.port))
                }
            )

            async let negotiated = coordinator.connection(for: host)

            do {
                try await gate.waitUntilEntered()
            } catch {
                await gate.open()
                throw error
            }
            await coordinator.invalidate(host: host)
            await gate.open()

            let result = await negotiated
            let persisted = try store.get(id: before.id)
            #expect(persisted == before)
            #expect(result == nil, "a connection invalidated mid-dial must never be handed back to the caller")
            #expect(counter.count == 1)

            let firstConnection = try #require(box.get())
            #expect(await firstConnection.state == .closed)

            let again = await coordinator.connection(for: host)
            #expect(counter.count == 2)
            let secondConnection = try #require(again)
            #expect(secondConnection !== firstConnection)
            await secondConnection.close()
        }
    }

    // MARK: - Stale eviction guard

    @Test("The host picker refreshes key exchange status on registration and eviction before a pane snapshot arrives")
    func hostPickerObservesKeyExchangeChanges() throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let coordinator = Self.makeCoordinator(directory: dir)
        let key = Curve25519.Signing.PrivateKey()
        let fingerprint = RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation))
        let connection = DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
        let changes = CallCounter()
        func observeStatus() {
            withObservationTracking {
                _ = coordinator.classicalKeyExchangeNotice(for: host.id)
            } onChange: { changes.increment() }
        }
        observeStatus()
        coordinator.registerLiveConnectionForTesting(connection, hostID: host.id)
        #expect(changes.count == 1)
        observeStatus()
        coordinator.evict(hostID: host.id, connectionIdentity: ObjectIdentifier(connection))
        #expect(changes.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func staleTerminalNotificationDoesNotEvictANewerConnection() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let coordinator = Self.makeCoordinator(directory: dir)
        let staleKey = Curve25519.Signing.PrivateKey()
        let staleFingerprint = RemoteIdentityFingerprint(
            of: try RemoteIdentityPublicKey(rawRepresentation: staleKey.publicKey.rawRepresentation)
        )
        let stale = DirectSSHHostConnection(clientKey: staleKey, expectedHostFingerprint: staleFingerprint)
        let newer = DirectSSHHostConnection(clientKey: staleKey, expectedHostFingerprint: staleFingerprint)

        coordinator.registerLiveConnectionForTesting(newer, hostID: host.id)
        coordinator.evict(hostID: host.id, connectionIdentity: ObjectIdentifier(stale))

        let result = await coordinator.connection(for: host)
        #expect(result === newer, "a stale connection's terminal notification must not evict a newer, live connection")
    }

    // MARK: - Helpers

    private nonisolated static let unreachable = NSError(domain: "RemoteConnectionCoordinatorTests", code: -1)
    private nonisolated static let dummyEndpoint = TailcatEndpoint(address: "127.0.0.1", port: 1)

    private static func makeCoordinator(
        directory: URL,
        connectionFactory: (@Sendable (Curve25519.Signing.PrivateKey, RemoteIdentityFingerprint) -> DirectSSHHostConnection)? = nil,
        tailcatEndpoint: @escaping TailcatHostDialer.EndpointLookup = { _ in nil },
        dialEndpoint: @escaping @Sendable (DirectSSHHostConnection, TailcatEndpoint) async throws -> Void = { _, _ in throw RemoteConnectionCoordinatorTests.unreachable },
        wake: @escaping TailcatHostDialer.Wake = { _ in false },
        now: @escaping @Sendable () -> Date = { Date() },
        connectionsAllowedInitially: Bool = true
    ) -> RemoteConnectionCoordinator {
        let coordinator = RemoteConnectionCoordinator(
            directory: directory,
            connectionFactory: connectionFactory,
            tailcatEndpoint: tailcatEndpoint,
            dialEndpoint: dialEndpoint,
            wake: wake,
            wakeRetryDelay: {},
            now: now,
            connectionsAllowedInitially: connectionsAllowedInitially
        )
        coordinator.retryTime = { now().timeIntervalSinceReferenceDate }
        return coordinator
    }

    @Test("""
    @spec IOS-7.14: When a paired host's `RemoteHostPresentation` is fetched, `RemoteConnectionCoordinator` shall cache it persistently by `host.id` across reconnects, return the cached presentation immediately while refreshing asynchronously in the background, and wake sleeping `RemoteWorktreeUpdates` retry loops immediately when a connection registers.
    """, .timeLimit(.minutes(1)))
    func persistentPresentationCachingAndImmediateWorktreeRetryWake() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let pres1 = RemoteHostPresentation(
            ghosttyConfig: "font-size = 14\nbackground = #111111\n",
            keybindings: GhosttyKeybindingsResponse(bindings: [:])
        )
        let pres2 = RemoteHostPresentation(
            ghosttyConfig: "font-size = 16\nbackground = #222222\n",
            keybindings: GhosttyKeybindingsResponse(bindings: [:])
        )
        let presentationBox = LockedValueBox(pres1)
        let rpcCount = CallCounter()
        let server = try await LoopbackSSHServer.start(
            hostKey: hostKey,
            userAuthDelegate: { AcceptAllSSHUserAuthDelegate() }
        ) { child, _ in
            child.eventLoop.makeCompletedFuture {
                try child.pipeline.syncOperations.addHandler(PresentationAndPanesMockHandler(
                    presentation: {
                        rpcCount.increment()
                        return presentationBox.get()
                    }
                ))
            }
        }
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))
        let allowDial = LockedValueBox(true)
        let makeTestCoordinator = {
            Self.makeCoordinator(
                directory: dir,
                tailcatEndpoint: { _ in endpoint },
                dialEndpoint: { connection, target in
                    guard allowDial.get() else { throw Self.unreachable }
                    try await connection.connect(host: target.address, port: Int(target.port))
                }
            )
        }

        // 1. Initial fetch populates memory + disk cache.
        let firstCoord = makeTestCoordinator()
        defer { Task { await firstCoord.invalidateAll() } }
        #expect(firstCoord.cachedPresentation(for: host) == nil)
        let fetched = await firstCoord.presentation(for: host)
        #expect(fetched == pres1)
        #expect(rpcCount.count == 1)

        // Survives invalidate (reconnect) and returns cached immediately while refreshing asynchronously.
        await firstCoord.invalidate(host: host)
        #expect(firstCoord.cachedPresentation(for: host) == pres1)
        presentationBox.set(pres2)
        let immediateAfterInvalidate = await firstCoord.presentation(for: host)
        #expect(immediateAfterInvalidate == pres1)
        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(5)) {
            firstCoord.cachedPresentation(for: host) == pres2
        }
        await firstCoord.flushPresentationPersistenceForTesting()

        // Survives cold restart via disk cache on a brand new coordinator pointed at `dir`.
        let secondCoord = makeTestCoordinator()
        defer { Task { await secondCoord.invalidateAll() } }
        #expect(secondCoord.cachedPresentation(for: host) == pres2)

        // Park the fallback retry on a clock that never advances. Only the
        // connection registration can wake this subscription to deliver a snapshot.
        let retryClock = VirtualClock()
        secondCoord.worktreeRetryClock = retryClock
        allowDial.set(false)
        let updates = secondCoord.worktreeUpdates(for: host, wake: .never)
        var iterator = updates.makeAsyncIterator()
        let firstUpdate = await iterator.next()
        try #require(firstUpdate == .unavailable)
        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10), stage: "retry parked") {
            retryClock.pendingSleepCount == 1
        }

        // Now allow dialing and wake via connection(for: host, wake: .now).
        allowDial.set(true)
        _ = try #require(await secondCoord.connection(for: host, wake: .now))
        let secondUpdate = await iterator.next()
        guard case .frame(.snapshot) = secondUpdate else {
            Issue.record("expected live snapshot after registration, got \(String(describing: secondUpdate))")
            return
        }

        // 3. MultiHostFeed.wake(host) returns live without 200ms polling or 1s retry sleep.
        let feed = MultiHostFeed(coordinator: secondCoord)
        feed.setHosts([host])
        let feedWakeStart = ContinuousClock.now
        let woke = await feed.wake(host)
        let feedWakeElapsed = feedWakeStart.duration(to: .now)
        #expect(woke)
        #expect(feed.state.isLive(host.id))
        #expect(feedWakeElapsed < Duration.seconds(2))

        // forget(_:) removes persistent presentation cache.
        try await secondCoord.forget(host)
        #expect(secondCoord.cachedPresentation(for: host) == nil)
    }
}

// MARK: - Shared test helpers (also used by `RemoteConnectionReconnectTests`)

enum RemoteConnectionTestSupport {
    static func makeTempDirectory() throws -> URL {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makePairedHost(
        directory: URL,
        serverKey: Curve25519.Signing.PrivateKey? = nil,
        baseURL: URL = URL(string: "https://host.local:9999")!
    ) throws -> Host {
        let hostKey = serverKey ?? Curve25519.Signing.PrivateKey()
        let hostPublicKey = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let remoteDeviceID = RemoteDeviceID.generate()
        let pinnedStore = PinnedHostStore(directory: directory)
        try pinnedStore.add(PinnedHost(
            id: remoteDeviceID,
            kind: .mac,
            publicKey: hostPublicKey,
            displayName: "Test host",
            pinnedAt: Date(),
            pairingURL: baseURL
        ))
        return Host(
            label: "Test host",
            baseURL: baseURL,
            remoteDeviceID: remoteDeviceID
        )
    }

    static func pollUntil(
        timeout: Duration,
        interval: Duration = .milliseconds(50),
        stage: @autoclosure () -> String = "",
        condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: interval)
        }
        throw PollTimeout(timeout: timeout, stage: stage())
    }

    struct PollTimeout: Error, CustomStringConvertible {
        let timeout: Duration
        var stage: String = ""
        var description: String {
            stage.isEmpty
                ? "pollUntil timed out after \(timeout)"
                : "pollUntil timed out after \(timeout) at stage: \(stage)"
        }
    }
}

final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    func increment() { lock.lock(); _count += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date = Date()) {
        self.current = date
    }

    func now() -> Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock()
    }
}

private final class ConnectionBox: @unchecked Sendable {
    @MainActor
    static func withFixture(_ body: @MainActor (ConnectionBox) async throws -> Void) async rethrows {
        let box = ConnectionBox()
        do {
            try await body(box)
        } catch {
            await box.close()
            throw error
        }
        await box.close()
    }

    private let lock = NSLock()
    private var clients: [DirectSSHHostConnection] = []
    private var tasks: [Task<Void, Never>] = []

    func set(_ connection: DirectSSHHostConnection) {
        lock.withLock { clients.append(connection) }
    }

    func get() -> DirectSSHHostConnection? {
        lock.withLock { clients.last }
    }

    func retain(_ task: Task<Void, Never>) {
        lock.withLock { tasks.append(task) }
    }

    private func close() async {
        let owned = lock.withLock {
            let owned = (clients: clients, tasks: tasks)
            clients.removeAll()
            tasks.removeAll()
            return owned
        }
        for task in owned.tasks { task.cancel() }
        for task in owned.tasks { await task.value }
        for client in owned.clients {
            await client.setOnStateChange(nil)
            await client.close()
        }
    }
}

private struct TeardownGatedDriver: PanesStateChannelDriver {
    let gate: Gate
    func open() async throws {}
    func close() {}
    func shutdown() async { await gate.wait() }
}

private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var enteredCount = 0

    func wait() async {
        enteredCount += 1
        if opened { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func waitUntilEntered() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while enteredCount == 0 {
            guard clock.now < deadline else { throw URLError(.timedOut) }
            await Task.yield()
        }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private final class LockedValueBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ next: Value) { lock.withLock { value = next } }
}

/// Minimal SSH child channel handler answering uncompressed v1 `worktree-management`
/// `.hostPresentation` RPCs and `panes-state` snapshots (rejecting v2/v3 compressed tiers).
private final class PresentationAndPanesMockHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private let presentation: @Sendable () -> RemoteHostPresentation
    private var activeSubsystem: String?
    private var inboundBuffer = Data()

    init(presentation: @escaping @Sendable () -> RemoteHostPresentation) {
        self.presentation = presentation
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let req = event as? SSHChannelRequestEvent.SubsystemRequest else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        switch req.subsystem {
        case SSHChannelTypeNames.worktreeManagement:
            activeSubsystem = req.subsystem
            if req.wantReply { context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
        case SSHChannelTypeNames.panesState:
            activeSubsystem = req.subsystem
            if req.wantReply { context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
            if let body = try? JSONEncoder().encode(PanesStateMessage.snapshot([])) {
                writeLengthPrefixed(body, context: context)
            }
        default:
            if req.wantReply { context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
            context.close(promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard activeSubsystem == SSHChannelTypeNames.worktreeManagement else { return }
        let sshData = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = sshData.data else { return }
        inboundBuffer.append(contentsOf: buffer.readableBytesView)
        while inboundBuffer.count >= 4 {
            let len = inboundBuffer.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard inboundBuffer.count >= 4 + Int(len) else { break }
            let frame = Data(inboundBuffer.dropFirst(4).prefix(Int(len)))
            inboundBuffer.removeFirst(4 + Int(len))
            if let request = try? JSONDecoder().decode(WorktreeManagementRequest.self, from: frame) {
                let response: WorktreeManagementResponse
                switch request {
                case .hostPresentation:
                    response = .hostPresentation(presentation())
                default:
                    response = .ok
                }
                if let responseBytes = try? JSONEncoder().encode(response) {
                    writeLengthPrefixed(responseBytes, context: context)
                }
            }
        }
    }

    private func writeLengthPrefixed(_ body: Data, context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: 4 + body.count)
        buffer.writeInteger(UInt32(body.count), endianness: .big)
        buffer.writeBytes(body)
        let sshData = SSHChannelData(type: .channel, data: .byteBuffer(buffer))
        context.writeAndFlush(wrapOutboundOut(sshData), promise: nil)
    }
}
#endif
