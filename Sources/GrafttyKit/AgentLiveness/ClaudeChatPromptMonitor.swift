#if os(macOS)
import Foundation
import GrafttyProtocol

/// Follows what every Claude in Chat waits for, also while no Chat is open.
@MainActor
public final class ClaudeChatPromptMonitor {
    typealias Open = @Sendable (_ sessionID: String) async throws -> HelperLink

    public var onSweep: (@MainActor (ClaudeChatPromptSweep) -> Void)?

    private let stateDirectory: URL
    private let patience: Duration
    private let open: Open
    private var helpers: [String: ChatHelperRecord] = [:]
    private var links: [String: HelperLink] = [:]
    private var opening: Set<String> = []

    public convenience init(stateDirectory: URL = AppState.defaultDirectory) {
        self.init(stateDirectory: stateDirectory) { try await HelperLink.open(sessionID: $0, stateDirectory: stateDirectory) }
    }

    init(stateDirectory: URL, patience: Duration = .seconds(2), open: @escaping Open) {
        self.stateDirectory = stateDirectory
        self.patience = patience
        self.open = open
    }

    public func poll() async {
        let (directory, known) = (stateDirectory, helpers)
        guard let helpers = await OffMainIO.run({ ChatHelperRecord.running(in: directory, known: known) }) else { return }
        self.helpers = helpers
        for session in links.keys where helpers[session] == nil { links.removeValue(forKey: session)?.close() }
        onSweep?(ClaudeChatPromptSweep(panes: [], liveSessions: Set(helpers.keys)))
        await withTaskGroup(of: Void.self) { group in
            for (session, helper) in helpers { group.addTask { await self.read(session, in: helper.paneSessionName) } }
        }
    }

    private func read(_ session: String, in pane: String) async {
        let readAt = Date()
        guard let link = await link(to: session) else { return }
        guard let state = await Self.state(from: link, patience: patience) else {
            link.close()
            links[session] = nil
            return
        }
        onSweep?(ClaudeChatPromptSweep(panes: [ClaudeChatPrompts(
            paneSessionName: pane, sessionID: session, waiting: state.openAsks.compactMap(ClaudeChatPrompts.Request.init),
            isInChat: state.placement == "chat", readAt: readAt)]))
    }

    private func link(to session: String) async -> HelperLink? {
        if let link = links[session] { return link }
        guard opening.insert(session).inserted else { return nil }
        // Opening can take 30 seconds, and the other helpers must not wait for that.
        let (opened, done) = AsyncStream<Void>.makeStream()
        Task {
            links[session] = try? await open(session)
            opening.remove(session)
            done.finish()
        }
        let deadline = Task { [patience] in
            try? await Task.sleep(for: patience, clock: .suspending)
            done.finish()
        }
        defer { deadline.cancel() }
        for await _ in opened {}
        return links[session]
    }

    private nonisolated static func state(from link: HelperLink, patience: Duration) async -> HelperCoreState? {
        // Closing the link ends the wait below.
        let deadline = Task {
            guard (try? await Task.sleep(for: patience, clock: .suspending)) != nil else { return }
            link.close()
        }
        defer { deadline.cancel() }
        guard let request = try? JSONEncoder().encode(HelperCoreRequest.state) else { return nil }
        link.send(request)
        for await line in link.lines {
            if let state = try? JSONDecoder().decode(HelperCoreState.self, from: line) { return state }
        }
        return nil
    }
}

private extension ClaudeChatPrompts.Request {
    init?(_ record: ConversationRecord) {
        guard case .ask(let ask) = record.body else { return nil }
        let reason: AgentHookAttentionReason = switch ask.kind {
        case .question: .question
        case .plan: .planReview
        case .approval, .unknown: .permission
        }
        let subagentID: String? = if case .subagent(let id, _) = record.actor { id } else { nil }
        self.init(id: record.id, reason: reason, subagentID: subagentID)
    }
}
#endif
