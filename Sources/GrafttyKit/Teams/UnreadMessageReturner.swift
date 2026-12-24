import Foundation
import GrafttyProtocol

/// Returns messages that were accepted for an exact agent which then ended
/// without reading them. Like a refused send (AGENT-6.345), Graftty tells the
/// sender what happened and never picks a new recipient.
///
/// Polled on the host's existing delivery loop. A message leaves the queue
/// only when it is returned, so one whose sender is gone too stays available
/// to whichever of the two sessions resumes first.
@MainActor
public final class UnreadMessageReturner {
    /// Long enough to resume a session or restart an app without a stale return.
    nonisolated static let wait: TimeInterval = 5 * 60
    /// Older messages stay in inbox history. Without a limit, the first run
    /// would return every message stranded before this existed.
    private nonisolated static let maximumAge: TimeInterval = 7 * 24 * 60 * 60
    private nonisolated static let interval: TimeInterval = 25
    private nonisolated static let maximumQuotedBytes = 4096

    private struct Candidate: Sendable {
        let teamID: String
        let message: TeamInboxMessage
    }

    private struct Scan: Sendable {
        let records: [TeamPresenceRecord]
        let gone: [Candidate]
    }

    private var lastPoll: Date?
    private var goneSince: [String: Date] = [:]
    /// A paired Mac may keep a message whose acknowledgement was lost, so
    /// each one is offered only once.
    private var offeredToPairedMac: Set<String> = []

    public init() {}

    public func poll(platform: any ControlPlatform, now: Date = Date()) async {
        if let lastPoll, now.timeIntervalSince(lastPoll) >= 0, now.timeIntervalSince(lastPoll) < Self.interval { return }
        lastPoll = now
        let repos = platform.state.repos
        let inbox = platform.teamInbox
        let presence = platform.teamPresence
        // A failed read must not look like every agent ending at once.
        guard let scan = try? await OffMainIO.run({
            let records = try presence.listAll(strict: true).filter {
                $0.isSubagent != true && TeamAgentReachability.isRunning($0)
            }
            return Scan(records: records, gone: Self.unread(
                in: inbox, repos: repos, records: records, since: now.addingTimeInterval(-Self.maximumAge)
            ))
        }) else { return }

        goneSince = Dictionary(scan.gone.map { ($0.message.id, goneSince[$0.message.id] ?? now) }) { first, _ in first }
        let due = scan.gone.filter { now.timeIntervalSince(goneSince[$0.message.id] ?? now) >= Self.wait }
        guard !due.isEmpty else { return }
        let (paired, local) = due.reduce(into: ([Candidate](), [Candidate]())) { groups, candidate in
            if RemoteTeamAddress(rawValue: candidate.message.from.worktree) != nil {
                groups.0.append(candidate)
            } else {
                groups.1.append(candidate)
            }
        }
        await OffMainIO.run {
            for candidate in local {
                Self.returnLocally(candidate, inbox: inbox, repos: repos, records: scan.records)
            }
        }
        await returnToPairedMacs(paired, platform: platform, records: scan.records)
    }

    /// Unread messages between exact agents whose recipient has ended.
    private nonisolated static func unread(
        in inbox: TeamInbox, repos: [RepoEntry], records: [TeamPresenceRecord], since cutoff: Date
    ) -> [Candidate] {
        repos.flatMap { repo -> [Candidate] in
            let teamID = TeamLookup.id(forRepoPath: repo.path)
            // A return comes from Graftty, or from no exact agent when it
            // crosses to another Mac, so it can never be returned again.
            func isCandidate(_ message: TeamInboxMessage) -> Bool {
                guard let target = message.to.agentID, message.from.agentID != nil, !message.from.isSystem,
                      message.createdAt >= cutoff else { return false }
                return !records.contains {
                    $0.teamID == teamID && $0.worktree == message.to.worktree
                        && (TeamAgentDirectory.identity(for: $0).rawValue == target || TeamAgentDirectory.isLaunch(target, of: $0))
                } && !isComingBack(target, in: repo.worktrees.first { $0.path == message.to.worktree })
            }
            let messages = (try? inbox.messagesIfFileExists(teamID: teamID)) ?? []
            return Set(messages.filter(isCandidate).map(\.to.worktree)).sorted().flatMap { worktree in
                ((try? inbox.worktreePendingMessages(teamID: teamID, recipientWorktree: worktree)) ?? [])
                    .filter(isCandidate)
                    .map { Candidate(teamID: teamID, message: $0) }
            }
        }
    }

