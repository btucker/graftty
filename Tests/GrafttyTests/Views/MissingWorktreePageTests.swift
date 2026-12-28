import AppKit
import SwiftUI
import Testing
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@MainActor
@Suite("@spec LAYOUT-2.364: While the selected worktree's folder is missing on Mac, the application shall not show a terminal area or loading indicator for a terminal it no longer has open, shall show that terminal's agent as finished with the folder's deletion as the reason, and shall show the agent's saved output in place of its terminal.")
struct MissingWorktreePageTests {
    @Test(arguments: [false, true])
    func aLostTerminalShowsNoSpinner(withShell: Bool) async throws {
        var (entry, slot) = entry(state: .stale)
        if withShell {
            let shell = PaneSlotID()
            entry.splitTree = entry.splitTree.inserting(shell, at: slot, direction: .vertical)
            entry.workspaceLayout?.addTerminal(shell)
            #expect(entry.workspaceLayout?.drawerVisible == true)
        }
        #expect(try await spinners(entry) == 0)
    }

    @Test func aLostAgentIsShownAsFinished() {
        let (entry, slot) = entry(state: .stale)
        let status = view(entry).tileModel(slot).status
        #expect(status.isFinished)
        #expect(status.caption == "Folder deleted")
    }

    /// A finished card shows its role when it has no result, and any agent launched with a prompt has one.
    @Test func aLostAgentWithARoleStillSaysWhy() {
        var (entry, slot) = entry(state: .stale)
        entry.agents[0].initialPrompt = "Review the parser."
        let tile = view(entry).tileModel(slot)
        #expect(tile.role == "Review the parser.")
        #expect(AgentCard.lead(milestones: tile.milestones, role: tile.role, status: tile.status) == .text("Folder deleted"))
    }

    /// Chat can still reach an agent that outlived its folder, and the card's switch is the only way into it.
    @Test func aLostAgentKeepsItsChatSwitch() async throws {
        let (entry, slot) = entry(state: .stale)
        var tile = view(entry).tileModel(slot)
        tile.chatSwitch = AnyView(SwitchMarker())
        let suite = "graftty-missing-worktree-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AgentGalleryFinished.expandedKey)
        let gallery = WorkspaceGallery(tiles: [tile], theme: view(entry).terminalManager.theme, onStage: { _ in }, onMove: { _, _, _ in },
                                       newAgent: { EmptyView() }, tileMenu: { _ in EmptyView() })
        #expect(try await rendered(gallery.defaultAppStorage(defaults)) { count(SwitchMarker.Marker.self, in: $0) } == 1)
    }

    /// With no agent on stage, the lost shell explains the page, which would otherwise be blank.
    @Test func aLostLoneShellSaysItIsGone() async throws {
        var entry = WorktreeEntry(path: "/repo", branch: "main", state: .stale, splitTree: SplitTree(root: .leaf(PaneSlotID())))
        entry.workspaceLayout = WorkspaceLayout()
        entry.ensureWorkspaceLayout()
        #expect(entry.workspaceLayout?.drawerFillsStage == true)
        #expect(try await rendered(view(entry)) { shows("This terminal is gone", in: $0) })
    }

    /// TERM-5.15: a retry that fails must leave Retry on screen.
    @Test func aDisconnectedTerminalCanStillBeRetried() async throws {
        let (entry, slot) = entry(state: .stale), manager = connectingManager()
        defer { manager.evictSurface(terminalID: slot, forRetry: true) }
        let session = try #require(entry.paneSessions[slot])
        let handle = try #require(manager.createSurface(terminalID: slot, paneSessionID: session, worktreePath: "/tmp"))
        manager.recordAttachmentFailure(.init(message: "Disconnected"), for: handle)
        manager.ptyDeviceAvailability = { .unavailable }
        #expect(!(await manager.retryAttachment(for: slot)))
        #expect(manager.handle(for: slot) == nil)
        #expect(!view(entry, manager).tileModel(slot).status.isFinished)
    }

