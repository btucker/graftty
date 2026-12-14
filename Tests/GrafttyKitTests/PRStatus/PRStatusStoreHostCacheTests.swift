import Testing
import GrafttyProtocol
import Foundation
@testable import GrafttyKit
import GrafttyTestSupport
import GrafttyKitTestSupport

@Suite("PRStatusStore — origin cache and invalidation")
struct PRStatusStoreHostCacheTests {

    @MainActor
    @Test("""
    @spec PR-7.16: When PR polling detects an uncached repository origin, the application shall time-bound the local `git remote get-url origin` subprocess below the 30-second in-flight replacement threshold so a filesystem-blocked detection cannot accumulate abandoned Git children and pipe descriptors.
    """)
    func defaultHostDetectionIsBoundedBelowReplacementThreshold() async throws {
        let executor = TimeoutRecordingOriginExecutor()
        let store = PRStatusStore(
            executor: executor,
            fetcherFor: { _ in ReturningFetcher(info: nil) }
        )

        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "main")

        for _ in 0..<100 {
            if executor.recordedTimeout != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(executor.recordedTimeout == .seconds(20))
        #expect(executor.recordedArgs == GitRunner.arguments(["remote", "get-url", "origin"]))
    }

    @MainActor
    @Test("""
    @spec PR-7.17: When a tracked repository adds, changes or removes origin, the application shall refresh PR discovery on the next eligible poll and discard badges and pending results from the previous origin.
    """)
    func followsLocalOriginChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.path
        _ = try await GitRunner.run(args: ["init", "-q"], at: path)
        var repo = RepoEntry(path: path, displayName: "test", worktrees: [
            WorktreeEntry(path: path, branch: "main", state: .running)
        ])
        // A saved project key may already match the newly configured URL.
        repo.originKey = "github.com/example/one"
        let model = MutableBox(repo)
        let fetcher = OriginFetcher(path: path)
        let store = PRStatusStore(fetcherFor: { _ in fetcher })
        let work = ManualWorkQueue()
        store.dispatchWork = work.enqueue
        let ticker = ManualTicker()
        store.start(ticker: ticker, getRepos: { [model.value] })
        defer { store.stop() }

        func poll(_ args: String...) async throws {
            if !args.isEmpty { _ = try await GitRunner.run(args: ["remote"] + args, at: path) }
            store.pulse(repoPath: path)
            await ticker.fire()
            await work.runBatch()
        }

