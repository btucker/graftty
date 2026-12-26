import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@Suite("@spec LAYOUT-2.300: While an active agent is shown as a card in the sidebar, the application shall build a chronological milestone stepper of up to three visible steps with an inline count for earlier milestones, encode code-change magnitude logarithmically on milestones with line diffs, weave pull request landmarks without duplicating nearby checkpoints, fall back to prompt and response gists when no explicit milestones exist, and append the agent's live working, asking, or idle state.")
struct AgentMilestoneBuilderTests {
    private func status(asking: Bool = false, busy: Bool = false, done: Bool = false, question: String? = nil) -> AgentTileStatus {
        AgentTileStatus(needsInput: asking, isBusy: busy, isCompleted: done, isCached: false,
                        question: question, result: nil, statusLabel: "Running")
    }

    @Test func mergesCheckpointsForgeLandmarksAndLiveWorkingStep() {
        let cp1 = WorktreeBrief.Checkpoint(id: UUID(), timestamp: 100, title: "Traced WebKit stall",
                                           completed: "No code edits.", decisions: [], isExplicitEntry: true,
                                           agentID: "lead", insertions: 0, deletions: 0)
        let cp2 = WorktreeBrief.Checkpoint(id: UUID(), timestamp: 200, title: "Host locates card maps",
                                           completed: "Added RPC.", decisions: [], isExplicitEntry: true,
                                           agentID: "lead", insertions: 310, deletions: 64)
        let cp3 = WorktreeBrief.Checkpoint(id: UUID(), timestamp: 300, title: "Review fixes pushed",
                                           completed: "Two tests failed.", decisions: [], isExplicitEntry: true,
                                           agentID: "lead", insertions: 84, deletions: 42)
        // Within 90s of cp3: enriches cp3 rather than duplicating.
        let failedPush = ForgeEvent(id: UUID(), kind: .pushed, timestamp: 320, number: 905,
                                    title: "Sidebar", commit: "9a1e3c0123", checks: "failure")
        let steps = AgentMilestoneBuilder.build(
            agentID: "lead", isPrimary: true, status: status(busy: true),
            nowSummary: "Fixed phone-header tests; CI running", nowUpdatedAt: 400,
            agentMilestones: [cp1, cp2, cp3], briefHistory: [cp2, cp3],
            forge: [failedPush], uncommittedChurn: .init(insertions: 42, deletions: 12)
        )

        #expect(steps.count == 4)
        #expect(steps[0].kind == .research && !steps[0].hasDiff)
        #expect(steps[1].kind == .code && steps[1].insertions == 310 && steps[1].deletions == 64)
        #expect(steps[2].kind == .forge(failed: true, pending: false))
        #expect(steps[2].forgeLabel == "↑ 9a1e3c0")
        #expect(steps[3].kind == .liveWorking && steps[3].isLiveDiff && steps[3].insertions == 42)

        let collapsed = AgentMilestoneWindow.visible(steps, expanded: false)
        #expect(collapsed.hidden == 1 && collapsed.shown.count == 3)
        #expect(collapsed.shown.last?.kind == .liveWorking)
        let expanded = AgentMilestoneWindow.visible(steps, expanded: true)
        #expect(expanded.hidden == 0 && expanded.shown.count == 4)
    }

    @Test func fallsBackToTimelineWhenNoExplicitMilestonesExist() {
        var history = WorktreeHistory()
        history.record(.init(text: "Check why iOS batch stalls after GPU exit", at: Date(timeIntervalSinceReferenceDate: 100)))
        history.record(.init(id: "r1", text: "Reading CI logs from workflow run #1842. Found GPU exit.",
                             at: Date(timeIntervalSinceReferenceDate: 120), runtime: "claude"))
        let timeline = WorktreeTimeline(history: history, brief: nil)

        let steps = AgentMilestoneBuilder.build(
            agentID: "lead", isPrimary: true, status: status(busy: true),
            nowSummary: nil, timeline: timeline
        )
        let helper = AgentMilestoneBuilder.build(
            agentID: "helper", isPrimary: false, status: status(busy: true),
            nowSummary: nil, timeline: timeline
        )
        #expect(helper.map(\.kind) == [.liveWorking], "Another agent's card must not show the worktree's conversation as its own")
        #expect(steps.count == 3)
        #expect(steps[0].kind == .prompt && steps[0].title.hasPrefix("You: "))
        #expect(steps[1].kind == .research)
        #expect(steps[2].kind == .liveWorking)
    }

