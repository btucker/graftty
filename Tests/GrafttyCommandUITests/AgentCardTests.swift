import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@Suite("@spec LAYOUT-2.270: While the sidebar lists a worktree's agents, the application shall place each agent's card after the card of the agent that started it, indented one level and at most two, keep the order of agents with the same starter, put an agent whose starter has no card at the top level, and let a card be moved only among cards at the same level under the same starter.")
struct AgentCardTreeTests {
    private let parents = ["reviewer": "claude", "spike": "claude", "helper": "reviewer", "deep": "helper", "orphan": "gone"]

    @Test func childrenFollowTheirStarter() {
        let entries = AgentCardTree.ordered(all) { parents[$0] }
        #expect(entries.map(\.id) == ["codex", "claude", "spike", "reviewer", "helper", "deep", "orphan"])
        #expect(entries.map(\.depth) == [0, 0, 1, 1, 2, 2, 0])
        #expect(entries.last?.orphanedFrom == "gone")
        #expect(entries.dropLast().allSatisfy { $0.orphanedFrom == nil })
    }

    @Test func aCycleStillGivesEveryAgentACard() {
        let entries = AgentCardTree.ordered(["a", "b"]) { $0 == "a" ? "b" : "a" }
        #expect(Set(entries.map(\.id)) == ["a", "b"])
    }

    private let all = ["codex", "spike", "claude", "helper", "reviewer", "deep", "orphan"]

    @Test func cardsMoveOnlyAmongSiblings() {
        #expect(AgentCardTree.canMove("spike", relativeTo: "reviewer", among: all) { parents[$0] })
        #expect(AgentCardTree.canMove("codex", relativeTo: "claude", among: all) { parents[$0] })
        #expect(!AgentCardTree.canMove("spike", relativeTo: "codex", among: all) { parents[$0] })
        #expect(!AgentCardTree.canMove("spike", relativeTo: "spike", among: all) { parents[$0] })
    }

    @Test func aCardWhoseStarterHasNoCardMovesAmongTheTopLevelCards() {
        let cards = ["codex", "claude", "orphan"]
        #expect(AgentCardTree.canMove("orphan", relativeTo: "codex", among: cards) { parents[$0] })
        #expect(AgentCardTree.canMove("claude", relativeTo: "orphan", among: cards) { parents[$0] })
        #expect(!AgentCardTree.canMove("spike", relativeTo: "orphan", among: cards + ["spike"]) { parents[$0] })
    }
}

@Suite("@spec LAYOUT-2.269: While an agent is shown as a card in the sidebar, the application shall show its clean handle, its state in a word and its role, show a finished agent's result where a role is missing, name what started a top-level agent, and show the milestone stepper or conversation map only for an unfinished agent.")
struct AgentCardTextTests {
    private func status(asking: Bool = false, busy: Bool = false, done: Bool = false, result: String? = nil) -> AgentTileStatus {
        AgentTileStatus(needsInput: asking, isBusy: busy, isCompleted: done, isCached: false, question: "Which one?",
                        result: result, statusLabel: "Running")
    }

    @Test func theStateIsOneWord() {
        #expect(status(asking: true, busy: true).word == "asking you")
        #expect(status(busy: true).word == "working")
        #expect(status().word == "idle")
        #expect(status(done: true).word == "finished")
    }

    @Test func theSecondLineIsTheRoleOrAFinishedResult() {
        #expect(AgentCard.detail(role: "Reviews each round", status: status(busy: true)) == "Reviews each round")
        #expect(AgentCard.detail(role: nil, status: status(busy: true)) == nil)
        #expect(AgentCard.detail(role: nil, status: status(done: true, result: "Proved the rail works")) == "Proved the rail works")
    }

    @Test func onlyTopLevelCardsNameTheirStarter() {
        #expect(AgentCard.starterLabel(startedBy: "main", depth: 0) == "Started by main")
        #expect(AgentCard.starterLabel(startedBy: "Claude", depth: 1) == nil)
        #expect(AgentCard.starterLabel(startedBy: nil, depth: 0) == nil)
    }

    @Test func theStepperAndMapNeedALiveAgent() {
        let step = AgentMilestone(id: "s1", kind: .liveWorking, title: "Working…")
        #expect(AgentCard.showsStepper(milestones: [step], status: status(busy: true)))
        #expect(!AgentCard.showsStepper(milestones: [], status: status(busy: true)))
        #expect(!AgentCard.showsStepper(milestones: [step], status: status(done: true)))
        #expect(AgentCard.showsMap(hasMap: true, status: status(busy: true)))
        #expect(!AgentCard.showsMap(hasMap: false, status: status(busy: true)))
        #expect(!AgentCard.showsMap(hasMap: true, status: status(done: true)))
    }

    @Test func aMapWithNoLocatedMessageIsNotDrawn() {
        #expect(!AgentCard.hasLocatedMessages(nil))
        #expect(!AgentCard.hasLocatedMessages(ScrollbackMap(totalRows: 400, marks: [])))
        #expect(AgentCard.hasLocatedMessages(ScrollbackMap(totalRows: 400, marks: [.init(row: 3, kind: .input, eventID: "a")])))
    }
}

struct AgentCardHeaderTests {
    @Test("@spec LAYOUT-2.273: While an agent card offers a Chat / Terminal switch, the application shall reserve the switch's whole width beside the agent's name and state, so neither is drawn under it.")
    func theNameAndStateStayClearOfTheSwitch() {
        #expect(AgentCard.headerTrailingInset(hasAccessory: false) == 0)
        #expect(AgentCard.headerTrailingInset(hasAccessory: true) >= AgentCard.accessoryWidth)
    }

    @Test("@spec LAYOUT-2.274: While the pointer is over an agent card's name and role, the application shall treat it as over no message, so a click there stages the agent without moving its terminal.")
    func thePointerOverTheNameIsOverNoMessage() {
        #expect(AgentCard.mapPoint(CGPoint(x: 40, y: 12)) == nil)
        #expect(AgentCard.mapPoint(CGPoint(x: 40, y: AgentCard.headerHeight - 1)) == nil)
        #expect(AgentCard.mapPoint(CGPoint(x: 40, y: AgentCard.headerHeight + 8)) == CGPoint(x: 40, y: AgentCard.headerHeight + 8))
        #expect(AgentCard.mapPoint(nil) == nil)
    }
}
