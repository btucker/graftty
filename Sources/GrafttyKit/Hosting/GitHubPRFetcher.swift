import Foundation
import GrafttyProtocol

/// Fetches the 100 newest pull requests, their head checks, and their
/// mergeability in one GitHub GraphQL request per repository.
///
/// @spec PR-8.14
public struct GitHubPRFetcher: PRFetcher {
    private let executor: CLIExecutor
    private let now: @Sendable () -> Date

    public init(
        executor: CLIExecutor = CLIRunner(),
        now: @Sendable @escaping () -> Date = { Date() }
    ) {
        self.executor = executor
        self.now = now
    }

    public func fetch(
        origin: HostingOrigin,
        branchesOfInterest _: Set<String> = []
    ) async throws -> RepoPRSnapshot {
        let raw = try await listPRs(origin: origin)
        let ownerLower = origin.owner.lowercased()
        let fetched = now()

        var byBranch: [String: PRInfo] = [:]
        for pr in raw {
            // PR-1.1: same-repo filter — skip fork PRs whose head
            // ref happens to collide with a local worktree branch.
            guard (pr.headRepositoryOwner?.login ?? "").lowercased() == ownerLower else { continue }
            guard let state = Self.mapState(pr.state) else { continue }

            let info = PRInfo(
                number: pr.number,
                // PR-5.5: strip BIDI-override scalars from the
                // author-controlled title so a poisoned title can't
                // visually deceive via RTL-reversal in the breadcrumb.
                title: BidiOverrides.stripping(pr.title),
                url: pr.url,
                state: state,
                checks: state.isTerminal ? .none : pr.headChecks,
                mergeable: state.isTerminal ? .unknown : Self.mapMergeable(pr.mergeable),
                headSHA: pr.headRefOid,
                fetchedAt: fetched
            )

            // Prefer open over a terminal (merged/closed) PR for the
            // same branch — the open one is the live attempt.
            if let existing = byBranch[pr.headRefName] {
                if existing.state.isTerminal && info.state == .open {
                    byBranch[pr.headRefName] = info
                }
            } else {
                byBranch[pr.headRefName] = info
            }
        }
        return RepoPRSnapshot(prsByBranch: byBranch)
    }

    // MARK: - Internals

    private struct Connection<Node: Decodable>: Decodable {
        let nodes: [Node?]?
        var values: [Node] { nodes?.compactMap { $0 } ?? [] }
    }

    private struct QueryResult: Decodable {
        struct Payload: Decodable {
            struct Repository: Decodable { let pullRequests: Connection<RawPR> }
            let repository: Repository
        }
        let data: Payload
    }

    struct RawCheck: Decodable {
        struct Suite: Decodable { let id: String }
        // CheckRun supplies status and conclusion. StatusContext supplies state.
        let status: String?
        let conclusion: String?
        let state: String?
        let checkSuite: Suite?
    }

    private struct CheckSuite: Decodable {
        struct Identity: Decodable { let id: String }
        struct WorkflowRun: Decodable {
            let workflow: Identity
            let event: String
            let runNumber: Int
        }
        struct WorkflowKey: Hashable {
            let appID: String
            let workflowID: String
            let event: String
            let pushID: String
        }

        let id: String
        let status: String
        let conclusion: String?
        let app: Identity?
        let push: Identity?
        let workflowRun: WorkflowRun?

        var workflowKey: WorkflowKey? {
            guard let app, let push, let workflowRun,
                  workflowRun.event == "pull_request" || workflowRun.event == "push" else { return nil }
            return WorkflowKey(
                appID: app.id, workflowID: workflowRun.workflow.id, event: workflowRun.event, pushID: push.id
            )
        }
    }

    private struct Commit: Decodable {
        struct Rollup: Decodable {
            struct Contexts: Decodable {
                struct PageInfo: Decodable { let hasNextPage: Bool }
                let nodes: [RawCheck?]?
                let pageInfo: PageInfo
            }
            let state: String
            let contexts: Contexts
        }

        let oid: String
        let statusCheckRollup: Rollup?
        let checkSuites: Connection<CheckSuite>?

        var checks: PRInfo.Checks {
            let suites = checkSuites?.values ?? []
            var latestRuns: [CheckSuite.WorkflowKey: Int] = [:]
            for suite in suites {
                guard let key = suite.workflowKey, let run = suite.workflowRun else { continue }
                latestRuns[key] = max(latestRuns[key] ?? run.runNumber, run.runNumber)
            }

            // A cancelled run can still contain failed jobs and unexpanded matrix
            // names. Drop its entire suite if the same push triggered a newer
            // run of that workflow for the same event.
            let superseded = Set(suites.compactMap { suite -> String? in
                guard suite.conclusion == "CANCELLED",
                      let key = suite.workflowKey, let run = suite.workflowRun,
                      let latest = latestRuns[key], latest > run.runNumber else { return nil }
                return suite.id
            })
            var checks = statusCheckRollup?.contexts.nodes?.compactMap { $0 }.filter {
                guard let suiteID = $0.checkSuite?.id else { return true }
                return !superseded.contains(suiteID)
            } ?? []
            let currentWorkflows = suites.filter { $0.workflowRun != nil && !superseded.contains($0.id) }
            let suitesWithChecks = Set(checks.compactMap { $0.checkSuite?.id })
            if currentWorkflows.contains(where: {
                $0.status == "COMPLETED" && isFailureConclusion($0.conclusion ?? "") && !suitesWithChecks.contains($0.id)
            }) {
                return .failure
            }
            let pendingWorkflow = currentWorkflows.contains { isPendingStatus($0.status) }
            if let rollup = statusCheckRollup, rollup.contexts.pageInfo.hasNextPage {
                // Preserve GitHub's aggregate signal for checks outside the page.
                checks.append(RawCheck(status: nil, conclusion: nil, state: rollup.state, checkSuite: nil))
            }
            // The rollup provides the current jobs within each suite on a rerun,
            // including jobs carried forward from an earlier partial attempt.
            return GitHubPRFetcher.rollup(checks, pendingWorkflow: pendingWorkflow)
        }
    }

