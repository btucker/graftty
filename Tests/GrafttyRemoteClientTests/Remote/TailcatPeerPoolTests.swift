import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyRemoteClient

@Suite("TailcatPeerPool")
struct TailcatPeerPoolTests {
    private final class FakePipe: Sendable {
        let id = UUID()
    }

    private final class FakePeer: TailcatWarmPeerHandle, @unchecked Sendable {
        let address: String
        private let lock = NSLock()
        private var _dialCount = 0
        private var _closeCount = 0
        private var _failNextDial = false
        private var _dialDelay: Duration?
        private var _recordedTimeouts: [Duration?] = []

        init(address: String) {
            self.address = address
        }

        var dialCount: Int { lock.withLock { _dialCount } }
        var closeCount: Int { lock.withLock { _closeCount } }
        var isClosed: Bool { lock.withLock { _closeCount > 0 } }
        var recordedTimeouts: [Duration?] { lock.withLock { _recordedTimeouts } }

        func setFailNextDial(_ fail: Bool) {
            lock.withLock { _failNextDial = fail }
        }

        func setDialDelay(_ delay: Duration?) {
            lock.withLock { _dialDelay = delay }
        }

        func dial(port: UInt16) async throws -> FakePipe {
            try await dial(port: port, timeout: nil)
        }

        func dial(port: UInt16, timeout: Duration?) async throws -> FakePipe {
            let (shouldFail, delay): (Bool, Duration?) = lock.withLock {
                _dialCount += 1
                _recordedTimeouts.append(timeout)
                let f = _failNextDial
                _failNextDial = false
                return (f, _dialDelay)
            }
            if let delay {
                try await Task.sleep(for: delay)
            }
            if shouldFail {
                throw URLError(.cannotConnectToHost)
            }
            return FakePipe()
        }

        func close() async {
            lock.withLock { _closeCount += 1 }
        }
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _createdPeers: [FakePeer] = []
        private var _closedPipes = 0
        private var _expiringPeers: [FakePeer] = []

        func addPeer(_ peer: FakePeer) { lock.withLock { _createdPeers.append(peer) } }
        func addExpiringPeer(_ peer: FakePeer) { lock.withLock { _expiringPeers.append(peer) } }
        func incrementClosedPipes() { lock.withLock { _closedPipes += 1 } }
        var createdPeers: [FakePeer] { lock.withLock { _createdPeers } }
        var closedPipes: Int { lock.withLock { _closedPipes } }
        var expiringPeers: [FakePeer] { lock.withLock { _expiringPeers } }
    }

