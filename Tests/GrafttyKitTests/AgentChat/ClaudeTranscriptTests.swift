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

    @Test("@spec AGENT-6.218: When Chat reads a Claude transcript, the application shall show the user's prompts as user rows and skip meta, subagent, attachment, and bookkeeping rows.")
    func promptsShowAndBookkeepingIsSkipped() throws {
        let items = try decoded().items
        #expect(items.map(\.kind) == [
            .user, .agent, .command, .fileChange, .tool, .notice, .notice, .notice, .user, .agent,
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

    @Test("@spec AGENT-6.221: When another Claude session sends this agent a message, the application shall show it in Chat as a notice with the message text.")
    func crossSessionMessagesAreNotices() throws {
        let notices = try decoded().items.filter { $0.kind == .notice }
        #expect(notices.first?.text == "Message from another Claude session")
        #expect(notices.first?.detail == "Please rebase on main.")
        #expect(notices.dropFirst().map(\.text) == ["[Request interrupted by user for tool use]", "Conversation compacted"])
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
}
