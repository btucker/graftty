import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

private func request(
    id: String = "req-1", secret: String = "s3cret", session: String = "session-1", pid: Int32 = 4242
) -> ChatPermissionRequest {
    ChatPermissionRequest(
        requestID: id, secret: secret, sessionID: session, paneSessionName: "graftty-abc",
        toolName: "Bash", toolInput: ["command": "touch made.txt"], hookPID: pid
    )
}

/// Tracks which hook processes are alive.
private final class Liveness: @unchecked Sendable {
    private let lock = NSLock()
    private var dead: Set<Int32> = []
    func kill(_ pid: Int32) { lock.withLock { _ = dead.insert(pid) } }
    func isAlive(_ pid: Int32) -> Bool { lock.withLock { !dead.contains(pid) } }
}

@Suite("ClaudeChatPermissionRegistry")
struct ClaudeChatPermissionRegistryTests {
    private let liveness = Liveness()
    private var registry: ClaudeChatPermissionRegistry {
        let liveness = liveness
        return ClaudeChatPermissionRegistry(isAlive: { liveness.isAlive($0) })
    }

    @Test("@spec AGENT-6.225: When a Claude permission request is registered, the host shall release a Chat decision only to a poll carrying the same secret.")
    func decisionsReleaseOnlyToTheSecret() async {
        let registry = registry
        #expect(await registry.register(request()) == .pending)
        #expect(await registry.poll(requestID: "req-1", secret: "s3cret") == .pending)
        #expect(await registry.pending(sessionID: "session-1").map(\.requestID) == ["req-1"])
        #expect(await registry.pending(sessionID: "other").isEmpty)

        #expect(await registry.decide(requestID: "req-1", decision: .accept))
        #expect(await registry.decide(requestID: "req-1", decision: .decline) == false)
        #expect(await registry.pending(sessionID: "session-1").isEmpty)
        #expect(await registry.poll(requestID: "req-1", secret: "guess") == .gone)
        #expect(await registry.poll(requestID: "req-1", secret: "s3cret") == .allow)
        // The decision is collected once.
        #expect(await registry.poll(requestID: "req-1", secret: "s3cret") == .gone)
        #expect(await registry.decide(requestID: "missing", decision: .accept) == false)
    }

    @Test("@spec AGENT-6.253: When Claude registers AskUserQuestion, Chat shall return selected labels and written answers with the original tool input through the requesting hook only.")
    func claudeQuestions() async throws {
        let input = FakeCodexServer.object("""
        {"questions":[{"question":"Which?","header":"Pick","multiSelect":true,
        "options":[{"label":"A"},{"label":"B"}]},{"question":"Why?"}],"metadata":{"source":"example"}}
        """)
        let payload: [String: Any] = ["session_id": "session-1", "tool_name": "AskUserQuestion", "tool_input": input]
        let registration = try #require(ClaudeChatPermissionHook.request(payload: payload, paneSessionName: "pane", hookPID: 9))
        let registry = registry
        #expect(await registry.register(registration) == .pending)
        let request = ClaudeChatSession.request(for: registration)
        #expect(request.questions?.first?.multiSelect == true)
        #expect(!request.allows(.accept))
        #expect(await registry.decide(requestID: request.id, decision: .accept) == false)
        #expect(await registry.decide(requestID: request.id, decision: .answers(["Which?": ["A", "B"], "Why?": ["Both work"]])))
        #expect(await registry.poll(requestID: request.id, secret: "wrong") == .gone)
        let state = await registry.poll(requestID: request.id, secret: registration.secret)
        let output = try #require(ClaudeChatPermissionHook.output(for: state, toolInput: input))
        let hook = try #require(FakeCodexServer.object(output)["hookSpecificOutput"] as? [String: Any])
        let decision = try #require(hook["decision"] as? [String: Any])
        #expect(decision["behavior"] as? String == "allow")
        let updated = try #require(decision["updatedInput"] as? [String: Any])
        #expect(updated["answers"] as? [String: String] == ["Which?": "A, B", "Why?": "Both work"])
        #expect(updated["questions"] as? NSArray == input["questions"] as? NSArray)
        #expect(updated["metadata"] as? [String: String] == ["source": "example"])
    }

