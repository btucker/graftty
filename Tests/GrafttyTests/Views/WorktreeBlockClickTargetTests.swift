import AppKit
import SwiftUI
import Testing
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI
@testable import Graftty

/// Selection and geometry recorded by the hosted sidebar column. Frames are
/// SwiftUI `.global` frames, which in an `NSHostingView` are the hosting
/// view's own (top-left) coordinates — measured independently of the AppKit
/// overlays whose hit testing the tests exercise.
@MainActor
final class WorktreeBlockClickHarness: ObservableObject {
    @Published var reorderingEnabled = true
    @Published var state: AppState
    @Published var headingFrames: [String: CGRect] = [:]
    @Published var blockFrames: [String: CGRect] = [:]
    @Published var questionFrames: [String: CGRect] = [:]
    @Published var clearFrames: [String: CGRect] = [:]
    var selections: [String] = []
    var cleared: [String] = []
    var removablePath: String?
    var removed: [String] = []
    var paneSelections: [PaneSlotID] = []

    init(state: AppState) { self.state = state }

    var repo: RepoEntry { state.repos[0] }
}

/// The production worktree column: `ProjectWorktreeColumn` hosting one
/// `WorktreeBlock` per worktree, each with a `WorktreeRow` heading and a
/// status line, as `SidebarView.worktreeBlock` composes them.
/// The production worktree column only. The legacy `List` sidebar
/// (`showsProjectRail == false`) hosts rows in an AppKit outline view that
/// resolves presses through its own event loop, which synthesized events
/// delivered outside the application run loop cannot drive, so that
/// container is not covered here.
private struct WorktreeBlockClickColumn: View {
    @ObservedObject var harness: WorktreeBlockClickHarness

    var body: some View {
        ProjectWorktreeColumn(header: { Text("Project").frame(height: 30) }) {
            ForEach(harness.repo.worktrees) { worktree in
                block(worktree)
            }
        }
    }

    private func block(_ worktree: WorktreeEntry) -> some View {
        let repo = harness.repo
        let isActive = harness.state.selectedWorktreePath == worktree.path
        let paneLeaves = worktree.state == .running ? worktree.splitTree.allLeaves : []
        let onCard = worktree.unseenAgentStop != nil
        let badge: PRBadge? = harness.removablePath == worktree.path
            ? .init(number: 42, state: .merged, checks: .success, url: URL(string: "https://example.org/42")!) : nil
        let row = WorktreeRow(entry: worktree, isActive: isActive, displayName: worktree.branch,
            isMainCheckout: worktree.path == repo.path, theme: .fallback, stats: nil, baseRef: nil,
            prBadge: badge, onRemove: { _ in harness.removed.append(worktree.path) }, onCard: onCard)
        return WorktreeBlock(
            worktree: worktree, repoID: repo.id, isActive: isActive, theme: .fallback,
            appState: Binding(get: { harness.state }, set: { harness.state = $0 }),
            reorderingEnabled: harness.reorderingEnabled,
            onSelect: { harness.selections.append(worktree.path) },
            menu: { _ in
                let menu = NSMenu()
                menu.addItem(withTitle: worktree.path, action: nil, keyEquivalent: "")
                return menu
            },
            needsAttention: onCard, cardRemovalButton: row.cardRemovalButton,
            onClearAttention: { harness.cleared.append(worktree.path) },
            identity: { EmptyView() }
        ) {
            row
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    harness.headingFrames[worktree.path] = $0
                }
                // LazyVStack releases blocks that scroll out of view; drop
                // their last frame so the harness never clicks a ghost.
                .onDisappear { harness.headingFrames[worktree.path] = nil }
        } status: {
            if let stop = worktree.unseenAgentStop {
                let row = sidebarLocalWorktree(worktree, repo: repo,
                    owner: .init(deviceID: .init(value: "test"), deviceLabel: "Test", relayDepth: 0),
                    displayName: worktree.branch, titles: [:], liveness: [:], prBadge: nil)
                let context = SidebarWorktreeContext(worktree: row)
                SidebarWorktreeStatusTarget(status: SidebarRowStatus.resolve(context: context, worktree: row, isCached: false), secondary: .secondary, onCard: true) {
                    if let slot = stop.paneSlotID.flatMap({ id in paneLeaves.first { $0.id.uuidString == id } }) {
                        harness.paneSelections.append(slot)
                    } else {
                        harness.selections.append(worktree.path)
                    }
                }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                        harness.questionFrames[worktree.path] = $0
                    }
                    .accessibilityLabel(stop.title)
            }
        }
        .overlayPreferenceValue(WorktreeControlAnchors.self) { anchors in
            if let clear = anchors[.clearAttention] {
                Color.clear.allowsHitTesting(false)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        let origin = proxy.frame(in: .global).origin
                        return proxy[clear].offsetBy(dx: origin.x, dy: origin.y)
                    } action: { harness.clearFrames[worktree.path] = $0 }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            harness.blockFrames[worktree.path] = $0
        }
        .onDisappear { harness.blockFrames[worktree.path] = nil }
    }
}

