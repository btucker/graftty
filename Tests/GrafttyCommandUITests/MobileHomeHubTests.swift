import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct MobileHomeHubTests {
    private let baseNow = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private func makeStop(
        need: String,
        catchUp: String? = nil,
        options: [AttentionRecap.Option]? = nil,
        files: [String]? = nil,
        ageSeconds: TimeInterval,
        agentName: String = "Claude"
    ) -> SidebarAgentStop {
        var recap = AttentionRecap(title: "Task", completed: "Did work", next: "Wait", need: need)
        recap.catchUp = catchUp
        recap.options = options
        recap.files = files
        return SidebarAgentStop(
            agentName: agentName,
            stoppedAt: baseNow.addingTimeInterval(-ageSeconds),
            recap: recap,
            paneSlotID: "slot-1",
            providerSessionKey: "agent"
        )
    }

    private func makeWorktree(
        _ name: String,
        projectID: String = "p1",
        projectName: String = "graftty",
        pinned: Bool = false,
        stop: SidebarAgentStop? = nil,
        notice: String? = nil,
        harnessPrompt: String? = nil,
        ageSeconds: TimeInterval? = nil
    ) -> WorktreePanes {
        let notices: [SidebarAgentStop]? = notice.map { text in
            var recap = AttentionRecap(title: "Update", completed: text, next: "")
            recap.notice = text
            return [SidebarAgentStop(agentName: "Codex", stoppedAt: baseNow.addingTimeInterval(-(ageSeconds ?? 60)), recap: recap)]
        }
        let leaf: PaneLayoutNode = .leaf(
            sessionName: name + "-pane",
            title: "Agent",
            attentionText: harnessPrompt,
            isBusy: false,
            attentionSource: harnessPrompt != nil ? .agentStop : nil
        )
        let activityTime = ageSeconds.map { baseNow.addingTimeInterval(-$0).timeIntervalSinceReferenceDate }
        var sidebar = SidebarWorktreeMetadata(
            id: "\(projectID):\(name)",
            projectID: projectID,
            paneIDs: [name + "-pane": "slot-1"],
            unseenAgentStop: stop,
            isPinned: pinned,
            activityTime: activityTime
        )
        sidebar.unreadAgentNotices = notices
        return WorktreePanes(
            path: "/\(projectID)/\(name)",
            displayName: name,
            repoDisplayName: projectName,
            repositoryID: projectID,
            displayBranch: name,
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: leaf,
            sidebar: sidebar
        )
    }

    private func buildProjection(
        projects: [SidebarProject],
        rows: [WorktreePanes]
    ) -> SidebarListProjection {
        let merged = SidebarMergedRows.make(
            projects: projects,
            localRows: rows,
            remoteRows: [],
            localDeviceID: nil,
            availability: { _ in .reachable }
        )
        return SidebarListProjection(merged: merged, live: rows) { SidebarWorktreeContext(worktree: $0) }
    }

    @Test("@spec IOS-13.52: When the user taps a named attachment on an iPhone Home decision, the application shall open that preview directly, leave the question pending on dismissal, and open the decision separately when the question is tapped.")
    func homeAttachmentKeepsTheNamedPreview() throws {
        let row = makeWorktree("dock-summary", stop: makeStop(
            need: "Publish Friday’s shift?", files: ["docs/schedule-diff.html"], ageSeconds: 60
        ))
        let context = SidebarWorktreeContext(worktree: row)
        let reference = try #require(MobileHomePreviewReference.detect(in: context) { "unrelated.html" })
        #expect(reference.filename == "schedule-diff.html")
        #expect(!reference.isConfirmed)

        let group = UUID()
        let target = RemoteOpenOffer(id: UUID(), filename: "schedule-diff.html", byteCount: 42,
                                     paneSessionName: "dock-summary-pane", previewKind: "file", previewGroupID: group)
        let first = RemoteOpenOffer(id: UUID(), filename: "summary.md", byteCount: 10,
                                    paneSessionName: "dock-summary-pane", previewKind: "file", previewGroupID: group)
        let unrelated = RemoteOpenOffer(id: UUID(), filename: "newer.html", byteCount: 10,
                                        paneSessionName: "dock-summary-pane", previewKind: "file")
        let ordinary = RemoteOpenOffer(id: UUID(), filename: target.filename, byteCount: 10)
        let otherPane = RemoteOpenOffer(id: UUID(), filename: target.filename, byteCount: 10,
                                        paneSessionName: "other", previewKind: "file")
        #expect(reference.offer(in: [first, target, unrelated, ordinary, otherPane], for: context) == target)
        #expect(reference.offer(in: [first, unrelated, ordinary, otherPane], for: context) == nil)
        let unnamed = MobileHomePreviewReference(filename: nil, isConfirmed: false)
        #expect(unnamed.offer(in: [first, otherPane], for: context) == first)
        #expect(unnamed.offer(in: [otherPane], for: context) == nil)
    }

    @Test("@spec IOS-13.46: While the mobile Home hub classifies waiting worktrees, the application shall separate structured or preview-referenced stopped-turn decisions into Ready to decide, place open-ended and harness prompts in Needs terminal, fold asks older than six hours into Older, and exclude non-blocking notices from the live decision count.")
    func classifiesTwoSpeedsStaleAndNotices() {
        let p1 = SidebarProject(id: "p1", repositoryID: "p1", name: "graftty")
        let structured = makeWorktree(
            "pin-drop",
            pinned: true,
            stop: makeStop(
                need: "Use both halves?",
                catchUp: "Matching Mac halves the drop target.",
                options: [.init(label: "Use both halves", suggested: true), .init(label: "Keep one target")],
                ageSeconds: 180
            )
        )
        let previewBacked = makeWorktree(
            "home-sprint",
            stop: makeStop(
                need: "Which direction feels right in the preview?",
                catchUp: "Updated the prototype.",
                files: ["docs/design-spikes/mobile-home-screen/c-plus-d.html"],
                ageSeconds: 120
            )
        )
        let harness = makeWorktree("route-tests", harnessPrompt: "Allow bash: pnpm test?", ageSeconds: 300)
        let openEnded = makeWorktree("csrf-audit", stop: makeStop(need: "Split this PR or patch inline?", ageSeconds: 600))
        let stale = makeWorktree("batch-cleanup", stop: makeStop(need: "Continue batches 18-30?", ageSeconds: 14 * 3600))
        let notice = makeWorktree("pr-ready", notice: "PR #850 green and ready to review", ageSeconds: 240)

        let projection = buildProjection(projects: [p1], rows: [structured, previewBacked, harness, openEnded, stale, notice])
        let hub = MobileHomeHub.build(
            projection: projection,
            needingYou: projection.sections().needsYou,
            workingCounts: [:],
            snoozeStore: nil,
            filter: .all,
            now: baseNow
        )

        #expect(hub.allLiveCount == 4)
        #expect(hub.quickCount == 2)
        #expect(hub.previewCount == 1)
        #expect(hub.terminalCount == 2)

        let group = try! #require(hub.projects.first)
        #expect(group.liveDecisionCount == 4)
        #expect(group.quickItems.map(\.row.row.displayName) == ["pin-drop", "home-sprint"])
        #expect(group.quickItems[1].previewReference?.filename == "c-plus-d.html")
        #expect(group.quickItems[1].previewReference?.isConfirmed == false)
        // Total visible cap is 3 in .all mode (2 quick + 1 terminal + 1 overflow).
        #expect(group.terminalItems.map(\.row.row.displayName) == ["route-tests"])
        #expect(group.overflowCount == 1)
        #expect(group.staleRows.map(\.row.displayName) == ["batch-cleanup"])
        #expect(group.noticeRows.map(\.row.displayName) == ["pr-ready"])
    }

    @Test("@spec IOS-13.47: While the mobile Home hub lists projects, the application shall preserve pinned project order, cap each project to three live decisions in All mode while prioritizing Ready to decide and pinned worktrees, and filter to matching projects and uncapped matching items when Quick, Preview, or Terminal is selected.")
    func preservesPinnedProjectOrderAndFiltersBySpeed() {
        let p1 = SidebarProject(id: "p1", repositoryID: "p1", name: "web-app")
        let p2 = SidebarProject(id: "p2", repositoryID: "p2", name: "graftty")
        let p3 = SidebarProject(id: "p3", repositoryID: "p3", name: "personal-site")

        let rows = [
            makeWorktree("p1-t1", projectID: "p1", projectName: "web-app", harnessPrompt: "Allow bash?", ageSeconds: 60),
            makeWorktree("p1-t2", projectID: "p1", projectName: "web-app", stop: makeStop(need: "Split PR?", ageSeconds: 120)),
            makeWorktree("p1-q1", projectID: "p1", projectName: "web-app", stop: makeStop(
                need: "Persist banner?",
                options: [.init(label: "Persist"), .init(label: "Auto-dismiss")],
                ageSeconds: 300
            )),
            makeWorktree("p1-t3", projectID: "p1", projectName: "web-app", stop: makeStop(need: "Drop legacy route?", ageSeconds: 180)),
            makeWorktree("p2-q1", projectID: "p2", projectName: "graftty", pinned: true, stop: makeStop(
                need: "Review preview?",
                files: ["docs/design/sprint.html"],
                ageSeconds: 240
            )),
            makeWorktree("p3-idle", projectID: "p3", projectName: "personal-site"),
        ]

        let projection = buildProjection(projects: [p1, p2, p3], rows: rows)
        let needingYou = projection.sections().needsYou

        let allHub = MobileHomeHub.build(projection: projection, needingYou: needingYou, workingCounts: ["p1": 5], filter: .all, now: baseNow)
        #expect(allHub.projects.map(\.project.id) == ["p1", "p2", "p3"])
        #expect(allHub.projects[0].quickItems.map(\.row.row.displayName) == ["p1-q1"])
        #expect(allHub.projects[0].terminalItems.map(\.row.row.displayName) == ["p1-t1", "p1-t2"])
        #expect(allHub.projects[0].overflowItems.map(\.row.row.displayName) == ["p1-t3"])
        #expect(allHub.projects[0].overflowCount == 1)
        #expect(allHub.projects[0].totalQuickCount == 1)
        #expect(allHub.projects[0].totalTerminalCount == 3)
        #expect(allHub.projects[0].workingCount == 5)
        #expect(allHub.projects[2].liveDecisionCount == 0)

        let previewHub = MobileHomeHub.build(projection: projection, needingYou: needingYou, workingCounts: [:], filter: .preview, now: baseNow)
        #expect(previewHub.projects.map(\.project.id) == ["p2"])
        #expect(previewHub.projects[0].quickItems.map(\.row.row.displayName) == ["p2-q1"])
        // Unfiltered live counts remain accurate for Top Project Dock badges even while filtered.
        #expect(previewHub.liveCountsByProject["p1"] == 4)
        #expect(previewHub.liveCountsByProject["p2"] == 1)
        #expect(previewHub.allLiveItemsByID.count == 5)

        let terminalHub = MobileHomeHub.build(projection: projection, needingYou: needingYou, workingCounts: [:], filter: .terminal, now: baseNow)
        #expect(terminalHub.projects.map(\.project.id) == ["p1"])
        // Uncapped in explicit filter mode: all 3 terminal prompts appear.
        #expect(terminalHub.projects[0].terminalItems.map(\.row.row.displayName) == ["p1-t1", "p1-t2", "p1-t3"])
        #expect(terminalHub.projects[0].overflowCount == 0)
    }

    @Test("@spec IOS-13.48: When the user snoozes a mobile Home decision, the application shall persist the snooze across reloads until its deadline and shall immediately unsnooze the worktree if a newer question occurrence arrives.")
    func snoozePersistsUntilExpiryOrNewerOccurrence() throws {
        let suite = "mobile-home-snooze-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let p1 = SidebarProject(id: "p1", repositoryID: "p1", name: "graftty")
        let firstAsk = makeWorktree(
            "pin-drop",
            stop: makeStop(need: "Question 1?", options: [.init(label: "A"), .init(label: "B")], ageSeconds: 120)
        )
        let firstContext = SidebarWorktreeContext(worktree: firstAsk)

        let store = MobileDecisionSnoozeStore(defaults: defaults, storageKey: "test.snooze", now: baseNow)
        store.snooze(firstContext, duration: .oneHour, now: baseNow)

        // Reload from UserDefaults to confirm persistence across launches.
        let reloaded = MobileDecisionSnoozeStore(defaults: defaults, storageKey: "test.snooze", now: baseNow.addingTimeInterval(1800))
        #expect(reloaded.isSnoozed(firstContext, now: baseNow.addingTimeInterval(1800)))
        #expect(!reloaded.isSnoozed(firstContext, now: baseNow.addingTimeInterval(3601)))

        // While snoozed, the hub excludes the decision from live counts and rows.
        let projection = buildProjection(projects: [p1], rows: [firstAsk])
        let snoozedHub = MobileHomeHub.build(
            projection: projection,
            needingYou: projection.sections().needsYou,
            workingCounts: [:],
            snoozeStore: reloaded,
            filter: .all,
            now: baseNow.addingTimeInterval(1800)
        )
        #expect(snoozedHub.allLiveCount == 0)
        #expect(snoozedHub.projects.first?.liveDecisionCount == 0)

        // A newer occurrence on the same worktree immediately unsnoozes it.
        let newerAsk = makeWorktree(
            "pin-drop",
            stop: makeStop(need: "Question 2?", options: [.init(label: "C"), .init(label: "D")], ageSeconds: 10)
        )
        let newerContext = SidebarWorktreeContext(worktree: newerAsk)
        #expect(!reloaded.isSnoozed(newerContext, now: baseNow.addingTimeInterval(1800)))
    }

    @Test func revealingASnoozedPermissionKeepsTheOriginalDeadline() throws {
        let suite = "mobile-permission-snooze-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MobileDecisionSnoozeStore(defaults: defaults, now: baseNow)
        func context(displayedAt: Double?) -> SidebarWorktreeContext {
            var sidebar = SidebarWorktreeMetadata(id: "wt", projectID: "p")
            sidebar.attentionDisplayTimes = displayedAt.map { ["agent": $0] }
            return SidebarWorktreeContext(worktree: WorktreePanes(path: "/wt", displayName: "wt",
                repoDisplayName: "Project", displayBranch: "wt", state: .running, isMainCheckout: false,
                prBadge: nil, stats: nil, attentionText: nil,
                layout: .leaf(sessionName: "agent", title: "", attentionText: "Claude needs permission", isBusy: false,
                    attentionSource: .agentStop, attentionTimestamp: baseNow), sidebar: sidebar))
        }
        let original = context(displayedAt: nil)
        let revealed = context(displayedAt: baseNow.timeIntervalSinceReferenceDate + 10)
        #expect(original.questionOccurrence != revealed.questionOccurrence)
        store.snooze(original, duration: .oneHour, now: baseNow)
        #expect(store.isSnoozed(revealed, now: baseNow.addingTimeInterval(30)))
    }
}
