#if canImport(UIKit)
import GrafttyProtocol
import GrafttyCommandUI
import SwiftUI

struct WorktreeBlock: View {
    @Environment(\.editMode) private var editMode
    let worktree: WorktreePanes
    var project: SidebarProject? = nil
    var projectIconData: Data? = nil
    let theme: GhosttyThemeColors?
    /// True when this worktree's path matches `selectedWorktreePath`
    /// (IPAD-1.16). Drives both the rounded-rectangle background
    /// highlight on the whole block and the active brightness bucket
    /// for its text.
    let isActive: Bool
    let isOpening: Bool
    var isSidebar = false
    // During a drag or a report the section can be held while status changes.
    var inNeedsYou: Bool? = nil
    let context: SidebarWorktreeContext
    let onSelect: () -> Void
    var onOpenQuestion: ((SidebarActivityItem) -> Void)? = nil
    /// A row from a sleeping host's last report: dim, and tapping wakes it.
    var isCached = false
    /// Text after the name: see `SidebarMergedRows.hostText`. The Projects
    /// screen also names the project here.
    var hostText: String? = nil
    /// Where this row belongs, on a list that mixes projects. Drawn on its own
    /// line, so a long worktree name can't push it out.
    var eyebrow: String? = nil
    let onReport: () -> Void
    var onRemove: (() -> Void)? = nil
    var removeConfirmation: WorktreeDeleteConfirmation? = nil
    var onRename: (() -> Void)? = nil
    var onQueueChange: ((WorktreeQueueAction) -> Void)? = nil
    var moveTargets: [MobileWorktreeMoveTarget] = []
    /// Hides the row's current request on this device (LAYOUT-2.216).
    var onDismissRequest: () -> Void = {}
    /// Opens one of the worktree's agents from its logo stack (LAYOUT-2.254).
    var onSelectAgent: ((AgentLogo) -> Void)? = nil

