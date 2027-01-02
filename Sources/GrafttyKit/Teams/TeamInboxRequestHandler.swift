import Foundation
import GrafttyProtocol

public enum TeamInboxRequestError: Error, Equatable, CustomStringConvertible {
    case callerNotTracked
    case notInTeam
    case senderNotInTeam
    case recipientNotFound(name: String, available: [String])
    /// `others` holds the addresses the sender can choose from (AGENT-6.345).
    /// `localSender` is the sender's provider if it works in the same worktree,
    /// where a message queued for that provider would come back to the sender.
    case agentNotFound(String, others: [String] = [], localSender: TeamHookRuntime? = nil)
    case agentUnavailable(String, others: [String] = [], localSender: TeamHookRuntime? = nil)
    /// A launch ID that the same agent has since replaced (AGENT-6.348).
    case agentAddressChanged(String, to: String)
    case paginationRequired
    case paginationCursorNotFound(String)

    public var description: String {
        switch self {
        case .callerNotTracked:
            return "not inside a tracked worktree"
        case .notInTeam:
            return "not in a team"
        case .senderNotInTeam:
            return "internal error: caller not in resolved team"
        case .recipientNotFound(let name, let available):
            return "\(name) is not a teammate of this worktree; current teammates: \(available.joined(separator: ", "))"
        case .agentNotFound(let id, let others, let localSender):
            let cause = TeamAgentIdentity(rawValue: id) == nil
                ? "That is not an agent ID or a provider name. "
                : "That session may have ended. "
            return "team agent not found: \(id). The message was not sent. " + cause
                + Self.choices(insteadOf: id, others: others, localSender: localSender)
        case .agentAddressChanged(let id, let address):
            return "team agent not found: \(id). The message was not sent. "
                + "That session is still running and now has the address \(address). Send the message there."
        case .agentUnavailable(let id, let others, let localSender):
            return "team agent is no longer reachable: \(id). The message was not sent. "
                + "That session is still registered and may come back. "
                + Self.choices(insteadOf: id, others: others, localSender: localSender)
        case .paginationRequired:
            return "team inbox request is missing pagination support; use the CLI bundled with this Graftty version"
        case .paginationCursorNotFound(let id):
            return "team inbox pagination cursor no longer exists: \(id)"
        }
    }

    static func choices(
        insteadOf id: String,
        others: [String],
        localSender: TeamHookRuntime?
    ) -> String {
        guard !others.isEmpty else {
            let none = "No other agent is reachable in that worktree now. "
            // A mistyped suffix names no provider, so offer each real one.
            let providers = TeamAgentIdentity(rawValue: id).map { [$0.runtime] } ?? TeamHookRuntime.allCases
            let queues = providers.filter { $0 != localSender }.map { "#\($0.rawValue)" }
            guard !queues.isEmpty else {
                return none + "You work there too, so a message queued for your provider would come back to you."
            }
            return none + "To leave the message for a later agent, add the context it needs and send to the same "
                + "worktree address ending in \(queues.joined(separator: " or ")) instead."
        }
        return "Reachable in that worktree now: \(others.joined(separator: ", ")). "
            + "Another session may not know your earlier conversation. Decide whether the message still makes sense "
            + "there. If it does, send it again with the context it needs."
    }
}

public struct TeamInboxDiagnosticPage: Sendable, Equatable {
    public static let defaultLimit = 100
    public static let maximumLimit = 500
    public static let maximumEncodedBytes = 8 * 1024 * 1024

    public let messages: [TeamInboxMessage]
    public let nextBeforeID: String?
    public let nextAfterID: String?
    public let snapshotThroughID: String?

    public init(
        messages: [TeamInboxMessage],
        nextBeforeID: String? = nil,
        nextAfterID: String? = nil,
        snapshotThroughID: String? = nil
    ) {
        self.messages = messages
        self.nextBeforeID = nextBeforeID
        self.nextAfterID = nextAfterID
        self.snapshotThroughID = snapshotThroughID
    }
}

