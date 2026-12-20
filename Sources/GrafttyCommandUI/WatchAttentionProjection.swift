import Foundation
import GrafttyProtocol
import GrafttyWatchKit

public protocol WatchProjectionHost {
    var id: UUID { get }
    var label: String { get }
    var remoteDeviceID: RemoteDeviceID? { get }
}

/// Project and revalidate the same Watch targets on both the phone and Mac.
public enum WatchAttentionProjection {
    enum Failure: LocalizedError {
        case changed
        var errorDescription: String? { "This question has changed or cleared. Refresh your watch." }
    }

    private static func worktreeID(_ row: WorktreePanes, host: some WatchProjectionHost) -> String {
        if row.origin != nil { return MergedWorktreeList.identity(row) }
        return "\(host.remoteDeviceID?.value ?? host.id.uuidString)\u{0}\(row.sidebar?.id ?? row.path)"
    }

    public static func card(_ row: WorktreePanes, host: some WatchProjectionHost) -> WatchAttentionCard? {
        card(row, host: host, terminals: terminalTargets(row, host: host))
    }

    public static func card(_ row: WorktreePanes, host: some WatchProjectionHost, terminals: [WatchTerminalTarget]) -> WatchAttentionCard? {
        guard row.state.hasOnDiskWorktree else { return nil }
        let context = SidebarWorktreeContext(worktree: row)
        // Include non-question attention too, but never turn an arbitrary terminal
        // prompt into a text-answer target.
        guard let pending = context.questionItem ?? context.pending.first ?? context.unreadNotices.first else { return nil }
        let notice = pending.agentStop?.notice
        let question = context.question ?? notice ?? pending.occurrence?.text ?? pending.title
        var target: WatchAttentionCard.Target?
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        if context.questionIsStoppedTurn, let pane = context.questionPaneID,
           let occurrence = context.questionOccurrence, let bytes = try? encoder.encode(occurrence) {
            target = .init(paneID: pane, occurrence: bytes)
        }
        var card = WatchAttentionCard(hostID: host.id, worktreeID: row.path, project: row.repoDisplayName,
            worktree: row.displayName, host: row.origin?.deviceLabel ?? host.label,
            title: context.brief?.title ?? row.displayName, question: question,
            context: context.questionCatchUp ?? context.brief?.completed,
            options: context.questionOptions.map { .init(label: $0.label, cost: $0.cost, suggested: $0.suggested == true) },
            target: target, timestamp: pending.occurrence?.timestamp,
            resourceID: worktreeID(row, host: host))
        card.projectID = pending.projectID
        card.isNotice = context.question == nil ? true : nil
        let pane = SidebarProjection.attentionPaneRoute(for: pending, in: row)
        card.terminal = terminals.first { $0.paneID == pane }
        return card
    }

    public static func terminalTargets(_ row: WorktreePanes, host: some WatchProjectionHost) -> [WatchTerminalTarget] {
        guard row.state == .running else { return [] }
        return (row.layout?.leaves ?? []).map { pane in
            .init(hostID: host.id, worktreeID: row.path, paneID: pane.sessionName,
                  project: row.repoDisplayName, worktree: row.displayName, host: row.origin?.deviceLabel ?? host.label,
                  title: pane.title.isEmpty ? row.displayName : pane.title,
                  resourceID: "\(worktreeID(row, host: host))\u{0}\(row.sidebar?.paneIDs?[pane.sessionName] ?? pane.sessionName)")
        }
    }

    public static func terminalRequest(_ target: WatchTerminalTarget, rows: [WorktreePanes], host: some WatchProjectionHost) throws -> WorktreeManagementRequest {
        guard target.hostID == host.id, let row = rows.first(where: { $0.path == target.worktreeID }),
              terminalTargets(row, host: host).contains(where: { $0.paneID == target.paneID && $0.id == target.id })
        else { throw Failure.changed }
        return .terminalText(worktreeID: target.worktreeID, paneID: target.paneID, lines: 200)
    }

    public static func answer(_ card: WatchAttentionCard, text: String, rows: [WorktreePanes], host: some WatchProjectionHost) throws -> WorktreeManagementRequest {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        try WatchRequest.validateAnswer(text)
        guard host.id == card.hostID, !text.isEmpty,
              let row = rows.first(where: { $0.path == card.worktreeID }),
              let fresh = self.card(row, host: host), fresh.questionID == card.questionID, fresh.question == card.question,
              let target = fresh.target, target == card.target,
              let occurrence = try? JSONDecoder().decode(SidebarAttentionOccurrence.self, from: target.occurrence)
        else { throw Failure.changed }
        return .answerRequest(worktreeID: row.path, paneID: target.paneID, occurrence: occurrence, text: text)
    }
}
