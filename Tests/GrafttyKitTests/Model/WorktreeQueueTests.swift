import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct WorktreeQueueTests {
    let now = Date(timeIntervalSinceReferenceDate: 1000)
    let path = "/repo/.worktrees/topic"
    var state: AppState {
        AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/repo", branch: "main"), WorktreeEntry(path: path, branch: "topic")
        ])])
    }

    @Test("@spec GIT-4.23: When an agent registers a recurring blocker, the host shall persist its condition and cadence, record verified check times separately from failures and reject stale results after an unblock.")
    func verification() throws {
        var state = state
        try state.changeQueue(path, .block(reason: "Review", interval: 60, checked: nil), now: now)
        let id = try #require(state.worktree(forPath: path)?.queue?.blocker?.id)
        try state.changeQueue(path, .checked(id: id, result: "Pending", failed: false), now: now)
        try state.changeQueue(path, .checked(id: id, result: "Offline", failed: true), now: now.addingTimeInterval(20))
        let copy = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(state))
        let block = try #require(copy.worktree(forPath: path)?.queue?.blocker)
        #expect(block.lastChecked == now)
        #expect(block.failure == "Offline")
        #expect(block.reason == "Review")
        try state.changeQueue(path, .unblock(id: id, reason: "Approved"))
        #expect(throws: (any Error).self) { try state.changeQueue(path, .unblock(id: id, reason: nil)) }
        #expect(throws: (any Error).self) { try state.changeQueue(path, .checked(id: id, result: "Late", failed: false)) }
    }

    @Test("@spec GIT-4.24: When a linked worktree is removed, the host shall retain its branch in Archive and offer to recreate its checkout while the branch is available.")
    func removal() throws {
        var state = state
        state.recordDeletion(try #require(state.worktree(forPath: path)), repository: "/repo", pr: .merged)
        state.removeWorktree(atPath: path)
        let repo = state.repos[0]
        let row = WorktreePanes(entry: repo.worktrees[0], repo: repo, inputs: .init(origin: nil, projectID: "p", displayName: "main"))
        let deleted = try #require(row.sidebar?.deletedWorktrees?.first)
        #expect(deleted.branch == "topic")
        #expect(deleted.pr == .merged)
        #expect(deleted.name == "topic")
        state.repos[0].worktrees.append(WorktreeEntry(path: "/repo/other", branch: "topic"))
        #expect(state.repos[0].unmountedDeletions?.isEmpty == true)
    }

    @Test("@spec GIT-4.26: When a user marks a linked worktree blocked or unblocked from its context menu, the host shall update the queue and cancel any superseded check.")
    func manual() throws {
        var state = state
        #expect(throws: (any Error).self) { try state.changeQueue("/repo", .archive(blockerID: nil)) }
        try state.changeQueue(path, .block(reason: nil, interval: nil, checked: nil))
        #expect(state.worktree(forPath: path)?.queue?.blocker?.nextCheck == nil)
        try state.changeQueue(path, .unblock(id: nil, reason: nil))
        #expect(state.worktree(forPath: path)?.queue == nil)
        try state.changeQueue(path, .archive(blockerID: nil))
        #expect(state.worktree(forPath: path)?.queue == .archived)
        try state.changeQueue(path, .restore)
        #expect(state.worktree(forPath: path)?.queue == nil)
    }

    @Test("@spec GIT-4.27: When a scheduled check falls due, the host shall request verification from the assigned agent without clearing the blocker based on elapsed time.")
    func recurring() throws {
        var state = state
        try state.changeQueue(path, .block(reason: "PR", interval: 60, checked: nil), now: now)
        let date = now.addingTimeInterval(60)
        #expect(state.dueChecks(at: now).isEmpty)
        let check = try #require(state.dueChecks(at: date).first)
        #expect(check.path == path)
        state.didRequestCheck(check, at: date)
        #expect(state.dueChecks(at: date).isEmpty)
        #expect(state.dueChecks(at: date.addingTimeInterval(60)).count == 1)
        #expect(state.worktree(forPath: path)?.queue?.blocker?.lastChecked == nil)
        try state.changeQueue(path, .unblock(id: nil, reason: nil))
        #expect(state.dueChecks(at: date.addingTimeInterval(60)).isEmpty)
    }
}

