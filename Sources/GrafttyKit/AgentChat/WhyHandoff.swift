import Foundation
import GrafttyProtocol

/// A single-use private mailbox shared by the host and the sandboxed CLI.
/// A fresh host-generated ID keeps retries and simultaneous viewers separate.
public struct WhyHandoff: Sendable {
    private struct Pending: Codable {
        let worktree: String
        let question: AgentChatWhy
        let expires: Date
    }

    private let directory: URL
    public static let answerLimit = 8192
    public static let responseLimit = 65536
    private static let requestLimit = 196_608

    private enum Failure: LocalizedError {
        case wrongSession, invalidAnswer

        var errorDescription: String? {
            switch self {
            case .wrongSession: "This request has expired or belongs to a different session."
            case .invalidAnswer: "Supply a new answer up to 8192 bytes and a follow-up question up to 1024 bytes."
            }
        }
    }

    public init(id: UUID, root: URL = AttentionFileHandoff.defaultRootDirectory) {
        directory = root.appendingPathComponent("why-\(id.uuidString)", isDirectory: true)
    }

    private func read(_ file: String, limit: Int) throws -> Data {
        let fd = try LocalIPC.openOwnedDirectory(directory.path)
        defer { close(fd) }
        return try LocalIPC.readRegularFile(directoryFD: fd, name: file, limit: limit)
    }

    public func question(worktree: String, environment: [String: String]) throws -> AgentChatWhy {
        let pending = try JSONDecoder().decode(Pending.self, from: read("request", limit: Self.requestLimit))
        let binding = pending.question.binding
        // A child tool session can inherit the managed ID and assignment.
        // Only consult the native identifiers of the bound provider.
        let session: String? = switch TeamAgentIdentity(rawValue: binding.agentID)?.runtime {
        case .codex: AttentionReportIdentity.codexSessionID(environment: environment)
        case .claude: AttentionReportIdentity.claudeSessionID(environment: environment)
        case .antigravity: AttentionReportIdentity.antigravitySessionID(environment: environment)
        case nil: nil
        }
        guard pending.expires > Date(), pending.worktree == worktree,
              session == nil || session == binding.conversationID,
              environment["GRAFTTY_MANAGED_AGENT_ID"].map({ $0 == binding.agentID }) ?? true,
              environment["GRAFTTY_ASSIGNMENT_ID"].map({ $0 == binding.assignmentID }) ?? true
        else { throw Failure.wrongSession }
        return pending.question
    }

    public func answer(_ text: String, nextQuestion: String, worktree: String, environment: [String: String]) throws {
        let question = try question(worktree: worktree, environment: environment)
        let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = nextQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty, next.utf8.count <= 1024, !answer.isEmpty, answer.utf8.count <= Self.answerLimit,
              !question.previous.contains(answer) else { throw Failure.invalidAnswer }
        // Claim once, then publish the entire answer in one rename. A second
        // command cannot replace it between publication and consumption.
        let claim = directory.appendingPathComponent("claimed")
        try Data().write(to: claim, options: .withoutOverwriting)
        do {
            let response = try JSONEncoder().encode(["answer": answer, "nextQuestion": next])
            try response.write(to: directory.appendingPathComponent("answer"), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: claim)
            throw error
        }
    }

    /// A host exit can bypass normal cleanup. Only reclaim recognized, expired
    /// requests in the shared handoff directory, never an active peer's files.
    private static func removeExpiredRequests(in root: URL) {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix("why-") {
            guard let id = UUID(uuidString: String(name.dropFirst(4))), name == "why-" + id.uuidString else { continue }
            let handoff = WhyHandoff(id: id, root: root)
            guard let data = try? handoff.read("request", limit: requestLimit),
                  let request = try? JSONDecoder().decode(Pending.self, from: data),
                  request.expires <= Date() else { continue }
            try? files.removeItem(at: handoff.directory)
        }
    }

    func request(_ question: AgentChatWhy, worktree: String, timeout: TimeInterval = 120,
                 submit: @escaping @Sendable () async -> AgentChatSubmissionResult) async -> AgentChatWhy.Result {
        do {
            let pending = Pending(worktree: worktree, question: question, expires: Date().addingTimeInterval(timeout))
            let data = try JSONEncoder().encode(pending)
            guard data.count <= Self.requestLimit, !question.passage.isEmpty, question.previous.count <= 5,
                  !question.question.isEmpty, question.question.utf8.count <= 1024 else { return .unavailable }
            let root = directory.deletingLastPathComponent()
            try AttentionFileHandoff(rootDirectory: root).ensureDirectory()
            Self.removeExpiredRequests(in: root)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            try data.write(to: directory.appendingPathComponent("request"), options: .atomic)
            try Task.checkCancellation()
            // A provider can run the CLI before acknowledging submission, or
            // never acknowledge it. Do not join a stalled RPC on timeout.
            let (results, sink) = AsyncStream<AgentChatWhy.Result>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let submission = Task {
                guard !Task.isCancelled else { return }
                switch await submit() {
                case .rejected(.busy), .rejected(.draftChanged): sink.yield(.busy)
                case .rejected: sink.yield(.unavailable)
                case .accepted, .uncertain: break
                }
            }
            let deadline = ContinuousClock.now + .seconds(timeout)
            let reader = Task {
                while !Task.isCancelled, ContinuousClock.now < deadline {
                    if let data = try? read("answer", limit: Self.responseLimit),
                       let response = try? JSONDecoder().decode(AgentChatWhy.Response.self, from: data) {
                        sink.yield(.answer(response.answer, nextQuestion: response.nextQuestion))
                        return
                    }
                    try? await Task.sleep(until: min(.now + .milliseconds(250), deadline), clock: .continuous)
                }
                sink.yield(.timedOut)
            }
            defer {
                sink.finish()
                submission.cancel()
                reader.cancel()
            }
            var iterator = results.makeAsyncIterator()
            return await iterator.next() ?? .unavailable
        } catch { return .unavailable }
    }
}
