import Testing
@testable import GrafttyProtocol

struct AgentCompletionSearchTests {
    private func candidate(_ name: String, project: String = "/repo") -> AgentCompletionCandidate {
        .init(address: "\(project)/\(name)#codex", projectPath: project,
              projectName: project == "/repo" ? "Graftty" : "Other Project",
              worktreePath: "\(project)/\(name)", worktreeName: name,
              hostName: "Build Mac", runtime: "codex")
    }

    @Test("@spec TEAM-15.22: When a user searches for a worktree, the application shall match its sidebar name, branch and bare or prefixed PR or MR number and rank exact references ahead of fuzzy matches within a project.")
    func searchByReviewAndBranch() {
        for review in ["#123", "!123"] {
            let entry = AgentCompletionCandidate(address: "/repo/a#codex", projectPath: "/repo", projectName: "Repo",
                worktreePath: "/repo/a", worktreeName: "Payments", hostName: "Mac", runtime: "codex",
                branch: "fix/refunds", reviewReference: review)
            for query in ["payments", "fix/refunds", "123", review, "pay RFND " + review] {
                let matches = AgentCompletionCandidate.matching([candidate("1234"), entry], query: query, currentWorktreePath: nil)
                #expect(matches.first == entry)
            }
        }
    }

    @Test("@spec TEAM-15.23: When a worktree is dragged into a terminal on Mac or mobile, the application shall use its absolute path on the same host and a host-qualified team address across hosts, excluding opaque routes and control characters.")
    func worktreeReference() {
        let host = RemoteDeviceID(value: "build mac")
        let reference = WorktreeReference(path: "/repo/a #2", host: host)
        #expect(reference.address(for: host) == "/repo/a #2")
        #expect(reference.address(for: nil) == "graftty-mac://build%20mac/repo/a%20%232")
        #expect(WorktreeReference(path: "/repo/a\n", host: host).address(for: host) == nil)
        #expect(WorktreeReference(path: "relay-worktree-123", host: host).address(for: nil) == nil)
    }

    @Test("@spec TEAM-15.18: When a user searches native completion, the application shall fuzzy-match ordered characters case-insensitively across worktree, project, host, provider and address fields, require every space-separated term, and prefer exact names and addresses before fuzzy scores within each project-priority group.")
    func fuzzySearch() {
        let compact = candidate("percent-complete")
        let scattered = candidate("previous-error-count")
        let unrelated = candidate("navigation")
        #expect(AgentCompletionCandidate.matching([scattered, compact, unrelated], query: "PCT", currentWorktreePath: nil) == [compact, scattered])
        #expect(AgentCompletionCandidate.matching([compact, unrelated], query: "pct gf BM cdx", currentWorktreePath: nil) == [compact])
        #expect(AgentCompletionCandidate.matching([compact], query: "xedoc", currentWorktreePath: nil).isEmpty)
        #expect(AgentCompletionCandidate.matching([compact], query: "pct missing", currentWorktreePath: nil).isEmpty)

        let boundary = candidate("fix-navigation")
        let middle = candidate("afixnavigation")
        #expect(AgentCompletionCandidate.matching([middle, boundary], query: "fn", currentWorktreePath: nil).first == boundary)

        let exact = candidate("foo")
        let split = candidate("f-o-o")
        #expect(AgentCompletionCandidate.matching([split, exact], query: "FOO", currentWorktreePath: nil) == [exact, split])
    }

    @Test("Current-project priority retains other projects and allows searching and selecting them")
    func allProjectsRemainSearchable() {
        let current = candidate("previous-error-count")
        let other = candidate("pct", project: "/other")
        let candidates = [other, current]
        #expect(AgentCompletionCandidate.matching(candidates, query: "pct", currentWorktreePath: current.worktreePath) == [current, other])
        #expect(AgentCompletionCandidate.matching(candidates, query: "oth pct", currentWorktreePath: current.worktreePath) == [other])
        #expect(AgentCompletionCandidate.matching(candidates, query: " ", currentWorktreePath: current.worktreePath) == [current, other])
    }
}
