import AppKit
import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI

/// The question owns its click so the block's drag target cannot replace
/// navigation to the requesting pane with worktree-only selection.
struct SidebarWorktreeStatusTarget: View {
    let status: SidebarRowStatus
    let secondary: Color
    var onCard = false
    let onOpen: () -> Void

    var body: some View {
        if status == .none {
            EmptyView()
        } else if status.opensPane {
            Button(action: onOpen) { line }
                .buttonStyle(.plain)
                .accessibilityHint("Open the worktree and focus the requesting pane")
                .anchorPreference(key: WorktreeControlAnchors.self, value: .bounds) { [.question: $0] }
        } else {
            line
        }
    }

    private var line: some View {
        SidebarStatusLine(status: status, secondary: secondary, onCard: onCard)
            .padding(.top, onCard ? 0 : SidebarStatusLine.macTopInset)
            .padding(.trailing, onCard ? 0 : 8).padding(.bottom, onCard ? 0 : SidebarStatusLine.macBottomInset(status))
            .contentShape(Rectangle())
    }
}

/// The primary colour of a worktree's drawing, which fills its agents' logos (LAYOUT-2.264).
enum WorktreeAgentLogoTint {
    /// A worktree showing an emoji the user chose, or no drawing, has no drawing colour on screen.
    static func hue(for worktree: WorktreeEntry) -> Double? {
        worktree.emojiChosenByUser || worktree.drawing == nil ? nil : worktree.drawingHue
    }

    static func color(hue: Double?) -> Color? {
        hue.map(WorktreeDrawingRenderer.primary(hue:)).map { Color(.sRGB, red: $0.red, green: $0.green, blue: $0.blue) }
    }
}

/// Local and remote Mac rows keep their existing drag, selection and menu
/// targets when Needs you moves the artwork to the trailing edge.
struct MacWorktreeRowLayout<Identity: View, Logos: View, Heading: View, Status: View>: View {
    let blocker: WorktreeBlocker?
    let needsAttention: Bool
    var isWorking = false
    var wash: WorktreeHeaderWash? = nil
    var cardRemovalButton: SidebarRemoveWorktreeButton? = nil
    let menu: (NSView) -> NSMenu
    let theme: GhosttyTheme
    let isActive: Bool
    var onClearAttention: (() -> Void)? = nil
    @ViewBuilder let identity: () -> Identity
    @ViewBuilder let logos: () -> Logos
    @ViewBuilder let heading: () -> Heading
    @ViewBuilder let status: () -> Status

    @ViewBuilder
    private var clearButton: some View {
        if let onClearAttention {
            Button(action: onClearAttention) {
                Image(systemName: "checkmark.circle")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Clear attention")
            .accessibilityLabel("Clear attention")
            .anchorPreference(key: WorktreeControlAnchors.self, value: .bounds) { [.clearAttention: $0] }
        }
    }

    private func cardActions(_ removal: SidebarRemoveWorktreeButton) -> some View {
        HStack(spacing: 0) {
            removal
                .frame(width: 24, height: 24)
                .anchorPreference(key: WorktreeControlAnchors.self, value: .bounds) { [.removeWorktree: $0] }
            if onClearAttention != nil {
                Rectangle().fill(theme.foreground.opacity(0.22)).frame(width: 1, height: 12)
                    .padding(.horizontal, 1.5)
                clearButton
            }
        }
        .padding(.horizontal, 7)
    }

    var body: some View {
        if let blocker {
            BlockedWorktreeCard(blocker: blocker, isActive: isActive, foreground: theme.foreground,
                                identity: identity, heading: heading) {
                status()
                logos()
            }
            .rightClickMenu(anchored: menu)
        } else if needsAttention {
            SidebarAttentionCard(wash: wash, isSidebar: true, isActive: isActive,
                                 foreground: theme.foreground, background: theme.sidebarBackground,
                                 actions: cardRemovalButton.map(cardActions)) { _ in
                identity()
            } heading: {
                HStack(spacing: 0) {
                    heading()
                    if cardRemovalButton == nil {
                        clearButton.foregroundStyle(theme.sidebarSecondaryText)
                    }
                }
            } content: {
                status()
                logos()
            }
            .rightClickMenu(anchored: menu)
            .padding(.horizontal, SidebarWorktreeListStyle.contentInset).padding(.vertical, 2)
        } else {
            SidebarWorktreeRowLayout(identity: identity) {
                heading()
                if isWorking {
                    SidebarWorkingLine(logos: logos, status: status)
                } else {
                    status()
                    logos()
                }
            }
            .padding(.leading, SidebarWorktreeListStyle.contentInset)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isActive ? theme.highlightedWorktreeBackground : .clear)
            )
        }
    }
}

