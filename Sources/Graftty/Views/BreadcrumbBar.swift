import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI

/// Worktree visit navigation, recent-worktree menu, and the current PR.
/// The selected worktree's effective identity appears before its name.
struct BreadcrumbBar: View {
    let repoName: String?
    let worktreeDisplayName: String?
    let worktreeEmoji: String?
    let worktreePath: String?
    let branchName: String?
    let isHomeCheckout: Bool
    let prInfo: PRInfo?
    let theme: GhosttyTheme
    let sidebarHidden: Bool
    let canGoBack: Bool
    let canGoForward: Bool
    let historyItems: [BreadcrumbHistoryItem]
    let currentTarget: WorktreeNavigationTarget?
    let onGoBack: () -> Void
    let onGoForward: () -> Void
    let onSelectHistory: (WorktreeNavigationTarget) -> Void
    let onRefreshPR: () -> Void
    var project: SidebarProject? = nil
    var projectIconData: Data? = nil
    /// The selected worktree's resolved identity, including a drawing; nil derives it from the emoji.
    var worktreeIdentity: WorktreeIconIdentity? = nil
    var previewWorktreePath: String? = nil
    var previewInlinePane: PaneSlotID? = nil
    var previewWorktreeForPane: ((PaneSlotID) -> String?)? = nil
    var previewCatalogRequest: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)? = nil
    var onToggleContext: (() -> Void)? = nil
    var showsContext = false
    /// Set when this worktree's host should be named: see `WorktreeHostLabel`.
    var hostLabel: String? = nil
    var portChips = HeaderPortChips(entries: [])
    var onOpenPort: ((HeaderPortChips.Entry) -> Void)? = nil
    /// The app-wide Chat or Terminal mode, and how to change it.
    var agentView: (mode: AgentViewMode, flip: () -> Void)? = nil
    var webActivity: WebServerController.Activity? = nil
    @State private var showsHistory = false
    /// A narrow header leaves out the project name and folds the ports, so that the worktree's name keeps the room.
    /// Kept instead of the width, so that a resize does not rebuild the header at every step.
    @State private var isNarrow = false

    /// Leading inset wide enough to clear the three traffic-light buttons
    /// plus the sidebar-toggle button macOS parks to their right when the
    /// sidebar is collapsed, plus a hair of breathing room. Used when the
    /// breadcrumb sits at the window's left edge.
    private static let collapsedInset: CGFloat = 156

    /// Standard leading padding when the sidebar is visible — the detail
    /// column already starts past the traffic lights.
    private static let expandedInset: CGFloat = 12

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                navigationButton("chevron.left", title: "Back", enabled: canGoBack, action: onGoBack)
                navigationButton("chevron.right", title: "Forward", enabled: canGoForward, action: onGoForward)
            }
            .padding(2)
            .modifier(WorkspaceControlGlass())
            .layoutPriority(2)

            // The project name shows only while everything fits whole. One choice decides
            // that for the names and the chips together, so it flips once as the width changes.
            ViewThatFits(in: .horizontal) {
                if !isNarrow {
                    HStack(spacing: 8) {
                        historyButton { breadcrumbLabel(showsProject: true) }
                        chips()
                    }
                }
                FitsAtMinimumWidth {
                    HStack(spacing: 8) {
                        historyButton { breadcrumbLabel(showsProject: false) }
                        fittingChips().layoutPriority(1)
                    }
                }
                // The icon goes before any chip does, and then the name shortens to about a letter.
                HStack(spacing: 8) {
                    historyButton { shortLabel }
                    fittingChips(orNone: true).layoutPriority(1)
                }
            }
            // While the sidebar slides, this moves as one piece and changes form at once;
            // otherwise the new names would fly in over the controls beside them.
            .transaction(value: sidebarHidden) { $0.animation = nil }
            .geometryGroup()
            // The names and chips take their room first. What is left decides whether Web activity has words.
            Spacer(minLength: 4).layoutPriority(-2)
            if let webActivity {
                WebActivityButton(activity: webActivity)
                    .worktreeHeaderWashControl()
                    .layoutPriority(-1)
            }
            if let agentView {
                AgentViewSwitch(mode: agentView.mode, size: CGSize(width: 60, height: 28),
                                foreground: theme.foreground, onFlip: agentView.flip)
                    .help(agentView.mode == .chat ? "Show agents as Terminal" : "Show agents as Chat")
                    .padding(2)
                    .modifier(WorkspaceControlGlass())
                    .worktreeHeaderWashControl()
                    .layoutPriority(2)
            }
            if onToggleContext != nil || previewWorktreePath != nil {
                HStack(spacing: 2) {
                    if let previewWorktreePath {
                        FilePreviewToolbarButton(worktreePath: previewWorktreePath, inlinePane: previewInlinePane,
                                                 resolveInlineWorktree: previewWorktreeForPane, catalogRequest: previewCatalogRequest)
                    }
                    if let onToggleContext {
                        Button(action: onToggleContext) {
                            Image(systemName: "sidebar.right")
                            .padding(.horizontal, 9).frame(height: 28)
                            .background(showsContext ? theme.foreground.opacity(0.12) : .clear, in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(showsContext ? "Hide agents and context" : "Show agents and context")
                        .accessibilityLabel("Agents and context")
                        .accessibilityValue(showsContext ? "Open" : "Closed")
                        .accessibilityIdentifier("worktree.context.open")
                    }
                }
                .fixedSize(horizontal: true, vertical: true)
                .foregroundColor(theme.foreground)
                .padding(2)
                .modifier(WorkspaceControlGlass())
                .worktreeHeaderWashControl()
                .layoutPriority(2)
            }
        }
        .font(.system(size: 12))
        .padding(.leading, sidebarHidden ? Self.collapsedInset : Self.expandedInset)
        .padding(.trailing, 12)
        .padding(.vertical, 6)
        .onGeometryChange(for: Bool.self) { $0.size.width < 560 } action: { isNarrow = $0 }
        .background { theme.background.worktreeHeaderWash() }
        // Follow NavigationSplitView's column slide.
        .animation(.easeInOut(duration: 0.25), value: sidebarHidden)
    }

    /// Only the first choice that fits exists, so no chip is cut off or clickable while hidden.
    private func fittingChips(orNone: Bool = false) -> some View {
        ViewThatFits(in: .horizontal) {
            chips(foldsPorts: isNarrow)
            chips(foldsPorts: true)
            foldedChip()
            foldedChip(iconOnly: true)
            // Only a header too narrow for the smallest window gets here.
            if orNone { Color.clear.frame(width: 0, height: 0) }
        }
    }

    private func chips(foldsPorts: Bool = false) -> some View {
        HStack(spacing: 8) {
            if let prInfo {
                PRButton(info: prInfo, theme: theme, onRefresh: onRefreshPR, compact: true)
                    .fixedSize()
                    .accessibilityIdentifier("header.pr")
                    .worktreeHeaderWashText()
            }
            if foldsPorts, portChips.all.count > 1 {
                HeaderFoldedChip(menu: HeaderChipMenu(ports: portChips.all, onOpenPort: onOpenPort), theme: theme)
                    .worktreeHeaderWashText()
            } else {
                HeaderPortChipsView(chips: portChips, theme: theme, onOpen: onOpenPort)
                    .worktreeHeaderWashText()
            }
        }
    }

    /// The pull request and the ports in one chip.
    private func foldedChip(iconOnly: Bool = false) -> some View {
        HeaderFoldedChip(menu: HeaderChipMenu(prInfo: prInfo, onRefreshPR: onRefreshPR, ports: portChips.all, onOpenPort: onOpenPort),
                         theme: theme, iconOnly: iconOnly)
            .worktreeHeaderWashText()
    }

    private func historyButton(@ViewBuilder label: () -> some View) -> some View {
        Button {
            showsHistory.toggle()
        } label: {
            HStack(spacing: 4) {
                label()
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(theme.foreground.opacity(0.55))
            }
            .worktreeHeaderWashText()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(historyItems.isEmpty)
        .accessibilityLabel("Recent worktrees")
        .accessibilityValue(currentLocationAccessibilityValue)
        .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
            historyDropdown
        }
    }

    var currentLocationAccessibilityValue: String {
        [repoName, worktreeDisplayName, branchName.map { "Branch \($0)" }]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    private var historyDropdown: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent Worktrees")
                .font(.caption)
                .foregroundColor(theme.foreground.opacity(0.6))
                .padding(.horizontal, 8)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(historyItems) { item in
                        Button {
                            showsHistory = false
                            onSelectHistory(item.target)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark")
                                    .opacity(item.target == currentTarget ? 1 : 0)
                                    .frame(width: 12)
                                Text(item.menuTitle)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 0)
                            }
                            .font(.callout)
                            .foregroundColor(theme.foreground)
                            .padding(8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(item.path)
                        .accessibilityValue(item.target == currentTarget ? "Current worktree" : "")
                    }
                }
            }
            .frame(height: min(CGFloat(historyItems.count) * 34, 320))
        }
        .padding(8)
        .frame(width: 460)
        .background(theme.background)
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }

    private func navigationButton(_ symbol: String, title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(theme.foreground.opacity(enabled ? 0.8 : 0.25))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(title)
        .accessibilityLabel(title)
    }

    func breadcrumbLabel(showsProject: Bool) -> some View {
        HStack(spacing: 4) {
            if worktreeDisplayName == nil || showsProject {
                if let repoName {
                    Text(repoName)
                        .foregroundColor(theme.foreground.opacity(0.6))
                }
                if worktreeDisplayName != nil {
                    Text("/")
                        .foregroundColor(theme.foreground.opacity(0.3))
                }
            }
            if let worktreeDisplayName {
                // Fixed, so that a drawing is left out rather than squeezed to nothing.
                identityView.fixedSize(horizontal: true, vertical: false)
                worktreeLabel(worktreeDisplayName)
                if let hostLabel {
                    Text("·").foregroundColor(theme.foreground.opacity(0.3))
                    Text(hostLabel)
                        .foregroundColor(theme.foreground.opacity(0.6))
                        .accessibilityLabel("on \(hostLabel)")
                }
            }

            if repoName == nil && worktreeDisplayName == nil {
                Text("Recent Worktrees")
                    .foregroundColor(theme.foreground.opacity(0.6))
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
    }

    /// The worktree's name and host without its icon, as one text so that they shorten together.
    @ViewBuilder private var shortLabel: some View {
        if let worktreeDisplayName {
            (worktreeText(worktreeDisplayName) + Text(verbatim: hostLabel.map { " · \($0)" } ?? "").foregroundColor(theme.foreground.opacity(0.6)))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(currentLocationHelp)
        } else {
            breadcrumbLabel(showsProject: false)
        }
    }

    var identityView: WorktreeIdentityView {
        WorktreeIdentityView(identity: iconIdentity,
            project: project ?? SidebarProject(id: worktreePath ?? "", repositoryID: worktreePath ?? "", name: repoName ?? ""),
            imageData: projectIconData, size: 14)
    }

    var iconIdentity: WorktreeIconIdentity {
        worktreeIdentity ?? .resolve(isMainCheckout: isHomeCheckout, emoji: worktreeEmoji)
    }

    static func selectedWorktreeEmoji(localEmoji: String?, remoteWorktree: WorktreePanes?) -> String? {
        if let remoteWorktree { return remoteWorktree.effectiveEmoji }
        return localEmoji
    }

    private func worktreeLabel(_ name: String) -> some View {
        worktreeText(name).help(currentLocationHelp)
    }

    private func worktreeText(_ name: String) -> Text {
        Text(name)
            .italic(isHomeCheckout)
            .fontWeight(.regular)
            .foregroundColor(theme.foreground.opacity(0.8))
    }

    var currentLocationHelp: String {
        [worktreePath, branchName.map { "Branch \($0)" }].compactMap { $0 }.joined(separator: "\n")
    }
}

/// Tells `ViewThatFits` how narrow its content can be, so that a name which can
/// shorten counts as fitting. Laid out, the content takes the width it is offered.
private struct FitsAtMinimumWidth: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width ?? 0, height: proposal.height)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
