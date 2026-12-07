import Testing
import GrafttyProtocol
import Foundation
@testable import GrafttyKit
import GrafttyKitTestSupport

/// PR/MR association keys off the **tracked remote branch**, not the
/// local branch name. GitHub's `gh pr list` keys results by
/// `headRefName` and GitLab's merge request list by `source_branch` —
/// both the remote-side ref. When a worktree's local branch tracks
/// a differently-named upstream (e.g. local `pr-cleanup` →
/// `origin/feature/foo`, or any branch renamed locally only), a
/// literal `prsByBranch[localBranch]` lookup misses and the
/// worktree's PR badge silently disappears. Resolution must use the
/// branch git would push to, i.e. `@{upstream}`.
@Suite("PRStatusStore — upstream-branch lookup", .serialized)
struct PRStatusStoreUpstreamTrackingTests {

    private static let listArgs = [
        "pr", "list", "--repo", "foo/bar",
        "--state", "all", "--limit", "100",
        "--json", "number,title,url,state,headRefName,headRepositoryOwner,statusCheckRollup,mergeable,headRefOid",
    ]
    private static let origin = HostingOrigin(
        provider: .github, host: "github.com", owner: "foo", repo: "bar"
    )

    @MainActor
    @Test("""
@spec PR-8.23: When a worktree's local branch name differs from the remote branch it tracks (via `branch.<name>.merge` / `git push -u`), the application shall associate the worktree with the PR/MR whose head ref equals the tracked remote branch name, not the local branch name. PR fetchers key snapshots by the remote-side head ref (`headRefName` for GitHub, `source_branch` for GitLab), so the previous `prsByBranch[localBranch]` lookup silently dropped the badge whenever the worktree's branch was renamed locally only or its upstream was bound to a differently-named ref.
""")
    func associatesWorktreeWithUpstreamBranchPR() async throws {
        let fake = FakeCLIExecutor()
        fake.stub(
            command: "gh",
            args: Self.listArgs,
            output: CLIOutput(
                stdout: """
                [
                  {"number":77,"title":"Pull","url":"https://github.com/foo/bar/pull/77","state":"OPEN","headRefName":"feature/foo","headRepositoryOwner":{"login":"foo"},"statusCheckRollup":[],"mergeable":"MERGEABLE"}
                ]
                """,
                stderr: "", exitCode: 0
            )
        )

        let remoteBranchStore = RemoteBranchStore(list: { _ in
            RemoteBranchSnapshot(
                remoteBranchNames: ["feature/foo"],
                upstreams: ["local-rename": "feature/foo"]
            )
        })
        remoteBranchStore.refresh(repoPath: "/repo")
        try await waitUntil(timeout: 1.0) {
            remoteBranchStore.hasRemote(repoPath: "/repo", branch: "local-rename")
        }

        let store = PRStatusStore(
            executor: fake,
            detectHost: { _ in Self.origin },
            remoteBranchStore: remoteBranchStore
        )
        let repo = RepoEntry(
            path: "/repo",
            displayName: "repo",
            worktrees: [WorktreeEntry(path: "/wt", branch: "local-rename", state: .running)]
        )
        store.start(ticker: ManualTicker(), getRepos: { [repo] })
        defer { store.stop() }

        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "local-rename")

        try await waitUntil(timeout: 1.0) {
            store.infos["/wt"]?.number == 77
        }

        #expect(store.infos["/wt"]?.number == 77,
                "PR should be associated via tracked upstream `feature/foo`, not local `local-rename`")
        #expect(!store.absent.contains("/wt"))
    }

    @MainActor
    @Test("GitLab fetcher receives the tracked upstream branch in `branchesOfInterest` so the per-MR pipeline fan-out fetches the right MR. Without this, pipeline status for a renamed-locally branch's MR never resolves. Implementation detail of `PR-8.23`.")
    func gitLabFetcherReceivesUpstreamBranchInInterestSet() async throws {
        let observed = ObservedInterest()
        let fetcher = RecordingFetcher(observer: observed, prsByBranch: [:])
        let remoteBranchStore = RemoteBranchStore(list: { _ in
            RemoteBranchSnapshot(
                remoteBranchNames: ["upstream-name"],
                upstreams: ["local-name": "upstream-name"]
            )
        })
        remoteBranchStore.refresh(repoPath: "/repo")
        try await waitUntil(timeout: 1.0) {
            remoteBranchStore.hasRemote(repoPath: "/repo", branch: "local-name")
        }

        let store = PRStatusStore(
            executor: FakeCLIExecutor(),
            fetcherFor: { _ in fetcher },
            detectHost: { _ in HostingOrigin(provider: .gitlab, host: "gitlab.com", owner: "foo", repo: "bar") },
            remoteBranchStore: remoteBranchStore
        )
        let repo = RepoEntry(
            path: "/repo",
            displayName: "repo",
            worktrees: [WorktreeEntry(path: "/wt", branch: "local-name", state: .running)]
        )
        store.start(ticker: ManualTicker(), getRepos: { [repo] })
        defer { store.stop() }

        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "local-name")
        try await waitUntil(timeout: 1.0) {
            await observed.captured() == ["upstream-name"]
        }

        #expect(await observed.captured() == ["upstream-name"])
    }

    private func waitUntil(
        timeout: TimeInterval,
        condition: @escaping @MainActor @Sendable () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        let succeeded = await condition()
        #expect(succeeded, "waitUntil timed out")
    }
}

