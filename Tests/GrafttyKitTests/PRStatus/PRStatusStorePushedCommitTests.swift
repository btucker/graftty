import Foundation
import GrafttyKitTestSupport
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@MainActor
@Suite("""
@spec PR-8.33: When a remote-tracking branch advances past the head commit of its open PR/MR and that PR/MR has reported CI, the application shall immediately show the PR/MR's CI as running until the forge reports checks for the new head, reports another head commit, or two minutes pass. The application shall not emit Forge events or record Forge observations from this inferred status.
""")
struct PRStatusStorePushedCommitTests {
    @Test(arguments: [PRInfo.Checks.success, .failure])
    func pushShowsRunningBeforeTheForgeResponds(previous: PRInfo.Checks) async {
        let h = await Harness(pr(head: "a", previous))

        h.push("b")

        #expect(h.shown == .pending)
        #expect(h.store.prsByRepoBranch["/repo"]?["feature"]?.checks == .pending)
        #expect(h.store.infos["/other"]?.checks == .success)
    }

    @Test func staleAndEmptyResponsesStayRunningUntilChecksArrive() async {
        let h = await Harness(pr(head: "a", .success))
        h.push("b")

        await h.poll(pr(head: "a", .success))
        #expect(h.shown == .pending)
        await h.poll(pr(head: "b", .none))
        #expect(h.shown == .pending)
        await h.poll(pr(head: "b", .failure))
        #expect(h.shown == .failure)
        // Once the forge has answered, its later responses stand.
        await h.poll(pr(head: "b", .none))
        #expect(h.shown == PRInfo.Checks.none)
    }

    @Test func aSecondPushStillRecognizesTheOriginalHeadAsStale() async {
        let h = await Harness(pr(head: "a", .success))
        h.push("b")
        h.push("c")

        await h.poll(pr(head: "a", .success))
        #expect(h.shown == .pending)
        await h.poll(pr(head: "b", .success))
        #expect(h.shown == .pending)
        await h.poll(pr(head: "c", .success))
        #expect(h.shown == .success)
    }

    @Test func pushingBackToATestedCommitAcceptsItsResult() async {
        let h = await Harness(pr(head: "a", .success))
        h.push("b")
        h.push("a")
        #expect(h.shown == .success)

        await h.poll(pr(head: "a", .success))
        #expect(h.shown == .success)
    }

    /// Ref scans also report local commits and other branches' fetches.
    @Test func anUnrelatedRefChangeKeepsTheInferredStatus() async {
        let h = await Harness(pr(head: "a", .success))
        h.push("b")
        await h.poll(pr(head: "b", .none))

        h.push("b", other: "o2")
        #expect(h.shown == .pending)
        await h.poll(pr(head: "b", .none))
        #expect(h.shown == .pending)

        h.push("c", other: "o2")
        await h.poll(pr(head: "b", .none))
        #expect(h.shown == .pending)
    }

    /// Failed polls back off for up to five minutes, longer than the inference may last.
    @Test func inferredStatusExpiresWhileTheForgeIsUnreachable() async {
        let h = await Harness(pr(head: "a", .success))
        h.push("b")
        for _ in 0..<3 { await h.failPoll() }
        #expect(h.shown == .pending)

        h.clock.now += 121
        await h.tick()
        #expect(h.shown == .success)
        #expect(h.store.prsByRepoBranch["/repo"]?["feature"]?.checks == .success)
    }

    @Test(arguments: ["a", "b"])
    func inferredStatusExpires(head: String) async {
        let h = await Harness(pr(head: "a", .success))
        h.push("b")
        h.clock.now += 121

        let reported: PRInfo.Checks = head == "a" ? .success : .none
        await h.poll(pr(head: head, reported))
        #expect(h.shown == reported)
    }

    /// A poll that can't detect the origin never reaches the forge.
    @Test func inferredStatusExpiresWhileTheOriginIsUndetectable() async {
        let h = await Harness(pr(head: "a", .success))
        h.push("b")
        h.breakOriginDetection()
        h.clock.now += 121

        await h.tick()
        #expect(h.shown == .success)
        // The expiry asks once, then leaves polling to the ordinary cadence.
        let attempts = h.detection.attempts
        await h.tick()
        #expect(h.detection.attempts == attempts)
    }

    @Test func aFetchThatCatchesUpWithTheForgeKeepsItsResult() async {
        let h = await Harness(pr(head: "b", .success))

        h.push("b")

        #expect(h.shown == .success)
    }

    @Test func aNewerHeadFromTheForgeReplacesTheInferredStatus() async {
        let h = await Harness(pr(head: "a", .success))
        h.push("b")

        await h.poll(pr(head: "z", .success))
        #expect(h.shown == .success)
    }

    @Test func requestsWithoutCIOrAlreadyMergedAreUnchanged() async {
        let noCI = await Harness(pr(head: "a", .none))
        noCI.push("b")
        #expect(noCI.shown == PRInfo.Checks.none)

        let merged = await Harness(pr(head: "a", .none, state: .merged))
        merged.push("b")
        #expect(merged.store.infos["/wt"]?.state == .merged)
        #expect(merged.shown == PRInfo.Checks.none)
    }

