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
                    result: agent.result, statusLabel: AgentAssignmentStatus(agent: agent, needsInput: needsInput).label),
                role: agent.role, parentID: parent?.presentationSessionName, startedBy: agent.startedBy,
                offersChat: agent.chatAvailable == true)
        }
        guard let order else { return all }
        return order.compactMap { session in all.first { $0.id == session } }
            + all.filter { !order.contains($0.id) }
    }
}

/// Owns the watch-only preview clients and the host's terminal config for
/// the tiles on screen. Tiles attach in the preview role, so they never
/// resize a terminal or take display ownership.
@MainActor @Observable
final class MobileGalleryPreviews {
    private(set) var baseConfig: String?
    private(set) var preferredStyle: UIUserInterfaceStyle = .unspecified
    private var pool: PanePreviewClientPool<SessionClient>?
    private var hostID: UUID?

    func client(for session: String) -> SessionClient? { pool?.clients[session] }

    func loadConfig(host: Host, coordinator: RemoteConnectionCoordinator?) async {
        guard baseConfig == nil || hostID != host.id else { return }
        let text = await coordinator?.presentation(for: host)?.ghosttyConfig
        guard !Task.isCancelled else { return }
        preferredStyle = GhosttyConfigFetcher.preferredInterfaceStyle(for: text)
        baseConfig = text ?? ""
    }

    func keepLive(_ sessions: [String], host: Host, coordinator: RemoteConnectionCoordinator?) {
        if hostID != host.id {
            pool?.stopAll()
            pool = nil
            hostID = host.id
        }
        if pool == nil {
            // Resolve the connection on every dial, as the worktree detail's previews do.
            pool = PanePreviewClientPool { sessionName in
                SessionClient.live(sessionName: sessionName, role: .preview,
                    remoteConnectionProvider: makeRemoteConnectionProvider(coordinator: coordinator, host: host, sessionName: sessionName))
            }
        }
        pool?.update(sessions: sessions)
        pool?.resumeAll()
    }

    func suspend() { pool?.suspendAll() }
    func stop() { pool?.stopAll(); pool = nil }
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
/// is read from a watch-only terminal that stays mounted but unseen, since a
/// map needs a terminal's rows.
struct MobileGalleryTile: View {
    let agent: MobileGalleryAgent
    let isOnStage: Bool
    let client: SessionClient?
    let previews: MobileGalleryPreviews
    let timeline: WorktreeTimeline?
    /// A paired Codex agent's marks come from its recovered conversation, as on the stage.
    var recovery: ScrollbackMapRecovery? = nil
    var forge: [ForgeEvent] = []
    let theme: GhosttyThemeColors
    var depth = 0
    var bodyHeight: CGFloat = 150
    /// The agent's Chat / Terminal toggle, where the card is its home.
    var chatSwitch: AnyView? = nil
    var request: AnyView? = nil
    let onSelect: () -> Void
    /// The preview's map, which holds its terminal weakly; the card keeps no
    /// reference to the container itself.
    @State private var mapModel: ScrollbackMapModel?

