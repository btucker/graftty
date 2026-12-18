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
    private var starting: Task<String, Error>?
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
                       memory: [String], run: @escaping CodexCloudCLI.Runner = CodexCloudCLI.run,
                       timeout: Duration = .seconds(60)) async throws -> CodexCloudChat {
        let events = run(command)
        let id = try await startup(events, timeout: timeout)
        let session = CloudSession(connectionID: config.id, sessionID: id, path: command.path,
                                   name: name, memory: memory)
        let chat = CodexCloudChat(session: session, run: run, resumed: false)
        chat.follow(events, prompt: command.prompt)
        return chat
    }

    // Keep the thread ID as soon as a new thread exists. For a follow-up,
    // require confirmation that a turn actually started on that thread.
    private static func startup(_ events: CodexCloudCLI.Events, resuming thread: String? = nil,
                                timeout: Duration) async throws -> String {
        let failure = ProviderError("Codex didn’t confirm startup. Check Codex Cloud before retrying.")
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                var iterator = events.makeAsyncIterator()
                guard case .thread(let id) = try await iterator.next() else { throw failure }
                if let thread {
                    guard id == thread, try await iterator.next() == .turnStarted else { throw failure }
                }
                return id
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw failure
            }
            defer { group.cancelAll() }
            guard let id = try await group.next() else { throw failure }
            return id
        }
    }

    func previews(for id: String) -> [CloudPreviewReference]? {
        broadcaster.snapshot.items.first { $0.id == id }?.cloudPreviews
    }

    func connection(paired: Bool) -> AgentChatConnection {
        let token = paired ? generation : nil
        return AgentChatConnection(
            openResuming: { await self.open($0, token: token) },
            submit: { await self.submit($0, token: token) },
            answer: { _, _, _ in false })
    }

    private func open(_ cursor: AgentChatResumeCursor?, token: UUID?) -> AgentChatFeed {
        guard token == nil || token == generation, !broadcaster.isEnded else {
            return .unavailable("This cloud connection has changed.")
        }
        return broadcaster.subscribe(features: [], resume: cursor, group: token) { [weak self] id in
            Task { @MainActor in self?.broadcaster.removeSubscriber(id) }
        }
    }

    func revokeViewers() {
        broadcaster.disconnect(group: generation, reason: "The Mac disabled paired access to this cloud connection.")
        generation = UUID()
    }

    func stop() {
        starting?.cancel()
        turn?.cancel()
        broadcaster.finish(reason: "The Mac removed this Codex Cloud link.")
    }

    private func submit(_ submission: AgentChatSubmission, token: UUID?) async -> AgentChatSubmissionResult {
        guard token == nil || generation == token, !broadcaster.isEnded, submission.binding == session.binding else {
            return .rejected(.staleBinding)
        }
        if let previous = broadcaster.rememberedResult(for: submission.submissionID) { return previous }
        guard starting == nil, turn == nil else { return .rejected(.busy) }
        guard !submission.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let command = try? CodexCloudCommand(thread: session.sessionID, prompt: submission.text, path: session.path)
        else { return .rejected(.unavailable) }
        broadcaster.remember(.uncertain, for: submission.submissionID)
        let events = run(command)
        let pending = Task { [session] in
            try await Self.startup(events, resuming: session.sessionID, timeout: .seconds(60))
        }
        starting = pending
        defer { starting = nil }
        guard (try? await pending.value) != nil, !broadcaster.isEnded else {
            if !broadcaster.isEnded { notice("Codex didn’t confirm this reply. Check the thread in Codex before retrying.") }
            return .uncertain
        }
        broadcaster.remember(.accepted, for: submission.submissionID)
        follow(events, prompt: submission.text, submissionID: submission.submissionID)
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
                    case let .message(item, text, previews):
                        var row = AgentChatItem(id: id + item, turnID: id, kind: .agent, text: text, isComplete: true)
                        row.cloudPreviews = previews
                        broadcaster.emit(.item(row))
                    case let .activity(item, label, complete):
                        broadcaster.emit(.item(.init(id: id + item, turnID: id, kind: .tool, text: label, isComplete: complete)))
                    case .turnStarted: break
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
