import CryptoKit
import Foundation
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyTestSupport
import Testing
@testable import Graftty
@testable import GrafttyKit

@Suite("RemoteMacConnectionRegistry")
@MainActor
struct RemoteMacConnectionRegistryTests {
    @Test("@spec REMOTE-12.21: If a saved Mac's fingerprint differs from its current pin, then the application shall report a host-key mismatch that requires pairing before any Tailcat or direct SSH connect.", .timeLimit(.minutes(1)), arguments: [RemoteHostTransport.tailcat, .directSSH])
    func rotatedPinFailsBeforeDialing(transport: RemoteHostTransport) async throws {
        var remote = try makeRemoteMac()
        remote.transport = transport
        remote.directEndpoint = try DirectSSHEndpoint(host: "studio.local", port: 8801)
        remote.fingerprint = try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x33, count: 32))
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x62, count: 32))
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pins = PinnedHostStore(directory: directory)
        let pin = PinnedHost(
            id: remote.id, kind: .mac,
            publicKey: try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation),
            displayName: remote.label, pinnedAt: remote.addedAt,
            pairingURL: URL(string: "tailcat:")!
        )
        try pins.add(pin)
        let connection = FakeRemoteMacHostConnection()
        let registry = makeRegistry(
            pinnedHostProvider: { try? pins.get(id: $0) },
            directConnectionFactory: { _, _ in connection }
        )
        let store = RemoteMacStore(storeURL: directory.appendingPathComponent("remote-macs.json"))
        try store.add(remote)
        let model = RemoteMacsModel(
            store: store, connectionRegistry: registry,
            maintenancePins: pins
        )
        await model.loadSavedRemotes()
        await #expect(throws: PinnedHostKeyError.hostKeyMismatch(expected: remote.fingerprint, offered: pin.fingerprint)) {
            _ = try await model.connect(to: remote)
        }
        #expect(await connection.dialCallCount == 0)
        #expect(await connection.directEndpoints.isEmpty)
        #expect(registry.activeConnectionCount == 0)
        #expect(model.connectionState(for: RemoteMacIdentity(remote)) == .needsPairing)
    }

    @Test("""
    @spec REMOTE-12.5: When the user connects to a saved Remote Mac, the \
    application shall dial its saved Tailcat endpoint, refresh its pin \
    metadata, and open the remote pane-state and pane-control environment.
    """)
    func successfulConnectDialsTailcatAndOpensPaneEnvironment() async throws {
        let hostKey = Curve25519.Signing.PrivateKey()
        let hostPublicKey = try RemoteIdentityPublicKey(
            rawRepresentation: hostKey.publicKey.rawRepresentation
        )
        let remote = RemoteMac(
            id: RemoteDeviceID(value: "studio-mac"),
            label: "Studio Mac",
            fingerprint: RemoteIdentityFingerprint(of: hostPublicKey),
            transport: .tailcat
        )
        let pinned = PinnedHost(
            id: remote.id,
            kind: .mac,
            publicKey: hostPublicKey,
            displayName: remote.label,
            pinnedAt: Date(timeIntervalSince1970: 1_700_000_000),
            pairingURL: URL(string: "tailcat:")!
        )
        let connection = FakeRemoteMacHostConnection()
        let updatedPin = CapturedPinnedHost()
        let registry = makeRegistry(
            pinnedHostProvider: { _ in pinned },
            pinnedHostUpdater: { updatedPin.record($0) },
            directConnectionFactory: { _, _ in connection }
        )

        let entry = try await registry.connect(to: remote)

        #expect(entry.identity == RemoteMacIdentity(remote))
        #expect(await connection.dialCallCount == 1)
        #expect(entry.paneEnvironment.worktreePanesStore != nil)
        #expect(entry.paneEnvironment.paneControlClient != nil)
        #expect(updatedPin.value?.lastConnectedAt != nil)
    }

    @Test("@spec PERF-1.78: When RemoteMacConnectionRegistry loads a missing HostSnapshotCache resume seed, it shall read off @MainActor and cache the negative hit until a seed is cleared or recorded.")
    func resumeSeedLoadsOffMainActorAndCachesNegativeHits() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent("resume-neg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = HostSnapshotCache(directory: dir)
        let registry = RemoteMacConnectionRegistry(snapshotCache: cache)
        let deviceID = RemoteDeviceID(value: "missing-host")

        // First lookup misses disk and caches the negative hit.
        #expect(await registry.resumeSeed(for: deviceID) == nil)

        // Writing a seed directly to disk does not cause a re-read while negative hit is cached.
        let seed = PanesStateResumeSeed(revision: "rev-1", rows: [], sidebar: nil)
        try cache.saveResumeState(seed, for: deviceID)
        #expect(await registry.resumeSeed(for: deviceID) == nil)

        // Clearing invalidates the negative-hit cache so subsequent lookup loads from disk.
        registry.clearResumeSeed(for: deviceID)
        #expect(await registry.resumeSeed(for: deviceID) == seed)
    }

    @Test("@spec REMOTE-2.13: When the Mac application connects to a paired Mac host, it shall return the ready connection without blocking on wake-address discovery and shall asynchronously request the host's separately signed wake addresses and save them with the refreshed pin while the connection remains current.", .timeLimit(.minutes(1)))
    func connectSavesSignedWakeAddressesAsynchronously() async throws {
        let (remote, pinned, advertisement) = try wakeableMacFixture()
        let gate = DialGate()
        let connection = FakeRemoteMacHostConnection(
            wakeOnLAN: FakeWakeOnLANDriver(advertisement: advertisement, gate: gate)
        )
        let updatedPin = CapturedPinnedHost()
        let registry = makeRegistry(
            pinnedHostProvider: { _ in pinned },
            pinnedHostUpdater: { updatedPin.record($0) },
            directConnectionFactory: { _, _ in connection }
        )

        var learnedWake: [RemoteMacIdentity] = []
        registry.onWakeOnLANLearned = { learnedWake.append($0) }

        // connect(to:) must return while the WoL query is still blocked.
        _ = try await registry.connect(to: remote)
        #expect(updatedPin.value?.lastConnectedAt != nil)
        #expect(updatedPin.value?.wakeOnLAN == nil)
        #expect(learnedWake.isEmpty)

        await gate.waitUntilDialStarted()
        await gate.releaseDial()

        let deadline = ContinuousClock.now + .seconds(2)
        while updatedPin.value?.wakeOnLAN != advertisement || learnedWake.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(updatedPin.value?.wakeOnLAN == advertisement)
        #expect(learnedWake == [RemoteMacIdentity(remote)])
        await registry.disconnectAndWait(identity: RemoteMacIdentity(remote))
    }

    @Test("A disconnect during the asynchronous wake-address query does not save stale wake metadata", .timeLimit(.minutes(1)))
    func disconnectedDuringWakeQuerySavesNoWakeMetadata() async throws {
        let (remote, pinned, advertisement) = try wakeableMacFixture()
        let gate = DialGate()
        let connection = FakeRemoteMacHostConnection(
            wakeOnLAN: FakeWakeOnLANDriver(advertisement: advertisement, gate: gate)
        )
        let updatedPin = CapturedPinnedHost()
        let registry = makeRegistry(
            pinnedHostProvider: { _ in pinned },
            pinnedHostUpdater: { updatedPin.record($0) },
            directConnectionFactory: { _, _ in connection }
        )

        _ = try await registry.connect(to: remote)
        await gate.waitUntilDialStarted()
        await registry.disconnectAndWait(identity: RemoteMacIdentity(remote))
        await gate.releaseDial()
        try await Task.sleep(for: .milliseconds(30))

        #expect(updatedPin.value?.wakeOnLAN == nil)
        #expect(registry.activeConnectionCount == 0)
    }

    private func wakeableMacFixture() throws -> (RemoteMac, PinnedHost, WakeOnLANAdvertisement) {
        let hostKey = Curve25519.Signing.PrivateKey()
        let hostPublicKey = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let remote = RemoteMac(
            id: RemoteDeviceID(value: "studio-mac"),
            label: "Studio Mac",
            fingerprint: RemoteIdentityFingerprint(of: hostPublicKey),
            transport: .tailcat
        )
        let pinned = PinnedHost(
            id: remote.id, kind: .mac, publicKey: hostPublicKey, displayName: remote.label,
            pinnedAt: Date(timeIntervalSince1970: 1_700_000_000), pairingURL: URL(string: "tailcat:")!
        )
        let advertisement = try WakeOnLANAdvertisement(
            hostDeviceID: remote.id,
            targets: [WakeOnLANTarget(macAddress: "02:00:5e:00:53:01", ipv4Address: "192.168.1.20")],
            signingKey: hostKey
        )
        return (remote, pinned, advertisement)
    }

    @Test("An unreachable Tailcat host error tells the user how to recover")
    func runnerUnreachableExplainsRecovery() throws {
        let error = RemoteMacConnectionRegistry.ConnectionError.runnerUnreachable(RemoteMacIdentity(try makeRemoteMac()))
        #expect(error.localizedDescription.contains("invite"))
        #expect(!error.localizedDescription.contains("error 0"))
    }

    @Test("""
    @spec REMOTE-12.6: While connection setup or a live connection already \
    exists for a Remote Mac identity, repeated connect requests shall reuse \
    that one connection rather than dial another transport.
    """)
    func connectReusesInflightAndActiveConnection() async throws {
        let gate = DialGate()
        let connection = FakeRemoteMacHostConnection(dialGate: gate)
        let registry = makeRegistry(directConnectionFactory: { _, _ in connection })
        let remote = try makeRemoteMac()

        let first = Task { try await registry.connect(to: remote) }
        await gate.waitUntilDialStarted()
        let second = Task { try await registry.connect(to: remote) }
        await Task.yield()
        #expect(await connection.dialCallCount == 1)

        await gate.releaseDial()
        let firstEntry = try await first.value
        let secondEntry = try await second.value
        let activeEntry = try await registry.connect(to: remote)

        #expect(firstEntry.id == secondEntry.id)
        #expect(activeEntry.id == firstEntry.id)
        #expect(await connection.dialCallCount == 1)
        #expect(registry.activeConnectionCount == 1)
    }

    @Test("""
    @spec REMOTE-22.37: When a caller cancels while sharing another caller's connection attempt, the application shall reject the cancelled caller without cancelling the shared connection.
    """)
    func cancelledSharedWaiterPreservesOwner() async throws {
        let gate = DialGate()
        let connection = FakeRemoteMacHostConnection(dialGate: gate)
        let registry = makeRegistry(directConnectionFactory: { _, _ in connection })
        let remote = try makeRemoteMac()
        let owner = Task { try await registry.connect(to: remote) }
        await gate.waitUntilDialStarted()
        var waiterEntered = false
        let waiter = Task {
            waiterEntered = true
            return try await registry.connect(to: remote)
        }
        while !waiterEntered { await Task.yield() }
        waiter.cancel()
        await gate.releaseDial()
        let entry = try await owner.value
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(registry.activeConnectionCount == 1)
        #expect(try await registry.connect(to: remote).id == entry.id)
        #expect(await connection.closeCount == 0)
    }

    @Test("a replacement request upgrades an ordinary in-flight connection attempt")
    func replacementUpgradesOrdinaryInflightAttempt() async throws {
        let gate = DialGate()
        let firstConnection = FakeRemoteMacHostConnection(dialGate: gate)
        let replacementConnection = FakeRemoteMacHostConnection()
        let connections = RemoteMacConnectionSequence([
            firstConnection,
            replacementConnection,
        ])
        let registry = makeRegistry(directConnectionFactory: { _, _ in connections.next() })
        let remote = try makeRemoteMac()

        let ordinary = Task { try await registry.connect(to: remote) }
        await gate.waitUntilDialStarted()
        let replacement = Task {
            try await registry.connect(
                to: remote,
                replacingExistingHostConnection: true
            )
        }
        await gate.releaseDial()

        await #expect(throws: CancellationError.self) {
            _ = try await ordinary.value
        }
        _ = try await replacement.value
        #expect(await firstConnection.closeCount == 1)
        #expect(await replacementConnection.dialCallCount == 1)
    }

    @Test("entry opens terminal sessions on demand and threads attach options")
    func entryOpensTerminalSessionsOnDemand() async throws {
        let connection = FakeRemoteMacHostConnection()
        let registry = makeRegistry(directConnectionFactory: { _, _ in connection })
        let entry = try await registry.connect(to: try makeRemoteMac())

        let grid = try DisplayGrid(cols: 120, rows: 40)
        let hello = TerminalAttachHello(
            clientID: DisplayClientID("mac-client"),
            kind: .mac,
            role: .interactive,
            visible: false,
            cols: 120,
            rows: 40
        )
        let resume = TerminalResumeCursor(incarnation: 7, mutationEpoch: 3, lastSeq: 4096)
        _ = try await registry.openTerminalSession(
            identity: entry.identity,
            sessionName: "main",
            preferPaged: true,
            initialGrid: grid,
            hello: hello,
            visibility: .hidden,
            resume: resume,
            passThroughBinaryPaging: true
        )

        #expect(await connection.openedTerminalSessions == ["main"])
        let recorded = try #require(await connection.openedTerminalRequests.last)
        #expect(recorded.initialGrid == grid)
        #expect(recorded.hello == hello)
        #expect(recorded.visibility == .hidden)
        #expect(recorded.resume == resume)
        #expect(recorded.passThroughBinaryPaging == true)
    }

    @Test("empty pane environment fails connection and closes transport")
    func emptyPaneEnvironmentFailsConnectionAndClosesTransport() async throws {
        let connection = FakeRemoteMacHostConnection()
        let remote = try makeRemoteMac()
        let registry = makeRegistry(
            directConnectionFactory: { _, _ in connection },
            paneEnvironmentBuilder: { _, _, _ in .empty }
        )

        await #expect(throws: RemoteMacConnectionRegistry.ConnectionError.paneEnvironmentUnavailable(RemoteMacIdentity(remote))) {
            _ = try await registry.connect(to: remote)
        }

        #expect(await connection.closeCount == 1)
        #expect(registry.activeConnectionCount == 0)
    }

    @Test("dial failure closes the allocated transport")
    func dialFailureClosesAllocatedTransport() async throws {
        let connection = FakeRemoteMacHostConnection()
        let registry = makeRegistry(
            directConnectionFactory: { _, _ in connection },
            tailcat: .init(
                endpoint: { _ in TailcatEndpoint(address: "studio-tailcat", port: 8801) },
                saveEndpoint: { _, _ in },
                dial: { _, _ in throw URLError(.cannotConnectToHost) },
                query: { _ in nil }
            )
        )

        await #expect(throws: (any Error).self) {
            _ = try await registry.connect(to: makeRemoteMac())
        }

        #expect(await connection.closeCount == 1)
        #expect(registry.activeConnectionCount == 0)
    }

    @Test("disconnect rejects and closes a cancellation-insensitive late success")
    func disconnectRejectsLateSuccess() async throws {
        let gate = DialGate()
        let connection = FakeRemoteMacHostConnection(dialGate: gate)
        let remote = try makeRemoteMac()
        let registry = makeRegistry(directConnectionFactory: { _, _ in connection })

        let connectTask = Task { try await registry.connect(to: remote) }
        await gate.waitUntilDialStarted()
        registry.disconnect(identity: RemoteMacIdentity(remote))
        await gate.releaseDial()

        await #expect(throws: CancellationError.self) {
            _ = try await connectTask.value
        }
        #expect(await connection.closeCount == 1)
        #expect(registry.activeConnectionCount == 0)
    }

    @Test("terminal connection state evicts only the matching live entry")
    func terminalStateEvictsLiveEntry() async throws {
        let connection = FakeRemoteMacHostConnection()
        let registry = makeRegistry(directConnectionFactory: { _, _ in connection })
        let remote = try makeRemoteMac()
        _ = try await registry.connect(to: remote)
        #expect(registry.activeConnectionCount == 1)

        await connection.transition(to: .failed(reason: "Tailcat closed"))
        for _ in 0..<20 where registry.activeConnectionCount != 0 {
            await Task.yield()
        }

        #expect(registry.activeConnectionCount == 0)
        await #expect(throws: RemoteMacConnectionRegistry.ConnectionError.notConnected(RemoteMacIdentity(remote))) {
            _ = try await registry.openTerminalSession(
                identity: RemoteMacIdentity(remote),
                sessionName: "main"
            )
        }
    }

    @Test("@spec REMOTE-6.19: If a connected Mac's panes-state feed fails, then the application shall report the feed as unhealthy while retaining the host connection and its terminal, pane-control, and team channels.", .timeLimit(.minutes(1)))
    func panesStateRecoveryPreservesLiveEntryAndFencesOldCallbacks() async throws {
        let snapshots = RemoteMacSnapshotEmitter()
        let closes = RemoteMacPaneCloseEmitter()
        let ownerSnapshots = RemoteMacSnapshotEmitter()
        let ownerCloses = RemoteMacPaneCloseEmitter()
        let recorder = RemoteMacSnapshotRecorder()
        let connection = FakeRemoteMacHostConnection(
            snapshotEmitter: snapshots, paneCloseEmitter: closes
        )
        let stateRecorder = RemoteMacConnectionStateRecorder()
        let registry = makeRegistry(
            directConnectionFactory: { _, _ in connection },
            paneEnvironmentBuilder: { host, onSnapshot, onClosed in
                ownerSnapshots.install(onSnapshot)
                ownerCloses.install(onClosed)
                return await RemoteMacPaneEnvironment.build(
                    remoteHost: host, onSnapshot: onSnapshot, onClosed: onClosed)
            },
            onPaneSnapshot: { identity, rows in recorder.record(identity: identity, snapshot: rows) }
        )
        registry.onConnectionStateChange = { identity, state in
            stateRecorder.record(identity: identity, state: state)
        }
        let remote = try makeRemoteMac()
        let identity = RemoteMacIdentity(remote)
        defer { registry.disconnect(identity: identity) }
        let original = try await registry.connect(to: remote)
        let originalStore = try #require(original.paneEnvironment.worktreePanesStore)
        let control = try #require(original.paneEnvironment.paneControlClient)
        let terminal = try #require(
            try await registry.openTerminalSession(identity: identity, sessionName: "retained") as? FakeWebSocketClient)
        try await terminal.send(.text("before-recovery"))
        #expect(try await terminal.receive() == .text("before-recovery"))
        let oldRows = [makeWorktreeSnapshot(path: "/removed")]
        await snapshots.emit(oldRows)
        await recorder.waitForCount(1)

        let failures = RemoteMacTestEvents<String>()
        var feedFailures: [String] = []
        registry.onPaneFeedFailure = { failedIdentity, reason in
            #expect(failedIdentity == identity)
            feedFailures.append(reason)
            failures.send(reason)
        }
        await closes.emit("relay-ended")
        #expect(await failures.next() == "panes-state channel closed")
        #expect(registry.activeConnectionCount == 1)
        #expect(stateRecorder.states.isEmpty)
        #expect(await connection.closeCount == 0)
        #expect(try await registry.sendPaneControl(identity: identity, request: .equalize(target: "retained")) == .ok)

        let recovery = Task { try await registry.renewPaneFeed(identity: identity) }
        await snapshots.waitUntilInstalled(2)
        await closes.waitUntilInstalled(2)
        let freshRows = [makeWorktreeSnapshot(path: "/added")]
        await snapshots.emit(freshRows)
        try await recovery.value
        let recovered = try await registry.connect(to: remote)
        let recoveredStore = try #require(recovered.paneEnvironment.worktreePanesStore)
        #expect(recovered.id == original.id)
        #expect((recovered.connection as? FakeRemoteMacHostConnection) === connection)
        #expect(recoveredStore !== originalStore)
        #expect(recovered.paneEnvironment.paneControlClient === control)
        #expect(await registry.panesSnapshot(for: identity) == .snapshot(freshRows))
        #expect(await originalStore.connectionState == .closed(reason: "panes-state channel closed"))
        #expect(await connection.dialCallCount == 1)
        #expect(await connection.closeCount == 0)
        #expect(await connection.openedTerminalSessions == ["retained"])
        #expect(!terminal.isClosed)
        try await terminal.send(.text("after-recovery"))
        #expect(try await terminal.receive() == .text("after-recovery"))
        #expect(try await registry.sendPaneControl(identity: identity, request: .equalize(target: "retained")) == .ok)

        let staleRows = [makeWorktreeSnapshot(path: "/late-old")]
        await ownerSnapshots.emit(staleRows)
        await ownerCloses.emit("late-old-close")
        #expect(recorder.snapshots.last == freshRows)
        #expect(!recorder.snapshots.contains(staleRows))
        #expect(feedFailures == ["panes-state channel closed"])
        #expect(await registry.panesSnapshot(for: identity) == .snapshot(freshRows))
        #expect(registry.activeConnectionCount == 1)
        #expect(stateRecorder.states.isEmpty)
        await registry.disconnectAndWait(identity: identity)
        #expect(await connection.closeCount == 1)
        #expect(terminal.isClosed)
    }

    @Test("@spec REMOTE-12.22: When a cached Mac connection's pane feed is replaced while its transport state is being read, the registry shall use the current pane environment when returning the connection or tearing it down.", .timeLimit(.minutes(1)), arguments: [false, true])
    func cachedConnectionStateReadPreservesRecoveredEnvironment(terminal: Bool) async throws {
        let snapshots = RemoteMacSnapshotEmitter()
        let closes = RemoteMacPaneCloseEmitter()
        let connection = FakeRemoteMacHostConnection(
            snapshotEmitter: snapshots, paneCloseEmitter: closes
        )
        let replacement = FakeRemoteMacHostConnection()
        let sequence = RemoteMacConnectionSequence([connection, replacement])
        let registry = makeRegistry(directConnectionFactory: { _, _ in sequence.next() })
        let remote = try makeRemoteMac()
        let identity = RemoteMacIdentity(remote)
        defer { registry.disconnect(identity: identity) }
        let original = try await registry.connect(to: remote)
        let failures = RemoteMacTestEvents<String>()
        registry.onPaneFeedFailure = { _, reason in failures.send(reason) }
        await closes.emit("original-ended")
        #expect(await failures.next() == "panes-state channel closed")

        let stateRead = RemoteMacStateReadGate()
        defer { stateRead.release() }
        await connection.blockNextStateRead(on: stateRead)
        let cachedConnect = Task { try await registry.connect(to: remote) }
        await stateRead.waitUntilStarted()

        let recovery = Task { try await registry.renewPaneFeed(identity: identity) }
        await snapshots.waitUntilInstalled(2)
        await closes.waitUntilInstalled(2)
        let freshRows = [makeWorktreeSnapshot(path: "/recovered")]
        await snapshots.emit(freshRows)
        try await recovery.value
        let recovered = try await registry.connect(to: remote)
        let recoveredStore = try #require(recovered.paneEnvironment.worktreePanesStore)
        #expect(recoveredStore !== original.paneEnvironment.worktreePanesStore)
        #expect(await registry.panesSnapshot(for: identity) == .snapshot(freshRows))

        if terminal { await connection.setStateWithoutNotification(.closed) }
        stateRead.release()
        let returned = try await cachedConnect.value
        if terminal {
            #expect(returned.id != original.id)
            #expect(await recoveredStore.connectionState == .closed(reason: "unsubscribed"))
        } else {
            #expect(returned.id == original.id)
            #expect(returned.paneEnvironment.worktreePanesStore === recoveredStore)
            let current = try await registry.connect(to: remote)
            #expect(current.paneEnvironment.worktreePanesStore === recoveredStore)
            #expect(await registry.panesSnapshot(for: identity) == .snapshot(freshRows))
            #expect(await recoveredStore.connectionState == .subscribed)
        }
    }

    @Test("disconnect before a recovering pane feed's first snapshot closes its pending channel and rejects late frames", .timeLimit(.minutes(1)))
    func disconnectDuringPaneFeedRecoveryCannotRestoreEntry() async throws {
        let snapshots = RemoteMacSnapshotEmitter()
        let closes = RemoteMacPaneCloseEmitter()
        let recorder = RemoteMacSnapshotRecorder()
        let connection = FakeRemoteMacHostConnection(
            snapshotEmitter: snapshots, paneCloseEmitter: closes
        )
        let registry = makeRegistry(
            directConnectionFactory: { _, _ in connection },
            onPaneSnapshot: { identity, rows in recorder.record(identity: identity, snapshot: rows) }
        )
        let remote = try makeRemoteMac()
        let identity = RemoteMacIdentity(remote)
        defer { registry.disconnect(identity: identity) }
        _ = try await registry.connect(to: remote)
        let originalRows = [makeWorktreeSnapshot(path: "/original")]
        await snapshots.emit(originalRows)
        await recorder.waitForCount(1)
        let failures = RemoteMacTestEvents<String>()
        registry.onPaneFeedFailure = { _, reason in failures.send(reason) }
        await closes.emit("original-ended")
        #expect(await failures.next() == "panes-state channel closed")

        let recovery = Task { try await registry.renewPaneFeed(identity: identity) }
        await snapshots.waitUntilInstalled(2)
        await closes.waitUntilInstalled(2)
        let pendingDriver = try #require(await connection.panesDrivers.last)
        await pendingDriver.waitUntilOpened()
        await registry.disconnectAndWait(identity: identity)
        await #expect(throws: (any Error).self) { try await recovery.value }
        await pendingDriver.waitUntilClosed()
        #expect(pendingDriver.closeCount == 1)
        #expect(registry.activeConnectionCount == 0)
        #expect(await connection.closeCount == 1)
        await snapshots.emit([makeWorktreeSnapshot(path: "/late-pending")])
        await closes.emit("late-pending-close")
        #expect(recorder.snapshots == [originalRows])
        #expect(registry.activeConnectionCount == 0)
        #expect(await registry.panesSnapshot(for: identity) == nil)
        #expect(await connection.dialCallCount == 1)
    }

    @Test("panes-state closure during setup cannot activate an entry")
    func panesStateClosureDuringSetupFailsConnection() async throws {
        let connection = FakeRemoteMacHostConnection(closePanesDuringOpenReason: "closed-during-open")
        let registry = makeRegistry(directConnectionFactory: { _, _ in connection })
        let remote = try makeRemoteMac()

        await #expect(throws: (any Error).self) {
            _ = try await registry.connect(to: remote)
        }

        #expect(registry.activeConnectionCount == 0)
        #expect(await connection.closeCount == 1)
    }

    @Test("""
    @spec REMOTE-12.12: If a cached Remote Mac connection is already in a \
    terminal state when connect is requested, the registry shall evict and \
    close it before dialing a fresh transport.
    """)
    func cachedTerminalConnectionIsRedialed() async throws {
        let first = FakeRemoteMacHostConnection()
        let second = FakeRemoteMacHostConnection()
        let sequence = RemoteMacConnectionSequence([first, second])
        let registry = makeRegistry(directConnectionFactory: { _, _ in sequence.next() })
        let remote = try makeRemoteMac()

        let firstEntry = try await registry.connect(to: remote)
        await first.setStateWithoutNotification(.closed)
        let secondEntry = try await registry.connect(to: remote)

        #expect(secondEntry.id != firstEntry.id)
        #expect(await first.closeCount == 1)
        #expect(await second.dialCallCount == 1)
    }

    @Test("""
    @spec REMOTE-12.13: When an obsolete Remote Mac pane subscription emits \
    after disconnect or replacement, the registry shall discard that snapshot \
    instead of overwriting the current sidebar projection.
    """)
    func stalePaneSnapshotAfterDisconnectIsDiscarded() async throws {
        let emitter = RemoteMacSnapshotEmitter()
        let recorder = RemoteMacSnapshotRecorder()
        let connection = FakeRemoteMacHostConnection(snapshotEmitter: emitter)
        let registry = makeRegistry(
            directConnectionFactory: { _, _ in connection },
            onPaneSnapshot: { identity, snapshot in
                recorder.record(identity: identity, snapshot: snapshot)
            }
        )
        let remote = try makeRemoteMac()
        let identity = RemoteMacIdentity(remote)
        _ = try await registry.connect(to: remote)
        let liveSnapshot = [makeWorktreeSnapshot(path: "/live")]
        await emitter.emit(liveSnapshot)
        await recorder.waitForCount(1)

        registry.disconnect(identity: identity)
        await emitter.emit([makeWorktreeSnapshot(path: "/stale")])

        #expect(recorder.snapshots == [liveSnapshot])
    }

    @Test("@spec REMOTE-20.8: If direct SSH is selected without an explicit endpoint, then the application shall reject the connection before dialing a transport.")
    func directConnectionRequiresEndpoint() async throws {
        var remote = try makeRemoteMac(baseURL: nil)
        remote.transport = .directSSH
        let registry = makeRegistry()
        await #expect(throws: RemoteMacConnectionRegistry.ConnectionError.missingDirectEndpoint(RemoteMacIdentity(remote))) {
            _ = try await registry.connect(to: remote)
        }
    }

    @Test("@spec REMOTE-20.9: When a saved direct SSH host connects or reconnects, the application shall dial its explicit endpoint and build the pane environment.")
    func directConnectionDialsExplicitEndpointAndReconnects() async throws {
        var remote = try makeRemoteMac(baseURL: nil)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x62, count: 32))
        remote.fingerprint = RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation))
        remote.transport = .directSSH
        remote.directEndpoint = try DirectSSHEndpoint(host: "linux.example", port: 8801)
        let connection = FakeRemoteMacHostConnection()
        let registry = makeRegistry(directConnectionFactory: { _, _ in connection })
        let first = try await registry.connect(to: remote)
        #expect(await connection.directEndpoints == [remote.directEndpoint!])
        #expect(await connection.dialCallCount == 0)
        #expect(registry.activeConnectionCount == 1)
        await registry.disconnectAndWait(identity: RemoteMacIdentity(remote))
        let second = try await registry.connect(to: remote, replacingExistingHostConnection: true)
        #expect(first.id != second.id)
        #expect(await connection.directEndpoints.count == 2)
        await registry.disconnectAndWait(identity: RemoteMacIdentity(remote))
    }

    private final class TailcatCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var dialedStorage: [TailcatEndpoint] = []
        private var savedStorage: [TailcatEndpoint] = []
        var dialed: [TailcatEndpoint] { lock.withLock { dialedStorage } }
        var saved: [TailcatEndpoint] { lock.withLock { savedStorage } }
        func dial(_ endpoint: TailcatEndpoint) { lock.withLock { dialedStorage.append(endpoint) } }
        func save(_ endpoint: TailcatEndpoint) { lock.withLock { savedStorage.append(endpoint) } }
    }

    private func tailcatAccess(saved: TailcatEndpoint?, reported: TailcatEndpoint? = nil, dialFails: Bool = false,
                               dialError: (any Error & Sendable)? = nil, saveFails: Bool = false,
                               calls: TailcatCalls) -> RemoteMacConnectionRegistry.TailcatRunnerAccess {
        RemoteMacConnectionRegistry.TailcatRunnerAccess(
            endpoint: { _ in saved },
            saveEndpoint: { endpoint, _ in
                if saveFails { throw URLError(.cannotCreateFile) }
                calls.save(endpoint)
            },
            dial: { link, endpoint in
                calls.dial(endpoint)
                if let dialError { throw dialError }
                if dialFails { throw URLError(.cannotConnectToHost) }
                if let fake = link as? FakeRemoteMacHostConnection {
                    await fake.dialTailcat(endpoint)
                }
            },
            query: { _ in reported })
    }

    private func linuxPin(_ remote: RemoteMac) -> RemoteMacConnectionRegistry.PinnedHostProvider {
        let key = try! Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x62, count: 32))
        let publicKey = try! RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
        return { id in
            PinnedHost(id: id, kind: .linux, publicKey: publicKey, displayName: "Runner",
                       pinnedAt: Date(timeIntervalSince1970: 1_700_000_000),
                       pairingURL: URL(string: "tailcat:")!, routes: [])
        }
    }

    private func runnerRemote(transport: RemoteHostTransport) throws -> RemoteMac {
        var remote = try makeRemoteMac(baseURL: nil)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x62, count: 32))
        remote.fingerprint = RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation))
        remote.transport = transport
        if transport == .directSSH { remote.directEndpoint = try DirectSSHEndpoint(host: "runner.example", port: 8801) }
        return remote
    }

    @Test("@spec REMOTE-33.13: When a saved runner uses Tailcat, the application shall dial its saved Tailcat endpoint and pin the runner key over that stream.", .timeLimit(.minutes(1)))
    func tailcatRunnerDialsSavedEndpoint() async throws {
        let remote = try runnerRemote(transport: .tailcat)
        let endpoint = TailcatEndpoint(address: "fixture", port: 8801)
        let calls = TailcatCalls()
        let connection = FakeRemoteMacHostConnection()
        let registry = makeRegistry(
            pinnedHostProvider: linuxPin(remote),
            directConnectionFactory: { _, _ in connection },
            tailcat: tailcatAccess(saved: endpoint, calls: calls))
        _ = try await registry.connect(to: remote)
        #expect(calls.dialed == [endpoint])
        #expect(await connection.directEndpoints.isEmpty)
        #expect(registry.activeConnectionCount == 1)
        await registry.disconnectAndWait(identity: RemoteMacIdentity(remote))
    }

    @Test("@spec REMOTE-33.14: If a Tailcat runner cannot be dialed, then the application shall report it unreachable without trying another transport.", .timeLimit(.minutes(1)))
    func tailcatRunnerDoesNotFallBack() async throws {
        let remote = try runnerRemote(transport: .tailcat)
        let calls = TailcatCalls()
        let connection = FakeRemoteMacHostConnection()
        let failing = makeRegistry(
            pinnedHostProvider: linuxPin(remote),
            directConnectionFactory: { _, _ in connection },
            tailcat: tailcatAccess(saved: TailcatEndpoint(address: "fixture", port: 8801), dialFails: true, calls: calls))
        await #expect(throws: (any Error).self) { _ = try await failing.connect(to: remote) }
        #expect(await connection.directEndpoints.isEmpty)
        let unsaved = makeRegistry(
            pinnedHostProvider: linuxPin(remote),
            directConnectionFactory: { _, _ in connection },
            tailcat: tailcatAccess(saved: nil, calls: calls))
        await #expect(throws: RemoteMacConnectionRegistry.ConnectionError.runnerUnreachable(RemoteMacIdentity(remote))) {
            _ = try await unsaved.connect(to: remote)
        }
        #expect(calls.dialed.count == 1)
    }

    @Test("@spec REMOTE-33.15: When a direct-SSH runner reports a Tailcat endpoint, the application shall save it asynchronously after registering the connection and use Tailcat for later connections.", .timeLimit(.minutes(1)))
    func directRunnerMovesToTailcat() async throws {
        let remote = try runnerRemote(transport: .directSSH)
        let endpoint = TailcatEndpoint(address: "fixture", port: 8801)
        let calls = TailcatCalls()
        let queryGate = DialGate()
        let connection = FakeRemoteMacHostConnection()
        var access = tailcatAccess(saved: nil, reported: endpoint, calls: calls)
        access.query = { _ in
            await queryGate.markStartedAndWaitForRelease()
            return endpoint
        }
        let registry = makeRegistry(
            pinnedHostProvider: linuxPin(remote),
            directConnectionFactory: { _, _ in connection },
            tailcat: access)
        var learned: [RemoteMacIdentity] = []
        registry.onTailcatEndpointLearned = { learned.append($0) }
        // connect(to:) must return immediately without blocking on tailcat.query.
        _ = try await registry.connect(to: remote)
        #expect(calls.saved.isEmpty)
        #expect(learned.isEmpty)

        await queryGate.waitUntilDialStarted()
        await queryGate.releaseDial()
        let deadline = ContinuousClock.now + .seconds(2)
        while learned.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(calls.saved == [endpoint])
        #expect(learned == [RemoteMacIdentity(remote)])
        await registry.disconnectAndWait(identity: RemoteMacIdentity(remote))
    }

    @Test("@spec REMOTE-33.22: If a Tailcat runner presents a key other than its pinned key, then the application shall report the key mismatch rather than an unreachable runner.", .timeLimit(.minutes(1)))
    func tailcatRunnerReportsKeyMismatch() async throws {
        let remote = try runnerRemote(transport: .tailcat)
        let mismatch = PinnedHostKeyError.hostKeyMismatch(expected: remote.fingerprint, offered: remote.fingerprint)
        let connection = FakeRemoteMacHostConnection()
        let registry = makeRegistry(
            pinnedHostProvider: linuxPin(remote),
            directConnectionFactory: { _, _ in connection },
            tailcat: tailcatAccess(saved: TailcatEndpoint(address: "fixture", port: 8801), dialError: mismatch, calls: TailcatCalls()))
        await #expect(throws: mismatch) { _ = try await registry.connect(to: remote) }
    }

    @Test("@spec REMOTE-33.23: If the application cannot save the Tailcat endpoint a direct-SSH runner reports, then it shall keep using direct SSH for that runner.", .timeLimit(.minutes(1)))
    func directRunnerStaysDirectWhenEndpointSaveFails() async throws {
        let remote = try runnerRemote(transport: .directSSH)
        let connection = FakeRemoteMacHostConnection()
        let saveAttempted = RemoteMacTestEvents<Void>()
        var access = tailcatAccess(saved: nil, reported: TailcatEndpoint(address: "fixture", port: 8801), saveFails: true,
                                   calls: TailcatCalls())
        let originalSave = access.saveEndpoint
        access.saveEndpoint = { endpoint, fingerprint in
            saveAttempted.send(())
            try originalSave(endpoint, fingerprint)
        }
        let registry = makeRegistry(
            pinnedHostProvider: linuxPin(remote),
            directConnectionFactory: { _, _ in connection },
            tailcat: access)
        var learned: [RemoteMacIdentity] = []
        registry.onTailcatEndpointLearned = { learned.append($0) }
        _ = try await registry.connect(to: remote)
        _ = await saveAttempted.next()
        try await Task.sleep(for: .milliseconds(10))
        #expect(learned.isEmpty)
        await registry.disconnectAndWait(identity: RemoteMacIdentity(remote))
    }

    @Test func tailcatTransportRoundTripsThroughJSON() throws {
        let remote = try runnerRemote(transport: .tailcat)
        #expect(try JSONDecoder().decode(RemoteMac.self, from: JSONEncoder().encode(remote)).transport == .tailcat)
    }

    private func makeRegistry(
        pinnedHostProvider: RemoteMacConnectionRegistry.PinnedHostProvider? = nil,
        pinnedHostUpdater: RemoteMacConnectionRegistry.PinnedHostUpdater? = nil,
        directConnectionFactory: @escaping RemoteMacConnectionRegistry.DirectHostConnectionFactory = { _, _ in
            FakeRemoteMacHostConnection()
        },
        paneEnvironmentBuilder: @escaping RemoteMacConnectionRegistry.PaneEnvironmentBuilder = { remoteHost, onSnapshot, onClosed in
            await RemoteMacPaneEnvironment.build(
                remoteHost: remoteHost,
                onSnapshot: onSnapshot,
                onClosed: onClosed
            )
        },
        onPaneSnapshot: @escaping RemoteMacConnectionRegistry.PaneSnapshotHandler = { _, _ in },
        tailcat: RemoteMacConnectionRegistry.TailcatRunnerAccess? = nil
    ) -> RemoteMacConnectionRegistry {
        let defaultHostKey = try! Curve25519.Signing.PrivateKey(
            rawRepresentation: Data(repeating: 0x62, count: 32)
        )
        let defaultHostPublicKey = try! RemoteIdentityPublicKey(
            rawRepresentation: defaultHostKey.publicKey.rawRepresentation
        )
        let effectivePinnedHostProvider = pinnedHostProvider ?? { id in
            PinnedHost(
                id: id,
                kind: .mac,
                publicKey: defaultHostPublicKey,
                displayName: "Studio Mac",
                pinnedAt: Date(timeIntervalSince1970: 1_700_000_000),
                pairingURL: URL(string: "tailcat:")!
            )
        }
        let defaultTailcat = RemoteMacConnectionRegistry.TailcatRunnerAccess(
            endpoint: { _ in TailcatEndpoint(address: "studio-tailcat", port: 8801) },
            saveEndpoint: { _, _ in },
            dial: { link, endpoint in
                if let fake = link as? FakeRemoteMacHostConnection {
                    await fake.dialTailcat(endpoint)
                }
            },
            query: { _ in nil }
        )
        return RemoteMacConnectionRegistry(
            identityProvider: {
                try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x41, count: 32))
            },
            pinnedHostProvider: effectivePinnedHostProvider,
            pinnedHostUpdater: pinnedHostUpdater,
            directConnectionFactory: directConnectionFactory,
            paneEnvironmentBuilder: paneEnvironmentBuilder,
            onPaneSnapshot: onPaneSnapshot,
            tailcat: tailcat ?? defaultTailcat
        )
    }
}

