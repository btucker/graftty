import Foundation
import Testing
@testable import GrafttyKit

@Suite("Codex hook thread binding")
struct CodexHookSessionBinderTests {
    private struct Fixture {
        let root: URL
        let presenceStorage: TeamPresenceStorage
        let sessionStorage: CodexAppServerSessionStorage
        /// `GRAFTTY_AGENT_ID` from the wrapper, fixed for the life of the process.
        let launchID: String
        let registeredAt: Date

        @discardableResult
        func bind(threadID: String, trigger: CodexHookSessionBinder.Trigger, launchID: String? = nil) throws -> CodexHookSessionBinding? {
            try CodexHookSessionBinder.bind(
                threadID: threadID,
                teamID: "/repo",
                worktree: "/repo/feature",
                paneSessionName: "graftty-aabbccdd",
                launchAgentID: launchID ?? self.launchID,
                trigger: trigger,
                presenceStorage: presenceStorage,
                sessionStorage: sessionStorage
            )
        }

        /// The pane's only record; a second one would be a ghost agent.
        func readPresence() throws -> TeamPresenceRecord? {
            let records = try presenceStorage.listAll()
            #expect(records.count <= 1)
            return records.first
        }

        /// What the wrapper does when a process starts in the pane.
        func launch(_ launchID: String, pid: Int32, storesOwnerIdentity: Bool = true) throws {
            try presenceStorage.write(.init(
                teamID: "/repo",
                worktree: "/repo/feature",
                runtime: .codex,
                paneSessionName: "graftty-aabbccdd",
                pid: pid,
                processStartTimeMicroseconds: Int64(pid) + 900,
                registeredAt: registeredAt,
                agentID: launchID
            ))
            try sessionStorage.write(.init(
                teamID: "/repo",
                worktree: "/repo/feature",
                paneSessionName: "graftty-aabbccdd",
                socketPath: "/tmp/codex.sock",
                realBinaryPath: "/bin/codex",
                appServerPID: pid + 100,
                appServerProcessStartTimeMicroseconds: 2_001,
                ownerPID: storesOwnerIdentity ? pid : nil,
                ownerProcessStartTimeMicroseconds: storesOwnerIdentity ? Int64(pid) + 900 : nil,
                registeredAt: registeredAt
            ))
        }

        /// What the wrapper does when its process exits.
        func exit(_ launchID: String) throws {
            try TeamUnregisterCore.unregister(
                storage: presenceStorage,
                teamID: "/repo",
                worktree: "/repo/feature",
                runtime: .codex,
                paneSessionName: "graftty-aabbccdd",
                agentID: launchID
            )
        }

        func resolve(_ address: String) throws -> TeamAgentDescriptor? {
            try TeamAgentDirectory(records: presenceStorage.listAll(), isReachable: { _ in true })
                .resolve(worktreePath: "/repo/feature", explicitAgentID: address)
        }

        func readSession() throws -> CodexAppServerSessionRecord? {
            try sessionStorage.read(
                teamID: "/repo",
                worktree: "/repo/feature",
                paneSessionName: "graftty-aabbccdd"
            )
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func makeFixture(storesOwnerIdentity: Bool = true) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-codex-hook-bind-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = Fixture(
            root: root,
            presenceStorage: TeamPresenceStorage(rootDirectory: root),
            sessionStorage: CodexAppServerSessionStorage(rootDirectory: root),
            launchID: "codex-aaaaaaaaaaaa",
            registeredAt: Date(timeIntervalSince1970: 10)
        )
        try fixture.launch(fixture.launchID, pid: 101, storesOwnerIdentity: storesOwnerIdentity)
        return fixture
    }

    private static func address(ofThread threadID: String) -> String {
        TeamAgentIdentity(runtime: .codex, nativeSessionID: threadID).rawValue
    }

