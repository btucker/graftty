#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI
import UIKit

/// The regular-width workspace renders device-local tabs, splits, and a drawer.
/// Terminal attachments are retained by RootView across presentation changes.
struct MultiPaneDetailView: View {
    let host: Host
    let worktree: WorktreePanes
    let theme: GhosttyThemeColors
    let focusedPaneId: String?
    let pendingFocusRequests: Int
    let onFocusRequestsConsumed: () -> Void
    let ghosttyCommandContext: MobileGhosttyCommandContext
    let onSelectPane: (String) -> Void
    /// Focuses the pane the workspace settled on, which nobody tapped.
    var onFollowPane: ((String) -> Void)? = nil
    let onBackToWorktrees: () -> Void
    let workspaceStore: MobileWorkspaceStore
    var agentViews = AgentViewStore.shared
    /// Gives the focused pane's terminal the keyboard without selecting the
    /// pane, which would clear its notifications.
    var onFocusTerminal: () -> Void = {}
    var onNewTerminal: () -> Void = {}
    var attentionContext: SidebarWorktreeContext? = nil
    /// IPAD-1.31: each increment toggles the drawer from the iPad toolbar.
    var drawerToggleRequests = 0
    /// IPAD-1.41: each increment toggles the agent sidebar from the iPad toolbar.
    var sidebarToggleRequests = 0
    private var hydratedWorktree: WorktreePanes {
        feed?.hydrated(worktree, on: host.id) ?? worktree
    }
    private var context: SidebarWorktreeContext {
        let row = hydratedWorktree
        if let attentionContext { return attentionContext.replacingWorktree(row) }
        return SidebarWorktreeContext(worktree: row)
    }

    @Environment(\.retainedMobilePanes) private var retainedPanes
    @Environment(\.multiHostFeed) private var feed
    @State private var window = WindowReference()
    @Environment(SidebarStepController.self) private var stepController: SidebarStepController?
    @State private var drawerResize = WorkspaceDrawerResize()
    /// One Chat model per tab, so a draft survives a tab change.
    @State private var ownChatModels = MobileChatTab.makeStore()
    @Environment(\.mobileChatModels) private var sharedChatModels
    private var chatModels: AgentChatModelStore<MobileChatTab> { sharedChatModels ?? ownChatModels }
    @State private var retentionOwner = UUID()
    /// The tree's only keyboard subscription; embedded panes read it from
    /// the environment (IPAD-2.10).
    @State private var keyboardFrame = KeyboardFrameObservation()

    var body: some View {
        HStack(spacing: 0) {
            // One container, so the terminals stay mounted when the notice appears.
            VStack(spacing: 0) {
                if hydratedWorktree.isDeletedOnDisk {
                    MobileDeletedWorktreeNotice(host: host, worktree: hydratedWorktree, theme: theme)
                }
                if !showsOnlyDeletedNotice { stage }
            }
            if showsGallery && !hydratedWorktree.showsCreationProgress && !showsOnlyDeletedNotice {
                MobileAgentGalleryColumn(host: host, worktree: hydratedWorktree, context: context, agents: galleryAgents,
                    onStage: Set(currentWorkspace.gallerySessions.filter(currentWorkspace.isOnStage)), theme: theme,
                    onSelect: stageSession,
                    onNewAgent: onSelectPane,
                    onMove: { source, target, after in mutate { _ = $0.moveTile(source, relativeTo: target, after: after) } })
                    .zIndex(1)
            }
        }
        .mobileAgentLinks(host: host, worktree: hydratedWorktree)
        .environment(\.chatSessionsOnStage, Set(currentWorkspace.gallerySessions.filter { currentWorkspace.isOnStage($0) && showsChat($0) }))
        .background { WindowReader(window: window).accessibilityHidden(true) }
        .onChange(of: agentViews.state) { old, new in moveFocus(from: old, to: new) }
        .onChange(of: focusedChat) { old, _ in
            // Chat may not have had a message field to take the keyboard yet.
            if let old { chatModel(old).wantsKeyboard = false }
        }
        .reportsVisitPrompts(to: agentViews, among: currentWorkspace.sessions.filter(currentWorkspace.isOnStage), key: agentTab) {
            context.needsInput(session: $0)
        }
        .clipped()
        .worktreeDecision(context) { context, hide in
            MobileWorktreeDecision(host: host, context: context, hide: hide, theme: theme)
        }
        .transformEnvironment(\.worktreeContextActions) { actions in
            actions?.departureKey = host.departureKey(worktreePath: worktree.path)
        }
        .task(id: "\(host.id.uuidString)\u{0}\(worktree.path)\u{0}\(worktree.sidebar?.detailRevision ?? "")\u{0}\(feed?.isLive(host.id) == true)") {
            guard feed?.isLive(host.id) == true else { return }
            await feed?.ensureDetailLoaded(for: worktree, on: host)
        }
    }

