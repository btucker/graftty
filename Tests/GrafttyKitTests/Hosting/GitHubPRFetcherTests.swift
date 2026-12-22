import Testing
import GrafttyProtocol
import Foundation
@testable import GrafttyKit

func gitHubPRResponse(_ pullRequests: String) -> String {
    #"{"data":{"repository":{"pullRequests":{"nodes":\#(pullRequests)}}}}"#
}

@Suite("GitHubPRFetcher")
struct GitHubPRFetcherTests {
    let origin = HostingOrigin(provider: .github, host: "github.com", owner: "btucker", repo: "graftty")

    func loadFixture(_ name: String) -> String {
        let url = Bundle.module.url(forResource: name, withExtension: "json")!
        return try! String(contentsOf: url, encoding: .utf8)
    }

    @Test func returnsOpenPRWithPassingChecks() async throws {
        let fake = FakeCLIExecutor()
        fake.stub(
            command: "gh",
            args: GitHubPRFetcher.listArguments(origin: origin),
            output: CLIOutput(stdout: loadFixture("gh-pr-open-passing"), stderr: "", exitCode: 0)
        )

        let fetcher = GitHubPRFetcher(executor: fake, now: { Date(timeIntervalSince1970: 100) })
        let snapshot = try await fetcher.fetch(origin: origin, branchesOfInterest: [])

        let pr = snapshot.prsByBranch["feature/git-improvements"]
        #expect(pr?.number == 412)
        #expect(pr?.state == .open)
        #expect(pr?.checks == .success)
        #expect(pr?.headSHA == "github-head")
        #expect(pr?.mergeable == .mergeable)
        #expect(pr?.title == "Add PR/MR status button to breadcrumb")
        #expect(pr?.url.absoluteString == "https://github.com/btucker/graftty/pull/412")
    }

    @Test("""
    @spec PR-8.32: When a cancelled GitHub Actions run for an open pull request's head commit shares its app, workflow, triggering push, and push or pull_request event with a newer run, the application shall exclude the cancelled run's checks from the fetched contexts. A queued replacement shall report pending unless a current check reports failure or GitHub reports failure for a truncated check list.
    """)
    func reportsPassingReplacementWorkflow() async throws {
        let fake = FakeCLIExecutor()
        fake.stub(
            command: "gh",
            args: GitHubPRFetcher.listArguments(origin: origin),
            output: CLIOutput(stdout: loadFixture("gh-pr-replaced-ci"), stderr: "", exitCode: 0)
        )

        let snapshot = try await GitHubPRFetcher(executor: fake).fetch(origin: origin)
        let pr = try #require(snapshot.prsByBranch["mobile-layout-settling"])
        #expect(pr.headSHA == "244fd7b68ff91f211323ad97e69fc2aafe724120")
        #expect(pr.checks == .success)
    }

    @Test func queuedReplacementIsPendingBeforeItsJobsAppear() async throws {
        let checks = try await fetchChecks(
            jobs: #"{"status":"COMPLETED","conclusion":"FAILURE","checkSuite":{"id":"old"}}"#,
            latestStatus: "QUEUED",
            latestConclusion: nil
        )
        #expect(checks == .pending)
    }

    @Test func currentFailureWinsOverQueuedJobs() async throws {
        let checks = try await fetchChecks(
            jobs: """
            {"status":"COMPLETED","conclusion":"FAILURE","checkSuite":{"id":"latest"}},
            {"status":"QUEUED","checkSuite":{"id":"latest"}}
            """,
            latestStatus: "IN_PROGRESS",
            latestConclusion: nil
        )
        #expect(checks == .failure)
    }

    @Test func replacementThatFailsBeforeCreatingJobsIsFailure() async throws {
        let checks = try await fetchChecks(
            jobs: #"{"status":"COMPLETED","conclusion":"FAILURE","checkSuite":{"id":"old"}}"#,
            latestConclusion: "STARTUP_FAILURE"
        )
        #expect(checks == .failure)
    }

