import Foundation
import GrafttyProtocol

/// Pure debounced tracker for unanswered agent asks (`worktree_ask_pending`).
///
/// Polled on the host's existing lifecycle loop (Mac `NativeTeamDelivery` 2s
/// ticker, Linux `HostTeamDelivery` loop) so no extra timers are required and
/// unit tests can advance `now` deterministically.
public final class WorktreeAskPendingTracker {
    public static let defaultDebounce: TimeInterval = 5 * 60

    public struct PendingAskEvent: Sendable, Equatable {
        public let worktreePath: String
        public let repoPath: String
        public let branch: String
        public let agentName: String
        public let question: String
        public let occurrence: SidebarAttentionOccurrence
        public let stoppedAt: Date
        public let elapsedSeconds: Int

        public init(
            worktreePath: String,
            repoPath: String,
            branch: String,
            agentName: String,
            question: String,
            occurrence: SidebarAttentionOccurrence,
            stoppedAt: Date,
            elapsedSeconds: Int
        ) {
            self.worktreePath = worktreePath
            self.repoPath = repoPath
            self.branch = branch
            self.agentName = agentName
            self.question = question
            self.occurrence = occurrence
            self.stoppedAt = stoppedAt
            self.elapsedSeconds = elapsedSeconds
        }
    }

    private struct AskKey: Hashable {
        let worktreePath: String
        let occurrence: SidebarAttentionOccurrence
    }

    private let debounce: TimeInterval
    private let now: () -> Date
    private let launchedAt: Date
    private var suppressedOccurrences: Set<AskKey> = []
    private var firedOccurrences: Set<AskKey> = []

    public init(
        debounce: TimeInterval = WorktreeAskPendingTracker.defaultDebounce,
        now: @escaping () -> Date = { Date() },
        launchedAt: Date? = nil
    ) {
        self.debounce = max(0, debounce)
        self.now = now
        self.launchedAt = launchedAt ?? now()
    }

    /// Marks any asks already present at launch as suppressed so stale asks
    /// persisted from a prior session never fire after restart.
    public func seed(repos: [RepoEntry]) {
        for repo in repos {
            for worktree in repo.worktrees {
                guard let stop = worktree.unseenAgentStop, stop.question != nil else { continue }
                suppressedOccurrences.insert(AskKey(worktreePath: worktree.path, occurrence: stop.occurrence))
            }
        }
    }

    /// Inspects all repos and returns newly due unanswered asks, firing at most
    /// once per `(worktreePath, occurrence)`. Pre-launch asks, notices without
    /// a question, and asks answered, dismissed, or resumed before `debounce`
    /// elapses are never emitted.
    public func poll(repos: [RepoEntry]) -> [PendingAskEvent] {
        let currentTime = now()
        var activeWorktrees: Set<String> = []
        var due: [PendingAskEvent] = []

        for repo in repos {
            for worktree in repo.worktrees where worktree.state.hasOnDiskWorktree {
                activeWorktrees.insert(worktree.path)
                guard let stop = worktree.unseenAgentStop,
                      let question = stop.question else { continue }
                let key = AskKey(worktreePath: worktree.path, occurrence: stop.occurrence)
                if stop.hasResumed(in: worktree.agentProgressTimes) {
                    suppressedOccurrences.insert(key)
                    continue
                }
                if stop.stoppedAt < launchedAt {
                    suppressedOccurrences.insert(key)
                    continue
                }
                guard !suppressedOccurrences.contains(key),
                      !firedOccurrences.contains(key) else { continue }
                let elapsed = currentTime.timeIntervalSince(stop.stoppedAt)
                guard elapsed >= debounce else { continue }
                firedOccurrences.insert(key)
                due.append(PendingAskEvent(
                    worktreePath: worktree.path,
                    repoPath: repo.path,
                    branch: worktree.branch,
                    agentName: stop.agentName,
                    question: question,
                    occurrence: stop.occurrence,
                    stoppedAt: stop.stoppedAt,
                    elapsedSeconds: Int(elapsed.rounded(.down))
                ))
            }
        }

        // Prune removed worktrees so sets stay bounded over long host sessions.
        suppressedOccurrences = suppressedOccurrences.filter { activeWorktrees.contains($0.worktreePath) }
        firedOccurrences = firedOccurrences.filter { activeWorktrees.contains($0.worktreePath) }
        return due
    }
}
