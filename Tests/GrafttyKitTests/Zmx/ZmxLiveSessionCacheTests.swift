import Foundation
import Testing
@testable import GrafttyKit

@Suite("ZmxLauncher — liveSessionNames single-flight and short-TTL cache")
struct ZmxLiveSessionCacheTests {
    @Test("""
    @spec PERF-1.87: When multiple callers query ZmxLauncher.liveSessionNames() concurrently or within its short TTL window, the application shall coalesce concurrent probes into a single zmx list invocation, serve fresh cached results without spawning, and immediately invalidate the cache on local session create or kill.
    """)
    func coalescesConcurrentProbesCachesShortTTLAndInvalidatesOnCreateAndKill() async throws {
        let clock = MutableClock()
        let probe = GatedSessionProbe()
        let launcher = ZmxLauncher(
            executable: URL(fileURLWithPath: "/nonexistent/zmx"),
            zmxDir: URL(fileURLWithPath: "/tmp/zmx-cache-test"),
            liveSessionCacheTTL: .milliseconds(500),
            monotonicNow: { clock.now },
            querySessions: { try probe.run() }
        )

        // 1. Concurrent callers coalesce into one in-flight probe.
        probe.holdNext(returning: ["graftty-aaaa1111"])
        async let first = launcher.liveSessionNames()
        async let second = launcher.liveSessionNames()
        async let third = launcher.liveSessionNames()
        await probe.waitUntilStarted(count: 1)
        try await Task.sleep(for: .milliseconds(15))
        probe.release()
        let results = try await [first, second, third]
        #expect(results == [["graftty-aaaa1111"], ["graftty-aaaa1111"], ["graftty-aaaa1111"]])
        #expect(probe.invocationCount == 1)

        // 2. Subsequent call within TTL reuses cached result without spawning.
        clock.advance(by: .milliseconds(250))
        let cached = try await launcher.liveSessionNames()
        #expect(cached == ["graftty-aaaa1111"])
        #expect(probe.invocationCount == 1)

        // 3. Call after TTL expiry triggers a fresh query.
        clock.advance(by: .milliseconds(300))
        probe.setNextResult(.success(["graftty-aaaa1111", "graftty-bbbb2222"]))
        let refreshed = try await launcher.liveSessionNames()
        #expect(refreshed == ["graftty-aaaa1111", "graftty-bbbb2222"])
        #expect(probe.invocationCount == 2)

        // 4. Local attach/create invalidates the cache immediately even within TTL.
        _ = launcher.attachArgv(sessionName: "graftty-cccc3333")
        probe.setNextResult(.success(["graftty-aaaa1111", "graftty-bbbb2222", "graftty-cccc3333"]))
        let afterCreate = try await launcher.liveSessionNames()
        #expect(afterCreate.contains("graftty-cccc3333"))
        #expect(probe.invocationCount == 3)

        // 5. Local kill invalidates the cache immediately even within TTL.
        launcher.kill(sessionName: "graftty-cccc3333")
        probe.setNextResult(.success(["graftty-aaaa1111", "graftty-bbbb2222"]))
        let afterKill = try await launcher.liveSessionNames()
        #expect(!afterKill.contains("graftty-cccc3333"))
        #expect(probe.invocationCount == 4)

        // 6. Invalidation during an in-flight probe prevents the stale result from populating the cache.
        clock.advance(by: .milliseconds(600))
        probe.holdNext(returning: ["graftty-stale"])
        let staleTask = Task { try await launcher.liveSessionNames() }
        await probe.waitUntilStarted(count: 5)
        launcher.invalidateLiveSessionCache()
        probe.release()
        #expect(try await staleTask.value == ["graftty-stale"])

        probe.setNextResult(.success(["graftty-fresh"]))
        let postInvalidation = try await launcher.liveSessionNames()
        #expect(postInvalidation == ["graftty-fresh"])
        #expect(probe.invocationCount == 6)

        // 7. Failures are never cached.
        struct ProbeError: Error {}
        launcher.invalidateLiveSessionCache()
        probe.setNextResult(.failure(ProbeError()))
        await #expect(throws: ProbeError.self) { _ = try await launcher.liveSessionNames() }
        probe.setNextResult(.success(["graftty-recovered"]))
        #expect(try await launcher.liveSessionNames() == ["graftty-recovered"])
        #expect(probe.invocationCount == 8)
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now

    var now: ContinuousClock.Instant { lock.withLock { current } }

    func advance(by duration: Duration) {
        lock.withLock { current = current.advanced(by: duration) }
    }
}

private final class GatedSessionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var invocations = 0
    private var nextResult: Result<Set<String>, Error> = .success([])
    private var gate: DispatchSemaphore?

    var invocationCount: Int { lock.withLock { invocations } }

    func setNextResult(_ result: Result<Set<String>, Error>) {
        lock.withLock { nextResult = result }
    }

    func holdNext(returning sessions: Set<String>) {
        lock.withLock {
            nextResult = .success(sessions)
            gate = DispatchSemaphore(value: 0)
        }
    }

    func release() {
        lock.withLock {
            gate?.signal()
            gate = nil
        }
    }

    func waitUntilStarted(count expected: Int) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while lock.withLock({ invocations < expected }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    func run() throws -> Set<String> {
        let (semaphore, result) = lock.withLock { () -> (DispatchSemaphore?, Result<Set<String>, Error>) in
            invocations += 1
            return (gate, nextResult)
        }
        _ = semaphore?.wait(timeout: .now() + 2)
        return try result.get()
    }
}