private func makeWorktreeSnapshot(path: String) -> WorktreePanes {
    WorktreePanes(
        path: path,
        displayName: URL(fileURLWithPath: path).lastPathComponent,
        repoDisplayName: "repo",
        displayBranch: "main",
        state: .running,
        isMainCheckout: true,
        prBadge: nil,
        stats: nil,
        attentionText: nil,
        layout: nil
    )
}

private func makeRemoteMac(
    id: RemoteDeviceID = RemoteDeviceID(value: "studio-mac"),
    label: String = "Studio Mac",
    baseURL: URL? = URL(string: "tailcat:"),
    addedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
) throws -> RemoteMac {
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x62, count: 32))
    let publicKey = try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
    return RemoteMac(
        id: id,
        label: label,
        fingerprint: RemoteIdentityFingerprint(of: publicKey),
        lastKnownBaseURL: baseURL,
        transport: .tailcat,
        addedAt: addedAt
    )
}

private final class CapturedPinnedHost: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: PinnedHost?
    var value: PinnedHost? { lock.withLock { storage } }
    func record(_ host: PinnedHost) { lock.withLock { storage = host } }
}

private actor DialGate {
    private var started = false
    private var released = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func markStartedAndWaitForRelease() async {
        started = true
        for waiter in startedWaiters { waiter.resume() }
        startedWaiters.removeAll()
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilDialStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func releaseDial() {
        released = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }
}

private final class RemoteMacConnectionSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [FakeRemoteMacHostConnection]
    private var index = 0

    init(_ items: [FakeRemoteMacHostConnection]) { self.items = items }

    func next() -> FakeRemoteMacHostConnection {
        lock.withLock {
            let item = items[min(index, items.count - 1)]
            index += 1
            return item
        }
    }
}

