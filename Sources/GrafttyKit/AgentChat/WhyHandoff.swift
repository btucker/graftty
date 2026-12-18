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
        guard pending.expires > Date(), pending.worktree == worktree,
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

    func request(_ question: AgentChatWhy, worktree: String,
                 submit: @Sendable () async -> AgentChatSubmissionResult) async -> AgentChatWhy.Result {
        do {
            let pending = Pending(worktree: worktree, question: question, expires: Date().addingTimeInterval(120))
            let data = try JSONEncoder().encode(pending)
            guard data.count <= Self.requestLimit, !question.passage.isEmpty, question.previous.count <= 5,
                  !question.question.isEmpty, question.question.utf8.count <= 1024 else { return .unavailable }
            try AttentionFileHandoff(rootDirectory: directory.deletingLastPathComponent()).ensureDirectory()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            try data.write(to: directory.appendingPathComponent("request"), options: .atomic)
            try Task.checkCancellation()
            switch await submit() {
            case .rejected(.busy), .rejected(.draftChanged): return .busy
            case .rejected: return .unavailable
            case .accepted, .uncertain: break
            }
            while Date() < pending.expires {
                try Task.checkCancellation()
                if let data = try? read("answer", limit: Self.responseLimit),
                   let response = try? JSONDecoder().decode(AgentChatWhy.Response.self, from: data) {
                    return .answer(response.answer, nextQuestion: response.nextQuestion)
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            return .timedOut
        } catch { return .unavailable }
    }
}
