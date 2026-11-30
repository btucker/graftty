import SwiftUI
import GrafttyProtocol

/// One agent as the sidebar's logo stack shows it.
public struct AgentLogo: Identifiable, Equatable, Sendable {
    /// The agent's id, which selects it.
    public let id: String
    /// The agent's terminal session, for clients that select by pane.
    public let session: String
    public let provider: String?
    /// The agent's terminal title, shown when the pointer rests on its logo.
    public let title: String
    public let status: AgentTileStatus

    public init(id: String, session: String, provider: String?, title: String, status: AgentTileStatus) {
        self.id = id; self.session = session; self.provider = provider; self.title = title; self.status = status
    }

    /// Every agent in the worktree with a terminal or retained result, in start order.
    public static func logos(in context: SidebarWorktreeContext, isCached: Bool) -> [AgentLogo] {
        let leaves = context.worktree.layout?.leaves ?? []
        return (context.worktree.agents ?? []).compactMap { agent in
            guard let session = agent.presentationSessionName else { return nil }
            let leaf = leaves.first { $0.sessionName == session }
            let needsInput = context.needsInput(session: session)
            // An unread stop outranks the stopped agent's own lagging liveness, not another agent's work.
            let stoppedHere = context.hasUnseenStop && (context.agentPaneID == nil || context.agentPaneID == session)
            return AgentLogo(id: agent.id, session: session, provider: agent.provider,
                title: SidebarAgentTitle.display(terminalTitle: leaf?.title ?? "", agentName: agent.name, tabProvider: agent.provider),
                status: AgentTileStatus(needsInput: needsInput, isBusy: leaf?.isBusy == true && !stoppedHere,
                    isCompleted: agent.isCompleted, isCached: isCached, question: context.question(session: session),
                    result: agent.result, statusLabel: AgentAssignmentStatus(agent: agent, needsInput: needsInput).label,
                    finishedAt: agent.finishedAt))
        }
    }

    /// The navigation target that opens this agent's worktree on its pane. Its
    /// id has a pane item's form, because a host that publishes pane ids routes
    /// a pane by that id. A finished agent has no live pane, so its target is
    /// the worktree.
    public func activityItem(in worktree: WorktreePanes) -> SidebarActivityItem {
        let projectID = SidebarProjection.projectID(worktree)
        let stable = worktree.sidebar?.id ?? "\(projectID):\(worktree.path)"
        let isLive = worktree.layout?.leaves.contains { $0.sessionName == session } == true
        return SidebarActivityItem(id: "\(stable):\(worktree.sidebar?.paneIDs?[session] ?? session)", projectID: projectID,
            worktreeID: worktree.path, paneID: isLive ? session : nil, projectName: worktree.repoDisplayName,
            worktreeName: worktree.displayName, title: title, occurrence: nil, isBusy: status.dot == .working)
    }
}

/// @spec LAYOUT-2.254
/// While a worktree has two or more agents that have not finished, the application shall show one provider logo per such agent beneath its sidebar icon, at most five followed by a count, leave finished agents out, ring a logo in orange while its agent asks for user input and in pulsing blue while it works, and draw a ringed logo above its neighbours with the asking one on top.
public enum AgentLogoStackModel {
    public static func visible(_ logos: [AgentLogo], limit: Int = 5) -> (shown: [AgentLogo], overflow: Int) {
        let logos = logos.filter { !$0.status.isFinished }
        guard logos.count >= 2 else { return ([], 0) }
        return (Array(logos.prefix(limit)), max(0, logos.count - limit))
    }

    public static func zOrder(_ logo: AgentLogo) -> Double {
        switch logo.status.dot {
        case .asking?: 2
        case .working?: 1
        case nil: 0
        }
    }
}

/// A worktree's agents as small overlapping provider logos. Hovering (or, on
/// touch, tapping) spreads them apart; each then names its terminal and
/// selects its agent.
public struct AgentLogoStack: View {
    static let size: CGFloat = 18
    let logos: [AgentLogo]
    let background: Color
    /// The worktree icon's primary colour, which then fills each logo (LAYOUT-2.264).
    let tint: Color?
    let onSelect: (String) -> Void
    /// The agent's card, shown beside its logo while the pointer rests there (LAYOUT-2.310).
    let preview: ((AgentLogo) -> AnyView)?
    @State private var previewed: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var expanded = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(logos: [AgentLogo], background: Color, tint: Color? = nil,
                preview: ((AgentLogo) -> AnyView)? = nil, onSelect: @escaping (String) -> Void) {
        self.logos = logos; self.background = background; self.tint = tint; self.preview = preview; self.onSelect = onSelect
    }

    /// How long the pointer rests on a logo before its card shows, so sweeping across the stack shows none.
    static let previewDelay: Duration = .milliseconds(350)

    private func setPreview(_ id: String, hovering: Bool) {
        previewTask?.cancel()
        guard hovering else {
            if previewed == id { previewed = nil }
            return
        }
        previewTask = Task { @MainActor in
            try? await Task.sleep(for: Self.previewDelay)
            if !Task.isCancelled { previewed = id }
        }
    }