    @Test(arguments: [
        #"{"app":{"id":"actions"},"push":{"id":"push"},"workflowRun":{"runNumber":20,"event":"push","workflow":{"id":"ci"}}}"#,
        #"{"app":{"id":"actions"},"push":{"id":"push"},"workflowRun":{"runNumber":20,"event":"pull_request","workflow":{"id":"other-ci"}}}"#,
        #"{"app":{"id":"other-app"},"push":{"id":"push"},"workflowRun":{"runNumber":20,"event":"pull_request","workflow":{"id":"ci"}}}"#,
        #"{"app":{"id":"actions"},"push":{"id":"other-push"},"workflowRun":{"runNumber":20,"event":"pull_request","workflow":{"id":"ci"}}}"#,
        #"{"app":{"id":"actions"},"push":null,"workflowRun":{"runNumber":20,"event":"pull_request","workflow":{"id":"ci"}}}"#,
        #"{"app":{"id":"other-app"},"workflowRun":null}"#,
    ])
    func keepsSameNamedFailuresWithoutSharedRunIdentity(suite: String) async throws {
        let checks = try await fetchChecks(
            jobs: """
            {"name":"build","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"id":"latest"}},
            {"name":"build","status":"COMPLETED","conclusion":"FAILURE","checkSuite":{"id":"old"}}
            """,
            oldSuiteIdentity: suite
        )
        #expect(checks == .failure)
    }

    @Test func keepsManualDispatchesIndependent() async throws {
        let checks = try await fetchChecks(
            jobs: """
            {"status":"COMPLETED","conclusion":"FAILURE","checkSuite":{"id":"old"}},
            {"status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"id":"latest"}}
            """,
            oldSuiteIdentity: #"{"app":{"id":"actions"},"push":{"id":"push"},"workflowRun":{"runNumber":20,"event":"workflow_dispatch","workflow":{"id":"ci"}}}"#,
            latestEvent: "workflow_dispatch"
        )
        #expect(checks == .failure)
    }

    @Test func keepsLegacyStatusIndependentFromCheckRuns() async throws {
        let checks = try await fetchChecks(
            jobs: """
            {"context":"build","state":"ERROR"},
            {"name":"build","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"id":"latest"}}
            """
        )
        #expect(checks == .failure)
    }

