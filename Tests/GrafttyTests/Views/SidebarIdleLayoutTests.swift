import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import Graftty

@MainActor
private final class CountingHostingView<Content: View>: NSHostingView<Content> {
    var layoutPasses = 0
    override func layout() {
        layoutPasses += 1
        super.layout()
    }
}

@MainActor
struct SidebarIdleLayoutTests {
    @Test("@spec PERF-1.34: While agents work and nothing the sidebar shows changes, the application shall not lay the sidebar's worktree column out again, so the main thread stays free for keyboard input.")
    func workingAgentsLeaveTheColumnIdle() async throws {
        let theme = GhosttyTheme.fallback
        let status = AgentTileStatus(needsInput: false, isBusy: true, isCompleted: false,
            isCached: false, question: nil, result: nil, statusLabel: "Running")
        var state = AppState()
        let repo = RepoEntry(path: "/repo", displayName: "repo",
            worktrees: ["one", "two", "three"].map { WorktreeEntry(path: "/repo/\($0)", branch: $0, state: .running) })
        state.repos = [repo]
        let pendingBadge = PRBadge(number: 921, state: .open, checks: .pending, url: URL(string: "https://example.com/pull/921")!)
        func block(_ worktree: WorktreeEntry) -> some View {
            var block = WorktreeBlock(worktree: worktree, repoID: repo.id, isActive: false, theme: theme,
                appState: .constant(state), reorderingEnabled: true, onSelect: {}, menu: { _ in NSMenu() }) {
                WorktreeRow(entry: worktree, isActive: false, displayName: worktree.branch, isMainCheckout: false,
                    theme: theme, stats: nil, baseRef: nil, prBadge: pendingBadge).frame(minHeight: 24)
            } status: {
                EmptyView()
            }
            block.logos = ["a", "b"].map { AgentLogo(id: worktree.path + $0, session: $0, provider: "claude", title: $0, status: status) }
            return block
        }
        let column = ProjectWorktreeColumn {
            ForEach(repo.worktrees) { worktree in
                block(worktree)
            }
        }
        .frame(width: 300, height: 400)
        let host = CountingHostingView(rootView: column)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 400),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(400))
        host.layoutPasses = 0
        try await Task.sleep(for: .milliseconds(600))
        #expect(host.layoutPasses < 10, "layout passes: \(host.layoutPasses)")
    }
}
