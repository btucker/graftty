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

@Suite("@spec LAYOUT-2.269: While an agent is shown as a card in the sidebar, the application shall show its clean handle, its state in a word and its role, show a finished agent's result where a role is missing, name what started a top-level agent, and show the milestone stepper only for an unfinished agent.")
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

@Suite("@spec LAYOUT-2.302: While an agent is shown as a card, the application shall say in one line under its name what it is doing now, falling back to its role and, for a finished agent, its outcome, and shall list its earlier steps newest first only on the card that is on stage.")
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

    @Test func aFinishedAgentThatLeftNoResultLeadsWithItsRole() {
        // The state word already says it finished: its status label must not stand in for an outcome.
        #expect(AgentCard.lead(milestones: [], role: "Reviews each round", status: status(done: true)) == .text("Reviews each round"))
        #expect(AgentCard.lead(milestones: [], role: nil, status: status(done: true)) == .text("Running"))
    }

    @Test func onlyStatesTheHaloCannotShowAreSaidInWords() {
        #expect(!AgentCard.showsStateWord(status(busy: true)))
        #expect(!AgentCard.showsStateWord(status()))
        #expect(AgentCard.showsStateWord(status(done: true)))
        #expect(AgentCard.showsStateWord(AgentTileStatus(needsInput: true, isBusy: false, isCompleted: false, isCached: false,
                                                         question: "Ship?", result: nil, statusLabel: "Running")))
        #expect(AgentCard.showsStateWord(AgentTileStatus(needsInput: false, isBusy: false, isCompleted: false, isCached: true,
                                                         question: nil, result: nil, statusLabel: "Running")))
    }

    @Test func earlierStepsShowOnlyOnTheStagedCard() {
        #expect(AgentCard.showsEarlierSteps(milestones: [earlier, current], isOnStage: true, status: status(busy: true)))
        #expect(!AgentCard.showsEarlierSteps(milestones: [earlier, current], isOnStage: false, status: status(busy: true)))
        #expect(!AgentCard.showsEarlierSteps(milestones: [current], isOnStage: true, status: status(busy: true)))
        #expect(!AgentCard.showsEarlierSteps(milestones: [earlier, current], isOnStage: true, status: status(done: true)))
    }
}

@Suite("@spec LAYOUT-2.304: While the sidebar shows agent cards, the application shall head them with the number of unfinished agents and, when any of them asks or has a result to review, how many wait on the user.")
struct AgentsSectionHeaderTests {
    @Test func countsAgentsAndThoseWaiting() {
        #expect(AgentsSectionHeader.title(agents: 3) == "Agents · 3")
        #expect(AgentsSectionHeader.title(agents: 0) == "Agents")
        #expect(AgentsSectionHeader.waitingLabel(2) == "2 waiting on you")
        #expect(AgentsSectionHeader.waitingLabel(0) == nil)
    }
}

