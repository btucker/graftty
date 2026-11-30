import SwiftUI
import GrafttyProtocol

/// @spec LAYOUT-2.272
/// While a worktree has a purpose, the sidebar shall show its title above the agent cards with why it matters, the next step, branch diff and pull request status when present, a collapsible list of settled decisions, the current status when no active agent card carries it, and each purpose title with its date oldest first once the purpose has changed, folding all but the newest three behind a count.
public struct WorktreePurposeBlock: View {
    /// Purpose changes shown before the older ones fold behind a count.
    public static var visibleChanges: Int { 3 }

    let brief: WorktreeBrief
    let foreground: Color
    let stats: WorktreeWireStats?
    let prBadge: PRBadge?
    let showsNowSummary: Bool
    @State private var showsAll = false
    @State private var showsDecisions = false
    @Environment(\.colorScheme) private var colorScheme

    public init(brief: WorktreeBrief, foreground: Color, stats: WorktreeWireStats? = nil,
                prBadge: PRBadge? = nil, showsNowSummary: Bool = true) {
        self.brief = brief; self.foreground = foreground
        self.stats = stats; self.prBadge = prBadge; self.showsNowSummary = showsNowSummary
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
    private var accentNextColor: Color { AgentMilestonePalette.teal(isDark: isDark) }
    private var insertionColor: Color { AgentMilestonePalette.green(isDark: isDark) }
    private var deletionColor: Color { AgentMilestonePalette.red(isDark: isDark) }

    public var body: some View {
        let shown = Self.shown(Self.changes(in: brief), showsAll: showsAll)
        let settled = Self.decisions(in: brief)
        let totalChurn = stats?.totalCodeChurn
        VStack(alignment: .leading, spacing: 5) {
            VStack(alignment: .leading, spacing: 4) {
                Text(brief.title).font(.system(size: 13.5, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                if let why = Self.why(in: brief) {
                    Text(why).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(0.55))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                if let now = Self.now(in: brief, showsNowSummary: showsNowSummary) {
                    Text(now).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(0.75))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                if let next = Self.next(in: brief) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("Next →").fontWeight(.semibold).foregroundStyle(accentNextColor.opacity(0.82)).fixedSize()
                        Text(next).foregroundStyle(accentNextColor).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.system(size: 11))
                }
            }
            .accessibilityElement(children: .combine)

            if totalChurn != nil || prBadge != nil {
                HStack(spacing: 6) {
                    if let churn = totalChurn {
                        HStack(spacing: 4) {
                            Text("+\(AgentMilestoneDiffBar.compact(churn.insertions))").foregroundStyle(insertionColor)
                            Text("-\(AgentMilestoneDiffBar.compact(churn.deletions))").foregroundStyle(deletionColor)
                        }
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                        .background(foreground.opacity(0.07), in: Capsule())
                        .accessibilityLabel("\(churn.insertions) insertions, \(churn.deletions) deletions")
                    }
                    if let prBadge {
                        SidebarPRBadge(badge: prBadge)
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(foreground.opacity(0.07), in: Capsule())
                    }
                }
            }

            if !settled.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { showsDecisions.toggle() }
                    } label: {
                        HStack(spacing: 5) {
                            Text("Settled decisions (\(settled.count))")
                                .font(.system(size: 10.5, weight: .semibold))
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .rotationEffect(.degrees(showsDecisions ? 90 : 0))
                        }
                        .foregroundStyle(foreground.opacity(0.72))
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        #if os(iOS)
                        .frame(minHeight: 34)
                        #endif
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Settled decisions, \(settled.count)")
                    .accessibilityValue(showsDecisions ? "Expanded" : "Collapsed")

                    if showsDecisions {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(settled.enumerated()), id: \.offset) { _, decision in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("•").foregroundStyle(foreground.opacity(0.45))
                                    Text(decision).foregroundStyle(foreground.opacity(0.75))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .font(.system(size: 10.5))
                            }
                        }
                        .padding(.horizontal, 8).padding(.bottom, 6)
                    }
                }
                .background(foreground.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(foreground.opacity(0.08), lineWidth: 1)
                }
            }

            if !shown.changes.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    if shown.hidden > 0 {
                        // Its own element, so VoiceOver can press it.
                        Button("\(shown.hidden) earlier") { showsAll = true }
                            .accessibilityLabel("Show \(shown.hidden) earlier purposes")
                            .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(foreground.opacity(0.5))
                    }
                    ForEach(Self.rows(shown.changes), id: \.id) { row in
                        let change = row.change
                        let current = row.id == shown.changes.count - 1
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(Self.day.string(from: Date(timeIntervalSinceReferenceDate: change.timestamp)))
                                .font(.system(size: 10.5)).foregroundStyle(foreground.opacity(0.45)).fixedSize()
                            Text(change.title).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(current ? 0.95 : 0.6))
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.leading, 8)
                .overlay(alignment: .leading) { foreground.opacity(0.15).frame(width: 1) }
                .padding(.top, 2)
            }
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 2).padding(.bottom, 2)
    }
}
