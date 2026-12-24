import Foundation
import GrafttyProtocol

extension SidebarRowStatus {
    /// A cloud agent has no panes to read, so its phase is its status.
    /// While its connection is unavailable, nothing is known to be running.
    static func cloudAgent(_ agent: CloudAgentInfo, isCached: Bool, now: Date = Date()) -> SidebarRowStatus {
        if !isCached {
            if let problem = agent.problem { return .notification(problem, paneID: nil) }
            switch agent.phase {
            case .needsApproval: return .notification("Waiting for your approval", paneID: nil)
            case .budgetReached: return .notification("Reached its spending limit", paneID: nil)
            case .working: return .working("Working")
            case .finished, .ended: break
            }
        }
        if agent.isPaused { return .whereWeAre("Schedule paused", isUnread: false) }
        if let next = agent.nextRun, next > now { return .whereWeAre("Next run " + day(next, from: now), isUnread: false) }
        switch agent.phase {
        case .finished: return .whereWeAre("Finished", isUnread: false)
        case .ended: return .whereWeAre("Ended", isUnread: false)
        case .working, .needsApproval, .budgetReached: return .none
        }
    }

    /// A weekday is only clear within the coming week.
    private static func day(_ date: Date, from now: Date) -> String {
        date.timeIntervalSince(now) < 6 * 86_400
            ? date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

extension PinnedTileState {
    static func cloudAgent(_ agent: CloudAgentInfo) -> PinnedTileState {
        let status = SidebarRowStatus.cloudAgent(agent, isCached: false)
        return status.waitsForUser ? .waiting : status.isWorking ? .working : .idle
    }
}