    @Test("""
    @spec REMOTE-36.9: When a client reconnects to a host over Tailcat within the warm peer grace window, the application shall reuse the shared persistent TailcatPeer without cold-booting a new peer, close only individual TCP streams on disconnect, self-heal on stale dial failure, and evict peers on explicit invalidation or idle expiry.
    """)
    func reusesWarmPeerSelfHealsAndEvicts() async throws {
        let recorder = Recorder()

        let pool = TailcatPeerPool<FakePeer>(
            idleTTL: .seconds(10),
            makePeer: { address in
                let peer = FakePeer(address: address)
                recorder.addPeer(peer)
                return peer
            },
            closePipe: { _ in
                recorder.incrementClosedPipes()
            }
        )

        let endpoint = TailcatEndpoint(address: "100.64.0.10", port: 2222)

        // First dial cold-boots one peer.
        let lease1 = try await pool.dial(endpoint: endpoint)
        #expect(!lease1.reusedWarmPeer)
        #expect(recorder.createdPeers.count == 1)
        #expect(await pool.warmPeerCount == 1)

        // Closing the first SSH stream closes only the pipe, keeping the peer warm.
        await lease1.release()
        #expect(recorder.closedPipes == 1)
        #expect(!recorder.createdPeers[0].isClosed)

        // Brief foreground return reuses the warm peer without creating a second peer.
        await pool.cancelScheduledEvictions()
        let lease2 = try await pool.dial(endpoint: endpoint)
        #expect(lease2.reusedWarmPeer)
        #expect(recorder.createdPeers.count == 1)
        #expect(recorder.createdPeers[0].dialCount == 2)
        await lease2.release()

        // If the cached warm peer fails to dial, the pool closes it and self-heals with a fresh peer.
        recorder.createdPeers[0].setFailNextDial(true)
        let lease3 = try await pool.dial(endpoint: endpoint)
        #expect(!lease3.reusedWarmPeer)
        #expect(recorder.createdPeers.count == 2)
        #expect(recorder.createdPeers[0].isClosed)
        #expect(!recorder.createdPeers[1].isClosed)
        await lease3.release()

        // Explicit invalidation evicts immediately.
        #expect(await pool.hasWarmPeer(for: endpoint.address))
        await pool.invalidate(address: endpoint.address)
        #expect(await pool.warmPeerCount == 0)
        #expect(recorder.createdPeers[1].isClosed)

        // Separate short-TTL pool verifies automatic idle expiry with bounded polling.
        let shortPool = TailcatPeerPool<FakePeer>(
            idleTTL: .milliseconds(40),
            makePeer: { address in
                let peer = FakePeer(address: address)
                recorder.addExpiringPeer(peer)
                return peer
            },
            closePipe: { _ in }
        )
        let lease4 = try await shortPool.dial(endpoint: endpoint)
        await lease4.release()
        for _ in 0..<100 {
            if await shortPool.warmPeerCount == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await shortPool.warmPeerCount == 0)
        #expect(recorder.expiringPeers.first?.isClosed == true)
    }

    @Test("""
    @spec REMOTE-36.21: When a cached warm Tailcat peer stalls on dial, the pool shall time out within the short warm-peer timeout and replace it with a fresh peer; concurrent cold dials for the same address shall deduplicate makePeer; and network path transitions or system wake shall evict cached warm peers without evicting on the initial path snapshot.
    """)
    func warmTimeoutDedupAndPathWakeInvalidation() async throws {
        let recorder = Recorder()
        let pool = TailcatPeerPool<FakePeer>(
            idleTTL: .seconds(10),
            warmPeerDialTimeout: .milliseconds(80),
            makePeer: { address in
                try await Task.sleep(for: .milliseconds(40))
                let peer = FakePeer(address: address)
                recorder.addPeer(peer)
                return peer
            },
            closePipe: { _ in recorder.incrementClosedPipes() }
        )

        let endpoint = TailcatEndpoint(address: "100.64.0.20", port: 2222)

        // 1. Concurrent cold dials for the same address deduplicate makePeer into one peer.
        async let concurrentA = pool.dial(endpoint: endpoint)
        async let concurrentB = pool.dial(endpoint: endpoint)
        let (leaseA, leaseB) = try await (concurrentA, concurrentB)
        #expect(recorder.createdPeers.count == 1)
        #expect(recorder.createdPeers[0].dialCount == 2)
        await leaseA.release()
        await leaseB.release()
        #expect(!recorder.createdPeers[0].isClosed)

        // 2. Stalled warm peer times out quickly (~80ms instead of 30s) and replaces with a fresh peer.
        recorder.createdPeers[0].setDialDelay(.seconds(5))
        let start = ContinuousClock.now
        let healedLease = try await pool.dial(endpoint: endpoint)
        let elapsed = start.duration(to: .now)
        #expect(!healedLease.reusedWarmPeer)
        #expect(elapsed < .seconds(2))
        #expect(recorder.createdPeers.count == 2)
        #expect(recorder.createdPeers[0].isClosed)
        #expect(recorder.createdPeers[0].recordedTimeouts.last == .milliseconds(80))
        await healedLease.release()

        // 3. Initial network path snapshot must NOT evict an existing warm peer.
        let wifi = TailcatNetworkPathSignature(status: .satisfied, interfaces: ["en0"], gateways: ["192.168.1.1"])
        await pool.handleNetworkPathChange(wifi)
        #expect(await pool.hasWarmPeer(for: endpoint.address))
        #expect(!recorder.createdPeers[1].isClosed)

        // Identical path update must NOT evict.
        await pool.handleNetworkPathChange(wifi)
        #expect(await pool.hasWarmPeer(for: endpoint.address))

        // Real network transition (e.g. Wi-Fi -> cellular) evicts warm peers immediately.
        let cellular = TailcatNetworkPathSignature(status: .satisfied, interfaces: ["pdp_ip0"], gateways: ["10.0.0.1"])
        await pool.handleNetworkPathChange(cellular)
        #expect(await pool.warmPeerCount == 0)
        #expect(recorder.createdPeers[1].isClosed)

        // 4. System wake evicts cached warm peers immediately.
        let leaseAfterNet = try await pool.dial(endpoint: endpoint)
        await leaseAfterNet.release()
        #expect(await pool.hasWarmPeer(for: endpoint.address))
        await pool.handleSystemWake()
        #expect(await pool.warmPeerCount == 0)
        #expect(recorder.createdPeers[2].isClosed)

        // 5. Task-local bypassWarmPeer skips a warm peer and forwards progressive dialTimeout.
        let warmLease = try await pool.dial(endpoint: endpoint)
        await warmLease.release()
        let warmPeerBeforeBypass = recorder.createdPeers[3]
        let freshLease = try await TailcatDialOptions.$current.withValue(
            .init(dialTimeout: .seconds(5), bypassWarmPeer: true)
        ) {
            try await pool.dial(endpoint: endpoint)
        }
        #expect(!freshLease.reusedWarmPeer)
        #expect(warmPeerBeforeBypass.isClosed)
        #expect(recorder.createdPeers.count == 5)
        #expect(recorder.createdPeers[4].recordedTimeouts == [.seconds(5)])
        await freshLease.release()
    }

