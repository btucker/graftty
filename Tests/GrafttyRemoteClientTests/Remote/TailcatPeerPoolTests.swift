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
        private var _closed = false
        private var _failNextDial = false

        init(address: String) {
            self.address = address
        }

        var dialCount: Int { lock.withLock { _dialCount } }
        var isClosed: Bool { lock.withLock { _closed } }

        func setFailNextDial(_ fail: Bool) {
            lock.withLock { _failNextDial = fail }
        }

        func dial(port: UInt16) async throws -> FakePipe {
            let shouldFail: Bool = lock.withLock {
                _dialCount += 1
                let f = _failNextDial
                _failNextDial = false
                return f
            }
            if shouldFail {
                throw URLError(.cannotConnectToHost)
            }
            return FakePipe()
        }

        func close() async {
            lock.withLock { _closed = true }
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
}