    @Test func anAskWhoseTextIsTheLastMilestoneStillEndsOnAnAskingStep() {
        let cp = WorktreeBrief.Checkpoint(id: UUID(), timestamp: 100, title: "Patch both races or file a follow-up?",
                                          completed: "", decisions: [], isExplicitEntry: true, agentID: "reviewer")
        let steps = AgentMilestoneBuilder.build(
            agentID: "reviewer", isPrimary: false, status: status(asking: true),
            nowSummary: "Patch both races or file a follow-up?", agentMilestones: [cp])
        #expect(steps.count == 1)
        #expect(steps.last?.kind == .liveAsking)
    }

    @Test("@spec LAYOUT-2.363: When the lead changes, the application shall show live uncommitted line counts only on the new lead’s card and preserve the former lead’s historical counts.")
    func formerLeadKeepsOnlyHistoricalCounts() {
        let edited = WorktreeBrief.Checkpoint(id: UUID(), timestamp: 100, title: "Built", completed: "",
            decisions: [], agentID: "old", insertions: 12, deletions: 5)
        let steps = AgentMilestoneBuilder.build(agentID: "old", isPrimary: false, status: status(busy: true),
            nowSummary: "Reviewing", agentMilestones: [edited], uncommittedChurn: .init(insertions: 80, deletions: 20))
        #expect(steps.first?.insertions == 12)
        #expect(steps.last?.kind == .liveWorking)
        #expect(steps.last?.hasDiff == false)
    }

    @Test func readOnlyHelperDoesNotShowImplementersUncommittedDiff() {
        let cp = WorktreeBrief.Checkpoint(id: UUID(), timestamp: 100, title: "Audited PR diff",
                                          completed: "No edits.", decisions: [], isExplicitEntry: true,
                                          agentID: "reviewer", insertions: 0, deletions: 0)
        let steps = AgentMilestoneBuilder.build(
            agentID: "reviewer", isPrimary: false, status: status(busy: true),
            nowSummary: "Checking map loader edge cases",
            agentMilestones: [cp], uncommittedChurn: .init(insertions: 100, deletions: 20)
        )
        #expect(steps.last?.kind == .liveWorking)
        #expect(steps.last?.hasDiff == false)
    }

    @Test func logarithmicDiffBarScalesMonotonicallyAndHandlesZeros() throws {
        #expect(AgentMilestoneDiffBar.fractions(insertions: 0, deletions: 0, maxChurn: 100) == nil)
        let small = try #require(AgentMilestoneDiffBar.fractions(insertions: 4, deletions: 2, maxChurn: 400))
        let large = try #require(AgentMilestoneDiffBar.fractions(insertions: 300, deletions: 100, maxChurn: 400))
        #expect(small.fill >= 0.14 && small.fill < large.fill)
        #expect(large.fill == 1.0)
        #expect(abs(large.greenRatio - 0.75) < 0.001)
        #expect(AgentMilestoneDiffBar.formatted(insertions: 1420, deletions: 380) == "+1.4k -380")
    }

    @Test func finishedAgentBuildsNoStepper() {
        let steps = AgentMilestoneBuilder.build(agentID: "a", isPrimary: true, status: status(done: true), nowSummary: "Done")
        #expect(steps.isEmpty)
    }

    @Test func aLaterPassingPushClearsAnEarlierFailureOnTheSameMilestone() {
        let cp = WorktreeBrief.Checkpoint(id: UUID(), timestamp: 300, title: "Review fixes pushed", completed: "", decisions: [],
                                          isExplicitEntry: true, agentID: "lead", insertions: 84, deletions: 42)
        let failed = ForgeEvent(id: UUID(), kind: .pushed, timestamp: 310, number: 905, title: "Sidebar", commit: "9a1e3c0123", checks: "failure")
        let passed = ForgeEvent(id: UUID(), kind: .pushed, timestamp: 340, number: 905, title: "Sidebar", commit: "5b2d7f9456", checks: "success")
        let steps = AgentMilestoneBuilder.build(agentID: "lead", isPrimary: true, status: status(busy: true),
                                                nowSummary: "Waiting on review", agentMilestones: [cp], forge: [failed, passed])
        #expect(steps.first?.kind == .code, "The newest push passed, so the milestone no longer reads as failed")
        #expect(steps.first?.forgeLabel == "↑ 5b2d7f9")
    }
}

