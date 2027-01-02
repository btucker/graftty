import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("Antigravity's messages")
struct AntigravityConversationDecoderTests {
    // MARK: Every kind has an answer

    /// The names in the protocol of Antigravity 1.6.7.
    private static let stepTypes: Set<String> = [
        "UNSPECIFIED", "DUMMY", "FINISH", "MQUERY", "CODE_ACTION", "GIT_COMMIT", "GREP_SEARCH", "VIEW_CODE_ITEM",
        "ERROR_MESSAGE", "RUN_COMMAND", "FIND", "SUGGESTED_RESPONSES", "COMMAND_STATUS", "READ_URL_CONTENT",
        "VIEW_CONTENT_CHUNK", "SEARCH_WEB", "MCP_TOOL", "CLIPBOARD", "VIEW_FILE_OUTLINE", "LIST_RESOURCES", "READ_RESOURCE",
        "LINT_DIFF", "RUN_EXTENSION_CODE", "TRAJECTORY_SEARCH", "READ_TERMINAL", "CODE_SEARCH", "NOTIFY_USER",
        "CODE_ACKNOWLEDGEMENT", "INTERNAL_SEARCH", "GENERATE_IMAGE", "CONVERSATION_HISTORY", "KNOWLEDGE_ARTIFACTS",
        "SEND_COMMAND_INPUT", "SYSTEM_MESSAGE", "WAIT", "KI_INSERTION", "INVOKE_SUBAGENT", "GENERIC", "RPC_ACTION",
        "ASK_QUESTION", "DIRECTORY_RULES", "TOOL_SEARCH", "USER_INPUT", "PLANNER_RESPONSE", "VIEW_FILE", "LIST_DIRECTORY",
        "CHECKPOINT", "CONFIG", "FILE_CHANGE", "DELETE_DIRECTORY", "MOVE", "EPHEMERAL_MESSAGE", "COMPILE_APPLET",
        "INSTALL_APPLET_DEPENDENCIES", "INSTALL_APPLET_PACKAGE", "RESTART_DEV_SERVER", "SHELL_EXEC", "LINT_APPLET",
        "WRITE_BLOB", "SET_UP_FIREBASE", "DEPLOY_FIREBASE", "SET_UP_CLOUD_SQL", "CLOUD_SQL_UPDATE_SCHEMA",
        "CLOUD_SQL_EXECUTE_SQL", "AGENCY_TOOL_CALL", "CIDER_AGENT_DUMMY", "BUILD_CLEANER", "EDIT_NOTEBOOK", "READ_NOTEBOOK",
        "EXECUTE_NOTEBOOK", "PROPOSE_AI_COMMENTS", "START_CODE_REVIEW", "BLAZE_BUILD_TARGETS", "BLAZE_TEST_TARGETS", "MOMA",
        "RETRIEVE_CONTENT", "CRITIQUE", "FINDINGS", "PLAN_INPUT", "COMPILE", "PROPOSE_CODE", "MEMORY", "RETRIEVE_MEMORY",
        "MANAGER_FEEDBACK", "TOOL_CALL_PROPOSAL", "TOOL_CALL_CHOICE", "TRAJECTORY_CHOICE", "POST_PR_REVIEW",
        "FIND_ALL_REFERENCES", "BRAIN_UPDATE", "OPEN_BROWSER_URL", "PROPOSAL_FEEDBACK", "EXECUTE_BROWSER_JAVASCRIPT",
        "LIST_BROWSER_PAGES", "CAPTURE_BROWSER_SCREENSHOT", "CLICK_BROWSER_PIXEL", "CAPTURE_BROWSER_CONSOLE_LOGS",
        "READ_BROWSER_PAGE", "BROWSER_GET_DOM", "BROWSER_INPUT", "BROWSER_MOVE_MOUSE", "BROWSER_SELECT_OPTION",
        "BROWSER_SCROLL_UP", "BROWSER_SCROLL_DOWN", "BROWSER_CLICK_ELEMENT", "BROWSER_PRESS_KEY", "TASK_BOUNDARY",
        "BROWSER_SUBAGENT", "BROWSER_SCROLL", "KNOWLEDGE_GENERATION", "BROWSER_RESIZE_WINDOW", "BROWSER_DRAG_PIXEL_TO_PIXEL",
        "BROWSER_MOUSE_WHEEL", "BROWSER_MOUSE_UP", "BROWSER_MOUSE_DOWN", "WORKSPACE_API", "BROWSER_LIST_NETWORK_REQUESTS",
        "BROWSER_GET_NETWORK_REQUEST", "BROWSER_REFRESH_PAGE",
    ]

