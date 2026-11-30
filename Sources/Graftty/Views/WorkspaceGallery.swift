import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI

/// The right-hand column beside a workspace, shared by the gallery and Context
/// so that the terminal only ever gives up one column's width (LAYOUT-2.253).
enum WorkspaceGalleryColumn {
    static let galleryWidth: CGFloat = 220
    static let contextWidth: CGFloat = 360
    /// How narrow and how wide the user can drag the column (LAYOUT-2.260).
    static let widthRange: ClosedRange<CGFloat> = 180...600
    static let galleryWidthKey = "workspaceColumnWidth.gallery"
    static let contextWidthKey = "workspaceColumnWidth.context"
    static let contextMinimizedKey = "workspaceSidebar.contextMinimized"
    /// How much of the column the gallery takes above an open Context (LAYOUT-2.267).
    static func galleryMaxHeight(showsContext: Bool, contextMinimized: Bool) -> CGFloat {
        showsContext && !contextMinimized ? 320 : .infinity
    }

    static func width(showsGallery: Bool, showsContext: Bool, galleryWidth: CGFloat = galleryWidth,
                      contextWidth: CGFloat = contextWidth) -> CGFloat? {
        if showsContext { return contextWidth }
        return showsGallery ? galleryWidth : nil
    }

    /// Context takes its width only while open: minimized under the gallery, it is a bar.
    static func showsContext(hasPanel: Bool, showsGallery: Bool, contextMinimized: Bool) -> Bool {
        hasPanel && !(contextMinimized && showsGallery)
    }

    /// `translation` is the drag of the column's leading edge: leftward widens.
    static func resized(_ width: CGFloat, by translation: CGFloat) -> CGFloat {
        min(max(width - translation, widthRange.lowerBound), widthRange.upperBound)
    }

    /// Tiles keep their shape as the column widens.
    static func tileHeight(columnWidth: CGFloat, showsContext: Bool) -> CGFloat {
        (128 * columnWidth / (showsContext ? contextWidth : galleryWidth)).rounded()
    }
}

private struct WorkspaceColumnMetricsKey: EnvironmentKey {
    static let defaultValue = (width: WorkspaceGalleryColumn.galleryWidth, tileHeight: CGFloat(128))
}

extension EnvironmentValues {
    /// The right-hand column's width and the tile height that goes with it.
    var workspaceColumnMetrics: (width: CGFloat, tileHeight: CGFloat) {
        get { self[WorkspaceColumnMetricsKey.self] }
        set { self[WorkspaceColumnMetricsKey.self] = newValue }
    }
}

/// The gallery above Context in one column whose leading edge drags to resize
/// it (LAYOUT-2.253, LAYOUT-2.260).
struct WorkspaceRightColumn<Gallery: View>: View {
    let showsGallery: Bool
    let contextPanel: AnyView?
    let separator: Color
    @ViewBuilder let gallery: () -> Gallery
    @AppStorage(WorkspaceGalleryColumn.galleryWidthKey) private var galleryWidth = Double(WorkspaceGalleryColumn.galleryWidth)
    @AppStorage(WorkspaceGalleryColumn.contextWidthKey) private var contextWidth = Double(WorkspaceGalleryColumn.contextWidth)
    @AppStorage(WorkspaceGalleryColumn.contextMinimizedKey) private var contextMinimized = false
    @State private var resizeStart: CGFloat?
    @State private var pushedResizeCursor = false

    /// Balanced, so a column removed under the pointer leaves no cursor behind.
    private func setResizeCursor(_ shown: Bool) {
        guard shown != pushedResizeCursor else { return }
        pushedResizeCursor = shown
        if shown { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
    }

    /// Minimized Context: a bar at the foot of the column that opens it again.
    private var contextBar: some View {
        Button { contextMinimized = false } label: {
            HStack(spacing: 6) {
                Text("Context").font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.2").font(.system(size: 9, weight: .semibold))
            }
            .padding(.horizontal, 10).frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show context")
        .accessibilityLabel("Show context")
    }

    var body: some View {
        // Minimized Context is a bar: the column is then the gallery's own width (LAYOUT-2.260).
        let showsContext = WorkspaceGalleryColumn.showsContext(hasPanel: contextPanel != nil, showsGallery: showsGallery,
                                                               contextMinimized: contextMinimized)
        if let stored = WorkspaceGalleryColumn.width(showsGallery: showsGallery, showsContext: showsContext,
                                                     galleryWidth: galleryWidth, contextWidth: contextWidth) {
            let width = WorkspaceGalleryColumn.resized(stored, by: 0)
            VStack(spacing: 0) {
                if showsGallery {
                    gallery().frame(maxHeight: WorkspaceGalleryColumn.galleryMaxHeight(showsContext: showsContext,
                                                                                         contextMinimized: contextMinimized))
                }
                if let contextPanel {
                    if showsGallery { separator.frame(height: 1) }
                    if contextMinimized && showsGallery { contextBar.opacity(0.6) } else { contextPanel.frame(maxHeight: .infinity) }
                }
            }
            .environment(\.workspaceColumnMetrics,
                         (width, WorkspaceGalleryColumn.tileHeight(columnWidth: width, showsContext: showsContext)))
            .frame(width: width)
            // The worktree's colour runs on from the header (LAYOUT-2.265).
            .background(alignment: .top) { WorktreeColumnWash() }
            .overlay(alignment: .leading) {
                Color.clear.frame(width: 7).contentShape(Rectangle())
                    .onHover { setResizeCursor($0) }
                    .onDisappear { setResizeCursor(false) }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            let start = resizeStart ?? width
                            resizeStart = start
                            let resized = Double(WorkspaceGalleryColumn.resized(start, by: value.translation.width))
                            if showsContext { contextWidth = resized } else { galleryWidth = resized }
                        }
                        .onEnded { _ in resizeStart = nil })
                    .offset(x: -3)
                    .help("Drag to resize")
                    .accessibilityLabel("Agents column width")
            }
            // Above the stage, so tile rail cards can spill over it.
            .zIndex(1)
        }
    }
}