enum TeamInboxDiagnosticPaginator {
    private static func boundedPage<S: Sequence>(
        from candidates: S,
        countLimit: Int,
        encodedByteLimit: Int
    ) throws -> [TeamInboxMessage] where S.Element == TeamInboxMessage {
        let encoder = JSONEncoder()
        var messages: [TeamInboxMessage] = []
        var encodedBytes = 0

        for message in candidates {
            if !messages.isEmpty, messages.count >= countLimit {
                break
            }
            let separatorBytes = messages.isEmpty ? 0 : 1
            let messageBytes = try encoder.encode(message).count + separatorBytes
            if !messages.isEmpty, encodedBytes + messageBytes > encodedByteLimit {
                break
            }
            messages.append(message)
            encodedBytes += messageBytes
        }

        return messages
    }

    static func oldestPage(
        from candidates: ArraySlice<TeamInboxMessage>,
        countLimit: Int,
        encodedByteLimit: Int
    ) throws -> [TeamInboxMessage] {
        try boundedPage(
            from: candidates,
            countLimit: countLimit,
            encodedByteLimit: encodedByteLimit
        )
    }

    static func newestPage(
        from candidates: ArraySlice<TeamInboxMessage>,
        countLimit: Int,
        encodedByteLimit: Int
    ) throws -> [TeamInboxMessage] {
        let newestFirst = try boundedPage(
            from: candidates.reversed(),
            countLimit: countLimit,
            encodedByteLimit: encodedByteLimit
        )
        return Array(newestFirst.reversed())
    }
}

public struct TeamInboxDelivery: Sendable, Equatable {
    public let recipient: TeamMember
    public let message: TeamInboxMessage

    public init(recipient: TeamMember, message: TeamInboxMessage) {
        self.recipient = recipient
        self.message = message
    }
}

public final class TeamInboxRequestHandler {
    private let inbox: TeamInbox
    private let dispatcher: TeamEventDispatcher
    private let automaticDeliveryOwner: (@Sendable (
        _ teamID: String,
        _ worktree: String,
        _ runtime: TeamHookRuntime,
        _ paneSessionName: String?
    ) -> Bool)?
    private let agentRecords: @Sendable () -> [TeamPresenceRecord]
    private let agentReachability: @Sendable (TeamPresenceRecord) -> Bool

    public init(
        inbox: TeamInbox,
        dispatcher: TeamEventDispatcher,
        automaticDeliveryOwner: (@Sendable (
            _ teamID: String,
            _ worktree: String,
            _ runtime: TeamHookRuntime,
            _ paneSessionName: String?
        ) -> Bool)? = nil,
        agentRecords: @escaping @Sendable () -> [TeamPresenceRecord] = { [] },
        agentReachability: @escaping @Sendable (TeamPresenceRecord) -> Bool = { _ in false }
    ) {
        self.inbox = inbox
        self.dispatcher = dispatcher
        self.automaticDeliveryOwner = automaticDeliveryOwner
        self.agentRecords = agentRecords
        self.agentReachability = agentReachability
    }