    private var galleryAgents: [MobileGalleryAgent] {
        MobileGalleryAgent.agents(in: hydratedWorktree, context: context, order: currentWorkspace.gallerySessions)
            .filter { currentWorkspace.sessions.contains($0.id) }
    }
    private var showsGallery: Bool { currentWorkspace.showsGallery(agentCount: galleryAgents.count) }

    private func stageSession(_ session: String) {
        workspaceStore.stage(session, hostID: host.id, worktree: worktree)
        onSelectPane(session)
    }

    /// A shell has no tile, so one a stage change hides goes back to the drawer (LAYOUT-2.255).
    private func returnHiddenShells(_ layout: inout WorkspaceLayout<String>) {
        let agents = Set(worktree.agents?.compactMap(\.presentationSessionName) ?? [])
        layout.returnHiddenShellsToDrawer(isAgent: agents.contains)
    }

    private var stage: some View {
        GeometryReader { geometry in
            if hydratedWorktree.showsCreationProgress {
                MobileCreationDetailView(host: host, worktree: hydratedWorktree, theme: theme)
                    .worktreeHeaderWatermarkOverflow()
            } else if worktree.layout != nil || currentWorkspace.root != nil {
                VStack(spacing: 0) {
                    if let visible = currentWorkspace.visiblePaneLayout(in: worktree.layout, retainedAgents: worktree.agents ?? []) {
                        render(visible, at: .root)
                            .worktreeHeaderWatermarkOverflowAroundControls()
                    } else if !currentWorkspace.drawerFillsStage {
                        emptyWorkspace
                    }
                    if currentWorkspace.drawerVisible, !currentWorkspace.drawerFillsStage { drawerResizeHandle(available: geometry.size.height) }
                    // IPAD-1.31: the toolbar toggles the drawer; no bar while it's closed.
                    if currentWorkspace.drawerVisible { terminalDrawerHeader }
                    if currentWorkspace.drawerVisible, let session = currentWorkspace.selectedTerminal,
                       let leaf = worktree.layout?.leaves.first(where: { $0.sessionName == session }) {
                        render(.leaf(sessionName: session, title: leaf.title, attentionText: leaf.attentionText,
                            isBusy: leaf.isBusy, attentionSource: leaf.attentionSource, attentionTimestamp: leaf.attentionTimestamp), at: .root)
                            .frame(height: currentWorkspace.drawerFillsStage ? nil : drawerResize.previewHeight ?? MobileWorkspaceStore.drawerHeight(currentWorkspace.drawerHeight, available: geometry.size.height))
                            .worktreeHeaderWatermarkOverflow()
                    } else if currentWorkspace.drawerVisible {
                        Button("New terminal") { onNewTerminal() }
                            .frame(maxWidth: .infinity)
                            .frame(height: drawerResize.previewHeight ?? MobileWorkspaceStore.drawerHeight(currentWorkspace.drawerHeight, available: geometry.size.height))
                    }
                }
            } else {
                emptyWorkspace
            }
        }
        .onAppear { reconcileWorkspace(revealFocused: true) }
        .onDisappear {
            if let focusedChat { chatModel(focusedChat).wantsKeyboard = false }
            drawerResize = WorkspaceDrawerResize()
            retainedPanes?.retainWorkspace([], owner: retentionOwner)
        }
        .onChange(of: worktree) { _, _ in reconcileWorkspace(revealFocused: false) }
        .onChange(of: drawerToggleRequests) { _, _ in toggleDrawer() }
        .onChange(of: currentWorkspace.drawerVisible) { _, visible in
            if !visible { drawerResize = WorkspaceDrawerResize() }
        }
        .onChange(of: sidebarToggleRequests) { _, _ in mutate { $0.toggleGallery(agentCount: galleryAgents.count) } }
        .onChange(of: focusedPaneId) { _, selected in
            if let selected { mutate { $0.select(selected) } }
        }
        .environment(\.multiPaneKeyboardFrame, keyboardFrame)
        .padding(.bottom, keyboardFrame.bottomInset)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onKeyboardBottomInsetChange { inset in
            keyboardFrame = KeyboardFrameObservation(bottomInset: inset, sequence: keyboardFrame.sequence &+ 1)
        }
        .animation(.easeInOut(duration: 0.25), value: keyboardFrame.bottomInset)
    }