        try await poll()
        #expect(store.absent.contains(path))
        try await poll("add", "origin", "https://github.com/example/one.git")
        #expect(store.infos[path]?.title == "github.com/one")
        try await poll("set-url", "origin", "https://github.com/example/two.git")
        #expect(store.infos[path]?.title == "github.com/two")
        // PR-7.10 also covers late identity publication and unrelated config writes.
        let previous = try #require(store.infos[path])
        fetcher.failure.value = .network
        model.withValue { $0.originKey = "github.com/example/two" }
        try await poll()
        #expect(store.infos[path] == previous)
        fetcher.failure.value = .configEdit
        try await poll()
        #expect(store.infos[path] == previous)
        #expect(store.prsByRepoBranch[path]?["main"] == previous)
        fetcher.failure.value = nil
        try await poll("set-url", "origin", "https://example.org/example/two.git")
        #expect(store.originByRepo[path]?.provider == .unsupported)
        #expect(store.infos[path] == nil)
        try await poll("set-url", "origin", "https://gitlab.com/example/two.git")
        #expect(store.infos[path]?.title == "gitlab.com/two")
        // The fake changes origin during the fetch, before the old response arrives.
        try await poll("set-url", "origin", "https://github.com/example/racing.git")
        #expect(store.infos[path] == nil)
        #expect(store.originByRepo[path]?.repo == "new")
        #expect(store.prsByRepoBranch[path]?.isEmpty != false)
        await ticker.fire()
        await work.runBatch()
        #expect(store.infos[path]?.title == "github.com/new")
        try await poll("remove", "origin")
        #expect(store.originByRepo[path] == nil)
        #expect(store.infos[path] == nil)
        #expect(store.prsByRepoBranch[path]?.isEmpty != false)
    }

    @MainActor
    @Test("""
    @spec PR-7.11: When host detection throws, the application shall retry detection on a subsequent eligible poll without caching the failure as a missing origin.
    """)
    func transientDetectFailureDoesNotPoisonCache() async throws {
        // detectHost throws on call 1 (simulating .notFound / .launchFailed
        // from GitRunner), succeeds on call 2. After the first refresh,
        // the second must re-run detect rather than re-use the cached nil.
        let origin = HostingOrigin(
            provider: .github, host: "github.com", owner: "foo", repo: "bar"
        )
        let callLog = SyncCounter()
        let store = PRStatusStore(
            executor: FakeCLIExecutor(),
            fetcherFor: { _ in ReturningFetcher(info: nil) },
            detectHost: { _ in
                let n = callLog.incrementAndGet()
                if n == 1 { throw StubError() }
                return origin
            }
        )

        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "main")
        for _ in 0..<100 {
            if callLog.current() >= 1 && !store.isInFlightForTesting("/repo") { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        // Second refresh should retry detect. If the nil was cached, it
        // would skip detect and still report absent without calling again.
        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "main")
        for _ in 0..<100 {
            if callLog.current() >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(
            callLog.current() >= 2,
            "transient detect failure must not poison the hostByRepo cache"
        )
    }

    @MainActor
    @Test func changedProjectKeySupersedesSuspendedDetection() async throws {
        let path = "/repo"
        let model = MutableBox(RepoEntry(path: path, displayName: "test", worktrees: [
            WorktreeEntry(path: path, branch: "main", state: .running)
        ]))
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let calls = SyncCounter()
        let store = PRStatusStore(fetcherFor: { _ in OriginFetcher(path: path) }, detectHost: { _ in
            let first = calls.incrementAndGet() == 1
            if first {
                started.continuation.finish()
                for await _ in resume.stream {}
            }
            return HostingOrigin(provider: .github, host: "github.com", owner: "example", repo: first ? "old" : "new")
        })
        let work = ManualWorkQueue()
        store.dispatchWork = work.enqueue
        let ticker = ManualTicker()
        store.start(ticker: ticker, getRepos: { [model.value] })
        defer { store.stop() }
        await ticker.fire()
        try #require(work.count == 1)
        let old = Task { await work.runBatch() }
        for await _ in started.stream {}
        model.withValue { $0.originKey = "github.com/example/new" }
        await ticker.fire()
        await work.runBatch()
        resume.continuation.finish()
        await old.value
        #expect(store.originByRepo[path]?.repo == "new")
        #expect(store.infos[path]?.title == "github.com/new")
    }

    @MainActor
    @Test func successfulDetectStillCaches() async throws {
        // Counterpart: a repo with a resolvable origin caches after the
        // first successful detect — second refresh reuses it, no extra
        // subprocess. Pins that the fix doesn't regress caching for the
        // happy path.
        let origin = HostingOrigin(
            provider: .github, host: "github.com", owner: "foo", repo: "bar"
        )
        let callLog = SyncCounter()
        let store = PRStatusStore(
            executor: FakeCLIExecutor(),
            fetcherFor: { _ in ReturningFetcher(info: nil) },
            detectHost: { _ in
                _ = callLog.incrementAndGet()
                return origin
            }
        )

        store.refresh(worktreePath: "/a", repoPath: "/repo", branch: "main")
        for _ in 0..<100 {
            if callLog.current() >= 1 && !store.isInFlightForTesting("/repo") { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        store.refresh(worktreePath: "/b", repoPath: "/repo", branch: "main")
        try await Task.sleep(for: .milliseconds(120))

        #expect(callLog.current() == 1, "successful detect should be cached and reused")
    }
}

private final class TimeoutRecordingOriginExecutor: CLIExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var timeout: Duration?
    private var args: [String] = []

    var recordedTimeout: Duration? {
        lock.lock()
        defer { lock.unlock() }
        return timeout
    }

    var recordedArgs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return args
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    func run(
        command: String,
        args: [String],
        at directory: String,
        timeout: Duration?
    ) async throws -> CLIOutput {
        record(timeout: timeout, args: args)
        return CLIOutput(
            stdout: "git@github.com:btucker/graftty.git\n",
            stderr: "",
            exitCode: 0
        )
    }

    private func record(timeout: Duration?, args: [String]) {
        lock.lock()
        self.timeout = timeout
        self.args = args
        lock.unlock()
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        CLIOutput(stdout: "", stderr: "", exitCode: 0)
    }
}

/// A fetcher stub that always returns the same snapshot.
private final class ReturningFetcher: PRFetcher, @unchecked Sendable {
    let snapshot: RepoPRSnapshot
    init(info: PRInfo?) {
        if let info {
            self.snapshot = RepoPRSnapshot(prsByBranch: ["main": info])
        } else {
            self.snapshot = RepoPRSnapshot(prsByBranch: [:])
        }
    }
    func fetch(
        origin: HostingOrigin,
        branchesOfInterest: Set<String>
    ) async throws -> RepoPRSnapshot { snapshot }
}

/// Thread-safe counter for `@Sendable` closures.
private final class SyncCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func incrementAndGet() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
    func current() -> Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

private struct OriginFetcher: PRFetcher {
    enum Failure: Error { case network, configEdit }
    let failure = MutableBox<Failure?>(nil)
    let path: String

    func fetch(origin: HostingOrigin, branchesOfInterest: Set<String>) async throws -> RepoPRSnapshot {
        if let failure = failure.value {
            if failure == .configEdit {
                _ = try await GitRunner.run(args: ["config", "--local", "branch.main.remote", "origin"], at: path)
            }
            throw failure
        }
        if origin.repo == "racing" {
            _ = try await GitRunner.run(
                args: ["remote", "set-url", "origin", "https://github.com/example/new.git"], at: path
            )
        }
        let info = PRInfo(number: 1, title: origin.host + "/" + origin.repo,
                          url: URL(string: "https://example.org/pr/1")!, state: .open,
                          checks: .none, fetchedAt: Date())
        return RepoPRSnapshot(prsByBranch: ["main": info])
    }
}
