#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI
import UIKit

/// One agent as a mobile gallery tile shows it.
struct MobileGalleryAgent: Identifiable, Equatable {
    /// The agent's terminal session.
    let id: String
    let title: String
    let provider: String?
    let status: AgentTileStatus
    var role: String? = nil
    /// The session of the agent in this worktree that started this one.
    var parentID: String? = nil
    var startedBy: String? = nil
    var offersChat = false

    /// Agents with a terminal or a retained result, in the given order.
    static func agents(in worktree: WorktreePanes, context: SidebarWorktreeContext, order: [String]? = nil) -> [MobileGalleryAgent] {
        let all: [MobileGalleryAgent] = (worktree.agents ?? []).compactMap { agent in
            guard let session = agent.presentationSessionName else { return nil }
            let needsInput = context.needsInput(session: session)
            let parent = agent.parentAgentID.flatMap { id in worktree.agents?.first { $0.id == id } }
            return MobileGalleryAgent(id: session, title: worktree.workspaceSessionTitle(session), provider: agent.provider,
                status: AgentTileStatus(needsInput: needsInput,
                    isBusy: worktree.layout?.leaves.first { $0.sessionName == session }?.isBusy == true,
                    isCompleted: agent.isCompleted, isCached: false, question: context.question(session: session),
                    result: agent.result, statusLabel: AgentAssignmentStatus(agent: agent, needsInput: needsInput).label,
                    finishedAt: agent.finishedAt),
                role: agent.role, parentID: parent?.presentationSessionName, startedBy: agent.startedBy,
                offersChat: agent.chatAvailable == true)
        }
        guard let order else { return all }
        return order.compactMap { session in all.first { $0.id == session } }
            + all.filter { !order.contains($0.id) }
    }
}

/// Each agent's conversation map, located by the host in that agent's
/// scrollback (CONTEXT-96). A paired device holds only the rows it has loaded.
@MainActor @Observable
final class MobileConversationMaps {
    private(set) var maps: [String: ScrollbackMap] = [:]

    func load(sessions: [String], messages: [ScrollbackMap.Message], host: Host, worktree: String,
              coordinator: RemoteConnectionCoordinator?) async {
        maps = maps.filter { sessions.contains($0.key) }
        guard let coordinator, !messages.isEmpty else { maps = [:]; return }
        let sent = messages.map(\.forLocating)
        for session in sessions {
            guard !Task.isCancelled else { return }
            // An older host answers with an error; the card then shows no map.
            let response = try? await coordinator.sendWorktreeManagement(
                .conversationMap(worktreeID: worktree, paneID: session, messages: sent), to: host)
            guard !Task.isCancelled else { return }
            if case .conversationMap(let map)? = response { maps[session] = map } else { maps[session] = nil }
        }
    }
}

/// Scrolls the agent a tile rail just put on stage to the message it
/// pointed at, once the staged terminal has mounted and loaded it (CONTEXT-57.15).
@MainActor
enum MobileGalleryJump {
    private static var task: Task<Void, Never>?

    static func reveal(_ eventID: String, in session: String, context: SidebarWorktreeContext) {
        let messages = ScrollbackMap.messages(in: WorktreeTimeline(context))
        task?.cancel()
        task = Task {
            _ = await StagedMessageReveal.reveal {
                guard let container = MobileTerminalRegistry.shared.container(for: session) else { return false }
                // The staged map also holds marks located by recovery, which the timeline alone cannot place.
                if let row = container.scrollbackMapModel.map?.row(for: eventID) {
                    container.scrollbackMapModel.scroll(toRow: row)
                    return true
                }
                return await container.reveal(eventID: eventID, messages: messages)
            }
        }
    }
}

/// One agent's card on iPad and iPhone (LAYOUT-2.269). Its conversation map
/// comes from the host, which holds the agent's whole scrollback (CONTEXT-96).
struct MobileGalleryTile: View {
    let agent: MobileGalleryAgent
    let isOnStage: Bool
    let map: ScrollbackMap?
    let entries: [String: ScrollbackMapEntry]
    var forge: [ForgeEvent] = []
    let theme: GhosttyThemeColors
    var depth = 0
    var bodyHeight: CGFloat = 150
    /// The agent's Chat / Terminal toggle, where the card is its home.
    var chatSwitch: AnyView? = nil
    var request: AnyView? = nil
    let onSelect: () -> Void

