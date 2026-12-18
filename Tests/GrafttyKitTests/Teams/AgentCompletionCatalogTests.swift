import Testing
import Foundation
import GrafttyProtocol
@testable import GrafttyKit

struct AgentCompletionCatalogTests {
    @Test("@spec TEAM-15.12: When completion opens in a quiet or externally located tracked worktree, the application shall determine current-project priority from registered worktree membership rather than candidate presence or directory nesting.")
    func quietExternalWorktreePriority() {
        let project = RepoEntry(path: "/projects/a", displayName: "A", worktrees: [.init(path: "/projects/b/quiet", branch: "quiet")])
        let candidate = AgentCompletionCandidate(address: "/projects/a/fix#codex", projectPath: project.path,
            projectName: "Z Project", worktreePath: "/projects/a/fix", worktreeName: "fix", hostName: "Mac", runtime: "codex")
        let other = AgentCompletionCandidate(address: "/projects/b/fix#codex", projectPath: "/projects/b",
            projectName: "A Project", worktreePath: "/projects/b/fix", worktreeName: "fix", hostName: "Mac", runtime: "codex")
        let entries = AgentCompletionCatalog.contextualized([other, candidate], worktreePath: "/projects/b/quiet", repos: [project])
        #expect(AgentCompletionCandidate.matching(entries, query: "", currentWorktreePath: "/projects/b/quiet").first?.address == candidate.address)
        #expect(AgentCompletionCandidate.matching(entries, query: "", currentWorktreePath: "relay-worktree-quiet").first?.address == candidate.address)
    }
    @Test("@spec TEAM-15.5: When native agent completion loads the catalog, the application shall include reachable top-level agents from every tracked project, omit stale and untracked agents, and use stable worktree/provider addresses with canonical host routing for remote candidates.")
    func onlyRoutableAgents() {
        var worktree = WorktreeEntry(path: "/repo/fix", branch: "topic/branch")
        worktree.customName = "Payments"
        let repo = RepoEntry(path: "/repo", displayName: "Project", worktrees: [worktree])
        func record(_ session: String, subagent: Bool = false, path: String = "/repo/fix") -> TeamPresenceRecord {
            .init(teamID: TeamLookup.id(forRepoPath: "/repo"), worktree: path, runtime: .codex,
                  paneSessionName: nil, pid: 123, registeredAt: Date(), runtimeSessionID: session, isSubagent: subagent)
        }
        let review = PRInfo(number: 42, title: "Refunds", url: URL(string: "https://example.com/project/-/merge_requests/42")!,
                            state: .open, checks: .success, fetchedAt: Date())
        let entries = AgentCompletionCatalog.local(repos: [repo], records: [record("live"), record("stale"), record("child", subagent: true), record("outside", path: "/untracked")], isReachable: { $0.runtimeSessionID != "stale" }, reviews: [worktree.path: review])
        #expect(entries.count == 1)
        #expect(entries.first?.address == "/repo/fix#codex")
        #expect(entries.first?.projectPath == "/repo")
        let entry = AgentCompletionCatalog.contextualized(entries, worktreePath: repo.path, repos: [repo]).first
        #expect(entry?.worktreeName == "Payments")
        #expect(entry?.branch == "topic/branch")
        #expect(entry?.reviewReference == "!42")
        let checkout = RepoEntry(path: "/repo", displayName: "Project", worktrees: [.init(path: "/repo", branch: "release")])
        let main = AgentCompletionCatalog.local(repos: [checkout], records: [record("main", path: "/repo")],
            isReachable: { _ in true }, branches: ["/repo": .init(defaultBranch: "develop")])
        #expect(main.first?.worktreeName == "develop")
        #expect(main.first?.branch == "release")
        let remoteAgent = TeamListAgent(id: "codex-0123456789ab", address: "graftty-mac://host/repo/fix#codex-0123456789ab", runtime: .codex, displayName: nil, isReachable: true, paneSessionName: nil)
        let remote = TeamListMember(name: "Build Mac/Project/fix", branch: "fix", worktreePath: "graftty-mac://host/repo/fix", isMainWorktree: false, isRunning: true, agents: [remoteAgent], projectPath: "graftty-mac://host/repo", projectName: "Project", worktreeName: "Remote fix", reviewReference: "#32")
        let candidates = AgentCompletionCatalog.remote(members: [remote])
        #expect(candidates.first?.address == "graftty-mac://host/repo/fix#codex")
        #expect(candidates.first?.worktreeName == "Remote fix")
        #expect(candidates.first?.branch == "fix")
        #expect(candidates.first?.reviewReference == "#32")
        #expect(candidates.first?.hostName == "Build Mac")
        #expect(candidates.first?.projectPath == "graftty-mac://host/repo")
    }

    @Test("@spec TEAM-15.6: When a paired client requests agent completions, the application shall round-trip the candidate catalog through the worktree management protocol without changing routing addresses.")
    func managementRoundTrip() throws {
        let request = WorktreeManagementRequest.agentCompletions
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONEncoder().encode(request)) == request)
        let scoped = WorktreeManagementRequest.worktreeAgentCompletions(worktreeID: "relay-worktree-opaque")
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONEncoder().encode(scoped)) == scoped)
        let response = WorktreeManagementResponse.agentCompletions([.init(address: "/repo/fix#codex", projectPath: "/repo", projectName: "Repo", worktreePath: "/repo/fix", worktreeName: "fix", hostName: "This Mac", runtime: "codex")])
        #expect(try JSONDecoder().decode(WorktreeManagementResponse.self, from: JSONEncoder().encode(response)) == response)
    }
}