    @Test func aMergeEndsTheInferredStatus() async {
        let h = await Harness(pr(head: "a", .success))
        h.push("b")

        await h.poll(pr(head: "b", .none, state: .merged))
        #expect(h.shown == PRInfo.Checks.none)
    }

    /// `git commit && git push` clears the worktree's badge on the HEAD
    /// change, so the push can land before it is fetched again.
    @Test func pushWhileTheBadgeIsClearedShowsRunningOnceItReturns() async {
        let h = await Harness(pr(head: "a", .success))
        h.store.clear(worktreePath: "/wt")
        h.push("b")

        await h.poll(pr(head: "a", .success))
        #expect(h.shown == .pending)
    }

    @Test func inferredStatusEmitsNoEventsOrObservations() async {
        let h = await Harness(pr(head: "a", .success))
        var events: [[String: String]] = []
        var observed: [PRInfo.Checks?] = []
        h.store.onTransition = { _, path, attrs in if path == "/wt" { events.append(attrs) } }
        h.store.onObservation = { path, info in if path == "/wt" { observed.append(info?.checks) } }

        h.push("b")
        await h.poll(pr(head: "a", .success))
        await h.poll(pr(head: "b", .none))
        #expect(events.isEmpty)
        #expect(observed == [.success, PRInfo.Checks.none])

        await h.poll(pr(head: "b", .success))
        #expect(events.map { $0["from"] } == ["success"])
        #expect(events.map { $0["to"] } == ["success"])
    }
}

private func pr(
    _ number: Int = 1, head: String, _ checks: PRInfo.Checks, state: PRInfo.State = .open
) -> PRInfo {
    PRInfo(number: number, title: "PR", url: URL(string: "https://github.com/foo/bar/pull/\(number)")!,
           state: state, checks: checks, headSHA: head, fetchedAt: Date())
}

/// Runs every fetch to completion inside `poll`, so no assertion waits on time.
@MainActor
private final class Harness {
    final class Clock { var now = Date(timeIntervalSince1970: 1_000_000) }

    @MainActor final class Detection {
        var fails = false
        var attempts = 0
        func detect() throws -> HostingOrigin? {
            attempts += 1
            if fails { throw URLError(.cannotOpenFile) }
            return HostingOrigin(provider: .github, host: "github.com", owner: "foo", repo: "bar")
        }
    }
    @MainActor final class Repo {
        var entry = RepoEntry(path: "/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/wt", branch: "feature", state: .running),
            WorktreeEntry(path: "/other", branch: "other", state: .running),
        ])
    }

    let clock = Clock()
    let detection = Detection()
    let store: PRStatusStore
    private let refs = RemoteBranchStore()
    private let fetcher = StubFetcher()
    private let ticker = ManualTicker()
    private let work = WorkQueue()
    private let repo = Repo()

    var shown: PRInfo.Checks? { store.infos["/wt"]?.checks }

    init(_ initial: PRInfo) async {
        let (clock, detection, fetcher, work, repo) = (clock, detection, fetcher, work, repo)
        store = PRStatusStore(
            executor: FakeCLIExecutor(),
            fetcherFor: { _ in fetcher },
            detectHost: { _ in try await detection.detect() },
            remoteBranchStore: refs,
            now: { clock.now }
        )
        store.dispatchWork = { work.items.append($0) }
        store.start(ticker: ticker, getRepos: { [repo.entry] })
        push("a")
        await poll(initial)
    }

    /// Moves `origin/feature`, as the ref scan reports after a push or fetch.
    func push(_ tip: String, other: String = "o") {
        let branches = ["feature", "other"].map { BranchRef(name: $0, lastCommitDate: .distantPast) }
        let tips = ["feature": tip, "other": other]
        refs.recordSnapshot(RemoteBranchSnapshot(
            remoteBranches: branches, localBranches: branches, localTips: tips, remoteTips: tips
        ), for: "/repo")
    }

    func poll(_ info: PRInfo) async {
        await fetcher.set(["feature": info, "other": pr(2, head: "o", .success)])
        store.pulse()
        await tick()
    }

    /// A changed origin key makes the next poll detect the origin again.
    func breakOriginDetection() {
        detection.fails = true
        repo.entry.originKey = "changed"
    }

    func failPoll() async {
        await fetcher.set(nil)
        store.pulse()
        await tick()
    }

    /// An ordinary tick, which waits out the poll cadence and any backoff.
    func tick() async {
        await ticker.fire()
        while !work.items.isEmpty { await work.items.removeFirst()() }
    }
}

@MainActor
private final class WorkQueue {
    var items: [@MainActor @Sendable () async -> Void] = []
}

private actor StubFetcher: PRFetcher {
    private var prs: [String: PRInfo]? = [:]
    /// Nil makes every fetch fail.
    func set(_ prs: [String: PRInfo]?) { self.prs = prs }
    func fetch(origin: HostingOrigin, branchesOfInterest: Set<String>) async throws -> RepoPRSnapshot {
        guard let prs else { throw URLError(.notConnectedToInternet) }
        return RepoPRSnapshot(prsByBranch: prs)
    }
}