    @discardableResult
    public func send(
        callerWorktree: String,
        callerAgentID: String? = nil,
        recipient: String,
        text: String,
        priority: TeamInboxPriority,
        repos: [RepoEntry]
    ) throws -> TeamInboxDelivery {
        let context = try teamContext(callerWorktree: callerWorktree, repos: repos)
        let addressed = splitAgentAddress(recipient, in: context.team, repos: repos)
        guard let target = TeamLookup.recipient(named: addressed.member, from: context.team, in: repos) else {
            let available = context.team.members
                .map(\.name)
                .filter { $0 != context.sender.name }
            throw TeamInboxRequestError.recipientNotFound(name: recipient, available: available)
        }
        // AGENT-6.17: an explicit `#agent-id` suffix binds the row to that
        // exact reachable agent and fails closed here when it is gone,
        // telling the sender who else is there (AGENT-6.345).
        // AGENT-6.24: a `#runtime` suffix intentionally stays session-free
        // so it can wait durably for that provider's next agent. A plain
        // worktree address also stays unpinned: delivery re-resolves its
        // default agent per attempt (AGENT-6.3).
        let selectedAgent: TeamAgentDescriptor?
        if let explicitAgentID = addressed.agentID {
            selectedAgent = try TeamAgentDirectory(
                records: agentRecords().filter { $0.teamID == teamID(target.team) },
                isReachable: agentReachability
            ).recipient(
                explicitAgentID,
                in: target.member.worktreePath,
                excluding: callerAgentID,
                displayedWorktree: target.member.worktreePath
            )
        } else {
            selectedAgent = nil
        }
        let senderIdentity = callerAgentID.flatMap(TeamAgentIdentity.init(rawValue:))

        // Validated above against the same repo snapshot, so the dispatcher
        // cannot return nil here. Force-unwrap rather than re-throwing a
        // misleading `notInTeam`.
        let message = try dispatcher.dispatchTeamMessage(
            fromWorktree: callerWorktree,
            to: target.member.worktreePath,
            text: text,
            priority: priority,
            repos: repos,
            senderRuntime: senderIdentity?.runtime,
            senderAgentID: senderIdentity?.rawValue,
            recipientRuntime: selectedAgent?.runtime ?? addressed.runtime,
            recipientAgentID: selectedAgent?.id.rawValue
        )!
        return TeamInboxDelivery(recipient: target.member, message: message)
    }

    @discardableResult
    public func broadcast(
        callerWorktree: String,
        callerAgentID: String? = nil,
        text: String,
        priority: TeamInboxPriority,
        repos: [RepoEntry]
    ) throws -> [TeamInboxDelivery] {
        let context = try teamContext(callerWorktree: callerWorktree, repos: repos)
        let recipients = context.team.members.filter { $0.worktreePath != context.sender.worktreePath }
        let senderIdentity = callerAgentID.flatMap(TeamAgentIdentity.init(rawValue:))
        let messages = try dispatcher.dispatchTeamBroadcast(
            fromWorktree: callerWorktree,
            text: text,
            priority: priority,
            repos: repos,
            senderRuntime: senderIdentity?.runtime,
            senderAgentID: senderIdentity?.rawValue
        )
        // The dispatcher iterates `team.members.filter { $0.worktreePath != sender }` —
        // same order this method computes. Pair them up so the returned
        // `TeamInboxDelivery` carries the matching `TeamMember`.
        return zip(recipients, messages).map { TeamInboxDelivery(recipient: $0.0, message: $0.1) }
    }

    public func advanceRead(
        callerWorktree: String,
        callerAgentID: String? = nil,
        throughID: String,
        repos: [RepoEntry]
    ) throws {
        let context = try teamContext(
            callerWorktree: callerWorktree,
            repos: repos
        )
        let resolvedTeamID = teamID(context.team)
        let allMessages = try inbox.messages(teamID: resolvedTeamID)
        guard let target = allMessages.last(where: { $0.id == throughID }) else {
            throw TeamInboxError.advanceTargetNotFound(throughID)
        }
        guard target.to.worktree == context.sender.worktreePath else {
            throw TeamInboxError.advanceTargetNotAddressed(
                messageID: throughID,
                worktree: context.sender.worktreePath
            )
        }
        let pending = try inbox.worktreePendingMessages(
            teamID: resolvedTeamID,
            recipientWorktree: context.sender.worktreePath
        )
        guard pending.contains(where: { $0.id == throughID }) else { return }
        let deliverable = manuallyDeliverableMessages(
            pending,
            callerAgentID: callerAgentID,
            team: context.team,
            worktree: context.sender.worktreePath
        )
        guard let targetIndex = deliverable.lastIndex(where: { $0.id == throughID }) else {
            throw TeamInboxError.advanceTargetNotDeliverable(
                messageID: throughID,
                agentID: callerAgentID
            )
        }
        try inbox.acknowledgeMessages(
            teamID: resolvedTeamID,
            worktree: context.sender.worktreePath,
            messageIDs: deliverable[...targetIndex].map(\.id)
        )
    }

