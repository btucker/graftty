import Foundation
import GrafttyProtocol

/// Single producer-side fan-out for every team event. `PRStatusStore`,
/// `TeamMembershipEvents`, and the `graftty team send`/`team broadcast`
/// CLI handlers all flow through here, writing one `TeamInbox` row per
/// matrix-resolved (or addressed) recipient.
public final class TeamEventDispatcher: @unchecked Sendable {
    private let inbox: TeamInbox
    private let preferencesProvider: () -> TeamEventRoutingPreferences
    private let templateProvider: () -> String

    public init(
        inbox: TeamInbox,
        preferencesProvider: @escaping () -> TeamEventRoutingPreferences,
        templateProvider: @escaping () -> String
    ) {
        self.inbox = inbox
        self.preferencesProvider = preferencesProvider
        self.templateProvider = templateProvider
    }

    // MARK: - team_message (TEAM-5.1)

    /// Writes a single `team_message` row addressed to the named recipient.
    /// No-ops (silently) when the sender's worktree is not in a team or
    /// the recipient cannot be resolved. Canonical paths
    /// may target a different repository; names remain team-local.
    @discardableResult
    public func dispatchTeamMessage(
        fromWorktree senderWorktreePath: String,
        to recipientName: String,
        text: String,
        priority: TeamInboxPriority,
        repos: [RepoEntry],
        senderRuntime: TeamHookRuntime? = nil,
        senderAgentID: String? = nil,
        recipientRuntime: TeamHookRuntime? = nil,
        recipientAgentID: String? = nil
    ) throws -> TeamInboxMessage? {
        guard let team = TeamLookup.team(for: senderWorktreePath, in: repos),
              let senderMember = team.members.first(where: { $0.worktreePath == senderWorktreePath }),
              let target = TeamLookup.recipient(named: recipientName, from: team, in: repos)
        else { return nil }

        let recipientMember = target.member

        return try inbox.appendMessage(
            teamID: TeamLookup.id(of: target.team),
            // Native peer labels use this display name to identify the sender.
            teamName: team.repoDisplayName,
            repoPath: target.team.repoPath,
            from: TeamInboxEndpoint(
                member: senderMember.name,
                worktree: senderMember.worktreePath,
                runtime: senderRuntime?.rawValue,
                agentID: senderAgentID
            ),
            to: TeamInboxEndpoint(
                member: recipientMember.name,
                worktree: recipientMember.worktreePath,
                runtime: recipientRuntime?.rawValue,
                agentID: recipientAgentID
            ),
            priority: priority,
            kind: TeamChannelEvents.EventType.message,
            body: text
        )
    }

    // MARK: - team broadcast (TEAM-5.11)

    /// Writes one `team_message` row per recipient (every team member
    /// other than the sender). Direct and broadcast messages are authored
    /// communication, so they bypass the automated-event prompt.
    @discardableResult
    public func dispatchTeamBroadcast(
        fromWorktree senderWorktreePath: String,
        text: String,
        priority: TeamInboxPriority,
        repos: [RepoEntry],
        senderRuntime: TeamHookRuntime? = nil,
        senderAgentID: String? = nil
    ) throws -> [TeamInboxMessage] {
        guard let team = TeamLookup.team(for: senderWorktreePath, in: repos),
              let senderMember = team.members.first(where: { $0.worktreePath == senderWorktreePath })
        else { return [] }

        let recipients = team.members.filter { $0.worktreePath != senderWorktreePath }

        return try inbox.appendBroadcast(
            teamID: TeamLookup.id(of: team),
            teamName: team.repoDisplayName,
            repoPath: team.repoPath,
            from: TeamInboxEndpoint(
                member: senderMember.name,
                worktree: senderMember.worktreePath,
                runtime: senderRuntime?.rawValue,
                agentID: senderAgentID
            ),
            recipients: recipients.map { recipient in
                TeamInboxEndpoint(
                    member: recipient.name,
                    worktree: recipient.worktreePath,
                    runtime: nil
                )
            },
            priority: priority,
            body: text
        )
    }

    // MARK: - Routable matrix events (TEAM-5.5, TEAM-5.6)

    /// Fans a routable `ChannelServerMessage.event(...)` out to one inbox row
    /// per recipient resolved by `TeamEventRouter`. No-ops for events outside
    /// the matrix (`team_message`, `team_member_*`, etc.) and for subject
    /// worktrees not contained in any tracked repo. For single-worktree repos
    /// `TeamEventRouter` still delivers to the subject worktree iff
    /// `.worktree` is in the matrix row, so we resolve the repo directly
    /// rather than going through `TeamLookup.team(for:)` which requires a
    /// real (>=2 worktree) team.
    public func dispatchRoutableEvent(
        _ event: ChannelServerMessage,
        subjectWorktreePath: String,
        repos: [RepoEntry]
    ) throws {
        try dispatchRoutableEvent(
            event,
            subjectWorktreePath: subjectWorktreePath,
            repos: repos,
            excludingWorktreePath: nil
        )
    }

