#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI
import UIKit

/// One agent as a mobile gallery tile shows it.
struct MobileGalleryAgent: Identifiable, Equatable {
    /// The agent's terminal session.
    let id: String
    let agentID: String
    let agentName: String
    let title: String
    let provider: String?
    let isPrimary: Bool
    let status: AgentTileStatus
    var role: String? = nil
    /// The session of the agent in this worktree that started this one.
    var parentID: String? = nil
    var requestedModel: String? = nil
    var startedBy: String? = nil
    var offersChat = false
    var nowSummary: String? = nil
    var nowUpdatedAt: Double? = nil
    var milestones: [WorktreeBrief.Checkpoint] = []
    /// The name the host keeps for an agent that was never given one.
    var hostName: String? = nil
    var actions: [AgentConversationAction] = []

    /// Agents with a terminal or a retained result, in the given order.
    static func agents(in worktree: WorktreePanes, context: SidebarWorktreeContext, order: [String]? = nil) -> [MobileGalleryAgent] {
        let primaryID = worktree.primaryAgentID
        let all: [MobileGalleryAgent] = (worktree.agents ?? []).compactMap { agent in
            guard let session = agent.presentationSessionName else { return nil }
            let needsInput = context.needsInput(session: session)
            let parent = agent.parentAgentID.flatMap { id in worktree.agents?.first { $0.id == id } }
            return MobileGalleryAgent(id: session, agentID: agent.id, agentName: agent.name,
                title: worktree.workspaceSessionTitle(session), provider: agent.provider,
                isPrimary: agent.id == primaryID,
                status: AgentTileStatus(needsInput: needsInput,
                    isBusy: worktree.layout?.leaves.first { $0.sessionName == session }?.isBusy == true,
                    isCompleted: agent.isCompleted, isCached: false, question: context.question(session: session),
                    result: agent.result, statusLabel: AgentAssignmentStatus(agent: agent, needsInput: needsInput).label,
                    finishedAt: agent.finishedAt),
                role: agent.role, parentID: parent?.presentationSessionName, requestedModel: agent.requestedModel, startedBy: agent.startedBy,
                offersChat: agent.chatAvailable == true,
                nowSummary: agent.nowSummary, nowUpdatedAt: agent.nowUpdatedAt,
                milestones: agent.milestones ?? [], hostName: agent.suggestedName, actions: agent.sidebarActions)
        }
        guard let order else { return all }
        return order.compactMap { session in all.first { $0.id == session } }
            + all.filter { !order.contains($0.id) }
    }
}

/// One agent's card on iPad and iPhone (LAYOUT-2.269, LAYOUT-2.300).
struct MobileGalleryTile: View {
    let agent: MobileGalleryAgent
    let isOnStage: Bool
    let milestones: [AgentMilestone]
    let theme: GhosttyThemeColors
    var depth = 0
    /// The agent's Chat / Terminal toggle, where the card is its home.
    var chatSwitch: AnyView? = nil
    var request: AnyView? = nil
    let onSelect: () -> Void

    var body: some View {
        AgentCard(title: agent.title, agentName: agent.agentName, provider: agent.provider,
                  isPrimary: agent.isPrimary, status: agent.status, role: agent.role,
                  requestedModel: agent.requestedModel, startedBy: agent.startedBy, isOnStage: isOnStage, depth: depth,
                  foreground: theme.foreground, background: theme.background,
                  decorateBody: { body in AnyView(Button(action: onSelect) { body }.buttonStyle(.plain)) },
                  milestones: milestones,
                  onSelectMilestone: { _ in onSelect() },
                  accessory: chatSwitch, footer: request,
                  nameKey: agent.agentID, hostName: agent.hostName)
    }
}

