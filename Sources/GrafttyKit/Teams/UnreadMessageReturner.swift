import Foundation
import GrafttyProtocol

/// Returns messages that were accepted for an exact agent which then ended
/// without reading them. Like a refused send (AGENT-6.345), Graftty tells the
/// sender what happened and never picks a new recipient.
///
/// Polled on the host's existing delivery loop. A message leaves the queue
/// only when it is returned, so one whose sender is gone too stays available
/// to whichever of the two sessions resumes first.
///
/// A return is an inbox row on this host. One for a paired Mac is addressed to
/// that Mac's worktree and forwarded until the Mac accepts it, so a dropped
/// connection or a restart can neither lose it nor requeue the original.
@MainActor
public final class UnreadMessageReturner {
    /// Long enough to resume a session or restart an app without a stale return.
    nonisolated static let wait: TimeInterval = 5 * 60
    /// Older messages stay in inbox history. Without a limit, the first run
    /// would return every message stranded before this existed.
    private nonisolated static let maximumAge: TimeInterval = 7 * 24 * 60 * 60
    private nonisolated static let interval: TimeInterval = 25
    /// Asking paired Macs for their agents crosses the network.
    private nonisolated static let pairedMacInterval: TimeInterval = 5 * 60
    private nonisolated static let maximumQuotedBytes = 4096

    private struct Candidate: Sendable {
        let teamID: String
        let message: TeamInboxMessage
        var isFromPairedMac: Bool { RemoteTeamAddress(rawValue: message.from.worktree) != nil }
    }

    private struct Scan: Sendable {
        var gone: [Candidate] = []
        /// Returns addressed to a paired Mac that has not accepted them yet.
        var outgoing: [Candidate] = []
        var unreadableTeams: Set<String> = []
    }

    private var isPolling = false
    private var lastPoll: Date?
    private var lastPairedMacAttempt: Date?
    private var goneSince: [String: Date] = [:]
    private var reportedUnreadableTeams: Set<String> = []

    public init() {}

    /// Runs beside the caller's loop, because a paired Mac can be slow to answer.
    public func pollInBackground(platform: any ControlPlatform) {
        Task { await poll(platform: platform) }
    }

    func poll(platform: any ControlPlatform, now: Date = Date()) async {
        if let lastPoll, now.timeIntervalSince(lastPoll) >= 0, now.timeIntervalSince(lastPoll) < Self.interval { return }
        guard !isPolling else { return }
        isPolling = true
        defer { isPolling = false }
        lastPoll = now
        let repos = platform.state.repos
        let inbox = platform.teamInbox
        let presence = platform.teamPresence
        let scan = await OffMainIO.run {
            Self.scan(inbox: inbox, presence: presence, repos: repos, since: now.addingTimeInterval(-Self.maximumAge))
        }
        for team in scan.unreadableTeams.subtracting(reportedUnreadableTeams) {
            NSLog("Unread team messages in %@ are not returned while its agent records are unreadable", team)
        }
        reportedUnreadableTeams = scan.unreadableTeams

        goneSince = Dictionary(scan.gone.map { ($0.message.id, goneSince[$0.message.id] ?? now) }) { first, _ in first }
        let due = scan.gone.filter { now.timeIntervalSince(goneSince[$0.message.id] ?? now) >= Self.wait }
        for candidate in due where !candidate.isFromPairedMac {
            await queueReturn(candidate, platform: platform)
        }
        await returnToPairedMacs(due.filter(\.isFromPairedMac), outgoing: scan.outgoing, platform: platform, now: now)
    }

    // MARK: - Finding unread messages

