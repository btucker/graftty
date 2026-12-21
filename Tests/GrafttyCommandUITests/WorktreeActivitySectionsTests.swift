import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct WorktreeActivitySectionsTests {
    private func question(at time: Double) -> SidebarAgentStop {
        .init(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: time),
              recap: .init(title: "Ask", completed: "Done", next: "Next", need: "Which one?"), providerSessionKey: "agent")
    }

    private func worktree(_ name: String, pinned: Bool = false, asked: Double? = nil, unreadStop: Bool = false, busy: Bool = false,
                          activity: Double? = nil, state: WorktreeWireState = .running) -> WorktreePanes {
        let routine = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 1),
                                       recap: .init(title: "Stop", completed: "Finished", next: "Next"))
        return .init(path: "/" + name, displayName: name, repoDisplayName: "app", displayBranch: name, state: state,
                     isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                     layout: busy ? .leaf(sessionName: name + "-pane", title: "Running tests", attentionText: nil, isBusy: true, attentionSource: nil) : nil,
                     sidebar: .init(id: name, projectID: "p", unseenAgentStop: asked.map(question) ?? (unreadStop ? routine : nil),
                                    isPinned: pinned, activityTime: activity))
    }

    private func row(_ worktree: WorktreePanes, availability: HostAvailability = .reachable) -> MergedWorktreeRow {
        let built = MergedWorktreeList.build(rows: [worktree], availability: { _ in availability }, projectIsOnSeveralHosts: false)
        return built.pinned.first ?? built.temporary[0]
    }

    private func make(pinned: [MergedWorktreeRow] = [], temporary: [WorktreePanes] = [],
                      holding hold: WorktreeActivitySections.Hold? = nil) -> WorktreeActivitySections {
        WorktreeActivitySections.make(pinned: pinned, temporary: temporary.map { row($0) },
                                      context: { SidebarWorktreeContext(worktree: $0) }, holding: hold)
    }

    private func names(_ rows: [MergedWorktreeRow]) -> [String] { rows.map(\.row.displayName) }

    @Test("@spec PERF-1.67: While the sidebar projection inputs stay unchanged, the application shall reuse its merged rows, counts and sections and build each distinct row context at most once.")
    func repeatedProjectionReusesRowsAndContexts() {
        let rows = [worktree("pinned", pinned: true), worktree("question", asked: 20),
                    worktree("working", busy: true), worktree("older", activity: 5)]
        let cache = SidebarProjectionCache<Int, SidebarListProjection>()
        var builds = 0
        var contexts = 0
        func projection(_ version: Int) -> SidebarListProjection {
            cache.value(for: version) {
                builds += 1
                let merged = SidebarMergedRows.make(projects: [], localRows: rows, remoteRows: [],
                                                    localDeviceID: nil, availability: { _ in .reachable })
                return SidebarListProjection(merged: merged, live: rows) { row in
                    contexts += 1
                    return SidebarWorktreeContext(worktree: row)
                }
            }
        }
        let first = projection(0)
        let parts = first.merged.sections(for: "p")
        let expected = WorktreeActivitySections.make(pinned: parts.pinned, temporary: parts.temporary,
            context: { SidebarWorktreeContext(worktree: $0) }, holding: nil)
        for _ in 0..<10 {
            let actual = projection(0)
            #expect(actual.sections(projectID: "p") == expected)
            #expect(actual.waiting == SidebarWaitingCounts.byProject(rows) { SidebarWorktreeContext(worktree: $0) })
            #expect(actual.working == SidebarActivityCounts(items: SidebarProjection.activity(rows)).workingByProject)
            for row in rows { #expect(actual.context(for: row) == SidebarWorktreeContext(worktree: row)) }
        }
        #expect(builds == 1)
        #expect(contexts == rows.count)
        #expect(projection(1) !== first)
        #expect(builds == 2)
    }

    @Test func replacementWithEqualInputsPaysForOneDeepComparison() {
        final class Counter { var comparisons = 0 }
        struct Input: Equatable {
            let number: Int
            let counter: Counter
            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.counter.comparisons += 1
                return lhs.number == rhs.number
            }
        }
        let counter = Counter()
        let first = (0..<32).map { Input(number: $0, counter: counter) }
        let replacement = (0..<32).map { Input(number: $0, counter: counter) }
        let cache = SidebarProjectionCache<[Input], Int>()
        #expect(cache.value(for: first) { 1 } == 1)
        #expect(cache.value(for: replacement) { 2 } == 1)
        #expect(counter.comparisons == replacement.count)
        counter.comparisons = 0
        #expect(cache.value(for: replacement) { 3 } == 1)
        #expect(counter.comparisons == 0)
    }

    @Test func sharedAttentionInvalidatesTheProjectionAndPreservesEarlierSnapshots() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let navigation = SidebarNavigationState(prefix: "first", defaults: defaults)
        let otherWindow = SidebarNavigationState(prefix: "second", defaults: defaults, sharingAttentionWith: navigation)
        let row = worktree("question", asked: 10)
        let originalVersion = navigation.contextVersion
        let previous = navigation.contextBuilder()
        let original = previous(row)
        #expect(original.question != nil)
        navigation.query = "new search"
        navigation.selectedProjectID = "second"
        #expect(navigation.contextVersion == originalVersion)
        otherWindow.dismissRequest(in: original)
        #expect(navigation.contextVersion != originalVersion)
        #expect(navigation.contextBuilder()(row).question == nil)
        #expect(previous(row) == original)
    }

    @Test func distinctRoutesKeepTheirOwnContexts() {
        let raw = worktree("raw", busy: true)
        let alias = raw.with(path: "relay/alias")
        let merged = SidebarMergedRows.make(projects: [], localRows: [raw], remoteRows: [],
                                            localDeviceID: nil, availability: { _ in .reachable })
        var builds = 0
        let projection = SidebarListProjection(merged: merged, live: [alias]) { row in
            builds += 1
            return SidebarWorktreeContext(worktree: row)
        }
        for _ in 0..<2 {
            #expect(projection.context(for: raw) == SidebarWorktreeContext(worktree: raw))
            #expect(projection.context(for: alias) == SidebarWorktreeContext(worktree: alias))
        }
        #expect(builds == 2)
    }

    @Test("@spec PERF-1.86: While computing sidebar waiting and working counts or projecting incremental row updates with unchanged attention state, SidebarListProjection shall skip context construction for non-waiting rows, compute working counts directly without full activity-item allocations, and reuse unchanged row contexts from the previous projection.")
    func waitingCountsSkipNonWaitingRowsAndIncrementalProjectionReusesUnchangedContexts() {
        func projectRow(project: String, index: Int, asked: Double? = nil, busy: Bool = false, title: String = "shell") -> WorktreePanes {
            .init(
                path: "/\(project)/wt-\(index)",
                displayName: "wt-\(index)",
                repoDisplayName: project,
                displayBranch: "wt-\(index)",
                state: .running,
                isMainCheckout: false,
                prBadge: nil,
                stats: nil,
                attentionText: nil,
                layout: .leaf(sessionName: "\(project)-\(index)-pane", title: title, attentionText: nil, isBusy: busy, attentionSource: nil),
                sidebar: .init(
                    id: "\(project)-wt-\(index)",
                    projectID: project,
                    unseenAgentStop: asked.map(question),
                    isPinned: index == 0,
                    activityTime: Double(index)
                )
            )
        }

        // 60 worktrees across 6 projects; only 2 have waiting signals and 3 are busy.
        var rows: [WorktreePanes] = []
        for p in 0..<6 {
            let projectID = "p\(p)"
            for i in 0..<10 {
                let isWaiting = (p == 0 && i == 2) || (p == 3 && i == 5)
                let isBusy = (p == 0 && i == 1) || (p == 1 && i == 1) || (p == 4 && i == 2)
                rows.append(projectRow(project: projectID, index: i, asked: isWaiting ? Double(100 + i) : nil, busy: isBusy))
            }
        }

        var contextBuilds = 0
        let merged = SidebarMergedRows.make(projects: [], localRows: rows, remoteRows: [],
                                            localDeviceID: nil, availability: { _ in .reachable })
        let initial = SidebarListProjection(merged: merged, live: rows) { row in
            contextBuilds += 1
            return SidebarWorktreeContext(worktree: row)
        }

        // Waiting counts must match full SidebarWaitingCounts while building contexts ONLY for the 2 candidate rows.
        let expectedWaiting = SidebarWaitingCounts.byProject(rows) { SidebarWorktreeContext(worktree: $0) }
        let expectedWorking = SidebarActivityCounts(items: SidebarProjection.activity(rows)).workingByProject
        #expect(initial.waiting == expectedWaiting)
        #expect(initial.working == expectedWorking)
        #expect(contextBuilds == 2, "Expected waiting to skip 58 non-waiting rows, built \(contextBuilds) contexts")

        // Populate p0's temporary rows in initial projection: 2 waiting rows (p0[2] and p3[5])
        // were already built, p0[0] is pinned without a waiting signal, so 8 more build.
        let initialP0 = initial.sections(projectID: "p0")
        #expect(contextBuilds == 10)

        // Simulate 50 rapid incremental updates to a single busy pane title in p0.
        // Reusing the previous projection must rebuild ONLY the 1 mutated row per tick.
        let cache = SidebarProjectionCache<Int, SidebarListProjection>()
        _ = cache.value(for: 0) { _ in initial }
        contextBuilds = 0
        for tick in 1...50 {
            rows[1] = projectRow(project: "p0", index: 1, busy: true, title: "Step \(tick)")
            let updated = cache.value(for: tick) { previous in
                let nextMerged = SidebarMergedRows.make(projects: [], localRows: rows, remoteRows: [],
                                                        localDeviceID: nil, availability: { _ in .reachable })
                return SidebarListProjection(merged: nextMerged, live: rows, reusing: previous) { row in
                    contextBuilds += 1
                    return SidebarWorktreeContext(worktree: row)
                }
            }
            #expect(updated.waiting == expectedWaiting)
            #expect(updated.working == expectedWorking)
            let p0 = updated.sections(projectID: "p0")
            #expect(p0.working.count == initialP0.working.count)
            #expect(p0.needsYou.count == initialP0.needsYou.count)
        }
        // 50 ticks * 1 changed row = 50 builds (versus 50 * 60 = 3,000 without skip+reuse).
        #expect(contextBuilds == 50, "Expected exactly 1 context rebuild per single-row tick, got \(contextBuilds)")

        // Without `reusing:` (attention version changed), contexts rebuild fresh.
        contextBuilds = 0
        let invalidated = SidebarListProjection(merged: merged, live: rows, reusing: nil) { row in
            contextBuilds += 1
            return SidebarWorktreeContext(worktree: row)
        }
        #expect(invalidated.waiting == expectedWaiting)
        #expect(contextBuilds == 2)
    }

    @Test func directWorkingCountsMatchActivityCountsAcrossSplitsAndDuplicates() {
        let split = WorktreePanes(
            path: "/split",
            displayName: "split",
            repoDisplayName: "app",
            displayBranch: "split",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: .split(
                direction: .horizontal,
                ratio: 0.5,
                left: .leaf(sessionName: "p1", title: "a", attentionText: nil, isBusy: true, attentionSource: nil),
                right: .leaf(sessionName: "p2", title: "b", attentionText: "Ping", isBusy: true, attentionSource: .userNotify)
            ),
            sidebar: .init(id: "split", projectID: "p")
        )
        let firstDup = WorktreePanes(
            path: "/dup",
            displayName: "dup",
            repoDisplayName: "app",
            displayBranch: "dup",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: .leaf(sessionName: "same", title: "a", attentionText: "Wait", isBusy: false, attentionSource: .userNotify),
            sidebar: .init(id: "dup", projectID: "p")
        )
        let secondDup = WorktreePanes(
            path: "/dup",
            displayName: "dup",
            repoDisplayName: "app",
            displayBranch: "dup",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: .leaf(sessionName: "same", title: "a", attentionText: nil, isBusy: true, attentionSource: nil),
            sidebar: .init(id: "dup", projectID: "p")
        )
        let rows = [split, firstDup, secondDup]
        let merged = SidebarMergedRows.make(projects: [], localRows: rows, remoteRows: [],
                                            localDeviceID: nil, availability: { _ in .reachable })
        let projection = SidebarListProjection(merged: merged, live: rows) { SidebarWorktreeContext(worktree: $0) }
        #expect(projection.working == SidebarActivityCounts(items: SidebarProjection.activity(rows)).workingByProject)
        #expect(projection.waiting == SidebarWaitingCounts.byProject(rows) { SidebarWorktreeContext(worktree: $0) })
    }

    @Test("@spec IOS-13.1: While a worktree list shows a project, the application shall show pinned tiles above Needs you, Working, and Recent, with Needs you listing questions and notifications newest first.")
    func groupsRowsByWhatTheyWant() {
        let sections = make(temporary: [
            worktree("older-question", asked: 10, activity: 90), worktree("newer-question", asked: 20, activity: 80),
            worktree("running", busy: true, activity: 70), worktree("quiet", activity: 60),
        ])
        #expect(names(sections.needsYou) == ["newer-question", "older-question"])
        #expect(names(sections.working) == ["running"])
        #expect(names(sections.recent) == ["quiet"])
        #expect(sections.pinned.isEmpty)
    }

    @Test("@spec IOS-13.2: While a pinned worktree needs attention on Mac or mobile, the application shall keep its tile in place and also list it in Needs you until attention clears.")
    func waitingPinAppearsInBothSectionsUntilCleared() {
        func projection(asking: Bool) -> SidebarListProjection {
            let rows = [worktree("a", pinned: true), worktree("b", pinned: true, asked: asking ? 5 : nil),
                        worktree("c", pinned: true, unreadStop: true), worktree("newer", asked: 10), worktree("older", asked: 2)]
            let merged = SidebarMergedRows.make(projects: [], localRows: rows, remoteRows: [],
                                                localDeviceID: nil, availability: { _ in .reachable })
            return SidebarListProjection(merged: merged, live: rows) { SidebarWorktreeContext(worktree: $0) }
        }
        let waiting = projection(asking: true)
        let project = waiting.sections(projectID: "p")
        #expect(names(project.pinned) == ["a", "b", "c"])
        #expect(names(project.needsYou) == ["newer", "b", "older"])
        #expect(waiting.waiting["p"] == 3)
        let all = waiting.sections()
        #expect(names(all.needsYou) == ["newer", "b", "older"])

        let answered = projection(asking: false)
        let held = answered.sections(projectID: "p", holding: all.hold)
        #expect(names(held.pinned) == ["a", "b", "c"])
        #expect(names(held.needsYou) == ["newer", "b", "older"])
        let cleared = answered.sections(projectID: "p")
        #expect(names(cleared.pinned) == ["a", "b", "c"])
        #expect(names(cleared.needsYou) == ["newer", "older"])
        #expect(cleared.working.isEmpty && cleared.recent.isEmpty)
        #expect(answered.waiting["p"] == 2)
    }

    @Test("@spec IOS-13.3: While a pinned worktree has a working agent, the application shall keep it in Pinned, so Working holds only temporary worktrees.")
    func workingPinnedRowStaysPinned() {
        let sections = make(pinned: [row(worktree("a", pinned: true, busy: true))])
        #expect(names(sections.pinned) == ["a"])
        #expect(sections.working.isEmpty)
    }

    @Test("@spec CONTEXT-124: While an agent has resumed work on Mac or mobile, the sidebar shall exclude its earlier notices from Needs you and the waiting count, keep them available in Context, and continue to show requests and notices from other open panes.")
    func resumedAgentWorksWithItsEarlierNoticeStillUnread() {
        let notice = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 10),
            recap: .init(update: .init(attention: .init(kind: .notice, message: "Review the design."))),
            paneTitle: "Prototype", paneSlotID: "slot", providerSessionKey: "agent")
        var metadata = SidebarWorktreeMetadata(id: "wt", projectID: "p", paneIDs: ["wt-pane": "slot"],
            unseenAgentStop: notice, lastAgentStop: notice, agentProgressTimes: ["agent": 11])
        metadata.unreadAgentNotices = [notice]
        let resumed = worktree("wt", busy: true).with(sidebar: metadata)
        let sections = make(temporary: [resumed])
        #expect(names(sections.working) == ["wt"])
        #expect(sections.needsYou.isEmpty)
        let counts = SidebarWaitingCounts.byProject([resumed]) { SidebarWorktreeContext(worktree: $0) }
        #expect(counts.isEmpty)
        let context = SidebarWorktreeContext(worktree: resumed)
        #expect(context.pending.isEmpty)
        #expect(context.notices(session: "wt-pane").first?.agentStop == notice)
        #expect(context.matches(query: "Review the design"))
        let idle = PaneLayoutNode.leaf(sessionName: "wt-pane", title: "Idle", attentionText: nil, isBusy: false, attentionSource: nil)
        #expect(names(make(temporary: [resumed.with(layout: idle)]).needsYou) == ["wt"])

        var later = metadata
        later.lastAgentStop = .init(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 12), providerSessionKey: "agent")
        later.unseenAgentStop = later.lastAgentStop
        #expect(names(make(temporary: [resumed.with(sidebar: later)]).needsYou) == ["wt"])
        later.agentProgressTimes = ["agent": 13]
        let workingAgain = SidebarWorktreeContext(worktree: resumed.with(sidebar: later))
        #expect(workingAgain.pending.isEmpty)
        #expect(workingAgain.matches(query: "Prototype"))

        // A sibling's routine stop can arrive before the notice owner resumes.
        later.lastAgentStop = .init(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: 12),
                                    paneSlotID: "other", providerSessionKey: "reviewer")
        later.unseenAgentStop = later.lastAgentStop
        #expect(names(make(temporary: [resumed.with(sidebar: later)]).working) == ["wt"])

        var other = notice
        other.providerSessionKey = "reviewer"
        other.paneSlotID = "other"
        other.timestamp = 9
        metadata.unreadAgentNotices = [notice, other]
        let shared = resumed.with(sidebar: metadata)
        #expect(names(make(temporary: [shared]).needsYou) == ["wt"])
        #expect(SidebarWorktreeContext(worktree: shared).pending.compactMap(\.agentStop) == [other])
        metadata.unreadAgentNotices = [notice]
        metadata.agentProgressTimes = ["reviewer": 11, "agent": 8]
        #expect(names(make(temporary: [resumed.with(sidebar: metadata)]).needsYou) == ["wt"])
    }

    @Test("@spec CONTEXT-125: While another pane is working on Mac or mobile, the sidebar shall keep unread notices from closed panes in Context without listing them in Needs you or counting them as waiting.")
    func closedPaneNoticeWaitsUntilWorkStops() {
        let notice = SidebarAgentStop(agentName: "Antigravity", stoppedAt: Date(timeIntervalSinceReferenceDate: 10),
            recap: .init(update: .init(attention: .init(kind: .notice, message: "Review the report."))),
            paneSlotID: "review", providerSessionKey: "reviewer")
        var metadata = SidebarWorktreeMetadata(id: "wt", projectID: "p", paneIDs: ["wt-pane": "lead"],
            paneSlotIDs: ["lead"], unseenAgentStop: notice, lastAgentStop: notice)
        metadata.unreadAgentNotices = [notice]
        let active = worktree("wt", busy: true).with(sidebar: metadata)
        let sections = make(temporary: [active])
        #expect(names(sections.working) == ["wt"])
        #expect(sections.needsYou.isEmpty)
        #expect(SidebarWaitingCounts.byProject([active]) { SidebarWorktreeContext(worktree: $0) }.isEmpty)
        let context = SidebarWorktreeContext(worktree: active)
        #expect(context.notices(outside: ["wt-pane"]).first?.agentStop == notice)
        #expect(!SidebarAttentionDismissal.isAvailable(context))
        #expect(names(make(temporary: [worktree("wt").with(sidebar: metadata)]).needsYou) == ["wt"])

        // A separate routine stop can occupy the closed pane's stop slot.
        metadata.unseenAgentStop = .init(agentName: "Antigravity", stoppedAt: Date(timeIntervalSinceReferenceDate: 9),
                                         paneSlotID: "review", providerSessionKey: "earlier")
        let earlierStop = active.with(sidebar: metadata)
        #expect(names(make(temporary: [earlierStop]).working) == ["wt"])
        #expect(!SidebarAttentionDismissal.isAvailable(SidebarWorktreeContext(worktree: earlierStop)))
        metadata.unseenAgentStop = question(at: 12)
        metadata.unseenAgentStop?.paneSlotID = "review"
        let asking = SidebarWorktreeContext(worktree: active.with(sidebar: metadata))
        #expect(asking.question == "Which one?")
        metadata.unseenAgentStop = notice

        // A missing route alone does not prove that a pane closed.
        metadata.paneSlotIDs = ["lead", "review"]
        #expect(names(make(temporary: [active.with(sidebar: metadata)]).needsYou) == ["wt"])
        metadata.paneSlotIDs = nil
        #expect(names(make(temporary: [active.with(sidebar: metadata)]).needsYou) == ["wt"])
    }

    @Test func blockingDuringAHoldKeepsTheTileInRankOrderAndDropsTheAsk() throws {
        let first = row(worktree("first", pinned: true))
        let task = worktree("task", pinned: true, asked: 5)
        let last = row(worktree("last", pinned: true))
        let before = make(pinned: [first, row(task), last])
        #expect(names(before.needsYou) == ["task"])

        var metadata = try #require(task.sidebar)
        metadata.queue = .blocked(.init(reason: "Waiting for CI", interval: 300, now: .now))
        let blocked = task.with(sidebar: metadata)
        let held = make(pinned: [first, row(blocked), last], holding: before.hold)
        #expect(names(held.pinned) == ["first", "task", "last"])
        #expect(held.needsYou.isEmpty && held.blocked.isEmpty)

        metadata.isPinned = false
        let unpinned = make(pinned: [first, last], temporary: [task.with(sidebar: metadata)], holding: held.hold)
        #expect(names(unpinned.blocked) == ["task"])
        #expect(unpinned.blocked.first?.row.sidebar?.queue == blocked.sidebar?.queue)
    }

    @Test("@spec IOS-13.4: When a temporary worktree finishes a routine turn, the application shall list it under Recent and reserve Needs you for explicit requests and notices.")
    func routineStopStaysInRecent() {
        let sections = make(temporary: [worktree("a", unreadStop: true, activity: 5), worktree("b", asked: 9, activity: 4)])
        #expect(names(sections.needsYou) == ["b"])
        #expect(names(sections.recent) == ["a"])
    }

    /// An unreported stop remains discoverable as activity.
    @Test func unreadStopWithoutARecapStaysInRecent() {
        let bare = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 3), recap: nil)
        let row = WorktreePanes(path: "/bare", displayName: "bare", repoDisplayName: "app", displayBranch: "bare", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: .init(id: "bare", projectID: "p", unseenAgentStop: bare))
        let sections = make(temporary: [row])
        #expect(sections.needsYou.isEmpty)
        #expect(names(sections.recent) == ["bare"])
        #expect(SidebarRowStatus.resolve(context: SidebarWorktreeContext(worktree: row), worktree: row, isCached: false)
            == .whereWeAre("Codex stopped", isUnread: true))
    }

    @Test("@spec IOS-13.5: While a worktree is being created, the application shall list it under Working so it stays near the top of the list.")
    func creatingRowCountsAsWorking() {
        let sections = make(temporary: [worktree("old", activity: 5), worktree("new", state: .creating)])
        #expect(names(sections.working) == ["new"])
    }

    @Test("@spec IOS-13.6: While a row comes from a sleeping host, the application shall list it under Recent rather than Needs you or Working, because its last report says nothing about what is happening now.")
    func sleepingRowsStayInRecent() {
        let asleep = [worktree("asked", asked: 5), worktree("busy", busy: true)].map { row($0, availability: .wakeable) }
        let sections = WorktreeActivitySections.make(pinned: [], temporary: asleep,
            context: { SidebarWorktreeContext(worktree: $0) }, holding: nil)
        #expect(names(sections.recent) == ["asked", "busy"])
    }

    @Test("@spec IOS-13.7: While the user is touching or editing a mobile worktree list or a row's report is open, the application shall keep each row in its section and position, then apply any changes on release.")
    func holdKeepsRowsInPlaceAndCarriesLiveContent() {
        let before = make(temporary: [worktree("a", asked: 10, activity: 3), worktree("b", asked: 20, activity: 2), worktree("c", activity: 1)])
        #expect(names(before.needsYou) == ["b", "a"])
        // While held: a newer question on a, c starts asking, and b is answered.
        let current = [worktree("d", activity: 9), worktree("a", asked: 30, activity: 3), worktree("b", activity: 2), worktree("c", asked: 40, activity: 1)]
        let held = make(temporary: current, holding: before.hold)
        #expect(names(held.needsYou) == ["b", "a"])
        #expect(names(held.recent) == ["c", "d"])
        #expect(held.needsYou[1].row.sidebar?.unseenAgentStop?.timestamp == 30)
        let released = make(temporary: current)
        #expect(names(released.needsYou) == ["c", "a"])
        #expect(names(released.recent) == ["d", "b"])
    }

    @Test func holdDropsRowsThatLeftAndIgnoresAPinChange() {
        let before = make(pinned: [row(worktree("a", pinned: true))], temporary: [worktree("b", activity: 1), worktree("c")])
        // a was unpinned elsewhere, b was pinned elsewhere, and c is gone.
        let held = make(pinned: [row(worktree("b", pinned: true))], temporary: [worktree("a", activity: 1)], holding: before.hold)
        #expect(names(held.pinned) == ["b"])
        #expect(names(held.recent) == ["a"])
    }

    @Test("@spec IOS-13.8: While a mobile ask card has a known time, the application shall state how long ago it asked or was last active in one compact unit, and otherwise shall show no time.", arguments: [
        (0.0, "now"), (59.0, "now"), (60.0, "1m"), (3599.0, "59m"), (3600.0, "1h"), (86399.0, "23h"),
        (86400.0, "1d"), (604799.0, "6d"), (604800.0, "1w"), (-500.0, "now"),
    ] as [(Double, String)])
    func askCardTime(age: Double, expected: String) {
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        #expect(WorktreeActivitySections.ageText(since: now.addingTimeInterval(-age), now: now) == expected)
    }

    /// An ask card's time comes off the wire, and a trap here would take the whole list down.
    @Test(arguments: [1e300, -1e300])
    func askCardTimeSurvivesAnOutOfRangeTimestamp(timestamp: Double) {
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let text = WorktreeActivitySections.ageText(since: Date(timeIntervalSinceReferenceDate: timestamp), now: now)
        #expect(!text.isEmpty)
    }

    @Test("@spec IOS-13.9: While the compact Projects screen previews worktrees with unread updates, the application shall show up to two with a control for the rest until it is used.")
    func projectsScreenPreview() {
        let rows = ["a", "b", "c"].map { row(worktree($0)) }
        #expect(WorktreeActivitySections.preview(rows, showsAll: false).rows.count == 2)
        #expect(WorktreeActivitySections.preview(rows, showsAll: false).hidden == 1)
        #expect(WorktreeActivitySections.preview(rows, showsAll: true).rows.count == 3)
        #expect(WorktreeActivitySections.preview(rows, showsAll: true).hidden == 0)
        #expect(WorktreeActivitySections.preview(Array(rows.prefix(1)), showsAll: false).hidden == 0)
    }

    @Test func rowDateIsWhenItAskedOtherwiseItsActivity() {
        let asked = worktree("a", asked: 50, activity: 10)
        #expect(WorktreeActivitySections.rowDate(asked, context: SidebarWorktreeContext(worktree: asked))?.timeIntervalSinceReferenceDate == 50)
        let quiet = worktree("b", activity: 10)
        #expect(WorktreeActivitySections.rowDate(quiet, context: SidebarWorktreeContext(worktree: quiet))?.timeIntervalSinceReferenceDate == 10)
        let unknown = worktree("c")
        #expect(WorktreeActivitySections.rowDate(unknown, context: SidebarWorktreeContext(worktree: unknown)) == nil)
    }
}

