import Foundation
import GrafttyProtocol

extension PRInfo {
    /// Prefer open requests, then the newest request within each group.
    var selectionRank: (Int, Int) { (state == .open ? 1 : 0, number) }
}

/// Snapshot of all PRs/MRs that can be associated with the worktrees
/// of a single repo. Keyed by head-branch name (the same value
/// `WorktreeEntry.branch` holds for a worktree checked out on that
/// branch). Both open and merged PRs may appear; for any branch that
/// has both, the resolver inside the fetcher prefers `.open`.
///
/// @spec PR-8.12
public struct RepoPRSnapshot: Sendable, Equatable {
    public let prsByBranch: [String: PRInfo]

    public init(prsByBranch: [String: PRInfo]) {
        self.prsByBranch = prsByBranch
    }

    /// Head ref of the PR/MR whose head commit is `sha`, ignoring PRs
    /// whose head ref is in `excludedHeadRefs`. Prefers open over
    /// terminal, then the highest number. See `PR-1.3`.
    public func headRef(forHeadCommit sha: String, excludingHeadRefs excludedHeadRefs: Set<String>) -> String? {
        prsByBranch
            .filter { $0.value.headSHA == sha && !excludedHeadRefs.contains($0.key) }
            .max { $0.value.selectionRank < $1.value.selectionRank }?
            .key
    }
}

/// Fetches a PR/MR snapshot for an entire repo. The GitHub GraphQL
/// batch includes head checks and mergeability in one request.
///
/// `branchesOfInterest` is a hint: when a provider's list endpoint
/// doesn't include CI status (GitLab's merge request list is the
/// motivating case — pipeline status only ships in the per-MR
/// detail payload), the implementation may restrict secondary
/// fetches to the provided branches so a repo with 100 MRs and 5
/// worktrees doesn't trigger 100 pipeline calls per tick.
///
/// @spec PR-8.13
public protocol PRFetcher: Sendable {
    func fetch(
        origin: HostingOrigin,
        branchesOfInterest: Set<String>
    ) async throws -> RepoPRSnapshot
}

public extension PRFetcher {
    /// Subprocess timeout for the poll-driven host CLI calls (`gh api
    /// graphql`, `glab api`). Kept below the PR poller's 30s
    /// in-flight cap (PR-8.17) so a wedged `gh`/`glab` is SIGTERMed and
    /// surfaces as a failure that feeds the backoff, instead of leaking a
    /// hung subprocess on every supersession.
    static var fetchTimeout: Duration { .seconds(20) }
}