    public func members(
        callerWorktree: String?,
        worktree: String?,
        repo: String?,
        repos: [RepoEntry]
    ) throws -> (teamName: String, members: [TeamListMember]) {
        let context = try scopedTeamContext(
            callerWorktree: callerWorktree,
            worktree: worktree,
            repo: repo,
            repos: repos
        )
        // One presence scan and one directory for the whole team; the
        // production `agentRecords` closure walks and decodes every presence
        // file on disk, so calling it per member would be O(members * files).
        let directory = TeamAgentDirectory(
            records: agentRecords().filter { $0.teamID == teamID(context.team) },
            isReachable: agentReachability
        )
        let agentsByWorktree = Dictionary(
            grouping: directory.agents,
            by: \.worktreePath
        )
        let members = context.team.members.map { member in
            TeamListMember(
                name: member.name,
                branch: member.branch,
                worktreePath: member.worktreePath,
                isMainWorktree: member.isMainWorktree,
                isRunning: member.isRunning,
                agents: (agentsByWorktree[member.worktreePath] ?? []).map { agent in
                    TeamListAgent(
                        id: agent.id.rawValue,
                        address: agent.address(worktreeAddress: member.worktreePath),
                        runtime: agent.runtime,
                        displayName: agent.displayName,
                        isReachable: agent.isReachable,
                        paneSessionName: agent.paneSessionName
                    )
                },
                worktreeName: member.sidebarName
            )
        }
        return (context.team.repoDisplayName, members)
    }

    public func diagnosticPage(
        callerWorktree: String?,
        callerAgentID: String? = nil,
        consuming: Bool = false,
        worktree: String?,
        repo: String?,
        member: String?,
        unread: Bool,
        all: Bool,
        beforeID: String?,
        afterID: String? = nil,
        snapshotThroughID: String? = nil,
        forwardPagination: Bool? = nil,
        limit: Int?,
        repos: [RepoEntry]
    ) throws -> TeamInboxDiagnosticPage {
        // `beforeID` is naturally absent on the first page, so `limit` is the
        // pagination capability signal. Refuse older clients explicitly: a
        // full response can overflow their socket reader, while returning one
        // page would silently omit the remainder.
        guard let limit else {
            throw TeamInboxRequestError.paginationRequired
        }
        let context = try scopedTeamContext(
            callerWorktree: callerWorktree,
            worktree: worktree,
            repo: repo,
            repos: repos
        )
        let resolvedTeamID = teamID(context.team)
        let pageLimit = min(
            max(limit, 1),
            TeamInboxDiagnosticPage.maximumLimit
        )

        if unread {
            guard forwardPagination == true else {
                throw TeamInboxRequestError.paginationRequired
            }
            let messages: [TeamInboxMessage]
            let effectiveSnapshotID: String?
            if let afterID {
                let allMessages = try inbox.messages(teamID: resolvedTeamID)
                let pendingIDs = Set(try inbox.worktreePendingMessages(
                    teamID: resolvedTeamID,
                    recipientWorktree: context.viewer.worktreePath
                ).map(\.id))
                guard let snapshotThroughID else {
                    throw TeamInboxRequestError.paginationRequired
                }
                guard let afterIndex = allMessages.lastIndex(where: { $0.id == afterID }) else {
                    throw TeamInboxRequestError.paginationCursorNotFound(afterID)
                }
                guard let snapshotIndex = allMessages.lastIndex(where: { $0.id == snapshotThroughID }) else {
                    throw TeamInboxRequestError.paginationCursorNotFound(snapshotThroughID)
                }
                guard afterIndex < snapshotIndex else {
                    throw TeamInboxRequestError.paginationCursorNotFound(afterID)
                }
                messages = allMessages[(afterIndex + 1)...snapshotIndex].filter {
                    $0.to.worktree == context.viewer.worktreePath
                        && pendingIDs.contains($0.id)
                }
                effectiveSnapshotID = snapshotThroughID
            } else {
                let snapshot = try inbox.worktreeUnreadSnapshot(
                    teamID: resolvedTeamID,
                    recipientWorktree: context.viewer.worktreePath
                )
                messages = snapshot.messages
                effectiveSnapshotID = snapshot.throughID
            }

            let callerMessages = consuming ? manuallyDeliverableMessages(
                messages,
                callerAgentID: callerAgentID,
                team: context.team,
                worktree: context.viewer.worktreePath
            ) : messages
            let filteredMessages: [TeamInboxMessage]
            if let member {
                filteredMessages = callerMessages.filter {
                    $0.to.member == member || $0.from.member == member
                }
            } else {
                filteredMessages = callerMessages
            }
            let candidates = filteredMessages[...]
            let pageMessages = try TeamInboxDiagnosticPaginator.oldestPage(
                from: candidates,
                countLimit: pageLimit,
                encodedByteLimit: TeamInboxDiagnosticPage.maximumEncodedBytes
            )
            let nextAfterID = candidates.count > pageMessages.count
                ? pageMessages.last?.id
                : nil
            return TeamInboxDiagnosticPage(
                messages: pageMessages,
                nextAfterID: nextAfterID,
                snapshotThroughID: effectiveSnapshotID
            )
        }

        // Different repo paths can share a sanitized log filename.
        let messages = try inbox.messages(teamID: resolvedTeamID).filter { row in
            guard row.repoPath == context.team.repoPath else { return false }
            if let member { return row.to.member == member || row.from.member == member }
            return all || row.to.worktree == context.viewer.worktreePath
        }
        let candidates: ArraySlice<TeamInboxMessage>
        if let beforeID {
            if let index = messages.lastIndex(where: { $0.id == beforeID }) {
                candidates = messages[..<index]
            } else {
                throw TeamInboxRequestError.paginationCursorNotFound(beforeID)
            }
        } else {
            candidates = messages[...]
        }
        let pageMessages = try TeamInboxDiagnosticPaginator.newestPage(
            from: candidates,
            countLimit: pageLimit,
            encodedByteLimit: TeamInboxDiagnosticPage.maximumEncodedBytes
        )
        let nextBeforeID = candidates.count > pageMessages.count
            ? pageMessages.first?.id
            : nil
        return TeamInboxDiagnosticPage(
            messages: pageMessages,
            nextBeforeID: nextBeforeID
        )
    }