    var body: some View {
        AgentCard(title: agent.title, provider: agent.provider, status: agent.status, role: agent.role,
                  startedBy: agent.startedBy, isOnStage: isOnStage, depth: depth,
                  foreground: theme.foreground, background: theme.background, bodyHeight: bodyHeight,
                  decorateBody: { body in AnyView(Button(action: onSelect) { body }.buttonStyle(.plain)) },
                  map: client.map { client in
                      AnyView(ZStack {
                          MobileTerminalPreview(client: client, baseConfig: previews.baseConfig,
                                                preferredInterfaceStyle: previews.preferredStyle,
                                                onContainer: { captured in
                                                    // Called from makeUIView: state changes wait for the update to finish.
                                                    let model = captured.scrollbackMapModel
                                                    DispatchQueue.main.async { if mapModel !== model { mapModel = model } }
                                                })
                              .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
                          if let mapModel, let timeline {
                              ConversationMapCanvas(model: mapModel, timeline: timeline, recovery: recovery, forge: forge,
                                                    foreground: theme.foreground, pointer: nil, onHover: { _ in })
                          }
                      })
                  },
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
    /// At most this many tiles show a live terminal at once (IOS-13.33).
    var liveLimit = 4
    let onSelect: (String) -> Void
    /// Session and message of a tile rail jump.
    let onJump: (String, String) -> Void
    let onNewAgent: (String) -> Void
    /// Dragging a tile before or after another reorders the gallery, where supported.
    var onMove: ((String, String, Bool) -> Void)? = nil
    /// An agent's Chat / Terminal toggle, where its card is the toggle's home.
    var chatSwitch: (String) -> AnyView? = { _ in nil }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.biometricGate) private var gate
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @State private var previews = MobileGalleryPreviews()
    @State private var visible: Set<String> = []
    @AppStorage(AgentGalleryFinished.expandedKey) private var showsFinished = false

    /// In the iPad's column the tile is a row, as on the Mac; in the phone's grid it fills a cell.
    private var newAgentHeight: CGFloat { columns == 1 ? 44 : tileSize.height }
    private var isReady: Bool { LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked) }
    private var liveSessions: [String] {
        let live = agents.filter { !$0.status.isDimmed }.map(\.id)
        return AgentGalleryPreviewBudget.live(sessions: live, visible: visible, limit: liveLimit)
    }

    var body: some View {
        let grid = Array(repeating: GridItem(.fixed(tileSize.width), spacing: 10), count: columns)
        let split = AgentGalleryFinished.split(agents) { $0.status }
        let byID = Dictionary(split.active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        LazyVGrid(columns: grid, spacing: 10) {
            ForEach(AgentCardTree.ordered(split.active.map(\.id)) { byID[$0]?.parentID }, id: \.id) { entry in
                // A grid of several columns cannot indent: order and the starter's name show the nesting.
                if let agent = byID[entry.id] { tile(agent, depth: columns == 1 ? entry.depth : 0, finished: false) }
            }
            MobileNewAgentMenu(host: host, worktree: worktree.path, onSelect: onNewAgent,
                               label: AnyView(AgentGalleryEmptyTile(worktreePath: worktree.path, foreground: theme.foreground)
                                   .frame(width: tileSize.width, height: newAgentHeight)))
                .frame(width: tileSize.width, height: newAgentHeight)
                .accessibilityIdentifier("workspace.gallery.newAgent")
            if !split.finished.isEmpty {
                Section {
                    if showsFinished { ForEach(split.finished) { tile($0, depth: 0, finished: true) } }
                } header: {
                    AgentGalleryFinishedHeader(count: split.finished.count, isExpanded: $showsFinished,
                                               foreground: theme.foreground)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("workspace.gallery.finished")
                }
            }
        }
        .task(id: host.id) { await previews.loadConfig(host: host, coordinator: coordinator) }
        .task(id: LiveKey(sessions: liveSessions, isReady: isReady, suspended: LiveSessionReadiness.shouldSuspendTransport(scene: scenePhase))) {
            if LiveSessionReadiness.shouldSuspendTransport(scene: scenePhase) { previews.suspend(); return }
            guard isReady else { return }
            previews.keepLive(liveSessions, host: host, coordinator: coordinator)
        }
        .onDisappear { previews.stop() }
    }

    @ViewBuilder private func tile(_ agent: MobileGalleryAgent, depth: Int, finished: Bool) -> some View {
        let recovery = ScrollbackMapRecovery.pairedCodex(worktree.agents?.first { $0.presentationSessionName == agent.id })
        MobileGalleryTile(agent: agent, isOnStage: onStage.contains(agent.id),
            client: liveSessions.contains(agent.id) ? previews.client(for: agent.id) : nil,
            previews: previews,
            timeline: context.scrollbackPaneIDs.contains(agent.id) || recovery != nil ? WorktreeTimeline(context) : nil,
            recovery: recovery, forge: context.worktree.sidebar?.history?.forgeEvents ?? [], theme: theme,
            depth: depth, bodyHeight: tileSize.height,
            chatSwitch: finished || !agent.offersChat ? nil : chatSwitch(agent.id),
            request: finished ? nil : AgentCardRequest(context: context, session: agent.id, foreground: theme.foreground).map { AnyView($0) },
            onSelect: { onSelect(agent.id) })
        .frame(width: tileSize.width)
        .accessibilityAction { onSelect(agent.id) }
        .accessibilityIdentifier("workspace.gallery.tile.\(agent.id)")
        .modifier(MobileGalleryReorder(session: agent.id, onMove: onMove.map { move in
            { source, target, after in
                guard AgentCardTree.canMove(source, relativeTo: target, parent: { id in agents.first { $0.id == id }?.parentID }) else { return }
                move(source, target, after)
            }
        }))
        .onAppear { visible.insert(agent.id) }
        .onDisappear { visible.remove(agent.id) }
    }

    private struct LiveKey: Hashable { let sessions: [String]; let isReady: Bool; let suspended: Bool }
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
    static let width: CGFloat = 240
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
    let onCollapse: () -> Void
    var chatSwitch: (String) -> AnyView? = { _ in nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Agents").font(.footnote.weight(.semibold)).foregroundStyle(theme.foreground.opacity(0.55))
                Spacer()
                Button(action: onCollapse) { Image(systemName: "sidebar.trailing").frame(width: 44, height: 44) }
                    .buttonStyle(.plain).foregroundStyle(theme.foreground.opacity(0.6))
                    .accessibilityLabel("Hide agents")
            }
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
        .background(theme.foreground.opacity(0.03))
        .overlay(alignment: .leading) { theme.foreground.opacity(0.08).frame(width: 1) }
    }
}

/// The phone's gallery: every agent, two by two or two stacked, filling the
/// screen (IOS-13.32). Typing happens only on the stage, so tiles are watch-only.
struct MobileAgentGalleryScreen: View {
    let host: Host
    let worktree: WorktreePanes
    let context: SidebarWorktreeContext
    let stagedSession: String
    let theme: GhosttyThemeColors
    let onSelect: (String) -> Void
    let onNewAgent: (String) -> Void
    var onOpenTerminal: (() -> Void)? = nil
    let onClose: () -> Void
    @Environment(\.openWorktreeContext) private var openContext

