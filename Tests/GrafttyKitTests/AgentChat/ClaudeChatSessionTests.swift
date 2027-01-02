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
    private var unreadable = false

    init(_ screens: [String]) { self.screens = Replay(screens) }

    var sent: [String] { lock.withLock { writes } }

    /// Makes every later screen read fail, as a slow `zmx history` does.
    func failReads() { lock.withLock { unreadable = true } }

    var io: ClaudePaneIO {
        ClaudePaneIO(
            readScreen: { [self] in
                if lock.withLock({ unreadable }) { throw ClaudeChatError.notRunning }
                return screens.next()
            },
            send: { [self] text in lock.withLock { writes.append(text) } }
        )
    }
}

private func screen(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("ChatFixtures/claude/screens/\(name).vt")
    return String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

/// The input box holding `text`, drawn from the single-line fixture.
private func boxed(_ text: String) throws -> String {
    try screen("single-line").replacingOccurrences(of: "fix the login bug", with: text)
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

    #if canImport(Darwin)
    @Test("@spec AGENT-6.294: While ClaudeChatSession follows a live transcript file on macOS, the session shall react to file-write events via DispatchSource rather than waiting for a 1-second poll interval, while preserving rotation recovery and fallback polling.")
    func reactsToTranscriptWritesBeforeTheFallbackTimer() async throws {
        let target = ClaudeChatTarget(sessionID: "session-1", transcriptURL: transcript,
            sessionsDirectory: transcript.deletingLastPathComponent(), paneSessionName: "pane", pid: 501)
        let session = ClaudeChatSession(binding: binding, target: target, pane: FakePane([""]).io,
            registry: registry, tickInterval: .seconds(60), readStatus: { status(.idle) }, isAlive: { _ in true })
        try await session.start()
        try append(readRow)
        let deadline = ContinuousClock.now + .seconds(2)
        while await session.snapshot.items.count == 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await session.snapshot.items.count == 3)
        await session.stop(reason: "Test finished")
    }
    @Test func followsReplacedTranscriptAndAtomicStatusFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appendingPathComponent("501.json")
        func writeStatus(_ value: String) throws {
            let json = #"{"pid":501,"sessionId":"session-1","status":"\#(value)"}"#
            try Data(json.utf8).write(to: state, options: .atomic)
        }
        try writeStatus("idle")
        let target = ClaudeChatTarget(sessionID: "session-1", transcriptURL: transcript,
            sessionsDirectory: directory, paneSessionName: "pane", pid: 501)
        let session = ClaudeChatSession(binding: binding, target: target, pane: FakePane([""]).io,
            registry: registry, tickInterval: .seconds(60), isAlive: { _ in true })
        try await session.start()
        try writeStatus("busy")
        let replacement = readRow.replacingOccurrences(of: "/repo/a.swift", with: String(repeating: "a", count: 450))
        try Data((replacement + "\n").utf8).write(to: transcript, options: .atomic)
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let snapshot = await session.snapshot
            if snapshot.turnState == .active && snapshot.items.count == 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await session.snapshot.turnState == .active)
        #expect(await session.snapshot.items.last?.text == "Read: " + String(repeating: "a", count: 450))
        try writeStatus("idle")
        try append(userRow.replacingOccurrences(of: "u-1", with: "u-2"))
        let secondDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < secondDeadline {
            let snapshot = await session.snapshot
            if snapshot.turnState == .idle && snapshot.items.count == 4 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await session.snapshot.turnState == .idle)
        #expect(await session.snapshot.items.count == 4)
        await session.stop(reason: "Test finished")
    }
    #endif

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
        // Claude rewrites the file in place, so one unreadable read is not an exit.
        #expect(await exited.snapshot.endedReason == nil)
        await exited.tick()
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

    @Test("@spec AGENT-6.230: While a Claude tab waits on an ordinary tool permission its hook registered, Chat shall show it as answerable with accept and decline only; without a registration, the last unanswered tool call shall show as answerable only in the terminal.")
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

    @Test(arguments: [AgentChatDecision.acceptForSession, .cancel])
    func legacyApprovalAliasesAreStillAccepted(_ decision: AgentChatDecision) async throws {
        try append(readRow)
        let session = try await started(pane: FakePane([try screen("permission-dialog")]),
                                        statuses: Replay([status(.waiting)]))
        _ = await registry.register(ChatPermissionRequest(
            requestID: "legacy", secret: "s", sessionID: "session-1", paneSessionName: "graftty-abc",
            toolName: "Read", toolInput: ["file_path": "/repo/a.swift"], hookPID: 9
        ))
        await session.tick()
        #expect(await session.answer(requestID: "legacy", decision: decision))
        let result = await registry.poll(requestID: "legacy", secret: "s")
        #expect(result == (decision == .cancel ? .deny(message: ClaudeChatPermissionRegistry.declineMessage) : .allow))
    }

    @Test func aChatAnswerDoesNotReopenAsATerminalRequestBeforeClaudeCollectsIt() async throws {
        try append(readRow)
        let statuses = Replay<ClaudeSessionStatus?>([status(.waiting)])
        let session = try await started(pane: FakePane([try screen("permission-dialog")]), statuses: statuses)
        _ = await registry.register(ChatPermissionRequest(
            requestID: "req-1", secret: "s", sessionID: "session-1", paneSessionName: "graftty-abc",
            toolName: "Read", toolInput: ["file_path": "/repo/a.swift"], hookPID: 9
        ))
        await session.tick()
        #expect(await session.snapshot.requests.map(\.id) == ["req-1"])
        #expect(await session.answer(requestID: "req-1", decision: .accept))

        // Claude keeps its dialog open until the hook collects the answer.
        await session.tick()
        #expect(await session.snapshot.requests.isEmpty)
    }

    private static func toolRow(_ id: String, _ name: String, _ input: String) -> String {
        #"{"type":"assistant","uuid":"row-\#(id)","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":\#(input)}]}}"#
    }

    /// What the `PermissionRequest` hook registers for a call.
    private func ask(_ id: String, _ name: String, _ input: String, subagent: String? = nil) async throws {
        var payload: [String: Any] = ["session_id": "session-1", "tool_name": name, "tool_input": FakeCodexServer.object(input)]
        payload["agent_id"] = subagent
        _ = await registry.register(try #require(ClaudeChatPermissionHook.request(
            payload: payload, paneSessionName: "graftty-abc", hookPID: 9, requestID: id, secret: "s")))
    }

    @Test("@spec AGENT-6.378: While a Claude permission request is open, Chat shall name the transcript call that it is about if the host can tell which one that is, and when a viewer declines it, Chat shall show that call as declined at once.")
    func aDeclinedCallIsMarkedBeforeClaudeRecordsIt() async throws {
        let edit = #"{"file_path":"/repo/a.swift","old_string":"a","new_string":"b"}"#
        try append(Self.toolRow("t1", "Bash", #"{"command":"make","timeout":5}"#))
        try append(Self.toolRow("t2", "Bash", #"{"command":"psql -f drop.sql"}"#))
        try append(Self.toolRow("t3", "Edit", edit))
        let session = try await started(pane: FakePane([try screen("permission-dialog")]), statuses: Replay([status(.waiting)]))
        try await ask("edit", "Edit", edit)
        try await ask("drop", "Bash", #"{"command":"psql -f drop.sql"}"#)
        await session.tick()
        #expect(await session.snapshot.requests.map(\.itemID) == ["row-t3:0", "row-t2:0"])

        #expect(await session.answer(requestID: "drop", decision: .decline))
        #expect(await session.answer(requestID: "edit", decision: .accept))
        let items = await session.snapshot.items.suffix(3)
        #expect(items.map(\.outcome) == [nil, .declined, nil])
        #expect(items.allSatisfy { !$0.isComplete })
    }

    @Test func aSubagentsRequestNamesNoCallOfTheMainConversation() async throws {
        try append(Self.toolRow("t1", "Bash", #"{"command":"make"}"#))
        let session = try await started(pane: FakePane([try screen("permission-dialog")]), statuses: Replay([status(.waiting)]))
        try await ask("child", "Bash", #"{"command":"make"}"#, subagent: "child-1")
        await session.tick()
        let requests = await session.snapshot.requests
        #expect(requests.map(\.id) == ["child"])
        #expect(requests.map(\.itemID) == [nil])
    }

    /// With no hook, Claude does not say which call its dialog is about.
    @Test func aTerminalRequestNamesACallOnlyWhenNoOtherCanBeMeant() async throws {
        func named(_ rows: [String]) async throws -> [String?] {
            try Data().write(to: transcript)
            for row in rows { try append(row) }
            let session = try await started(pane: FakePane([try screen("permission-dialog")]), statuses: Replay([status(.waiting)]))
            return await session.snapshot.requests.map(\.itemID)
        }
        let make = Self.toolRow("t1", "Bash", #"{"command":"make"}"#)
        #expect(try await named([make]) == ["row-t1:0"])
        #expect(try await named([make, Self.toolRow("t2", "Bash", #"{"command":"ls /etc"}"#)]) == [nil])
        // A subagent's calls are not in this transcript, only the call that runs it.
        for tool in ["Agent", "Task"] {
            #expect(try await named([Self.toolRow("t1", tool, #"{"description":"Look"}"#)]) == [nil])
        }
    }

    @Test(arguments: [true, false])
    func aDeclineInTheTerminalIsNotAnInterruption(wasAsked: Bool) async throws {
        try append(Self.toolRow("t1", "Bash", #"{"command":"make"}"#))
        let statuses = Replay<ClaudeSessionStatus?>([status(wasAsked ? .waiting : .busy)])
        let session = try await started(pane: FakePane([try screen("permission-dialog")]), statuses: statuses)
        try append(#"{"type":"user","uuid":"r","toolDenialKind":"user-rejected","message":{"content":[{"type":"tool_result","tool_use_id":"t1","is_error":true,"content":"The user doesn't want to proceed with this tool use."}]}}"#)
        statuses.set([status(.idle)])
        await session.tick()
        #expect(await session.snapshot.items.last?.outcome == (wasAsked ? .declined : .interrupted))
    }

    @Test func requestsRegisteredFromAnotherPaneAreNotShown() async throws {
        try append(readRow)
        let session = try await started(
            pane: FakePane([try screen("permission-dialog")]), statuses: Replay([status(.waiting)])
        )
        // The same conversation resumed in another pane asks for its own tool call.
        _ = await registry.register(ChatPermissionRequest(
            requestID: "elsewhere", secret: "s", sessionID: "session-1", paneSessionName: "graftty-other",
            toolName: "Bash", toolInput: ["command": "rm -rf build"], hookPID: 9
        ))
        await session.tick()
        #expect(await session.snapshot.requests.map(\.id) == ["toolu-read"])
        #expect(await session.answer(requestID: "elsewhere", decision: .accept) == false)
        #expect(await registry.poll(requestID: "elsewhere", secret: "s") == .pending)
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

    @Test("@spec AGENT-6.232: When a Chat message is submitted to an idle Claude tab, the application shall clear the terminal draft with Ctrl-E, Ctrl-U, Backspace passes, paste the text, then send Return as a separate write.")
    func submitClearsPastesAndReturns() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        pane.screens.set([
            try screen("multi-line"), try screen("single-line"), try screen("empty-placeholder"),
            try boxed("Run the tests"), try screen("empty-placeholder"),
        ])
        statuses.set(Array(repeating: status(.idle), count: 5) + [status(.busy)])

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

    @Test("@spec AGENT-6.238: If the terminal's input box holds anything but the pasted Chat text, ignoring whitespace, emoji and invisible characters, or its visible rows are not the end of that text when the box shows only its last rows, then the application shall not press Return and shall report the send as uncertain.")
    func returnWaitsForThePasteAlone() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        // Someone typed in the terminal as Chat pasted.
        pane.screens.set([try screen("empty-placeholder"), try boxed("Run the testsxyz")])
        #expect(await session.submit(submission("Run the tests"), features: .terminalDraft) == .uncertain)
        #expect(pane.sent == ["\u{1B}[200~Run the tests\u{1B}[201~"])

        // A paste that is still rendering is waited for.
        let slow = FakePane([try screen("empty-placeholder")])
        let busy = Replay<ClaudeSessionStatus?>([status(.idle)])
        let later = try await started(pane: slow, statuses: busy)
        slow.screens.set([
            try screen("empty-placeholder"), try screen("empty-placeholder"), try boxed("Run the"),
            try boxed("Run the tests"), try screen("empty-placeholder"),
        ])
        busy.set([status(.idle), status(.idle), status(.idle), status(.busy)])
        #expect(await later.submit(submission("Run the tests", id: "sub-2"), features: .terminalDraft) == .accepted)
        #expect(slow.sent.last == "\r")

        // Claude folds a long paste into a placeholder token.
        let long = FakePane([try screen("empty-placeholder")])
        let longStatus = Replay<ClaudeSessionStatus?>([status(.idle)])
        let folded = try await started(pane: long, statuses: longStatus)
        long.screens.set([try screen("empty-placeholder"), try screen("pasted-token"), try screen("empty-placeholder")])
        longStatus.set([status(.idle), status(.idle), status(.idle), status(.busy)])
        #expect(await folded.submit(submission("Run the tests", id: "sub-3"), features: .terminalDraft) == .accepted)
    }

    /// The box's top rule has scrolled away in a pane that is shorter than the message, and counts the hidden rows in others.
    @Test(arguments: [("", AgentChatSubmissionResult.accepted), ("xyz", .uncertain)], [nil, "─── ↑ 2 more " + String(repeating: "─", count: 107)])
    func aMessageTallerThanItsBoxNeedsItsEndOnScreen(_ typed: (otherKeys: String, expected: AgentChatSubmissionResult), border: String?) async throws {
        let (otherKeys, expected) = typed
        let rows = TerminalScreenRows(vt: try screen("paste-long-line"))
        let texts = rows.rows.indices.map(rows.text)
        let prompt = try #require(texts.lastIndex { $0.hasPrefix("❯") })
        let bottom = try #require(texts.lastIndex { $0.hasPrefix("───") })
        func clipped(_ change: (String) -> String) -> String {
            var rows = Array(texts[(prompt + 1)...])
            rows[bottom - prompt - 2] = change(rows[bottom - prompt - 2])
            return ((border.map { ["⏺ A reply", "", $0] } ?? []) + rows).joined(separator: "\r\n")
        }
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        let halfDrawn = clipped { String($0.dropLast(4)) }
        let drawn = clipped { $0 + otherKeys }
        pane.screens.set([try screen("empty-placeholder"), halfDrawn] + Array(repeating: drawn, count: expected == .accepted ? 1 : 9)
            + [try screen("empty-placeholder")])
        statuses.set([status(.idle), status(.idle), status(.idle), status(.busy)])

        let text = "Start of the message. " + Array(repeating: "lorem ipsum dolor sit amet", count: 9).joined(separator: " ")
        #expect(await session.submit(submission(text), features: .terminalDraft) == expected)
        #expect(pane.sent.contains("\r") == (expected == .accepted))
    }

    @Test("@spec AGENT-6.353: When Chat types a message into a Claude tab, the application shall split it into consecutive bracketed pastes of at most 500 UTF-16 units and two line breaks each, and shall break a paste inside each image file extension, so that Claude takes the message as the user's own typed text.", arguments: [
        ("one\ntwo\nthree", ["one\ntwo\nthree"]),
        ("one\ntwo\nthree\nfour", ["one\ntwo\nthree", "\nfour"]),
        (String(repeating: "a", count: 501), [String(repeating: "a", count: 500), "a"]),
        ("Look\n\nRead the attached images:\n/tmp/image-1.png", ["Look\n\nRead the attached images:", "\n/tmp/image-1.pn", "g"]),
    ])
    func aMessageIsTypedAsTheUsersOwnWords(_ text: String, _ pastes: [String]) async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let session = try await started(pane: pane, statuses: Replay([status(.idle)]))
        _ = await session.submit(submission(text), features: .terminalDraft)
        #expect(pane.sent.first == pastes.map { "\u{1B}[200~\($0)\u{1B}[201~" }.joined())
    }

    @Test func aFoldedPasteBesideOtherKeysIsNotSubmitted() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        let token = "[Pasted text #1 +29 lines]"
        let mixed = try screen("pasted-token").replacingOccurrences(of: token, with: "xyz" + token)
        #expect(mixed.contains("xyz" + token))
        pane.screens.set([try screen("empty-placeholder"), mixed])
        statuses.set([status(.idle), status(.idle), status(.idle), status(.busy)])
        #expect(await session.submit(submission("Run the tests"), features: .terminalDraft) == .uncertain)
        #expect(!pane.sent.contains("\r"))
    }

    @Test func aPasteThatWasNotSubmittedClaimsNoLaterPrompt() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let session = try await started(pane: pane, statuses: Replay([status(.idle)]))
        pane.screens.set([try screen("empty-placeholder"), try boxed("Run the testsxyz")])
        #expect(await session.submit(submission("Run the tests"), features: .terminalDraft) == .uncertain)

        // Chat never pressed Return, so a prompt later sent from the terminal is not this submission.
        try append(#"{"type":"user","uuid":"u-7","message":{"role":"user","content":"Something else"}}"#)
        await session.tick()
        let items = await session.snapshot.items
        #expect(items.last?.text == "Something else")
        #expect(items.last?.submissionID == nil)
    }

    /// Recorded from Claude 2.1.337: it wraps a long line at word breaks,
    /// breaks an unbroken token mid-word, draws a tab as spaces, and drops a
    /// trailing space, so the box never reads back the paste character for character.
    @Test(arguments: [
        ("paste-long-line", "Reply with only OK. " + Array(repeating: "lorem ipsum dolor sit amet", count: 9).joined(separator: " ")),
        ("paste-long-token", "Reply with only OK. /tmp/" + String(repeating: "abcdefghij", count: 18)),
        ("paste-whitespace", "Reply with only OK.\ta  b \nend"),
    ])
    func aRenderedPasteCountsAsLanded(_ fixture: String, _ text: String) async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        pane.screens.set([try screen("empty-placeholder"), try screen(fixture), try screen("empty-placeholder")])
        statuses.set([status(.idle), status(.idle), status(.idle), status(.busy)])
        #expect(await session.submit(submission(text), features: .terminalDraft) == .accepted)
        #expect(pane.sent.last == "\r")
    }

    /// Recorded from Claude 2.1.358 in zmx. The screen keeps only part of an emoji made of several
    /// characters, and Claude drops invisible characters. A message can also quote one of Claude's tokens.
    @Test(arguments: [
        ("Ship it 👨‍👩‍👧 now ❤️ and 🇯🇵 done 👍🏽 ok", "Ship it 👨\u{200D} now ❤️  and 🇯 done 👍 ok", "Ship it 👨‍👩‍👧 now ❤️ and 🇯🇵 done 👍🏽 ok"),
        ("zero\u{200B}width \u{FEFF}soft\u{AD}hyphen", "zerowidth softhyphen", "zerowidth softhyphen"),
        ("See [Image #1] above", "See [Image #1] above", "See [Image #1] above"),
    ])
    func textTheScreenCannotRepeatExactlyStillLands(_ text: String, _ shown: String, _ recorded: String) async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        pane.screens.set([try screen("empty-placeholder"), try boxed(shown), try screen("empty-placeholder")])
        statuses.set([status(.idle), status(.idle), status(.idle), status(.busy)])
        #expect(await session.submit(submission(text), features: .terminalDraft) == .accepted)
        #expect(pane.sent.last == "\r")

        try append(userRow.replacingOccurrences(of: "First prompt", with: recorded).replacingOccurrences(of: "u-1", with: "u-2"))
        await session.tick()
        #expect(await session.snapshot.items.last?.submissionID == "sub-1")
    }

    @Test("@spec AGENT-6.286: When a viewer sends a mid-turn steer to a busy Claude Chat tab, the application shall paste and submit only if the session is busy and the terminal input box is readable and matches the expected draft, otherwise enqueueing safely until idle when the box is unreadable or a dialog is waiting. Stop shall send Escape only while busy.")
    func busySteerUsesTheInputBoxAndWaitingNeverTypes() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.busy)])
        let session = try await started(pane: pane, statuses: statuses)
        pane.screens.set([try screen("empty-placeholder"), try boxed("Redirect"), try screen("empty-placeholder")])
        let steer = AgentChatSubmission(binding: binding, submissionID: "s", text: "Redirect", mode: .steer)
        #expect(await session.submit(steer, features: [.midTurnSteering, .terminalDraft]) == .accepted)
        #expect(pane.sent == ["\u{1B}[200~Redirect\u{1B}[201~", "\r"])
        pane.screens.set([try screen("vim-normal")])
        #expect(await session.interrupt())
        #expect(pane.sent.last == "\u{1B}")

        statuses.set([status(.waiting)])
        let waiting = AgentChatSubmission(binding: binding, submissionID: "w", text: "After dialog", mode: .steer)
        #expect(await session.submit(waiting, features: .midTurnSteering) == .accepted)
        #expect(await session.snapshot.queuedMessages?.map(\.id) == ["w"])
        #expect(await session.interrupt() == false)
        #expect(pane.sent.count == 3)
    }

    @Test("@spec AGENT-6.356: When a viewer stops a Claude turn while Claude's vim input is inserting text, the application shall send one Escape to leave that mode and, once the screen shows that it has left and the turn is still running, a second Escape to interrupt the turn.")
    func stopLeavesVimInsertModeFirst() async throws {
        let inserting = try screen("empty-placeholder"), normal = try screen("vim-normal")
        let pane = FakePane([inserting])
        let statuses = Replay<ClaudeSessionStatus?>([status(.busy)])
        let session = try await started(pane: pane, statuses: statuses)
        pane.screens.set([inserting, inserting, normal])
        #expect(await session.interrupt())
        #expect(pane.sent == ["\u{1B}", "\u{1B}"])

        // Two Escapes at an idle prompt would open Claude's rewind menu.
        pane.screens.set([inserting, normal])
        statuses.set([status(.busy), status(.idle)])
        #expect(await session.interrupt())
        #expect(pane.sent.count == 3)

        // The mode never changed, so the turn was not stopped.
        pane.screens.set([inserting])
        statuses.set([status(.busy)])
        #expect(await session.interrupt() == false)
        #expect(pane.sent.count == 4)
    }

    @Test func stopStillInterruptsWhenTheScreenCannotBeRead() async throws {
        let pane = FakePane([try screen("vim-normal")])
        let session = try await started(pane: pane, statuses: Replay([status(.busy)]))
        pane.failReads()
        #expect(await session.interrupt())
        #expect(pane.sent == ["\u{1B}"])
    }

    /// Escape would decline a permission dialog that opened while Stop read the screen.
    @Test(arguments: ["vim-normal", "empty-placeholder"])
    func stopLeavesADialogThatOpenedMeanwhileAlone(_ first: String) async throws {
        let pane = FakePane([try screen("vim-normal")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.busy)])
        let session = try await started(pane: pane, statuses: statuses)
        for meanwhile in [status(.waiting), nil] {
            let before = pane.sent.count
            pane.screens.set([try screen(first), try screen("vim-normal")])
            statuses.set([status(.busy), meanwhile])
            #expect(await session.interrupt() == false)
            // Vim's insert mode takes one Escape before the status is read again.
            #expect(pane.sent.count - before == (first == "empty-placeholder" ? 1 : 0))
        }
    }

    @Test func queuedClaudeMessageStaysAtTheHeadWhenTheDraftChanges() async throws {
        let pane = FakePane([try screen("permission-dialog")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.busy)])
        let session = try await started(pane: pane, statuses: statuses)
        let steer = AgentChatSubmission(binding: binding, submissionID: "head", text: "Later", mode: .steer)
        #expect(await session.submit(steer, features: [.midTurnSteering, .terminalDraft]) == .accepted)
        #expect(pane.sent.isEmpty)

        statuses.set([status(.idle)])
        pane.screens.set([try screen("single-line")])
        await session.tick()
        #expect(await session.snapshot.terminalDraft == "fix the login bug")
        #expect(await session.snapshot.queuedMessages?.map(\.id) == ["head"])
        #expect(pane.sent.isEmpty)

        pane.screens.set([try screen("empty-placeholder")])
        await session.tick()
        #expect(await session.snapshot.queuedMessages?.map(\.id) == ["head"])
        #expect(pane.sent.isEmpty)

        pane.screens.set([try screen("empty-placeholder"), try boxed("Revised"), try screen("empty-placeholder")])
        statuses.set([status(.idle), status(.idle), status(.idle), status(.busy)])
        #expect(await session.editQueued(submissionID: "head", text: "Revised"))
        for _ in 0..<100 {
            if await session.snapshot.queuedMessages?.isEmpty == true { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await session.snapshot.queuedMessages?.isEmpty == true)
        #expect(pane.sent == ["\u{1B}[200~Revised\u{1B}[201~", "\r"])
    }

    /// Claude writes `shell` when its turn is over and a background command is still running.
    @Test func aFinishedTurnWithABackgroundCommandTakesMessages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"pid":501,"sessionId":"session-1","status":"shell"}"#.utf8).write(to: directory.appendingPathComponent("501.json"))
        let pane = FakePane([try screen("empty-placeholder"), try boxed("Next task"), try screen("empty-placeholder")])
        let target = ClaudeChatTarget(sessionID: "session-1", transcriptURL: transcript,
            sessionsDirectory: directory, paneSessionName: "pane", pid: 501)
        let session = ClaudeChatSession(binding: binding, target: target, pane: pane.io, registry: registry,
            tickInterval: nil, sleep: { [transcript] _ in
                guard pane.sent.last == "\r", let handle = try? FileHandle(forWritingTo: transcript) else { return }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data((userRow.replacingOccurrences(of: "First prompt", with: "Next task")
                    .replacingOccurrences(of: "u-1", with: "u-2") + "\n").utf8))
            }, isAlive: { _ in true })
        try await session.start()

        let steer = AgentChatSubmission(binding: binding, submissionID: "sub-1", text: "Next task", mode: .steer)
        #expect(await session.submit(steer, features: [.midTurnSteering]) == .accepted)
        #expect(pane.sent == ["\u{1B}[200~Next task\u{1B}[201~", "\r"])
    }

    @Test func queueRequiresAMatchingLiveClaudeSession() async throws {
        let pane = FakePane([try screen("permission-dialog")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.busy)])
        let session = try await started(pane: pane, statuses: statuses)
        let message = AgentChatSubmission(binding: binding, submissionID: "later", text: "Later", mode: .queue)
        for absent in [nil, status(.busy, session: "another")] {
            statuses.set([absent])
            #expect(await session.submit(message, features: .midTurnSteering) == .rejected(.busy))
        }
        statuses.set([status(.busy), nil])
        let immediate = AgentChatSubmission(binding: binding, submissionID: "now", text: "Now", mode: .steer)
        #expect(await session.submit(immediate, features: .midTurnSteering) == .rejected(.busy))
        #expect(await session.snapshot.queuedMessages?.isEmpty != false)
        #expect(pane.sent.isEmpty)
    }

    @Test func aPermissionThatAppearsAfterTheBusyPasteDoesNotReceiveReturn() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.busy)])
        let session = try await started(pane: pane, statuses: statuses)
        pane.screens.set([try screen("empty-placeholder"), try boxed("Redirect")])
        statuses.set([status(.busy), status(.busy), status(.waiting)])
        let steer = AgentChatSubmission(binding: binding, submissionID: "s", text: "Redirect", mode: .steer)
        #expect(await session.submit(steer, features: .midTurnSteering) == .uncertain)
        #expect(pane.sent == ["\u{1B}[200~Redirect\u{1B}[201~"])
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
        statuses.set([status(.idle), status(.idle), status(.busy)])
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
        #expect(await session.submit(submission("\u{7}\t", id: "no-text"), features: []) == .rejected(.unavailable))
        #expect(pane.sent.isEmpty)
    }

    @Test func controlCharactersAreStrippedFromThePaste() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let statuses = Replay<ClaudeSessionStatus?>([status(.idle)])
        let session = try await started(pane: pane, statuses: statuses)
        statuses.set([status(.idle), status(.idle), status(.idle), status(.busy)])
        _ = await session.submit(submission("a\u{1B}[201~b\u{07}c\nd\te"), features: [])
        #expect(pane.sent.first == "\u{1B}[200~a[201~bc\nd\te\u{1B}[201~")
    }

    @Test func aConfirmedUncertainSendReportsTheEmptiedBox() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let session = try await started(pane: pane, statuses: Replay([status(.idle)]))
        pane.screens.set([try screen("empty-placeholder"), try boxed("hello")])
        #expect(await session.submit(submission("hello"), features: .terminalDraft) == .uncertain)
        #expect(pane.sent.last == "\r")

        // Claude records the prompt late: Return submitted the box, so it is empty.
        try append(#"{"type":"user","uuid":"u-8","message":{"role":"user","content":"hello"}}"#)
        await session.tick()
        #expect(await session.snapshot.items.last?.submissionID == "sub-1")
        #expect(await session.snapshot.terminalDraft == "")
    }

    @Test func aSubmitThatNeverStartsIsUncertain() async throws {
        let pane = FakePane([try screen("empty-placeholder")])
        let session = try await started(pane: pane, statuses: Replay([status(.idle)]))
        pane.screens.set([try screen("empty-placeholder"), try boxed("hello")])
        #expect(await session.submit(submission("hello"), features: []) == .uncertain)
        #expect(pane.sent.count == 2)
        #expect(await session.snapshot.turnState == .idle)
    }
}
