import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

private let agentPID: Int32 = 4242
private let otherPID: Int32 = 4343
private let agentStart: Int64 = 1_000_000_000_000

@MainActor
@Suite("An open prompt follows what its provider shows")
struct OpenPromptMonitorTests {
    private let asked = Date(timeIntervalSince1970: 2_000_000)

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("open-prompt-\(UUID().uuidString)")
        let slot = PaneSlotID()
        var state: AppState
        let processes: Processes
        let monitor: OpenPromptMonitor
        let presence: TeamPresenceStorage
        var sessions: URL { root.appendingPathComponent("sessions") }

        init() throws {
            presence = TeamPresenceStorage(rootDirectory: root.appendingPathComponent("teams"))
            var worktree = WorktreeEntry(path: "/repo", branch: "main", state: .running)
            worktree.splitTree = SplitTree(root: .leaf(slot))
            worktree.paneSessions = [slot: PaneSessionID()]
            state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])])
            let table = Processes()
            processes = table
            monitor = OpenPromptMonitor(sessionsDirectory: root.appendingPathComponent("sessions"), presence: presence,
                                        startTime: { table.startTime(of: $0) })
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var isWaiting: Bool { state.repos[0].worktrees[0].promptOwnsInput(in: slot) }

        func ask(_ runtime: TeamHookRuntime = .claude, at date: Date, subagent: String? = nil) {
            _ = state.recordAgentAttention(
                callerPath: "/repo", callerAgentID: "agent", runtime: runtime, reason: .permission, sessionID: "session",
                paneSessionName: ZmxLauncher.sessionName(for: state.repos[0].worktrees[0].paneSessions[slot]!),
                subagentID: subagent, toolCall: "asked", now: date)
        }

        func writeStatus(_ status: String?, changedAt: Date?, session: String = "session", pid: Int32 = agentPID) throws {
            var row: [String: Any] = ["pid": Int(pid), "sessionId": session,
                                      "startedAt": Double(agentStart) / 1000 + 3000]
            row["status"] = status
            row["statusUpdatedAt"] = changedAt.map { $0.timeIntervalSince1970 * 1000 }
            try write(JSONSerialization.data(withJSONObject: row), pid: pid)
        }

        func write(_ data: Data, pid: Int32 = agentPID) throws {
            try data.write(to: sessions.appendingPathComponent("\(pid).json"))
        }

        func register(_ runtime: TeamHookRuntime) throws {
            try presence.write(TeamPresenceRecord(
                teamID: "team", worktree: "/repo", runtime: runtime, paneSessionName: nil, pid: agentPID,
                processStartTimeMicroseconds: agentStart, registeredAt: Date(), runtimeSessionID: "session"))
        }

        func check(at now: Date) async {
            state.endPrompts(observed: await monitor.observations(in: state, now: now))
        }
    }

    final class Processes: @unchecked Sendable {
        private let lock = NSLock()
        private var times: [Int32: Int64] = [agentPID: agentStart, otherPID: agentStart]
        func startTime(of pid: Int32) -> Int64? { lock.withLock { times[pid] } }
        func set(_ time: Int64?) { lock.withLock { times[agentPID] = time } }
    }

    @Test("@spec AGENT-3.72: While a Claude prompt is open, when the readable session status of the same Claude process changed after the prompt was asked and has shown no open dialog for one second, the application shall end that agent's own prompts and keep its subagents' prompts.",
          arguments: ["idle", "busy", "shell"])
    func closedDialogEndsThePrompt(status: String) async throws {
        let fixture = try Fixture()
        fixture.ask(at: asked)
        fixture.ask(at: asked, subagent: "child")
        try fixture.writeStatus(status, changedAt: asked + 5)
        await fixture.check(at: asked + 5.5)
        #expect(fixture.state.repos[0].worktrees[0].paneAttention[fixture.slot]?.openItems.count == 2)
        await fixture.check(at: asked + 6)
        let open = fixture.state.repos[0].worktrees[0].paneAttention[fixture.slot]?.openItems
        #expect(open?.count == 1)
        #expect(open?.first?.isSubagentPrompt == true)
    }

    enum Inconclusive: CaseIterable {
        case waiting, unknown, noStatus, noTime, old, otherSession, damaged, missing, reusedProcessID
    }

    @Test("@spec AGENT-3.73: If Claude's session status is missing, damaged, unknown, older than the prompt, or belongs to another session or process, then the application shall keep the prompt open.",
          arguments: Inconclusive.allCases)
    func inconclusiveStatusKeepsThePrompt(_ kind: Inconclusive) async throws {
        let fixture = try Fixture()
        fixture.ask(at: asked)
        switch kind {
        case .waiting: try fixture.writeStatus("waiting", changedAt: asked + 5)
        case .unknown: try fixture.writeStatus("paused", changedAt: asked + 5)
        case .noStatus: try fixture.writeStatus(nil, changedAt: asked + 5)
        case .noTime: try fixture.writeStatus("busy", changedAt: nil)
        case .old: try fixture.writeStatus("busy", changedAt: asked - 1)
        case .otherSession: try fixture.writeStatus("busy", changedAt: asked + 5, session: "other")
        case .damaged: try fixture.write(Data(#"{"pid": 4242, "sess"#.utf8))
        case .missing: break
        case .reusedProcessID:
            try fixture.writeStatus("busy", changedAt: asked + 5)
            fixture.processes.set(agentStart + 60_000_000)
        }
        await fixture.check(at: asked + 60)
        #expect(fixture.isWaiting)
    }

    @Test("@spec AGENT-3.74: When the process of an agent with an open prompt ends, the application shall end the prompts of that agent and its subagents, on the Mac and on a headless host.",
          arguments: TeamHookRuntime.allCases, [nil, agentStart + 60_000_000] as [Int64?])
    func endedProcessEndsThePrompt(runtime: TeamHookRuntime, laterProcess: Int64?) async throws {
        let fixture = try Fixture()
        try fixture.register(runtime)
        fixture.ask(runtime, at: asked)
        fixture.ask(runtime, at: asked, subagent: "child")
        await fixture.check(at: asked + 10)
        #expect(fixture.isWaiting)
        // The provider's wrapper removes its registration as it exits.
        for record in try fixture.presence.listAll() { _ = try fixture.presence.deleteIfMatching(record) }
        fixture.processes.set(laterProcess)
        await fixture.check(at: asked + 20)
        #expect(!fixture.isWaiting)
    }

    /// Resuming a conversation that is still open elsewhere gives two processes one session.
    @Test(arguments: [(agentPID, otherPID), (otherPID, agentPID)], [-5.0, 5.0])
    func anotherProcessOfTheSessionKeepsThePrompt(pids: (asking: Int32, other: Int32), otherIdleAfter: TimeInterval) async throws {
        let fixture = try Fixture()
        fixture.ask(at: asked)
        try fixture.writeStatus("waiting", changedAt: asked, pid: pids.asking)
        try fixture.writeStatus("idle", changedAt: asked + otherIdleAfter, pid: pids.other)
        await fixture.check(at: asked + 10)
        #expect(fixture.isWaiting)
        try fixture.writeStatus("busy", changedAt: asked + 20, pid: pids.asking)
        await fixture.check(at: asked + 20.5)
        #expect(fixture.isWaiting)
        await fixture.check(at: asked + 21)
        #expect(!fixture.isWaiting)
    }

    @Test func claudeThatExitsEndsItsPrompt() async throws {
        let fixture = try Fixture()
        fixture.ask(at: asked)
        try fixture.writeStatus("waiting", changedAt: asked)
        await fixture.check(at: asked + 10)
        #expect(fixture.isWaiting)
        fixture.processes.set(nil)
        await fixture.check(at: asked + 20)
        #expect(!fixture.isWaiting)
    }

    @Test func aResumedSessionKeepsItsNewPrompt() async throws {
        let fixture = try Fixture()
        fixture.ask(at: asked)
        try fixture.writeStatus("waiting", changedAt: asked)
        await fixture.check(at: asked + 1)
        fixture.processes.set(agentStart + 1_000_000)
        try fixture.writeStatus("waiting", changedAt: asked + 2)
        await fixture.check(at: asked + 3)
        #expect(fixture.isWaiting)
    }
}
