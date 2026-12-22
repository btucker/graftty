import AppKit
import GrafttyTestSupport
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@Suite("Project worktree column empty space")
@MainActor
struct ProjectWorktreeColumnTests {
    @Test("@spec LAYOUT-2.69: When the user double-clicks empty space after the last worktree in the project column, the application shall open Add Worktree for the selected editable project without changing a worktree row's click behavior.")
    func doubleClickOpensAddWorktree() throws {
        var openings = 0
        let view = ProjectWorktreeEmptySpaceView()
        view.onDoubleClick = { openings += 1 }

        view.mouseDown(with: try mouseDown(clickCount: 1))
        #expect(openings == 0)

        view.mouseDown(with: try mouseDown(clickCount: 2))
        #expect(openings == 1)
    }

    @Test func emptySpaceFillsAreaBelowRows() async throws {
        let hosting = NSHostingView(rootView: ProjectWorktreeColumn(onDoubleClickEmptySpace: {}) {
            Text("Worktree").frame(height: 44)
        })
        let window = UnanimatedTestWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 240, height: 200),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        try await Task.sleep(for: .milliseconds(100))
        hosting.layoutSubtreeIfNeeded()
        let blank = try #require(findEmptySpace(in: hosting))
        #expect(blank.frame.height > 100)
    }

    @Test func emptySpaceBelowRowsHandlesDoubleClickAndMenuWhileRowsKeepClicks() async throws {
        var doubleClicks = 0
        let menu = NSMenu()
        menu.addItem(withTitle: "New Worktree", action: nil, keyEquivalent: "")

        let column = ProjectWorktreeColumn(onDoubleClickEmptySpace: { doubleClicks += 1 }) {
            Text("Worktree 1")
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
            Text("Worktree 2")
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
        }
        .emptySpaceMenu { menu }

        let hosting = NSHostingView(rootView: column)
        let window = UnanimatedTestWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 240, height: 200),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        try await Task.sleep(for: .milliseconds(100))
        hosting.layoutSubtreeIfNeeded()

        let blank = try #require(findEmptySpace(in: hosting))
        let root = try #require(window.contentView)
        func hitTest(x: CGFloat, fromTop: CGFloat) -> NSView? {
            let y = hosting.isFlipped ? fromTop : hosting.bounds.height - fromTop
            let windowPoint = hosting.convert(NSPoint(x: x, y: y), to: nil)
            return root.hitTest(root.superview?.convert(windowPoint, from: nil) ?? windowPoint)
        }

        // Row body, side margin, and inter-row gap (y=0..83) must NOT hit ProjectWorktreeEmptySpaceView.
        #expect(hitTest(x: 120, fromTop: 20) !== blank, "Row click must not hit ProjectWorktreeEmptySpaceView")
        #expect(hitTest(x: 2, fromTop: 20) !== blank, "Side margin beside a row must not hit ProjectWorktreeEmptySpaceView")
        #expect(hitTest(x: 120, fromTop: 41.5) !== blank, "Inter-row gap must not hit ProjectWorktreeEmptySpaceView")

        // Point well below the two rows (y = 150) hits ProjectWorktreeEmptySpaceView.
        let emptyY: CGFloat = hosting.isFlipped ? 150 : hosting.bounds.height - 150
        let emptyWindowPoint = hosting.convert(NSPoint(x: 120, y: emptyY), to: nil)
        let hit = hitTest(x: 120, fromTop: 150)
        #expect(hit === blank, "Expected empty space click to hit ProjectWorktreeEmptySpaceView, got \(String(describing: hit))")

        let doubleClick = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: emptyWindowPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 2,
            pressure: 1
        ))
        hit?.mouseDown(with: doubleClick)
        #expect(doubleClicks == 1)
        #expect(hit?.menu(for: doubleClick)?.items.map(\.title) == ["New Worktree"])
    }

    @Test func overflowingRowsRemainScrollable() async throws {
        let column = ProjectWorktreeColumn {
            ForEach(0..<20, id: \.self) { index in
                Text("Row \(index)")
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            }
        }

        let hosting = NSHostingView(rootView: column)
        let window = UnanimatedTestWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 240, height: 200),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        try await Task.sleep(for: .milliseconds(100))
        hosting.layoutSubtreeIfNeeded()

        let scrollView = try #require(findScrollView(in: hosting))
        let docHeight = scrollView.documentView?.frame.height ?? 0
        #expect(docHeight > 600, "Expected overflowing rows to expand scroll document beyond viewport, got \(docHeight)")
        let blank = findEmptySpace(in: hosting)
        #expect((blank?.frame.height ?? 0) < 1, "Expected empty space height to be 0 when rows overflow, got \(blank?.frame.height ?? -1)")
    }

    @Test("@spec PERF-1.84: While ProjectWorktreeColumn displays more rows than fit in its scroll viewport, the application shall virtualize off-screen rows via LazyVStack rather than materializing every row, while preserving empty-space double-click and right-click behavior below short lists.")
    func overflowingRowsVirtualizeOffscreenViews() async throws {
        final class Counter {
            var evaluatedIndices: Set<Int> = []
            var bodyEvaluations = 0
        }
        let counter = Counter()
        let column = ProjectWorktreeColumn {
            ForEach(0..<100, id: \.self) { index in
                BodyCountingRow(index: index) { evaluated in
                    counter.evaluatedIndices.insert(evaluated)
                    counter.bodyEvaluations += 1
                }
            }
        }

        let hosting = NSHostingView(rootView: column)
        let window = UnanimatedTestWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 240, height: 200),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        try await Task.sleep(for: .milliseconds(150))
        hosting.layoutSubtreeIfNeeded()

        #expect(!counter.evaluatedIndices.isEmpty, "Expected visible rows to evaluate")
        #expect(counter.evaluatedIndices.count < 40, "Expected LazyVStack virtualization to skip off-screen rows, evaluated \(counter.evaluatedIndices.count)/100")
        #expect(!counter.evaluatedIndices.contains(99), "Expected far off-screen row 99 to remain unmaterialized")
        let blank = findEmptySpace(in: hosting)
        #expect((blank?.frame.height ?? 0) < 1, "Expected empty space height to stay 0 when rows overflow")
    }

    @Test("@spec PERF-1.100: When rows change height, rows are removed, or the Mac sidebar resizes with legacy scrollers, the application shall settle layout for both short and overflowing worktree lists.", arguments: [false, true])
    func legacyScrollerLayoutSettles(nearOverflow: Bool) async throws {
        // Two fixed replays with variable numbers of subrows. The first loops
        // after growing the viewport. The second crosses the scrollbar threshold
        // by one point when a row grows from 28 to 120.
        let rows = VariableRows(heights: nearOverflow
            ? [84, 28, 170, 170, 84, 44, 120, 170, 44, 120, 44, 120, 84, 120, 120]
            : [170, 170, 60, 60, 84, 170, 60, 44, 84, 120, 120, 84, 120, 170, 120, 84, 44])
        let hosting = CountingHostingView(rootView: ProjectWorktreeColumn(initialScrollerStyle: .legacy) {
            VariableRowList(rows: rows)
        })
        hosting.sizingOptions = []
        let window = UnanimatedTestWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 260, height: nearOverflow ? 1930 : 2199),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        try await Task.sleep(for: .milliseconds(50))
        let scroll = try #require(findScrollView(in: hosting))
        scroll.scrollerStyle = .legacy

        func checkLayout(_ step: String) async throws {
            // Sample a fixed window, since waiting for idle can hang on the regression.
            try await Task.sleep(for: .milliseconds(50))
            try #require(scroll.scrollerStyle == .legacy)
            hosting.layoutPasses = 0
            try await Task.sleep(for: .milliseconds(200))
            #expect(hosting.layoutPasses < 5, "\(step) still laying out (\(hosting.layoutPasses) passes)")
        }

        try await checkLayout("short list")
        rows.ids = nearOverflow
            ? [5, 8, 0, 13, 9, 3, 4, 2, 6, 11, 12, 14, 10, 1, 7]
            : [9, 14, 5, 12, 16, 2, 0, 8, 15, 7, 1, 4, 11, 13, 3, 10, 6]
        try await checkLayout("reorder")
        if nearOverflow {
            rows.heights[1] = 120
        } else {
            rows.heights[4] = 28
        }
        try await checkLayout("height change")
        window.setContentSize(NSSize(width: 260, height: 2386))
        try await checkLayout("grow")
        #expect((findEmptySpace(in: hosting)?.frame.height ?? 0) > 100)
        window.setContentSize(NSSize(width: 260, height: 600))
        try await checkLayout("overflow")
        #expect((scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height)
        #expect((findEmptySpace(in: hosting)?.frame.height ?? 0) < 1)
        rows.ids.removeLast(rows.ids.count - 2)
        try await checkLayout("removal")
        #expect((findEmptySpace(in: hosting)?.frame.height ?? 0) > 100)
    }

    @Test("@spec LAYOUT-2.115: While the sidebar displays Pinned Agents, the application shall place that section below search and above temporary worktrees, including remote projects.", arguments: [false, true])
    func pinnedRowsPrecedeTemporaryRows(collapsed: Bool) async throws {
        let projectID = UUID().uuidString
        let key = "sidebar.pinned.collapsed." + projectID
        UserDefaults.standard.set(collapsed, forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        func row(_ id: String, pinned: Bool) -> WorktreePanes {
            WorktreePanes(path: id, displayName: id, repoDisplayName: "Project", displayBranch: id,
                state: .closed, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                sidebar: .init(id: id, projectID: projectID, isPinned: pinned))
        }
        let hosting = NSHostingView(rootView: VStack(spacing: 0) {
            PinnedHeaderMarker().frame(height: 10)
            SidebarWorktreeRows(worktrees: [row("task", pinned: false), row("agent", pinned: true)],
                beforeTasks: AnyView(PinnedHeaderMarker().frame(height: 44))) { worktree in
                PinnedHeaderMarker().frame(height: worktree.path == "agent" ? 30 : 40)
            }
        })
        let window = UnanimatedTestWindow(contentRect: NSRect(x: -10000, y: -10000, width: 240, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(100))
        hosting.layoutSubtreeIfNeeded()
        let markers = findMarkers(in: hosting)
        let search = try #require(markers.first { $0.bounds.height == 10 })
        let controls = try #require(markers.first { $0.bounds.height == 44 })
        let task = try #require(markers.first { $0.bounds.height == 40 })
        func precedes(_ first: NSView, _ second: NSView) -> Bool {
            let firstY = first.convert(first.bounds, to: hosting).midY
            let secondY = second.convert(second.bounds, to: hosting).midY
            return hosting.isFlipped ? firstY < secondY : firstY > secondY
        }
        #expect(precedes(search, controls))
        #expect(precedes(controls, task))
        if collapsed {
            #expect(!markers.contains { $0.bounds.height == 30 })
        } else {
            let agent = try #require(markers.first { $0.bounds.height == 30 })
            #expect(precedes(search, agent))
            #expect(precedes(agent, controls))
        }
    }

    private func findMarkers(in view: NSView) -> [PinnedHeaderMarkerView] {
        if let marker = view as? PinnedHeaderMarkerView { return [marker] }
        return view.subviews.flatMap(findMarkers)
    }

    private func findEmptySpace(in view: NSView) -> ProjectWorktreeEmptySpaceView? {
        if let emptySpace = view as? ProjectWorktreeEmptySpaceView { return emptySpace }
        return view.subviews.lazy.compactMap(findEmptySpace).first
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        return view.subviews.lazy.compactMap(findScrollView).first
    }

    private func mouseDown(clickCount: Int) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: clickCount,
            pressure: 1
        ))
    }
}

private final class PinnedHeaderMarkerView: NSView {}

private struct PinnedHeaderMarker: NSViewRepresentable {
    func makeNSView(context: Context) -> PinnedHeaderMarkerView { PinnedHeaderMarkerView() }
    func updateNSView(_ view: PinnedHeaderMarkerView, context: Context) {}
}

private struct BodyCountingRow: View {
    let index: Int
    let record: (Int) -> Void

    var body: some View {
        let _ = record(index)
        Text("Row \(index)")
            .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40, alignment: .leading)
    }
}

@Observable
@MainActor
private final class VariableRows {
    var ids: [Int]
    var heights: [CGFloat]

    init(heights: [CGFloat]) {
        self.heights = heights
        ids = Array(heights.indices)
    }
}

private struct VariableRowList: View {
    let rows: VariableRows

    var body: some View {
        ForEach(rows.ids, id: \.self) { id in
            Color.gray.frame(height: rows.heights[id])
            if id.isMultiple(of: 3) {
                ForEach(0..<(id % 4 + 1), id: \.self) { _ in
                    Color.blue.frame(height: 22)
                }
            }
        }
    }
}