private final class RemoteMacTestEvents<Value: Sendable>: @unchecked Sendable {
    private let stream: AsyncStream<Value>
    private let continuation: AsyncStream<Value>.Continuation
    private var iterator: AsyncStream<Value>.AsyncIterator

    init() {
        let pair = AsyncStream<Value>.makeStream()
        self.stream = pair.stream
        self.continuation = pair.continuation
        self.iterator = pair.stream.makeAsyncIterator()
    }

    func send(_ value: Value) { continuation.yield(value) }
    func next() async -> Value? { await iterator.next() }
}

private final class RemoteMacStateReadGate: @unchecked Sendable {
    private let started = RemoteMacTestEvents<Void>()
    private let released = RemoteMacTestEvents<Void>()
    func wait() async {
        started.send(())
        _ = await released.next()
    }
    func waitUntilStarted() async { _ = await started.next() }
    func release() { released.send(()) }
}

private final class RemoteMacSnapshotEmitter: @unchecked Sendable {
    private let lock = NSLock()
    private var onSnapshot: (@Sendable ([WorktreePanes]) async -> Void)?
    private var installationCount = 0
    private let installations = RemoteMacTestEvents<Int>()

    func install(_ onSnapshot: @escaping @Sendable ([WorktreePanes]) async -> Void) {
        let count = lock.withLock {
            self.onSnapshot = onSnapshot
            installationCount += 1
            return installationCount
        }
        installations.send(count)
    }

