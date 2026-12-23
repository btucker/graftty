import CoreTransferable
import Foundation
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI
#if os(macOS)
import AppKit
#endif

@Suite("@spec LAYOUT-2.160: When the user drags a project in the sidebar on Mac or mobile, the application shall show an insertion marker at the hovered row's upper or lower edge and move the project before or after that row only on drop, while rejecting unrelated payloads and disabled reordering.")
struct ProjectReorderTests {
    @Test func appBundlesDeclareProjectDragType() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/bundle.sh"), encoding: .utf8)
        let start = try #require(script.range(of: "cat > \"$APP/Contents/Info.plist\" <<PLIST\n")?.upperBound)
        let end = try #require(script.range(of: "\nPLIST", range: start..<script.endIndex)?.lowerBound)
        let mobile = try Data(contentsOf: root.appendingPathComponent("Apps/GrafttyMobile/GrafttyMobile/Info.plist"))
        for data in [Data(script[start..<end].utf8), mobile] {
            let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let declarations = plist["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []
            let declaration = try #require(declarations.first {
                $0["UTTypeIdentifier"] as? String == TransferableProjectMove.contentType.identifier
            })
            #expect((declaration["UTTypeConformsTo"] as? [String])?.contains("public.data") == true)
        }
    }

    @Test func projectPayloadRoundTripsThroughItemProvider() async throws {
        let payload = TransferableProjectMove(projectID: "mac:repo")
        let provider = NSItemProvider()
        provider.register(payload)
        let decoded: TransferableProjectMove = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: TransferableProjectMove.self) { continuation.resume(with: $0) }
        }
        #expect(decoded.projectID == payload.projectID)
        #expect(!provider.hasItemConformingToTypeIdentifier("public.text"))
        #expect(!provider.hasItemConformingToTypeIdentifier("com.graftty.sidebar-worktree-move"))
    }

    @Test func insertionUsesActualRowMidpoint() {
        #expect(ProjectDropPlacement(location: CGPoint(x: 5, y: 21), rowHeight: 44) == .before)
        #expect(ProjectDropPlacement(location: CGPoint(x: 5, y: 22), rowHeight: 44) == .after)
        #expect(ProjectDropPlacement(location: CGPoint(x: 5, y: 30), rowHeight: 64) == .before)
        #expect(ProjectDropPlacement(location: CGPoint(x: 5, y: 33), rowHeight: 64) == .after)
    }

    @MainActor @Test func dropMovesOnlyKnownProjectsWhenEnabled() {
        var order = SidebarProjectOrder(ids: ["a", "b", "remote-offline"])
        let move: (String, String, Bool) -> Void = { id, target, after in
            order.move(id, relativeTo: target, after: after)
        }
        let payload = TransferableProjectMove(projectID: "remote-offline")
        #expect(!payload.performMove(to: "a", placement: .before, projectIDs: order.ids, allowsReordering: false, onMove: move))
        #expect(!payload.performMove(to: "missing", placement: .before, projectIDs: order.ids, allowsReordering: true, onMove: move))
        #expect(!payload.performMove(to: "remote-offline", placement: .before, projectIDs: order.ids, allowsReordering: true, onMove: move))
        #expect(!TransferableProjectMove(projectID: "unknown").performMove(to: "a", placement: .before, projectIDs: order.ids, allowsReordering: true, onMove: move))
        #expect(order.ids == ["a", "b", "remote-offline"])
        #expect(payload.performMove(to: "a", placement: .before, projectIDs: order.ids, allowsReordering: true, onMove: move))
        #expect(order.ids == ["remote-offline", "a", "b"])
        #expect(payload.performMove(to: "b", placement: .after, projectIDs: order.ids, allowsReordering: true, onMove: move))
        #expect(order.ids == ["a", "b", "remote-offline"])
    }

    #if os(macOS)
    @MainActor @Test func nativePressSelectsAndDragStartsSessionWithoutSelecting() throws {
        let view = RecordingProjectDragView(frame: NSRect(x: 0, y: 0, width: 100, height: 44))
        let writer = ProjectDragPasteboardWriter(.init(projectID: "a"))
        view.pasteboardWriter = writer
        var clicks = 0
        view.onClick = { clicks += 1 }
        let down = try event(.leftMouseDown, at: CGPoint(x: 10, y: 10))
        view.mouseDown(with: down)
        view.mouseUp(with: try event(.leftMouseUp, at: CGPoint(x: 10, y: 10)))
        #expect(clicks == 1)
        view.mouseDown(with: down)
        view.mouseDragged(with: try event(.leftMouseDragged, at: CGPoint(x: 12, y: 10)))
        #expect(view.draggedItems.isEmpty)
        view.mouseDragged(with: try event(.leftMouseDragged, at: CGPoint(x: 20, y: 10)))
        #expect(view.draggedItems.count == 1)
        view.mouseUp(with: try event(.leftMouseUp, at: CGPoint(x: 20, y: 10)))
        #expect(clicks == 1)
        let draggedWriter = try #require(view.draggedItems.first?.item as? NSPasteboardWriting)
        let type = NSPasteboard.PasteboardType(TransferableProjectMove.contentType.identifier)
        let data = try #require(draggedWriter.pasteboardPropertyList(forType: type) as? Data)
        #expect(try JSONDecoder().decode(TransferableProjectMove.self, from: data).projectID == "a")
    }

    @MainActor @Test func nativeSourcePreservesContextMenusAndDisabledSelection() throws {
        let view = SidebarRowDragSourceView(frame: NSRect(x: 0, y: 0, width: 100, height: 44))
        let point = CGPoint(x: 10, y: 10)
        #expect(view.hitTest(point, event: try event(.leftMouseDown, at: point)) === view)
        #expect(view.hitTest(point, event: try event(.rightMouseDown, at: point)) == nil)
        #expect(view.hitTest(point, event: try event(.leftMouseDown, at: point, modifiers: .control)) == nil)
        var clicks = 0
        view.onClick = { clicks += 1 }
        view.mouseDown(with: try event(.leftMouseDown, at: point))
        view.mouseDragged(with: try event(.leftMouseDragged, at: CGPoint(x: 20, y: 10)))
        view.mouseUp(with: try event(.leftMouseUp, at: point))
        #expect(clicks == 1)
    }

    @MainActor @Test(arguments: [false, true])
    func railRowsReceiveNativePresses(collapsed: Bool) async throws {
        let projects = [SidebarProject(id: "a", repositoryID: "a", name: "First"),
                        SidebarProject(id: "b", repositoryID: "b", name: "Offline", isAvailable: false)]
        var selected: [String] = []
        let hosting = NSHostingView(rootView: ProjectNavigationRail(projects: projects, counts: [:], icons: [:], selectedID: "a",
            collapsed: .constant(collapsed), onSelect: { selected.append($0.id) }, onMove: { _, _, _ in }))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: collapsed ? 64 : 196, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(100))
        hosting.layoutSubtreeIfNeeded()
        let sources = findSources(hosting)
        #expect(sources.count == 2)
        for source in sources {
            let point = source.convert(CGPoint(x: source.bounds.midX, y: source.bounds.midY), to: nil)
            let down = try event(.leftMouseDown, at: point)
            sources.forEach { $0.currentEvent = { down } }
            let hostPoint = try #require(hosting.superview).convert(point, from: nil)
            let hit = try #require(hosting.hitTest(hostPoint))
            #expect(hit === source)
            // Avoid entering a native Button's modal event tracking if hit testing regresses.
            if hit === source {
                hit.mouseDown(with: down)
                hit.mouseUp(with: try event(.leftMouseUp, at: point))
            }
        }
        #expect(Set(selected) == Set(projects.map(\.id)))
    }

    @MainActor @Test func dragWritersLazyEncodeAndReuseAcrossUnchangedUpdates() throws {
        let projectWriter = ProjectDragPasteboardWriter(.init(projectID: "proj-a"))
        #expect(!projectWriter.hasEncodedPayload)
        let projectData = try #require(projectWriter.pasteboardPropertyList(forType: ProjectDragPasteboardWriter.pasteboardType) as? Data)
        #expect(projectWriter.hasEncodedPayload)
        #expect(try JSONDecoder().decode(TransferableProjectMove.self, from: projectData).projectID == "proj-a")

        let tabWriter = WorkspaceTabDragPasteboardWriter(session: "session-1")
        #expect(!tabWriter.hasEncodedPayload)
        let tabData = try #require(tabWriter.pasteboardPropertyList(forType: WorkspaceTabDragPasteboardWriter.pasteboardTypes[0]) as? Data)
        // Every type carries the card, so a Mac that knows only one can still read it.
        #expect(WorkspaceTabDragPasteboardWriter.pasteboardTypes.count == 2)
        #expect(WorkspaceTabDragPasteboardWriter.pasteboardTypes.allSatisfy { tabWriter.pasteboardPropertyList(forType: $0) as? Data == tabData })
        #expect(tabWriter.hasEncodedPayload)
        #expect(try JSONDecoder().decode(WorkspaceTabDrag.self, from: tabData).session == "session-1")

        // Repeated SwiftUI updates with unchanged IDs reuse writers without encoding.
        let projectHost = NSHostingView(rootView: Text("Row")
            .modifier(ProjectReorderTarget(projectID: "proj-a", allowsReordering: true, onSelect: {}, onDrop: { _, _ in })))
        projectHost.frame = NSRect(x: 0, y: 0, width: 120, height: 44)
        projectHost.layoutSubtreeIfNeeded()
        let firstProjectSource = try #require(findSources(projectHost).first)
        let initialProjectWriter = try #require(firstProjectSource.pasteboardWriter as? ProjectDragPasteboardWriter)
        #expect(!initialProjectWriter.hasEncodedPayload)

        projectHost.rootView = Text("Row Updated")
            .modifier(ProjectReorderTarget(projectID: "proj-a", allowsReordering: true, onSelect: {}, onDrop: { _, _ in }))
        projectHost.layoutSubtreeIfNeeded()
        #expect(firstProjectSource.pasteboardWriter as? ProjectDragPasteboardWriter === initialProjectWriter)
        #expect(!initialProjectWriter.hasEncodedPayload)

        // Changing projectID replaces the writer; disabling reordering clears it.
        projectHost.rootView = Text("Row B")
            .modifier(ProjectReorderTarget(projectID: "proj-b", allowsReordering: true, onSelect: {}, onDrop: { _, _ in }))
        projectHost.layoutSubtreeIfNeeded()
        let replacedProjectWriter = try #require(firstProjectSource.pasteboardWriter as? ProjectDragPasteboardWriter)
        #expect(replacedProjectWriter !== initialProjectWriter)
        #expect(replacedProjectWriter.payload.projectID == "proj-b")
        #expect(!replacedProjectWriter.hasEncodedPayload)

        projectHost.rootView = Text("Row Disabled")
            .modifier(ProjectReorderTarget(projectID: "proj-b", allowsReordering: false, onSelect: {}, onDrop: { _, _ in }))
        projectHost.layoutSubtreeIfNeeded()
        #expect(firstProjectSource.pasteboardWriter == nil)

        let tabHost = NSHostingView(rootView: Text("Tab").workspaceTabDragSource("session-1", onSelect: {}))
        tabHost.frame = NSRect(x: 0, y: 0, width: 120, height: 32)
        tabHost.layoutSubtreeIfNeeded()
        let firstTabSource = try #require(findSources(tabHost).first)
        let initialTabWriter = try #require(firstTabSource.pasteboardWriter as? WorkspaceTabDragPasteboardWriter)
        #expect(!initialTabWriter.hasEncodedPayload)

        tabHost.rootView = Text("Tab Updated").workspaceTabDragSource("session-1", onSelect: {})
        tabHost.layoutSubtreeIfNeeded()
        #expect(firstTabSource.pasteboardWriter as? WorkspaceTabDragPasteboardWriter === initialTabWriter)
        #expect(!initialTabWriter.hasEncodedPayload)

        // Changing session replaces the writer without eager encoding.
        tabHost.rootView = Text("Tab 2").workspaceTabDragSource("session-2", onSelect: {})
        tabHost.layoutSubtreeIfNeeded()
        let replacedTabWriter = try #require(firstTabSource.pasteboardWriter as? WorkspaceTabDragPasteboardWriter)
        #expect(replacedTabWriter !== initialTabWriter)
        #expect(replacedTabWriter.session == "session-2")
        #expect(!replacedTabWriter.hasEncodedPayload)
    }

    @MainActor @Test("@spec PERF-1.85: On macOS, ProjectNavigationRail shall construct each project's context menu lazily at right-click time rather than evaluating it during SwiftUI view rendering, while preserving Move Up, Move Down, and project actions.")
    func railContextMenuBuildsLazilyOnRightClick() async throws {
        let projects = (0..<12).map { index in
            SidebarProject(id: "proj-\(index)", repositoryID: "repo-\(index)", name: "Project \(index)")
        }
        var menuBuilds: [String] = []
        var moves: [(String, String, Bool)] = []
        var customTriggered: [String] = []

        func makeRail(counts: [String: Int], allowsReordering: Bool = true) -> ProjectNavigationRail {
            ProjectNavigationRail(
                projects: projects,
                counts: counts,
                icons: [:],
                selectedID: "proj-0",
                collapsed: .constant(false),
                allowsReordering: allowsReordering,
                onSelect: { _ in },
                onMove: { moves.append(($0, $1, $2)) }
            ).projectMenu { project in
                menuBuilds.append(project.id)
                let menu = NSMenu()
                let item = NSMenuItem(title: "Inspect \(project.name)", action: nil, keyEquivalent: "")
                menu.addItem(item)
                customTriggered.append(project.id)
                return menu
            }
        }

        let hosting = NSHostingView(rootView: makeRail(counts: ["proj-0": 1]))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 196, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(100))
        hosting.layoutSubtreeIfNeeded()

        // Re-render with updated counts; menu builder must still never have run.
        hosting.rootView = makeRail(counts: ["proj-0": 2, "proj-1": 5])
        try await Task.sleep(for: .milliseconds(50))
        hosting.layoutSubtreeIfNeeded()
        #expect(menuBuilds.isEmpty, "Expected lazy macOS rail menus to run 0 times on render, got \(menuBuilds.count)")

        let menuHosts = findMenuHosts(hosting)
        #expect(!menuHosts.isEmpty)
        let sources = findSources(hosting)
        #expect(!sources.isEmpty)

        // Left-click passes through menu host and hits the drag source; right-click hits menu host.
        let sampleHost = try #require(menuHosts.first)
        let centerInWindow = sampleHost.convert(CGPoint(x: sampleHost.bounds.midX, y: sampleHost.bounds.midY), to: nil)
        let hostPoint = try #require(hosting.superview).convert(centerInWindow, from: nil)

        let leftDown = try event(.leftMouseDown, at: centerInWindow)
        sources.forEach { $0.currentEvent = { leftDown } }
        menuHosts.forEach { $0.currentEvent = { leftDown } }
        #expect(hosting.hitTest(hostPoint) is SidebarRowDragSourceView)

        let rightDown = try event(.rightMouseDown, at: centerInWindow)
        sources.forEach { $0.currentEvent = { rightDown } }
        menuHosts.forEach { $0.currentEvent = { rightDown } }
        let rightHit = try #require(hosting.hitTest(hostPoint) as? ProjectRailRightClickMenuHostView)

        let ctrlClick = try event(.leftMouseDown, at: centerInWindow, modifiers: .control)
        sources.forEach { $0.currentEvent = { ctrlClick } }
        menuHosts.forEach { $0.currentEvent = { ctrlClick } }
        #expect(hosting.hitTest(hostPoint) === rightHit)

        // Building a menu on right-click evaluates only the clicked project once.
        let built = try #require(rightHit.menu(for: rightDown))
        #expect(menuBuilds.count == 1)
        #expect(built.items.contains { $0.title.hasPrefix("Inspect Project ") })

        // Verify Move Up / Move Down availability across first, middle, last, and non-reorderable rails.
        let rail = makeRail(counts: [:])
        let firstMenu = try #require(rail.buildNativeMenu(for: projects[0]))
        #expect(!firstMenu.items.contains { $0.title == "Move Up" })
        #expect(firstMenu.items.contains { $0.title == "Move Down" })

        let middleMenu = try #require(rail.buildNativeMenu(for: projects[5]))
        let moveUp = try #require(middleMenu.items.first { $0.title == "Move Up" })
        let moveDown = try #require(middleMenu.items.first { $0.title == "Move Down" })
        _ = moveUp.target?.perform(moveUp.action, with: moveUp)
        _ = moveDown.target?.perform(moveDown.action, with: moveDown)
        #expect(moves.count == 2)
        #expect(moves[0] == ("proj-5", "proj-4", false))
        #expect(moves[1] == ("proj-5", "proj-6", true))

        let lastMenu = try #require(rail.buildNativeMenu(for: projects[11]))
        #expect(lastMenu.items.contains { $0.title == "Move Up" })
        #expect(!lastMenu.items.contains { $0.title == "Move Down" })

        let lockedRail = makeRail(counts: [:], allowsReordering: false)
        let lockedMenu = try #require(lockedRail.buildNativeMenu(for: projects[5]))
        #expect(!lockedMenu.items.contains { $0.title == "Move Up" || $0.title == "Move Down" })
        #expect(lockedMenu.items.contains { $0.title == "Inspect Project 5" })
    }

    @MainActor private func findMenuHosts(_ view: NSView) -> [ProjectRailRightClickMenuHostView] {
        if let host = view as? ProjectRailRightClickMenuHostView { return [host] }
        return view.subviews.flatMap(findMenuHosts)
    }

    @MainActor private func findSources(_ view: NSView) -> [SidebarRowDragSourceView] {
        if let source = view as? SidebarRowDragSourceView { return [source] }
        return view.subviews.flatMap(findSources)
    }

    private func event(_ type: NSEvent.EventType, at point: CGPoint, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
    #endif
}

#if os(macOS)
@MainActor private final class RecordingProjectDragView: SidebarRowDragSourceView {
    var draggedItems: [NSDraggingItem] = []
    override func beginDraggingSession(with items: [NSDraggingItem], event: NSEvent, source: any NSDraggingSource) -> NSDraggingSession {
        draggedItems = items
        return NSDraggingSession()
    }
}
#endif
