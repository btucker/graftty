import Foundation
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

/// A session that restarts gets a new exact address, while its peers keep
/// the old one. When nobody else shares the worktree, the successor is the
/// only agent a message to the old address can have meant.
@Suite("""
    @spec AGENT-6.319: When a sender addresses an exact agent that is gone or unreachable and the addressed worktree has exactly one other top-level agent, which is reachable, the application shall deliver the message to that agent with a note naming the stale address; otherwise it shall reject the stale address without enqueuing.
""")
struct TeamStaleAddressRerouteTests {
    private let alice = "/repo/.worktrees/alice"
    private let staleID = TeamAgentIdentity(runtime: .claude, nativeSessionID: "before-restart")

    private func record(_ session: String, registered seconds: TimeInterval, pid: Int32) -> TeamPresenceRecord {
        TeamPresenceRecord(
            teamID: "/repo", worktree: alice, runtime: .claude,
            paneSessionName: "graftty-\(session)", pid: pid,
            registeredAt: Date(timeIntervalSince1970: seconds),
            runtimeSessionID: session
        )
    }

    private func send(
        records: [TeamPresenceRecord],
        reachable: Set<String>,
        inbox: TeamInbox
    ) throws -> TeamInboxDelivery {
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
        return try handler.send(
            callerWorktree: "/repo",
            recipient: "alice#\(staleID.rawValue)",
            text: "status?",
            priority: .normal,
            repos: [TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice"])]
        )
    }

    @Test func restartedSoleAgentReceivesMessagesToItsOldAddress() throws {
        let inbox = TeamInbox(rootDirectory: try makeTempDir())
        let successor = record("after-restart", registered: 30, pid: 202)

        let delivery = try send(records: [successor], reachable: ["after-restart"], inbox: inbox)

        let successorID = TeamAgentIdentity(runtime: .claude, nativeSessionID: "after-restart")
        #expect(delivery.message.to.agentID == successorID.rawValue)
        #expect(delivery.message.to.worktree == alice)
        #expect(delivery.message.body.contains(staleID.rawValue))
        #expect(delivery.message.body.hasSuffix("status?"))
        #expect(try inbox.messages(teamID: "/repo").count == 1)
    }

    @Test func staleRecordStillListedDoesNotCountAsAnotherAgent() throws {
        let inbox = TeamInbox(rootDirectory: try makeTempDir())
        let stale = record("before-restart", registered: 10, pid: 101)
        let successor = record("after-restart", registered: 30, pid: 202)

        let delivery = try send(records: [stale, successor], reachable: ["after-restart"], inbox: inbox)

        #expect(delivery.message.to.agentID == TeamAgentIdentity(runtime: .claude, nativeSessionID: "after-restart").rawValue)
    }

    @Test func sharedWorktreeStillFailsClosed() throws {
        let inbox = TeamInbox(rootDirectory: try makeTempDir())
        let implementer = record("implementer", registered: 20, pid: 201)
        let reviewer = record("reviewer", registered: 30, pid: 202)

        #expect(throws: TeamInboxRequestError.agentNotFound(staleID.rawValue)) {
            _ = try send(records: [implementer, reviewer], reachable: ["implementer", "reviewer"], inbox: inbox)
        }
        #expect(try inbox.messages(teamID: "/repo").isEmpty)
    }

    @Test func unreachableSoleAgentStillFailsClosed() throws {
        let inbox = TeamInbox(rootDirectory: try makeTempDir())
        let other = record("other", registered: 20, pid: 201)

        #expect(throws: TeamInboxRequestError.agentNotFound(staleID.rawValue)) {
            _ = try send(records: [other], reachable: [], inbox: inbox)
        }
        #expect(try inbox.messages(teamID: "/repo").isEmpty)
    }
}
