import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

/// The rules live in `chat-activity-rows.json`, which `web-client/src/chat/status.test.ts` reads too.
@Suite("@spec AGENT-6.381: When Agent Chat shows a command, file edit or other tool call, the application shall say that it happened only when its provider reported a result, shall say that the agent wants to do it while its approval is pending, and shall otherwise say that it is running, failed, was declined, was interrupted or is unfinished.")
struct AgentChatStepStatusTests {
    private struct Fixture: Decodable {
        struct Case: Decodable {
            let name: String
            let turnState: AgentChatTurnState
            /// Kind, text, and `done`, `open`, `waiting` or an outcome.
            let items: [[String]]
            let headline: String
            let statuses: [String]
        }
        let worktreePath: String
        let progress: [Case]
    }

    private func snapshot(
        _ items: [AgentChatItem], waiting: [String] = [], turnState: AgentChatTurnState = .active
    ) -> AgentChatSnapshot {
        AgentChatSnapshot(
            binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), items: items, turnState: turnState,
            requests: waiting.map {
                AgentChatPendingRequest(id: "r-" + $0, kind: .other, summary: "", canAnswerInChat: true, itemID: $0)
            })
    }

    @Test func rowsStateOnlyWhatIsKnown() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("GrafttyProtocolTests/Fixtures/chat-activity-rows.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        #expect(!fixture.progress.isEmpty)
        for sample in fixture.progress {
            let items = try sample.items.enumerated().map { index, row in
                let words = row[2].split(separator: " ").map(String.init)
                return AgentChatItem(
                    id: String(index), turnID: "t", kind: try #require(AgentChatItem.Kind(rawValue: row[0])), text: row[1],
                    isComplete: !words.contains("open") && !words.contains("waiting"),
                    outcome: words.compactMap(AgentChatItem.Outcome.init(rawValue:)).first)
            }
            let waiting = sample.items.indices.filter { sample.items[$0][2] == "waiting" }.map(String.init)
            let snapshot = snapshot(items, waiting: waiting, turnState: sample.turnState)
            let row = try #require(AgentChatPresentation.rows(items, worktreePath: fixture.worktreePath).last)
            let progress = row.progress(in: snapshot, isCurrentTurn: true)
            #expect(progress.headline == sample.headline, Comment(rawValue: sample.name))
            #expect(row.steps.map { String(describing: progress.statuses[$0.id] ?? .done) } == sample.statuses,
                    Comment(rawValue: sample.name))
        }
    }

    @Test func aCommandWithNoResultIsNotCalledRan() throws {
        let command = AgentChatItem(id: "c", turnID: "t", kind: .command, text: "psql -f drop.sql", isComplete: false)
        let row = try #require(AgentChatPresentation.rows([command]).first)
        #expect(row.summary == "Command unfinished: psql -f drop.sql")
        // An earlier turn's command cannot be running now.
        #expect(row.progress(in: snapshot([command]), isCurrentTurn: false).headline == row.summary)
        #expect(row.progress(in: snapshot([command]), isCurrentTurn: true).statuses == ["c": .running])
    }

    /// A provider can report an active turn before it withdraws or reports the request.
    @Test func aStepThatWaitsOrWasDeclinedIsNotTheCurrentStep() throws {
        var command = AgentChatItem(id: "c", turnID: "t", kind: .command, text: "make", isComplete: false)
        let row = try #require(AgentChatPresentation.rows([command]).first)
        #expect(row.currentStep(in: snapshot([command])) == command)
        #expect(row.currentStep(in: snapshot([command], waiting: ["c"])) == nil)
        command.outcome = .declined
        #expect(try #require(AgentChatPresentation.rows([command]).first).currentStep(in: snapshot([command])) == nil)
    }

    /// Antigravity reports no turn IDs, so only the message says that it joined the running turn.
    @Test(arguments: [true, nil])
    func aMessageSentMidTurnDoesNotEndTheTurn(isSteer: Bool?) throws {
        let items = [
            AgentChatItem(id: "u", turnID: nil, kind: .user, text: "Go", isComplete: true),
            AgentChatItem(id: "c", turnID: nil, kind: .command, text: "make", isComplete: false),
            AgentChatItem(id: "s", turnID: nil, kind: .user, text: "Lint too", isComplete: true, isSteer: isSteer),
        ]
        let rows = AgentChatPresentation.rows(items)
        let progress = rows[1].progress(in: snapshot(items), isCurrentTurn: rows[1].turn == rows[2].turn)
        #expect(progress.headline == (isSteer == true ? "Running make" : "Command unfinished: make"))
    }

    @Test func assistiveTechnologiesHearTheStatusOfAStep() {
        func label(_ status: AgentChatPresentation.StepStatus, _ kind: AgentChatItem.Kind, _ text: String) -> String {
            status.label(for: AgentChatItem(id: "i", turnID: nil, kind: kind, text: text, isComplete: true))
        }
        #expect(label(.waiting, .command, "ls") == "Wants to run ls")
        #expect(label(.declined, .fileChange, "A.swift\nB.swift") == "Edit declined: A.swift, B.swift")
        #expect(label(.failed, .tool, "Read a.txt") == "Read failed: a.txt")
        #expect(label(.unfinished, .tool, "Asked a question") == "Asked a question")
        #expect(label(.done, .command, "ls") == "ls")
        #expect(label(.unfinished, .reasoning, "Hm") == "Hm")
    }
}
