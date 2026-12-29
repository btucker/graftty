import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

/// The fixture is synthetic: rows shaped like Claude Code 2.1.337's
/// transcript, with made-up IDs and text.
@Suite("ClaudeTranscript")
struct ClaudeTranscriptTests {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("ChatFixtures/claude/transcript.jsonl")

    private func lines() throws -> [Data] {
        String(decoding: try Data(contentsOf: Self.fixture), as: UTF8.self)
            .split(separator: "\n").map { Data($0.utf8) }
    }

    /// Decodes `lines` and folds the events the way a viewer does.
    private func transcript(_ lines: [Data], decoder: inout ClaudeTranscriptDecoder) -> AgentChatSnapshot {
        var transcript = AgentChatTranscript(snapshot: AgentChatSnapshot(
            binding: AgentChatBinding(agentID: "c", assignmentID: "A", conversationID: "s")))
        for line in lines {
            for event in decoder.decode(line: line) { transcript.apply(event) }
        }
        return transcript.snapshot
    }

    private func decoded() throws -> AgentChatSnapshot {
        var decoder = ClaudeTranscriptDecoder()
        return transcript(try lines(), decoder: &decoder)
    }

    @Test("@spec AGENT-6.218: When Chat reads a Claude transcript, the application shall show the user's prompts as user rows and skip meta, subagent, and bookkeeping rows, and attachments other than messages the user sent mid-turn.")
    func promptsShowAndBookkeepingIsSkipped() throws {
        let items = try decoded().items
        #expect(items.map(\.kind) == [
            .user, .agent, .command, .fileChange, .tool, .user, .notice, .notice, .user, .agent,
        ])
        #expect(items[0].text == "List the files, then fix the typo in README.")
        #expect(items[0].id == "u-1")
        #expect(items[1].text == "I'll look first.")
        #expect(items[1].id == "a-2:0")
        #expect(items[1].turnID == "u-1")
        #expect(items[8].text == "Thanks.")
        #expect(items[9].turnID == "u-2")
        #expect(!items.contains { $0.text.contains("Subagent prompt") })
        #expect(!items.contains { $0.text.contains("local-command-stdout") })
        // A compaction summary is Claude's own note, not a prompt.
        #expect(!items.contains { $0.text.hasPrefix("This session is being continued") })
    }

    @Test("@spec AGENT-6.355: When Claude takes a message that the user sent while it was working, the application shall show the message in Chat as a user row of the turn that is running, and shall keep messages from other agents and task notifications in the envelopes that tell them apart from the user's.")
    func messagesTakenMidTurnShow() throws {
        func attachment(_ uuid: String, _ prompt: Any, mode: String = "prompt", origin: String = "human") throws -> Data {
            try JSONSerialization.data(withJSONObject: ["type": "attachment", "uuid": uuid, "attachment": [
                "type": "queued_command", "prompt": prompt, "commandMode": mode, "origin": ["kind": origin, "name": "Explore"],
            ]])
        }
        var decoder = ClaudeTranscriptDecoder()
        let items = transcript([
            Data(#"{"type":"user","uuid":"u-1","message":{"role":"user","content":"Start"}}"#.utf8),
            try attachment("q-1", "Also this"),
            try attachment("q-2", [["type": "text", "text": "And this"], ["type": "image"]]),
            try attachment("q-3", "From a peer", origin: "peer"),
            try attachment("q-4", "<task-notification>", mode: "task-notification", origin: "task-notification"),
        ], decoder: &decoder).items
        #expect(items.map(\.text) == ["Start", "Also this", "And this",
            "<graftty-peer-message agent=\"Explore\" graftty-history-encoding=\"xml-v1\">\nFrom a peer\n</graftty-peer-message>",
            "<task-notification>"])
        #expect(items.allSatisfy { $0.kind == .user && $0.turnID == "u-1" })
        #expect(items.map(\.isSteer) == [nil, true, true, true, true])
    }

    @Test func textThatClaudeAddsAfterATaskNotificationIsNotTheUsers() throws {
        let text = "<task-notification>\n<status>completed</status>\n<summary>Cloud review completed</summary>\n</task-notification>\nThe review found <1> problem."
        let row = try JSONSerialization.data(withJSONObject: ["type": "user", "uuid": "c", "origin": ["kind": "task-notification"], "message": ["content": text]])
        let attachment = try JSONSerialization.data(withJSONObject: ["type": "attachment", "uuid": "a", "attachment": [
            "type": "queued_command", "prompt": text, "commandMode": "task-notification", "origin": ["kind": "task-notification"]]])
        var decoder = ClaudeTranscriptDecoder()
        for item in transcript([row, attachment], decoder: &decoder).items {
            let parts = WorktreePromptContent.chatParts(in: item.text)
            #expect(parts.map(\.text) == ["Cloud review completed"])
            #expect(parts.map(\.notice?.detail) == ["The review found <1> problem."])
        }
        // A person can write below a notification that they pasted.
        let typed = try JSONSerialization.data(withJSONObject: ["type": "user", "uuid": "t", "message": ["content": text]])
        #expect(transcript([typed], decoder: &decoder).items.first?.text == text)
    }

    @Test("@spec AGENT-6.219: When a Claude Bash tool call appears, the application shall show a command row that its tool result completes with the tail of the output.")
    func bashBecomesACommandCompletedByItsResult() throws {
        let command = try #require(try decoded().items.first { $0.kind == .command })
        #expect(command.text == "ls")
        #expect(command.detail == "README.md\nmain.swift")
        #expect(command.isComplete)

        var decoder = ClaudeTranscriptDecoder()
        let long = String(repeating: "x", count: 9_000) + "END"
        let events = transcript([
            Data(#"{"type":"assistant","uuid":"a","message":{"content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"yes"}}]}}"#.utf8),
            try JSONSerialization.data(withJSONObject: [
                "type": "user", "uuid": "r",
                "message": ["content": [["type": "tool_result", "tool_use_id": "t", "content": long, "is_error": true]]],
            ]),
        ], decoder: &decoder)
        let detail = try #require(events.items.first?.detail)
        #expect(detail.count == 8_000)
        #expect(detail.hasSuffix("END"))
    }

    @Test("@spec AGENT-6.220: When a Claude tool call edits a file, the application shall show a file-change row naming the file, and other tools as tool rows.")
    func editsAreFileChangesAndOtherToolsAreTools() throws {
        let items = try decoded().items
        let edit = try #require(items.first { $0.kind == .fileChange })
        #expect(edit.text == "/repo/README.md")
        #expect(edit.isComplete)
        let read = try #require(items.first { $0.kind == .tool })
        #expect(read.text == "Read: /repo/main.swift")
        #expect(!read.isComplete)
    }

    @Test("@spec AGENT-6.420: When Claude asks the user a question with its question tool, Chat history on Mac, GrafttyMobile, and the web shall call the entry Asked a question.")
    func questionsAreNamedInPlainWords() throws {
        var decoder = ClaudeTranscriptDecoder()
        let row = try #require(transcript([
            Data(#"{"type":"assistant","uuid":"a","message":{"content":[{"type":"tool_use","id":"t","name":"AskUserQuestion","input":{"questions":[{"question":"Which store?"}]}}]}}"#.utf8),
        ], decoder: &decoder).items.first)
        #expect(row.kind == .tool)
        #expect(row.text == "Asked a question")
    }

    @Test("@spec AGENT-6.221: When a message reaches Claude through its cross-session channel, the application shall show in Chat the Graftty, forge or agent message inside it without Claude's own framing, and shall show a message from any other session as a note from that session.")
    func crossSessionMessagesKeepTheirSource() throws {
        func parts(_ message: String, origin: [String: Any]? = nil) throws -> [WorktreePromptContent.Part] {
            var decoder = ClaudeTranscriptDecoder()
            let row: [String: Any] = ["type": "user", "uuid": "p", "isMeta": true, "origin": origin ?? [:], "message": ["content":
                "Another Claude session sent a message:\n\(message)\n\nThis came from another Claude session, not your user."]]
            let item = try #require(transcript([try JSONSerialization.data(withJSONObject: row)], decoder: &decoder).items.first)
            #expect(item.kind == .user && item.turnID == "p" && !item.text.contains("not your user"))
            return WorktreePromptContent.chatParts(in: item.text)
        }
        let forge = try parts("<cross-session-message from-name=\"GitHub\">\n<graftty-forge-message provider=\"github\">\nPR #1 merged\n</graftty-forge-message>\n</cross-session-message>")
        #expect(forge.map(\.notice?.source) == ["GitHub"] && forge.map(\.text) == ["PR #1 merged"])
        let peer = try parts("<cross-session-message from=\"uds:/x\" from-name=\"g/api\">\n<graftty-peer-message agent=\"/w/api#claude-1\" id=\"2\">\nDone.\n</graftty-peer-message>\n</cross-session-message>")
        #expect(peer == [.init(source: .agent("/w/api#claude-1"), text: "Done.")])
        let other = try parts("<cross-session-message from=\"uds:/x\" from-name=\"Notes &amp; plans\">\nUse <b> & go.\n</cross-session-message>")
        #expect(other == [.init(source: .agent("Notes & plans"), text: "Use <b> & go.")])
        let subagent = try parts("<agent-message from=\"a62\">\n  Found it.\n</agent-message>", origin: ["kind": "peer", "name": "Explore"])
        #expect(subagent == [.init(source: .agent("Explore"), text: "Found it.")])
        #expect(try parts("No frame.") == [.init(source: .agent("Another session"), text: "No frame.")])
        // Claude wraps a subagent's report in instructions for the model and records the report alone in the origin.
        let report = try parts("<agent-message from=\"a62\">\n[Subagent hand-back] Model output. The report follows:\n  Found it.\n</agent-message>",
                               origin: ["kind": "peer", "name": "Explore", "handbackReportText": "Found it."])
        #expect(report == [.init(source: .agent("Explore"), text: "Found it.")])
        // Text beside a quoted Graftty envelope is still the other session's, not the user's.
        let quoted = "<graftty-system-message>\nJoined.\n</graftty-system-message>\nWhat is this?"
        #expect(try parts("<cross-session-message from-name=\"Notes\">\n\(quoted)\n</cross-session-message>") == [.init(source: .agent("Notes"), text: quoted)])

        let notices = try decoded().items.filter { $0.kind == .notice }
        #expect(notices.map(\.text) == ["[Request interrupted by user for tool use]", "Conversation compacted"])
    }

    @Test("@spec AGENT-6.377: When a Claude tool result is an error, the application shall mark the call declined if Claude did not allow it to start, interrupted if the user stopped it, and failed otherwise.")
    func resultsSayWhetherTheCallRan() throws {
        func outcome(_ content: String, isError: Bool = true, _ extra: [String: Any] = [:]) throws -> AgentChatItem.Outcome? {
            var decoder = ClaudeTranscriptDecoder()
            let result: [String: Any] = ["type": "tool_result", "tool_use_id": "t", "content": content, "is_error": isError]
            let row: [String: Any] = ["type": "user", "uuid": "r", "message": ["content": [result]]].merging(extra) { $1 }
            let item = try #require(transcript([
                Data(#"{"type":"assistant","uuid":"a","message":{"content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"make"}}]}}"#.utf8),
                try JSONSerialization.data(withJSONObject: row),
            ], decoder: &decoder).items.first)
            #expect(item.isComplete)
            return item.outcome
        }
        let rejected = "The user doesn't want to proceed with this tool use. The tool use was rejected."
        #expect(try outcome("ok", isError: false) == nil)
        #expect(try outcome("Exit code 2\nno rule") == .failed)
        #expect(try outcome(rejected, ["toolDenialKind": "user-rejected", "toolDenialBeforeRun": true]) == .declined)
        // Claude uses the same text when the user stops a command that is running.
        #expect(try outcome(rejected, ["toolDenialKind": "user-rejected"]) == .interrupted)
        #expect(try outcome(rejected) == .interrupted)
        #expect(try outcome("Blocked.", ["toolDenialKind": "permission-rule"]) == .declined)
        #expect(try outcome(ClaudeChatPermissionRegistry.declineMessage) == .declined)
        #expect(try outcome("", isError: false, ["toolUseResult": ["interrupted": true]]) == .interrupted)
        // Claude reports a stopped shell command as an error too.
        #expect(try outcome("<error>Command was aborted before completion</error>",
                            ["toolUseResult": ["interrupted": true]]) == .interrupted)
        // These say that the call was cut short, not that it was refused.
        #expect(try outcome("Stopped.", ["toolDenialKind": "cancelled"]) == .interrupted)
        #expect(try outcome("Stopped.", ["toolDenialKind": "interrupted"]) == .interrupted)
        // Before 2.1.337 only the text tells.
        #expect(try outcome("Permission to use Bash with command make has been denied.") == .declined)
        let reason = String(repeating: "x", count: CodexChatDecoder.outputLimit)
        #expect(try outcome(rejected + " The user said: " + reason) == .interrupted)
    }

    @Test func openToolUsesTrackUnansweredCallsUntilTheNextPrompt() throws {
        var decoder = ClaudeTranscriptDecoder()
        let all = try lines()
        let throughRead = Array(all.prefix { !String(decoding: $0, as: UTF8.self).contains(#""uuid": "m-1""#) })
        _ = transcript(throughRead, decoder: &decoder)
        #expect(decoder.openToolUses.map(\.id) == ["toolu-read"])
        #expect(decoder.openToolUses.first?.summary == "Read: /repo/main.swift")
        _ = transcript(Array(all.dropFirst(throughRead.count)), decoder: &decoder)
        #expect(decoder.openToolUses.isEmpty)
    }

    @Test("@spec AGENT-6.222: When a Claude transcript line is written in two pieces, the application shall decode it once, after it is complete.")
    func aLineWrittenInTwoPiecesIsReadOnce() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claude-tail-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"a":1}"#.utf8 + [0x0A] + #"{"b":"#.utf8).write(to: url)
        let tail = ClaudeTranscriptTail(url: url)
        #expect(try tail.readAvailable() == [Data(#"{"a":1}"#.utf8)])
        #expect(try tail.readAvailable().isEmpty)

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"2}"#.utf8 + [0x0A]))
        try handle.close()
        #expect(try tail.readAvailable() == [Data(#"{"b":2}"#.utf8)])
        #expect(try tail.readAvailable().isEmpty)
        #expect(tail.offset == UInt64(#"{"a":1}"#.utf8.count + #"{"b":2}"#.utf8.count + 2))
    }

    @Test("@spec AGENT-6.237: When the user runs a slash command or shell-mode command in a Claude terminal, Chat shall show it as a notice and skip its output rows.")
    func terminalCommandsAreNotices() throws {
        var decoder = ClaudeTranscriptDecoder()
        func row(_ uuid: String, _ text: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "type": "user", "uuid": uuid, "message": ["role": "user", "content": text],
            ])
        }
        let items = transcript([
            try row("c-1", "<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args>sonnet</command-args>"),
            try row("c-2", "<local-command-stdout>Set model to sonnet</local-command-stdout>"),
            try row("c-3", "<bash-input>ls</bash-input>"),
            try row("c-4", "<bash-stdout>README.md</bash-stdout><bash-stderr></bash-stderr>"),
        ], decoder: &decoder).items
        #expect(items.map(\.kind) == [.notice, .notice])
        #expect(items.map(\.text) == ["/model sonnet", "! ls"])
    }

    @Test func unparseableLinesAreSkipped() {
        var decoder = ClaudeTranscriptDecoder()
        #expect(decoder.decode(line: Data("{not json".utf8)).isEmpty)
        #expect(decoder.decode(line: Data(#"{"type":"something-new","uuid":"z"}"#.utf8)).isEmpty)
    }

    @Test("@spec AGENT-6.315: When Claude, Codex, or Antigravity decodes file-change tool steps that include edit or patch content, the application shall preserve a unified diff in the item detail without letting a routine completion message overwrite it.")
    func fileChangeDiffsArePreservedAcrossProviders() throws {
        // Claude Edit retains synthesized diff even after a routine tool_result arrives.
        var claude = ClaudeTranscriptDecoder()
        let claudeItems = transcript([
            try JSONSerialization.data(withJSONObject: [
                "type": "assistant", "uuid": "a-edit",
                "message": ["content": [[
                    "type": "tool_use", "id": "tu-1", "name": "Edit",
                    "input": ["file_path": "/repo/App.swift", "old_string": "let x = 1", "new_string": "let x = 2"],
                ]]],
            ]),
            try JSONSerialization.data(withJSONObject: [
                "type": "user", "uuid": "u-res",
                "message": ["content": [[
                    "type": "tool_result", "tool_use_id": "tu-1",
                    "content": "The file /repo/App.swift has been updated.",
                ]]],
            ]),
        ], decoder: &claude).items
        let claudeEdit = try #require(claudeItems.first)
        #expect(claudeEdit.kind == .fileChange)
        #expect(claudeEdit.isComplete)
        #expect(claudeEdit.detail == "-let x = 1\n+let x = 2")

        // Codex fileChange retains change diffs.
        let codexParams: [String: Any] = [
            "threadId": "t-1", "turnId": "turn-1",
            "item": [
                "type": "fileChange", "id": "fc-1", "status": "completed",
                "changes": [[
                    "path": "Sources/App.swift",
                    "diff": "@@ -1,1 +1,1 @@\n-old()\n+new()",
                ]],
            ],
        ]
        let codexEvents = CodexChatDecoder.events(notification: "item/completed", params: codexParams, threadID: "t-1")
        guard case .item(let codexItem)? = codexEvents.first else {
            Issue.record("Expected Codex fileChange item"); return
        }
        #expect(codexItem.kind == .fileChange)
        #expect(codexItem.detail?.contains("+new()") == true)

        // Antigravity CODE_ACTION preserves replacementChunks diffs and target file.
        let agyStep: [String: Any] = [
            "type": "CORTEX_STEP_TYPE_CODE_ACTION",
            "status": "CORTEX_STEP_STATUS_DONE",
            "codeAction": [
                "description": "Update title",
                "targetFile": "/repo/View.swift",
                "replacementChunks": [[
                    "targetContent": "Text(\"Old\")",
                    "replacementContent": "Text(\"New\")",
                ]],
            ],
        ]
        let agyItem = try #require(AntigravityChatDecoder.row(step: agyStep, index: 1, trajectoryID: "traj"))
        #expect(agyItem.kind == .fileChange)
        #expect(agyItem.text == "/repo/View.swift")
        #expect(agyItem.detail == "-Text(\"Old\")\n+Text(\"New\")")
    }
}