    private func dispatchRoutableEvent(
        _ event: ChannelServerMessage,
        subjectWorktreePath: String,
        repos: [RepoEntry],
        excludingWorktreePath: String?
    ) throws {
        guard case let .event(type, attrs, _) = event else { return }
        guard let routable = RoutableEvent(channelEventType: type, attrs: attrs) else { return }
        guard let repo = repos.first(where: { repo in
            repo.worktrees.contains(where: { $0.path == subjectWorktreePath })
        }) else { return }

        let prefs = preferencesProvider()
        var recipients = TeamEventRouter.recipients(
            event: routable,
            subjectWorktreePath: subjectWorktreePath,
            repos: repos,
            preferences: prefs
        )
        if let excludingWorktreePath {
            recipients.removeAll { $0 == excludingWorktreePath }
        }
        guard !recipients.isEmpty else { return }

        let deliveryMode = routable.deliveryMode(in: prefs)
        var firstFailure: Error?
        for recipientPath in recipients {
            let rendered = renderBody(
                event: event,
                recipientWorktreePath: recipientPath,
                subjectWorktreePath: subjectWorktreePath,
                repos: repos
            )
            let recipientBranch = repo.worktrees.first(where: { $0.path == recipientPath })?.branch ?? ""
            do {
                try inbox.appendMessage(
                    teamID: TeamLookup.id(forRepoPath: repo.path),
                    teamName: repo.displayName,
                    repoPath: repo.path,
                    from: .system(repoPath: repo.path),
                    to: TeamInboxEndpoint(
                        member: WorktreeNameSanitizer.sanitize(recipientBranch),
                        worktree: recipientPath,
                        runtime: nil
                    ),
                    priority: .normal,
                    kind: type,
                    body: rendered.body,
                    agentPrompt: rendered.agentPrompt,
                    source: attrs["provider"],
                    deliveryMode: deliveryMode
                )
            } catch {
                switch routable {
                case .prStateChanged, .prMerged, .ciConclusionChanged, .mergabilityChanged:
                    if firstFailure == nil { firstFailure = error }
                default:
                    throw error
                }
            }
        }
        if let firstFailure { throw firstFailure }
    }

    // MARK: - Membership events (TEAM-5.7, TEAM-5.8)

    /// Writes one `team_member_joined` row addressed to the main worktree.
    /// Same suppression rules as `TeamMembershipEvents.fireJoined`:
    /// - team has fewer than two worktrees
    /// - the joiner isn't found in the repo
    /// - the joiner *is* the main worktree (nobody else to notify)
    public func dispatchMemberJoined(
        joinerWorktreePath: String,
        repos: [RepoEntry]
    ) throws {
        guard let team = TeamLookup.team(for: joinerWorktreePath, in: repos) else { return }
        guard let joiner = team.members.first(where: { $0.worktreePath == joinerWorktreePath }) else { return }
        guard !joiner.isMainWorktree else { return }

        let event = TeamChannelEvents.memberJoined(
            team: team.repoDisplayName,
            member: joiner.name,
            branch: joiner.branch,
            worktree: joiner.worktreePath
        )
        guard case let .event(type, _, _) = event else { return }

        let mainWorktree = team.mainWorktree
        let rendered = renderBody(
            event: event,
            recipientWorktreePath: mainWorktree.worktreePath,
            subjectWorktreePath: joiner.worktreePath,
            repos: repos
        )
        try inbox.appendMessage(
            teamID: TeamLookup.id(of: team),
            teamName: team.repoDisplayName,
            repoPath: team.repoPath,
            from: .system(repoPath: team.repoPath),
            to: TeamInboxEndpoint(
                member: mainWorktree.name,
                worktree: mainWorktree.worktreePath,
                runtime: nil
            ),
            priority: .normal,
            kind: type,
            body: rendered.body,
            agentPrompt: rendered.agentPrompt
        )
    }