    func waitUntilInstalled(_ count: Int) async {
        while let installed = await installations.next() {
            if installed >= count { return }
        }
    }

    func emit(_ snapshot: [WorktreePanes]) async {
        await lock.withLock { onSnapshot }?(snapshot)
    }
}

private final class RemoteMacSnapshotRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[WorktreePanes]] = []
    private let changes = RemoteMacTestEvents<Int>()
    var snapshots: [[WorktreePanes]] { lock.withLock { storage } }

    func record(identity _: RemoteMacIdentity, snapshot: [WorktreePanes]) {
        let count = lock.withLock { storage.append(snapshot); return storage.count }
        changes.send(count)
    }

    func waitForCount(_ count: Int) async {
        while let recorded = await changes.next() {
            if recorded >= count { return }
        }
    }
}

private final class RemoteMacPaneCloseEmitter: @unchecked Sendable {
    private let lock = NSLock()
    private var onClosed: (@Sendable (String) async -> Void)?
    private var installationCount = 0
    private let installations = RemoteMacTestEvents<Int>()

    func install(_ onClosed: @escaping @Sendable (String) async -> Void) {
        let count = lock.withLock {
            self.onClosed = onClosed
            installationCount += 1
            return installationCount
        }
        installations.send(count)
    }

    func waitUntilInstalled(_ count: Int) async {
        while let installed = await installations.next() {
            if installed >= count { return }
        }
    }

