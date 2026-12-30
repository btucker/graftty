import GrafttyProtocol
import SwiftUI

/// The same current brief and chronological history on both platforms.
public struct WorktreeBriefContent: View {
    public let context: SidebarWorktreeContext
    private let foreground: Color
    private let secondary: Color
    private let compact: Bool

    public init(context: SidebarWorktreeContext, foreground: Color = .primary, secondary: Color = .secondary,
                compact: Bool = false) {
        self.context = context
        self.foreground = foreground
        self.secondary = secondary
        self.compact = compact
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? 12 : 24) {
            VStack(alignment: .leading, spacing: 8) {
                if !compact {
                    Text("\(context.worktree.repoDisplayName) / \(context.worktree.displayName)")
                        .font(.caption).foregroundStyle(secondary)
                }
                Text(context.brief?.title ?? context.worktree.displayName)
                    .font(compact ? .headline : .title2).fontWeight(.semibold)
                    .fixedSize(horizontal: false, vertical: true)
                if let purpose = context.brief?.context {
                    Text(agentText: purpose).font(compact ? .callout : .body).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let brief = context.brief {
                section("Where we are", text: brief.completed)
                if !brief.decisions.isEmpty {
                    VStack(alignment: .leading, spacing: 9) {
                        sectionLabel("What we’ve settled")
                        ForEach(Array(brief.decisions.enumerated()), id: \.offset) { _, decision in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("•").foregroundStyle(secondary)
                                Text(agentText: decision).fixedSize(horizontal: false, vertical: true)
                            }.font(.callout)
                        }
                    }
                }
                if let question = context.question {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Waiting for you").font(.caption).foregroundStyle(.orange)
                        Text(agentText: question).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) { Rectangle().fill(.orange).frame(width: 2) }
                }
                if !brief.next.isEmpty { section("Up next", text: brief.next) }
                if !compact {
                    HStack(spacing: 4) {
                        if context.isRunning { Text("Agent running ·") }
                        Text("Updated")
                        Text(Date(timeIntervalSinceReferenceDate: brief.updatedAt), style: .relative)
                    }
                    .font(.caption2).foregroundStyle(secondary)
                    .accessibilityElement(children: .combine)
                }
            } else {
                Text("No context yet").font(.headline)
                Text(context.pending.first?.title ?? "Agent reports will build a current brief and decision history here.")
                    .font(.callout).foregroundStyle(secondary)
                if let question = context.question { section("Waiting for you", text: question) }
            }
            if !context.unreadNotices.isEmpty {
                WorktreeContextNotices(context: context, secondary: secondary)
            }
            let timeline = WorktreeTimeline(context)
            if !timeline.events.isEmpty {
                Divider()
                WorktreeContextHistory(context: context, timeline: timeline, secondary: secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(foreground)
        .textSelection(.enabled)
    }

    private func sectionLabel(_ label: String) -> some View {
        Text(label).font(.caption).fontWeight(.medium).foregroundStyle(secondary)
    }

    private func section(_ label: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 8) {
            sectionLabel(label)
            Text(agentText: text).font(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension WorktreeTimeline {
    public init(_ context: SidebarWorktreeContext) {
        self.init(history: context.worktree.sidebar?.history, brief: context.brief)
    }

    /// The same timeline, for looking up its messages in the terminal of one agent pane.
    public func inTerminal(_ session: String, of worktree: WorktreePanes) -> WorktreeTimeline {
        var timeline = self
        timeline.terminalAgentID = worktree.agents?.first { $0.sessionName == session }?.nativeAgentID
        return timeline
    }
}

/// The worktree's chronological history, wired to the environment's navigation actions.
struct WorktreeContextHistory: View {
    let context: SidebarWorktreeContext
    let timeline: WorktreeTimeline
    let secondary: Color
    @Environment(\.worktreeContextActions) private var actions

    var body: some View {
        WorktreeHistoryContent(timeline: timeline, secondary: secondary,
            openWorktree: actions.map { actions in { actions.openWorktree($0, context.worktree) } },
            revealInTerminal: revealInTerminal)
            .id(context.item.worktreeIdentity)
    }

    private var revealInTerminal: (@MainActor (String) async -> Bool)? {
        guard let reveal = actions?.revealInTerminal, let paneID = context.transcriptPaneID else { return nil }
        let worktree = context.worktree
        let messages = ScrollbackMap.messages(in: timeline.inTerminal(paneID, of: worktree))
        return { eventID in
            await reveal(TerminalRevealRequest(worktree: worktree, paneID: paneID, eventID: eventID, messages: messages))
        }
    }
}
