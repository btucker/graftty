import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

/// An exact address names one session. When that session is gone, only the
/// sender knows whether its message still makes sense to someone else, so
/// Graftty reports who is there and never picks a new recipient.
@Suite("""
    @spec AGENT-6.345: If a sender on this Mac or a paired Mac addresses an exact agent that is not registered or not reachable, then the application shall reject the message without enqueuing it, even when a single other agent works in that worktree, and return an error that says the message was not sent, lists the other reachable top-level agents in that worktree without the sender, and leaves the choice of a new recipient to the sender. If a reachable Codex agent has replaced the addressed launch ID, then the error shall give that agent's current address instead.
""")
struct TeamGoneAgentErrorTests {
    private let alice = "/repo/.worktrees/alice"
    private let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice"])
    private let goneID = TeamAgentIdentity(runtime: .claude, nativeSessionID: "gone").rawValue

    private func id(_ session: String, _ runtime: TeamHookRuntime = .claude) -> String {
        TeamAgentIdentity(runtime: runtime, nativeSessionID: session).rawValue
    }

    private func record(
        _ session: String,
        runtime: TeamHookRuntime = .claude,
        worktree: String? = nil,
        isSubagent: Bool = false
    ) -> TeamPresenceRecord {
        TeamPresenceRecord(
            teamID: "/repo", worktree: worktree ?? alice, runtime: runtime,
            paneSessionName: "graftty-\(session)", pid: 101, processStartTimeMicroseconds: 1_001,
            registeredAt: Date(timeIntervalSince1970: 10),
            runtimeSessionID: session, isSubagent: isSubagent
        )
    }

