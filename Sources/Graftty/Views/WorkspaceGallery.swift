import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI

/// The right-hand column beside a workspace: the worktree's panel and its agent cards.
enum WorkspaceGalleryColumn {
    static let galleryWidth: CGFloat = 220
    /// How narrow and how wide the user can drag the column (LAYOUT-2.260).
    static let widthRange: ClosedRange<CGFloat> = 180...600
    static let galleryWidthKey = "workspaceColumnWidth.gallery"

    static func width(showsGallery: Bool, galleryWidth: CGFloat = galleryWidth) -> CGFloat? {
        showsGallery ? galleryWidth : nil
    }

    /// `translation` is the drag of the column's leading edge: leftward widens.
    static func resized(_ width: CGFloat, by translation: CGFloat) -> CGFloat {
        min(max(width - translation, widthRange.lowerBound), widthRange.upperBound)
    }
}

/// The agents column, whose leading edge drags to resize it (LAYOUT-2.260).
struct WorkspaceRightColumn<Gallery: View>: View {
    let showsGallery: Bool
    @ViewBuilder let gallery: () -> Gallery
    @AppStorage(WorkspaceGalleryColumn.galleryWidthKey) private var galleryWidth = Double(WorkspaceGalleryColumn.galleryWidth)
    @State private var resizeStart: CGFloat?
    @State private var pushedResizeCursor = false

    /// Balanced, so a column removed under the pointer leaves no cursor behind.
    private func setResizeCursor(_ shown: Bool) {
        guard shown != pushedResizeCursor else { return }
        pushedResizeCursor = shown
        if shown { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
    }

    var body: some View {
        if let stored = WorkspaceGalleryColumn.width(showsGallery: showsGallery, galleryWidth: galleryWidth) {
            let width = WorkspaceGalleryColumn.resized(stored, by: 0)
            gallery()
                .frame(width: width)
                .overlay(alignment: .leading) {
                    Color.clear.frame(width: 7).contentShape(Rectangle())
                        .onHover { setResizeCursor($0) }
                        .onDisappear { setResizeCursor(false) }
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = resizeStart ?? width
                                resizeStart = start
                                galleryWidth = Double(WorkspaceGalleryColumn.resized(start, by: value.translation.width))
                            }
                            .onEnded { _ in resizeStart = nil })
                        .offset(x: -3)
                        .help("Drag to resize")
                        .accessibilityLabel("Agents column width")
                }
                // Above the stage, so a milestone's detail can spill over it.
                .zIndex(1)
        }
    }
}

/// One agent's tile, as the gallery needs it.
/// Scrolls the agent a card just put on stage to the step it pointed
/// at (CONTEXT-57.15). Staging can resize the terminal and reflow its rows,
/// so the jump finds the message again once the staged surface has settled.
@MainActor
enum MacGalleryJump {
    private static var task: Task<Void, Never>?

    /// Resolves a clicked milestone against the agent's scrollback map and scrolls there (LAYOUT-2.301).
    static func revealMilestone(_ milestone: AgentMilestone, timeline: WorktreeTimeline?, handle: @escaping @MainActor () -> SurfaceHandle?) {
        guard let timeline else { return }
        let messages = ScrollbackMap.messages(in: timeline)
        let entries = ScrollbackMapEntry.entries(in: timeline)
        task?.cancel()
        task = Task {
            _ = await StagedMessageReveal.reveal {
                guard let handle = handle() else { return false }
                var map = handle.scrollbackMapModel.map
                if map == nil { map = await handle.scrollbackMap(for: messages) }
                guard let anchor = AgentMilestoneJump.anchor(for: milestone, map: map, entries: entries),
                      let baseRow = map?.row(for: anchor.eventID) else { return false }
                handle.scroll(toRow: baseRow + anchor.offset)
                return true
            }
        }
    }
}

