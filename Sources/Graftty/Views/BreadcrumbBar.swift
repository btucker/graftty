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
    /// Which of `forms` the header has room for, as `HeaderFormLayout` found.
    @State private var formIndex = 0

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

            HeaderFormLayout(forms: forms, shownIndex: formIndex, isNarrow: isNarrow) {
                HStack(spacing: 8) {
                    historyButton { nameLabel(form.name) }
                    ForEach(form.chips, id: \.self) { chip($0).worktreeHeaderWashText().layoutPriority(1) }
                }
                Color.clear.onGeometryChange(for: Int.self) { Int($0.size.width.rounded()) } action: { formIndex = $0 }
                // Measured, never shown. Resizing the window would build `ViewThatFits`'s choices again at every step.
                ForEach(HeaderForm.pieces(of: forms), id: \.self) { piece in
                    Group {
                        switch piece {
                        case .name(let name): withChevron { nameLabel(name) }
                        case .chip(let kind): chip(kind)
                        }
                    }
                    .layoutValue(key: HeaderPieceKey.self, value: piece)
                }
                .transaction { $0.disablesAnimations = true }
                .hidden()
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

    private var forms: [HeaderForm] { HeaderForm.all(hasPullRequest: prInfo != nil, portCount: portChips.all.count) }

    /// The only form that is built to be seen, so no chip is cut off or clickable while hidden.
    private var form: HeaderForm {
        let forms = forms
        return forms[min(formIndex, forms.count - 1)]
    }

    private func chip(_ chip: HeaderForm.Chip) -> some View {
        chipContent(chip).countsBuilds(of: .chip(chip))
    }

    @ViewBuilder private func chipContent(_ chip: HeaderForm.Chip) -> some View {
        switch chip {
        case .pullRequest:
            if let prInfo {
                PRButton(info: prInfo, theme: theme, onRefresh: onRefreshPR, compact: true)
                    .fixedSize()
                    .accessibilityIdentifier("header.pr")
            }
        case .ports:
            HeaderPortChipsView(chips: portChips, theme: theme, onOpen: onOpenPort)
        case .foldedPorts:
            HeaderFoldedChip(menu: HeaderChipMenu(ports: portChips.all, onOpenPort: onOpenPort), theme: theme)
        case .foldedAll, .foldedIcon:
            HeaderFoldedChip(menu: HeaderChipMenu(prInfo: prInfo, onRefreshPR: onRefreshPR, ports: portChips.all, onOpenPort: onOpenPort),
                             theme: theme, iconOnly: chip == .foldedIcon)
        }
    }

    @ViewBuilder private func nameLabel(_ name: HeaderForm.Name) -> some View {
        switch name {
        case .withProject: breadcrumbLabel(showsProject: true).countsBuilds(of: .name(name))
        case .worktree: breadcrumbLabel(showsProject: false).countsBuilds(of: .name(name))
        case .short: shortLabel.countsBuilds(of: .name(name))
        }
    }

    private func withChevron(@ViewBuilder label: () -> some View) -> some View {
        HStack(spacing: 4) {
            label()
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(theme.foreground.opacity(0.55))
        }
    }

    private func historyButton(@ViewBuilder label: () -> some View) -> some View {
        Button {
            showsHistory.toggle()
        } label: {
            withChevron(label: label)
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

/// What the header shows of the names, and which chips stand beside them.
struct HeaderForm: Equatable {
    enum Name { case withProject, worktree, short }
    enum Chip { case pullRequest, ports, foldedPorts, foldedAll, foldedIcon }
    enum Piece: Hashable { case name(Name), chip(Chip) }

    let name: Name
    let chips: [Chip]
    /// Not for a header narrower than 560 points, even where it fits.
    var needsWideHeader = false

    /// Every form, the fullest first. The project name shows only while everything fits whole.
    /// The worktree's icon goes before any chip does, and then its name shortens to about a letter.
    static func all(hasPullRequest: Bool, portCount: Int) -> [HeaderForm] {
        let pullRequest: [Chip] = hasPullRequest ? [.pullRequest] : []
        let whole = pullRequest + (portCount > 0 ? [.ports] : [])
        var chips = [whole]
        if portCount > 1 { chips.append(pullRequest + [.foldedPorts]) }
        if !whole.isEmpty { chips += [[.foldedAll], [.foldedIcon]] }
        func forms(_ name: Name, _ chips: [[Chip]]) -> [HeaderForm] {
            chips.map { .init(name: name, chips: $0, needsWideHeader: name == .withProject || portCount > 1 && $0 == whole) }
        }
        // Only a header too narrow for the smallest window goes without chips.
        return forms(.withProject, [whole]) + forms(.worktree, chips) + forms(.short, chips + (whole.isEmpty ? [] : [[]]))
    }

    static func pieces(of forms: [HeaderForm]) -> [Piece] {
        var seen: Set<Piece> = []
        return forms.flatMap { [.name($0.name)] + $0.chips.map(Piece.chip) }.filter { seen.insert($0).inserted }
    }
}

private struct HeaderPieceKey: LayoutValueKey {
    static let defaultValue: HeaderForm.Piece? = nil
}

/// Lays out the shown form, its first subview, and finds the first form that fits the offered width.
/// It reports that form's index as the width of its second subview. The others are the pieces it
/// measures. A resize measures none again until the form changes.
private struct HeaderFormLayout: Layout {
    let forms: [HeaderForm]
    let shownIndex: Int
    let isNarrow: Bool

    /// The narrowest and the full width of each piece.
    typealias Cache = [HeaderForm.Piece: ClosedRange<CGFloat>]

    func makeCache(subviews: Subviews) -> Cache { [:] }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        measure(subviews, into: &cache)
        let shown = subviews[0].sizeThatFits(proposal), index = fittingIndex(proposal.width, cache)
        guard index != shownIndex else { return shown }
        // The size must not depend on the form shown before, or the header could not get narrower than that one.
        let range = range(of: forms[index], cache)
        return CGSize(width: min(max(proposal.width ?? .infinity, range.lowerBound), range.upperBound), height: shown.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        measure(subviews, into: &cache)
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        subviews[1].place(at: bounds.origin, proposal: ProposedViewSize(width: CGFloat(fittingIndex(proposal.width, cache)), height: 0))
        for subview in subviews.dropFirst(2) { subview.place(at: bounds.origin, proposal: .unspecified) }
    }

    private func measure(_ subviews: Subviews, into cache: inout Cache) {
        guard cache.isEmpty else { return }
        for subview in subviews {
            guard let piece = subview[HeaderPieceKey.self] else { continue }
            #if DEBUG
            HeaderWork.measured.append(piece)
            #endif
            let full = subview.sizeThatFits(.unspecified).width
            // Only the worktree's name shortens.
            let shortens = piece == .name(.worktree) || piece == .name(.short)
            cache[piece] = (shortens ? min(subview.sizeThatFits(.zero).width, full) : full)...full
        }
    }

    private func range(of form: HeaderForm, _ cache: Cache) -> ClosedRange<CGFloat> {
        let name = cache[.name(form.name)] ?? 0...0
        let chips = form.chips.reduce(0) { $0 + 8 + (cache[.chip($1)]?.upperBound ?? 0) }
        return name.lowerBound + chips...name.upperBound + chips
    }

    private func fittingIndex(_ width: CGFloat?, _ cache: Cache) -> Int {
        forms.firstIndex { !(isNarrow && $0.needsWideHeader) && range(of: $0, cache).lowerBound <= width ?? .infinity } ?? forms.count - 1
    }
}

#if DEBUG
/// The names and chips that the header builds and measures, for its tests.
enum HeaderWork {
    nonisolated(unsafe) static var built: [HeaderForm.Piece] = []
    nonisolated(unsafe) static var measured: [HeaderForm.Piece] = []

    /// Made once for each view that SwiftUI builds, since it is that view's state.
    final class Mark: ObservableObject {
        init(_ piece: HeaderForm.Piece) { built.append(piece) }
    }
}

private struct HeaderWorkMark<Content: View>: View {
    @StateObject private var mark: HeaderWork.Mark
    private let content: Content

    init(_ piece: HeaderForm.Piece, content: Content) {
        _mark = StateObject(wrappedValue: HeaderWork.Mark(piece))
        self.content = content
    }

    var body: some View {
        let _ = mark
        content
    }
}
#endif

private extension View {
    func countsBuilds(of piece: HeaderForm.Piece) -> some View {
        #if DEBUG
        HeaderWorkMark(piece, content: self)
        #else
        self
        #endif
    }
}
