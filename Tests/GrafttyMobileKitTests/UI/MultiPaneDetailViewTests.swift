#if canImport(UIKit)
import Foundation
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyMobileKit

@MainActor
@Suite("iPad actual multi-pane detail")
struct MultiPaneDetailViewTests {
    @Test("@spec AGENT-6.140: When iPad restores a selected completed tab, the application shall preserve it across host snapshots and app restart without selecting another live agent.")
    func completedSelectionSurvivesSnapshotAndRestore() throws {
        let suite = "CompletedTabs-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = UUID()
        let agent = AgentSessionInfo(id: "finished", name: "Review", provider: "codex", status: "closed", sessionName: nil,
            completionID: "completion", retainedSessionName: "finished-session", canResume: true)
        let row = WorktreePanes(path: "/repo", displayName: "main", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "live", title: "Live", attentionText: nil, isBusy: false, attentionSource: nil), agents: [agent])
        let store = MobileWorkspaceStore(defaults: defaults)
        store.synchronize(hostID: host, worktree: row, focused: "live")
        store.update(hostID: host, worktree: row) { $0.addAgent("finished-session"); $0.select("finished-session") }
        store.synchronize(hostID: host, worktree: row, focused: "live", revealFocused: false)
        #expect(store.layout(hostID: host, worktree: row).focusedSession == "finished-session")
        let restored = MobileWorkspaceStore(defaults: defaults)
        restored.synchronize(hostID: host, worktree: row, focused: "live")
        #expect(restored.layout(hostID: host, worktree: row).focusedSession == "finished-session")
        #expect(restored.navigationLayout(hostID: host, worktree: row)?.leaves.map(\.sessionName).contains("finished-session") == true)
    }

    @Test("""
@spec IPAD-2.1: While a worktree is selected and the iPad layout is regular-width, the detail column shall render device-local tabs, splits, and a terminal drawer over the worktree's complete host session inventory.
""")
    func ipad_2_1_usesCompleteHostInventory() {
        let worktree = makeWorktree(layout: Self.layout)
        let view = makeView(worktree: worktree, focusedPaneId: "top")

        #expect(view.worktree.layout == Self.layout)
        #expect(MultiPaneDetailView.liveSessionNames(in: view.worktree.layout) == [
            "left", "top", "bottom",
        ])
    }

    @Test("""
@spec IPAD-2.4: When `MultiPaneDetailView` renders a `.leaf(sessionName, …)`, the application shall render a `PaneLeafView` that owns its own SSH terminal session channel (one `TerminalSessionClient` per visible leaf over the shared `RemoteHostConnection`).
""")
    func ipad_2_4_everyLeafUsesAnInteractiveSession() {
        #expect(MultiPaneDetailView.liveSessionNames(in: Self.layout) == [
            "left", "top", "bottom",
        ])
        #expect(SingleSessionView.sessionRole == .fullscreen)
    }

    @Test("""
@spec IPAD-2.5: While an iPad pane-layout leaf is not the display owner and the authoritative grid's column count exceeds the leaf's allotted width at the configured (iOS-scaled) font size, the application shall apply the same exact-grid canvas policy as `IOS-5.6` (per-leaf), initially fitting each leaf's canvas to the full leaf width before any local presentation zoom.
""")
    func ipad_2_5_embeddedLeafReusesSingleSessionCanvas() throws {
        let canvas = try #require(TerminalSnapshotCanvas.layout(
            grid: CGSize(width: 160, height: 40),
            measuredGrid: CGSize(width: 80, height: 24),
            measuredPixels: CGSize(width: 807, height: 487),
            cellPixels: CGSize(width: 10, height: 20),
            displayScale: 2,
            container: CGSize(width: 320, height: 240)
        ))
        #expect(canvas.size == CGSize(width: 803.5, height: 403.5))
        #expect(abs(canvas.size.width * canvas.scale - 320) < 0.001)
    }

    @Test("""
@spec IPAD-2.6: While a focused pane exists in the iPad split tree, the application shall apply the same Ghostty `unfocused-split-fill` and `unfocused-split-opacity` dimming treatment as the Mac to every other live pane, without drawing an iPad-only focus outline. When no pane is focused, no pane shall be dimmed.
""")
    func ipad_2_6_usesMacFocusDimmingWithoutOutline() {
        #expect(MultiPaneDetailView.isFocused(
            sessionName: "top",
            focusedPaneId: "top"
        ))
        #expect(!MultiPaneDetailView.isFocused(
            sessionName: "bottom",
            focusedPaneId: "top"
        ))
        #expect(MultiPaneDetailView.isUnfocused(
            sessionName: "bottom",
            focusedPaneId: "top"
        ))
        #expect(!MultiPaneDetailView.isUnfocused(
            sessionName: "bottom",
            focusedPaneId: nil
        ))
        #expect(GhosttyThemeColors.fallback.unfocusedSplitOpacity == 0.7)
        #expect(SingleSessionView.isTerminalKeyboardEligible(
            clientIsOwner: true,
            isPaneFocused: true
        ))
        #expect(!SingleSessionView.isTerminalKeyboardEligible(
            clientIsOwner: true,
            isPaneFocused: false
        ))
    }

    @Test("""
@spec IPAD-2.7: When the user drags an iPad workspace divider, the application shall persist the ratio in its device-local split tree without sending an RPC to the host or resetting the ratio when tabs change.
""")
    func dividerGeometryPersistsWithoutChangingHostLayout() throws {
        let defaults = UserDefaults(suiteName: "iPadGeometry-\(UUID())")!
        let host = UUID(), worktree = makeWorktree(layout: Self.layout)
        let store = MobileWorkspaceStore(defaults: defaults)
        store.synchronize(hostID: host, worktree: worktree, focused: "top")
        store.resize(hostID: host, worktree: worktree, path: .root.appending(.second), ratio: 0.32)
        let restored = MobileWorkspaceStore(defaults: defaults)
        restored.synchronize(hostID: host, worktree: worktree, focused: "bottom")
        guard case .split(_, _, _, let second) = restored.layout(hostID: host, worktree: worktree).root,
              case .split(_, let ratio, _, _) = second else {
            Issue.record("Expected nested split geometry"); return
        }
        #expect(ratio == 0.32)
        #expect(worktree.layout == Self.layout)
    }

    @Test("@spec IPAD-2.30: When a user picks an agent that is off stage from the iPad title menu, the Context drawer, or the Chat / Terminal switch on its card, the application shall put the agent in the focused stage pane, keep the other panes, and return a shell the change hides to the terminal drawer.")
    func pickingAnOffStageAgentStagesItInTheFocusedPane() throws {
        let suite = "StagePick-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func leaf(_ name: String) -> PaneLayoutNode {
            .leaf(sessionName: name, title: name, attentionText: nil, isBusy: false, attentionSource: nil)
        }
        func agent(_ name: String) -> AgentSessionInfo {
            AgentSessionInfo(id: name, name: name, provider: "codex", status: "running", sessionName: name)
        }
        let row = WorktreePanes(path: "/repo", displayName: "main", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5, left: leaf("a"),
                           right: .split(direction: .horizontal, ratio: 0.5, left: leaf("b"), right: leaf("shell"))),
            agents: [agent("a"), agent("b")])
        let host = UUID(), store = MobileWorkspaceStore(defaults: defaults)
        let left = WorkspaceLayout<String>.Group(sessions: ["a"], selected: "a")
        let right = WorkspaceLayout<String>.Group(sessions: ["shell", "b"], selected: "shell")
        store.update(hostID: host, worktree: row) { layout in
            layout = WorkspaceLayout(root: .split(vertical: false, ratio: 0.5, first: .group(left.id), second: .group(right.id)),
                                     groups: [left, right])
            layout.select("a")
        }

        store.stage("b", hostID: host, worktree: row)

        let layout = store.layout(hostID: host, worktree: row)
        #expect(layout.isOnStage("b") && layout.group(containing: "b")?.id == left.id)
        #expect(layout.isOnStage("shell"))
        #expect(layout.focusedSession == "b")

        // A pick that takes a shell's place sends the shell to the drawer.
        store.update(hostID: host, worktree: row) { $0.select("shell") }
        store.stage("a", hostID: host, worktree: row)
        let after = store.layout(hostID: host, worktree: row)
        #expect(after.isOnStage("a") && after.terminals == ["shell"])
    }

    @Test("@spec AGENT-6.367: When the host offers Make lead alongside Terminate, the mobile gallery shall preserve both actions on the eligible card after reordering.")
    func makeLeadInGallery() {
        let id = UUID()
        var helper = AgentSessionInfo(id: "helper", name: "Helper", provider: "claude", status: "running",
            sessionName: "s-helper", assignmentID: id.uuidString)
        helper.makeLeadAction = .makeLead(assignmentID: id)
        helper.sidebarAction = .terminate(assignmentID: id, conversation: "claude-123456789abc")
        let lead = AgentSessionInfo(id: "lead", name: "Lead", provider: "codex", status: "running", sessionName: "s-lead")
        let row = WorktreePanes(path: "/repo", displayName: "main", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil,
            layout: nil, agents: [lead, helper])
        let agents = MobileGalleryAgent.agents(in: row, context: SidebarWorktreeContext(worktree: row),
            order: ["s-helper", "s-lead"])
        #expect(agents.first?.actions == [.makeLead(assignmentID: id), .terminate(assignmentID: id, conversation: "claude-123456789abc")])
        #expect(agents.last?.actions == [])
    }

    @Test func galleryAgentsFollowTheSavedOrderAndCarryTheirStarter() {
        func agent(_ id: String, parent: String? = nil, done: Bool = false) -> AgentSessionInfo {
            var info = AgentSessionInfo(id: id, name: id.capitalized, provider: "codex", status: done ? "closed" : "running",
                sessionName: done ? nil : "s-\(id)", completionID: done ? "c-\(id)" : nil, result: done ? "Done." : nil,
                retainedSessionName: "s-\(id)", chatAvailable: id == "lead" ? true : nil)
            info.parentAgentID = parent
            info.role = id == "lead" ? "Leads the work" : nil
            info.startedBy = parent?.capitalized
            return info
        }
        let row = WorktreePanes(path: "/repo", displayName: "main", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "s-lead", title: "Lead", attentionText: nil, isBusy: true, attentionSource: nil),
            agents: [agent("lead"), agent("helper", parent: "lead"), agent("old", done: true),
                     AgentSessionInfo(id: "gone", name: "Gone", provider: "codex", status: "closed", sessionName: nil)])
        let context = SidebarWorktreeContext(worktree: row)

        let unordered = MobileGalleryAgent.agents(in: row, context: context)
        #expect(unordered.map(\.id) == ["s-lead", "s-helper", "s-old"])
        let ordered = MobileGalleryAgent.agents(in: row, context: context, order: ["s-helper", "s-lead"])
        #expect(ordered.map(\.id) == ["s-helper", "s-lead", "s-old"])
        let lead = ordered[1], helper = ordered[0], old = ordered[2]
        #expect(lead.status.dot == .working && lead.role == "Leads the work" && lead.offersChat && lead.parentID == nil)
        #expect(helper.parentID == "s-lead" && helper.startedBy == "Lead" && !helper.offersChat)
        #expect(old.status.isFinished && old.status.caption == "Done.")
    }

    private func makeView(
        worktree: WorktreePanes,
        focusedPaneId: String?
    ) -> MultiPaneDetailView {
        MultiPaneDetailView(
            host: Host(
                id: UUID(),
                label: "test",
                baseURL: URL(string: "https://test.local")!,
                addedAt: Date(),
                lastUsedAt: nil
            ),
            worktree: worktree,
            theme: .fallback,
            focusedPaneId: focusedPaneId,
            pendingFocusRequests: 0,
            onFocusRequestsConsumed: {},
            ghosttyCommandContext: MobileGhosttyCommandContext(
                keybindingSet: .loading,
                perform: { _ in },
                isEnabled: { _ in false }
            ),
            onSelectPane: { _ in },
            onBackToWorktrees: {},
            workspaceStore: MobileWorkspaceStore(defaults: UserDefaults(suiteName: "MultiPaneDetail-\(UUID())")!)
        )
    }

    private func makeWorktree(layout: PaneLayoutNode) -> WorktreePanes {
        WorktreePanes(
            path: "/repo/feature",
            displayName: "feature",
            repoDisplayName: "repo",
            displayBranch: "feature",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: layout
        )
    }

    private static let layout = PaneLayoutNode.split(
        direction: .horizontal,
        ratio: 0.37,
        left: .leaf(
            sessionName: "left",
            title: "left",
            attentionText: nil,
            isBusy: false,
            attentionSource: nil
        ),
        right: .split(
            direction: .vertical,
            ratio: 0.61,
            left: .leaf(
                sessionName: "top",
                title: "top",
                attentionText: nil,
                isBusy: false,
                attentionSource: nil
            ),
            right: .leaf(
                sessionName: "bottom",
                title: "bottom",
                attentionText: nil,
                isBusy: false,
                attentionSource: nil
            )
        )
    )
}
#endif