@Suite("@spec LAYOUT-2.306: While an agent has no name of its own, the application shall ask Apple Intelligence on the viewing device for a name of at most four words from the agent's role and terminal title, and shall show the terminal title or starting name until one arrives or when none can be made.")
struct AgentNameSuggestionTests {
    @Test func onlyAnUnnamedAgentWithSomethingToSayIsNamed() {
        #expect(AgentNameSuggestion.prompt(title: "✳ Fix the phone header tests", agentName: "Agent 4", provider: "codex", role: nil)
            == "Terminal title: Fix the phone header tests")
        #expect(AgentNameSuggestion.prompt(title: "✳ Fix the phone header tests", agentName: "Agent 4", provider: "codex",
                                           role: "Reviews each round before it is pushed") == "Role: Reviews each round before it is pushed")
        #expect(AgentNameSuggestion.prompt(title: "Graftty agent session ready", agentName: "Agent 6", provider: "antigravity", role: nil) == nil)
        #expect(AgentNameSuggestion.prompt(title: "✳ Anything", agentName: "Code reviewer", provider: "codex", role: "Reviews") == nil)
        #expect(AgentNameSuggestion.prompt(title: "graftty — zsh", agentName: "Agent 4", provider: "codex", role: nil) == nil)
        #expect(AgentNameSuggestion.prompt(title: "Fix the build", agentName: nil, provider: nil, role: nil) == nil)
        #expect(AgentCardIdentity.heading(title: "Terminal", agentName: nil, provider: nil, isPrimary: false).primary == "Terminal")
    }

    @Test func aReplyThatIsNotAShortNameIsRefused() {
        #expect(AgentNameSuggestion.normalized("\"Card layout reviewer.\"\nIt reviews cards.") == "Card layout reviewer")
        #expect(AgentNameSuggestion.normalized("An agent that reviews every round of layout changes") == nil)
        #expect(AgentNameSuggestion.normalized("  ") == nil)
        #expect(AgentNameSuggestion.normalized("round reviewer") == "Round reviewer")
    }

    @Test func aNameIsMadeOnceAndAnUnavailableModelIsAskedAgain() async {
        let calls = Calls()
        let provider = AgentNameProvider { _ in
            await calls.next() == 1 ? nil : "Round reviewer"
        }
        #expect(await provider.name(for: "Role: Reviews each round") == nil)
        #expect(await provider.name(for: "Role: Reviews each round") == "Round reviewer")
        #expect(await provider.name(for: "Role: Reviews each round") == "Round reviewer")
        #expect(await calls.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func aCardThatMovedOnWhileWaitingIsNotGivenTheOldPromptsName() async {
        let gate = Gate()
        let provider = AgentNameProvider { _ in
            await gate.wait()
            return "Round reviewer"
        }
        let asked = Task { await provider.name(for: "Role: Reviews each round") }
        await gate.entered()
        // The card's prompt changed: SwiftUI cancels the task that asked for the old one.
        asked.cancel()
        await gate.open()
        #expect(await asked.value == nil)
        #expect(await provider.name(for: "Role: Reviews each round") == "Round reviewer")
    }

    private actor Gate {
        private var isOpen = false
        private var hasEntered = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var watching: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            hasEntered = true
            watching.forEach { $0.resume() }
            watching = []
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        }

        func entered() async {
            if !hasEntered { await withCheckedContinuation { watching.append($0) } }
        }

        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    @Test func aNewTerminalTitleDoesNotRenameAnAgent() async {
        let calls = Calls()
        let provider = AgentNameProvider { prompt in
            _ = await calls.next()
            return prompt.contains("header") ? "Header tester" : "Something else"
        }
        #expect(await provider.name(for: "Terminal title: Fix the header tests", agent: "a1") == "Header tester")
        #expect(await provider.name(for: "Terminal title: Run the linter", agent: "a1") == "Header tester")
        #expect(await calls.count == 1)
        // A role is steadier than a title, so it names the agent once more.
        #expect(await provider.name(for: "Role: Lints each change", agent: "a1") == "Something else")
        #expect(await provider.name(for: "Terminal title: Run the linter", agent: "a2") == "Something else")
        #expect(await calls.count == 3)
    }

    private actor Calls {
        var count = 0
        func next() -> Int { count += 1; return count }
    }
}

@Suite("@spec LAYOUT-2.307: While the terminal theme is light, the sidebar shall draw its secondary text, card borders and attention labels darker than it does on a dark theme, so they stay readable on a pale background.")
struct AgentSidebarInkTests {
    @Test func secondaryTextIsDarkerOnALightTheme() {
        for level in [0.4, 0.42, 0.5, 0.6, 0.7] {
            #expect(AgentSidebarInk.opacity(level, isDark: true) == level)
            #expect(AgentSidebarInk.opacity(level, isDark: false) > level)
            #expect(AgentSidebarInk.opacity(level, isDark: false) <= 1)
        }
        // The order of emphasis survives.
        #expect(AgentSidebarInk.opacity(0.4, isDark: false) < AgentSidebarInk.opacity(0.7, isDark: false))
    }

    @Test func aCardsOutlineIsStrongerOnALightTheme() {
        #expect(AgentSidebarInk.border(isOnStage: false, isDark: false) > AgentSidebarInk.border(isOnStage: false, isDark: true))
        #expect(AgentSidebarInk.border(isOnStage: true, isDark: false) > AgentSidebarInk.border(isOnStage: false, isDark: false))
    }
}