    /// Writes one `team_member_left` row addressed to the main worktree.
    /// The team may have collapsed to one worktree by the time this is
    /// called (so `TeamLookup.team(for:)` returns nil) — we still emit
    /// the row, deriving the team ID from the repo path. Suppression
    /// rules match `TeamMembershipEvents.fireLeft`:
    /// - the main worktree is no longer present in the repo
    /// - the leaver was the main worktree itself
    public func dispatchMemberLeft(
        leaverBranch: String,
        leaverWorktreePath: String,
        reason: TeamChannelEvents.LeaveReason,
        repos: [RepoEntry]
    ) throws {
        // Find the repo by checking which one contains a worktree at the
        // leaver's repo root. The leaver is gone from the repo, so we
        // walk all repos and pick the one whose root path is a prefix of
        // the leaver's path (covers both `path == repo.path` and the
        // typical `<repo>/.worktrees/<name>` layout).
        guard let repo = repos.first(where: { repo in
            leaverWorktreePath == repo.path || leaverWorktreePath.hasPrefix(repo.path + "/")
        }) else { return }
        // The main worktree must still be present and must not be the leaver.
        guard repo.worktrees.contains(where: { $0.path == repo.path }) else { return }
        guard leaverWorktreePath != repo.path else { return }

        let leaverName = WorktreeNameSanitizer.sanitize(leaverBranch)
        let event = TeamChannelEvents.memberLeft(
            team: repo.displayName,
            member: leaverName,
            reason: reason
        )
        guard case let .event(type, _, _) = event else { return }

        let rendered = renderBody(
            event: event,
            recipientWorktreePath: repo.path,
            subjectWorktreePath: leaverWorktreePath,
            repos: repos
        )
        try inbox.appendMessage(
            teamID: TeamLookup.id(forRepoPath: repo.path),
            teamName: repo.displayName,
            repoPath: repo.path,
            from: .system(repoPath: repo.path),
            to: TeamInboxEndpoint(
                member: WorktreeNameSanitizer.sanitize(
                    repo.worktrees.first(where: { $0.path == repo.path })?.branch ?? ""
                ),
                worktree: repo.path,
                runtime: nil
            ),
            priority: .normal,
            kind: type,
            body: rendered.body,
            agentPrompt: rendered.agentPrompt
        )
    }

    // MARK: - Auto-track handoff (GIT-6.11, GIT-6.15) & opt-in auto_track_failed (TEAM-1.15)

    /// Writes one `auto_track_handoff` row addressed directly to the affected
    /// worktree (which need not belong to a team), then fans opt-in
    /// `auto_track_failed` rows to any other configured recipients excluding
    /// `handoff.path`.
    @discardableResult
    public func dispatchAutoTrackHandoff(
        _ handoff: GitAutoTracking.Handoff,
        repos: [RepoEntry]
    ) throws -> TeamInboxMessage? {
        guard let repo = repos.first(where: { $0.path == handoff.repoPath }),
              let target = repo.worktrees.first(where: { $0.path == handoff.path }) else { return nil }
        let event = TeamChannelEvents.autoTrackHandoff(handoff)
        guard case let .event(type, _, _) = event else { return nil }
        let rendered = renderBody(event: event, recipientWorktreePath: target.path, subjectWorktreePath: target.path, repos: repos)
        let direct = try inbox.appendMessage(
            teamID: TeamLookup.id(forRepoPath: repo.path),
            teamName: repo.displayName,
            repoPath: repo.path,
            from: .system(repoPath: repo.path),
            to: TeamInboxEndpoint(
                member: WorktreeNameSanitizer.sanitize(target.branch),
                worktree: target.path,
                runtime: nil
            ),
            priority: .normal,
            kind: type,
            body: rendered.body,
            agentPrompt: rendered.agentPrompt
        )
        try dispatchRoutableEvent(
            TeamChannelEvents.autoTrackFailed(
                handoff,
                worktreeBranch: target.branch,
                worktreeName: WorktreeNameSanitizer.sanitize(target.branch)
            ),
            subjectWorktreePath: handoff.path,
            repos: repos,
            excludingWorktreePath: handoff.path
        )
        return direct
    }

    // MARK: - Opt-in lifecycle dispatchers (TEAM-1.15)

    public func dispatchWorktreeBlockerChanged(
        worktreePath: String,
        transition: WorktreeBlockerTransition,
        blockerID: UUID?,
        reason: String?,
        detail: String? = nil,
        repos: [RepoEntry]
    ) throws {
        guard let worktree = repos.lazy.flatMap(\.worktrees).first(where: { $0.path == worktreePath }) else { return }
        let name = WorktreeNameSanitizer.sanitize(worktree.branch)
        let event = TeamChannelEvents.worktreeBlockerChanged(
            worktree: worktreePath,
            worktreeName: name,
            branch: worktree.branch,
            transition: transition,
            blockerID: blockerID,
            reason: reason,
            detail: detail
        )
        try dispatchRoutableEvent(event, subjectWorktreePath: worktreePath, repos: repos)
    }