    private var showsOnlyDeletedNotice: Bool {
        hydratedWorktree.isDeletedOnDisk && !hydratedWorktree.keepsContentAfterDeletion
    }

    private var emptyWorkspace: some View {
        ContentUnavailableView {
            Label("No active agents", systemImage: "terminal")
        } actions: {
            if !hydratedWorktree.isDeletedOnDisk {
                MobileNewAgentMenu(host: host, worktree: worktree.path, onSelect: onSelectPane)
            }
        }
        .worktreeHeaderWatermarkOverflow()
    }

    private func render(
        _ node: PaneLayoutNode,
        at path: IPadPaneTreePath
    ) -> AnyView {
        switch node {
        case let .leaf(sessionName, title, _, _, _, _):
            let isFocused = Self.isFocused(
                sessionName: sessionName,
                focusedPaneId: focusedPaneId
            )
            let isUnfocused = Self.isUnfocused(
                sessionName: sessionName,
                focusedPaneId: focusedPaneId
            )
            return AnyView(
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        if let agent = hydratedWorktree.agents?.first(where: { $0.presentationSessionName == sessionName && $0.isCompleted }) {
                            if let group = currentWorkspace.group(containing: sessionName) {
                                stagePaneHeader(group)
                                if group.id == inputRequestGroupID { inputRequestBanner }
                            }
                            MobileAgentConversationView(host: host, worktreePath: worktree.path, agent: agent,
                                                        openTerminal: openTerminal, onSelect: onSelectPane)
                                .onTapGesture { onSelectPane(sessionName) }
                                .clipped()
                        } else {
                        MultiPaneLeafView(
                            host: host,
                            worktreePath: worktree.path,
                            sessionName: sessionName,
                            title: title.isEmpty ? sessionName : title,
                            theme: theme,
                            isFocused: isFocused,
                            isUnfocused: isUnfocused,
                            pendingFocusRequests: isFocused ? pendingFocusRequests : 0,
                            onFocusRequestsConsumed: onFocusRequestsConsumed,
                            ghosttyCommandContext: ghosttyCommandContext,
                            onSelect: {
                                // Returning to this pane gives up a row waiting to open.
                                stepController?.cancelHighlight()
                                guard focusedPaneId != sessionName else { return }
                                onSelectPane(sessionName)
                            },
                            onBackToWorktrees: onBackToWorktrees,
                            retainedPanes: retainedPanes,
                            paneHeader: currentWorkspace.group(containing: sessionName).flatMap { group in
                                currentWorkspace.groups.count > 1 ? AnyView(stagePaneHeader(group)) : nil
                            },
                            paneBanner: currentWorkspace.group(containing: sessionName)?.id == inputRequestGroupID
                                ? AnyView(inputRequestBanner) : nil,
                            chatAgent: showsChat(sessionName) ? worktree.chatAgent(session: sessionName) : nil,
                            chatModel: showsChat(sessionName) ? chatModel(sessionName) : nil,
                            onShowTerminal: { showTerminal(sessionName, reason: $0) },
                            terminalVisit: terminalVisitStrip(sessionName),
                            onUserInput: {
                                if currentWorkspace.isOnStage(sessionName) { agentViews.typed(in: agentTab(sessionName)) }
                            }
                        )
                        .id(sessionName)
                        }
                    }
                    .modifier(WorkspaceStageDropTarget { session, edge in
                        guard currentWorkspace.sessions.contains(session),
                              let group = currentWorkspace.group(containing: sessionName) else { return }
                        if let edge { mutate { $0.split(session, beside: group.id, edge: edge) } }
                        else { mutate { $0.move(session, to: group.id); returnHiddenShells(&$0) } }
                        onSelectPane(session)
                    })
                }
            )