    @Test func nullableSuitesStillAllowLegacyStatus() async throws {
        let checks = try await fetchChecks(jobs: #"{"context":"build","state":"PENDING"}"#, suitesAvailable: false)
        #expect(checks == .pending)
    }

    @Test func keepsJobsInCurrentSuiteAfterPartialRerun() async throws {
        // GitHub's rollup includes jobs carried forward from before the rerun.
        let checks = try await fetchChecks(
            jobs: """
            {"name":"retried","status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"id":"latest"}},
            {"name":"carried-forward","status":"COMPLETED","conclusion":"SKIPPED","checkSuite":{"id":"latest"}}
            """
        )
        #expect(checks == .none)
    }

    @Test func keepsFailureFromCompletedRunInSameWorkflow() async throws {
        let checks = try await fetchChecks(
            jobs: """
            {"status":"COMPLETED","conclusion":"FAILURE","checkSuite":{"id":"old"}},
            {"status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"id":"latest"}}
            """,
            oldConclusion: "FAILURE"
        )
        #expect(checks == .failure)
    }

    @Test func fallsBackToGitHubStateWhenCheckPageIsIncomplete() async throws {
        let checks = try await fetchChecks(
            jobs: #"{"status":"COMPLETED","conclusion":"SUCCESS","checkSuite":{"id":"latest"}}"#,
            hasNextPage: true
        )
        #expect(checks == .failure)
    }

    @Test func dropsChecksIfHeadRefMovesDuringQuery() async throws {
        let checks = try await fetchChecks(jobs: #"{"state":"FAILURE"}"#, queriedCommit: "new-head")
        #expect(checks == .none)
    }

    private func fetchChecks(
        jobs: String,
        oldSuiteIdentity: String = #"{"app":{"id":"actions"},"push":{"id":"push"},"workflowRun":{"runNumber":20,"event":"pull_request","workflow":{"id":"ci"}}}"#,
        oldConclusion: String = "CANCELLED",
        latestStatus: String = "COMPLETED",
        latestConclusion: String? = "SUCCESS",
        latestEvent: String = "pull_request",
        suitesAvailable: Bool = true,
        hasNextPage: Bool = false,
        queriedCommit: String = "head"
    ) async throws -> PRInfo.Checks {
        let identityFields = oldSuiteIdentity.dropFirst().dropLast()
        let conclusion = latestConclusion.map { "\"\($0)\"" } ?? "null"
        let suites = """
        {"nodes":[
          {"id":"latest","status":"\(latestStatus)","conclusion":\(conclusion),"app":{"id":"actions"},"push":{"id":"push"},
           "workflowRun":{"runNumber":21,"event":"\(latestEvent)","workflow":{"id":"ci"}}},
          {"id":"old","status":"COMPLETED","conclusion":"\(oldConclusion)",\(identityFields)}
        ]}
        """
        let response = gitHubPRResponse("""
        [{
          "number":1,"title":"CI","url":"https://github.com/btucker/graftty/pull/1","state":"OPEN",
          "headRefName":"ci","headRefOid":"head","headRepositoryOwner":{"login":"btucker"},
          "headRef":{"target":{
            "oid":"\(queriedCommit)",
            "statusCheckRollup":{"state":"FAILURE","contexts":{"pageInfo":{"hasNextPage":\(hasNextPage)},"nodes":[\(jobs)]}},
            "checkSuites":\(suitesAvailable ? suites : "null")
          }}
        }]
        """)
        let fake = FakeCLIExecutor()
        fake.stub(command: "gh", args: GitHubPRFetcher.listArguments(origin: origin),
                  output: CLIOutput(stdout: response, stderr: "", exitCode: 0))
        let snapshot = try await GitHubPRFetcher(executor: fake).fetch(origin: origin)
        return try #require(snapshot.prsByBranch["ci"]).checks
    }

    @Test func returnsMergedPRWhenNoOpen() async throws {
        let fake = FakeCLIExecutor()
        fake.stub(
            command: "gh",
            args: GitHubPRFetcher.listArguments(origin: origin),
            output: CLIOutput(stdout: loadFixture("gh-pr-merged"), stderr: "", exitCode: 0)
        )

        let fetcher = GitHubPRFetcher(executor: fake, now: { Date() })
        let snapshot = try await fetcher.fetch(origin: origin, branchesOfInterest: [])

        let pr = snapshot.prsByBranch["feature/github-integration"]
        #expect(pr?.number == 398)
        #expect(pr?.state == .merged)
        #expect(pr?.checks == PRInfo.Checks.none)
    }

    @Test("""
    @spec PR-1.1: When the application resolves the PR for a worktree's branch on a GitHub origin, it shall scope the lookup to PRs whose head ref lives in the same repository as the base so that PRs from forks which happen to share the branch name are not associated with the worktree. Per-repo batched fetching applies the filter post-hoc by comparing each PR's `headRepositoryOwner.login` (case-insensitive) against the origin's owner and dropping PRs from other repositories before they reach the per-worktree distribution.
    """)
    func filtersOutForkPRsViaHeadRepositoryOwner() async throws {
        let fake = FakeCLIExecutor()
        fake.stub(
            command: "gh",
            args: GitHubPRFetcher.listArguments(origin: origin),
            output: CLIOutput(stdout: loadFixture("gh-pr-fork-open"), stderr: "", exitCode: 0)
        )

        let fetcher = GitHubPRFetcher(executor: fake, now: { Date() })
        let snapshot = try await fetcher.fetch(origin: origin, branchesOfInterest: [])

        #expect(snapshot.prsByBranch.isEmpty, "fork PRs must be filtered out")
    }

    @Test func matchesOwnerCaseInsensitively() async throws {
        let mixedCaseOrigin = HostingOrigin(
            provider: .github, host: "github.com", owner: "BTucker", repo: "graftty"
        )
        let fake = FakeCLIExecutor()
        fake.stub(
            command: "gh",
            args: GitHubPRFetcher.listArguments(origin: mixedCaseOrigin),
            output: CLIOutput(stdout: loadFixture("gh-pr-open-passing"), stderr: "", exitCode: 0)
        )

        let fetcher = GitHubPRFetcher(executor: fake, now: { Date() })
        let snapshot = try await fetcher.fetch(origin: mixedCaseOrigin, branchesOfInterest: [])
        #expect(snapshot.prsByBranch["feature/git-improvements"]?.number == 412)
    }

    @Test(arguments: [("ssh.github.com", "github.com"), ("github.example.com", "github.example.com")])
    func usesTheGitHubAPIHostname(remoteHost: String, apiHost: String) {
        let origin = HostingOrigin(provider: .github, host: remoteHost, owner: "owner", repo: "repo")
        #expect(GitHubPRFetcher.listArguments(origin: origin).prefix(3) == ["api", "graphql", "--hostname=\(apiHost)"])
    }

    @Test func returnsEmptySnapshotWhenNoOpenOrMerged() async throws {
        let fake = FakeCLIExecutor()
        fake.stub(
            command: "gh",
            args: GitHubPRFetcher.listArguments(origin: origin),
            output: CLIOutput(stdout: loadFixture("gh-pr-empty"), stderr: "", exitCode: 0)
        )

        let fetcher = GitHubPRFetcher(executor: fake, now: { Date() })
        let snapshot = try await fetcher.fetch(origin: origin, branchesOfInterest: [])
        #expect(snapshot.prsByBranch.isEmpty)
    }

    @Test("""
    @spec PR-5.5: When the application stores a PR/MR title into a `PRInfo` for display (breadcrumb `PRButton`, accessibility label, tooltip), it shall first strip every Unicode bidirectional-override scalar (the embedding, override, and isolate families — the same ranges as `ATTN-1.14`). PR titles are author-controlled, including authors who submit from malicious forks; a poisoned title like `"Fix \\u{202E}redli\\u{202C} helper"` would otherwise render RTL-reversed in the breadcrumb as `"Fix ildeeper helper"`-style text — the same Trojan Source visual deception (CVE-2021-42574) `ATTN-1.14` and `LAYOUT-2.18` block on self-owned surfaces. Unlike those surfaces, the PR-title path STRIPS rather than REJECTS: a poisoned title shouldn't hide the PR entirely from the user (they still need to see "a PR exists"); stripping yields a legible-ish version and the user can click through to the hosting provider for the raw text. Applies to both `GitHubPRFetcher` and `GitLabPRFetcher`.
    """)
    func stripsBidiOverrideScalarsFromTitle() async throws {
        let rawJSON = #"""
        [{"number":1,"title":"Fix \#u{202E}redli\#u{202C} helper","url":"https://github.com/btucker/graftty/pull/1","state":"OPEN","headRefName":"feature/git-improvements","headRepositoryOwner":{"login":"btucker"},"mergeable":"MERGEABLE","headRefOid":"test-head-1","headRef":null}]
        """#
        let fake = FakeCLIExecutor()
        fake.stub(command: "gh", args: GitHubPRFetcher.listArguments(origin: origin),
                  output: CLIOutput(stdout: gitHubPRResponse(rawJSON), stderr: "", exitCode: 0))

        let fetcher = GitHubPRFetcher(executor: fake, now: { Date() })
        let snapshot = try await fetcher.fetch(origin: origin, branchesOfInterest: [])
        let pr = snapshot.prsByBranch["feature/git-improvements"]

        #expect(pr?.number == 1)
        #expect(pr?.title == "Fix redli helper")
    }

    @Test("""
    @spec PR-8.14: When the application polls a GitHub repository's pull requests, it shall fetch the 100 most recently updated PRs, their head checks, and mergeability in one GraphQL request per repository and distribute the snapshot to worktrees by head ref.
    """)
    func issuesOneCallPerRepoCoveringAllBranches() async throws {
        let fake = FakeCLIExecutor()
        let multiPR = """
        [
          {"number":1,"title":"A","url":"https://github.com/btucker/graftty/pull/1","state":"OPEN","headRefName":"branchA","headRepositoryOwner":{"login":"btucker"},"mergeable":"MERGEABLE","headRefOid":"test-head-1","headRef":{"target":{"oid":"test-head-1","statusCheckRollup":{"state":"SUCCESS","contexts":{"pageInfo":{"hasNextPage":false},"nodes":[{"status":"COMPLETED","conclusion":"SUCCESS"}]}},"checkSuites":{"nodes":[]}}}},
          {"number":2,"title":"B","url":"https://github.com/btucker/graftty/pull/2","state":"OPEN","headRefName":"branchB","headRepositoryOwner":{"login":"btucker"},"mergeable":"CONFLICTING","headRefOid":"test-head-2","headRef":{"target":{"oid":"test-head-2","statusCheckRollup":{"state":"SUCCESS","contexts":{"pageInfo":{"hasNextPage":false},"nodes":[{"status":"IN_PROGRESS"}]}},"checkSuites":{"nodes":[]}}}},
          {"number":3,"title":"C","url":"https://github.com/btucker/graftty/pull/3","state":"MERGED","headRefName":"branchC","headRepositoryOwner":{"login":"btucker"},"mergeable":"UNKNOWN","headRefOid":"test-head-3","headRef":{"target":null}}
        ]
        """
        fake.stub(command: "gh", args: GitHubPRFetcher.listArguments(origin: origin),
                  output: CLIOutput(stdout: gitHubPRResponse(multiPR), stderr: "", exitCode: 0))

        let fetcher = GitHubPRFetcher(executor: fake, now: { Date() })
        // Caller asks about three branches; only one CLI call is fired.
        let snapshot = try await fetcher.fetch(
            origin: origin,
            branchesOfInterest: ["branchA", "branchB", "branchC"]
        )

        #expect(fake.invocations.count == 1, "expected exactly one `gh` subprocess for the whole repo")
        #expect(fake.invocations.first?.args.prefix(3) == ["api", "graphql", "--hostname=github.com"])
        #expect(fake.invocations.first?.args.last?.contains("orderBy: {field: UPDATED_AT, direction: DESC}") == true)
        #expect(snapshot.prsByBranch["branchA"]?.checks == .success)
        #expect(snapshot.prsByBranch["branchB"]?.checks == .pending)
        #expect(snapshot.prsByBranch["branchB"]?.mergeable == .conflicting)
        #expect(snapshot.prsByBranch["branchC"]?.state == .merged)
    }

    @Test("""
    @spec PR-1.2: If multiple same-repository requests reuse a head branch, then the application shall prefer an open request and otherwise choose the highest request number, regardless of update order.
    """)
    func recentActivityOnAnOlderPRDoesNotReplaceANewerMerge() async throws {
        let fake = FakeCLIExecutor()
        let rows = """
        [
          {"number":1,"title":"Old","url":"https://github.com/btucker/graftty/pull/1","state":"CLOSED","headRefName":"feat","headRepositoryOwner":{"login":"btucker"}},
          {"number":2,"title":"New","url":"https://github.com/btucker/graftty/pull/2","state":"MERGED","headRefName":"feat","headRepositoryOwner":{"login":"btucker"}}
        ]
        """
        fake.stub(command: "gh", args: GitHubPRFetcher.listArguments(origin: origin),
                  output: CLIOutput(stdout: gitHubPRResponse(rows), stderr: "", exitCode: 0))

        let snapshot = try await GitHubPRFetcher(executor: fake).fetch(origin: origin)
        #expect(snapshot.prsByBranch["feat"]?.number == 2)
        #expect(snapshot.prsByBranch["feat"]?.state == .merged)
    }

    @Test func openPRWinsOverMergedForSameBranch() async throws {
        // Same branch, two PR rows: one open, one merged. The open
        // one wins (the merged one is presumably an old, closed
        // attempt at the same feature).
        let fake = FakeCLIExecutor()
        let stdout = """
        [
          {"number":99,"title":"old","url":"https://github.com/btucker/graftty/pull/99","state":"MERGED","headRefName":"feat","headRepositoryOwner":{"login":"btucker"},"mergeable":"UNKNOWN","headRefOid":"test-head-99","headRef":null},
          {"number":100,"title":"new","url":"https://github.com/btucker/graftty/pull/100","state":"OPEN","headRefName":"feat","headRepositoryOwner":{"login":"btucker"},"mergeable":"MERGEABLE","headRefOid":"test-head-100","headRef":null}
        ]
        """
        fake.stub(command: "gh", args: GitHubPRFetcher.listArguments(origin: origin),
                  output: CLIOutput(stdout: gitHubPRResponse(stdout), stderr: "", exitCode: 0))

        let fetcher = GitHubPRFetcher(executor: fake, now: { Date() })
        let snapshot = try await fetcher.fetch(origin: origin, branchesOfInterest: [])
        #expect(snapshot.prsByBranch["feat"]?.number == 100)
        #expect(snapshot.prsByBranch["feat"]?.state == .open)
    }

    @Test func returnsClosedUnmergedPR() async throws {
        let fake = FakeCLIExecutor()
        let stdout = """
        [
          {"number":55,"title":"abandoned","url":"https://github.com/btucker/graftty/pull/55","state":"CLOSED","headRefName":"feat","headRepositoryOwner":{"login":"btucker"},"mergeable":"CONFLICTING","headRefOid":"test-head-55","headRef":{"target":{"oid":"test-head-55","statusCheckRollup":{"state":"FAILURE","contexts":{"pageInfo":{"hasNextPage":false},"nodes":[{"status":"COMPLETED","conclusion":"FAILURE"}]}},"checkSuites":{"nodes":[]}}}}
        ]
        """
        fake.stub(command: "gh", args: GitHubPRFetcher.listArguments(origin: origin),
                  output: CLIOutput(stdout: gitHubPRResponse(stdout), stderr: "", exitCode: 0))

        let fetcher = GitHubPRFetcher(executor: fake, now: { Date() })
        let snapshot = try await fetcher.fetch(origin: origin, branchesOfInterest: [])
        let pr = snapshot.prsByBranch["feat"]
        #expect(pr?.number == 55)
        #expect(pr?.state == .closed)
        // CI / mergeable on a terminal PR are stale (`isTerminal`
        // branch in the fetcher) — checks roll up FAILURE and
        // mergeable is CONFLICTING in the stub, both must collapse.
        #expect(pr?.checks == PRInfo.Checks.none)
        #expect(pr?.mergeable == .unknown)
    }

    @Test func openPRWinsOverClosedForSameBranch() async throws {
        let fake = FakeCLIExecutor()
        let stdout = """
        [
          {"number":201,"title":"old","url":"https://github.com/btucker/graftty/pull/201","state":"CLOSED","headRefName":"feat","headRepositoryOwner":{"login":"btucker"},"mergeable":"UNKNOWN","headRefOid":"test-head-201","headRef":null},
          {"number":202,"title":"new","url":"https://github.com/btucker/graftty/pull/202","state":"OPEN","headRefName":"feat","headRepositoryOwner":{"login":"btucker"},"mergeable":"MERGEABLE","headRefOid":"test-head-202","headRef":null}
        ]
        """
        fake.stub(command: "gh", args: GitHubPRFetcher.listArguments(origin: origin),
                  output: CLIOutput(stdout: gitHubPRResponse(stdout), stderr: "", exitCode: 0))

        let fetcher = GitHubPRFetcher(executor: fake, now: { Date() })
        let snapshot = try await fetcher.fetch(origin: origin, branchesOfInterest: [])
        #expect(snapshot.prsByBranch["feat"]?.number == 202)
        #expect(snapshot.prsByBranch["feat"]?.state == .open)
    }
}

@Suite("GitHubPRFetcher.rollup")
struct GitHubPRFetcherRollupTests {

    private static func check(status: String? = nil, conclusion: String? = nil, state: String? = nil)
        -> GitHubPRFetcher.RawCheck
    {
        GitHubPRFetcher.RawCheck(status: status, conclusion: conclusion, state: state, checkSuite: nil)
    }

    @Test func emptyIsNone() {
        #expect(GitHubPRFetcher.rollup([]) == PRInfo.Checks.none)
    }

    @Test func anyFailureWins() {
        #expect(GitHubPRFetcher.rollup([
            Self.check(status: "COMPLETED", conclusion: "SUCCESS"),
            Self.check(status: "COMPLETED", conclusion: "FAILURE"),
        ]) == .failure)
    }

    @Test func inProgressBeatsSuccess() {
        #expect(GitHubPRFetcher.rollup([
            Self.check(status: "COMPLETED", conclusion: "SUCCESS"),
            Self.check(status: "IN_PROGRESS"),
        ]) == .pending)
    }

    @Test func statusContextPendingIsPending() {
        #expect(GitHubPRFetcher.rollup([Self.check(state: "PENDING")]) == .pending)
    }

    @Test func queuedStatusIsPending() {
        #expect(GitHubPRFetcher.rollup([Self.check(status: "QUEUED")]) == .pending)
    }

    @Test func allPassIsSuccess() {
        #expect(GitHubPRFetcher.rollup([
            Self.check(status: "COMPLETED", conclusion: "SUCCESS"),
            Self.check(state: "SUCCESS"),
        ]) == .success)
    }

    @Test func skippingDoesNotCountAsSuccess() {
        // One skipped check alongside a passing one: don't promote
        // to "success" — user probably wants visibility that not
        // everything ran.
        #expect(GitHubPRFetcher.rollup([
            Self.check(status: "COMPLETED", conclusion: "SUCCESS"),
            Self.check(status: "COMPLETED", conclusion: "SKIPPED"),
        ]) == PRInfo.Checks.none)
    }

    @Test func actionRequiredCountsAsFailure() {
        #expect(GitHubPRFetcher.rollup([
            Self.check(status: "COMPLETED", conclusion: "ACTION_REQUIRED"),
        ]) == .failure)
    }
}

@Suite("GitHubPRFetcher.mapMergeable")
struct GitHubPRFetcherMergeableTests {
    @Test func mergeable() { #expect(GitHubPRFetcher.mapMergeable("MERGEABLE") == .mergeable) }
    @Test func conflicting() { #expect(GitHubPRFetcher.mapMergeable("CONFLICTING") == .conflicting) }
    @Test func unknownPassesThrough() { #expect(GitHubPRFetcher.mapMergeable("UNKNOWN") == .unknown) }
    @Test func nilIsUnknown() { #expect(GitHubPRFetcher.mapMergeable(nil) == .unknown) }
    @Test func caseInsensitive() { #expect(GitHubPRFetcher.mapMergeable("mergeable") == .mergeable) }
}
