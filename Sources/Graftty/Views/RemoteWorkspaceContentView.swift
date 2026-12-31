import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI

/// Remote layout is saved on the viewing Mac. Host session ownership is unchanged.
struct RemoteWorkspaceContentView: View {
    @ObservedObject var viewer: RemoteWorktreeViewerController
    @ObservedObject var terminalManager: TerminalManager
    let worktree: WorktreePanes
    let identity: RemoteMacIdentity
    var agentViews = AgentViewStore.shared
    let focused: PaneSlotID?
    let onFocus: (PaneSlotID?) -> Void
    let onPaneCommandTargetChange: (PaneSlotID?) -> Void
    /// Reports how to close the tab in front, or nil while no tab is shown.
    var onTabCloseChange: ((@MainActor () -> Void)?) -> Void = { _ in }
    /// Reports the tabs on stage, so the window can end visits to the others.
    var onStageChange: (Set<AgentTabKey>) -> Void = { _ in }
    var agentScrollbackMaps: [PaneSlotID: AgentScrollbackMap] = [:]
    var attentionContext: SidebarWorktreeContext?
    /// A card's request answers and dismisses through these.
    var contextActions: WorktreeContextActions? = nil
    /// Reads this worktree's previews from its host.
    var previewRequest: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)? = nil
    /// The header's sidebar button shows or hides the whole column (LAYOUT-2.266).
    var showsSidebar = true
    var requestedAgent: String? = nil
    var consumeAgentRequest: () -> Void = {}
    var loadModels: AgentModelPicker.Loader = { _ in [] }
    var launchAgent: @MainActor (String?, String?, UUID) async throws -> String = { _, _, _ in
        throw AgentLaunchError("The host connection is unavailable.")
    }
    var conversationRequest: @MainActor (String, AgentConversationAction) async throws -> WorktreeManagementResponse = { _, _ in
        .error(code: "unavailable", message: "The host connection is unavailable.", forceAllowed: false, shortStatus: nil)
    }
    var openAgentLink: (URL, String) -> Void = { _, _ in AgentLinkAlert.show(AgentLink.Failure.unavailable) }
    /// Chat for one of this worktree's agents, through the host connection.
    var chatConnection: @MainActor (String) -> AgentChatConnection? = { _ in nil }
    @State private var ownChatModels = WorkspaceChatTab.makeStore()
    @Environment(\.workspaceChatModels) private var sharedChatModels
    private var chatModels: AgentChatModelStore<WorkspaceChatTab> { sharedChatModels ?? ownChatModels }
    private func chatModel(_ agent: AgentSessionInfo) -> AgentChatModel {
        chatModels.model(for: .init(host: identity, worktreePath: worktree.path, agentID: agent.id))
    }
    @State private var zoomed: PaneSlotID?
    @State private var workspace: WorkspaceLayout<String>?
    @State private var drawerResize = WorkspaceDrawerResize()
    @State private var commands = AgentSidebarCommands()
    @State private var pendingAgentSession: String?

    private var worktreeKey: RemoteWorktreeViewerController.WorktreeKey {
        .init(identity: identity, worktreePath: worktree.path)
    }

    private var layout: WorkspaceLayout<String> { workspace ?? .initial(for: worktree) }
    private var paneCommandTarget: PaneSlotID? {
        guard let session = layout.focusedSession, !showsNonTerminalContent(session) else { return nil }
        return slot(session)
    }
    private struct ShownTab: Equatable {
        let session: String
        let isEnded: Bool
    }
    /// The tab that Close Pane closes. A shell in the hidden drawer can keep the focus, but isn't shown.
    private var shownTab: ShownTab? {
        guard let session = layout.focusedSession ?? layout.lastAgent ?? layout.selectedTerminal,
              layout.isShown(session) else { return nil }
        return ShownTab(session: session, isEnded: agent(session)?.isCompleted == true)
    }
    /// Matches Close Pane on a local tab: an ended agent leaves this layout, and a live one ends.
    private func close(_ tab: ShownTab) {
        if tab.isEnded { dismiss(tab.session) } else { viewer.closePane(tab.session, in: worktreeKey) }
    }
    private func dismiss(_ session: String) {
        workspace?.remove(session)
        if let next = layout.focusedSession { select(next) } else { terminalManager.clearFocus() }
    }
    private func slot(_ session: String) -> PaneSlotID? {
        viewer.existingTerminalID(identity: identity, worktreePath: worktree.path, sessionName: session)
            ?? worktree.agents?.first(where: { $0.presentationSessionName == session })?.retainedSlotID
                .flatMap(UUID.init(uuidString:)).map { PaneSlotID(id: $0) }
    }
    private func title(_ session: String) -> String {
        worktree.workspaceSessionTitle(session)
    }
    /// The agent whose conversation the host can show in Chat for this tab.
    private func chatAgent(_ session: String) -> AgentSessionInfo? {
        worktree.chatAgent(session: session)
    }
    private func agentTab(_ session: String) -> AgentTabKey {
        identity.agentTab(worktreePath: worktree.path, session: session)
    }
    /// The drawer shows only terminals, so an agent started in one of its shells stays there.
    private func offersChat(_ session: String) -> Bool {
        chatAgent(session) != nil && !layout.terminals.contains(session)
    }
    private func showsChat(_ session: String) -> Bool {
        agentViews.state.showsChat(agentTab(session), chatAvailable: offersChat(session))
    }
    private func isCompleted(_ session: String) -> Bool {
        worktree.agents?.contains(where: { $0.presentationSessionName == session && $0.isCompleted }) == true
    }
    private func showsNonTerminalContent(_ session: String) -> Bool { showsChat(session) || isCompleted(session) }
    /// AGENT-6.187: only this device's mode changes. Nothing is sent to the host.
    private func setView(_ session: String, chat: Bool) {
        agentViews.setMode(chat ? .chat : .terminal, focusedAgentHasChat: offersChat(session))
        stage(session, clicked: false)  // LAYOUT-2.278
    }
    /// Shows this agent's terminal while the others stay in Chat.
    private func showTerminal(_ session: String, reason: AgentTerminalVisit.Reason) {
        agentViews.visit(agentTab(session), reason: reason)
        // The prompt may be answered before the next render reports it.
        agentViews.needsInput(context.needsInput(session: session), in: agentTab(session))
        stage(session, clicked: false)
    }
    /// Whether each agent whose terminal is being visited waits for input.
    private var visitorsNeedingInput: [AgentTabKey: Bool] {
        let visits = agentViews.state.visits
        guard !visits.isEmpty else { return [:] }
        return Dictionary(uniqueKeysWithValues: layout.groups.map(\.selected)
            .filter { visits[agentTab($0)] != nil }.map { (agentTab($0), context.needsInput(session: $0)) })
    }
    private var tabsOnStage: Set<AgentTabKey> { Set(canvasSessions.filter(layout.isOnStage).map(agentTab)) }
    /// The keyboard follows the focused agent into its new view. It stays put
    /// for a change elsewhere, and while the drawer has it.
    private func moveFocus(from old: AgentViewState, to new: AgentViewState) {
        publishVisibility()
        guard viewer.isSelected(worktreeKey), let session = layout.focusedSession, layout.isOnStage(session),
              !isCompleted(session) else { return }
        let tab = agentTab(session), offers = offersChat(session)
        if old.showsChat(tab, chatAvailable: offers) != new.showsChat(tab, chatAvailable: offers) {
            focusContent(session, clicked: false)
        }
    }
    private func chatContent(_ session: String) -> AnyView? {
        guard showsChat(session), let agent = chatAgent(session), let connection = chatConnection(agent.id) else { return nil }
        return AnyView(AgentChatView(model: chatModel(agent), tabID: "\(agent.id)/\(agent.assignmentID ?? "")", agentName: agent.name,
                                     connection: connection, theme: terminalManager.theme.core,
                                     worktreePath: worktree.path, isPaneFocused: layout.focusedSession == session,
                                     attentionContext: attentionContext, session: session,
                                     showTerminal: { showTerminal(session, reason: $0) })
            .agentLinks { openAgentLink($0, session) })
    }
    /// `clicked` is false when only the agent's view changed: that moves the
    /// keyboard, but does not count as looking at the pane.
    private func select(_ session: String, clicked: Bool = true) {
        guard viewer.isSelected(worktreeKey) else { return }
        zoomed = nil
        workspace?.select(session)
        publishVisibility()
        focusContent(session, clicked: clicked)
    }
    private func focusContent(_ session: String, clicked: Bool) {
        if showsNonTerminalContent(session) {
            if clicked { viewer.focusWorkspaceContent(session, for: worktreeKey) }
            else { viewer.moveKeyboard(to: session, for: worktreeKey, terminal: nil) }
            onFocus(nil)
        } else if let id = slot(session) {
            if clicked { onFocus(id) }
            else { viewer.moveKeyboard(to: session, for: worktreeKey, terminal: id) }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            stage
            WorkspaceRightColumn(showsGallery: showsGallery) { commands.reportingErrors(gallery) }
        }
        .worktreeQuestionPreview(attentionContext, previewPath: identity.previewKey(worktree.path), actions: contextActions,
                                 request: previewRequest,
                                 resolveInlineWorktree: { [weak terminalManager] in terminalManager?.worktreePath(for: $0) })
        .environment(\.worktreeContextActions, contextActions)
        .environment(\.chatSessionsOnStage, canvasSessions.filter { layout.isOnStage($0) && showsChat($0) })
        .focusedSceneValue(\.terminalDrawerToggle, .init(isShown: layout.drawerVisible, toggle: toggleDrawer))
        .onAppear {
            workspace = viewer.workspaceLayout(identity: identity, worktree: worktree)
            reconcile()
            revealFocused()
            showRequestedAgent()
            publishVisibility()
            viewer.setWorkspaceCommandHandler(for: worktreeKey, handleCommand)
        }
        .onDisappear {
            drawerResize = WorkspaceDrawerResize()
            viewer.clearWorkspaceCommandHandler(for: worktreeKey)
            viewer.clearWorkspaceVisibility(identity: identity, worktreePath: worktree.path)
        }
        .onChange(of: pendingAgentSession) { _, _ in showNewAgent() }
        .onChange(of: requestedAgent) { _, _ in showRequestedAgent() }
        .onChange(of: paneCommandTarget, initial: true) { _, pane in
            onPaneCommandTargetChange(pane)
        }
        .onChange(of: shownTab, initial: true) { _, tab in
            onTabCloseChange(tab.map { tab in { close(tab) } })
        }
        .onChange(of: worktree) { _, _ in
            reconcile()
            revealFocused()
            showNewAgent()
            viewer.setWorkspaceCommandHandler(for: worktreeKey, handleCommand)
        }
        .onChange(of: viewer.pendingDrawerSplits) { _, _ in reconcile() }
        .onChange(of: focused) { _, _ in revealFocused() }
        .onChange(of: layout.drawerVisible) { _, visible in
            if !visible { drawerResize = WorkspaceDrawerResize() }
        }
        .onChange(of: workspace) { _, value in
            reconcileZoom()
            publishVisibility()
            if let value { viewer.saveWorkspaceLayout(value, identity: identity, worktreePath: worktree.path) }
        }
        .onChange(of: zoomed) { _, _ in publishVisibility() }
        .onChange(of: agentViews.state, moveFocus)
        .onChange(of: visitorsNeedingInput, initial: true) { _, visitors in
            for (tab, value) in visitors { agentViews.needsInput(value, in: tab) }
        }
        .onChange(of: tabsOnStage, initial: true) { _, tabs in onStageChange(tabs) }
        // Chat can become available, or stop being, without a change of mode.
        .onChange(of: visibleTerminalSessions) { _, _ in publishVisibility() }
    }

    private var context: SidebarWorktreeContext { attentionContext ?? SidebarWorktreeContext(worktree: worktree) }
    private func isAgentSession(_ session: String) -> Bool { agent(session) != nil }
    private func chatSwitch(_ session: String) -> AnyView? {
        guard chatAgent(session) != nil else { return nil }
        return AnyView(AgentCardChatSwitch(showsChat: Binding(get: { showsChat(session) }, set: { setView(session, chat: $0) }),
                                           foreground: terminalManager.theme.foreground))
    }
    private func agent(_ session: String) -> AgentSessionInfo? {
        worktree.agents?.first { $0.presentationSessionName == session }
    }
    private var galleryAgents: [String] { layout.gallerySessions.filter { agent($0) != nil } }
    private var showsGallery: Bool { showsSidebar }

    private var gallery: some View {
        let tiles = galleryAgents.map(tileModel)
        let leadIsShown = tiles.contains { $0.isPrimary && !$0.status.isFinished }
        return WorkspaceGallery(tiles: tiles, theme: terminalManager.theme,
            purpose: context.brief.map {
                AnyView(WorktreePurposeBlock(brief: $0, foreground: terminalManager.theme.foreground,
                                             stats: worktree.stats, prBadge: worktree.prBadge,
                                             showsNowSummary: WorktreePurposeBlock.showsStatus(leadIsShown: leadIsShown),
                                             agents: worktree.agents ?? [],
                                             since: WorktreeDepartureStore.shared.leftAt(WorktreeNavigationTarget.remote(identity, worktree.path).departureKey)))
            },
            notices: WorktreeUnroutedNotices(context: attentionContext, cardSessions: Set(tiles.compactMap(\.session)),
                                             foreground: terminalManager.theme.foreground).map { AnyView($0) },
            onStage: stage,
            onJumpMilestone: { session, milestone in
                stage(session)
                let slot = slot(session)
                MacGalleryJump.revealMilestone(milestone, timeline: slot.flatMap { agentScrollbackMaps[$0] }?.timeline ?? WorktreeTimeline(context)) { [terminalManager] in
                    slot.flatMap(terminalManager.handle(for:))
                }
            },
            onMove: { source, target, after in _ = workspace?.moveTile(source, relativeTo: target, after: after) },
            newAgent: {
                WorkspaceGalleryNewAgent.tile(newAgentMenu(label: AnyView(AgentGalleryEmptyTile(worktreePath: worktree.path, foreground: terminalManager.theme.foreground))))
            },
            tileMenu: { session in tileMenu(session) })
            .environment(\.worktreeContextActions, contextActions)
    }

    private func tileModel(_ session: String) -> WorkspaceGalleryTileModel {
        let info = agent(session)
        let asking = context.needsInput(session: session)
        let completed = info?.isCompleted == true
        let status = info.map { AgentAssignmentStatus(agent: $0, needsInput: asking).label } ?? "Terminal"
        let parent = info?.parentAgentID.flatMap { id in worktree.agents?.first { $0.id == id } }?.presentationSessionName
        let isPrimary = info?.id != nil && info?.id == worktree.primaryAgentID
        let tileStatus = AgentTileStatus(needsInput: asking,
            isBusy: worktree.layout?.leaves.first { $0.sessionName == session }?.isBusy == true,
            isCompleted: completed, isCached: false, question: context.question(session: session),
            result: info?.result, statusLabel: status, finishedAt: info?.finishedAt)
        let scrollback = slot(session).flatMap { agentScrollbackMaps[$0] }
        var model = WorkspaceGalleryTileModel(id: session,
            handle: { [terminalManager, slot = slot(session)] in completed ? nil : slot.flatMap(terminalManager.handle(for:)) },
            title: title(session), agentName: info?.name, provider: info?.provider,
            isPrimary: isPrimary, status: tileStatus,
            isOnStage: layout.isOnStage(session), scrollback: scrollback)
        model.milestones = AgentMilestoneBuilder.build(
            agentID: info?.id, isPrimary: isPrimary, status: tileStatus,
            nowSummary: info?.nowSummary, nowUpdatedAt: info?.nowUpdatedAt,
            briefCompleted: context.brief?.completed,
            agentMilestones: info?.milestones ?? [],
            briefHistory: context.brief?.history ?? [],
            forge: scrollback?.forge ?? worktree.sidebar?.history?.forgeEvents ?? [],
            timeline: scrollback?.timeline ?? WorktreeTimeline(context),
            uncommittedChurn: worktree.stats?.uncommittedCodeChurn
        )
        model.role = info?.role
        model.requestedModel = info?.requestedModel
        model.startedBy = info?.startedBy
        model.parentID = parent.flatMap { galleryAgents.contains($0) ? $0 : nil }
        model.chatSwitch = chatSwitch(session)
        model.request = AgentCardRequest(context: attentionContext, session: session, foreground: terminalManager.theme.foreground).map { AnyView($0) }
        model.session = session
        model.openAgentLink = { openAgentLink($0, session) }
        model.nameKey = info?.id
        model.hostName = info?.suggestedName
        return model
    }

    private func stage(_ session: String) { stage(session, clicked: true) }
    private func stage(_ session: String, clicked: Bool) {
        workspace?.stage(session)
        returnHiddenShells()
        select(session, clicked: clicked)
    }

    /// A shell has no tile, so one a stage change hides goes back to the drawer (LAYOUT-2.255).
    private func returnHiddenShells() {
        workspace?.returnHiddenShellsToDrawer { agent($0) != nil }
    }

    @ViewBuilder private func tileMenu(_ session: String) -> some View {
        if !layout.isOnStage(session), let target = layout.focusedGroupID {
            Button("Put on stage") { stage(session) }
            Button("Show beside the stage") { workspace?.split(session, beside: target, edge: .right); select(session) }
        } else if let group = layout.group(containing: session), layout.groups.count > 1 {
            Button("Remove from stage") { removePane(group.id) }
        }
        if let agent = agent(session) {
            commands.buttons(for: agent.sidebarActions, agentID: agent.id, request: { action in
                try await conversationRequest(agent.id, action)
            }, onRelaunch: { session in
                pendingAgentSession = session
            })
        }
        if agent(session)?.isCompleted == true {
            Button("Dismiss") { dismiss(session) }
        }
    }

    private func removePane(_ id: UUID) {
        _ = workspace?.removePane(id)
        returnHiddenShells()
        if let next = layout.focusedSession { select(next) }
    }

    private var stage: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                if let visible = layout.visiblePaneLayout(in: worktree.layout, retainedAgents: worktree.agents ?? []) {
                    surface(availableNode(visible), headers: true)
                        .worktreeHeaderWatermarkOverflow()
                } else if !layout.drawerFillsStage {
                    VStack(spacing: 12) {
                        Text("No active agents").font(.headline)
                        newAgentMenu().controlSize(.large)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .worktreeHeaderWatermarkOverflow()
                }
                if layout.drawerVisible, !layout.drawerFillsStage {
                    HorizontalResizeDivider(label: "Terminal drawer height", onResize: { translation in
                        drawerResize.update(translation: translation, savedHeight: layout.drawerHeight, available: geometry.size.height)
                    }, onResizeEnd: {
                        if let height = drawerResize.end() { workspace?.drawerHeight = height }
                    })
                }
                HStack {
                    Button(action: toggleDrawer) { Label("Terminal", systemImage: "terminal").labelStyle(.iconOnly) }
                        .help(layout.drawerVisible ? "Hide terminal" : "Show terminal")
                    if layout.drawerVisible {
                        WorkspaceTabStrip(selected: layout.selectedDrawerTab.map(layout.activeTerminal(in:))) {
                            HStack(spacing: 4) {
                                ForEach(layout.drawerTabs.map(layout.activeTerminal(in:)), id: \.self) { session in
                                    Button { select(session) } label: {
                                        Text(title(session)).workspaceTabLabel().padding(.horizontal, 8).frame(height: 30)
                                            .workspaceTabUnderline(selected: layout.selectedTerminal == session, color: terminalManager.theme.foreground)
                                    }.id(session).help(fullTitle(session)).draggable(WorkspaceTabDrag(session))
                                        .contextMenu {
                                            ForEach(layout.groups) { group in
                                                Button("Split beside \(title(group.selected))") { workspace?.split(session, beside: group.id, edge: .right); select(session) }
                                            }
                                        }
                                }
                            }
                        }
                    }
                    Spacer()
                    Button(action: newTerminal) { Image(systemName: "plus") }.help("New terminal")
                }.buttonStyle(.plain).font(.caption).padding(.horizontal, 12).frame(height: 30)
                    .terminalDrawerHitArea(onToggle: toggleDrawer)
                if layout.drawerVisible, let tab = layout.selectedDrawerTab {
                    surface(SplitTree.Node(tab, slot: slot), headers: false)
                        .frame(height: layout.drawerFillsStage ? nil : drawerResize.previewHeight ?? drawerHeight(layout.drawerHeight, available: geometry.size.height))
                        .worktreeHeaderWatermarkOverflow()
                }
            }
        }
    }

    private func newAgentMenu(label: AnyView? = nil) -> some View {
        NewAgentMenu(label: label, installed: worktree.installedAgents, loadModels: loadModels) { provider, model, operationID in
            let session = try await launchAgent(provider, model, operationID)
            try Task.checkCancellation()
            pendingAgentSession = session
        }
    }

    private func showNewAgent() {
        guard viewer.selectedRemoteIdentity == identity, viewer.selectedRemoteWorktreePath == worktree.path else {
            pendingAgentSession = nil
            return
        }
        guard let session = pendingAgentSession,
              worktree.layout?.leaves.contains(where: { $0.sessionName == session }) == true else { return }
        workspace?.addAgent(session, isAgent: isAgentSession)
        select(session)
        pendingAgentSession = nil
    }

    private func showRequestedAgent() {
        guard let requestedAgent, let agent = worktree.agents?.first(where: { $0.id == requestedAgent }),
              let session = agent.presentationSessionName else { return }
        if !layout.sessions.contains(session) { workspace?.addAgent(session, isAgent: isAgentSession) }
        stage(session)
        consumeAgentRequest()
    }

    private func drawerHeight(_ requested: Double, available: Double) -> Double {
        WorkspaceLayout<String>.clampedDrawerHeight(requested, available: available)
    }

    private var canvasZoom: PaneSlotID? {
        guard let zoomed, focused == nil || focused == zoomed,
              layout.groups.contains(where: { slot($0.selected) == zoomed }) else { return nil }
        return zoomed
    }

    private func revealFocused() {
        guard viewer.isSelected(worktreeKey) else { return }
        if zoomed != focused { zoomed = nil }
        if let focused, let session = layout.sessions.first(where: { slot($0) == focused }) { workspace?.select(session) }
        if let selected = layout.focusedSession, showsNonTerminalContent(selected) {
            onFocus(nil)
            zoomed = nil
        }
        reconcileZoom()
    }

    private func reconcileZoom() {
        zoomed = canvasZoom
    }

    /// The stage's sessions on screen: all of them, or the zoomed one.
    private var canvasSessions: Set<String> {
        let canvas = layout.groups.map(\.selected)
        return Set(canvasZoom.flatMap { id in canvas.first { slot($0) == id } }.map { [$0] } ?? canvas)
    }

    private var visibleTerminalSessions: Set<String> {
        var sessions = canvasSessions
        if layout.drawerVisible, let tab = layout.selectedDrawerTab { sessions.formUnion(tab.sessions) }
        return sessions.filter { !showsNonTerminalContent($0) }
    }

    private func publishVisibility() {
        viewer.setWorkspaceVisibleSessions(visibleTerminalSessions, identity: identity, worktreePath: worktree.path)
    }

    private func availableNode(_ node: PaneLayoutNode) -> SplitTree.Node? {
        switch node {
        case .leaf(let session, _, _, _, _, _): return slot(session).map { .leaf($0) }
        case .split(let axis, let ratio, let first, let second):
            let a = availableNode(first), b = availableNode(second)
            if let a, let b { return .split(.init(direction: axis == .vertical ? .vertical : .horizontal, ratio: ratio, left: a, right: b)) }
            return a ?? b
        }
    }

    private func surface(_ root: SplitTree.Node?, headers: Bool) -> some View {
        TerminalContentView(terminalManager: terminalManager,
            splitTree: Binding(get: {
                let tree = SplitTree(root: root)
                return tree.withZoom(headers ? canvasZoom.flatMap { tree.containsLeaf($0) ? $0 : nil } : nil)
            }, set: { tree in
                headers ? updateGeometry(tree) : updateDrawerGeometry(tree)
            }), focusedPaneSlotID: focused, theme: terminalManager.theme,
            onFocusTerminal: { id in
                if let session = layout.sessions.first(where: { slot($0) == id }) { select(session) }
            }, agentScrollbackMaps: agentScrollbackMaps,
            paneHeader: headers ? { id in AnyView(VStack(spacing: 0) { header(id); terminalVisitStrip(id) }) } : nil,
            paneBanner: headers ? { id in
                guard let group = layout.groups.first(where: { slot($0.selected) == id }) else { return nil }
                let asks = attentionContext?.question != nil && group.id == layout.focusedGroupID
                return asks ? AnyView(StagePaneTopControls(
                    banner: AnyView(WorkspaceInputRequest(context: attentionContext, selectedSession: layout.focusedSession, onSelect: stage)))) : nil
            } : nil,
            paneContent: { id in
                if let session = layout.sessions.first(where: { slot($0) == id }), let chat = chatContent(session) {
                    return chat
                }
                guard let agent = worktree.agents?.first(where: { $0.presentationSessionName.flatMap(slot) == id && $0.isCompleted }) else { return nil }
                return AnyView(AgentConversationView(agent: agent,
                    chooseAgent: AnyView(newAgentMenu(label: AnyView(Text("New agent")))), openTerminal: openTerminal) { action in
                    let response = try await conversationRequest(agent.id, action)
                    if case .agentConversation(let detail) = response, detail.agentID == agent.id,
                       let session = detail.restartedSession {
                        pendingAgentSession = session
                        showNewAgent()
                    }
                    return response
                })
            },
            terminalWhy: { id in
                guard let session = layout.sessions.first(where: { slot($0) == id }),
                      let agent = chatAgent(session), let conversation = agent.chatConversationID else { return nil }
                return { text in
                    guard let connection = chatConnection(agent.id) else { return nil }
                    return TerminalWhyRequest(selection: text, agentID: agent.id, assignmentID: agent.assignmentID,
                                              conversationID: conversation,
                                              model: chatModel(agent), connection: connection)
                }
            },
            paneDropTarget: headers ? { id, content in AnyView(dropTarget(id, content: content)) } : nil,
            leadingContentInset: WorkspaceContentView.leadingContentInset)
    }

    private func updateDrawerGeometry(_ tree: SplitTree) {
        workspace?.updateDrawerGeometry(from: tree) { id in layout.terminals.first { slot($0) == id } }
    }

    private func updateGeometry(_ tree: SplitTree) {
        guard let old = workspace?.root, let new = tree.root else { return }
        let slots = Dictionary(uniqueKeysWithValues: layout.groups.compactMap { group in
            slot(group.selected).map { (group.id, $0) }
        })
        if let resized = Self.resizedNode(old, matching: new, slots: slots) { workspace?.root = resized }
    }

    static func resizedNode(_ old: WorkspaceLayout<String>.Node, matching new: SplitTree.Node,
                            slots: [UUID: PaneSlotID]) -> WorkspaceLayout<String>.Node? {
        switch (old, new) {
        case let (.group(group), .leaf(id)):
            return slots[group] == id ? old : nil
        case let (.split(vertical, _, first, second), .split(split)):
            guard vertical == (split.direction == .vertical),
                  let left = resizedNode(first, matching: split.left, slots: slots),
                  let right = resizedNode(second, matching: split.right, slots: slots) else { return nil }
            return .split(vertical: vertical, ratio: split.ratio, first: left, second: right)
        default:
            return nil
        }
    }

    private func handleCommand(_ command: HostManagedPaneCommand, _ source: PaneSlotID) -> Bool {
        let canvas = SplitTree(root: layout.visiblePaneLayout(in: worktree.layout, retainedAgents: worktree.agents ?? []).flatMap(availableNode))
        let drawer = SplitTree(root: layout.drawerVisible ? layout.selectedDrawerTab.flatMap { SplitTree.Node($0, slot: slot) } : nil)
        let navigation = canvas.above(drawer: drawer)
        let inSplitDrawer = drawer.leafCount > 1 && drawer.containsLeaf(source)
        func focus(_ id: PaneSlotID?) {
            guard let id, let session = layout.sessions.first(where: { slot($0) == id }) else { return }
            let preserve = zoomed != nil && terminalManager.splitPreserveZoomOnNavigation
            select(session)
            if preserve, layout.group(containing: session) != nil { zoomed = id }
        }
        switch command {
        case .focus(let direction): focus(navigation.spatialNeighbor(of: source, direction: direction.asSpatial))
        case .focusOrder(let forward):
            let sessions = layout.sessions
            if let index = sessions.firstIndex(where: { slot($0) == source }), !sessions.isEmpty {
                focus(slot(sessions[(index + (forward ? 1 : sessions.count - 1)) % sessions.count]))
            }
        case .toggleZoom: zoomed = canvas.containsLeaf(source) && zoomed != source ? source : nil
        case .equalize where inSplitDrawer: updateDrawerGeometry(drawer.equalizing())
        case .equalize: updateGeometry(canvas.equalizing()); zoomed = nil
        case .resize(let direction, let amount):
            if let tree = try? (inSplitDrawer ? drawer : canvas).resizing(target: source, direction: direction, pixels: amount,
                ancestorBounds: NSApp.keyWindow?.contentView?.bounds ?? CGRect(x: 0, y: 0, width: 1200, height: 800)) {
                if inSplitDrawer { updateDrawerGeometry(tree) } else { updateGeometry(tree); zoomed = nil }
            }
        case .split, .close, .surfaceClosed: return false
        }
        return true
    }

    private func dropTarget(_ id: PaneSlotID, content: AnyView) -> some View {
        content.modifier(WorkspaceStageDropTarget { session, edge in
            guard layout.sessions.contains(session),
                  let group = layout.groups.first(where: { slot($0.selected) == id }) else { return }
            if let edge { workspace?.split(session, beside: group.id, edge: edge) }
            else { workspace?.move(session, to: group.id); returnHiddenShells() }
            select(session)
        })
    }

    @ViewBuilder private func terminalVisitStrip(_ id: PaneSlotID) -> some View {
        if let session = layout.groups.first(where: { slot($0.selected) == id })?.selected,
           let visit = agentViews.state.shownVisit(agentTab(session), chatAvailable: offersChat(session)) {
            AgentTerminalVisitStrip(visit: visit, theme: terminalManager.theme.core) {
                agentViews.endVisit(agentTab(session))
                select(session, clicked: false)
            }
        }
    }

    /// A split stage's slim pane header: names the pane, and removes it from
    /// the stage. A lone pane has none (LAYOUT-2.257).
    @ViewBuilder private func header(_ id: PaneSlotID) -> some View {
        if let group = layout.groups.first(where: { slot($0.selected) == id }), StagePaneChrome.showsHeader(paneCount: layout.groups.count) {
            HStack(spacing: 6) {
                AgentStatusDot(dot: tileModel(group.selected).status.dot)
                Text(title(group.selected)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button { removePane(group.id) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Remove from stage").accessibilityLabel("Remove from stage")
            }
            .font(.system(size: 11.5))
            .foregroundStyle(terminalManager.theme.foreground.opacity(layout.focusedGroupID == group.id ? 0.85 : 0.55))
            .padding(.horizontal, 10).frame(minHeight: 24)
            .background { terminalManager.theme.background.worktreeHeaderWash() }
            .overlay(alignment: .bottom) { terminalManager.theme.foreground.opacity(0.08).frame(height: 1) }
            .preference(key: WorkspaceTabRowHeightKey.self, value: 24)
        }
    }
    private func openTerminal() {
        if !layout.drawerVisible { toggleDrawer() }
        else if let session = layout.selectedTerminal { select(session) }
        else { newTerminal() }
    }

    private func fullTitle(_ session: String) -> String {
        let title = worktree.layout?.leaves.first { $0.sessionName == session }?.title ?? ""
        return title.isEmpty ? self.title(session) : title
    }

    private func toggleDrawer() {
        var next = layout
        if next.drawerVisible {
            let previous = next.hideDrawer()
            workspace = next
            if let previous { select(previous) }
        } else {
            let needsTerminal = next.openDrawer()
            workspace = next
            if needsTerminal { newTerminal() }
            else if let selected = next.selectedTerminal { select(selected) }
        }
    }

    private func newTerminal() {
        viewer.createDrawerTerminal()
    }

    private func reconcile() {
        workspace?.reconcile(with: worktree, preservingSelection: true)
        if let current = workspace { workspace = viewer.applyingDrawerSplits(to: current, for: worktreeKey) }
        // A row without details has no agent list yet. Its drafts stay.
        if let agents = worktree.agents.map({ Set($0.map(\.id)) }) {
            chatModels.prune { $0.host != identity || $0.worktreePath != worktree.path || agents.contains($0.agentID) }
        }
        reconcileZoom()
        if viewer.isSelected(worktreeKey), let selected = layout.focusedSession, showsNonTerminalContent(selected) { onFocus(nil) }
    }
}
