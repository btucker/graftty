import SwiftUI
import GrafttyProtocol

/// @spec LAYOUT-2.269
/// While an agent is shown as a card in the sidebar, the application shall show its clean handle, its state in a word and its role, show a finished agent's result where a role is missing, name what started a top-level agent, and show the milestone stepper only for an unfinished agent.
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
    let requestedModel: String?
    let startedBy: String?
    let isOnStage: Bool
    let depth: Int
    let foreground: Color
    let background: Color
    let decorateBody: (AnyView) -> AnyView
    let milestones: [AgentMilestone]
    let onSelectMilestone: ((AgentMilestone) -> Void)?
    let onHoverMilestone: ((AgentMilestone?) -> Void)?
    let accessory: AnyView?
    let footer: AnyView?
    /// The agent's id, under which a generated name is remembered.
    let nameKey: String?
    /// A name the host already keeps for this agent, which every device then shows (LAYOUT-2.306).
    let hostName: String?
    /// Called with a name this device generated, so the host can keep it.
    let onSuggestName: ((String) -> Void)?
    /// Whether the card draws its own outline and halo. A popover frames its card itself.
    let showsOutline: Bool
    /// A name Apple Intelligence made for an agent that has none of its own (LAYOUT-2.306).
    @State private var suggestedName: String?
    @Environment(\.colorScheme) private var colorScheme
    private func ink(_ opacity: Double) -> Double { AgentSidebarInk.opacity(opacity, isDark: colorScheme == .dark) }

    /// `decorateBody` wraps the header and body, not the accessory or footer, so
    /// their controls never compete with the card's click and drag.
    public init(title: String, agentName: String? = nil, provider: String?, isPrimary: Bool = false,
                status: AgentTileStatus, role: String?, requestedModel: String? = nil, startedBy: String? = nil,
                isOnStage: Bool, depth: Int = 0, foreground: Color, background: Color,
                decorateBody: @escaping (AnyView) -> AnyView = { $0 },
                milestones: [AgentMilestone] = [],
                onSelectMilestone: ((AgentMilestone) -> Void)? = nil,
                onHoverMilestone: ((AgentMilestone?) -> Void)? = nil,
                accessory: AnyView? = nil, footer: AnyView? = nil,
                nameKey: String? = nil, hostName: String? = nil, onSuggestName: ((String) -> Void)? = nil,
                showsOutline: Bool = true) {
        self.showsOutline = showsOutline
        self.nameKey = nameKey; self.hostName = hostName; self.onSuggestName = onSuggestName
        self.title = title; self.agentName = agentName; self.provider = provider; self.isPrimary = isPrimary
        self.requestedModel = requestedModel
        self.status = status; self.role = role; self.startedBy = startedBy
        self.isOnStage = isOnStage; self.depth = depth; self.foreground = foreground; self.background = background
        self.decorateBody = decorateBody
        self.milestones = milestones; self.onSelectMilestone = onSelectMilestone; self.onHoverMilestone = onHoverMilestone
        self.accessory = accessory; self.footer = footer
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

    /// What the card says under the agent's name (LAYOUT-2.302): a finished agent's outcome, else
    /// the agent's current step, else its role, so a card always says something in one line.
    public enum Lead: Equatable {
        case step(AgentMilestone)
        case text(String)
        case nothing
    }

    public static func lead(milestones: [AgentMilestone], role: String?, status: AgentTileStatus) -> Lead {
        if status.isFinished {
            // What a finished agent left says more than what it was for. One that left nothing
            // falls back to its role: the state word already says it finished.
            if let result = status.result { return .text(result) }
        } else if let current = milestones.last { return .step(current) }
        if let detail = detail(role: role, status: status) { return .text(detail) }
        return .nothing
    }

    /// A working or idle agent needs no state word: its halo and current step already say so.
    /// Asking, asleep and finished are said in words (LAYOUT-2.302).
    public static func showsStateWord(_ status: AgentTileStatus) -> Bool {
        status.dot == .asking || status.isFinished || status.isDimmed
    }

    /// Earlier steps show only on the card that is on stage, so other cards stay one line tall.
    public static func showsEarlierSteps(milestones: [AgentMilestone], isOnStage: Bool, status: AgentTileStatus) -> Bool {
        isOnStage && !status.isFinished && milestones.count > 1
    }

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

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous) }
    /// The runner's name as the card's first line: "Claude", or "Claude · lead" for the worktree's primary agent.
    public static func runnerLabel(provider: String?, isPrimary: Bool) -> String? {
        AgentCardIdentity.providerDisplayName(provider).map { isPrimary ? "\($0) · lead" : $0 }
    }

    private var displayName: String {
        if AgentNameSuggestion.prompt(title: title, agentName: agentName, provider: provider, role: role) != nil,
           let name = hostName ?? suggestedName { return name }
        return AgentCardIdentity.heading(title: title, agentName: agentName, provider: provider, isPrimary: isPrimary).primary
    }

    private var lead: Lead { Self.lead(milestones: milestones, role: role, status: status) }
    private var showsEarlierSteps: Bool { Self.showsEarlierSteps(milestones: milestones, isOnStage: isOnStage, status: status) }

    public var body: some View {
        VStack(spacing: 0) {
            decorateBody(AnyView(cardHeader))
                .overlay(alignment: .topTrailing) { if let accessory { accessory.padding(.top, 6).padding(.trailing, 7) } }
            if showsEarlierSteps {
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
        .background { shape.fill(background).overlay(shape.fill(foreground.opacity(isOnStage && showsOutline ? 0.06 : 0))) }
        .clipShape(shape)
        .overlay {
            // The staged card keeps its own bright outline and lifted fill whatever its state, and
            // carries the logo stack's halo just inside it; other cards wear the halo as their outline (LAYOUT-2.309).
            if showsOutline {
                let isDark = colorScheme == .dark
                let halo = AgentStatusHalo.color(status.dot, isDark: isDark)
                if isOnStage {
                    shape.strokeBorder(foreground.opacity(AgentSidebarInk.border(isOnStage: true, isDark: isDark)), lineWidth: 1.5)
                        .allowsHitTesting(false)
                    if let halo {
                        shape.inset(by: 3).strokeBorder(halo.opacity(0.8), lineWidth: 1.5).allowsHitTesting(false)
                    }
                } else if let halo {
                    // Steady, unlike the small logo's ring: a pulse round a whole card pulls the eye.
                    shape.strokeBorder(halo.opacity(0.8), lineWidth: 1.5).allowsHitTesting(false)
                } else {
                    shape.strokeBorder(foreground.opacity(AgentSidebarInk.border(isOnStage: false, isDark: isDark)), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(.leading, CGFloat(min(depth, 2)) * Self.indent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(accessibilityText))
    }

    /// The name, state and current line. Kept apart from the earlier steps and the footer, so
    /// the card's click and drag never swallow a step's click, hover or the footer's controls.
    private var cardHeader: some View {
        let runner = Self.runnerLabel(provider: provider, isPrimary: isPrimary)
        let namePrompt = AgentNameSuggestion.prompt(title: title, agentName: agentName, provider: provider, role: role)
        let state = stateWord
            .font(.system(size: 10.5, weight: status.dot == .asking ? .semibold : .regular))
            .foregroundStyle(status.dot == .asking ? AgentSidebarInk.attention(isDark: colorScheme == .dark) : foreground.opacity(ink(0.6)))
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background((status.dot == .asking ? AgentStatusDot.asking : foreground).opacity(status.dot == .asking ? 0.18 : 0.08), in: Capsule())
            .fixedSize()
        let name = Text(displayName)
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        return VStack(alignment: .leading, spacing: 5) {
            // The runner sits above the name it runs, beside the state and the switch (LAYOUT-2.273).
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 5) {
                    if let runner {
                        AgentProviderIcon(provider: provider, size: 11).accessibilityHidden(true)
                        Text(runner).font(.system(size: 10.5, weight: .medium)).foregroundStyle(foreground.opacity(ink(0.5))).lineLimit(1)
                    } else {
                        name
                    }
                    Spacer(minLength: 4)
                    if Self.showsStateWord(status) { state }
                }
                .padding(.trailing, Self.headerTrailingInset(hasAccessory: accessory != nil))
                if runner != nil { name }
            }
            // Keyed by the agent, so a new terminal title does not rename it.
            .task(id: namePrompt.map { AgentNameProvider.cacheKey(agent: nameKey ?? title, prompt: $0) }) {
                guard hostName == nil, let namePrompt else { suggestedName = nil; return }
                guard let name = await AgentNameProvider.shared.name(for: namePrompt, agent: nameKey), !Task.isCancelled else { return }
                suggestedName = name
                onSuggestName?(name)
            }
            switch lead {
            case .step(let step):
                AgentMilestoneRow(step: step, maxChurn: milestones.map(\.totalChurn).max() ?? 0, isCurrent: true,
                                  foreground: foreground, background: background)
            case .text(let text):
                Text(text).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(ink(0.62)))
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            case .nothing:
                Text("Nothing reported yet").font(.system(size: 11)).foregroundStyle(foreground.opacity(ink(0.4)))
            }
            if let requestedModel {
                Text("Requested model  \(requestedModel)").font(.caption).lineLimit(2)
                    .foregroundStyle(foreground.opacity(ink(0.65)))
            }
            if let starter = Self.starterLabel(startedBy: startedBy, depth: depth) {
                Text(starter).font(.system(size: 10.5)).foregroundStyle(foreground.opacity(ink(0.45))).lineLimit(1)
            }
        }
        .foregroundStyle(foreground.opacity(status.isDimmed ? 0.55 : 1))
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, showsEarlierSteps ? 6 : 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(role ?? "")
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
        var parts = [displayName, status.word(at: status.finishedAt == nil ? nil : .now)]
        switch lead {
        case .step(let step): parts.append(step.title)
        case .text(let text): parts.append(text)
        case .nothing: break
        }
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

/// @spec LAYOUT-2.304
/// While the sidebar shows agent cards, the application shall head them with the number of unfinished agents and, when any of them asks or has a result to review, how many wait on the user.
public struct AgentsSectionHeader: View {
    let agents: Int
    let waiting: Int
    let foreground: Color
    @Environment(\.colorScheme) private var colorScheme
    private func ink(_ opacity: Double) -> Double { AgentSidebarInk.opacity(opacity, isDark: colorScheme == .dark) }

    public init(agents: Int, waiting: Int, foreground: Color) {
        self.agents = agents; self.waiting = waiting; self.foreground = foreground
    }

    public static func title(agents: Int) -> String { agents > 0 ? "Agents · \(agents)" : "Agents" }
    public static func waitingLabel(_ waiting: Int) -> String? { waiting > 0 ? "\(waiting) waiting on you" : nil }

    public var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(Self.title(agents: agents).uppercased())
                .foregroundStyle(foreground.opacity(ink(0.45)))
                .worktreeHeaderWashText()
            Spacer(minLength: 6)
            if let waiting = Self.waitingLabel(waiting) {
                Text(waiting.uppercased())
                    .foregroundStyle(AgentSidebarInk.attention(isDark: colorScheme == .dark))
                    .worktreeHeaderWashText()
            }
        }
        .font(.system(size: 10, weight: .semibold)).kerning(0.6)
        .padding(.horizontal, 2).padding(.top, 4)
        .accessibilityElement(children: .combine)
    }
}