    @Test("""
    @spec AGENT-6.8: When a wrapped Codex SessionStart hook reports its native `session_id`, the application shall bind that exact thread ID to the wrapper's agent presence and app-server socket and derive the canonical agent ID from it, while preserving process identity and pane ownership.
    """)
    func bindsHookThreadToPresenceAndTransport() throws {
        let fixture = try Self.makeFixture()
        defer { fixture.cleanup() }

        let binding = try #require(try fixture.bind(threadID: "thread-exact", trigger: .sessionStart))

        #expect(binding.threadID == "thread-exact")
        let presence = try #require(try fixture.readPresence())
        #expect(presence.pid == 101)
        #expect(presence.registeredAt == fixture.registeredAt)
        #expect(presence.runtimeSessionID == "thread-exact")
        #expect(presence.transport == .codex(
            binaryPath: "/bin/codex",
            socketPath: "/tmp/codex.sock",
            threadID: "thread-exact",
            activeTurnID: nil
        ))
        let session = try #require(try fixture.readSession())
        #expect(presence.agentID == Self.address(ofThread: "thread-exact"))
        #expect(session.agentID == Self.address(ofThread: "thread-exact"))
        #expect(session.threadID == "thread-exact")
        #expect(session.ownerPID == 101)
        #expect(session.ownerProcessStartTimeMicroseconds == 1_001)
    }

    @Test("""
    @spec TEAM-10.16: When a Codex hook binds an app-server record without owner identity, the application shall restore the wrapper PID and start time from the matching presence record.
    """)
    func restoresMissingOwnerIdentityFromPresence() throws {
        let fixture = try Self.makeFixture(storesOwnerIdentity: false)
        defer { fixture.cleanup() }

        try fixture.bind(threadID: "thread-exact", trigger: .sessionStart)

        let session = try #require(try fixture.readSession())
        #expect(session.ownerPID == 101)
        #expect(session.ownerProcessStartTimeMicroseconds == 1_001)
    }

    @Test("""
    @spec AGENT-6.23: If a Codex hook reports a thread ID that differs from a stored non-empty thread binding, then the application shall rebind the presence and app-server records only for a session-start invocation, or for a user-prompt-submit invocation from a conversation that the same process already started; any other invocation shall return the stored binding unchanged.
    """)
    func stragglingPostToolUseCannotClobberNewerBinding() throws {
        let fixture = try Self.makeFixture()
        defer { fixture.cleanup() }

        // Re-host/resume rebinds the pane to thread-two via session-start.
        try fixture.bind(threadID: "thread-two", trigger: .sessionStart)

        // A straggling post-tool-use hook still carrying the dead thread-one
        // must not steer native delivery back into it.
        let stale = try #require(try fixture.bind(threadID: "thread-one", trigger: .other))
        #expect(stale.threadID == "thread-two")
        #expect(stale.agentID == Self.address(ofThread: "thread-two"))
        let session = try #require(try fixture.readSession())
        #expect(session.threadID == "thread-two")
        let presence = try #require(try fixture.readPresence())
        #expect(presence.runtimeSessionID == "thread-two")
        #expect(presence.transport == .codex(
            binaryPath: "/bin/codex",
            socketPath: "/tmp/codex.sock",
            threadID: "thread-two",
            activeTurnID: nil
        ))

        // A genuine resume announcing thread-one via session-start may rebind.
        try fixture.bind(threadID: "thread-one", trigger: .sessionStart)
        #expect(try fixture.readSession()?.threadID == "thread-one")
        #expect(try fixture.readPresence()?.runtimeSessionID == "thread-one")
    }

    @Test("Returning from a side conversation gives the main one its address back.")
    func promptReturnsToAnEarlierConversation() throws {
        let fixture = try Self.makeFixture()
        defer { fixture.cleanup() }
        let main = Self.address(ofThread: "thread-main")
        try fixture.bind(threadID: "thread-main", trigger: .sessionStart)
        // `/side` starts a second conversation in the same process.
        try fixture.bind(threadID: "thread-side", trigger: .sessionStart)
        // The main conversation's tools keep running behind it.
        try fixture.bind(threadID: "thread-main", trigger: .other)
        #expect(try fixture.readPresence()?.agentID == Self.address(ofThread: "thread-side"))

        // Codex sends no second SessionStart when the user goes back.
        let returned = try #require(try fixture.bind(threadID: "thread-main", trigger: .userPromptSubmit))
        #expect(returned.agentID == main)
        #expect(try fixture.readPresence()?.agentID == main)
        #expect(try fixture.readSession()?.threadID == "thread-main")

        // And to the side conversation again.
        try fixture.bind(threadID: "thread-side", trigger: .userPromptSubmit)
        #expect(try fixture.readPresence()?.agentID == Self.address(ofThread: "thread-side"))
    }

    @Test("A prompt cannot bind a conversation that this process did not start.")
    func promptCannotBindAnUnknownConversation() throws {
        let fixture = try Self.makeFixture()
        defer { fixture.cleanup() }
        try fixture.bind(threadID: "thread-old", trigger: .sessionStart)
        try fixture.launch("codex-bbbbbbbbbbbb", pid: 102)
        try fixture.exit(fixture.launchID)
        #expect(try fixture.bind(
            threadID: "thread-internal", trigger: .userPromptSubmit, launchID: "codex-bbbbbbbbbbbb"
        ) == nil)
        try fixture.bind(threadID: "thread-main", trigger: .sessionStart, launchID: "codex-bbbbbbbbbbbb")

        // Codex's internal sessions send no SessionStart; `thread-old` belongs
        // to an earlier process.
        for unknown in ["thread-internal", "thread-old"] {
            let kept = try #require(try fixture.bind(
                threadID: unknown, trigger: .userPromptSubmit, launchID: "codex-bbbbbbbbbbbb"
            ))
            #expect(kept.threadID == "thread-main")
        }
        #expect(try fixture.readPresence()?.agentID == Self.address(ofThread: "thread-main"))
    }

    @Test("A post-tool-use hook may fill an empty binding and confirm a matching one.")
    func postToolUseFillsAndConfirmsBinding() throws {
        let fixture = try Self.makeFixture()
        defer { fixture.cleanup() }

        let filled = try #require(try fixture.bind(threadID: "thread-one", trigger: .other))
        #expect(filled.threadID == "thread-one")
        #expect(try fixture.readSession()?.threadID == "thread-one")

        let confirmed = try #require(try fixture.bind(threadID: "thread-one", trigger: .other))
        #expect(confirmed.threadID == "thread-one")
        #expect(try fixture.readSession()?.threadID == "thread-one")
        #expect(try fixture.readPresence()?.runtimeSessionID == "thread-one")
    }

    @Test("""
    @spec AGENT-6.347: When a Codex conversation resumes in a new process, the application shall keep its canonical agent ID, and when a Codex process starts another conversation, the application shall give that conversation its own agent ID and stop resolving the earlier one.
    """)
    func addressFollowsTheConversation() throws {
        let fixture = try Self.makeFixture()
        defer { fixture.cleanup() }
        let one = Self.address(ofThread: "thread-one")
        let two = Self.address(ofThread: "thread-two")

        try fixture.bind(threadID: "thread-one", trigger: .sessionStart)
        #expect(try fixture.resolve(one)?.pid == 101)

        // `/new` in the same process.
        try fixture.bind(threadID: "thread-two", trigger: .sessionStart)
        #expect(try fixture.resolve(two)?.pid == 101)
        #expect(throws: TeamAgentDirectoryError.explicitAgentNotFound(one)) { try fixture.resolve(one) }
        #expect(try fixture.presenceStorage.listAll().count == 1)

        // `codex resume thread-one` in a new process.
        try fixture.exit(fixture.launchID)
        #expect(try fixture.presenceStorage.listAll().isEmpty)
        try fixture.launch("codex-bbbbbbbbbbbb", pid: 102)
        try fixture.bind(threadID: "thread-one", trigger: .sessionStart, launchID: "codex-bbbbbbbbbbbb")
        #expect(try fixture.resolve(one)?.pid == 102)
    }

    @Test("""
    @spec AGENT-6.348: While a Codex process holds a conversation's agent ID, the application shall accept the launch ID in that process's environment to identify it as a message sender and to unregister it, and shall deliver, and accept replies to, messages addressed to that launch ID before the conversation began, without letting an earlier launch unregister a conversation that has since resumed.
    """)
    func launchIDStillNamesTheProcess() throws {
        let fixture = try Self.makeFixture()
        defer { fixture.cleanup() }
        let one = Self.address(ofThread: "thread-one")
        try fixture.bind(threadID: "thread-one", trigger: .sessionStart)

        // Another agent in the same pane, so the pane alone cannot decide.
        let other = TeamPresenceRecord(
            teamID: "/repo", worktree: "/repo/feature", runtime: .codex,
            paneSessionName: "graftty-aabbccdd", pid: 300,
            registeredAt: fixture.registeredAt, agentID: "codex-cccccccccccc"
        )
        #expect(TeamCallerAgentIdentityResolver.resolve(
            explicitAgentID: fixture.launchID,
            worktree: "/repo/feature",
            paneSessionName: "graftty-aabbccdd",
            records: try fixture.presenceStorage.listAll() + [other],
            isReachable: { _ in true }
        ) == one)

        // The first process was killed; its wrapper's cleanup arrives late.
        try fixture.launch("codex-bbbbbbbbbbbb", pid: 102)
        try fixture.bind(threadID: "thread-one", trigger: .sessionStart, launchID: "codex-bbbbbbbbbbbb")
        try fixture.exit(fixture.launchID)
        #expect(try fixture.resolve(one)?.pid == 102)

        try fixture.exit("codex-bbbbbbbbbbbb")
        #expect(try fixture.presenceStorage.listAll().isEmpty)
    }

    @Test("A rebind finds its presence even when another launch took over the pane's app-server record.")
    func rebindSurvivesForeignSessionRecord() throws {
        let fixture = try Self.makeFixture()
        defer { fixture.cleanup() }
        try fixture.bind(threadID: "thread-one", trigger: .sessionStart)
        let session = try #require(try fixture.readSession())
        try fixture.sessionStorage.write(.init(
            teamID: session.teamID, worktree: session.worktree,
            paneSessionName: session.paneSessionName, socketPath: session.socketPath,
            realBinaryPath: session.realBinaryPath, appServerPID: session.appServerPID,
            registeredAt: session.registeredAt,
            agentID: "codex-cccccccccccc", threadID: "thread-foreign"
        ))

        try fixture.bind(threadID: "thread-two", trigger: .sessionStart)
        #expect(try fixture.readPresence()?.agentID == Self.address(ofThread: "thread-two"))
    }

    @Test("Only a session start changes an address, because only it also updates the app's record of the agent.")
    func laterHooksKeepAnEarlierGrafttysAddress() throws {
        let fixture = try Self.makeFixture()
        defer { fixture.cleanup() }
        try fixture.bind(threadID: "thread-one", trigger: .sessionStart)
        // An earlier Graftty filed a bound conversation under its launch ID.
        let bound = try #require(try fixture.readPresence())
        let session = try #require(try fixture.readSession())
        try fixture.presenceStorage.delete(
            teamID: bound.teamID, worktree: bound.worktree, runtime: bound.runtime,
            paneSessionName: bound.paneSessionName, agentID: bound.agentID
        )
        try fixture.presenceStorage.write(.init(
            teamID: bound.teamID, worktree: bound.worktree, runtime: bound.runtime,
            paneSessionName: bound.paneSessionName, pid: bound.pid,
            processStartTimeMicroseconds: bound.processStartTimeMicroseconds,
            registeredAt: bound.registeredAt, runtimeSessionID: "thread-one",
            agentID: fixture.launchID, transport: bound.transport
        ))
        try fixture.sessionStorage.write(.init(
            teamID: session.teamID, worktree: session.worktree,
            paneSessionName: session.paneSessionName, socketPath: session.socketPath,
            realBinaryPath: session.realBinaryPath, appServerPID: session.appServerPID,
            registeredAt: session.registeredAt,
            agentID: fixture.launchID, threadID: "thread-one"
        ))

        let kept = try #require(try fixture.bind(threadID: "thread-one", trigger: .other))
        #expect(kept.agentID == fixture.launchID)
        #expect(try fixture.readPresence()?.agentID == fixture.launchID)
        #expect(try fixture.readSession()?.agentID == fixture.launchID)

        try fixture.bind(threadID: "thread-one", trigger: .sessionStart)
        #expect(try fixture.readPresence()?.agentID == Self.address(ofThread: "thread-one"))
    }

    @Test("A rebind that was interrupted before it retired the old address leaves no ghost agent.", arguments: [false, true])
    func interruptedRebindLeavesNoGhost(exitsFirst: Bool) throws {
        let fixture = try Self.makeFixture()
        defer { fixture.cleanup() }
        let launched = try #require(try fixture.readPresence())
        try fixture.bind(threadID: "thread-one", trigger: .sessionStart)
        try fixture.presenceStorage.write(launched)
        #expect(try fixture.presenceStorage.listAll().count == 2)

        if exitsFirst {
            try fixture.exit(fixture.launchID)
            #expect(try fixture.presenceStorage.listAll().isEmpty)
        } else {
            try fixture.bind(threadID: "thread-one", trigger: .sessionStart)
            #expect(try fixture.readPresence()?.agentID == Self.address(ofThread: "thread-one"))
        }
    }
}
