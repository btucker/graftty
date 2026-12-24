import Foundation
import GrafttyProtocol

/// Chooses what a person reads beside a stopped agent's question, and stores it in the
/// worktree's preview library so every client can open it by ID.
public enum QuestionPreview {
    static let messageFilename = "Last message.md"

    public struct Request: Sendable {
        public let worktree: String
        public let paneSessionName: String
        /// Paths as the agent wrote them.
        public let files: [String]
        /// The asking agent's latest input. Nil when the host never saw one.
        public let turnStartedAt: Date?
        public let stoppedAt: Date
        public let finalMessage: AgentFinalMessage?

        public init(worktree: String, paneSessionName: String, files: [String], turnStartedAt: Date?,
                    stoppedAt: Date, finalMessage: AgentFinalMessage?) {
            self.worktree = worktree
            self.paneSessionName = paneSessionName
            self.files = files
            self.turnStartedAt = turnStartedAt
            self.stoppedAt = stoppedAt
            self.finalMessage = finalMessage
        }

        /// Nil without a turn start, since an older preview could then pass for this turn's.
        fileprivate var turn: ClosedRange<Date>? {
            turnStartedAt.flatMap { $0 <= stoppedAt ? $0...stoppedAt : nil }
        }
    }

    public struct Result: Sendable {
        /// The preview collection to show.
        public let id: UUID
        /// Sources to reload while the agent keeps editing them. Empty unless files were published.
        public let followed: [(url: URL, snapshot: FilePreviewLoader.Snapshot)]
    }

    /// The document request for the question `stoppedAt` left waiting, or nil when that stop asked nothing.
    public static func request(in worktree: WorktreeEntry, stoppedAt: Date, paneSessionName: String?, agentID: String?,
                               sessionID: String?, finalMessage: AgentFinalMessage?) -> Request? {
        guard let paneSessionName, let stop = worktree.unseenAgentStop, stop.question != nil,
              stop.timestamp == stoppedAt.timeIntervalSinceReferenceDate, stop.questionPreviewID == nil else { return nil }
        let start = worktree.history?.inputs.last { input in
            input.timestamp <= stop.timestamp
                && ((agentID != nil && input.agentID == agentID) || (sessionID != nil && input.sessionID == sessionID))
        }
        return Request(worktree: worktree.path, paneSessionName: paneSessionName, files: stop.recap?.files ?? [],
                       turnStartedAt: start.map { Date(timeIntervalSinceReferenceDate: $0.timestamp) },
                       stoppedAt: stoppedAt, finalMessage: finalMessage)
    }

    public static func publish(_ request: Request, scope: FilePreviewLoader.Scope, store: RemoteOpenStore,
                               now: Date = Date()) async throws -> Result? {
        // A worktree deleted meanwhile revokes this token, so its library stays empty.
        let token = await store.beginPreviewRequest(worktree: request.worktree)
        do {
            let result = try await publish(request, scope: scope, store: store, token: token, now: now)
            await store.endPreviewRequest(token)
            return result
        } catch {
            await store.endPreviewRequest(token)
            throw error
        }
    }

    private static func publish(_ request: Request, scope: FilePreviewLoader.Scope, store: RemoteOpenStore,
                                token: UUID, now: Date) async throws -> Result? {
        let files = readable(request.files, worktree: request.worktree, scope: scope)
        if !files.isEmpty {
            let snapshots = files.map(\.snapshot)
            if let turn = request.turn, let id = await store.preview(matching: snapshots, worktree: request.worktree,
                                                                     paneSessionName: request.paneSessionName, created: turn) {
                return Result(id: id, followed: [])
            }
            let id = try await store.publishQuestionDocument(snapshots, worktree: request.worktree,
                paneSessionName: request.paneSessionName, isMessage: false, request: token, now: now)
            return Result(id: id, followed: files)
        }
        if let turn = request.turn, let id = await store.latestPreview(worktree: request.worktree,
                                                                      paneSessionName: request.paneSessionName, created: turn) {
            return Result(id: id, followed: [])
        }
        guard let message = request.finalMessage, !message.text.isEmpty,
              message.timestamp >= request.turnStartedAt?.timeIntervalSinceReferenceDate ?? -.infinity else { return nil }
        let id = try await store.publishQuestionDocument(
            [.init(filename: messageFilename, bytes: Data(message.text.utf8))], worktree: request.worktree,
            paneSessionName: request.paneSessionName, isMessage: true, request: token, now: now)
        return Result(id: id, followed: [])
    }

    /// Reads each file separately, so one bad path does not lose the rest.
    private static func readable(_ files: [String], worktree: String,
                                 scope: FilePreviewLoader.Scope) -> [(url: URL, snapshot: FilePreviewLoader.Snapshot)] {
        var total = 0
        return files.compactMap { file in
            let path = (file as NSString).expandingTildeInPath
            let url = (path.hasPrefix("/") ? URL(fileURLWithPath: path)
                : URL(fileURLWithPath: worktree).appendingPathComponent(path)).standardizedFileURL
            guard let snapshot = try? scope.snapshots([url]).first,
                  total + snapshot.bytes.count <= FilePreviewLoader.maximumTotalBytes else { return nil }
            total += snapshot.bytes.count
            return (url, snapshot)
        }
    }

    /// Publishes off the main actor, then hands the linked preview's ID to `link`.
    /// A failure leaves the question without a link, and clients make their own document.
    @MainActor
    package static func publish(_ request: Request, excluding privateDirectories: [URL] = [], store: RemoteOpenStore,
                                reload: FilePreviewLiveReload, link: (UUID) throws -> Void) async {
        do {
            let (scope, result) = try await Task.detached(priority: .userInitiated) {
                let scope = try FilePreviewLoader.Scope(worktree: request.worktree, excluding: privateDirectories)
                return (scope, try await publish(request, scope: scope, store: store))
            }.value
            guard let result else { return }
            if !result.followed.isEmpty {
                reload.follow(group: result.id, urls: result.followed.map(\.url), snapshots: result.followed.map(\.snapshot),
                              sourceScope: scope, worktreePath: request.worktree, paneSessionName: request.paneSessionName)
            }
            try link(result.id)
        } catch {
            NSLog("[Graftty] Could not prepare a question's document: %@", error.localizedDescription)
        }
    }
}