        case let .split(direction, ratio, first, second):
            return AnyView(
                MultiPaneSplitNode(
                    direction: direction,
                    sourceRatio: ratio,
                    first: render(first, at: path.appending(.first)),
                    second: render(second, at: path.appending(.second)),
                    onRatioChange: { ratio in
                        workspaceStore.resize(hostID: host.id, worktree: worktree,
                            path: path, ratio: ratio)
                    }
                )
                .id(path)
            )
        }
    }

    /// LAYOUT-2.196: a live question shows at the top of the focused stage
    /// pane, whichever agent asks, with a way to put the asking agent on stage.
    private var inputRequestGroupID: UUID? {
        guard context.question != nil else { return nil }
        return focusedPaneId.flatMap { currentWorkspace.group(containing: $0)?.id } ?? currentWorkspace.focusedGroupID
    }

    private var inputRequestBanner: some View {
        WorkspaceInputRequest(context: context, selectedSession: focusedPaneId, onSelect: stageSession)
            .anchorPreference(key: RowsAboveWatermark.self, value: .bounds) { [$0] }
    }

    private var currentWorkspace: WorkspaceLayout<String> { workspaceStore.layout(hostID: host.id, worktree: worktree) }
    private func mutate(_ action: (inout WorkspaceLayout<String>) -> Void) {
        workspaceStore.update(hostID: host.id, worktree: worktree, action)
    }
    private func reconcileWorkspace(revealFocused: Bool) {
        let previous = Set(currentWorkspace.sessions)
        let live = Set(worktree.layout?.leaves.map(\.sessionName) ?? [])
        // A row without a layout has no session list yet. Its drafts stay.
        if worktree.layout != nil {
            chatModels.prune { tab in
                tab.hostID != host.id || tab.worktreePath != worktree.path || live.contains(tab.sessionName)
            }
        }
        retainedPanes?.retainWorkspace(Set(live.map { .init(hostID: host.id, sessionName: $0) }), owner: retentionOwner)
        workspaceStore.synchronize(hostID: host.id, worktree: worktree, focused: focusedPaneId, revealFocused: revealFocused)
        if let selected = currentWorkspace.focusedSession, selected != focusedPaneId,
           worktree.agents?.contains(where: { $0.presentationSessionName == selected && $0.isCompleted }) == true {
            (onFollowPane ?? onSelectPane)(selected)
        }
        for session in previous.subtracting(live) {
            retainedPanes?.remove(.init(hostID: host.id, sessionName: session))
        }
    }
    private func selectSession(_ session: String) {
        mutate { $0.select(session) }
        onSelectPane(session)
    }
    private func sessionTitle(_ session: String) -> String {
        worktree.workspaceSessionTitle(session)
    }
    private func showsChat(_ session: String) -> Bool {
        worktree.showsChat(agentTab(session), views: agentViews.state, in: currentWorkspace)
    }
    /// The agent that has focus, while it shows Chat.
    private var focusedChat: String? { focusedPaneId.flatMap { showsChat($0) ? $0 : nil } }
    private func agentTab(_ session: String) -> AgentTabKey {
        AgentTabKey(hostID: host.id, worktreePath: worktree.path, session: session)
    }
    private func showTerminal(_ session: String, reason: AgentTerminalVisit.Reason) {
        agentViews.visit(agentTab(session), reason: reason, needsInput: context.needsInput(session: session))
        if focusedPaneId != session { stageSession(session) }
    }
    private func terminalVisitStrip(_ session: String) -> AnyView? {
        guard let visit = agentViews.state.shownVisit(agentTab(session),
                                                      chatAvailable: worktree.offersChat(session, in: currentWorkspace)) else { return nil }
        return AnyView(AgentTerminalVisitStrip(visit: visit, theme: theme) { agentViews.endVisit(agentTab(session)) }
            .anchorPreference(key: RowsAboveWatermark.self, value: .bounds) { [$0] })
    }
    /// The keyboard follows the focused agent into its new view. It stays put
    /// for a change elsewhere, and while the drawer has it. Every window hears
    /// of the change, but only the active one may take the keyboard.
    private func moveFocus(from old: AgentViewState, to new: AgentViewState) {
        guard let session = focusedPaneId, currentWorkspace.isOnStage(session) else { return }
        let showsChat = worktree.showsChat(agentTab(session), views: new, in: currentWorkspace)
        guard worktree.showsChat(agentTab(session), views: old, in: currentWorkspace) != showsChat else { return }
        if showsChat {
            // A request left over from the hidden terminal would take the keyboard back later.
            onFocusRequestsConsumed()
            if window.isActive { chatModel(session).wantsKeyboard = true }
        } else if window.isActive {
            onFocusTerminal()
        }
    }
    private func chatModel(_ session: String) -> AgentChatModel {
        chatModels.model(for: .init(hostID: host.id, worktreePath: worktree.path, sessionName: session))
    }

    /// A stage pane's slim header: in a split stage it names the pane and lets
    /// it leave the stage without closing its agent.
    @ViewBuilder private func stagePaneHeader(_ group: WorkspaceLayout<String>.Group) -> some View {
        if currentWorkspace.groups.count > 1 {
            HStack(spacing: 6) {
                AgentStatusDot(dot: galleryAgents.first { $0.id == group.selected }?.status.dot)
                Text(sessionTitle(group.selected)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button {
                    mutate { _ = $0.removePane(group.id); returnHiddenShells(&$0) }
                    if let next = currentWorkspace.focusedSession { onSelectPane(next) }
                } label: { Image(systemName: "xmark").frame(width: 44, height: 36) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove from stage")
            }
            .font(.footnote)
            .foregroundStyle(theme.foreground.opacity(focusedPaneId == group.selected ? 0.9 : 0.6))
            .padding(.leading, 12).frame(minHeight: 36)
            .background { theme.background.worktreeHeaderWash() }
            .overlay(alignment: .bottom) { theme.foreground.opacity(0.08).frame(height: 1) }
        }
    }
    private var terminalDrawerHeader: some View {
        HStack {
            // IPAD-1.31: a labeled drawer bar instead of a lone corner icon.
            Button(action: toggleDrawer) {
                HStack(spacing: 6) {
                    Label(currentWorkspace.terminals.isEmpty ? "Terminal" : "Terminal · \(currentWorkspace.terminals.count)",
                          systemImage: TerminalDrawerIcon.symbol)
                    Image(systemName: currentWorkspace.drawerVisible ? "chevron.down" : "chevron.up").font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.foreground.opacity(0.5))
                }
            }
            .accessibilityIdentifier("workspace.drawer.close")
            if currentWorkspace.drawerVisible {
                WorkspaceTabStrip(selected: currentWorkspace.selectedTerminal) {
                    HStack(spacing: 4) {
                        ForEach(currentWorkspace.terminals, id: \.self) { session in
                            Button { selectSession(session) } label: {
                                Text(sessionTitle(session)).workspaceTabLabel().padding(.horizontal, 8).frame(minHeight: 44)
                                    .workspaceTabUnderline(selected: currentWorkspace.selectedTerminal == session, color: theme.foreground)
                            }.id(session).draggable(WorkspaceTabDrag(session))
                                .contextMenu {
                                    ForEach(currentWorkspace.groups) { group in
                                        Menu("Split beside \(sessionTitle(group.selected))") {
                                            ForEach(WorkspaceLayout<String>.Edge.allCases, id: \.rawValue) { edge in
                                                Button(edge.rawValue.capitalized) {
                                                    mutate { $0.split(session, beside: group.id, edge: edge) }; selectSession(session)
                                                }
                                            }
                                        }
                                    }
                                }
                        }
                    }
                }
            }
            Spacer()
            Button {
                onNewTerminal()
            } label: { Image(systemName: "plus").frame(width: 44, height: 44) }.accessibilityLabel("New terminal")
        }.buttonStyle(.plain).font(.callout).padding(.leading, 14).padding(.trailing, 4).frame(minHeight: 44)
            .foregroundStyle(theme.foreground).background(theme.background)
            .overlay(alignment: .top) { theme.foreground.opacity(0.08).frame(height: 1) }
            .terminalDrawerHitArea(onToggle: toggleDrawer)
    }

    private func openTerminal() {
        if !currentWorkspace.drawerVisible { toggleDrawer() }
        else if let session = currentWorkspace.selectedTerminal { onSelectPane(session) }
        else { onNewTerminal() }
    }

    private func toggleDrawer() {
        if currentWorkspace.drawerVisible {
            let previous = currentWorkspace.lastAgent
            mutate { _ = $0.hideDrawer() }
            if let previous { onSelectPane(previous) }
        } else {
            var needsTerminal = false
            mutate { needsTerminal = $0.openDrawer() }
            if needsTerminal { onNewTerminal() }
            else if let session = currentWorkspace.selectedTerminal { onSelectPane(session) }
        }
    }

    private func drawerResizeHandle(available: Double) -> some View {
        Rectangle().fill(theme.foreground.opacity(0.12)).frame(height: 8)
            .contentShape(Rectangle())
            .gesture(DragGesture(coordinateSpace: .global).onChanged { value in
                drawerResize.update(translation: value.translation.height, savedHeight: currentWorkspace.drawerHeight, available: available)
            }.onEnded { value in
                drawerResize.update(translation: value.translation.height, savedHeight: currentWorkspace.drawerHeight, available: available)
                if let height = drawerResize.end() { mutate { $0.drawerHeight = height } }
            })
            .accessibilityLabel("Terminal drawer height")
            .accessibilityAdjustableAction { direction in
                mutate { $0.drawerHeight = MobileWorkspaceStore.drawerHeight(
                    MobileWorkspaceStore.drawerHeight($0.drawerHeight, available: available)
                        + (direction == .increment ? 40 : -40), available: available) }
            }
    }

    static func liveSessionNames(in layout: PaneLayoutNode?) -> [String] {
        layout?.leaves.map(\.sessionName) ?? []
    }

    static func isFocused(
        sessionName: String,
        focusedPaneId: String?
    ) -> Bool {
        sessionName == focusedPaneId
    }

    static func isUnfocused(
        sessionName: String,
        focusedPaneId: String?
    ) -> Bool {
        focusedPaneId != nil && sessionName != focusedPaneId
    }
}

