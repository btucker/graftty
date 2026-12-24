import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI

/// A worktree another host or a cloud provider owns, ready to draw.
/// It says nothing about how its owner is reached.
struct HostedWorktree {
    let worktree: WorktreePanes
    let context: SidebarWorktreeContext
    let displayName: String
    var hostLabel: String? = nil
    let project: SidebarProject
    var projectIconData: Data? = nil
    var drawingData: Data? = nil
    let isActive: Bool
    /// The row comes from its owner's last report.
    let isCached: Bool
    let theme: GhosttyTheme

    var status: SidebarRowStatus { .resolve(context: context, worktree: worktree, isCached: isCached) }

    /// The row draws this entry, which carries no agents, so the status is resolved by the caller.
    static func sidebarEntry(for worktree: WorktreePanes, status: SidebarRowStatus) -> WorktreeEntry {
        var entry = WorktreeEntry(
            path: worktree.path,
            branch: worktree.displayBranch,
            state: WorktreeState(worktree.state)
        )
        entry.creationProgress = status.creationProgress(for: worktree)
        entry.emoji = worktree.sidebar?.emoji
        return entry
    }

    static func sidebarStats(for worktree: WorktreePanes) -> WorktreeStats? {
        worktree.stats.map {
            WorktreeStats(
                ahead: $0.ahead,
                behind: $0.behind,
                insertions: $0.insertions ?? 0,
                deletions: $0.deletions ?? 0,
                hasUncommittedChanges: $0.hasUncommittedChanges,
                mergeInProgress: $0.mergeInProgress == true
            )
        }
    }
}

/// What a hosted row does. Its owner decides how.
struct HostedWorktreeActions {
    let open: () -> Void
    /// Clicking a status line that names a pane. Nil opens the worktree.
    var openPane: (() -> Void)? = nil
    var openAgent: (String) -> Void = { _ in }
    var clearAttention: (() -> Void)? = nil
    var remove: (() -> Void)? = nil
    let menu: () -> NSMenu
}

/// The sidebar row for every worktree that isn't on this Mac.
struct HostedWorktreeRow<DragSource: View>: View {
    let hosted: HostedWorktree
    let actions: HostedWorktreeActions
    /// False while a held list keeps the row out of Needs you.
    var canBecomeCard = true
    let agentPreview: (AgentLogo) -> AnyView
    /// Drawn over the row with the rects of its controls, which must stay clickable.
    @ViewBuilder let dragSource: ([CGRect]) -> DragSource

