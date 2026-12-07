import Foundation
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

struct AgentChatPresentationTests {
    private func item(_ id: String, _ kind: AgentChatItem.Kind, turn: String? = "turn", complete: Bool = true) -> AgentChatItem {
        AgentChatItem(id: id, turnID: turn, kind: kind, text: id, isComplete: complete)
    }

    @Test("@spec AGENT-6.196: When agent Chat displays consecutive reasoning, command, tool, or file-change items from the same turn, the application shall group them into expandable work details without reordering messages, hiding notices, or combining distinct turns.")
    func activityKeepsConversationOrderAndTurnBoundaries() {
        let items = [item("u", .user), item("r", .reasoning), item("c", .command),
                     item("a", .agent), item("f", .fileChange), item("n", .notice),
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

    @Test func activityIdentitySurvivesStreamingAndMissingTurnsStaySeparate() {
        let first = item("command", .command, complete: false)
        let initial = AgentChatPresentation.rows([first])
        let updated = AgentChatPresentation.rows([item("command", .command), item("tool", .tool)])
        #expect(initial.first?.id == updated.first?.id)
        #expect(initial.first?.items.first?.isComplete == false)
        #expect(updated.first?.items.first?.isComplete == true)
        #expect(AgentChatPresentation.rows([item("1", .tool, turn: nil), item("2", .tool, turn: nil)]).count == 2)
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
