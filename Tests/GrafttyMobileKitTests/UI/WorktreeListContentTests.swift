#if canImport(UIKit)
import Testing
import Foundation
import GrafttyProtocol
import GrafttyCommandUI
import GrafttyRemoteClient
import SwiftUI
import UIKit
import WebKit
@testable import GrafttyMobileKit

@MainActor
@Suite("WorktreeListContent — extracted picker preserves callbacks")
struct WorktreeListContentTests {

    @Test("@spec IPAD-1.22: While the iPad split-view sidebar has a compact column size class, the application shall retain the project rail and select projects within the sidebar rather than push compact navigation destinations.", arguments: [true, false])
    func splitViewSidebarRetainsProjectSelection(collapsed: Bool) async throws {
        let suite = "ipad-project-selection-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SidebarLayoutPolicy.projectRailSettingKey)
        let navigation = SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: collapsed)
        let rows = [sampleWorktree(path: "/repo/first")]
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        let feed = makeFeed(frames.stream)
        frames.continuation.yield(.frame(.snapshot(rows)))
        let controller = UIHostingController(rootView: WorktreeListContent(
            feed: feed, isSidebar: true,
            onSelect: { _, _ in }, onSelectPane: { _, _, _ in }, navigation: navigation
        ).defaultAppStorage(defaults).environment(\.horizontalSizeClass, .compact))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 500, height: 700))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var railScrollView: UIScrollView?
        func findRail(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView,
               scroll.bounds.width == (collapsed ? 48 : 196) { return scroll }
            return view.subviews.lazy.compactMap { findRail(in: $0) }.first
        }
        // Loading and SwiftUI mounting are asynchronous. Wait for the rail,
        // without relying on private SwiftUI view names or a fixed delay.
        for _ in 0..<50 {
            controller.view.layoutIfNeeded()
            railScrollView = findRail(in: controller.view)
            if railScrollView != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(railScrollView != nil)
        let project = SidebarProjection.projects(rows)[0]
        let session = MobileWorktreeListSession()
        WorktreeListContent.applyProjectSelection(project, navigation: navigation, session: session, keepsCreations: false)
        #expect(navigation.selectedProjectID == project.id)
        #expect(session.selectionGeneration == 1)
    }

    @Test("@spec IOS-4.38: When a compact mobile project is selected, the application shall push its worktrees as a separate native navigation destination so the system Back button and edge swipe return to the project list.")
    func projectDestinationHasItsOwnSelection() {
        let project = SidebarProject(id: "repo", repositoryID: "repo", name: "Repo")
        let step = ProjectStep(project: project)
        let feed = MultiHostFeed(coordinator: nil)
        let root = WorktreePickerView(feed: feed,
            onSelect: { _, _ in }, onSelectPane: { _, _, _ in })
        let destination = WorktreePickerView(feed: feed,
            onSelect: { _, _ in }, onSelectPane: { _, _, _ in }, project: step.project)
        #expect(root.project == nil)
        #expect(destination.project?.id == "repo")
        let navigation = SidebarNavigationState(prefix: "project-route-\(UUID())")
        navigation.showProject("different-project")
        // Changing shared sidebar selection must not replace either stack level.
        #expect(root.project == nil)
        #expect(destination.project?.id == "repo")
    }

    @Test("A compact destination naming one host's project lists the merged project's rows", .timeLimit(.minutes(1)))
    func destinationNamingAMemberProjectListsRows() async throws {
        let suite = "worktree-member-destination-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let member = SidebarProject(id: "member", repositoryID: "/repo", name: "repo", originKey: "github.com/acme/repo")
        let row = WorktreePanes(path: "/repo/first", displayName: "first", repoDisplayName: "repo", displayBranch: "main", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: SidebarWorktreeMetadata(id: "member:first", projectID: member.id))
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        frames.continuation.yield(.frame(.snapshot([row], sidebar: SidebarSnapshot(projects: [member]))))
        let hosted = try host(WorktreeListContent(
            feed: makeFeed(frames.stream),
            onSelect: { _, _ in }, onSelectPane: { _, _, _ in },
            navigation: SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true),
            project: member
        ), defaults: defaults)
        defer { hosted.isHidden = true }
        try await waitUntilRendered(hosted, ["first"])
    }

    @Test("Selecting a project cancels an outstanding report open, including offline projects")
    func projectChangesCancelReportOpen() {
        let defaults = UserDefaults(suiteName: "selection-\(UUID())")!
        let navigation = SidebarNavigationState(prefix: "test", defaults: defaults)
        let session = MobileWorktreeListSession()
        for isAvailable in [true, false] {
            let pending = session.selectionGeneration
            let project = SidebarProject(id: "project", repositoryID: "repo", name: "Project", isAvailable: isAvailable)
            WorktreeListContent.applyProjectSelection(project, navigation: navigation, session: session, keepsCreations: true)
            #expect(!WorktreeListContent.shouldApplySelectionIntent(capturedGeneration: pending, currentGeneration: session.selectionGeneration))
            #expect(navigation.selectedProjectID == "project")
            #expect(!navigation.compactShowsProjects)
        }

    }

    @Test("A selection reported after the user chose from it does not cancel that choice")
    func lateSelectionKeepsTheChoice() {
        let session = MobileWorktreeListSession()
        let choice = session.choose(whileShowing: "/shown")
        session.selectionMoved(to: "/shown")
        #expect(session.selectionGeneration == choice)
        session.selectionMoved(to: "/elsewhere")
        #expect(session.selectionGeneration != choice)
    }

    /// A feed reading one host's frames, with no real connections.
    private func makeFeed(_ stream: AsyncStream<RemoteWorktreeUpdate>) -> MultiHostFeed {
        let feed = MultiHostFeed(coordinator: nil, updates: { _ in stream })
        feed.setHosts([sampleHost()])
        Task { await feed.observe() }
        return feed
    }

    private func sampleHost() -> Host {
        Host(
            id: UUID(),
            label: "test",
            baseURL: URL(string: "https://test.local")!,
            addedAt: Date(),
            lastUsedAt: nil
        )
    }

    @Test("@spec IOS-13.30: While a mobile worktree delete confirmation is open, the application shall keep its row in its section and position through live activity updates.", .timeLimit(.minutes(1)))
    func deleteConfirmationKeepsItsRowDuringActivityUpdates() async throws {
        let suite = "worktree-delete-hold-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func candidate(busy: Bool) -> WorktreePanes {
            WorktreePanes(path: "/repo/target", displayName: busy ? "target updated" : "target", repoDisplayName: "repo", displayBranch: "target",
                state: .running, isMainCheckout: false,
                prBadge: .init(number: 1, state: .merged, checks: .success, url: URL(string: "https://example.com/pull/1")!),
                stats: nil, attentionText: nil,
                layout: .leaf(sessionName: "target-pane", title: "Target agent", attentionText: nil, isBusy: busy, attentionSource: nil))
        }
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        defer { frames.continuation.finish() }
        frames.continuation.yield(.frame(.snapshot([sampleWorktree(path: "/repo/first"), candidate(busy: false)])))
        let window = try host(WorktreeListContent(
            feed: makeFeed(frames.stream), isSidebar: true,
            onSelect: { _, _ in }, onSelectPane: { _, _, _ in },
            navigation: SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true)
        ), defaults: defaults)
        defer { window.isHidden = true }
        try await waitUntilRendered(window, ["Remove worktree target"])
        let remove = try #require(renderedObjects(in: window)["Remove worktree target"])
        let originalY = remove.accessibilityFrame.minY
        try #require(remove.accessibilityActivate())

        let root = try #require(window.rootViewController)
        for _ in 0..<100 where root.presentedViewController == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let confirmation = try #require(root.presentedViewController as? UIAlertController)
        #expect(confirmation.title == "Delete “target”?")
        // A pushed update would move the target from Recent into a different ForEach.
        frames.continuation.yield(.frame(.snapshot([candidate(busy: true), sampleWorktree(path: "/repo/first")])))
        try await waitUntilRendered(window, ["Remove worktree target updated"])
        #expect(root.presentedViewController === confirmation)
        #expect(!confirmation.isBeingDismissed)
        let heldRemove = try #require(renderedObjects(in: window)["Remove worktree target updated"])
        #expect(abs(heldRemove.accessibilityFrame.minY - originalY) < 1)
    }

    @Test("A search without a match says so (LAYOUT-2.343)", .timeLimit(.minutes(1)))
    func searchWithoutMatchShowsMessage() async throws {
        let suite = "worktree-search-empty-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        defer { frames.continuation.finish() }
        frames.continuation.yield(.frame(.snapshot([sampleWorktree(path: "/repo/first")])))
        let navigation = SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true)
        let window = try host(WorktreeListContent(
            feed: makeFeed(frames.stream), isSidebar: true,
            onSelect: { _, _ in }, onSelectPane: { _, _, _ in }, navigation: navigation
        ), defaults: defaults)
        defer { window.isHidden = true }
        try await waitUntilRendered(window, ["first"])
        navigation.query = "zzzz"
        try await waitUntilRendered(window, ["No worktrees match “zzzz”"])
        // The old row can outlast the first frame that shows the message.
        for _ in 0..<150 where renderedObjects(in: window)["first"] != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(renderedObjects(in: window)["first"] == nil)
    }

    @Test("@spec IOS-13.36: When the user deletes a merged mobile worktree whose row shows the trailing trash icon, the application shall anchor the confirmation popover to that trash icon rather than the whole row.", .timeLimit(.minutes(1)))
    func mergedWorktreeDeleteConfirmationPointsToTrashIcon() async throws {
        let suite = "worktree-delete-trash-anchor-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let merged = WorktreePanes(path: "/repo/merged", displayName: "merged", repoDisplayName: "repo", displayBranch: "merged",
            state: .running, isMainCheckout: false,
            prBadge: .init(number: 7, state: .merged, checks: .success, url: URL(string: "https://example.com/pull/7")!),
            stats: nil, attentionText: nil, layout: nil)
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        defer { frames.continuation.finish() }
        frames.continuation.yield(.frame(.snapshot([merged])))
        let window = try host(WorktreeListContent(
            feed: makeFeed(frames.stream), isSidebar: true,
            onSelect: { _, _ in }, onSelectPane: { _, _, _ in },
            navigation: SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true)
        ), defaults: defaults)
        defer { window.isHidden = true }
        try await waitUntilRendered(window, ["Remove worktree merged"])
        let remove = try #require(renderedObjects(in: window)["Remove worktree merged"])
        let removeFrame = remove.accessibilityFrame
        try #require(remove.accessibilityActivate())

        let root = try #require(window.rootViewController)
        for _ in 0..<100 where root.presentedViewController == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let confirmation = try #require(root.presentedViewController as? UIAlertController)
        let popover = try #require(confirmation.popoverPresentationController)
        let sourceView = try #require(popover.sourceView)
        let anchorInWindow = sourceView.convert(popover.sourceRect, to: window)
        #expect(anchorInWindow.width <= removeFrame.width + 2,
            "Popover anchored to width \(anchorInWindow.width) instead of trash button \(removeFrame)")
        #expect(anchorInWindow.minX >= removeFrame.minX - 2 && anchorInWindow.maxX <= removeFrame.maxX + 2,
            "Popover anchor \(anchorInWindow) does not align with trash button \(removeFrame)")
        #expect(anchorInWindow.midX >= removeFrame.midX - 1,
            "Popover anchor \(anchorInWindow) should point at the trailing trash glyph inside \(removeFrame)")

        let nonMerged = sampleWorktree(path: "/repo/open")
        let staleMerged = WorktreePanes(path: "/repo/stale", displayName: "stale", repoDisplayName: "repo", displayBranch: "stale",
            state: .stale, isMainCheckout: false, prBadge: merged.prBadge, stats: nil, attentionText: nil, layout: nil)
        let mainMerged = WorktreePanes(path: "/repo", displayName: "repo", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: merged.prBadge, stats: nil, attentionText: nil, layout: nil)
        #expect(PendingWorktreeDelete.anchor(for: merged, fromTile: false) == .removeButton)
        #expect(PendingWorktreeDelete.anchor(for: merged, fromTile: true) == .tile)
        #expect(PendingWorktreeDelete.anchor(for: nonMerged, fromTile: false) == .row)
        #expect(PendingWorktreeDelete.anchor(for: staleMerged, fromTile: false) == .row)
        #expect(PendingWorktreeDelete.anchor(for: mainMerged, fromTile: false) == .row)

        // Reconciliation clears orphaned confirmations when the row vanishes, changes action, or loses its trash button.
        let pendingMerged = PendingWorktreeDelete(worktree: merged, action: .delete, anchor: .removeButton)
        #expect(PendingWorktreeDelete.reconciled(pendingMerged, in: [merged]) == pendingMerged)
        #expect(PendingWorktreeDelete.reconciled(pendingMerged, in: []) == nil)
        let unmergedSamePath = WorktreePanes(path: merged.path, displayName: merged.displayName, repoDisplayName: merged.repoDisplayName,
            displayBranch: merged.displayBranch, state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        #expect(PendingWorktreeDelete.reconciled(pendingMerged, in: [unmergedSamePath]) == nil)
        let pinnedSamePath = WorktreePanes(path: merged.path, displayName: merged.displayName, repoDisplayName: merged.repoDisplayName,
            displayBranch: merged.displayBranch, state: .running, isMainCheckout: false, prBadge: merged.prBadge, stats: nil, attentionText: nil, layout: nil,
            sidebar: .init(id: merged.path, projectID: "repo", isPinned: true))
        #expect(PendingWorktreeDelete.reconciled(pendingMerged, in: [pinnedSamePath]) == nil)
        let fromPinnedRow = PendingWorktreeDelete(worktree: pinnedSamePath, action: .delete, anchor: .removeButton)
        #expect(PendingWorktreeDelete.reconciled(fromPinnedRow, in: [pinnedSamePath]) == fromPinnedRow)
        let deletingSamePath = WorktreePanes(path: merged.path, displayName: merged.displayName, repoDisplayName: merged.repoDisplayName,
            displayBranch: merged.displayBranch, state: .deleting, isMainCheckout: false, prBadge: merged.prBadge, stats: nil, attentionText: nil, layout: nil)
        #expect(PendingWorktreeDelete.reconciled(pendingMerged, in: [deletingSamePath]) == nil)
    }

    /// The host can take two seconds to answer. A confirmation that opens after the user
    /// moved on would also hold the rows still with nothing on screen to dismiss.
    @Test func lateDeletePreviewDoesNotReopenAWithdrawnConfirmation() {
        let first = PendingWorktreeDelete(worktree: sampleWorktree(path: "/repo/first"), action: .delete, anchor: .row, preview: .asking)
        let second = PendingWorktreeDelete(worktree: sampleWorktree(path: "/repo/second"), action: .delete, anchor: .row, preview: .asking)
        let preview = WorktreeDeletionPreview(ignoredFiles: .init(files: [".env"]))

        #expect(PendingWorktreeDelete.answered(first, with: preview, pending: first)?.knownPreview == preview)
        #expect(PendingWorktreeDelete.answered(first, with: preview, pending: nil) == nil)
        #expect(PendingWorktreeDelete.answered(first, with: preview, pending: second) == second)
        #expect(PendingWorktreeDelete.reconciled(first, in: [second.worktree]) == nil)
    }

    @Test("@spec IOS-4.52: While a paired host's worktree list is displayed, when the host pushes a changed panes-state frame, the application shall render it without fetching the list again.", .timeLimit(.minutes(1)))
    func pushedFrameUpdatesTheListWithoutAFetch() async throws {
        let suite = "worktree-push-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = [sampleWorktree(path: "/repo/first")]
        let pushed = initial + [sampleWorktree(path: "/repo/second")]
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        frames.continuation.yield(.frame(.snapshot(initial)))
        let hosted = try host(WorktreeListContent(
            feed: makeFeed(frames.stream),
            onSelect: { _, _ in }, onSelectPane: { _, _, _ in },
            navigation: SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true)
        ), defaults: defaults)
        defer { hosted.isHidden = true }

        try await waitUntilRendered(hosted, ["first"])
        frames.continuation.yield(.frame(.snapshot(pushed)))
        try await waitUntilRendered(hosted, ["first", "second"])
    }

    @Test("@spec IOS-13.14: When the compact Projects screen appears, the application shall clear any worktree search, because a list opened afterwards would filter by it with its search field hidden.", .timeLimit(.minutes(1)))
    func projectsScreenClearsALeftoverSearch() async throws {
        let suite = "worktree-projects-search-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SidebarLayoutPolicy.projectRailSettingKey)
        let navigation = SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true)
        navigation.query = "left over"
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        frames.continuation.yield(.frame(.snapshot([sampleWorktree(path: "/repo/first")])))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
        window.rootViewController = UIHostingController(rootView: rendered(WorktreeListContent(
            feed: makeFeed(frames.stream), onSelect: { _, _ in }, onSelectPane: { _, _, _ in }, navigation: navigation
        ), defaults: defaults))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for _ in 0..<150 where !navigation.query.isEmpty {
            window.rootViewController?.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(navigation.query.isEmpty)
    }

    @Test("@spec IOS-13.51: While iPhone Home displays a project card, the application shall show exactly one disclosure chevron in its header.")
    func homeProjectHasOneChevron() async throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let window = try hostProjects([activityWorktree("idle")])
        defer { window.isHidden = true }
        try await waitUntilRendered(window, ["repo"])
        let header = try #require(renderedObjects(in: window)["repo"])
        let frame = window.convert(header.accessibilityFrame, from: window.screen.coordinateSpace)

        // Decorative chevrons are hidden from accessibility. Count separate marks
        // in the trailing strip of a short project header with no badges.
        let gray = try #require(CGContext(data: nil, width: 80, height: 20,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let rtl = window.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let start = rtl ? frame.minX : frame.maxX - CGFloat(gray.width)
        gray.translateBy(x: -start, y: CGFloat(gray.height) / 2 - frame.midY)
        window.layer.render(in: gray)
        let pixels = Data(bytes: try #require(gray.data), count: gray.bytesPerRow * gray.height)
        let columns = (0..<gray.width).map { x in
            let background = Int(pixels[x])
            return (1..<gray.height).contains { y in
                abs(Int(pixels[y * gray.bytesPerRow + x]) - background) > 20
            }
        }
        let marks = columns.split(separator: false)
        #expect(marks.count == 1)
    }

    @Test("@spec IOS-13.23: While iPhone Home has live decisions or unread updates, the application shall group live decisions under each project card in Ready to decide and Needs terminal tiers, fold updates into that project's footer, and keep updates accessible and clearable from the footer.", .timeLimit(.minutes(1)))
    func projectsShowOneAttentionSection() async throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let rows = [
            activityWorktree("asking", layout: .leaf(sessionName: "ask", title: "Agent", attentionText: "Which branch?", isBusy: false, attentionSource: .agentStop)),
            activityWorktree("notifying", notice: "Ready to review"),
        ]
        let window = try hostProjects(rows)
        defer { window.isHidden = true }
        try await waitUntilRendered(window, ["Which branch?", "1 update", "Clear"])
        let objects = renderedObjects(in: window)
        #expect(!objects.keys.contains { $0.hasPrefix("Waiting on you") })
        #expect(objects["Ready to review"] == nil)
        let updates = try #require(objects["1 update"])
        try #require(updates.accessibilityActivate())
        try await waitUntilRendered(window, ["notifying, Update, Ready to review"])
        let clear = try #require(renderedObjects(in: window)["Clear"])
        try #require(clear.accessibilityActivate())
        for _ in 0..<100 where renderedObjects(in: window)["1 update"] != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(renderedObjects(in: window)["1 update"] == nil)
    }

    @Test
    func phoneHomeExposesSeparateQuestionAndAttachmentButtons() async throws {
        let question = "Publish Friday’s shift?"
        let name = "friday-evening-harbor-berth-reassignment-schedule-diff.html"
        var actions: [String] = []
        let row = MobileHomePreviewDecision(question: question,
            preview: MobileHomePreviewReference(filename: name, isConfirmed: false),
            canPreview: true, openDecision: { actions.append("decision") }, openPreview: { actions.append("file") })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 700))
        window.rootViewController = UIHostingController(rootView: row.dynamicTypeSize(.accessibility1)
            .accessibilityElement(children: .contain).environment(\.accessibilityEnabled, true))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        try await waitUntilRendered(window, [question, "Preview \(name)"])
        let objects = renderedObjects(in: window)
        let decision = try #require(objects[question])
        let file = try #require(objects["Preview \(name)"])
        for button in [decision, file] {
            #expect(button.accessibilityTraits.contains(.button))
            #expect(button.accessibilityFrame.height.rounded() >= 44)
        }
        #expect(decision.accessibilityFrame.maxY <= file.accessibilityFrame.minY)
        #expect(objects["Decide"] == nil)
        try #require(file.accessibilityActivate())
        #expect(actions == ["file"])
        try #require(decision.accessibilityActivate())
        #expect(actions == ["file", "decision"])
    }

    @Test(.timeLimit(.minutes(1)))
    func phoneHomeInlineQuickDecideSendsAnswer() async throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        var recap = AttentionRecap(title: "Pin", completed: "Measured targets", next: "Wait", need: "Use both halves?")
        recap.catchUp = "Matching Mac halves the phone target."
        recap.options = [.init(label: "Use both halves", cost: "36pt zones", suggested: true), .init(label: "Keep one target")]
        let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: .now, recap: recap, paneSlotID: "slot-1", providerSessionKey: "agent")
        let row = activityWorktree("graftty-pin", layout: .leaf(sessionName: "p1", title: "Claude", attentionText: nil, isBusy: false, attentionSource: nil),
                                   stop: stop, paneIDs: ["p1": "slot-1"])
        var answered: AttentionAnswer?
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        frames.continuation.yield(.frame(.snapshot([row])))
        frames.continuation.finish()
        let defaults = try #require(UserDefaults(suiteName: "worktree-inline-answer-\(UUID())"))
        defaults.set(true, forKey: SidebarLayoutPolicy.projectRailSettingKey)
        let list = WorktreeListContent(feed: makeFeed(frames.stream), onSelect: { _, _ in }, onSelectPane: { _, _, _ in },
            navigation: SidebarNavigationState(prefix: "test", defaults: defaults))
            .environment(\.worktreeContextActions, WorktreeContextActions(openWorktree: { _, _ in true }, answerQuestion: { answer in
                answered = answer
                return nil
            }))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
        window.rootViewController = UIHostingController(rootView: list.defaultAppStorage(defaults)
            .accessibilityElement(children: .contain)
            .environment(\.accessibilityEnabled, true))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        try await waitUntilRendered(window, ["READY TO DECIDE", "Use both halves?"])
        let expandButton = try #require(renderedObjects(in: window)["Use both halves?"])
        try #require(expandButton.accessibilityActivate())
        try await waitUntilRendered(window, ["Send"])
        let sendButton = try #require(renderedObjects(in: window)["Send"])
        try #require(sendButton.accessibilityActivate())
        for _ in 0..<100 where answered == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(answered?.text == "Use both halves")
        #expect(answered?.paneID == "p1")
    }

    @Test("@spec IOS-13.44: When the user chooses Show report on an All Projects question, the application shall present that worktree’s report.")
    func opensReportOnQuestionCard() async throws {
        let row = activityWorktree("asking", layout: .leaf(sessionName: "ask", title: "Agent",
            attentionText: "Which branch?", isBusy: false, attentionSource: .agentStop))
        let window = try hostProjects([row])
        defer { window.isHidden = true }
        try await waitUntilRendered(window, ["asking"])
        let heading = try #require(renderedObjects(in: window)["asking"])
        let action = try #require(heading.accessibilityCustomActions?.first { $0.name == "Show report" })
        try #require(action.actionHandler?(action) == true)
        for _ in 0..<100 where window.rootViewController?.presentedViewController == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(window.rootViewController?.presentedViewController != nil)
    }

    @Test("@spec IOS-13.24: While agents are working across projects on iPhone, the application shall list them in a dedicated Working tab rather than above projects, including agents in pinned worktrees and multiple working agents in one worktree.", .timeLimit(.minutes(1)))
    func projectsListWorkingAgents() async throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let pinned = activityWorktree("pinned", pinned: true, layout: .split(direction: .horizontal, ratio: 0.5,
            left: .leaf(sessionName: "build", title: "Build agent", attentionText: nil, isBusy: true, attentionSource: nil),
            right: .leaf(sessionName: "test", title: "Test agent", attentionText: nil, isBusy: true, attentionSource: nil)))
        let temporary = activityWorktree("temporary", project: "other", layout: .leaf(sessionName: "release",
            title: "Release agent", attentionText: "Artifact uploaded", isBusy: true, attentionSource: .userNotify))
        let idle = activityWorktree("idle", layout: .leaf(sessionName: "idle", title: "Idle agent", attentionText: nil, isBusy: false, attentionSource: nil))
        var selectedPane: String?
        let window = try hostProjects([pinned, temporary, idle], onSelectPane: { _, _, pane in
            selectedPane = pane.sessionName
        })
        defer { window.isHidden = true }
        try await waitUntilRendered(window, ["Working · 3", "Jump to repo", "Jump to other"])
        let workingTab = try #require(renderedObjects(in: window)["Working · 3"])
        try #require(workingTab.accessibilityActivate())
        try await waitUntilRendered(window, ["Build agent", "Test agent", "Release agent"])
        let objects = renderedObjects(in: window)
        #expect(objects["Idle agent"] == nil)
        let testAgent = try #require(objects["Test agent"])
        try #require(testAgent.accessibilityActivate())
        for _ in 0..<100 where selectedPane == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(selectedPane == "test")
    }

    @Test(.timeLimit(.minutes(1)))
    func projectsWorkingExcludesStoppedPaneWhileLivenessCatchesUp() async throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: .now,
            recap: .init(title: "Build", completed: "Build finished", next: "Wait for answer", need: "Ship it?"),
            paneSlotID: "build-slot")
        let row = activityWorktree("mixed", layout: .split(direction: .horizontal, ratio: 0.5,
            left: .leaf(sessionName: "build", title: "Build agent", attentionText: nil, isBusy: true, attentionSource: nil),
            right: .leaf(sessionName: "test", title: "Test agent", attentionText: nil, isBusy: true, attentionSource: nil)),
            stop: stop, paneIDs: ["build": "build-slot"])
        let window = try hostProjects([row])
        defer { window.isHidden = true }
        try await waitUntilRendered(window, ["Ship it?", "Working · 1"])
        let workingTab = try #require(renderedObjects(in: window)["Working · 1"])
        try #require(workingTab.accessibilityActivate())
        try await waitUntilRendered(window, ["Test agent"])
        #expect(renderedObjects(in: window)["Build agent"] == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func projectsWorkingRowsWaitForTheFingerToLift() async throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let working = activityWorktree("building", layout: .leaf(sessionName: "build", title: "Build agent",
            attentionText: nil, isBusy: true, attentionSource: nil))
        let stopped = activityWorktree("building", layout: .leaf(sessionName: "build", title: "Build agent",
            attentionText: nil, isBusy: false, attentionSource: nil))
        let reviewing = activityWorktree("reviewing", layout: .leaf(sessionName: "review", title: "Review agent",
            attentionText: nil, isBusy: true, attentionSource: nil))
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        defer { frames.continuation.finish() }
        frames.continuation.yield(.frame(.snapshot([working])))
        let feed = makeFeed(frames.stream)
        let window = try hostProjects(feed)
        defer { window.isHidden = true }
        try await waitUntilRendered(window, ["Working · 1"])
        let workingTab = try #require(renderedObjects(in: window)["Working · 1"])
        try #require(workingTab.accessibilityActivate())
        try await waitUntilRendered(window, ["Build agent"])
        let touch = try #require(window.gestureRecognizers?.compactMap { $0 as? ListTouchRecognizer }.first)
        touch.touchBegan(insideTrackedView: true)
        // Let the hosted list capture its row positions before the next frame.
        try await Task.sleep(for: .milliseconds(50))
        frames.continuation.yield(.frame(.snapshot([stopped, reviewing])))
        for _ in 0..<100 where feed.state.liveRows.count != 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(feed.state.liveRows.count == 2)
        #expect(renderedObjects(in: window)["Build agent"] != nil)
        #expect(renderedObjects(in: window)["Review agent"] == nil)
        touch.stopTracking()
        try await waitUntilRendered(window, ["Review agent"])
    }

    @Test("@spec IOS-13.49: When a compact iPhone terminal is opened directly from Home, navigating back shall return to Home rather than to that project's worktree list.")
    func backFromHomeOpenedTerminalReturnsToHome() throws {
        let host = Host(label: "Mac", baseURL: URL(string: "https://example.invalid")!)
        let project = SidebarProject(id: "app", repositoryID: "app", name: "app")
        let wt = activityWorktree("feature", layout: .leaf(sessionName: "s1", title: "Claude", attentionText: "Ship?", isBusy: false, attentionSource: .agentStop))
        let leaf = try #require(wt.layout?.leaves.first)
        let appState = MobileAppModel()

        var homePath = NavigationPath()
        RootView.applyCompactPaneSelection(leaf, in: wt, host: host, project: nil, appState: appState, navigationPath: &homePath)
        #expect(homePath.count == 1)
        let homeStep = SessionStep(host: host, worktreePath: wt.path, sessionName: "s1", title: "Claude",
                                   worktreeProject: project, returnsToHome: true)
        RootView.applyCompactBack(step: homeStep, appState: appState, navigationPath: &homePath, showsProjectRail: true)
        #expect(homePath.isEmpty)
        #expect(appState.sidebarNavigation.compactShowsProjects == true)

        var projectPath = NavigationPath()
        let projectStep = SessionStep(host: host, worktreePath: wt.path, sessionName: "s1", title: "Claude",
                                      worktreeProject: project, returnsToHome: false)
        RootView.applyCompactBack(step: projectStep, appState: appState, navigationPath: &projectPath, showsProjectRail: true)
        #expect(projectPath.count == 1)
        #expect(appState.sidebarNavigation.compactShowsProjects == false)
    }

    @Test("@spec IOS-13.27: When a question-card drag ends with more vertical than horizontal displacement or its projected endpoint crosses the origin, the application shall leave the card in place and preserve terminal control.")
    func questionSwipeUsesTheReleaseDirection() {
        #expect(MobileAskDeck.swipeAction(translation: CGSize(width: 100, height: 0),
                                         predicted: CGSize(width: 110, height: 0)) == .open)
        #expect(MobileAskDeck.swipeAction(translation: CGSize(width: -30, height: 5),
                                         predicted: CGSize(width: -200, height: 8)) == .later)
        #expect(MobileAskDeck.swipeAction(translation: CGSize(width: 45, height: 130),
                                         predicted: CGSize(width: 200, height: 150)) == nil)
        #expect(MobileAskDeck.swipeAction(translation: CGSize(width: 100, height: 0),
                                         predicted: CGSize(width: -200, height: 0)) == nil)
    }

    @Test func tileConfirmationClosesWhenItsTileDisappears() throws {
        let pinned = activityWorktree("build", pinned: true)
        let pending = PendingWorktreeDelete(worktree: pinned, action: .delete, anchor: .tile)
        #expect(PendingWorktreeDelete.reconciled(pending, in: [pinned]) == pending)
        #expect(PendingWorktreeDelete.reconciled(pending, in: [activityWorktree("build")]) == nil)
        var metadata = try #require(pinned.sidebar)
        metadata.queue = .blocked(.init(reason: nil, interval: nil, now: .now))
        #expect(PendingWorktreeDelete.reconciled(pending, in: [pinned.with(sidebar: metadata)]) == pending)
        metadata.queue = .archived
        #expect(PendingWorktreeDelete.reconciled(pending, in: [pinned.with(sidebar: metadata)]) == nil)
    }

    @Test func pinnedNoticeAppearsBelowItsTile() async throws {
        // A working tile has a distinct accessibility label from the row heading.
        let row = activityWorktree("build", pinned: true, notice: "Ready to review",
            layout: .leaf(sessionName: "build", title: "Build", attentionText: nil, isBusy: true, attentionSource: nil))
        let window = try hostProjects([row], project: SidebarProjection.projects([row]).first)
        defer { window.isHidden = true }
        let tile = PinnedTile.accessibilityLabel(name: row.displayName, host: nil, state: .working)
        try await waitUntilRendered(window, [tile, "Ready to review"])
        let objects = renderedObjects(in: window)
        let tileFrame = try #require(objects[tile]).accessibilityFrame
        let noticeFrame = try #require(objects["Ready to review"]).accessibilityFrame
        #expect(tileFrame.maxY <= noticeFrame.minY)
    }

    @Test("@spec IOS-13.25: While the iPhone picker displays pinned agents, the application shall use wider tiles with four across at typical phone widths and at most five across on wider layouts.", .timeLimit(.minutes(1)), arguments: [(400.0, 4), (440.0, 5), (700.0, 5)])
    func phonePinnedTilesWrap(width: Double, columns: Int) async throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let rows = (1...6).map { activityWorktree("pin\($0)", pinned: true) }
        let window = try hostProjects(rows, project: SidebarProjection.projects(rows).first, width: width)
        defer { window.isHidden = true }
        let names = rows.map { PinnedTile.accessibilityLabel(name: $0.displayName, host: nil, state: .idle) }
        try await waitUntilRendered(window, names)
        let objects = renderedObjects(in: window)
        let frames = try names.map { try #require(objects[$0]).accessibilityFrame }
        let top = try #require(frames.map(\.minY).min())
        #expect(frames.filter { abs($0.minY - top) < 1 }.count == columns)
        #expect(frames.allSatisfy { $0.width >= 71 })
    }

    @Test("Mobile pinned shelf anchors default branch ahead of peers and falls back to 1 column when narrow", .timeLimit(.minutes(1)))
    func mobilePinnedShelfAnchorsDefaultBranchAndFallsBackWhenNarrow() async throws {
        let main = WorktreePanes(
            path: "/repo",
            displayName: "main-root",
            repoDisplayName: "repo",
            displayBranch: "main",
            state: .running,
            isMainCheckout: true,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil,
            sidebar: .init(id: "repo:main", projectID: "repo", isPinned: true)
        )
        let peerA = activityWorktree("alpha", pinned: true)
        let peerB = activityWorktree("beta", pinned: true)
        let rows = [main, peerA, peerB]
        let project = SidebarProjection.projects(rows).first
        let mainLabel = PinnedTile.accessibilityLabel(name: main.displayName, host: nil, state: .idle)
        let alphaLabel = PinnedTile.accessibilityLabel(name: peerA.displayName, host: nil, state: .idle)
        let betaLabel = PinnedTile.accessibilityLabel(name: peerB.displayName, host: nil, state: .idle)

        func hostShelf(width: Double) throws -> UIWindow {
            let suite = "worktree-anchor-shelf-\(UUID())"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defaults.set(false, forKey: SidebarLayoutPolicy.projectRailSettingKey)
            let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
            frames.continuation.yield(.frame(.snapshot(rows)))
            frames.continuation.finish()
            let list = WorktreeListContent(
                feed: makeFeed(frames.stream),
                onSelect: { _, _ in },
                onSelectPane: { _, _, _ in },
                navigation: SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true),
                project: project
            )
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 700))
            window.rootViewController = UIHostingController(rootView: rendered(list, defaults: defaults))
            window.makeKeyAndVisible()
            return window
        }

        // Wide layout (iPhone portrait / iPad sidebar): anchor leads peers on the first row.
        let wideWindow = try hostShelf(width: 390)
        defer { wideWindow.isHidden = true }
        try await waitUntilRendered(wideWindow, [mainLabel, alphaLabel, betaLabel])
        let wideObjects = renderedObjects(in: wideWindow)
        let mainFrame = try #require(wideObjects[mainLabel]).accessibilityFrame
        let alphaFrame = try #require(wideObjects[alphaLabel]).accessibilityFrame
        let betaFrame = try #require(wideObjects[betaLabel]).accessibilityFrame
        #expect(abs(mainFrame.minY - alphaFrame.minY) < 1)
        #expect(mainFrame.minX < alphaFrame.minX)
        #expect(alphaFrame.minX < betaFrame.minX)

        // Narrow 1-column fallback: anchor stacks above peers without overlap.
        let narrowWindow = try hostShelf(width: 150)
        defer { narrowWindow.isHidden = true }
        try await waitUntilRendered(narrowWindow, [mainLabel, alphaLabel])
        let narrowObjects = renderedObjects(in: narrowWindow)
        let narrowMain = try #require(narrowObjects[mainLabel]).accessibilityFrame
        let narrowAlpha = try #require(narrowObjects[alphaLabel]).accessibilityFrame
        #expect(narrowMain.maxY <= narrowAlpha.minY + 1)
    }

    private func hostProjects(_ rows: [WorktreePanes], project: SidebarProject? = nil, width: Double = 400,
                              onSelectPane: @escaping (Host, WorktreePanes, PaneLayoutNode.Leaf) -> Void = { _, _, _ in }) throws -> UIWindow {
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        frames.continuation.yield(.frame(.snapshot(rows)))
        frames.continuation.finish()
        return try hostProjects(makeFeed(frames.stream), project: project, width: width, onSelectPane: onSelectPane)
    }

    private func hostProjects(_ feed: MultiHostFeed, project: SidebarProject? = nil, width: Double = 400,
                              navigation: SidebarNavigationState? = nil,
                              onSelect: @escaping (Host, WorktreePanes) -> Void = { _, _ in },
                              onSelectPane: @escaping (Host, WorktreePanes, PaneLayoutNode.Leaf) -> Void = { _, _, _ in }) throws -> UIWindow {
        let defaults = try #require(UserDefaults(suiteName: "worktree-projects-\(UUID())"))
        defaults.set(true, forKey: SidebarLayoutPolicy.projectRailSettingKey)
        let list = WorktreeListContent(feed: feed, onSelect: onSelect, onSelectPane: onSelectPane,
            navigation: navigation ?? SidebarNavigationState(prefix: "test", defaults: defaults), project: project)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 700))
        window.rootViewController = UIHostingController(rootView: rendered(list, defaults: defaults))
        window.makeKeyAndVisible()
        return window
    }

    @Test("@spec IOS-13.31: When a mobile pinned tile is tapped while its relayed worktree is available, the application shall navigate to the worktree through the paired intermediary.", .timeLimit(.minutes(1)))
    func opensPinnedTileThroughLiveRelay() async throws {
        let directory = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gateway = try RemoteConnectionTestSupport.makePairedHost(directory: directory)
        let coordinator = RemoteConnectionCoordinator(directory: directory)
        let row = activityWorktree("relay-pin", pinned: true).with(path: "relay-worktree-pin",
            layout: .leaf(sessionName: "relay-pane-pin", title: "Codex", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: .init(deviceID: RemoteDeviceID(value: "unpaired-worker"), deviceLabel: "Worker", relayDepth: 1))
        let feed = MultiHostFeed(coordinator: coordinator)
        feed.setHosts([gateway])
        feed.receive(.frame(.snapshot([row])), from: gateway)
        var selection: (Host, WorktreePanes)?
        let window = try hostProjects(feed, project: SidebarProjection.projects([row]).first,
            onSelect: { selection = ($0, $1) })
        defer { window.isHidden = true }
        let name = PinnedTile.accessibilityLabel(name: row.displayName, host: nil, state: .idle)
        try await waitUntilRendered(window, [name])
        try #require(renderedObjects(in: window)[name]?.accessibilityActivate() == true)
        for _ in 0..<100 where selection == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(selection?.0.id == gateway.id)
        #expect(selection?.1.path == row.path)
        #expect(selection?.1.layout?.leaves.first?.sessionName == "relay-pane-pin")
    }

    @Test(.timeLimit(.minutes(1)))
    func pinnedPileFansOutInlineAndOpensSelectedHost() async throws {
        let directory = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let studioHost = try RemoteConnectionTestSupport.makePairedHost(directory: directory)
        let miniHost = try RemoteConnectionTestSupport.makePairedHost(directory: directory)
        let coordinator = RemoteConnectionCoordinator(directory: directory)

        let studioOrigin = WorktreeOrigin(deviceID: RemoteDeviceID(value: "studio"), deviceLabel: "Studio", relayDepth: 0)
        let miniOrigin = WorktreeOrigin(deviceID: RemoteDeviceID(value: "mini"), deviceLabel: "Mini", relayDepth: 0)
        let studioProject = SidebarProject(
            id: "studio:repo", repositoryID: "studio:repo", name: "repo",
            owner: studioOrigin, isAvailable: true, originKey: "github.com/org/repo"
        )
        let miniProject = SidebarProject(
            id: "mini:repo", repositoryID: "mini:repo", name: "repo",
            owner: miniOrigin, isAvailable: true, originKey: "github.com/org/repo"
        )
        let studioMain = WorktreePanes(
            path: "/repo", displayName: "repo", repoDisplayName: "repo", repositoryID: "studio:repo",
            displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil,
            attentionText: nil, layout: nil, origin: studioOrigin,
            sidebar: .init(id: "studio:main", projectID: studioProject.id, isPinned: true)
        )
        let miniMain = WorktreePanes(
            path: "/repo", displayName: "repo", repoDisplayName: "repo", repositoryID: "mini:repo",
            displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil,
            attentionText: nil, layout: nil, origin: miniOrigin,
            sidebar: .init(id: "mini:main", projectID: miniProject.id, isPinned: true)
        )

        let feed = MultiHostFeed(coordinator: coordinator)
        feed.setHosts([studioHost, miniHost])
        feed.receive(.frame(.snapshot([studioMain], sidebar: SidebarSnapshot(projects: [studioProject]))), from: studioHost)
        feed.receive(.frame(.snapshot([miniMain], sidebar: SidebarSnapshot(projects: [miniProject]))), from: miniHost)

        var selection: (Host, WorktreePanes)?
        let navigation = SidebarNavigationState(prefix: "test", defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        navigation.recordOpened(MergedWorktreeList.identity(miniMain))
        let window = try hostProjects(feed, project: studioProject, navigation: navigation, onSelect: { selection = ($0, $1) })
        defer { window.isHidden = true }

        // Collapsed pile shows as one tile summarizing both hosts.
        let pileLabel = "main, 2 hosts"
        try await waitUntilRendered(window, [pileLabel])
        try #require(renderedObjects(in: window)[pileLabel]?.accessibilityActivate() == true)

        // Inline fan-out reveals the collapse header and both individual host tiles.
        let collapseLabel = "Collapse main pile, 2 hosts"
        let studioLabel = PinnedTile.accessibilityLabel(name: "repo", host: "Studio", state: .idle)
        let miniLabel = PinnedTile.accessibilityLabel(name: "repo", host: "Mini", state: .idle)
        try await waitUntilRendered(window, [collapseLabel, studioLabel, miniLabel])

        // The same tap opens the host opened last and leaves the other one within reach.
        for _ in 0..<100 where selection == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(selection?.0.id == miniHost.id)
        // The pushed terminal selects its own host's project rather than the one the hosts share.
        navigation.selectedProjectID = miniProject.id
        try await Task.sleep(for: .milliseconds(300))
        #expect(renderedObjects(in: window)[collapseLabel] != nil)
        selection = nil

        // Tapping a fanned host tile selects that host and collapses the pile.
        try #require(renderedObjects(in: window)[studioLabel]?.accessibilityActivate() == true)
        for _ in 0..<100 where selection == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(selection?.0.id == studioHost.id)
        #expect(selection?.1.origin?.deviceLabel == "Studio")
        try await waitUntilRendered(window, [pileLabel])
    }

    private func activityWorktree(_ name: String, project: String = "repo", pinned: Bool = false,
                                  notice: String? = nil, layout: PaneLayoutNode? = nil,
                                  stop: SidebarAgentStop? = nil, paneIDs: [String: String]? = nil,
                                  agents: [AgentSessionInfo]? = nil) -> WorktreePanes {
        .init(path: "/\(project)/\(name)", displayName: name, repoDisplayName: project, displayBranch: name, state: .running,
              isMainCheckout: false, prBadge: nil, stats: nil, attentionText: notice, attentionSource: notice == nil ? nil : .userNotify,
              layout: layout, sidebar: .init(id: "\(project):\(name)", projectID: project, paneIDs: paneIDs,
                                             unseenAgentStop: stop, isPinned: pinned), agents: agents)
    }

    @Test("@spec IOS-9.22: While a mobile worktree creation is running, the application shall show its creating row in whichever worktree list is displayed and apply the same auto-selection rules across lists.", .timeLimit(.minutes(1)))
    func creationStartedInAnotherListIsShown() async throws {
        let suite = "worktree-shared-creation-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let member = SidebarProject(id: "member", repositoryID: "/repo", name: "repo")
        let existing = WorktreePanes(path: "/repo/first", displayName: "first", repoDisplayName: "repo", repositoryID: "/repo",
            displayBranch: "main", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: SidebarWorktreeMetadata(id: "member:first", projectID: member.id))
        let placeholder = WorktreePanes(path: "creating-test", displayName: "fresh-tree", repoDisplayName: "repo", repositoryID: "/repo",
            displayBranch: "fresh", state: .creating, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: SidebarWorktreeMetadata(id: "creating-test", projectID: member.id))
        // Another list, such as the Projects screen under this one, began the creation.
        let session = MobileWorktreeListSession()
        let creation = session.creation.begin(placeholder: placeholder, knownPaths: [existing.path], generation: session.selectionGeneration)
        let navigation = SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true)
        navigation.selectedProjectID = member.id
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        frames.continuation.yield(.frame(.snapshot([existing], sidebar: SidebarSnapshot(projects: [member]))))
        var selected: [String] = []
        let hosted = try host(WorktreeListContent(
            feed: makeFeed(frames.stream), onSelect: { selected.append($1.path) }, onSelectPane: { _, _, _ in },
            navigation: navigation, project: member, session: session
        ), defaults: defaults)
        defer { hosted.isHidden = true }
        try await waitUntilRendered(hosted, ["first", "fresh-tree"])

        // The host finished it and its first pane is running.
        session.creation.complete(creation, worktreePath: "/repo/fresh")
        let ready = existing.with(path: "/repo/fresh",
            layout: .leaf(sessionName: "fresh-pane", title: "Codex", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: SidebarWorktreeMetadata(id: "member:fresh", projectID: member.id))
        frames.continuation.yield(.frame(.snapshot([existing, ready], sidebar: SidebarSnapshot(projects: [member]))))
        for _ in 0..<150 where selected.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(selected == ["/repo/fresh"])
    }

    @Test("@spec IOS-9.23: When the user goes back from or browses past a mobile worktree list while a creation without an initial prompt is running, the application shall still open the created worktree when it finishes, unless the user opened another worktree or pane meanwhile.", .timeLimit(.minutes(1)))
    func creationSurvivesGoingBackToProjects() async throws {
        let suite = "worktree-creation-pop-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let member = SidebarProject(id: "member", repositoryID: "/repo", name: "repo")
        let existing = WorktreePanes(path: "/repo/first", displayName: "first", repoDisplayName: "repo", repositoryID: "/repo",
            displayBranch: "main", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: SidebarWorktreeMetadata(id: "member:first", projectID: member.id))
        let placeholder = WorktreePanes(path: "creating-pop", displayName: "fresh-tree", repoDisplayName: "repo", repositoryID: "/repo",
            displayBranch: "fresh", state: .creating, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: SidebarWorktreeMetadata(id: "creating-pop", projectID: member.id))
        let session = MobileWorktreeListSession()
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        frames.continuation.yield(.frame(.snapshot([existing], sidebar: SidebarSnapshot(projects: [member]))))
        let feed = makeFeed(frames.stream)
        var selected: [String] = []
        // The Projects list stays under the pushed project list.
        let projects = try host(WorktreeListContent(
            feed: feed, onSelect: { selected.append($1.path) }, onSelectPane: { _, _, _ in },
            navigation: SidebarNavigationState(prefix: "projects", defaults: defaults, collapsed: true), session: session
        ), defaults: defaults)
        defer { projects.isHidden = true }
        let pushedNavigation = SidebarNavigationState(prefix: "pushed", defaults: defaults, collapsed: true)
        pushedNavigation.selectedProjectID = member.id
        let pushed = try host(WorktreeListContent(
            feed: feed, onSelect: { selected.append($1.path) }, onSelectPane: { _, _, _ in },
            navigation: pushedNavigation, project: member, session: session
        ), defaults: defaults)
        try await waitUntilRendered(pushed, ["first"])
        let creation = session.creation.begin(placeholder: placeholder, knownPaths: [existing.path], generation: session.selectionGeneration)

        // Back to Projects: the pushed list disappears before the host finishes.
        pushed.rootViewController = nil
        pushed.isHidden = true
        for _ in 0..<50 where session.selectionGeneration == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(session.selectionGeneration > 0)
        session.creation.complete(creation, worktreePath: "/repo/fresh")
        let ready = existing.with(path: "/repo/fresh",
            layout: .leaf(sessionName: "fresh-pane", title: "Codex", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: SidebarWorktreeMetadata(id: "member:fresh", projectID: member.id))
        frames.continuation.yield(.frame(.snapshot([existing, ready], sidebar: SidebarSnapshot(projects: [member]))))
        for _ in 0..<150 where selected.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(selected == ["/repo/fresh"])
    }

    @Test func browsingToAProjectKeepsACreationButOpeningATerminalDoesNot() throws {
        let defaults = try #require(UserDefaults(suiteName: "creation-browse-\(UUID())"))
        let placeholder = sampleWorktree(path: "creating-browse")
        let ready = sampleWorktree(path: "/repo/fresh").with(path: "/repo/fresh",
            layout: .leaf(sessionName: "fresh-pane", title: "Codex", attentionText: nil, isBusy: false, attentionSource: nil))
        let project = SidebarProject(id: "project", repositoryID: "repo", name: "Project")

        // Pushing a project on iPhone is browsing, not a choice of worktree.
        let session = MobileWorktreeListSession()
        let browsed = session.creation.begin(placeholder: placeholder, knownPaths: [], generation: session.selectionGeneration)
        WorktreeListContent.applyProjectSelection(project, navigation: SidebarNavigationState(prefix: "a", defaults: defaults),
                                                  session: session, keepsCreations: true)
        session.creation.complete(browsed, worktreePath: ready.path)
        #expect(session.creation.takeReadySelection(in: [ready], generation: session.selectionGeneration)?.path == ready.path)

        // A notification or pane switch can reopen the selected worktree, which
        // changes no list selection, so it supersedes the creation itself.
        let state = MobileAppModel(defaults: defaults)
        let superseded = state.worktreeList.creation.begin(placeholder: placeholder, knownPaths: [],
                                                           generation: state.worktreeList.selectionGeneration)
        RootView.applyCompactSession(SessionStep(host: sampleHost(), worktreePath: "/repo/first", sessionName: "pane", title: "Pane"), to: state)
        state.worktreeList.creation.complete(superseded, worktreePath: ready.path)
        #expect(state.worktreeList.creation.takeReadySelection(in: [ready], generation: state.worktreeList.selectionGeneration) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aProjectListKeepsItsSearch() async throws {
        let suite = "worktree-project-search-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let member = SidebarProject(id: "member", repositoryID: "/repo", name: "repo")
        let row = WorktreePanes(path: "/repo/first", displayName: "first", repoDisplayName: "repo", displayBranch: "main", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: SidebarWorktreeMetadata(id: "member:first", projectID: member.id))
        let navigation = SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true)
        navigation.selectedProjectID = member.id
        navigation.query = "first"
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        frames.continuation.yield(.frame(.snapshot([row], sidebar: SidebarSnapshot(projects: [member]))))
        let hosted = try host(WorktreeListContent(
            feed: makeFeed(frames.stream), onSelect: { _, _ in }, onSelectPane: { _, _, _ in },
            navigation: navigation, project: member
        ), defaults: defaults)
        defer { hosted.isHidden = true }
        try await waitUntilRendered(hosted, ["first"])
        #expect(navigation.query == "first")
    }

    @Test("@spec IOS-13.13: While a mobile worktree list is shown, the application shall offer Edit from a More menu, replace that menu with Done while editing, and provide pull-down search in the combined list and a compact search button in the project toolbar on iOS 26 or later.", .timeLimit(.minutes(1)))
    func listOffersMoreAndSearch() async throws {
        let suite = "worktree-list-options-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: SidebarLayoutPolicy.projectRailSettingKey)
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        frames.continuation.yield(.frame(.snapshot([sampleWorktree(path: "/repo/first")])))
        let list = WorktreeListContent(feed: makeFeed(frames.stream), onSelect: { _, _ in }, onSelectPane: { _, _, _ in },
            navigation: SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
        window.rootViewController = UIHostingController(rootView: NavigationStack { rendered(list, defaults: defaults) })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await waitUntilRendered(window, ["first"])
        func navigationItems(_ controller: UIViewController) -> [UINavigationItem] {
            [controller.navigationItem] + controller.children.flatMap(navigationItems)
        }
        let items = navigationItems(try #require(window.rootViewController))
        let buttons = items.flatMap { ($0.rightBarButtonItems ?? []) + $0.trailingItemGroups.flatMap(\.barButtonItems) }
        #expect(buttons.contains { $0.title == "More" && $0.menu != nil })
        #expect(!buttons.contains { $0.title == "Edit" })
        let searching = try #require(items.first { $0.searchController != nil })
        #expect(searching.hidesSearchBarWhenScrolling)
    }

    @Test("""
@spec IPAD-1.19: While the iPad sidebar shows worktree rows, the application shall align both edges of the Needs you and Blocked cards with the pinned tray, leaving six points on each side.
""")
    func cardInsetsMatchThePinnedTray() {
        let tray = SidebarWorktreeListStyle.projectRowInsets
        #expect(tray.leading == 6)
        #expect(tray.trailing == tray.leading)
    }

    @Test("""
    @spec REMOTE-13.18: When GrafttyMobile selects a closed local or relayed \
    worktree over an authenticated management connection, the application \
    shall open the worktree before navigating to its running pane layout.
    """)
    func closedWorktreesRequireManagementOpen() {
        func worktree(state: WorktreeWireState) -> WorktreePanes {
            WorktreePanes(
                path: "worktree",
                displayName: "worktree",
                repoDisplayName: "repo",
                displayBranch: "feature",
                state: state,
                isMainCheckout: false,
                prBadge: nil,
                stats: nil,
                attentionText: nil,
                layout: nil
            )
        }

        #expect(WorktreeListContent.requiresManagementOpen(
            worktree(state: .closed),
            includesRemoteWorktrees: true,
            providerAvailable: true
        ))
        #expect(!WorktreeListContent.requiresManagementOpen(
            worktree(state: .running),
            includesRemoteWorktrees: true,
            providerAvailable: true
        ))
        #expect(!WorktreeListContent.requiresManagementOpen(
            worktree(state: .closed),
            includesRemoteWorktrees: true,
            providerAvailable: false
        ))
        #expect(!WorktreeListContent.requiresManagementOpen(
            worktree(state: .closed),
            includesRemoteWorktrees: false,
            providerAvailable: true
        ))
        #expect(WorktreeListContent.shouldApplySelectionIntent(
            capturedGeneration: 4,
            currentGeneration: 4
        ))
        #expect(!WorktreeListContent.shouldApplySelectionIntent(
            capturedGeneration: 4,
            currentGeneration: 5
        ))
    }

    @Test("downstream Mac rows expose state-specific reconnect actions")
    func remoteMacConnectionRowActions() {
        #expect(RemoteMacConnectionSummary.State.offline.mobileCanReconnect)
        #expect(RemoteMacConnectionSummary.State.failed.mobileCanReconnect)
        #expect(RemoteMacConnectionSummary.State.discovered.mobileCanReconnect)
        #expect(!RemoteMacConnectionSummary.State.connecting.mobileCanReconnect)
        #expect(RemoteMacConnectionSummary.State.connected.mobileCanReconnect)
        #expect(!RemoteMacConnectionSummary.State.needsPairing.mobileCanReconnect)
        #expect(
            RemoteMacConnectionSummary.State.discovered.mobileReconnectLabel
                == "Connect"
        )
        #expect(
            RemoteMacConnectionSummary.State.offline.mobileReconnectLabel
                == "Reconnect"
        )
    }

    @Test("""
    @spec IOS-4.29: While the initial authenticated worktree load remains \
    incomplete for at least 750 milliseconds, the application shall reveal \
    the current connection stage and elapsed time. Loads that finish sooner \
    shall keep the loading presentation compact.
    """)
    func delayedLoadingDetailsDescribeRealStages() {
        #expect(
            WorktreeLoadingView.detail(
                for: .connecting,
                hostLabel: "Studio"
            ) == "Connecting securely to Studio…"
        )
        #expect(
            WorktreeLoadingView.detail(
                for: .openingChannel,
                hostLabel: "Studio"
            ) == "Opening secure worktree channel…"
        )
        #expect(
            WorktreeLoadingView.detail(
                for: .waitingForSnapshot,
                hostLabel: "Studio"
            ) == "Waiting for worktree list…"
        )
        #expect(
            WorktreeLoadingView.detailRevealDelay == .milliseconds(750)
        )

        let startedAt = Date(timeIntervalSince1970: 100)
        #expect(WorktreeLoadingView.elapsedText(
            startedAt: startedAt,
            now: startedAt.addingTimeInterval(3.9)
        ) == "Elapsed 3s")
        #expect(WorktreeLoadingView.elapsedText(
            startedAt: startedAt,
            now: startedAt.addingTimeInterval(-1)
        ) == "Elapsed 0s")
    }

    /// The list as hosted tests render it: flat rows (no project rail) with
    /// an accessibility tree to read row names from.
    private func rendered(_ list: WorktreeListContent, defaults: UserDefaults) -> some View {
        list.defaultAppStorage(defaults)
            .accessibilityElement(children: .contain)
            .environment(\.accessibilityEnabled, true)
    }

    private func host(_ list: WorktreeListContent, defaults: UserDefaults) throws -> UIWindow {
        defaults.set(false, forKey: SidebarLayoutPolicy.projectRailSettingKey)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
        window.rootViewController = UIHostingController(rootView: rendered(list, defaults: defaults))
        window.makeKeyAndVisible()
        return window
    }

    /// Worktree display names the hosted list currently renders.
    private func renderedObjects(in window: UIWindow) -> [String: NSObject] {
        guard let root = window.rootViewController?.view else { return [:] }
        root.layoutIfNeeded()
        var labels: [String: NSObject] = [:], pending: [NSObject] = [root], seen: Set<ObjectIdentifier> = []
        while let object = pending.popLast(), seen.count < 4096 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if let label = object.accessibilityLabel { labels[label] = object }
            // A list keeps the cells of removed rows, hidden, to reuse them.
            if let view = object as? UIView { pending.append(contentsOf: view.subviews.filter { !$0.isHidden }) }
            pending.append(contentsOf: (object.accessibilityElements ?? []).compactMap { $0 as? NSObject })
            for index in 0..<max(0, min(object.accessibilityElementCount(), 128)) {
                if let child = object.accessibilityElement(at: index) as? NSObject { pending.append(child) }
            }
        }
        return labels
    }

    /// Hosted rendering is asynchronous; wait a bounded time for the rows.
    private func waitUntilRendered(_ window: UIWindow, _ names: [String],
                                   sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<150 {
            let rendered = renderedObjects(in: window)
            if names.allSatisfy({ rendered[$0] != nil }) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        let rendered = renderedObjects(in: window)
        Issue.record("Rows \(names) were not rendered; saw \(rendered.keys.sorted())", sourceLocation: sourceLocation)
        throw CancellationError()
    }

    // MARK: Command+Up and Command+Down

    @MainActor @Observable
    fileprivate final class Workspace {
        var selected: String?
        @ObservationIgnored var opened: [String] = []
        var columnVisibility = NavigationSplitViewVisibility.all
    }

    /// The iPad sidebar beside its detail column.
    @MainActor
    private final class SteppingSidebar: SteppingHost {
        struct Root: View {
            @Bindable var workspace: Workspace
            let feed: MultiHostFeed
            let navigation: SidebarNavigationState
            let controller: SidebarStepController

            var body: some View {
                RegularSplitView(columnVisibility: $workspace.columnVisibility, minSidebarWidth: 270, idealSidebarWidth: 330,
                                 maxSidebarWidth: 676, isDarkTheme: false) {
                    WorktreeListContent(feed: feed, isSidebar: true, selectedHostID: feed.hosts.first?.id,
                                        selectedWorktreePath: workspace.selected,
                                        onSelect: { _, worktree in
                                            workspace.opened.append(worktree.displayName)
                                            workspace.selected = worktree.path
                                        }, onSelectPane: { _, _, _ in },
                                        navigation: navigation, stepController: controller)
                        .accessibilityElement(children: .contain)
                        .environment(\.accessibilityEnabled, true)
                } detail: { Color.clear }
            }
        }

        let workspace = Workspace()
        let clock = VirtualClock()
        let controller: SidebarStepController
        let navigation: SidebarNavigationState
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
        private let suite = "ipad-stepping-\(UUID())"
        private let defaults: UserDefaults

        init(feed: MultiHostFeed, selected: String, rail: Bool = true) throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            defaults.set(rail, forKey: SidebarLayoutPolicy.projectRailSettingKey)
            navigation = SidebarNavigationState(prefix: "test", defaults: defaults, collapsed: true)
            controller = SidebarStepController(clock: clock)
            workspace.selected = selected
            window.traitOverrides.horizontalSizeClass = .regular
            window.rootViewController = UIHostingController(rootView: Root(workspace: workspace, feed: feed, navigation: navigation,
                                                                           controller: controller).defaultAppStorage(defaults))
            window.makeKeyAndVisible()
        }

        var rows: [WorktreeStepRow] { controller.source?.rows() ?? [] }
        var names: [String] { rows.map(\.row.row.displayName) }

        /// Opens the highlighted row. The next press then opens at once.
        func endPause() async throws {
            try await waitUntil { clock.hasPendingSleep(for: 0.3) }
            clock.advance(by: 0.31)
        }

        func press(_ count: Int = 1, forward: Bool = true) {
            for _ in 0..<count { controller.step(forward: forward) }
        }

        func tearDown() {
            controller.cancel()
            controller.source = nil
            window.isHidden = true
            window.rootViewController = nil
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private func steppingSidebar(_ rows: [WorktreePanes], rail: Bool = true) async throws -> SteppingSidebar {
        let feed = MultiHostFeed(coordinator: nil, updates: { _ in AsyncStream { _ in } })
        let host = sampleHost()
        feed.setHosts([host])
        feed.receive(.frame(.snapshot(rows)), from: host)
        let sidebar = try SteppingSidebar(feed: feed, selected: rows[0].path, rail: rail)
        try await sidebar.waitUntil { sidebar.rows.count == rows.count && sidebar.controller.currentID == sidebar.rows[0].row.id }
        try await waitUntilRendered(sidebar.window, [rows[0].displayName])
        return sidebar
    }

    private func isInView(_ name: String, in window: UIWindow) -> Bool {
        guard let row = renderedObjects(in: window)[name] else { return false }
        return window.bounds.insetBy(dx: 0, dy: 20).contains(window.convert(row.accessibilityFrame, from: window.screen.coordinateSpace))
    }

    @Test("Stepping crosses into the next project, and only the last row of a quick run opens", .timeLimit(.minutes(1)))
    func steppingCrossesProjects() async throws {
        let sidebar = try await steppingSidebar((0..<3).map { activityWorktree("above-\($0)", project: "above") }
            + (0..<30).map { activityWorktree("below-\($0)", project: "below") })
        defer { sidebar.tearDown() }
        let names = sidebar.names
        #expect(sidebar.navigation.selectedProjectID == sidebar.rows[0].projectID)
        sidebar.navigation.rememberedWorktrees = [:]
        let history = sidebar.navigation.history

        sidebar.press(4)
        #expect(sidebar.controller.highlightedID == sidebar.rows[4].row.id)
        // The first press's selection arrives after the highlight has left its project.
        try await sidebar.waitUntil { sidebar.workspace.selected == sidebar.rows[1].row.row.path }
        try await waitUntilRendered(sidebar.window, [names[4]])
        #expect(sidebar.navigation.selectedProjectID == sidebar.rows[4].projectID)
        sidebar.press(20)
        try await sidebar.waitUntil { isInView(names[24], in: sidebar.window) }
        #expect(sidebar.workspace.opened == [names[1]])
        #expect(sidebar.navigation.rememberedWorktrees[sidebar.rows[4].projectID] == nil)
        #expect(sidebar.navigation.history == history)

        try await sidebar.endPause()
        try await sidebar.waitUntil { sidebar.workspace.opened.count == 2 }
        #expect(sidebar.workspace.opened == [names[1], names[24]])
        #expect(sidebar.controller.highlightedID == nil)
        #expect(sidebar.controller.hold != nil, "Opening the row must not end the hold")

        // Back up into the short project, whose list is not scrolled.
        sidebar.press(23, forward: false)
        try await sidebar.endPause()
        try await sidebar.waitUntil { sidebar.workspace.opened.last == names[1] && isInView(names[1], in: sidebar.window) }
    }

    @Test("Stepping works while the iPad sidebar is hidden", .timeLimit(.minutes(1)))
    func steppingWorksWithTheSidebarHidden() async throws {
        let sidebar = try await steppingSidebar((0..<6).map { activityWorktree("row-\($0)") })
        defer { sidebar.tearDown() }
        let names = sidebar.names
        sidebar.workspace.columnVisibility = .detailOnly
        try await sidebar.waitUntil { !isInView(names[0], in: sidebar.window) }
        sidebar.press(3)
        try await sidebar.endPause()
        try await sidebar.waitUntil { sidebar.workspace.opened.count == 2 }
        #expect(sidebar.workspace.opened == [names[1], names[3]])

        // Something outside the sidebar opens an earlier worktree. The next press starts there.
        try await sidebar.waitUntil { sidebar.controller.source?.selectedID() == sidebar.rows[3].row.id }
        sidebar.workspace.selected = sidebar.rows[1].row.row.path
        try await sidebar.waitUntil { sidebar.controller.currentID == sidebar.rows[1].row.id }
        sidebar.press()
        try await sidebar.waitUntil { sidebar.workspace.opened.count == 3 }
        #expect(sidebar.workspace.opened.last == names[2])
    }

    @Test("Tapping a row gives up the row waiting to open", .timeLimit(.minutes(1)))
    func tappingARowGivesUpThePendingRow() async throws {
        let sidebar = try await steppingSidebar((0..<4).map { activityWorktree("row-\($0)") })
        defer { sidebar.tearDown() }
        let names = sidebar.names
        sidebar.press(3)
        #expect(sidebar.controller.highlightedID != nil)
        try #require(renderedObjects(in: sidebar.window)[names[0]]?.accessibilityActivate() == true)
        #expect(sidebar.controller.highlightedID == nil)
        #expect(sidebar.controller.hold == nil)
        sidebar.clock.advance(by: 1)
        try await sidebar.waitUntil { sidebar.workspace.opened.last == names[0] }
        #expect(!sidebar.workspace.opened.contains(names[3]))
    }

    @Test("Only the highlighted row looks selected", .timeLimit(.minutes(1)))
    func onlyTheHighlightedRowLooksSelected() async throws {
        let sidebar = try await steppingSidebar([activityWorktree("tile-0", pinned: true), activityWorktree("tile-1", pinned: true)]
            + (0..<3).map { activityWorktree("row-\($0)") })
        defer { sidebar.tearDown() }
        let rows = sidebar.names.filter { $0.hasPrefix("row") }
        #expect(selectedTiles(in: sidebar.window) == ["tile-0"])
        sidebar.press(2)
        try await sidebar.waitUntil { sidebar.workspace.selected?.hasSuffix("tile-1") == true }
        try await sidebar.waitUntil { selectedTiles(in: sidebar.window).isEmpty }
        #expect(filledRows(rows, in: sidebar.window) == [rows[0]])
        sidebar.press(forward: false)
        try await sidebar.waitUntil { selectedTiles(in: sidebar.window) == ["tile-1"] }
        #expect(filledRows(rows, in: sidebar.window).isEmpty)
    }

    /// The whole iPad layout over a feed the test fills.
    @MainActor
    private final class SteppingLayout: SteppingHost {
        let fixture: SplitLayoutFixture
        let clock = VirtualClock()
        let feed = MultiHostFeed(coordinator: nil, updates: { _ in AsyncStream { _ in } })
        let host: Host
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
        var state: MobileAppModel { fixture.state }
        var controller: SidebarStepController { state.stepController }
        var rows: [WorktreeStepRow] { controller.source?.rows() ?? [] }

        init(_ worktrees: [WorktreePanes]) throws {
            fixture = try SplitLayoutFixture(sidebarShown: true, hasHost: true)
            host = try #require(fixture.store.hosts.first)
            feed.setHosts([host])
            feed.receive(.frame(.snapshot(worktrees)), from: host)
            fixture.state.stepController = SidebarStepController(clock: clock)
            window.traitOverrides.horizontalSizeClass = .regular
            window.traitOverrides.verticalSizeClass = .regular
            window.rootViewController = UIHostingController(rootView: IPadRootLayout(hostStore: fixture.store, appState: fixture.state)
                .environment(\.multiHostFeed, feed)
                .environment(\.scenePhase, .active)
                .environment(\.accessibilityEnabled, true)
                .defaultAppStorage(fixture.defaults))
            window.makeKeyAndVisible()
        }

        func select(_ worktree: WorktreePanes) async throws {
            IPadRootLayout.applyWorktreeSelection(appState: state, worktree: worktree)
            try await waitUntil {
                state.worktreeHistory.recentTargets.contains(worktree.path) && controller.currentID == rows.first { $0.row.row.path == worktree.path }?.row.id
            }
        }

        /// Opens the second row and leaves the third waiting for the pause to end.
        func stepOntoThirdRow() async throws {
            for _ in 0..<2 { controller.step(forward: true) }
            try await waitUntil { state.selectedWorktreePath == rows[1].row.row.path }
            #expect(controller.highlightedID == rows[2].row.id)
        }

        func splitView() throws -> RegularSplitViewController {
            func find(in controller: UIViewController) -> RegularSplitViewController? {
                (controller as? RegularSplitViewController) ?? controller.children.lazy.compactMap { find(in: $0) }.first
            }
            return try #require(window.rootViewController.flatMap { find(in: $0) })
        }

        func press(_ command: WorktreeArrowCommand) throws {
            try splitView().performArrowCommand(
                UIKeyCommand(title: "", action: #selector(RegularSplitViewController.performArrowCommand(_:)),
                             input: UIKeyCommand.inputLeftArrow, modifierFlags: .command, propertyList: command.rawValue))
        }

        func tearDown() {
            controller.cancel()
            controller.source = nil
            window.isHidden = true
            window.rootViewController = nil
            fixture.cleanUp()
        }
    }

    private func steppingLayout(_ worktrees: [WorktreePanes]) async throws -> SteppingLayout {
        let layout = try SteppingLayout(worktrees)
        try await layout.waitUntil { layout.rows.count == worktrees.count && layout.state.latestWorktrees.count == worktrees.count }
        try await layout.select(worktrees[0])
        return layout
    }

    private func completedAgent(_ id: String) -> AgentSessionInfo {
        AgentSessionInfo(id: id, name: id, provider: "codex", status: "closed", sessionName: nil, completionID: "c-" + id,
                         result: "Done.", retainedSessionName: id)
    }

    @Test("A notification or link that opens a worktree gives up the row waiting to open", .timeLimit(.minutes(1)), arguments: [false, true])
    func openingFromOutsideTheSidebarGivesUpThePendingRow(link: Bool) async throws {
        let worktrees = (0..<4).map { activityWorktree("row-\($0)", layout: .leaf(sessionName: "s-\($0)", title: "Shell",
            attentionText: nil, isBusy: false, attentionSource: nil)) }
        let layout = try await steppingLayout(worktrees)
        defer { layout.tearDown() }
        layout.controller.step(forward: true)
        layout.controller.step(forward: true)
        #expect(layout.controller.highlightedID != nil)
        let target = worktrees[3]
        if link {
            #expect(RootView.applyContextWorktree((target, worktrees), host: layout.host, feed: layout.feed, appState: layout.state,
                                                  compact: false, showsProjectRail: true) == nil)
        } else {
            RootView.applyActivationTarget(.init(rows: worktrees, worktree: target, pane: try #require(target.layout?.leaves.first)),
                                           host: layout.host, feed: layout.feed, to: layout.state)
        }
        #expect(layout.controller.highlightedID == nil)
        #expect(layout.controller.hold == nil)
        layout.clock.advance(by: 1)
        try await layout.waitUntil { layout.state.worktreeHistory.recentTargets.contains(target.path) }
        #expect(!layout.state.worktreeHistory.recentTargets.contains(worktrees[2].path))
    }

    /// With a pane the new terminal splits it; without one it opens the worktree's first.
    @Test("Creating a terminal gives up the row waiting to open", .timeLimit(.minutes(1)), arguments: [false, true])
    func creatingATerminalGivesUpThePendingRow(splitsPane: Bool) async throws {
        var worktrees = (0..<3).map { activityWorktree("row-\($0)") }
        if splitsPane {
            worktrees[1] = activityWorktree("row-1", layout: .leaf(sessionName: "shell", title: "Shell",
                                                                    attentionText: nil, isBusy: false, attentionSource: nil))
        } else {
            worktrees[1] = activityWorktree("row-1", agents: [completedAgent("done")])
        }
        let layout = try await steppingLayout(worktrees)
        defer { layout.tearDown() }
        let store = layout.state.workspaceStore
        if !splitsPane { store.update(hostID: layout.host.id, worktree: worktrees[1]) { $0.addAgent("done") } }
        try await layout.stepOntoThirdRow()
        store.update(hostID: layout.host.id, worktree: worktrees[1]) { $0.drawerVisible = true }
        try await layout.waitUntil { renderedObjects(in: layout.window)["New terminal"] != nil }
        try #require(renderedObjects(in: layout.window)["New terminal"]?.accessibilityActivate() == true)
        #expect(layout.controller.highlightedID == nil)
        #expect(layout.controller.hold == nil)
    }

    @Test("A pane the app settles on after a step opens a worktree does not end the step", .timeLimit(.minutes(1)))
    func followingAPaneKeepsStepping() async throws {
        var worktrees = (0..<3).map { activityWorktree("row-\($0)") }
        let agents = [completedAgent("first"), completedAgent("second")]
        worktrees[1] = activityWorktree("row-1", agents: agents)
        let layout = try await steppingLayout(worktrees)
        defer { layout.tearDown() }
        let store = layout.state.workspaceStore
        store.update(hostID: layout.host.id, worktree: worktrees[1]) { $0.addAgent("first"); $0.addAgent("second") }
        try await layout.stepOntoThirdRow()
        // The drawer's button shows the detail column has settled on its first pane.
        store.update(hostID: layout.host.id, worktree: worktrees[1]) { $0.drawerVisible = true }
        try await layout.waitUntil { renderedObjects(in: layout.window)["New terminal"] != nil }
        let settled = layout.state.focusedPaneId == "first" ? "second" : "first"
        store.update(hostID: layout.host.id, worktree: worktrees[1]) { $0.select(settled) }
        worktrees[1] = activityWorktree("row-1", notice: "Changed", agents: agents)
        layout.feed.receive(.frame(.snapshot(worktrees)), from: layout.host)
        try await layout.waitUntil { layout.state.focusedPaneId == settled }
        #expect(layout.controller.highlightedID == layout.rows[2].row.id)
        #expect(layout.controller.hold != nil)
    }

    @Test("A web page focused in one window does not take another window's arrow shortcuts", .timeLimit(.minutes(1)))
    func arrowShortcutsUseTheirOwnWindow() async throws {
        let worktrees = (0..<2).map { activityWorktree("row-\($0)") }
        let first = try await steppingLayout(worktrees), second = try await steppingLayout(worktrees)
        defer { first.tearDown(); second.tearDown() }
        try await first.select(worktrees[1])
        try await second.select(worktrees[1])
        // A field inside the page stands in for WebKit's own focused view.
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100)), field = UITextField(frame: page.bounds)
        page.addSubview(field)
        try #require(second.window.rootViewController?.view).addSubview(page)
        try #require(field.becomeFirstResponder())
        try second.press(.back)
        #expect(second.state.selectedWorktreePath == worktrees[1].path)
        try first.press(.back)
        #expect(first.state.selectedWorktreePath == worktrees[0].path)
    }

    @Test("A sheet keeps the arrow shortcuts from the worktrees behind it", .timeLimit(.minutes(1)))
    func sheetKeepsArrowShortcutsFromTheWorktreesBehindIt() async throws {
        let worktrees = (0..<3).map { activityWorktree("row-\($0)") }
        let layout = try await steppingLayout(worktrees)
        defer { layout.tearDown() }
        try await layout.select(worktrees[1])
        try layout.press(.back)
        #expect(layout.state.selectedWorktreePath == worktrees[0].path)

        // The app's own sheets are presented from a column like this one.
        let sidebar = try #require(layout.splitView().viewController(for: .primary))
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .formSheet
        sidebar.present(sheet, animated: false)
        for command in WorktreeArrowCommand.allCases {
            try layout.press(command)
            #expect(layout.controller.hold == nil)
            #expect(layout.state.selectedWorktreePath == worktrees[0].path)
        }

        // Just after a step, text behind no sheet gives up two of the keys. Text in a sheet keeps them all.
        let field = UITextField()
        field.text = "one"
        for (split, offered) in [(try layout.splitView(), 0), (RegularSplitViewController(style: .doubleColumn), 2)] {
            let window = WorktreeArrowKeys.Window()
            window.splitView = split
            let keys = WorktreeArrowKeys(window: window, isStepping: { true }, perform: { _ in })
            #expect(keys.keyCommands(over: field, action: #selector(RegularSplitViewController.performArrowCommand(_:))).count == offered)
        }
    }

    /// UIKit presents an active search as it does a sheet.
    @Test("An active sidebar search leaves the arrow shortcuts working", .timeLimit(.minutes(1)))
    func activeSearchLeavesArrowShortcutsWorking() async throws {
        let layout = try await steppingLayout((0..<2).map { activityWorktree("row-\($0)") })
        defer { layout.tearDown() }
        func searchController(in controller: UIViewController) -> UISearchController? {
            controller.navigationItem.searchController ?? controller.children.lazy.compactMap { searchController(in: $0) }.first
        }
        let search = try #require(layout.window.rootViewController.flatMap { searchController(in: $0) })
        search.isActive = true
        try await layout.waitUntil { search.presentingViewController != nil }
        try layout.press(.next)
        #expect(layout.controller.hold != nil)
    }

    @Test("A highlight that opens nothing returns the sidebar to the open project", .timeLimit(.minutes(1)), arguments: [false, true])
    func highlightThatOpensNothingReturnsToTheOpenProject(rowDisappears: Bool) async throws {
        var worktrees = (0..<2).map { activityWorktree("above-\($0)", project: "above") }
            + (0..<2).map { activityWorktree("below-\($0)", project: "below") }
        let layout = try await steppingLayout(worktrees)
        defer { layout.tearDown() }
        let rows = layout.rows, navigation = layout.state.sidebarNavigation
        try await layout.stepOntoThirdRow()
        try await layout.waitUntil { renderedObjects(in: layout.window)[rows[2].row.row.displayName] != nil }
        #expect(navigation.selectedProjectID == rows[2].projectID)
        if rowDisappears {
            worktrees.removeAll { $0.path == rows[2].row.row.path }
            layout.feed.receive(.frame(.snapshot(worktrees)), from: layout.host)
            try await layout.waitUntil { layout.rows.count == 3 }
            #expect(navigation.selectedProjectID == rows[2].projectID)
            try await layout.waitUntil { layout.clock.hasPendingSleep(for: 0.3) }
            layout.clock.advance(by: 0.31)
        } else {
            try layout.press(.forward)
        }
        try await layout.waitUntil { renderedObjects(in: layout.window)[rows[1].row.row.displayName] != nil }
        #expect(navigation.selectedProjectID == rows[1].projectID)
        #expect(layout.controller.highlightedID == nil)
        #expect(layout.state.selectedWorktreePath == rows[1].row.row.path)
    }

    private func selectedTiles(in window: UIWindow) -> [String] {
        renderedObjects(in: window).filter { $0.value.accessibilityTraits.contains(.selected) && $0.key.hasPrefix("tile") }
            .map { String($0.key.prefix(6)) }.sorted()
    }

    /// The rows drawn with a selection behind them, darker than the bare list.
    private func filledRows(_ names: [String], in window: UIWindow) -> [String] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image {
            window.layer.render(in: $0.cgContext)
        }
        guard let cgImage = image.cgImage, let data = cgImage.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return [] }
        let objects = renderedObjects(in: window)
        let levels = names.compactMap { name -> (String, Int)? in
            guard let frame = objects[name].map({ window.convert($0.accessibilityFrame, from: window.screen.coordinateSpace) }) else { return nil }
            return (name, Int(bytes[Int(frame.midY) * cgImage.bytesPerRow + Int(frame.maxX - 3) * cgImage.bitsPerPixel / 8]))
        }
        guard let bare = levels.map(\.1).max() else { return [] }
        return levels.filter { $0.1 < bare - 10 }.map(\.0)
    }

    private func sampleWorktree(path: String) -> WorktreePanes {
        WorktreePanes(
            path: path,
            displayName: URL(fileURLWithPath: path).lastPathComponent,
            repoDisplayName: "repo",
            displayBranch: "main",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil
        )
    }
}

/// A stepping fixture's window, kept laid out while a test waits on it.
@MainActor
private protocol SteppingHost {
    var window: UIWindow { get }
}

extension SidebarStepController {
    /// Its pauses end only when the test advances `clock`.
    convenience init(clock: VirtualClock) {
        let start = ContinuousClock.now, opening = clock.now
        self.init(now: { start + .seconds(clock.now.timeIntervalSince(opening)) },
                  sleep: { try await clock.sleep(for: $0 / .seconds(1)) })
    }
}

extension SteppingHost {
    func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<400 where !condition() {
            window.rootViewController?.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition(), sourceLocation: sourceLocation)
    }
}
#endif