    var body: some View {
        let card = inNeedsYou ?? status.needsAttention
        Group {
            if let blocker = worktree.sidebar?.queue?.blocker {
                BlockedWorktreeCard(blocker: blocker, isActive: isActive, foreground: theme?.foreground ?? .primary,
                                    size: compactSize) {
                    identity(size: compactSize)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: selectFromCard)
                } heading: {
                    worktreeRow
                } details: {
                    WorktreeQueueStatus(worktree)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: selectFromCard)
                    agentLogos
                }
                .padding(.vertical, 3)
            } else if card {
                attentionCard.padding(.vertical, 3)
            } else {
                // Keep the heading and trash anchor still when an update adds a line.
                HStack(alignment: .top, spacing: 10) {
                    identity(size: compactSize)
                    VStack(alignment: .leading, spacing: 0) {
                        details(onCard: false)
                        agentLogos
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(minHeight: 46, alignment: .top)
                .background(highlightFill, in: RoundedRectangle(cornerRadius: 11))
            }
        }
        .opacity(isCached ? 0.55 : 1)
        .contextMenu {
            if !worktree.state.isInFlight {
                if let onQueueChange, !worktree.isMainCheckout, worktree.state.hasOnDiskWorktree, worktree.sidebar?.entryID != nil {
                    ForEach(WorktreeQueueAction.menu(for: worktree.sidebar?.queue), id: \.self) { action in
                        Button(action.title) { onQueueChange(action) }
                    }
                }
                MobileWorktreeRowMenu(context: context, onReport: onReport, onDismiss: onDismissRequest, onRename: onRename, moveTargets: moveTargets)
            }
        }
        .moveDisabled(editMode?.wrappedValue.isEditing != true)
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private func selectFromCard() {
        guard editMode?.wrappedValue.isEditing != true, !isOpening, !worktree.state.isInFlight else { return }
        onSelect()
    }

    private var compactSize: CGSize {
        isSidebar ? CGSize(width: 42, height: 28) : CGSize(width: 46, height: 31)
    }

    private var attentionCard: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let wash = WorktreeHeaderWash(identity: worktree.iconIdentity, project: project, iconData: projectIconData,
            background: theme?.sidebarBackground ?? Color(.systemBackground),
            isDark: colorScheme == .dark)
        let hasDrawing = if case .drawing = wash?.glyph { true } else { false }
        let layout = AttentionCardLayout(hasDrawing: hasDrawing, isSidebar: isSidebar)
        return layout {
            VStack(alignment: .leading, spacing: 3) {
                details(onCard: true)
                HStack(spacing: 8) {
                    if showsGitStatus { DivergenceGutter(stats: worktree.stats, theme: theme) }
                    agentLogos
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 9)
            .padding(.leading, 12)
            .padding(.trailing, 5)
            .zIndex(1)

            GeometryReader { slot in
                if hasDrawing {
                    let width = slot.size.width + 14
                    identity(size: CGSize(width: width, height: width * 2 / 3))
                        .rotationEffect(.degrees(-2))
                        .mask(LinearGradient(colors: [.clear, .white], startPoint: .leading,
                                             endPoint: UnitPoint(x: 0.14, y: 0.5)))
                        .position(x: slot.size.width - width / 2 + 6, y: slot.size.height / 2)
                } else {
                    identity(size: CGSize(width: 32, height: 32))
                        .position(x: slot.size.width / 2, y: slot.size.height / 2)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: selectFromCard)
            .accessibilityHidden(true)
        }
        .clipShape(shape)
        .background {
            ZStack {
                if #available(iOS 26, *), !reduceTransparency {
                    Color.clear.glassEffect(.regular, in: shape)
                } else {
                    shape.fill(theme?.sidebarBackground ?? Color(.secondarySystemBackground))
                        .overlay(shape.fill(Color.primary.opacity(0.055)))
                }
                if let tint = wash?.primaryColor {
                    shape.fill(RadialGradient(colors: [tint.opacity(0.20), .clear],
                                             center: UnitPoint(x: 0.88, y: 0.45),
                                             startRadius: 24, endRadius: 170))
                }
                if isActive {
                    shape.fill(highlightFill)
                    shape.strokeBorder((theme?.foreground ?? .primary).opacity(0.28), lineWidth: 1)
                }
            }
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func details(onCard: Bool) -> some View {
        if let eyebrow {
            Text(eyebrow).font(.caption2)
                .foregroundStyle(themedOrSecondary(theme?.sidebarSecondaryText))
                .lineLimit(1)
        }
        worktreeRow
        if worktree.sidebar?.queue == .archived && worktree.stats?.hasUncommittedChanges == true {
            WorktreeQueueStatus(worktree)
        } else {
            statusLine(onCard: onCard)
        }
        ForEach((worktree.agents ?? []).filter { $0.recordedStatus == .failed && $0.sessionName == nil }) { agent in
            Label("\(agent.name) · Failed", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var agentLogos: some View {
        if let onSelectAgent {
            let logos = AgentLogo.logos(in: context, isCached: isCached)
            AgentLogoStack(logos: logos, background: theme?.sidebarBackground ?? Color(.systemBackground)) { id in
                if let logo = logos.first(where: { $0.id == id }) { onSelectAgent(logo) }
            }
        }
    }

    /// Themed active-worktree fill when available, else `.clear`. The
    /// 0.16 alpha matches the Mac sidebar's chosen contrast on top of
    /// `theme.sidebarBackground`.
    private var highlightFill: Color {
        guard isActive else { return .clear }
        if let theme {
            return theme.foreground.opacity(0.16)
        }
        return Color.primary.opacity(0.12)
    }

    @ViewBuilder
    private var worktreeRow: some View {
        if worktree.state == .creating, worktree.showsCreationProgress {
            Button(action: onSelect) {
                rowIdentity
            }.buttonStyle(.plain)
        } else if worktree.state.isInFlight {
            // Non-tappable: on-disk path may not exist yet
            // (`.creating`) or is about to vanish (`.deleting`).
            rowIdentity
        } else {
            HStack(spacing: 0) {
                MobileWorktreeReportTarget(onOpen: onSelect, onReport: onReport) { rowIdentity }
                if let removeAction {
                    // A 44-point target that takes only the heading's height, so the
                    // row doesn't grow (IOS-13.18); taps above and below still reach it.
                    Button(action: removeAction) {
                        removeGlyph
                            .frame(width: 44, height: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }.buttonStyle(.borderless)
                        .padding(.vertical, -10)
                        .foregroundStyle(theme?.sidebarSecondaryText ?? .secondary)
                        .accessibilityLabel("Remove worktree \(worktree.displayName)")
                }
            }
            .disabled(isOpening)
        }
    }

    private var removeAction: (() -> Void)? {
        SidebarMergedWorktreeRemoval.isAvailable(prState: worktree.prBadge?.state,
            isMainCheckout: worktree.isMainCheckout, state: worktree.state) ? onRemove : nil
    }

    @ViewBuilder
    private var removeGlyph: some View {
        let icon = Image(systemName: "trash")
        if let removeConfirmation {
            icon.modifier(removeConfirmation)
        } else {
            icon
        }
    }

    private var rowIdentity: some View {
        WorktreeRowContent(worktree: worktree, project: project, projectIconData: projectIconData,
            theme: theme, isActive: isActive, isOpening: isOpening, isSidebar: isSidebar,
            hostText: hostText)
            .frame(minHeight: 24)
            .contentShape(Rectangle())
    }

    private func identity(size: CGSize) -> some View {
        WorktreeBlockIdentity(worktree: worktree, project: project, projectIconData: projectIconData,
                              theme: theme, isOpening: isOpening, isSidebar: isSidebar, size: size)
            .frame(width: size.width, height: size.height)
    }

    private var status: SidebarRowStatus {
        SidebarRowStatus.resolve(context: context, worktree: worktree, isCached: isCached)
    }

    private var showsGitStatus: Bool {
        worktree.state.hasOnDiskWorktree && removeAction == nil && worktree.stats?.isEmpty == false
    }

    @ViewBuilder
    private func statusLine(onCard: Bool) -> some View {
        let rowStatus = status
        let inlineGit = !onCard && showsGitStatus
        if rowStatus != .none || inlineGit {
            MobileWorktreeReportTarget(onOpen: {
                if case .question = rowStatus, context.questionIsStoppedTurn,
                   let item = context.questionItem, let onOpenQuestion {
                    onOpenQuestion(item)
                } else {
                    onSelect()
                }
            }, onReport: onReport) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if rowStatus != .none {
                        SidebarStatusLine(status: rowStatus, secondary: theme?.sidebarSecondaryText ?? .secondary, onCard: onCard)
                    }
                    if inlineGit {
                        DivergenceGutter(stats: worktree.stats, theme: theme).fixedSize()
                    }
                }
            }
            .disabled(isOpening)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

/// Keep a readable text column even at the minimum split width. The artwork
/// takes the trailing slot and fades into the last eight points of the text.
private struct AttentionCardLayout: Layout {
    let hasDrawing: Bool
    let isSidebar: Bool

    private func artWidth(in width: CGFloat) -> CGFloat {
        guard hasDrawing else { return min(48, width) }
        return min(isSidebar ? 100 : 110, width * 0.32)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 320
        let text = subviews[0].sizeThatFits(.init(width: width - artWidth(in: width), height: nil))
        return CGSize(width: width, height: max(text.height, isSidebar ? 86 : 92))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let art = artWidth(in: bounds.width)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: .init(width: bounds.width - art, height: nil))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                          proposal: .init(width: art, height: bounds.height))
    }
}

/// A row's emoji, image or type icon. While the row is creating, deleting or
/// opening, a spinner takes its place, level with the name, so the name never
/// moves (IOS-9.16).
struct WorktreeBlockIdentity: View {
    let worktree: WorktreePanes
    let project: SidebarProject?
    let projectIconData: Data?
    let theme: GhosttyThemeColors?
    let isOpening: Bool
    var isSidebar = false
    var size = CGSize(width: 60, height: 40)

    var body: some View {
        if worktree.state.isInFlight || isOpening {
            // A blank line of the title's font, padded like the title, centres
            // the spinner on the name's line.
            Text(" ")
                .font(.system(size: WorktreeRowContent.titleSize(isSidebar: isSidebar), weight: .semibold))
                .hidden()
                .frame(maxWidth: .infinity)
                .overlay { ProgressView().controlSize(.mini) }
                .padding(.top, WorktreeRowContent.verticalPadding)
                .padding(.bottom, WorktreeRowContent.bottomPadding)
                .frame(maxHeight: .infinity, alignment: .top)
        } else if worktree.iconIdentity != .none {
            WorktreeIdentityView(identity: worktree.iconIdentity,
                project: project ?? SidebarProjection.projects([worktree])[0],
                imageData: projectIconData, size: size.height, maxWidth: size.width)
        } else {
            Image(systemName: WorktreeRowIcon.symbolName(isMainCheckout: worktree.isMainCheckout, hasPR: worktree.prBadge != nil))
                .font(.system(size: 16))
                .foregroundStyle(WorktreeRowContent.stateStyle(worktree.state, theme: theme))
        }
    }
}

/// Wrap a themed `Color` in an `AnyShapeStyle`, falling back to the
/// system `.secondary` style when no theme is supplied. Used by the row
/// helpers below so each row site doesn't re-spell the same `if let`.
private func themedOrSecondary(_ themed: Color?) -> AnyShapeStyle {
    themed.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary)
}

/// Compact worktree heading with its name and forge reference on one line.
/// @spec IOS-13.12: While a mobile worktree list shows a row, the application shall preserve the name’s letter case, align any PR number beside the name on the same line, and show no time except the last check in Blocked.
struct WorktreeRowContent: View {
    let worktree: WorktreePanes
    var project: SidebarProject? = nil
    var projectIconData: Data? = nil
    let theme: GhosttyThemeColors?
    /// True when this worktree is the active one — drives the primary
    /// label's brightness bucket via `theme.sidebarPrimaryText
    /// (isActive: …)` so the selected row reads brighter than its
    /// siblings (IPAD-1.16).
    let isActive: Bool
    let isOpening: Bool
    var isSidebar = false
    var hostText: String? = nil


    /// IPAD-1.35: the iPad sidebar is narrow beside the terminal, so names
    /// are smaller there than on a phone's full-width list.
    static func titleSize(isSidebar: Bool) -> CGFloat {
        isSidebar ? 13 : 15
    }
    /// Above the name, so it lines up with the identity beside it.
    static let verticalPadding: CGFloat = 4
    /// IOS-13.22: below the name. The status line follows directly, so the
    /// two read as one block rather than as separate lines.
    static let bottomPadding: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            // The pulsing badge is hosted in UIKit and has no text baseline.
            HStack(spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    primaryText
                        .font(.system(size: Self.titleSize(isSidebar: isSidebar), weight: .semibold))
                        .lineLimit(1).truncationMode(.tail)
                    if let hostText {
                        Text(hostText)
                            .font(.caption)
                            .foregroundStyle(themedOrSecondary(theme?.sidebarSecondaryText))
                            .lineLimit(1)
                            .layoutPriority(-1)
                    }
                }
                if let badge = worktree.prBadge { SidebarPRBadge(badge: badge).fixedSize() }
                Spacer(minLength: 0)
            }
            if let progress = worktree.creationProgress {
                WorktreeCreationProgressView(progress: progress, isRunning: worktree.state == .running)
                    .foregroundStyle(themedOrSecondary(theme?.sidebarSecondaryText))
            }
        }
        .padding(.top, Self.verticalPadding)
        .padding(.bottom, Self.bottomPadding)
        .contentShape(Rectangle())
    }

    /// Themed dim for closed/creating/deleting (falls back to system
    /// `.secondary` when no theme is supplied — i.e., compact iPhone
    /// path), green when running, yellow when stale. The themed path
    /// goes through the shared `GhosttyThemeColors.worktreeStateIcon`
    /// accessor so the Mac sidebar uses identical state-to-color
    /// mapping.
    static func stateStyle(_ state: WorktreeWireState, theme: GhosttyThemeColors?) -> AnyShapeStyle {
        if let theme {
            return AnyShapeStyle(theme.worktreeStateIcon(state))
        }
        // No-theme (compact iPhone) path: keep the system `.secondary`
        // dim for inactive states so the row reads against the system
        // grouped-list background.
        switch state {
        case .closed, .creating, .deleting: return AnyShapeStyle(.secondary)
        case .running: return AnyShapeStyle(Color.green)
        case .stale: return AnyShapeStyle(Color.yellow)
        }
    }

    @ViewBuilder
    private var primaryText: some View {
        let primary = theme?.sidebarPrimaryText(isActive: isActive)
        if worktree.state == .stale {
            Text(worktree.displayName)
                .strikethrough()
                .foregroundStyle(themedOrSecondary(theme?.sidebarStaleText))
        } else if worktree.isMainCheckout {
            Text(worktree.displayName)
                .italic()
                .foregroundColor(primary)
        } else {
            Text(worktree.displayName)
                .foregroundColor(primary)
        }
    }


}

/// `↑X[+] ↓Y`, shared with the Mac worktree row. Without a theme
/// (compact) the ahead side stays on the system secondary color.
struct DivergenceGutter: View {
    let stats: WorktreeWireStats?
    let theme: GhosttyThemeColors?

    /// Mobile uses the sidebar's 45% secondary text (the Mac uses 55% of
    /// the foreground).
    static func aheadColor(_ theme: GhosttyThemeColors?) -> Color {
        theme?.sidebarSecondaryText ?? .secondary
    }

    var body: some View {
        if let stats, !stats.isEmpty {
            SidebarDivergenceGutter(ahead: stats.ahead, behind: stats.behind,
                hasUncommittedChanges: stats.hasUncommittedChanges,
                aheadColor: Self.aheadColor(theme), behindColor: (theme?.foreground ?? .primary).opacity(0.75))
        }
    }
}
#endif
