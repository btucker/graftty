import Foundation
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

/// A session that restarts gets a new exact address, while its peers keep
/// the old one. The message moves on only when the old agent is gone and one
/// agent of the same provider took its place alone in the worktree.
@Suite("""
    @spec AGENT-6.345: When a sender in another worktree on the same Mac addresses an exact agent that no longer has a presence record, the addressed worktree has exactly one registered top-level agent, which is reachable and uses the same provider, and any saved assignment that still holds the old address shows that this agent runs in the same pane or started after that session ended, the application shall queue the message for that provider in that worktree with a note naming the old address; otherwise it shall reject the address without enqueuing, including while the addressed agent is registered but unreachable.
""")
struct TeamStaleAddressRerouteTests {
    private let alice = "/repo/.worktrees/alice"
    private let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice"])
    private let staleID = TeamAgentIdentity(runtime: .claude, nativeSessionID: "before-restart").rawValue

    private func record(
        _ session: String,
        runtime: TeamHookRuntime = .claude,
        teamID: String = "/repo",
        worktree: String? = nil,
        pane: PaneSessionID? = nil,
        processStart: Date = Date(timeIntervalSince1970: 10),
        isSubagent: Bool = false
    ) -> TeamPresenceRecord {
        TeamPresenceRecord(
            teamID: teamID, worktree: worktree ?? alice, runtime: runtime,
            paneSessionName: pane.map { ZmxLauncher.sessionName(for: $0) } ?? "graftty-\(session)", pid: 101,
            processStartTimeMicroseconds: Int64(processStart.timeIntervalSince1970 * 1_000_000),
            registeredAt: Date(),
            runtimeSessionID: session, isSubagent: isSubagent
        )
    }

    /// The repository with a saved assignment that still holds the old address.
    private func repo(saving pane: PaneSessionID, ended: Bool) throws -> RepoEntry {
        var agent = ManagedAgent(name: "implementer", provider: .claude, parent: nil)
        agent.nativeAgentID = staleID
        agent.paneSessionID = pane
        if ended { agent.sessionEnded(reason: "Terminal closed") }
        var repo = repo
        let index = try #require(repo.worktrees.firstIndex { $0.path == alice })
        repo.worktrees[index].agents = [agent]
        return repo
    }

    private func handler(
        inbox: TeamInbox,
        records: [TeamPresenceRecord],
        reachable: Set<String>
    ) -> TeamInboxRequestHandler {
        TeamInboxRequestHandler(
            inbox: inbox,
            dispatcher: TeamEventDispatcher(
                inbox: inbox,
                preferencesProvider: { TeamEventRoutingPreferences() },
                templateProvider: { "" }
            ),
            agentRecords: { records },
            agentReachability: { reachable.contains($0.runtimeSessionID ?? "") }
        )
    }

