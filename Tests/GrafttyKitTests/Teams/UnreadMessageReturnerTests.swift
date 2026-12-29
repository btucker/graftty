import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

/// A send to an exact agent can be accepted and then outlive that agent.
/// Only the sender knows whether the message still matters.
@MainActor
@Suite("Unread messages whose session ended")
struct UnreadMessageReturnerTests {
    private let bob = "/repo/.worktrees/bob"
    /// Whole seconds, as the log stores them. Returns are dated by the real clock.
    private let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    private let returner = UnreadMessageReturner()
    private let platform: ControlRequestCoreTests.RecordingPlatform
    private let inbox: TeamInbox

    init() throws {
        platform = try .init()
        platform.state.repos[0].worktrees.append(
            WorktreeEntry(path: "/repo/.worktrees/bob", branch: "bob", state: .running)
        )
        let start = self.start
        inbox = TeamInbox(rootDirectory: platform.teamInbox.rootDirectory, now: { start })
        try register("sender", in: "/repo")
    }

    private func id(_ session: String, _ runtime: TeamHookRuntime = .claude) -> String {
        TeamAgentIdentity(runtime: runtime, nativeSessionID: session).rawValue
    }

    /// This test process stands in for a running agent.
    private func register(_ session: String, in worktree: String, runtime: TeamHookRuntime = .claude,
                          pid: Int32 = getpid(), launchAgentID: String? = nil) throws {
        try platform.teamPresence.write(.init(
            teamID: "/repo", worktree: worktree, runtime: runtime, paneSessionName: "graftty-\(session)",
            pid: pid, registeredAt: start, runtimeSessionID: session,
            agentID: id(session, runtime), launchAgentID: launchAgentID
        ))
    }

    private func unregister(_ session: String, in worktree: String) throws {
        try platform.teamPresence.delete(teamID: "/repo", worktree: worktree, runtime: .claude,
                                         paneSessionName: "graftty-\(session)", agentID: id(session))
    }

    @discardableResult
    private func send(_ body: String = "Rename the flag.", to agentID: String?, runtime: String? = "claude",
                      from sender: TeamInboxEndpoint? = nil) throws -> TeamInboxMessage {
        try inbox.appendMessage(
            teamID: "/repo", teamName: "repo", repoPath: "/repo",
            from: sender ?? .init(member: "main", worktree: "/repo", runtime: "claude", agentID: id("sender")),
            to: .init(member: "bob", worktree: bob, runtime: runtime, agentID: agentID),
            priority: .normal, body: body
        )
    }

    private func pending(_ worktree: String) throws -> [TeamInboxMessage] {
        try inbox.worktreePendingMessages(teamID: "/repo", recipientWorktree: worktree)
    }

    /// Notices the end, then looks again after the wait.
    private func pollPastWait(from date: Date? = nil) async {
        let date = date ?? start
        await returner.poll(platform: platform, now: date)
        await returner.poll(platform: platform, now: date.addingTimeInterval(UnreadMessageReturner.wait + 1))
    }

    @Test("""
    @spec AGENT-6.349: When an exact agent has been gone for five minutes with an accepted message unread, the application shall take that message out of the queue and return it once to the exact agent that sent it, with the other reachable agents in that worktree, and shall leave the choice of a new recipient to the sender.
    """)
    func returnsToTheSender() async throws {
        try register("newcomer", in: bob)
        let original = try send(to: id("gone"))

        await returner.poll(platform: platform, now: start)
        await returner.poll(platform: platform, now: start.addingTimeInterval(UnreadMessageReturner.wait - 1))
        #expect(try pending(bob).map(\.id) == [original.id])
        #expect(try pending("/repo").isEmpty)

        await pollPastWait(from: start.addingTimeInterval(UnreadMessageReturner.wait))
        #expect(try pending(bob).isEmpty)
        let returned = try #require(try pending("/repo").first)
        #expect(returned.to.agentID == id("sender"))
        #expect(returned.from.isSystem)
        #expect(returned.body.contains("\(bob)#\(id("gone"))"))
        #expect(returned.body.contains("\(bob)#\(id("newcomer"))"))
        #expect(returned.body.contains("Decide whether"))
        #expect(returned.body.hasSuffix("Rename the flag."))

        await pollPastWait(from: start.addingTimeInterval(3_600))
        #expect(try inbox.messages(teamID: "/repo").count == 2)
    }