/// Shows a message from the Context in its agent's terminal. An agent whose
/// terminal is not on screen opens first. In Chat mode it opens as a visit,
/// which leaves the mode alone.
@MainActor
enum MacMessageReveal {
    /// Opens the agent, on this Mac or on a saved one. Nil when the agent is
    /// gone, or its Mac is no longer saved: the same path could open a worktree here.
    static func opener(agentID: String?, worktreePath: String, remoteIdentity: RemoteMacIdentity?, savedMacs: [RemoteMac],
                       open: @escaping (SidebarAgentSelection) -> Void) -> (() -> Void)? {
        let mac = savedMacs.first { RemoteMacIdentity($0) == remoteIdentity }
        guard let agentID, mac != nil || remoteIdentity == nil else { return nil }
        return { open(.init(remoteMac: mac, worktreePath: worktreePath, agentID: agentID)) }
    }

    /// `chatTab` is the agent's tab while it shows Chat, and `openAgent` puts
    /// it on `window`'s stage. Nil when no agent is left to open.
    static func reveal(_ request: TerminalRevealRequest, chatTab: AgentTabKey?, views: AgentViewStore, window: UUID,
                       openAgent: (() -> Void)?, terminal: () -> (scrollback: any TerminalScrollback, isOnScreen: Bool)?) async -> Bool {
        let current = terminal()
        guard let openAgent, chatTab != nil || current?.isOnScreen != true else {
            return await current?.scrollback.reveal(eventID: request.eventID, messages: request.messages) ?? false
        }
        if let chatTab { views.visit(chatTab, reason: .chosen, needsInput: false, opening: window) }
        openAgent()
        return await StagedMessageReveal.reveal(request) {
            guard let terminal = terminal(), terminal.isOnScreen else { return nil }
            return terminal.scrollback
        }
    }
}

struct WorkspaceGalleryTileModel: Identifiable {
    /// The drag payload and the key the callbacks receive.
    let id: String
    /// Looked up when drawn, not when the card is built: a surface created
    /// later, as at launch, changes nothing the gallery observes (LAYOUT-2.258).
    let handle: @MainActor () -> SurfaceHandle?
    let title: String
    var agentName: String? = nil
    let provider: String?
    var isPrimary: Bool = false
    let status: AgentTileStatus
    let isOnStage: Bool
    let scrollback: AgentScrollbackMap?
    var milestones: [AgentMilestone] = []
    var role: String? = nil
    var requestedModel: String? = nil
    var startedBy: String? = nil
    /// The id of the card this one sits under.
    var parentID: String? = nil
    /// What the agent is asking, with its background and options.
    var request: AnyView? = nil
    /// The terminal session whose requests this card shows.
    var session: String? = nil
    var openAgentLink: (@MainActor (URL) -> Void)?
    /// The agent's id and the name its host keeps for it, and where this Mac's own generated name goes.
    var nameKey: String? = nil
    var hostName: String? = nil
    var onSuggestName: ((String) -> Void)? = nil
}