    private func expectRejected(
        _ expected: TeamInboxRequestError,
        records: [TeamPresenceRecord],
        reachable: Set<String>,
        caller: String = "/repo",
        recipient: String? = nil,
        repo: RepoEntry? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let inbox = TeamInbox(rootDirectory: try makeTempDir())
        #expect(throws: expected, sourceLocation: sourceLocation) {
            try handler(inbox: inbox, records: records, reachable: reachable).send(
                callerWorktree: caller, recipient: recipient ?? "alice#\(staleID)",
                text: "status?", priority: .normal, repos: [repo ?? self.repo]
            )
        }
        #expect(try inbox.messages(teamID: "/repo").isEmpty, sourceLocation: sourceLocation)
    }

    @Test func messageToRestartedAgentQueuesForItsProvider() throws {
        let inbox = TeamInbox(rootDirectory: try makeTempDir())

        let delivery = try handler(
            inbox: inbox, records: [record("after-restart")], reachable: ["after-restart"]
        ).send(
            callerWorktree: "/repo", recipient: "alice#\(staleID)", text: "status?",
            priority: .urgent, repos: [repo]
        )

        #expect(delivery.message.to.worktree == alice)
        #expect(delivery.message.to.runtime == "claude")
        // Unpinned, so another restart before delivery cannot strand it.
        #expect(delivery.message.to.agentID == nil)
        #expect(delivery.message.priority == .urgent)
        #expect(delivery.message.body.contains("\(alice)#\(staleID)"))
        #expect(delivery.message.body.hasSuffix("\n\nstatus?"))
        #expect(try inbox.messages(teamID: "/repo").map(\.id) == [delivery.message.id])
    }

    @Test func replyToRestartedAgentNeedsNoFallbackFlag() throws {
        let inbox = TeamInbox(rootDirectory: try makeTempDir())
        let question = try inbox.appendMessage(
            teamID: "/repo", teamName: "repo", repoPath: "/repo",
            from: .init(member: "alice", worktree: alice, runtime: "claude", agentID: staleID),
            to: .init(member: "main", worktree: "/repo", runtime: nil),
            priority: .normal, body: "question"
        )
        let reply = try TeamReplyResolver(inbox: inbox).resolve(
            callerWorktree: "/repo", callerAgentID: nil, messageID: question.id,
            fallback: false, text: "answer", priority: .normal, repos: [repo]
        )

        let delivery = try handler(
            inbox: inbox, records: [record("after-restart")], reachable: ["after-restart"]
        ).send(
            callerWorktree: reply.callerWorktree, recipient: reply.recipient, text: reply.text,
            priority: reply.priority, repos: [repo]
        )

        #expect(delivery.message.to.runtime == "claude")
        #expect(delivery.message.body.hasSuffix("answer"))
    }

    @Test func unreachableCodexImplementerDoesNotReachClaudeReviewer() throws {
        let implementer = TeamAgentIdentity(runtime: .codex, nativeSessionID: "implementer").rawValue
        try expectRejected(
            .agentUnavailable(implementer),
            records: [record("implementer", runtime: .codex), record("reviewer")],
            reachable: ["reviewer"],
            recipient: "alice#\(implementer)"
        )
    }

    @Test func registeredButUnreachableAgentIsNotGone() throws {
        try expectRejected(
            .agentUnavailable(staleID),
            records: [record("before-restart"), record("after-restart")],
            reachable: ["after-restart"]
        )
    }

    @Test func goneAgentDoesNotReachAnotherProvider() throws {
        try expectRejected(
            .agentNotFound(staleID), records: [record("reviewer", runtime: .codex)], reachable: ["reviewer"]
        )
    }

    @Test func agentRegisteredAsSubagentOrElsewhereIsNotGone() throws {
        for stillRegistered in [
            record("before-restart", isSubagent: true),
            record("before-restart", worktree: "/repo"),
            record("before-restart", teamID: "/other", worktree: "/other"),
        ] {
            try expectRejected(
                .agentNotFound(staleID),
                records: [stillRegistered, record("after-restart")],
                reachable: ["before-restart", "after-restart"]
            )
        }
    }

    @Test func sharedWorktreeStillFailsClosed() throws {
        for reachable: Set<String> in [["implementer", "reviewer"], ["implementer"]] {
            for runtime in [TeamHookRuntime.claude, .codex] {
                try expectRejected(
                    .agentNotFound(staleID),
                    records: [record("implementer"), record("reviewer", runtime: runtime)],
                    reachable: reachable
                )
            }
        }
    }

    @Test func unreachableSuccessorStillFailsClosed() throws {
        try expectRejected(.agentNotFound(staleID), records: [record("after-restart")], reachable: [])
    }

    @Test func soleAgentDoesNotMessageItself() throws {
        // A reviewer reports to the implementer that shared its worktree and has since exited.
        try expectRejected(
            .agentNotFound(staleID), records: [record("reviewer")], reachable: ["reviewer"], caller: alice
        )
    }

    @Test func agentThatRanBesideTheGoneOneIsNotItsSuccessor() throws {
        for ended in [true, false] {
            try expectRejected(
                .agentNotFound(staleID), records: [record("reviewer")], reachable: ["reviewer"],
                repo: try repo(saving: PaneSessionID(), ended: ended)
            )
        }
    }

    @Test func savedAssignmentAllowsALaterAgentOrOneInTheSamePane() throws {
        let pane = PaneSessionID()
        for (successor, ended) in [
            (record("after-restart", processStart: Date().addingTimeInterval(60)), true),
            (record("after-restart", pane: pane), false),
        ] {
            let inbox = TeamInbox(rootDirectory: try makeTempDir())
            let delivery = try handler(inbox: inbox, records: [successor], reachable: ["after-restart"]).send(
                callerWorktree: "/repo", recipient: "alice#\(staleID)", text: "status?",
                priority: .normal, repos: [repo(saving: pane, ended: ended)]
            )
            #expect(delivery.message.to.runtime == "claude")
        }
    }
}
