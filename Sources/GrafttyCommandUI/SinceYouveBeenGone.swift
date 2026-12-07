import SwiftUI
import GrafttyProtocol

/// What agents changed or added in a worktree since the user last left it on this device (CONTEXT-114).
public struct SinceYouveBeenGone {
    public struct Entry: Equatable, Identifiable {
        public let id: UUID
        public let kind: ContextRevision.Kind
        public let subject: String
        public let now: String
        public let was: String?
        public let author: String
        public let timestamp: Date
    }

    /// Entries shown before the rest fold behind a count.
    public static let visibleEntries = 2

    /// Changes newer than `since`, changed facts before added ones, each group newest first.
    public static func entries(agents: [AgentSessionInfo], since: Date?) -> [Entry] {
        guard let since else { return [] }
        let entries = agents.flatMap { agent in
            (agent.revisions ?? []).compactMap { revision -> Entry? in
                let at = Date(timeIntervalSinceReferenceDate: revision.timestamp)
                guard at > since else { return nil }
                return Entry(id: revision.id, kind: revision.kind, subject: revision.subject, now: revision.now,
                             was: revision.was, author: agent.name, timestamp: at)
            }
        }
        return entries.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind == .revise }
            return lhs.timestamp > rhs.timestamp
        }
    }

    /// "Since you've been gone · 42 min": how long ago, in its largest unit, at least a minute.
    public static func label(since: Date, now: Date = Date(), locale: Locale = .current) -> String {
        let formatter = DateComponentsFormatter()
        var calendar = Calendar.current
        calendar.locale = locale
        formatter.calendar = calendar
        formatter.unitsStyle = .short
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 1
        let elapsed = max(60, now.timeIntervalSince(since))
        return "Since you've been gone · " + (formatter.string(from: elapsed) ?? "")
    }
}

/// The Purpose block's section listing `SinceYouveBeenGone` entries, the first two shown and the rest in place behind a count.
struct SinceYouveBeenGoneSection: View {
    let entries: [SinceYouveBeenGone.Entry]
    let since: Date
    let foreground: Color
    @State private var showsAll = false
    @Environment(\.colorScheme) private var colorScheme

    private func ink(_ opacity: Double) -> Double { AgentSidebarInk.opacity(opacity, isDark: colorScheme == .dark) }

    var body: some View {
        let hidden = showsAll ? 0 : max(0, entries.count - SinceYouveBeenGone.visibleEntries)
        VStack(alignment: .leading, spacing: 6) {
            Rectangle().fill(foreground.opacity(ink(0.12))).frame(height: 1).padding(.top, 2).padding(.bottom, 2)
            Text(SinceYouveBeenGone.label(since: since))
                .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(foreground.opacity(ink(0.5)))
                .worktreeHeaderWashText()
            ForEach(showsAll ? entries : Array(entries.prefix(SinceYouveBeenGone.visibleEntries))) { entry in
                VStack(alignment: .leading, spacing: 1) {
                    // Quieter than the status above: these are what changed, not where things stand.
                    Text("\(Text("\(entry.subject):").foregroundStyle(foreground.opacity(ink(0.5)))) \(entry.now)")
                        .font(.system(size: 11)).foregroundStyle(foreground.opacity(ink(0.75)))
                        .fixedSize(horizontal: false, vertical: true)
                    // What it replaced, then who said so: one quiet line.
                    Group {
                        if entry.kind == .revise, let was = entry.was {
                            Text("\(Text(was).strikethrough()) · \(entry.author)")
                        } else {
                            Text("Added · \(entry.author)")
                        }
                    }
                    .font(.system(size: 10.5)).foregroundStyle(foreground.opacity(ink(0.45)))
                    .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(entry.subject): \(entry.now)"
                    + (entry.kind == .revise ? entry.was.map { ", was \($0)" } ?? "" : ", added") + ", by \(entry.author)")
                .worktreeHeaderWashText()
            }
            if hidden > 0 {
                Button {
                    withAnimation(.snappy(duration: 0.18)) { showsAll = true }
                } label: {
                    // Italic and without a chevron, so it reads as part of this list,
                    // not as the block's own disclosure row below.
                    Text("\(hidden) more").italic()
                        .font(.system(size: 10.5)).foregroundStyle(foreground.opacity(ink(0.5)))
                    #if os(iOS)
                    .frame(minHeight: 34)
                    #endif
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show \(hidden) more changes")
                .worktreeHeaderWashText()
            }
        }
        .padding(.bottom, 4)
    }
}