/// One agent's tile, as the gallery needs it.
/// Scrolls the agent a card just put on stage to the message it pointed
/// at (CONTEXT-57.15). Staging can resize the terminal and reflow its rows,
/// so the jump finds the message again once the staged surface has settled.
@MainActor
enum MacGalleryJump {
    private static var task: Task<Void, Never>?

    /// `offset` is rows past the message, for a landmark between two messages (CONTEXT-100).
    static func reveal(_ eventID: String, offset: Int = 0, timeline: WorktreeTimeline?, handle: @escaping @MainActor () -> SurfaceHandle?) {
        let messages = timeline.map(ScrollbackMap.messages(in:)) ?? []
        task?.cancel()
        task = Task {
            _ = await StagedMessageReveal.reveal {
                guard let handle = handle() else { return false }
                var row = handle.scrollbackMapModel.map?.row(for: eventID)
                if row == nil { row = await handle.scrollbackMap(for: messages)?.row(for: eventID) }
                guard let row else { return false }
                handle.scroll(toRow: row + offset)
                return true
            }
        }
    }

    /// Resolves a clicked milestone against the agent's scrollback map and scrolls there (LAYOUT-2.280).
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
    var startedBy: String? = nil
    /// The id of the card this one sits under.
    var parentID: String? = nil
    /// The agent's Chat / Terminal toggle, when it offers Chat.
    var chatSwitch: AnyView? = nil
    /// What the agent is asking, with its background and options.
    var request: AnyView? = nil
}