/// The tiles and the empty new-agent tile, laid out in a grid. Shared by the
/// iPad's gallery column and the phone's gallery screen.
struct MobileAgentGalleryGrid: View {
    let host: Host
    let worktree: WorktreePanes
    let context: SidebarWorktreeContext
    let agents: [MobileGalleryAgent]
    let onStage: Set<String>
    let columns: Int
    let tileSize: CGSize
    let theme: GhosttyThemeColors
    let onSelect: (String) -> Void
    let onNewAgent: (String) -> Void
    /// Dragging a tile before or after another reorders the gallery, where supported.
    var onMove: ((String, String, Bool) -> Void)? = nil
    /// An agent's Chat / Terminal toggle, where its card is the toggle's home.
    var chatSwitch: (String) -> AnyView? = { _ in nil }

    @State private var commands = AgentSidebarCommands()
    @AppStorage(AgentGalleryFinished.expandedKey) private var showsFinished = false

    /// In the iPad's column the tile is a row, as on the Mac; in the phone's grid it fills a cell.
    private var newAgentHeight: CGFloat { columns == 1 ? 44 : tileSize.height }

    var body: some View {
        let grid = Array(repeating: GridItem(.fixed(tileSize.width), spacing: 10), count: columns)
        let split = AgentGalleryFinished.split(agents) { $0.status }
        let timeline = WorktreeTimeline(context)
        let byID = Dictionary(split.active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let hasRequest: (MobileGalleryAgent) -> Bool = { AgentCardRequest(context: context, session: $0.id, foreground: theme.foreground) != nil }
        let finished = AgentGalleryFinished.awaitingReview(split.finished, hasRequest: hasRequest)
        let unrouted = WorktreeUnroutedNotices(context: context, cardSessions: Set(agents.map(\.id)), foreground: theme.foreground)
        let fullWidth = tileSize.width * CGFloat(columns) + 10 * CGFloat(columns - 1)
        if let unrouted { unrouted.frame(width: fullWidth).dynamicTypeSize(.xSmall) }
        AgentsSectionHeader(agents: split.active.count,
                            waiting: split.active.count(where: hasRequest) + finished.awaiting.count + (unrouted == nil ? 0 : 1),
                            foreground: theme.foreground)
            .frame(width: fullWidth)
        commands.reportingErrors(LazyVGrid(columns: grid, spacing: 10) {
            ForEach(AgentCardTree.ordered(split.active.map(\.id)) { byID[$0]?.parentID }, id: \.id) { entry in
                // A grid of several columns cannot indent: order and the starter's name show the nesting.
                if let agent = byID[entry.id] { tile(agent, depth: columns == 1 ? entry.depth : 0, finished: false, timeline: timeline) }
            }
            ForEach(finished.awaiting) { tile($0, depth: 0, finished: true, timeline: timeline) }
            MobileNewAgentMenu(host: host, worktree: worktree.path, onSelect: onNewAgent,
                               label: AnyView(AgentGalleryEmptyTile(worktreePath: worktree.path, foreground: theme.foreground)
                                   .frame(width: tileSize.width, height: newAgentHeight)))
                .frame(width: tileSize.width, height: newAgentHeight)
                .accessibilityIdentifier("workspace.gallery.newAgent")
            if !finished.folded.isEmpty {
                Section {
                    if showsFinished { ForEach(finished.folded) { tile($0, depth: 0, finished: true, timeline: timeline) } }
                } header: {
                    AgentGalleryFinishedHeader(count: finished.folded.count, isExpanded: $showsFinished,
                                               foreground: theme.foreground)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("workspace.gallery.finished")
                }
            }
        })
    }

    @ViewBuilder private func tile(_ agent: MobileGalleryAgent, depth: Int, finished: Bool, timeline: WorktreeTimeline) -> some View {
        let milestones = finished ? [] : AgentMilestoneBuilder.build(
            agentID: agent.agentID, isPrimary: agent.isPrimary, status: agent.status,
            nowSummary: agent.nowSummary, nowUpdatedAt: agent.nowUpdatedAt,
            briefCompleted: context.brief?.completed,
            agentMilestones: agent.milestones,
            briefHistory: context.brief?.history ?? [],
            forge: context.worktree.sidebar?.history?.forgeEvents ?? [],
            timeline: timeline,
            uncommittedChurn: worktree.stats?.uncommittedCodeChurn
        )
        MobileGalleryTile(agent: agent, isOnStage: onStage.contains(agent.id),
            milestones: milestones, theme: theme, depth: depth,
            chatSwitch: finished || !agent.offersChat ? nil : chatSwitch(agent.id),
            request: AgentCardRequest(context: context, session: agent.id, foreground: theme.foreground).map { AnyView($0) },
            onSelect: { onSelect(agent.id) })
        .mobileAgentLinks(host: host, worktree: worktree, session: agent.id)
        .frame(width: tileSize.width)
        .modifier(MobileAgentMenu(host: host, path: worktree.path, agentID: agent.agentID,
                                  actions: agent.actions, commands: commands, onRelaunch: onNewAgent))
        .accessibilityAction { onSelect(agent.id) }
        .accessibilityIdentifier("workspace.gallery.tile.\(agent.id)")
        .modifier(MobileGalleryReorder(session: agent.id, onMove: onMove.map { move in
            { source, target, after in
                let active = AgentGalleryFinished.split(agents) { $0.status }.active.map(\.id)
                guard AgentCardTree.canMove(source, relativeTo: target, among: active,
                                            parent: { id in agents.first { $0.id == id }?.parentID }) else { return }
                move(source, target, after)
            }
        }))
    }
}

/// Shared by the gallery and the compact worktree overview.
struct MobileAgentMenu: ViewModifier {
    let host: Host
    let path: String
    let agentID: String
    let actions: [AgentConversationAction]
    let commands: AgentSidebarCommands
    let onRelaunch: (String) -> Void
    @Environment(\.remoteConnectionCoordinator) private var coordinator