    @Test("@spec TEAM-11.18: When the application looks for unread messages to return, it shall search each team's log once however many worktrees have mail, so the check does not delay other control requests.")
    func searchesTheLogOnceForEveryWorktree() async throws {
        let worktrees = (0..<10).map { "/repo/.worktrees/w\($0)" }
        func send(to worktree: String) throws -> TeamInboxMessage {
            try inbox.appendMessage(
                teamID: "/repo", teamName: "repo", repoPath: "/repo",
                from: .init(member: "main", worktree: "/repo", runtime: "claude", agentID: id("sender")),
                to: .init(member: "w", worktree: worktree, runtime: "claude", agentID: id("gone")),
                priority: .normal, body: "Rename the flag."
            )
        }
        let read = try worktrees.map { try send(to: $0) }
        for message in read {
            try inbox.acknowledgeMessages(teamID: "/repo", worktree: message.to.worktree, messageIDs: [message.id])
        }
        let unread = try worktrees.map { try send(to: $0) }
        let before = platform.teamInbox.pendingScanCountForTesting

        await returner.poll(platform: platform, now: start)

        #expect(platform.teamInbox.pendingScanCountForTesting - before == 1)
        await returner.poll(platform: platform, now: start.addingTimeInterval(UnreadMessageReturner.wait + 1))
        let returned = try pending("/repo").compactMap(\.batchID)
        #expect(Set(returned) == Set(unread.map(\.id)))
        #expect(returned.count == unread.count)
    }

    @Test("""
    @spec AGENT-6.351: While an exact agent's process runs, or Graftty is starting or restoring its conversation, the application shall keep that agent's unread messages queued for it.
    """, arguments: ["running", "launch ID", "starting", "awaiting host restart"])
    func keepsMessagesForAnAgentThatCanStillReadThem(reason: String) async throws {
        var target = id("one")
        var agent = ManagedAgent(name: "Bob", provider: .claude, parent: nil,
                                 status: reason == "starting" ? .starting : .running, launchOrigin: .userInterface)
        agent.isPrimary = true
        agent.providerSessionID = "one"
        agent.paneSlotID = PaneSlotID()
        switch reason {
        case "running": try register("one", in: bob)
        case "launch ID":
            target = "claude-aaaaaaaaaaaa"
            try register("one", in: bob, launchAgentID: target)
        case "starting": break
        default: agent.sessionEnded(reason: "Host stopped", ending: .hostStopped)
        }
        if reason == "starting" || reason == "awaiting host restart" {
            platform.state.repos[0].worktrees[1].agents = [agent]
        }
        try send(to: target)
        await pollPastWait()
        #expect(try pending(bob).count == 1)
        #expect(try inbox.messages(teamID: "/repo").count == 1)
    }

    @Test("Coming back during the wait starts it over.")
    func resumingRestartsTheWait() async throws {
        try send(to: id("one"))
        await returner.poll(platform: platform, now: start)
        try register("one", in: bob)
        await returner.poll(platform: platform, now: start.addingTimeInterval(200))
        try unregister("one", in: bob)
        await pollPastWait(from: start.addingTimeInterval(400))
        #expect(try inbox.messages(teamID: "/repo").count == 2)

        let other = UnreadMessageReturner()
        try send(to: id("two"))
        await other.poll(platform: platform, now: start)
        try register("two", in: bob)
        await other.poll(platform: platform, now: start.addingTimeInterval(200))
        try unregister("two", in: bob)
        await other.poll(platform: platform, now: start.addingTimeInterval(400))
        #expect(try pending(bob).count == 1)
    }

    @Test("A registration whose process died does not hold a message.")
    func deadProcessIsGone() async throws {
        try register("one", in: bob, pid: 0)
        try send(to: id("one"))
        await pollPastWait()
        #expect(try pending(bob).isEmpty)
    }

    @Test("A message waits in the queue while its sender is gone too, and returns when the sender resumes.")
    func waitsForTheSender() async throws {
        try unregister("sender", in: "/repo")
        try send(to: id("gone"))
        await pollPastWait()
        #expect(try pending(bob).count == 1)
        try register("sender", in: "/repo")
        await returner.poll(platform: platform, now: start.addingTimeInterval(1_000))
        #expect(try pending(bob).isEmpty)
        #expect(try pending("/repo").count == 1)
    }

    @Test("Messages for a provider or worktree, from no exact agent, or older than a week stay queued.")
    func leavesOtherMessages() async throws {
        try send(to: nil)
        try send(to: nil, runtime: nil)
        try send(to: id("gone"), from: .system(repoPath: "/repo"))
        try send(to: id("gone"), from: .init(member: "main", worktree: "/repo", runtime: nil))
        await pollPastWait()
        #expect(try inbox.messages(teamID: "/repo").count == 4)

        try send(to: id("gone"))
        await pollPastWait(from: start.addingTimeInterval(8 * 86_400))
        #expect(try inbox.messages(teamID: "/repo").count == 5)
    }

    @Test("A returned message is never returned again.")
    func returnsOnlyOnce() async throws {
        try send(to: id("gone"))
        await pollPastWait()
        try unregister("sender", in: "/repo")
        await pollPastWait(from: start.addingTimeInterval(3_600))
        #expect(try inbox.messages(teamID: "/repo").count == 2)
        #expect(try pending("/repo").count == 1)
    }

    @Test("An unreadable presence directory does not make every agent look gone.")
    func unreadablePresenceReturnsNothing() async throws {
        try send(to: id("one"))
        let root = platform.teamPresence.rootDirectory
        try FileManager.default.removeItem(at: root)
        try Data().write(to: root)
        await pollPastWait()
        #expect(try pending(bob).count == 1)
    }

