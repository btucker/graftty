import Foundation
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

struct AgentChatPresentationTests {
    @Test("@spec AGENT-6.269: While Agent Chat is visible, the application shall use plain wording for mid-turn actions, status, tooltips and accessibility labels.")
    func plainWording() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/GrafttyCommandUI/AgentChat")
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            #expect(source.range(of: #"(?i)"[^"\n]*\bsteer(?:ing|ed|s)?\b[^"\n]*""#, options: .regularExpression) == nil)
        }
    }

    @Test("@spec AGENT-6.277: When a reply contains a Markdown image or a linked document, Chat shall render it inline with a readable label and preserve literal code examples.")
    func richReplyBlocks() {
        let blocks = AgentChatMarkdown.blocks("![Layout](https://example.org/mock.png)\n\n[Report](https://example.org/report.pdf)")
        #expect(blocks.map(\.kind) == [.image, .document])
        #expect(String(blocks.first?.text.characters ?? AttributedString("").characters) == "Layout")
        #expect(AgentChatMarkdown.blocks("~~~\n![Layout](https://example.org/a.png)\n~~~").first?.kind == .code(nil))
        #expect(AgentChatMarkdown.blocks("[Site](https://example.org)").first?.kind == .paragraph)
    }

    @Test("@spec AGENT-6.273: When a turn includes peer notes and a human request, the application shall fold the notes under their sender and show only the human request as the user’s message.")
    func peerNotes() {
        let input = """
        <graftty-peer-message agent="/work/reviewer#claude-123">
        Check the retry.
        </graftty-peer-message>
        <graftty-peer-message agent="/work/reviewer#claude-123">
        Check the timeout.
        </graftty-peer-message>
        Try again.
        """
        let named = input.replacingOccurrences(of: "claude-123", with: "editor")
        #expect(AgentChatPresentation.promptParts(named).first == .notes(sender: "editor", messages: ["Check the retry.", "Check the timeout."]))
        let parts = AgentChatPresentation.promptParts(input)
        #expect(parts == [.notes(sender: "reviewer", messages: ["Check the retry.", "Check the timeout."]), .user("Try again.")])
    }

    private func item(_ id: String, _ kind: AgentChatItem.Kind, turn: String? = "turn", complete: Bool = true) -> AgentChatItem {
        AgentChatItem(id: id, turnID: turn, kind: kind, text: id, isComplete: complete)
    }

    @Test("@spec AGENT-6.288: When Antigravity Chat decodes steps without explicit turn IDs, or when consecutive activity items share a nil turn ID, the application shall group consecutive work steps between user prompts into a single collapsible activity row rather than rendering one disclosure row per step.")
    func groupsWorkAcrossBriefNarrationUntilTheNextPrompt() {
        let items = [item("prompt", .user, turn: nil), item("read", .tool, turn: nil),
                     item("Checking the tests.", .agent, turn: nil), item("test", .command, turn: nil),
                     item("Done.", .agent, turn: nil), item("next", .user, turn: nil), item("edit", .fileChange, turn: nil)]
        let rows = AgentChatPresentation.rows(items)
        #expect(rows.map(\.id) == ["prompt", "read", "Done.", "next", "edit"])
        #expect(rows.flatMap(\.items) == items)
        #expect(rows.map(\.turn) == ["prompt", "prompt", "prompt", "next", "next"])
    }

    @Test("@spec AGENT-6.289: When Agent Chat formats file paths and tool calls in activity summaries and details, the application shall strip file:// prefixes, shorten worktree paths to worktree-relative paths, deduplicate repeated reads of the same file with a count, and fold routine Graftty context housekeeping into the group.")
    func groupsRepeatedReadsAndShortensTheirTargets() throws {
        let read = "Read: file:///repo/Sources/My%20File.swift"
        let items = [item(read, .tool), item("graftty context show --json", .command),
                     item("Read: /repo/Sources/My File.swift", .tool)]
        let row = try #require(AgentChatPresentation.rows(items, worktreePath: "/repo").first)
        #expect(row.summary == "Read Sources/My File.swift ×2")
        #expect(row.steps.map(\.text) == ["Read Sources/My File.swift ×2", "graftty context show --json"])
    }

    @Test func embeddedCommandPathsKeepTheirRawTextForInspection() throws {
        let command = item("cat file:///repo/Sources/A.swift /repo/B.swift https://example.org/path", .command)
        let row = try #require(AgentChatPresentation.rows([command], worktreePath: "/repo").first)
        #expect(row.steps.first?.text == "cat Sources/A.swift B.swift https://example.org/path")
        #expect(row.items.first?.text == command.text)
    }

    @Test func groupedReadsKeepOutputsAndDistinguishRemoteHomes() throws {
        let files = ["/Users/host/.agents/guide", "/Users/host/.agents/guide", "/Users/guest/.agents/guide"]
        let items = files.enumerated().map { index, path in
            AgentChatItem(id: String(index), turnID: nil, kind: .tool, text: "Read: " + path,
                          detail: "chunk \(index)", isComplete: true)
        }
        let row = try #require(AgentChatPresentation.rows(items, worktreePath: "/Users/host/project").first)
        #expect(row.summary == "Read 2 files")
        #expect(row.steps.map(\.text) == ["Read ~/.agents/guide ×2", "Read /Users/guest/.agents/guide"])
        #expect(row.steps[0].detail == "chunk 0\n\nchunk 1")
    }

    @Test func incrementalProjectionMatchesRegroupingForLongTurns() throws {
        let binding = AgentChatBinding(agentID: "a", assignmentID: "b", conversationID: "c")
        let initial = AgentChatSnapshot(binding: binding)
        var transcript = AgentChatTranscript(snapshot: initial)
        var presentation = AgentChatPresentation.Transcript(initial, worktreePath: "/repo")
        var events: [AgentChatEvent] = [.item(item("prompt", .user, turn: nil))]
        for step in 0..<20 {
            if step == 5 { events.append(.item(item("Reading the rest.", .agent, turn: nil))) }
            events.append(.item(item("read-\(step)", .tool, turn: nil)))
        }
        events += [.textDelta(itemID: "reply", turnID: nil, kind: .agent, delta: "Done"),
                   .textDelta(itemID: "reply", turnID: nil, kind: .agent, delta: ".")]
        for (index, event) in events.enumerated() {
            let update = AgentChatUpdate(sequence: index + 1, event: event)
            transcript.apply(update)
            presentation = try #require(presentation.updating(update, snapshot: transcript.snapshot))
            #expect(presentation.rows == AgentChatPresentation.rows(transcript.snapshot.items, worktreePath: "/repo"))
        }
        #expect(presentation.rows.count == 3)
    }

    @Test("@spec AGENT-6.290: When Agent Chat renders a user prompt containing Graftty's injected managed-agent lifecycle suffix, the application shall strip the boilerplate suffix from the displayed message while preserving the user's own prompt text.")
    func stripsOnlyAnAppendedLifecycleFooter() {
        let prompt = "Explain this line:\nManaged agent in a paragraph."
        let footer = "Managed agent codex-abc, assignment FEE178AF-C92D-424A-B4E9-7ACD2821B3E4. You are the primary agent for this worktree. Keep this session open for ongoing work, including when another agent created this worktree. Completing a task or opening a PR does not finish this session. Do not finish this agent automatically; finish only if the user explicitly asks to end it. Report progress through Graftty Attention and send a result to your creating agent when needed."
        #expect(AgentChatPresentation.userText(prompt + "\n\n" + footer) == prompt)
        #expect(AgentChatPresentation.userText(footer + "\n\nExplain this footer.") == footer + "\n\nExplain this footer.")
        #expect(AgentChatPresentation.userText(prompt) == prompt)
        for role in ManagedAgentPrompt.allCases {
            let footer = role.footer(id: "agent", assignmentID: UUID().uuidString)
            #expect(AgentChatPresentation.userText(prompt + "\n\n" + footer + "\n[image]") == prompt + "\n[image]")
            let quoted = prompt + "\n\n" + footer + "\nPlease explain."
            #expect(AgentChatPresentation.userText(quoted) == quoted)
        }
    }

    @Test func boundedAssignmentsUseCurrentContextInstructionsAndHideHistoricalFooters() {
        let assignment = UUID().uuidString
        let current = ManagedAgentPrompt.bounded.footer(id: "agent", assignmentID: assignment)
        #expect(current.contains("first report Context with `graftty context update --stdin`"))
        #expect(current.contains("A failed Context update must not block completion."))
        let historical = """
        Managed agent agent, assignment \(assignment). You are an additional agent in this worktree. When this assignment is complete, report the result using:
        graftty agent finish agent --assignment \(assignment) --result-stdin
        Supply the result on stdin. This explicitly finishes the assignment and asks your parent to clean up this terminal. Do not run it merely because a turn ends or you need input. Continue to use the graftty Attention skill for ordinary turn recaps. Harness-native subagents remain available for work inside this session.
        """
        for footer in [current, historical] {
            let text = "Review the change.\n\n" + footer
            #expect(AgentChatPresentation.userText(text) == "Review the change.")
            #expect(AgentChatPresentation.userText(text + "\n[image]") == "Review the change.\n[image]")
            #expect(AgentChatPresentation.userText(text + "\nMore") == text + "\nMore")
        }
    }

    @Test("@spec AGENT-6.260: When Agent Chat renders completed and streaming Markdown replies, the application shall reuse cached parsed blocks for unchanged completed items and parse only the active streaming tail rather than reparsing the entire transcript on every delta.")
    func markdownCacheParsesOnlyTheUnsettledParagraph() {
        var parsed: [String] = []
        let cache = AgentChatMarkdown.Cache { source in
            parsed.append(source)
            return AgentChatMarkdown.blocks(source)
        }
        var reply = item("reply", .agent, complete: false)
        reply.text = "[First paragraph.](https://example.org)\n\nSecond"
        _ = cache.blocks(for: reply)
        parsed.removeAll()
        reply.text += " paragraph."
        let blocks = cache.blocks(for: reply)
        #expect(parsed == ["Second paragraph."])
        #expect(blocks.map { String($0.text.characters) } == ["First paragraph.", "Second paragraph."])
        reply.isComplete = true
        _ = cache.blocks(for: reply)
        parsed.removeAll()
        _ = cache.blocks(for: reply)
        #expect(parsed.isEmpty)
        reply.text = "Other paragraph.\n\nSecond paragraph."
        #expect(String(cache.blocks(for: reply)[0].text.characters) == "Other paragraph.")
    }

    @Test("@spec AGENT-6.196: When agent Chat displays consecutive reasoning, command, tool, or file-change items from the same turn, the application shall group them into expandable work details without reordering messages, hiding notices, or combining distinct turns.")
    func activityKeepsConversationOrderAndTurnBoundaries() {
        let items = [item("u", .user), item("r", .reasoning), item("c", .command),
                     AgentChatItem(id: "a", turnID: "turn", kind: .agent, text: "Result\n\nNext steps", isComplete: true), item("f", .fileChange), item("n", .notice),
                     item("t", .tool), item("other", .tool, turn: "other"), item("u2", .user)]
        let rows = AgentChatPresentation.rows(items)
        #expect(rows.map(\.id) == ["u", "r", "a", "f", "n", "t", "other", "u2"])
        #expect(rows.flatMap(\.items) == items)
        #expect(rows[1].isActivity)
        #expect(rows[1].items.map(\.id) == ["r", "c"])
        #expect(!rows[4].isActivity)
        #expect(AgentChatPresentation.rows([]).isEmpty)
    }

    @Test func parallelWorkShowsTheLastUnfinishedStepOnlyWhileCurrent() throws {
        let pending = AgentChatItem(id: "a", turnID: "one", kind: .command, text: "Build", isComplete: false)
        let done = AgentChatItem(id: "b", turnID: "one", kind: .tool, text: "Format", isComplete: true)
        var snapshot = AgentChatSnapshot(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"),
            items: [pending, done], turnState: .active)
        let row = try #require(AgentChatPresentation.rows(snapshot.items).last)
        #expect(row.currentStep(in: snapshot) == pending)
        snapshot.turnState = .idle
        #expect(row.currentStep(in: snapshot) == nil)
        snapshot.turnState = .waitingOnRequest
        #expect(row.currentStep(in: snapshot) == nil)
        snapshot.turnState = .active
        snapshot.items.append(.init(id: "u", turnID: "two", kind: .user, text: "Continue", isComplete: true))
        #expect(row.currentStep(in: snapshot) == nil)
    }

    @Test func activityIdentitySurvivesStreaming() {
        let first = item("command", .command, complete: false)
        let initial = AgentChatPresentation.rows([first])
        let updated = AgentChatPresentation.rows([item("command", .command), item("tool", .tool)])
        #expect(initial.first?.id == updated.first?.id)
        #expect(initial.first?.items.first?.isComplete == false)
        #expect(updated.first?.items.first?.isComplete == true)
        #expect(AgentChatPresentation.rows([item("1", .tool, turn: nil), item("2", .tool, turn: nil)]).count == 1)
    }

    @Test("@spec AGENT-6.197: When agent Chat renders a completed Markdown reply, the application shall preserve paragraphs, headings, list markers, tables, quotations, fenced code, and inline links as readable blocks.")
    func markdownPreservesBlockStructureAndInlineFormatting() throws {
        let blocks = AgentChatMarkdown.blocks("""
        ## Result

        Read the [changes](https://example.com/review) and **review** them.

        - First
        - Second

        3. Third

        > A quoted note

        ```swift
        let ready = true
        print(ready)
        ```
        """)
        #expect(blocks.map(\.kind) == [.heading(2), .paragraph, .bullet, .bullet, .numbered(3), .quote, .code("swift")])
        #expect(String(blocks[1].text.characters) == "Read the changes and review them.")
        let link = try #require(blocks[1].text.runs.first { $0.link?.absoluteString == "https://example.com/review" })
        #expect(link.swiftUI.underlineStyle == .single)
        #expect(String(blocks.last!.text.characters).contains("let ready = true\nprint(ready)"))
    }

    @Test func nestedListsAndUnfinishedCodeKeepTheirContents() {
        let blocks = AgentChatMarkdown.blocks("- Parent\n  - Child\n\n```sh\necho hello\n")
        #expect(blocks.prefix(2).map(\.depth) == [0, 1])
        #expect(blocks.last?.kind == .code("sh"))
        #expect(String(blocks.last!.text.characters).contains("echo hello"))
        #expect(AgentChatMarkdown.blocks("").isEmpty)
    }

    @Test func mixedNestedListsUseTheNearestListMarker() {
        let blocks = AgentChatMarkdown.blocks("3. Parent\n   - Child\n\n     7. Grandchild\n")
        #expect(blocks.map(\.kind) == [.numbered(3), .bullet, .numbered(7)])
        #expect(blocks.map(\.depth) == [0, 1, 2])
    }

    @Test func successiveParagraphsWithinOneListItemShareItsMarker() {
        let blocks = AgentChatMarkdown.blocks("1. First\n\n   Still first.\n\n2. Second")
        #expect(blocks.map(\.kind) == [.numbered(1), .listContinuation, .numbered(2)])
    }

    @Test func tableCellsStayUnderTheirHeadersAndKeepInlineLinks() throws {
        let blocks = AgentChatMarkdown.blocks("""
        ## Results

        | Option | State | Notes |
        | --- | --- | --- |
        | A | | [Review](https://example.com/review) |
        | B | Accepted | |

        Complete.
        """)
        #expect(blocks.map(\.kind) == [.heading(2), .table, .paragraph])
        let rows = try #require(blocks.first(where: { $0.kind == .table })?.tableRows)
        #expect(rows.map { $0.map { String($0.characters) } } == [
            ["Option", "State", "Notes"], ["A", "", "Review"], ["B", "Accepted"]
        ])
        #expect(rows[1][2].runs.contains { $0.link?.absoluteString == "https://example.com/review" })
    }

    @Test("@spec AGENT-6.206: When agent Chat summarizes a collapsed work group, the application shall describe the actual files edited, commands run, or tools invoked without inventing counts or status.")
    func activitySummaryDescribesActualWork() throws {
        func row(_ items: [AgentChatItem]) throws -> AgentChatPresentation.Row {
            try #require(AgentChatPresentation.rows(items).first)
        }
        let editedAndCommand = try row([
            AgentChatItem(id: "r", turnID: "t", kind: .reasoning, text: "Checking form", isComplete: true),
            AgentChatItem(id: "c", turnID: "t", kind: .command, text: "scripts/swiftpm test --filter AddWorktree", isComplete: true),
            AgentChatItem(id: "f", turnID: "t", kind: .fileChange, text: "Sources/GrafttyMobileKit/UI/AddWorktreeSheetView.swift", isComplete: true),
        ])
        #expect(editedAndCommand.summary == "Edited AddWorktreeSheetView.swift, ran 1 command")

        let multipleFiles = try row([
            AgentChatItem(id: "f1", turnID: "t", kind: .fileChange, text: "Sources/A.swift\nSources/B.swift", isComplete: true),
            AgentChatItem(id: "f2", turnID: "t", kind: .fileChange, text: "Sources/B.swift\nSources/C.swift", isComplete: true),
        ])
        #expect(multipleFiles.summary == "Edited 3 files")

        let singleCommand = try row([
            AgentChatItem(id: "c1", turnID: "t", kind: .command, text: "coastal-check exports\n--verbose", isComplete: true),
        ])
        #expect(singleCommand.summary == "Ran coastal-check exports")

        let singleTool = try row([
            AgentChatItem(id: "t1", turnID: "t", kind: .tool, text: "Web search: SwiftUI", isComplete: true),
        ])
        #expect(singleTool.summary == "Web search: SwiftUI")

        let reasoningOnly = try row([
            AgentChatItem(id: "r1", turnID: "t", kind: .reasoning, text: "Thinking through options", isComplete: true),
        ])
        #expect(reasoningOnly.summary == "Work details")

        let normalizedDuplicates = try row([
            AgentChatItem(id: "f1", turnID: "t", kind: .fileChange, text: "./Sources/A.swift\nSources/A.swift/\n/\n.", isComplete: true),
        ])
        #expect(normalizedDuplicates.summary == "Edited A.swift")

        let genericFileChangeWithCommand = try row([
            AgentChatItem(id: "f1", turnID: "t", kind: .fileChange, text: "Changed files", isComplete: true),
            AgentChatItem(id: "c1", turnID: "t", kind: .command, text: "swift test", isComplete: true),
        ])
        #expect(genericFileChangeWithCommand.summary == "Edited files, ran 1 command")
    }
}