private actor ObservedInterest {
    private var seen: Set<String> = []
    func record(_ branches: Set<String>) { seen = branches }
    func captured() -> Set<String> { seen }
}

private actor RecordingFetcher: PRFetcher {
    private let observer: ObservedInterest
    private let prsByBranch: [String: PRInfo]

    init(observer: ObservedInterest, prsByBranch: [String: PRInfo]) {
        self.observer = observer
        self.prsByBranch = prsByBranch
    }

    func fetch(
        origin: HostingOrigin,
        branchesOfInterest: Set<String>
    ) async throws -> RepoPRSnapshot {
        await observer.record(branchesOfInterest)
        return RepoPRSnapshot(prsByBranch: prsByBranch)
    }
}

extension PRStatusStoreUpstreamTrackingTests {
    @MainActor
    @Test("@spec CONTEXT-98: While a worktree's branch has no remote branch and matches no pull request, the application shall record that the worktree has no pull request, so one opened along with the first push is recorded as opened.")
    func anUnpushedBranchIsObservedWithoutAPullRequest() async throws {
        let remoteBranchStore = RemoteBranchStore(list: { _ in RemoteBranchSnapshot(remoteBranchNames: ["main"], upstreams: [:]) })
        remoteBranchStore.refresh(repoPath: "/repo")
        try await waitUntil(timeout: 1.0) { remoteBranchStore.hasRemote(repoPath: "/repo", branch: "main") }
        let store = PRStatusStore(executor: FakeCLIExecutor(), detectHost: { _ in nil }, remoteBranchStore: remoteBranchStore)
        let repo = RepoEntry(path: "/repo", displayName: "repo",
                             worktrees: [WorktreeEntry(path: "/wt", branch: "feature", state: .running)])
        store.start(ticker: ManualTicker(), getRepos: { [repo] })
        defer { store.stop() }
        var observed: [String] = []
        store.onObservation = { path, info in if info == nil { observed.append(path) } }

        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "feature")

        #expect(observed == ["/wt"])
        var history = WorktreeHistory()
        history.observeForge(nil, at: Date(timeIntervalSinceReferenceDate: 10))
        history.observeForge(.init(number: 7, title: "Add it", state: .open, headSHA: "abc", checks: nil),
                             at: Date(timeIntervalSinceReferenceDate: 20))
        #expect(history.forgeEvents?.map(\.kind) == [.opened])
    }
}

extension PRStatusStoreUpstreamTrackingTests {
    private static let unknownRepo = RepoEntry(path: "/repo", displayName: "repo",
                                               worktrees: [WorktreeEntry(path: "/wt", branch: "feature", state: .running)])

    @MainActor
    @Test("@spec CONTEXT-101: If a repository's remote branches have not been listed yet, or its hosting provider could not be determined, then the application shall not record that its worktrees have no pull request, so a pull request that already existed is not recorded as opened by the next poll.")
    func anUnlistedRepositoryIsNotObservedWithoutAPullRequest() {
        // Never refreshed: whether `feature` has a remote branch is not known yet.
        let remoteBranchStore = RemoteBranchStore(list: { _ in RemoteBranchSnapshot(remoteBranchNames: ["feature"], upstreams: [:]) })
        let store = PRStatusStore(executor: FakeCLIExecutor(), detectHost: { _ in nil }, remoteBranchStore: remoteBranchStore)
        store.start(ticker: ManualTicker(), getRepos: { [Self.unknownRepo] })
        defer { store.stop() }
        var observed: [String] = []
        store.onObservation = { path, info in if info == nil { observed.append(path) } }

        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "feature")

        #expect(observed.isEmpty)
    }

    @MainActor
    @Test func aFailedHostDetectionIsNotObservedWithoutAPullRequest() async throws {
        struct DetectionFailed: Error {}
        let remoteBranchStore = RemoteBranchStore(list: { _ in RemoteBranchSnapshot(remoteBranchNames: ["feature"], upstreams: [:]) })
        remoteBranchStore.refresh(repoPath: "/repo")
        try await waitUntil(timeout: 1.0) { remoteBranchStore.hasRemote(repoPath: "/repo", branch: "feature") }
        let store = PRStatusStore(executor: FakeCLIExecutor(), detectHost: { _ in throw DetectionFailed() },
                                  remoteBranchStore: remoteBranchStore)
        store.start(ticker: ManualTicker(), getRepos: { [Self.unknownRepo] })
        defer { store.stop() }
        var observed: [String] = []
        store.onObservation = { path, info in if info == nil { observed.append(path) } }

        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "feature")
        // The poll ran and found nothing to show: the worktree is marked absent.
        try await waitUntil(timeout: 1.0) { store.absent.contains("/wt") }

        #expect(observed.isEmpty)
    }
}