    public func dispatchWorktreeQueueTransition(
        worktreePath: String,
        before: WorktreeQueue?,
        after: WorktreeQueue?,
        action: WorktreeQueueAction,
        repos: [RepoEntry]
    ) throws {
        switch action {
        case .block:
            guard let blocker = after?.blocker else { return }
            try dispatchWorktreeBlockerChanged(
                worktreePath: worktreePath,
                transition: .blocked,
                blockerID: blocker.id,
                reason: blocker.reason,
                repos: repos
            )
        case .unblock(_, let explanation):
            guard let blocker = before?.blocker, after?.blocker == nil else { return }
            try dispatchWorktreeBlockerChanged(
                worktreePath: worktreePath,
                transition: .unblocked,
                blockerID: blocker.id,
                reason: blocker.reason,
                detail: explanation,
                repos: repos
            )
        case .checked(_, let result, let failed):
            guard failed, let blocker = after?.blocker ?? before?.blocker else { return }
            try dispatchWorktreeBlockerChanged(
                worktreePath: worktreePath,
                transition: .checkFailed,
                blockerID: blocker.id,
                reason: blocker.reason,
                detail: result,
                repos: repos
            )
        case .archive:
            guard let blocker = before?.blocker, after == .archived else { return }
            try dispatchWorktreeBlockerChanged(
                worktreePath: worktreePath,
                transition: .unblocked,
                blockerID: blocker.id,
                reason: blocker.reason,
                detail: "Worktree archived",
                repos: repos
            )
        case .restore:
            return
        }
    }

    public func dispatchWorktreeAskPending(
        _ pending: WorktreeAskPendingTracker.PendingAskEvent,
        repos: [RepoEntry]
    ) throws {
        let name = WorktreeNameSanitizer.sanitize(pending.branch)
        let event = TeamChannelEvents.worktreeAskPending(
            worktree: pending.worktreePath,
            worktreeName: name,
            branch: pending.branch,
            agent: pending.agentName,
            question: pending.question,
            elapsedSeconds: pending.elapsedSeconds
        )
        try dispatchRoutableEvent(event, subjectWorktreePath: pending.worktreePath, repos: repos)
    }

    public func dispatchAgentLifecycle(
        worktreePath: String,
        agent: ManagedAgent,
        transition: AgentLifecycleTransition,
        repos: [RepoEntry]
    ) throws {
        guard let worktree = repos.lazy.flatMap(\.worktrees).first(where: { $0.path == worktreePath }) else { return }
        let name = WorktreeNameSanitizer.sanitize(worktree.branch)
        let detail: String? = switch transition {
        case .completed:
            agent.completion.map { AgentTextPreview.prefix($0.result, bytes: 256) }
        case .exited, .failed, .closed:
            agent.failure ?? agent.completion.map { AgentTextPreview.prefix($0.result, bytes: 256) }
        }
        let event = TeamChannelEvents.agentLifecycle(
            worktree: worktreePath,
            worktreeName: name,
            branch: worktree.branch,
            agentID: agent.id,
            agentName: agent.name,
            provider: agent.provider,
            transition: transition,
            detail: detail
        )
        try dispatchRoutableEvent(event, subjectWorktreePath: worktreePath, repos: repos)
    }

    // MARK: - Body rendering

    /// Renders the user's `teamPrompt` template against the per-recipient
    /// agent context and returns the event-only body plus the rendered
    /// agent prompt. When the template is empty / fails to render, returns
    /// the original body and a nil prompt — matching the legacy passthrough
    /// behavior. The owning spec for the prompt-storage shape is TEAM-1.6
    /// (anchored on `TeamInboxMessage.agentPrompt`).
    private func renderBody(
        event: ChannelServerMessage,
        recipientWorktreePath: String,
        subjectWorktreePath: String?,
        repos: [RepoEntry]
    ) -> (body: String, agentPrompt: String?) {
        guard case let .event(_, _, originalBody) = event else { return ("", nil) }
        let result = EventBodyRenderer.split(
            event: event,
            recipientWorktreePath: recipientWorktreePath,
            subjectWorktreePath: subjectWorktreePath,
            repos: repos,
            templateString: templateProvider()
        )
        // `split(...)` returns the input event unchanged on this path,
        // so `originalBody` is the body field. The unwrap dance the
        // earlier draft did was redundant.
        return (originalBody, result.agentPrompt)
    }
}
