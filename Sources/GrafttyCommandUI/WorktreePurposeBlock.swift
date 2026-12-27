import SwiftUI
import GrafttyProtocol

/// @spec LAYOUT-2.272
/// While a worktree has a purpose, the sidebar shall show its title and next step in full in a panel of their own above the agent cards, with the branch diff and pull request status when present and the current status in full when no active agent card carries it, and shall keep why it matters, the settled decisions and each purpose title with its date oldest first, folding all but the newest three behind a count, behind one row that names what it holds.
public struct WorktreePurposeBlock: View {
    /// Purpose changes shown before the older ones fold behind a count.
    public static var visibleChanges: Int { 3 }

    let brief: WorktreeBrief
    let foreground: Color
    let stats: WorktreeWireStats?
    let prBadge: PRBadge?
    let showsNowSummary: Bool
    let agents: [AgentSessionInfo]
    /// Where the user last left this worktree on this device (CONTEXT-113).
    let since: Date?
    @State private var showsAll = false
    @State private var showsMore = false
    @Environment(\.colorScheme) private var colorScheme

    public init(brief: WorktreeBrief, foreground: Color, stats: WorktreeWireStats? = nil,
                prBadge: PRBadge? = nil, showsNowSummary: Bool = true,
                agents: [AgentSessionInfo] = [], since: Date? = nil) {
        self.brief = brief; self.foreground = foreground
        self.stats = stats; self.prBadge = prBadge; self.showsNowSummary = showsNowSummary
        self.agents = agents; self.since = since
    }

    /// Who started the worktree's primary agent, and from where.
    static func lineage(agents: [AgentSessionInfo]) -> String? {
        guard let source = agents.first(where: { $0.isPrimary == true })?.launchSource else { return nil }
        var line = "Started by \(source.launcherName) from \(source.launcherWorktreeName)"
        if let chain = source.viaChain, !chain.isEmpty {
            line += " via " + chain.map(\.name).joined(separator: " → ")
        }
        return line
    }

    /// The evolution worth showing: nothing until the purpose has changed at least once.
    static func changes(in brief: WorktreeBrief) -> [WorktreeBrief.PurposeChange] {
        let changes = brief.purposeChanges ?? []
        return changes.count > 1 ? changes : []
    }

    /// The changes to list and how many older ones are folded away.
    static func shown(_ changes: [WorktreeBrief.PurposeChange], showsAll: Bool) -> (hidden: Int, changes: [WorktreeBrief.PurposeChange]) {
        guard !showsAll, changes.count > visibleChanges else { return (0, changes) }
        return (changes.count - visibleChanges, Array(changes.suffix(visibleChanges)))
    }

    /// The purpose's one-line reason, when the agent gave one.
    static func why(in brief: WorktreeBrief) -> String? {
        let context = brief.context?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return context.isEmpty ? nil : context
    }

    /// Two changes can carry the same time, so a row is identified by its place in the list.
    static func rows(_ changes: [WorktreeBrief.PurposeChange]) -> [(id: Int, change: WorktreeBrief.PurposeChange)] {
        changes.enumerated().map { (id: $0.offset, change: $0.element) }
    }

    static func now(in brief: WorktreeBrief, showsNowSummary: Bool = true) -> String? {
        guard showsNowSummary else { return nil }
        let summary = brief.completed.trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty ? nil : summary
    }

    static func next(in brief: WorktreeBrief) -> String? {
        let step = brief.next.trimmingCharacters(in: .whitespacesAndNewlines)
        return step.isEmpty ? nil : step
    }

    static func decisions(in brief: WorktreeBrief) -> [String] {
        brief.decisions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter
    }()

    private var isDark: Bool { colorScheme == .dark }
    private func ink(_ opacity: Double) -> Double { AgentSidebarInk.opacity(opacity, isDark: isDark) }
    private var accentNextColor: Color { AgentMilestonePalette.teal(isDark: isDark) }
    private var insertionColor: Color { AgentMilestonePalette.green(isDark: isDark) }
    private var deletionColor: Color { AgentMilestonePalette.red(isDark: isDark) }

    /// The lead's card carries the worktree's current status, so the panel repeats it only when
    /// no unfinished lead has a card (LAYOUT-2.272).
    public static func showsStatus(leadIsShown: Bool) -> Bool { !leadIsShown }