/// The worktree's purpose above every agent in it as a card, each under the
/// agent that started it, with an empty tile at the end for starting another.
struct WorkspaceGallery<NewAgent: View, TileMenu: View>: View {
    let tiles: [WorkspaceGalleryTileModel]
    let theme: GhosttyTheme
    var purpose: AnyView? = nil
    let onStage: (String) -> Void
    /// A card's id, the event ID of the message to find, and the rows past it to scroll.
    let onJump: (String, String, Int) -> Void
    /// A card's id and clicked milestone (LAYOUT-2.280).
    var onJumpMilestone: ((String, AgentMilestone) -> Void)? = nil
    let onMove: (String, String, Bool) -> Void
    @ViewBuilder let newAgent: () -> NewAgent
    @ViewBuilder let tileMenu: (String) -> TileMenu
    @State private var hovered: (card: String, block: ConversationMapBlock)?
    @State private var hoveredMilestone: (card: String, milestone: AgentMilestone)?
    @State private var pointer: (card: String, point: CGPoint)?
    @AppStorage(AgentGalleryFinished.expandedKey) private var showsFinished = false
    @Environment(\.workspaceColumnMetrics) private var column

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Agents").font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.foreground.opacity(0.55))
                Spacer()
            }
            .padding(.horizontal, 10).frame(height: 28)
            // Cards scroll unclipped so previews can spill out; they pass under the header.
            // The opaque header repeats the column's wash, which starts at the same top edge.
            .background {
                theme.background.overlay(theme.foreground.opacity(0.03))
                    .overlay(alignment: .top) { WorktreeColumnWash() }.clipped()
            }
            .zIndex(1)
            ScrollView(.vertical) {
                VStack(spacing: 10) {
                    if let purpose { purpose }
                    let split = AgentGalleryFinished.split(tiles) { $0.status }
                    let byID = Dictionary(split.active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    ForEach(AgentCardTree.ordered(split.active.map(\.id)) { byID[$0]?.parentID }, id: \.id) { entry in
                        if let tile = byID[entry.id] { card(tile, depth: entry.depth, finished: false) }
                    }
                    newAgent()
                        .frame(height: 44)
                    if !split.finished.isEmpty {
                        AgentGalleryFinishedHeader(count: split.finished.count, isExpanded: $showsFinished,
                                                   foreground: theme.foreground)
                        if showsFinished { ForEach(split.finished) { card($0, depth: 0, finished: true) } }
                    }
                }
                .padding(.horizontal, 10).padding(.bottom, 10)
            }
            // Message previews extend past the cards, over the stage.
            .scrollClipDisabled()
        }
        .background(theme.foreground.opacity(0.03))
        .overlay(alignment: .leading) { theme.foreground.opacity(0.08).frame(width: 1) }
    }

    private func parent(_ id: String) -> String? { tiles.first { $0.id == id }?.parentID }

    private func card(_ tile: WorkspaceGalleryTileModel, depth: Int, finished: Bool) -> some View {
        let block = hovered?.card == tile.id ? hovered?.block : nil
        let milestone = hoveredMilestone?.card == tile.id ? hoveredMilestone?.milestone : nil
        let usesStepper = !finished && !tile.milestones.isEmpty
        return AgentCard(title: tile.title, agentName: tile.agentName, provider: tile.provider,
                         isPrimary: tile.isPrimary, status: tile.status, role: tile.role,
                         startedBy: tile.startedBy, isOnStage: tile.isOnStage, depth: depth,
                         foreground: theme.foreground, background: theme.background,
                         bodyHeight: usesStepper ? nil : column.tileHeight,
                         decorateBody: { body in
                             AnyView(body
                                .workspaceTabDragSource(tile.id, onSelect: { select(tile.id) })
                                .onContinuousHover { phase in
                                    guard !usesStepper else { return }
                                    switch phase {
                                    case .active(let point): pointer = (tile.id, point)
                                    case .ended: if pointer?.card == tile.id { pointer = nil }
                                    }
                                })
                         },
                         milestones: finished ? [] : tile.milestones,
                         onSelectMilestone: usesStepper ? { step in
                             if let onJumpMilestone { onJumpMilestone(tile.id, step) }
                             else { onStage(tile.id) }
                         } : nil,
                         onHoverMilestone: usesStepper ? { step in
                             if let step { hoveredMilestone = (tile.id, step) }
                             else if hoveredMilestone?.card == tile.id { hoveredMilestone = nil }
                         } : nil,
                         map: usesStepper ? nil : tile.scrollback.map { scrollback in
                             AnyView(MacAgentCardMap(handle: tile.handle, scrollback: scrollback, forge: scrollback.forge, foreground: theme.foreground,
                                 pointer: pointer?.card == tile.id ? AgentCard.mapPoint(pointer?.point) : nil,
                                 onHover: { block in
                                     if let block { hovered = (tile.id, block) } else if hovered?.card == tile.id { hovered = nil }
                                 }))
                         },
                         accessory: finished ? nil : tile.chatSwitch,
                         footer: finished ? nil : tile.request)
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
            } else if let block, let handle = tile.handle() {
                ConversationMapPreview(block: block, model: handle.scrollbackMapModel, forge: tile.scrollback?.forge ?? [],
                                       foreground: theme.foreground, background: theme.background)
                    .frame(width: 260)
                    .offset(x: -268, y: max(0, block.frame.minY - 10))
            }
        }
        // A card showing a preview draws above the next, which the preview can overlap.
        .zIndex((block == nil && milestone == nil) ? 0 : 1)
    }

    /// A click on a message or landmark stages the agent and goes there; anywhere else only stages it.
    private func select(_ id: String) {
        guard let block = hovered?.card == id ? hovered?.block : nil else { return onStage(id) }
        onJump(id, block.anchor.eventID, block.anchor.offset)
    }
}

/// An agent card's conversation map. It reads the surface without mounting
/// it, so the terminal's grid never changes.
private struct MacAgentCardMap: View {
    let handle: @MainActor () -> SurfaceHandle?
    let scrollback: AgentScrollbackMap
    let forge: [ForgeEvent]
    let foreground: Color
    let pointer: CGPoint?
    let onHover: (ConversationMapBlock?) -> Void

    /// Bumped when a surface that was missing appears, which nothing the card observes reports.
    @State private var found = 0

    var body: some View {
        let _ = found
        let handle = handle()
        Group {
            if let handle {
                ConversationMapCanvas(model: handle.scrollbackMapModel, timeline: scrollback.timeline, recovery: scrollback.recovery,
                                      forge: forge, foreground: foreground, pointer: pointer, onHover: onHover)
                    .id(ObjectIdentifier(handle))
            }
        }
        // The surface can appear after the card does, as at launch. Look for it only until then.
        .task(id: handle == nil) {
            guard handle == nil else { return }
            while !Task.isCancelled, self.handle() == nil { try? await Task.sleep(for: .seconds(1)) }
            if !Task.isCancelled { found += 1 }
        }
    }
}

/// A live input request, floating over the top of a stage pane. The pane's
/// Chat / Terminal switch is on its agent's card (LAYOUT-2.257).
struct StagePaneTopControls: View {
    let banner: AnyView

    var body: some View {
        HStack(alignment: .top, spacing: 8) { banner }
    }
}
