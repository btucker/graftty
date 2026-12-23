import AppKit
import SwiftUI
import Testing
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI
@testable import Graftty

/// Drives the real page, terminals included, through the events AppKit sends.
@Suite("Splitting the stage with an agent card", .serialized)
@MainActor
struct AgentStageSplitInteractionTests {
    @MainActor final class Page {
        let staged = PaneSlotID(), other = PaneSlotID()
        let manager = TerminalManager(socketPath: "/tmp/graftty-stage-split-test.sock")
        var entry: WorktreeEntry
        let window: NSWindow
        var hosted: NSView { window.contentView! }

        init() throws {
            _ = NSApplication.shared
            manager.initialize()
            manager.zmxLauncher = ZmxLauncher(executable: URL(fileURLWithPath: "/usr/bin/false"),
                                              zmxDir: URL(fileURLWithPath: "/tmp/graftty-stage-split-unused"))
            entry = WorktreeEntry(path: "/tmp", branch: "main", state: .running,
                splitTree: SplitTree(root: .leaf(staged)).inserting(other, at: staged, direction: .horizontal))
            entry.agents = [staged, other].map { slot in
                var agent = ManagedAgent(name: "Agent", provider: .codex, parent: nil)
                agent.paneSlotID = slot
                return agent
            }
            entry.paneSessions = [staged: PaneSessionID(), other: PaneSessionID()]
            entry.focusedPaneSlotID = staged
            let group = WorkspaceLayout<PaneSlotID>.Group(sessions: [staged, other], selected: staged)
            entry.workspaceLayout = WorkspaceLayout(root: .group(group.id), groups: [group])
            window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 1100, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.animationBehavior = .none
            window.isReleasedWhenClosed = false
            for (slot, session) in entry.paneSessions {
                _ = try #require(manager.createSurface(terminalID: slot, paneSessionID: session, worktreePath: "/tmp"))
            }
            window.contentView = NSHostingView(rootView: PageView(page: self))
            window.orderFront(nil)
        }

        func close() {
            window.orderOut(nil); window.contentView = nil; window.close()
            for slot in [staged, other] { manager.evictSurface(terminalID: slot, forRetry: true) }
        }

        func views<V: NSView>(_ type: V.Type) -> [V] {
            func visit(_ view: NSView) -> [V] { ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap(visit) }
            return visit(hosted)
        }

        func card(_ slot: PaneSlotID) async throws -> SidebarRowDragSourceView {
            let type = NSPasteboard.PasteboardType(WorkspaceTabDrag.contentType.identifier)
            for _ in 0..<100 {
                hosted.layoutSubtreeIfNeeded()
                if let card = views(SidebarRowDragSourceView.self).first(where: {
                    ($0.pasteboardWriter?.pasteboardPropertyList(forType: type) as? Data)
                        .flatMap { try? JSONDecoder().decode(WorkspaceTabDrag.self, from: $0) }?.session == slot.id.uuidString
                }), card.bounds.width > 0 { return card }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CocoaError(.featureUnsupported)
        }

        /// The view AppKit offers a drag to: the deepest one under the pointer
        /// registered for a type on the pasteboard. SwiftUI registers broad types,
        /// which macOS matches only where an installed Graftty declares the tab type,
        /// so a clean machine needs them named here.
        func dropView(at point: NSPoint, for pasteboard: NSPasteboard) -> NSView? {
            func visit(_ view: NSView) -> NSView? {
                guard !view.isHidden, view.bounds.contains(view.convert(point, from: nil)) else { return nil }
                for child in view.subviews.reversed() { if let hit = visit(child) { return hit } }
                let types = view.registeredDraggedTypes
                let isBroad = types.contains { ["public.data", "public.item"].contains($0.rawValue) }
                return isBroad || pasteboard.availableType(from: types) != nil ? view : nil
            }
            return visit(hosted)
        }

        func settle(until done: () -> Bool) async throws {
            for _ in 0..<100 where !done() {
                hosted.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        var onStage: [PaneSlotID] { entry.workspaceLayout?.visibleSplitTree.allLeaves ?? [] }
    }

    struct PageView: View {
        let page: Page
        @State private var entry: WorktreeEntry?
        var body: some View {
            WorkspaceContentView(terminalManager: page.manager,
                worktree: Binding(get: { entry ?? page.entry }, set: { entry = $0; page.entry = $0 }),
                onFocusTerminal: { page.entry.focusedPaneSlotID = $0; entry = page.entry },
                onNewTerminal: {}, onCloseTerminal: { _ in })
        }
    }

    @Test func droppingAnAgentCardOnHalfOfAPaneSplitsTheStage() async throws {
        let page = try Page()
        defer { page.close() }
        let card = try await page.card(page.other)
        try await page.settle { !page.views(SurfaceNSView.self).isEmpty }
        let terminal = try #require(page.views(SurfaceNSView.self).first)
        let pasteboard = NSPasteboard.withUniqueName()
        #expect(pasteboard.writeObjects([try #require(card.pasteboardWriter)]))
        let frame = terminal.convert(terminal.bounds, to: nil)
        let point = NSPoint(x: frame.maxX - frame.width * 0.1, y: frame.midY)
        let info = SyntheticWorktreeDraggingInfo(window: page.window, location: point, pasteboard: pasteboard,
                                                 sourceOperationMask: .move, source: card)
        let target = try #require(page.dropView(at: point, for: pasteboard))
        #expect(target.draggingEntered(info).contains(.move), "\(target)")
        #expect(target.draggingUpdated(info).contains(.move))
        #expect(target.prepareForDragOperation(info))
        #expect(target.performDragOperation(info))
        try await page.settle { page.onStage.count == 2 }
        #expect(page.onStage == [page.staged, page.other])
        try await page.settle { page.views(SurfaceNSView.self).count == 2 }
        #expect(page.views(SurfaceNSView.self).count == 2)
    }

    @Test func rightClickingAnAgentCardOffersToShowItBesideTheStage() async throws {
        let page = try Page()
        defer { page.close() }
        let card = try await page.card(page.other)
        let point = card.convert(NSPoint(x: card.bounds.midX, y: card.bounds.midY), to: nil)
        let click = try NSEvent.syntheticClick(.rightMouseDown, at: point, in: page.window)
        card.currentEvent = { click }
        var hit = page.hosted.hitTest(page.hosted.convert(point, from: nil))
        var menu: NSMenu?
        while let view = hit, menu == nil { menu = view.menu(for: click); hit = view.superview }
        let opened = try #require(menu)
        opened.delegate?.menuNeedsUpdate?(opened)
        #expect(opened.items.map(\.title).contains("Show beside the stage"), "\(opened.items.map(\.title))")
        let index = opened.indexOfItem(withTitle: "Show beside the stage")
        guard index >= 0 else { return }
        opened.performActionForItem(at: index)
        try await page.settle { page.onStage.count == 2 }
        #expect(page.onStage == [page.staged, page.other])
    }
}