/// The sidebar as `MainWindow` hosts it: a `NavigationSplitView` sidebar whose
/// root ignores the top safe area so the search row sits in the title bar.
private struct WorktreeBlockClickSidebar: View {
    @ObservedObject var harness: WorktreeBlockClickHarness
    @State private var visibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    TextField("Find any project or worktree", text: .constant(""))
                        .textFieldStyle(.roundedBorder).controlSize(.small)
                        .padding(.leading, 112).padding(.trailing, 10)
                        .frame(height: max(geometry.safeAreaInsets.top, 38))
                    HStack(spacing: 0) {
                        Color.gray.frame(width: 40)
                        Divider()
                        WorktreeBlockClickColumn(harness: harness)
                            .frame(minWidth: 220, maxWidth: .infinity)
                    }
                }
            }
            .ignoresSafeArea(.container, edges: .top)
            .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 400)
        } detail: {
            Color.clear.ignoresSafeArea(.container, edges: .top)
        }
    }
}

@Suite("Worktree block click targets", .serialized)
@MainActor
struct WorktreeBlockClickTargetTests {
    private static let rowCount = 20
    private static let grownPath = "/repo/.worktrees/wt-01"

    @Test("@spec LAYOUT-2.116: When the user clicks a visible worktree heading in the project column outside its embedded controls such as the PR/MR badge, the application shall select that worktree, including after another block changes height, after the column scrolls, and after the window resizes.")
    func visibleHeadingClicksSelectTheirWorktree() async throws {
        let hosted = try await Hosted.make(rowCount: Self.rowCount)
        defer { hosted.tearDown() }

        try await hosted.expectVisibleHeadingsSelect(scenario: "initial")

        // A block above the rest changes state, which must not shift hit targets.
        hosted.setPanes(path: Self.grownPath, count: 2)
        try await hosted.settle()
        try await hosted.expectVisibleHeadingsSelect(scenario: "after a block grew")

        // Real scrolling: the clip view origin must move.
        let scrollView = try #require(hosted.scrollView)
        let before = scrollView.contentView.bounds.origin.y
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 150))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await hosted.settle()
        #expect(scrollView.contentView.bounds.origin.y != before)
        #expect(scrollView.contentView.bounds.origin.y == 150)
        try await hosted.expectVisibleHeadingsSelect(scenario: "after scrolling")

        hosted.window.setContentSize(NSSize(width: 700, height: 300))
        try await hosted.settle()
        try await hosted.expectVisibleHeadingsSelect(scenario: "after resizing")

        hosted.setPanes(path: Self.grownPath, count: 0)
        try await hosted.settle()
        try await hosted.expectVisibleHeadingsSelect(scenario: "after the block collapsed")
    }

    @Test("@spec LAYOUT-2.145: When the user clicks a local macOS worktree block, the application shall select that worktree, focus the requesting pane when its inline question is clicked, and preserve embedded controls and the previously selected agent tab.", arguments: [false, true])
    func questionAndSurroundingSpaceSelectWorktree(reorderingEnabled: Bool) async throws {
        let hosted = try await Hosted.make(rowCount: Self.rowCount)
        defer { hosted.tearDown() }
        hosted.harness.reorderingEnabled = reorderingEnabled
        for index in 0...1 {
            hosted.harness.state.repos[0].worktrees[index].recordAgentStop(.init(
                agentName: "Codex", stoppedAt: Date(),
                recap: .init(title: "Sidebar", completed: "Updated clicks", next: "Review", need: "Try this question?")))
        }
        try await hosted.settle()
        for path in [hosted.harness.repo.path, Self.grownPath] {
            let frame = try #require(hosted.harness.questionFrames[path])
            for point in [CGPoint(x: frame.midX, y: frame.midY),
                          CGPoint(x: frame.minX + 2, y: frame.midY),
                          CGPoint(x: frame.maxX - 2, y: frame.midY)] {
                let outcome = try await hosted.click(at: point)
                #expect(outcome.selections == [path])
                #expect(outcome.paneSelections.isEmpty)
            }
        }
        let path = Self.grownPath
        hosted.setPanes(path: path, count: 2)
        try await hosted.settle()
        let index = try #require(hosted.harness.state.repos[0].worktrees.firstIndex { $0.path == path })
        let requestingPane = try #require(hosted.harness.state.repos[0].worktrees[index].splitTree.allLeaves.last)
        hosted.harness.state.selectedWorktreePath = path
        hosted.harness.state.repos[0].worktrees[index].recordAgentStop(.init(
            agentName: "Codex", stoppedAt: Date(),
            recap: .init(title: "Sidebar", completed: "Updated clicks", next: "Review", need: "Try this question?"),
            paneSlotID: requestingPane.id.uuidString))
        try await hosted.settle()
        let question = try #require(hosted.harness.questionFrames[path])
        let outcome = try await hosted.click(at: CGPoint(x: question.midX, y: question.midY))
        #expect(outcome.paneSelections == [requestingPane])
        #expect(outcome.selections.isEmpty)
    }

    @Test("@spec LAYOUT-2.326: When the user clicks Clear attention on a Mac worktree card, the application shall dismiss the current request without selecting the worktree or opening the requesting pane.", arguments: [false, true])
    func clearAttentionBypassesRowSelection(removable: Bool) async throws {
        let hosted = try await Hosted.make(rowCount: 3)
        defer { hosted.tearDown() }
        let path = hosted.harness.repo.worktrees[1].path
        if removable { hosted.harness.removablePath = path }
        hosted.harness.state.repos[0].worktrees[1].recordAgentStop(.init(
            agentName: "Codex", stoppedAt: Date(),
            recap: .init(title: "Sidebar", completed: "Updated clicks", next: "Review", need: "Ship this?")))
        try await hosted.settle()
        let clear = try #require(hosted.harness.clearFrames[path])
        let outcome = try await hosted.click(at: CGPoint(x: clear.midX, y: clear.midY))
        #expect(hosted.harness.cleared == [path])
        #expect(hosted.harness.removed.isEmpty)
        if removable {
            let remove = try #require(hosted.removalButton)
            let frame = remove.convert(remove.bounds, to: hosted.hosting)
            // AppKit rounds the native trash button to the display grid. The
            // SwiftUI clear anchor can differ by one point on a 1× display.
            #expect(abs(frame.midY - clear.midY) <= 1)
            #expect(abs(clear.midX - frame.midX - 28) < 1)
            try hosted.expectRemovalBypassesSelection(remove)
            // Dispatch directly so performClick's nested event loop cannot end the async runner.
            let action = try #require(remove.action)
            #expect(NSApp.sendAction(action, to: remove.target, from: remove))
            #expect(hosted.harness.removed == [path])
            #expect(hosted.harness.cleared == [path])
            #expect(hosted.harness.selections.isEmpty)
        }
        #expect(outcome.selections.isEmpty)
        #expect(outcome.paneSelections.isEmpty)
    }

    @Test("@spec LAYOUT-2.217: When the user right-clicks a macOS worktree's status line, the application shall open that worktree's row menu.")
    func statusLineRightClickOpensRowMenu() async throws {
        let hosted = try await Hosted.make(rowCount: 3)
        defer { hosted.tearDown() }
        let path = hosted.harness.repo.worktrees[1].path
        hosted.harness.state.repos[0].worktrees[1].recordAgentStop(.init(
            agentName: "Codex", stoppedAt: Date(),
            recap: .init(title: "Sidebar", completed: "Updated clicks", next: "Review", need: "Dismiss this?")))
        try await hosted.settle()
        let frame = try #require(hosted.harness.questionFrames[path])
        let root = try #require(hosted.window.contentView)
        let host = try #require(RightClickMenuHostView.innermostHost(
            at: hosted.hosting.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil), in: root))
        #expect(host.build?(host).items.map(\.title) == [path])
    }

    // MARK: - Hosting

    @MainActor
    private final class Hosted {
        let harness: WorktreeBlockClickHarness
        let hosting: NSHostingView<WorktreeBlockClickSidebar>
        let window: NSWindow

        struct ClickOutcome {
            let hitView: String
            let selections: [String]
            let paneSelections: [PaneSlotID]
        }

        static func make(rowCount: Int) async throws -> Hosted {
            var worktrees = [WorktreeEntry(path: "/repo", branch: "main")]
            worktrees += (1..<rowCount).map {
                WorktreeEntry(path: "/repo/.worktrees/wt-\(String(format: "%02d", $0))", branch: "wt-\($0)")
            }
            let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: worktrees)
            let hosted = Hosted(harness: WorktreeBlockClickHarness(state: AppState(repos: [repo])))
            do {
                try await hosted.settle()
                return hosted
            } catch {
                hosted.tearDown()
                throw error
            }
        }

        private init(harness: WorktreeBlockClickHarness) {
            self.harness = harness
            hosting = NSHostingView(rootView: WorktreeBlockClickSidebar(harness: harness))
            // `MainWindow` hides the title bar and extends content under it.
            window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 400),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = hosting
            window.orderFront(nil)
        }

        var removalButton: SidebarRemoveWorktreeButtonView? {
            Self.find(SidebarRemoveWorktreeButtonView.self, in: hosting).first
        }

        func expectRemovalBypassesSelection(_ button: NSButton) throws {
            let location = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            let event = try NSEvent.syntheticClick(.leftMouseDown, at: location, in: window)
            let overlay = try #require(Self.find(WorktreeDragSourceView.self, in: hosting).first {
                $0.bounds.contains($0.convert(location, from: nil))
            })
            let parent = try #require(overlay.superview)
            #expect(overlay.hitTest(parent.convert(location, from: nil), event: event) == nil)
        }

        func tearDown() { window.orderOut(nil) }

        func settle() async throws {
            try await waitForSidebarLayout(hosting) { () -> [[String: CGRect]]? in
                guard !harness.headingFrames.isEmpty else { return nil }
                return [harness.headingFrames, harness.blockFrames, harness.questionFrames, harness.clearFrames]
            }
        }

        func setPanes(path: String, count: Int) {
            guard let index = harness.state.repos[0].worktrees.firstIndex(where: { $0.path == path }) else { return }
            if count == 0 {
                harness.state.repos[0].worktrees[index].state = .closed
                harness.state.repos[0].worktrees[index].splitTree = SplitTree(root: nil)
                return
            }
            var node: SplitTree.Node = .leaf(PaneSlotID(id: UUID()))
            for _ in 1..<count {
                node = .split(.init(direction: .horizontal, ratio: 0.5, left: node, right: .leaf(PaneSlotID(id: UUID()))))
            }
            harness.state.repos[0].worktrees[index].state = .running
            harness.state.repos[0].worktrees[index].splitTree = SplitTree(root: node)
        }

        /// The scroll view that hosts the worktree rows (the one containing a drag source).
        var scrollView: NSScrollView? {
            Self.find(NSScrollView.self, in: hosting).first { !Self.find(WorktreeDragSourceView.self, in: $0).isEmpty }
        }

        /// The column's visible area in hosting coordinates.
        var visibleRect: CGRect {
            guard let clip = scrollView?.contentView else { return hosting.bounds }
            return clip.convert(clip.bounds, to: hosting)
        }

        /// Headings whose frames lie fully inside the visible column.
        var visibleHeadings: [(path: String, frame: CGRect)] {
            let visible = visibleRect
            return harness.headingFrames
                .filter { visible.insetBy(dx: 0, dy: 1).contains($0.value) }
                .map { (path: $0.key, frame: $0.value) }
                .sorted { $0.frame.minY < $1.frame.minY }
        }

        func expectVisibleHeadingsSelect(scenario: String) async throws {
            let headings = visibleHeadings
            #expect(headings.count >= 3, "\(scenario): expected several visible headings, found \(headings.count)")
            for (path, frame) in headings {
                let probes = [
                    CGPoint(x: frame.midX, y: frame.midY),
                    CGPoint(x: frame.minX + 9, y: frame.minY + 2),
                    CGPoint(x: frame.maxX - 10, y: frame.maxY - 2),
                ]
                for point in probes {
                    let outcome = try await click(at: point)
                    #expect(outcome.selections == [path],
                            "\(scenario): click at \(point) on \(path) selected \(outcome.selections) via \(outcome.hitView)")
                    #expect(outcome.paneSelections.isEmpty, "\(scenario): heading click reached a pane row")
                    if path != harness.repo.path {
                        // Linked worktrees are draggable, so the AppKit drag
                        // source owns the press and must be what the window's
                        // root hit test resolves to.
                        #expect(outcome.hitView == "WorktreeDragSourceView",
                                "\(scenario): root hit test at \(point) on \(path) found \(outcome.hitView)")
                    }
                }
            }
        }

        /// Clicks like AppKit does: resolve the hit view from the window's
        /// root with the press as the current event, then deliver the press
        /// and release to it. SwiftUI-owned regions take the events through
        /// the window so the hosting view runs its own gesture handling.
        func click(at hostingPoint: CGPoint) async throws -> ClickOutcome {
            harness.selections = []
            harness.paneSelections = []
            harness.cleared = []
            let windowPoint = hosting.convert(hostingPoint, to: nil)
            let down = try NSEvent.syntheticClick(.leftMouseDown, at: windowPoint, in: window)
            let up = try NSEvent.syntheticClick(.leftMouseUp, at: windowPoint, in: window)
            let root = try #require(window.contentView)
            let hit = withDragSources(seeing: down) {
                root.hitTest(root.superview?.convert(windowPoint, from: nil) ?? windowPoint)
            }
            let hitName = hit.map { String(describing: type(of: $0)) } ?? "nil"
            if let drag = hit as? WorktreeDragSourceView {
                drag.mouseDown(with: down)
                drag.mouseUp(with: up)
            } else {
                // No live event: the drag sources stay transparent so the
                // hosting view's own gesture handling receives the press.
                withDragSources(seeing: nil) {
                    window.sendEvent(down)
                    window.sendEvent(up)
                }
            }
            // AppKit routes drag-source clicks synchronously. SwiftUI gestures
            // may deliver their selection on the next main queue turn.
            let deadline = ContinuousClock.now + .seconds(1)
            while harness.selections.isEmpty && harness.paneSelections.isEmpty && harness.cleared.isEmpty && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            return ClickOutcome(hitView: hitName, selections: harness.selections, paneSelections: harness.paneSelections)
        }

        /// Points every drag source under the window root at `event` for the
        /// synchronous `body`, then restores the live-event lookup. Instances
        /// are SwiftUI's, so they are reached by walking the AppKit hierarchy.
        private func withDragSources<T>(seeing event: NSEvent?, _ body: () -> T) -> T {
            let sources = Self.find(WorktreeDragSourceView.self, in: hosting)
            for source in sources { source.currentEvent = { event } }
            defer { for source in sources { source.currentEvent = { NSApp.currentEvent } } }
            return body()
        }

        private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            var found: [T] = []
            if let match = view as? T { found.append(match) }
            for subview in view.subviews { found += find(type, in: subview) }
            return found
        }
    }
}