struct WorktreeActivitySectionPlacementTests {
    private func row(_ name: String) -> MergedWorktreeRow {
        MergedWorktreeList.build(rows: [WorktreePanes(path: "/\(name)", displayName: name, repoDisplayName: "app", displayBranch: name, state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)],
            availability: { _ in .reachable }, projectIsOnSeveralHosts: false).temporary[0]
    }

    @Test("@spec LAYOUT-2.212: While the Mac sidebar shows a project, the application shall keep its pinned tiles above the list and show Needs you, Working, and Recent in the list below them.")
    func tilesAboveTheListOfTemporaryWorktrees() {
        var sections = WorktreeActivitySections()
        sections.needsYou = [row("asking")]
        sections.pinned = [row("pinned")]
        sections.working = [row("working")]
        sections.recent = [row("recent")]
        let top = sections.placed(in: .pinned)
        #expect(top.pinned.map(\.row.displayName) == ["pinned"])
        #expect(top.needsYou.isEmpty && top.working.isEmpty && top.recent.isEmpty)
        let below = sections.placed(in: .tasks)
        #expect(below.pinned.isEmpty)
        #expect(below.needsYou.map(\.row.displayName) == ["asking"])
        #expect(below.working.map(\.row.displayName) == ["working"])
        #expect(below.recent.map(\.row.displayName) == ["recent"])
        #expect(sections.placed(in: .all) == sections)
    }
}