private struct MultiPaneSplitNode: View {
    let direction: PaneLayoutNode.SplitAxis
    let sourceRatio: Double
    let first: AnyView
    let second: AnyView
    let onRatioChange: (Double) -> Void

    @State private var displayedRatio: Double

    init(
        direction: PaneLayoutNode.SplitAxis,
        sourceRatio: Double,
        first: AnyView,
        second: AnyView,
        onRatioChange: @escaping (Double) -> Void
    ) {
        self.direction = direction
        self.sourceRatio = sourceRatio
        self.first = first
        self.second = second
        self.onRatioChange = onRatioChange
        self._displayedRatio = State(
            initialValue: sourceRatio
        )
    }

    var body: some View {
        ProportionalSplitView(
            direction: direction,
            ratio: $displayedRatio,
            first: first,
            second: second,
            onDragEnd: onRatioChange
        )
        .onChange(of: sourceRatio) { _, newRatio in
            displayedRatio = newRatio
        }
    }
}

private struct MultiPaneLeafView: View {
    let host: Host
    let worktreePath: String
    let sessionName: String
    let title: String
    let theme: GhosttyThemeColors
    let isFocused: Bool
    let isUnfocused: Bool
    let pendingFocusRequests: Int
    let onFocusRequestsConsumed: () -> Void
    let ghosttyCommandContext: MobileGhosttyCommandContext
    let onSelect: () -> Void
    let onBackToWorktrees: () -> Void
    let retainedPanes: RetainedPaneClientPool<RetainedMobilePane>?
    var paneHeader: AnyView? = nil
    var paneBanner: AnyView? = nil
    var chatAgent: AgentSessionInfo? = nil
    var chatModel: AgentChatModel? = nil
    var onShowTerminal: (AgentTerminalVisit.Reason) -> Void = { _ in }
    var terminalVisit: AnyView? = nil
    var onUserInput: () -> Void = {}