    public func hook(
        callerWorktree: String,
        runtime: TeamHookRuntime,
        event: TeamHookEvent,
        sessionID: String?,
        paneSessionName: String?,
        repos: [RepoEntry],
        instructions: String = "",
        agentID: String? = nil
    ) throws -> String {
        let context = try teamContext(callerWorktree: callerWorktree, repos: repos)
        let sessionID = sessionID ?? "\(runtime.rawValue):\(context.sender.name):\(context.sender.worktreePath)"
        let agentID = agentID
            ?? TeamAgentIdentity(runtime: runtime, nativeSessionID: sessionID).rawValue
        let teamID = teamID(context.team)

        switch event {
        case .sessionStart:
            let ownsAutomaticDelivery = canConsumeAutomaticInbox(
                teamID: teamID,
                worktree: context.sender.worktreePath,
                runtime: runtime,
                paneSessionName: paneSessionName
            )
            let cursor = ownsAutomaticDelivery ? try cursorForHook(
                teamID: teamID,
                sessionID: sessionID,
                worktree: context.sender.worktreePath,
                runtime: runtime
            ) : nil
            let pending: [TeamInboxMessage]
            let readPosition: String?
            if let cursor {
                let unread = try inbox.hookUnreadMessages(
                    teamID: teamID,
                    recipientWorktree: context.sender.worktreePath,
                    sessionLastSeenID: cursor.lastSeenID
                )
                readPosition = unread.readPosition
                pending = hookDeliverablePrefix(
                    unread.messages,
                    teamID: teamID,
                    worktree: context.sender.worktreePath,
                    runtime: runtime,
                    agentID: agentID
                )
            } else {
                readPosition = nil
                pending = []
            }
            // AGENT-6.9: team guidance comes from the provider plugin's
            // Graftty skills; the hook adds only GRAFTTY.md instructions and
            // queued messages.
            let output = try TeamHookRenderer.sessionStart(
                runtime: runtime,
                instructions: instructions,
                messages: pending
            )
            if cursor != nil {
                try acknowledgeDeliveredMessages(
                    delivered: pending,
                    teamID: teamID,
                    sessionID: sessionID,
                    worktree: context.sender.worktreePath,
                    runtime: runtime,
                    previouslyDeliveredThroughID: readPosition
                )
            }
            return output
        case .postToolUse:
            guard runtime == .claude else {
                return try TeamHookRenderer.postToolUse(runtime: runtime, messages: [])
            }
            guard canConsumeAutomaticInbox(
                teamID: teamID,
                worktree: context.sender.worktreePath,
                runtime: runtime,
                paneSessionName: paneSessionName
            ) else {
                return try TeamHookRenderer.postToolUse(runtime: runtime, messages: [])
            }
            let cursor = try cursorForHook(
                teamID: teamID,
                sessionID: sessionID,
                worktree: context.sender.worktreePath,
                runtime: runtime
            )
            let unread = try inbox.hookUnreadMessages(
                teamID: teamID,
                recipientWorktree: context.sender.worktreePath,
                sessionLastSeenID: cursor.lastSeenID
            )
            let deliverableUnread = hookDeliverablePrefix(
                unread.messages,
                teamID: teamID,
                worktree: context.sender.worktreePath,
                runtime: runtime,
                agentID: agentID
            )
            let messages = deliverableUnread.filter { $0.priority == .urgent }
            let output = try TeamHookRenderer.postToolUse(
                runtime: runtime,
                messages: messages
            )
            try acknowledgeDeliveredMessages(
                delivered: messages,
                teamID: teamID,
                sessionID: sessionID,
                worktree: context.sender.worktreePath,
                runtime: runtime,
                previouslyDeliveredThroughID: unread.readPosition
            )
            return output
        case .userPromptSubmit:
            return try TeamHookRenderer.userPromptSubmit()
        case .preToolUse, .permissionRequest, .postToolUseFailure:
            // These hooks exist only to carry normalized attention signals.
            // They must not consume inbox rows or inject provider context.
            return "{}"
        case .stop:
            // Stop renderer is a no-op (`{}`) for both runtimes —
            // neither runtime's Stop schema accepts
            // `hookSpecificOutput.additionalContext`, so we can't
            // deliver content here. Skip the cursor advance too, since
            // advancing it would silently mark messages "delivered"
            // and bury them past the next real delivery path. Native
            // delivery (Claude peer sockets, the Codex app-server)
            // picks them up instead.
            return try TeamHookRenderer.stop(runtime: runtime, messages: [])
        }
    }