    @Test func decisionsMapToAllowOrDeny() async {
        let registry = registry
        for (index, (decision, state)) in [
            (AgentChatDecision.accept, ChatPermissionState.allow),
            (.acceptForSession, .allow),
            (.decline, .deny(message: "Declined from Graftty Chat.")),
            (.cancel, .deny(message: "Declined from Graftty Chat.")),
        ].enumerated() {
            let id = "req-\(index)"
            _ = await registry.register(request(id: id))
            #expect(await registry.decide(requestID: id, decision: decision))
            #expect(await registry.poll(requestID: id, secret: "s3cret") == state)
        }
    }

    @Test func aSecondRegistrationCannotTakeOverARequest() async {
        let registry = registry
        _ = await registry.register(request())
        #expect(await registry.register(request(secret: "other")) == .gone)
        #expect(await registry.poll(requestID: "req-1", secret: "s3cret") == .pending)
    }

    @Test("@spec AGENT-6.227: When the terminal answers first and the hook is cancelled, the host shall drop the request.")
    func withdrawnAndOrphanedRequestsAreDropped() async {
        let registry = registry
        _ = await registry.register(request(id: "a", pid: 10))
        _ = await registry.register(request(id: "b", pid: 11))

        await registry.withdraw(requestID: "a", secret: "wrong")
        #expect(await registry.pending(sessionID: "session-1").count == 2)
        await registry.withdraw(requestID: "a", secret: "s3cret")
        #expect(await registry.pending(sessionID: "session-1").map(\.requestID) == ["b"])
        #expect(await registry.poll(requestID: "a", secret: "s3cret") == .gone)
        #expect(await registry.decide(requestID: "a", decision: .accept) == false)

        // A hook killed without withdrawing is pruned by its pid.
        liveness.kill(11)
        #expect(await registry.pending(sessionID: "session-1").isEmpty)
        #expect(await registry.decide(requestID: "b", decision: .accept) == false)
    }

    @MainActor @Test func theControlCoreRoutesToTheRegistryOrAnswersUnsupported() async {
        let registry = registry
        let register = NotificationMessage.chatPermissionRegister(request())
        #expect(await ControlRequestCore.chatPermission(register, registry: nil) == .chatPermission(.unsupported))
        #expect(await ControlRequestCore.chatPermission(register, registry: registry) == .chatPermission(.pending))
        let poll = NotificationMessage.chatPermissionPoll(requestID: "req-1", secret: "s3cret")
        #expect(await ControlRequestCore.chatPermission(poll, registry: registry) == .chatPermission(.pending))
        let withdraw = NotificationMessage.chatPermissionWithdraw(requestID: "req-1", secret: "s3cret")
        _ = await ControlRequestCore.chatPermission(withdraw, registry: registry)
        #expect(await ControlRequestCore.chatPermission(poll, registry: registry) == .chatPermission(.gone))
    }

    @Test func wireMessagesRoundTrip() throws {
        let messages: [NotificationMessage] = [
            .chatPermissionRegister(request()),
            .chatPermissionPoll(requestID: "req-1", secret: "s3cret"),
            .chatPermissionWithdraw(requestID: "req-1", secret: "s3cret"),
        ]
        for message in messages {
            let decoded = try JSONDecoder().decode(NotificationMessage.self, from: JSONEncoder().encode(message))
            #expect(decoded == message)
        }
        for state in [ChatPermissionState.unsupported, .pending, .allow, .deny(message: "no"), .answers(["Color?": "Gold"]), .gone] {
            let response = ResponseMessage.chatPermission(state)
            #expect(try JSONDecoder().decode(ResponseMessage.self, from: JSONEncoder().encode(response)) == response)
        }
    }
}