    private struct RawPR: Decodable {
        struct HeadOwner: Decodable { let login: String }
        struct HeadRef: Decodable { let target: Commit? }
        let number: Int
        let title: String
        let url: URL
        let state: String
        let headRefName: String
        let headRefOid: String?
        let headRepositoryOwner: HeadOwner?
        let mergeable: String?
        let headRef: HeadRef?

        var headChecks: PRInfo.Checks {
            guard let head = headRef?.target, head.oid == headRefOid else { return .none }
            return head.checks
        }
    }

    private static let pullRequestQuery = """
    query($owner: String!, $repo: String!) {
      repository(owner: $owner, name: $repo) {
        pullRequests(first: 100, orderBy: {field: CREATED_AT, direction: DESC}) {
          nodes {
            number title url state headRefName headRefOid mergeable headRepositoryOwner { login }
            headRef {
              target {
                oid
                ... on Commit {
                  statusCheckRollup {
                    state
                    contexts(first: 100) {
                      pageInfo { hasNextPage }
                      nodes {
                        ... on CheckRun { status conclusion checkSuite { id } }
                        ... on StatusContext { state }
                      }
                    }
                  }
                  checkSuites(last: 100) {
                    nodes {
                      id status conclusion app { id } push { id }
                      workflowRun { runNumber event workflow { id } }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    """

    static func listArguments(origin: HostingOrigin) -> [String] {
        // GitHub's SSH-over-443 endpoint uses github.com for API requests.
        let apiHost = origin.host.lowercased() == "ssh.github.com" ? "github.com" : origin.host
        return [
            "api", "graphql", "--hostname=\(apiHost)",
            "-f", "owner=\(origin.owner)", "-f", "repo=\(origin.repo)",
            "-f", "query=\(pullRequestQuery)",
        ]
    }

    private func listPRs(origin: HostingOrigin) async throws -> [RawPR] {
        let output = try await executor.run(
            command: "gh",
            args: Self.listArguments(origin: origin),
            at: NSTemporaryDirectory(),
            timeout: Self.fetchTimeout
        )
        let data = Data(output.stdout.utf8)
        return try JSONDecoder().decode(QueryResult.self, from: data).data.repository.pullRequests.values
    }

    static func mapState(_ raw: String) -> PRInfo.State? {
        switch raw.uppercased() {
        case "OPEN": return .open
        case "MERGED": return .merged
        case "CLOSED": return .closed
        default: return nil
        }
    }

    static func mapMergeable(_ raw: String?) -> PRInfo.Mergeable {
        switch (raw ?? "").uppercased() {
        case "MERGEABLE": return .mergeable
        case "CONFLICTING": return .conflicting
        default: return .unknown
        }
    }

    /// Rolls up `statusCheckRollup` entries (each either a CheckRun
    /// or a StatusContext) into a single verdict in one pass.
    ///
    /// CheckRun fields: `status` ∈ {QUEUED, IN_PROGRESS, COMPLETED};
    /// `conclusion` ∈ {SUCCESS, FAILURE, CANCELLED, SKIPPED, NEUTRAL,
    /// TIMED_OUT, ACTION_REQUIRED, STALE, STARTUP_FAILURE} when
    /// status == COMPLETED.
    /// StatusContext fields: `state` ∈ {SUCCESS, FAILURE, ERROR,
    /// PENDING, EXPECTED}.
    ///
    /// Priority: any failure/error → `.failure`. Any in-flight or
    /// pending → `.pending`. All-pass → `.success`. Empty or
    /// skipped/cancelled-only → `.none` so the user sees neutral
    /// rather than false-success.
    static func rollup(_ checks: [RawCheck], pendingWorkflow: Bool = false) -> PRInfo.Checks {
        var sawPending = pendingWorkflow
        var allSuccess = !checks.isEmpty
        for c in checks {
            switch verdict(for: c) {
            case .failure: return .failure
            case .pending: sawPending = true; allSuccess = false
            case .success: continue
            case .neutral: allSuccess = false
            }
        }
        if sawPending { return .pending }
        return allSuccess ? .success : .none
    }

    private enum CheckVerdict { case failure, pending, success, neutral }

    private static func isPendingStatus(_ status: String) -> Bool {
        switch status {
        case "QUEUED", "IN_PROGRESS", "PENDING", "REQUESTED", "WAITING": return true
        default: return false
        }
    }

    private static func isFailureConclusion(_ conclusion: String) -> Bool {
        switch conclusion {
        case "FAILURE", "TIMED_OUT", "STARTUP_FAILURE", "ACTION_REQUIRED": return true
        default: return false
        }
    }

    private static func verdict(for c: RawCheck) -> CheckVerdict {
        let conc = (c.conclusion ?? "").uppercased()
        let state = (c.state ?? "").uppercased()
        let status = (c.status ?? "").uppercased()
        if isFailureConclusion(conc) || state == "FAILURE" || state == "ERROR" {
            return .failure
        }
        if isPendingStatus(status) || state == "PENDING" || state == "EXPECTED" {
            return .pending
        }
        if conc == "SUCCESS" || state == "SUCCESS" {
            return .success
        }
        return .neutral
    }
}