/// The worktree's purpose above every agent in it as a card, each under the
/// agent that started it, with an empty tile at the end for starting another.
struct WorkspaceGallery<NewAgent: View, TileMenu: View>: View {
    let tiles: [WorkspaceGalleryTileModel]
    let theme: GhosttyTheme
    var purpose: AnyView? = nil
    /// Unread results that no card can show.
    var notices: AnyView? = nil
    let onStage: (String) -> Void
    /// A card's id and clicked milestone (LAYOUT-2.301).
    var onJumpMilestone: ((String, AgentMilestone) -> Void)? = nil
    let onMove: (String, String, Bool) -> Void
    @ViewBuilder let newAgent: () -> NewAgent
    @ViewBuilder let tileMenu: (String) -> TileMenu
    @State private var hoveredMilestone: (card: String, milestone: AgentMilestone)?
    @AppStorage(AgentGalleryFinished.expandedKey) private var showsFinished = false

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 10) {
                let split = AgentGalleryFinished.split(tiles) { $0.status }
                let finished = AgentGalleryFinished.awaitingReview(split.finished) { $0.request != nil }
                if let purpose { purpose }
                if let notices { notices }
                AgentsSectionHeader(agents: split.active.count,
                                    waiting: split.active.count { $0.request != nil } + finished.awaiting.count + (notices == nil ? 0 : 1),
                                    foreground: theme.foreground)
                let byID = Dictionary(split.active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                ForEach(AgentCardTree.ordered(split.active.map(\.id)) { byID[$0]?.parentID }, id: \.id) { entry in
                    if let tile = byID[entry.id] { card(tile, depth: entry.depth, finished: false) }
                }
                ForEach(finished.awaiting) { card($0, depth: 0, finished: true) }
                newAgent()
                    .frame(height: 44)
                if !finished.folded.isEmpty {
                    AgentGalleryFinishedHeader(count: finished.folded.count, isExpanded: $showsFinished,
                                               foreground: theme.foreground)
                    if showsFinished { ForEach(finished.folded) { card($0, depth: 0, finished: true) } }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 10)
        }
        // Message previews extend past the cards, over the stage.
        .scrollClipDisabled()
        // The worktree's colour runs on from the header above the column's 3% tint (LAYOUT-2.265).
        .worktreeColumnWash()
        .background(theme.foreground.opacity(0.03))
        .overlay(alignment: .leading) { theme.foreground.opacity(0.08).frame(width: 1) }
    }

    private func parent(_ id: String) -> String? { tiles.first { $0.id == id }?.parentID }

    private func card(_ tile: WorkspaceGalleryTileModel, depth: Int, finished: Bool) -> some View {
        let milestone = hoveredMilestone?.card == tile.id ? hoveredMilestone?.milestone : nil
        return AgentCard(title: tile.title, agentName: tile.agentName, provider: tile.provider,
                         isPrimary: tile.isPrimary, status: tile.status, role: tile.role,
                         requestedModel: tile.requestedModel, startedBy: tile.startedBy, isOnStage: tile.isOnStage, depth: depth,
                         foreground: theme.foreground, background: theme.background,
                         decorateBody: { body in
                             AnyView(body.workspaceTabDragSource(tile.id, onSelect: { onStage(tile.id) }))
                         },
                         milestones: finished ? [] : tile.milestones,
                         onSelectMilestone: { step in
                             if let onJumpMilestone { onJumpMilestone(tile.id, step) } else { onStage(tile.id) }
                         },
                         onHoverMilestone: { step in
                             if let step { hoveredMilestone = (tile.id, step) }
                             else if hoveredMilestone?.card == tile.id { hoveredMilestone = nil }
                         },
                         footer: tile.request,
                         nameKey: tile.nameKey, hostName: tile.hostName, onSuggestName: tile.onSuggestName)
        // The card is a native click and drag source with no press of its own for VoiceOver.
        .contextMenu { tileMenu(tile.id) }
        .accessibilityAction { onStage(tile.id) }
        .modifier(WorkspaceTabDropTarget(vertical: true) { source, after in
            let active = AgentGalleryFinished.split(tiles) { $0.status }.active.map(\.id)
            guard AgentCardTree.canMove(source, relativeTo: tile.id, among: active, parent: parent) else { return }
            onMove(source, tile.id, after)
        })
        .overlay(alignment: .topLeading) {
            if let milestone {
                AgentMilestonePopout(milestone: milestone, canJump: tile.scrollback != nil && (milestone.eventID != nil || milestone.timestamp != nil),
                                     foreground: theme.foreground, background: theme.background)
                    .frame(width: 268)
                    .offset(x: -276, y: 12)
            }
        }
        .transformEnvironment(\.openURL) { action in
            if let open = tile.openAgentLink { action = .agentLinkAction(open) }
        }
        // A card showing a preview draws above the next, which the preview can overlap.
        .zIndex(milestone == nil ? 0 : 1)
    }
}

/// A live input request, floating over the top of a stage pane.
struct StagePaneTopControls: View {
    let banner: AnyView

    var body: some View {
        HStack(alignment: .top, spacing: 8) { banner }
    }
}

/// @spec LAYOUT-2.311
/// The gallery's new-agent tile as a menu. A menu at its natural size is as wide as its whole
/// label, so a long worktree name would widen the column's content past the column.
enum WorkspaceGalleryNewAgent {
    static func tile(_ menu: some View) -> some View {
        // The plain button style draws the tile's own outline and lets its name shorten.
        menu.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).frame(maxWidth: .infinity)
    }
}
