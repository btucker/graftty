import SwiftUI
import UniformTypeIdentifiers
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI

private struct AgentWorkspaceRequestKey: EnvironmentKey {
    static let defaultValue: (@MainActor (AgentControlRequest) async -> ResponseMessage)? = nil
}
extension EnvironmentValues {
    var agentWorkspaceRequest: (@MainActor (AgentControlRequest) async -> ResponseMessage)? {
        get { self[AgentWorkspaceRequestKey.self] }
        set { self[AgentWorkspaceRequestKey.self] = newValue }
    }
}

private struct AgentChatServiceKey: EnvironmentKey {
    static let defaultValue: AgentChatService? = nil
}
extension EnvironmentValues {
    /// Chat for agent tabs hosted on this Mac.
    var agentChatService: AgentChatService? {
        get { self[AgentChatServiceKey.self] }
        set { self[AgentChatServiceKey.self] = newValue }
    }
}

typealias LocalAgentConversation = @MainActor (String, String, AgentConversationAction) async -> WorktreeManagementResponse
private struct LocalAgentConversationKey: EnvironmentKey {
    static let defaultValue: LocalAgentConversation? = nil
}
extension EnvironmentValues {
    var localAgentConversation: LocalAgentConversation? {
        get { self[LocalAgentConversationKey.self] }
        set { self[LocalAgentConversationKey.self] = newValue }
    }
}

private struct LocalAttentionAnswerKey: EnvironmentKey {
    static let defaultValue: (@MainActor (AttentionAnswer) async -> WorktreeManagementResponse)? = nil
}
extension EnvironmentValues {
    /// Types a Context answer into an agent pane on this Mac (AGENT-3.50).
    var localAttentionAnswer: (@MainActor (AttentionAnswer) async -> WorktreeManagementResponse)? {
        get { self[LocalAttentionAnswerKey.self] }
        set { self[LocalAttentionAnswerKey.self] = newValue }
    }
}

struct WorkspaceContentView: View {
    @Environment(\.openSettings) private var openSettings
    @ObservedObject var terminalManager: TerminalManager
    @Binding var worktree: WorktreeEntry
    var agentViews = AgentViewStore.shared
    let onFocusTerminal: (PaneSlotID) -> Void
    let onNewTerminal: () -> Void
    let onCloseTerminal: (PaneSlotID) -> Void
    /// AGENT-2.7: hook-reported turn activity distinguishes working and idle agents.
    var agentLiveness: ClaudeSessionRegistry? = nil
    /// LAYOUT-2.190: explicit tab selection hands keyboard focus to the
    /// terminal. Clicks inside a terminal already make it first responder.
    var onActivateTerminal: (PaneSlotID) -> Void = { _ in }
    /// Focuses a terminal because its agent's view changed. Unlike
    /// `onFocusTerminal`, the user has not clicked the pane.
    var onMoveKeyboard: ((PaneSlotID) -> Void)?
    var onClearFocus: (() -> Void)?
    /// A hair of breathing room so terminal text doesn't slam into the
    /// sidebar divider, while tab rows stay flush with the window edge.
    static let leadingContentInset: CGFloat = 6
    var agentScrollbackMaps: [PaneSlotID: AgentScrollbackMap] = [:]
    var attentionContext: SidebarWorktreeContext?
    /// Answers and dismissals for requests shown on agent cards.
    var contextActions: WorktreeContextActions? = nil
    /// The header's sidebar button shows or hides the whole column (LAYOUT-2.266).
    var showsSidebar = true
    @State private var commands = AgentSidebarCommands()
    @Environment(\.localAgentConversation) private var conversation
    @Environment(\.agentWorkspaceRequest) private var request
    @Environment(\.agentChatService) private var chatService
    @State private var ownChatModels = WorkspaceChatTab.makeStore()
    @Environment(\.workspaceChatModels) private var sharedChatModels
    private var chatModels: AgentChatModelStore<WorkspaceChatTab> { sharedChatModels ?? ownChatModels }
    private func chatModel(_ agent: ManagedAgent) -> AgentChatModel {
        chatModels.model(for: .init(host: nil, worktreePath: worktree.path, agentID: agent.id))
    }
    @State private var failure: String?
    @State private var cloud: CloudPresentation?
    @State private var launching = false
    @State private var resizeStart: Double?

    private var layout: WorkspaceLayout<PaneSlotID> { worktree.workspaceLayout ?? .preserving(worktree.splitTree) }
    private var theme: GhosttyTheme { terminalManager.theme }

