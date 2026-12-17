#if os(macOS)
import Foundation
import GrafttyProtocol

/// One CLI process per turn, shared across Mac and paired viewers. The Cloud
/// UUID survives a restart. Only turns observed by this Mac are in memory.
@MainActor
final class CodexCloudChat {
    let session: CloudSession
    private let run: CodexCloudCLI.Runner
    private var broadcaster: AgentChatBroadcaster
    private var turn: Task<Void, Never>?
    private var generation = UUID()

    init(session: CloudSession, run: @escaping CodexCloudCLI.Runner = CodexCloudCLI.run,
         resumed: Bool = true) {
        self.session = session
        self.run = run
        broadcaster = AgentChatBroadcaster(binding: session.binding)
        if resumed {
            notice("Linked to Codex Cloud. Earlier messages are in Codex. Send a follow-up to continue this thread.")
        }
    }

    static func launch(_ command: CodexCloudCommand, config: CloudConnection, name: String,
                       memory: [String], run: @escaping CodexCloudCLI.Runner = CodexCloudCLI.run) async throws -> CodexCloudChat {
        let events = run(command)
        for try await event in events {
            guard case .thread(let id) = event else { break }
            let session = CloudSession(connectionID: config.id, sessionID: id, path: command.path,
                                       name: name, memory: memory)
            let chat = CodexCloudChat(session: session, run: run, resumed: false)
            chat.follow(events, prompt: command.prompt)
            return chat
        }
        throw ProviderError("Codex didn’t report a thread ID. Check Codex Cloud before starting another session.")
    }

    var connection: AgentChatConnection {
        let token = generation
        return AgentChatConnection(
            openResuming: { await self.open($0, token: token) },
            submit: { await self.submit($0, token: token) },
            answer: { _, _, _ in false })
    }

    private func open(_ cursor: AgentChatResumeCursor?, token: UUID) -> AgentChatFeed {
        guard token == generation, !broadcaster.isEnded else {
            return .unavailable("This cloud connection has changed.")
        }
        return broadcaster.subscribe(features: [], resume: cursor) { [weak self] id in
            Task { @MainActor in self?.broadcaster.removeSubscriber(id) }
        }
    }

    func revokeViewers() {
        generation = UUID()
        broadcaster.disconnectSubscribers()
    }

    func stop() {
        turn?.cancel()
        broadcaster.finish(reason: "The Mac removed this Codex Cloud link.")
    }

    private func submit(_ submission: AgentChatSubmission, token: UUID) -> AgentChatSubmissionResult {
        guard generation == token, !broadcaster.isEnded, submission.binding == session.binding else {
            return .rejected(.staleBinding)
        }
        if let previous = broadcaster.rememberedResult(for: submission.submissionID) { return previous }
        guard turn == nil else { return .rejected(.busy) }
        guard !submission.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let command = try? CodexCloudCommand(thread: session.sessionID, prompt: submission.text, path: session.path)
        else { return .rejected(.unavailable) }
        broadcaster.remember(.accepted, for: submission.submissionID)
        follow(run(command), prompt: submission.text, submissionID: submission.submissionID)
        return .accepted
    }

    private func follow(_ events: CodexCloudCLI.Events, prompt: String, submissionID: String? = nil) {
        // Item IDs restart at item_0 in each CLI invocation.
        let id = UUID().uuidString
        broadcaster.emit(.turnState(.active))
        broadcaster.emit(.item(.init(id: id, turnID: id, kind: .user, text: String(prompt.prefix(32000)),
                                      submissionID: submissionID, isComplete: true)))
        turn = Task {
            defer {
                turn = nil
                if !broadcaster.isEnded { broadcaster.emit(.turnState(.idle)) }
            }
            do {
                var completed = false
                for try await event in events {
                    guard !Task.isCancelled else { return }
                    switch event {
                    case .thread(let thread):
                        guard thread == session.sessionID else { throw ProviderError("Unexpected Cloud thread.") }
                    case let .message(item, text):
                        broadcaster.emit(.item(.init(id: id + item, turnID: id, kind: .agent, text: text, isComplete: true)))
                    case let .activity(item, label, complete):
                        broadcaster.emit(.item(.init(id: id + item, turnID: id, kind: .tool, text: label, isComplete: complete)))
                    case .completed: completed = true
                    case .failed: throw ProviderError("Turn failed.")
                    }
                }
                if completed { return }
            } catch { /* The CLI may have submitted the turn before losing its connection. */ }
            if !Task.isCancelled {
                notice("Codex didn’t confirm completion. Check the thread in Codex for approvals or errors before sending again.")
            }
        }
    }

    private func notice(_ text: String) {
        broadcaster.emit(.item(.init(id: UUID().uuidString, turnID: nil, kind: .notice, text: text, isComplete: true)))
    }
}
#endif