    @Test("Network eviction preserves active pipes until release and invalidating in-flight creation throws peerInvalidated")
    func activePipeSurvivalAndInFlightInvalidationError() async throws {
        let recorder = Recorder()
        let startedMakePeer = AsyncStream<Void>.makeStream()
        let pool = TailcatPeerPool<FakePeer>(
            idleTTL: .seconds(10),
            warmPeerDialTimeout: .milliseconds(200),
            makePeer: { address in
                startedMakePeer.continuation.yield(())
                try await Task.sleep(for: .milliseconds(150))
                let peer = FakePeer(address: address)
                recorder.addPeer(peer)
                return peer
            },
            closePipe: { _ in recorder.incrementClosedPipes() }
        )

        let endpoint = TailcatEndpoint(address: "100.64.0.30", port: 2222)

        // Evicting during an active lease detaches the peer without killing the active session,
        // then closes it exactly once when the active lease releases.
        let activeLease = try await pool.dial(endpoint: endpoint)
        let activePeer = recorder.createdPeers[0]
        await pool.handleSystemWake()
        #expect(await pool.warmPeerCount == 0)
        #expect(!activePeer.isClosed)
        await activeLease.release()
        #expect(activePeer.closeCount == 1)

        // Invalidating an in-flight makePeer throws peerInvalidated (not CancellationError) so
        // callers like TailcatHostDialer keep retrying instead of aborting.
        var iterator = startedMakePeer.stream.makeAsyncIterator()
        _ = await iterator.next() // drain the first dial's yield
        let inFlightTask = Task {
            try await pool.dial(endpoint: endpoint)
        }
        _ = await iterator.next()
        await pool.invalidate(address: endpoint.address)
        await #expect(throws: TailcatPeerPoolError.peerInvalidated) {
            _ = try await inFlightTask.value
        }
    }
}
