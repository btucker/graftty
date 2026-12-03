import Testing
import GrafttyKitTestSupport
import GrafttyProtocol
import Foundation
@testable import GrafttyKit

@Suite("@spec PR-7.12: When the user selects a worktree, the application shall refresh its pull request immediately unless a successful repository query covering that worktree completed within five seconds.")
struct PRStatusStoreRefreshBypassTests {

    actor CountingFetcher: PRFetcher {
        private(set) var invocations = 0
        private let response: RepoPRSnapshot
        init(response: RepoPRSnapshot) { self.response = response }
        func fetch(
            origin: HostingOrigin,
            branchesOfInterest: Set<String>
        ) async throws -> RepoPRSnapshot {
            invocations += 1
            return response
        }
    }

    private static let origin = HostingOrigin(
        provider: .github, host: "github.com", owner: "foo", repo: "bar"
    )

    private static func snapshot(number: Int, state: PRInfo.State) -> RepoPRSnapshot {
        RepoPRSnapshot(prsByBranch: [
            "feat": PRInfo(
                number: number,
                title: "PR\(number)",
                url: URL(string: "https://github.com/foo/bar/pull/\(number)")!,
                state: state,
                checks: .none,
                fetchedAt: Date()
            )
        ])
    }

    @MainActor
    @Test func backToBackRefreshesBothFetchOnceTheInFlightSlotReleases() async throws {
        let fetcher = CountingFetcher(response: Self.snapshot(number: 42, state: .open))
        let store = PRStatusStore(
            executor: FakeCLIExecutor(),
            fetcherFor: { _ in fetcher },
            detectHost: { _ in Self.origin }
        )

        let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/wt", branch: "feat")
        ])
        store.start(ticker: ManualTicker(), getRepos: { [repo] })
        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "feat")
        for _ in 0..<200 {
            if await fetcher.invocations >= 1 && !store.isInFlightForTesting("/repo") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await fetcher.invocations == 1, "first refresh should fetch")
        #expect(!store.isInFlightForTesting("/repo"))

        // Navigation can reuse this success. Manual refresh always queries.
        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "feat", onSelection: true)
        #expect(!store.isInFlightForTesting("/repo"))
        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "feat")
        for _ in 0..<200 {
            if await fetcher.invocations >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(
            await fetcher.invocations == 2,
            "manual refresh bypasses recent success"
        )
    }
}