    /// Sends to an exact agent in alice's worktree and returns the error text,
    /// after checking that nothing was queued for anyone.
    private func rejection(
        of recipient: String? = nil,
        records: [TeamPresenceRecord],
        reachable: Set<String>,
        caller: String = "/repo",
        callerAgentID: String? = nil
    ) throws -> String {
        let inbox = TeamInbox(rootDirectory: try makeTempDir())
        let handler = TeamInboxRequestHandler(
            inbox: inbox,
            dispatcher: TeamEventDispatcher(
                inbox: inbox,
                preferencesProvider: { TeamEventRoutingPreferences() },
                templateProvider: { "" }
            ),
            agentRecords: { records },
            agentReachability: { reachable.contains($0.runtimeSessionID ?? "") }
        )
        let error = #expect(throws: TeamInboxRequestError.self) {
            try handler.send(
                callerWorktree: caller, callerAgentID: callerAgentID,
                recipient: "alice#\(recipient ?? goneID)", text: "status?", priority: .normal, repos: [repo]
            )
        }
        #expect(try inbox.messages(teamID: "/repo").isEmpty)
        return error?.description ?? ""
    }

    @Test func newSessionIsOfferedButNeverChosen() throws {
        let text = try rejection(records: [record("new")], reachable: ["new"])
        #expect(text.hasPrefix("team agent not found: \(goneID)"))
        #expect(text.contains("The message was not sent."))
        #expect(text.contains("\(alice)#\(id("new"))"))
        #expect(text.contains("Decide whether"))
    }

    @Test func listsEveryReachableAgentAndNoOthers() throws {
        let text = try rejection(
            records: [
                record("new"), record("reviewer", runtime: .codex), record("unreachable"),
                record("subagent", isSubagent: true), record("elsewhere", worktree: "/repo"),
            ],
            reachable: ["new", "reviewer", "subagent", "elsewhere"]
        )
        #expect(text.contains("\(alice)#\(id("new"))"))
        #expect(text.contains("\(alice)#\(id("reviewer", .codex))"))
        for hidden in ["unreachable", "subagent", "elsewhere"] {
            #expect(!text.contains(id(hidden)))
        }
    }

    /// The session is still there, so it must not read as gone or as a newcomer.
    @Test func replacedLaunchAddressNamesTheSameSession() throws {
        let launched = TeamPresenceRecord(
            teamID: "/repo", worktree: alice, runtime: .codex, paneSessionName: "graftty-implementer",
            pid: 101, registeredAt: Date(timeIntervalSince1970: 10), runtimeSessionID: "implementer",
            agentID: id("implementer", .codex), launchAgentID: "codex-aaaaaaaaaaaa"
        )
        let text = try rejection(
            of: "codex-aaaaaaaaaaaa", records: [launched, record("reviewer")], reachable: ["implementer", "reviewer"]
        )
        #expect(text.hasPrefix("team agent not found: codex-aaaaaaaaaaaa"))
        #expect(text.contains("The message was not sent."))
        #expect(text.contains("\(alice)#\(id("implementer", .codex))"))
        #expect(!text.contains("may have ended"))
        #expect(!text.contains("may not know"))

        let unreachable = try rejection(
            of: "codex-aaaaaaaaaaaa", records: [launched, record("reviewer")], reachable: ["reviewer"]
        )
        #expect(!unreachable.contains(id("implementer", .codex)))
        #expect(unreachable.contains("\(alice)#\(id("reviewer"))"))
    }

    @Test func registeredAgentMayComeBack() throws {
        let codex = id("implementer", .codex)
        let text = try rejection(
            of: codex,
            records: [record("implementer", runtime: .codex), record("reviewer")],
            reachable: ["reviewer"]
        )
        #expect(text.hasPrefix("team agent is no longer reachable: \(codex)"))
        #expect(text.contains("The message was not sent."))
        #expect(text.contains("may come back"))
        #expect(text.contains("\(alice)#\(id("reviewer"))"))
    }

    @Test func emptyWorktreeOffersTheProviderQueue() throws {
        let text = try rejection(records: [], reachable: [])
        #expect(text.contains("No other agent is reachable"))
        #expect(text.contains("ending in #claude "))
    }

    @Test func senderIsNotOfferedItself() throws {
        let text = try rejection(
            records: [record("reviewer")], reachable: ["reviewer"], caller: alice, callerAgentID: id("reviewer")
        )
        #expect(!text.contains(id("reviewer")))
        #expect(text.contains("No other agent is reachable"))
    }

    /// The provider queue delivers to any agent of that provider, so a sender
    /// of the same provider in that worktree would get its own message back.
    @Test func senderIsNotToldToQueueForItself() throws {
        let sameProvider = try rejection(
            records: [record("reviewer")], reachable: ["reviewer"], caller: alice, callerAgentID: id("reviewer")
        )
        #expect(!sameProvider.contains("ending in #"))
        #expect(sameProvider.contains("would come back to you"))

        let otherProvider = try rejection(
            of: id("gone", .codex),
            records: [record("reviewer")], reachable: ["reviewer"], caller: alice, callerAgentID: id("reviewer")
        )
        #expect(otherProvider.contains("ending in #codex instead"))
    }

    @Test func mistypedSuffixOffersRealProviders() throws {
        let text = try rejection(of: "cluade", records: [], reachable: [])
        #expect(text.hasPrefix("team agent not found: cluade."))
        #expect(text.contains("The message was not sent."))
        #expect(!text.contains("may have ended"))
        #expect(!text.contains("#cluade"))
        #expect(text.contains("ending in #codex or #claude or #antigravity instead"))
    }

    /// The receiving Mac does not know the address its peer uses for it, so a
    /// bare local path here would send the retry to the wrong Mac.
    @Test func pairedMacGetsAgentsWithoutALocalPath() throws {
        let inbox = TeamInbox(rootDirectory: try makeTempDir())
        let service = RemoteTeamService(
            inbox: inbox, agentRecords: { [record("new")] }, agentReachability: { _ in true }
        )
        let response = service.handle(
            .send(senderWorktree: "/their/repo", senderAgentID: nil, recipientWorktree: alice,
                  recipientSuffix: goneID, text: "status?", priority: .normal),
            from: RemoteDeviceID(value: "peer"), repos: [repo]
        )
        guard case .error(let text) = response else {
            Issue.record("Expected an error, got \(response)")
            return
        }
        #expect(text.hasPrefix("team agent not found: \(goneID)"))
        #expect(text.contains("#\(id("new"))"))
        #expect(!text.contains(alice))
        #expect(try inbox.messages(teamID: "/repo").isEmpty)
    }
}