    public var body: some View {
        let (shown, overflow) = AgentLogoStackModel.visible(logos)
        if !shown.isEmpty {
            HStack(spacing: expanded ? 4 : -5) {
                ForEach(shown) { logo in
                    logoView(logo)
                        .zIndex(AgentLogoStackModel.zOrder(logo))
                }
                if overflow > 0 {
                    Text("+\(overflow)").font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary)
                        .padding(.leading, expanded ? 0 : 7)
                }
            }
            .padding(expanded ? 3 : 0)
            .background {
                if expanded {
                    Capsule().fill(background).shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: expanded)
            #if os(macOS)
            .onHover { expanded = $0 }
            #endif
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Agents")
        }
    }

    private func logoView(_ logo: AgentLogo) -> some View {
        let isDark = colorScheme == .dark
        let haloColor = AgentStatusHalo.color(logo.status.dot, isDark: isDark)
        return AgentProviderIcon(provider: logo.provider, size: 12)
            .foregroundStyle(tint == nil ? Color.primary.opacity(0.9) : Color.white)
            .frame(width: Self.size, height: Self.size)
            .background(Circle().fill(tint ?? Color.primary.opacity(isDark ? 0.18 : 0.1)).background(Circle().fill(background)))
            .overlay {
                if let haloColor {
                    AgentStatusPulse(reduceMotion: reduceMotion || logo.status.dot == .asking) { opacity in
                        // A plain ring: a glow blurs a mark this small.
                        Circle().strokeBorder(haloColor, lineWidth: 1.5)
                            .opacity(opacity)
                    }
                } else {
                    Circle().strokeBorder(background, lineWidth: 1.5)
                }
            }
            .opacity(logo.status.isDimmed ? 0.45 : 1)
            .scaleEffect(expanded ? 1.1 : 1)
            .contentShape(Circle())
            #if os(macOS)
            .onHover { hovering in if preview != nil { setPreview(logo.id, hovering: hovering) } }
            .popover(isPresented: Binding(get: { previewed == logo.id }, set: { if !$0, previewed == logo.id { previewed = nil } }),
                     arrowEdge: .trailing) {
                if let preview { preview(logo).frame(width: 280).allowsHitTesting(false) }
            }
            #endif
            .help(preview == nil ? logo.title : "")
            .onTapGesture {
                previewTask?.cancel(); previewed = nil
                #if os(macOS)
                onSelect(logo.id)
                #else
                if expanded { onSelect(logo.id); expanded = false } else { expanded = true }
                #endif
            }
            .accessibilityElement()
            .accessibilityLabel(Text(logo.title))
            .accessibilityValue(Text(logo.status.caption))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onSelect(logo.id) }
    }
}

/// @spec LAYOUT-2.309
/// While an agent is working or asking, the application shall draw a steady halo round its card in the sidebar in the colour of the one round its logo in the worktree's logo stack, blue while it works and orange while it asks, and shall keep the staged card's own bright outline and lifted fill with the halo just inside it.
public enum AgentStatusHalo {
    public static func color(_ dot: AgentTileDot?, isDark: Bool) -> Color? {
        switch dot {
        case .asking?: AgentStatusDot.asking
        case .working?: AgentStatusDot.working(isDark: isDark)
        case nil: nil
        }
    }
}

/// @spec LAYOUT-2.310
/// While the pointer rests on an agent's logo in a worktree's logo stack on Mac, the application shall show that agent's card, with its earlier steps and any request, in a popover beside the logo.
public struct AgentCardPreview: View {
    let context: SidebarWorktreeContext
    let logo: AgentLogo
    let foreground: Color
    let background: Color

    public init(context: SidebarWorktreeContext, logo: AgentLogo, foreground: Color, background: Color) {
        self.context = context; self.logo = logo; self.foreground = foreground; self.background = background
    }

    /// The steps the agent's own card shows, built from what the worktree's row already knows.
    public static func milestones(context: SidebarWorktreeContext, logo: AgentLogo) -> [AgentMilestone] {
        let worktree = context.worktree
        let agent = worktree.agents?.first { $0.id == logo.id }
        return AgentMilestoneBuilder.build(
            agentID: logo.id, isPrimary: logo.id == worktree.primaryAgentID, status: logo.status,
            nowSummary: agent?.nowSummary, nowUpdatedAt: agent?.nowUpdatedAt,
            briefCompleted: context.brief?.completed,
            agentMilestones: agent?.milestones ?? [],
            briefHistory: context.brief?.history ?? [],
            forge: worktree.sidebar?.history?.forgeEvents ?? [],
            timeline: WorktreeTimeline(context),
            uncommittedChurn: worktree.stats?.uncommittedCodeChurn)
    }

    public var body: some View {
        let agent = context.worktree.agents?.first { $0.id == logo.id }
        // On stage, so the card is the expanded one with its earlier steps.
        AgentCard(title: logo.title, agentName: agent?.name, provider: logo.provider,
                  isPrimary: logo.id == context.worktree.primaryAgentID, status: logo.status,
                  role: agent?.role, startedBy: agent?.startedBy, isOnStage: true,
                  foreground: foreground, background: background,
                  milestones: Self.milestones(context: context, logo: logo),
                  footer: AgentCardRequest(context: context, session: logo.session, foreground: foreground).map { AnyView($0) },
                  nameKey: logo.id, hostName: agent?.suggestedName, showsOutline: false)
            .background(background)
    }
}
