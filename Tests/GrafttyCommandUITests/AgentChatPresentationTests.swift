import Foundation
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

struct AgentChatPresentationTests {
    /// `web-client/src/chat/activity.test.ts` reads the same file.
    @Test func webClientSharesTheTranscriptRules() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("GrafttyProtocolTests/Fixtures/chat-activity-rows.json")
        let fixture = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        for sample in try #require(fixture["cases"] as? [[String: Any]]) {
            let name = Comment(rawValue: sample["name"] as? String ?? "")
            let items = try #require(sample["items"] as? [[String]]).enumerated().map { index, row in
                AgentChatItem(id: String(index), turnID: row[2], kind: try #require(AgentChatItem.Kind(rawValue: row[0])),
                              text: row[1], detail: row.count > 3 ? row[3] : nil, isComplete: true)
            }
            let rows = AgentChatPresentation.rows(items, worktreePath: fixture["worktreePath"] as? String)
            let work = rows.filter(\.isActivity)
            #expect(rows.map { $0.items.map(\.kind.rawValue) } == sample["rows"] as? [[String]], name)
            #expect(work.map(\.summary) == sample["summaries"] as? [String], name)
            if let steps = sample["steps"] as? [String] { #expect(work.flatMap(\.steps).map(\.text) == steps, name) }
            let diffs = work.flatMap(\.fileDiffs)
            let expected = sample["diffs"] as? [[Any]] ?? []
            #expect(diffs.map(\.title) == expected.map { $0[0] as? String }, name)
            #expect(diffs.map { [$0.diff.additions, $0.diff.deletions] } == expected.map { [$0[1] as? Int, $0[2] as? Int] }, name)
            #expect(work.flatMap(\.previewAttachments).map(\.displayPath) == sample["previews"] as? [String] ?? [], name)
        }
        for sample in try #require(fixture["messages"] as? [[String: Any]]) {
            let content = AgentChatPresentation.userMessageContent(try #require(sample["text"] as? String))
            #expect(content.text == sample["shown"] as? String)
            #expect(content.attachments.map(\.label) == sample["attachments"] as? [String])
        }
    }

    @Test("@spec AGENT-6.297: While Agent Chat is visible, the application shall use plain wording for mid-turn actions, status, tooltips and accessibility labels.")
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

    @Test("@spec AGENT-6.300: When a turn includes peer notes and a human request, the application shall fold the notes under their sender and show only the human request as the user’s message.")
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

    @Test func automatedMessagesAreNotTheUsersWords() {
        let forge = "<graftty-forge-message provider=\"github\">\nPR #1 merged\n</graftty-forge-message>"
        #expect(AgentChatPresentation.promptParts(forge) == [.notice(.init(kind: .forge, source: "GitHub"), "PR #1 merged")])
        let item = AgentChatItem(id: "u", turnID: nil, kind: .user, text: forge + "\nGo on.", isComplete: true)
        // The rail marks people and agents only, at the index of the row that shows them.
        #expect(AgentChatScrollRail.messages(forItems: [item], isHidden: false, isActivity: false).map(\.id) == ["u#1"])
    }

    @Test func anOutsideSessionKeepsItsWholeName() {
        let note = WorktreePromptContent.peerMessage(from: "Fix #12 and a/b tests", text: "Hi.")
        #expect(AgentChatPresentation.promptParts(note) == [.notes(sender: "Fix #12 and a/b tests", messages: ["Hi."])])
    }

    @Test func aTaskThatReportsDuringAWhyTurnShowsWithoutRevealingTheTurn() {
        func row(_ id: String, _ kind: AgentChatItem.Kind, _ text: String, isSteer: Bool? = nil) -> AgentChatItem {
            .init(id: id, turnID: "why", kind: kind, text: text, isComplete: true, isSteer: isSteer)
        }
        let task = "<task-notification>\n<summary>Tests passed</summary>\n</task-notification>"
        let items = [row("why", .user, AgentChatWhy.invocation(UUID())), row("task", .user, task, isSteer: true), row("answer", .agent, "Because.")]
        #expect(AgentChatPresentation.rows(items).filter { !$0.isHidden }.map(\.id) == ["task"])
        #expect(AgentChatPresentation.rows(items + [row("steer", .user, "Stop.", isSteer: true)]).last?.isHidden == false)
        // A request that joined a turn that had just started stays hidden too.
        #expect(AgentChatPresentation.rows([row("why", .user, AgentChatWhy.invocation(UUID()), isSteer: true)]).map(\.isHidden) == [true])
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

    @Test("@spec AGENT-6.293: When Agent Chat renders completed and streaming Markdown replies, the application shall reuse cached parsed blocks for unchanged completed items and parse only the active streaming tail rather than reparsing the entire transcript on every delta.")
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

    @Test("@spec AGENT-6.312: While Agent Chat is pinned to the bottom, content growth shall keep it pinned without unpinning; an upward user scroll gesture shall unpin it and show the jump-to-latest control, and returning to the bottom or sending a message shall re-pin it.")
    func stickyBottomScrollStateMachine() {
        var state = AgentChatScrollState()
        #expect(state.isPinnedToBottom)
        #expect(!state.isScrolledUp)

        // Streaming growth pushes contentHeight beyond visibleMaxY while user is NOT dragging.
        state.updateGeometry(contentHeight: 1200, bottomInset: 0, visibleMaxY: 900, containerHeight: 600)
        #expect(state.isPinnedToBottom)
        #expect(!state.isScrolledUp)

        // User drags upward: unpins and shows jump-to-latest once past threshold.
        state.scrollPhaseChanged(interacting: true)
        state.updateGeometry(contentHeight: 1200, bottomInset: 0, visibleMaxY: 800, containerHeight: 600)
        #expect(!state.isPinnedToBottom)
        #expect(state.isScrolledUp)

        // User stops dragging while still scrolled up: stays unpinned.
        state.scrollPhaseChanged(interacting: false)
        #expect(!state.isPinnedToBottom)
        #expect(state.isScrolledUp)

        // User scrolls back to the bottom: re-pins and hides jump button.
        state.scrollPhaseChanged(interacting: true)
        state.updateGeometry(contentHeight: 1200, bottomInset: 0, visibleMaxY: 1185, containerHeight: 600)
        state.scrollPhaseChanged(interacting: false)
        #expect(state.isPinnedToBottom)
        #expect(!state.isScrolledUp)

        // Sending a message always re-pins even if scrolled up.
        state.scrollPhaseChanged(interacting: true)
        state.updateGeometry(contentHeight: 1200, bottomInset: 0, visibleMaxY: 700, containerHeight: 600)
        state.scrollPhaseChanged(interacting: false)
        #expect(!state.isPinnedToBottom)
        state.pinToBottom()
        #expect(state.isPinnedToBottom)
        #expect(!state.isScrolledUp)
    }

    @Test("@spec AGENT-6.313: When Agent Chat parses GitHub-Flavored Markdown replies, the application shall preserve task list checkboxes, callout blocks, horizontal rules, strikethrough, table alignments, and Ghostty-themed syntax highlighting for fenced code and diff blocks.")
    func richGFMBlocksAndSyntaxHighlighting() throws {
        let blocks = AgentChatMarkdown.blocks("""
        - [x] Ship scroll fix
        - [ ] Polish animations

        > [!WARNING]
        > Check contrast on light themes.

        ---

        Use ~~old~~ **new** formatting.

        | Left | Center | Right |
        | :--- | :---: | ---: |
        | a | b | 1 |
        """)
        #expect(blocks.map(\.kind) == [
            .taskItem(checked: true),
            .taskItem(checked: false),
            .callout(.warning),
            .divider,
            .paragraph,
            .table,
        ])
        #expect(String(blocks[2].text.characters) == "Check contrast on light themes.")
        let strikeRun = blocks[4].text.runs.first { $0.swiftUI.strikethroughStyle == .single }
        #expect(strikeRun != nil)
        #expect(blocks[5].tableAlignments == [.leading, .center, .trailing])

        let theme = GhosttyThemeColors.fallback
        let highlightedSwift = AgentChatSyntaxHighlighter.highlight(
            "let count = 42 // comment\nlet name = \"Graftty\"", language: "swift", theme: theme
        )
        let coloredRuns = highlightedSwift.runs.filter { $0.foregroundColor != nil }
        #expect(coloredRuns.count >= 4)

        let highlightedDiff = AgentChatSyntaxHighlighter.highlight(
            "@@ -1,2 +1,2 @@\n-old\n+new", language: "diff", theme: theme
        )
        #expect(highlightedDiff.runs.filter { $0.foregroundColor != nil }.count >= 3)
    }

    @Test("@spec AGENT-6.314: When an activity group contains file changes with diffs or graftty preview commands, Agent Chat shall surface expandable file diff summaries with addition and deletion counts and inline preview attachments, and shall separate user image attachments from message text.")
    func activityDiffsPreviewsAndUserAttachments() throws {
        let items = [
            AgentChatItem(
                id: "edit-1", turnID: "t", kind: .fileChange,
                text: "/repo/Sources/App.swift",
                detail: " let a = 1\n-let b = 2\n+let b = 3\n+let c = 4",
                isComplete: true
            ),
            AgentChatItem(
                id: "cmd-1", turnID: "t", kind: .command,
                text: "graftty preview '/repo/dist-tmp/mockup.html'",
                isComplete: true
            ),
        ]
        let row = try #require(AgentChatPresentation.rows(items, worktreePath: "/repo").first)
        #expect(row.fileDiffs.count == 1)
        #expect(row.fileDiffs[0].title == "Sources/App.swift")
        #expect(row.fileDiffs[0].diff.additions == 2)
        #expect(row.fileDiffs[0].diff.deletions == 1)
        #expect(row.previewAttachments.count == 1)
        #expect(row.previewAttachments[0].filename == "mockup.html")
        #expect(row.previewAttachments[0].displayPath == "dist-tmp/mockup.html")

        let content = AgentChatPresentation.userMessageContent("""
        Check this screenshot.

        Read the following attached images before working on this task:
        - /tmp/screen.png
        [image]
        """)
        #expect(content.text == "Check this screenshot.")
        #expect(content.attachments.count == 2)
        #expect(content.attachments[0].label == "screen.png")
        #expect(content.attachments[0].path == "/tmp/screen.png")
        #expect(content.attachments[1].label == "Image")
    }

    @Test func richMarkdownScrollAndDiffEdgeCases() {
        // Code blocks nested inside list items are preserved, and lists in callouts keep separators.
        let nested = AgentChatMarkdown.blocks("""
        1. Run the test:

           ```swift
           let ok = true
           ```

        > [!NOTE]
        > - First item
        > - Second item
        """)
        #expect(nested.map(\.kind) == [.numbered(1), .code("swift"), .callout(.note)])
        #expect(String(nested[2].text.characters).contains("First item\n• Second item"))

        // Non-gesture macOS scrollbar/wheel upward scroll unpins even when ScrollPhase is idle.
        var scroll = AgentChatScrollState()
        scroll.updateGeometry(contentHeight: 1200, topInset: 0, bottomInset: 0, visibleMaxY: 1200, containerHeight: 600)
        #expect(scroll.isPinnedToBottom)
        scroll.updateGeometry(contentHeight: 1200, topInset: 0, bottomInset: 0, visibleMaxY: 950, containerHeight: 600)
        #expect(!scroll.isPinnedToBottom)
        #expect(scroll.isScrolledUp)

        // Shell-wrapped preview commands unwrap `-lc` and ignore operators/redirections.
        #expect(AgentChatPresentation.previewCommandTargets(in: "/bin/zsh -lc 'graftty preview dist-tmp/a.html; echo ok'") == ["dist-tmp/a.html"])
        #expect(AgentChatPresentation.previewCommandTargets(in: "graftty preview a.html 2>/dev/null") == ["a.html"])

        // Error messages with hyphens are not misclassified as diffs, and deleted `-- flag` stays a deletion.
        let errorText = AgentChatDiff.parse("Edit failed:\n- file not found")
        #expect(!errorText.looksLikeUnifiedDiff)
        let cliDiff = AgentChatDiff.parse("@@ -1,1 +1,1 @@\n--- flag\n+++ flag")
        #expect(cliDiff.deletions == 1)
        #expect(cliDiff.additions == 1)

        // Rust lifetimes do not color the rest of the line as a string.
        let rust = AgentChatSyntaxHighlighter.highlight("fn f<'a>(x: &'a str) -> usize", language: "rust", theme: .fallback)
        #expect(String(rust.characters) == "fn f<'a>(x: &'a str) -> usize")
        let strRuns = rust.runs.filter { run in
            guard run.foregroundColor != nil else { return false }
            let text = String(rust[run.range].characters)
            return text.contains("'a>(x:")
        }
        #expect(strRuns.isEmpty)
    }
}
