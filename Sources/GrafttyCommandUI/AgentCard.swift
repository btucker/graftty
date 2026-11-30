import SwiftUI
import GrafttyProtocol

/// @spec LAYOUT-2.269
/// One agent in the worktree sidebar: its clean handle, state and role above a chronological milestone stepper (or legacy map), with requests at its foot.
public struct AgentCard: View {
    public static var cornerRadius: CGFloat { 7 }
    public static var indent: CGFloat { 12 }

    let title: String
    let agentName: String?
    let provider: String?
    let isPrimary: Bool
    let status: AgentTileStatus
    let role: String?
    /// Shown on a card with no parent card above it.
    let startedBy: String?
    let isOnStage: Bool
    let depth: Int
    let foreground: Color
    let background: Color
    let bodyHeight: CGFloat?
    let decorateBody: (AnyView) -> AnyView
    let milestones: [AgentMilestone]
    let onSelectMilestone: ((AgentMilestone) -> Void)?
    let onHoverMilestone: ((AgentMilestone?) -> Void)?
    let map: AnyView?
    let accessory: AnyView?
    let footer: AnyView?

    /// `decorateBody` wraps the header and body, not the accessory or footer, so
    /// their controls never compete with the card's click and drag.
    public init(title: String, agentName: String? = nil, provider: String?, isPrimary: Bool = false,
                status: AgentTileStatus, role: String?, startedBy: String? = nil,
                isOnStage: Bool, depth: Int = 0, foreground: Color, background: Color,
                bodyHeight: CGFloat? = nil,
                decorateBody: @escaping (AnyView) -> AnyView = { $0 },
                milestones: [AgentMilestone] = [],
                onSelectMilestone: ((AgentMilestone) -> Void)? = nil,
                onHoverMilestone: ((AgentMilestone?) -> Void)? = nil,
                map: AnyView? = nil, accessory: AnyView? = nil, footer: AnyView? = nil) {
        self.title = title; self.agentName = agentName; self.provider = provider; self.isPrimary = isPrimary
        self.status = status; self.role = role; self.startedBy = startedBy
        self.isOnStage = isOnStage; self.depth = depth; self.foreground = foreground; self.background = background
        self.bodyHeight = bodyHeight; self.decorateBody = decorateBody
        self.milestones = milestones; self.onSelectMilestone = onSelectMilestone; self.onHoverMilestone = onHoverMilestone
        self.map = map; self.accessory = accessory; self.footer = footer
    }

    /// The second line under the name: the role, else what a finished agent left.
    static func detail(role: String?, status: AgentTileStatus) -> String? {
        if let role, !role.isEmpty { return role }
        return status.isFinished ? status.caption : nil
    }

    /// A top-level card says what started it; a nested one sits under its starter.
    static func starterLabel(startedBy: String?, depth: Int) -> String? {
        guard depth == 0, let startedBy, !startedBy.isEmpty else { return nil }
        return "Started by \(startedBy)"
    }

    /// A finished agent shows no stepper or legacy map.
    static func showsMap(hasMap: Bool, status: AgentTileStatus) -> Bool { hasMap && !status.isFinished }

    static func showsStepper(milestones: [AgentMilestone], status: AgentTileStatus) -> Bool {
        !milestones.isEmpty && !status.isFinished
    }

    /// A map with nothing located draws nothing, so its card stays as tall as its text.
    public static func hasLocatedMessages(_ map: ScrollbackMap?) -> Bool { map?.marks.isEmpty == false }

    /// The Chat / Terminal switch's size: larger where it is touched.
    public static var accessoryWidth: CGFloat {
        #if os(iOS)
        68
        #else
        52
        #endif
    }
    public static var accessoryHeight: CGFloat {
        #if os(iOS)
        28
        #else
        20
        #endif
    }
    /// The room the name and state leave for the switch (LAYOUT-2.273).
    static func headerTrailingInset(hasAccessory: Bool) -> CGFloat { hasAccessory ? accessoryWidth + 6 : 0 }