    private struct Context {
        let team: TeamView
        let sender: TeamMember
    }

    private struct ScopedContext {
        let team: TeamView
        let viewer: TeamMember
    }

    private func canConsumeAutomaticInbox(
        teamID: String,
        worktree: String,
        runtime: TeamHookRuntime,
        paneSessionName: String?
    ) -> Bool {
        automaticDeliveryOwner?(teamID, worktree, runtime, paneSessionName) ?? true
    }

    private func teamContext(
        callerWorktree: String,
        repos: [RepoEntry]
    ) throws -> Context {
        guard let caller = worktree(path: callerWorktree, in: repos) else {
            throw TeamInboxRequestError.callerNotTracked
        }
        guard let team = TeamView.team(for: caller, in: repos) else {
            throw TeamInboxRequestError.notInTeam
        }
        guard let sender = team.members.first(where: { $0.worktreePath == callerWorktree }) else {
            throw TeamInboxRequestError.senderNotInTeam
        }
        return Context(team: team, sender: sender)
    }

    private func scopedTeamContext(
        callerWorktree: String?,
        worktree: String?,
        repo repoPath: String?,
        repos: [RepoEntry]
    ) throws -> ScopedContext {
        guard let viewer = resolveScopedWorktree(callerWorktree: callerWorktree, worktree: worktree, repo: repoPath, repos: repos) else {
            throw TeamInboxRequestError.callerNotTracked
        }
        guard let team = TeamView.team(for: viewer, in: repos) else {
            throw TeamInboxRequestError.notInTeam
        }
        guard let member = team.members.first(where: { $0.worktreePath == viewer.path }) else {
            throw TeamInboxRequestError.senderNotInTeam
        }
        return ScopedContext(team: team, viewer: member)
    }