    @AppStorage("workspace.iphone.gallery.density") private var densityValue = AgentGalleryDensity.four.rawValue
    private var density: AgentGalleryDensity { AgentGalleryDensity(rawValue: densityValue) ?? .four }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button(action: onClose) { Image(systemName: "chevron.down").frame(width: 44, height: 44) }
                    .accessibilityLabel("Back to the terminal")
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
                if let openContext {
                    Button { onClose(); openContext() } label: { Image(systemName: "info.circle").frame(width: 44, height: 44) }
                        .accessibilityLabel("About this worktree").accessibilityIdentifier("workspace.about.open")
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            // Tiles scroll unclipped so rail cards can spill out; they pass under the header.
            .background(theme.background)
            .zIndex(1)
            GeometryReader { geometry in
                let size = density.tileSize(in: CGSize(width: geometry.size.width - 24, height: geometry.size.height - 12),
                                            spacing: 10)
                ScrollView(.vertical) {
                    if let brief = context.brief {
                        WorktreePurposeBlock(brief: brief, foreground: theme.foreground)
                            .padding(.horizontal, 12).padding(.top, 6)
                    }
                    MobileAgentGalleryGrid(host: host, worktree: worktree, context: context,
                        agents: MobileGalleryAgent.agents(in: worktree, context: context), onStage: [stagedSession],
                        columns: density.columns, tileSize: size, theme: theme,
                        onSelect: onSelect, onJump: { session, eventID in
                            onSelect(session)
                            MobileGalleryJump.reveal(eventID, in: session, context: context)
                        }, onNewAgent: onNewAgent)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .animation(.snappy, value: densityValue)
                }
                .scrollClipDisabled()
                .simultaneousGesture(MagnifyGesture().onEnded { value in
                    densityValue = density.after(pinchScale: value.magnification).rawValue
                })
            }
        }
        .foregroundStyle(theme.foreground)
        .background(theme.background.ignoresSafeArea())
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
    }
}
#endif