@Suite("@spec LAYOUT-2.308: While the sidebar shows an agent's steps, the application shall colour them as the terminal's scrollback rail colours its marks: the rail's orange for the user's own prompts, the rail's teal for the agent's steps, red for failed checks, and green only for code changes.")
struct AgentMilestonePaletteTests {
    @Test(arguments: [true, false])
    func stepsShareTheRailsColours(isDark: Bool) {
        let rail = ScrollbackMapPalette(scheme: isDark ? .dark : .light)
        #expect(AgentMilestonePalette.orange(isDark: isDark) == rail.input)
        #expect(AgentMilestonePalette.teal(isDark: isDark) == rail.peer)
        #expect(AgentMilestonePalette.green(isDark: isDark) != rail.peer)
    }
}

@Suite("@spec LAYOUT-2.309: While an agent is working or asking, the application shall draw a steady halo round its card in the sidebar in the colour of the one round its logo in the worktree's logo stack, blue while it works and orange while it asks, and shall keep the staged card's own bright outline and lifted fill with the halo just inside it.")
struct AgentStatusHaloTests {
    @Test(arguments: [true, false])
    func theHaloFollowsTheAgentsState(isDark: Bool) {
        #expect(AgentStatusHalo.color(.asking, isDark: isDark) == AgentStatusDot.asking)
        #expect(AgentStatusHalo.color(.working, isDark: isDark) == AgentStatusDot.working(isDark: isDark))
        #expect(AgentStatusHalo.color(nil, isDark: isDark) == nil)
    }
}

@Suite("@spec LAYOUT-2.310: While the pointer rests on an agent's logo in a worktree's logo stack on Mac, the application shall show that agent's card, with its earlier steps and any request, in a popover beside the logo.")
struct AgentCardPreviewTests {
    @Test func theCardIsBuiltFromWhatTheWorktreesRowKnows() {
        var lead = AgentSessionInfo(id: "lead", name: "Lead", provider: "claude", status: "running", sessionName: "s1")
        lead.isPrimary = true
        lead.nowSummary = "Fixing the header tests"
        lead.milestones = [.init(id: UUID(), timestamp: 100, title: "Traced the stall", completed: "", decisions: [], isExplicitEntry: true, agentID: "lead")]
        var helper = AgentSessionInfo(id: "helper", name: "Agent 4", provider: "codex", status: "running", sessionName: "s2")
        helper.isPrimary = false
        let row = WorktreePanes(path: "/wt", displayName: "wt", repoDisplayName: "Project", displayBranch: "wt", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5,
                left: .leaf(sessionName: "s1", title: "lead", attentionText: nil, isBusy: true, attentionSource: nil),
                right: .leaf(sessionName: "s2", title: "helper", attentionText: nil, isBusy: false, attentionSource: nil)),
            agents: [lead, helper])
        let context = SidebarWorktreeContext(worktree: row)
        let logos = AgentLogo.logos(in: context, isCached: false)
        let steps = AgentCardPreview.milestones(context: context, logo: logos[0])
        #expect(steps.map(\.title) == ["Traced the stall", "Fixing the header tests"])
        #expect(steps.last?.kind == .liveWorking)
        // Another agent's card does not borrow the lead's steps.
        #expect(AgentCardPreview.milestones(context: context, logo: logos[1]).allSatisfy { $0.title != "Traced the stall" })
    }
}

struct AgentCardHeaderTests {
    @Test("@spec LAYOUT-2.273: While an agent card offers a Chat / Terminal switch, the application shall reserve the switch's whole width beside the card's first line, which names the agent's runner with its logo above the agent's name and says the agent's state in words only while it asks, sleeps or has finished, so nothing is drawn under the switch.")
    func theNameAndStateStayClearOfTheSwitch() {
        #expect(AgentCard.runnerLabel(provider: "claude", isPrimary: true) == "Claude · lead")
        #expect(AgentCard.runnerLabel(provider: "codex", isPrimary: false) == "Codex")
        #expect(AgentCard.runnerLabel(provider: nil, isPrimary: false) == nil)
        #expect(AgentCard.headerTrailingInset(hasAccessory: false) == 0)
        #expect(AgentCard.headerTrailingInset(hasAccessory: true) >= AgentCard.accessoryWidth)
    }

}
