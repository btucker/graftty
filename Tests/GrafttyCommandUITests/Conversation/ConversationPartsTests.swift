import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

struct ConversationPartsTests {
    private func message(_ text: String, actor: ConversationActor = .agent, id: String = "m") -> ConversationRow {
        ConversationRow(id: id, content: .message(.init(id: id, actor: actor, body: .message(.init(text: text)))))
    }

    private func texts(_ parts: [ConversationPart]) -> [String] {
        parts.map { part in
            guard case .message(let record) = part.row.content, case .message(let message) = record.body else { return "" }
            return message.text
        }
    }

    private func split(_ row: ConversationRow, isOpen: Bool = false) -> [ConversationPart] {
        ConversationPart.parts(of: row, isOpen: isOpen)
    }

    private func table(rows: Int) -> String {
        (["| Name | Result |", "|---|---|"] + (0 ..< rows).map { "| row \($0) | passed \($0) |" }).joined(separator: "\n")
    }

    @Test("""
    @spec CHAT-4.2: When a message is too large to draw at once, the application shall split it between its paragraphs, code lines and table rows, and never inside one.
    """)
    func splitsBetweenBlocks() throws {
        let paragraphs = (0 ..< 40).map { "Paragraph \($0) " + String(repeating: "word ", count: 60) + "[link \($0)](https://example.com/\($0))" }
        let code = "```swift\n" + (0 ..< 200).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n```"
        let source = (paragraphs + [code, table(rows: 100)]).joined(separator: "\n\n")
        let parts = split(message(source))
        #expect(parts.count > 10)

        let whole = AgentChatMarkdown.blocks(source)
        let pieces = texts(parts).map(AgentChatMarkdown.blocks)
        func plain(_ blocks: [AgentChatMarkdown.Block]) -> [String] {
            blocks.filter { $0.kind == .paragraph }.map { String($0.text.characters) }
        }
        #expect(plain(pieces.flatMap { $0 }) == plain(whole))
        let codeLines = pieces.flatMap { $0 }.filter { $0.kind == .code("swift") }.map { String($0.text.characters) }
        #expect(codeLines.count > 1)
        #expect(codeLines.joined(separator: "\n") == (0 ..< 200).map { "let value\($0) = \($0)" }.joined(separator: "\n"))
        let tables = pieces.flatMap { $0 }.filter { $0.kind == .table }
        #expect(tables.count > 1)
        #expect(tables.allSatisfy { String($0.tableRows[0][0].characters) == "Name" })
        #expect(tables.flatMap { $0.tableRows.dropFirst() }.map { String($0[0].characters) } == (0 ..< 100).map { "row \($0)" })
    }

    @Test func partsOfOneTableShareTheirColumnWidths() {
        let parts = split(message(table(rows: 100)))
        let widths = parts.compactMap { part -> [Double]? in
            if case .table(let widths, _, _) = part.place.join { widths } else { nil }
        }
        #expect(widths.count == parts.count)
        #expect(Set(widths).count == 1)
        #expect(widths.first?.count == 2)
    }

    @Test func codePartsKnowWhichSidesJoin() {
        let parts = split(message("```\n" + (0 ..< 150).map(String.init).joined(separator: "\n") + "\n```"))
        #expect(parts.first?.place.join == .code(above: false, below: true))
        #expect(parts.last?.place.join == .code(above: true, below: false))
    }

    @Test func codeThatContainsFencesStaysOneLanguage() {
        let inner = (0 ..< 150).map { $0 == 70 ? "```" : "line \($0)" }.joined(separator: "\n")
        let blocks = texts(split(message("````md\n\(inner)\n````"))).flatMap(AgentChatMarkdown.blocks)
        #expect(blocks.allSatisfy { $0.kind == .code("md") })
        #expect(blocks.map { String($0.text.characters) }.joined(separator: "\n") == inner)
    }

    @Test func everyPartKeepsTheLinksDefinedElsewhere() {
        let body = (0 ..< 30).map { "See [the page][docs] \($0). " + String(repeating: "word ", count: 60) }.joined(separator: "\n\n")
        let parts = split(message(body + "\n\n[docs]: https://example.com/docs\n"))
        #expect(parts.count > 1)
        for text in texts(parts) {
            for block in AgentChatMarkdown.blocks(text) {
                #expect(block.text.runs.contains { $0.link == URL(string: "https://example.com/docs") })
            }
        }
    }

    @Test func aLineThatOnlyLooksLikeALinkDefinitionIsShownOnce() {
        let body = (0 ..< 30).map { "Paragraph \($0) " + String(repeating: "word ", count: 60) }.joined(separator: "\n\n")
        let parts = split(message("[Note]: the build is slow today\n\n" + body))
        #expect(parts.count > 1)
        #expect(texts(parts).filter { $0.contains("the build is slow today") }.count == 1)
    }

    @Test func aTableRightBelowTextStillSplits() {
        let source = (0 ..< 30).map { "Paragraph \($0) " + String(repeating: "word ", count: 60) }.joined(separator: "\n\n")
            + "\n\nThe results:\n" + table(rows: 100) + "\n\nThat is all."
        let parts = split(message(source))
        #expect(parts.count > 10)
        let blocks = texts(parts).flatMap(AgentChatMarkdown.blocks)
        #expect(blocks.filter { String($0.text.characters) == "The results:" }.count == 1)
        #expect(blocks.flatMap { $0.tableRows.dropFirst() }.map { String($0[0].characters) } == (0 ..< 100).map { "row \($0)" })
    }