    private func resolveScopedWorktree(
        callerWorktree: String?,
        worktree worktreeScope: String?,
        repo repoPath: String?,
        repos: [RepoEntry]
    ) -> WorktreeEntry? {
        let scopedRepos = repoPath.map { path in repos.filter { $0.path == path } } ?? repos
        if let worktreeScope {
            if let byPath = worktree(path: worktreeScope, in: scopedRepos) {
                return byPath
            }
            for repo in scopedRepos {
                for worktree in repo.worktrees {
                    if WorktreeNameSanitizer.sanitize(worktree.branch) == worktreeScope {
                        return worktree
                    }
                }
            }
            return WorktreeNameLookup.lookup(name: worktreeScope, in: scopedRepos)
        }
        if let callerWorktree {
            return worktree(path: callerWorktree, in: scopedRepos)
        }
        return scopedRepos.first?.worktrees.first
    }

    private func worktree(path: String, in repos: [RepoEntry]) -> WorktreeEntry? {
        for repo in repos {
            if let worktree = repo.worktrees.first(where: { $0.path == path }) {
                return worktree
            }
        }
        return nil
    }

    private func cursorForHook(
        teamID: String,
        sessionID: String,
        worktree: String,
        runtime: TeamHookRuntime
    ) throws -> TeamInboxCursor {
        if let existing = try inbox.cursor(teamID: teamID, sessionID: sessionID) {
            return existing
        }
        let lastSeen = try inbox.worktreeWatermark(teamID: teamID, worktree: worktree)?
            .lastDeliveredToAnySessionID
        let cursor = TeamInboxCursor(
            sessionID: sessionID,
            worktree: worktree,
            runtime: runtime.rawValue,
            lastSeenID: lastSeen
        )
        try inbox.writeCursor(cursor, teamID: teamID)
        return cursor
    }

    private func acknowledgeDeliveredMessages(
        delivered: [TeamInboxMessage],
        teamID: String,
        sessionID: String,
        worktree: String,
        runtime: TeamHookRuntime,
        previouslyDeliveredThroughID: String?
    ) throws {
        guard !delivered.isEmpty else { return }
        // TEAM-11.7: commit the (fallible, lock-guarded) watermark before
        // the cursor, mirroring `claimNextUnreadMessage`. If the watermark
        // advance times out under lock contention, the cursor must not
        // already point past messages this hook never delivered — that
        // would skip them permanently. A watermark that lands without its
        // cursor mirror at worst redelivers (at-least-once), never loses.
        let allMessages = try inbox.messages(teamID: teamID)
        let priorIndex = previouslyDeliveredThroughID.flatMap { priorID in
            allMessages.lastIndex(where: { $0.id == priorID })
        }
        let watermarkIndex = try inbox.worktreeWatermark(
            teamID: teamID,
            worktree: worktree
        ).flatMap { watermark in
            allMessages.lastIndex(where: {
                $0.id == watermark.lastDeliveredToAnySessionID
            })
        }
        let priorIDs: [String]
        if let priorIndex, priorIndex > (watermarkIndex ?? -1) {
            priorIDs = allMessages[...priorIndex]
                .filter { $0.to.worktree == worktree }
                .map(\.id)
        } else {
            priorIDs = []
        }
        try inbox.acknowledgeMessages(
            teamID: teamID,
            worktree: worktree,
            messageIDs: priorIDs + delivered.map(\.id)
        )
        let deliveryFloorID = try inbox.worktreeWatermark(
            teamID: teamID,
            worktree: worktree
        )?.lastDeliveredToAnySessionID
        try? inbox.writeCursor(
            TeamInboxCursor(
                sessionID: sessionID,
                worktree: worktree,
                runtime: runtime.rawValue,
                lastSeenID: deliveryFloorID
            ),
            teamID: teamID
        )
    }

    private func endpoint(_ member: TeamMember, runtime: String?) -> TeamInboxEndpoint {
        TeamInboxEndpoint(member: member.name, worktree: member.worktreePath, runtime: runtime)
    }