@MainActor
private final class IdentityFrames {
    var byPath: [String: CGRect] = [:]
}

@MainActor
struct WorktreeBlockAgentLogoTests {
    @Test("@spec LAYOUT-2.264: While a worktree in the Mac sidebar has a drawing colour, the application shall fill the agent logos in its sidebar row with that drawing's primary colour and draw the logos in white, and shall keep the neutral fill for a worktree with no drawing colour.")
    func logosTakeTheWorktreesPrimaryColour() {
        #expect(WorktreeAgentLogoTint.color(hue: nil) == nil)
        let primary = WorktreeDrawingRenderer.primary(hue: 250)
        let hex = String(format: "#%02x%02x%02x", Int((primary.red * 255).rounded()), Int((primary.green * 255).rounded()),
                         Int((primary.blue * 255).rounded()))
        #expect(hex == WorktreeDrawingRenderer.palette(hue: 250)["primary"])
        #expect(WorktreeAgentLogoTint.color(hue: 250) == Color(.sRGB, red: primary.red, green: primary.green, blue: primary.blue))
        var worktree = WorktreeEntry(path: "/repo/feature", branch: "feature")
        worktree.drawingHue = 250
        #expect(WorktreeAgentLogoTint.hue(for: worktree) == nil, "A hue with no drawing is not on screen")
        worktree.drawing = WorktreeDrawing(svg: "<svg viewBox='0 0 96 64'/>", hue: 250)
        #expect(WorktreeAgentLogoTint.hue(for: worktree) == 250)
        worktree.emojiChosenByUser = true
        #expect(WorktreeAgentLogoTint.hue(for: worktree) == nil, "The user's emoji replaces the drawing")
    }