    @Test("A sender on a paired Mac gets its message back once, and only while it can be reached.", arguments: [true, false])
    func returnsToAPairedMac(reachable: Bool) async throws {
        let routing = ControlRequestCoreTests.RecordingRouting()
        platform.routing = routing
        let address = routing.remoteMember.worktreePath + "#" + id("far")
        routing.remoteAgents = [.init(id: id("far"), address: address, runtime: .claude, displayName: "Far", isReachable: reachable, paneSessionName: nil)]
        try send(to: id("gone"), from: .init(member: "studio/remote", worktree: routing.remoteMember.worktreePath,
                                              runtime: "claude", agentID: id("far")))
        await pollPastWait()
        await pollPastWait(from: start.addingTimeInterval(3_600))
        #expect(routing.sends.count == (reachable ? 1 : 0))
        #expect(try pending(bob).count == (reachable ? 0 : 1))
        if reachable {
            let sent = try #require(routing.sends.first)
            #expect(sent.recipient == address)
            // Without an agent, the other Mac cannot return it in turn.
            #expect(sent.agent == nil)
            #expect(sent.text.hasSuffix("Rename the flag."))
        }
    }

    /// A sender on a paired Mac that is reachable now.
    private func pairedSender() -> (routing: ControlRequestCoreTests.RecordingRouting, endpoint: TeamInboxEndpoint) {
        let routing = ControlRequestCoreTests.RecordingRouting()
        platform.routing = routing
        let worktree = routing.remoteMember.worktreePath
        routing.remoteAgents = [.init(id: id("far"), address: worktree + "#" + id("far"), runtime: .claude,
                                      displayName: "Far", isReachable: true, paneSessionName: nil)]
        return (routing, .init(member: "studio/remote", worktree: worktree, runtime: "claude", agentID: id("far")))
    }

    @Test("A return that a paired Mac did not accept is tried again, but never after it was accepted.")
    func retriesAPairedMac() async throws {
        let (routing, sender) = pairedSender()
        try send(to: id("gone"), from: sender)
        routing.response = .error("Remote Mac is disconnected")
        await pollPastWait()
        #expect(routing.sends.count == 1)

        routing.response = .ok
        await returner.poll(platform: platform, now: start.addingTimeInterval(3_600))
        #expect(routing.sends.count == 2)
        #expect(try pending(bob).isEmpty)

        // A restarted app remembers what it returned.
        let restarted = UnreadMessageReturner()
        await restarted.poll(platform: platform, now: start.addingTimeInterval(7_200))
        await restarted.poll(platform: platform, now: start.addingTimeInterval(10_800))
        #expect(routing.sends.count == 2)
    }

    @Test("A session that resumes while Graftty looks for the sender keeps its message.")
    func resumingDuringAReturnKeepsTheMessage() async throws {
        let (routing, sender) = pairedSender()
        try send(to: id("one"), from: sender)
        routing.beforeRoster = { try register("one", in: bob) }
        await pollPastWait()
        #expect(routing.rosterRequests == 1)
        #expect(routing.sends.isEmpty)
        #expect(try pending(bob).count == 1)
    }

    @Test("A return to a paired Mac comes from the main checkout once the recipient's worktree is removed.")
    func returnsFromARemovedWorktree() async throws {
        let (routing, sender) = pairedSender()
        try send(to: id("gone"), from: sender)
        platform.state.repos[0].worktrees.removeLast()
        await pollPastWait()
        #expect(routing.sends.map(\.caller) == ["/repo"])
        #expect(routing.sends.first?.text.contains("Its worktree was removed.") == true)
    }

    @Test("A resumed agent that moved on to a new conversation does not hold messages for the old one.")
    func replacedConversationIsGone() async throws {
        var agent = ManagedAgent(name: "Bob", provider: .claude, parent: nil, launchOrigin: .resumedSession)
        agent.isPrimary = true
        agent.resumingSessionID = "one"
        agent.providerSessionID = "two"
        agent.nativeAgentID = id("two")
        agent.processObservation = .reachable
        platform.state.repos[0].worktrees[1].agents = [agent]
        try register("two", in: bob)
        try send(to: id("one"))
        await pollPastWait()
        #expect(try pending(bob).isEmpty)
        #expect(try pending("/repo").count == 1)
    }

    @Test("An unreadable presence record holds back only its own repository.")
    func unreadableRecordStaysInItsRepository() async throws {
        try send(to: id("gone"))
        let other = platform.teamPresence.rootDirectory.appendingPathComponent(TeamInbox.fileComponent("/other"))
            .appendingPathComponent("presence")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: other.appendingPathComponent("future.json"))
        platform.state.repos.append(RepoEntry(path: "/other", displayName: "other", worktrees: []))
        await pollPastWait()
        #expect(try pending("/repo").count == 1)
    }
}