    /// Whether Graftty still runs or is restoring the conversation. A resumed
    /// Codex registers its lasting address only when its next turn starts.
    private nonisolated static func isComingBack(_ agentID: String, in worktree: WorktreeEntry?) -> Bool {
        worktree?.agents.contains { agent in
            guard agent.status == .starting || agent.awaitsHostRestart
                || ([.running, .waiting].contains(agent.status) && agent.processObservation == .reachable) else { return false }
            return agent.nativeAgentID == agentID || [agent.providerSessionID, agent.resumingSessionID].contains {
                $0.map { TeamAgentIdentity(runtime: agent.provider, nativeSessionID: $0).rawValue } == agentID
            }
        } ?? false
    }

    private nonisolated static func returnLocally(
        _ candidate: Candidate, inbox: TeamInbox, repos: [RepoEntry], records: [TeamPresenceRecord]
    ) {
        let message = candidate.message
        guard let repo = repos.first(where: { $0.worktrees.contains { $0.path == message.from.worktree } }),
              let senderID = message.from.agentID,
              let sender = records.first(where: {
                  $0.worktree == message.from.worktree
                      && (TeamAgentDirectory.identity(for: $0).rawValue == senderID || TeamAgentDirectory.isLaunch(senderID, of: $0))
              }),
              let body = body(for: candidate, repos: repos, records: records, displayedWorktree: message.to.worktree) else { return }
        do {
            try inbox.returnToSender(
                message, teamID: candidate.teamID,
                senderTeamID: TeamLookup.id(forRepoPath: repo.path), senderTeamName: repo.displayName,
                to: TeamInboxEndpoint(
                    member: message.from.member, worktree: message.from.worktree,
                    runtime: sender.runtime.rawValue, agentID: TeamAgentDirectory.identity(for: sender).rawValue
                ),
                body: body
            )
        } catch {
            // Still queued; the next pass tries again.
            NSLog("Returning unread team message %@ failed: %@", message.id, String(describing: error))
        }
    }

    private func returnToPairedMacs(
        _ candidates: [Candidate], platform: any ControlPlatform, records: [TeamPresenceRecord]
    ) async {
        let candidates = candidates.filter { !offeredToPairedMac.contains($0.message.id) }
        guard !candidates.isEmpty, let routing = platform.remoteTeamRouting else { return }
        let reachable = Set(await routing.members().flatMap(\.agents).filter(\.isReachable).map(\.address))
        let inbox = platform.teamInbox
        let repos = platform.state.repos
        for candidate in candidates {
            let message = candidate.message
            guard reachable.contains(message.from.canonicalAddress),
                  let body = Self.body(for: candidate, repos: repos, records: records, displayedWorktree: "") else { continue }
            // Hold the row so that a session resuming now cannot read it too.
            guard let held = try? await OffMainIO.run({
                try inbox.reservePendingMessages(
                    teamID: candidate.teamID, worktree: message.to.worktree, messageIDs: [message.id]
                )
            }) else { continue }
            if held.survivingIDs.contains(message.id) {
                offeredToPairedMac.insert(message.id)
                let response = await routing.send(
                    callerWorktree: message.to.worktree, callerAgentID: nil,
                    recipient: message.from.canonicalAddress, text: body, priority: .normal
                )
                if case .ok = response {
                    _ = try? await OffMainIO.run {
                        try inbox.acknowledgeMessages(
                            teamID: candidate.teamID, worktree: message.to.worktree, messageIDs: [message.id]
                        )
                    }
                }
            }
            inbox.releasePendingReservation(
                teamID: candidate.teamID, worktree: message.to.worktree, token: held.token
            )
        }
    }

    /// Nil when the agent has come back since the scan.
    private nonisolated static func body(
        for candidate: Candidate, repos: [RepoEntry], records: [TeamPresenceRecord], displayedWorktree: String
    ) -> String? {
        let message = candidate.message
        guard let target = message.to.agentID else { return nil }
        let choices: String
        do {
            _ = try TeamAgentDirectory(
                records: records.filter { $0.teamID == candidate.teamID },
                isReachable: TeamAgentReachability.isReachable
            ).recipient(target, in: message.to.worktree, excluding: message.from.agentID, displayedWorktree: displayedWorktree)
            return nil
        } catch TeamInboxRequestError.agentNotFound(let id, let others, let localSender) {
            choices = repos.contains { $0.worktrees.contains { $0.path == message.to.worktree } }
                ? TeamInboxRequestError.choices(insteadOf: id, others: others, localSender: localSender)
                : "Its worktree was removed."
        } catch {
            return nil
        }
        let quoted = AgentTextPreview.prefix(message.body, bytes: maximumQuotedBytes)
        let label = quoted == message.body ? "Your message:" : "The start of your message:"
        return "Graftty is returning your message to \(displayedWorktree)#\(target). "
            + "That session ended or was replaced before reading it, and no one else received it. \(choices)\n\n\(label)\n\(quoted)"
    }
}