    @Test("@spec LAYOUT-2.256: When the user clicks an agent's logo in a Mac worktree row, the application shall deliver the click to that logo, so the agent goes on stage, rather than to the row, which only selects the worktree.")
    func logoClicksReachTheLogo() async throws {
        _ = NSApplication.shared
        let frames = IdentityFrames()
        let status = AgentTileStatus(needsInput: false, isBusy: false, isCompleted: false, isCached: false,
                                     question: nil, result: nil, statusLabel: "Running")
        let logos = ["lead", "review", "lint", "build", "docs"].map { AgentLogo(id: $0, session: $0, provider: "claude", title: $0, status: status) }
        let worktree = WorktreeEntry(path: "/repo/feature", branch: "feature")
        let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [WorktreeEntry(path: "/repo", branch: "main"), worktree])
        let block = WorktreeBlock(worktree: worktree, repoID: repo.id, isActive: false, theme: .fallback,
            appState: .constant(AppState(repos: [repo])), reorderingEnabled: true, onSelect: {},
            menu: { _ in NSMenu() }, logos: logos) {
            Color.gray
        } heading: {
            Text("feature").frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.byPath[worktree.path] = $0 }
        } status: {
            EmptyView()
        }
        let host = NSHostingView(rootView: block.padding(10).frame(width: 300))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let heading = try #require(frames.byPath[worktree.path])
        // The first logo sits in the footer aligned with the worktree name.
        let windowPoint = host.convert(CGPoint(x: heading.minX + 9, y: heading.maxY + 1 + 9), to: nil)
        let down = try NSEvent.syntheticClick(.leftMouseDown, at: windowPoint, in: window)
        func find(_ view: NSView) -> [WorktreeDragSourceView] {
            ((view as? WorktreeDragSourceView).map { [$0] } ?? []) + view.subviews.flatMap(find)
        }
        let sources = find(host)
        #expect(!sources.isEmpty)
        for source in sources { source.currentEvent = { down } }
        defer { for source in sources { source.currentEvent = { NSApp.currentEvent } } }
        let root = try #require(window.contentView)
        let hit = root.hitTest(root.superview?.convert(windowPoint, from: nil) ?? windowPoint)
        #expect(!(hit is WorktreeDragSourceView), "The row's drag source takes clicks meant for its agent logos")
    }
}

