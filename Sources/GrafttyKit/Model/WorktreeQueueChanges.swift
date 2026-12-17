import Foundation
import GrafttyProtocol

public enum QueueChangeError: LocalizedError {
    case unavailable, stale, invalidCheck, missingAgent
    public var errorDescription: String? {
        switch self {
        case .unavailable: "Choose an existing linked worktree."
        case .stale: "The worktree or blocker changed. Refresh before continuing."
        case .invalidCheck: "Supply a condition and a check interval of 1 minute to 30 days. Keep each message under 1,024 bytes."
        case .missingAgent: "A recurring check requires a registered agent in this worktree."
        }
    }
}

extension WorktreeEntry {
    var queueLead: ManagedAgent? {
        agents.first { isLeadAgent($0) && [.running, .waiting, .starting].contains($0.status) }
    }
}

public extension AppState {
    mutating func applyMenuAction(_ action: WorktreeQueueAction, path: String, repository: String, entryID: UUID) throws {
        guard let row = worktree(forPath: path), row.id == entryID,
              WorktreeQueueAction.menu(for: row.queue).contains(action) else {
            throw QueueChangeError.stale
        }
        // The menu carries the observed ID for the check above. A manual
        // unblock still needs a wakeup, unlike an agent clearing its own check.
        if case .unblock = action {
            try changeQueue(path, .unblock(id: nil, reason: nil), repository: repository)
        } else {
            try changeQueue(path, action, repository: repository)
        }
    }

    mutating func changeQueue(_ path: String, _ action: WorktreeQueueAction, now: Date = Date(),
                              repository: String? = nil, agentID: String? = nil) throws {
        guard let (ri, wi) = indices(forWorktreePath: path), repos[ri].path != path,
              repository == nil || repos[ri].path == repository,
              repos[ri].worktrees[wi].state.hasOnDiskWorktree else { throw QueueChangeError.unavailable }
        var row = repos[ri].worktrees[wi]
        func clean(_ text: String?) throws -> String? {
            guard let text else { return nil }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.count <= 1024 else { throw QueueChangeError.invalidCheck }
            return value
        }
        switch action {
        case .archive(let expected):
            guard row.queue != .archived, row.queue?.blocker?.id == expected else { throw QueueChangeError.stale }
            row.queue = .archived
            row.queueDelivery = nil
        case .restore:
            guard row.queue == .archived else { throw QueueChangeError.stale }
            row.queue = nil
        case let .block(reason, interval, checked):
            guard row.queue == nil else { throw QueueChangeError.stale }
            if let interval, reason == nil || !(60...2_592_000).contains(interval) { throw QueueChangeError.invalidCheck }
            var blocker = WorktreeBlocker(reason: try clean(reason), interval: interval, now: now)
            blocker.result = try clean(checked)
            if checked != nil { blocker.lastChecked = now }
            row.queue = .blocked(blocker)
            let owner = agentID.flatMap { id in
                row.agents.first { $0.nativeAgentID == id && [.running, .waiting, .starting].contains($0.status) }
            } ?? row.queueLead
            row.queueDelivery = WorktreeCheckOwner(agent: owner, nativeID: agentID)
        case let .checked(id, result, failed):
            guard var blocker = row.queue?.blocker, blocker.id == id else { throw QueueChangeError.stale }
            if failed {
                blocker.failure = try clean(result)
            } else {
                blocker.lastChecked = now
                blocker.result = try clean(result)
                blocker.failure = nil
            }
            blocker.nextCheck = blocker.interval.map { now.addingTimeInterval(Double($0)) }
            row.queue = .blocked(blocker)
        case let .unblock(id, reason):
            let explanation = try clean(reason)
            guard let blocker = row.queue?.blocker, id == nil || id == blocker.id else { throw QueueChangeError.stale }
            // A verifying agent continues in its own turn. UI unblocks need one wakeup.
            if id == nil {
                row.queueDelivery?.resume = blocker.id
                row.queueDelivery?.explanation = explanation
            } else {
                row.queueDelivery = nil
            }
            row.queue = nil
        }
        repos[ri].worktrees[wi] = row
    }

    mutating func recordDeletion(_ entry: WorktreeEntry, repository: String, pr: PRInfo.State?) {
        guard let ri = repos.firstIndex(where: { $0.path == repository }),
              entry.path != repository, !entry.branch.isEmpty, !["(bare)", "(detached)", "(unknown)"].contains(entry.branch) else { return }
        // A Git failure with no checkout marks the placeholder stale at the
        // same instant the creation ends. Later losses of real checkouts count.
        if entry.state == .stale, let progress = entry.creationProgress,
           progress.phase == .failed, progress.finishedAt == entry.staleSince { return }
        let name = SidebarWorktreeLabel.managedRelativeName(forPath: entry.path, inRepoAtPath: repository)
            ?? URL(fileURLWithPath: entry.path).lastPathComponent
        let item = DeletedWorktree(id: entry.id, branch: entry.branch, name: name, pr: pr, deletedAt: Date())
        var history = repos[ri].deletedWorktrees ?? []
        history.removeAll { $0.branch == entry.branch }
        history.insert(item, at: 0)
        repos[ri].deletedWorktrees = history
    }
}