    var body: some View {
        HStack(spacing: 0) {
            stage
            WorkspaceRightColumn(showsGallery: showsGallery) { commands.reportingErrors(gallery) }
        }
        .background(theme.background)
        .sheet(item: $cloud) { CloudAgentSheet($0) }
        .worktreeQuestionPreview(attentionContext, previewPath: worktree.path, actions: contextActions, request: nil,
                                 inlinePane: worktree.presentationPane,
                                 resolveInlineWorktree: { [weak terminalManager] in terminalManager?.worktreePath(for: $0) })
        .environment(\.worktreeContextActions, contextActions)
        .environment(\.chatSessionsOnStage, chatSessionsOnStage)
        .focusedSceneValue(\.terminalDrawerToggle, .init(isShown: layout.drawerVisible, toggle: toggleDrawer))
        .onAppear { synchronize(initial: true) }
        .onChange(of: worktree.path) { _, _ in synchronize(initial: true) }
        .onChange(of: worktree.splitTree.allLeaves) { _, _ in synchronize() }
        .onChange(of: worktree.agents) { _, _ in synchronize() }
        .onChange(of: worktree.focusedPaneSlotID, synchronizeTerminalFocus)
        .onChange(of: agentViews.state, moveFocus)
        .onChange(of: visitorsNeedingInput, initial: true) { _, visitors in
            for (tab, value) in visitors { agentViews.needsInput(value, in: tab) }
        }
        .alert("Agent operation failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    /// Agents with a tile: every agent in the layout, on stage or off.
    private var galleryAgents: [PaneSlotID] { layout.gallerySessions.filter { agent($0) != nil } }

    var showsGallery: Bool { showsSidebar }

    private var gallery: some View {
        let tiles = galleryAgents.map(tileModel)
        let leadIsShown = tiles.contains { $0.isPrimary && !$0.status.isFinished }
        return WorkspaceGallery(tiles: tiles, theme: theme,
            purpose: attentionContext?.brief.map {
                AnyView(WorktreePurposeBlock(brief: $0, foreground: theme.foreground,
                                             stats: attentionContext?.worktree.stats,
                                             prBadge: attentionContext?.worktree.prBadge,
                                             showsNowSummary: WorktreePurposeBlock.showsStatus(leadIsShown: leadIsShown),
                                             agents: attentionContext?.worktree.agents ?? [],
                                             since: WorktreeDepartureStore.shared.leftAt(WorktreeNavigationTarget.local(worktree.path).departureKey)))
            },
            notices: WorktreeUnroutedNotices(context: attentionContext, cardSessions: Set(tiles.compactMap(\.session)),
                                             foreground: theme.foreground).map { AnyView($0) },
            onStage: { id in slot(id).map(stageAgent) },
            onJumpMilestone: { id, milestone in
                guard let slot = slot(id) else { return }
                stageAgent(slot)
                MacGalleryJump.revealMilestone(milestone, timeline: agentScrollbackMaps[slot]?.timeline) { [terminalManager] in
                    terminalManager.handle(for: slot)
                }
            },
            onMove: { source, target, after in
                guard let source = slot(source), let target = slot(target) else { return }
                mutate { _ = $0.moveTile(source, relativeTo: target, after: after) }
            },
            newAgent: {
                WorkspaceGalleryNewAgent.tile(newAgentMenu(label: AnyView(AgentGalleryEmptyTile(worktreePath: worktree.path, foreground: theme.foreground)), fitsLabel: false))
            },
            tileMenu: { id in if let slot = slot(id) { tileMenu(slot) } })
            .environment(\.worktreeContextActions, contextActions)
    }

    private func slot(_ id: String) -> PaneSlotID? {
        UUID(uuidString: id).map(PaneSlotID.init(id:)).flatMap { layout.sessions.contains($0) ? $0 : nil }
    }

    func tileModel(_ slot: PaneSlotID) -> WorkspaceGalleryTileModel {
        let agent = agent(slot)
        let isLost = lostItsTerminal(slot)
        let asking = needsInput(slot) && !isLost
        let question = asking ? (worktree.paneSessions[slot].flatMap { attentionContext?.question(session: ZmxLauncher.sessionName(for: $0)) }
            ?? worktree.paneAttention[slot]?.text) : nil
        let parent = agent?.parentManagedAgentID.flatMap { id in worktree.agents.first { $0.id == id } }
        let session = worktree.paneSessions[slot].map(ZmxLauncher.sessionName(for:))
        let tileStatus = AgentTileStatus(needsInput: asking, isBusy: isBusy(slot) ?? (agent?.status == .running),
            isCompleted: hasCompletedContentOrClosed(agent) || isLost, isCached: false, question: question,
            // As a result, since a finished card shows its role before its status.
            result: isLost && !hasCompletedContentOrClosed(agent) ? "Folder deleted" : agent?.completion?.result,
            statusLabel: agent.map(Self.statusLabel) ?? "Terminal",
            finishedAt: agent?.completion?.date)
        let isPrimary = agent.map(worktree.isLeadAgent) ?? false
        let scrollback = agentScrollbackMaps[slot]
        var model = WorkspaceGalleryTileModel(id: slot.id.uuidString,
            handle: { [terminalManager, done = hasCompletedContentOrClosed(agent)] in done ? nil : terminalManager.handle(for: slot) },
            title: title(slot), agentName: agent?.name, provider: agent?.provider.rawValue,
            isPrimary: isPrimary, status: tileStatus,
            isOnStage: layout.isOnStage(slot), scrollback: scrollback)
        model.milestones = AgentMilestoneBuilder.build(
            agentID: agent?.id, isPrimary: isPrimary, status: tileStatus,
            nowSummary: agent?.nowSummary, nowUpdatedAt: agent?.nowUpdatedAt?.timeIntervalSinceReferenceDate,
            briefCompleted: attentionContext?.brief?.completed,
            agentMilestones: agent?.milestones ?? [],
            briefHistory: attentionContext?.brief?.history ?? [],
            forge: scrollback?.forge ?? attentionContext?.worktree.sidebar?.history?.forgeEvents ?? [],
            timeline: scrollback?.timeline ?? attentionContext.map(WorktreeTimeline.init),
            uncommittedChurn: attentionContext?.worktree.stats?.uncommittedCodeChurn
        )
        model.role = agent?.role ?? agent?.launchRole
        model.requestedModel = agent?.launchModel
        model.startedBy = parent?.name ?? agent?.parent.flatMap { $0.worktree == worktree.path ? nil : $0.member }
        model.parentID = parent?.presentationSlotID.flatMap { galleryAgents.contains($0) ? $0.id.uuidString : nil }
        model.chatSwitch = chatSwitch(slot)
        model.request = AgentCardRequest(context: attentionContext, session: session, foreground: theme.foreground).map { AnyView($0) }
        model.session = session
        model.nameKey = agent?.id
        model.hostName = agent?.suggestedName
        // This Mac is the host: the name it makes is the one every device shows.
        model.onSuggestName = agent.map { agent in
            { name in
                guard let index = worktree.agents.firstIndex(where: { $0.id == agent.id }) else { return }
                worktree.agents[index].recordSuggestedName(name)
            }
        }
        return model
    }

    /// The worktree's folder is gone, and nothing opens its terminals again.
    /// One that was open when the folder went stays usable (GIT-3.4), also
    /// while it reconnects or waits for Retry (TERM-5.15).
    private func lostItsTerminal(_ slot: PaneSlotID) -> Bool {
        worktree.state == .stale && terminalManager.handle(for: slot) == nil
            && terminalManager.pendingSurfaceRestore(for: slot) == nil && terminalManager.attachmentFailures[slot] == nil
    }

    private func lostTerminalContent(_ slot: PaneSlotID) -> AnyView? {
        guard lostItsTerminal(slot) else { return nil }
        let session = worktree.paneSessions[slot]
        return AnyView(LostTerminalContent(agentName: agent(slot)?.name, session: session) {
            guard let session else { return nil }
            return await terminalManager.recentAgentOutput(session: session)
        })
    }

    /// Hidden when it would hold only lost shells.
    private var showsDrawer: Bool { worktree.state != .stale || !layout.terminals.allSatisfy(lostItsTerminal) }

    private func hasCompletedContentOrClosed(_ agent: ManagedAgent?) -> Bool {
        agent?.completion != nil || agent?.status == .closed
    }

    static func statusLabel(_ agent: ManagedAgent) -> String {
        switch agent.status {
        case .starting: "Starting"
        case .running: "Running"
        case .waiting: "Waiting"
        case .awaitingCleanup: "Finished"
        case .closing: "Closing"
        case .closed: "Closed"
        case .failed: "Failed"
        case .interrupted: "Interrupted"
        }
    }

    /// LAYOUT-2.361: a shell with nothing on stage above it gets the whole page.
    private var drawerFillsStage: Bool { layout.drawerFillsStage }

    private var stage: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                if layout.root != nil {
                    TerminalContentView(terminalManager: terminalManager,
                        splitTree: Binding(get: {
                            worktree.canvasTree
                        }, set: { tree in mutate { $0.updateGeometry(from: tree) } }),
                        focusedPaneSlotID: worktree.presentationPane, theme: theme, onFocusTerminal: focus,
                        previewWorktreePath: worktree.path, agentScrollbackMaps: agentScrollbackMaps,
                        paneHeader: { slot in
                            AnyView(VStack(spacing: 0) {
                                stagePaneHeader(for: slot)
                                terminalVisitStrip(for: slot)
                            })
                        },
                        paneBanner: { slot in
                            let asks = attentionContext?.question != nil && layout.group(containing: slot)?.id == stageBannerGroupID
                            return asks ? AnyView(StagePaneTopControls(banner: AnyView(inputRequestBanner))) : nil
                        },
                        paneContent: { slot in
                            if let chat = chatContent(slot) { return chat }
                            guard let agent = agent(slot), hasCompletedContentOrClosed(agent) else { return lostTerminalContent(slot) }
                            return AnyView(CompletedAgentContent(agent: agent, launching: launching,
                                onResume: { perform(.init(action: .resume, callerWorktree: worktree.path, agentID: agent.id,
                                    completionID: agent.exitRecovery == nil ? nil : agent.completion?.id)) },
                                recovery: worktree.exitRecovery(for: agent),
                                onClose: { perform(.init(action: .close, callerWorktree: worktree.path, agentID: agent.id,
                                    completionID: agent.completion?.id)) },
                                chooseAgent: AnyView(newAgentMenuContent(label: AnyView(Text("New agent")))),
                                openTerminal: openTerminal,
                                loadTranscript: { agent in
                                    let preview = try await OffMainIO.run { try AgentArchiveStore().preview(agent) }
                                    guard preview == nil, agent.exitRecovery != nil, let session = agent.paneSessionID,
                                          worktree.paneSessions[slot] == session else { return preview }
                                    return await terminalManager.recentAgentOutput(session: session)
                                }))
                        },
                        terminalWhy: { slot in
                            guard let agent = agent(slot), AgentChatHost.offers(agent), let chatService else { return nil }
                            return { text in
                                TerminalWhyRequest(
                                    selection: text, agentID: agent.id, assignmentID: agent.assignmentID.uuidString,
                                    conversationID: agent.providerSessionID,
                                    model: chatModel(agent),
                                    connection: chatService.connection(worktreePath: worktree.path, agentID: agent.id,
                                        features: .fullChat))
                            }
                        },
                        paneDropTarget: { slot, content in AnyView(dropDestination(slot, content: content)) },
                        leadingContentInset: Self.leadingContentInset)
                        .worktreeHeaderWatermarkOverflow()
                } else if !drawerFillsStage {
                    VStack(spacing: 12) {
                        Text("No active agents").font(.headline)
                        newAgentMenu().controlSize(.large)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .worktreeHeaderWatermarkOverflow()
                } else if !showsDrawer, let slot = layout.selectedTerminal {
                    // The hidden drawer would have filled the page.
                    lostTerminalContent(slot)
                        .worktreeHeaderWatermarkOverflow()
                }
                if showsDrawer, layout.drawerVisible, !drawerFillsStage {
                    HorizontalResizeDivider(label: "Terminal drawer height", onResize: { translation in
                        if resizeStart == nil { resizeStart = WorkspaceLayout<PaneSlotID>.clampedDrawerHeight(layout.drawerHeight, available: geometry.size.height) }
                        mutate { $0.drawerHeight = WorkspaceLayout<PaneSlotID>.resizedDrawerHeight(resizeStart ?? 240,
                            by: -translation, available: geometry.size.height) }
                    }, onResizeEnd: { resizeStart = nil })
                }
                if showsDrawer { drawerHeader }
                if showsDrawer, layout.drawerVisible {
                    Group {
                        if layout.selectedDrawerTab != nil {
                            TerminalContentView(terminalManager: terminalManager,
                                splitTree: Binding(get: { layout.drawerSplitTree },
                                                   set: { tree in mutate { $0.updateDrawerGeometry(from: tree) { $0 } } }),
                                focusedPaneSlotID: worktree.focusedPaneSlotID, theme: theme,
                                onFocusTerminal: focus, previewWorktreePath: worktree.path,
                                paneContent: lostTerminalContent,
                                leadingContentInset: Self.leadingContentInset)
                        } else {
                            Button("New terminal", action: onNewTerminal)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }.frame(height: drawerFillsStage ? nil : WorkspaceLayout<PaneSlotID>.clampedDrawerHeight(layout.drawerHeight, available: geometry.size.height))
                        .worktreeHeaderWatermarkOverflow()
                }
            }
            .background(theme.background)
            .foregroundStyle(theme.foreground)
        }
    }

    private func chatSwitch(_ slot: PaneSlotID) -> AnyView? {
        guard chatService != nil, agent(slot).map(AgentChatHost.offers) == true else { return nil }
        return AnyView(AgentCardChatSwitch(showsChat: Binding(get: { showsChat(slot) }, set: { setView(slot, chat: $0) }),
                                           foreground: theme.foreground))
    }

    @ViewBuilder private func terminalVisitStrip(for slot: PaneSlotID) -> some View {
        if chatService != nil,
           let visit = agentViews.state.shownVisit(worktree.agentTab(slot), chatAvailable: worktree.offersChat(in: slot)) {
            AgentTerminalVisitStrip(visit: visit, theme: theme.core) {
                agentViews.endVisit(worktree.agentTab(slot))
                focus(slot, activate: true, clicked: false)
            }
        }
    }

    /// A split stage's slim pane header: it names the pane, and lets it leave
    /// the stage without closing its agent.
    /// A lone pane has none (LAYOUT-2.257).
    @ViewBuilder private func stagePaneHeader(for slot: PaneSlotID) -> some View {
        if let group = layout.group(containing: slot), StagePaneChrome.showsHeader(paneCount: layout.groups.count) {
            HStack(spacing: 6) {
                if agent(slot) != nil { AgentStatusDot(dot: tileModel(slot).status.dot) }
                WorkspaceTerminalTitle(terminalManager: terminalManager, invalidations: terminalManager.paneTitleInvalidations,
                    slot: slot, worktreePath: worktree.path, agentName: agent(slot)?.name, provider: agent(slot)?.provider.rawValue)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button { removeStagePane(group.id) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Remove from stage")
                    .accessibilityLabel("Remove from stage")
            }
            .font(.system(size: 11.5))
            .foregroundStyle(theme.foreground.opacity(layout.focusedGroupID == group.id ? 0.85 : 0.55))
            .padding(.horizontal, 10).frame(minHeight: 24)
            .background { theme.background.worktreeHeaderWash() }
            .overlay(alignment: .bottom) { theme.foreground.opacity(0.08).frame(height: 1) }
            .preference(key: WorkspaceTabRowHeightKey.self, value: 24)
        }
    }

    /// A live question shows at the top of the focused stage pane, whichever
    /// agent asks, with a way to put the asking agent on stage (LAYOUT-2.196).
    var stageBannerGroupID: UUID? { layout.focusedGroupID }

    private var inputRequestBanner: some View {
        WorkspaceInputRequest(context: attentionContext, selectedSession: worktree.presentationPane.flatMap { worktree.paneSessions[$0] }.map(ZmxLauncher.sessionName(for:))) { session in
            if let slot = worktree.paneSessions.first(where: { ZmxLauncher.sessionName(for: $0.value) == session })?.key { stageAgent(slot) }
        }
    }

    private func dropDestination(_ slot: PaneSlotID, content: AnyView) -> some View {
        content.modifier(WorkspaceStageDropTarget { item, edge in
            guard let uuid = UUID(uuidString: item), let group = layout.group(containing: slot) else { return }
            let session = PaneSlotID(id: uuid)
            guard layout.sessions.contains(session) else { return }
            mutate { next in
                if let edge = edge.flatMap({ WorkspaceLayout<PaneSlotID>.Edge(rawValue: $0.rawValue) }) {
                    next.split(session, beside: group.id, edge: edge)
                } else { next.move(session, to: group.id); returnHiddenShells(&next) }
            }
            focus(session)
        })
    }

    @ViewBuilder private func tileMenu(_ slot: PaneSlotID) -> some View {
        if !layout.isOnStage(slot), let target = layout.focusedGroupID {
            Button("Put on stage") { stageAgent(slot) }
            Button("Show beside the stage") { mutate { $0.split(slot, beside: target, edge: .right) }; focus(slot, activate: true) }
        } else if let group = layout.group(containing: slot), layout.groups.count > 1 {
            Button("Remove from stage") { removeStagePane(group.id) }
        }
        if let agent = agent(slot), let conversation {
            let actions = [worktree.leadStatus(for: agent).action, worktree.sidebarAction(for: agent)].compactMap { $0 }
            commands.buttons(for: actions, agentID: agent.id, request: { [path = worktree.path] action in
                await conversation(path, agent.id, action)
            }, onRelaunch: { _ in
                if let next = worktree.agents.first(where: { $0.id == agent.id })?.paneSlotID { stageAgent(next) }
            })
        }
        // Tiles are agents only; shells stay in the drawer (LAYOUT-2.255).
        if let agent = agent(slot), agent.status == .closed {
            Button("Dismiss") {
                mutate { $0.remove(slot) }
                if let next = layout.focusedSession { focus(next) }
                else { clearFocus() }
            }
        } else if let agent = agent(slot), let completion = agent.completion {
            Button(completion.outcome == .interrupted || completion.outcome == .failed ? "Acknowledge and close agent" : "Close completed agent") { perform(.init(action: .close, callerWorktree: worktree.path, agentID: agent.id, completionID: completion.id)) }
        }
    }

    private var drawerHeader: some View {
        HStack(spacing: 10) {
            Button(action: toggleDrawer) {
                Label("Terminal", systemImage: "terminal").labelStyle(.iconOnly)
            }.buttonStyle(.plain).help(layout.drawerVisible ? "Hide terminal" : "Show terminal")
            if layout.drawerVisible {
                WorkspaceTabStrip(selected: layout.selectedDrawerTab.map(layout.activeTerminal(in:))) {
                    HStack(spacing: 2) {
                ForEach(layout.drawerTabs.map(layout.activeTerminal(in:)), id: \.self) { slot in
                    Button { selectTerminalTab(slot) } label: {
                        WorkspaceTerminalTitle(terminalManager: terminalManager, invalidations: terminalManager.paneTitleInvalidations, slot: slot, worktreePath: worktree.path, agentName: agent(slot)?.name, provider: agent(slot)?.provider.rawValue).workspaceTabLabel().padding(.horizontal, 8).frame(height: 30)
                            .workspaceTabUnderline(selected: layout.selectedTerminal == slot, color: theme.foreground)
                    }.buttonStyle(.plain)
                        .fontWeight(layout.selectedTerminal == slot ? .semibold : .regular)
                        .id(slot)
                        .draggable(WorkspaceTabDrag(slot.id.uuidString))
                        .contextMenu {
                            ForEach(layout.groups) { group in
                                Button("Split beside \(title(group.selected))") { mutate { $0.split(slot, beside: group.id, edge: .right) }; focus(slot) }
                            }
                            Button("Close terminal", role: .destructive) { onCloseTerminal(slot) }
                        }
                }
                    }
                }
            }
            Spacer(minLength: 0)
            Button(action: onNewTerminal) { Image(systemName: "plus") }.buttonStyle(.plain).help("New terminal")
            if layout.drawerVisible {
                Button(action: toggleDrawer) { Image(systemName: "chevron.down") }
                    .buttonStyle(.plain).help("Hide terminal")
            }
        }.font(.system(size: 12)).padding(.horizontal, 12).frame(height: 30)
            .background(theme.foreground.opacity(0.04))
            .terminalDrawerHitArea(onToggle: toggleDrawer)
    }

    private func openTerminal() {
        if !layout.drawerVisible { toggleDrawer() }
        else if let slot = layout.selectedTerminal { selectTerminalTab(slot) }
        else { onNewTerminal() }
    }

    func toggleDrawer() {
        var next = layout
        if next.drawerVisible {
            let previous = next.hideDrawer()
            worktree.workspaceLayout = next
            if let previous { focus(previous, activate: true) }
            else { clearFocus() }
        } else {
            let needsTerminal = next.openDrawer()
            worktree.workspaceLayout = next
            if needsTerminal { onNewTerminal() }
            if let slot = layout.selectedTerminal { selectTerminalTab(slot) }
        }
    }

    /// `fitsLabel` sizes the menu to its label, as a toolbar button needs; the gallery's tile fills its column instead.
    @ViewBuilder private func newAgentMenu(label: AnyView? = nil, fitsLabel: Bool = true) -> some View {
        let menu = newAgentMenuContent(label: label).disabled(launching).foregroundStyle(theme.foreground.opacity(0.7))
        if fitsLabel { menu.fixedSize().padding(.horizontal, 8) } else { menu }
    }
    private func newAgentMenuContent(label: AnyView?) -> some View {
        NewAgentMenu(menuContent: AnyView(CloudAgentMenuItems(worktree: worktree) { cloud = $0 }),
                     label: label, defaultProvider: AgentPreference.currentHostDefault(),
                     installed: InstalledAgents.shared.latest.map { Set($0.map(\.rawValue)) },
                     openSetup: { SettingsSelection.shared.tab = .agents; openSettings() },
                     loadModels: { await AgentModelDiscovery.shared.models(for: $0) }) { provider, model, operationID in
            guard let request else { throw AgentLaunchError("Agent controls are not ready.") }
            let response = await request(.init(action: .add, callerWorktree: worktree.path,
                name: "Agent \(worktree.agents.count + 1)", worktree: worktree.path,
                provider: provider.flatMap(TeamHookRuntime.init(rawValue:)), model: model,
                operationID: operationID.uuidString, selectTab: true, launchOrigin: .userInterface))
            if case .error(let message) = response { throw AgentLaunchError(message) }
        }
    }
    private func perform(_ operation: AgentControlRequest) {
        guard !launching else { return }
        guard let request else { failure = "Agent controls are not ready."; return }
        launching = true
        Task { @MainActor in
            defer { launching = false }
            let response = await request(operation)
            if case .error(let message) = response { failure = message }
            if operation.action == .resume, case .agents(let records) = response,
               let slot = records.first?.agent.presentationSlotID { focus(slot) }
        }
    }
    private func needsInput(_ slot: PaneSlotID) -> Bool {
        if let attentionContext, let session = worktree.paneSessions[slot] { return attentionContext.needsInput(session: ZmxLauncher.sessionName(for: session)) }
        return worktree.paneAttention[slot]?.awaitsAnswer == true
    }
    func isBusy(_ slot: PaneSlotID) -> Bool? {
        guard let agentLiveness, let session = worktree.paneSessions[slot] else { return nil }
        return AgentLivenessMerge.isPaneBusy(sessionName: ZmxLauncher.sessionName(for: session),
            liveness: agentLiveness.livenessBySession)
    }
    private func agent(_ slot: PaneSlotID) -> ManagedAgent? { worktree.agents.first { $0.presentationSlotID == slot } }
    func showsChat(_ slot: PaneSlotID) -> Bool { chatService != nil && worktree.showsChat(in: slot, views: agentViews.state) }
    /// AGENT-6.183: a mode change keeps the terminal mounted in its manager and sends the agent nothing.
    func setView(_ slot: PaneSlotID, chat: Bool) {
        agentViews.setMode(chat ? .chat : .terminal, focusedAgentHasChat: worktree.offersChat(in: slot))
        // LAYOUT-2.278: a card's switch may belong to an agent that is off stage.
        stageAgent(slot, clicked: false)
    }
    /// Shows this agent's terminal while the others stay in Chat.
    func showTerminal(_ slot: PaneSlotID, reason: AgentTerminalVisit.Reason) {
        let tab = worktree.agentTab(slot)
        agentViews.visit(tab, reason: reason)
        // The prompt may be answered before the next render reports it.
        agentViews.needsInput(needsInput(slot), in: tab)
        stageAgent(slot, clicked: false)
    }
    /// Whether each agent whose terminal is being visited waits for input.
    private var visitorsNeedingInput: [AgentTabKey: Bool] {
        let visits = agentViews.state.visits
        guard !visits.isEmpty else { return [:] }
        return Dictionary(uniqueKeysWithValues: layout.groups.map(\.selected)
            .filter { visits[worktree.agentTab($0)] != nil }.map { (worktree.agentTab($0), needsInput($0)) })
    }
    /// The keyboard follows the focused agent into its new view. It stays put
    /// for a change elsewhere, and while the drawer has it.
    private func moveFocus(from old: AgentViewState, to new: AgentViewState) {
        guard let slot = worktree.presentationPane, layout.isOnStage(slot),
              worktree.showsNonTerminalContent(in: slot, views: old) != worktree.showsNonTerminalContent(in: slot, views: new)
        else { return }
        focusContent(slot, activate: true, clicked: false)
    }
    private var chatSessionsOnStage: Set<String> {
        guard chatService != nil else { return [] }
        return Set(worktree.chatSlotsOnStage(views: agentViews.state).compactMap { worktree.paneSessions[$0] }.map(ZmxLauncher.sessionName(for:)))
    }
    private func chatContent(_ slot: PaneSlotID) -> AnyView? {
        guard showsChat(slot), let chatService, let agent = agent(slot) else { return nil }
        return AnyView(AgentChatView(
            model: chatModel(agent),
            tabID: "\(agent.id)/\(agent.providerSessionID ?? "")", agentName: agent.name,
            connection: chatService.connection(
                worktreePath: worktree.path, agentID: agent.id, features: .fullChat
            ),
            theme: theme.core, worktreePath: worktree.path, isPaneFocused: layout.focusedSession == slot,
            attentionContext: attentionContext, session: worktree.paneSessions[slot].map(ZmxLauncher.sessionName(for:)),
            showTerminal: { showTerminal(slot, reason: $0) }
        )
        .environment(\.openChatWorktreePreview) { path in
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.open(url)
            }
        })
    }
    private func title(_ slot: PaneSlotID) -> String {
        WorkspaceTerminalTitle.text(terminalManager: terminalManager, slot: slot, worktreePath: worktree.path,
                                    agentName: agent(slot)?.name, provider: agent(slot)?.provider.rawValue)
    }
    private func mutate(_ action: (inout WorkspaceLayout<PaneSlotID>) -> Void) {
        var next = layout; action(&next); worktree.workspaceLayout = next
        if let zoomed = worktree.splitTree.zoomed, !next.visibleSplitTree.containsLeaf(zoomed) {
            worktree.splitTree = worktree.splitTree.withZoom(nil)
        }
    }
    /// A gallery tile's action. Tiles are drag sources, so tests call this
    /// directly; a synthetic press would enter AppKit's drag tracking loop.
    func stageAgent(_ slot: PaneSlotID) { stageAgent(slot, clicked: true) }
    private func stageAgent(_ slot: PaneSlotID, clicked: Bool) {
        if worktree.splitTree.zoomed != slot { worktree.splitTree = worktree.splitTree.withZoom(nil) }
        mutate { $0.stage(slot); returnHiddenShells(&$0) }
        focus(slot, activate: true, clicked: clicked)
    }
    private func removeStagePane(_ id: UUID) {
        mutate { _ = $0.removePane(id); returnHiddenShells(&$0) }
        if let next = layout.focusedSession { focus(next) }
    }
    /// A shell has no tile, so one a stage change hides goes back to the drawer (LAYOUT-2.255).
    private func returnHiddenShells(_ layout: inout WorkspaceLayout<PaneSlotID>) {
        layout.returnHiddenShellsToDrawer { agent($0) != nil }
    }
    func selectTerminalTab(_ slot: PaneSlotID) { focus(slot, activate: true) }
    private func focus(_ slot: PaneSlotID) { focus(slot, activate: false) }
    /// `clicked` is false when only the agent's view changed: that moves the
    /// keyboard, but does not count as looking at the pane.
    private func focus(_ slot: PaneSlotID, activate: Bool, clicked: Bool = true) {
        if worktree.splitTree.zoomed != slot { worktree.splitTree = worktree.splitTree.withZoom(nil) }
        mutate { $0.select(slot) }
        focusContent(slot, activate: activate, clicked: clicked)
    }
    private func focusContent(_ slot: PaneSlotID, activate: Bool, clicked: Bool) {
        if worktree.showsNonTerminalContent(in: slot, views: agentViews.state) {
            clearFocus()
        } else if worktree.splitTree.containsLeaf(slot) {
            if clicked { onFocusTerminal(slot) } else { moveKeyboard(to: slot) }
            if activate { onActivateTerminal(slot) }
        }
    }
    private func moveKeyboard(to slot: PaneSlotID) {
        if let onMoveKeyboard { onMoveKeyboard(slot) }
        else { terminalManager.setFocus(slot) }
    }
    private func clearFocus() {
        if let onClearFocus { onClearFocus() }
        else { terminalManager.clearFocus() }
    }
    func synchronizeTerminalFocus(from old: PaneSlotID?, to slot: PaneSlotID?) {
        guard let slot, worktree.splitTree.containsLeaf(slot) else { return }
        let followsClose = old.map { !worktree.splitTree.containsLeaf($0) } ?? false
        // A completed tab can still be on stage after its terminal closes.
        if followsClose, let shown = worktree.presentationPane,
           worktree.showsNonTerminalContent(in: shown, views: agentViews.state) {
            clearFocus()
            return
        }
        if worktree.splitTree.zoomed != slot { worktree.splitTree = worktree.splitTree.withZoom(nil) }
        worktree.ensureWorkspaceLayout()
        mutate { $0.select(slot) }
        if worktree.showsNonTerminalContent(in: slot, views: agentViews.state) {
            clearFocus()
        } else if followsClose, worktree.visiblePaneSlots.contains(slot) {
            onActivateTerminal(slot)
        }
    }
    private func synchronize(initial: Bool = false) {
        let hadLayout = worktree.workspaceLayout != nil
        worktree.ensureWorkspaceLayout()
        if initial && !hadLayout, let focused = worktree.focusedPaneSlotID { mutate { $0.select(focused) } }
        if let slot = worktree.presentationPane, worktree.showsNonTerminalContent(in: slot, views: agentViews.state) { clearFocus() }
        let agents = Set(worktree.agents.map(\.id))
        chatModels.prune { $0.host != nil || $0.worktreePath != worktree.path || agents.contains($0.agentID) }
    }
}

/// Stands in for a terminal that went away with its worktree's folder.
private struct LostTerminalContent: View {
    let agentName: String?
    let session: PaneSessionID?
    let loadOutput: @MainActor () async -> String?
    @State private var output: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AgentConversationHeader(agentName.map { "\($0) is gone" } ?? "This terminal is gone", systemImage: "folder.badge.questionmark",
                                    detail: output == nil ? "Its folder was deleted." : "Its folder was deleted. This is its last output.") { EmptyView() }
            Divider()
            ScrollView {
                Text(output ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: session) {
            output = nil
            let text = await loadOutput()
            guard !Task.isCancelled else { return }
            output = text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? text : nil
        }
    }
}

struct CompletedAgentContent: View {
    let agent: ManagedAgent
    let launching: Bool
    let onResume: () -> Void
    var recovery: AgentSessionInfo.ExitRecovery?
    var onClose: () -> Void = {}
    var chooseAgent: AnyView?
    var openTerminal: (() -> Void)?
    var loadTranscript: @MainActor (ManagedAgent) async throws -> String? = { agent in
        try await OffMainIO.run { try AgentArchiveStore().preview(agent) }
    }
    @State private var transcript: String?
    @State private var failure: String?