    @Test func everyStepTypeIsListed() {
        #expect(Set(AntigravityConversationProtocol.steps.keys) == Self.stepTypes)
        for case .hidden(let reason) in AntigravityConversationProtocol.steps.values { #expect(!reason.isEmpty) }
    }

    @Test(arguments: ["approval", "plan", "question", "queue", "rejoin", "subagent"])
    func recordedSessionsHaveNothingUnknown(name: String) throws {
        let events = try play(name)
        #expect(!records(events).isEmpty)
        for event in events {
            if case .unknown(let kind) = event { Issue.record("\(kind)") }
            if case .record(let record) = event, case .unknown(let kind) = record.body { Issue.record("\(kind)") }
        }
    }

    @Test("@spec CHAT-9.1: When Antigravity sends a step of a kind this version does not know, the application shall show it as unknown and continue.")
    func unknownKindsShow() {
        var decoder = AntigravityConversationDecoder()
        let odd = decoder.decode(update(steps: [0: user("m1", "Hello"), 1: step("HOLOGRAM")], status: "RUNNING"))
        #expect(records(odd).last?.body == .unknown(kind: "HOLOGRAM"))
        #expect(decoder.decode(Data("not json".utf8)) == [.unknown(kind: "unreadable")])
        let next = decoder.decode(update(steps: [2: says("Still here")]))
        #expect(messages(next).map(\.text) == ["Still here"])
    }

    /// Someone who opens Chat late sees what someone who watched saw.
    @Test(arguments: ["approval", "plan", "question", "queue", "rejoin", "subagent"])
    func aLateClientSeesTheSame(name: String) throws {
        let lines = try sample(name)
        var steps: [Int: JSON] = [:], executors: [String: JSON] = [:], last: JSON = [:]
        for line in lines {
            let update = try object(line)["update"] as? JSON ?? [:], main = update["mainTrajectoryUpdate"] as? JSON ?? [:]
            let page = main["stepsUpdate"] as? JSON ?? [:]
            for (index, step) in zip(page["indices"] as? [Int] ?? [], page["steps"] as? [JSON] ?? []) { steps[index] = step }
            let known = (main["executorMetadatasUpdate"] as? JSON)?["executorMetadatas"] as? [JSON] ?? []
            for executor in known + [update["executorMetadata"] as? JSON].compactMap({ $0 }) {
                if let id = executor["executionId"] as? String { executors[id, default: [:]].merge(executor) { $1 } }
            }
            last.merge(update.filter { ["trajectoryId", "status", "fullyIdle", "contextWindowUsage"].contains($0.key) }) { $1 }
        }
        last["mainTrajectoryUpdate"] = [
            "stepsUpdate": ["indices": steps.keys.sorted(), "steps": steps.sorted { $0.key < $1.key }.map(\.value), "totalLength": steps.count] as JSON,
            "executorMetadatasUpdate": ["executorMetadatas": Array(executors.values)],
        ] as JSON
        let late = try JSONSerialization.data(withJSONObject: ["update": last])
        #expect(!whatStays(decode([late])).isEmpty)
        #expect(whatStays(decode([late])) == whatStays(decode(lines)))
    }

    /// Antigravity keeps the answer to a request, but not the change that it asked about, nor that a command never got an answer.
    /// A message that left the queue unread is for the connection to remove.
    private func whatStays(_ events: [ConversationEvent]) -> [ConversationRecord] {
        latest(events).compactMap { record in
            guard case .ask(let ask) = record.body else { return record.actor == .user && record.turnID == nil ? nil : record }
            guard ask.kind != .approval || ![.interrupted, .withdrawn].contains(ask.state) else { return nil }
            var record = record
            record.body = .ask(.init(kind: ask.kind, state: ask.state, questions: ask.questions, command: ask.command))
            return record
        }
    }

    // MARK: Turns and messages

    @Test("@spec CHAT-9.2: When a turn of Antigravity ends, the application shall show its last message as the final answer, and while the turn runs it shall not.")
    func theLastMessageIsTheAnswerOnceTheTurnEnds() {
        var decoder = AntigravityConversationDecoder()
        _ = decoder.decode(update(steps: [0: user("m1", "Hello"), 1: says("First."), 2: command("ls", "DONE"), 3: says("Second.")], status: "RUNNING"))
        let running = decoder.decode(update(steps: [3: says("Second one.")]))
        #expect(messages(running).map(\.finalAnswer) == [nil])
        let ended = decoder.decode(update(status: "IDLE", ended: "NO_TOOL_CALL"))
        #expect(messages(ended) == [.init(text: "Second one.", finalAnswer: .position)])
        #expect(turns(ended) == [.ended(.completed)])
        #expect(decoder.currentTurnID == nil)
    }

    @Test func aTurnThatEndsWithAStepHasNoAnswer() {
        var decoder = AntigravityConversationDecoder()
        _ = decoder.decode(update(steps: [0: user("m1", "Hello"), 1: says("First."), 2: command("ls", "DONE")], status: "RUNNING"))
        let ended = decoder.decode(update(status: "IDLE", ended: "NO_TOOL_CALL"))
        #expect(turns(ended) == [.ended(.completed)])
        #expect(messages(ended).isEmpty)
    }

    @Test func aGrowingMessageSendsOnlyWhatIsNew() {
        var decoder = AntigravityConversationDecoder()
        _ = decoder.decode(update(steps: [0: user("m1", "Hello")], status: "RUNNING"))
        #expect(messages(decoder.decode(update(steps: [1: says("One", "GENERATING")]))) == [.init(text: "One", isComplete: false)])
        #expect(decoder.decode(update(steps: [1: says("One, two", "GENERATING")])) == [.textDelta(id: "t:1", delta: ", two")])
        #expect(messages(decoder.decode(update(steps: [1: says("Two", "GENERATING")]))) == [.init(text: "Two", isComplete: false)])
        #expect(messages(decoder.decode(update(steps: [1: says("Two.")]))) == [.init(text: "Two.")])
        #expect(decoder.decode(update(steps: [1: says("Two.")])) == [])
    }

    @Test("@spec CHAT-9.3: The application shall not show how Antigravity thinks.")
    func thinkingIsHidden() {
        var decoder = AntigravityConversationDecoder()
        var thinks = step("PLANNER_RESPONSE", "GENERATING")
        thinks["plannerResponse"] = ["thinking": "Hmm."]
        #expect(records(decoder.decode(update(steps: [0: user("m1", "Hello"), 1: thinks], status: "RUNNING"))).map(\.id) == ["m1", "run-1-started"])
    }

    @Test func aStopEndsTheTurnAsStopped() throws {
        let events = try play("approval")
        #expect(turns(events).filter { $0 != .started } == [.ended(.completed), .ended(.completed), .ended(.stopped), .ended(.stopped)])
    }

    /// The end of a turn and its reason can come in either order.
    @Test func aLateReasonCorrectsTheEnd() {
        var decoder = AntigravityConversationDecoder()
        _ = decoder.decode(update(steps: [0: user("m1", "Hello"), 1: says("One")], status: "RUNNING"))
        #expect(turns(decoder.decode(update(status: "IDLE"))) == [.ended(.completed)])
        #expect(turns(decoder.decode(update(ended: "USER_CANCELED"))) == [.ended(.stopped)])
        #expect(turns(decoder.decode(update(ended: "USER_CANCELED"))) == [])
    }

    @Test("@spec CHAT-9.4: When Antigravity reports that a usage limit ended a turn, the application shall show the turn as failed because of the usage limit.")
    func aLimitFailsTheTurn() {
        var decoder = AntigravityConversationDecoder()
        var failure = step("ERROR_MESSAGE")
        failure["errorMessage"] = ["error": ["userErrorMessage": "You reached your limit.", "reason": "CORTEX_ERROR_REASON_QUOTA_EXHAUSTED"]]
        let events = decoder.decode(update(steps: [0: user("m1", "Hello"), 1: failure], status: "IDLE", ended: "ERROR"))
        #expect(turns(events).last == .ended(.failed("You reached your limit.")))
        #expect(records(events).last?.failureCause == .usageLimit(resetsAt: nil))
    }

    /// Antigravity tries again by itself, and says so only to its model.
    @Test func retriesAreHidden() throws {
        let events = try play("rejoin")
        #expect(!records(events).contains { if case .notice = $0.body { true } else { false } })
        #expect(turns(events).last == .ended(.completed))
        #expect(latest(events).filter { if case .message(let message) = $0.body { message.text.hasPrefix("one\ntwo") } else { false } }.count == 1)
    }

    @Test func aFailedMessageStaysUntilAntigravityTriesAgain() {
        var decoder = AntigravityConversationDecoder()
        var events = decoder.decode(update(steps: [0: user("m1", "Count"), 1: says("One, tw", "ERROR"), 2: step("ERROR_MESSAGE")], status: "RUNNING"))
        func words() -> [String] { messages(latest(events).map { .record($0) }).map(\.text) }
        #expect(words() == ["Count", "One, tw"])
        events += decoder.decode(update(steps: [3: says("One", "GENERATING")]))
        events += decoder.decode(update(steps: [1: says("One, tw", "ERROR"), 3: says("One, two")], status: "IDLE", ended: "NO_TOOL_CALL"))
        #expect(words() == ["Count", "One, two"])
    }

    @Test("@spec CHAT-9.5: If a step of Antigravity does not name its turn, then the application shall put it in the turn of the step before it, and a message of the user shall start a turn.")
    func stepsWithoutATurnFollowTheMessageBefore() {
        var decoder = AntigravityConversationDecoder()
        let steps = [0: user("m1", "One"), 1: says("First."), 2: user("m2", "Two"), 3: says("Second.")].mapValues { step in
            var step = step
            step["metadata"] = nil
            return step
        }
        let shown = records(decoder.decode(update(steps: steps, status: "IDLE")))
        #expect(latest(shown.map { .record($0) }).compactMap { if case .message = $0.body { $0.turnID } else { nil } } == ["t:0", "t:0", "t:2", "t:2"])
        #expect(turns(shown.map { .record($0) }) == [.started, .ended(.completed), .started, .ended(.completed)])
    }

    @Test func messagesAreSeenByTheirIDs() throws {
        let events = try play("queue")
        let sent = latest(events).filter { $0.actor == .user }
        #expect(Set(sent.map(\.id)) == [Self.id(4), "tw", "dup", Self.id(2) + ":5", Self.id(9), "img2"])
        #expect(sent.allSatisfy { if case .message(let message) = $0.body { message.delivery == .seen && $0.turnID != nil } else { false } })
        guard case .message(let image)? = sent.last?.body else {
            Issue.record("no image")
            return
        }
        #expect(image.attachments == ["Image"])
    }

    @Test func messagesOfOtherAgentsNameThem() {
        var decoder = AntigravityConversationDecoder()
        let note = "<graftty-peer-message agent=\"/work/fix-login#codex-0123456789ab\" id=\"1\">\nReady.\n</graftty-peer-message>"
        let events = decoder.decode(update(steps: [0: system("agent_message", sender: "graftty", note)], status: "RUNNING"))
        var deriver = ConversationDeriver()
        _ = deriver.apply(events)
        #expect(deriver.view.requests.first?.origin == .peer(name: "fix-login"))
    }

    @Test("@spec CHAT-9.6: While a message waits in the queue of Antigravity, the application shall show it as queued, also when Graftty did not send it.")
    func waitingMessagesShowAsQueued() throws {
        var decoder = AntigravityConversationDecoder()
        let lines = try sample("question")
        let waits = try #require(lines.firstIndex { String(decoding: $0, as: UTF8.self).contains("stepPayload") })
        let events = lines[...waits].flatMap { decoder.decode($0) }
        #expect(messages(events).last == .init(text: "Say AFTER.", submissionID: "m2", delivery: .queued, startsNextTurn: true))
        #expect(records(events).last?.turnID == nil)
        #expect(decoder.queue.map(\.id) == ["m2"])
        #expect(!decoder.hasRead("m2"))
        for line in lines[(waits + 1)...] { _ = decoder.decode(line) }
        #expect(decoder.queue.isEmpty)
        #expect(decoder.hasRead("m2"))
    }

    @Test(arguments: [false, true])
    func aReplyShowsUnderTheMessageThatStartedItsTurn(isFromChat: Bool) throws {
        let waits = try #require(try sample("question").map(object).compactMap { ($0["update"] as? JSON)?["pendingAgentMessagesUpdate"] as? JSON }
            .first { $0["pendingAgentMessages"] != nil })
        var decoder = AntigravityConversationDecoder()
        var events = decoder.decode(update(steps: [0: user("m1", "Go")], status: "RUNNING"))
        events += decoder.decode(try JSONSerialization.data(withJSONObject: ["update": ["trajectoryId": "t", "pendingAgentMessagesUpdate": waits] as JSON]))
        events += decoder.decode(update(status: "IDLE", ended: "USER_CANCELED"))
        if isFromChat { events.append(.record(ConversationUserMessage(id: "m3", input: [["type": "text", "text": "Hello"]]).record(.sent))) }
        events += decoder.decode(update(steps: [1: user("m3", "Hello", turn: "run-2")], status: "RUNNING"))
        events += decoder.decode(update(steps: [2: step("PLANNER_RESPONSE", turn: "run-2").merging(["plannerResponse": ["response": "Hi."]]) { $1 }]))
        let requests = view(events).requests
        #expect(requests.first { $0.id == "m2" }?.state == .waitingToStart)
        #expect(requests.first { $0.rows.contains { $0.id == "t:2" } }?.id == "m3")
    }

