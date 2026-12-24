import Foundation
import GrafttyProtocol

/// The one line a sidebar row shows under its name.
public enum SidebarRowStatus: Equatable, Sendable {
    case question(String, paneID: String?)
    case notification(String, paneID: String?)
    case working(String)
    /// `isUnread` keeps the text undimmed until the stopped turn is viewed.
    case whereWeAre(String, isUnread: Bool)
    case none

    public var isWorking: Bool {
        if case .working = self { return true }
        return false
    }

    /// A finished turn is unread, not a request: only these ask for something.
    public var needsAttention: Bool {
        switch self {
        case .question, .notification: return true
        case .whereWeAre, .working, .none: return false
        }
    }

    /// Explicit requests and notices shown in Needs you and attention counts.
    /// Unread routine completions remain activity.
    public var waitsForUser: Bool {
        switch self {
        case .question, .notification: return true
        case .whereWeAre: return false
        case .working, .none: return false
        }
    }

    /// Clicking the line goes to the pane that spoke, not just the worktree.
    public var opensPane: Bool {
        switch self {
        case .question: return true
        case .notification(_, let paneID): return paneID != nil
        case .working, .whereWeAre, .none: return false
        }
    }

    /// `isCached` means the row came from the host's last report: nothing is
    /// known to be running, so only the saved where-we-are text is meaningful.
    public static func resolve(context: SidebarWorktreeContext, worktree: WorktreePanes, isCached: Bool) -> SidebarRowStatus {
        if let agent = worktree.cloud { return cloudAgent(agent, isCached: isCached) }
        let completed = context.brief?.completed.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A stop stays unread until viewed, whether or not it asked anything.
        // It outranks pane liveness, which lags behind it, unless the agent resumed.
        let hasUnreadStop = context.hasUnseenStop
        func whereWeAre(isUnread: Bool) -> SidebarRowStatus {
            // A stop without a recap still names who stopped.
            if completed.isEmpty, isUnread, let stop = worktree.sidebar?.unseenAgentStop { return .whereWeAre(stop.title, isUnread: true) }
            return completed.isEmpty ? .none : .whereWeAre(completed, isUnread: isUnread)
        }
        if isCached { return whereWeAre(isUnread: false) }
        if let question = context.question { return .question(question, paneID: context.questionPaneID) }
        if let notice = context.pending.first(where: { $0.agentStop?.notice != nil }) {
            return .notification(notice.agentStop?.notice ?? notice.title, paneID: notice.paneID)
        }
        if let notice = context.pending.first(where: { $0.agentStop == nil && $0.occurrence?.source != .agentStop }),
           let text = notice.occurrence?.text {
            return .notification(text, paneID: notice.paneID)
        }
        let working = context.workingPanes
        if working.count == 1 { return .working(working[0].displayTitle) }
        if working.count > 1 { return .working("\(working.count) agents working") }
        return whereWeAre(isUnread: hasUnreadStop)
    }
}

public extension SidebarRowStatus {
    /// What a row with this status shows of the worktree's creation (GIT-5.57).
    func creationProgress(for worktree: WorktreePanes) -> WorktreeCreationProgress? {
        worktree.creationProgress?.sidebarStatus(
            launchFailed: worktree.agents?.contains { $0.exitRecovery == .retryTask } == true,
            hasNotice: showsLaunchFailure(of: worktree))
    }

    private func showsLaunchFailure(of worktree: WorktreePanes) -> Bool {
        // A row in Blocked or Archive draws its queue in place of the notice.
        guard worktree.sidebarQueue == nil, case .notification(let text, _) = self else { return false }
        return WorktreeCreationProgress.isLaunchFailureNotice(text)
    }
}