/// Stands in for the control socket.
private final class FakeSocket: @unchecked Sendable {
    var sent: [NotificationMessage] = []
    var answer: (NotificationMessage) throws -> ResponseMessage

    init(_ answer: @escaping (NotificationMessage) throws -> ResponseMessage) { self.answer = answer }

    func send(_ message: NotificationMessage) throws -> ResponseMessage {
        sent.append(message)
        return try answer(message)
    }

    var polls: Int { sent.filter { if case .chatPermissionPoll = $0 { true } else { false } }.count }
    var withdrew: Bool { sent.contains { if case .chatPermissionWithdraw = $0 { true } else { false } } }
}

@Suite("ClaudeChatPermissionHook")
struct ClaudeChatPermissionHookTests {
    private let environment = ["GRAFTTY_SOCK": "/tmp/graftty.sock"]
    private let payload: [String: Any] = [
        "session_id": "session-1", "tool_name": "Bash",
        "tool_input": ["command": String(repeating: "y", count: 5_000), "timeout": 30],
    ]

    private func hook(_ socket: FakeSocket, clock: (() -> Date)? = nil, parent: (() -> Int32)? = nil,
                      status: (() -> ClaudeSessionStatus.Status?)? = nil) -> ClaudeChatPermissionHook {
        ClaudeChatPermissionHook(
            send: socket.send, sleep: { _ in }, now: clock ?? Date.init, parentPID: parent ?? { 77 },
            sessionStatus: { _ in (status ?? { .unknown })() }
        )
    }

    private func run(_ socket: FakeSocket, payload: [String: Any]? = nil, environment: [String: String]? = nil,
                     clock: (() -> Date)? = nil, parent: (() -> Int32)? = nil) -> String? {
        hook(socket, clock: clock, parent: parent).run(
            payload: payload ?? self.payload, environment: environment ?? self.environment,
            paneSessionName: "graftty-abc", hookPID: 9
        )
    }