    /// The first message was sent while the earlier turn ran, and nobody read it before that turn was stopped.
    @Test func aMessageReadTogetherWithAnEarlierOneIsNotLeftWaiting() {
        var decoder = AntigravityConversationDecoder()
        func sent(_ id: String) -> ConversationEvent { .record(ConversationUserMessage(id: id, input: [["type": "text", "text": id]]).record(.sent)) }
        var events = decoder.decode(update(steps: [0: user("m1", "Go")], status: "RUNNING")) + [sent("unread")]
        events += decoder.decode(update(status: "IDLE", ended: "USER_CANCELED")) + [sent("m3")]
        events += decoder.decode(update(steps: [1: user("unread", "unread", turn: "run-2"), 2: user("m3", "m3", turn: "run-2")], status: "RUNNING"))
        events += decoder.decode(update(steps: [3: step("PLANNER_RESPONSE", turn: "run-2").merging(["plannerResponse": ["response": "Hi."]]) { $1 }]))
        #expect(view(events).requests.first { $0.rows.contains { $0.id == "t:3" } }?.id == "m3")
    }

    // MARK: Steps

    @Test func aDeclinedCommandStops() throws {
        let events = try play("approval")
        let steps = latest(events).compactMap { if case .step(let step) = $0.body { step } else { nil } }
        #expect(steps.first?.tool == "Command")
        #expect(steps.first?.command == "curl -s -o page.html https://example.com")
        #expect(steps.first?.state == .stopped)
        #expect(steps.first { $0.tool == "Edit" }?.state == .stopped)
        #expect(steps.first { $0.tool == "Edit" }?.paths == ["/work/notes.txt"])
    }

