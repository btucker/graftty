import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

/// Fixtures were recorded from a sandbox `agy` session: one typed prompt, two
/// prompts sent with `SendUserCascadeMessage`, and a `curl` that waited for
/// permission in accept-edits mode and was approved over RPC.
enum AntigravityFixtures {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("ChatFixtures/antigravity")
    static let trajectoryID = "6af79105-e233-496a-aafe-e4a3a5baff6b"

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name))
    }

    static func object(_ name: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data(name)) as? [String: Any])
    }

    /// One stream message per line, as bytes.
    static func stream(_ name: String) throws -> [Data] {
        String(decoding: try data(name), as: UTF8.self)
            .split(separator: "\n").map { Data($0.utf8) }
    }

    static func json(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }
}

@Suite("AntigravityChatDecoder")
struct AntigravityChatDecoderTests {
    private let trajectory = AntigravityFixtures.trajectoryID

    private func rows(_ steps: [(Int, [String: Any])]) -> [AgentChatItem] {
        steps.compactMap { AntigravityChatDecoder.row(step: $0.1, index: $0.0, trajectoryID: trajectory) }
    }

    @Test("@spec AGENT-6.208: When Antigravity Chat loads a conversation, the application shall show its user, agent, and command steps as Chat rows in order.")
    func historyStepsBecomeRows() throws {
        let history = AntigravityChatDecoder.history(try AntigravityFixtures.object("steps-history.json"))
        #expect(history.trajectoryID == trajectory)
        let items = rows(history.steps)
        #expect(items.map(\.kind) == [
            .user, .agent, .user, .agent, .user, .command, .command, .agent, .user, .command, .agent,
        ])
        #expect(items[0].text == "Reply with exactly the word PINEAPPLE and nothing else.")
        #expect(items[0].id == "\(trajectory):0")
        #expect(items[1].text == "PINEAPPLE")
        #expect(items[2].submissionID == "fixture-submission-1")
        #expect(items[5].text == "curl -s -o page.html https://example.com")
        #expect(items[5].detail == "Command exited with code 6.\n\nNo output from the command.")
        #expect(items.allSatisfy { $0.isComplete })
        // The shared presentation uses the user item ID as the boundary for these provider rows.
        #expect(items.allSatisfy { $0.turnID == nil })
    }

    @Test("@spec AGENT-6.209: While an Antigravity planner step is generating, the application shall show its text as an incomplete agent row and complete it when the step is done.")
    func generatingPlannerIsIncompleteUntilDone() throws {
        var latest: [Int: AgentChatItem] = [:]
        var sawIncomplete = false
        for message in try AntigravityFixtures.stream("stream-turn.jsonl") {
            let update = AntigravityChatDecoder.streamUpdate(message)
            for (index, step) in update.steps {
                guard let row = AntigravityChatDecoder.row(step: step, index: index, trajectoryID: trajectory)
                else { continue }
                if row.kind == .agent, !row.isComplete { sawIncomplete = true }
                latest[index] = row
            }
        }
        #expect(sawIncomplete)
        let reply = try #require(latest[3])
        #expect(reply.kind == .agent)
        #expect(reply.isComplete)
        #expect(reply.text.hasPrefix("A lighthouse is a tall coastal tower"))
    }

    @Test("@spec AGENT-6.210: When an Antigravity step waits on a permission or supported question, the application shall let Chat answer it and direct other interaction kinds to the terminal.")
    func waitingPermissionOpensAnswerableRequest() throws {
        var requests: [AgentChatPendingRequest] = []
        var states: [AgentChatTurnState] = []
        var steps: [Int: [String: Any]] = [:]
        for message in try AntigravityFixtures.stream("stream-permission.jsonl") {
            let update = AntigravityChatDecoder.streamUpdate(message)
            for (index, step) in update.steps {
                steps[index] = step
                if let request = AntigravityChatDecoder.request(step: step, index: index, trajectoryID: trajectory) {
                    requests.append(request)
                }
            }
            if let status = update.runStatus {
                states.append(AntigravityChatDecoder.turnState(runStatus: status, steps: steps))
            }
        }
        let request = try #require(requests.first)
        #expect(request.id == "\(trajectory):12")
        #expect(request.kind == .commandApproval)
        #expect(request.summary == "Download example.com page")
        #expect(request.detail == "curl -s -o page.html https://example.com")
        #expect(request.canAnswerInChat)
        #expect(states.contains(.waitingOnRequest))
        #expect(states.last == .idle)

        let other = AntigravityFixtures.json("""
        {"type":"CORTEX_STEP_TYPE_CODE_ACTION","status":"CORTEX_STEP_STATUS_WAITING",
         "requestedInteraction":{"filePermission":{"path":"/repo/a.swift"}}}
        """)
        let fileRequest = try #require(AntigravityChatDecoder.request(step: other, index: 4, trajectoryID: trajectory))
        #expect(fileRequest.kind == .fileChangeApproval)
        #expect(!fileRequest.canAnswerInChat)

        let runCommand = AntigravityFixtures.json("""
        {"type":"CORTEX_STEP_TYPE_RUN_COMMAND","status":"CORTEX_STEP_STATUS_WAITING",
         "requestedInteraction":{"runCommand":{"commandLine":"make"}}}
        """)
        let commandRequest = try #require(AntigravityChatDecoder.request(step: runCommand, index: 5, trajectoryID: trajectory))
        #expect(commandRequest.kind == .commandApproval)
        #expect(!commandRequest.canAnswerInChat)

        let ambiguous = AntigravityFixtures.json("""
        {"status":"CORTEX_STEP_STATUS_WAITING","requestedInteraction":{"askQuestion":{"questions":[
          {"question":"Where?","options":[{"id":"a","text":"Here"},{"id":"a","text":"There"}]}
        ]}}}
        """)
        let fallback = try #require(AntigravityChatDecoder.request(step: ambiguous, index: 6, trajectoryID: trajectory))
        #expect(!fallback.canAnswerInChat)

        // A step that is not waiting has no request, even with an interaction left on it.
        var answered = other
        answered["status"] = "CORTEX_STEP_STATUS_RUNNING"
        #expect(AntigravityChatDecoder.request(step: answered, index: 4, trajectoryID: trajectory) == nil)
    }

    @Test("@spec AGENT-6.211: When an Antigravity update carries step types or fields the application does not know, the application shall ignore them and keep the rows it knows.")
    func unknownStepsAndFieldsAreIgnored() {
        let unknown = AntigravityFixtures.json("""
        {"type":"CORTEX_STEP_TYPE_SOMETHING_NEW","status":"CORTEX_STEP_STATUS_DONE","somethingNew":{"x":1}}
        """)
        #expect(AntigravityChatDecoder.row(step: unknown, index: 1, trajectoryID: trajectory) == nil)

        let extra = AntigravityFixtures.json("""
        {"type":"CORTEX_STEP_TYPE_PLANNER_RESPONSE","status":"CORTEX_STEP_STATUS_DONE",
         "plannerResponse":{"response":"Hi","novel":[1,2]},"novelTop":true}
        """)
        #expect(AntigravityChatDecoder.row(step: extra, index: 2, trajectoryID: trajectory)?.text == "Hi")

        // Thinking with no reply yet is not a row.
        let thinking = AntigravityFixtures.json("""
        {"type":"CORTEX_STEP_TYPE_PLANNER_RESPONSE","status":"CORTEX_STEP_STATUS_GENERATING",
         "plannerResponse":{"thinking":"Considering."}}
        """)
        #expect(AntigravityChatDecoder.row(step: thinking, index: 3, trajectoryID: trajectory) == nil)

        // A frame with no steps changes nothing.
        let hookOnly = Data(#"{"update":{"status":"CASCADE_RUN_STATUS_RUNNING","activeHook":{"name":"x"}}}"#.utf8)
        let update = AntigravityChatDecoder.streamUpdate(hookOnly)
        #expect(update.steps.isEmpty)
        #expect(update.runStatus == "CASCADE_RUN_STATUS_RUNNING")
        #expect(AntigravityChatDecoder.streamUpdate(Data("not json".utf8)).steps.isEmpty)
    }

    @Test func toolAndErrorStepsBecomeToolAndNoticeRows() {
        let pendingCommand = AntigravityFixtures.json("""
        {"type":"CORTEX_STEP_TYPE_GENERIC","status":"CORTEX_STEP_STATUS_PENDING",
         "generic":{"args":{"CommandLine":"ls","toolSummary":"List files"}}}
        """)
        let command = AntigravityChatDecoder.row(step: pendingCommand, index: 1, trajectoryID: trajectory)
        #expect(command?.kind == .command)
        #expect(command?.text == "ls")
        #expect(command?.isComplete == false)

        let mcp = AntigravityFixtures.json("""
        {"type":"CORTEX_STEP_TYPE_MCP_TOOL","status":"CORTEX_STEP_STATUS_DONE",
         "mcpTool":{"serverName":"github","toolCall":{"name":"list_issues"}}}
        """)
        #expect(AntigravityChatDecoder.row(step: mcp, index: 2, trajectoryID: trajectory)?.kind == .tool)
        #expect(AntigravityChatDecoder.row(step: mcp, index: 2, trajectoryID: trajectory)?.text == "github: list_issues")

        let edit = AntigravityFixtures.json("""
        {"type":"CORTEX_STEP_TYPE_CODE_ACTION","status":"CORTEX_STEP_STATUS_DONE",
         "codeAction":{"description":"Add a README"}}
        """)
        #expect(AntigravityChatDecoder.row(step: edit, index: 3, trajectoryID: trajectory)?.kind == .fileChange)

        let error = AntigravityFixtures.json("""
        {"type":"CORTEX_STEP_TYPE_ERROR_MESSAGE","status":"CORTEX_STEP_STATUS_DONE",
         "errorMessage":{"error":{"userErrorMessage":"Quota exceeded."},"shouldShowUser":true}}
        """)
        let notice = AntigravityChatDecoder.row(step: error, index: 4, trajectoryID: trajectory)
        #expect(notice?.kind == .notice)
        #expect(notice?.text == "Quota exceeded.")
    }

    @Test("@spec AGENT-6.380: When an Antigravity step settles, the application shall mark it declined if its permission was refused, failed if it reports an error or a nonzero exit code, and interrupted if it was stopped, and shall keep a queued step open.")
    func settledStepsKeepTheirOutcome() throws {
        func item(_ status: String, exitCode: Int? = nil) throws -> AgentChatItem {
            var command: [String: Any] = ["commandLine": "make"]
            command["exitCode"] = exitCode
            return try #require(AntigravityChatDecoder.row(step: [
                "type": "CORTEX_STEP_TYPE_RUN_COMMAND", "status": "CORTEX_STEP_STATUS_" + status, "runCommand": command,
            ], index: 1, trajectoryID: trajectory))
        }
        #expect(try item("DONE", exitCode: 0).outcome == nil)
        #expect(try item("DONE", exitCode: 6).outcome == .failed)
        #expect(try item("ERROR").outcome == .failed)
        #expect(try item("CANCELED").outcome == .interrupted)
        #expect(try item("QUEUED").isComplete == false)

        // Protobuf JSON leaves out a false `allow` or `confirm`.
        let none: [String: Any] = [:]
        for (answer, expected) in [
            (["permission": none], .declined), (["permission": ["allow": true]], nil),
            // Only the terminal can answer these two.
            (["runCommand": ["proposedCommandLine": "make"]], .declined), (["runCommand": ["confirm": true]], nil),
            (["filePermission": none], .declined), (["filePermission": ["allow": true]], nil),
            (["mcp": none], .declined), (["readUrlContent": none], .declined), (["approvalInteraction": ["confirm": true]], nil),
        ] as [([String: Any], AgentChatItem.Outcome?)] {
            let step: [String: Any] = [
                "type": "CORTEX_STEP_TYPE_CODE_ACTION", "status": "CORTEX_STEP_STATUS_DONE",
                "codeAction": ["targetFile": "/repo/a.swift"],
                "completedInteractions": [["response": answer]],
            ]
            #expect(AntigravityChatDecoder.row(step: step, index: 1, trajectoryID: trajectory)?.outcome == expected)
        }

        // These steps can record a refusal without an answer.
        for (type, field) in [("RUN_COMMAND", "runCommand"), ("MCP_TOOL", "mcpTool"), ("READ_URL_CONTENT", "readUrlContent")] {
            let step: [String: Any] = ["type": "CORTEX_STEP_TYPE_" + type, "status": "CORTEX_STEP_STATUS_DONE", field: ["userRejected": true]]
            #expect(AntigravityChatDecoder.row(step: step, index: 1, trajectoryID: trajectory)?.outcome == .declined)
        }

        let waiting = try AntigravityFixtures.stream("stream-permission.jsonl")
            .flatMap { AntigravityChatDecoder.streamUpdate($0).steps }
            .compactMap { AntigravityChatDecoder.request(step: $0.step, index: $0.index, trajectoryID: trajectory) }
        #expect(waiting.first?.itemID == "\(trajectory):12")
    }

    @Test func decisionsMapToPermissionAnswers() throws {
        func permission(_ decision: AgentChatDecision) -> [String: Any]? {
            AntigravityChatDecoder.interaction(stepIndex: 12, trajectoryID: trajectory, decision: decision, step: [:])?["permission"]
                as? [String: Any]
        }
        let interaction = try #require(AntigravityChatDecoder.interaction(
            stepIndex: 12, trajectoryID: trajectory, decision: .accept, step: [:]))
        #expect(interaction["trajectoryId"] as? String == trajectory)
        #expect(interaction["stepIndex"] as? Int == 12)
        #expect(permission(.accept)?["allow"] as? Bool == true)
        #expect(permission(.accept)?["scope"] as? String == "PERMISSION_SCOPE_ONCE")
        #expect(permission(.acceptForSession)?["scope"] as? String == "PERMISSION_SCOPE_CONVERSATION")
        #expect(permission(.decline)?["allow"] as? Bool == false)
        #expect(permission(.cancel)?["allow"] as? Bool == false)
    }
}