    var body: some View {
        AgentCard(title: agent.title, provider: agent.provider, status: agent.status, role: agent.role,
                  startedBy: agent.startedBy, isOnStage: isOnStage, depth: depth,
                  foreground: theme.foreground, background: theme.background, bodyHeight: bodyHeight,
                  decorateBody: { body in AnyView(Button(action: onSelect) { body }.buttonStyle(.plain)) },
                  map: map.flatMap { AgentCard.hasLocatedMessages($0) ? $0 : nil }.map { AnyView(ConversationMapSketch(map: $0, entries: entries, forge: forge, foreground: theme.foreground)) },
                  accessory: chatSwitch, footer: request)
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
    /// Session and message of a tile rail jump.
    let onJump: (String, String) -> Void
    let onNewAgent: (String) -> Void
    /// Dragging a tile before or after another reorders the gallery, where supported.
    var onMove: ((String, String, Bool) -> Void)? = nil
    /// An agent's Chat / Terminal toggle, where its card is the toggle's home.
    var chatSwitch: (String) -> AnyView? = { _ in nil }

    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @State private var maps = MobileConversationMaps()
    @AppStorage(AgentGalleryFinished.expandedKey) private var showsFinished = false

    /// In the iPad's column the tile is a row, as on the Mac; in the phone's grid it fills a cell.
    private var newAgentHeight: CGFloat { columns == 1 ? 44 : tileSize.height }
    /// The agents whose cards draw the worktree's conversation, in card order.
    private var mappedSessions: [String] { agents.map(\.id).filter(context.scrollbackPaneIDs.contains) }
    private var messages: [ScrollbackMap.Message] { ScrollbackMap.messages(in: WorktreeTimeline(context)) }

    var body: some View {
        let grid = Array(repeating: GridItem(.fixed(tileSize.width), spacing: 10), count: columns)
        let split = AgentGalleryFinished.split(agents) { $0.status }
        let entries = ScrollbackMapEntry.entries(in: WorktreeTimeline(context))
        let byID = Dictionary(split.active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        LazyVGrid(columns: grid, spacing: 10) {
            ForEach(AgentCardTree.ordered(split.active.map(\.id)) { byID[$0]?.parentID }, id: \.id) { entry in
                // A grid of several columns cannot indent: order and the starter's name show the nesting.
                if let agent = byID[entry.id] { tile(agent, depth: columns == 1 ? entry.depth : 0, finished: false, entries: entries) }
            }
            MobileNewAgentMenu(host: host, worktree: worktree.path, onSelect: onNewAgent,
                               label: AnyView(AgentGalleryEmptyTile(worktreePath: worktree.path, foreground: theme.foreground)
                                   .frame(width: tileSize.width, height: newAgentHeight)))
                .frame(width: tileSize.width, height: newAgentHeight)
                .accessibilityIdentifier("workspace.gallery.newAgent")
            if !split.finished.isEmpty {
                Section {
                    if showsFinished { ForEach(split.finished) { tile($0, depth: 0, finished: true, entries: entries) } }
                } header: {
                    AgentGalleryFinishedHeader(count: split.finished.count, isExpanded: $showsFinished,
                                               foreground: theme.foreground)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("workspace.gallery.finished")
                }
            }
        }
        .task(id: MapKey(host: host.id, worktree: worktree.path, sessions: mappedSessions, messages: messages)) {
            await maps.load(sessions: mappedSessions, messages: messages, host: host, worktree: worktree.path, coordinator: coordinator)
        }
    }

    @ViewBuilder private func tile(_ agent: MobileGalleryAgent, depth: Int, finished: Bool, entries: [String: ScrollbackMapEntry]) -> some View {
        MobileGalleryTile(agent: agent, isOnStage: onStage.contains(agent.id),
            map: maps.maps[agent.id], entries: entries,
            forge: context.worktree.sidebar?.history?.forgeEvents ?? [], theme: theme,
            depth: depth, bodyHeight: tileSize.height,
            chatSwitch: finished || !agent.offersChat ? nil : chatSwitch(agent.id),
            request: finished ? nil : AgentCardRequest(context: context, session: agent.id, foreground: theme.foreground).map { AnyView($0) },
            onSelect: { onSelect(agent.id) })
        .frame(width: tileSize.width)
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

    private struct MapKey: Equatable { let host: UUID; let worktree: String; let sessions: [String]; let messages: [ScrollbackMap.Message] }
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
    let onJump: (String, String) -> Void
    let onNewAgent: (String) -> Void
    let onMove: (String, String, Bool) -> Void
    var chatSwitch: (String) -> AnyView? = { _ in nil }

    var body: some View {
        VStack(spacing: 0) {
            // The toolbar's sidebar button hides the column (IPAD-1.41).
            Text("Agents").font(.footnote.weight(.semibold)).foregroundStyle(theme.foreground.opacity(0.55))
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .padding(.leading, 12)
            // Tiles scroll unclipped so rail cards can spill out; they pass under the header.
            .background { theme.background.overlay(theme.foreground.opacity(0.03)) }
            .zIndex(1)
            ScrollView(.vertical) {
                VStack(spacing: 10) {
                    if let brief = context.brief { WorktreePurposeBlock(brief: brief, foreground: theme.foreground) }
                    MobileAgentGalleryGrid(host: host, worktree: worktree, context: context, agents: agents, onStage: onStage,
                        columns: 1, tileSize: CGSize(width: Self.width - 20, height: 150), theme: theme,
                        onSelect: onSelect, onJump: onJump, onNewAgent: onNewAgent, onMove: onMove, chatSwitch: chatSwitch)
                }
                .padding(.horizontal, 10).padding(.bottom, 10)
            }
            .scrollClipDisabled()
        }
        .frame(width: Self.width)
        .background { theme.background.overlay(theme.foreground.opacity(0.03)) }
        .overlay(alignment: .leading) { theme.foreground.opacity(0.08).frame(width: 1) }
    }
}

/// The phone's sidebar: the worktree's purpose and a card for every agent, in a
/// drawer from the trailing edge as on the iPad and the Mac (IOS-13.35).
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
                if let onOpenTerminal {
                    Button(action: onOpenTerminal) { Image(systemName: "apple.terminal").frame(width: 44, height: 44) }
                        .accessibilityLabel("Terminal").accessibilityIdentifier("workspace.terminal.open")
                }
                Button(action: onClose) { Image(systemName: "sidebar.right").frame(width: 44, height: 44) }
                    .accessibilityLabel("Hide agents and context").accessibilityIdentifier("worktree.context.close")
            }
            .buttonStyle(.plain)
            .padding(.leading, 14).padding(.trailing, 4)
            // Cards scroll unclipped so rail cards can spill out; they pass under the header.
            .background(theme.background)
            .zIndex(1)
            GeometryReader { geometry in
                ScrollView(.vertical) {
                    VStack(spacing: 10) {
                        if let brief = context.brief { WorktreePurposeBlock(brief: brief, foreground: theme.foreground) }
                        MobileAgentGalleryGrid(host: host, worktree: worktree, context: context,
                            agents: MobileGalleryAgent.agents(in: worktree, context: context), onStage: [stagedSession],
                            columns: 1, tileSize: CGSize(width: max(0, geometry.size.width - 24), height: 150), theme: theme,
                            onSelect: onSelect, onJump: { session, eventID in
                                onSelect(session)
                                MobileGalleryJump.reveal(eventID, in: session, context: context)
                            }, onNewAgent: onNewAgent)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                }
                .scrollClipDisabled()
            }
        }
        .foregroundStyle(theme.foreground)
        .background(theme.background.ignoresSafeArea())
    }
}
#endif
