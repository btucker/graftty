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
}

@Suite("@spec LAYOUT-2.284: While an agent is shown as a card, the application shall say in one line under its name what it is doing now, falling back to its role and, for a finished agent, its outcome, and shall list its earlier steps newest first only on the card that is on stage.")
struct AgentCardLeadTests {
    private func status(busy: Bool = false, done: Bool = false, result: String? = nil) -> AgentTileStatus {
        AgentTileStatus(needsInput: false, isBusy: busy, isCompleted: done, isCached: false, question: nil, result: result, statusLabel: "Running")
    }
    private let earlier = AgentMilestone(id: "s0", kind: .research, title: "Traced the stall")
    private let current = AgentMilestone(id: "s1", kind: .liveWorking, title: "Fixing the header tests")

    @Test func theCurrentStepLeadsThenTheRoleThenNothing() {
        #expect(AgentCard.lead(milestones: [earlier, current], role: "Reviews each round", status: status(busy: true)) == .step(current))
        #expect(AgentCard.lead(milestones: [], role: "Reviews each round", status: status(busy: true)) == .text("Reviews each round"))
        #expect(AgentCard.lead(milestones: [], role: nil, status: status(busy: true)) == .nothing)
    }

    @Test func aFinishedAgentLeadsWithItsOutcome() {
        #expect(AgentCard.lead(milestones: [current], role: "Reviews each round", status: status(done: true, result: "Proved the rail works"))
            == .text("Proved the rail works"))
    }

    @Test func earlierStepsShowOnlyOnTheStagedCard() {
        #expect(AgentCard.showsEarlierSteps(milestones: [earlier, current], isOnStage: true, status: status(busy: true)))
        #expect(!AgentCard.showsEarlierSteps(milestones: [earlier, current], isOnStage: false, status: status(busy: true)))
        #expect(!AgentCard.showsEarlierSteps(milestones: [current], isOnStage: true, status: status(busy: true)))
        #expect(!AgentCard.showsEarlierSteps(milestones: [earlier, current], isOnStage: true, status: status(done: true)))
    }
}

@Suite("@spec LAYOUT-2.286: While the sidebar shows agent cards, the application shall head them with the number of unfinished agents and, when any of them asks or has a result to review, how many wait on the user.")
struct AgentsSectionHeaderTests {
    @Test func countsAgentsAndThoseWaiting() {
        #expect(AgentsSectionHeader.title(agents: 3) == "Agents · 3")
        #expect(AgentsSectionHeader.title(agents: 0) == "Agents")
        #expect(AgentsSectionHeader.waitingLabel(2) == "2 waiting on you")
        #expect(AgentsSectionHeader.waitingLabel(0) == nil)
    }
}

struct AgentCardHeaderTests {
    @Test("@spec LAYOUT-2.273: While an agent card offers a Chat / Terminal switch, the application shall reserve the switch's whole width beside the agent's name and state, so neither is drawn under it.")
    func theNameAndStateStayClearOfTheSwitch() {
        #expect(AgentCard.headerTrailingInset(hasAccessory: false) == 0)
        #expect(AgentCard.headerTrailingInset(hasAccessory: true) >= AgentCard.accessoryWidth)
    }

}