    private func manuallyDeliverableMessages(
        _ messages: [TeamInboxMessage],
        callerAgentID: String?,
        team: TeamView,
        worktree: String
    ) -> [TeamInboxMessage] {
        guard let identity = callerAgentID.flatMap(TeamAgentIdentity.init(rawValue:)) else {
            return messages.filter { $0.to.runtime == nil && $0.to.agentID == nil }
        }
        let directory = TeamAgentDirectory(
            records: agentRecords().filter { $0.teamID == teamID(team) },
            isReachable: agentReachability
        )
        let resolvedCaller = try? directory.resolve(
            worktreePath: worktree,
            explicitAgentID: identity.rawValue
        )
        guard resolvedCaller?.id == identity else {
            return messages.filter { $0.to.runtime == nil && $0.to.agentID == nil }
        }
        return TeamInbox.runtimeDeliverableMessages(
            messages,
            runtime: identity.runtime.rawValue,
            agentID: identity.rawValue,
            acceptsUntargeted: true
        )
    }

    private struct AddressedRecipient {
        let member: String
        let runtime: TeamHookRuntime?
        let agentID: String?
    }

    private func splitAgentAddress(
        _ recipient: String,
        in team: TeamView,
        repos: [RepoEntry]
    ) -> AddressedRecipient {
        let literal = splitLiteralAgentAddress(recipient, in: team, repos: repos)
        if TeamLookup.recipient(named: literal.member, from: team, in: repos) != nil {
            return literal
        }
        let unescaped = Self.unescapeXMLAttribute(recipient)
        guard unescaped != recipient else { return literal }
        return splitLiteralAgentAddress(unescaped, in: team, repos: repos)
    }

    private func hookDeliverablePrefix(
        _ messages: [TeamInboxMessage],
        teamID: String,
        worktree: String,
        runtime: TeamHookRuntime,
        agentID: String
    ) -> [TeamInboxMessage] {
        let records = agentRecords().filter { $0.teamID == teamID }
        let directory = TeamAgentDirectory(records: records, isReachable: agentReachability)
        let defaultAgent = try? directory.resolve(
            worktreePath: worktree,
            explicitAgentID: nil
        )
        let acceptsUntargeted = defaultAgent == nil
            || (defaultAgent?.runtime == runtime && defaultAgent?.id.rawValue == agentID)
        return TeamInbox.runtimeDeliverableMessages(
            TeamAgentDirectory.followingLaunches(messages, records: records),
            runtime: runtime.rawValue,
            agentID: agentID,
            acceptsUntargeted: acceptsUntargeted
        )
    }

    private func splitLiteralAgentAddress(
        _ recipient: String,
        in team: TeamView,
        repos: [RepoEntry]
    ) -> AddressedRecipient {
        // Prefer an exact member/path match so existing branch names that
        // contain `#` remain valid. Canonical suffixes are recognized only
        // after a known absolute worktree path or convenience display name
        // plus a literal separator. Paths sort first naturally in most cases,
        // but explicit length ordering also handles names nested in paths.
        if TeamLookup.recipient(named: recipient, from: team, in: repos) != nil {
            return AddressedRecipient(member: recipient, runtime: nil, agentID: nil)
        }
        let paths = repos.flatMap(\.worktrees).map { $0.path }
        let candidates = (paths + team.members.map(\.name) + team.members.compactMap(\.sidebarName)).sorted { lhs, rhs in
            lhs.count > rhs.count
        }
        for candidate in candidates {
            let prefix = candidate + "#"
            guard recipient.hasPrefix(prefix) else { continue }
            let suffix = String(recipient.dropFirst(prefix.count))
            if let runtime = TeamHookRuntime(rawValue: suffix) {
                return AddressedRecipient(
                    member: candidate,
                    runtime: runtime,
                    agentID: nil
                )
            }
            return AddressedRecipient(
                member: candidate,
                runtime: nil,
                agentID: suffix.isEmpty ? nil : suffix
            )
        }
        return AddressedRecipient(member: recipient, runtime: nil, agentID: nil)
    }

    private static func unescapeXMLAttribute(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private func teamID(_ team: TeamView) -> String {
        team.repoPath
    }
}