    @Test func aPartOfACodeBlockKnowsTheWholeBlock() {
        let code = ((0 ..< 60).map { "line \($0)" } + ["}"]).joined(separator: "\n")
        let source = "Close it with }\n\n```\n\(code)\n```"
        let parts = split(message(source))
        #expect(parts.count == 3)
        for index in 1 ... 2 { #expect(ConversationMarkdownParts.wholeCode(at: index, in: source) == code) }
    }

    @Test func aGrowingMessageKeepsTheEarlierPartsUnchanged() {
        let paragraphs = (0 ..< 40).map { "Paragraph \($0) " + String(repeating: "word ", count: 60) }
        let before = split(message(paragraphs[..<30].joined(separator: "\n\n")))
        let after = split(message(paragraphs.joined(separator: "\n\n")))
        #expect(before.first?.id == "m")
        #expect(after.prefix(before.count - 1).map(\.row) == before.dropLast().map(\.row))
        #expect(Set(after.map(\.id)).count == after.count)
    }

    @Test func anythingShortOrYourOwnStaysWhole() {
        #expect(split(message("Fixed.")).map(\.id) == ["m"])
        let long = (0 ..< 80).map { "Line \($0) of a long paste" }.joined(separator: "\n\n")
        #expect(split(message(long, actor: .user)).count == 1)
        #expect(split(message(String(repeating: "x", count: 70_000))).count == 1)
    }

    @Test func openStepsSplitAndClosedOnesDoNot() {
        let steps = (0 ..< 2_000).map { ConversationRecord(id: "s\($0)", actor: .agent, body: .step(.init(tool: "Bash", command: "echo \($0)", state: .finished))) }
        let row = ConversationRow(id: "r", content: .steps(.init(steps: steps, changedFiles: 2)))
        #expect(split(row).count == 1)
        let parts = split(row, isOpen: true)
        #expect(parts.first?.id == "r")
        #expect(parts.first?.row == row)
        let shown = parts.dropFirst().flatMap { part -> [String] in
            guard case .steps(let group) = part.row.content else { return [] }
            return group.steps.map(\.id)
        }
        #expect(shown == steps.map(\.id))
        #expect(parts.allSatisfy { $0.place.rowID == "r" })
        #expect(parts.filter(\.place.isLast).map(\.id) == [parts.last?.id])
    }

    @Test func aShortColumnKeepsRoomForItsWords() {
        let weights = [4, 90, 5].map(ConversationMarkdownParts.columnWeight)
        let width = 500 * weights[0] / weights.reduce(0, +) - ConversationMetrics.cellPadding.trailing
        #expect(width > 40, "Four letters of body text take about 36 points")
    }

    @Test func remarksStayBetweenTheStepsTheyWereMadeBetween() {
        func at(_ seconds: Double) -> Date { .init(timeIntervalSinceReferenceDate: seconds) }
        func step(_ id: String, _ seconds: Double) -> ConversationRecord { .init(id: id, actor: .agent, at: at(seconds), body: .step(.init(tool: "Bash", state: .finished))) }
        func say(_ id: String, _ seconds: Double?) -> ConversationRecord { .init(id: id, actor: .agent, at: seconds.map(at), body: .message(.init(text: id))) }
        let group = ConversationStepGroup(steps: [step("s1", 1), step("s2", 3), step("s3", 5)], notes: [say("n1", 2), say("n2", 4), say("n3", nil)])
        #expect(group.entries.map(\.id) == ["s1", "n1", "s2", "n2", "s3", "n3"])
        let shown = split(.init(id: "r", content: .steps(group)), isOpen: true).dropFirst().flatMap { part -> [String] in
            if case .steps(let group) = part.row.content { group.entries.map(\.id) } else { [] }
        }
        #expect(shown == group.entries.map(\.id))
    }

    @Test func anOpenStepShowsItsPiecesBelowItsOwnLine() throws {
        let steps = (0 ..< 5).map { ConversationRecord(id: "s\($0)", actor: .agent, body: .step(.init(tool: "Bash", command: "echo \($0)", state: .finished))) }
        let output = (0 ..< 500).map { ConversationTerminalText.Line(runs: [.init(text: "line \($0)")]) }
        let parts = ConversationPart.parts(of: .init(id: "r", content: .steps(.init(steps: steps))), isOpen: true, outputs: ["s1": .text(output)])
        func ids(_ part: ConversationPart) -> [String] { if case .steps(let group) = part.row.content { group.steps.map(\.id) } else { [] } }
        #expect(ids(parts[1]) == ["s0", "s1"])
        #expect(parts.last.map(ids) == ["s2", "s3", "s4"])
        let details = parts.filter { $0.place.detail != nil }
        #expect(details.first?.place.detail == .command("echo 1"))
        let shown = details.dropFirst().flatMap { part -> [ConversationTerminalText.Line] in
            if case .text(let lines)? = part.place.detail { return lines }
            return []
        }
        #expect(shown == output)
        #expect(details.first?.place.join == .code(above: false, below: true))
        #expect(details.last?.place.join == .code(above: true, below: false))
    }

    @Test func aNewPartLeavesTheEarlierOnesAlone() {
        let paragraphs = (0 ..< 40).map { "Paragraph \($0) " + String(repeating: "word ", count: 60) }
        let before = split(message(paragraphs[..<20].joined(separator: "\n\n")))
        let after = split(message(paragraphs.joined(separator: "\n\n")))
        #expect(after.count > before.count)
        #expect(after.prefix(before.count - 1) == before.dropLast())
    }
}
