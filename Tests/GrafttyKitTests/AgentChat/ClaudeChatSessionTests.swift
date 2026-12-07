import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

/// Replays queued values: each read takes the next one, and the last repeats.
private final class Replay<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value]
    private(set) var reads = 0

    init(_ values: [Value]) { self.values = values }

    func set(_ values: [Value]) { lock.withLock { self.values = values } }

    func next() -> Value {
        lock.withLock {
            reads += 1
            return values.count > 1 ? values.removeFirst() : values[0]
        }
    }
}

/// The pane: screens from the recorded fixtures, and every write.
private final class FakePane: @unchecked Sendable {
    let screens: Replay<String>
    private let lock = NSLock()
    private var writes: [String] = []

    init(_ screens: [String]) { self.screens = Replay(screens) }

    var sent: [String] { lock.withLock { writes } }

    var io: ClaudePaneIO {
        ClaudePaneIO(
            readScreen: { [screens] in screens.next() },
            send: { [self] text in lock.withLock { writes.append(text) } }
        )
    }
}

private func screen(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/claude/screens/\(name).vt")
    return String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

private func status(_ status: ClaudeSessionStatus.Status, session: String = "session-1") -> ClaudeSessionStatus? {
    ClaudeSessionStatus(pid: 501, sessionID: session, status: status)
}

private let userRow = #"{"type":"user","uuid":"u-1","message":{"role":"user","content":"First prompt"}}"#
private let agentRow = #"{"type":"assistant","uuid":"a-1","message":{"content":[{"type":"text","text":"Hello."}]}}"#
private let readRow = #"{"type":"assistant","uuid":"a-2","message":{"content":[{"type":"tool_use","id":"toolu-read","name":"Read","input":{"file_path":"/repo/a.swift"}}]}}"#

@Suite("ClaudeChatSession")
struct ClaudeChatSessionTests {
    private let binding = AgentChatBinding(agentID: "claude-1", assignmentID: "A", conversationID: "session-1")
    private let transcript: URL
    private let registry = ClaudeChatPermissionRegistry(isAlive: { _ in true })

    init() throws {
        transcript = FileManager.default.temporaryDirectory.appendingPathComponent("claude-chat-\(UUID().uuidString).jsonl")
        try Data((userRow + "\n" + agentRow + "\n").utf8).write(to: transcript)
    }

    private func append(_ line: String) throws {
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
        try handle.close()
    }

    private func started(
        pane: FakePane, statuses: Replay<ClaudeSessionStatus?>, alive: Replay<Bool> = Replay([true])
    ) async throws -> ClaudeChatSession {
        let target = ClaudeChatTarget(
            sessionID: "session-1", transcriptURL: transcript, sessionsDirectory: transcript.deletingLastPathComponent(),
            paneSessionName: "graftty-abc", pid: 501
        )
        let session = ClaudeChatSession(
            binding: binding, target: target, pane: pane.io, registry: registry,
            tickInterval: nil, sleep: { _ in }, readStatus: { statuses.next() }, isAlive: { _ in alive.next() }
        )
        try await session.start()
        return session
    }

    private func submission(_ text: String, id: String = "sub-1", expected: String? = nil) -> AgentChatSubmission {
        AgentChatSubmission(binding: binding, submissionID: id, text: text, expectedDraft: expected)
    }

    @Test("@spec AGENT-6.228: When Chat opens on a Claude tab, the application shall show the transcript history and then each row Claude appends.")
    func historyAndAppendedRowsAppear() async throws {
        let session = try await started(pane: FakePane([try screen("empty-placeholder")]), statuses: Replay([status(.idle)]))
        #expect(await session.snapshot.items.map(\.text) == ["First prompt", "Hello."])
        try append(#"{"type":"user","uuid":"u-2","message":{"role":"user","content":"Second prompt"}}"#)
        await session.tick()
        #expect(await session.snapshot.items.map(\.text) == ["First prompt", "Hello.", "Second prompt"])
        #expect(await session.snapshot.turnState == .idle)
    }

    @Test("@spec AGENT-6.229: When the Claude process exits, the application shall end Chat with The agent exited; when its session file names another conversation, the application shall end Chat as switched conversations.")
    func exitAndConversationChangeEndChat() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let exited = try await started(pane: pane, statuses: statuses)
        statuses.set([nil])
        await exited.tick()
        #expect(await exited.snapshot.endedReason == AgentChatBackendReason.agentExited)

        let changed = Replay<ClaudeSessionStatus?>([status(.idle)])
        let other = try await started(pane: pane, statuses: changed)
        changed.set([status(.idle, session: "session-2")])
        await other.tick()
        #expect(await other.snapshot.endedReason == AgentChatBackendReason.conversationChanged)

        let alive = Replay([true])
        let dead = try await started(pane: pane, statuses: Replay([status(.idle)]), alive: alive)
        alive.set([false])
        await dead.tick()
        #expect(await dead.snapshot.endedReason == AgentChatBackendReason.agentExited)

        // A session file that already names another conversation cannot start.
        await #expect(throws: ClaudeChatError.self) {
            try await started(pane: pane, statuses: Replay([status(.idle, session: "session-2")]))
        }
    }

    @Test("@spec AGENT-6.230: While a Claude tab waits on a permission its hook registered, Chat shall show it as answerable with accept and decline only; without a registration, the last unanswered tool call shall show as answerable only in the terminal.")
    func waitingShowsRegisteredOrTerminalOnlyRequests() async throws {
        try append(readRow)
        let statuses = Replay<ClaudeSessionStatus?>([status(.waiting)])
        let session = try await started(pane: FakePane([try screen("permission-dialog")]), statuses: statuses)
        await session.tick()
        let derived = try #require(await session.snapshot.requests.first)
        #expect(derived.id == "toolu-read")
        #expect(!derived.canAnswerInChat)
        #expect(await session.snapshot.turnState == .waitingOnRequest)

        _ = await registry.register(ChatPermissionRequest(
            requestID: "req-1", secret: "s", sessionID: "session-1", paneSessionName: "graftty-abc",
            toolName: "Bash", toolInput: ["command": "touch made.txt"], hookPID: 9
        ))
        await session.tick()
        let requests = await session.snapshot.requests
        #expect(requests.map(\.id) == ["req-1"])
        let request = try #require(requests.first)
        #expect(request.kind == .commandApproval)
        #expect(request.summary == "touch made.txt")
        #expect(request.canAnswerInChat)
        #expect(request.decisions == [.accept, .decline])

        #expect(await session.answer(requestID: "req-1", decision: .accept))
        #expect(await session.answer(requestID: "req-1", decision: .accept) == false)
        #expect(await session.snapshot.requests.isEmpty)
        #expect(await registry.poll(requestID: "req-1", secret: "s") == .allow)
        #expect(await session.answer(requestID: "toolu-read", decision: .accept) == false)
    }

    @Test func requestResolvesWhenWaitingEnds() async throws {
        try append(readRow)
        let statuses = Replay<ClaudeSessionStatus?>([status(.waiting)])
        let session = try await started(pane: FakePane([try screen("permission-dialog")]), statuses: statuses)
        await session.tick()
        #expect(await session.snapshot.requests.count == 1)
        statuses.set([status(.busy)])
        await session.tick()
        #expect(await session.snapshot.requests.isEmpty)
        #expect(await session.snapshot.turnState == .active)
    }

    @Test("@spec AGENT-6.231: While a Claude tab is idle and a viewer that mirrors drafts is open, Chat shall mirror the terminal's draft, and an unreadable or pasted-content box shall mirror as no draft.")
    func idleDraftsMirrorToViewers() async throws {
        let pane = FakePane([try screen("single-line")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        await session.tick()
        #expect(pane.screens.reads == 0)

        let (_, updates) = await session.subscribe(features: .terminalDraft)
        await session.tick()
        #expect(await session.snapshot.terminalDraft == "fix the login bug")
        pane.screens.set([try screen("pasted-token")])
        await session.tick()
        #expect(await session.snapshot.terminalDraft == nil)
        pane.screens.set([try screen("empty-placeholder")])
        await session.tick()
        #expect(await session.snapshot.terminalDraft == "")
        pane.screens.set([try screen("permission-dialog")])
        await session.tick()
        #expect(await session.snapshot.terminalDraft == nil)

        // A running turn is not mirrored.
        statuses.set([status(.busy)])
        let reads = pane.screens.reads
        await session.tick()
        #expect(pane.screens.reads == reads)
        _ = updates
    }

    @Test("@spec AGENT-6.232: When a Chat message is submitted to an idle Claude tab, the application shall clear the terminal draft with Ctrl-E, Ctrl-U, Backspace passes, paste the text in one bracketed paste, then send Return as a separate write.")
    func submitClearsPastesAndReturns() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        pane.screens.set([try screen("multi-line"), try screen("single-line"), try screen("empty-placeholder")])
        statuses.set([status(.idle), status(.idle), status(.idle), status(.busy)])

        let result = await session.submit(submission("Run the tests", expected: "first line\nsecond line"), features: .terminalDraft)
        #expect(result == .accepted)
        #expect(pane.sent == [
            "\u{05}\u{15}\u{7F}", "\u{05}\u{15}\u{7F}", "\u{1B}[200~Run the tests\u{1B}[201~", "\r",
        ])
        #expect(await session.snapshot.turnState == .active)
        // Mirroring pauses for the turn; viewers see the box Claude emptied.
        #expect(await session.snapshot.terminalDraft == "")
        #expect(await session.submit(submission("Run the tests", expected: "first line\nsecond line"), features: .terminalDraft) == .accepted)
        #expect(pane.sent.count == 4)

        // The first prompt Claude records after the paste is this submission.
        try append(#"{"type":"user","uuid":"u-9","message":{"role":"user","content":"Run the tests"}}"#)
        await session.tick()
        let items = await session.snapshot.items
        #expect(items.last?.submissionID == "sub-1")
        #expect(items.first?.submissionID == nil)
    }

    @Test func draftChangedRejectsWithoutTyping() async throws {
        let pane = FakePane([try screen("single-line")])
        let session = try await started(pane: pane, statuses: Replay([status(.idle)]))
        let (_, updates) = await session.subscribe(features: .terminalDraft)
        #expect(await session.submit(submission("hi"), features: .terminalDraft) == .rejected(.draftChanged))
        #expect(pane.sent.isEmpty)
        #expect(await session.snapshot.terminalDraft == "fix the login bug")

        pane.screens.set([try screen("pasted-token")])
        #expect(await session.submit(submission("hi", id: "sub-2"), features: .terminalDraft) == .rejected(.unavailable))
        #expect(pane.sent.isEmpty)
        _ = updates
    }

    @Test func submitAbortsWhenStatusLeavesIdleMidClear() async throws {
        let pane = FakePane([try screen("single-line")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        statuses.set([status(.idle), status(.busy)])
        #expect(await session.submit(submission("hi", expected: "fix the login bug"), features: .terminalDraft) == .rejected(.busy))
        #expect(pane.sent == ["\u{05}\u{15}\u{7F}"])

        statuses.set([status(.busy)])
        #expect(await session.submit(submission("hi", id: "sub-2"), features: .terminalDraft) == .rejected(.busy))
        #expect(pane.sent.count == 1)
    }

    @Test func slashCommandsAndShellModeAreRejected() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let session = try await started(pane: pane, statuses: Replay([status(.idle)]))
        #expect(await session.submit(submission("/clear"), features: []) == .rejected(.unavailable))
        #expect(await session.submit(submission("  !rm -rf x", id: "sub-2"), features: []) == .rejected(.unavailable))
        #expect(pane.sent.isEmpty)
    }

    @Test func controlCharactersAreStrippedFromThePaste() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        statuses.set([status(.idle), status(.busy)])
        _ = await session.submit(submission("a\u{1B}[201~b\u{07}c\nd\te"), features: [])
        #expect(pane.sent.first == "\u{1B}[200~a[201~bc\nd\te\u{1B}[201~")
    }

    @Test func aSubmitThatNeverStartsIsUncertain() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let session = try await started(pane: pane, statuses: Replay([status(.idle)]))
        #expect(await session.submit(submission("hello"), features: []) == .uncertain)
        #expect(pane.sent.count == 2)
        #expect(await session.snapshot.turnState == .idle)
    }
}