    private func object(_ text: String?) -> NSDictionary? {
        text.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? NSDictionary }
    }

    @Test("@spec AGENT-6.226: When the Chat permission hook runs on a host without Chat, or with hooks disabled, the hook shall exit 0 at once with no output.")
    func unsupportedHostsAndDisabledHooksAreSilent() {
        let unsupported = FakeSocket { _ in .chatPermission(.unsupported) }
        #expect(run(unsupported) == nil)
        #expect(unsupported.sent.count == 1)

        let older = FakeSocket { _ in .error("unknown message type") }
        #expect(run(older) == nil)
        #expect(older.sent.count == 1)

        let unused = FakeSocket { _ in .chatPermission(.pending) }
        #expect(run(unused, environment: ["GRAFTTY_SOCK": "/s", "GRAFTTY_DISABLE_AGENT_HOOKS": "1"]) == nil)
        #expect(run(unused, environment: [:]) == nil)
        #expect(unused.sent.isEmpty)
    }

    @Test func registersTheToolCallWithAFreshSecret() throws {
        let socket = FakeSocket { _ in .chatPermission(.gone) }
        _ = run(socket)
        guard case .chatPermissionRegister(let request) = try #require(socket.sent.first) else {
            Issue.record("expected a registration")
            return
        }
        #expect(request.sessionID == "session-1")
        #expect(request.toolName == "Bash")
        #expect(request.paneSessionName == "graftty-abc")
        #expect(request.hookPID == 9)
        #expect(request.toolInput["command"]?.count == 4_096)
        #expect(request.toolInput["timeout"] == nil)
        #expect(request.secret.count == 64)
        #expect(!request.requestID.isEmpty)
    }

    @Test func printsTheDecisionTheHostReleases() {
        var polls = 0
        let allow = FakeSocket { message in
            guard case .chatPermissionPoll = message else { return .chatPermission(.pending) }
            polls += 1
            return .chatPermission(polls < 3 ? .pending : .allow)
        }
        #expect(object(run(allow)) == [
            "hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": ["behavior": "allow"]],
        ])
        #expect(allow.polls == 3)

        let deny = FakeSocket { message in
            if case .chatPermissionPoll = message { return .chatPermission(.deny(message: "Declined from Graftty Chat.")) }
            return .chatPermission(.pending)
        }
        #expect(object(run(deny)) == [
            "hookSpecificOutput": [
                "hookEventName": "PermissionRequest",
                "decision": ["behavior": "deny", "message": "Declined from Graftty Chat."],
            ],
        ])

        let taken = FakeSocket { _ in .chatPermission(.gone) }
        #expect(run(taken) == nil)
        #expect(taken.sent.count == 1)
    }

    /// Graftty restarting while Claude's dialog is open: calls fail, then the
    /// new process answers without knowing the request.
    @Test("@spec AGENT-6.352: If Graftty is unreachable or has restarted while a Claude prompt is open in the terminal, then the Chat permission hook shall keep trying to register the prompt, so that Chat can answer it once Graftty is back.", arguments: [true, false])
    func aPromptSurvivesAHostRestart(registersFirst: Bool) async throws {
        struct Down: Error {}
        let input: [String: Any] = ["questions": [["question": "Which?", "options": [["label": "A"], ["label": "B"]]]]]
        let payload: [String: Any] = ["session_id": "session-1", "tool_name": "AskUserQuestion", "tool_input": input]
        var calls = 0
        var ids = Set<String>()
        var registered = false
        let socket = FakeSocket { message in
            calls += 1
            switch message {
            case .chatPermissionRegister(let request):
                ids.insert(request.requestID)
                if calls == 1, registersFirst { return .chatPermission(.pending) }
                if calls < 20 { throw Down() }
                registered = true
                return .chatPermission(.pending)
            case .chatPermissionPoll:
                if calls < 20 { throw Down() }
                return .chatPermission(registered ? .answers(["Which?": "A"]) : .gone)
            default: return .chatPermission(.gone)
            }
        }
        let output = hook(socket, status: { .waiting }).run(
            payload: payload, environment: environment, paneSessionName: nil, hookPID: 9)
        let decision = try #require((object(output)?["hookSpecificOutput"] as? NSDictionary)?["decision"] as? NSDictionary)
        #expect((decision["updatedInput"] as? NSDictionary)?["answers"] as? [String: String] == ["Which?": "A"])
        #expect(ids.count == 1)
        #expect(!socket.withdrew)
    }

    @Test func aRestartedHostThatForgotTheRequestGetsItAgain() {
        var registrations = 0
        let socket = FakeSocket { message in
            if case .chatPermissionRegister = message { registrations += 1; return .chatPermission(.pending) }
            return .chatPermission(registrations < 2 ? .gone : .allow)
        }
        #expect(run(socket) != nil)
        #expect(registrations == 2)
    }

    /// Without a dialog (a headless run, say) Claude waits on the hook alone.
    @Test func anUnreachableHostDoesNotHoldUpAPromptWithNoDialog() {
        struct Down: Error {}
        let start = Date()
        var ticks = 0.0
        let socket = FakeSocket { _ in throw Down() }
        #expect(run(socket, clock: { ticks += 1; return start.addingTimeInterval(ticks) }) == nil)
        #expect(socket.sent.count < 20)
    }

    /// The search for a lost host starts when it is lost, not when the hook did.
    @Test func aHostLostLongAfterThePromptOpenedIsStillLookedFor() {
        struct Down: Error {}
        let start = Date()
        var ticks = 0.0
        var calls = 0
        let socket = FakeSocket { message in
            calls += 1
            if (20...21).contains(calls) { throw Down() }
            guard case .chatPermissionPoll = message else { return .chatPermission(.pending) }
            return .chatPermission(calls < 20 ? .pending : .allow)
        }
        #expect(run(socket, clock: { ticks += 1; return start.addingTimeInterval(ticks) }) != nil)
        #expect(calls == 23)
    }

    @Test func timeoutsAndOrphansWithdrawSilently() {
        let start = Date()
        var ticks = 0.0
        let slow = FakeSocket { _ in .chatPermission(.pending) }
        #expect(run(slow, clock: { ticks += 100; return start.addingTimeInterval(ticks) }) == nil)
        #expect(slow.withdrew)

        // The hook's shell was killed: the hook is reparented and stops.
        var parents: [Int32] = [77, 77, 1]
        let orphan = FakeSocket { _ in .chatPermission(.pending) }
        #expect(run(orphan, parent: { parents.count > 1 ? parents.removeFirst() : parents[0] }) == nil)
        #expect(orphan.withdrew)
        #expect(orphan.polls == 1)

    }

    @Test("@spec AGENT-6.235: When Claude's session leaves its permission dialog, or goes idle, before Chat decides, the Chat permission hook shall withdraw the request and exit with no output.")
    func aDialogAnsweredInTheTerminalEndsTheHook() {
        // Claude 2.1.337 does not cancel the hook when the terminal answers.
        var statuses: [ClaudeSessionStatus.Status?] = [.busy, .waiting, .waiting, .busy]
        let answered = FakeSocket { _ in .chatPermission(.pending) }
        let output = hook(answered, status: { statuses.count > 1 ? statuses.removeFirst() : statuses[0] }).run(
            payload: payload, environment: environment, paneSessionName: nil, hookPID: 9)
        #expect(output == nil)
        #expect(answered.withdrew)
        #expect(answered.polls == 3)

        let idle = FakeSocket { _ in .chatPermission(.pending) }
        #expect(hook(idle, status: { .idle }).run(
            payload: payload, environment: environment, paneSessionName: nil, hookPID: 9) == nil)
        #expect(idle.withdrew)
        #expect(idle.polls == 0)

        // A busy session that never showed the dialog, or an unreadable one, keeps waiting on Chat.
        var polls = 0
        let unread = FakeSocket { message in
            guard case .chatPermissionPoll = message else { return .chatPermission(.pending) }
            polls += 1
            return .chatPermission(polls < 4 ? .pending : .allow)
        }
        var mixed: [ClaudeSessionStatus.Status?] = [.busy, nil, .unknown, .busy]
        #expect(hook(unread, status: { mixed.count > 1 ? mixed.removeFirst() : mixed[0] }).run(
            payload: payload, environment: environment, paneSessionName: nil, hookPID: 9) != nil)
        #expect(!unread.withdrew)
    }

    /// The plugin runs the hook from `sh -c '… || graftty …'`, so its parent
    /// is the shell, not Claude: the session is found by its id.
    @Test func theSessionStatusIsFoundByTheSessionID() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-sessions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pid = ProcessInfo.processInfo.processIdentifier
        try Data(#"{"pid":\#(pid),"sessionId":"session-1","status":"idle"}"#.utf8)
            .write(to: directory.appendingPathComponent("\(pid).json"))
        let read = ClaudeChatPermissionHook.sessionStatus(in: directory)
        #expect(read("session-1") == .idle)
        #expect(read("session-2") == nil)

        let idle = FakeSocket { _ in .chatPermission(.pending) }
        var ticks = 0.0
        let start = Date()
        let hook = ClaudeChatPermissionHook(send: idle.send, sleep: { _ in },
                                            now: { ticks += 100; return start.addingTimeInterval(ticks) },
                                            parentPID: { 77 }, sessionStatus: read)
        #expect(hook.run(payload: payload, environment: environment, paneSessionName: nil, hookPID: 9) == nil)
        #expect(idle.withdrew)
        #expect(idle.polls == 0)
    }

    @Test("@spec AGENT-6.236: When Claude requests a plan review or supplies malformed questions, the Chat permission hook shall leave the prompt to the terminal.")
    func malformedQuestionsAndPlansStayInTheTerminal() {
        for tool in ["AskUserQuestion", "ExitPlanMode"] {
            let socket = FakeSocket { _ in .chatPermission(.pending) }
            var payload = payload
            payload["tool_name"] = tool
            #expect(run(socket, payload: payload) == nil)
            #expect(socket.sent.isEmpty)
        }
    }
}