    @State private var unusedNavigationPath = NavigationPath()

    var body: some View {
        SingleSessionView(
            step: SessionStep(
                host: host,
                worktreePath: worktreePath,
                sessionName: sessionName,
                title: title
            ),
            navigationPath: $unusedNavigationPath,
            isFullScreen: false,
            externalPendingFocusRequests: pendingFocusRequests,
            onExternalFocusRequestsConsumed: onFocusRequestsConsumed,
            ghosttyCommandContext: ghosttyCommandContext,
            isPaneFocused: isFocused,
            isEmbeddedPane: true,
            embeddedPaneHeader: paneHeader,
            embeddedPaneBanner: paneBanner,
            embeddedChatAgent: chatAgent,
            onEmbeddedShowTerminal: onShowTerminal,
            embeddedTerminalVisit: terminalVisit,
            onUserInput: onUserInput,
            embeddedChatModel: chatModel,
            onPaneInteraction: onSelect,
            onBackToWorktrees: onBackToWorktrees,
            retainedPanes: retainedPanes
        )
        .paneFocusDimming(
            fill: theme.unfocusedSplitFill,
            style: PaneFocusDimmingStyle(
                isUnfocused: isUnfocused,
                contentOpacity: theme.unfocusedSplitOpacity
            )
        )
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

private struct RowsAboveWatermark: PreferenceKey {
    static let defaultValue: [Anchor<CGRect>] = []
    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) { value += nextValue() }
}

private extension View {
    func worktreeHeaderWatermarkOverflowAroundControls() -> some View {
        overlayPreferenceValue(RowsAboveWatermark.self) { rows in
            GeometryReader { geometry in
                Color.clear
                    .worktreeHeaderWatermarkOverflow()
                    .mask {
                        Path { path in
                            path.addRect(CGRect(origin: .zero, size: geometry.size))
                            for row in rows { path.addRect(geometry[row]) }
                        }
                        .fill(style: FillStyle(eoFill: true))
                    }
            }
            .allowsHitTesting(false)
        }
    }
}
#endif