    /// What the "more" row offers, so a glance sees how much is folded away.
    static func moreLabel(in brief: WorktreeBrief) -> String? {
        var parts: [String] = []
        if why(in: brief) != nil { parts.append("Why") }
        let settled = decisions(in: brief).count
        if settled > 0 { parts.append("\(settled) \(settled == 1 ? "decision" : "decisions")") }
        let purposes = changes(in: brief).count
        if purposes > 0 { parts.append("\(purposes) purposes") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var body: some View {
        let totalChurn = stats?.totalCodeChurn
        VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 5) {
                Text(brief.title)
                    .font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .worktreeHeaderWashText()
                if let now = Self.now(in: brief, showsNowSummary: showsNowSummary) {
                    Text(agentText: now)
                        .font(.system(size: 11.5))
                        .foregroundStyle(foreground.opacity(ink(0.75)))
                        .fixedSize(horizontal: false, vertical: true)
                        .worktreeHeaderWashText()
                }
                if let next = Self.next(in: brief) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("Next →").fontWeight(.semibold).foregroundStyle(accentNextColor.opacity(0.82)).fixedSize()
                        Text(agentText: next).foregroundStyle(accentNextColor).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.system(size: 12))
                    .worktreeHeaderWashText()
                }
            }
            .accessibilityElement(children: .combine)

            if let since {
                let changed = SinceYouveBeenGone.entries(agents: agents, since: since)
                if !changed.isEmpty {
                    SinceYouveBeenGoneSection(entries: changed, since: since, foreground: foreground)
                }
            }

            if totalChurn != nil || prBadge != nil {
                HStack(spacing: 6) {
                    if let churn = totalChurn {
                        HStack(spacing: 4) {
                            Text("+\(AgentMilestoneDiffBar.compact(churn.insertions))").foregroundStyle(insertionColor)
                            Text("-\(AgentMilestoneDiffBar.compact(churn.deletions))").foregroundStyle(deletionColor)
                        }
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                        .background(foreground.opacity(0.08), in: Capsule())
                        .accessibilityLabel("\(churn.insertions) insertions, \(churn.deletions) deletions")
                    }
                    if let prBadge {
                        SidebarPRBadge(badge: prBadge)
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(foreground.opacity(0.08), in: Capsule())
                    }
                }
                .worktreeHeaderWashText()
            }

            if let lineage = Self.lineage(agents: agents) {
                // Where this came from: background, with the folded details.
                Text(lineage)
                    .font(.system(size: 11)).foregroundStyle(foreground.opacity(ink(0.5)))
                    .fixedSize(horizontal: false, vertical: true)
                    .worktreeHeaderWashText()
            }

            if let more = Self.moreLabel(in: brief) {
                Button {
                    withAnimation(.snappy(duration: 0.18)) { showsMore.toggle() }
                } label: {
                    HStack(spacing: 0) {
                        HStack(spacing: 4) {
                            Text(agentText: more)
                            Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold))
                                .rotationEffect(.degrees(showsMore ? 90 : 0))
                        }
                        .worktreeHeaderWashText()
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 11)).foregroundStyle(foreground.opacity(ink(0.5)))
                    #if os(iOS)
                    .frame(minHeight: 34)
                    #endif
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("About this worktree: \(more)")
                .accessibilityValue(showsMore ? "Expanded" : "Collapsed")
                if showsMore { about }
            }
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11).padding(.vertical, 10)
        .background(foreground.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    /// Why the work matters, what is settled, and how the purpose changed: one click away.
    @ViewBuilder private var about: some View {
        let shown = Self.shown(Self.changes(in: brief), showsAll: showsAll)
        let settled = Self.decisions(in: brief)
        VStack(alignment: .leading, spacing: 9) {
            if let why = Self.why(in: brief) {
                Text(agentText: why).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(ink(0.7)))
                    .fixedSize(horizontal: false, vertical: true)
                    .worktreeHeaderWashText()
            }
            if !settled.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Settled decisions").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(foreground.opacity(ink(0.5)))
                        .worktreeHeaderWashText()
                    ForEach(Array(settled.enumerated()), id: \.offset) { _, decision in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•").foregroundStyle(foreground.opacity(ink(0.4)))
                            Text(agentText: decision).foregroundStyle(foreground.opacity(ink(0.7)))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: 11))
                        .worktreeHeaderWashText()
                    }
                }
            }
            if !shown.changes.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Purpose").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(foreground.opacity(ink(0.5)))
                        .worktreeHeaderWashText()
                    if shown.hidden > 0 {
                        // Its own element, so VoiceOver can press it.
                        Button("\(shown.hidden) earlier") { showsAll = true }
                            .accessibilityLabel("Show \(shown.hidden) earlier purposes")
                            .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(foreground.opacity(ink(0.5)))
                            .worktreeHeaderWashText()
                    }
                    ForEach(Self.rows(shown.changes), id: \.id) { row in
                        let change = row.change
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(Self.day.string(from: Date(timeIntervalSinceReferenceDate: change.timestamp)))
                                .font(.system(size: 10.5)).foregroundStyle(foreground.opacity(ink(0.45))).fixedSize()
                            Text(change.title).font(.system(size: 11)).foregroundStyle(foreground.opacity(ink(0.7)))
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                        .worktreeHeaderWashText()
                    }
                }
            }
        }
        .padding(.top, 1)
    }
}