/// One sidebar worktree block: the heading button, its status line, the active
/// highlight, and the block-level drag source and drop target. The click-target
/// tests compose the same block, so hit testing covers the production structure.
struct WorktreeBlock<Identity: View, Heading: View, Status: View>: View {
    let worktree: WorktreeEntry
    let repoID: RepoEntry.ID
    let isActive: Bool
    let theme: GhosttyTheme
    @Binding var appState: AppState
    let reorderingEnabled: Bool
    let onSelect: () -> Void
    let menu: (NSView) -> NSMenu
    var needsAttention = false
    var isWorking = false
    var wash: WorktreeHeaderWash? = nil
    var cardRemovalButton: SidebarRemoveWorktreeButton? = nil
    var onClearAttention: (() -> Void)? = nil
    var dragProjectID: String? = nil
    var dragRowID: String? = nil
    var onDrop: ((WorktreeRowDrop, WorktreeDropPlacement) -> Bool)? = nil
    var onUnpinHover: (@MainActor (Bool) -> Void)? = nil
    var onUnpinExit: (@MainActor () -> Void)? = nil
    var onUnpinDrop: (@MainActor (WorktreeRowDrop) -> Bool)? = nil
    /// The row's view identity. LAYOUT-2.233: in the merged list it names the
    /// host too, because two hosts can have worktrees at the same path.
    var scrollID: String? = nil
    /// The worktree's agents, drawn in the row footer (LAYOUT-2.254).
    var logos: [AgentLogo] = []
    /// An agent's card for the logo stack's hover popover (LAYOUT-2.310).
    var agentPreview: ((AgentLogo) -> AnyView)? = nil
    var onSelectAgent: (String) -> Void = { _ in }
    @ViewBuilder var identity: () -> Identity
    @ViewBuilder let heading: () -> Heading
    @ViewBuilder let status: () -> Status

    var body: some View {
        MacWorktreeRowLayout(blocker: worktree.queue?.blocker, needsAttention: needsAttention, isWorking: isWorking,
                             wash: wash, cardRemovalButton: cardRemovalButton, menu: menu, theme: theme, isActive: isActive,
                             onClearAttention: onClearAttention) {
            Button(action: onSelect) { identity().contentShape(Rectangle()) }
                .buttonStyle(.plain)
                // Fills the identity column, so an emoji's own, smaller menu stays innermost.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .rightClickMenu(anchored: menu)
        } logos: {
            // Each logo owns its click; the block's selection target would only select the worktree (LAYOUT-2.256).
            AgentLogoStack(logos: logos, background: theme.background, tint: WorktreeAgentLogoTint.color(hue: WorktreeAgentLogoTint.hue(for: worktree)),
                           preview: agentPreview, onSelect: onSelectAgent)
                .anchorPreference(key: WorktreeControlAnchors.self, value: .bounds) { [.agentLogos: $0] }
        } heading: {
            Button(action: onSelect) { heading() }
                .buttonStyle(.plain)
                .id(scrollID ?? worktree.path)
                .rightClickMenu(anchored: menu)
        } status: {
            status().rightClickMenu(anchored: menu)
        }
        .contentShape(Rectangle())
        .worktreeReorderTarget(
            repoID: repoID,
            worktreeID: worktree.id,
            appState: $appState, isEnabled: reorderingEnabled,
            dragProjectID: dragProjectID,
            dragRowID: dragRowID ?? scrollID,
            onSelect: onSelect, onDrop: onDrop,
            onUnpinHover: onUnpinHover, onUnpinExit: onUnpinExit, onUnpinDrop: onUnpinDrop
        )
        .padding(.vertical, SidebarWorktreeListStyle.macRowOuterInset)
    }
}

extension WorktreeBlock where Identity == EmptyView {
    /// A block whose row has no identity to draw.
    init(worktree: WorktreeEntry, repoID: RepoEntry.ID, isActive: Bool, theme: GhosttyTheme, appState: Binding<AppState>,
         reorderingEnabled: Bool, onSelect: @escaping () -> Void, menu: @escaping (NSView) -> NSMenu,
         needsAttention: Bool = false, onDrop: ((WorktreeRowDrop, WorktreeDropPlacement) -> Bool)? = nil,
         @ViewBuilder heading: @escaping () -> Heading, @ViewBuilder status: @escaping () -> Status) {
        self.init(worktree: worktree, repoID: repoID, isActive: isActive, theme: theme, appState: appState,
                  reorderingEnabled: reorderingEnabled, onSelect: onSelect, menu: menu, needsAttention: needsAttention, onDrop: onDrop,
                  identity: { EmptyView() }, heading: heading, status: status)
    }
}