    func emit(_ reason: String) async {
        await lock.withLock { onClosed }?(reason)
    }
}

private final class RemoteMacConnectionStateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(RemoteMacIdentity, RemoteHostConnectionState)] = []
    var states: [(RemoteMacIdentity, RemoteHostConnectionState)] { lock.withLock { storage } }
    func record(identity: RemoteMacIdentity, state: RemoteHostConnectionState) {
        lock.withLock { storage.append((identity, state)) }
    }
}

private actor FakeRemoteMacHostConnection: RemoteHostLinkFake, DirectHostLink {
    private let dialGate: DialGate?
    private let snapshotEmitter: RemoteMacSnapshotEmitter?
    private let paneCloseEmitter: RemoteMacPaneCloseEmitter?
    private let closePanesDuringOpenReason: String?
    private var dialCalls = 0
    private(set) var directEndpoints: [DirectSSHEndpoint] = []
    private var openedTerminalSessionStorage: [String] = []
    struct RecordedTerminalOpen: Sendable {
        let sessionName: String
        let preferPaged: Bool
        let initialGrid: DisplayGrid?
        let hello: TerminalAttachHello?
        let visibility: TerminalVisibility?
        let resume: TerminalResumeCursor?
        let passThroughBinaryPaging: Bool
    }
    private var openedTerminalRequestStorage: [RecordedTerminalOpen] = []
    private var terminalClients: [FakeWebSocketClient] = []
    private(set) var panesDrivers: [FakePanesStateDriver] = []
    private var closeCallCount = 0
    private var currentState: RemoteHostConnectionState = .connected
    private var stateHandler: (@Sendable (RemoteHostConnectionState) -> Void)?
    private var nextStateReadGate: RemoteMacStateReadGate?
    private let wakeOnLAN: FakeWakeOnLANDriver?

    init(
        dialGate: DialGate? = nil,
        snapshotEmitter: RemoteMacSnapshotEmitter? = nil,
        paneCloseEmitter: RemoteMacPaneCloseEmitter? = nil,
        closePanesDuringOpenReason: String? = nil,
        wakeOnLAN: FakeWakeOnLANDriver? = nil
    ) {
        self.dialGate = dialGate
        self.snapshotEmitter = snapshotEmitter
        self.paneCloseEmitter = paneCloseEmitter
        self.closePanesDuringOpenReason = closePanesDuringOpenReason
        self.wakeOnLAN = wakeOnLAN
    }

    func makeWorktreeManagementDriver() async throws -> any WorktreeManagementChannelDriver {
        guard let wakeOnLAN else { throw RemoteHostLinkChannelUnavailable() }
        return wakeOnLAN
    }

    var dialCallCount: Int { dialCalls }
    var openedTerminalSessions: [String] { openedTerminalSessionStorage }
    var openedTerminalRequests: [RecordedTerminalOpen] { openedTerminalRequestStorage }
    var closeCount: Int { closeCallCount }

    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {
        stateHandler = handler
    }

    var state: RemoteHostConnectionState {
        get async {
            let gate = nextStateReadGate
            nextStateReadGate = nil
            await gate?.wait()
            return currentState
        }
    }

    func blockNextStateRead(on gate: RemoteMacStateReadGate) { nextStateReadGate = gate }
    func transition(to newState: RemoteHostConnectionState) { currentState = newState; stateHandler?(newState) }
    func setStateWithoutNotification(_ newState: RemoteHostConnectionState) { currentState = newState }

    func connect(host: String, port: Int) throws {
        directEndpoints.append(try DirectSSHEndpoint(host: host, port: port))
        currentState = .connected
    }

    func dialTailcat(_ endpoint: TailcatEndpoint) async {
        dialCalls += 1
        await dialGate?.markStartedAndWaitForRelease()
        currentState = .connected
    }

    func makePanesStateDriver(originAware _: Bool) -> any PanesStateSubscriptionDriver {
        let driver = FakePanesStateDriver(
            snapshotEmitter: snapshotEmitter,
            paneCloseEmitter: paneCloseEmitter,
            closeDuringOpenReason: closePanesDuringOpenReason
        )
        panesDrivers.append(driver)
        return driver
    }

    func makePaneControlDriver() async throws -> any PaneControlChannelDriver {
        FakePaneControlDriver()
    }

    func openTerminalClient(sessionName: String, preferPaged: Bool) -> any WebSocketClient & Sendable {
        openTerminalClient(
            sessionName: sessionName,
            preferPaged: preferPaged,
            initialGrid: nil,
            hello: nil,
            visibility: nil,
            resume: nil,
            passThroughBinaryPaging: false
        )
    }

    func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?,
        passThroughBinaryPaging: Bool
    ) -> any WebSocketClient & Sendable {
        openedTerminalSessionStorage.append(sessionName)
        openedTerminalRequestStorage.append(RecordedTerminalOpen(
            sessionName: sessionName,
            preferPaged: preferPaged,
            initialGrid: initialGrid,
            hello: hello,
            visibility: visibility,
            resume: resume,
            passThroughBinaryPaging: passThroughBinaryPaging
        ))
        let client = FakeWebSocketClient()
        terminalClients.append(client)
        return client
    }

    func close() async {
        terminalClients.forEach { $0.close() }
        closeCallCount += 1
        currentState = .closed
        stateHandler?(.closed)
    }
}