    var body: some View {
        let worktree = hosted.worktree
        let theme = hosted.theme
        let status = hosted.status
        let entry = HostedWorktree.sidebarEntry(for: worktree, status: status)
        let onCard = status.needsAttention && worktree.sidebarQueue == nil && canBecomeCard
        let row = WorktreeRow(
            entry: entry,
            isActive: hosted.isActive,
            displayName: hosted.displayName,
            isMainCheckout: worktree.isMainCheckout,
            theme: theme,
            stats: HostedWorktree.sidebarStats(for: worktree),
            baseRef: worktree.stats?.baseRef,
            prBadge: worktree.prBadge,
            hostLabel: hosted.hostLabel,
            brief: hosted.context.brief,
            onRemove: actions.remove.map { remove in { _ in remove() } }, onCard: onCard
        )
        let divergence = row.statusLineDivergence
        let heading = row
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        // DIVERGE-1.1: the status line truncates before the divergence.
        let statusLine = HStack(alignment: .firstTextBaseline, spacing: 6) {
            SidebarStatusLine(status: status, secondary: theme.foreground.opacity(0.68), onCard: onCard)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !onCard { divergence }
        }
            .padding(.top, onCard ? 0 : SidebarStatusLine.macTopInset)
            .padding(.trailing, onCard ? 0 : 8).padding(.bottom, onCard ? 0 : SidebarStatusLine.macBottomInset(status))
        let identityView = WorktreeRowIdentitySlot(entry: entry, displayName: hosted.displayName,
            isMainCheckout: worktree.isMainCheckout, theme: theme, prBadge: worktree.prBadge,
            project: hosted.project, projectIconData: hosted.projectIconData,
            drawingData: hosted.drawingData, identity: worktree.iconIdentity)
        MacWorktreeRowLayout(blocker: worktree.sidebar?.queue?.blocker, needsAttention: onCard,
            isWorking: status.isWorking, wash: onCard ? identityView.wash : nil, cardRemovalButton: row.cardRemovalButton,
            menu: { _ in actions.menu() },
            theme: theme, isActive: hosted.isActive,
            onClearAttention: actions.clearAttention) {
            Button(action: actions.open) {
                identityView.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .rightClickMenu { actions.menu() }
        } logos: {
            AgentLogoStack(logos: AgentLogo.logos(in: hosted.context, isCached: hosted.isCached), background: theme.background,
                           preview: agentPreview, onSelect: actions.openAgent)
                .anchorPreference(key: WorktreeControlAnchors.self, value: .bounds) { [.agentLogos: $0] }
        } heading: {
            Button(action: actions.open) {
                heading
            }
            .buttonStyle(.plain)
            .id(SidebarRowIdentity.id(for: worktree))
            .rightClickMenu { actions.menu() }
        } status: {
            if worktree.sidebar?.queue?.blocker != nil || (worktree.sidebar?.queue == .archived && worktree.stats?.hasUncommittedChanges == true) {
                WorktreeQueueStatus(worktree)
                    .rightClickMenu { actions.menu() }
            } else if status != .none || divergence != nil {
                Button {
                    if status.opensPane, let openPane = actions.openPane { openPane() } else { actions.open() }
                } label: {
                    statusLine.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .rightClickMenu { actions.menu() }
                .anchorPreference(key: WorktreeControlAnchors.self, value: .bounds) {
                    status.opensPane ? [.question: $0] : [:]
                }
                if onCard { divergence }
            }
        }
        .opacity(hosted.isCached ? 0.55 : 1)
        .overlayPreferenceValue(WorktreeControlAnchors.self) { anchors in
            GeometryReader { proxy in
                dragSource(anchors.values.map { proxy[$0] })
            }
        }
    }
}

/// A pinned agent that isn't on this Mac, as a tile.
struct HostedWorktreeTile<DragSource: View>: View {
    let hosted: HostedWorktree
    let word: String
    /// Names the owner on hover and to VoiceOver. The tile shows `hostLabel` only when another tile shares its name.
    let host: String?
    var isAnchor = false
    let actions: HostedWorktreeActions
    let dropTarget: PinnedTileDropTarget
    @ViewBuilder let dragSource: () -> DragSource

    var body: some View {
        let worktree = hosted.worktree
        let state = PinnedTileState.resolve(context: hosted.context, isCached: hosted.isCached)
        PinnedTileFace(identity: worktree.iconIdentity, project: hosted.project,
                       imageData: worktree.isMainCheckout ? hosted.projectIconData : hosted.drawingData,
                       word: word, hostBadge: hosted.hostLabel.flatMap { $0.isEmpty ? nil : $0 },
                       state: state, isSelected: hosted.isActive, isAnchor: isAnchor)
            .rightClickMenu { actions.menu() }
            .overlay { dragSource() }
            .modifier(dropTarget)
            .modifier(PinnedTileHoverCard(name: hosted.displayName, host: host, status: hosted.status))
            .pinnedTileAccessibility(name: hosted.displayName, host: host, state: state, isSelected: hosted.isActive, open: actions.open)
    }
}

private extension WorktreeState {
    init(_ state: WorktreeWireState) {
        switch state {
        case .closed: self = .closed
        case .running: self = .running
        case .stale: self = .stale
        case .creating: self = .creating
        case .deleting: self = .deleting
        }
    }
}