    @Test func aFailedCommandKeepsItsOutput() {
        var decoder = AntigravityConversationDecoder()
        var fails = command("make", "DONE")
        fails["runCommand"] = ["commandLine": "make", "cwd": "/work", "exitCode": 2, "combinedOutput": ["full": "No rule.\n"]] as JSON
        let events = decoder.decode(update(steps: [0: user("m1", "Build"), 1: fails], status: "RUNNING"))
        #expect(records(events).last?.body == .step(.init(tool: "Command", command: "make", folder: "/work", exitStatus: 2, outputBytes: 9,
                                                          outputTail: "No rule.\n", state: .failed)))
    }

    @Test("@spec CHAT-9.7: When Antigravity changes its checklist, the application shall show one checklist for the turn with what is done, in progress, failed and open.")
    func theChecklistIsOneStep() throws {
        let events = try play("approval")
        let lists = latest(events).compactMap { record -> ConversationStep? in
            if case .step(let step) = record.body, step.tool == "Checklist" { step } else { nil }
        }
        #expect(lists.map(\.summary) == ["Checklist: 1 of 2 done"])
        #expect(lists.map(\.outputTail) == ["! edit\n✓ report"])
        #expect(records(events).filter { $0.id.hasSuffix("-checklist") }.contains {
            if case .step(let step) = $0.body { step.outputTail == "→ edit\n· report" } else { false }
        })
    }

    @Test func aBackgroundCommandIsATask() throws {
        let events = try play("plan")
        let tasks = records(events).compactMap { if case .task(let task) = $0.body { task } else { nil } }
        #expect(tasks.contains(.init(name: "Background sleep command", isRunning: true, canStop: true)))
        #expect(tasks.contains(.init(name: "Background sleep command", isRunning: false, exitStatus: 0)))
        #expect(tasks.contains(.init(name: "Math Researcher", isRunning: true)))
        #expect(tasks.contains(.init(name: "Math Researcher", isRunning: false)))
        #expect(view(events).requests.allSatisfy { $0.tasks.isEmpty })
    }

    @Test("@spec CHAT-9.8: When the end of a background command makes Antigravity continue, the application shall show the new turn as caused by that command.")
    func aFinishedCommandCausesTheNextTurn() throws {
        let events = try play("plan")
        let started = records(events).filter { $0.body == .turn(.started) }
        let task = try #require(records(events).first { if case .task(let task) = $0.body { task.canStop } else { false } })
        #expect(started.last?.causeID == task.id)
        #expect(started.last?.actor == .graftty)
        #expect(started.dropLast().allSatisfy { $0.causeID == nil && $0.actor == .agent })
    }

    @Test func aBackgroundCommandCanBeStopped() throws {
        var decoder = AntigravityConversationDecoder()
        var running: [String: Int] = [:]
        for line in try sample("question") {
            for record in records(decoder.decode(line)) {
                if case .task(let task) = record.body, task.isRunning { running[record.id] = decoder.work(record.id) }
            }
        }
        #expect(Array(running.values) == [10])
        #expect(running.keys.allSatisfy { decoder.work($0) == nil })
    }

    // MARK: Requests

    @Test("@spec CHAT-9.9: When Antigravity asks before it runs a command, the application shall show the command and the exact rule that allowing it for this session adds.")
    func aCommandAsksFirst() throws {
        let asks = try asks("approval").filter { $0.command != nil }
        #expect(asks.first == .init(kind: .approval, why: "Download example.com page", command: "curl -s -o page.html https://example.com",
                                    sessionRule: "curl -s -o page.html https://example.com"))
        #expect(asks.first { $0.state != .open }?.state == .answered(summary: "Denied"))
    }

    @Test func aCommandSaysWhereItRunsAndThatItHasNoSandbox() {
        var decoder = AntigravityConversationDecoder()
        let risky = waiting("command", "make", args: ["CommandLine": "make", "Cwd": "/other", "BypassSandbox": "true"])
        let events = decoder.decode(update(steps: [0: user("m1", "Go"), 1: risky, 2: waiting("command", "ls", args: ["CommandLine": "ls", "BypassSandbox": "false"])], status: "RUNNING"))
        #expect(asks(events).map(\.folder) == ["/other", nil])
        #expect(asks(events).map(\.why) == ["Do it\nThis runs outside the sandbox.", "Do it"])
        #expect(records(events).compactMap { if case .step(let step) = $0.body { step.folder } else { nil } } == ["/other"])
    }

    @Test("@spec CHAT-9.34: If the rule that Antigravity names is not the whole command, then the application shall show the command that runs and the rule apart, and if it can not tell what runs, then the application shall offer the terminal.")
    func aCommandIsShownWhole() {
        func ask(_ args: JSON, _ fields: JSON = [:]) -> ConversationAsk? {
            var decoder = AntigravityConversationDecoder()
            let step = waiting("command", "git status", args: args).merging(fields) { $1 }
            return asks(decoder.decode(update(steps: [0: user("m1", "Go"), 1: step], status: "RUNNING"))).first
        }
        let whole = "git status && rm -rf build"
        #expect(ask(["CommandLine": whole]) == .init(kind: .approval, why: "Do it", command: whole, sessionRule: "git status"))
        #expect(ask([:], ["runCommand": ["commandLine": whole]])?.command == whole)
        #expect(ask(["CommandLine": "make", "Env": "CC=other", "WaitMsBeforeAsync": "500"])?.why == "Do it\nEnv: CC=other")
        for unclear in [ask([:]), ask(["CommandLine": " "]), ask(["CommandLine": 7]), ask(["CommandLine": "ls"], ["runCommand": ["commandLine": whole]])] {
            #expect(unclear?.answerableInChat == false)
            #expect(unclear?.command == nil)
            #expect(unclear?.why == "Do it\ncommand: git status")
        }
    }

    @Test func aCommandSaysWhatElseMatters() {
        func ask(_ args: JSON, action: String = "command", _ fields: JSON = [:]) -> ConversationAsk? {
            var decoder = AntigravityConversationDecoder()
            return asks(decoder.decode(update(steps: [0: user("m1", "Go"), 1: waiting(action, "ls", args: args).merging(fields) { $1 }], status: "RUNNING"))).first
        }
        #expect(ask(["CommandLine": "ls", "BypassSandbox": "True"])?.why == "Do it\nThis runs outside the sandbox.")
        #expect(ask(["CommandLine": "ls", "BypassSandbox": "maybe", "Cwd": 7])?.why == "Do it\nBypassSandbox: maybe\nCwd: 7")
        #expect(ask(["CommandLine": "ls", "IsDaemon": true, "BypassSandbox": false])?.why == "Do it\nThis keeps running in the background.")
        let other = ask([:], action: "unsandboxed", ["runCommand": ["commandLine": "ls && make"]])
        #expect(other?.command == "ls && make")
        #expect(other?.sessionRule == "unsandboxed: ls")
        #expect(other?.why == "Do it\nunsandboxed: ls")
        let unclear = ask(["CommandLine": "ls"], action: "unsandboxed", ["runCommand": ["commandLine": "ls && make"]])
        #expect(unclear?.answerableInChat == false)
        #expect(unclear?.why == "Do it\nunsandboxed: ls")
    }

    @Test func aRequestWithoutATimeIsForTheTerminal() {
        var decoder = AntigravityConversationDecoder()
        let step = waiting("command", "ls", args: ["CommandLine": "ls"]).merging(["metadata": ["executionId": "run-1"]]) { $1 }
        #expect(asks(decoder.decode(update(steps: [0: user("m1", "Go"), 1: step], status: "RUNNING"))).map(\.answerableInChat) == [false])
        guard case .step(_, let ask)? = decoder.request("t:1-ask") else {
            Issue.record("no request")
            return
        }
        #expect(throws: AntigravityConversationAsk.Refusal.self) { try ask.answer(.accept, note: nil) }
    }

    @Test("@spec CHAT-9.10: When Antigravity asks before it changes a file, the application shall show the change, and if it can not show the whole change, then the application shall offer the terminal.")
    func aFileChangeShowsItsDiff() throws {
        let ask = try #require(asks("approval").first { $0.diff != nil })
        #expect(ask.sessionRule == "Changes to /work/notes.txt")
        #expect(ask.diff?.contains("-alpha\n+ALPHA") == true)
        #expect(ask.diff?.hasPrefix("--- a/work/notes.txt\n+++ b/work/notes.txt\n") == true)
        #expect(ask.answerableInChat)

        var decoder = AntigravityConversationDecoder()
        let odd = waiting("write_file", "/work/a.txt", args: ["Path": "/work/a.txt", "Patch": "?"])
        let unclear = decoder.decode(update(steps: [0: user("m1", "Go"), 1: odd], status: "RUNNING"))
        #expect(asks(unclear).map(\.answerableInChat) == [false])
    }

    @Test func aNewFileShowsAllItsText() {
        var decoder = AntigravityConversationDecoder()
        func ask(_ index: Int, _ args: JSON) -> ConversationAsk? {
            asks(decoder.decode(update(steps: [index: waiting("write_file", "/work/a.txt", args: args)], status: "RUNNING"))).first
        }
        let new = ask(1, ["Path": "/work/a.txt", "Content": "One\nTwo\n"]), replaced = ask(2, ["Path": "/work/a.txt", "Content": "One\n", "Overwrite": true])
        #expect(new?.diff?.hasPrefix("--- /dev/null\n+++ b/work/a.txt\n") == true)
        #expect(new?.diff?.contains("+One\n+Two") == true)
        #expect(new?.why == "Do it")
        #expect(replaced?.why == "Do it\nThis replaces the whole file.")
    }

    @Test func pathsAreRelativeToTheFolder() throws {
        var decoder = AntigravityConversationDecoder()
        var first = try object(update(steps: [0: user("m1", "Go"), 1: waiting("write_file", "/work/a.txt", args: ["Path": "/work/a.txt", "Content": "One"])], status: "RUNNING"))
        var body = first["update"] as? JSON ?? [:]
        body["executorMetadata"] = ["executionId": "run-1", "cascadeConfig": ["dynamicWorkspaceUris": ["file:///work"]]] as JSON
        first["update"] = body
        let ask = asks(decoder.decode(try JSONSerialization.data(withJSONObject: first))).first
        #expect(ask?.folder == "/work")
        #expect(ask?.sessionRule == "Changes to a.txt")
    }

    @Test func theFirstRequestShowsItsFolder() throws {
        var decoder = AntigravityConversationDecoder()
        var first = try object(update(steps: [0: user("m1", "Go"), 1: waiting("command", "make", args: ["CommandLine": "make"])], status: "RUNNING"))
        var body = first["update"] as? JSON ?? [:], main = body["mainTrajectoryUpdate"] as? JSON ?? [:]
        main["metadata"] = ["workspaceUris": ["file:///work"]]
        body["mainTrajectoryUpdate"] = main
        first["update"] = body
        #expect(asks(decoder.decode(try JSONSerialization.data(withJSONObject: first))).map(\.folder) == ["/work"])
    }

    @Test func otherPermissionsSayWhatTheyAllow() {
        var decoder = AntigravityConversationDecoder()
        let asked = asks(decoder.decode(update(steps: [0: user("m1", "Go"), 1: waiting("read_url", "example.com", args: [:])], status: "RUNNING")))
        #expect(asked.first?.why == "Do it\nread_url: example.com")
        #expect(asked.first?.sessionRule == "read_url: example.com")
        #expect(asked.first?.answerableInChat == true)
    }

    @Test func otherPermissionsShowWhatTheToolGets() {
        var decoder = AntigravityConversationDecoder()
        let call = waiting("mcp", "tracker/create", args: ["title": "Secret", "labels": ["a", "b"], "toolSummary": "Create", "toolAction": "Creating"])
        let asked = asks(decoder.decode(update(steps: [0: user("m1", "Go"), 1: call], status: "RUNNING")))
        #expect(asked.first?.why == "Do it\nmcp: tracker/create\nlabels: [\"a\",\"b\"]\ntitle: Secret")
        #expect(asked.first?.sessionRule == "mcp: tracker/create")
    }

    @Test func aStepOfAnUnknownKindCanAsk() {
        var decoder = AntigravityConversationDecoder()
        var new = waiting("read_url", "example.com", args: [:])
        new["type"] = "CORTEX_STEP_TYPE_BRAND_NEW"
        let events = decoder.decode(update(steps: [0: user("m1", "Go"), 1: new], status: "RUNNING"))
        #expect(records(events).contains { $0.body == .unknown(kind: "BRAND_NEW") })
        #expect(asks(events).map(\.state) == [.open])
    }

    @Test func answersOfOtherKindsCount() {
        func state(_ response: JSON) -> ConversationAsk.State { AntigravityConversationAsk.state(of: ["trajectoryId": "t", "stepIndex": 1].merging(response) { $1 }) }
        #expect(state(["runCommand": ["confirm": true]]) == .answered(summary: "Answered"))
        #expect(state(["mcp": JSON()]) == .answered(summary: "Answered"))
        #expect(state(["timedOut": true]) == .answered(summary: "Not answered"))
        #expect(state(["askQuestion": ["responses": [["question": "Size?", "skipped": true] as JSON]]]) == .answered(summary: "Not answered"))
    }

    /// Antigravity continues without an answer after a minute.
    @Test func aRequestThatRanOutIsWithdrawn() throws {
        #expect(try asks("subagent").map(\.state) == [.open, .withdrawn])
    }

    @Test func aRequestOfAnUnknownKindIsForTheTerminal() {
        var decoder = AntigravityConversationDecoder()
        var odd = step("DEPLOY_FIREBASE", "WAITING")
        odd["requestedInteraction"] = ["deploy": ["site": "a"]]
        let asked = asks(decoder.decode(update(steps: [0: user("m1", "Go"), 1: odd], status: "RUNNING")))
        #expect(asked.map(\.answerableInChat) == [false])
    }

    @Test func questionsKeepTheirChoices() throws {
        let asks = try asks("question")
        #expect(asks.first?.questions == [
            .init(id: "0", text: "Which colors would you like?", options: ["Red", "Green", "Blue"].map { .init(label: $0) }, multiSelect: true),
            .init(id: "1", text: "Which size would you like?", options: ["Small", "Large"].map { .init(label: $0) }),
        ])
        #expect(asks.last?.state == .answered(summary: "Red, Blue, Medium"))
    }

    @Test("@spec CHAT-9.11: When the user answers or dismisses a question in the terminal of Antigravity while Graftty is not connected, the application shall not show it as open.")
    func aQuestionDismissedInTheTerminalIsNotOpen() throws {
        #expect(try asks("rejoin").map(\.state) == [.answered(summary: "Not answered")])
    }

    @Test func aStopEndsAnOpenQuestion() throws {
        let question = try asks("approval").filter { $0.kind == .question }
        #expect(question.map(\.state) == [.open, .interrupted])
    }

    // MARK: Plans

    @Test("@spec CHAT-9.12: When Antigravity ends its turn with a plan to review, the application shall ask the user about the plan, and the next message of the user shall close that question.")
    func aPlanAsksOnceTheTurnEnds() throws {
        var decoder = AntigravityConversationDecoder { $0.path == "/agent/implementation_plan.md" ? "# Plan" : nil }
        var deriver = ConversationDeriver(), states: [String: [ConversationAsk.State]] = [:], needed = 0
        for line in try sample("plan") {
            let events = decoder.decode(line)
            _ = deriver.apply(events)
            for record in records(events) {
                guard case .ask(let ask) = record.body, ask.kind == .plan else { continue }
                #expect(ask.plan == "# Plan")
                states[record.id, default: []].append(ask.state)
                if ask.state == .open {
                    #expect(decoder.currentTurnID == nil)
                    needed += deriver.view.requests.contains { $0.state == .needsYou } ? 1 : 0
                }
            }
        }
        #expect(states.sorted { $0.key.count == $1.key.count ? $0.key < $1.key : $0.key.count < $1.key.count }.map(\.value) == [
            [.open, .answered(summary: "Use the word delta and not gamma. Change only the plan.")], [.open, .answered(summary: "Approved")],
        ])
        #expect(needed == 2)
    }

    @Test func aPlainMessageWithdrawsAPlan() {
        var decoder = AntigravityConversationDecoder { _ in "# Plan" }
        #expect(asks(decoder.decode(update(steps: [0: user("m1", "Plan it"), 1: plan()], status: "IDLE"))).map(\.state) == [.open])
        let next = decoder.decode(update(steps: [2: user("m2", "Forget it", turn: "run-2")], status: "RUNNING"))
        #expect(asks(next).map(\.state) == [.withdrawn])
    }

    @Test func aLaterPlanWithdrawsTheOneBefore() {
        var decoder = AntigravityConversationDecoder { _ in "# Plan" }
        var events = decoder.decode(update(steps: [0: user("m1", "Go"), 1: plan()], status: "IDLE"))
        var later = plan(), start = step("SYSTEM_MESSAGE", turn: "run-2")
        later["metadata"] = ["executionId": "run-2", "createdAt": "2027-01-01T09:00:00Z"]
        start["systemMessage"] = ["message": "A command ended"]
        events += decoder.decode(update(steps: [2: start, 3: later], status: "RUNNING")) + decoder.decode(update(status: "IDLE"))
        let plans = latest(events).compactMap { if case .ask(let ask) = $0.body { ask.state } else { nil } }
        #expect(plans == [.withdrawn, .open])
        #expect(decoder.request("t:1-plan@2027-01-01T09:00:00Z") == nil)
        #expect(decoder.request("t:3-plan@2027-01-01T09:00:00Z") != nil)
    }

    @Test func aPlanThatCanNotBeReadIsForTheTerminal() {
        var decoder = AntigravityConversationDecoder()
        #expect(asks(decoder.decode(update(steps: [0: user("m1", "Plan it"), 1: plan()], status: "IDLE"))).map(\.answerableInChat) == [false])
    }

    // MARK: Settings

    @Test("@spec CHAT-9.13: While Chat is connected to Antigravity, the application shall show its model, its permission mode and how much of its context is used.")
    func settingsAreReported() throws {
        var decoder = AntigravityConversationDecoder()
        var seen: [ConversationSettings] = []
        for line in try sample("rejoin") { for case .settings(let settings) in decoder.decode(line) { seen.append(settings) } }
        #expect(seen.first?.model == "MODEL_PLACEHOLDER_M532")
        #expect(seen.first?.mode == "default")
        #expect(seen.first?.contextUsed == 22016.0 / 512000)
        #expect(seen.first?.capabilities == ["stop", "stopTask"])
        #expect(seen.allSatisfy { $0.modes.contains { mode in mode.id == "default" } })
        guard case .settings(let named)? = decoder.learn(models: [
            ["label": "Gemini Neon (High)", "modelOrAlias": ["model": "MODEL_PLACEHOLDER_M532"]], ["label": "Nameless"],
        ]).first else {
            Issue.record("no settings")
            return
        }
        #expect(named.models == [.init(id: "MODEL_PLACEHOLDER_M532", label: "Gemini Neon (High)")])
    }

    /// The user went back in the terminal, or opened another conversation there.
    @Test func aConversationThatMovedIsNoticed() {
        var decoder = AntigravityConversationDecoder()
        _ = decoder.decode(update(steps: [0: user("m1", "One"), 1: says("First.")], status: "IDLE"))
        #expect(!decoder.hasMoved)
        var shorter = decoder
        _ = shorter.decode(update(steps: [0: user("m2", "Two")], total: 1))
        #expect(shorter.hasMoved)
        #expect(decoder.decode(update(steps: [0: user("m2", "Two")], trajectory: "other")) == [])
        #expect(decoder.hasMoved)
    }

    // MARK: Helpers

    private typealias JSON = [String: Any]

    private static func id(_ number: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", number) }

    private func object(_ data: Data) throws -> JSON { try #require(JSONSerialization.jsonObject(with: data) as? JSON) }

    private func sample(_ name: String) throws -> [Data] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Samples/agy-1.6.7/\(name).jsonl")
        return try Data(contentsOf: url).split(separator: UInt8(ascii: "\n")).map { Data($0) }
    }

    private func decode(_ lines: [Data]) -> [ConversationEvent] {
        var decoder = AntigravityConversationDecoder()
        return lines.flatMap { decoder.decode($0) }
    }

    private func play(_ name: String) throws -> [ConversationEvent] { decode(try sample(name)) }

    private func records(_ events: [ConversationEvent]) -> [ConversationRecord] {
        events.compactMap { if case .record(let record) = $0 { record } else { nil } }
    }

    private func messages(_ events: [ConversationEvent]) -> [ConversationMessage] {
        records(events).compactMap { if case .message(let message) = $0.body { message } else { nil } }
    }

    private func turns(_ events: [ConversationEvent]) -> [ConversationTurn] {
        records(events).compactMap { if case .turn(let turn) = $0.body { turn } else { nil } }
    }

    private func asks(_ events: [ConversationEvent]) -> [ConversationAsk] {
        records(events).compactMap { if case .ask(let ask) = $0.body { ask } else { nil } }
    }

    private func asks(_ name: String) throws -> [ConversationAsk] { asks(try play(name)) }

    private func view(_ events: [ConversationEvent]) -> ConversationView {
        var deriver = ConversationDeriver()
        _ = deriver.apply(events)
        return deriver.view
    }

    /// The last state of each record, in the order of their IDs.
    private func latest(_ events: [ConversationEvent]) -> [ConversationRecord] {
        var latest: [String: ConversationRecord] = [:], order: [String] = []
        for event in events {
            switch event {
            case .record(let record):
                if latest[record.id] == nil { order.append(record.id) }
                latest[record.id] = record
            case .removed(let id): latest[id] = nil
            case .textDelta(let id, let delta):
                if case .message(var message)? = latest[id]?.body {
                    message.text += delta
                    latest[id]?.body = .message(message)
                }
            default: break
            }
        }
        return order.compactMap { latest.removeValue(forKey: $0) }.sorted { ($0.turnID ?? "", $0.id) < ($1.turnID ?? "", $1.id) }
    }

    private func update(steps: [Int: JSON] = [:], status: String? = nil, ended: String? = nil, total: Int? = nil, trajectory: String = "t") -> Data {
        var update: JSON = ["trajectoryId": trajectory]
        if let status { update["status"] = "CASCADE_RUN_STATUS_" + status }
        if let ended { update["executorMetadata"] = ["executionId": "run-1", "terminationReason": "EXECUTOR_TERMINATION_REASON_" + ended] }
        if !steps.isEmpty {
            let sorted = steps.sorted { $0.key < $1.key }
            update["mainTrajectoryUpdate"] = ["stepsUpdate": ["indices": sorted.map(\.key), "steps": sorted.map(\.value), "totalLength": total ?? 100] as JSON]
        }
        return (try? JSONSerialization.data(withJSONObject: ["update": update])) ?? Data()
    }

    private func step(_ type: String, _ status: String = "DONE", turn: String = "run-1") -> JSON {
        ["type": "CORTEX_STEP_TYPE_" + type, "status": "CORTEX_STEP_STATUS_" + status, "metadata": ["executionId": turn, "createdAt": "2027-01-01T09:00:00Z"]]
    }

    private func user(_ id: String, _ text: String, turn: String = "run-1") -> JSON {
        step("USER_INPUT", turn: turn).merging(["userInput": ["clientMessageId": id, "userResponse": text]]) { $1 }
    }

    private func says(_ text: String, _ status: String = "DONE") -> JSON {
        step("PLANNER_RESPONSE", status).merging(["plannerResponse": ["response": text]]) { $1 }
    }

    private func command(_ line: String, _ status: String) -> JSON {
        step("RUN_COMMAND", status).merging(["runCommand": ["commandLine": line]]) { $1 }
    }

    private func system(_ event: String, sender: String, _ content: String) -> JSON {
        step("SYSTEM_MESSAGE").merging(["systemMessage": [
            "eventType": event, "message": "[Message] timestamp=2027-01-01T09:00:00Z sender=\(sender) priority=MESSAGE_PRIORITY_HIGH content=\(content)",
        ]]) { $1 }
    }

    private func waiting(_ action: String, _ target: String, args: JSON) -> JSON {
        step("GENERIC", "WAITING").merging([
            "generic": ["args": args],
            "requestedInteraction": ["permission": ["resource": ["action": action, "target": target], "actionDescription": "Do it"] as JSON],
        ]) { $1 }
    }

    private func plan() -> JSON {
        step("CODE_ACTION").merging(["codeAction": [
            "isArtifactFile": true, "artifactMetadata": ["requestFeedback": true, "summary": "A plan"] as JSON,
            "actionResult": ["edit": ["absoluteUri": "file:///agent/plan.md"]],
        ] as JSON]) { $1 }
    }
}
