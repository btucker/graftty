import SwiftUI
import GrafttyProtocol

/// @spec LAYOUT-2.269
/// One agent in the worktree sidebar: its name, state and role over a map of its conversation.
public struct AgentCard: View {
    public static var cornerRadius: CGFloat { 6 }
    public static var indent: CGFloat { 12 }

    let title: String
    let provider: String?
    let status: AgentTileStatus
    let role: String?
    /// Shown on a card with no parent card above it.
    let startedBy: String?
    let isOnStage: Bool
    let depth: Int
    let foreground: Color
    let background: Color
    let bodyHeight: CGFloat
    let decorateBody: (AnyView) -> AnyView
    let map: AnyView?
    let accessory: AnyView?
    let footer: AnyView?

    /// `decorateBody` wraps the name and map, not the accessory or footer, so
    /// their controls never compete with the card's click and drag.
    public init(title: String, provider: String?, status: AgentTileStatus, role: String?, startedBy: String? = nil,
                isOnStage: Bool, depth: Int = 0, foreground: Color, background: Color, bodyHeight: CGFloat,
                decorateBody: @escaping (AnyView) -> AnyView = { $0 },
                map: AnyView? = nil, accessory: AnyView? = nil, footer: AnyView? = nil) {
        self.title = title; self.provider = provider; self.status = status; self.role = role; self.startedBy = startedBy
        self.isOnStage = isOnStage; self.depth = depth; self.foreground = foreground; self.background = background
        self.bodyHeight = bodyHeight; self.decorateBody = decorateBody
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

    /// A finished agent, or one with nothing located yet, is as tall as its text.
    static func showsMap(hasMap: Bool, status: AgentTileStatus) -> Bool { hasMap && !status.isFinished }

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

    /// The name and role cover this much of the map.
    public static var headerHeight: CGFloat { 62 }
    /// The pointer as the map sees it: over the name and role it is over no message (LAYOUT-2.274).
    public static func mapPoint(_ point: CGPoint?) -> CGPoint? {
        guard let point, point.y >= headerHeight else { return nil }
        return point
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous) }
    private var showsMap: Bool { Self.showsMap(hasMap: map != nil, status: status) }

    public var body: some View {
        VStack(spacing: 0) {
            decorateBody(AnyView(cardBody))
                .overlay(alignment: .topTrailing) { if let accessory { accessory.padding(.top, 5).padding(.trailing, 6) } }
            if let footer {
                foreground.opacity(0.1).frame(height: 1)
                footer
            }
        }
        .background(background, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(foreground.opacity(isOnStage ? 0.7 : 0.12), lineWidth: isOnStage ? 1.5 : 1)
                .allowsHitTesting(false)
        }
        .padding(.leading, CGFloat(min(depth, 2)) * Self.indent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(accessibilityText))
    }

    private var cardBody: some View {
        ZStack(alignment: .topLeading) {
            if showsMap, let map {
                map
                // Keeps the name and role legible over the oldest, sparsest part of the map.
                LinearGradient(stops: [.init(color: background.opacity(0.96), location: 0),
                                       .init(color: background.opacity(0.88), location: 0.72),
                                       .init(color: background.opacity(0), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: Self.headerHeight).allowsHitTesting(false)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    AgentProviderIcon(provider: provider, size: 12).accessibilityHidden(true)
                    AgentStatusDot(dot: status.dot)
                    Text(title).font(.system(size: 12, weight: isOnStage ? .semibold : .medium))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    stateWord.font(.system(size: 10.5)).foregroundStyle(foreground.opacity(0.55)).fixedSize()
                }
                .padding(.trailing, Self.headerTrailingInset(hasAccessory: accessory != nil))
                if let detail = Self.detail(role: role, status: status) {
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(0.85))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                if let starter = Self.starterLabel(startedBy: startedBy, depth: depth) {
                    Text(starter).font(.system(size: 10.5)).foregroundStyle(foreground.opacity(0.5)).lineLimit(1)
                }
            }
            .foregroundStyle(foreground.opacity(status.isDimmed ? 0.55 : 1))
            .padding(.horizontal, 9).padding(.vertical, 7)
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
        var parts = [title, status.word(at: status.finishedAt == nil ? nil : .now)]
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