    private nonisolated static func scan(
        inbox: TeamInbox, presence: TeamPresenceStorage, repos: [RepoEntry], since cutoff: Date
    ) -> Scan {
        var scan = Scan()
        for repo in repos {
            let teamID = TeamLookup.id(forRepoPath: repo.path)
            let recent = ((try? inbox.messagesIfFileExists(teamID: teamID)) ?? []).filter { $0.createdAt >= cutoff }
            func pending(where matches: (TeamInboxMessage) -> Bool) -> [Candidate] {
                Set(recent.filter(matches).map(\.to.worktree)).sorted().flatMap { worktree in
                    ((try? inbox.worktreePendingMessages(teamID: teamID, recipientWorktree: worktree)) ?? [])
                        .filter { $0.createdAt >= cutoff && matches($0) }
                        .map { Candidate(teamID: teamID, message: $0) }
                }
            }
            scan.outgoing += pending {
                $0.kind == TeamInbox.returnedKind && RemoteTeamAddress(rawValue: $0.to.worktree) != nil
            }
            // A return comes from Graftty, or from no exact agent once it has
            // crossed to another Mac, so it can never be returned again.
            let exact = pending { $0.to.agentID != nil && $0.from.agentID != nil && !$0.from.isSystem }
            guard !exact.isEmpty else { continue }
            guard let records = runningAgents(teamID: teamID, presence: presence) else {
                scan.unreadableTeams.insert(teamID)
                continue
            }
            scan.gone += exact.filter { isGone($0.message, records: records, repo: repo) }
        }
        return scan
    }

    /// Nil when a record cannot be read, which must not look like an agent
    /// that ended.
    private nonisolated static func runningAgents(teamID: String, presence: TeamPresenceStorage) -> [TeamPresenceRecord]? {
        try? presence.listStrictly(teamID: teamID).filter {
            $0.teamID == teamID && $0.isSubagent != true && TeamAgentReachability.isRunning($0)
        }
    }

    private nonisolated static func isGone(
        _ message: TeamInboxMessage, records: [TeamPresenceRecord], repo: RepoEntry?
    ) -> Bool {
        guard let target = message.to.agentID else { return false }
        return agent(target, in: message.to.worktree, records: records) == nil
            && !isComingBack(target, in: repo?.worktrees.first { $0.path == message.to.worktree })
    }

    private nonisolated static func agent(
        _ agentID: String, in worktree: String, records: [TeamPresenceRecord]
    ) -> TeamPresenceRecord? {
        records.first {
            $0.worktree == worktree
                && (TeamAgentDirectory.identity(for: $0).rawValue == agentID || TeamAgentDirectory.isLaunch(agentID, of: $0))
        }
    }

    /// Whether Graftty still runs or is restoring the conversation. A resumed
    /// Codex registers its lasting address only when its next turn starts.
    private nonisolated static func isComingBack(_ agentID: String, in worktree: WorktreeEntry?) -> Bool {
        worktree?.agents.contains { agent in
            guard agent.status == .starting || agent.awaitsHostRestart
                || ([.running, .waiting].contains(agent.status) && agent.processObservation == .reachable) else { return false }
            return agent.nativeAgentID == agentID || agent.providerSessionID.map {
                TeamAgentIdentity(runtime: agent.provider, nativeSessionID: $0).rawValue
            } == agentID
        } ?? false
    }

    // MARK: - Returning

    /// Moves one message from its recipient's queue to its sender's. Each has
    /// its own I/O turn, so hooks and commands can run between them.
    private func queueReturn(_ candidate: Candidate, platform: any ControlPlatform) async {
        let repos = platform.state.repos
        let inbox = platform.teamInbox
        let presence = platform.teamPresence
        let failure = await OffMainIO.run { () -> String? in
            do {
                try Self.queueReturn(candidate, inbox: inbox, presence: presence, repos: repos)
                return nil
            } catch {
                return String(describing: error)
            }
        }
        // Still queued; the next pass tries again.
        if let failure { NSLog("Returning unread team message %@ failed: %@", candidate.message.id, failure) }
    }

    private nonisolated static func queueReturn(
        _ candidate: Candidate, inbox: TeamInbox, presence: TeamPresenceStorage, repos: [RepoEntry]
    ) throws {
        let message = candidate.message
        guard let senderID = message.from.agentID else { return }
        let destination: (teamID: String, teamName: String, sender: TeamInboxEndpoint)
        if candidate.isFromPairedMac {
            destination = (candidate.teamID, message.team, message.from)
        } else {
            guard let repo = repos.first(where: { $0.worktrees.contains { $0.path == message.from.worktree } }) else { return }
            let teamID = TeamLookup.id(forRepoPath: repo.path)
            guard let sender = agent(senderID, in: message.from.worktree,
                                     records: runningAgents(teamID: teamID, presence: presence) ?? []) else { return }
            destination = (teamID, repo.displayName, TeamInboxEndpoint(
                member: message.from.member, worktree: message.from.worktree,
                runtime: sender.runtime.rawValue, agentID: TeamAgentDirectory.identity(for: sender).rawValue
            ))
        }
        try inbox.returnToSender(
            message, teamID: candidate.teamID,
            senderTeamID: destination.teamID, senderTeamName: destination.teamName, to: destination.sender
        ) {
            // The agent may have come back since the scan.
            guard let records = runningAgents(teamID: candidate.teamID, presence: presence) else { return nil }
            let repo = repos.first { TeamLookup.id(forRepoPath: $0.path) == candidate.teamID }
            guard isGone(message, records: records, repo: repo) else { return nil }
            return body(for: candidate, repo: repo, records: records)
        }
    }

