#if os(macOS)
import Foundation
import GrafttyProtocol

extension CloudLibrary: ControlCloudTeamRouting {
    /// Only the owning Mac enables an inbox. Retiring and re-enabling it
    /// always creates a new address, including for the same provider thread.
    public func setTeamInbox(_ enabled: Bool, for item: CloudSession) async throws {
        guard let old = sessions.first(where: { $0.id == item.id && $0.path == item.path }),
              old.teamInboxID == item.teamInboxID else {
            throw ProviderError("This cloud inbox changed. Review the session again.")
        }
        guard (old.teamInboxID != nil) != enabled else { return }
        let inbox = enabled ? UUID() : nil
        if let inbox { try await teamStore.create(inbox) }
        do {
            guard let index = sessions.firstIndex(where: { $0.id == old.id && $0.path == old.path }),
                  sessions[index].teamInboxID == old.teamInboxID else {
                throw ProviderError("This cloud inbox changed. Reopen the session and try again.")
            }
            var updated = sessions
            updated[index].teamInboxID = inbox
            updated[index].teamInboxCount = enabled ? 0 : nil
            let cleanup = try saveSessions(updated)
            do { try await cleanup?.value }
            catch { throw ProviderError("The inbox is disabled, but the Mac couldn’t remove its pending messages.") }
        } catch {
            if let inbox { try? await teamStore.erase(inbox) }
            throw error
        }
    }

    // Sidebar summaries carry a count only. Always read the private file
    // again for review, including after a crash between these two writes.
    private func recordCount(_ count: Int, for inbox: UUID) {
        guard let index = sessions.firstIndex(where: { $0.teamInboxID == inbox }),
              sessions[index].teamInboxCount != count else { return }
        var updated = sessions
        updated[index].teamInboxCount = count
        _ = try? saveSessions(updated)
    }

    public func cloudAgents(path: String) -> [TeamListAgent] {
        sessions.compactMap { session in
            guard session.path == path, let address = session.teamAddress,
                  let config = connections.first(where: { $0.id == session.connectionID }) else { return nil }
            var agent = TeamListAgent(id: address, address: address, runtime: config.isCodex ? .codex : .claude,
                                      displayName: session.name, isReachable: false, paneSessionName: nil)
            agent.delivery = "review"
            return agent
        }
    }

    public func enqueue(_ request: TeamSendRequest, from team: TeamView) async -> ResponseMessage {
        guard let sender = team.members.first(where: { $0.worktreePath == request.callerWorktree }),
              let target = sessions.first(where: { $0.teamAddress == request.recipient }),
              let inbox = target.teamInboxID, team.members.contains(where: { $0.worktreePath == target.path }) else {
            return .error("Hosted inbox unavailable for this team.")
        }
        let note = CloudTeamNote(sender: sender.name, body: request.text, urgent: request.priority == .urgent)
        do {
            try await teamStore.enqueue(note, in: inbox)
            if let notes = try? await teamStore.notes(inbox) { recordCount(notes.count, for: inbox) }
            guard sessions.contains(where: { $0.teamInboxID == inbox }) else { return .error("This inbox was retired.") }
            return .ok
        } catch let error as ProviderError { return .error(error.description) }
        catch { return .error("Couldn’t queue this message on the host Mac.") }
    }

    func review(_ request: CloudTeamRequest, inbox: UUID, binding: AgentChatBinding,
                submit: @Sendable (AgentChatSubmission) async -> AgentChatSubmissionResult,
                allowed: () -> Bool) async -> CloudTeamResponse {
        guard allowed(), !Task.isCancelled else { return .unavailable }
        do {
            switch request {
            case .list: break
            case .dismiss(let id):
                try await teamStore.dismiss(id, in: inbox)
            case .deliver(let id):
                let note = try await teamStore.claim(id, in: inbox)
                guard allowed(), !Task.isCancelled else {
                    try await teamStore.finish(id, in: inbox, result: .rejected(.notController))
                    return .unavailable
                }
                let prompt = "Team message from \(note.sender)\n\n" + note.body
                let result = await submit(.init(binding: binding, submissionID: UUID().uuidString, text: prompt))
                try await teamStore.finish(id, in: inbox, result: result)
                guard allowed() else { return .unavailable }
                if case .rejected = result { return .failure("The agent couldn’t accept this message. Try again when idle.") }
            }
            let rows = try await teamStore.notes(inbox)
            recordCount(rows.count, for: inbox)
            return allowed() ? .notes(rows) : .unavailable
        } catch let error as ProviderError {
            return .failure(error.description)
        } catch {
            return .failure("Couldn’t update this inbox. Refresh and check the conversation before sending again.")
        }
    }
}
#endif