/// Answers only the Wake-on-LAN query, after `delay` or `gate`, with `advertisement`.
private struct FakeWakeOnLANDriver: WorktreeManagementChannelDriver {
    let advertisement: WakeOnLANAdvertisement
    var delay: Duration = .zero
    var started: RemoteMacTestEvents<Void>?
    var gate: DialGate?

    func open() async throws {}

    func send(_ request: WorktreeManagementRequest) async throws -> WorktreeManagementResponse {
        guard case .wakeOnLAN = request else { throw RemoteHostLinkChannelUnavailable() }
        started?.send(())
        if let gate {
            await gate.markStartedAndWaitForRelease()
        }
        if delay > .zero {
            try await Task.sleep(for: delay)
        }
        return .wakeOnLAN(advertisement)
    }

    func close() {}
}

private final class FakePanesStateDriver: PanesStateSubscriptionDriver, @unchecked Sendable {
    private let lock = NSLock()
    private let snapshotEmitter: RemoteMacSnapshotEmitter?
    private let paneCloseEmitter: RemoteMacPaneCloseEmitter?
    private let closeDuringOpenReason: String?
    private var onClosed: PanesStateChannelClient.OnClosed = { _ in }
    private var closes = 0
    private let opened = RemoteMacTestEvents<Void>()
    private let closed = RemoteMacTestEvents<Void>()
    var closeCount: Int { lock.withLock { closes } }
    func waitUntilOpened() async { _ = await opened.next() }
    func waitUntilClosed() async { _ = await closed.next() }