    private func returnToPairedMacs(
        _ due: [Candidate], outgoing: [Candidate], platform: any ControlPlatform, now: Date
    ) async {
        guard !due.isEmpty || !outgoing.isEmpty, let routing = platform.remoteTeamRouting else { return }
        if let last = lastPairedMacAttempt, now.timeIntervalSince(last) >= 0,
           now.timeIntervalSince(last) < Self.pairedMacInterval { return }
        lastPairedMacAttempt = now
        let reachable = Set(await routing.members().flatMap(\.agents).filter(\.isReachable).map(\.address))
        for candidate in due where reachable.contains(candidate.message.from.canonicalAddress) {
            await queueReturn(candidate, platform: platform)
        }
        let repos = platform.state.repos
        let inbox = platform.teamInbox
        let cutoff = now.addingTimeInterval(-Self.maximumAge)
        let presence = platform.teamPresence
        let returns = await OffMainIO.run {
            Self.scan(inbox: inbox, presence: presence, repos: repos, since: cutoff).outgoing
        }
        for returned in returns where reachable.contains(returned.message.to.canonicalAddress) {
            let message = returned.message
            let original = await OffMainIO.run {
                (try? inbox.messages(teamID: returned.teamID))?.first { $0.id == message.batchID }
            }
            // A host sends only from a worktree it still has.
            let caller = original.map(\.to.worktree).flatMap { path in
                platform.state.worktree(forPath: path)?.path
            } ?? message.repoPath
            let response = await routing.send(
                callerWorktree: caller, callerAgentID: nil,
                recipient: message.to.canonicalAddress, text: message.body, priority: message.priority
            )
            guard case .ok = response else {
                // Stop here: the connection is probably gone, and each further
                // send could wait for its own timeout.
                NSLog("Returning unread team message to a paired Mac failed; it will be tried again")
                return
            }
            do {
                _ = try await OffMainIO.run {
                    try inbox.acknowledgeMessages(
                        teamID: returned.teamID, worktree: message.to.worktree, messageIDs: [message.id]
                    )
                }
            } catch {
                NSLog("Recording a returned team message failed: %@", String(describing: error))
            }
        }
    }

    private nonisolated static func body(
        for candidate: Candidate, repo: RepoEntry?, records: [TeamPresenceRecord]
    ) -> String? {
        let message = candidate.message
        guard let target = message.to.agentID else { return nil }
        // A paired Mac must not mistake a path on this one for its own.
        let worktree = candidate.isFromPairedMac ? "" : message.to.worktree
        let choices: String
        do {
            _ = try TeamAgentDirectory(records: records, isReachable: TeamAgentReachability.isReachable).recipient(
                target, in: message.to.worktree, excluding: message.from.agentID, displayedWorktree: worktree
            )
            return nil
        } catch TeamInboxRequestError.agentNotFound(let id, let others, let localSender) {
            choices = repo?.worktrees.contains { $0.path == message.to.worktree } == true
                ? TeamInboxRequestError.choices(insteadOf: id, others: others, localSender: localSender)
                : "Its worktree was removed."
        } catch {
            return nil
        }
        let place = candidate.isFromPairedMac ? "\(target) in the worktree \(message.to.member)" : "\(worktree)#\(target)"
        let quoted = AgentTextPreview.prefix(message.body, bytes: maximumQuotedBytes)
        let label = quoted == message.body ? "Your message:" : "The start of your message:"
        return "Graftty is returning your message to \(place). "
            + "That session ended or was replaced before reading it, and no one else received it. "
            + "\(choices)\n\n\(label)\n\(quoted)"
    }
}