@MainActor
struct WorktreeBlockIdentityMenuTests {
    private static func menu(_ title: String) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        return menu
    }

    @Test("Right-clicking a row's identity opens the row menu unless the identity has a menu of its own.")
    func identityRightClickOpensRowMenu() async throws {
        let frames = IdentityFrames()
        // As in production: the main checkout's project icon has no menu, a linked
        // worktree's emoji has its own.
        func block(_ path: String, identityMenu: String?) -> some View {
            var worktree = WorktreeEntry(path: path, branch: path)
            if path == "/repo/ci" { worktree.queue = .blocked(.init(reason: "Waiting for CI", interval: nil, now: .now)) }
            return WorktreeBlock(worktree: worktree, repoID: UUID(), isActive: false, theme: .fallback,
                appState: .constant(AppState()), reorderingEnabled: false, onSelect: {},
                menu: { _ in Self.menu(path) }) {
                let identity = Color.gray.frame(width: 20, height: 20)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.byPath[path] = $0 }
                if let identityMenu { identity.rightClickMenu { Self.menu(identityMenu) } } else { identity }
            } heading: {
                Text(path).frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            } status: {
                EmptyView()
            }
        }
        let host = NSHostingView(rootView: VStack(spacing: 3) {
            block("/repo", identityMenu: nil)
            block("/repo/feature", identityMenu: "emoji")
            block("/repo/ci", identityMenu: "emoji")
        }.padding(10).frame(width: 300))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let root = try #require(window.contentView)
        func menuTitles(at path: String) throws -> [String]? {
            let frame = try #require(frames.byPath[path], "identities \(frames.byPath)")
            let menuHost = try #require(RightClickMenuHostView.innermostHost(
                at: host.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil), in: root))
            return menuHost.build?(menuHost).items.map(\.title)
        }
        #expect(try menuTitles(at: "/repo") == ["/repo"])
        #expect(try menuTitles(at: "/repo/feature") == ["emoji"])
        #expect(try menuTitles(at: "/repo/ci") == ["emoji"])
        let icon = try #require(frames.byPath["/repo/ci"])
        let pill = host.convert(CGPoint(x: host.bounds.maxX - 50, y: icon.midY), to: nil)
        let menu = try #require(RightClickMenuHostView.innermostHost(at: pill, in: root))
        #expect(menu.build?(menu).items.first?.title == "/repo/ci")
    }
}
