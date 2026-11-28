import SwiftUI
import GrafttyProtocol

/// @spec LAYOUT-2.272
/// What the worktree is for, at the top of its sidebar: the purpose, what is
/// happening now, and how the purpose changed.
public struct WorktreePurposeBlock: View {
    /// Purpose changes shown before the older ones fold behind a count.
    public static var visibleChanges: Int { 3 }

    let brief: WorktreeBrief
    let foreground: Color
    @State private var showsAll = false

    public init(brief: WorktreeBrief, foreground: Color) { self.brief = brief; self.foreground = foreground }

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

    static func now(in brief: WorktreeBrief) -> String? {
        let summary = brief.completed.trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty ? nil : summary
    }

    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter
    }()

    public var body: some View {
        let shown = Self.shown(Self.changes(in: brief), showsAll: showsAll)
        VStack(alignment: .leading, spacing: 4) {
            Text(brief.title).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            if let now = Self.now(in: brief) {
                Text(now).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(0.7))
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            if !shown.changes.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    if shown.hidden > 0 {
                        Button("\(shown.hidden) earlier") { showsAll = true }
                            .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(foreground.opacity(0.5))
                    }
                    ForEach(shown.changes) { change in
                        let current = change == brief.purposeChanges?.last
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(Self.day.string(from: Date(timeIntervalSinceReferenceDate: change.timestamp)))
                                .font(.system(size: 10.5)).foregroundStyle(foreground.opacity(0.45)).fixedSize()
                            Text(change.title).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(current ? 0.95 : 0.6))
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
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
        .accessibilityElement(children: .combine)
    }
}