    @Test func aReconnectingTerminalIsNotLost() async throws {
        let (entry, slot) = entry(state: .stale), manager = connectingManager()
        defer { manager.evictSurface(terminalID: slot, forRetry: true) }
        manager.markRehydrated(slot)
        manager.createSurfaces(for: entry.splitTree, paneSessions: entry.paneSessions, worktreePath: "/tmp")
        let restore = try #require(manager.pendingSurfaceRestore(for: slot))
        #expect(!view(entry, manager).tileModel(slot).status.isFinished)
        _ = await restore.value
    }

    /// A worktree that is still there keeps the indicator while its terminal opens.
    @Test func aTerminalThatIsOpeningKeepsItsSpinner() async throws {
        let (entry, slot) = entry(state: .running)
        #expect(try await spinners(entry) == 1)
        #expect(!view(entry).tileModel(slot).status.isFinished)
    }

    private func entry(state: WorktreeState) -> (WorktreeEntry, PaneSlotID) {
        let slot = PaneSlotID()
        var entry = WorktreeEntry(path: "/repo/.worktrees/gone", branch: "gone", state: state, splitTree: SplitTree(root: .leaf(slot)))
        var agent = ManagedAgent(name: "Agent", provider: .claude, parent: nil, launchOrigin: .userInterface, isPrimary: true)
        agent.paneSlotID = slot
        entry.agents = [agent]
        entry.paneSessions = [slot: PaneSessionID()]
        entry.focusedPaneSlotID = slot
        entry.ensureWorkspaceLayout()
        return (entry, slot)
    }

    /// Creates real surfaces, but never reaches a zmx daemon.
    private func connectingManager() -> TerminalManager {
        _ = NSApplication.shared
        let manager = TerminalManager(socketPath: "/tmp/graftty-missing-worktree-test.sock")
        manager.initialize()
        manager.zmxLauncher = ZmxLauncher(executable: URL(fileURLWithPath: "/usr/bin/false"),
                                          zmxDir: URL(fileURLWithPath: "/tmp/graftty-missing-worktree-unused"))
        return manager
    }

    private func view(_ entry: WorktreeEntry, _ manager: TerminalManager? = nil) -> WorkspaceContentView {
        WorkspaceContentView(terminalManager: manager ?? TerminalManager(socketPath: "/tmp/graftty-missing-worktree-test.sock"),
                             worktree: .constant(entry), onFocusTerminal: { _ in }, onNewTerminal: {}, onCloseTerminal: { _ in },
                             showsSidebar: false)
    }

    private func spinners(_ entry: WorktreeEntry) async throws -> Int {
        try await rendered(view(entry)) { count(NSProgressIndicator.self, in: $0) }
    }

    private func count(_ type: (some NSView).Type, in view: NSView) -> Int {
        (view.isKind(of: type) ? 1 : 0) + view.subviews.map { count(type, in: $0) }.reduce(0, +)
    }

    private func rendered<Result>(_ root: some View, _ inspect: (NSView) -> Result) async throws -> Result {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: root.environment(\.accessibilityEnabled, true))
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        return try inspect(#require(window.contentView))
    }

    private func shows(_ text: String, in element: NSObject) -> Bool {
        func value<T>(_ name: String) -> T? {
            let selector = NSSelectorFromString(name)
            guard element.responds(to: selector) else { return nil }
            return element.perform(selector)?.takeUnretainedValue() as? T
        }
        if ["accessibilityLabel", "accessibilityValue"].contains(where: { value($0) == text }) { return true }
        let children: [NSObject] = value("accessibilityChildren") ?? []
        return children.contains { shows(text, in: $0) }
    }

    /// Stands in for the switch, whose own buttons a scroll view hides from the accessibility tree.
    private struct SwitchMarker: NSViewRepresentable {
        final class Marker: NSView {}
        func makeNSView(context: Context) -> Marker { Marker() }
        func updateNSView(_ view: Marker, context: Context) {}
    }
}