    private var resumeHint: String? {
        guard !agent.canResumeConversation else { return nil }
        return agent.providerSessionID?.isEmpty != false
            ? "This session has no saved conversation to resume." : "Resume is currently unavailable."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let recovery {
                AgentRecoveryControls(recovery: recovery, chooseAgent: chooseAgent, openTerminal: openTerminal) { operation in
                    if operation == .restart { onResume() } else { onClose() }
                }.disabled(launching)
            } else {
                let status = AgentAssignmentStatus(status: agent.status.rawValue)
                AgentConversationHeader(status.label, systemImage: status.systemImage, detail: resumeHint) {
                    Button("Resume session", action: onResume)
                        .buttonStyle(.borderedProminent)
                        .disabled(launching || !agent.canResumeConversation)
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let model = agent.launchModel {
                        Text("Requested model  \(model)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let result = agent.completion?.result { Text(result).textSelection(.enabled) }
                    if let transcript { Text(transcript).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                    if let failure = failure ?? agent.failure, failure != agent.completion?.result {
                        Text(failure).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: agent.transcriptArchive?.id ?? agent.assignmentID.uuidString) {
                transcript = nil; failure = nil
                do {
                    let preview = try await loadTranscript(agent)
                    guard !Task.isCancelled else { return }
                    transcript = preview
                } catch {
                    guard !Task.isCancelled else { return }
                    failure = "Could not read transcript: \(error.localizedDescription)"
                }
            }
    }
}

/// Observe title changes inside the label, without invalidating terminal content.
private struct WorkspaceTerminalTitle: View {
    let terminalManager: TerminalManager
    @ObservedObject var invalidations: PaneTitleInvalidationSource
    let slot: PaneSlotID
    let worktreePath: String
    /// Only the fields the title reads, so tab diffs never compare whole agent records.
    let agentName: String?
    let provider: String?

    static func text(terminalManager: TerminalManager, slot: PaneSlotID, worktreePath: String, agentName: String?, provider: String?) -> String {
        let title = terminalManager.displayTitle(for: slot)
        guard let agentName else { return TerminalTabTitle.label(title: title, worktreePath: worktreePath) }
        return SidebarAgentTitle.display(terminalTitle: title, agentName: agentName, tabProvider: provider)
    }

    var body: some View {
        let _ = invalidations.generation
        let title = Self.text(terminalManager: terminalManager, slot: slot, worktreePath: worktreePath, agentName: agentName, provider: provider)
        let full = terminalManager.displayTitle(for: slot)
        Text(title).help(full.isEmpty ? title : full)
    }
}
