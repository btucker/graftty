import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

/// Prompt rows recorded by Claude Code 2.1.358.
@Suite("@spec AGENT-6.354: When Claude records a prompt with a long paste inside pasted_content tags, the application shall show the prompt in Chat and in the agent's history without the tags.")
struct ClaudePasteTests {
    private let wrapped = "\n\n<pasted_content id=\"2bfd\">\nM-MULTI one\n  - two\n\nfour\n</pasted_content id=\"2bfd\">\n"

    @Test func transcriptRowsLoseTheTags() throws {
        var decoder = ClaudeTranscriptDecoder()
        let line = try JSONSerialization.data(withJSONObject: ["type": "user", "uuid": "u", "message": ["role": "user", "content": wrapped]])
        guard case .item(let item)? = decoder.decode(line: line).first else { Issue.record("No row"); return }
        #expect(item.kind == .user)
        #expect(item.text == "M-MULTI one\n  - two\n\nfour")
    }

    @Test func historyLosesTheTags() {
        #expect(WorktreeUserPrompt.text(from: ["prompt": wrapped], runtime: "claude") == "M-MULTI one\n  - two\n\nfour")
    }

    @Test(arguments: [
        ("Fix this:\n\n<pasted_content id=\"a\">\nlog 1\n</pasted_content id=\"a\">\n\nand\n\n<pasted_content id=\"a\">\nlog 2\n</pasted_content id=\"a\">\n",
         "Fix this:\n\nlog 1\n\nand\n\nlog 2"),
        ("  Plain text\n", "  Plain text\n"),
        ("What is <pasted_content id=\"a\">?", "What is <pasted_content id=\"a\">?"),
    ])
    func onlyWholePairsAreRemoved(_ prompt: String, _ shown: String) {
        #expect(ClaudePaste.unwrapped(prompt) == shown)
    }
}