    func body(content: Content) -> some View {
        if let coordinator, !actions.isEmpty {
            content.contextMenu {
                commands.buttons(for: actions, agentID: agentID, request: { action in
                    try await coordinator.sendWorktreeManagement(.agentConversation(worktreeID: path,
                        agentID: agentID, action: action), to: host)
                }, onRelaunch: onRelaunch)
            }
        } else {
            content
        }
    }
}

private struct MobileGalleryReorder: ViewModifier {
    let session: String
    let onMove: ((String, String, Bool) -> Void)?

    func body(content: Content) -> some View {
        if let onMove {
            content.draggable(WorkspaceTabDrag(session))
                .modifier(WorkspaceTabDropTarget(vertical: true) { source, after in onMove(source, session, after) })
        } else {
            content
        }
    }
}

/// The iPad's gallery: one column on the right of the worktree.
struct MobileAgentGalleryColumn: View {
    /// Wide enough for a card's name beside its state and Chat / Terminal switch.
    static let width: CGFloat = 280
    let host: Host
    let worktree: WorktreePanes
    let context: SidebarWorktreeContext
    let agents: [MobileGalleryAgent]
    let onStage: Set<String>
    let theme: GhosttyThemeColors
    let onSelect: (String) -> Void
    let onNewAgent: (String) -> Void
    let onMove: (String, String, Bool) -> Void
    var chatSwitch: (String) -> AnyView? = { _ in nil }
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 10) {
                if let brief = context.brief {
                    WorktreePurposeBlock(brief: brief, foreground: theme.foreground,
                                         stats: worktree.stats, prBadge: worktree.prBadge,
                                         showsNowSummary: WorktreePurposeBlock.showsStatus(
                                             leadIsShown: agents.contains { $0.isPrimary && !$0.status.isFinished }),
                                         agents: worktree.agents ?? [],
                                         since: WorktreeDepartureStore.shared.leftAt(host.departureKey(worktreePath: worktree.path)))
                }
                MobileAgentGalleryGrid(host: host, worktree: worktree, context: context, agents: agents, onStage: onStage,
                    columns: 1, tileSize: CGSize(width: Self.width - 20, height: 150), theme: theme,
                    onSelect: onSelect, onNewAgent: onNewAgent, onMove: onMove, chatSwitch: chatSwitch)
            }
            .padding(.horizontal, 10).padding(.vertical, 10)
        }
        .scrollClipDisabled()
        // The iPad keeps this column beside the worktree, so showing it is the visit (CONTEXT-113).
        .onAppear { WorktreeDepartureStore.shared.arrived(at: host.departureKey(worktreePath: worktree.path)) }
        .onDisappear { WorktreeDepartureStore.shared.left(host.departureKey(worktreePath: worktree.path)) }
        .onChange(of: worktree.path) { previous, path in
            WorktreeDepartureStore.shared.left(host.departureKey(worktreePath: previous))
            WorktreeDepartureStore.shared.arrived(at: host.departureKey(worktreePath: path))
        }
        // Leaving the app leaves the worktree; the two-minute rule absorbs a quick switch.
        .onChange(of: scenePhase) { _, phase in
            let key = host.departureKey(worktreePath: worktree.path)
            if phase == .active { WorktreeDepartureStore.shared.arrived(at: key) } else { WorktreeDepartureStore.shared.left(key) }
        }
        .frame(width: Self.width)
        .worktreeColumnWash()
        .background {
            theme.background
                .overlay(theme.foreground.opacity(0.03))
        }
        .overlay(alignment: .leading) { theme.foreground.opacity(0.08).frame(width: 1) }
        // The cards follow the terminal theme's lightness, not the system's (LAYOUT-2.307).
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
    }
}