@Suite("@spec LAYOUT-2.301: While an agent card renders its header and milestones, the application shall replace raw bootstrap terminal titles with a clean agent handle and provider label, and clicking a milestone shall resolve to its direct or nearest timestamped scrollback anchor.")
struct AgentCardIdentityAndJumpTests {
    @Test func aTitleOrNameThatOnlyEndsInAShellsNameIsNotAShellsTitle() {
        let titled = AgentCardIdentity.heading(title: "✳ Fix scripts/bundle.sh", agentName: "Agent 4", provider: "codex", isPrimary: false)
        #expect(titled.primary == "Fix scripts/bundle.sh")
        let named = AgentCardIdentity.heading(title: "Graftty agent session ready", agentName: "Port hooks to fish", provider: "claude", isPrimary: true)
        #expect(named.primary == "Port hooks to fish")
        for shellTitle in ["graftty — zsh", "zsh", "-bash", "~/projects/graftty - fish"] {
            let shell = AgentCardIdentity.heading(title: shellTitle, agentName: "Agent 4", provider: "codex", isPrimary: false)
            #expect(shell.primary == "Agent 4", "\(shellTitle) is a shell's own title")
        }
    }

    @Test func filtersBootstrapTerminalTitlesAndFormatsProviderLabels() {
        let bootstrap = AgentCardIdentity.heading(title: "Graftty agent session ready", agentName: "claude-921a769d5393",
                                                  provider: "claude", isPrimary: true)
        #expect(bootstrap.primary == "Lead" && bootstrap.secondary == "Claude")

        let namedHelper = AgentCardIdentity.heading(title: "This Graftty agent session was launched...", agentName: "Code reviewer",
                                                    provider: "codex", isPrimary: false)
        #expect(namedHelper.primary == "Code reviewer" && namedHelper.secondary == "Codex")

        let cleanTitle = AgentCardIdentity.heading(title: "iOS stall investigator", agentName: "antigravity-1234",
                                                   provider: "antigravity", isPrimary: false)
        #expect(cleanTitle.primary == "iOS stall investigator" && cleanTitle.secondary == "Antigravity")
    }

    @Test("@spec LAYOUT-2.305: While an agent has no name of its own, the application shall name its card by its terminal title once that title says what the agent is doing, without the title's leading status glyph, and by its starting name until then.")
    func anUnnamedAgentTakesItsTerminalTitle() {
        let titled = AgentCardIdentity.heading(title: "✳ Fix the phone header tests", agentName: "Agent 4", provider: "codex", isPrimary: false)
        #expect(titled.primary == "Fix the phone header tests" && titled.secondary == "Codex")
        let untitled = AgentCardIdentity.heading(title: "Agent 6", agentName: "Agent 6", provider: "antigravity", isPrimary: false)
        #expect(untitled.primary == "Agent 6" && untitled.secondary == "Antigravity")
        let bootstrap = AgentCardIdentity.heading(title: "Graftty agent session ready", agentName: "Agent 6", provider: "antigravity", isPrimary: false)
        #expect(bootstrap.primary == "Agent 6")
        let named = AgentCardIdentity.heading(title: "✳ Something else", agentName: "Code reviewer", provider: "codex", isPrimary: false)
        #expect(named.primary == "Code reviewer")
    }

    @Test func milestoneJumpPrefersDirectEventIDAndOtherwiseInterpolatesByTimestamp() {
        let map = ScrollbackMap(totalRows: 1000, marks: [
            .init(row: 100, kind: .input, eventID: "e1"),
            .init(row: 300, kind: .peer, eventID: "e2"),
        ])
        let entries = [
            "e1": ScrollbackMapEntry(kind: .input, text: "first", timestamp: 1_000, sender: nil),
            "e2": ScrollbackMapEntry(kind: .peer, text: "second", timestamp: 2_000, sender: nil),
        ]
        let direct = AgentMilestone(id: "m1", kind: .prompt, title: "You: first", timestamp: 1_000, eventID: "e1")
        #expect(AgentMilestoneJump.anchor(for: direct, map: map, entries: entries) == .init(eventID: "e1", offset: 0))

        let mid = AgentMilestone(id: "m2", kind: .code, title: "Implemented", timestamp: 1_250)
        #expect(AgentMilestoneJump.anchor(for: mid, map: map, entries: entries) == .init(eventID: "e1", offset: 50))
    }
}