extension WorktreeQueueTests {
    @Test func routesChecksAndOneManualResumeToTheAssignedSession() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inbox = TeamInbox(rootDirectory: directory)
        let record = TeamPresenceRecord(teamID: "repo", worktree: path, runtime: .codex, paneSessionName: nil,
                                        pid: 1, registeredAt: now, runtimeSessionID: "owner")
        let id = TeamAgentDirectory.identity(for: record).rawValue
        var state = state
        try state.changeQueue(path, .block(reason: "PR #1 merges", interval: 60, checked: "Open"), now: now, agentID: id)
        let due = now.addingTimeInterval(60)
        func send(_ records: [TeamPresenceRecord]) -> Bool {
            let tasks = state.enqueueChecks(state.dueChecks(at: due), inbox: inbox, records: records)
            for task in tasks { state.didRequestCheck(task, at: due) }
            return !tasks.isEmpty
        }
        #expect(!send([]))
        #expect(send([record]))
        #expect(try inbox.messages(teamID: "repo").count == 1)
        let check = try #require(inbox.messages(teamID: "repo").first)
        #expect(check.to.agentID == id)
        #expect(TeamPeerMessageFormatter.context(messages: [check]).hasPrefix("<graftty-system-message>"))
        #expect(check.body.contains("PR #1 merges"))
        // The host rejects a stale ID when the agent reports, so a check needs no separate status request.
        #expect(check.body.contains("Report with --id"))
        #expect(!check.body.contains("--status"))
        // An unread request must not be duplicated when the next interval elapses.
        let next = due.addingTimeInterval(60)
        let tasks = state.enqueueChecks(state.dueChecks(at: next), inbox: inbox, records: [record])
        #expect(tasks.count == 1)
        #expect(try inbox.messages(teamID: "repo").count == 1)
        let blocker = try #require(state.worktree(forPath: path)?.queue?.blocker)
        let entryID = state.repos[0].worktrees[1].id
        try state.applyMenuAction(.unblock(id: blocker.id, reason: nil), path: path, repository: "/repo", entryID: entryID)
        #expect(send([record]))
        #expect(!send([record]))
        #expect(try inbox.messages(teamID: "repo").count == 2)
        let resume = try #require(inbox.messages(teamID: "repo").last)
        #expect(resume.source == nil)
        #expect(resume.body.contains("blocked . --status"))
    }

    @Test func checksFollowOnlyTheRestartedConversation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inbox = TeamInbox(rootDirectory: directory)
        let record = TeamPresenceRecord(teamID: "repo", worktree: path, runtime: .codex, paneSessionName: nil,
                                        pid: 1, registeredAt: now, runtimeSessionID: "owner")
        var agent = ManagedAgent(name: "Lead", provider: .codex, parent: nil)
        agent.providerSessionID = "owner"
        agent.nativeAgentID = TeamAgentDirectory.identity(for: record).rawValue
        var state = state
        state.repos[0].worktrees[1].agents = [agent]
        try state.changeQueue(path, .block(reason: "Review", interval: 60, checked: nil), now: now)
        agent.sessionEnded(reason: "Host stopped", ending: .hostStopped)
        let completion = try #require(agent.completion)
        try agent.beginClose(completion: completion.id)
        agent.didClose()
        try agent.restartConversation()
        agent.observeWaiting(true)
        let tasks = state.dueChecks(at: now.addingTimeInterval(60))
        agent.providerSessionID = "different"
        state.repos[0].worktrees[1].agents = [agent]
        #expect(state.enqueueChecks(tasks, inbox: inbox, records: [record]).isEmpty)
        agent.providerSessionID = "owner"
        state.repos[0].worktrees[1].agents = [agent]
        #expect(state.enqueueChecks(tasks, inbox: inbox, records: [record]).count == 1)
    }

    @Test func failedCreationsNeverReplaceDeletedCheckouts() throws {
        var state = state
        let entry = try #require(state.worktree(forPath: path))
        state.recordDeletion(entry, repository: "/repo", pr: .merged)
        let original = state.repos[0].deletedWorktrees
        for branch in [entry.branch, "never-created"] {
            var failed = WorktreeEntry(path: path, branch: branch)
            failed.creationProgress = .init(startedAt: now)
            failed.markStale(at: now)
            failed.creationProgress?.transition(to: .failed, now: now)
            state.recordDeletion(failed, repository: "/repo", pr: nil)
        }
        #expect(state.repos[0].deletedWorktrees == original)
    }

    @Test func retainedBranchUsesAnAvailableCheckoutName() throws {
        var state = state
        state.recordDeletion(.init(path: "/external/Feature One", branch: "(wip)topic"), repository: "/repo", pr: nil)
        state.recordDeletion(.init(path: "/external/topic", branch: "other"), repository: "/repo", pr: nil)
        let records = try #require(state.repos[0].unmountedDeletions)
        #expect(records.map(\.branch) == ["other", "(wip)topic"])
        for item in records {
            #expect(item.name != "topic")
            #expect(WorktreeCreationInput.validationError(worktreeName: item.name, branchName: item.branch, existing: true) == nil)
        }
    }

    @Test func replacedBlockerRejectsOldMenu() throws {
        var state = state
        let block = WorktreeQueueAction.block(reason: nil, interval: nil, checked: nil)
        try state.changeQueue(path, block)
        let first = try #require(state.worktree(forPath: path)?.queue?.blocker)
        let entryID = state.repos[0].worktrees[1].id
        let archive = try #require(WorktreeQueueAction.menu(for: .blocked(first)).last)
        try state.changeQueue(path, .unblock(id: nil, reason: nil))
        try state.changeQueue(path, block)
        #expect(throws: QueueChangeError.self) {
            try state.applyMenuAction(.unblock(id: first.id, reason: nil), path: path, repository: "/repo", entryID: entryID)
        }
        #expect(throws: QueueChangeError.self) {
            try state.applyMenuAction(archive, path: path, repository: "/repo", entryID: entryID)
        }
        #expect(state.worktree(forPath: path)?.queue?.blocker != nil)
    }

    @Test func oldMenuCannotChangeAnotherRepository() throws {
        var state = state
        let entryID = state.repos[0].worktrees[1].id
        #expect(throws: QueueChangeError.self) {
            try state.applyMenuAction(.archive(blockerID: nil), path: path, repository: "/other", entryID: entryID)
        }
        #expect(throws: QueueChangeError.self) {
            try state.applyMenuAction(.archive(blockerID: nil), path: path, repository: "/repo", entryID: UUID())
        }
        #expect(state.worktree(forPath: path)?.queue == nil)
    }

    @Test func wireRoundTrip() throws {
        let request = NotificationMessage.worktreeQueue(path: path, action: .block(reason: "Review", interval: 60, checked: nil),
                                                       agentID: nil)
        let response = ResponseMessage.worktreeQueue(.blocked(.init(reason: "Review", interval: 60, now: now)))
        #expect(try JSONDecoder().decode(NotificationMessage.self, from: JSONEncoder().encode(request)) == request)
        #expect(try JSONDecoder().decode(ResponseMessage.self, from: JSONEncoder().encode(response)) == response)
    }
}