    init(
        snapshotEmitter: RemoteMacSnapshotEmitter?,
        paneCloseEmitter: RemoteMacPaneCloseEmitter?,
        closeDuringOpenReason: String?
    ) {
        self.snapshotEmitter = snapshotEmitter
        self.paneCloseEmitter = paneCloseEmitter
        self.closeDuringOpenReason = closeDuringOpenReason
    }

    func setCallbacks(
        onSnapshot: @escaping PanesStateChannelClient.OnSnapshot,
        onClosed: @escaping PanesStateChannelClient.OnClosed
    ) {
        snapshotEmitter?.install(onSnapshot)
        paneCloseEmitter?.install(onClosed)
        lock.withLock { self.onClosed = onClosed }
    }

    func open() async throws {
        opened.send(())
        if let closeDuringOpenReason {
            await lock.withLock { onClosed }(closeDuringOpenReason)
        }
    }

    func close() {
        lock.withLock { closes += 1 }
        closed.send(())
    }
}

private final class FakePaneControlDriver: PaneControlChannelDriver, @unchecked Sendable {
    func open() async throws {}
    func close() {}
    func send(_ request: PaneControlRequest) async throws -> PaneControlResponse { .ok }
}

private final class FakeWebSocketClient: WebSocketClient, @unchecked Sendable {
    private enum Failure: Error { case closed }
    private let lock = NSLock()
    private var frames: [WebSocketFrame] = []
    private var closed = false
    var isClosed: Bool { lock.withLock { closed } }

    func send(_ frame: WebSocketFrame) async throws {
        try lock.withLock {
            guard !closed else { throw Failure.closed }
            frames.append(frame)
        }
    }
    func receive() async throws -> WebSocketFrame {
        try lock.withLock {
            guard !closed else { throw Failure.closed }
            return frames.isEmpty ? .binary(Data()) : frames.removeFirst()
        }
    }
    func close() { lock.withLock { closed = true } }
}