    /// The name and role cover this much of a legacy map.
    public static var headerHeight: CGFloat { 62 }
    /// The pointer as the map sees it: over the name and role it is over no message (LAYOUT-2.274).
    public static func mapPoint(_ point: CGPoint?) -> CGPoint? {
        guard let point, point.y >= headerHeight else { return nil }
        return point
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous) }
    private var showsStepper: Bool { Self.showsStepper(milestones: milestones, status: status) }
    private var showsMap: Bool { !showsStepper && Self.showsMap(hasMap: map != nil, status: status) }

    public var body: some View {
        VStack(spacing: 0) {
            decorateBody(AnyView(cardHeader))
                .overlay(alignment: .topTrailing) { if let accessory { accessory.padding(.top, 5).padding(.trailing, 6) } }
            if showsStepper {
                AgentMilestoneStepper(milestones: milestones, foreground: foreground, background: background,
                                      onSelect: onSelectMilestone, onHover: onHoverMilestone)
                    .padding(.horizontal, 10).padding(.bottom, 9)
                    .foregroundStyle(foreground.opacity(status.isDimmed ? 0.55 : 1))
            }
            if let footer {
                foreground.opacity(0.1).frame(height: 1)
                footer
            }
        }
        .background(background, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(foreground.opacity(isOnStage ? 0.65 : 0.12), lineWidth: isOnStage ? 1.5 : 1)
                .allowsHitTesting(false)
        }
        .padding(.leading, CGFloat(min(depth, 2)) * Self.indent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(accessibilityText))
    }

    /// The card's header (and legacy map when present). Kept separate from the
    /// interactive stepper and footer so drag-source overlays and outer tap
    /// buttons never swallow milestone clicks, hover, or inline expansion.
    private var cardHeader: some View {
        let heading = AgentCardIdentity.heading(title: title, agentName: agentName, provider: provider, isPrimary: isPrimary)
        return ZStack(alignment: .topLeading) {
            if showsMap, let map {
                map
                LinearGradient(stops: [.init(color: background.opacity(0.96), location: 0),
                                       .init(color: background.opacity(0.88), location: 0.72),
                                       .init(color: background.opacity(0), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: Self.headerHeight).allowsHitTesting(false)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    AgentProviderIcon(provider: provider, size: 12).accessibilityHidden(true)
                    if !showsStepper {
                        AgentStatusDot(dot: status.dot)
                    }
                    HStack(spacing: 3) {
                        Text(heading.primary)
                            .font(.system(size: 12, weight: isOnStage ? .semibold : .medium))
                            .lineLimit(1).truncationMode(.tail)
                        if let secondary = heading.secondary {
                            Text("· \(secondary)")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(foreground.opacity(0.48))
                                .lineLimit(1).fixedSize()
                        }
                    }
                    Spacer(minLength: 4)
                    if accessory == nil || status.isFinished {
                        stateWord
                            .font(.system(size: 10.5, weight: status.dot == .asking ? .semibold : .regular))
                            .foregroundStyle(status.dot == .asking ? AgentStatusDot.asking : foreground.opacity(0.52))
                            .fixedSize()
                    }
                }
                .padding(.trailing, Self.headerTrailingInset(hasAccessory: accessory != nil))
                if let detail = Self.detail(role: role, status: status) {
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(status.isFinished ? 0.62 : 0.85))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                if let starter = Self.starterLabel(startedBy: startedBy, depth: depth) {
                    Text(starter).font(.system(size: 10.5)).foregroundStyle(foreground.opacity(0.5)).lineLimit(1)
                }
            }
            .foregroundStyle(foreground.opacity(status.isDimmed ? 0.55 : 1))
            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, showsStepper ? 6 : 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: showsMap ? bodyHeight : nil, alignment: .top)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    /// A finished card's age moves on by the minute; other cards have no clock.
    @ViewBuilder private var stateWord: some View {
        if status.finishedAt != nil {
            TimelineView(.periodic(from: .now, by: 60)) { Text(status.word(at: $0.date)) }
        } else {
            Text(status.word)
        }
    }

    private var accessibilityText: String {
        let heading = AgentCardIdentity.heading(title: title, agentName: agentName, provider: provider, isPrimary: isPrimary)
        var parts = [heading.primary, status.word(at: status.finishedAt == nil ? nil : .now)]
        if let detail = Self.detail(role: role, status: status) { parts.append(detail) }
        if isOnStage { parts.append("on stage") }
        return parts.joined(separator: ", ")
    }
}

public extension AgentTileStatus {
    /// The agent's state in a word, beside its name on a card.
    var word: String { word(at: nil) }

    /// The state word as read at `now`: a finished agent adds how long ago it finished (LAYOUT-2.276).
    func word(at now: Date?) -> String {
        if isFinished {
            guard let now, let finishedAt,
                  let age = ScrollbackMapEntry.relativeAge(since: finishedAt.timeIntervalSinceReferenceDate, at: now) else { return "finished" }
            return age == "now" ? "finished just now" : "finished \(age) ago"
        }
        switch dot {
        case .asking: return "asking you"
        case .working: return "working"
        case nil: return isDimmed ? "asleep" : "idle"
        }
    }
}

/// An agent's Chat / Terminal switch on its card: two icons, as wide as the
/// room the card's name leaves for it (LAYOUT-2.273).
public struct AgentCardChatSwitch: View {
    @Binding private var showsChat: Bool
    private let foreground: Color

    public init(showsChat: Binding<Bool>, foreground: Color) { _showsChat = showsChat; self.foreground = foreground }

    private static var terminalSymbol: String {
        #if os(iOS)
        "apple.terminal"
        #else
        "terminal"
        #endif
    }

    public var body: some View {
        HStack(spacing: 0) {
            segment("Chat", symbol: "bubble.left", chat: true)
            segment("Terminal", symbol: Self.terminalSymbol, chat: false)
        }
        .frame(width: AgentCard.accessoryWidth, height: AgentCard.accessoryHeight)
        .background(foreground.opacity(0.1), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.chat.switch")
    }

    private func segment(_ label: String, symbol: String, chat: Bool) -> some View {
        Button { showsChat = chat } label: {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                .foregroundStyle(foreground.opacity(showsChat == chat ? 1 : 0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(foreground.opacity(showsChat == chat ? 0.2 : 0), in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(showsChat == chat ? .isSelected : [])
    }
}

/// @spec LAYOUT-2.270
/// Orders agent cards so each sits under the agent that started it.
public enum AgentCardTree {
    public struct Entry<ID: Hashable>: Equatable {
        public let id: ID
        public let depth: Int
        /// The starter's id when the starter has no card in this list, as a finished one has not.
        public let orphanedFrom: ID?
    }

    public static func ordered<ID: Hashable>(_ ids: [ID], parent: (ID) -> ID?) -> [Entry<ID>] {
        let present = Set(ids)
        var children: [ID: [ID]] = [:]
        var roots: [(ID, ID?)] = []
        for id in ids {
            if let parent = parent(id), parent != id, present.contains(parent) { children[parent, default: []].append(id) }
            else { roots.append((id, parent(id))) }
        }
        var result: [Entry<ID>] = []
        var visited: Set<ID> = []
        func visit(_ id: ID, depth: Int, orphanedFrom: ID?) {
            guard visited.insert(id).inserted else { return }
            result.append(Entry(id: id, depth: min(depth, 2), orphanedFrom: orphanedFrom))
            for child in children[id] ?? [] { visit(child, depth: depth + 1, orphanedFrom: nil) }
        }
        for (id, starter) in roots { visit(id, depth: 0, orphanedFrom: starter) }
        // A cycle has no root; its members still get cards.
        for id in ids { visit(id, depth: 0, orphanedFrom: nil) }
        return result
    }

    /// Cards reorder among siblings only, so a card never leaves its starter. A card
    /// whose starter has no card among `ids` is a top-level card, as `ordered` shows it.
    public static func canMove<ID: Hashable>(_ source: ID, relativeTo target: ID, among ids: [ID], parent: (ID) -> ID?) -> Bool {
        func shown(_ id: ID) -> ID? { parent(id).flatMap { $0 != id && ids.contains($0) ? $0 : nil } }
        return source != target && shown(source) == shown(target)
    }
}