/// @spec IOS-13.35
/// While the phone shows an agent workspace, the application shall open one sidebar from the header's sidebar button, holding the worktree's purpose, a card for every agent, the new-agent tile and Terminal, and shall offer no second agent switcher on the agent's name.
struct MobileAgentSidebar: View {
    let host: Host
    let worktree: WorktreePanes
    let context: SidebarWorktreeContext
    let stagedSession: String
    let theme: GhosttyThemeColors
    let onSelect: (String) -> Void
    let onNewAgent: (String) -> Void
    var onOpenTerminal: (() -> Void)? = nil
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Agents").font(.headline)
                    Text(CompactAgentBar.location(worktree: worktree, hostLabel: host.label))
                        .font(.caption2).foregroundStyle(theme.foreground.opacity(0.65)).lineLimit(1)
                }
                Spacer()
                Group {
                    if let onOpenTerminal {
                        Button(action: onOpenTerminal) { Image(systemName: "apple.terminal").frame(width: 44, height: 44) }
                            .accessibilityLabel("Terminal").accessibilityIdentifier("workspace.terminal.open")
                    }
                    Button(action: onClose) { Image(systemName: "sidebar.right").frame(width: 44, height: 44) }
                        .accessibilityLabel("Hide agents and context").accessibilityIdentifier("worktree.context.close")
                }
                // Larger symbols would spill out of their fixed frames and overlap.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .buttonStyle(.plain)
            .padding(.leading, 14).padding(.trailing, 4)
            // Cards scroll unclipped so rail cards can spill out; they pass under the header.
            .background(theme.background)
            .zIndex(1)
            GeometryReader { geometry in
                ScrollView(.vertical) {
                    let agents = MobileGalleryAgent.agents(in: worktree, context: context)
                    VStack(spacing: 10) {
                        if let brief = context.brief {
                            WorktreePurposeBlock(brief: brief, foreground: theme.foreground,
                                                 stats: worktree.stats, prBadge: worktree.prBadge,
                                                 showsNowSummary: WorktreePurposeBlock.showsStatus(
                                                 leadIsShown: agents.contains { $0.isPrimary && !$0.status.isFinished }),
                                                 agents: worktree.agents ?? [],
                                                 since: WorktreeDepartureStore.shared.leftAt(host.departureKey(worktreePath: worktree.path)))
                        }
                        MobileAgentGalleryGrid(host: host, worktree: worktree, context: context,
                            agents: agents, onStage: [stagedSession],
                            columns: 1, tileSize: CGSize(width: max(0, geometry.size.width - 24), height: 150), theme: theme,
                            onSelect: onSelect, onNewAgent: onNewAgent)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                }
                .scrollClipDisabled()
            }
        }
        .foregroundStyle(theme.foreground)
        .mobileAgentLinks(host: host, worktree: worktree)
        .background(theme.background.ignoresSafeArea())
    }
}
#endif
